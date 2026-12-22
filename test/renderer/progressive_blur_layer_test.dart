import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

/// Rows of coloured dashes with hairlines between them, and red hairlines
/// down the page: fine detail in both axes, like text on a list.
class _Page extends CustomPainter {
  const _Page();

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

/// The page with [strips] on it. They come with their own [Positioned].
Widget _scene(List<Widget> strips) => Directionality(
      textDirection: TextDirection.ltr,
      child: ColoredBox(
        color: const Color(0xFFFFFFFF),
        child: Stack(
          children: [
            const Positioned.fill(child: CustomPaint(painter: _Page())),
            ...strips,
          ],
        ),
      ),
    );

/// The engine runs every pass of the blur over the whole layer that the strip is
/// in. So a strip gets a small layer of its own. That must not show: the blur is
/// the same, and nothing changes outside of the strip.
///
/// Needs Impeller (`flutter test --enable-impeller`).
void main() {
  final skip = !ui.ImageFilter.isShaderFilterSupported;

  tearDown(() => ProgressiveBlur.debugOwnLayer = true);

  Future<void> setView(WidgetTester tester, Size size, double dpr) async {
    tester.view.devicePixelRatio = dpr;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    await tester.runAsync(ProgressiveBlur.preload);
  }

  /// The pixels of the [RepaintBoundary] with the key [root].
  Future<Uint8List> pixels(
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
    final bytes = (await tester.runAsync(image.toByteData))!;
    image.dispose();
    return bytes.buffer.asUint8List();
  }

  Future<Uint8List> capture(
    WidgetTester tester,
    Widget page, {
    bool ownLayer = true,
  }) async {
    ProgressiveBlur.debugOwnLayer = ownLayer;
    final root = GlobalKey();
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(RepaintBoundary(key: root, child: page));
    await tester.pumpAndSettle();
    return pixels(tester, root);
  }

  /// How far [a] and [b] are apart: on average inside of [strip] (the root of the
  /// mean square, in device pixels), and at most inside and outside of it.
  ({double average, int inside, int outside}) compare(
    WidgetTester tester,
    Uint8List a,
    Uint8List b,
    Rect strip,
  ) {
    final width = tester.view.physicalSize.width.round();
    var squares = 0;
    var inside = 0;
    var outside = 0;
    for (var i = 0; i < a.length; i++) {
      final d = (a[i] - b[i]).abs();
      if (d == 0) continue;
      final pixel = i ~/ 4;
      final at = Offset(pixel % width + 0.5, pixel ~/ width + 0.5);
      if (strip.contains(at)) {
        squares += d * d;
        inside = math.max(inside, d);
      } else {
        outside = math.max(outside, d);
      }
    }
    final count = strip.width * strip.height * 4;
    return (
      average: math.sqrt(squares / count),
      inside: inside,
      outside: outside,
    );
  }

  /// Checks that a page with [strips] is blurred the same way with and without
  /// layers of their own, and only inside of [strip].
  Future<void> check(
    WidgetTester tester,
    Widget Function(List<Widget> strips) page,
    List<Widget> strips,
    Rect strip,
  ) async {
    final sharp = await capture(tester, page(const []));
    final own = await capture(tester, page(strips));
    final plain = await capture(tester, page(strips), ownLayer: false);
    final changed = compare(tester, sharp, own, strip);
    expect(changed.inside, greaterThan(60), reason: 'the strip is blurred');
    expect(changed.outside, 0, reason: 'nothing changes outside of the strip');
    // SwiftShader, which renders these tests, rounds the positions where the passes
    // read, and the larger the layer is, the coarser. At a hairline in the sharp end
    // that makes a few levels.
    final different = compare(tester, plain, own, strip);
    expect(different.average, lessThan(0.6), reason: 'the blur is the same');
    expect(different.inside, lessThan(16), reason: 'the blur is the same');
  }

  /// A strip of 100 points at the edge where it is strong, or [inset] away from it.
  Widget strip(
    ProgressiveBlurDirection direction, {
    EdgeInsets inset = EdgeInsets.zero,
    BackdropKey? backdropKey,
  }) {
    const length = 100.0;
    return Positioned(
      left:
          direction == ProgressiveBlurDirection.rightToLeft ? null : inset.left,
      top: direction == ProgressiveBlurDirection.bottomToTop ? null : inset.top,
      right: direction == ProgressiveBlurDirection.leftToRight
          ? null
          : inset.right,
      bottom: direction == ProgressiveBlurDirection.topToBottom
          ? null
          : inset.bottom,
      width: direction == ProgressiveBlurDirection.leftToRight ||
              direction == ProgressiveBlurDirection.rightToLeft
          ? length
          : null,
      height: direction == ProgressiveBlurDirection.topToBottom ||
              direction == ProgressiveBlurDirection.bottomToTop
          ? length
          : null,
      child: ProgressiveBlur(direction: direction, backdropKey: backdropKey),
    );
  }

  /// Where [strip] is in a view of [size] device pixels. Its edges are rounded to
  /// whole pixels.
  Rect rectOf(
    ProgressiveBlurDirection direction,
    Size size,
    double dpr, [
    EdgeInsets inset = EdgeInsets.zero,
  ]) {
    final l = inset.left * dpr;
    final t = inset.top * dpr;
    final r = size.width - inset.right * dpr;
    final b = size.height - inset.bottom * dpr;
    final length = 100 * dpr;
    final rect = switch (direction) {
      ProgressiveBlurDirection.topToBottom =>
        Rect.fromLTRB(l, t, r, t + length),
      ProgressiveBlurDirection.bottomToTop =>
        Rect.fromLTRB(l, b - length, r, b),
      ProgressiveBlurDirection.leftToRight =>
        Rect.fromLTRB(l, t, l + length, b),
      ProgressiveBlurDirection.rightToLeft =>
        Rect.fromLTRB(r - length, t, r, b),
    };
    return Rect.fromLTRB(
      rect.left.roundToDouble(),
      rect.top.roundToDouble(),
      rect.right.roundToDouble(),
      rect.bottom.roundToDouble(),
    );
  }

  for (final (dpr, size) in const [
    (1.0, Size(301, 401)),
    (2.0, Size(783, 1001)),
    (2.75, Size(1080, 1201)),
    (3.0, Size(1176, 1203)),
  ]) {
    for (final inset in const [
      EdgeInsets.zero,
      EdgeInsets.fromLTRB(20, 30, 40, 50),
      // Not on whole pixels at any of these device pixel ratios.
      EdgeInsets.fromLTRB(20.3, 30.7, 40.45, 50.2),
    ]) {
      for (final direction in ProgressiveBlurDirection.values) {
        testWidgets(
          'does not show, ${direction.name} at ${dpr}x, inset by $inset',
          skip: skip,
          (tester) async {
            await setView(tester, size, dpr);
            await check(
              tester,
              _scene,
              [strip(direction, inset: inset)],
              rectOf(direction, size, dpr, inset),
            );
          },
        );
      }
    }
  }

  testWidgets(
    'does not show where the strip reaches out of the page',
    skip: skip,
    (tester) async {
      const size = Size(900, 1200);
      await setView(tester, size, 3);
      for (final direction in ProgressiveBlurDirection.values) {
        const inset = EdgeInsets.all(-20);
        final rect = rectOf(direction, size, 3, inset);
        await check(
          tester,
          (strips) => ClipRect(child: _scene(strips)),
          [strip(direction, inset: inset)],
          rect,
        );
      }
    },
  );

  testWidgets(
    'does not show inside a clip that ends with the strip',
    skip: skip,
    (tester) async {
      const size = Size(900, 1200);
      await setView(tester, size, 3);
      for (final direction in ProgressiveBlurDirection.values) {
        const inset = EdgeInsets.fromLTRB(20, 30, 40, 50);
        final rect = rectOf(direction, size, 3, inset);
        await check(
          tester,
          _scene,
          [
            Positioned.fromRect(
              rect: Rect.fromLTRB(
                rect.left / 3,
                rect.top / 3,
                rect.right / 3,
                rect.bottom / 3,
              ),
              child: ClipRect(child: ProgressiveBlur(direction: direction)),
            ),
          ],
          rect,
        );
      }
    },
  );

  // For example a route that is pushed back behind a sheet, or a hero zoom.
  testWidgets(
    'does not show under an ancestor that scales the page',
    skip: skip,
    (tester) async {
      const size = Size(900, 1200);
      await setView(tester, size, 3);
      for (final direction in ProgressiveBlurDirection.values) {
        for (final scale in const [0.9, 1.1]) {
          final rect = rectOf(direction, size, 3);
          final centre = size.center(Offset.zero);
          Rect scaled(Rect r) => Rect.fromPoints(
                centre + (r.topLeft - centre) * scale,
                centre + (r.bottomRight - centre) * scale,
              );
          await check(
            tester,
            (strips) => ColoredBox(
              color: const Color(0xFFFFFFFF),
              child: ClipRect(
                child: Transform.scale(scale: scale, child: _scene(strips)),
              ),
            ),
            [strip(direction)],
            scaled(rect),
          );
        }
      }
    },
  );

  testWidgets(
    'is not used for a strip that is turned',
    skip: skip,
    (tester) async {
      const size = Size(900, 1200);
      await setView(tester, size, 3);
      final page = Transform.rotate(
        angle: 0.1,
        child: _scene([strip(ProgressiveBlurDirection.topToBottom)]),
      );
      final own = await capture(tester, page);
      final plain = await capture(tester, page, ownLayer: false);
      expect(own, plain);
      expect(tester.takeException(), isNull);
    },
  );

  // The layer of the lower strip reaches into the upper one, and it starts out as
  // a copy of the page as it was before the upper one was drawn.
  testWidgets(
    'leaves another strip alone that shares its backdrop',
    skip: skip,
    (tester) async {
      const size = Size(900, 636);
      await setView(tester, size, 3);
      final key = BackdropKey();
      final sharp = await capture(tester, _scene(const []));
      for (final (first, second) in const [
        (
          ProgressiveBlurDirection.topToBottom,
          ProgressiveBlurDirection.bottomToTop
        ),
        (
          ProgressiveBlurDirection.bottomToTop,
          ProgressiveBlurDirection.topToBottom
        ),
      ]) {
        final alone = await capture(tester, _scene([strip(first)]));
        final both = await capture(
          tester,
          _scene([
            strip(first, backdropKey: key),
            strip(second, backdropKey: key),
          ]),
        );
        final rect = rectOf(second, size, 3);
        expect(
          compare(tester, alone, both, rect).outside,
          0,
          reason: 'the first strip stays as it is',
        );
        expect(
          compare(tester, sharp, both, rect).inside,
          greaterThan(60),
          reason: 'the second one is blurred',
        );
      }
    },
  );

  // Everything the passes work with is counted from their own layer. So it doesn't
  // matter where an image of a part of the page begins.
  testWidgets(
    'does not show in an image of a part of the page',
    skip: skip,
    (tester) async {
      const size = Size(900, 1200);
      await setView(tester, size, 3);
      final root = GlobalKey();
      Widget part(EdgeInsets padding) => ColoredBox(
            color: const Color(0xFFFFFFFF),
            child: Padding(
              padding: padding,
              child: RepaintBoundary(
                key: root,
                child: _scene([
                  strip(ProgressiveBlurDirection.topToBottom),
                  strip(ProgressiveBlurDirection.bottomToTop),
                ]),
              ),
            ),
          );
      await tester.pumpWidget(
        part(const EdgeInsets.only(right: 40, bottom: 80)),
      );
      final expected = await pixels(tester, root);
      await tester.pumpWidget(
        part(const EdgeInsets.only(left: 40, top: 80)),
      );
      expect(await pixels(tester, root), expected);
    },
  );

  // By default, `toImage` makes images with a pixel ratio of 1, and so do golden tests.
  // The passes still work in steps that suit the screen, so this isn't exact.
  testWidgets(
    'does not show in an image with another pixel ratio',
    skip: skip,
    (tester) async {
      const page = Size(300, 400);
      for (final (screen, image) in const [
        (3.0, 1.0),
        (3.0, 2.0),
        (2.0, 1.0)
      ]) {
        for (final direction in ProgressiveBlurDirection.values) {
          final root = GlobalKey();
          await setView(tester, page * screen, screen);
          await tester.pumpWidget(
            RepaintBoundary(key: root, child: _scene([strip(direction)])),
          );
          final scaled = await pixels(tester, root, pixelRatio: image);
          await setView(tester, page * image, image);
          await tester.pumpWidget(
            RepaintBoundary(key: root, child: _scene([strip(direction)])),
          );
          final expected = await pixels(tester, root);
          final different = compare(
            tester,
            expected,
            scaled,
            rectOf(direction, page * image, image),
          );
          expect(different.average, lessThan(12), reason: '$direction');
          expect(different.outside, 0, reason: '$direction');
        }
      }
    },
  );

  group('when the strip moves', () {
    late GlobalKey root;

    /// A page whose strip moves with a retained layer: only the [Transform] is
    /// painted again.
    Widget moved(Offset offset, Widget still) => RepaintBoundary(
          key: root,
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: Stack(
              children: [
                Positioned.fill(child: _scene(const [])),
                Positioned.fill(
                  child: Transform.translate(offset: offset, child: still),
                ),
              ],
            ),
          ),
        );

    Widget still() => const RepaintBoundary(
          child: Stack(
            children: [
              Positioned(
                left: 30,
                top: 0,
                right: 30,
                height: 100,
                child: ProgressiveBlur(),
              ),
            ],
          ),
        );

    setUp(() => root = GlobalKey());

    RenderObject blur(WidgetTester tester) => tester.renderObject(
          find.byWidgetPredicate(
            (widget) => widget is LeafRenderObjectWidget,
          ),
        );

    testWidgets(
      'follows it in the same frame and without a repaint',
      skip: skip,
      (tester) async {
        await setView(tester, const Size(900, 1200), 3);
        for (final offset in const [
          Offset(0, 100),
          Offset(12.4, 250.3),
          Offset(-50, 40),
          Offset.zero,
        ]) {
          await tester.pumpWidget(const SizedBox());
          await tester.pumpWidget(moved(offset, still()));
          final expected = await pixels(tester, root);

          await tester.pumpWidget(const SizedBox());
          final strip = still();
          await tester.pumpWidget(moved(const Offset(0, 180), strip));
          await tester.pumpWidget(moved(offset, strip));
          expect(blur(tester).debugNeedsPaint, isFalse);
          expect(tester.binding.hasScheduledFrame, isFalse);
          expect(await pixels(tester, root), expected, reason: '$offset');
        }
      },
    );

    testWidgets(
      'keeps its layers for as long as they are right',
      skip: skip,
      (tester) async {
        await setView(tester, const Size(900, 1200), 3);
        final strip = still();
        await tester.pumpWidget(moved(const Offset(0, 100), strip));
        Layer child() => blur(tester).debugLayer!.firstChild!;
        final first = child();
        // By whole pixels, so that the layer has the same place under the strip.
        await tester.pumpWidget(moved(const Offset(0, 104), strip));
        expect(child(), same(first));
        await tester.pumpWidget(moved(const Offset(0, 104.1), strip));
        expect(child(), isNot(same(first)));
      },
    );
  });

  testWidgets(
    'only an image ends with a backdrop filter that is not inside another one',
    skip: skip,
    (tester) async {
      await setView(tester, const Size(900, 1200), 3);
      final root = GlobalKey();
      await tester.pumpWidget(
        RepaintBoundary(
          key: root,
          child: _scene([strip(ProgressiveBlurDirection.topToBottom)]),
        ),
      );
      ContainerLayer layer() => tester
          .renderObject(
            find.byWidgetPredicate(
              (widget) => widget is LeafRenderObjectWidget,
            ),
          )
          .debugLayer!;
      expect(layer().firstChild, same(layer().lastChild));
      await pixels(tester, root);
      expect(layer().firstChild, isNot(same(layer().lastChild)));
      // The next frame doesn't pay for it.
      tester.binding.scheduleFrame();
      await tester.pump();
      expect(layer().firstChild, same(layer().lastChild));
    },
  );
}
