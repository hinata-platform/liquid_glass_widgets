// Copyright 2013 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file. In this package, that license is reproduced in
// THIRD_PARTY_NOTICES (section 3).

// An exact gaussian whose radius follows a gradient: strong at one edge of a strip, easing
// to sharp at the other. RenderProgressiveBlur runs this shader in up to four passes: 0 and
// 1 blur along the gradient, 2 and 3 across it.
//
// WHY ALONG THE GRADIENT FIRST. Along a line across the gradient the radius stays the
// same, so everything that the passes across it read was blurred with the radius of the
// pixel they compute, and that pixel gets a round gaussian. The other way around, they
// would mix lines that were blurred with different radii.
//
// WHY TWO PASSES PER AXIS. A gaussian reads three sigma to each side, which is more than
// 300 pixels for a sigma of 54. Once the picture is a little blurred, it doesn't need every
// one of them. So the first pass of an axis blurs a little, and the second one only reads
// every n-th pixel of that, where n is the stride. The little blur is a B-spline with its
// knots n pixels apart. A grid of every n-th pixel lets the frequencies 1/n, 2/n, ... show
// through, and those are the ones that this B-spline removes.
//
// WHY THE STRONG PART IS SQUEEZED. Where the blur is strong, a line across the gradient
// looks almost like the next one. So only every fourth of these lines is there between the
// first pass and the last one, one right next to the other. No pixel is left out for that:
// the first pass still reads all of them, and its B-spline removes everything that would
// show through between the lines. The last pass interpolates.
//
// All positions are in pixels of the layer that the passes read. There is a sketch of it in
// lib/src/renderer/progressive_blur_geometry.dart.

#include <flutter/runtime_effect.glsl>
#include "gles_compat.glsl"

uniform vec2 uSize;          // 0,1    size of the input (engine)
uniform float uMaxSigma;     // 2      sigma at the strong edge
uniform float uFalloff;      // 3      gradient gamma
uniform float uDirection;    // 4      strong edge: 0 top,1 bottom,2 left,3 right
uniform float uPass;         // 5      0 to 3, see above, or 4 to only copy the input
uniform vec2 uLayerSizePx;   // 6,7    the size that the layer should have
uniform vec2 uStripOriginPx; // 8,9    top left of the strip
uniform vec2 uStripSizePx;   // 10,11  size of the strip
uniform float uSplitPx;      // 12     how long the strong part is that is squeezed,
                             //        from the strong edge. Past that, the radius is so
                             //        small that one pass along the gradient is enough.
uniform float uSqueezedPx;   // 13     how many squeezed lines this pass writes, from the
                             //        strong end of uBoxPx
uniform float uTapPx;        // 14     pixels a tap reads: 2 with linear filtering,
                             //        else 1
uniform vec4 uWorkPx;        // 15..18 the pixels that the next pass reads (l,t,r,b)
uniform vec4 uBoxPx;         // 19..22 the pixels that it may read (l,t,r,b)
uniform vec4 uCornerRectPx;  // 23..26 enclosing rounded clip rect (l,t,r,b)
uniform vec4 uCornerZonePx;  // 27..30 Lamé corner zone (tl,tr,br,bl)
uniform vec4 uCornerExp;     // 31..34 Lamé corner exponent (tl,tr,br,bl)
uniform float uPadPx;        // 35     transparent pixels around the input. Impeller
                             //        hands the result of a pass to the next one with
                             //        one of them on each side (the default
                             //        `coverage_expansion` of
                             //        `Contents::RenderToSnapshot`).
uniform sampler2D uTexture;  //        input (the backdrop, or the previous pass)

out vec4 fragColor;

// How far a gaussian reads, in sigma.
const float kReach = 3.0;

// How many lines of the strong part one squeezed line stands for.
const float kSqueeze = 4.0;

// Along the gradient, the second pass reads every 12th pixel. The B-spline of the first
// one is quadratic, so its variance is three times that of a box of 12 pixels, which is
// 36. Interpolating between the squeezed lines blurs a tiny bit as well, by 2.75 on
// average.
const float kAlongStride = 12.0;
const float kAlongVariance = 38.75;

// Most taps to either side of a pixel in one pass.
const int kMaxTaps = 192;

// Margin at rounded corners, so that neither anti-aliased pixels nor linear filtering pull
// in what is outside of the clip (e.g. the barrier or the shadow of a modal sheet). At
// straight edges there is none, because uBoxPx only has pixels that are completely inside.
const float kCornerAaInsetPx = 2.5;

// Inward edge inset along one axis for a Lamé corner of zone `z` (device px)
// and exponent `n` (2.0 = circular RRect, ~3.26 = RSuperellipse), evaluated at
// perpendicular distance `d` from the corner's orthogonal edge.
float cornerInset(float d, float z, float n) {
  float res = 0.0;
  if (z > 0.5 && d < z) {
    float v = clamp((z - d) / z, 0.0, 1.0);
    float vn = (v > 1e-5) ? pow(v, n) : 0.0;
    float rem = 1.0 - vn;
    float u = (rem > 1e-5) ? pow(rem, 1.0 / n) : 0.0;
    res = z * (1.0 - u);
  }
  return res;
}

// The part of a row or column that may be read, from one end to the other. `across`
// says which one it is, and `layer` where the layer begins and ends.
//
// Taps stay inside any enclosing ancestor clip and this strip's own strong and
// lateral edges, leaving the opposite sharp edge open so that scrolling content
// just beyond a short blur zone still blends smoothly (#619).
vec2 lineLimits(bool isColumn, float across, vec2 layer) {
  vec2 limits = isColumn ? uBoxPx.yw : uBoxPx.xz;
  limits = vec2(max(limits.x, layer.x), min(limits.y, layer.y));

  // Rounded corners cut into the lines, the deeper the closer a line is to the
  // edge. With the lines as x, the corners are (min x, min y), (max x, min y),
  // (max x, max y) and (min x, max y).
  vec4 rect = isColumn ? uCornerRectPx.yxwz : uCornerRectPx;
  vec4 zone = isColumn ? uCornerZonePx.xwzy : uCornerZonePx;
  vec4 bend = isColumn ? uCornerExp.xwzy : uCornerExp;
  if (max(max(zone.x, zone.y), max(zone.z, zone.w)) > 0.5) {
    float before = across - rect.y;
    float after = rect.w - across;
    float cutLow = max(cornerInset(before, zone.x, bend.x), cornerInset(after, zone.w, bend.w));
    float cutHigh = max(cornerInset(before, zone.y, bend.y), cornerInset(after, zone.z, bend.z));
    if (cutLow > 0.0) {
      limits.x = max(limits.x, rect.x + cutLow + kCornerAaInsetPx);
    }
    if (cutHigh > 0.0) {
      limits.y = min(limits.y, rect.z - cutHigh - kCornerAaInsetPx);
    }
  }

  // A line of only a few pixels leaves one of them.
  float centre = 0.5 * (limits.x + limits.y);
  return vec2(min(limits.x, centre - 0.5), max(limits.y, centre + 0.5));
}

// The ends of a line work like mirrors, as they do for `ImageFilter.blur` in a backdrop
// filter. A blur that reaches further than the line is long goes back and forth between
// them. That way, it doesn't matter that the blur is split: the mirror image of a blurred
// line is the blurred mirror image. `edge` is how close a tap may get to the ends.
vec2 mirrored(vec2 at, vec2 limits, float edge) {
  float size = limits.y - limits.x;
  vec2 place = size - abs(mod(at - limits.x, 2.0 * size) - size);
  return limits.x + clamp(place, edge, size - edge);
}

// Reads two places on the line that starts at `line` and runs along `axis`, both in
// texture coordinates.
vec4 readBoth(vec2 at, vec2 line, vec2 axis) {
  return texture(uTexture, line + axis * at.x) + texture(uTexture, line + axis * at.y);
}

void main() {
  bool vertical = uDirection < 1.5;
  bool fromEnd = (uDirection > 0.5 && uDirection < 1.5) || uDirection > 2.5;
  float towardsSharp = fromEnd ? -1.0 : 1.0;
  vec2 backdrop = uSize - vec2(2.0 * uPadPx);

  // An image of a part of the page can have a pixel ratio of its own. Then the layer
  // comes out smaller or larger than it should be. Everything below still counts in the
  // pixels that Dart works with. Along the gradient, the layer can also be cut, see
  // below, so what counts is its size across it. The engine puts layers on whole pixels,
  // which can add up to two of them.
  vec2 has = vertical ? backdrop : backdrop.yx;
  vec2 wants = vertical ? uLayerSizePx : uLayerSizePx.yx;
  float scale = has.x / max(wants.x, 1.0);
  if (abs(has.x - wants.x) < 2.5 || has.y > scale * wants.y + 2.0) {
    scale = 1.0;
  }
  backdrop /= scale;

  // The layer is also smaller if something cuts it that Dart doesn't know of, such as
  // the edge of that image. This takes it that the side past the sharp edge is missing,
  // because that is the only one that reaches out of the strip.
  vec2 missing = max(uLayerSizePx - backdrop, 0.0) * (vertical ? vec2(0.0, 1.0) : vec2(1.0, 0.0));
  vec2 begin = fromEnd && max(missing.x, missing.y) > 1.5 / scale ? missing : vec2(0.0);

  // A clip can begin between two pixels. The engine then draws the layer from the pixel
  // that it begins in, but FlutterFragCoord() is off by the rest. This leaves a tiny bit
  // for rounding.
  vec2 coord = floor(FlutterFragCoord().xy - 0.46875) + 0.5;

  vec2 fragPx = (coord - vec2(uPadPx)) / scale + begin;
  float edge = 0.5 / scale;
  vec2 inside = clamp(fragPx, begin + vec2(edge), begin + backdrop - vec2(edge));

  // From pixels to texture coordinates. Pre-3.46 GLES captured the backdrop
  // y-flipped; 3.46+ stores it top-down like every other backend. See
  // gles_compat.glsl.
  vec2 uvScale = scale / uSize;
  vec2 uvOrigin = uPadPx / uSize - begin * uvScale;
#ifdef LGR_GLES_FLIP_SAMPLE_Y
  uvOrigin.y = 1.0 - uvOrigin.y;
  uvScale.y = -uvScale.y;
#endif

  // main() has a single exit: early returns next to texture samplers can break
  // shader compilation on Windows (see flutter/flutter#190809).
  vec4 color = vec4(0.0);
  if (uPass > 3.5) {
    color = texture(uTexture, uvOrigin + inside * uvScale);
  } else if (fragPx.x > uWorkPx.x && fragPx.y > uWorkPx.y && fragPx.x < uWorkPx.z && fragPx.y < uWorkPx.w) {
    bool alongPass = uPass < 1.5;
    bool isFirst = uPass < 0.5 || (uPass > 1.5 && uPass < 2.5);  // of its axis
    bool isLast = uPass > 2.5;

    // Where this pixel is along the gradient, and how far that is from the strong end of
    // what may be read. A squeezed line stands for one that is four times as far away.
    vec2 ends = vertical ? uBoxPx.yw : uBoxPx.xz;
    float start = fromEnd ? ends.y : ends.x;
    float place = vertical ? fragPx.y : fragPx.x;
    float away = towardsSharp * (place - start);
    bool isSqueezed = away < uSqueezedPx;
    place = isSqueezed ? start + towardsSharp * kSqueeze * away : place;

    // How strong the blur is there.
    float depth = vertical ? uStripSizePx.y : uStripSizePx.x;
    float along = place - (vertical ? uStripOriginPx.y : uStripOriginPx.x);
    along = fromEnd ? depth - along : along;  // from the strong edge
    bool isStrong = along < uSplitPx;
    float sigma = uMaxSigma * pow(max(1.0 - clamp(along / depth, 0.0, 1.0), 1e-5), uFalloff);

    // The last pass finds the strong part between two squeezed lines. Linear filtering
    // interpolates, or `share` says how much of the second one to take.
    vec2 from = inside;
    float share = 0.0;
    if (isLast && isStrong) {
      float line = max(away / kSqueeze, 0.5);
      if (uTapPx < 1.5) {
        share = fract(line - 0.5);
        line -= share;
      }
      from = vertical ? vec2(inside.x, start + towardsSharp * line) : vec2(start + towardsSharp * line, inside.y);
    }

    // The line of pixels that this pass reads.
    bool isColumn = alongPass == vertical;
    vec2 line = uvOrigin + (isColumn ? vec2(from.x, 0.0) : vec2(0.0, from.y)) * uvScale;
    vec2 next = line + towardsSharp * (vertical ? vec2(0.0, uvScale.y) : vec2(uvScale.x, 0.0));
    vec2 axis = isColumn ? vec2(0.0, uvScale.y) : vec2(uvScale.x, 0.0);
    vec2 layer = isColumn ? vec2(begin.y, begin.y + backdrop.y) : vec2(begin.x, begin.x + backdrop.x);
    float side = vertical ? fragPx.x : fragPx.y;
    vec2 limits = lineLimits(isColumn, alongPass ? side : place, layer);

    // And where this pixel is on it. The pixel itself can lie outside the limits, in the
    // anti-aliased fringe of a clip. Then it gets the colour of the closest one inside.
    float own = alongPass ? place : side;
    float at = clamp(own, limits.x + edge, limits.y - edge);

    // Nothing reads the lines that the squeezed ones stand for. The last of them is there
    // because not every driver places a tap exactly, and linear filtering then blends in a
    // bit of it.
    bool isUnused = !isSqueezed && !isLast && along < uSplitPx - 1.0;

    // A squeezed line stands for a place between two pixels, so the first pass has no pixel
    // in the middle. The second one begins with the squeezed line itself.
    bool isBetween = alongPass && isFirst && isSqueezed;
    if (!isUnused && !isBetween) {
      float middle = alongPass && isSqueezed ? start + towardsSharp * away : at;
      color = texture(uTexture, line + axis * middle);
      if (share > 0.0) {
        color = mix(color, texture(uTexture, next + axis * middle), share);
      }
    }

    // Across the gradient, a third of the sigma is small enough for the stride. Below a
    // sigma of 7.5, that is less than three pixels, and one pass is enough.
    float stride = alongPass ? kAlongStride : floor(sigma / 3.0 + 0.5);
    float weights = 1.0;

    if (isUnused) {
      // Nothing to do.
    } else if (isBetween) {
      // Every pixel, with the weights of a quadratic B-spline whose knots are 12 pixels
      // apart.
      if (uTapPx > 1.5) {
        // As below, a tap reads two pixels.
#define TAP(offset, weight) \
  color += weight * readBoth(mirrored(own + vec2(-offset, offset), limits, edge), line, axis);
        TAP(0.9953162, 0.1235532)
        TAP(2.9848101, 0.1142940)
        TAP(4.9697885, 0.0957755)
        TAP(6.9546392, 0.0701678)
        TAP(8.9446154, 0.0470197)
        TAP(10.9289340, 0.0285012)
        TAP(12.9009901, 0.0146123)
        TAP(14.8378378, 0.0053530)
        TAP(16.6000000, 0.0007234)
#undef TAP
      } else {
        for (int i = 0; i < 18; i++) {
          float offset = float(i) + 0.5;
          float knots = offset / kAlongStride;
          float weight = knots < 0.5 ? 0.75 - knots * knots : 0.5 * (1.5 - knots) * (1.5 - knots);
          vec2 places = mirrored(own + vec2(-offset, offset), limits, edge);
          color += weight / kAlongStride * readBoth(places, line, axis);
        }
      }
    } else if (!isFirst && (alongPass ? isSqueezed : stride > 2.5)) {
      // Every n-th pixel, with the weights of the gaussian that is still missing. The
      // variances of both passes add up to the one of the whole blur.
      float variance = sigma * sigma - (alongPass ? kAlongVariance : (stride * stride - 1.0) / 6.0);
      float taps = min(ceil(kReach * sqrt(variance) / stride), float(kMaxTaps));
      float ratio = exp(-0.5 * stride * stride / variance);
      float ratioStep = ratio * ratio;
      float weight = 1.0;
      for (int i = 1; i <= kMaxTaps; i++) {
        if (float(i) > taps) {
          break;
        }
        weight *= ratio;
        ratio *= ratioStep;
        vec2 offsets = float(i) * vec2(-stride, stride);
        // The strong end is a mirror for the squeezed lines, too. The other end is not,
        // because the first pass went on past it.
        vec2 places = alongPass ? start + towardsSharp * abs(away + offsets / kSqueeze) : mirrored(at + offsets, limits, edge);
        vec4 both = readBoth(places, line, axis);
        if (share > 0.0) {
          both = mix(both, readBoth(places, next, axis), share);
        }
        color += weight * both;
        weights += 2.0 * weight;
      }
    } else if (isFirst && !alongPass && stride > 2.5) {
      // Every pixel, with the weights of a linear B-spline, which is a triangle.
      float taps = ceil((stride - 1.0) / uTapPx);
      for (int i = 1; i <= kMaxTaps; i++) {
        if (float(i) > taps) {
          break;
        }
        float closer = uTapPx * float(i - 1) + 1.0;
        vec2 pair = max(1.0 - vec2(closer, closer + 1.0) / stride, 0.0);
        pair.y *= uTapPx - 1.0;
        float weight = pair.x + pair.y;
        float offset = closer + pair.y / weight;
        color += weight * readBoth(mirrored(at + vec2(-offset, offset), limits, edge), line, axis);
        weights += 2.0 * weight;
      }
    } else if (isFirst && sigma > 0.25) {
      // Every pixel, with the weights of the whole gaussian. A tap sits between two
      // pixels, where linear filtering weighs them the way the gaussian does. Below
      // this sigma, the neighbours weigh less than a level of 8-bit colour.
      //
      // The weight of a pixel n pixels away is exp(-n² / 2σ²). From one pixel to the
      // next it changes by a ratio, which itself changes by a constant ratio. That
      // takes two multiplies per pixel instead of one exp(), which costs several times
      // as much on mobile GPUs.
      //
      // A blur that is so strong that the taps don't reach far enough spreads them. It
      // only comes to that in a strip that is too short to be squeezed, or in an image
      // with a pixel ratio of its own.
      float spread = max(kReach * sigma / (uTapPx * float(kMaxTaps)), 1.0);
      float taps = min(ceil(kReach * sigma / uTapPx), float(kMaxTaps));
      float ratio = exp(-0.5 * spread * spread / (sigma * sigma));
      float ratioStep = ratio * ratio;
      float weight = 1.0;
      for (int i = 1; i <= kMaxTaps; i++) {
        if (float(i) > taps) {
          break;
        }
        weight *= ratio;
        ratio *= ratioStep;
        float both = weight;
        float offset = uTapPx * float(i - 1) + 1.0;
        if (uTapPx > 1.5) {
          weight *= ratio;
          ratio *= ratioStep;
          both += weight;
          offset += weight / both;
        }
        offset *= spread;
        color += both * readBoth(mirrored(at + vec2(-offset, offset), limits, edge), line, axis);
        weights += 2.0 * both;
      }
    }
    color /= weights;
  }
  fragColor = color;
}
