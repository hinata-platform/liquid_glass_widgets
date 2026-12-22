import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

import '../../types/progressive_blur_direction.dart';

// The numbers behind the shader of ProgressiveBlur, shaders/progressive_blur.frag. They
// don't need a GPU, so tests can check them on every backend.
//
// Everything is in device pixels, and depths count from the strong edge of a strip:
//
//   strong edge                                     sharp edge                  end
//   |<------------------- strip ------------------->|<---------- room ---------->|
//   |<------ two passes ----->|<----- one pass ---->|  lines past the split,     |
//                           split                      stored a second time
//
// Along the gradient, the blur takes two passes where it is strong. The second one reads
// every 12th line of what the first one left. Past the split, the first pass does a whole
// blur, so what the second one reads there is stored a second time, past the sharp edge.

/// How far a gaussian reads, in sigma. The shader has the same number.
const double _reach = 3;

/// How many lines apart the ones are that the second pass along the gradient reads. The
/// shader has the same number.
const double _stride = 12;

/// How far the first pass along the gradient reads if there is a second one.
const double _splineReach = 1.5 * _stride;

/// The sigma at the split. One pass along the gradient is enough for a weaker blur.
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

bool _isVertical(ProgressiveBlurDirection direction) =>
    direction == ProgressiveBlurDirection.topToBottom ||
    direction == ProgressiveBlurDirection.bottomToTop;

/// The size of [rect] along the gradient.
double _lengthOf(Rect rect, ProgressiveBlurDirection direction) =>
    _isVertical(direction) ? rect.height : rect.width;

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

/// How far away from its place the first pass stores a line: just far enough for the
/// first one to end up past the sharp edge, where nothing is ever shown.
double _storedOffset(double length, double split) =>
    (length - split).ceilToDouble() + 2;

/// The last line that the passes along the gradient read.
double _lastLine({
  required double sigma,
  required double falloff,
  required double length,
  required double split,
}) {
  final reach = _reach * sigma;
  // It is read from one of the two ends.
  var line = math.max(
    reach,
    split > 0 ? split + _reach * _splitSigma : length,
  );
  // With a gamma below 1, the blur stays strong until close to the sharp edge. Then it can
  // also be read from in between, where this much of the strip is left.
  if (falloff < 1 && reach * falloff < length) {
    final left = math.pow(reach * falloff / length, 1 / (1 - falloff));
    line = math.max(
      line,
      length * (1 - left) + reach * math.pow(left, falloff),
    );
  }
  // The second pass reads up to one step further than the gaussian. Without it, two
  // lines are for a strip that doesn't end on a whole pixel.
  return line + (split > 0 ? _stride : 2);
}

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

  final (stepX, stepY) = _isVertical(direction)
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
/// `split` where the blur along the gradient changes from two passes to one. Without
/// room past the sharp edge, one pass has to do for all of it (`split` is 0). That reads
/// more pixels for the same result.
///
/// [strip] is where the strip is, and [visible] what the clips around it leave of it.
/// [page] is the layer that the strip is painted into, or null if nobody knows how large
/// that is. Then only a layer of its own is safe, and without one, `rect` is empty.
({Rect rect, bool isOwn, double split}) progressiveBlurWorkArea({
  required Rect strip,
  required Rect visible,
  required Rect? page,
  required double sigma,
  required double falloff,
  required ProgressiveBlurDirection direction,
  bool allowOwn = true,
}) {
  final length = _lengthOf(strip, direction);
  // For a bit more than that sigma, a second pass wouldn't be worth it.
  final split = sigma > 2 * _splitSigma
      ? length * math.max(0, 1 - math.pow(_splitSigma / sigma, 1 / falloff))
      : 0.0;

  final shown = wholePixels(strip);
  final shownLength = _lengthOf(shown, direction);
  Rect withRoom(double split) {
    var lines = _lastLine(
      sigma: sigma,
      falloff: falloff,
      length: length,
      split: split,
    );
    if (split > 0) {
      lines += math.max(_storedOffset(length, split) + 2, _splineReach);
    }
    // In steps of six pixels, because an image can have a lower pixel ratio than the
    // screen, and then the layer should end on whole pixels as well.
    final room = (math.max(0, lines - length) / 6).ceil() * 6;
    return progressiveBlurSlice(shown, 0, shownLength + room, direction);
  }

  final whole = withRoom(split);
  // Whether [limits] leave the side past the sharp edge alone.
  bool leavesRoom(Rect limits) {
    final all = limits.expandToInclude(shown);
    return _isVertical(direction)
        ? all.top <= whole.top && all.bottom >= whole.bottom
        : all.left <= whole.left && all.right >= whole.right;
  }

  if (allowOwn) {
    final limits = touchedPixels(visible);
    final fits = leavesRoom(limits);
    final needed = (fits ? whole : withRoom(0)).intersect(limits);
    if (needed.isEmpty) {
      // Nothing of the strip is visible, so any layer will do.
      return (rect: whole, isOwn: true, split: split);
    }
    if (page == null) {
      return (rect: needed, isOwn: true, split: fits ? split : 0);
    }
    final rect = progressiveBlurOnGrid(
      needed,
      limits.intersect(page),
      direction,
    );
    // It saves the rest of the page in every pass but the last one. For that, the strip
    // has to be copied one more time. If it covers most of the page, that costs more.
    double area(Rect rect) => rect.width * rect.height;
    final passes = progressiveBlurPasses(sigma: sigma, split: fits ? split : 0);
    if ((passes.length - 1) * (area(page) - area(rect)) >
        area(shown.intersect(rect))) {
      return (rect: rect, isOwn: true, split: fits ? split : 0);
    }
  }
  return (
    rect: page ?? Rect.zero,
    isOwn: false,
    split: page != null && leavesRoom(page) ? split : 0,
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
  final stored = _storedOffset(length, split);

  // The part of the layer that the pass has to blur. One more pixel is for a strip that
  // doesn't begin or end on a whole pixel.
  final lines = progressiveBlurSlice(
    strip,
    -1,
    switch (pass) {
      0 when split > 0 => stored +
          _lastLine(
            sigma: sigma,
            falloff: falloff,
            length: length,
            split: split,
          ),
      1 => split,
      _ => length + 1,
    },
    direction,
  );
  final work = _isVertical(direction)
      ? Rect.fromLTRB(lines.left - 1, lines.top, lines.right + 1, lines.bottom)
      : Rect.fromLTRB(lines.left, lines.top - 1, lines.right, lines.bottom + 1);
  final readable = box ?? Offset.zero & layerSize;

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
    stored,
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
