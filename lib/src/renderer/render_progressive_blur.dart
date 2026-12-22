import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../../types/progressive_blur_direction.dart';
import '../engine/internal/transform_tracking_repaint_boundary_mixin.dart'
    show GeometryTransformTrackingLayer;
import '../engine/rendering/liquid_glass_render_object.dart'
    show
        findEnclosingBackdropPassRect,
        findEnclosingImageFilterTransform,
        findMovedBoxInBackdropPass;
import '../engine/shader_image_filter.dart';
import 'progressive_blur_geometry.dart';

// Everything in this file needs shader filters, which only Impeller runs. So tests only get
// here with `flutter test --enable-impeller`. The numbers are in
// progressive_blur_geometry.dart, so that they can be tested everywhere.
//
// coverage:ignore-start

/// The part of a ProgressiveBlur that needs its shader: a strip that blurs what is
/// behind it.
class RawProgressiveBlur extends LeafRenderObjectWidget {
  /// Creates a strip that is as large as it may be.
  const RawProgressiveBlur({
    super.key,
    required this.shaders,
    required this.maxSigma,
    required this.falloff,
    required this.direction,
    required this.devicePixelRatio,
    this.backdropKey,
  });

  /// How many [shaders] a strip needs: one for each of the four passes, and one that only
  /// copies. They can't share one, because a filter only takes the uniforms of its shader
  /// when it is added to a scene.
  static const int shaderCount = 5;

  /// Instances of `shaders/progressive_blur.frag` that belong to this strip alone.
  final List<ui.FragmentShader> shaders;

  /// The sigma at the strong edge, in logical pixels.
  final double maxSigma;

  /// The gamma of the gradient.
  final double falloff;

  /// The edge that the blur is strongest at.
  final ProgressiveBlurDirection direction;

  /// How many pixels there are for a logical one. This is only for an image whose layers
  /// don't belong to a view, such as that of a [SnapshotWidget].
  final double devicePixelRatio;

  /// Lets several strips share one copy of the backdrop.
  final BackdropKey? backdropKey;

  @override
  RenderProgressiveBlur createRenderObject(BuildContext context) =>
      RenderProgressiveBlur(
        shaders: shaders,
        maxSigma: maxSigma,
        falloff: falloff,
        direction: direction,
        devicePixelRatio: devicePixelRatio,
        backdropKey: backdropKey,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    RenderProgressiveBlur renderObject,
  ) =>
      renderObject.update(
        shaders: shaders,
        maxSigma: maxSigma,
        falloff: falloff,
        direction: direction,
        devicePixelRatio: devicePixelRatio,
        backdropKey: backdropKey,
      );
}

/// Runs the passes of the shader as a backdrop filter.
///
/// It is a render object rather than a [BackdropFilter] under a [LayoutBuilder], because
/// where the strip is on the screen is only known while the frame is composited, see
/// [_ProgressiveBlurLayer]. That way, the strip can also sit under a parent that asks for
/// intrinsic dimensions, which a [LayoutBuilder] refuses to answer.
class RenderProgressiveBlur extends RenderBox {
  /// Creates a strip, see [RawProgressiveBlur].
  RenderProgressiveBlur({
    required List<ui.FragmentShader> shaders,
    required double maxSigma,
    required double falloff,
    required ProgressiveBlurDirection direction,
    required double devicePixelRatio,
    BackdropKey? backdropKey,
  })  : _shaders = shaders,
        _maxSigma = maxSigma,
        _falloff = falloff,
        _direction = direction,
        _devicePixelRatio = devicePixelRatio,
        _backdropKey = backdropKey;

  /// Whether a strip may get a small layer of its own, see [progressiveBlurWorkArea].
  /// Tests turn it off to compare.
  static bool debugOwnLayer = true;

  List<ui.FragmentShader> _shaders;
  double _maxSigma;
  double _falloff;
  ProgressiveBlurDirection _direction;
  double _devicePixelRatio;
  BackdropKey? _backdropKey;

  /// Sets everything at once, because all of it comes from the same widget.
  void update({
    required List<ui.FragmentShader> shaders,
    required double maxSigma,
    required double falloff,
    required ProgressiveBlurDirection direction,
    required double devicePixelRatio,
    BackdropKey? backdropKey,
  }) {
    if (identical(_shaders, shaders) &&
        _maxSigma == maxSigma &&
        _falloff == falloff &&
        _direction == direction &&
        _devicePixelRatio == devicePixelRatio &&
        identical(_backdropKey, backdropKey)) {
      return;
    }
    _shaders = shaders;
    _maxSigma = maxSigma;
    _falloff = falloff;
    _direction = direction;
    _devicePixelRatio = devicePixelRatio;
    _backdropKey = backdropKey;
    // The filters are made when the frame is composited. So nothing has to be painted
    // again, unless the strip has no layer yet.
    if (layer case final _ProgressiveBlurLayer layer) {
      layer._madeFor = null;
    } else {
      markNeedsPaint();
    }
  }

  @override
  bool get sizedByParent => true;

  @override
  Size computeDryLayout(BoxConstraints constraints) => constraints.biggest;

  @override
  double? computeDryBaseline(
    BoxConstraints constraints,
    TextBaseline baseline,
  ) =>
      null;

  @override
  bool get alwaysNeedsCompositing => true;

  /// The next [Transform] around the strip that has the engine scale a finished image.
  RenderTransform? get _scaledImage => findEnclosingImageFilterTransform(this);

  /// The layer of that one.
  Layer? get _scaledImageLayer => _scaledImage?.layer;

  @override
  void paint(PaintingContext context, Offset offset) {
    if (size.isEmpty) {
      layer = null;
      return;
    }
    final strip =
        layer as _ProgressiveBlurLayer? ?? _ProgressiveBlurLayer(this);
    context.addLayer(strip.._moveTo(offset));
    layer = strip;
  }
}

/// A layer that passes read, and where the strip is in it. All of it is in the pixels of
/// that layer.
typedef _Input = ({
  Size size,
  Rect strip,

  /// What the taps may read.
  Rect box,
  RoundedClip corners,
});

/// All that the filters and clips of a strip depend on, apart from what its widget says.
typedef _Placement = ({
  /// Whether the strip goes to the screen, and not into an image.
  bool isFrame,

  /// Whether the passes run in a small layer of the strip's own.
  bool isOwn,

  /// Set if the first pass reads the page, and writes into the strip's own layer.
  _Input? page,

  /// What the passes read, or all but the first one if there is a [page].
  _Input work,
  double sigma,
  double split,

  /// The direction on the screen.
  ProgressiveBlurDirection direction,

  /// The clips around the strip's own layer, around the strip, and around the blur in the
  /// strip's own layer. They are in the logical pixels of the strip.
  Rect layerClip,
  Rect stripClip,
  Rect blurClip,
});

/// What the layers around a strip say about where it is drawn. The places are in device
/// pixels, or in the pixels of the image that is made of a part of the page.
typedef _Surroundings = ({
  /// From the logical pixels of the strip to these pixels.
  Matrix4 transform,

  /// The whole view, if this isn't an image of a part of it.
  Rect? view,

  /// What the clips leave of it, the way the engine rounds them.
  Rect visible,

  /// The same without rounding. What is in a clip often ends where the clip does. Between
  /// two pixels, what is around it shows through there.
  Rect exact,

  /// The clips with rounded corners.
  List<RoundedClip> corners,

  /// What the clips leave of an image that is scaled, see
  /// [RenderProgressiveBlur._scaledImage].
  Rect? visibleOfScaled,

  /// Whether the strip goes to the screen. Everything else is an image that is made of a
  /// part of the page, such as the one that a [SnapshotWidget] shows.
  bool isFrame,

  /// Whether the strip is drawn into the layer of a group, and not straight into the page or
  /// the image.
  bool isInGroup,
});

/// Holds the layers of a strip, and puts them together when a frame is composited.
///
/// That is the first time at which everything is known that they depend on. An ancestor
/// can move the strip without building it again: a sheet that is dragged, a scroll, an
/// animated inset. Under a repaint boundary, the strip isn't even painted again. A route
/// transition for example only moves the layer of the boundary.
///
/// If the strip gets a layer of its own, these are the layers in it:
///
/// ```
/// ClipPathLayer              shows the strip, in bounds as large as its own layer
///   BackdropFilterLayer      fills that layer: the first pass, or only a copy
///     ClipRectLayer
///       BackdropFilterLayer  the other passes
/// ```
class _ProgressiveBlurLayer extends ContainerLayer {
  _ProgressiveBlurLayer(this._strip);

  final RenderProgressiveBlur _strip;

  /// Where the strip was painted in the layer around this one.
  Offset _offset = Offset.zero;

  /// What the children were made for, or null if they have to be made again.
  _Placement? _madeFor;

  /// The engine layers that the layers around this one had the last time.
  Set<ui.EngineLayer> _engineLayers = const {};

  void _moveTo(Offset offset) {
    if (offset == _offset) return;
    _offset = offset;
    _madeFor = null;
  }

  @override
  bool get alwaysNeedsAddToScene => true;

  @override
  void addToScene(ui.SceneBuilder builder) {
    if (_strip.attached && _strip.hasSize) _update();
    addChildrenToScene(builder);
  }

  /// Makes the children again, unless they are still right.
  void _update() {
    final placement = _place();
    if (placement != null && placement == _madeFor) return;
    _madeFor = null;
    removeAllChildren();
    if (placement == null) return;
    _appendBlur(placement);
    if (placement.isOwn && !placement.isFrame) {
      // When a page ends with a backdrop filter inside another one, Impeller draws its
      // image without clearing the depth buffer, and on Vulkan and OpenGL ES parts of it
      // go missing. So it has to end with one that is not inside another one.
      append(_filtered(_copyFilter(), placement.stripClip));
    }
    _madeFor = placement;
  }

  /// Looks at the layers around this one, because that is what the engine draws. The
  /// render objects don't tell all of it. Some of them clip their children without saying
  /// so, and the painter of a [SnapshotWidget] can move and scale them.
  _Surroundings _lookAround() {
    final layers = <ContainerLayer>[];
    for (var layer = parent; layer != null; layer = layer.parent) {
      layers.add(layer);
    }

    // An image can be made of any [OffsetLayer]. That one and the layers in it have just
    // been given to the engine again. The ones around it still have what they got for the
    // last frame, and they don't matter for the image.
    bool isNew(ContainerLayer layer) =>
        layer is OffsetLayer &&
        layer.engineLayer != null &&
        !_engineLayers.contains(layer.engineLayer);
    final newest = layers.lastIndexWhere(isNew);
    _engineLayers = {
      for (final layer in layers)
        if (layer.engineLayer case final engineLayer?) engineLayer,
    };
    if (newest >= 0) layers.length = newest + 1;
    // The outermost layer of a view scales to device pixels. That of an image doesn't.
    final isWhole =
        newest == layers.length - 1 && layers.lastOrNull is TransformLayer;
    final isFrame = isWhole &&
        attached &&
        SchedulerBinding.instance.schedulerPhase ==
            SchedulerPhase.persistentCallbacks &&
        layers.every(_drawsInPlace);

    final ratio = _strip._devicePixelRatio;
    final transform =
        isWhole ? Matrix4.identity() : Matrix4.diagonal3Values(ratio, ratio, 1);
    Rect? view;
    Rect? visibleOfScaled;
    var visible = Rect.largest;
    var exact = Rect.largest;
    final corners = <RoundedClip>[];
    final scaledImageLayer = _strip._scaledImageLayer;
    for (var i = layers.length - 1; i >= 0; i--) {
      final layer = layers[i];
      final isOutermost = i == layers.length - 1;
      // An image begins where its layer does, wherever that is on the page.
      if (isWhole || !isOutermost) {
        layer.applyTransform(i > 0 ? layers[i - 1] : this, transform);
      }
      if (isWhole && isOutermost) {
        if (_strip.owner?.rootNode case RenderView(:final size)) {
          // An image of the whole page ends where the page does, like a frame.
          view = _snapped(
            MatrixUtils.transformRect(transform, Offset.zero & size),
          );
          visible = exact = view;
        }
      }
      if (identical(layer, scaledImageLayer)) {
        // The clips around the image count in other pixels than what is in it. But up to
        // version 3.50 of Flutter, the engine cuts a backdrop filter in there where the view
        // would end if the image was not scaled.
        visibleOfScaled = visible;
        visible = exact = view ?? Rect.largest;
      }
      // The corners of a clip around a group don't cut into what is in the group.
      if (_isGroup(layer)) corners.clear();
      if (layer.describeClipBounds() case final bounds? when bounds.isFinite) {
        final clip = MatrixUtils.transformRect(transform, bounds);
        exact = exact.intersect(clip);
        visible = visible.intersect(
          layer is ClipRectLayer && layer.clipBehavior == Clip.hardEdge
              ? wholePixels(clip)
              : clip,
        );
        final rounded = switch (layer) {
          ClipRRectLayer(:final clipRRect?) => RoundedClip.of(
              clipRRect,
              _snapped(clip),
              isSuperellipse: false,
            ),
          ClipRSuperellipseLayer(clipRSuperellipse: final shape?) =>
            RoundedClip.of(
              RRect.fromRectAndCorners(
                shape.outerRect,
                topLeft: shape.tlRadius,
                topRight: shape.trRadius,
                bottomRight: shape.brRadius,
                bottomLeft: shape.blRadius,
              ),
              _snapped(clip),
              isSuperellipse: true,
            ),
          _ => RoundedClip.none,
        };
        if (rounded.isRounded) corners.add(rounded);
      }
    }
    return (
      transform: transform..translateByDouble(_offset.dx, _offset.dy, 0, 1),
      view: view,
      visible: _snapped(visible),
      exact: _snapped(exact),
      corners: corners,
      visibleOfScaled: visibleOfScaled,
      isFrame: isFrame,
      isInGroup: layers.any(_isGroup),
    );
  }

  /// Whether [layer] is known to draw its children where they are. Someone else's layer
  /// could also make an image of them while the frame is composited, as AnimatedSampler of
  /// package:flutter_shaders does it.
  static bool _drawsInPlace(ContainerLayer layer) => switch (layer) {
        ClipRectLayer() ||
        ClipRRectLayer() ||
        ClipRSuperellipseLayer() ||
        ClipPathLayer() ||
        OpacityLayer() ||
        ColorFilterLayer() ||
        ImageFilterLayer() ||
        ShaderMaskLayer() ||
        BackdropFilterLayer() ||
        TransformLayer() ||
        LeaderLayer() ||
        FollowerLayer() ||
        AnnotatedRegionLayer() ||
        GeometryTransformTrackingLayer() =>
          true,
        _ => const {ContainerLayer, OffsetLayer}.contains(layer.runtimeType),
      };

  /// Whether the children of [layer] can end up in a texture of their own.
  static bool _isGroup(ContainerLayer layer) => switch (layer) {
        OpacityLayer(:final alpha) => alpha != 255,
        ClipRectLayer(:final clipBehavior) ||
        ClipRRectLayer(:final clipBehavior) ||
        ClipRSuperellipseLayer(:final clipBehavior) ||
        ClipPathLayer(:final clipBehavior) =>
          clipBehavior == Clip.antiAliasWithSaveLayer,
        ColorFilterLayer() ||
        ImageFilterLayer() ||
        ShaderMaskLayer() ||
        BackdropFilterLayer() =>
          true,
        _ => false,
      };

  /// What the render objects around the strip know about the group that it is in: how large
  /// it may be, and what that leaves of [around]. Returns null if nothing can be seen of it.
  ({Rect? group, Rect clip, Rect visible, Rect exact})? _lookAtGroup(
    _Surroundings around,
  ) {
    // Render objects only know where everything is laid out: on the page, or in an image that
    // is scaled, whose layer doesn't tell how. This is from there to pixels.
    final scaled = _strip._scaledImage;
    final layoutToPx = Matrix4.zero();
    if (layoutToPx.copyInverse(_strip.getTransformTo(scaled?.child)) == 0) {
      return null;
    }
    layoutToPx.setFrom(around.transform.multiplied(layoutToPx));

    Rect? group;
    var visible = around.visible;
    var exact = around.exact;
    if ((scaled, around.visibleOfScaled) case (final scaled?, final clip?)) {
      // The engine only makes as much of the image as is visible in the end, and that can
      // begin between two pixels. A layer that begins with a part of a pixel would end up
      // next to its place.
      final toPage = layoutToPx.clone();
      scaled.applyPaintTransform(scaled.child!, toPage);
      if (toPage.determinant() == 0) return null;
      final local = MatrixUtils.inverseTransformRect(toPage, clip);
      final part = coveredPixels(MatrixUtils.transformRect(layoutToPx, local));
      visible = visible.intersect(part);
      exact = exact.intersect(part);
    }
    final clip = visible;
    if (findEnclosingBackdropPassRect(_strip, cutToSurface: false)
        case final rect?) {
      // There may be nothing more around it, unless something in the group has been moved,
      // for example by a [SlideTransition] in a [FadeTransition].
      var box = rect;
      if (findMovedBoxInBackdropPass(_strip) case final moved?) {
        box = box.expandToInclude(
          MatrixUtils.transformRect(
            moved.getTransformTo(scaled?.child),
            Offset.zero & moved.size,
          ),
        );
      }
      final all = _snapped(MatrixUtils.transformRect(layoutToPx, box));
      group = touchedPixels(all);
      visible = visible.intersect(all);
      exact = exact.intersect(all);
    }
    return (group: group, clip: clip, visible: visible, exact: exact);
  }

  /// Works out where the strip is now. Returns null if there is nothing to blur.
  _Placement? _place() {
    final around = _lookAround();
    final m = around.transform.storage;
    final sigma =
        _strip._maxSigma * math.sqrt((m[0] * m[5] - m[1] * m[4]).abs());
    if (!sigma.isFinite || sigma <= progressiveBlurMinSigma) return null;

    final limits = around.isInGroup
        ? _lookAtGroup(around)
        : (
            group: null,
            clip: around.visible,
            visible: around.visible,
            exact: around.exact,
          );
    if (limits == null) return null;
    final (:group, :clip, :visible, :exact) = limits;

    // A layer of its own is an upright rectangle on whole pixels, which the strip has to
    // line up with. So its ancestors may move and scale it, and nothing else.
    final isUpright = m[0] > 0 &&
        m[5] > 0 &&
        [m[1], m[2], m[3], m[4], m[6], m[7], m[14], m[15] - 1]
            .every((v) => v.abs() < 1e-6);
    final allowOwn = isUpright && RenderProgressiveBlur.debugOwnLayer;
    // Nobody knows how large the layer of a group is. The engine makes it as large as what
    // is drawn into it, with shadows for example. And an image can begin and end anywhere
    // on the page. So these are only guesses, for a strip that can't have its own layer.
    final isOnPage = around.isFrame && !around.isInGroup;
    final page = isOnPage
        ? around.view
        : allowOwn
            ? null
            : group ?? around.view;

    final direction = _onScreen(_strip._direction, m);
    final strip = _snapped(
      MatrixUtils.transformRect(around.transform, Offset.zero & _strip.size),
    );
    // The taps may read nothing past a clip, and nothing past the edges of the strip,
    // apart from the sharp one.
    final readable = coveredPixels(exact).intersect(
      progressiveBlurSlice(wholePixels(strip), 0, double.infinity, direction),
    );
    final (:rect, :shown, :isOwn, :split) = progressiveBlurWorkArea(
      strip: strip,
      visible: visible,
      readable: readable,
      clip: clip,
      page: page,
      sigma: sigma,
      falloff: _strip._falloff,
      direction: direction,
      allowOwn: allowOwn,
      isImage: !around.isFrame,
    );
    final corners = mergeRoundedClips(exact, around.corners, direction);
    _Input inputIn(Rect layer) => (
          size: layer.size,
          strip: strip.shift(-layer.topLeft),
          box: (layer.isEmpty ? readable : readable.intersect(layer))
              .shift(-layer.topLeft),
          corners: corners.relativeTo(layer.topLeft),
        );

    // A clip that is a tiny bit smaller than whole pixels ends up on them, whichever way
    // the engine rounds.
    const margin = 1 / 16;
    Rect toLocal(Rect px) => Rect.fromLTRB(
          (px.left - strip.left + margin) / m[0],
          (px.top - strip.top + margin) / m[5],
          (px.right - strip.left - margin) / m[0],
          (px.bottom - strip.top - margin) / m[5],
        );
    final readsPage = isOwn && page != null;
    return (
      isFrame: around.isFrame,
      isOwn: isOwn,
      page: readsPage ? inputIn(page) : null,
      work: inputIn(rect),
      sigma: sigma,
      split: split,
      direction: direction,
      layerClip: isOwn ? toLocal(rect) : Rect.zero,
      stripClip: isOwn ? toLocal(shown) : Offset.zero & _strip.size,
      blurClip: isOwn
          ? toLocal(
              around.isFrame
                  ? progressiveBlurOnGrid(shown, rect, direction)
                  : shown,
            )
          : Rect.zero,
    );
  }

  /// [direction] after the transform [m], which can mirror the strip or turn it. The blur
  /// is always along one of the axes of the screen.
  static ProgressiveBlurDirection _onScreen(
    ProgressiveBlurDirection direction,
    List<double> m,
  ) {
    final (x, y) = switch (direction) {
      ProgressiveBlurDirection.topToBottom => (m[4], m[5]),
      ProgressiveBlurDirection.bottomToTop => (-m[4], -m[5]),
      ProgressiveBlurDirection.leftToRight => (m[0], m[1]),
      ProgressiveBlurDirection.rightToLeft => (-m[0], -m[1]),
    };
    if (x.abs() > y.abs()) {
      return x > 0
          ? ProgressiveBlurDirection.leftToRight
          : ProgressiveBlurDirection.rightToLeft;
    }
    return y > 0
        ? ProgressiveBlurDirection.topToBottom
        : ProgressiveBlurDirection.bottomToTop;
  }

  /// [rect] in steps of 1/256 of a pixel. So the calculations here don't add tiny
  /// differences, and a strip that moves by whole pixels keeps its layers if it is in a
  /// group.
  static Rect _snapped(Rect rect) {
    double snap(double v) {
      final snapped = (v * 256).roundToDouble() / 256;
      // Rounded to a whole pixel, it has to end up on the same one as before.
      return snapped.roundToDouble() == v.roundToDouble()
          ? snapped
          : snapped + (v - snapped).sign / 256;
    }

    return Rect.fromLTRB(
      snap(rect.left),
      snap(rect.top),
      snap(rect.right),
      snap(rect.bottom),
    );
  }

  void _appendBlur(_Placement placement) {
    final passes = progressiveBlurPasses(
      sigma: placement.sigma,
      split: placement.split,
    );
    if (!placement.isOwn) {
      append(
        _filtered(
          _blurFilter(passes, placement.work, placement),
          placement.stripClip,
          key: _strip._backdropKey,
        ),
      );
      return;
    }
    // The first pass can fill the strip's own layer, if it is known where the strip is on
    // the page. Otherwise, the layer starts out as a copy of what is under it.
    final page = placement.page;
    append(
      ClipPathLayer(clipPath: _ownClip(placement), clipBehavior: Clip.hardEdge)
        ..append(
          BackdropFilterLayer(
            filter: page == null
                ? _copyFilter()
                : _blurFilter(passes.sublist(0, 1), page, placement),
            blendMode: BlendMode.src,
          )
            ..backdropKey = _strip._backdropKey
            ..append(
              _filtered(
                _blurFilter(
                  page == null ? passes : passes.sublist(1),
                  placement.work,
                  placement,
                ),
                placement.blurClip,
              ),
            ),
        ),
    );
  }

  /// Replaces what is in [clip] with what [filter] makes of it.
  ///
  /// Without a clip, a backdrop filter reaches up to the next one around it. Under a
  /// Cupertino pop, that is the whole route, which is moved but not clipped (#278).
  ///
  /// It replaces what is there, because in a layer that starts out transparent, such as
  /// the one of a modal sheet, the blur of text is translucent. Drawn over the text, it
  /// would leave it readable.
  ContainerLayer _filtered(
    ui.ImageFilter filter,
    Rect clip, {
    BackdropKey? key,
  }) =>
      ClipRectLayer(clipRect: clip.shift(_offset), clipBehavior: Clip.hardEdge)
        ..append(
          BackdropFilterLayer(filter: filter, blendMode: BlendMode.src)
            ..backdropKey = key,
        );

  /// Some passes of the blur as one filter that reads [input].
  ui.ImageFilter _blurFilter(
    List<int> passes,
    _Input input,
    _Placement placement,
  ) {
    final isLinear = probeShaderFilterQuality(_strip._shaders.first);
    ui.ImageFilter? filter;
    for (final pass in passes) {
      final uniforms = progressiveBlurUniforms(
        pass: pass,
        strip: input.strip,
        layerSize: input.size,
        sigma: placement.sigma,
        falloff: _strip._falloff,
        direction: placement.direction,
        split: placement.split,
        isLinear: isLinear,
        isFirst: filter == null,
        box: input.box,
        corners: input.corners,
      );
      final shader = _strip._shaders[pass];
      for (var i = 0; i < uniforms.length; i++) {
        shader.setFloat(2 + i, uniforms[i]);
      }
      // The taps sit between pixels, so they need linear filtering.
      final outer = createShaderImageFilter(
        shader,
        filterQuality: ui.FilterQuality.low,
      );
      filter = filter == null
          ? outer
          : ui.ImageFilter.compose(outer: outer, inner: filter);
    }
    return filter!;
  }

  /// A filter that changes nothing.
  ///
  /// Impeller draws equal filters with the same [BackdropKey] straight into the page,
  /// without the layer that the passes need. So every strip has a filter that differs from
  /// the others in a uniform that doesn't matter here.
  ui.ImageFilter _copyFilter() {
    const pass = RawProgressiveBlur.shaderCount - 1;
    final shader = _strip._shaders[pass];
    for (var i = 0; i < progressiveBlurUniformCount; i++) {
      shader.setFloat(
        2 + i,
        switch (i) { 0 => _mark, 3 => pass.toDouble(), _ => 0 },
      );
    }
    return createShaderImageFilter(shader);
  }

  final double _mark = (++_marks % 65536).toDouble();
  static int _marks = 0;

  /// The clip for the strip's own layer.
  ///
  /// Only the strip is shown, but the layer has to be larger. The engine makes a layer as
  /// large as the bounds of its clip, so a speck in two of its corners does it. The specks
  /// are too small to hit one of the points at which pixels are sampled.
  Path _ownClip(_Placement placement) {
    final layer = placement.layerClip.shift(_offset);
    final speck = placement.layerClip.size * 1e-6;
    return Path()
      ..addRect(placement.stripClip.shift(_offset))
      ..addRect(layer.topLeft & speck)
      ..addRect(
        (layer.bottomRight - Offset(speck.width, speck.height)) & speck,
      );
  }
}
// coverage:ignore-end
