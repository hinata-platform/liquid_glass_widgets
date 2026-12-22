import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import '../../src/renderer/render_progressive_blur.dart';
import '../../types/progressive_blur_direction.dart';

export '../../types/progressive_blur_direction.dart';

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
/// and then twice across it. The result is the exact gaussian at full
/// resolution, so it neither ripples nor shimmers when the content moves.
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
  /// to sharp near the opposite edge. Values below 0 count as 0, which is the
  /// same blur everywhere.
  final double falloff;

  /// Optional [BackdropKey] allowing multiple non-overlapping [ProgressiveBlur]
  /// strips (e.g. top and bottom scroll edge blurs) to share a single backdrop
  /// copy on Impeller.
  final BackdropKey? backdropKey;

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
    // Package-qualified asset path (this shader ships with the package). In this
    // package's own tests, the asset has no prefix.
    const path = 'packages/liquid_glass_widgets/shaders/progressive_blur.frag';
    const testPath = 'shaders/progressive_blur.frag';
    try {
      _program = await _loadProgram(path, testPath);
    } catch (e) {
      // Graceful degradation: the widget falls back to a uniform blur.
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
        for (var i = 0; i < RawProgressiveBlur.shaderCount; i++)
          p.fragmentShader(),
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
          // Replace what is there, as with the shader. In a layer that starts out
          // transparent, such as the one of a modal sheet, the blur of text is
          // translucent. Drawn over the text, it would leave it readable.
          blendMode: BlendMode.src,
          filter: ui.ImageFilter.blur(
            sigmaX: widget.maxSigma * 0.6,
            sigmaY: widget.maxSigma * 0.6,
          ),
          child: const SizedBox.expand(),
        ),
      );
    }

    // Only Impeller runs shader filters, so tests only get here with
    // `flutter test --enable-impeller`.
    // coverage:ignore-start
    return RawProgressiveBlur(
      shaders: shaders,
      maxSigma: widget.maxSigma,
      // For example an animation that swings past its end.
      // Neither below 0 nor NaN.
      falloff: widget.falloff > 0 ? widget.falloff : 0,
      direction: widget.direction,
      devicePixelRatio: MediaQuery.devicePixelRatioOf(context),
      backdropKey: widget.backdropKey,
    );
    // coverage:ignore-end
  }
}
