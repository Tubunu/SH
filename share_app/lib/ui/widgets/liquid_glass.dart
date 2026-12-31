import 'dart:async';
import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../../core/liquid_glass.dart';
import '../app_theme.dart';

/// Visual variant matching Apple's iOS 26+ `UIGlassEffect.Style`.
enum LiquidGlassStyle {
  regular,
  clear,
}

/// Propagates whether an ancestor tab or container is currently onscreen so
/// offscreen kept-alive tabs (such as hidden `PageView` tabs in `MainShell`)
/// hibernate their native `UiKitView` instances and progressive blur shaders.
class LiquidGlassActiveScope extends InheritedWidget {
  final bool active;

  const LiquidGlassActiveScope({
    super.key,
    required this.active,
    required super.child,
  });

  static bool isActiveOf(BuildContext context) {
    return context
            .dependOnInheritedWidgetOfExactType<LiquidGlassActiveScope>()
            ?.active ??
        true;
  }

  @override
  bool updateShouldNotify(covariant LiquidGlassActiveScope oldWidget) =>
      oldWidget.active != active;
}

/// Mixin that tracks BOTH `route.animation` AND `route.secondaryAnimation` of
/// the enclosing [ModalRoute] with zero per-frame callbacks.
///
/// Whenever ANY push, pop, interactive left-edge swipe-back, or mid-screen
/// swipe-back is active on either this route or a route above it, [isRouteAtRest]
/// flips to `false` synchronously on frame 0 so native `UiKitView`s and GPU
/// backdrop blur shaders hibernate for the entire transition (locked 120fps).
mixin _RouteAtRestMixin<T extends StatefulWidget> on State<T> {
  Animation<double>? _primaryAnim;
  Animation<double>? _secondaryAnim;
  bool _routeAtRest = true;

  bool get watchPrimaryRoute => true;
  bool get isRouteAtRest => _routeAtRest;

  bool _computeRouteAtRest() {
    final primaryOk = !watchPrimaryRoute ||
        _primaryAnim == null ||
        _primaryAnim!.status == AnimationStatus.completed;
    final secondaryOk = _secondaryAnim == null ||
        _secondaryAnim!.status == AnimationStatus.dismissed;
    return primaryOk && secondaryOk;
  }

  void _onRouteStatus(AnimationStatus _) {
    final next = _computeRouteAtRest();
    if (next != _routeAtRest && mounted) {
      setState(() => _routeAtRest = next);
    }
  }

  void _detachRouteListeners() {
    _primaryAnim?.removeStatusListener(_onRouteStatus);
    _secondaryAnim?.removeStatusListener(_onRouteStatus);
    _primaryAnim = null;
    _secondaryAnim = null;
  }

  void syncRouteListeners() {
    final route = ModalRoute.of(context);
    final nextPrimary = watchPrimaryRoute ? route?.animation : null;
    final nextSecondary = route?.secondaryAnimation;

    if (!identical(nextPrimary, _primaryAnim)) {
      _primaryAnim?.removeStatusListener(_onRouteStatus);
      _primaryAnim = nextPrimary;
      _primaryAnim?.addStatusListener(_onRouteStatus);
    }
    if (!identical(nextSecondary, _secondaryAnim)) {
      _secondaryAnim?.removeStatusListener(_onRouteStatus);
      _secondaryAnim = nextSecondary;
      _secondaryAnim?.addStatusListener(_onRouteStatus);
    }
    _routeAtRest = _computeRouteAtRest();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    syncRouteListeners();
  }

  @override
  void dispose() {
    _detachRouteListeners();
    super.dispose();
  }
}

/// Hosts Apple's native iOS 26 / iOS 27 `UIGlassEffect` (`UIVisualEffectView` +
/// `UICornerConfiguration`) behind Flutter widgets via a non-intercepting `UiKitView`.
///
/// Performance safeguards:
/// - Hibernates offscreen when [LiquidGlassActiveScope.isActiveOf] is `false`.
/// - Hibernates on BOTH the pushing/popping route AND the route underneath
///   during every push, pop, and interactive swipe-back gesture (`0` live
///   `UiKitView`s during slide transitions -> zero Hybrid Composition thread-merge
///   stutter).
/// - Uses luminous WeChat-inspired light/dark glass tint by default so surfaces
///   stay bright and crisp over dark photos and videos.
class ShareLiquidGlass extends StatefulWidget {
  final Widget child;
  final bool capsule;
  final double borderRadius;
  final LiquidGlassStyle style;
  final bool interactive;
  final Color? tintColor;
  final EdgeInsetsGeometry? padding;
  final double? width;
  final double? height;
  final BoxConstraints? constraints;

  /// When `true` (default), renders a visually matched translucent Flutter
  /// surface during route push/pop/swipe-back transitions and promotes to the
  /// native `UiKitView` once the route settles. Set `false` for fast modal
  /// popovers (e.g. group dropdown).
  final bool deferUntilRouteSettled;

  const ShareLiquidGlass({
    super.key,
    required this.child,
    this.capsule = false,
    this.borderRadius = 22.0,
    this.style = LiquidGlassStyle.regular,
    this.interactive = false,
    this.tintColor,
    this.padding,
    this.width,
    this.height,
    this.constraints,
    this.deferUntilRouteSettled = true,
  });

  @override
  State<ShareLiquidGlass> createState() => _ShareLiquidGlassState();
}

class _ShareLiquidGlassState extends State<ShareLiquidGlass>
    with _RouteAtRestMixin<ShareLiquidGlass> {
  static const String _viewType = 'com.hengye.share/liquid_glass';

  MethodChannel? _channel;
  Map<String, Object?>? _lastSentParams;

  @override
  bool get watchPrimaryRoute => widget.deferUntilRouteSettled;

  Color get _effectiveTintColor {
    if (widget.tintColor != null) return widget.tintColor!;
    return ShareColors.isDark
        ? const Color(0x4626262B)
        : const Color(0x5AFFFFFF);
  }

  Map<String, Object?> _buildParams() {
    return <String, Object?>{
      'style': widget.style == LiquidGlassStyle.clear ? 'clear' : 'regular',
      'isInteractive': widget.interactive,
      'isDark': ShareColors.isDark,
      'capsule': widget.capsule,
      'cornerRadius': widget.borderRadius,
      'tintColor': _effectiveTintColor.toARGB32(),
    };
  }

  void _onPlatformViewCreated(int viewId) {
    _channel = MethodChannel('com.hengye.share/liquid_glass_$viewId');
    _syncNativeParams(force: true);
  }

  void _syncNativeParams({bool force = false}) {
    final ch = _channel;
    if (ch == null) return;
    final next = _buildParams();
    if (!force && mapEquals(_lastSentParams, next)) return;
    _lastSentParams = next;
    ch.invokeMethod<void>('update', next).catchError((_) {});
  }

  @override
  void didUpdateWidget(covariant ShareLiquidGlass oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.deferUntilRouteSettled != widget.deferUntilRouteSettled) {
      syncRouteListeners();
    }
    _syncNativeParams();
  }

  @override
  void dispose() {
    _channel = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scopeActive = LiquidGlassActiveScope.isActiveOf(context);
    final settled = isRouteAtRest;
    final canHostNative = !kIsWeb &&
        defaultTargetPlatform == TargetPlatform.iOS &&
        !LiquidGlassCapability.instance.isSimulatedInTest &&
        scopeActive &&
        settled;

    if (canHostNative) {
      _syncNativeParams();
    } else if (_channel != null) {
      // PlatformView was unmounted (e.g. offscreen tab or route slide hibernation).
      _channel = null;
      _lastSentParams = null;
    }

    final radius = BorderRadius.circular(
      widget.capsule ? 999.0 : widget.borderRadius,
    );

    final Widget backdrop = canHostNative
        ? UiKitView(
            viewType: _viewType,
            creationParams: _buildParams(),
            creationParamsCodec: const StandardMessageCodec(),
            hitTestBehavior: PlatformViewHitTestBehavior.transparent,
            onPlatformViewCreated: _onPlatformViewCreated,
          )
        : DecoratedBox(
            key: ValueKey(
              settled
                  ? 'liquid_glass_native_surface'
                  : 'liquid_glass_transition_surface',
            ),
            decoration: BoxDecoration(
              color: (widget.tintColor ??
                      (ShareColors.isDark
                          ? const Color(0xFF242428)
                          : const Color(0xFFFFFFFF)))
                  .withValues(alpha: ShareColors.isDark ? 0.78 : 0.88),
              borderRadius: radius,
              border: Border.all(
                color: (ShareColors.isDark ? Colors.white : Colors.black)
                    .withValues(alpha: ShareColors.isDark ? 0.16 : 0.07),
                width: 0.6,
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black
                      .withValues(alpha: ShareColors.isDark ? 0.24 : 0.08),
                  blurRadius: 16,
                  offset: const Offset(0, 4),
                ),
              ],
            ),
          );

    Widget content = Material(
      type: MaterialType.transparency,
      child: widget.padding != null
          ? Padding(padding: widget.padding!, child: widget.child)
          : widget.child,
    );
    content = ClipRRect(
      borderRadius: radius,
      child: content,
    );

    Widget box = Stack(
      fit: StackFit.passthrough,
      children: [
        Positioned.fill(
          child: IgnorePointer(child: backdrop),
        ),
        content,
      ],
    );

    if (widget.constraints != null) {
      box = ConstrainedBox(constraints: widget.constraints!, child: box);
    }
    if (widget.width != null || widget.height != null) {
      box = SizedBox(width: widget.width, height: widget.height, child: box);
    }
    return box;
  }
}

/// Interactive circular or capsule Liquid Glass button with spring scale press feedback.
class ShareLiquidGlassButton extends StatefulWidget {
  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final String? tooltip;
  final double? width;
  final double? height;
  final EdgeInsetsGeometry? padding;
  final bool capsule;
  final double borderRadius;
  final Color? tintColor;
  final LiquidGlassStyle style;
  final bool deferUntilRouteSettled;

  const ShareLiquidGlassButton({
    super.key,
    required this.child,
    this.onTap,
    this.onLongPress,
    this.tooltip,
    this.width,
    this.height,
    this.padding,
    this.capsule = true,
    this.borderRadius = 22.0,
    this.tintColor,
    this.style = LiquidGlassStyle.regular,
    this.deferUntilRouteSettled = true,
  });

  @override
  State<ShareLiquidGlassButton> createState() => _ShareLiquidGlassButtonState();
}

class _ShareLiquidGlassButtonState extends State<ShareLiquidGlassButton> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    Widget body = ShareLiquidGlass(
      capsule: widget.capsule,
      borderRadius: widget.borderRadius,
      style: widget.style,
      tintColor: widget.tintColor,
      width: widget.width,
      height: widget.height,
      deferUntilRouteSettled: widget.deferUntilRouteSettled,
      child: InkWell(
        onTap: widget.onTap,
        onLongPress: widget.onLongPress,
        onHighlightChanged: (v) {
          if (_pressed != v && mounted) {
            setState(() => _pressed = v);
          }
        },
        borderRadius:
            BorderRadius.circular(widget.capsule ? 999.0 : widget.borderRadius),
        child: Center(
          child: widget.padding != null
              ? Padding(padding: widget.padding!, child: widget.child)
              : widget.child,
        ),
      ),
    );

    body = AnimatedScale(
      scale: _pressed ? 0.93 : 1.0,
      duration: const Duration(milliseconds: 110),
      curve: Curves.easeOutCubic,
      child: body,
    );

    if (widget.tooltip != null && widget.tooltip!.isNotEmpty) {
      return Tooltip(message: widget.tooltip!, child: body);
    }
    return body;
  }
}

/// WeChat-proportioned (`44pt` tall, roomy `44×44` icon slots with `4pt` gap)
/// floating Liquid Glass pill for top-right dual/multi icon actions.
class ShareGlassActionPill extends StatelessWidget {
  final List<Widget> children;

  const ShareGlassActionPill({
    super.key,
    required this.children,
  });

  /// Builds a roomy `44 × 44` icon button sized to match WeChat's iOS 26/27
  /// top-right twin-icon glass pill.
  static Widget iconButton({
    required IconData icon,
    required VoidCallback? onPressed,
    String? tooltip,
    double iconSize = 21.0,
    Color? color,
  }) {
    return IconButton(
      padding: EdgeInsets.zero,
      style: IconButton.styleFrom(
        minimumSize: const Size(44, 44),
        fixedSize: const Size(44, 44),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      constraints: const BoxConstraints.tightFor(width: 44, height: 44),
      tooltip: tooltip,
      onPressed: onPressed,
      icon: Icon(
        icon,
        size: iconSize,
        color: color ?? ShareColors.textPrimary,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final spaced = <Widget>[];
    for (var i = 0; i < children.length; i++) {
      if (i > 0) spaced.add(const SizedBox(width: 4));
      spaced.add(children[i]);
    }
    return ShareLiquidGlass(
      capsule: true,
      height: 44,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: spaced,
      ),
    );
  }
}

/// WeChat-style seamless progressive top blur + smooth surface mist veil.
///
/// Uses a two-pass separable 19-tap GLSL Gaussian fragment shader
/// (`shaders/progressive_blur.frag`) via Impeller's `ImageFilter.shader` +
/// `ImageFilter.compose` inside ONE `ClipRect` + `BackdropFilter`, so blur
/// radius tapers pixel-continuously to exact `0.0` at the bottom edge with
/// zero horizontal seams or stepped bands.
///
/// Automatically pauses the GPU blur pass during route transitions and on
/// offscreen kept-alive tabs so push/pop/swipe-back animations stay at 120fps.
class ShareGlassProgressiveTopEdge extends StatefulWidget {
  static const String _shaderAsset = 'shaders/progressive_blur.frag';

  static final ValueNotifier<FragmentProgram?> _programNotifier =
      ValueNotifier<FragmentProgram?>(null);
  static Future<void>? _loading;

  /// Preloads the progressive blur GLSL shader during app startup.
  static Future<void> precache() {
    if (!ImageFilter.isShaderFilterSupported) {
      return Future<void>.value();
    }
    if (_programNotifier.value != null) {
      return Future<void>.value();
    }
    return _loading ??= FragmentProgram.fromAsset(_shaderAsset).then((prog) {
      _programNotifier.value = prog;
    }).catchError((_) {
      _loading = null;
    });
  }

  final double height;
  final Color? surfaceColor;

  const ShareGlassProgressiveTopEdge({
    super.key,
    required this.height,
    this.surfaceColor,
  });

  @override
  State<ShareGlassProgressiveTopEdge> createState() =>
      _ShareGlassProgressiveTopEdgeState();
}

class _ShareGlassProgressiveTopEdgeState
    extends State<ShareGlassProgressiveTopEdge>
    with _RouteAtRestMixin<ShareGlassProgressiveTopEdge> {
  ImageFilter? _cachedFilter;
  double _cachedBandPx = -1;
  double _cachedRadiusPx = -1;
  FragmentProgram? _cachedProgram;
  FragmentShader? _activeHoriz;
  FragmentShader? _activeVert;
  final List<FragmentShader> _pendingDispose = <FragmentShader>[];
  bool _disposeScheduled = false;

  @override
  void initState() {
    super.initState();
    ShareGlassProgressiveTopEdge._programNotifier.addListener(_onProgramLoaded);
    if (ImageFilter.isShaderFilterSupported &&
        ShareGlassProgressiveTopEdge._programNotifier.value == null) {
      unawaited(ShareGlassProgressiveTopEdge.precache());
    }
  }

  void _onProgramLoaded() {
    if (mounted) setState(() {});
  }

  void _scheduleDisposeOldShaders() {
    if (_disposeScheduled || _pendingDispose.isEmpty) return;
    _disposeScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _disposeScheduled = false;
      for (final shader in _pendingDispose) {
        shader.dispose();
      }
      _pendingDispose.clear();
    });
  }

  ImageFilter _resolveFilter(
    FragmentProgram program,
    double bandHeightPx,
    double maxRadiusPx,
  ) {
    if (_cachedFilter != null &&
        identical(_cachedProgram, program) &&
        _cachedBandPx == bandHeightPx &&
        _cachedRadiusPx == maxRadiusPx) {
      return _cachedFilter!;
    }
    if (_activeHoriz != null) _pendingDispose.add(_activeHoriz!);
    if (_activeVert != null) _pendingDispose.add(_activeVert!);
    _scheduleDisposeOldShaders();

    final horiz = program.fragmentShader()
      ..setFloat(0, 1.0)
      ..setFloat(1, 1.0)
      ..setFloat(2, 1.0)
      ..setFloat(3, 0.0)
      ..setFloat(4, bandHeightPx)
      ..setFloat(5, maxRadiusPx);
    final vert = program.fragmentShader()
      ..setFloat(0, 1.0)
      ..setFloat(1, 1.0)
      ..setFloat(2, 0.0)
      ..setFloat(3, 1.0)
      ..setFloat(4, bandHeightPx)
      ..setFloat(5, maxRadiusPx);

    _activeHoriz = horiz;
    _activeVert = vert;
    _cachedProgram = program;
    _cachedBandPx = bandHeightPx;
    _cachedRadiusPx = maxRadiusPx;
    _cachedFilter = ImageFilter.compose(
      outer: ImageFilter.shader(vert),
      inner: ImageFilter.shader(horiz),
    );
    return _cachedFilter!;
  }

  @override
  void dispose() {
    ShareGlassProgressiveTopEdge._programNotifier
        .removeListener(_onProgramLoaded);
    _activeHoriz?.dispose();
    _activeVert?.dispose();
    for (final shader in _pendingDispose) {
      shader.dispose();
    }
    _pendingDispose.clear();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final base = widget.surfaceColor ??
        (ShareColors.isTransparent
            ? (ShareColors.isDark ? const Color(0xFF141418) : Colors.white)
            : ShareColors.pageBg);
    final scopeActive = LiquidGlassActiveScope.isActiveOf(context);
    final program = ShareGlassProgressiveTopEdge._programNotifier.value;
    final useShader = ImageFilter.isShaderFilterSupported &&
        program != null &&
        scopeActive &&
        isRouteAtRest &&
        widget.height > 1.0;

    ImageFilter? blurFilter;
    if (useShader) {
      final dpr = MediaQuery.devicePixelRatioOf(context);
      final bandPx = (widget.height * dpr).roundToDouble().clamp(1.0, 4096.0);
      final maxRadiusLogical = math.min(28.0, widget.height * 0.28);
      final maxRadiusPx =
          (maxRadiusLogical * dpr).roundToDouble().clamp(1.0, 128.0);
      blurFilter = _resolveFilter(program, bandPx, maxRadiusPx);
    }

    final isDark = ShareColors.isDark;
    final veil = DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          stops: const [0.0, 0.35, 0.64, 0.86, 1.0],
          colors: useShader
              ? [
                  base.withValues(alpha: isDark ? 0.80 : 0.78),
                  base.withValues(alpha: isDark ? 0.62 : 0.60),
                  base.withValues(alpha: isDark ? 0.32 : 0.30),
                  base.withValues(alpha: isDark ? 0.08 : 0.08),
                  base.withValues(alpha: 0.0),
                ]
              : [
                  base.withValues(alpha: isDark ? 0.88 : 0.88),
                  base.withValues(alpha: isDark ? 0.72 : 0.72),
                  base.withValues(alpha: isDark ? 0.38 : 0.38),
                  base.withValues(alpha: isDark ? 0.10 : 0.10),
                  base.withValues(alpha: 0.0),
                ],
        ),
      ),
    );

    return IgnorePointer(
      key: const ValueKey('liquid_glass_progressive_top_edge'),
      child: RepaintBoundary(
        child: SizedBox(
          height: widget.height,
          width: double.infinity,
          child: blurFilter != null
              ? Stack(
                  fit: StackFit.expand,
                  children: [
                    ClipRect(
                      child: BackdropFilter(
                        filter: blurFilter,
                        child: const SizedBox.expand(),
                      ),
                    ),
                    veil,
                  ],
                )
              : veil,
        ),
      ),
    );
  }
}

/// Subtle pure-gradient bottom veil placed behind floating bottom chrome so
/// scrolling text softens cleanly without extra blur cost.
class ShareGlassBottomFade extends StatelessWidget {
  final double height;
  final Color? surfaceColor;

  const ShareGlassBottomFade({
    super.key,
    required this.height,
    this.surfaceColor,
  });

  @override
  Widget build(BuildContext context) {
    final base = surfaceColor ??
        (ShareColors.isTransparent
            ? (ShareColors.isDark ? const Color(0xFF141418) : Colors.white)
            : ShareColors.pageBg);
    return IgnorePointer(
      child: SizedBox(
        height: height,
        width: double.infinity,
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              stops: const [0.0, 0.55, 1.0],
              colors: [
                base.withValues(alpha: 0.0),
                base.withValues(alpha: ShareColors.isDark ? 0.45 : 0.52),
                base.withValues(alpha: ShareColors.isDark ? 0.82 : 0.86),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Reusable WeChat-inspired iOS 26/27 floating top header:
/// - Smooth pixel-continuous progressive top blur + mist veil (`ShareGlassProgressiveTopEdge`)
/// - Clean centered bare title (no boxy glass pill around non-interactive text)
/// - Optional leading `44×44` glass orb (e.g. back button) & trailing wide glass pill
class ShareGlassTopBar extends StatelessWidget {
  final Widget? leading;
  final Widget? title;
  final Widget? trailing;
  final Widget? bottom;
  final double barHeight;
  final Color? surfaceColor;
  final double blurTail;

  const ShareGlassTopBar({
    super.key,
    this.leading,
    this.title,
    this.trailing,
    this.bottom,
    this.barHeight = 48.0,
    this.surfaceColor,
    this.blurTail = 26.0,
  });

  /// Total top clearance needed by the scrollable content beneath this bar.
  static double contentTopPadding(
    BuildContext context, {
    double barHeight = 48.0,
    double extra = 6.0,
  }) =>
      MediaQuery.paddingOf(context).top + barHeight + extra;

  @override
  Widget build(BuildContext context) {
    final topPad = MediaQuery.paddingOf(context).top;
    final bottomH = bottom != null ? 40.0 : 0.0;
    final totalBlurH = topPad + barHeight + bottomH + blurTail;
    final titleInset = trailing != null ? 112.0 : 58.0;

    return Stack(
      children: [
        ShareGlassProgressiveTopEdge(
          height: totalBlurH,
          surfaceColor: surfaceColor,
        ),
        Padding(
          padding: EdgeInsets.only(top: topPad),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                height: barHeight,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      if (title != null)
                        Padding(
                          padding: EdgeInsets.symmetric(horizontal: titleInset),
                          child: Center(child: title),
                        ),
                      Row(
                        children: [
                          ?leading,
                          const Spacer(),
                          ?trailing,
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              ?bottom,
            ],
          ),
        ),
      ],
    );
  }
}

/// Standard iOS 26/27 `44×44` circular Liquid Glass back button matching WeChat.
class ShareGlassBackButton extends StatelessWidget {
  final VoidCallback? onTap;

  const ShareGlassBackButton({super.key, this.onTap});

  @override
  Widget build(BuildContext context) {
    return ShareLiquidGlassButton(
      width: 44,
      height: 44,
      tooltip: '返回',
      onTap: onTap ?? () => Navigator.of(context).maybePop(),
      child: Icon(
        Icons.arrow_back_ios_new_rounded,
        size: 19,
        color: ShareColors.textPrimary,
      ),
    );
  }
}

/// Returns a [Future] that completes immediately if the enclosing route is
/// already settled, or waits until its push animation finishes so async
/// network/storage results do not trigger heavy rebuilds mid-slide.
Future<void> waitForRouteTransition(BuildContext context) {
  final route = ModalRoute.of(context);
  final anim = route?.animation;
  if (anim == null || anim.status == AnimationStatus.completed) {
    return Future<void>.value();
  }
  final completer = Completer<void>();
  void listener(AnimationStatus status) {
    if (status == AnimationStatus.completed ||
        status == AnimationStatus.dismissed) {
      anim.removeStatusListener(listener);
      if (!completer.isCompleted) completer.complete();
    }
  }

  anim.addStatusListener(listener);
  return completer.future;
}

/// Requests focus on [focusNode] only after the enclosing route's push transition
/// completes, preventing the iOS keyboard animation from colliding with the
/// page slide-in transition.
void requestFocusAfterRouteTransition(
  BuildContext context,
  FocusNode focusNode, {
  bool Function()? mountedCheck,
}) {
  void focusNow() {
    if ((mountedCheck?.call() ?? true) && focusNode.canRequestFocus) {
      focusNode.requestFocus();
    }
  }

  final route = ModalRoute.of(context);
  final anim = route?.animation;
  if (anim == null || anim.status == AnimationStatus.completed) {
    WidgetsBinding.instance.addPostFrameCallback((_) => focusNow());
    return;
  }
  void listener(AnimationStatus status) {
    if (status == AnimationStatus.completed) {
      anim.removeStatusListener(listener);
      WidgetsBinding.instance.addPostFrameCallback((_) => focusNow());
    } else if (status == AnimationStatus.dismissed) {
      anim.removeStatusListener(listener);
    }
  }

  anim.addStatusListener(listener);
}
