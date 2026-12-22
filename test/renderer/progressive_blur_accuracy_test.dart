import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:liquid_glass_widgets/src/engine/shader_image_filter.dart';

/// What is under the blur.
enum _Content {
  /// Lines of one pixel across the gradient, like the separators of a list.
  hairlines,

  /// Bands of two pixels across the gradient. Nothing gets denser than this.
  bands,

  /// Rows of dashes, like text on a page, which has detail in both directions.
  dashes,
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
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// The width and height of the page, in device pixels.
const int _length = 600;

const double _maxSigma = 18;

bool _isVertical(ProgressiveBlurDirection direction) =>
    direction == ProgressiveBlurDirection.topToBottom ||
    direction == ProgressiveBlurDirection.bottomToTop;

/// A strip with the blur in it, in logical pixels.
class _Strip {
  const _Strip(
    this.length, {
    this.start = 0,
    this.margin = 0,
    this.falloff = 1.2,
  });

  /// How long the gradient is.
  final double length;

  /// How far the strong edge is away from the end of the page that it faces.
  final double start;

  /// How far the strip is away from the other two sides of the page.
  final double margin;

  final double falloff;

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
        if (start > 0) '$start from the end',
        if (margin > 0) '$margin from the sides',
        if (falloff != 1.2) 'falloff $falloff',
      ].join(', ');
}

/// The blur that [ProgressiveBlur] stands for, from every pixel of [page]: a
/// round gaussian at every pixel, with the sigma of that pixel.
///
/// The sigma stays the same across the gradient. So the gaussian can be taken
/// along the gradient first, and then across it. Nothing past the strong edge or
/// the sides of the strip is read. These edges work like mirrors, and so does the
/// end of the page past the sharp edge.
class _Gaussian {
  _Gaussian(this.page, this.direction, this.strip, double devicePixelRatio)
      : maxSigma = _maxSigma * devicePixelRatio,
        length = strip.length * devicePixelRatio,
        start = (strip.start * devicePixelRatio).round(),
        side = (strip.margin * devicePixelRatio).round();

  final Uint8List page;
  final ProgressiveBlurDirection direction;
  final _Strip strip;
  final double maxSigma;
  final double length;
  final int start;
  final int side;

  /// The pixels along the gradient, for every line that was asked for.
  final Map<int, Float64List> _along = {};

  /// The weights of the pixels around the one that is [depth] pixels away from
  /// the strong edge. Past five sigma, there is nothing left of them.
  Float64List _weights(int depth) {
    final fade = math.max(0, 1 - (depth + 0.5) / length);
    final sigma = maxSigma * math.pow(fade, strip.falloff);
    return Float64List.fromList([
      1,
      for (var i = 1; i <= 5 * sigma; i++)
        math.exp(-i * i / (2 * sigma * sigma)),
    ]);
  }

  double _average(
    double Function(int at) pixel,
    int at,
    Float64List weights,
    int first,
    int last,
  ) {
    var sum = 0.0;
    var total = 0.0;
    for (var i = 1 - weights.length; i < weights.length; i++) {
      var mirrored = at + i;
      mirrored = mirrored < first ? 2 * first - 1 - mirrored : mirrored;
      mirrored = mirrored > last ? 2 * last + 1 - mirrored : mirrored;
      sum += weights[i.abs()] * pixel(mirrored.clamp(first, last));
      total += weights[i.abs()];
    }
    return sum / total;
  }

  /// The pixel that is [depth] pixels away from the strong edge, on [line].
  double at(int depth, int line) => _average(
        (line) => (_along[line] ??= Float64List.fromList([
          for (var depth = 0; depth < length; depth++)
            _average(
              (at) => page[_index(at, line)].toDouble(),
              start + depth,
              _weights(depth),
              start,
              _length - 1,
            ),
        ]))[depth],
        line,
        _weights(depth),
        side,
        _length - 1 - side,
      );

  /// Where the pixel that is [depth] pixels away from the strong edge is in the
  /// bytes of an image.
  int index(int depth, int line) => _index(start + depth, line);

  int _index(int at, int line) {
    final along = direction == ProgressiveBlurDirection.topToBottom ||
            direction == ProgressiveBlurDirection.leftToRight
        ? at
        : _length - 1 - at;
    return (_isVertical(direction)
            ? along * _length + line
            : line * _length + along) *
        4;
  }
}

/// The blur has to come out as the gaussian it stands for, whatever fine detail
/// is under it. If it skips pixels, lines disappear or show through, and they
/// flicker while the content scrolls.
///
/// Needs Impeller (`flutter test --enable-impeller`).
void main() {
  final skip = !ui.ImageFilter.isShaderFilterSupported;

  tearDown(() {
    ProgressiveBlur.debugOwnLayer = true;
    debugOverrideShaderFilterQuality(null);
  });

  Future<Uint8List> capture(
    WidgetTester tester,
    _Content content,
    ProgressiveBlurDirection direction, {
    _Strip? strip,
  }) async {
    final devicePixelRatio = tester.view.devicePixelRatio;
    final root = GlobalKey();
    await tester.pumpWidget(
      Directionality(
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
                      rows: _isVertical(direction),
                    ),
                  ),
                ),
                if (strip != null)
                  Positioned.fromRect(
                    rect: strip.rect(direction, _length / devicePixelRatio),
                    child: ProgressiveBlur(
                      direction: direction,
                      falloff: strip.falloff,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final boundary =
        root.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = (await tester.runAsync(
      () => boundary.toImage(pixelRatio: devicePixelRatio),
    ))!;
    addTearDown(image.dispose);
    final bytes = (await tester.runAsync(image.toByteData))!;
    return bytes.buffer.asUint8List();
  }

  /// Checks that the blur of [content] is off by less than [average] grey levels
  /// on average (the root of the mean square) and by less than [most] anywhere.
  Future<void> check(
    WidgetTester tester, {
    required _Content content,
    required _Strip strip,
    required ProgressiveBlurDirection direction,
    required double devicePixelRatio,
    required double average,
    required double most,
  }) async {
    tester.view.devicePixelRatio = devicePixelRatio;
    tester.view.physicalSize = const Size(_length * 1.0, _length * 1.0);
    addTearDown(tester.view.reset);
    await tester.runAsync(ProgressiveBlur.preload);

    final page = await capture(tester, content, direction);
    final blurred = await capture(tester, content, direction, strip: strip);
    final gaussian = _Gaussian(page, direction, strip, devicePixelRatio);

    var squares = 0.0;
    var largest = 0.0;
    var where = '';
    var count = 0;
    final end = gaussian.length.floor();
    // At one side of the strip and in the middle of it.
    final side = gaussian.side;
    for (final line in [side, side + 1, side + 7, 290, 301, 313]) {
      for (var depth = 0; depth < end; depth++) {
        final expected = gaussian.at(depth, line);
        final actual = blurred[gaussian.index(depth, line)];
        final difference = (actual - expected).abs();
        squares += difference * difference;
        count++;
        if (difference > largest) {
          largest = difference;
          where = '$depth px from the strong edge on line $line: '
              '$actual instead of ${expected.toStringAsFixed(2)}';
        }
      }
    }
    expect(math.sqrt(squares / count), lessThan(average));
    expect(largest, lessThan(most), reason: where);
  }

  // Each of the four passes rounds to whole levels. And at hard edges in the sharp
  // end, it shows that SwiftShader, which renders these tests, also rounds the
  // positions where they read.
  const cases = [
    (_Content.hairlines, _Strip(100), 0.5, 1.5),
    (_Content.bands, _Strip(100), 0.75, 4.0),
    // The shorter the strip, the faster the sigma changes.
    (_Content.dashes, _Strip(56), 0.5, 2.0),
    // Not at an end of the page, and next to content that isn't blurred.
    (_Content.dashes, _Strip(80, start: 24, margin: 30), 0.5, 2.0),
    // Strong until close to the sharp edge, and the opposite, as in
    // GlassScrollEdgeEffect.
    (_Content.dashes, _Strip(80, falloff: 0.5), 0.5, 2.0),
    (_Content.dashes, _Strip(120, falloff: 2), 0.5, 4.0),
    // At 3x, there is no room for the lines that the first pass stores.
    (_Content.dashes, _Strip(190), 0.5, 4.0),
  ];

  for (final (content, strip, average, most) in cases) {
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
            average: average,
            most: most,
          ),
        );
      }
    }
  }

  // A strip that covers most of the page doesn't get a layer of its own, nor does
  // one that is turned.
  for (final direction in ProgressiveBlurDirection.values) {
    testWidgets(
      'blurs like a gaussian without a layer of its own, ${direction.name}',
      skip: skip,
      (tester) {
        ProgressiveBlur.debugOwnLayer = false;
        return check(
          tester,
          content: _Content.dashes,
          strip: const _Strip(80, start: 24, margin: 30),
          direction: direction,
          devicePixelRatio: 3,
          average: 0.5,
          most: 2,
        );
      },
    );
  }

  // Flutter versions before 3.50 only have shader filters that read whole pixels.
  for (final direction in ProgressiveBlurDirection.values) {
    testWidgets(
      'blurs like a gaussian without linear filtering, ${direction.name}',
      skip: skip,
      (tester) {
        debugOverrideShaderFilterQuality(false);
        return check(
          tester,
          content: _Content.dashes,
          strip: const _Strip(80, start: 24, margin: 30),
          direction: direction,
          devicePixelRatio: 3,
          average: 0.5,
          most: 2,
        );
      },
    );
  }
}
