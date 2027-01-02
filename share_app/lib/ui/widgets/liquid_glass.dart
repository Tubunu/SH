import 'dart:async';
import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/liquid_glass.dart';
import '../../core/settings.dart';
import '../app_theme.dart';

/// Visual variant matching Apple's iOS 26+ `UIGlassEffect.Style`.
enum LiquidGlassStyle {
  regular,
  clear,
}

/// Safely reads whether iOS 26/27 Liquid Glass UI is currently active without
/// requiring callers to thread a `WidgetRef` into static sheet/menu helpers.
bool isShareLiquidGlassActive(BuildContext context) {
  if (!LiquidGlassCapability.instance.isSupported) return false;
  try {
    return ProviderScope.containerOf(context, listen: false)
        .read(settingsProvider)
        .useLiquidGlass;
  } catch (_) {
    return initialSettings.useLiquidGlass;
  }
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

/// Tracks active full-screen non-opaque media overlay routes (such as
/// `GalleryPage`) across their entire lifecycle from `install()` until
/// `dispose()` (including the reverse zoom-out close animation) so underlying
/// routes keep native `UiKitView` `UIGlassEffect` views hibernated and their
/// hardware specular rim highlights never bleed through black media overlays.
class LiquidGlassOverlaySuppression {
  LiquidGlassOverlaySuppression._();

  static final Set<Route<dynamic>> _coveringRoutes = <Route<dynamic>>{};
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  static void push(Route<dynamic> route) {
    if (_coveringRoutes.add(route)) {
      revision.value++;
    }
  }

  static void pop(Route<dynamic> route) {
    if (_coveringRoutes.remove(route)) {
      revision.value++;
    }
  }

  static bool isCovering(Route<dynamic>? route) {
    if (_coveringRoutes.isEmpty) return false;
    return route == null || !_coveringRoutes.contains(route);
  }

  @visibleForTesting
  static void resetForTest() {
    if (_coveringRoutes.isNotEmpty) {
      _coveringRoutes.clear();
      revision.value++;
    }
  }
}

/// Mixin that tracks `route.isCurrent`, `route.animation`,
/// `route.secondaryAnimation`, and [LiquidGlassOverlaySuppression] of the
/// enclosing [ModalRoute] with zero per-frame callbacks.
///
/// Hibernates native `UiKitView`s whenever:
/// - Another route covers this route (`!route.isCurrent`, including non-opaque
///   routes like `GalleryPage`, dialogs, popovers, and modal bottom sheets whose
///   `canTransitionTo` does not drive `secondaryAnimation`).
/// - A full-screen media overlay is open or finishing its reverse dismiss
///   animation ([LiquidGlassOverlaySuppression]).
/// - Either route is mid-slide (`primaryAnim` or `secondaryAnim` animating).
mixin _RouteAtRestMixin<T extends StatefulWidget> on State<T> {
  ModalRoute<dynamic>? _route;
  Animation<double>? _primaryAnim;
  Animation<double>? _secondaryAnim;
  bool _routeAtRest = true;
  int _promoteToken = 0;

  bool get watchPrimaryRoute => true;
  bool get isRouteAtRest => _routeAtRest;

  @override
  void initState() {
    super.initState();
    LiquidGlassOverlaySuppression.revision
        .addListener(_onOverlaySuppressionChanged);
  }

  bool _computeRouteAtRest() {
    final isCurrent = _route?.isCurrent ?? true;
    if (!isCurrent) return false;
    if (LiquidGlassOverlaySuppression.isCovering(_route)) return false;
    final primaryOk = !watchPrimaryRoute ||
        _primaryAnim == null ||
        _primaryAnim!.status == AnimationStatus.completed;
    final secondaryOk = _secondaryAnim == null ||
        _secondaryAnim!.status == AnimationStatus.dismissed;
    return primaryOk && secondaryOk;
  }

  void _recomputeRouteAtRest() {
    final next = _computeRouteAtRest();
    if (!next) {
      _promoteToken++;
      if (_routeAtRest && mounted) {
        setState(() => _routeAtRest = false);
      }
      return;
    }
    if (!_routeAtRest && mounted) {
      if (LiquidGlassCapability.instance.isSimulatedInTest) {
        setState(() => _routeAtRest = true);
        return;
      }
      final token = ++_promoteToken;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || token != _promoteToken) return;
        if (_computeRouteAtRest() && !_routeAtRest) {
          setState(() => _routeAtRest = true);
        }
      });
    }
  }

  void _onRouteStatus(AnimationStatus _) => _recomputeRouteAtRest();

  void _onOverlaySuppressionChanged() {
    if (!mounted) return;
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _recomputeRouteAtRest();
      });
      return;
    }
    _recomputeRouteAtRest();
  }

  void _detachRouteListeners() {
    _primaryAnim?.removeStatusListener(_onRouteStatus);
    _secondaryAnim?.removeStatusListener(_onRouteStatus);
    _primaryAnim = null;
    _secondaryAnim = null;
    _route = null;
  }

  void syncRouteListeners() {
    final route = ModalRoute.of(context);
    _route = route;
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
    final nextAtRest = _computeRouteAtRest();
    if (!nextAtRest) {
      _promoteToken++;
      _routeAtRest = false;
    } else if (!_routeAtRest) {
      if (LiquidGlassCapability.instance.isSimulatedInTest) {
        _routeAtRest = true;
      } else {
        final token = ++_promoteToken;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || token != _promoteToken) return;
          if (_computeRouteAtRest() && !_routeAtRest) {
            setState(() => _routeAtRest = true);
          }
        });
      }
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    syncRouteListeners();
  }

  @override
  void dispose() {
    LiquidGlassOverlaySuppression.revision
        .removeListener(_onOverlaySuppressionChanged);
    _promoteToken++;
    _detachRouteListeners();
    super.dispose();
  }
}

/// Hosts Apple's native iOS 26 / iOS 27 `UIGlassEffect` (`UIVisualEffectView` +
/// `UICornerConfiguration`) behind Flutter widgets via a non-intercepting `UiKitView`.
///
/// Design & performance invariants:
/// - During horizontal route push/pop/swipe-back slides, renders an Impeller
///   GPU-blurred frosted glass pill (`ImageFilter.blur(sigma: 16)` + matched
///   frost & specular rim) with `0` live `UiKitView`s -> zero Frame-0 freeze,
///   zero PlatformView overlap clipping, locked 120fps transitions, AND matching
///   blurred translucency over both dark photos and light cards.
/// - Once the route settles, smoothly promotes to Apple's native `UIGlassEffect`
///   `UiKitView` and automatically unmounts the transition `BackdropFilter` on
///   crossfade completion (`0` button `BackdropFilter`s while idle/scrolling).
/// - Hibernates offscreen kept-alive `PageView` tabs via [LiquidGlassActiveScope].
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

  /// When `true` (default), uses the GPU-blurred frosted transition pill during
  /// route push/pop slides and promotes to native `UIGlassEffect` once settled.
  /// Set `false` for fast modal popovers and floating sheets.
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
  static final ImageFilter _transitionBlur = ImageFilter.blur(
    sigmaX: 18.0,
    sigmaY: 18.0,
    tileMode: TileMode.clamp,
  );

  MethodChannel? _channel;
  Map<String, Object?>? _lastSentParams;
  bool _nativeVisualReady = false;

  @override
  bool get watchPrimaryRoute => widget.deferUntilRouteSettled;

  Color get _effectiveTintColor {
    if (widget.tintColor != null) return widget.tintColor!;
    return ShareColors.isDark
        ? const Color(0x5626262C)
        : const Color(0x78FFFFFF);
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
    _syncNativeParams(force: false);
    // Flutter's _DarwinViewState._createNewUiKitView invokes this callback right
    // before its own `setState(() => _controller = controller)` in the same
    // microtask. Marking `_nativeVisualReady = true` synchronously here makes
    // the very next Flutter frame atomically remove `fallbackLayer` AND submit
    // `PlatformViewLayer(viewId)` (already configured at alpha=1.0) in ONE
    // single iOS CATransaction — zero double-white peak and zero dark dip!
    if (mounted && !_nativeVisualReady) {
      setState(() => _nativeVisualReady = true);
    }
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
    final isRealIos = !kIsWeb &&
        defaultTargetPlatform == TargetPlatform.iOS &&
        !LiquidGlassCapability.instance.isSimulatedInTest;
    final canHostNative = isRealIos && scopeActive && settled;

    Map<String, Object?>? creationParams;
    if (canHostNative) {
      if (_channel != null) {
        _syncNativeParams();
      } else {
        creationParams = _buildParams();
        _lastSentParams = creationParams;
      }
    } else {
      if (_channel != null) {
        _channel = null;
        _lastSentParams = null;
      }
      _nativeVisualReady = false;
    }

    final radius = BorderRadius.circular(
      widget.capsule ? 999.0 : widget.borderRadius,
    );
    final isDark = ShareColors.isDark;
    final frostTop = isDark ? const Color(0xC02E2E36) : const Color(0xE8FFFFFF);
    final frostBottom =
        isDark ? const Color(0xB0222228) : const Color(0xDEFCFCFE);
    final tintedTop = widget.tintColor != null
        ? Color.alphaBlend(
            widget.tintColor!.withValues(
              alpha: (widget.tintColor!.a * 0.80).clamp(0.22, 0.94),
            ),
            frostTop,
          )
        : null;
    final tintedBottom = widget.tintColor != null
        ? Color.alphaBlend(
            widget.tintColor!.withValues(
              alpha: (widget.tintColor!.a * 0.74).clamp(0.18, 0.90),
            ),
            frostBottom,
          )
        : null;

    // Match Apple UIGlassEffect's exact luminous brightness over BOTH white
    // pages and dark photos. Crucially, the outer ambient shadow is painted
    // strictly OUTSIDE the capsule via `_OuterGlassShadowPainter` (even-odd
    // clip) so `BackdropFilter` never samples black shadow pixels inside the
    // glass and never turns muddy grey during transitions.
    Widget frostBody = DecoratedBox(
      key: ValueKey(
        !scopeActive
            ? 'liquid_glass_hibernated_surface'
            : (settled
                ? 'liquid_glass_native_surface'
                : 'liquid_glass_transition_surface'),
      ),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: tintedTop != null && tintedBottom != null
              ? [tintedTop, tintedBottom]
              : [frostTop, frostBottom],
        ),
        borderRadius: radius,
        border: Border.all(
          color: isDark
              ? Colors.white.withValues(alpha: 0.14)
              : Colors.black.withValues(alpha: 0.022),
          width: 0.5,
        ),
      ),
    );

    // Only apply real Gaussian blur to the transition surface on real iOS while
    // onscreen; once native UIGlassEffect settles and crossfades in, `onEnd`
    // unmounts this layer completely so idle/scrolling uses 0 button blurs.
    final useBlurFallback = isRealIos && scopeActive;
    Widget fallbackLayer = CustomPaint(
      painter: _OuterGlassShadowPainter(
        capsule: widget.capsule,
        borderRadius: widget.borderRadius,
        shadowColor: Colors.black.withValues(alpha: isDark ? 0.20 : 0.042),
        blurSigma: 7.5,
        offset: const Offset(0, 2),
      ),
      child: useBlurFallback
          ? ClipRRect(
              borderRadius: radius,
              child: BackdropFilter(
                filter: _transitionBlur,
                child: frostBody,
              ),
            )
          : frostBody,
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

    final showFallback = !(canHostNative && _nativeVisualReady);

    // CRITICAL: Keep all 3 Stack slots permanently keyed at fixed indices!
    // Slot 0 swaps atomically to SizedBox.shrink() on the exact same Flutter
    // frame / iOS CATransaction that Slot 1 submits PlatformViewLayer(viewId)
    // at alpha=1.0 — zero Element remount, zero double-white peak, zero dark dip.
    Widget box = Stack(
      fit: StackFit.passthrough,
      children: [
        Positioned.fill(
          key: const ValueKey('liquid_glass_fallback_slot'),
          child: showFallback
              ? IgnorePointer(child: fallbackLayer)
              : const SizedBox.shrink(),
        ),
        Positioned.fill(
          key: const ValueKey('liquid_glass_native_slot'),
          child: canHostNative
              ? IgnorePointer(
                  child: UiKitView(
                    key: const ValueKey('liquid_glass_uikit_view'),
                    viewType: _viewType,
                    creationParams: creationParams ?? _buildParams(),
                    creationParamsCodec: const StandardMessageCodec(),
                    hitTestBehavior: PlatformViewHitTestBehavior.transparent,
                    onPlatformViewCreated: _onPlatformViewCreated,
                  ),
                )
              : const SizedBox.shrink(),
        ),
        KeyedSubtree(
          key: const ValueKey('liquid_glass_content_slot'),
          child: content,
        ),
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

/// Paints a soft ambient drop shadow strictly OUTSIDE the glass pill's interior
/// using an even-odd clip path so an inner `BackdropFilter` never samples black
/// shadow pixels through the glass (eliminating dark-grey darkening).
class _OuterGlassShadowPainter extends CustomPainter {
  final bool capsule;
  final double borderRadius;
  final Color shadowColor;
  final double blurSigma;
  final Offset offset;

  const _OuterGlassShadowPainter({
    required this.capsule,
    required this.borderRadius,
    required this.shadowColor,
    required this.blurSigma,
    required this.offset,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = Offset.zero & size;
    final r = capsule ? size.shortestSide * 0.5 : borderRadius;
    final rrect = RRect.fromRectAndRadius(rect, Radius.circular(r));

    final outerClip = rect.inflate(blurSigma * 3.0 + offset.distance);
    final holePath = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(outerClip)
      ..addRRect(rrect);

    canvas.save();
    canvas.clipPath(holePath);
    final paint = Paint()
      ..color = shadowColor
      ..maskFilter = MaskFilter.blur(BlurStyle.normal, blurSigma);
    canvas.drawRRect(rrect.shift(offset), paint);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _OuterGlassShadowPainter old) =>
      old.capsule != capsule ||
      old.borderRadius != borderRadius ||
      old.shadowColor != shadowColor ||
      old.blurSigma != blurSigma ||
      old.offset != offset;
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

/// Single option entry for [ShareGlassPopupMenuButton] and [showShareGlassPopoverMenu].
class ShareGlassMenuItem<T> {
  final T value;
  final String label;
  final IconData? icon;
  final bool destructive;

  const ShareGlassMenuItem({
    required this.value,
    required this.label,
    this.icon,
    this.destructive = false,
  });
}

/// Opens a native iOS 26/27 Liquid Glass floating popover menu anchored cleanly
/// beneath [anchorRect] (never obscuring the top glass trigger pill).
Future<T?> showShareGlassPopoverMenu<T>({
  required BuildContext context,
  required List<ShareGlassMenuItem<T>> items,
  Rect? anchorRect,
  double width = 192.0,
}) {
  final media = MediaQuery.of(context);
  final screenW = media.size.width;
  final screenH = media.size.height;
  final topPad = media.padding.top;
  final dividerColor = (ShareColors.isDark ? Colors.white : Colors.black)
      .withValues(alpha: ShareColors.isDark ? 0.10 : 0.07);

  final top = anchorRect != null
      ? math.min(anchorRect.bottom + 8.0, screenH - 180.0)
      : topPad + 56.0;
  final right = anchorRect != null
      ? math.max(12.0, screenW - anchorRect.right)
      : 14.0;
  final alignRight = anchorRect == null || anchorRect.center.dx >= screenW * 0.45;
  final left = alignRight ? null : math.max(12.0, anchorRect.left);

  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: true,
    barrierLabel: '菜单',
    barrierColor:
        Colors.black.withValues(alpha: ShareColors.isDark ? 0.28 : 0.10),
    transitionDuration: const Duration(milliseconds: 210),
    transitionBuilder: (ctx, anim, _, child) {
      final curved = CurvedAnimation(
        parent: anim,
        curve: Curves.easeOutQuart,
        reverseCurve: Curves.easeInCubic,
      );
      return FadeTransition(
        opacity: curved,
        child: ScaleTransition(
          scale: Tween<double>(begin: 0.88, end: 1.0).animate(curved),
          alignment: alignRight ? Alignment.topRight : Alignment.topLeft,
          child: child,
        ),
      );
    },
    pageBuilder: (ctx, _, _) {
      return Stack(
        children: [
          Positioned(
            top: top,
            right: alignRight ? right : null,
            left: alignRight ? null : left,
            child: ShareLiquidGlass(
              key: const ValueKey('liquid_glass_popover_menu'),
              capsule: false,
              borderRadius: 20,
              deferUntilRouteSettled: false,
              width: width,
              constraints: BoxConstraints(
                maxHeight: math.max(180.0, screenH - top - 32.0),
              ),
              tintColor: ShareColors.isDark
                  ? const Color(0x8A1E1E24)
                  : const Color(0x94FFFFFF),
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var i = 0; i < items.length; i++) ...[
                      if (i > 0)
                        Divider(
                          height: 0.5,
                          thickness: 0.5,
                          color: dividerColor,
                        ),
                      InkWell(
                        onTap: () => Navigator.of(ctx).pop(items[i].value),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 15,
                            vertical: 12.5,
                          ),
                          child: Row(
                            children: [
                              if (items[i].icon != null) ...[
                                Icon(
                                  items[i].icon,
                                  size: 19,
                                  color: items[i].destructive
                                      ? Colors.redAccent
                                      : ShareColors.textPrimary
                                          .withValues(alpha: 0.82),
                                ),
                                const SizedBox(width: 11),
                              ],
                              Expanded(
                                child: Text(
                                  items[i].label,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w400,
                                    color: items[i].destructive
                                        ? Colors.redAccent
                                        : ShareColors.textPrimary,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ],
      );
    },
  );
}

/// Drop-in Liquid Glass replacement for `PopupMenuButton` inside `ShareGlassActionPill`
/// or as a standalone `44×44` circular glass orb.
class ShareGlassPopupMenuButton<T> extends StatefulWidget {
  final List<ShareGlassMenuItem<T>> Function(BuildContext context) itemBuilder;
  final ValueChanged<T> onSelected;
  final IconData icon;
  final double iconSize;
  final String tooltip;
  final bool standalone;
  final double menuWidth;

  const ShareGlassPopupMenuButton({
    super.key,
    required this.itemBuilder,
    required this.onSelected,
    this.icon = Icons.more_horiz_rounded,
    this.iconSize = 22.0,
    this.tooltip = '更多',
    this.standalone = false,
    this.menuWidth = 192.0,
  });

  @override
  State<ShareGlassPopupMenuButton<T>> createState() =>
      _ShareGlassPopupMenuButtonState<T>();
}

class _ShareGlassPopupMenuButtonState<T>
    extends State<ShareGlassPopupMenuButton<T>> {
  final GlobalKey _triggerKey = GlobalKey();

  Future<void> _open() async {
    Rect? anchor;
    final ro = _triggerKey.currentContext?.findRenderObject();
    if (ro is RenderBox && ro.hasSize) {
      final topLeft = ro.localToGlobal(Offset.zero);
      anchor = topLeft & ro.size;
    }
    final items = widget.itemBuilder(context);
    if (items.isEmpty) return;
    final picked = await showShareGlassPopoverMenu<T>(
      context: context,
      items: items,
      anchorRect: anchor,
      width: widget.menuWidth,
    );
    if (picked != null && mounted) {
      widget.onSelected(picked);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.standalone) {
      return ShareLiquidGlassButton(
        key: _triggerKey,
        width: 44,
        height: 44,
        tooltip: widget.tooltip,
        onTap: _open,
        child: Icon(
          widget.icon,
          size: widget.iconSize,
          color: ShareColors.textPrimary,
        ),
      );
    }
    return SizedBox(
      key: _triggerKey,
      width: 44,
      height: 44,
      child: ShareGlassActionPill.iconButton(
        icon: widget.icon,
        iconSize: widget.iconSize,
        tooltip: widget.tooltip,
        onPressed: _open,
      ),
    );
  }
}

/// Presents a modal bottom sheet that automatically upgrades into a floating
/// detached iOS 26/27 Liquid Glass sheet (`UIGlassEffect` + rounded `28pt`
/// capsule + grab handle) when Liquid Glass UI is active, while keeping the
/// classic Material `showModalBottomSheet` 100% untouched on Android / older iOS
/// or when the user disables Liquid Glass.
Future<T?> showShareGlassBottomSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool? useGlass,
  bool isScrollControlled = false,
  bool darkSurface = false,
  bool constrainHeight = true,
  Color? classicBackgroundColor,
  ShapeBorder? classicShape,
}) {
  final glass = useGlass ?? isShareLiquidGlassActive(context);
  if (!glass) {
    return showModalBottomSheet<T>(
      context: context,
      backgroundColor: classicBackgroundColor,
      shape: classicShape,
      isScrollControlled: isScrollControlled,
      builder: builder,
    );
  }

  final isDark = darkSurface || ShareColors.isDark;
  final tint = isDark ? const Color(0x961D1D22) : const Color(0x9CFFFFFF);
  final handleColor = (isDark ? Colors.white : Colors.black)
      .withValues(alpha: isDark ? 0.24 : 0.16);

  return showModalBottomSheet<T>(
    context: context,
    backgroundColor: Colors.transparent,
    elevation: 0,
    barrierColor: Colors.black.withValues(alpha: isDark ? 0.42 : 0.20),
    isScrollControlled: true,
    useSafeArea: false,
    builder: (ctx) {
      final media = MediaQuery.of(ctx);
      final bottomInset =
          math.max(media.padding.bottom, media.viewInsets.bottom);
      final maxH = math.max(240.0, media.size.height * 0.80);

      Widget inner = MediaQuery.removePadding(
        context: ctx,
        removeTop: true,
        removeBottom: true,
        child: Builder(builder: builder),
      );

      Widget cardContent;
      if (constrainHeight) {
        cardContent = ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxH),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: 8),
              Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: handleColor,
                  borderRadius: BorderRadius.circular(999),
                ),
              ),
              const SizedBox(height: 4),
              Flexible(child: inner),
              const SizedBox(height: 6),
            ],
          ),
        );
      } else {
        cardContent = Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 8),
            Container(
              width: 36,
              height: 4,
              decoration: BoxDecoration(
                color: handleColor,
                borderRadius: BorderRadius.circular(999),
              ),
            ),
            Flexible(child: inner),
          ],
        );
      }

      return Padding(
        padding: EdgeInsets.fromLTRB(
          12,
          media.padding.top + 24,
          12,
          math.max(bottomInset, 10.0),
        ),
        child: ShareLiquidGlass(
          key: const ValueKey('liquid_glass_bottom_sheet'),
          capsule: false,
          borderRadius: 28,
          deferUntilRouteSettled: false,
          tintColor: tint,
          child: cardContent,
        ),
      );
    },
  );
}

/// WeChat-style seamless progressive top blur + smooth surface mist veil.
///
/// Uses a two-pass separable 19-tap GLSL Gaussian fragment shader
/// (`shaders/progressive_blur.frag`) via Impeller's `ImageFilter.shader` +
/// `ImageFilter.compose` inside ONE `ClipRect` + `BackdropFilter`, so blur
/// radius tapers pixel-continuously to exact `0.0` at the bottom edge with
/// zero horizontal seams or stepped bands.
///
/// Stays active continuously across route transitions (preventing any flash
/// when returning to a route), while hibernating offscreen kept-alive tabs via
/// [LiquidGlassActiveScope].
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

  /// Set `false` on pages where content starts below the header (e.g.
  /// `ComposePage`, `SearchPage`, `ShareGlassScaffold(padBodyTop: true)`) so
  /// they render the smooth mist veil without unnecessary backdrop passes.
  final bool enableBlur;

  const ShareGlassProgressiveTopEdge({
    super.key,
    required this.height,
    this.surfaceColor,
    this.enableBlur = true,
  });

  @override
  State<ShareGlassProgressiveTopEdge> createState() =>
      _ShareGlassProgressiveTopEdgeState();
}

class _ShareGlassProgressiveTopEdgeState
    extends State<ShareGlassProgressiveTopEdge> {
  ImageFilter? _cachedFilter;
  double _cachedBandPx = -1;
  double _cachedRadiusPx = -1;
  FragmentProgram? _cachedProgram;
  FragmentShader? _activeHoriz;
  FragmentShader? _activeVert;
  final List<FragmentShader> _pendingDispose = <FragmentShader>[];
  bool _disposeScheduled = false;
  Animation<double>? _primaryAnim;
  bool _primaryAtRest = true;

  @override
  void initState() {
    super.initState();
    ShareGlassProgressiveTopEdge._programNotifier.addListener(_onProgramLoaded);
    if (ImageFilter.isShaderFilterSupported &&
        ShareGlassProgressiveTopEdge._programNotifier.value == null) {
      unawaited(ShareGlassProgressiveTopEdge.precache());
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    // Watch ONLY primary animation on pushed secondary routes (!isFirst):
    // - MainShell (isFirst) stays active across transitions (ZERO return flash!).
    // - Pushed routes skip RuntimeEffect shader while sliding horizontally
    //   (preventing Impeller's ShouldRasterizeForRuntimeEffects horizontal seam
    //   line at y = topPad while x != 0!).
    final nextAnim = (route != null && !route.isFirst) ? route.animation : null;
    if (!identical(nextAnim, _primaryAnim)) {
      _primaryAnim?.removeStatusListener(_onPrimaryStatus);
      _primaryAnim = nextAnim;
      _primaryAnim?.addStatusListener(_onPrimaryStatus);
    }
    _primaryAtRest =
        _primaryAnim == null || _primaryAnim!.status == AnimationStatus.completed;
  }

  void _onPrimaryStatus(AnimationStatus status) {
    final next = status == AnimationStatus.completed;
    if (next != _primaryAtRest && mounted) {
      setState(() => _primaryAtRest = next);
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
    _primaryAnim?.removeStatusListener(_onPrimaryStatus);
    _primaryAnim = null;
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
    final useShader = widget.enableBlur &&
        ImageFilter.isShaderFilterSupported &&
        program != null &&
        scopeActive &&
        _primaryAtRest &&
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

/// Sleek floating Liquid Glass segmented tab bar capsule for multi-tab pages
/// (`NoticePage`, `StopicPage`, `HistoryPage`, `KeywordPage`, `LoginPage`).
class ShareGlassTabBar extends StatelessWidget {
  final TabController controller;
  final List<String> tabs;
  final bool isScrollable;

  const ShareGlassTabBar({
    super.key,
    required this.controller,
    required this.tabs,
    this.isScrollable = false,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = ShareColors.isDark;
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 6, 14, 4),
      child: ShareLiquidGlass(
        key: const ValueKey('liquid_glass_tab_bar'),
        capsule: true,
        height: 40,
        padding: const EdgeInsets.all(3),
        child: TabBar(
          controller: controller,
          isScrollable: isScrollable,
          tabAlignment: isScrollable ? TabAlignment.start : TabAlignment.fill,
          dividerColor: Colors.transparent,
          splashBorderRadius: BorderRadius.circular(999),
          indicatorSize: TabBarIndicatorSize.tab,
          indicator: BoxDecoration(
            color: isDark
                ? Colors.white.withValues(alpha: 0.18)
                : Colors.black.withValues(alpha: 0.085),
            borderRadius: BorderRadius.circular(999),
          ),
          labelColor: ShareColors.accent,
          unselectedLabelColor: ShareColors.textPrimary.withValues(alpha: 0.72),
          labelStyle: const TextStyle(
            fontSize: 13.5,
            fontWeight: FontWeight.w600,
          ),
          unselectedLabelStyle: const TextStyle(
            fontSize: 13.5,
            fontWeight: FontWeight.w400,
          ),
          labelPadding: isScrollable
              ? const EdgeInsets.symmetric(horizontal: 14)
              : EdgeInsets.zero,
          tabs: [for (final t in tabs) Tab(text: t, height: 34)],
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
  final double bottomHeight;
  final double barHeight;
  final Color? surfaceColor;
  final double blurTail;

  /// When `true`, lays out [title] in the full available width between [leading]
  /// and [trailing] instead of symmetric centered insets (ideal for compact
  /// morphing segmented pills inside the top bar).
  final bool expandTitle;

  /// Controls whether the top progressive edge runs the GLSL blur pass.
  final bool enableBlur;

  const ShareGlassTopBar({
    super.key,
    this.leading,
    this.title,
    this.trailing,
    this.bottom,
    this.bottomHeight = 50.0,
    this.barHeight = 48.0,
    this.surfaceColor,
    this.blurTail = 24.0,
    this.expandTitle = false,
    this.enableBlur = true,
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
    final bottomH = bottom != null ? bottomHeight : 0.0;
    final totalBlurH = topPad + barHeight + bottomH + blurTail;
    final titleInset = trailing != null ? 112.0 : 58.0;

    return Stack(
      children: [
        ShareGlassProgressiveTopEdge(
          height: totalBlurH,
          surfaceColor: surfaceColor,
          enableBlur: enableBlur,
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
                  child: expandTitle
                      ? Row(
                          children: [
                            ?leading,
                            if (leading != null) const SizedBox(width: 8),
                            Expanded(
                              child: Center(child: title ?? const SizedBox.shrink()),
                            ),
                            if (trailing != null) const SizedBox(width: 8),
                            ?trailing,
                          ],
                        )
                      : Stack(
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

/// Drop-in Liquid Glass scaffold wrapper for secondary pages.
///
/// Automatically removes redundant `MediaQuery.padding.top` when offsetting
/// [body] beneath the floating header so nested `ListView`s never get a double
/// status-bar gap, while preserving the classic [Scaffold] + [AppBar] 100%
/// untouched whenever [useGlass] is `false`.
class ShareGlassScaffold extends StatelessWidget {
  final bool useGlass;
  final Color? backgroundColor;
  final PreferredSizeWidget classicAppBar;
  final Widget body;
  final Widget? leading;
  final Widget? title;
  final String? titleText;
  final Widget? trailing;
  final Widget? glassBottom;
  final double glassBottomHeight;
  final Color? surfaceColor;
  final Widget? floatingActionButton;
  final Widget? bottomOverlay;
  final bool padBodyTop;

  const ShareGlassScaffold({
    super.key,
    required this.useGlass,
    required this.classicAppBar,
    required this.body,
    this.backgroundColor,
    this.leading,
    this.title,
    this.titleText,
    this.trailing,
    this.glassBottom,
    this.glassBottomHeight = 50.0,
    this.surfaceColor,
    this.floatingActionButton,
    this.bottomOverlay,
    this.padBodyTop = true,
  });

  @override
  Widget build(BuildContext context) {
    if (!useGlass) {
      return Scaffold(
        backgroundColor: backgroundColor,
        appBar: classicAppBar,
        body: body,
        floatingActionButton: floatingActionButton,
      );
    }

    final topPad = MediaQuery.paddingOf(context).top;
    final headerClearance =
        topPad + 48.0 + (glassBottom != null ? glassBottomHeight : 0.0) + 4.0;
    final resolvedLeading = leading ??
        (Navigator.of(context).canPop() ? const ShareGlassBackButton() : null);
    final resolvedTitle = title ??
        (titleText != null
            ? Text(
                titleText!,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w600,
                  color: ShareColors.textPrimary,
                ),
              )
            : null);

    final contentChild = padBodyTop
        ? Padding(
            padding: EdgeInsets.only(top: headerClearance),
            child: MediaQuery.removePadding(
              context: context,
              removeTop: true,
              child: body,
            ),
          )
        : MediaQuery.removePadding(
            context: context,
            removeTop: true,
            child: body,
          );

    return Scaffold(
      backgroundColor: backgroundColor,
      floatingActionButton: floatingActionButton,
      body: Stack(
        children: [
          Positioned.fill(child: contentChild),
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: ShareGlassTopBar(
              leading: resolvedLeading,
              title: resolvedTitle,
              trailing: trailing,
              bottom: glassBottom,
              bottomHeight: glassBottomHeight,
              surfaceColor: surfaceColor ?? backgroundColor,
              enableBlur: !padBodyTop,
            ),
          ),
          if (bottomOverlay != null)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: bottomOverlay!,
            ),
        ],
      ),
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

/// Compact pill-shaped text button in Liquid Glass style (e.g. `发送`, `清空`, `保存`).
class ShareGlassTextPillButton extends StatelessWidget {
  final String label;
  final VoidCallback? onTap;
  final bool emphasized;
  final bool loading;

  const ShareGlassTextPillButton({
    super.key,
    required this.label,
    required this.onTap,
    this.emphasized = false,
    this.loading = false,
  });

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null && !loading;
    final fg = emphasized
        ? (enabled ? Colors.white : Colors.white.withValues(alpha: 0.55))
        : (enabled
            ? ShareColors.textPrimary
            : ShareColors.textPrimary.withValues(alpha: 0.4));
    return ShareLiquidGlassButton(
      height: 40,
      padding: const EdgeInsets.symmetric(horizontal: 15),
      tintColor: emphasized
          ? ShareColors.accent.withValues(alpha: enabled ? 0.88 : 0.42)
          : null,
      onTap: enabled ? onTap : null,
      child: loading
          ? SizedBox(
              width: 15,
              height: 15,
              child: CircularProgressIndicator(strokeWidth: 2, color: fg),
            )
          : Text(
              label,
              style: TextStyle(
                fontSize: 14,
                fontWeight: emphasized ? FontWeight.w600 : FontWeight.w500,
                color: fg,
              ),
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
/// completes and settles cleanly, preventing iOS third-party keyboards from
/// colliding with route landing and native glass mounting.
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

  void scheduleFocus() {
    if (LiquidGlassCapability.instance.isSimulatedInTest) {
      WidgetsBinding.instance.addPostFrameCallback((_) => focusNow());
      return;
    }
    Future<void>.delayed(const Duration(milliseconds: 85), focusNow);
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
      scheduleFocus();
    } else if (status == AnimationStatus.dismissed) {
      anim.removeStatusListener(listener);
    }
  }

  anim.addStatusListener(listener);
}
