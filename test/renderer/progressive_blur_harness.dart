import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:liquid_glass_widgets/src/renderer/progressive_blur_geometry.dart';

/// Rows of coloured dashes with hairlines between them, and red hairlines
/// down the page: fine detail in both axes, like text on a list.
class DashedPage extends CustomPainter {
  const DashedPage();

  @override
  void paint(Canvas canvas, Size size) {
    final random = math.Random(7);
    final black = Paint()..color = const Color(0xFF000000);
    final red = Paint()..color = const Color(0xFFFF0000);
    for (double y = 0; y < size.height; y += 22) {
      final colour = Paint()
        ..color = Color.fromARGB(
          255,
          random.nextInt(200),
          random.nextInt(200),
          random.nextInt(200),
        );
      double x = 8;
      while (x < size.width - 8) {
        final length = 4.0 + random.nextInt(30);
        canvas.drawRect(
          Rect.fromLTWH(x, y + 4, length, 1.0 + random.nextInt(3)),
          colour,
        );
        canvas.drawRect(Rect.fromLTWH(x, y + 10, length * 0.6, 2 / 3), black);
        x += length + 5;
      }
      canvas.drawRect(Rect.fromLTWH(0, y + 18, size.width, 1 / 3), black);
    }
    for (double x = 0; x < size.width; x += 50) {
      canvas.drawRect(Rect.fromLTWH(x, 0, 1 / 3, size.height), red);
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// A white [DashedPage] with [strips] on it. They come with their own [Positioned].
Widget dashedPage(List<Widget> strips) => Directionality(
      textDirection: TextDirection.ltr,
      child: ColoredBox(
        color: const Color(0xFFFFFFFF),
        child: Stack(
          children: [
            const Positioned.fill(child: CustomPaint(painter: DashedPage())),
            ...strips,
          ],
        ),
      ),
    );

/// A view of [size] device pixels, with the shader ready.
Future<void> setView(
  WidgetTester tester,
  Size size,
  double devicePixelRatio,
) async {
  tester.view.devicePixelRatio = devicePixelRatio;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  await tester.runAsync(ProgressiveBlur.preload);
}

Future<Uint8List> _bytesOf(WidgetTester tester, ui.Image image) async {
  final bytes = (await tester.runAsync(image.toByteData))!;
  image.dispose();
  return bytes.buffer.asUint8List();
}

/// The image that `toImage` makes of the [RepaintBoundary] with the key [root].
Future<Uint8List> imageOf(
  WidgetTester tester,
  GlobalKey root, {
  double? pixelRatio,
}) async {
  final boundary =
      root.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final image = (await tester.runAsync(
    () => boundary.toImage(
      pixelRatio: pixelRatio ?? tester.view.devicePixelRatio,
    ),
  ))!;
  return _bytesOf(tester, image);
}

ui.Image? _frame;
bool _wantsFrame = false;
bool _hasCallback = false;

/// What the next frame puts on the screen, which [pump] has to bring about.
///
/// A [ProgressiveBlur] is put together in a different way for an image. So this takes its
/// picture while that frame is composited.
Future<Uint8List> frameDuring(
  WidgetTester tester,
  Future<void> Function() pump,
) async {
  if (!_hasCallback) {
    _hasCallback = true;
    SchedulerBinding.instance.addPersistentFrameCallback((_) {
      if (!_wantsFrame) return;
      _wantsFrame = false;
      final view = RendererBinding.instance.renderViews.single;
      _frame = (view.debugLayer! as OffsetLayer)
          .toImageSync(Offset.zero & view.flutterView.physicalSize);
    });
  }
  _wantsFrame = true;
  await pump();
  return _bytesOf(tester, _frame!);
}

/// [page] in a form that [frameDuring] can take a picture of.
///
/// Impeller draws an image without clearing its depth buffer if it ends with a backdrop
/// filter inside another one. A frame doesn't have that problem. So this one ends with a
/// backdrop filter that isn't inside another one.
Widget framePage(Widget page) => Directionality(
      textDirection: TextDirection.ltr,
      child: Stack(
        children: [
          Positioned.fill(child: page),
          Positioned(
            right: 0,
            bottom: 0,
            width: 1,
            height: 1,
            child: ClipRect(
              child: BackdropFilter(
                filter: ui.ImageFilter.blur(sigmaX: 0.01, sigmaY: 0.01),
                child: const SizedBox.expand(),
              ),
            ),
          ),
        ],
      ),
    );

/// What a frame that shows [page] puts on the screen, after [elapsed].
Future<Uint8List> frameOf(
  WidgetTester tester,
  Widget page, {
  Duration elapsed = Duration.zero,
}) async {
  await tester.pumpWidget(framePage(page));
  // What begins with the first frame moves from the second one on.
  await tester.pump();
  return frameDuring(tester, () {
    tester.binding.scheduleFrame();
    return tester.pump(elapsed);
  });
}

/// How far the colours of [a] and [b] are apart, from 0 to 255: on average inside of [strip]
/// (the root of the mean square), and at most inside and outside of it. [strip] is in
/// device pixels.
({double average, int inside, int outside}) compare(
  WidgetTester tester,
  Uint8List a,
  Uint8List b,
  Rect strip, {
  int? width,
}) {
  expect(a.length, b.length);
  width ??= tester.view.physicalSize.width.round();
  var squares = 0;
  var inside = 0;
  var outside = 0;
  for (var i = 0; i < a.length; i++) {
    final d = (a[i] - b[i]).abs();
    if (d == 0) continue;
    final pixel = i ~/ 4;
    final at = Offset(pixel % width + 0.5, pixel ~/ width + 0.5);
    if (strip.contains(at)) {
      // Pages are opaque, so the alpha would only make the average smaller.
      if (i % 4 < 3) squares += d * d;
      inside = math.max(inside, d);
    } else {
      outside = math.max(outside, d);
    }
  }
  final count = strip.width * strip.height * 3;
  return (
    average: math.sqrt(squares / count),
    inside: inside,
    outside: outside,
  );
}

/// The blur that a [ProgressiveBlur] stands for, from every pixel of [page]: a round
/// gaussian at every pixel, with the sigma of that pixel.
///
/// The sigma stays the same across the gradient. So the gaussian can be taken along the
/// gradient first, and then across it.
class Gaussian {
  Gaussian(
    this.page, {
    required this.width,
    required this.strip,
    required this.readable,
    required this.direction,
    required this.sigma,
    this.falloff = 1.2,
  });

  /// The bytes of an image, and how many pixels one of its rows has.
  final Uint8List page;
  final int width;

  /// Where the strip is, in pixels of [page]. It can begin and end between two of them.
  final Rect strip;

  /// The whole pixels that the blur may read. The edges of it work like mirrors.
  final Rect readable;

  final ProgressiveBlurDirection direction;

  /// The sigma at the strong edge, in pixels.
  final double sigma;

  final double falloff;

  bool get isVertical => direction.isVertical;

  /// The pixels that were blurred along the gradient, for every line across it.
  final Map<int, Float64List> _along = {};

  /// The weights of the pixels around one that is [at] pixels along the gradient. Past
  /// five sigma, there is nothing left of them.
  Float64List _weights(int at) {
    final depth = switch (direction) {
      ProgressiveBlurDirection.topToBottom => at + 0.5 - strip.top,
      ProgressiveBlurDirection.bottomToTop => strip.bottom - at - 0.5,
      ProgressiveBlurDirection.leftToRight => at + 0.5 - strip.left,
      ProgressiveBlurDirection.rightToLeft => strip.right - at - 0.5,
    };
    final fade = 1 - depth / (isVertical ? strip.height : strip.width);
    final here = sigma * math.pow(fade.clamp(0, 1), falloff);
    return Float64List.fromList([
      1,
      for (var i = 1; i <= 5 * here; i++) math.exp(-i * i / (2 * here * here)),
    ]);
  }

  static double _average(
    double Function(int at) pixel,
    int at,
    Float64List weights,
    double first,
    double end,
  ) {
    final low = first.round();
    final size = end.round() - low;
    var sum = 0.0;
    var total = 0.0;
    for (var i = 1 - weights.length; i < weights.length; i++) {
      final place = (at + i - low) % (2 * size);
      sum += weights[i.abs()] *
          pixel(low + (place < size ? place : 2 * size - 1 - place));
      total += weights[i.abs()];
    }
    return sum / total;
  }

  /// The colour of the pixel at [x] and [y], from 0 to 255. Pages are black and white.
  double at(int x, int y) {
    final at = isVertical ? y : x;
    final weights = _weights(at);
    final alongFirst = isVertical ? readable.top : readable.left;
    final alongEnd = isVertical ? readable.bottom : readable.right;
    final row = _along[at] ??= Float64List.fromList([
      for (var line = 0;
          line < (isVertical ? width : page.length ~/ width ~/ 4);
          line++)
        _average(
          (at) => page[(isVertical ? at * width + line : line * width + at) * 4]
              .toDouble(),
          at,
          weights,
          alongFirst,
          alongEnd,
        ),
    ]);
    return _average(
      (line) => row[line],
      isVertical ? x : y,
      weights,
      isVertical ? readable.left : readable.top,
      isVertical ? readable.right : readable.bottom,
    );
  }
}
