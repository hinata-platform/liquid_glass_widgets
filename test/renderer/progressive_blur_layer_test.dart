import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:liquid_glass_widgets/src/renderer/progressive_blur_geometry.dart';
import 'package:liquid_glass_widgets/src/renderer/render_progressive_blur.dart';

import 'progressive_blur_harness.dart';

/// The engine runs every pass of the blur but the last one over the whole layer that the
/// strip is in. So a strip gets a small layer of its own. That must not show: the blur is
/// the same, and nothing changes outside of the strip.
///
/// Needs Impeller (`flutter test --enable-impeller`).
void main() {
  group('a layer of its own', _tests);
}

void _tests() {
  final skip = !ui.ImageFilter.isShaderFilterSupported;

  tearDown(() => RenderProgressiveBlur.debugOwnLayer = true);

  /// What a frame that shows [page] puts on the screen.
  Future<Uint8List> frame(
    WidgetTester tester,
    Widget page, {
    bool ownLayer = true,
    Duration elapsed = Duration.zero,
  }) async {
    RenderProgressiveBlur.debugOwnLayer = ownLayer;
    await tester.pumpWidget(const SizedBox());
    return frameOf(tester, page, elapsed: elapsed);
  }

  /// The image that `toImage` makes of [page].
  Future<Uint8List> image(WidgetTester tester, Widget page) async {
    RenderProgressiveBlur.debugOwnLayer = true;
    final root = GlobalKey();
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(RepaintBoundary(key: root, child: page));
    return imageOf(tester, root);
  }

  /// Checks that a page with [strips] is blurred the same way with and without
  /// layers of their own, in a frame and in an image, and only inside of [strip].
  Future<void> check(
    WidgetTester tester,
    Widget Function(List<Widget> strips) page,
    List<Widget> strips,
    Rect strip,
  ) async {
    final sharp = await frame(tester, page(const []));
    final own = await frame(tester, page(strips));
    final plain = await frame(tester, page(strips), ownLayer: false);
    final changed = compare(tester, sharp, own, strip);
    expect(changed.inside, greaterThan(60), reason: 'the strip is blurred');
    expect(changed.outside, 0, reason: 'nothing changes outside of the strip');
    // SwiftShader, which renders these tests, rounds the positions where the passes
    // read, and the larger the layer is, the coarser. At a hairline in the sharp end
    // that makes a few levels.
    final different = compare(tester, plain, own, strip);
    expect(different.average, lessThan(0.6), reason: 'the blur is the same');
    expect(different.inside, lessThan(16), reason: 'the blur is the same');
    final asImage = await image(tester, page(strips));
    final inImage = compare(tester, own, asImage, strip);
    expect(inImage.average, lessThan(0.6), reason: 'an image shows the same');
    expect(inImage.inside, lessThan(16), reason: 'an image shows the same');
    final sharpImage = await image(tester, page(const []));
    expect(compare(tester, sharpImage, asImage, strip).outside, 0);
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
      width: direction.isVertical ? null : length,
      height: direction.isVertical ? length : null,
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
  ]) =>
      wholePixels(
        progressiveBlurSlice(
          (inset * dpr).deflateRect(Offset.zero & size),
          0,
          100 * dpr,
          direction,
        ),
      );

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
              dashedPage,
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
          (strips) => ClipRect(child: dashedPage(strips)),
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
          dashedPage,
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
                child: Transform.scale(scale: scale, child: dashedPage(strips)),
              ),
            ),
            [strip(direction)],
            scaled(rect),
          );
        }
      }
    },
  );

  // With a filter quality, the engine draws the page at its own size, and scales that
  // image. A page behind a CupertinoSheetRoute is pushed back like this.
  group('in a page that is scaled as an image', () {
    const size = Size(600, 900);

    /// A part of the view with [page] in it, which can be larger than that.
    Widget scaled(
      Widget page, {
      required double scale,
      Offset offset = Offset.zero,
      EdgeInsets padding = EdgeInsets.zero,
      Clip clip = Clip.none,
      FilterQuality? filterQuality = FilterQuality.medium,
    }) =>
        ColoredBox(
          color: const Color(0xFFFFFFFF),
          child: Padding(
            padding: padding,
            child: ClipRect(
              clipBehavior: clip,
              child: OverflowBox(
                minWidth: size.width / 3,
                maxWidth: size.width / 3,
                minHeight: size.height / 3,
                maxHeight: size.height / 3,
                child: Transform.translate(
                  offset: offset,
                  child: Transform.scale(
                    scale: scale,
                    filterQuality: filterQuality,
                    child: page,
                  ),
                ),
              ),
            ),
          ),
        );

    testWidgets('does not show', skip: skip, (tester) async {
      await setView(tester, size, 3);
      for (final (scale, offset, inset, from) in const [
        (0.9, Offset.zero, 0.0, 0.0),
        // The engine cuts a backdrop filter where the view would end if the page was not
        // scaled. So the first 33 rows of this one are not blurred at all.
        (0.9, Offset(0, -40), 0.0, 34.0),
        (1.2, Offset(-20, 25), 60.0, 0.0),
      ]) {
        for (final direction in ProgressiveBlurDirection.values) {
          // The dashes go past the edge of the page, but not in an image of it.
          final page = ClipRect(
            child: dashedPage([
              strip(direction, inset: EdgeInsets.all(inset)),
            ]),
          );
          final root = GlobalKey();
          await tester.pumpWidget(RepaintBoundary(key: root, child: page));
          final boundary =
              root.currentContext!.findRenderObject()! as RenderRepaintBoundary;
          final image = boundary.toImageSync(pixelRatio: 3);
          addTearDown(image.dispose);
          final different = compare(
            tester,
            await frame(
              tester,
              scaled(
                RawImage(image: image, scale: 3),
                scale: scale,
                offset: offset,
              ),
            ),
            await frame(tester, scaled(page, scale: scale, offset: offset)),
            Rect.fromLTRB(0, from, 600, 900),
          );
          expect(
            different.average,
            lessThan(0.7),
            reason: '$direction, $scale, $offset',
          );
        }
      }
    });

    // Then the blur mirrors what is left of the page. That looks different from an image of
    // all of it, but not from a page that is scaled without a filter quality.
    testWidgets(
      'does not show where the view cuts off its strong end',
      skip: skip,
      (tester) async {
        await setView(tester, size, 3);
        for (final direction in ProgressiveBlurDirection.values) {
          // How many of the 100 points of the strip are cut off. Of the strong part, only
          // the last few pixels are left of the second one.
          for (final cut in const [30.0, 65.0]) {
            final offset = switch (direction) {
              ProgressiveBlurDirection.topToBottom => Offset(0, 30 - cut * 1.2),
              ProgressiveBlurDirection.bottomToTop => Offset(0, cut * 1.2 - 30),
              ProgressiveBlurDirection.leftToRight => Offset(20 - cut * 1.2, 0),
              ProgressiveBlurDirection.rightToLeft => Offset(cut * 1.2 - 20, 0),
            };
            Widget page(FilterQuality? filterQuality) => ColoredBox(
                  color: const Color(0xFFFFFFFF),
                  child: Transform(
                    transform:
                        Matrix4.translationValues(offset.dx, offset.dy, 0)
                          ..multiply(Matrix4.diagonal3Values(1.2, 1.2, 1)),
                    alignment: Alignment.center,
                    filterQuality: filterQuality,
                    child: dashedPage([strip(direction)]),
                  ),
                );
            // The outermost pixels of such a page can stay sharp, and where the blur is
            // weak, the engine draws the page itself a bit different.
            final strong = progressiveBlurSlice(
              (Offset.zero & size).deflate(3),
              0,
              cut == 30 ? 120 : 24,
              direction,
            );
            final different = compare(
              tester,
              await frame(tester, page(null)),
              await frame(tester, page(FilterQuality.medium)),
              strong,
            );
            final reason = '$cut points of $direction';
            expect(different.average, lessThan(1.5), reason: reason);
            expect(different.inside, lessThan(16), reason: reason);
          }
        }
      },
    );

    // The clip counts in the pixels of the screen, and not in those of the page.
    testWidgets('does not show in a small clip', skip: skip, (tester) async {
      await setView(tester, size, 3);
      const clip = Rect.fromLTRB(20, 40, 170, 250);
      const all = Rect.fromLTRB(5, 5, 195, 295);
      for (final direction in ProgressiveBlurDirection.values) {
        // So the strong end can be seen.
        final offset = switch (direction) {
          ProgressiveBlurDirection.topToBottom => const Offset(60, 35),
          ProgressiveBlurDirection.leftToRight => const Offset(60, 35),
          ProgressiveBlurDirection.bottomToTop => const Offset(-60, -45),
          ProgressiveBlurDirection.rightToLeft => const Offset(-60, -45),
        };
        Widget page(FilterQuality? filterQuality) => scaled(
              Transform.translate(
                offset: offset,
                filterQuality: filterQuality,
                child: dashedPage([
                  strip(direction, inset: const EdgeInsets.all(5)),
                ]),
              ),
              scale: 1,
              padding: const EdgeInsets.fromLTRB(20, 40, 30, 50),
              clip: Clip.hardEdge,
              filterQuality: null,
            );
        // The engine draws the page itself a bit different, so this is only for the part
        // where nothing is left of its lines.
        final strong = progressiveBlurSlice(all, 0, 40, direction)
            .shift(offset)
            .intersect(clip);
        expect(strong.isEmpty, isFalse, reason: '$direction');
        final different = compare(
          tester,
          await frame(tester, page(null)),
          await frame(tester, page(FilterQuality.medium)),
          Rect.fromPoints(strong.topLeft * 3, strong.bottomRight * 3)
              .deflate(3),
        );
        expect(different.average, lessThan(1), reason: '$direction');
        expect(different.inside, lessThan(16), reason: '$direction');
      }
    });

    // With a clip, the engine draws the whole page a fraction of a pixel away from where
    // it is without one. So this only checks where the strip begins and ends.
    testWidgets('stays in place inside a clip', skip: skip, (tester) async {
      await setView(tester, size, 3);
      const page = Rect.fromLTWH(0, 0, 200, 300);
      const padding = EdgeInsets.fromLTRB(20.4, 30.7, 11.3, 10.9);
      for (final offset in const [Offset(-20, 25), Offset(-14.6, 18.3)]) {
        for (final direction in ProgressiveBlurDirection.values) {
          for (final strip in [
            // In the middle of what can be seen.
            progressiveBlurSlice(
              const Rect.fromLTRB(60, 70, 160, 170),
              0,
              100,
              direction,
            ),
            // At the edge of the page, so the clip cuts all edges but the sharp one.
            progressiveBlurSlice(page, 0, 100, direction),
          ]) {
            Widget shown({required bool isBlurred}) => scaled(
                  dashedPage([
                    if (isBlurred)
                      Positioned.fromRect(
                        rect: strip,
                        child: ProgressiveBlur(
                          maxSigma: 6,
                          falloff: 2,
                          direction: direction,
                        ),
                      ),
                  ]),
                  scale: 1.2,
                  offset: offset,
                  padding: padding,
                  clip: Clip.hardEdge,
                );
            final centre = padding.deflateRect(page).center + offset;
            Rect onScreen(Rect rect) => Rect.fromPoints(
                  (centre + (rect.topLeft - page.center) * 1.2) * 3,
                  (centre + (rect.bottomRight - page.center) * 1.2) * 3,
                ).inflate(2).intersect(Offset.zero & size);
            final sharp = await frame(tester, shown(isBlurred: false));
            final blurred = await frame(tester, shown(isBlurred: true));
            final reason = '$strip, $direction, $offset';
            final all = compare(tester, sharp, blurred, onScreen(strip));
            expect(all.average, greaterThan(10), reason: reason);
            expect(all.outside, 0, reason: reason);
            // At the sharp end, the blur is too weak to be seen.
            final end = progressiveBlurSlice(strip, 88, 100, direction);
            expect(
              compare(tester, sharp, blurred, onScreen(end)).average,
              lessThan(4),
              reason: reason,
            );
          }
        }
      }
    });
  });

  testWidgets(
    'does not show in a page that is scaled to the pixels of another screen',
    skip: skip,
    (tester) async {
      const size = Size(600, 900);
      Future<Uint8List> shown(
        ProgressiveBlurDirection direction,
        double devicePixelRatio,
      ) async {
        await setView(tester, size, devicePixelRatio);
        return frame(
          tester,
          Transform.scale(
            scale: 2 / devicePixelRatio,
            alignment: Alignment.topLeft,
            child: OverflowBox(
              alignment: Alignment.topLeft,
              minWidth: size.width / 2,
              maxWidth: size.width / 2,
              minHeight: size.height / 2,
              maxHeight: size.height / 2,
              child: dashedPage([strip(direction)]),
            ),
          ),
        );
      }

      for (final direction in ProgressiveBlurDirection.values) {
        final different = compare(
          tester,
          await shown(direction, 2),
          await shown(direction, 3),
          Offset.zero & size,
        );
        expect(different.average, lessThan(0.6), reason: '$direction');
        expect(different.inside, lessThan(16), reason: '$direction');
      }
    },
  );

  // Such a strip can't have a layer of its own. The blur is along the axis of the screen
  // that comes closest.
  testWidgets(
    'is not used for a strip that is turned',
    skip: skip,
    (tester) async {
      const size = Size(900, 1200);
      await setView(tester, size, 3);
      for (final (name, transform, blurred) in [
        (
          'a bit',
          Matrix4.rotationZ(0.1),
          const Rect.fromLTRB(-50, 0, 950, 450),
        ),
        // The engine doesn't get the clip of a backdrop filter right here.
        (
          'away from the screen',
          Matrix4.rotationX(0.6),
          Offset.zero & size,
        ),
        (
          'in space',
          Matrix4.identity()
            ..setEntry(3, 2, 0.001)
            ..rotateX(0.6),
          const Rect.fromLTRB(-150, 0, 1050, 450),
        ),
      ]) {
        Widget page(List<Widget> strips) => Transform(
              transform: transform,
              alignment: Alignment.center,
              child: dashedPage(strips),
            );
        final sharp = await frame(tester, page(const []));
        final strips = [strip(ProgressiveBlurDirection.topToBottom)];
        final own = await frame(tester, page(strips));
        expect(own, await frame(tester, page(strips), ownLayer: false));
        final changed = compare(tester, sharp, own, blurred);
        expect(changed.inside, greaterThan(60), reason: name);
        expect(changed.outside, 0, reason: name);
      }
    },
  );

  testWidgets(
    'does not show where the page is mirrored or turned by a quarter',
    skip: skip,
    (tester) async {
      const size = Size(900, 900);
      await setView(tester, size, 3);
      // Where the pixel comes from that ends up at x and y.
      final transforms = <String, (Matrix4, (int, int) Function(int x, int y))>{
        'mirrored': (Matrix4.diagonal3Values(-1, 1, 1), (x, y) => (899 - x, y)),
        'upside down': (
          Matrix4.diagonal3Values(1, -1, 1),
          (x, y) => (x, 899 - y),
        ),
        'turned': (
          Matrix4(0, 1, 0, 0, -1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1),
          (x, y) => (y, 899 - x),
        ),
        'turned the other way': (
          Matrix4(0, -1, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1),
          (x, y) => (899 - y, x),
        ),
      };
      for (final direction in ProgressiveBlurDirection.values) {
        final page = dashedPage([strip(direction)]);
        final straight = await frame(tester, page);
        for (final MapEntry(key: name, value: (matrix, source))
            in transforms.entries) {
          final shown = await frame(
            tester,
            Transform(
              transform: matrix,
              alignment: Alignment.center,
              child: page,
            ),
          );
          final back = Uint8List(shown.length);
          for (var y = 0; y < 900; y++) {
            for (var x = 0; x < 900; x++) {
              final (fromX, fromY) = source(x, y);
              for (var channel = 0; channel < 4; channel++) {
                back[(fromY * 900 + fromX) * 4 + channel] =
                    shown[(y * 900 + x) * 4 + channel];
              }
            }
          }
          final different =
              compare(tester, straight, back, rectOf(direction, size, 3));
          // The page itself has edges between two pixels, which aren't symmetric.
          expect(different.average, lessThan(0.6), reason: '$name, $direction');
        }
      }
    },
  );

  testWidgets(
    'does not show in a page that scrolls',
    skip: skip,
    (tester) async {
      await setView(tester, const Size(600, 900), 3);
      for (final direction in ProgressiveBlurDirection.values) {
        for (final offset in const [0.0, 37.4, 80.0, 170.2]) {
          final controller = ScrollController(initialScrollOffset: offset);
          addTearDown(controller.dispose);
          Widget page(Widget strip) => dashedPage([
                Positioned.fill(
                  child: ListView(
                    controller: controller,
                    padding: const EdgeInsets.only(top: 40, bottom: 400),
                    children: [SizedBox(height: 160, child: strip)],
                  ),
                ),
              ]);
          final blur = ProgressiveBlur(direction: direction);
          final sharp = await frame(tester, page(const SizedBox()));
          final own = await frame(tester, page(blur));
          final plain = await frame(tester, page(blur), ownLayer: false);
          final strip = Rect.fromLTRB(
            0,
            ((40 - offset) * 3).roundToDouble(),
            600,
            ((200 - offset) * 3).roundToDouble(),
          );
          final reason = '$direction, $offset';
          final changed = compare(tester, sharp, own, strip);
          expect(changed.inside, greaterThan(60), reason: reason);
          expect(changed.outside, 0, reason: reason);
          final different = compare(tester, plain, own, strip);
          expect(different.average, lessThan(0.6), reason: reason);
          expect(different.inside, lessThan(16), reason: reason);
        }
      }
    },
  );

  testWidgets(
    'does not depend on a BackdropKey',
    skip: skip,
    (tester) async {
      await setView(tester, const Size(600, 900), 3);
      Widget page(ProgressiveBlurDirection direction, [BackdropKey? key]) =>
          dashedPage([strip(direction, backdropKey: key)]);
      for (final ownLayer in const [true, false]) {
        for (final direction in ProgressiveBlurDirection.values) {
          final expected =
              await frame(tester, page(direction), ownLayer: ownLayer);
          // The second key comes to a strip that is already there.
          for (final key in [BackdropKey(), BackdropKey()]) {
            expect(await frameOf(tester, page(direction, key)), expected);
            // Only one of the filters reads the page.
            expect(
              tester.layers
                  .whereType<BackdropFilterLayer>()
                  .where((layer) => layer.backdropKey == key),
              hasLength(1),
              reason: '$direction, own layer: $ownLayer',
            );
          }
        }
      }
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
      final sharp = await frame(tester, dashedPage(const []));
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
        final alone = await frame(tester, dashedPage([strip(first)]));
        final both = await frame(
          tester,
          dashedPage([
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
                child: dashedPage([
                  strip(ProgressiveBlurDirection.topToBottom),
                  strip(ProgressiveBlurDirection.bottomToTop),
                ]),
              ),
            ),
          );
      await tester.pumpWidget(
        part(const EdgeInsets.only(right: 40, bottom: 80)),
      );
      final expected = await imageOf(tester, root);
      await tester.pumpWidget(
        part(const EdgeInsets.only(left: 40, top: 80)),
      );
      expect(await imageOf(tester, root), expected);
    },
  );

  // Only the engine knows where such an image ends.
  testWidgets(
    'does not show in an image that ends with the strip',
    skip: skip,
    (tester) async {
      await setView(tester, const Size(600, 900), 3);
      for (final direction in ProgressiveBlurDirection.values) {
        final size =
            direction.isVertical ? const Size(160, 104) : const Size(104, 160);
        final root = GlobalKey();
        // In the middle of the screen, so that there is a page around it.
        Widget page({required bool isClipped}) {
          final card = dashedPage([strip(direction)]);
          return Center(
            child: SizedBox.fromSize(
              size: size,
              child: RepaintBoundary(
                key: root,
                child: isClipped ? ClipRect(child: card) : card,
              ),
            ),
          );
        }

        await tester.pumpWidget(page(isClipped: true));
        final expected = await imageOf(tester, root);
        await tester.pumpWidget(page(isClipped: false));
        final different = compare(
          tester,
          expected,
          await imageOf(tester, root),
          Offset.zero & size * 3,
          width: (size.width * 3).round(),
        );
        expect(different.average, lessThan(0.6), reason: '$direction');
        expect(different.inside, lessThan(16), reason: '$direction');
      }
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
            RepaintBoundary(key: root, child: dashedPage([strip(direction)])),
          );
          final scaled = await imageOf(tester, root, pixelRatio: image);
          await setView(tester, page * image, image);
          await tester.pumpWidget(
            RepaintBoundary(key: root, child: dashedPage([strip(direction)])),
          );
          final expected = await imageOf(tester, root);
          final different = compare(
            tester,
            expected,
            scaled,
            rectOf(direction, page * image, image),
          );
          final reason = '$direction, $screen to $image';
          expect(different.average, lessThan(3), reason: reason);
          expect(different.outside, 0, reason: reason);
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
                Positioned.fill(child: dashedPage(const [])),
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
          find.byType(RawProgressiveBlur),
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
          final expected = await frame(tester, moved(offset, still()));

          await tester.pumpWidget(const SizedBox());
          final strip = still();
          Widget page(Offset offset) => framePage(moved(offset, strip));
          await tester.pumpWidget(page(const Offset(0, 180)));
          final actual = await frameDuring(
            tester,
            () => tester.pumpWidget(page(offset)),
          );
          expect(blur(tester).debugNeedsPaint, isFalse);
          expect(tester.binding.hasScheduledFrame, isFalse);
          expect(actual, expected, reason: '$offset');
        }
      },
    );

    testWidgets(
      'keeps its layers for as long as they are right',
      skip: skip,
      (tester) async {
        await setView(tester, const Size(900, 1200), 3);
        Layer child() => blur(tester).debugLayer!.firstChild!;
        final strip = still();
        await tester.pumpWidget(moved(const Offset(0, 100), strip));
        final first = child();
        tester.binding.scheduleFrame();
        await tester.pump();
        expect(child(), same(first));
        await tester.pumpWidget(moved(const Offset(0, 104), strip));
        expect(child(), isNot(same(first)));

        // In a group, nothing is counted from the page. So it only matters where between
        // two pixels the strip begins.
        final inGroup = Opacity(opacity: 0.997, child: strip);
        await tester.pumpWidget(moved(const Offset(0, 33.7), inGroup));
        final second = child();
        await tester.pumpWidget(moved(const Offset(0, 81.7), inGroup));
        expect(child(), same(second));
        await tester.pumpWidget(moved(const Offset(0, 81.8), inGroup));
        expect(child(), isNot(same(second)));
      },
    );

    // The engine keeps textures for the next frame, but only of the same size.
    testWidgets(
      'keeps the size of its layers for many frames',
      skip: skip,
      (tester) async {
        await setView(tester, const Size(900, 1200), 3);
        for (final opacity in const [1.0, 0.997]) {
          final strip = Opacity(opacity: opacity, child: still());
          final sizes = {<Size>{}, <Size>{}};
          const frames = 60;
          for (var i = 0; i < frames; i++) {
            await tester.pumpWidget(moved(Offset(i * -4.0, 100), strip));
            final own = blur(tester).debugLayer!.firstChild! as ClipPathLayer;
            final inner = (own.firstChild! as BackdropFilterLayer).firstChild!
                as ClipRectLayer;
            sizes.first.add(wholePixels(
              Offset.zero & own.clipPath!.getBounds().size * 3,
            ).size);
            sizes.last.add(wholePixels(
              Offset.zero & inner.clipRect!.size * 3,
            ).size);
          }
          for (final some in sizes) {
            expect(
              some.length,
              inInclusiveRange(2, frames ~/ 6),
              reason: 'opacity $opacity',
            );
          }
        }
      },
    );
  });

  /// Checks that [page] looks like [expected], in a frame and in an image.
  Future<void> checkLike(
    WidgetTester tester,
    Widget page,
    Widget expected,
    Rect strip, {
    Duration elapsed = Duration.zero,
    double average = 0.6,
    String? reason,
  }) async {
    final shown = await frame(tester, expected, elapsed: elapsed);
    final actual = await frame(tester, page, elapsed: elapsed);
    final different = compare(tester, shown, actual, strip);
    expect(different.average, lessThan(average), reason: reason);
    expect(different.inside, lessThan(16), reason: reason);
    expect(different.outside, 0, reason: reason);
  }

  // The engine cuts a layer to what the clips around it leave. Some of them don't tell
  // the render tree about it.
  testWidgets(
    'does not show inside any kind of clip',
    skip: skip,
    (tester) async {
      await setView(tester, const Size(600, 900), 3);
      for (final direction in const [
        ProgressiveBlurDirection.topToBottom,
        ProgressiveBlurDirection.bottomToTop,
      ]) {
        final blur = ProgressiveBlur(direction: direction);
        Widget page(Widget child) => dashedPage([
              Positioned(left: 0, top: 80, right: 0, child: child),
            ]);
        // 60 of the 100 points of the strip, from one that everybody knows.
        Widget cut(Alignment alignment) => page(
              SizedBox(
                height: 60,
                child: ClipRect(
                  child: OverflowBox(
                    alignment: alignment,
                    minHeight: 100,
                    maxHeight: 100,
                    child: blur,
                  ),
                ),
              ),
            );
        const strip = Rect.fromLTWH(0, 240, 600, 180);
        for (final alignment in const [
          Alignment.topCenter,
          Alignment.center,
          Alignment.bottomCenter,
        ]) {
          await checkLike(
            tester,
            page(_Growing(alignment: alignment, child: blur)),
            cut(alignment),
            strip,
            elapsed: const Duration(seconds: 1),
            reason: 'AnimatedSize, $direction, $alignment',
          );
          await checkLike(
            tester,
            page(
              SizedBox(
                height: 60,
                child: FittedBox(
                  fit: BoxFit.cover,
                  alignment: alignment,
                  clipBehavior: Clip.hardEdge,
                  child: SizedBox(width: 200, height: 100, child: blur),
                ),
              ),
            ),
            cut(alignment),
            strip,
            reason: 'FittedBox, $direction, $alignment',
          );
        }
        await checkLike(
          tester,
          page(
            SizedBox(
              height: 60,
              child: OverflowBox(
                alignment: Alignment.bottomCenter,
                minHeight: 100,
                maxHeight: 100,
                child: ClipRect(clipper: const _FromTop(40), child: blur),
              ),
            ),
          ),
          cut(Alignment.bottomCenter),
          strip,
          reason: 'CustomClipper, $direction',
        );
      }
    },
  );

  // A clip without anti-aliasing ends on whole pixels, one with it can end between two.
  testWidgets(
    'stays in place inside a clip that begins between two pixels',
    skip: skip,
    (tester) async {
      await setView(tester, const Size(600, 900), 3);
      for (final (radius, behavior) in const [
        (0.0, Clip.hardEdge),
        (0.0, Clip.antiAlias),
        (12.0, Clip.antiAlias),
      ]) {
        // The engine rounds the last eighth of a pixel up, and only there does it matter how
        // exactly.
        for (final px in [
          for (var i = 0; i < 8; i++) i / 8,
          for (var i = 0; i < 8; i++) 0.88 + i / 64,
        ]) {
          Widget page({required bool isBlurred}) => dashedPage([
                Positioned(
                  left: (60 + px) / 3,
                  top: (120 + px) / 3,
                  width: 140,
                  height: 160,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(radius),
                    clipBehavior: behavior,
                    child: Stack(
                      children: [
                        if (isBlurred)
                          const Positioned(
                            left: -10,
                            top: -20,
                            right: 0,
                            height: 100,
                            child: ProgressiveBlur(maxSigma: 6, falloff: 2),
                          ),
                      ],
                    ),
                  ),
                ),
              ]);
          // The last rows of the strip, where the blur is too weak to be seen.
          final different = compare(
            tester,
            await frame(tester, page(isBlurred: false)),
            await frame(tester, page(isBlurred: true)),
            const Rect.fromLTRB(90, 332, 440, 356),
          );
          expect(
            different.average,
            lessThan(4),
            reason: '$behavior, radius $radius, $px px',
          );
        }
      }
    },
  );

  // The engine draws all of these into a layer of their own, and nobody knows exactly
  // how large that is.
  testWidgets(
    'does not show in a group',
    skip: skip,
    (tester) async {
      await setView(tester, const Size(400, 600), 2);
      const shadow = BoxDecoration(
        color: Color(0xFFFFFFFF),
        boxShadow: [BoxShadow(blurRadius: 24, spreadRadius: 6)],
      );
      final groups = <String, Widget Function(Widget child)>{
        'Opacity': (child) => Opacity(opacity: 0.997, child: child),
        'ShaderMask': (child) => ShaderMask(
              blendMode: BlendMode.dstIn,
              shaderCallback: (bounds) => const LinearGradient(
                colors: [Color(0xFFFFFFFF), Color(0xFFFFFFFF)],
              ).createShader(bounds),
              child: child,
            ),
        'saveLayer': (child) => ClipRect(
              clipBehavior: Clip.antiAliasWithSaveLayer,
              child: child,
            ),
        'BackdropFilter': (child) => ClipRect(
              child: BackdropFilter(
                filter: ui.ImageFilter.blur(sigmaX: 0.01, sigmaY: 0.01),
                child: child,
              ),
            ),
        'Transform': (child) => Transform.translate(
              offset: Offset.zero,
              filterQuality: FilterQuality.none,
              child: child,
            ),
        'ImageFiltered': (child) => ImageFiltered(
              imageFilter: ui.ImageFilter.matrix(Matrix4.identity().storage),
              child: child,
            ),
        'ColorFiltered': (child) => ColorFiltered(
              colorFilter:
                  const ColorFilter.mode(Color(0x00000000), BlendMode.dst),
              child: child,
            ),
      };
      for (final (field, hasShadow) in const [
        (Rect.fromLTWH(0, 40, 200, 250), false),
        (Rect.fromLTWH(30, 50, 150, 200), true),
      ]) {
        for (final part in const [0.4, 1.0]) {
          for (final direction in const [
            ProgressiveBlurDirection.topToBottom,
            ProgressiveBlurDirection.bottomToTop,
          ]) {
            final isDown = direction == ProgressiveBlurDirection.topToBottom;
            final height = field.height * part;
            Widget page(Widget Function(Widget child) group) => ColoredBox(
                  color: const Color(0xFFFFFFFF),
                  child: Stack(
                    children: [
                      Positioned.fromRect(
                        rect: field,
                        child: group(
                          DecoratedBox(
                            decoration:
                                hasShadow ? shadow : const BoxDecoration(),
                            child: dashedPage([
                              Positioned(
                                left: 0,
                                right: 0,
                                top: isDown ? 0 : null,
                                bottom: isDown ? null : 0,
                                height: height,
                                child: ProgressiveBlur(direction: direction),
                              ),
                            ]),
                          ),
                        ),
                      ),
                    ],
                  ),
                );
            final expected = await frame(tester, page((child) => child));
            for (final MapEntry(key: name, value: group) in groups.entries) {
              final different = compare(
                tester,
                expected,
                await frame(tester, page(group)),
                Rect.fromLTWH(
                  field.left * 2,
                  (isDown ? field.top : field.bottom - height) * 2,
                  field.width * 2,
                  height * 2,
                ),
              );
              final reason = '$name, $part of $field, $direction';
              expect(different.average, lessThan(1), reason: reason);
              expect(different.inside, lessThan(16), reason: reason);
            }
          }
        }
      }
    },
  );

  // The box of the group stays where it is.
  testWidgets(
    'does not show where something has been moved in a group',
    skip: skip,
    (tester) async {
      await setView(tester, const Size(400, 600), 2);
      final groups = <String, Widget Function(Widget child)>{
        'FadeTransition': (child) => FadeTransition(
              opacity: const AlwaysStoppedAnimation(0.997),
              child: child,
            ),
        'BackdropFilter': (child) => BackdropFilter(
              filter: ui.ImageFilter.matrix(Matrix4.identity().storage),
              child: child,
            ),
      };
      final moves = <String, Widget Function(Widget child)>{
        'SlideTransition': (child) => SlideTransition(
              position: const AlwaysStoppedAnimation(Offset(0.1, -0.2)),
              child: child,
            ),
        'ScaleTransition': (child) => ScaleTransition(
              scale: const AlwaysStoppedAnimation(1.25),
              child: child,
            ),
      };
      for (final direction in ProgressiveBlurDirection.values) {
        Widget page(Widget Function(Widget child) around) => ColoredBox(
              color: const Color(0xFF00FF00),
              child: Center(
                child: around(
                  SizedBox(
                    width: 120,
                    height: 160,
                    child: ClipRect(child: dashedPage([strip(direction)])),
                  ),
                ),
              ),
            );
        for (final MapEntry(key: name, value: group) in groups.entries) {
          for (final MapEntry(key: how, value: move) in moves.entries) {
            final different = compare(
              tester,
              await frame(tester, page((child) => move(group(child)))),
              await frame(tester, page((child) => group(move(child)))),
              const Rect.fromLTWH(0, 0, 400, 600),
            );
            final reason = '$how in $name, $direction';
            expect(different.average, lessThan(0.6), reason: reason);
            expect(different.inside, lessThan(16), reason: reason);
          }
        }
      }
    },
  );

  // Past the end of a group, there is nothing that could be blurred.
  testWidgets(
    'ends where the group ends that it is in',
    skip: skip,
    (tester) async {
      await setView(tester, const Size(400, 600), 2);
      // Its edges are between two pixels, so what is around it shows through there.
      const field = Rect.fromLTWH(30.3, 50.2, 139.4, 199.3);
      for (final direction in ProgressiveBlurDirection.values) {
        Widget page({required bool isClipped, bool isBlurred = true}) {
          final group = Opacity(
            opacity: 0.997,
            child: Stack(
              textDirection: TextDirection.ltr,
              clipBehavior: Clip.none,
              children: [
                Positioned.fill(child: dashedPage(const [])),
                if (isBlurred)
                  strip(direction, inset: const EdgeInsets.all(-20)),
              ],
            ),
          );
          return ColoredBox(
            color: const Color(0xFF00FF00),
            child: Stack(
              textDirection: TextDirection.ltr,
              children: [
                Positioned.fromRect(
                  rect: field,
                  child: isClipped ? ClipRect(child: group) : group,
                ),
              ],
            ),
          );
        }

        final around = Rect.fromLTRB(
          field.left * 2,
          field.top * 2,
          field.right * 2,
          field.bottom * 2,
        );
        expect(
          compare(
            tester,
            await frame(tester, page(isClipped: false, isBlurred: false)),
            await frame(tester, page(isClipped: false)),
            touchedPixels(around),
          ).outside,
          0,
          reason: 'nothing changes around the group, $direction',
        );
        for (final (name, show) in [('frame', frame), ('image', image)]) {
          final different = compare(
            tester,
            await show(tester, page(isClipped: true)),
            await show(tester, page(isClipped: false)),
            coveredPixels(around),
          );
          final reason = '$direction in $name';
          expect(different.average, lessThan(0.6), reason: reason);
          expect(different.inside, lessThan(16), reason: reason);
        }
      }
    },
  );

  group('next to the rounded corners of a clip', () {
    /// Checks that [strip] looks the same with rounded corners as without, close to the
    /// corners but inside of them.
    Future<void> checkCorners(
      WidgetTester tester,
      Widget Function(Widget child) around, {
      required double average,
    }) async {
      await setView(tester, const Size(400, 600), 2);
      for (final direction in ProgressiveBlurDirection.values) {
        Widget page(Widget Function(Widget child) clip) => ColoredBox(
              color: const Color(0xFFFFFFFF),
              child: clip(around(dashedPage([strip(direction)]))),
            );
        final square = await frame(
          tester,
          page((child) => ClipRect(child: child)),
        );
        final radius = BorderRadius.circular(40);
        for (final (name, clip) in [
          (
            'ClipRRect',
            (Widget child) => ClipRRect(borderRadius: radius, child: child),
          ),
          (
            'ClipRSuperellipse',
            (Widget child) =>
                ClipRSuperellipse(borderRadius: radius, child: child),
          ),
        ]) {
          final rounded = await frame(tester, page(clip));
          for (final corner in const [
            Rect.fromLTWH(28, 28, 60, 60),
            Rect.fromLTWH(312, 28, 60, 60),
            Rect.fromLTWH(28, 512, 60, 60),
            Rect.fromLTWH(312, 512, 60, 60),
          ]) {
            expect(
              compare(tester, square, rounded, corner).average,
              lessThan(average),
              reason: '$name, $direction, $corner',
            );
          }
        }
      }
    }

    // The blur doesn't read past them, but it still reads almost all of the rest.
    testWidgets(
      'changes little',
      skip: skip,
      (tester) => checkCorners(tester, (child) => child, average: 3),
    );

    // The engine cuts them off when it draws the finished group.
    testWidgets(
      'reads past them if they are around the group that it is in',
      skip: skip,
      (tester) => checkCorners(
        tester,
        (child) => Opacity(opacity: 0.997, child: child),
        average: 0.6,
      ),
    );
  });

  group('in a SnapshotWidget', () {
    Widget page(
      Offset offset, {
      bool isImage = false,
      SnapshotPainter? painter,
    }) {
      final controller = SnapshotController(allowSnapshotting: isImage);
      addTearDown(controller.dispose);
      final child = dashedPage([
        Positioned(
          left: offset.dx,
          right: -offset.dx,
          top: offset.dy,
          height: 100,
          child: const ProgressiveBlur(),
        ),
      ]);
      if (painter == null) {
        return SnapshotWidget(controller: controller, child: child);
      }
      addTearDown(painter.dispose);
      return SnapshotWidget(
        controller: controller,
        painter: painter,
        child: child,
      );
    }

    // For example a bar that hides while the page scrolls.
    testWidgets(
      'does not show where the strip reaches out of the page',
      skip: skip,
      (tester) async {
        await setView(tester, const Size(600, 900), 3);
        for (final offset in const [
          Offset.zero,
          Offset(0, -50),
          Offset(-40, 0),
          Offset(40, -20),
        ]) {
          final live = await frame(tester, page(offset));
          final still = await frame(tester, page(offset, isImage: true));
          final strip = (offset & const Size(200, 100))
              .intersect(const Rect.fromLTWH(0, 0, 200, 300));
          final different = compare(
            tester,
            live,
            still,
            Rect.fromLTRB(
              strip.left * 3,
              strip.top * 3,
              strip.right * 3,
              strip.bottom * 3,
            ),
          );
          expect(different.average, lessThan(0.6), reason: '$offset');
          expect(different.inside, lessThan(16), reason: '$offset');
          // The page itself comes out a tiny bit different as well.
          expect(different.outside, lessThan(3), reason: '$offset');
        }
      },
    );

    // This is how ZoomPageTransitionsBuilder scales a page if it can't use an image.
    testWidgets(
      'does not show where the painter moves and scales the page',
      skip: skip,
      (tester) async {
        await setView(tester, const Size(600, 900), 3);
        for (final scale in const [0.9, 1.1]) {
          await checkLike(
            tester,
            page(Offset.zero, painter: _Scaled(scale)),
            Transform.scale(scale: scale, child: page(Offset.zero)),
            const Rect.fromLTWH(0, 0, 600, 900),
            reason: '$scale',
          );
        }
      },
    );
  });

  // AnimatedSampler of package:flutter_shaders works like this.
  testWidgets(
    'is complete in an image that a layer makes while a frame is composited',
    skip: skip,
    (tester) async {
      await setView(tester, const Size(300, 300), 1);
      addTearDown(_SamplerLayer.images.clear);
      for (var i = 0; i < 24; i++) {
        await tester.pumpWidget(
          _Sampler(
            child: dashedPage([strip(ProgressiveBlurDirection.values[i % 4])]),
          ),
        );
        for (final image in _SamplerLayer.images) {
          final bytes = (await tester.runAsync(image.toByteData))!;
          image.dispose();
          for (var alpha = 3; alpha < bytes.lengthInBytes; alpha += 4) {
            if (bytes.getUint8(alpha) != 255) {
              fail('Pixel ${alpha ~/ 4} of image $i is missing.');
            }
          }
        }
        _SamplerLayer.images.clear();
      }
    },
  );

  // For example a device preview.
  testWidgets(
    'does not depend on the device pixel ratio of the MediaQuery',
    skip: skip,
    (tester) async {
      await setView(tester, const Size(600, 900), 3);
      Widget page(double devicePixelRatio) => MediaQuery(
            data: MediaQueryData(devicePixelRatio: devicePixelRatio),
            child: dashedPage([strip(ProgressiveBlurDirection.topToBottom)]),
          );
      final expected = await frame(tester, page(3));
      expect(await frame(tester, page(1)), expected);
    },
  );

  testWidgets(
    'looks like that of a new strip after its widget has changed',
    skip: skip,
    (tester) async {
      await setView(tester, const Size(600, 900), 3);
      Widget strip({
        double sigma = 18,
        double falloff = 1.2,
        ProgressiveBlurDirection direction =
            ProgressiveBlurDirection.topToBottom,
        Rect rect = const Rect.fromLTWH(20, 40, 140, 100),
        BackdropKey? backdropKey,
      }) =>
          Positioned.fromRect(
            rect: rect,
            child: ProgressiveBlur(
              maxSigma: sigma,
              falloff: falloff,
              direction: direction,
              backdropKey: backdropKey,
            ),
          );
      final changes = {
        'sigma': (strip(), strip(sigma: 5)),
        'falloff': (strip(), strip(falloff: 3)),
        'falloff of a weak blur': (
          strip(sigma: 5),
          strip(sigma: 5, falloff: 3),
        ),
        for (final direction in ProgressiveBlurDirection.values.skip(1))
          '$direction': (strip(), strip(direction: direction)),
        'place': (
          strip(),
          strip(rect: const Rect.fromLTWH(33.3, 71.1, 140, 100)),
        ),
        'place by whole pixels': (
          strip(),
          strip(rect: const Rect.fromLTWH(30, 90, 140, 100)),
        ),
        'size': (strip(), strip(rect: const Rect.fromLTWH(20, 40, 100, 140))),
      };
      for (final MapEntry(key: name, value: (before, after))
          in changes.entries) {
        for (final opacity in const [1.0, 0.997]) {
          Widget page(Widget strip) =>
              Opacity(opacity: opacity, child: dashedPage([strip]));
          final expected = await frame(tester, page(after));
          final first = await frame(tester, page(before));
          final render = tester.renderObject(find.byType(RawProgressiveBlur));
          final actual = await frameOf(tester, page(after));
          final reason = '$name, $opacity';
          expect(
            tester.renderObject(find.byType(RawProgressiveBlur)),
            same(render),
            reason: reason,
          );
          expect(actual, expected, reason: reason);
          expect(actual, isNot(first), reason: reason);
        }
      }
    },
  );

  testWidgets(
    'comes and goes with the size of the strip',
    skip: skip,
    (tester) async {
      await setView(tester, const Size(600, 900), 3);
      Widget page(double height) => dashedPage([
            Positioned(
              left: 0,
              top: 0,
              right: 0,
              height: height,
              child: const ProgressiveBlur(),
            ),
          ]);
      final sharp = await frame(tester, dashedPage(const []));
      final blurred = await frame(tester, page(100));
      expect(await frameOf(tester, page(0)), sharp);
      expect(tester.layers.whereType<BackdropFilterLayer>(), hasLength(1));
      expect(await frameOf(tester, page(100)), blurred);
      expect(blurred, isNot(sharp));
    },
  );

  testWidgets(
    'does not have the page painted again when its sigma changes',
    skip: skip,
    (tester) async {
      await setView(tester, const Size(600, 900), 3);
      final painter = _Counting();
      Widget page(double sigma) => dashedPage([
            Positioned.fill(child: CustomPaint(painter: painter)),
            Positioned(
              left: 0,
              top: 0,
              right: 0,
              height: 100,
              child: ProgressiveBlur(maxSigma: sigma),
            ),
          ]);
      await frame(tester, page(18));
      final before = await frameOf(tester, page(17));
      final count = painter.count;
      final after = await frameOf(tester, page(4));
      expect(painter.count, count);
      expect(after, isNot(before));
    },
  );

  testWidgets(
    'costs nothing while the blur is too weak to be seen',
    skip: skip,
    (tester) async {
      await setView(tester, const Size(600, 900), 3);
      for (final (sigma, isBlurred) in const [
        (0.05, false),
        (double.nan, false),
        (double.infinity, false),
        (0.5, true),
      ]) {
        await tester.pumpWidget(
          dashedPage([
            Positioned.fill(child: ProgressiveBlur(maxSigma: sigma)),
          ]),
        );
        expect(
          tester.layers.whereType<BackdropFilterLayer>(),
          isBlurred ? isNotEmpty : isEmpty,
          reason: '$sigma',
        );
      }
    },
  );

  // For example an animation that swings past its end.
  testWidgets(
    'takes a falloff that makes no sense as 0',
    skip: skip,
    (tester) async {
      await setView(tester, const Size(600, 900), 3);
      Widget page(double falloff) => dashedPage([
            Positioned(
              left: 0,
              top: 0,
              right: 0,
              height: 100,
              child: ProgressiveBlur(falloff: falloff),
            ),
          ]);
      final expected = await frame(tester, page(0));
      expect(await frame(tester, page(-0.05)), expected);
      expect(await frame(tester, page(double.nan)), expected);
      expect(expected, isNot(await frame(tester, page(1))));
    },
  );

  testWidgets(
    'has no baseline',
    skip: skip,
    (tester) async {
      await setView(tester, const Size(600, 900), 3);
      await tester.pumpWidget(
        const Directionality(
          textDirection: TextDirection.ltr,
          child: Center(
            child: IntrinsicHeight(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                children: [
                  SizedBox(width: 100, height: 40, child: ProgressiveBlur()),
                  Text('Title'),
                ],
              ),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'only an image ends with a backdrop filter that is not inside another one',
    skip: skip,
    (tester) async {
      await setView(tester, const Size(900, 1200), 3);
      final root = GlobalKey();
      await tester.pumpWidget(
        RepaintBoundary(
          key: root,
          child: dashedPage([strip(ProgressiveBlurDirection.topToBottom)]),
        ),
      );
      ContainerLayer layer() => tester
          .renderObject(
            find.byType(RawProgressiveBlur),
          )
          .debugLayer!;
      expect(layer().firstChild, same(layer().lastChild));
      await imageOf(tester, root);
      expect(layer().firstChild, isNot(same(layer().lastChild)));
      // The next frame doesn't pay for it.
      tester.binding.scheduleFrame();
      await tester.pump();
      expect(layer().firstChild, same(layer().lastChild));
    },
  );
}

/// An [AnimatedSize] that grows from 20 to 100 points in two seconds.
class _Growing extends StatefulWidget {
  const _Growing({required this.alignment, required this.child});

  final Alignment alignment;
  final Widget child;

  @override
  State<_Growing> createState() => _GrowingState();
}

class _GrowingState extends State<_Growing> {
  bool _isOpen = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() => _isOpen = true);
    });
  }

  @override
  Widget build(BuildContext context) => AnimatedSize(
        duration: const Duration(seconds: 2),
        alignment: widget.alignment,
        child: SizedBox(height: _isOpen ? 100 : 20, child: widget.child),
      );
}

/// Cuts off the first [cut] points, and doesn't say so.
class _FromTop extends CustomClipper<Rect> {
  const _FromTop(this.cut);

  final double cut;

  @override
  Rect getClip(Size size) => Rect.fromLTRB(0, cut, size.width, size.height);

  @override
  Rect getApproximateClipRect(Size size) => Offset.zero & size;

  @override
  bool shouldReclip(_FromTop oldClipper) => cut != oldClipper.cut;
}

/// Scales the page around its centre, but only while it paints it.
class _Scaled extends SnapshotPainter {
  _Scaled(this.scale);

  final double scale;

  @override
  void paint(
    PaintingContext context,
    Offset offset,
    Size size,
    PaintingContextCallback painter,
  ) {
    final centre = size.center(Offset.zero);
    context.pushTransform(
      true,
      offset,
      Matrix4.translationValues(centre.dx, centre.dy, 0)
        ..multiply(Matrix4.diagonal3Values(scale, scale, 1))
        ..multiply(Matrix4.translationValues(-centre.dx, -centre.dy, 0)),
      painter,
    );
  }

  @override
  void paintSnapshot(
    PaintingContext context,
    Offset offset,
    Size size,
    ui.Image image,
    Size sourceSize,
    double pixelRatio,
  ) =>
      throw UnsupportedError('This painter is for a page without an image.');

  @override
  bool shouldRepaint(SnapshotPainter oldPainter) => false;
}

class _Sampler extends SingleChildRenderObjectWidget {
  const _Sampler({super.child});

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderSampler();
}

class _RenderSampler extends RenderProxyBox {
  @override
  bool get isRepaintBoundary => true;

  @override
  OffsetLayer updateCompositedLayer({
    required covariant _SamplerLayer? oldLayer,
  }) =>
      (oldLayer ?? _SamplerLayer())..size = size;
}

class _SamplerLayer extends OffsetLayer {
  static final List<ui.Image> images = [];

  Size size = Size.zero;

  @override
  bool get alwaysNeedsAddToScene => true;

  @override
  void addToScene(ui.SceneBuilder builder) {
    final children = ui.SceneBuilder();
    addChildrenToScene(children);
    final scene = children.build();
    images.add(scene.toImageSync(size.width.ceil(), size.height.ceil()));
    scene.dispose();
  }
}

class _Counting extends CustomPainter {
  int count = 0;

  @override
  void paint(Canvas canvas, Size size) => count++;

  @override
  bool shouldRepaint(_Counting oldDelegate) => false;
}
