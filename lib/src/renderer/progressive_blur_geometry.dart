import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

import '../../types/progressive_blur_direction.dart';

// The numbers behind the shader of ProgressiveBlur, shaders/progressive_blur.frag. They
// don't need a GPU, so tests can check them on every backend.
//
// Everything is in device pixels, and depths count from the strong edge of a strip:
//
//   strong edge                                                         sharp edge
//   |<----------------- strong part ----------------->|<------ weak part ------>|
//   |<- squeezed ->|              unused              |                         |
//                                                   split
//
// Along the gradient, the blur takes two passes where it is strong. In between, only every
// fourth line of the strong part is there, at the beginning of it. The last pass stretches
// them to the strong part again. In the weak part, one pass along the gradient is enough.

/// How far a gaussian reads, in sigma. The shader has the same number.
const double _reach = 3;

/// How many lines of the strong part one squeezed line stands for. The shader has the same
/// number.
const double _squeeze = 4;

/// How many lines apart the ones are that the second pass along the gradient reads. The
/// shader has the same number.
const double _stride = 12;

/// The smallest sigma in the strong part. One pass along the gradient is enough for a
/// weaker blur.
const double _splitSigma = 14;

/// The sigma that takes two passes across the gradient. The shader calculates the stride of
/// the second one, which is three pixels from a sigma of 7.5 on. This is a bit less,
/// because the shader only has 32 bits for a number.
const double _acrossSplitSigma = 7.49;

/// The sigma up to which the shader leaves everything as it is.
const double progressiveBlurMinSigma = 0.25;

/// The steps in which the size of a strip's own layer changes, across the gradient and
/// along it. Whenever it does, the engine makes all of its textures anew. Under a page
/// transition, that would happen on every frame, because the visible part of the strip
/// changes all the time.
const double _gridAcross = 128;
const double _gridAlong = 32;

/// The number of uniforms that [progressiveBlurUniforms] returns.
const int progressiveBlurUniformCount = 34;

/// Which way a gradient runs.
extension ProgressiveBlurAxis on ProgressiveBlurDirection {
  /// Whether that is up or down.
  bool get isVertical =>
      this == ProgressiveBlurDirection.topToBottom ||
      this == ProgressiveBlurDirection.bottomToTop;
}

/// The size of [rect] along the gradient.
double _lengthOf(Rect rect, ProgressiveBlurDirection direction) =>
    direction.isVertical ? rect.height : rect.width;

/// The part of [strip] from one depth to another. It can also reach out of the strip.
Rect progressiveBlurSlice(
  Rect strip,
  double from,
  double to,
  ProgressiveBlurDirection direction,
) =>
    switch (direction) {
      ProgressiveBlurDirection.topToBottom => Rect.fromLTRB(
          strip.left, strip.top + from, strip.right, strip.top + to),
      ProgressiveBlurDirection.bottomToTop => Rect.fromLTRB(
          strip.left, strip.bottom - to, strip.right, strip.bottom - from),
      ProgressiveBlurDirection.leftToRight => Rect.fromLTRB(
          strip.left + from, strip.top, strip.left + to, strip.bottom),
      ProgressiveBlurDirection.rightToLeft => Rect.fromLTRB(
          strip.right - to, strip.top, strip.right - from, strip.bottom),
    };

/// The pixels that a clip to [rect] leaves without anti-aliasing. The engine rounds it
/// the same way.
Rect wholePixels(Rect rect) => Rect.fromLTRB(
      rect.left.roundToDouble(),
      rect.top.roundToDouble(),
      rect.right.roundToDouble(),
      rect.bottom.roundToDouble(),
    );

/// The pixels that [rect] touches, apart from rounding errors.
Rect touchedPixels(Rect rect) => Rect.fromLTRB(
      (rect.left + 0.01).floorToDouble(),
      (rect.top + 0.01).floorToDouble(),
      (rect.right - 0.01).ceilToDouble(),
      (rect.bottom - 0.01).ceilToDouble(),
    );

/// The pixels that are completely inside of [rect], apart from rounding errors.
Rect coveredPixels(Rect rect) => Rect.fromLTRB(
      (rect.left - 0.01).ceilToDouble(),
      (rect.top - 0.01).ceilToDouble(),
      (rect.right + 0.01).floorToDouble(),
      (rect.bottom + 0.01).floorToDouble(),
    );

/// The passes that a blur needs, in the order they run: 0 and 1 along the gradient, 2 and
/// 3 across it.
List<int> progressiveBlurPasses({
  required double sigma,
  required double split,
}) =>
    [0, if (split > 0) 1, 2, if (sigma >= _acrossSplitSigma) 3];

/// The last line that the blur of any of the lines [from] one depth to [end] reads.
double _lastLine({
  required double sigma,
  required double falloff,
  required double length,
  required double from,
  required double end,
}) {
  final reach = _reach * sigma;
  double readFrom(double depth) =>
      depth + reach * math.pow(math.max(0, 1 - depth / length), falloff);

  // It is read from one of the two ends.
  final line = math.max(readFrom(from), readFrom(end));
  if (falloff >= 1 || reach * falloff >= length) return line;
  // With a gamma below 1, the blur stays strong until close to the sharp edge. Then it can
  // also be read from in between.
  final rest = math.pow(reach * falloff / length, 1 / (1 - falloff));
  final between = math.max(from, math.min(end, length * (1 - rest)));
  return math.max(line, readFrom(between));
}

/// How many squeezed lines the second pass along the gradient writes: enough for the last
/// pass to find a line on both sides of every pixel in the strong part. That begins at
/// [from], where the strip is cut.
int _linesToShow(double split, double from) =>
    ((split - from) / _squeeze).ceil() + 1;

/// How many squeezed lines that pass reads. The last of them stand for lines past the strong
/// part, or even past the strip.
int _linesToRead({
  required double sigma,
  required double falloff,
  required double length,
  required double split,
  required double from,
}) {
  final last = _lastLine(
    sigma: sigma,
    falloff: falloff,
    length: length,
    from: from,
    end: from + _linesToShow(split, from) * _squeeze,
  );
  return ((last + _stride - from) / _squeeze).ceil() + 1;
}

/// How long the strong part of a strip is that begins at [from], where it is cut. It is 0 if
/// squeezing it isn't worth it, or if there is no space for the squeezed lines.
double _strongPart({
  required double sigma,
  required double falloff,
  required double length,
  required double from,
}) {
  if (sigma <= 2 * _splitSigma) return 0;
  // Between two squeezed lines, the last pass interpolates. That is off by less than half a
  // level of 8-bit colour, if the blur doesn't change too fast from one to the other. Then
  // only a stronger blur hides it.
  final slope = falloff > 0
      ? sigma *
          falloff /
          length *
          math.max(1, math.pow(_splitSigma / sigma, 1 - 1 / falloff))
      : 0.0;
  final weakest =
      _splitSigma * math.max(1, math.sqrt(1.25 * slope * (2 + slope)));
  if (weakest >= sigma) return 0;
  final split = length * (1 - math.pow(weakest / sigma, 1 / falloff));
  if (split <= from) return 0;
  final lines = _linesToRead(
    sigma: sigma,
    falloff: falloff,
    length: length,
    split: split,
    from: from,
  );
  return lines <= split - from ? split : 0;
}

/// How deep in [strip] the part of it begins that is in [readable].
double _depthOfStart(
  Rect strip,
  Rect readable,
  ProgressiveBlurDirection direction,
) =>
    switch (direction) {
      ProgressiveBlurDirection.topToBottom => readable.top - strip.top,
      ProgressiveBlurDirection.bottomToTop => strip.bottom - readable.bottom,
      ProgressiveBlurDirection.leftToRight => readable.left - strip.left,
      ProgressiveBlurDirection.rightToLeft => strip.right - readable.right,
    };

/// [needed], but larger, so that its size only changes in steps. It stays [within] what
/// there is.
Rect progressiveBlurOnGrid(
  Rect needed,
  Rect within,
  ProgressiveBlurDirection direction,
) {
  (double, double) grow(
    double low,
    double high,
    double min,
    double max,
    double step,
  ) {
    final size = math.min(((high - low) / step).ceil() * step, max - min);
    final end = math.min(low + size, max);
    return (end - size, end);
  }

  final (stepX, stepY) = direction.isVertical
      ? (_gridAcross, _gridAlong)
      : (_gridAlong, _gridAcross);
  final (left, right) =
      grow(needed.left, needed.right, within.left, within.right, stepX);
  final (top, bottom) =
      grow(needed.top, needed.bottom, within.top, within.bottom, stepY);
  return Rect.fromLTRB(left, top, right, bottom);
}

/// Where the passes of a strip run.
///
/// The engine runs every pass but the last one over the whole layer that the strip is
/// in. On a phone, that is millions of pixels for a strip of a few hundred rows. So the
/// strip gets a small layer of its own (`isOwn`). `rect` is where that layer is, and
/// `split` how long the strong part of the strip is.
///
/// [strip] is where the strip is, [visible] what the clips around it leave of it, and
/// [readable] the pixels that the blur may read. [page] is the layer that the strip is
/// painted into, or null if nobody knows how large that is. Then only a layer of its own is
/// safe, and without one, `rect` is empty.
({Rect rect, bool isOwn, double split}) progressiveBlurWorkArea({
  required Rect strip,
  required Rect visible,
  required Rect readable,
  required Rect? page,
  required double sigma,
  required double falloff,
  required ProgressiveBlurDirection direction,
  bool allowOwn = true,
}) {
  final length = _lengthOf(strip, direction);
  final from = _depthOfStart(strip, readable, direction);
  final split = _strongPart(
    sigma: sigma,
    falloff: falloff,
    length: length,
    from: from,
  );
  final shown = wholePixels(strip);

  if (allowOwn) {
    final limits = touchedPixels(visible);
    if (page == null) {
      // The layer starts out as a copy of what is under it. That has to have everything
      // that the first pass reads past the sharp edge.
      var last = _lastLine(
        sigma: sigma,
        falloff: falloff,
        length: length,
        from: from,
        end: length,
      );
      if (split > 0) {
        final lines = _linesToRead(
          sigma: sigma,
          falloff: falloff,
          length: length,
          split: split,
          from: from,
        );
        last = math.max(last, from + lines * _squeeze + 1.5 * _stride);
      }
      // One more line is for a strip that doesn't end on a whole pixel. The room is in
      // steps of six pixels, because an image can have a lower pixel ratio than the screen,
      // and then the layer should end on whole pixels as well.
      final room = (math.max(0, last + 1 - length) / 6).ceil() * 6;
      final whole = progressiveBlurSlice(
        shown,
        0,
        _lengthOf(shown, direction) + room,
        direction,
      );
      final needed = whole.intersect(limits);
      // If nothing of the strip is visible, any layer will do.
      return (rect: needed.isEmpty ? whole : needed, isOwn: true, split: split);
    }
    final needed = shown.intersect(limits);
    if (needed.isEmpty) return (rect: shown, isOwn: true, split: split);
    final rect = progressiveBlurOnGrid(
      needed,
      limits.intersect(page),
      direction,
    );
    // It saves the rest of the page in every pass but the last one. For that, the strip
    // has to be copied one more time. If it covers most of the page, that costs more.
    double area(Rect rect) => rect.width * rect.height;
    final passes = progressiveBlurPasses(sigma: sigma, split: split);
    if ((passes.length - 1) * (area(page) - area(rect)) > area(needed)) {
      return (rect: rect, isOwn: true, split: split);
    }
  }
  return (
    rect: page ?? Rect.zero,
    isOwn: false,
    split: page == null ? 0 : split,
  );
}

/// The uniforms for one pass of the blur, in the order `shaders/progressive_blur.frag`
/// declares them (float indices 2 to 35).
///
/// Everything is in pixels of the layer that the passes read, which should be
/// [layerSize]. The taps stay inside [box] and inside [corners]. [isLinear] says whether
/// a tap can read two pixels at once. [isFirst] is for the first pass of an image filter.
/// The ones after it get their input with a border around it.
List<double> progressiveBlurUniforms({
  required int pass,
  required Rect strip,
  required Size layerSize,
  required double sigma,
  required double falloff,
  required ProgressiveBlurDirection direction,
  required double split,
  bool isLinear = true,
  bool isFirst = true,
  Rect? box,
  RoundedClip corners = RoundedClip.none,
}) {
  final length = _lengthOf(strip, direction);
  final readable = box ?? Offset.zero & layerSize;
  final from = _depthOfStart(strip, readable, direction);
  final squeezed = switch (pass) {
    0 when split > 0 => _linesToRead(
        sigma: sigma,
        falloff: falloff,
        length: length,
        split: split,
        from: from,
      ),
    1 || 2 when split > 0 => _linesToShow(split, from),
    _ => 0,
  };

  // The part of the layer that the pass has to blur. One more pixel is for a strip that
  // doesn't begin or end on a whole pixel.
  final lines = progressiveBlurSlice(
    strip,
    -1,
    pass == 1 ? from + squeezed : length + 1,
    direction,
  );
  final work = direction.isVertical
      ? Rect.fromLTRB(lines.left - 1, lines.top, lines.right + 1, lines.bottom)
      : Rect.fromLTRB(lines.left, lines.top - 1, lines.right, lines.bottom + 1);

  return <double>[
    sigma,
    falloff,
    direction.index.toDouble(),
    pass.toDouble(),
    layerSize.width,
    layerSize.height,
    strip.left,
    strip.top,
    strip.width,
    strip.height,
    split,
    squeezed.toDouble(),
    isLinear ? 2 : 1,
    work.left,
    work.top,
    work.right,
    work.bottom,
    readable.left,
    readable.top,
    readable.right,
    readable.bottom,
    corners.rect.left,
    corners.rect.top,
    corners.rect.right,
    corners.rect.bottom,
    ...corners.zones,
    ...corners.exponents,
    isFirst ? 0 : 1,
  ];
}

/// A clip with rounded corners. The numbers in its lists are for the top left, top right,
/// bottom right and bottom left one, see [progressiveBlurCornerLame].
@immutable
final class RoundedClip {
  /// Creates a clip from the numbers that the shader works with.
  const RoundedClip(this.rect, this.zones, this.exponents);

  /// A clip to [rrect], where [rect] says which pixels its bounds are.
  factory RoundedClip.of(
    RRect rrect,
    Rect rect, {
    required bool isSuperellipse,
  }) {
    final scaled = rrect.scaleRadii();
    final scaleX = scaled.width > 0 ? rect.width / scaled.width : 0.0;
    final scaleY = scaled.height > 0 ? rect.height / scaled.height : 0.0;
    final corners = [
      for (final radius in [
        scaled.tlRadius,
        scaled.trRadius,
        scaled.brRadius,
        scaled.blRadius,
      ])
        progressiveBlurCornerLame(
          radius: math.max(radius.x * scaleX, radius.y * scaleY),
          halfShort: rect.shortestSide / 2,
          isSuperellipse: isSuperellipse,
        ),
    ];
    return RoundedClip(
      rect,
      [for (final (zone, _) in corners) zone],
      [for (final (_, exponent) in corners) exponent],
    );
  }

  /// No rounded corners.
  static const none = RoundedClip(Rect.zero, [0, 0, 0, 0], [2, 2, 2, 2]);

  /// The clip without its rounded corners.
  final Rect rect;

  /// How far each corner reaches along the edges.
  final List<double> zones;

  /// How much each corner bends. 2 is for a circle.
  final List<double> exponents;

  /// Whether any of the corners cuts off something.
  bool get isRounded => zones.any((zone) => zone > 0.5);

  /// The same clip in a layer that begins at [origin].
  RoundedClip relativeTo(Offset origin) => isRounded
      ? RoundedClip(rect.shift(-origin), zones, exponents)
      : RoundedClip.none;

  /// How deep corner number [i] cuts into the page along its diagonal.
  double _depthOf(int i) =>
      _cornerSum(rect, i) +
      (zones[i] <= 0.5
          ? 0
          : 2 * zones[i] * (1 - math.pow(0.5, 1 / exponents[i])));

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is RoundedClip &&
          rect == other.rect &&
          listEquals(zones, other.zones) &&
          listEquals(exponents, other.exponents);

  @override
  int get hashCode => Object.hash(
        rect,
        Object.hashAll(zones),
        Object.hashAll(exponents),
      );
}

/// The sum of the coordinates of corner number [i] of [rect], counted inwards.
double _cornerSum(Rect rect, int i) =>
    (i == 0 || i == 3 ? rect.left : -rect.right) +
    (i < 2 ? rect.top : -rect.bottom);

/// Computes the Lamé corner `(zone, exponent)` used by `shaders/progressive_blur.frag`
/// to bound separable blur taps inside a circular [RRect] (`isSuperellipse: false`) or
/// Flutter's [RSuperellipse] (`isSuperellipse: true`, matching `sdfSquircle` in
/// `shaders/sdf.glsl`).
(double zone, double exponent) progressiveBlurCornerLame({
  required double radius,
  required double halfShort,
  required bool isSuperellipse,
}) {
  if (radius <= 0.5 || halfShort <= 0.5) return (0.0, 2.0);
  final r = math.min(radius, halfShort);
  if (!isSuperellipse) return (r, 2.0);
  final zone = math.min(r * 1.528, halfShort);
  final base =
      (1.0 - 0.29289322 * (r / math.max(zone, 1e-4))).clamp(0.5, 0.9999);
  return (zone, -1.0 / (math.log(base) / math.ln2));
}

/// The rounded corners that all of [clips] leave together, inside of [bounds]. An inner
/// clip with a smaller radius must not hide a larger corner of an outer sheet (#619).
RoundedClip mergeRoundedClips(
  Rect bounds,
  List<RoundedClip> clips,
  ProgressiveBlurDirection direction,
) {
  if (clips.length < 2) return clips.firstOrNull ?? RoundedClip.none;

  // The clip that cuts deepest. If two of them cut equally deep, for example an
  // RSuperellipse and an RRect with the same radius, the one whose corner is wider.
  RoundedClip deepest(
    double Function(RoundedClip clip) depthOf,
    double Function(RoundedClip clip) zoneOf,
  ) {
    var best = clips.first;
    for (final clip in clips.skip(1)) {
      final more = depthOf(clip) - depthOf(best);
      if (more > 0.5 ||
          more.abs() <= 0.5 && zoneOf(clip) > zoneOf(best) + 0.5) {
        best = clip;
      }
    }
    return best;
  }

  final corners = [
    for (var i = 0; i < 4; i++)
      deepest((clip) => clip._depthOf(i), (clip) => clip.zones[i]),
  ];
  bool isOnBounds(int i) {
    final rect = corners[i].rect;
    bool isClose(double a, double b) => (a - b).abs() <= 0.5;
    return (i == 0 || i == 3
            ? isClose(rect.left, bounds.left)
            : isClose(rect.right, bounds.right)) &&
        (i < 2
            ? isClose(rect.top, bounds.top)
            : isClose(rect.bottom, bounds.bottom));
  }

  const all = [0, 1, 2, 3];
  if (all.every((i) => corners[i].zones[i] <= 0.5 || isOnBounds(i))) {
    return RoundedClip(
      bounds,
      [for (final i in all) corners[i].zones[i]],
      [for (final i in all) corners[i].exponents[i]],
    );
  }

  // When a winning corner sits slightly outside the intersected rect (e.g. an
  // outer r=38 sheet wrapping an inner 4 pt-inset r=8 card), select the single
  // clip whose strong-edge corner protrudes farthest into [bounds] and retain
  // its true corner anchor rect while [bounds] clamps the straight edges.
  final (a, b) = switch (direction) {
    ProgressiveBlurDirection.topToBottom => (0, 1),
    ProgressiveBlurDirection.bottomToTop => (3, 2),
    ProgressiveBlurDirection.leftToRight => (0, 3),
    ProgressiveBlurDirection.rightToLeft => (1, 2),
  };
  return deepest(
    (clip) => math.max(
      clip._depthOf(a) - _cornerSum(bounds, a),
      clip._depthOf(b) - _cornerSum(bounds, b),
    ),
    (clip) => math.max(clip.zones[a], clip.zones[b]),
  );
}
