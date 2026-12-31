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
/// hibernate their native `UiKitView` instances and keep 120Hz scroll silky.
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

/// Hosts Apple's native iOS 26 / iOS 27 `UIGlassEffect` (`UIVisualEffectView` +
/// `UICornerConfiguration`) behind Flutter widgets via a non-intercepting `UiKitView`.
///
/// Performance safeguards:
/// - Hibernates offscreen when [LiquidGlassActiveScope.isActiveOf] is `false`.
/// - On pushed secondary routes (`!route.isFirst`), defers creating the native
///   `UiKitView` until the route slide-in animation settles (eliminating iOS
///   PlatformView thread-merge stutter during page push transitions).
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

  /// When `true` (default), pushed secondary routes render a visually matched
  /// translucent surface during the ~280ms push animation and promote to the
  /// native `UiKitView` once the route settles. Set `false` for popovers/menus.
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

class _ShareLiquidGlassState extends State<ShareLiquidGlass> {
  static const String _viewType = 'com.hengye.share/liquid_glass';

  MethodChannel? _channel;
  Map<String, Object?>? _lastSentParams;
  Animation<double>? _routeAnim;
  bool _routeSettled = true;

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

  void _detachRouteListener() {
    _routeAnim?.removeStatusListener(_onRouteStatus);
    _routeAnim = null;
  }

  void _onRouteStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed && !_routeSettled && mounted) {
      setState(() => _routeSettled = true);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!widget.deferUntilRouteSettled) {
      _detachRouteListener();
      _routeSettled = true;
      return;
    }
    final route = ModalRoute.of(context);
    final anim = (route != null && !route.isFirst) ? route.animation : null;
    if (!identical(anim, _routeAnim)) {
      _detachRouteListener();
      _routeAnim = anim;
      if (anim == null || anim.status == AnimationStatus.completed) {
        _routeSettled = true;
      } else {
        _routeSettled = false;
        anim.addStatusListener(_onRouteStatus);
      }
    }
  }

  @override
  void didUpdateWidget(covariant ShareLiquidGlass oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncNativeParams();
  }

  @override
  void dispose() {
    _detachRouteListener();
    _channel = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scopeActive = LiquidGlassActiveScope.isActiveOf(context);
    final canHostNative = !kIsWeb &&
        defaultTargetPlatform == TargetPlatform.iOS &&
        !LiquidGlassCapability.instance.isSimulatedInTest &&
        scopeActive &&
        _routeSettled;

    if (canHostNative) {
      _syncNativeParams();
    } else if (_channel != null) {
      // PlatformView was unmounted (e.g. offscreen tab hibernation).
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
            key: const ValueKey('liquid_glass_native_surface'),
            decoration: BoxDecoration(
              color: (widget.tintColor ??
                      (ShareColors.isDark
                          ? const Color(0xFF242428)
                          : const Color(0xFFFFFFFF)))
                  .withValues(alpha: ShareColors.isDark ? 0.76 : 0.84),
              borderRadius: radius,
              border: Border.all(
                color: (ShareColors.isDark ? Colors.white : Colors.black)
                    .withValues(alpha: ShareColors.isDark ? 0.14 : 0.08),
                width: 0.5,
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

/// WeChat-style progressive top blur + smooth fade veil that softly melts scrolling
/// content beneath the status bar and floating navigation header without any hard edge.
///
/// Uses stepped Impeller-safe horizontal `ClipRect` + `BackdropFilter` bands topped
/// with a continuous surface gradient (avoiding Impeller `ShaderMask` + `BackdropFilter`
/// artifacts and incurring zero extra `UiKitView` overhead).
class ShareGlassProgressiveTopEdge extends StatelessWidget {
  final double height;
  final Color? surfaceColor;

  const ShareGlassProgressiveTopEdge({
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
    final topH = height * 0.48;
    final midH = height * 0.24;
    final lowH = height * 0.16;

    return IgnorePointer(
      key: const ValueKey('liquid_glass_progressive_top_edge'),
      child: RepaintBoundary(
        child: SizedBox(
          height: height,
          width: double.infinity,
          child: Stack(
            fit: StackFit.expand,
            children: [
              Column(
                children: [
                  SizedBox(
                    height: topH,
                    width: double.infinity,
                    child: ClipRect(
                      child: BackdropFilter(
                        filter: ImageFilter.blur(sigmaX: 14, sigmaY: 14),
                        child: const SizedBox.expand(),
                      ),
                    ),
                  ),
                  SizedBox(
                    height: midH,
                    width: double.infinity,
                    child: ClipRect(
                      child: BackdropFilter(
                        filter: ImageFilter.blur(sigmaX: 7, sigmaY: 7),
                        child: const SizedBox.expand(),
                      ),
                    ),
                  ),
                  SizedBox(
                    height: lowH,
                    width: double.infinity,
                    child: ClipRect(
                      child: BackdropFilter(
                        filter: ImageFilter.blur(sigmaX: 2.5, sigmaY: 2.5),
                        child: const SizedBox.expand(),
                      ),
                    ),
                  ),
                ],
              ),
              DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    stops: const [0.0, 0.46, 0.72, 0.90, 1.0],
                    colors: [
                      base.withValues(alpha: ShareColors.isDark ? 0.90 : 0.92),
                      base.withValues(alpha: ShareColors.isDark ? 0.74 : 0.76),
                      base.withValues(alpha: ShareColors.isDark ? 0.36 : 0.38),
                      base.withValues(alpha: ShareColors.isDark ? 0.10 : 0.10),
                      base.withValues(alpha: 0.0),
                    ],
                  ),
                ),
              ),
            ],
          ),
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
/// - Smooth progressive top blur + surface fade veil (`ShareGlassProgressiveTopEdge`)
/// - Clean centered bare title (no boxy glass pill around non-interactive text)
/// - Optional leading glass orb (e.g. back button) & trailing glass pill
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
    this.barHeight = 46.0,
    this.surfaceColor,
    this.blurTail = 18.0,
  });

  /// Total top clearance needed by the scrollable content beneath this bar.
  static double contentTopPadding(
    BuildContext context, {
    double barHeight = 46.0,
    double extra = 6.0,
  }) =>
      MediaQuery.paddingOf(context).top + barHeight + extra;

  @override
  Widget build(BuildContext context) {
    final topPad = MediaQuery.paddingOf(context).top;
    final bottomH = bottom != null ? 40.0 : 0.0;
    final totalBlurH = topPad + barHeight + bottomH + blurTail;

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
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      if (title != null)
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 84),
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

/// Standard iOS 26/27 circular Liquid Glass back button for secondary pages.
class ShareGlassBackButton extends StatelessWidget {
  final VoidCallback? onTap;

  const ShareGlassBackButton({super.key, this.onTap});

  @override
  Widget build(BuildContext context) {
    return ShareLiquidGlassButton(
      width: 38,
      height: 38,
      tooltip: '返回',
      onTap: onTap ?? () => Navigator.of(context).maybePop(),
      child: Icon(
        Icons.arrow_back_ios_new_rounded,
        size: 17,
        color: ShareColors.textPrimary,
      ),
    );
  }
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
      focusNow();
    } else if (status == AnimationStatus.dismissed) {
      anim.removeStatusListener(listener);
    }
  }

  anim.addStatusListener(listener);
}
