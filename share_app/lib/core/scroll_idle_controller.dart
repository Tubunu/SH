import 'dart:async';

import 'package:flutter/foundation.dart';

/// Tracks active high-speed feed scrolling so `scroll_idle_load_photo` can
/// defer image network requests until scrolling settles.
class ScrollIdleController {
  ScrollIdleController._();

  static final ScrollIdleController instance = ScrollIdleController._();

  final ValueNotifier<bool> scrolling = ValueNotifier<bool>(false);
  Timer? _idleTimer;

  void onScrollActive() {
    _idleTimer?.cancel();
    if (!scrolling.value) {
      scrolling.value = true;
    }
    _idleTimer = Timer(const Duration(milliseconds: 220), markIdle);
  }

  void markIdle() {
    _idleTimer?.cancel();
    _idleTimer = null;
    if (scrolling.value) {
      scrolling.value = false;
    }
  }
}
