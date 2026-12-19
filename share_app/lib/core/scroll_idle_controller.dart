import 'dart:async';

import 'package:flutter/foundation.dart';

/// Tracks active high-speed feed scrolling so `scroll_idle_load_photo` can
/// defer image network requests until scrolling settles.
class ScrollIdleController {
  ScrollIdleController._();

  static final ScrollIdleController instance = ScrollIdleController._();

  final ValueNotifier<bool> scrolling = ValueNotifier<bool>(false);
  final Stopwatch _clock = Stopwatch()..start();
  Timer? _idleTimer;
  int _lastScrollTickMs = 0;
  static const int _idleDelayMs = 220;

  void onScrollActive() {
    _lastScrollTickMs = _clock.elapsedMilliseconds;
    if (!scrolling.value) {
      scrolling.value = true;
    }
    _idleTimer ??= Timer(const Duration(milliseconds: _idleDelayMs), _checkIdle);
  }

  void _checkIdle() {
    final elapsed = _clock.elapsedMilliseconds - _lastScrollTickMs;
    final remaining = (_idleDelayMs - elapsed).clamp(0, _idleDelayMs);
    if (remaining > 16) {
      _idleTimer = Timer(Duration(milliseconds: remaining), _checkIdle);
      return;
    }
    markIdle();
  }

  void markIdle() {
    _idleTimer?.cancel();
    _idleTimer = null;
    if (scrolling.value) {
      scrolling.value = false;
    }
  }
}
