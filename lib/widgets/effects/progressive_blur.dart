import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../../src/engine/rendering/liquid_glass_render_object.dart'
    show
        LiquidGlassRenderObject,
        findEnclosingBackdropPassRect,
        findEnclosingImageFilterTransform,
        isBackdropPassBoundary;
import '../../src/engine/liquid_glass.dart' show RenderLiquidGlass;
import '../../src/engine/shader_image_filter.dart';

/// The edge a [ProgressiveBlur] is *strongest* at; it eases to perfectly sharp
/// at the opposite edge. Named after the direction the blur travels — e.g.
/// [topToBottom] is heavy at the top and dissolves downward (the classic
/// app-bar / status-bar look), [bottomToTop] is heavy at the bottom (e.g. a
/// bottom bar or a fade above a docked toolbar).
enum ProgressiveBlurDirection {
  /// Strong at the top edge, sharp at the bottom.
  topToBottom,

  /// Strong at the bottom edge, sharp at the top.
  bottomToTop,

  /// Strong at the left edge, sharp at the right.
  leftToRight,

  /// Strong at the right edge, sharp at the left.
  rightToLeft;

  /// The `uDirection` uniform value the shader expects (0 top, 1 bottom, 2 left,
  /// 3 right = where the blur is strongest).
  double get _uniform => index.toDouble();

  bool get _isVertical => this == topToBottom || this == bottomToTop;
}

/// A *progressive* (graduated) backdrop blur — the Signal / iOS-26 header look:
/// a clean gaussian frost that is strongest at one edge and eases to perfectly
/// sharp at the opposite edge. Stack it behind a translucent app bar so content
/// dissolves beneath it instead of ending on a hard cut-off.
///
/// This is the graduated-blur primitive the rest of the library does not
/// provide (glass surfaces apply a *uniform* blur). It is self-contained — it
/// needs no [LiquidGlassLayer] or glass ancestor — so it can back any bar.
///
/// ## How it works — a separable gaussian that samples the backdrop
///
/// The naive "blur then fade with a ShaderMask" recipe does NOT work: a
/// [BackdropFilter]'s captured backdrop is not included in an ancestor
/// [ShaderMask]'s layer on Impeller, so the mask reveals nothing and iOS shows
/// no blur at all. Instead this uses [ui.ImageFilter.shader]: a fragment shader
/// runs as the [ui.ImageFilter] of a [BackdropFilter], so the engine binds the
/// captured backdrop to the shader's sampler — sampling it reliably on every
/// backend. `shaders/progressive_blur.frag` blurs that backdrop with a gaussian
/// whose sigma follows the gradient, normalised over the widget's own
/// device-pixel rectangle. It runs up to four times, twice along the gradient
/// and then twice across it, composed into one image filter. The result is the
/// exact gaussian at full resolution, so it neither ripples nor shimmers when
/// the content moves.
///
/// Drive [maxSigma] from a scroll offset to fade the blur in/out (0 → sharp).
///
/// ```dart
/// Stack(
///   children: [
///     const Positioned(top: 0, left: 0, right: 0, height: 96,
///       child: ProgressiveBlur(maxSigma: 20)),
///     // ... your translucent app bar on top ...
///   ],
/// )
/// ```
///
/// Call [preload] once from `main()` (after the binding is initialised) to
/// pre-compile the shader so the first bar paint already has it.
class ProgressiveBlur extends StatefulWidget {
  /// Creates a new [ProgressiveBlur].
  const ProgressiveBlur({
    super.key,
    this.maxSigma = 18,
    this.direction = ProgressiveBlurDirection.topToBottom,
    this.falloff = 1.2,
    this.backdropKey,
  });

  /// Blur sigma (logical px) at the strong edge. 0 ⇒ no blur (passthrough).
  /// Optional — defaults to a moderate 18.
  final double maxSigma;

  /// Which edge the blur is strongest at (it eases to sharp at the opposite
  /// edge). Defaults to [ProgressiveBlurDirection.topToBottom].
  final ProgressiveBlurDirection direction;

  /// Gradient gamma. >1 keeps the blur strong across the strong edge then eases
  /// to sharp near the opposite edge.
  final double falloff;

  /// Optional [BackdropKey] allowing multiple non-overlapping [ProgressiveBlur]
  /// strips (e.g. top and bottom scroll edge blurs) to share a single backdrop
  /// copy on Impeller.
  final BackdropKey? backdropKey;

  /// Whether a strip may get a small layer of its own, see
  /// [progressiveBlurLayer]. Tests and benchmarks turn it off to compare.
  @visibleForTesting
  static bool debugOwnLayer = true;

  // ── Shader program: compiled once, process-wide ───────────────────────────
  static ui.FragmentProgram? _program;
  static Future<void>? _loading;

  /// Whether the progressive blur shader program is currently cached.
  @visibleForTesting
  static bool get isCachedForTesting => _program != null;

  /// Resets static shader state for testing.
  @visibleForTesting
  static void resetForTesting() {
    _program = null;
    _loading = null;
  }

  /// Pre-compiles the blur shader so the first bar paint already has it. Safe to
  /// call repeatedly (compiled once). Call from `main()` after the binding is
  /// initialized. Never throws — on failure the widget falls back to a uniform
  /// blur.
  static Future<void> preload() {
    if (_program != null) return Future<void>.value();
    if (_loading case final pending?) return pending;
    final load = _load();
    _loading = load;
    load.whenComplete(() {
      if (identical(_loading, load)) _loading = null;
    });
    return load;
  }

  static Future<void> _load() async {
    // Package-qualified asset path (this shader ships with the package); the
    // bare path is the fallback for unit tests where the package prefix may not
    // resolve.
    const path = 'packages/liquid_glass_widgets/shaders/progressive_blur.frag';
    const testPath = 'shaders/progressive_blur.frag';
    try {
      _program = await _loadProgram(path, testPath);
    } catch (e) {
      // Graceful degradation: the widget falls back to a uniform blur. (Also the
      // path taken in unit tests, where compiled shaders aren't bundled.)
      debugPrint(
        'progressive_blur.frag load failed, using uniform-blur fallback: $e',
      );
      return;
    }
  }

  static Future<ui.FragmentProgram> _loadProgram(
    String path,
    String testPath,
  ) async {
    try {
      return await ui.FragmentProgram.fromAsset(path);
    } catch (_) {
      return ui.FragmentProgram.fromAsset(testPath);
    }
  }

  @override
  State<ProgressiveBlur> createState() => _ProgressiveBlurState();
}

class _ProgressiveBlurState extends State<ProgressiveBlur> {
  // An instance of the program for each pass, and one that only copies.
  List<ui.FragmentShader>? _shaders;

  @override
  void initState() {
    super.initState();
    if (!ui.ImageFilter.isShaderFilterSupported) return;
    _makeShaders();
    if (_shaders == null) {
      // Not pre-compiled yet — load, then rebuild with the shaders.
      ProgressiveBlur.preload().then((_) {
        if (mounted && ProgressiveBlur._program != null) {
          setState(_makeShaders);
        }
      });
    }
  }

  void _makeShaders() {
    final p = ProgressiveBlur._program;
    if (p != null && _shaders == null) {
      // coverage:ignore-start
      _shaders = [
        for (var i = 0; i <= _kCopy; i++) p.fragmentShader(),
      ];
      // coverage:ignore-end
    }
  }

  @override
  void dispose() {
    _shaders?.forEach((shader) => shader.dispose()); // coverage:ignore-line
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.maxSigma <= 0) return const SizedBox.expand();

    final shaders = _shaders;
    // Fallback — the shaders aren't ready yet, or the backend can't run shader
    // filters (Skia / web: isShaderFilterSupported == false). A single uniform
    // backdrop blur is a cheap stand-in; the translucent scrim above the bar
    // hides the harder bottom edge. Web/desktop have the headroom for it.
    if (shaders == null || !ui.ImageFilter.isShaderFilterSupported) {
      return ClipRect(
        child: BackdropFilter(
          backdropGroupKey: widget.backdropKey,
          // Replace, as on the shader path; see _RenderProgressiveBlur.paint.
          blendMode: BlendMode.src,
          filter: ui.ImageFilter.blur(
            sigmaX: widget.maxSigma * 0.6,
            sigmaY: widget.maxSigma * 0.6,
          ),
          child: const SizedBox.expand(),
        ),
      );
    }

    // The shader needs this widget's own device-pixel rectangle to normalise
    // the gradient over, and what it writes has to be clipped to that rectangle
    // (#278). Both are only known at PAINT time; see [_RenderProgressiveBlur].
    //
    // coverage:ignore-start
    // Requires a compiled FragmentProgram; the headless test VM never provides
    // one. The fallback path above is tested.
    return _ProgressiveBlurLayer(
      shaders: shaders,
      maxSigma: widget.maxSigma,
      falloff: widget.falloff,
      direction: widget.direction,
      devicePixelRatio: MediaQuery.devicePixelRatioOf(context),
      backdropKey: widget.backdropKey,
    );
    // coverage:ignore-end
  }
}

/// The number of the shader instance that copies its input. The ones before it
/// are for the four passes of the blur: twice along the gradient, and then twice
/// across it.
const int _kCopy = 4;

/// How far a gaussian reads, in sigma. The shader has the same number.
const double _kReach = 3;

/// The steps, in device pixels, that the second pass along the gradient takes.
/// The shader has the same number.
const double _kStridePx = 12;

/// The sigma, in device pixels, from which on the blur along the gradient is
/// split into two passes.
const double _kSplitSigmaPx = 14;

/// The sigma, in device pixels, from which on the blur across the gradient is
/// split into two passes.
const double _kSplitSigmaAcrossPx = 7.5;

/// Inward margin (device px) on clip edges, so that anti-aliased boundary texels
/// and bilinear filter taps never pull exterior backdrop colours (e.g. a modal
/// barrier scrim or sheet drop shadow) inside.
const double _kEdgeAaInsetPx = 1.5;

/// The passes that a blur needs, in the order they run. Along the gradient, a
/// second one is only needed if the blur is split at all.
@visibleForTesting
List<int> progressiveBlurPasses({
  required double sigma,
  required double split,
}) =>
    [0, if (split > 0) 1, 2, if (sigma >= _kSplitSigmaAcrossPx) 3];

/// How far away from its place the first pass along the gradient stores the lines
/// that it blurs a second way: just past the sharp edge of the strip, where nothing
/// is ever shown.
double _storedOffset(double length, double split) =>
    (length - split).ceilToDouble() + 2;

/// The furthest line, counted from the strong edge, that the passes along the
/// gradient read.
double _furthestLine({
  required double sigma,
  required double falloff,
  required double length,
  required double split,
}) {
  // That is what a pixel at one of the two ends reads, unless the blur stays strong
  // until close to the sharp edge.
  var line = math.max(
    _kReach * sigma,
    split > 0 ? split + _kReach * _kSplitSigmaPx : length,
  );
  if (falloff < 1) {
    line = math.max(line, length + _kReach * sigma * (1 - falloff));
  }
  return line + (split > 0 ? _kStridePx : 2);
}

/// Where the passes of a strip run, all in device pixels of the page.
///
/// The engine runs every pass over the whole layer that the strip is in. On a phone,
/// that is millions of pixels for a strip of a few hundred rows. So the strip gets a
/// small layer of its own, which starts out as a copy of what is under it (`isOwn`).
/// `rect` is where that layer is.
///
/// Up to `split`, counted from the strong edge, the blur along the gradient takes two
/// passes. The first one also stores some lines past the sharp edge of the strip, so
/// the layer reaches a bit further there. Where something cuts it short, one pass has
/// to do, which reads more pixels for the same result.
///
/// [strip] is where the strip is, and [visible] what the clips around it leave of the
/// page. [page] is the layer that the strip is painted into, or null if its size isn't
/// known. Then `rect` is empty for a strip without a layer of its own.
@visibleForTesting
({Rect rect, bool isOwn, double split}) progressiveBlurLayer({
  required Rect strip,
  required Rect visible,
  required Rect? page,
  required double sigma,
  required double falloff,
  required ProgressiveBlurDirection direction,
  bool allowOwn = true,
}) {
  final length = direction._isVertical ? strip.height : strip.width;
  final split = sigma > 2 * _kSplitSigmaPx
      ? length * math.max(0, 1 - math.pow(_kSplitSigmaPx / sigma, 1 / falloff))
      : 0.0;

  // The strip, and past its sharp edge what the passes need there.
  Rect withRoom(double split) {
    var lines = _furthestLine(
      sigma: sigma,
      falloff: falloff,
      length: length,
      split: split,
    );
    if (split > 0) {
      lines += math.max(_storedOffset(length, split) + 2, 1.5 * _kStridePx);
    }
    final room = math.max(0, lines - length).ceilToDouble();
    final shown = _wholePixels(strip);
    return switch (direction) {
      ProgressiveBlurDirection.topToBottom =>
        Rect.fromLTRB(shown.left, shown.top, shown.right, shown.bottom + room),
      ProgressiveBlurDirection.bottomToTop =>
        Rect.fromLTRB(shown.left, shown.top - room, shown.right, shown.bottom),
      ProgressiveBlurDirection.leftToRight =>
        Rect.fromLTRB(shown.left, shown.top, shown.right + room, shown.bottom),
      ProgressiveBlurDirection.rightToLeft =>
        Rect.fromLTRB(shown.left - room, shown.top, shown.right, shown.bottom),
    };
  }

  final whole = withRoom(split);
  // Whether [limits] leave the side past the sharp edge alone.
  bool hasRoom(Rect limits) => switch (direction) {
        ProgressiveBlurDirection.topToBottom => limits.bottom >= whole.bottom,
        ProgressiveBlurDirection.bottomToTop => limits.top <= whole.top,
        ProgressiveBlurDirection.leftToRight => limits.right >= whole.right,
        ProgressiveBlurDirection.rightToLeft => limits.left <= whole.left,
      };

  if (allowOwn) {
    final limits = Rect.fromLTRB(
      (visible.left + 0.01).floorToDouble(),
      (visible.top + 0.01).floorToDouble(),
      (visible.right - 0.01).ceilToDouble(),
      (visible.bottom - 0.01).ceilToDouble(),
    );
    final fits = hasRoom(limits);
    final rect = (fits ? whole : withRoom(0)).intersect(limits);
    if (rect.isEmpty) {
      // Nothing of the strip is visible, so any layer will do.
      return (rect: whole, isOwn: true, split: split);
    }
    // A copy of most of the page would cost more than it saves.
    if (page == null ||
        rect.width * rect.height < 0.5 * page.width * page.height) {
      return (rect: rect, isOwn: true, split: fits ? split : 0);
    }
  }
  return (
    rect: page ?? Rect.zero,
    isOwn: false,
    split: page != null && hasRoom(page) ? split : 0,
  );
}

/// The pixels that a clip to [rect] leaves. The engine rounds clips without
/// anti-aliasing the same way.
Rect _wholePixels(Rect rect) => Rect.fromLTRB(
      rect.left.roundToDouble(),
      rect.top.roundToDouble(),
      rect.right.roundToDouble(),
      rect.bottom.roundToDouble(),
    );

/// Computes the Lamé corner `(zonePx, exponent)` used by
/// `shaders/progressive_blur.frag` to bound separable blur taps inside a
/// circular [RRect] (`isSuperellipse: false`) or Flutter's [RSuperellipse]
/// (`isSuperellipse: true`, matching `sdfSquircle` in `shaders/sdf.glsl`).
@visibleForTesting
(double zonePx, double exponent) progressiveBlurCornerLame({
  required double radiusPx,
  required double halfShortPx,
  required bool isSuperellipse,
}) {
  if (radiusPx <= 0.5 || halfShortPx <= 0.5) return (0.0, 2.0);
  final r = math.min(radiusPx, halfShortPx);
  if (!isSuperellipse) return (r, 2.0);
  final zone = math.min(r * 1.528, halfShortPx);
  final base =
      (1.0 - 0.29289322 * (r / math.max(zone, 1e-4))).clamp(0.5, 0.9999);
  final n = -1.0 / (math.log(base) / math.ln2);
  return (zone, n);
}

/// The 33 float uniforms for one pass of the blur, in the order
/// `shaders/progressive_blur.frag` declares them (float indices 2–34).
///
/// Everything is in device pixels of the layer that the passes work on (see
/// [progressiveBlurLayer]), which should be [layer] in size. The taps stay inside
/// [box], and inside the rounded [cornerRect] with its corners in the order top
/// left, top right, bottom right, bottom left. [linear] says whether a tap can read
/// two pixels at once.
///
/// Pure, and public to tests, because the defect this replaced was a hard-coded
/// zero in the middle of a widget build — which no test could see: the shader
/// path needs a compiled [ui.FragmentProgram], and a headless VM never provides
/// one. The arithmetic can at least be pinned.
@visibleForTesting
List<double> progressiveBlurUniforms({
  required int pass,
  required Rect strip,
  required Size layer,
  required double sigma,
  required double falloff,
  required ProgressiveBlurDirection direction,
  required double split,
  bool linear = true,
  Rect? box,
  Rect cornerRect = Rect.zero,
  List<double> cornerZones = const [0, 0, 0, 0],
  List<double> cornerExponents = const [2, 2, 2, 2],
}) {
  final length = direction._isVertical ? strip.height : strip.width;
  final stored = _storedOffset(length, split);

  // The part of the layer that the pass has to blur, counted from the strong edge.
  // One more pixel is for a strip that doesn't begin or end on a whole pixel.
  final to = switch (pass) {
    0 when split > 0 => stored +
        _furthestLine(
          sigma: sigma,
          falloff: falloff,
          length: length,
          split: split,
        ),
    1 => split,
    _ => length + 1,
  };
  final around = strip.inflate(1);
  final work = switch (direction) {
    ProgressiveBlurDirection.topToBottom =>
      Rect.fromLTRB(around.left, around.top, around.right, strip.top + to),
    ProgressiveBlurDirection.bottomToTop => Rect.fromLTRB(
        around.left, strip.bottom - to, around.right, around.bottom),
    ProgressiveBlurDirection.leftToRight =>
      Rect.fromLTRB(around.left, around.top, strip.left + to, around.bottom),
    ProgressiveBlurDirection.rightToLeft =>
      Rect.fromLTRB(strip.right - to, around.top, around.right, around.bottom),
  };
  final readable = box ?? Offset.zero & layer;

  return <double>[
    sigma,
    falloff,
    direction._uniform,
    pass.toDouble(),
    layer.width,
    layer.height,
    strip.left,
    strip.top,
    strip.width,
    strip.height,
    split,
    stored,
    linear ? 2 : 1,
    work.left,
    work.top,
    work.right,
    work.bottom,
    readable.left,
    readable.top,
    readable.right,
    readable.bottom,
    cornerRect.left,
    cornerRect.top,
    cornerRect.right,
    cornerRect.bottom,
    ...cornerZones,
    ...cornerExponents,
  ];
}

// Everything below is reachable only with a compiled FragmentProgram, which a
// headless VM never provides — so it cannot be exercised by a plain
// `flutter test` (only with `--enable-impeller`), and the maths is factored into
// the functions above so that the part which CAN be tested everywhere, is.
// coverage:ignore-start

/// What the taps may read: an enclosing clip with its rounded corners, in device
/// pixels.
@immutable
final class _SamplingClipPx {
  const _SamplingClipPx({
    required this.bounds,
    required this.cornerRect,
    required this.zoneTL,
    required this.zoneTR,
    required this.zoneBR,
    required this.zoneBL,
    required this.expTL,
    required this.expTR,
    required this.expBR,
    required this.expBL,
  });

  final Rect bounds;
  final Rect cornerRect;
  final double zoneTL;
  final double zoneTR;
  final double zoneBR;
  final double zoneBL;
  final double expTL;
  final double expTR;
  final double expBR;
  final double expBL;

  bool get isRounded =>
      zoneTL > 0.5 || zoneTR > 0.5 || zoneBR > 0.5 || zoneBL > 0.5;

  _SamplingClipPx copyWith({required Rect bounds, required Rect cornerRect}) =>
      _SamplingClipPx(
        bounds: bounds,
        cornerRect: cornerRect,
        zoneTL: zoneTL,
        zoneTR: zoneTR,
        zoneBR: zoneBR,
        zoneBL: zoneBL,
        expTL: expTL,
        expTR: expTR,
        expBR: expBR,
        expBL: expBL,
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _SamplingClipPx &&
          bounds == other.bounds &&
          cornerRect == other.cornerRect &&
          zoneTL == other.zoneTL &&
          zoneTR == other.zoneTR &&
          zoneBR == other.zoneBR &&
          zoneBL == other.zoneBL &&
          expTL == other.expTL &&
          expTR == other.expTR &&
          expBR == other.expBR &&
          expBL == other.expBL;

  @override
  int get hashCode => Object.hash(
        bounds,
        cornerRect,
        zoneTL,
        zoneTR,
        zoneBR,
        zoneBL,
        expTL,
        expTR,
        expBR,
        expBL,
      );
}

typedef _RoundedClipCandidate = ({
  Rect rect,
  double zTL,
  double zTR,
  double zBR,
  double zBL,
  double eTL,
  double eTR,
  double eBR,
  double eBL,
});

/// Signed inward 45° diagonal cut of a Lamé corner `(z, n)` along one axis.
double _lameDiagCut(double zonePx, double exp) =>
    zonePx <= 0.5 ? 0.0 : zonePx * (1.0 - math.pow(0.5, 1.0 / exp));

/// Returns `true` when candidate `(score, zone)` cuts strictly deeper into the
/// interior than `(bestScore, bestZone)` (tie-breaking equal diagonal cuts —
/// e.g. an `RSuperellipse(r)` over a circular `RRect(r)` — by wider shoulder
/// `zone`).
bool _cornerCutsDeeper(
  double score,
  double zone,
  double bestScore,
  double bestZone,
) {
  if (score > bestScore + 0.5) return true;
  if ((score - bestScore).abs() <= 0.5 && zone > bestZone + 0.5) return true;
  return false;
}

/// Resolves the effective rounded clip contour from 2+ nested rounded clip
/// ancestors so an inner smaller-radius clip cannot mask a larger outer sheet
/// corner (#619).
_SamplingClipPx _mergeNestedRoundedClips({
  required Rect bounds,
  required List<_RoundedClipCandidate> clips,
  required ProgressiveBlurDirection direction,
}) {
  _RoundedClipCandidate pickCorner(
    double Function(_RoundedClipCandidate c) scoreOf,
    double Function(_RoundedClipCandidate c) zoneOf,
  ) {
    var best = clips.first;
    var bestScore = scoreOf(best);
    var bestZone = zoneOf(best);
    for (var i = 1; i < clips.length; i++) {
      final cand = clips[i];
      final s = scoreOf(cand);
      final z = zoneOf(cand);
      if (_cornerCutsDeeper(s, z, bestScore, bestZone)) {
        best = cand;
        bestScore = s;
        bestZone = z;
      }
    }
    return best;
  }

  double tlScore(_RoundedClipCandidate c) =>
      c.rect.left + c.rect.top + 2.0 * _lameDiagCut(c.zTL, c.eTL);
  double trScore(_RoundedClipCandidate c) =>
      -c.rect.right + c.rect.top + 2.0 * _lameDiagCut(c.zTR, c.eTR);
  double brScore(_RoundedClipCandidate c) =>
      -c.rect.right - c.rect.bottom + 2.0 * _lameDiagCut(c.zBR, c.eBR);
  double blScore(_RoundedClipCandidate c) =>
      c.rect.left - c.rect.bottom + 2.0 * _lameDiagCut(c.zBL, c.eBL);

  final wTL = pickCorner(tlScore, (c) => c.zTL);
  final wTR = pickCorner(trScore, (c) => c.zTR);
  final wBR = pickCorner(brScore, (c) => c.zBR);
  final wBL = pickCorner(blScore, (c) => c.zBL);

  bool aligned(double a, double b) => (a - b).abs() <= 0.5;
  final allOnBounds = (wTL.zTL <= 0.5 ||
          (aligned(wTL.rect.left, bounds.left) &&
              aligned(wTL.rect.top, bounds.top))) &&
      (wTR.zTR <= 0.5 ||
          (aligned(wTR.rect.right, bounds.right) &&
              aligned(wTR.rect.top, bounds.top))) &&
      (wBR.zBR <= 0.5 ||
          (aligned(wBR.rect.right, bounds.right) &&
              aligned(wBR.rect.bottom, bounds.bottom))) &&
      (wBL.zBL <= 0.5 ||
          (aligned(wBL.rect.left, bounds.left) &&
              aligned(wBL.rect.bottom, bounds.bottom)));

  if (allOnBounds) {
    return _SamplingClipPx(
      bounds: bounds,
      cornerRect: bounds,
      zoneTL: wTL.zTL,
      zoneTR: wTR.zTR,
      zoneBR: wBR.zBR,
      zoneBL: wBL.zBL,
      expTL: wTL.eTL,
      expTR: wTR.eTR,
      expBR: wBR.eBR,
      expBL: wBL.eBL,
    );
  }

  // When a winning corner sits slightly outside the intersected rect (e.g. an
  // outer r=38 sheet wrapping an inner 4 pt-inset r=8 card), select the single
  // clip whose strong-edge corner protrudes farthest into [bounds] and retain
  // its true corner anchor rect while [bounds] clamps the straight edges.
  double strongExcess(_RoundedClipCandidate c) => switch (direction) {
        ProgressiveBlurDirection.topToBottom => math.max(
            tlScore(c) - (bounds.left + bounds.top),
            trScore(c) - (-bounds.right + bounds.top),
          ),
        ProgressiveBlurDirection.bottomToTop => math.max(
            blScore(c) - (bounds.left - bounds.bottom),
            brScore(c) - (-bounds.right - bounds.bottom),
          ),
        ProgressiveBlurDirection.leftToRight => math.max(
            tlScore(c) - (bounds.left + bounds.top),
            blScore(c) - (bounds.left - bounds.bottom),
          ),
        ProgressiveBlurDirection.rightToLeft => math.max(
            trScore(c) - (-bounds.right + bounds.top),
            brScore(c) - (-bounds.right - bounds.bottom),
          ),
      };
  double strongZone(_RoundedClipCandidate c) => switch (direction) {
        ProgressiveBlurDirection.topToBottom => math.max(c.zTL, c.zTR),
        ProgressiveBlurDirection.bottomToTop => math.max(c.zBL, c.zBR),
        ProgressiveBlurDirection.leftToRight => math.max(c.zTL, c.zBL),
        ProgressiveBlurDirection.rightToLeft => math.max(c.zTR, c.zBR),
      };

  final primary = pickCorner(strongExcess, strongZone);
  return _SamplingClipPx(
    bounds: bounds,
    cornerRect: primary.rect,
    zoneTL: primary.zTL,
    zoneTR: primary.zTR,
    zoneBR: primary.zBR,
    zoneBL: primary.zBL,
    expTL: primary.eTL,
    expTR: primary.eTR,
    expBR: primary.eBR,
    expBL: primary.eBL,
  );
}

/// Where a strip is, as far as its shaders and clips are concerned.
@immutable
final class _Placement {
  const _Placement({
    required this.isOwn,
    required this.layer,
    required this.strip,
    required this.reads,
    required this.sigma,
    required this.split,
    required this.layerClip,
    required this.stripClip,
  });

  /// Whether the passes work on a small layer of the strip's own.
  final bool isOwn;

  /// The size of the layer that the passes work on, and in its device pixels, the
  /// strip and what the taps may read.
  final Size layer;
  final Rect strip;
  final _SamplingClipPx reads;
  final double sigma;
  final double split;

  /// The clips around the strip's own layer and around the strip, in the strip's
  /// own logical pixels.
  final Rect layerClip;
  final Rect stripClip;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _Placement &&
          isOwn == other.isOwn &&
          layer == other.layer &&
          strip == other.strip &&
          reads == other.reads &&
          sigma == other.sigma &&
          split == other.split &&
          layerClip == other.layerClip &&
          stripClip == other.stripClip;

  @override
  int get hashCode => Object.hash(
        isOwn,
        layer,
        strip,
        reads,
        sigma,
        split,
        layerClip,
        stripClip,
      );
}

/// Applies the passes of the shader as a backdrop filter.
///
/// A render object rather than a [BackdropFilter] under a [LayoutBuilder]
/// because the region rectangle is only knowable — and only stays current —
/// while the frame is composited, see [_StripLayer]. Dropping the
/// [LayoutBuilder] also lets a [ProgressiveBlur] sit under a parent that asks
/// for intrinsic dimensions, which LayoutBuilder refuses to answer.
class _ProgressiveBlurLayer extends LeafRenderObjectWidget {
  const _ProgressiveBlurLayer({
    required this.shaders,
    required this.maxSigma,
    required this.falloff,
    required this.direction,
    required this.devicePixelRatio,
    this.backdropKey,
  });

  final List<ui.FragmentShader> shaders;
  final double maxSigma;
  final double falloff;
  final ProgressiveBlurDirection direction;
  final double devicePixelRatio;
  final BackdropKey? backdropKey;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderProgressiveBlur(
        shaders: shaders,
        maxSigma: maxSigma,
        falloff: falloff,
        direction: direction,
        devicePixelRatio: devicePixelRatio,
        backdropKey: backdropKey,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderProgressiveBlur renderObject,
  ) =>
      renderObject.update(
        shaders: shaders,
        maxSigma: maxSigma,
        falloff: falloff,
        direction: direction,
        devicePixelRatio: devicePixelRatio,
        backdropKey: backdropKey,
      );
}

/// Holds the layers of a strip, and puts them together when a frame is composited.
///
/// That is the first time at which everything is known that they depend on. An
/// ancestor MOVES the strip without rebuilding it: a sheet being dragged, a scroll,
/// an animated inset. Under a repaint boundary it doesn't even repaint it: a route
/// transition (or any animated ancestor) only moves the boundary's retained layer.
/// A [LiquidGlassRenderObject] around the strip can open or close its backdrop pass
/// later in the same paint flush. A position read any earlier would be stale, and the
/// gradient normalised over the wrong rectangle.
class _StripLayer extends ContainerLayer {
  _StripLayer(this._strip);

  final _RenderProgressiveBlur _strip;

  /// Where the strip was painted within the layer that this one is in.
  Offset offset = Offset.zero;

  /// What the children were made for, or null if they have to be made again.
  (_Placement, {bool isFrame})? madeFor;

  @override
  bool get alwaysNeedsAddToScene => true;

  @override
  void addToScene(ui.SceneBuilder builder) {
    if (_strip.attached && _strip.hasSize) {
      // Everything else is an image that is made of a part of the page, such as the one
      // that a [SnapshotWidget] shows.
      final isFrame = attached &&
          SchedulerBinding.instance.schedulerPhase ==
              SchedulerPhase.persistentCallbacks;
      _strip._compose(this, isFrame: isFrame);
    }
    addChildrenToScene(builder);
  }
}

/// The shader-path render object, exposed so tests can mount it directly.
@visibleForTesting
typedef RenderProgressiveBlur = _RenderProgressiveBlur;

class _RenderProgressiveBlur extends RenderBox {
  _RenderProgressiveBlur({
    required List<ui.FragmentShader> shaders,
    required double maxSigma,
    required double falloff,
    required ProgressiveBlurDirection direction,
    required double devicePixelRatio,
    BackdropKey? backdropKey,
  })  : _shaders = shaders,
        _maxSigma = maxSigma,
        _falloff = falloff,
        _direction = direction,
        _devicePixelRatio = devicePixelRatio,
        _backdropKey = backdropKey;

  List<ui.FragmentShader> _shaders;
  double _maxSigma;
  double _falloff;
  ProgressiveBlurDirection _direction;
  double _devicePixelRatio;
  BackdropKey? _backdropKey;

  /// One setter for the lot: every field arrives from the same widget on the
  /// same rebuild, so a single comparison is all the change detection this
  /// needs. The shaders are compared by identity — they are long-lived
  /// [ui.FragmentShader] instances owned by the [State], not values.
  void update({
    required List<ui.FragmentShader> shaders,
    required double maxSigma,
    required double falloff,
    required ProgressiveBlurDirection direction,
    required double devicePixelRatio,
    BackdropKey? backdropKey,
  }) {
    if (identical(_shaders, shaders) &&
        _maxSigma == maxSigma &&
        _falloff == falloff &&
        _direction == direction &&
        _devicePixelRatio == devicePixelRatio &&
        identical(_backdropKey, backdropKey)) {
      return;
    }
    _shaders = shaders;
    _maxSigma = maxSigma;
    _falloff = falloff;
    _direction = direction;
    _devicePixelRatio = devicePixelRatio;
    _backdropKey = backdropKey;
    layer?.madeFor = null;
    markNeedsPaint();
  }

  @override
  bool get sizedByParent => true;

  @override
  Size computeDryLayout(BoxConstraints constraints) => constraints.biggest;

  @override
  bool get alwaysNeedsCompositing => true;

  @override
  _StripLayer? get layer => super.layer as _StripLayer?;

  @override
  void paint(PaintingContext context, Offset offset) {
    if (size.isEmpty) {
      layer = null;
      return;
    }
    final strip = layer ??= _StripLayer(this);
    if (strip.offset != offset) {
      strip
        ..offset = offset
        ..madeFor = null;
    }
    context.addLayer(strip);
  }

  /// Works out where the strip is now, in the pixels that Impeller draws the page
  /// with.
  _Placement _place({required bool isFrame}) {
    // Below a transform that the engine applies to a finished image, everything is
    // laid out in the pixels of that image.
    final space = findEnclosingImageFilterTransform(this)?.child;
    final transform = getTransformTo(space);
    final strip = _toPx(
      MatrixUtils.transformRect(transform, Offset.zero & size),
    );

    // Impeller allocates offscreen pass textures on whole physical pixel
    // boundaries (matching LiquidGlassRenderObject.writeScreenUniformsWith).
    final Rect? page;
    if (findEnclosingBackdropPassRect(this) case final passRect?) {
      final rect = _toPx(passRect);
      page = Rect.fromLTRB(
        rect.left.floorToDouble(),
        rect.top.floorToDouble(),
        rect.right.ceilToDouble(),
        rect.bottom.ceilToDouble(),
      );
    } else {
      // An image can begin and end anywhere, and show what is off screen.
      page = isFrame ? _viewPx() : null;
    }
    final (reads, visible) = _resolveClips(space: space, page: page);

    final m = transform.storage;
    final scale = math.sqrt((m[0] * m[5] - m[1] * m[4]).abs());
    // A layer of its own is an upright rectangle on whole pixels, which the strip has
    // to line up with.
    final isUpright = m[0] > 0 &&
        m[5] > 0 &&
        [m[1], m[4], m[3], m[7], m[15] - 1].every((v) => v.abs() < 1e-6);

    final sigma = _maxSigma * _devicePixelRatio * scale;
    final (:rect, :isOwn, :split) = progressiveBlurLayer(
      strip: strip,
      visible: visible,
      page: page,
      sigma: sigma,
      falloff: _falloff,
      direction: _direction,
      allowOwn: isUpright && ProgressiveBlur.debugOwnLayer,
    );

    // In the strip's own logical pixels. A clip that is a tiny bit smaller than whole
    // pixels ends up on them, whichever way the engine rounds.
    final pxPerX = _devicePixelRatio * m[0];
    final pxPerY = _devicePixelRatio * m[5];
    Rect toLocal(Rect px) => Rect.fromLTRB(
          (px.left - strip.left + 0.0625) / pxPerX,
          (px.top - strip.top + 0.0625) / pxPerY,
          (px.right - strip.left - 0.0625) / pxPerX,
          (px.bottom - strip.top - 0.0625) / pxPerY,
        );

    final origin = -rect.topLeft;
    final readable = _readable(strip, page, reads);
    return _Placement(
      isOwn: isOwn,
      layer: rect.size,
      strip: strip.shift(origin),
      reads: reads.copyWith(
        bounds:
            rect.isEmpty ? readable : readable.intersect(rect).shift(origin),
        cornerRect:
            reads.isRounded ? reads.cornerRect.shift(origin) : Rect.zero,
      ),
      sigma: sigma,
      split: split,
      layerClip: isOwn ? toLocal(rect) : Rect.zero,
      stripClip: isOwn
          ? toLocal(_wholePixels(strip).intersect(rect))
          : Offset.zero & size,
    );
  }

  /// From logical to device pixels, in steps of 1/256, so that a strip that has moved
  /// by whole pixels is placed in exactly the same way as before.
  Rect _toPx(Rect logical) {
    double px(double v) => (v * _devicePixelRatio * 256).roundToDouble() / 256;
    return Rect.fromLTRB(
      px(logical.left),
      px(logical.top),
      px(logical.right),
      px(logical.bottom),
    );
  }

  /// The view that this strip is in, in device pixels.
  Rect? _viewPx() {
    RenderObject? node = parent;
    while (node != null && node is! RenderView) {
      node = node.parent;
    }
    return node is RenderView ? _toPx(Offset.zero & node.size) : null;
  }

  /// What the taps may read: nothing past an enclosing clip, and nothing past the
  /// strip's own strong and lateral edges.
  Rect _readable(Rect strip, Rect? page, _SamplingClipPx clip) {
    // A clip edge that is also the edge of the page has nothing past it. Next to a
    // rounded corner it needs its margin anyway, because the corner's G2 superellipse
    // shoulder begins anti-aliasing on row/column 0 across the full corner zone (#619).
    double inset(double depth, double zone, double otherZone) =>
        depth > 0.5 || zone > 0.5 || otherZone > 0.5 ? _kEdgeAaInsetPx : 0;
    final b = clip.bounds;
    page ??= Rect.largest;
    var left = b.left + inset(b.left - page.left, clip.zoneTL, clip.zoneBL);
    var top = b.top + inset(b.top - page.top, clip.zoneTL, clip.zoneTR);
    var right = b.right - inset(page.right - b.right, clip.zoneTR, clip.zoneBR);
    var bottom =
        b.bottom - inset(page.bottom - b.bottom, clip.zoneBR, clip.zoneBL);

    final shown = _wholePixels(strip);
    if (_direction != ProgressiveBlurDirection.rightToLeft) {
      left = math.max(left, shown.left);
    }
    if (_direction != ProgressiveBlurDirection.bottomToTop) {
      top = math.max(top, shown.top);
    }
    if (_direction != ProgressiveBlurDirection.leftToRight) {
      right = math.min(right, shown.right);
    }
    if (_direction != ProgressiveBlurDirection.topToBottom) {
      bottom = math.min(bottom, shown.bottom);
    }
    return Rect.fromLTRB(
      left.ceilToDouble(),
      top.ceilToDouble(),
      right.floorToDouble(),
      bottom.floorToDouble(),
    );
  }

  /// Resolves the clips around this strip.
  ///
  /// The first result intersects the ones inside the current backdrop pass, so
  /// Gaussian blur taps never cross a sheet's top edge or rounded corners into
  /// exterior modal-barrier pixels (#619). The second one is what all of them leave
  /// of the page. The engine makes no layer larger than that.
  (_SamplingClipPx, Rect visible) _resolveClips({
    required RenderObject? space,
    required Rect? page,
  }) {
    var bounds = page ?? Rect.largest;
    var visible = bounds;

    // Fast path keeps 0 or 1 rounded clip with zero List allocation; only
    // allocate when 2+ rounded clip ancestors are nested inside the same pass.
    _RoundedClipCandidate? firstRounded;
    List<_RoundedClipCandidate>? nestedRounded;

    Rect toPagePx(RenderObject node, Rect local) =>
        _toPx(MatrixUtils.transformRect(node.getTransformTo(space), local));

    void recordRounded(
      RenderBox node,
      RRect localRRect, {
      required bool isSuperellipse,
    }) {
      final scaled = localRRect.scaleRadii();
      final rectPx = toPagePx(node, scaled.outerRect);
      bounds = bounds.intersect(rectPx);
      final dpr = _devicePixelRatio;
      final sx = scaled.width > 0 ? rectPx.width / scaled.width : dpr;
      final sy = scaled.height > 0 ? rectPx.height / scaled.height : dpr;
      final halfShortPx = math.min(rectPx.width, rectPx.height) * 0.5;
      (double, double) lame(double radiusX, double radiusY) =>
          progressiveBlurCornerLame(
            radiusPx: math.max(radiusX * sx, radiusY * sy),
            halfShortPx: halfShortPx,
            isSuperellipse: isSuperellipse,
          );
      final (tlZ, tlE) = lame(scaled.tlRadiusX, scaled.tlRadiusY);
      final (trZ, trE) = lame(scaled.trRadiusX, scaled.trRadiusY);
      final (brZ, brE) = lame(scaled.brRadiusX, scaled.brRadiusY);
      final (blZ, blE) = lame(scaled.blRadiusX, scaled.blRadiusY);
      if (tlZ > 0.5 || trZ > 0.5 || brZ > 0.5 || blZ > 0.5) {
        final cand = (
          rect: rectPx,
          zTL: tlZ,
          zTR: trZ,
          zBR: brZ,
          zBL: blZ,
          eTL: tlE,
          eTR: trE,
          eBR: brE,
          eBL: blE,
        );
        if (firstRounded == null) {
          firstRounded = cand;
        } else {
          (nestedRounded ??= <_RoundedClipCandidate>[firstRounded!]).add(cand);
        }
      }
    }

    bool passedThroughGlassShape = false;
    bool insidePass = true;
    RenderObject child = this;
    RenderObject? cursor = parent;
    while (cursor != null && !identical(child, space)) {
      final clip = cursor is RenderViewportBase
          // A viewport only answers with what it leaves of this sliver.
          ? (cursor.clipBehavior == Clip.none
              ? null
              : Offset.zero & cursor.size)
          : cursor.describeApproximatePaintClip(child);
      if (clip != null && clip.isFinite) {
        visible = visible.intersect(toPagePx(cursor, clip));
      }

      if (insidePass) {
        if (cursor is RenderLiquidGlass) {
          passedThroughGlassShape = true;
        } else {
          bool isSaveLayerClip = false;
          if (cursor is RenderBox && cursor.hasSize) {
            switch (cursor) {
              case RenderClipRSuperellipse(:final clipBehavior)
                  when clipBehavior != Clip.none:
                isSaveLayerClip = clipBehavior == Clip.antiAliasWithSaveLayer;
                final clipper = cursor.clipper;
                final RRect rrect;
                if (clipper != null) {
                  final rs = clipper.getClip(cursor.size);
                  rrect = RRect.fromRectAndCorners(
                    rs.outerRect,
                    topLeft: Radius.elliptical(rs.tlRadiusX, rs.tlRadiusY),
                    topRight: Radius.elliptical(rs.trRadiusX, rs.trRadiusY),
                    bottomRight: Radius.elliptical(rs.brRadiusX, rs.brRadiusY),
                    bottomLeft: Radius.elliptical(rs.blRadiusX, rs.blRadiusY),
                  );
                } else {
                  rrect = cursor.borderRadius
                      .resolve(cursor.textDirection)
                      .toRRect(Offset.zero & cursor.size);
                }
                recordRounded(cursor, rrect, isSuperellipse: true);
              case RenderClipRRect(:final clipBehavior)
                  when clipBehavior != Clip.none:
                isSaveLayerClip = clipBehavior == Clip.antiAliasWithSaveLayer;
                final rrect = cursor.clipper?.getClip(cursor.size) ??
                    cursor.borderRadius
                        .resolve(cursor.textDirection)
                        .toRRect(Offset.zero & cursor.size);
                recordRounded(cursor, rrect, isSuperellipse: false);
              case RenderClipRect(:final clipBehavior)
                  when clipBehavior != Clip.none:
                isSaveLayerClip = clipBehavior == Clip.antiAliasWithSaveLayer;
                final local = cursor.clipper?.getClip(cursor.size) ??
                    (Offset.zero & cursor.size);
                bounds = bounds.intersect(toPagePx(cursor, local));
              case RenderPhysicalModel(:final clipBehavior, :final shape)
                  when clipBehavior != Clip.none && shape == BoxShape.rectangle:
                isSaveLayerClip = clipBehavior == Clip.antiAliasWithSaveLayer;
                final br = cursor.borderRadius;
                if (br != null && br != BorderRadius.zero) {
                  recordRounded(
                    cursor,
                    br.toRRect(Offset.zero & cursor.size),
                    isSuperellipse: false,
                  );
                } else {
                  bounds = bounds.intersect(
                    toPagePx(cursor, Offset.zero & cursor.size),
                  );
                }
              default:
                break;
            }
          }
          insidePass = !isSaveLayerClip &&
              !isBackdropPassBoundary(
                cursor,
                passedThroughGlassShape: passedThroughGlassShape,
              );
          if (cursor is LiquidGlassRenderObject) {
            passedThroughGlassShape = false;
          }
        }
      }
      child = cursor;
      cursor = cursor.parent;
    }

    if (nestedRounded != null) {
      final merged = _mergeNestedRoundedClips(
        bounds: bounds,
        clips: nestedRounded!,
        direction: _direction,
      );
      return (merged, visible);
    }
    final c = firstRounded;
    final clip = _SamplingClipPx(
      bounds: bounds,
      cornerRect: c?.rect ?? Rect.zero,
      zoneTL: c?.zTL ?? 0.0,
      zoneTR: c?.zTR ?? 0.0,
      zoneBR: c?.zBR ?? 0.0,
      zoneBL: c?.zBL ?? 0.0,
      expTL: c?.eTL ?? 2.0,
      expTR: c?.eTR ?? 2.0,
      expBR: c?.eBR ?? 2.0,
      expBL: c?.eBL ?? 2.0,
    );
    return (clip, visible);
  }

  /// Makes the children of [layer] for where the strip is now, unless they already
  /// are.
  void _compose(_StripLayer layer, {required bool isFrame}) {
    final _Placement placement;
    try {
      placement = _place(isFrame: isFrame);
    } catch (_) {
      // An ancestor is just being taken apart. What was there before will do.
      return;
    }
    final wanted = (placement, isFrame: isFrame);
    if (layer.madeFor == wanted) return;
    layer
      ..madeFor = wanted
      ..removeAllChildren();

    // A backdrop filter otherwise reaches up to the nearest ancestor clip, and an
    // unclipped band frosted the whole backdrop width. Under a Cupertino pop that is
    // the route being revealed, which is translated, not clipped (#278).
    //
    // The blurred copy replaces what is under it. In a layer that starts out
    // transparent (a clip with antiAliasWithSaveLayer, as modal sheets use) the
    // blur of text is translucent, and drawn over the text it left the sharp
    // glyphs visible.
    final stripClip = placement.stripClip.shift(layer.offset);
    ContainerLayer filtered(ui.ImageFilter filter, {BackdropKey? key}) =>
        ClipRectLayer(clipRect: stripClip, clipBehavior: Clip.hardEdge)
          ..append(
            BackdropFilterLayer(filter: filter, blendMode: BlendMode.src)
              ..backdropKey = key,
          );

    final blur = _blurFilter(placement);
    if (!placement.isOwn) {
      layer.append(filtered(blur, key: _backdropKey));
      return;
    }
    final copy = _copyFilter();
    layer.append(
      ClipPathLayer(
        clipPath: _layerClip(placement, layer.offset),
        clipBehavior: Clip.hardEdge,
      )..append(
          BackdropFilterLayer(filter: copy, blendMode: BlendMode.src)
            ..backdropKey = _backdropKey
            ..append(filtered(blur)),
        ),
    );
    if (!isFrame) {
      // When a page ends with a backdrop filter inside another one, Impeller draws its
      // image without clearing the depth buffer, and on Vulkan and OpenGL ES parts of it
      // go missing. So it has to end with one that is not inside another one.
      layer.append(filtered(copy));
    }
  }

  /// The passes of the blur as one filter.
  ui.ImageFilter _blurFilter(_Placement placement) {
    final reads = placement.reads;
    final linear = probeShaderFilterQuality(_shaders.first);
    ui.ImageFilter? filter;
    for (final pass in progressiveBlurPasses(
      sigma: placement.sigma,
      split: placement.split,
    )) {
      final uniforms = progressiveBlurUniforms(
        pass: pass,
        strip: placement.strip,
        layer: placement.layer,
        sigma: placement.sigma,
        falloff: _falloff,
        direction: _direction,
        split: placement.split,
        linear: linear,
        box: reads.bounds,
        cornerRect: reads.cornerRect,
        cornerZones: [reads.zoneTL, reads.zoneTR, reads.zoneBR, reads.zoneBL],
        cornerExponents: [reads.expTL, reads.expTR, reads.expBR, reads.expBL],
      );
      final shader = _shaders[pass];
      for (var i = 0; i < uniforms.length; i++) {
        shader.setFloat(2 + i, uniforms[i]);
      }
      // The taps sit between pixels, so they need linear filtering.
      final outer = createShaderImageFilter(
        shader,
        filterQuality: ui.FilterQuality.low,
      );
      filter = filter == null
          ? outer
          : ui.ImageFilter.compose(outer: outer, inner: filter);
    }
    return filter!;
  }

  /// A filter that changes nothing: without anything to blur, the shader copies its
  /// input.
  ///
  /// Impeller draws equal filters with the same [BackdropKey] straight into the page,
  /// without the layer that the passes need. So every strip has a filter that differs
  /// from the others in a uniform that doesn't matter here.
  ui.ImageFilter _copyFilter() {
    final shader = _shaders[_kCopy];
    for (var i = 0; i < 33; i++) {
      shader.setFloat(2 + i, i == 0 ? _mark : 0);
    }
    return createShaderImageFilter(shader);
  }

  final double _mark = (++_marks % 65536).toDouble();
  static int _marks = 0;

  /// The clip for the strip's own layer.
  ///
  /// Only the strip is drawn, but the layer has to be larger. The engine makes a layer
  /// as large as the bounds of its clip, so a speck at the far end does it. The speck
  /// itself is too small to hit one of the points at which pixels are sampled.
  Path _layerClip(_Placement placement, Offset offset) {
    final layer = placement.layerClip.shift(offset);
    final speck = placement.layerClip.size * 1e-6;
    final corner = switch (_direction) {
      ProgressiveBlurDirection.topToBottom ||
      ProgressiveBlurDirection.leftToRight =>
        layer.bottomRight - Offset(speck.width, speck.height),
      ProgressiveBlurDirection.bottomToTop ||
      ProgressiveBlurDirection.rightToLeft =>
        layer.topLeft,
    };
    return Path()
      ..addRect(placement.stripClip.shift(offset))
      ..addRect(corner & speck);
  }
}
// coverage:ignore-end
