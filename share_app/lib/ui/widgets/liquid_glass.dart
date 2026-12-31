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

/// Hosts Apple's native iOS 26 / iOS 27 `UIGlassEffect` (`UIVisualEffectView` +
/// `UICornerConfiguration`) behind Flutter widgets via a non-intercepting `UiKitView`.
///
/// Only mount this widget when `settings.useLiquidGlass` is `true` (which is
/// gated strictly to iOS 26+). On iOS < 26 and Android, callers render the
/// classic UI directly without instantiating this widget.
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

  const ShareLiquidGlass({
    super.key,
    required this.child,
    this.capsule = false,
    this.borderRadius = 22.0,
    this.style = LiquidGlassStyle.regular,
    this.interactive = true,
    this.tintColor,
    this.padding,
    this.width,
    this.height,
    this.constraints,
  });

  @override
  State<ShareLiquidGlass> createState() => _ShareLiquidGlassState();
}

class _ShareLiquidGlassState extends State<ShareLiquidGlass> {
  static const String _viewType = 'com.hengye.share/liquid_glass';

  MethodChannel? _channel;
  Map<String, Object?>? _lastSentParams;

  Map<String, Object?> _buildParams() {
    return <String, Object?>{
      'style': widget.style == LiquidGlassStyle.clear ? 'clear' : 'regular',
      'isInteractive': widget.interactive,
      'isDark': ShareColors.isDark,
      'capsule': widget.capsule,
      'cornerRadius': widget.borderRadius,
      'tintColor': widget.tintColor?.toARGB32() ?? 0,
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
    _syncNativeParams();
  }

  @override
  void dispose() {
    _channel = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Theme / dark-mode changes rebuild ancestors without necessarily changing widget props.
    _syncNativeParams();

    final radius = BorderRadius.circular(
      widget.capsule ? 999.0 : widget.borderRadius,
    );
    final useNativePlatformView = !kIsWeb &&
        defaultTargetPlatform == TargetPlatform.iOS &&
        !LiquidGlassCapability.instance.isSimulatedInTest;

    final Widget backdrop = useNativePlatformView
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
                          ? const Color(0xFF1E1E22)
                          : const Color(0xFFFFFFFF)))
                  .withValues(alpha: ShareColors.isDark ? 0.58 : 0.72),
              borderRadius: radius,
              border: Border.all(
                color: (ShareColors.isDark ? Colors.white : Colors.black)
                    .withValues(alpha: ShareColors.isDark ? 0.16 : 0.08),
                width: 0.5,
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black
                      .withValues(alpha: ShareColors.isDark ? 0.28 : 0.10),
                  blurRadius: 18,
                  offset: const Offset(0, 6),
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
      duration: const Duration(milliseconds: 120),
      curve: Curves.easeOutCubic,
      child: body,
    );

    if (widget.tooltip != null && widget.tooltip!.isNotEmpty) {
      return Tooltip(message: widget.tooltip!, child: body);
    }
    return body;
  }
}
