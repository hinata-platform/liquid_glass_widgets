import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:liquid_glass_widgets/widgets/effects/progressive_blur.dart';

/// Tests for [ProgressiveBlur].
///
/// The real graduated blur is a GPU fragment shader, which the default headless
/// test backend does not compile — so `isShaderFilterSupported` is false there
/// and the widget takes its documented **uniform-blur fallback** (`ClipRect` >
/// `BackdropFilter`). With `flutter test --enable-impeller` the shader path runs
/// instead, and that one pushes its backdrop layer from a render object, with
/// no `BackdropFilter` widget in the tree. These tests therefore assert the
/// backend-independent contract and count backdrop layers, not widgets:
/// passthrough at `maxSigma <= 0`, a backdrop filter when blurring (the shader
/// path gives the strip a layer of its own, so it can be two), no glass
/// ancestor required, and an idempotent, non-throwing [preload].
///
/// The shader path's arithmetic is reachable through [progressiveBlurLayer],
/// [progressiveBlurPasses] and [progressiveBlurUniforms] — see the groups at the
/// bottom.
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
    // Safe to await repeatedly; in tests the shader isn't bundled, so this
    // exercises the graceful-degradation branch and must still complete.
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

  group('progressiveBlurLayer', () {
    const page = Rect.fromLTWH(0, 0, 1200, 2400);
    const strip = Rect.fromLTWH(0, 600, 1200, 300);

    ({Rect rect, bool isOwn, double split}) layer({
      Rect strip = strip,
      Rect visible = page,
      Rect? page = page,
      double sigma = 54,
      double falloff = 1.2,
      ProgressiveBlurDirection direction = ProgressiveBlurDirection.topToBottom,
      bool allowOwn = true,
    }) =>
        progressiveBlurLayer(
          strip: strip,
          visible: visible,
          page: page,
          sigma: sigma,
          falloff: falloff,
          direction: direction,
          allowOwn: allowOwn,
        );

    test('is the strip and some room past its sharp edge', () {
      for (final direction in ProgressiveBlurDirection.values) {
        final vertical = direction == ProgressiveBlurDirection.topToBottom ||
            direction == ProgressiveBlurDirection.bottomToTop;
        final strip = vertical
            ? const Rect.fromLTWH(0, 600, 1200, 300)
            : const Rect.fromLTWH(600, 0, 300, 1200);
        final (:rect, :isOwn, :split) =
            layer(strip: strip, direction: direction);
        expect(isOwn, isTrue);
        // Up to a sigma of 14, which is where one pass is enough.
        expect(split, inInclusiveRange(200, 205));
        final room = switch (direction) {
          ProgressiveBlurDirection.topToBottom => rect.bottom - strip.bottom,
          ProgressiveBlurDirection.bottomToTop => strip.top - rect.top,
          ProgressiveBlurDirection.leftToRight => rect.right - strip.right,
          ProgressiveBlurDirection.rightToLeft => strip.left - rect.left,
        };
        expect(room, inInclusiveRange(54, 62));
        expect(
          vertical ? rect.height : rect.width,
          300 + room,
          reason: 'the strong edge is where that of the strip is',
        );
        expect(
          vertical ? rect.width : rect.height,
          1200,
          reason: 'the sides are where those of the strip are',
        );
      }
    });

    test('lies on whole pixels and covers what is drawn of the strip', () {
      final (:rect, :isOwn, split: _) = layer(
        strip: const Rect.fromLTRB(20.4, 600.6, 1100.5, 900.3),
      );
      expect(isOwn, isTrue);
      expect((rect.left, rect.top, rect.right), (20, 601, 1101));
      expect(rect.bottom, rect.bottom.roundToDouble());
    });

    test('ends where the page or a clip ends', () {
      final (:rect, :isOwn, split: _) = layer(
        strip: const Rect.fromLTWH(-100, -50, 700, 300),
        visible: const Rect.fromLTRB(0, 0, 400.2, 2400),
      );
      expect(isOwn, isTrue);
      expect((rect.left, rect.top, rect.right), (0, 0, 401));
    });

    test('is not split without room for the lines that the first pass stores',
        () {
      expect(layer(visible: const Rect.fromLTRB(0, 0, 1200, 980)).split,
          isPositive);
      expect(layer(visible: const Rect.fromLTRB(0, 0, 1200, 940)).split, 0);
      expect(
        layer(
          visible: const Rect.fromLTRB(0, 560, 1200, 2400),
          direction: ProgressiveBlurDirection.bottomToTop,
        ).split,
        0,
      );
    });

    test('is not split where the blur is weak', () {
      expect(layer(sigma: 28).split, 0);
      expect(layer(sigma: 29).split, isPositive);
    });

    test('has room for a strip that is shorter than the blur reaches', () {
      // The strong edge reads three sigma, which is 162 pixels.
      final (:rect, isOwn: _, :split) =
          layer(strip: const Rect.fromLTWH(0, 600, 1200, 20));
      expect(split, isPositive);
      expect(rect.bottom, greaterThanOrEqualTo(600 + 162 + 12));
    });

    test('is not worth it for a strip that covers most of the page', () {
      final large = layer(strip: const Rect.fromLTWH(0, 0, 1200, 1300));
      expect(large.isOwn, isFalse);
      expect(large.rect, page);
      // Nothing says how large an image of the page is.
      final (:rect, :isOwn, split: _) = layer(
        strip: const Rect.fromLTWH(0, 0, 1200, 1300),
        visible: Rect.largest,
        page: null,
      );
      expect(isOwn, isTrue);
      expect((rect.left, rect.top, rect.right), (0, 0, 1200));
    });

    test('is the page for a strip that cannot have one', () {
      final plain = layer(allowOwn: false);
      expect(plain.isOwn, isFalse);
      expect(plain.rect, page);
      expect(plain.split, isPositive);
      final unknown = layer(allowOwn: false, page: null);
      expect(unknown.rect, Rect.zero);
      expect(unknown.split, 0);
    });
  });

  test('progressiveBlurPasses leaves out what a weak blur does not need', () {
    expect(progressiveBlurPasses(sigma: 54, split: 200), [0, 1, 2, 3]);
    expect(progressiveBlurPasses(sigma: 54, split: 0), [0, 2, 3]);
    expect(progressiveBlurPasses(sigma: 7.5, split: 0), [0, 2, 3]);
    expect(progressiveBlurPasses(sigma: 7.4, split: 0), [0, 2]);
  });

  group('progressiveBlurUniforms', () {
    // The uniforms, by float index: 2 sigma, 3 falloff, 4 direction, 5 pass,
    // 6/7 layer size, 8/9 region origin, 10/11 region size, 12 split, 13 how far
    // away lines are stored, 14 pixels per tap, 15-18 what the pass blurs, 19-22
    // what it may read, 23-34 the rounded clip. This list starts at float 2, so
    // subtract 2 from each.
    List<double> uniforms({
      Rect strip = const Rect.fromLTWH(0, 0, 1200, 300),
      double split = 200,
      ProgressiveBlurDirection direction = ProgressiveBlurDirection.topToBottom,
      int pass = 0,
      bool linear = true,
      Rect? box,
    }) =>
        progressiveBlurUniforms(
          pass: pass,
          strip: strip,
          layer: const Size(1200, 360),
          sigma: 54,
          falloff: 1.2,
          direction: direction,
          split: split,
          linear: linear,
          box: box,
        );

    test('carries the place and the size of the strip through', () {
      // The regression: the origin used to be hard-coded to (0, 0), so the
      // gradient was normalised over the wrong rectangle anywhere but the
      // top-left of the backdrop layer.
      final u = uniforms(strip: const Rect.fromLTWH(24, 60, 900, 290));
      expect(u.sublist(4, 6), [1200, 360]); // floats 6, 7 — the layer
      expect(u.sublist(6, 10), [24, 60, 900, 290]); // floats 8 to 11
    });

    test('passes sigma, falloff, direction and pass as declared', () {
      final u = uniforms(
        direction: ProgressiveBlurDirection.values.last,
        pass: 3,
      );
      expect(u.sublist(0, 4), [54, 1.2, 3, 3]);
    });

    test('says how many pixels a tap reads', () {
      expect(uniforms()[12], 2);
      expect(uniforms(linear: false)[12], 1);
    });

    test('every pass blurs what the next one reads', () {
      Rect work(int pass, ProgressiveBlurDirection direction) {
        final u = uniforms(
          pass: pass,
          direction: direction,
          strip: direction == ProgressiveBlurDirection.topToBottom
              ? const Rect.fromLTWH(0, 0, 1200, 300)
              : const Rect.fromLTWH(0, 60, 1200, 300),
        );
        return Rect.fromLTRB(u[13], u[14], u[15], u[16]);
      }

      // The first one also stores lines past the sharp edge. The second one only
      // has to do with the part up to the split.
      const down = ProgressiveBlurDirection.topToBottom;
      expect(work(0, down).top, -1);
      expect(work(0, down).bottom, inInclusiveRange(350, 360));
      expect(work(1, down), const Rect.fromLTRB(-1, -1, 1201, 200));
      expect(work(2, down), const Rect.fromLTRB(-1, -1, 1201, 301));
      expect(work(3, down), work(2, down));
      const up = ProgressiveBlurDirection.bottomToTop;
      expect(work(0, up).top, inInclusiveRange(0, 10));
      expect(work(0, up).bottom, 361);
      expect(work(1, up), const Rect.fromLTRB(-1, 160, 1201, 361));
      expect(work(2, up), const Rect.fromLTRB(-1, 59, 1201, 361));
    });

    test('emits all 33 uniforms the program declares (indices 2..34)', () {
      final u = uniforms();
      expect(u.length, 33);
      // By default, all of the layer may be read, and the clip is square.
      expect(u.sublist(17, 21), [0, 0, 1200, 360]);
      expect(u.sublist(25, 29), [0, 0, 0, 0]);
      expect(u.sublist(29, 33), [2, 2, 2, 2]);
      expect(
        uniforms(box: const Rect.fromLTRB(2, 3, 4, 5)).sublist(17, 21),
        [2, 3, 4, 5],
      );
    });
  });

  test('encodes circular RRect and squircle RSuperellipse corners', () {
    (double, double) lame(double radius, {required bool isSuperellipse}) =>
        progressiveBlurCornerLame(
          radiusPx: radius,
          halfShortPx: 384,
          isSuperellipse: isSuperellipse,
        );
    expect(lame(76, isSuperellipse: false), (76, 2));
    // Matches sdfSquircle: zone = r * 1.528, n ≈ 3.2572 when unclamped.
    final (zone, exponent) = lame(76, isSuperellipse: true);
    expect(zone, closeTo(76 * 1.528, 1e-3));
    expect(exponent, closeTo(3.2572, 1e-3));
    expect(lame(0, isSuperellipse: true), (0, 2));
  });
}
