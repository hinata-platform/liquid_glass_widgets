import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:liquid_glass_widgets/src/renderer/progressive_blur_geometry.dart';
import 'package:liquid_glass_widgets/types/progressive_blur_direction.dart';

const _size = 300.0;

/// A checkerboard of two-pixel fields, which any blur turns grey.
class _Checkerboard extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final black = Paint()..color = const Color(0xFF000000);
    for (var y = 0; y * 2 < size.height; y++) {
      for (var x = y % 2; x * 2 < size.width; x += 2) {
        canvas.drawRect(Rect.fromLTWH(x * 2, y * 2, 2, 2), black);
      }
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// The engine runs every blur pass but the last one over the whole layer that the strip is
/// in. A strip that has no layer of its own can have plenty of page around it, where
/// nothing of the blur is ever shown. The passes must leave it alone instead of
/// blurring it at full strength.
///
/// Needs Impeller (`flutter test --enable-impeller`).
void main() {
  final skip = !ui.ImageFilter.isShaderFilterSupported;

  for (final direction in ProgressiveBlurDirection.values) {
    for (final pass in [0, 2]) {
      testWidgets(
        'blurs nothing outside the strip, ${direction.name}, '
        '${pass == 0 ? 'along' : 'across'} the gradient',
        skip: skip,
        (tester) async {
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = const Size(_size, _size);
          addTearDown(tester.view.reset);

          const strip = Rect.fromLTRB(100, 100, 200, 200);
          final program = (await tester.runAsync(
            () => ui.FragmentProgram.fromAsset(
              'shaders/progressive_blur.frag',
            ),
          ))!;
          final shader = program.fragmentShader();
          addTearDown(shader.dispose);
          final uniforms = progressiveBlurUniforms(
            pass: pass,
            strip: strip,
            // Not known, so that the shader takes it as it is.
            layerSize: Size.zero,
            box: const Rect.fromLTWH(0, 0, _size, _size),
            sigma: 20,
            falloff: 1.2,
            direction: direction,
            split: 0,
          );
          for (var i = 0; i < uniforms.length; i++) {
            shader.setFloat(2 + i, uniforms[i]);
          }

          Future<ByteData> capture({required bool filtered}) async {
            final root = GlobalKey();
            Widget page = SizedBox.square(
              dimension: _size,
              child: ColoredBox(
                color: const Color(0xFFFFFFFF),
                child: CustomPaint(painter: _Checkerboard()),
              ),
            );
            if (filtered) {
              page = ImageFiltered(
                imageFilter: ui.ImageFilter.shader(shader),
                child: page,
              );
            }
            await tester.pumpWidget(RepaintBoundary(key: root, child: page));
            final boundary = root.currentContext!.findRenderObject()!
                as RenderRepaintBoundary;
            final image = (await tester.runAsync(boundary.toImage))!;
            addTearDown(image.dispose);
            return (await tester.runAsync(
              () => image.toByteData(format: ui.ImageByteFormat.rawRgba),
            ))!;
          }

          final before = await capture(filtered: false);
          final after = await capture(filtered: true);
          // Across the gradient, the pass expects the border that the engine puts
          // around the result of the one before. There is none here, so it reads one
          // pixel off at the very edge.
          final outside = strip.inflate(8);
          var changed = 0;
          var blurred = 0;
          for (var y = 2; y < _size - 2; y++) {
            for (var x = 2; x < _size - 2; x++) {
              final i = (y * _size.round() + x) * 4;
              final d = (before.getUint8(i) - after.getUint8(i)).abs();
              final at = Offset(x + 0.5, y + 0.5);
              if (strip.contains(at)) {
                if (d > 64) blurred++;
              } else if (!outside.contains(at) && d > 2) {
                changed++;
              }
            }
          }
          expect(changed, 0, reason: 'pixels changed outside the strip');
          expect(blurred, greaterThan(1000), reason: 'the strip is blurred');
        },
      );
    }
  }
}
