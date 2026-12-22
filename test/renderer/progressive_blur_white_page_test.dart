import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:liquid_glass_widgets/src/renderer/progressive_blur_geometry.dart';
import 'package:liquid_glass_widgets/src/renderer/render_progressive_blur.dart';

import 'progressive_blur_harness.dart';

/// A white page has to stay white under the blur. If a pass reads what the one before didn't
/// write, or something that isn't part of the page, it becomes grey there.
///
/// Needs Impeller (`flutter test --enable-impeller`).
void main() {
  final skip = !ui.ImageFilter.isShaderFilterSupported;

  tearDown(() => RenderProgressiveBlur.debugOwnLayer = true);

  Widget strip(ProgressiveBlurDirection direction, {double length = 100}) =>
      Positioned(
        left: direction == ProgressiveBlurDirection.rightToLeft ? null : 0,
        top: direction == ProgressiveBlurDirection.bottomToTop ? null : 0,
        right: direction == ProgressiveBlurDirection.leftToRight ? null : 0,
        bottom: direction == ProgressiveBlurDirection.topToBottom ? null : 0,
        width: direction.isVertical ? null : length,
        height: direction.isVertical ? length : null,
        child: ProgressiveBlur(direction: direction),
      );

  Widget white(List<Widget> strips) => ColoredBox(
        color: const Color(0xFFFFFFFF),
        child: Stack(textDirection: TextDirection.ltr, children: strips),
      );

  /// The darkest value of any channel in [part] of a frame, and where it is.
  (int, String) darkest(Uint8List frame, Rect part, int width) {
    var value = 255;
    var where = '';
    for (var y = part.top.ceil(); y < part.bottom; y++) {
      for (var x = part.left.ceil(); x < part.right; x++) {
        for (var channel = 0; channel < 4; channel++) {
          final here = frame[(y * width + x) * 4 + channel];
          if (here < value) (value, where) = (here, 'at $x, $y');
        }
      }
    }
    return (value, where);
  }

  /// SwiftShader, which renders these tests, doesn't read exactly where it should. That can
  /// be [off] by a level or two next to an edge.
  void expectWhite(
    Uint8List frame,
    Rect part,
    int width,
    String reason, {
    int off = 0,
  }) {
    final (value, where) = darkest(frame, part, width);
    expect(value, greaterThanOrEqualTo(255 - off), reason: '$reason, $where');
  }

  testWidgets('stays white', skip: skip, (tester) async {
    const size = Size(600, 900);
    await setView(tester, size, 3);
    for (final direction in ProgressiveBlurDirection.values) {
      // The lengths with and without squeezed lines, and one that covers most of the page.
      for (final length in const [30.0, 100.0, 170.0]) {
        for (final ownLayer in const [true, false]) {
          RenderProgressiveBlur.debugOwnLayer = ownLayer;
          final root = GlobalKey();
          final page = RepaintBoundary(
            key: root,
            child: white([strip(direction, length: length)]),
          );
          final reason = '$direction, $length long, own layer: $ownLayer';
          final frame = await frameOf(tester, page);
          expectWhite(
            frame,
            Offset.zero & size,
            600,
            reason,
            off: direction.isVertical ? 0 : 2,
          );
          final image = await imageOf(tester, root);
          expectWhite(
            image,
            Offset.zero & size,
            600,
            '$reason, in an image',
            off: 2,
          );
        }
      }
    }
  });

  // Only a few pixels of its strip can be seen at first, or of a card in a list.
  testWidgets(
    'stays white in a sheet that comes in over a dark page',
    skip: skip,
    (tester) async {
      const size = Size(600, 900);
      await setView(tester, size, 3);
      final groups = <String, Widget Function(Widget child)>{
        'BackdropFilter': (child) => ClipRect(
              child: BackdropFilter(
                filter: ui.ImageFilter.blur(sigmaX: 4, sigmaY: 4),
                child: child,
              ),
            ),
        'saveLayer': (child) => ClipRect(
              clipBehavior: Clip.antiAliasWithSaveLayer,
              child: child,
            ),
        'the page': (child) => child,
      };
      for (final direction in ProgressiveBlurDirection.values) {
        for (final MapEntry(key: name, value: group) in groups.entries) {
          for (final part in const [1.0, 2.0, 4.0, 8.0, 12.0, 30.0, 60.0]) {
            // The strong edge comes first, and then the sharp one.
            for (final isStrongFirst in const [true, false]) {
              final comesFrom = isStrongFirst
                  ? switch (direction) {
                      ProgressiveBlurDirection.topToBottom => Offset(0, part),
                      ProgressiveBlurDirection.bottomToTop => Offset(0, -part),
                      ProgressiveBlurDirection.leftToRight => Offset(part, 0),
                      ProgressiveBlurDirection.rightToLeft => Offset(-part, 0),
                    }
                  : switch (direction) {
                      ProgressiveBlurDirection.topToBottom => Offset(0, -part),
                      ProgressiveBlurDirection.bottomToTop => Offset(0, part),
                      ProgressiveBlurDirection.leftToRight => Offset(-part, 0),
                      ProgressiveBlurDirection.rightToLeft => Offset(part, 0),
                    };
              // What can be seen of it.
              final place = Rect.fromLTWH(
                comesFrom.dx > 0
                    ? 200 - comesFrom.dx
                    : comesFrom.dx < 0
                        ? -200 - comesFrom.dx
                        : 0,
                comesFrom.dy > 0
                    ? 300 - comesFrom.dy
                    : comesFrom.dy < 0
                        ? -300 - comesFrom.dy
                        : 0,
                200,
                300,
              );
              final frame = await frameOf(
                tester,
                ColoredBox(
                  color: const Color(0xFF202020),
                  child: Stack(
                    textDirection: TextDirection.ltr,
                    children: [
                      Positioned.fromRect(
                        rect: place,
                        child: group(white([strip(direction)])),
                      ),
                    ],
                  ),
                ),
              );
              expectWhite(
                frame,
                Rect.fromPoints(place.topLeft * 3, place.bottomRight * 3)
                    .intersect(Offset.zero & size),
                600,
                '$part of $direction in $name, strong edge first: '
                '$isStrongFirst',
                off: 2,
              );
            }
          }
        }
      }
    },
  );

  // For example an end drawer. The clip begins between two pixels, and the page ends where
  // the view does.
  testWidgets(
    'stays white with round corners in between two pixels',
    skip: skip,
    (tester) async {
      const size = Size(525, 788);
      const ratio = 2.625;
      await setView(tester, size, ratio);
      for (final direction in ProgressiveBlurDirection.values) {
        for (final isGroup in const [true, false]) {
          for (var i = 0; i < 8; i++) {
            final left = 60 + i * 0.37;
            final top = 80 + i * 0.29;
            final frame = await frameOf(
              tester,
              Stack(
                textDirection: TextDirection.ltr,
                children: [
                  Positioned(
                    left: left,
                    top: top,
                    width: size.width / ratio - left + 40,
                    height: size.height / ratio - top + 40,
                    child: Opacity(
                      opacity: isGroup ? 0.999 : 1,
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(20),
                        child: white([strip(direction, length: 60)]),
                      ),
                    ),
                  ),
                ],
              ),
            );
            // The first row and column can be cut by the clip.
            final page = Rect.fromLTRB(
              (left * ratio).ceilToDouble() + 1,
              (top * ratio).ceilToDouble() + 1,
              size.width,
              size.height,
            );
            final reason = '$direction, $left, $top, in a group: $isGroup';
            // Without the round corner.
            final corner = (20 * ratio).ceilToDouble();
            for (final part in [
              Rect.fromLTRB(
                page.left + corner,
                page.top,
                page.right,
                page.bottom,
              ),
              Rect.fromLTRB(
                page.left,
                page.top + corner,
                page.right,
                page.bottom,
              ),
            ]) {
              expectWhite(frame, part, 525, reason, off: isGroup ? 1 : 0);
            }
          }
        }
      }
    },
  );

  // The last pixel of a strip that a clip cuts there belongs to it.
  testWidgets(
    'leaves no row sharp at the edge of a clip',
    skip: skip,
    (tester) async {
      const size = Size(300, 400);
      await setView(tester, size, 1);
      for (final top in const [100.0, 100.25, 100.4986, 100.5, 100.75]) {
        final frame = await frameOf(
          tester,
          Stack(
            textDirection: TextDirection.ltr,
            children: [
              const Positioned.fill(child: CustomPaint(painter: _Columns())),
              Positioned(
                left: 0,
                right: 0,
                top: top,
                height: 200,
                child: ClipRect(
                  child: Stack(
                    textDirection: TextDirection.ltr,
                    children: [strip(ProgressiveBlurDirection.topToBottom)],
                  ),
                ),
              ),
            ],
          ),
        );
        // The columns are gone from the first row on that the engine shows.
        final first = top.round();
        int contrast(int row) {
          var low = 255;
          var high = 0;
          for (var x = 100; x < 200; x++) {
            final value = frame[(row * 300 + x) * 4];
            low = math.min(low, value);
            high = math.max(high, value);
          }
          return high - low;
        }

        expect(contrast(first - 1), 255, reason: '$top');
        expect(contrast(first), lessThan(4), reason: '$top');
      }
    },
  );
}

/// Black and white columns of one pixel.
class _Columns extends CustomPainter {
  const _Columns();

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawColor(const Color(0xFFFFFFFF), BlendMode.src);
    final black = Paint()..color = const Color(0xFF000000);
    for (var x = 0.0; x < size.width; x += 2) {
      canvas.drawRect(Rect.fromLTWH(x, 0, 1, size.height), black);
    }
  }

  @override
  bool shouldRepaint(_Columns oldDelegate) => false;
}
