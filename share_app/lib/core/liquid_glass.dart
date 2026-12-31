import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Runtime capability gate for Apple's native iOS 26 / iOS 27 Liquid Glass (`UIGlassEffect`).
///
/// Strictly returns `true` ONLY on iOS 26.0+ (including iOS 27) via the native
/// `com.hengye.share/platform` channel. On iOS < 26, Android, Windows, macOS,
/// Linux, and Web, [isSupported] is always `false` so the app renders classic UI.
class LiquidGlassCapability {
  LiquidGlassCapability._();

  static final LiquidGlassCapability instance = LiquidGlassCapability._();

  static const MethodChannel _platformChannel =
      MethodChannel('com.hengye.share/platform');

  bool _supported = false;

  /// Optional test hook allowing unit/widget tests to simulate iOS 26/27 vs
  /// Android/older iOS deterministically.
  @visibleForTesting
  bool? debugSupportedOverride;

  /// Whether the running device natively supports iOS 26+ `UIGlassEffect`.
  bool get isSupported => debugSupportedOverride ?? _supported;

  /// `true` when [debugSupportedOverride] is explicitly active during tests.
  bool get isSimulatedInTest => debugSupportedOverride != null;

  /// Queries the iOS native layer once during app startup (`main()`).
  Future<bool> init() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS) {
      _supported = false;
      return false;
    }
    try {
      final supported =
          await _platformChannel.invokeMethod<bool>('supportsLiquidGlass');
      _supported = supported == true;
    } catch (_) {
      _supported = false;
    }
    return _supported;
  }

  @visibleForTesting
  void resetForTest() {
    _supported = false;
    debugSupportedOverride = null;
  }
}
