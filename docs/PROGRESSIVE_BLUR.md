# ProgressiveBlur

`ProgressiveBlur` is a **graduated** backdrop blur: a clean gaussian frost that
is strongest at one edge and eases to perfectly sharp at the opposite edge — the
Signal / iOS-26 header dissolve. Stack it behind a translucent app bar or bottom
bar so scrolling content dissolves beneath the bar instead of ending on a hard
cut-off.

- **Added in:** `0.22.0`
- **Self-contained:** needs no `LiquidGlassLayer` or glass ancestor.

## Why the library needs it

Every glass surface in this library applies a **uniform** blur — the same sigma
across the whole surface. That is correct for a glass *panel*, but a bar that
floats over scrolling content wants the blur to **fade out** away from the bar
edge, so content doesn't terminate on a visible hard line. That graduated blur
is the one primitive the library did not provide; `ProgressiveBlur` fills the
gap.

## The hard part — why the obvious recipe fails

The intuitive approach is "blur the backdrop, then fade the blurred layer with a
`ShaderMask` (or a gradient-masked `Opacity`)". This does **not** work: a
`BackdropFilter`'s captured backdrop is not included in an ancestor
`ShaderMask`'s layer on Impeller, so the mask has nothing to reveal and the bar
shows no blur at all.

The working approach binds a fragment shader **as the `ImageFilter` of the
`BackdropFilter` itself**:

```dart
BackdropFilter(
  filter: ui.ImageFilter.shader(myFragmentShader), // backdrop is bound to the sampler
  child: const SizedBox.expand(),
)
```

Because the shader *is* the backdrop filter, the engine binds the captured
backdrop to the shader's `sampler2D`, and it reads reliably on every backend.
`shaders/progressive_blur.frag` then blurs that backdrop with a gaussian whose
sigma follows the gradient.

### An exact gaussian in up to four passes

A gaussian reads three sigma to each side. At the default `maxSigma` of 18 on a 3x
screen that is a square of 325 × 325 pixels, so nobody computes it in one go. The
shader is **one axis** of the blur, and it runs several times, composed into one
filter with `ui.ImageFilter.compose`:

```
pass 0   along the gradient   blurs a little          19 pixels
pass 1   along the gradient   reads every 12th pixel  29 pixels
pass 2   across it            blurs a little          19 pixels
pass 3   across it            reads every n-th pixel  19 pixels
```

- **Along the gradient first.** Across the gradient the radius stays the same, so
  everything that the last two passes read was blurred with the radius of the pixel
  they compute. The other way around, they would mix lines with different radii.
- **Two passes per axis.** Once the picture is a little blurred, the second pass can
  skip pixels. The little blur is a B-spline whose knots are as far apart as the
  pixels that the second pass reads. It removes exactly those frequencies that such a
  grid would let show through, so nothing shimmers when the content scrolls. Where
  the radius is small, one pass per axis is enough.

The result is the gaussian itself at full resolution. Tests compare it with one that
is computed from every pixel in double precision: it is off by half a level of 255 on
average.

### A small layer of its own

The engine runs every pass over the whole layer that the backdrop belongs to, usually
the screen. For a strip of 140 points that is a lot of work for nothing. So the strip
first copies what is under it, and a bit past its sharp edge, into a small layer of
its own, and the four passes run in there. Everything in the shader is counted from
the corner of that layer, so it doesn't matter where the strip is on the screen, in a
sheet, or in an image that is made of a part of the page.

`_StripLayer` in `progressive_blur.dart` puts these layers together while the frame is
composited. Only then is it known where a route transition, a scroll or a dragged
sheet has moved the strip.

### Gradient normalisation

The widget passes its own device-pixel rectangle (`uRegionOriginPx` /
`uRegionSizePx`) into the shader, which normalises the gradient over that. On Flutter
3.44/3.45 the GLES backend captured the backdrop y-flipped, which the shader corrects
under `LGR_GLES_FLIP_SAMPLE_Y` (see `shaders/gles_compat.glsl`). Flutter 3.46+ stores
render-to-texture content top-down on every backend, so the correction is compiled out
there — applying it anyway is what caused #201.

## Usage

```dart
Stack(
  children: [
    // Graduated blur behind the bar — strong at the top, sharp toward the body.
    const Positioned(
      top: 0, left: 0, right: 0, height: 96,
      child: ProgressiveBlur(maxSigma: 20),
    ),
    // ... your translucent app bar on top ...
  ],
)
```

### Fade the blur with scroll

`maxSigma` is just a number — drive it from a scroll offset so the frost only
appears once content slides under the bar:

```dart
ProgressiveBlur(
  maxSigma: (scrollOffset / 40).clamp(0, 1) * 20, // 0 → sharp until you scroll
)
```

### Parameters

| Parameter | Default | Meaning |
| --- | --- | --- |
| `maxSigma` | `18` | Blur sigma (logical px) at the strong edge. `0` ⇒ no blur (passthrough). |
| `direction` | `topToBottom` | Which edge the blur is strongest at; it eases to sharp at the opposite edge. `topToBottom` / `bottomToTop` / `leftToRight` / `rightToLeft`. |
| `falloff` | `1.2` | Gradient gamma. `>1` keeps the blur strong across the strong edge, then eases to sharp near the opposite edge. |

## Shader pre-warming

`progressive_blur.frag` compiles lazily on first mount (rendering a calibrated
uniform fallback until ready) and is also pre-warmed by
`LiquidGlassWidgets.initialize()` alongside the other library shaders.

If you want to pre-warm `ProgressiveBlur` ahead of its first frame **without**
calling `LiquidGlassWidgets.initialize()`, you can optionally call
`ProgressiveBlur.preload()` once from `main()` after the binding is initialised.
It is idempotent (compiles once, process-wide) and never throws — on failure the
widget falls back to a uniform blur.

```dart
void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await ProgressiveBlur.preload(); // optional pre-warm if skipping initialize()
  runApp(const MyApp());
}
```

## Graceful degradation

Where shader-based `ImageFilter`s are unavailable — Skia, or the web canvas
backend (`ui.ImageFilter.isShaderFilterSupported == false`) — or before the
shader has finished compiling, `ProgressiveBlur` renders a single **uniform**
`BackdropFilter` at a reduced sigma instead. The graduated look is lost but the
bar still frosts its backdrop and nothing crashes.
