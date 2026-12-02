import 'dart:async';

import 'package:flutter/services.dart';

import 'settings.dart';

/// Unified audio & haptic feedback router honoring `sound_off`, `ringtone_type`,
/// `vibration_on`, `vibration_feedback`, `vibrate_like`, and `remind_by_vibration`.
class ShareFeedback {
  ShareFeedback._();

  /// Ringtone type indices matching `settings_spec.dart`:
  /// 1 = 首页有新的微博, 2 = 未读通知, 3 = 视频下载成功
  static const int soundNewFeed = 1;
  static const int soundUnreadNotice = 2;
  static const int soundVideoSaved = 3;

  static void vibrateLike(AppSettings settings) {
    if (!settings.vibrationOn) return;
    if (!settings.vibrateOnLike && !settings.vibrationFeedback) return;
    unawaited(HapticFeedback.lightImpact());
  }

  static void vibrateSend(AppSettings settings) {
    if (!settings.vibrationOn || !settings.vibrationFeedback) return;
    unawaited(HapticFeedback.selectionClick());
  }

  static void playSound(AppSettings settings, int type) {
    if (settings.soundOff) return;
    if (!settings.ringtoneTypes.contains(type)) return;
    unawaited(SystemSound.play(SystemSoundType.click));
  }

  static void notifyNewUnread(AppSettings settings) {
    if (!settings.notifyOpen) return;
    if (settings.vibrationOn && settings.remindByVibration) {
      unawaited(HapticFeedback.mediumImpact());
    }
    playSound(settings, soundUnreadNotice);
  }
}
