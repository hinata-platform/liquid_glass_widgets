import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:liquid_glass_widgets/src/engine/shader_image_filter.dart';
import 'package:liquid_glass_widgets/src/renderer/progressive_blur_geometry.dart';
import 'package:liquid_glass_widgets/src/renderer/render_progressive_blur.dart';

import 'progressive_blur_harness.dart';

/// The width and height of the page, in device pixels.
const int _length = 600;

/// What is under the blur.
enum _Content {
  /// Lines of one pixel across the gradient, like the separators of a list.
  hairlines,

  /// Bands of two pixels across the gradient, like a fine pattern.
  bands,

  /// Rows of dashes, like text on a page, which has detail in both directions.
  dashes,

  /// A single bar at each end of the gradient. It shows if a blur is too weak.
  bars,
}

class _ContentPainter extends CustomPainter {
  _ContentPainter(this.content, this.devicePixelRatio, {required this.rows});

  final _Content content;
  final double devicePixelRatio;

  /// Whether the lines are rows. Otherwise they are columns.
  final bool rows;

  @override
  void paint(Canvas canvas, Size size) {
    final black = Paint()..color = const Color(0xFF000000);
    canvas.scale(1 / devicePixelRatio);
    void draw(int at, int width, [int from = 0, int to = _length]) {
      canvas.drawRect(
        rows
            ? Rect.fromLTRB(from * 1.0, at * 1.0, to * 1.0, (at + width) * 1.0)
            : Rect.fromLTRB(at * 1.0, from * 1.0, (at + width) * 1.0, to * 1.0),
        black,
      );
    }

    switch (content) {
      case _Content.hairlines:
        for (var at = 0; at < _length; at += 66) {
          draw(at, 1);
        }
      case _Content.bands:
        for (var at = 0; at < _length; at += 4) {
          draw(at, 2);
        }
      case _Content.dashes:
        final random = math.Random(7);
        for (var at = 6; at < _length; at += 34) {
          for (var from = random.nextInt(60); from < _length;) {
            final to = from + 12 + random.nextInt(90);
            draw(at, 16, from, to);
            from = to + 12 + random.nextInt(40);
          }
        }
      case _Content.bars:
        draw(90, 60);
        draw(_length - 150, 60);
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// A strip with the blur in it, in logical pixels.
class _Strip {
  const _Strip(
    this.length, {
    this.start = 0,
    this.margin = 0,
    this.sigma = 18,
    this.falloff = 1.2,
    this.isClipped = false,
  });

  /// How long the gradient is.
  final double length;

  /// How far the strong edge is away from the end of the page that it faces.
  final double start;

  /// How far the strip is away from the other two sides of the page.
  final double margin;

  final double sigma;
  final double falloff;

  /// Whether there is a clip around the strip that is exactly as large.
  final bool isClipped;

  Rect rect(ProgressiveBlurDirection direction, double page) {
    final end = start + length;
    return switch (direction) {
      ProgressiveBlurDirection.topToBottom =>
        Rect.fromLTRB(margin, start, page - margin, end),
      ProgressiveBlurDirection.bottomToTop =>
        Rect.fromLTRB(margin, page - end, page - margin, page - start),
      ProgressiveBlurDirection.leftToRight =>
        Rect.fromLTRB(start, margin, end, page - margin),
      ProgressiveBlurDirection.rightToLeft =>
        Rect.fromLTRB(page - end, margin, page - start, page - margin),
    };
  }

  @override
  String toString() => [
        '$length long',
        if (start != 0) '$start from the end',
        if (margin > 0) '$margin from the sides',
        if (sigma != 18) 'sigma $sigma',
        if (falloff != 1.2) 'falloff $falloff',
        if (isClipped) 'in a clip',
      ].join(', ');
}

/// The blur has to come out as the gaussian it stands for, whatever fine detail is under
/// it. If it skips pixels, lines disappear or show through, and they flicker while the
/// content scrolls.
///
/// Needs Impeller (`flutter test --enable-impeller`).
void main() {
  final skip = !ui.ImageFilter.isShaderFilterSupported;

  tearDown(() {
    RenderProgressiveBlur.debugOwnLayer = true;
    debugOverrideShaderFilterQuality(null);
  });

  /// Checks that the blur is off by less than [average] of 255 levels on average (the root
  /// of the mean square) and by less than 3.5 anywhere, in a frame or in an image.
  ///
  /// Each of the four passes rounds to whole levels. And SwiftShader, which renders these
  /// tests, also rounds the positions where they read, which shows at hard edges.
  Future<void> check(
    WidgetTester tester, {
    required ProgressiveBlurDirection direction,
    double devicePixelRatio = 3,
    _Content content = _Content.dashes,
    _Strip strip = const _Strip(80, start: 24, margin: 30),
    bool isImage = false,
    double average = 0.55,
  }) async {
    await setView(
      tester,
      const Size(_length * 1.0, _length * 1.0),
      devicePixelRatio,
    );
    final rect = strip.rect(direction, _length / devicePixelRatio);
    Future<Uint8List> capture({required bool isBlurred}) async {
      final blur = ProgressiveBlur(
        maxSigma: strip.sigma,
        falloff: strip.falloff,
        direction: direction,
      );
      final root = GlobalKey();
      final page = Directionality(
        textDirection: TextDirection.ltr,
        child: RepaintBoundary(
          key: root,
          child: ColoredBox(
            color: const Color(0xFFFFFFFF),
            child: Stack(
              children: [
                Positioned.fill(
                  child: CustomPaint(
                    painter: _ContentPainter(
                      content,
                      devicePixelRatio,
                      rows: direction.isVertical,
                    ),
                  ),
                ),
                if (isBlurred)
                  Positioned.fromRect(
                    rect: rect,
                    child: strip.isClipped ? ClipRect(child: blur) : blur,
                  ),
              ],
            ),
          ),
        ),
      );
      if (!isImage) return frameOf(tester, page);
      await tester.pumpWidget(page);
      return imageOf(tester, root);
    }

    final page = await capture(isBlurred: false);
    final blurred = await capture(isBlurred: true);

    final exact = Rect.fromLTRB(
      rect.left * devicePixelRatio,
      rect.top * devicePixelRatio,
      rect.right * devicePixelRatio,
      rect.bottom * devicePixelRatio,
    );
    const all = Rect.fromLTWH(0, 0, _length * 1.0, _length * 1.0);
    final shown = wholePixels(exact).intersect(all);
    final gaussian = Gaussian(
      page,
      width: _length,
      strip: exact,
      // Nothing past the strip is read, apart from what is past its sharp edge.
      readable: strip.isClipped
          ? coveredPixels(exact)
          : progressiveBlurSlice(shown, 0, _length * 1.0, direction)
              .intersect(all),
      direction: direction,
      sigma: strip.sigma * devicePixelRatio,
      falloff: strip.falloff,
    );

    var squares = 0.0;
    var largest = 0.0;
    var where = '';
    var count = 0;
    // At both sides of the strip and in the middle of it.
    void checkLine(int line) {
      final (first, end) = gaussian.isVertical
          ? (shown.top, shown.bottom)
          : (shown.left, shown.right);
      for (var at = first.round(); at < end.round(); at++) {
        final (x, y) = gaussian.isVertical ? (line, at) : (at, line);
        final expected = gaussian.at(x, y);
        final actual = blurred[(y * _length + x) * 4];
        final difference = (actual - expected).abs();
        squares += difference * difference;
        count++;
        if (difference > largest) {
          largest = difference;
          where = '$actual instead of ${expected.toStringAsFixed(2)} at $x, $y';
        }
      }
    }

    final (first, end) = gaussian.isVertical
        ? (shown.left.round(), shown.right.round())
        : (shown.top.round(), shown.bottom.round());
    for (final line in [0, 1, 7, 40]) {
      checkLine(first + line);
      checkLine(end - 1 - line);
    }
    for (final line in [251, 290, 301, 313, 346]) {
      checkLine(line);
    }
    expect(math.sqrt(squares / count), lessThan(average), reason: where);
    expect(largest, lessThan(3.5), reason: where);
  }

  const cases = [
    (_Content.hairlines, _Strip(100)),
    (_Content.bands, _Strip(100)),
    // The shorter the strip, the faster the sigma changes.
    (_Content.dashes, _Strip(8)),
    (_Content.dashes, _Strip(20)),
    (_Content.dashes, _Strip(30)),
    (_Content.dashes, _Strip(56)),
    // The strong edge is past the end of the page.
    (_Content.dashes, _Strip(120, start: -17)),
    (_Content.dashes, _Strip(120, start: -90)),
    // Not at an end of the page, and next to content that isn't blurred.
    (_Content.dashes, _Strip(80, start: 24, margin: 30)),
    // Nothing past the sharp edge can be read.
    (_Content.dashes, _Strip(80, start: 24, margin: 30, isClipped: true)),
    // The blur reaches much further than the clip is long.
    (_Content.dashes, _Strip(20, start: 24, margin: 30, isClipped: true)),
    // Strong until close to the sharp edge, and the opposite, as in
    // GlassScrollEdgeEffect.
    (_Content.dashes, _Strip(80, falloff: 0.5)),
    (_Content.dashes, _Strip(120, falloff: 2)),
    // Most of the page.
    (_Content.dashes, _Strip(190)),
    (_Content.dashes, _Strip(190, sigma: 40)),
  ];

  for (final (content, strip) in cases) {
    for (final devicePixelRatio in <double>[1, 2, 2.75, 3]) {
      for (final direction in ProgressiveBlurDirection.values) {
        testWidgets(
          'blurs ${content.name} like a gaussian, ${direction.name} at '
          '${devicePixelRatio}x, $strip',
          skip: skip,
          (tester) => check(
            tester,
            content: content,
            strip: strip,
            direction: direction,
            devicePixelRatio: devicePixelRatio,
          ),
        );
      }
    }
  }

  // How many passes there are depends on the sigma, along the gradient and across it.
  for (final sigma in <double>[1, 2, 5, 7, 7.5, 8, 12, 20, 28, 29, 40]) {
    for (final direction in ProgressiveBlurDirection.values) {
      testWidgets(
        'blurs like a gaussian, ${direction.name} with a sigma of $sigma px',
        skip: skip,
        (tester) => check(
          tester,
          strip: _Strip(150, start: 60, margin: 50, sigma: sigma),
          direction: direction,
          devicePixelRatio: 1,
        ),
      );
    }
  }

  // Two passes share the variance of the blur, along the gradient and across it. If their
  // shares don't add up, that is hard to see, but not hard to measure.
  for (final sigma in const [9.0, 20.0, 40.0]) {
    testWidgets(
      'is as wide as a gaussian with a sigma of $sigma px',
      skip: skip,
      (tester) async {
        await setView(tester, const Size(600, 600), 1);
        for (final direction in ProgressiveBlurDirection.values) {
          for (final isRow in const [true, false]) {
            // A bar in the middle. With a falloff of 0, the blur is the same everywhere.
            final width = 3 * sigma;
            final blurred = await frameOf(
              tester,
              ColoredBox(
                color: const Color(0xFFFFFFFF),
                child: Stack(
                  alignment: Alignment.center,
                  textDirection: TextDirection.ltr,
                  children: [
                    SizedBox(
                      width: isRow ? 600 : width,
                      height: isRow ? width : 600,
                      child: const ColoredBox(color: Color(0xFF000000)),
                    ),
                    Positioned.fill(
                      child: ProgressiveBlur(
                        maxSigma: sigma,
                        falloff: 0,
                        direction: direction,
                      ),
                    ),
                  ],
                ),
              ),
            );
            var all = 0.0;
            var spread = 0.0;
            for (var i = 0; i < 600; i++) {
              final pixel = isRow ? i * 600 + 300 : 300 * 600 + i;
              final dark = 255 - blurred[pixel * 4];
              all += dark;
              spread += dark * math.pow(i - 299.5, 2);
            }
            final variance = spread / all - (width * width - 1) / 12;
            // The passes end a bit past three sigma, which makes it a tiny bit narrower.
            expect(
              math.sqrt(variance) / sigma,
              inInclusiveRange(0.985, 0.998),
              reason: '$direction, ${isRow ? 'rows' : 'columns'}',
            );
          }
        }
      },
    );
  }

  for (final direction in ProgressiveBlurDirection.values) {
    testWidgets(
      'blurs like a gaussian in an image, ${direction.name}',
      skip: skip,
      (tester) => check(tester, direction: direction, isImage: true),
    );

    // The strip is too short for the squeezed lines, and one pass can't read that many
    // pixels.
    testWidgets(
      'comes close to a gaussian if it is extremely strong, ${direction.name}',
      skip: skip,
      (tester) => check(
        tester,
        content: _Content.bars,
        strip: const _Strip(56, sigma: 100),
        direction: direction,
        average: 0.6,
      ),
    );

    // A strip that covers most of the page doesn't get a layer of its own, nor does one
    // that is turned.
    testWidgets(
      'blurs like a gaussian without a layer of its own, ${direction.name}',
      skip: skip,
      (tester) {
        RenderProgressiveBlur.debugOwnLayer = false;
        return check(tester, direction: direction);
      },
    );

    // Flutter versions before 3.50 only have shader filters that read whole pixels.
    testWidgets(
      'blurs like a gaussian without linear filtering, ${direction.name}',
      skip: skip,
      (tester) {
        debugOverrideShaderFilterQuality(false);
        return check(tester, direction: direction);
      },
    );
  }
}
