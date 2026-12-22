import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:liquid_glass_widgets/src/renderer/progressive_blur_geometry.dart';

import 'progressive_blur_harness.dart';

/// An image of a card has to show the card, and nothing of what is around it on the page.
///
/// Needs Impeller (`flutter test --enable-impeller`).
void main() {
  final skip = !ui.ImageFilter.isShaderFilterSupported;

  /// A strip of [length] points at the edge where it is strong.
  Widget strip(ProgressiveBlurDirection direction, {double length = 70}) =>
      Positioned(
        left: direction == ProgressiveBlurDirection.rightToLeft ? null : 0,
        top: direction == ProgressiveBlurDirection.bottomToTop ? null : 0,
        right: direction == ProgressiveBlurDirection.leftToRight ? null : 0,
        bottom: direction == ProgressiveBlurDirection.topToBottom ? null : 0,
        width: direction.isVertical ? null : length,
        height: direction.isVertical ? length : null,
        child: ProgressiveBlur(direction: direction),
      );

  void expectAlike(
    WidgetTester tester,
    Uint8List expected,
    Uint8List actual,
    Size size,
    String reason,
  ) {
    final different = compare(
      tester,
      expected,
      actual,
      Offset.zero & size,
      width: size.width.round(),
    );
    expect(different.average, lessThan(0.6), reason: reason);
    expect(different.inside, lessThan(16), reason: reason);
  }

  testWidgets(
    'does not depend on what is around it',
    skip: skip,
    (tester) async {
      await setView(tester, const Size(600, 900), 3);
      final cards = <String, Widget Function(Widget child)>{
        'plain': (child) => child,
        'in a group': (child) => Opacity(opacity: 0.997, child: child),
        'with round corners': (child) => ClipRRect(
              borderRadius: BorderRadius.circular(18),
              clipBehavior: Clip.antiAliasWithSaveLayer,
              child: child,
            ),
      };
      final places = <String, Widget Function(Widget card)>{
        'scrolled halfway out of view': (card) => ListView(
              controller: ScrollController(initialScrollOffset: 60),
              children: [
                UnconstrainedBox(alignment: Alignment.topLeft, child: card),
                const SizedBox(height: 900),
              ],
            ),
        'past the end of the view': (card) =>
            Transform.translate(offset: const Offset(90, 260), child: card),
        'out of view': (card) =>
            Transform.translate(offset: const Offset(-40, -500), child: card),
        'turned': (card) => Transform.rotate(angle: 0.3, child: card),
        'mirrored': (card) => Transform.flip(flipX: true, child: card),
        'scaled': (card) => Transform.scale(scale: 0.4, child: card),
        'scaled as an image': (card) => Transform.scale(
              scale: 1.3,
              filterQuality: FilterQuality.medium,
              child: card,
            ),
        'in a clip': (card) => ClipRRect(
              borderRadius: BorderRadius.circular(30),
              child: Align(widthFactor: 0.6, heightFactor: 0.5, child: card),
            ),
        'in a group': (card) => Opacity(opacity: 0.5, child: card),
        'between two pixels': (card) => Padding(
              padding: const EdgeInsets.only(left: 10.5, top: 7.5),
              child: card,
            ),
      };
      const size = Size(150, 140);
      for (final direction in ProgressiveBlurDirection.values) {
        for (final MapEntry(key: name, value: card) in cards.entries) {
          Future<Uint8List> imageIn(
            Widget Function(Widget card) place,
          ) async {
            final root = GlobalKey();
            await tester.pumpWidget(const SizedBox());
            await tester.pumpWidget(
              Directionality(
                textDirection: TextDirection.ltr,
                child: OverflowBox(
                  alignment: Alignment.topLeft,
                  maxWidth: 200,
                  maxHeight: 300,
                  minWidth: 0,
                  minHeight: 0,
                  child: place(
                    RepaintBoundary(
                      key: root,
                      child: SizedBox.fromSize(
                        size: size,
                        child: card(dashedPage([strip(direction)])),
                      ),
                    ),
                  ),
                ),
              ),
            );
            return imageOf(tester, root);
          }

          final expected = await imageIn((card) => card);
          for (final MapEntry(key: where, value: place) in places.entries) {
            expectAlike(
              tester,
              expected,
              await imageIn(place),
              size * 3,
              '$name, $where, $direction',
            );
          }
        }
      }
    },
  );

  // Only the engine knows where such an image ends, and it can leave out a part of every
  // layer.
  testWidgets(
    'keeps its brightness if it only shows a part of the strip',
    skip: skip,
    (tester) async {
      await setView(tester, const Size(900, 1200), 3);
      const grey = 0xF0;
      for (final direction in ProgressiveBlurDirection.values) {
        final root = GlobalKey();
        await tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.ltr,
            child: RepaintBoundary(
              key: root,
              child: ColoredBox(
                color: const Color.fromARGB(255, grey, grey, grey),
                child: Stack(children: [strip(direction, length: 140)]),
              ),
            ),
          ),
        );
        final page = tester.renderObject(find.byKey(root)).debugLayer!;
        final centre = switch (direction) {
          ProgressiveBlurDirection.topToBottom => const Offset(60, 40),
          ProgressiveBlurDirection.bottomToTop => const Offset(60, 360),
          ProgressiveBlurDirection.leftToRight => const Offset(40, 60),
          ProgressiveBlurDirection.rightToLeft => const Offset(260, 60),
        };
        // This is how a glass button looks at what is under it.
        for (final pixelRatio in const [0.1, 0.25, 0.5, 3.0]) {
          final image = (page as OffsetLayer).toImageSync(
            Rect.fromCenter(center: centre, width: 44, height: 44),
            pixelRatio: pixelRatio,
          );
          final bytes = (await tester.runAsync(image.toByteData))!;
          image.dispose();
          final reason = '$direction, at $pixelRatio';
          for (var i = 0; i < bytes.lengthInBytes; i += 4) {
            expect(bytes.getUint8(i), closeTo(grey, 2), reason: reason);
            expect(bytes.getUint8(i + 3), 255, reason: reason);
          }
        }
      }
    },
  );

  testWidgets(
    'can be larger than the screen',
    skip: skip,
    (tester) async {
      const size = Size(600, 900);
      await setView(tester, size, 3);
      for (final direction in const [
        ProgressiveBlurDirection.topToBottom,
        ProgressiveBlurDirection.bottomToTop,
      ]) {
        for (final top in const [270.0, 500.0]) {
          Widget page({required bool isImage}) {
            final snapshot = SnapshotController(allowSnapshotting: isImage);
            final scroll = ScrollController(initialScrollOffset: top - 50);
            addTearDown(snapshot.dispose);
            addTearDown(scroll.dispose);
            return Directionality(
              textDirection: TextDirection.ltr,
              child: SingleChildScrollView(
                controller: scroll,
                child: SnapshotWidget(
                  controller: snapshot,
                  child: SizedBox(
                    height: 900,
                    child: dashedPage([
                      Positioned(
                        left: 0,
                        right: 0,
                        top: top,
                        height: 100,
                        child: ProgressiveBlur(direction: direction),
                      ),
                    ]),
                  ),
                ),
              ),
            );
          }

          await tester.pumpWidget(const SizedBox());
          final live = await frameOf(tester, page(isImage: false));
          await tester.pumpWidget(const SizedBox());
          final still = await frameOf(tester, page(isImage: true));
          // The page itself comes out a tiny bit different.
          final different = compare(
              tester, live, still, const Rect.fromLTWH(0, 150, 600, 300));
          expect(different.average, lessThan(0.6), reason: '$direction, $top');
          expect(different.inside, lessThan(16), reason: '$direction, $top');
        }
      }
    },
  );

  // Frames are composited in the same phase in which the page is painted.
  testWidgets(
    'can be made while the page is painted, as by a loupe',
    skip: skip,
    (tester) async {
      const size = Size(600, 900);
      await setView(tester, size, 3);
      for (final direction in ProgressiveBlurDirection.values) {
        final card = GlobalKey();
        final turn = ValueNotifier(0);
        addTearDown(turn.dispose);
        final frame = await (() async {
          final page = Directionality(
            textDirection: TextDirection.ltr,
            child: Column(
              children: [
                SizedBox(
                  height: 140,
                  child: Transform.translate(
                    offset: const Offset(20, 0),
                    child: RepaintBoundary(
                      key: card,
                      child: ClipRect(child: dashedPage([strip(direction)])),
                    ),
                  ),
                ),
                SizedBox(
                  height: 140,
                  child: RepaintBoundary(
                    child: CustomPaint(
                      painter: _Loupe(card, turn),
                      size: Size.infinite,
                    ),
                  ),
                ),
              ],
            ),
          );
          await tester.pumpWidget(framePage(page));
          turn.value = 1;
          await tester.pump();
          return frameDuring(tester, () {
            tester.binding.scheduleFrame();
            return tester.pump();
          });
        })();
        // The card on the page is cut on the right.
        var squares = 0.0;
        var count = 0;
        for (var y = 0; y < 420; y++) {
          for (var x = 0; x < 400; x++) {
            final d = frame[(y * 600 + x + 60) * 4] -
                frame[((y + 420) * 600 + x) * 4];
            squares += d * d;
            count++;
          }
        }
        expect(
          math.sqrt(squares / count),
          lessThan(direction.isVertical ? 0.6 : 3),
          reason: '$direction',
        );
      }
    },
  );
}

/// Shows an image of [card] that it takes while it is painted.
class _Loupe extends CustomPainter {
  _Loupe(this.card, this.turn) : super(repaint: turn);

  final GlobalKey card;
  final ValueNotifier<int> turn;

  @override
  void paint(Canvas canvas, Size size) {
    if (turn.value == 0) return;
    final image =
        (card.currentContext!.findRenderObject()! as RenderRepaintBoundary)
            .toImageSync(pixelRatio: 3);
    canvas
      ..scale(1 / 3)
      ..drawImage(image, Offset.zero, Paint());
    image.dispose();
  }

  @override
  bool shouldRepaint(_Loupe oldDelegate) => false;
}
