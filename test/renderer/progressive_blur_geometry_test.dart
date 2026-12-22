import 'dart:io';
import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:liquid_glass_widgets/src/renderer/progressive_blur_geometry.dart';
import 'package:liquid_glass_widgets/types/progressive_blur_direction.dart';

/// The numbers that the shader of ProgressiveBlur works with. They don't need a GPU, so
/// these tests run on every backend.
void main() {
  const down = ProgressiveBlurDirection.topToBottom;
  const up = ProgressiveBlurDirection.bottomToTop;
  const right = ProgressiveBlurDirection.leftToRight;
  const left = ProgressiveBlurDirection.rightToLeft;

  group('with the shader', () {
    final shader = File('shaders/progressive_blur.frag').readAsStringSync();
    final dart = File('lib/src/renderer/progressive_blur_geometry.dart')
        .readAsStringSync();

    double inShader(String name) => double.parse(
          RegExp('const float $name = ([0-9.]+);')
              .firstMatch(shader)!
              .group(1)!,
        );
    double inDart(String name) => double.parse(
          RegExp('const double $name = ([0-9.]+);').firstMatch(dart)!.group(1)!,
        );

    test('shares its constants', () {
      expect(inDart('_reach'), inShader('kReach'));
      expect(inDart('_stride'), inShader('kAlongStride'));
      expect(shader, contains('isFirst && sigma > $progressiveBlurMinSigma)'));
      // From this sigma on, the shader rounds the stride across the gradient to three.
      expect(shader, contains('floor(min(sigma / 3.0, '));
      expect(shader, contains('sqrt(sigma)) + 0.5)'));
      expect(shader, contains(' : stride > 2.5;'));
      expect(inDart('_acrossSplitSigma'), closeTo(7.5, 0.02));
      expect(inDart('_acrossSplitSigma'), lessThan(7.5));
    });

    test('shares its uniforms', () {
      const floats = {'float': 1, 'vec2': 2, 'vec4': 4};
      final uniforms = RegExp(
        r'^uniform (float|vec2|vec4) (\w+);\s*// (\d+)(?:(?:,|\.\.)(\d+))? ',
        multiLine: true,
      ).allMatches(shader);
      // The other one is the input.
      expect(uniforms.length, '\nuniform '.allMatches(shader).length - 1);
      var next = 0;
      for (final match in uniforms) {
        final size = floats[match.group(1)]!;
        expect(int.parse(match.group(3)!), next, reason: match.group(2));
        expect(
          int.parse(match.group(4) ?? match.group(3)!),
          next + size - 1,
          reason: match.group(2),
        );
        next += size;
      }
      // The engine sets the first two.
      expect(next, 2 + progressiveBlurUniformCount);
    });
  });

  test('a slice is counted from the strong edge', () {
    const strip = Rect.fromLTRB(10, 20, 110, 220);
    expect(
      progressiveBlurSlice(strip, 5, 30, down),
      const Rect.fromLTRB(10, 25, 110, 50),
    );
    expect(
      progressiveBlurSlice(strip, 5, 30, up),
      const Rect.fromLTRB(10, 190, 110, 215),
    );
    expect(
      progressiveBlurSlice(strip, 5, 30, right),
      const Rect.fromLTRB(15, 20, 40, 220),
    );
    expect(
      progressiveBlurSlice(strip, 5, 30, left),
      const Rect.fromLTRB(80, 20, 105, 220),
    );
  });

  test('knows which pixels a rectangle touches and covers', () {
    const rect = Rect.fromLTRB(1.4, 1.6, 5.4, 5.6);
    expect(wholePixels(rect), const Rect.fromLTRB(1, 2, 5, 6));
    expect(touchedPixels(rect), const Rect.fromLTRB(1, 1, 6, 6));
    expect(coveredPixels(rect), const Rect.fromLTRB(2, 2, 5, 5));
    // The positions of render objects are never exact.
    const almost = Rect.fromLTRB(1.999, 2.001, 4.999, 5.001);
    expect(touchedPixels(almost), const Rect.fromLTRB(2, 2, 5, 5));
    expect(coveredPixels(almost), const Rect.fromLTRB(2, 2, 5, 5));
  });

  group('progressiveBlurWorkArea', () {
    const page = Rect.fromLTWH(0, 0, 1280, 2400);
    const strip = Rect.fromLTWH(0, 600, 1280, 300);

    ({Rect rect, bool isOwn, double split}) area({
      Rect strip = strip,
      Rect visible = page,
      Rect? page = page,
      double sigma = 54,
      double falloff = 1.2,
      ProgressiveBlurDirection direction = down,
      bool allowOwn = true,
    }) =>
        progressiveBlurWorkArea(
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
        final isVertical = direction == down || direction == up;
        final strip = isVertical
            ? const Rect.fromLTWH(0, 600, 1280, 300)
            : const Rect.fromLTWH(600, 0, 300, 1280);
        final (:rect, :isOwn, :split) =
            area(strip: strip, direction: direction, page: null);
        expect(isOwn, isTrue);
        // Up to a sigma of 14, which is where one pass is enough.
        expect(split, inInclusiveRange(200, 205));
        final room = (isVertical ? rect.height : rect.width) - 300;
        expect(room, inInclusiveRange(54, 66));
        // An image can have a pixel ratio of 1, 1.5 or 2 instead of 3.
        expect(room % 6, 0);
        expect(rect, progressiveBlurSlice(strip, 0, 300 + room, direction));
      }
    });

    test('lies on whole pixels and covers what is drawn of the strip', () {
      final (:rect, :isOwn, split: _) = area(
        strip: const Rect.fromLTRB(20.4, 600.6, 1100.5, 900.3),
        page: null,
      );
      expect(isOwn, isTrue);
      expect((rect.left, rect.top, rect.right), (20, 601, 1101));
      expect(rect.bottom, rect.bottom.roundToDouble());
    });

    test('ends where the page or a clip ends', () {
      final (:rect, :isOwn, split: _) = area(
        strip: const Rect.fromLTWH(-100, -50, 700, 300),
        visible: const Rect.fromLTRB(0, 0, 400.2, 2400),
      );
      expect(isOwn, isTrue);
      expect((rect.left, rect.top, rect.right), (0, 0, 401));
    });

    // Under a page transition, the visible part of the strip changes with every frame. The
    // engine makes new textures for every new size.
    test('changes its size only in steps', () {
      for (final direction in ProgressiveBlurDirection.values) {
        final isVertical = direction == down || direction == up;
        final strip = isVertical
            ? const Rect.fromLTWH(0, 600, 1280, 300)
            : const Rect.fromLTWH(100, 0, 300, 1280);
        final sizes = <Size>{};
        const frames = 100;
        for (var frame = 0; frame < frames; frame++) {
          final moved = strip.shift(Offset(frame * 8.3, 0));
          final (:rect, :isOwn, split: _) =
              area(strip: moved, direction: direction);
          expect(isOwn, isTrue);
          expect(rect.intersect(page), rect);
          final shown = wholePixels(moved).intersect(page);
          expect(rect.expandToInclude(shown), rect);
          sizes.add(rect.size);
        }
        expect(sizes.length, lessThan(frames / 10), reason: '$direction');
      }
    });

    test('is not split without room for the lines that are stored', () {
      double split(double bottom) =>
          area(visible: Rect.fromLTRB(0, 0, 1280, bottom)).split;
      expect(split(980), isPositive);
      expect(split(940), 0);
      expect(
        area(
          visible: const Rect.fromLTRB(0, 560, 1280, 2400),
          direction: up,
        ).split,
        0,
      );
    });

    test('is not split where the blur is weak', () {
      expect(area(sigma: 28).split, 0);
      expect(area(sigma: 29).split, isPositive);
    });

    test('has room for a strip that is shorter than the blur reaches', () {
      // The strong edge reads three sigma, which is 162 pixels.
      final (:rect, isOwn: _, :split) =
          area(strip: const Rect.fromLTWH(0, 600, 1280, 20));
      expect(split, isPositive);
      expect(rect.bottom, greaterThanOrEqualTo(600 + 162 + 12));
    });

    test('has every line that the blur reads', () {
      final random = math.Random(3);
      for (var i = 0; i < 500; i++) {
        final length = 10 + random.nextDouble() * 900;
        final sigma = 1 + random.nextDouble() * 80;
        final falloff = random.nextDouble() * 3;
        final strip = Rect.fromLTWH(0, 600, 1280, length);
        final (:rect, :isOwn, split: _) = area(
          strip: strip,
          sigma: sigma,
          falloff: falloff,
          visible: Rect.largest,
          page: null,
        );
        expect(isOwn, isTrue);
        for (var depth = 0.5; depth < length; depth++) {
          final here = sigma * math.pow(1 - depth / length, falloff);
          expect(
            strip.top + depth + 3 * here,
            lessThanOrEqualTo(rect.bottom),
            reason: '$length long, sigma $sigma, falloff $falloff, at $depth',
          );
        }
      }
    });

    test('is not worth it for a strip that covers most of the page', () {
      const large = Rect.fromLTWH(0, 0, 1280, 1800);
      expect(area(strip: large).isOwn, isFalse);
      expect(area(strip: large).rect, page);
      expect(area(strip: const Rect.fromLTWH(0, 0, 1280, 1400)).isOwn, isTrue);
      // Nothing says how large an image of the page is.
      final (:rect, :isOwn, split: _) =
          area(strip: large, visible: Rect.largest, page: null);
      expect(isOwn, isTrue);
      expect((rect.left, rect.top, rect.right), (0, 0, 1280));
    });

    test('is the page for a strip that cannot have one', () {
      final plain = area(allowOwn: false);
      expect(plain.isOwn, isFalse);
      expect(plain.rect, page);
      expect(plain.split, isPositive);
      final unknown = area(allowOwn: false, page: null);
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
    // This list starts at float 2, so subtract 2 from the numbers in the shader.
    List<double> uniforms({
      Rect strip = const Rect.fromLTWH(0, 0, 1200, 300),
      double split = 200,
      ProgressiveBlurDirection direction = down,
      int pass = 0,
      bool isLinear = true,
      bool isFirst = true,
      Rect? box,
      RoundedClip corners = RoundedClip.none,
    }) =>
        progressiveBlurUniforms(
          pass: pass,
          strip: strip,
          layerSize: const Size(1200, 360),
          sigma: 54,
          falloff: 1.2,
          direction: direction,
          split: split,
          isLinear: isLinear,
          isFirst: isFirst,
          box: box,
          corners: corners,
        );

    test('are as many as the shader has', () {
      expect(uniforms(), hasLength(progressiveBlurUniformCount));
    });

    test('carry the place and the size of the strip through', () {
      final u = uniforms(strip: const Rect.fromLTWH(24, 60, 900, 290));
      expect(u.sublist(4, 6), [1200, 360]);
      expect(u.sublist(6, 10), [24, 60, 900, 290]);
    });

    test('carry sigma, falloff, direction and pass through', () {
      expect(uniforms(direction: left, pass: 3).sublist(0, 4), [54, 1.2, 3, 3]);
    });

    test('say how many pixels a tap reads and where the input begins', () {
      expect(uniforms()[12], 2);
      expect(uniforms(isLinear: false)[12], 1);
      expect(uniforms().last, 0);
      expect(uniforms(isFirst: false).last, 1);
    });

    test('say what may be read', () {
      // By default, all of the layer, and the clip is square.
      final u = uniforms();
      expect(u.sublist(17, 21), [0, 0, 1200, 360]);
      expect(u.sublist(21, 33), [0, 0, 0, 0, 0, 0, 0, 0, 2, 2, 2, 2]);
      expect(
        uniforms(box: const Rect.fromLTRB(2, 3, 4, 5)).sublist(17, 21),
        [2, 3, 4, 5],
      );
      expect(
        uniforms(
          corners: const RoundedClip(
            Rect.fromLTRB(2, 3, 4, 5),
            [6, 7, 8, 9],
            [2.1, 2.2, 2.3, 2.4],
          ),
        ).sublist(21, 33),
        [2, 3, 4, 5, 6, 7, 8, 9, 2.1, 2.2, 2.3, 2.4],
      );
    });

    test('have every pass blur what the next one reads', () {
      Rect work(int pass, ProgressiveBlurDirection direction) {
        final u = uniforms(
          pass: pass,
          direction: direction,
          strip: direction == down
              ? const Rect.fromLTWH(0, 0, 1200, 300)
              : const Rect.fromLTWH(0, 60, 1200, 300),
        );
        return Rect.fromLTRB(u[13], u[14], u[15], u[16]);
      }

      // The first one also stores lines past the sharp edge. The second one only has to
      // do with the part up to the split.
      expect(work(0, down).top, -1);
      expect(work(0, down).bottom, inInclusiveRange(350, 360));
      expect(work(1, down), const Rect.fromLTRB(-1, -1, 1201, 200));
      expect(work(2, down), const Rect.fromLTRB(-1, -1, 1201, 301));
      expect(work(3, down), work(2, down));
      expect(work(0, up).top, inInclusiveRange(0, 10));
      expect(work(0, up).bottom, 361);
      expect(work(1, up), const Rect.fromLTRB(-1, 160, 1201, 361));
      expect(work(2, up), const Rect.fromLTRB(-1, 59, 1201, 361));
    });
  });

  group('RoundedClip', () {
    test('knows circles and superellipses', () {
      (double, double) lame(double radius, {required bool isSuperellipse}) =>
          progressiveBlurCornerLame(
            radius: radius,
            halfShort: 384,
            isSuperellipse: isSuperellipse,
          );
      expect(lame(76, isSuperellipse: false), (76, 2));
      // Matches sdfSquircle: zone = r * 1.528, n ≈ 3.2572 when unclamped.
      final (zone, exponent) = lame(76, isSuperellipse: true);
      expect(zone, closeTo(76 * 1.528, 1e-3));
      expect(exponent, closeTo(3.2572, 1e-3));
      expect(lame(0, isSuperellipse: true), (0, 2));
    });

    test('scales the radii of a clip to pixels', () {
      final clip = RoundedClip.of(
        RRect.fromLTRBAndCorners(
          10,
          20,
          110,
          220,
          topLeft: const Radius.circular(30),
          bottomRight: const Radius.elliptical(10, 20),
        ),
        const Rect.fromLTRB(30, 60, 330, 660),
        isSuperellipse: false,
      );
      expect(clip.isRounded, isTrue);
      expect(clip.zones, [90, 0, 60, 0]);
      expect(clip.exponents, [2, 2, 2, 2]);
      final moved = clip.relativeTo(const Offset(30, 60));
      expect(moved.rect, const Rect.fromLTRB(0, 0, 300, 600));
      expect(moved.zones, clip.zones);
      expect(moved, isNot(clip));
      expect(moved.relativeTo(const Offset(-30, -60)), clip);
    });

    const bounds = Rect.fromLTRB(0, 0, 400, 800);
    RoundedClip clip(
      double radius, {
      Rect rect = bounds,
      bool isSuperellipse = false,
    }) =>
        RoundedClip.of(
          RRect.fromRectAndRadius(rect, Radius.circular(radius)),
          rect,
          isSuperellipse: isSuperellipse,
        );

    test('is the only one there is', () {
      expect(mergeRoundedClips(bounds, const [], down), RoundedClip.none);
      final inner = clip(20, rect: bounds.deflate(4));
      expect(mergeRoundedClips(bounds, [inner], down), inner);
    });

    // An inner clip with a smaller radius must not hide a larger corner of an outer sheet
    // (#619).
    test('takes the corners that cut deepest', () {
      for (final direction in ProgressiveBlurDirection.values) {
        for (final clips in [
          [clip(40), clip(12)],
          [clip(12), clip(40)],
        ]) {
          expect(
            mergeRoundedClips(bounds, clips, direction).zones,
            [40, 40, 40, 40],
          );
        }
      }
      // Each corner for itself.
      final top = RoundedClip.of(
        RRect.fromRectAndCorners(
          bounds,
          topLeft: const Radius.circular(40),
          topRight: const Radius.circular(40),
        ),
        bounds,
        isSuperellipse: false,
      );
      expect(
        mergeRoundedClips(bounds, [clip(12), top], down).zones,
        [40, 40, 12, 12],
      );
      // Both cut equally deep, but the superellipse begins further away.
      expect(
        mergeRoundedClips(
          bounds,
          [clip(40), clip(40, isSuperellipse: true)],
          down,
        ).zones.first,
        closeTo(40 * 1.528, 1e-3),
      );
    });

    // A card in a sheet, four pixels away from its edges.
    test('keeps the corners of a sheet around a card where they are', () {
      final card = bounds.deflate(4);
      final sheet = clip(60);
      for (final direction in ProgressiveBlurDirection.values) {
        expect(
          mergeRoundedClips(card, [sheet, clip(8, rect: card)], direction),
          sheet,
        );
      }
    });
  });
}
