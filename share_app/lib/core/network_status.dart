import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';

/// Tracks whether the device is currently on Wi-Fi / Ethernet so synchronous
/// widget builders (`PicGrid`, `GalleryPage`, `StatusCard`, `StatusDetailPage`)
/// can apply Wi-Fi-only settings without async jitter.
class NetworkStatus {
  NetworkStatus._();

  static final NetworkStatus instance = NetworkStatus._();

  bool _isWifi = true;
  bool? _testOverride;
  bool _initialized = false;
  StreamSubscription<List<ConnectivityResult>>? _sub;

  bool get isWifi => _testOverride ?? _isWifi;

  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;
    await refresh();
    try {
      _sub ??= Connectivity().onConnectivityChanged.listen((results) {
        _isWifi = _hasUnmetered(results);
      });
    } catch (_) {}
  }

  Future<bool> refresh() async {
    try {
      final results = await Connectivity().checkConnectivity();
      _isWifi = _hasUnmetered(results);
    } catch (_) {
      // Keep last known state when connectivity plugin is unavailable (e.g. desktop/tests).
    }
    return isWifi;
  }

  static bool _hasUnmetered(List<ConnectivityResult> results) {
    if (results.isEmpty) return true;
    return results.contains(ConnectivityResult.wifi) ||
        results.contains(ConnectivityResult.ethernet);
  }

  @visibleForTesting
  void setWifiForTest(bool? value) {
    _testOverride = value;
  }

  Future<void> dispose() async {
    await _sub?.cancel();
    _sub = null;
    _initialized = false;
  }
}
