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
shader is **one axis** of the blur, and it runs up to four times, one pass after the
other. This is what it takes at the strong edge:

```
pass 0   along the gradient   blurs a little            18 reads for every 4th line
pass 1   along the gradient   reads every 12th line     29 reads for every 4th line
pass 2   across it            blurs a little            19 reads for every 4th line
pass 3   across it            reads every 18th column   19 reads
```

- **Along the gradient first.** Across the gradient the radius stays the same, so
  everything that the last two passes read was blurred with the radius of the pixel
  they compute. The other way around, they would mix lines with different radii.
- **Two passes per axis.** Once the picture is a little blurred, the second pass can
  skip pixels. The little blur is a B-spline whose knots are as far apart as the
  pixels that the second pass reads. It removes exactly those frequencies that such a
  grid would let show through, so nothing shimmers when the content scrolls. Where
  the radius is small, one pass per axis is enough.
- **The strong part is squeezed.** Where the blur is strong, a line across the gradient
  looks almost like the next one. So between the first pass and the last one, only every
  fourth of these lines is there. No pixel is left out for that: the first pass still
  reads all of them. The last pass interpolates between the lines, and the tiny bit of
  blur that this adds is left out of the second pass. In an image, and in a strip that is
  too short or of which too little is visible, there is no space for this, and one pass
  along the gradient does all of the work.
- **Two pixels per read.** Where a pass has to look at every pixel, linear filtering
  reads two of them at once. Shader filters have that since Flutter 3.50. On older
  versions, the shader reads almost twice as often for the same result.

```
strong edge                                                         sharp edge
|<----------------- strong part ----------------->|<------ weak part ------>|
|<- squeezed ->|              unused              |                         |
                                                split
```

The result is the gaussian itself at full resolution. Tests compare it with one that
is computed from every pixel in double precision: it is off by about half a level of 255
on average, which is what rounding to whole levels costs anyway. On a GPU, no pixel is
more than two levels off.

### A small layer of its own

The engine runs every pass but the last one over the whole layer that the backdrop
belongs to, usually the screen. For a strip of 140 points that is a lot of work for
nothing. So the strip gets a small layer of its own. The first pass reads the page and
writes into that layer, and the other ones only work in there.

In a group, such as a sheet with an `Opacity`, or in an image, nobody knows where the
strip is in the layer around it. Then its own layer starts out as a copy of what is under
it, with some room past its sharp edge for what the blur reads there, and all four passes
run in there. Everything in the shader is counted from the corner of the layer that it
reads.

A strip that covers most of the page doesn't get a layer of its own, because there would be
nothing to save. One that is mirrored or turned doesn't get one either.

The numbers are in `lib/src/renderer/progressive_blur_geometry.dart`, and
`render_progressive_blur.dart` next to it puts the layers together while the frame is
composited. Only then is it known where a route transition, a scroll or a dragged sheet
has moved the strip.

### At the edges

Past the sharp edge, the blur reads the page, so content that scrolls into the strip
blends in smoothly. At its other three edges and at every clip around it, it doesn't read
any further. These edges work like mirrors, as they do for a `BackdropFilter` with
`ImageFilter.blur`. So neither the barrier nor the shadow of a modal sheet bleeds into the
blur at its rounded corners.

This means that a strip which is cut by a clip, or by the end of the screen, blurs what is
visible. An image of a part of the page, such as a card, doesn't depend on what is around
that part, or on whether it has scrolled out of view. But if the image is to end in the
middle of a strip, put a `ClipRect` around its content. Only the engine knows where the
image ends, so without a clip, the strip is not blurred the right way there.

An ancestor may move, scale, mirror and turn the strip. Turned by an angle that isn't a
quarter, the gradient follows the axis of the screen that comes closest.

### Gradient normalisation

The widget passes its own rectangle (`uStripOriginPx` / `uStripSizePx`) into the shader,
which normalises the gradient over that. On Flutter 3.44/3.45 the GLES backend captured
the backdrop y-flipped, which the shader corrects under `LGR_GLES_FLIP_SAMPLE_Y` (see
`shaders/gles_compat.glsl`). Flutter 3.46+ stores render-to-texture content top-down on
every backend, so the correction is compiled out there — applying it anyway is what caused
#201.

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
| `backdropKey` | `null` | Lets several strips that don't overlap, such as one at the top and one at the bottom, share a single copy of the backdrop on Impeller. |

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
