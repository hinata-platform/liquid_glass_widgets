import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:liquid_glass_widgets/widgets/effects/progressive_blur.dart';

/// Tests for [ProgressiveBlur].
///
/// The real graduated blur is a GPU fragment shader, which only Impeller runs as an image
/// filter. So by default, these tests see the documented **uniform-blur fallback**
/// (`ClipRect` > `BackdropFilter`). With `flutter test --enable-impeller` the shader path
/// runs instead, and that one pushes its backdrop layer from a render object, with no
/// `BackdropFilter` widget in the tree. These tests therefore assert the
/// backend-independent contract and count backdrop layers, not widgets: passthrough at
/// `maxSigma <= 0`, a backdrop filter when blurring (the shader path gives the strip a
/// layer of its own, so it can be two), no glass ancestor required, and an idempotent,
/// non-throwing [ProgressiveBlur.preload].
///
/// The numbers for the shader are in test/renderer/progressive_blur_geometry_test.dart, and
/// what it draws in the other progressive_blur tests there.
void main() {
  /// How many backdrop filters the frame composites, whichever path drew them.
  int backdropFilters(WidgetTester tester) =>
      tester.layers.whereType<BackdropFilterLayer>().length;

  Widget host(Widget child) => MaterialApp(
        home: Scaffold(
          body: Stack(
            children: [
              const Positioned.fill(child: ColoredBox(color: Colors.blue)),
              Positioned(top: 0, left: 0, right: 0, height: 96, child: child),
            ],
          ),
        ),
      );

  testWidgets('renders a backdrop filter when blurring', (tester) async {
    await tester.pumpWidget(host(const ProgressiveBlur(maxSigma: 20)));
    await tester.pump();

    expect(find.byType(ProgressiveBlur), findsOneWidget);
    // Either the shader filter or the uniform fallback — both draw through
    // backdrop filters inside a clip.
    expect(backdropFilters(tester), greaterThanOrEqualTo(1));
    expect(tester.layers.whereType<ClipRectLayer>(), isNotEmpty);
  });

  testWidgets('maxSigma <= 0 is a passthrough (no backdrop filter)',
      (tester) async {
    await tester.pumpWidget(host(const ProgressiveBlur(maxSigma: 0)));
    await tester.pump();

    expect(find.byType(ProgressiveBlur), findsOneWidget);
    expect(backdropFilters(tester), 0);
  });

  testWidgets('dropping maxSigma to 0 removes the backdrop filter',
      (tester) async {
    await tester.pumpWidget(host(const ProgressiveBlur(maxSigma: 20)));
    await tester.pump();
    expect(backdropFilters(tester), greaterThanOrEqualTo(1));

    await tester.pumpWidget(host(const ProgressiveBlur(maxSigma: 0)));
    await tester.pump();
    expect(backdropFilters(tester), 0);
  });

  testWidgets('needs no LiquidGlassLayer / glass ancestor', (tester) async {
    // Deliberately mounted bare — no wrap(), no LiquidGlassLayer.
    await tester.pumpWidget(
      const Directionality(
        textDirection: TextDirection.ltr,
        child: SizedBox(
          width: 300,
          height: 96,
          child: ProgressiveBlur(maxSigma: 16),
        ),
      ),
    );
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(find.byType(ProgressiveBlur), findsOneWidget);
  });

  testWidgets('honours the direction without throwing', (tester) async {
    for (final dir in ProgressiveBlurDirection.values) {
      await tester
          .pumpWidget(host(ProgressiveBlur(maxSigma: 18, direction: dir)));
      await tester.pump();
      expect(tester.takeException(), isNull);
    }
    // All four edges are exposed.
    expect(ProgressiveBlurDirection.values, hasLength(4));
  });

  test('preload is idempotent and never throws', () async {
    // Safe to await repeatedly.
    await ProgressiveBlur.preload();
    await ProgressiveBlur.preload();
  });

  testWidgets('negative maxSigma is also a passthrough', (tester) async {
    await tester.pumpWidget(host(const ProgressiveBlur(maxSigma: -5)));
    await tester.pump();
    expect(backdropFilters(tester), 0);
  });

  testWidgets('custom falloff parameter renders without error', (tester) async {
    await tester.pumpWidget(
      host(const ProgressiveBlur(maxSigma: 20, falloff: 2.5)),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(backdropFilters(tester), greaterThanOrEqualTo(1));
  });

  testWidgets('widget can be removed from tree without error', (tester) async {
    await tester.pumpWidget(host(const ProgressiveBlur(maxSigma: 20)));
    await tester.pump();
    expect(find.byType(ProgressiveBlur), findsOneWidget);

    // Replace with an empty container — triggers dispose().
    await tester.pumpWidget(host(const SizedBox.shrink()));
    await tester.pump();
    expect(find.byType(ProgressiveBlur), findsNothing);
    expect(tester.takeException(), isNull);
  });

  test('ProgressiveBlurDirection has exactly 4 values', () {
    expect(ProgressiveBlurDirection.values, hasLength(4));
    expect(ProgressiveBlurDirection.values, [
      ProgressiveBlurDirection.topToBottom,
      ProgressiveBlurDirection.bottomToTop,
      ProgressiveBlurDirection.leftToRight,
      ProgressiveBlurDirection.rightToLeft,
    ]);
  });
}
