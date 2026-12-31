import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'liquid_glass.dart';
import 'models.dart';
import 'network_status.dart';
import 'notice.dart';
import 'settings_spec.dart';

/// Custom / Transparent skin configuration serialized in `theme_custom_value`.
class CustomThemeConfig {
  final int primaryColorValue;
  final int accentColorValue;
  final String? backgroundImagePath;
  final double blurRadius; // 0..25
  final double maskAlpha; // 0..1
  final bool lightFont; // true=white text on dark/photo, false=dark text

  const CustomThemeConfig({
    this.primaryColorValue = 0xFFB693AE,
    this.accentColorValue = 0xFFDDA5AD,
    this.backgroundImagePath,
    this.blurRadius = 6.0,
    this.maskAlpha = 0.25,
    this.lightFont = true,
  });

  Color get primaryColor => Color(primaryColorValue);
  Color get accentColor => Color(accentColorValue);

  CustomThemeConfig copyWith({
    int? primaryColorValue,
    int? accentColorValue,
    String? backgroundImagePath,
    bool clearImage = false,
    double? blurRadius,
    double? maskAlpha,
    bool? lightFont,
  }) {
    return CustomThemeConfig(
      primaryColorValue: primaryColorValue ?? this.primaryColorValue,
      accentColorValue: accentColorValue ?? this.accentColorValue,
      backgroundImagePath:
          clearImage ? null : (backgroundImagePath ?? this.backgroundImagePath),
      blurRadius: blurRadius ?? this.blurRadius,
      maskAlpha: maskAlpha ?? this.maskAlpha,
      lightFont: lightFont ?? this.lightFont,
    );
  }

  Map<String, dynamic> toJson() => {
        'primary': primaryColorValue,
        'accent': accentColorValue,
        'imagePath': backgroundImagePath,
        'blur': blurRadius,
        'maskAlpha': maskAlpha,
        'lightFont': lightFont,
      };

  factory CustomThemeConfig.fromJsonString(String? raw) {
    if (raw == null || raw.isEmpty) return const CustomThemeConfig();
    try {
      final m = jsonDecode(raw);
      if (m is! Map) return const CustomThemeConfig();
      return CustomThemeConfig(
        primaryColorValue: jsonInt(m['primary'], 0xFFB693AE),
        accentColorValue: jsonInt(m['accent'], 0xFFDDA5AD),
        backgroundImagePath: jsonNullableStr(m['imagePath']),
        blurRadius: jsonDouble(m['blur'], 6.0),
        maskAlpha: jsonDouble(m['maskAlpha'], 0.25),
        lightFont: jsonBool(m['lightFont'], true),
      );
    } catch (_) {
      return const CustomThemeConfig();
    }
  }
}

/// Complete exact palette specification for all 21+1 Share v3.9.6 themes.
class ShareThemePreset {
  final String key;
  final String name;
  final Color themeColor;
  final Color themeDarkColor;
  final Color accent;
  final Color windowBg;
  final Color mainBg;
  final Color cardBg;
  final Color repostBg;
  final Color divider;
  final Color textPrimary;
  final Color textSecondary;
  final Color textTertiary;
  final bool dark;
  final bool pureBlack;
  final bool isLightTheme; // white / white_blue have white toolbar by design
  final bool isTransparent;
  final bool isCustom;

  const ShareThemePreset({
    required this.key,
    required this.name,
    required this.themeColor,
    required this.themeDarkColor,
    required this.accent,
    this.windowBg = const Color(0xFFF2F2F5),
    this.mainBg = const Color(0xFFFFFFFF),
    this.cardBg = const Color(0xFFFFFFFF),
    this.repostBg = const Color(0xFFF5F5F8),
    this.divider = const Color(0xFFECECF0),
    this.textPrimary = const Color(0xFF222226),
    this.textSecondary = const Color(0xFF8A8A93),
    this.textTertiary = const Color(0xFFA0A0A8),
    this.dark = false,
    this.pureBlack = false,
    this.isLightTheme = false,
    this.isTransparent = false,
    this.isCustom = false,
  });

  /// Ordered list of the 21 visible theme rows in `ThemeListActivity` (`C0465Kk`)
  /// plus the hidden `night_green_black` (`ShareAppTheme_GreenBlack`) style.
  static const all = <ShareThemePreset>[
    ShareThemePreset(
      key: 'transparent',
      name: '透明',
      themeColor: Color(0xFF3F51B5),
      themeDarkColor: Color(0xFF00796B),
      accent: Color(0xFFFD5523),
      windowBg: Colors.transparent,
      mainBg: Color(0x33FFFFFF),
      cardBg: Color(0x28FFFFFF),
      repostBg: Color(0x22FFFFFF),
      divider: Color(0x16000000),
      textPrimary: Color(0xFFFFFFFF),
      textSecondary: Color(0xFFEEEEEE),
      textTertiary: Color(0xFFDDDDDD),
      isTransparent: true,
    ),
    ShareThemePreset(
      key: 'custom',
      name: '自定义',
      themeColor: Color(0xFF607D8B),
      themeDarkColor: Color(0xFF455A64),
      accent: Color(0xFFFF6826),
      isCustom: true,
    ),
    ShareThemePreset(
      key: 'elegant_purple',
      name: '淡雅紫',
      themeColor: Color(0xFFB693AE),
      themeDarkColor: Color(0xFF666BB3),
      accent: Color(0xFFDDA5AD),
    ),
    ShareThemePreset(
      key: 'green',
      name: '小草绿',
      themeColor: Color(0xFF50BBA7),
      themeDarkColor: Color(0xFF309887),
      accent: Color(0xFFE27866),
    ),
    ShareThemePreset(
      key: 'night_blue',
      name: '夜间蓝',
      themeColor: Color(0xFF263238),
      themeDarkColor: Color(0xFF212C30),
      accent: Color(0xFF208FB9),
      windowBg: Color(0xFF212B30),
      mainBg: Color(0xFF37474F),
      cardBg: Color(0xFF314047),
      repostBg: Color(0xFF2B3940),
      divider: Color(0xFF232E33),
      textPrimary: Color(0xFFE5E7E8),
      textSecondary: Color(0xFFA3ABAE),
      textTertiary: Color(0xFF798F97),
      dark: true,
    ),
    ShareThemePreset(
      key: 'night',
      name: '夜间黑',
      themeColor: Color(0xFF212121),
      themeDarkColor: Color(0xFF000000),
      accent: Color(0xFF009688),
      windowBg: Color(0xFF212121),
      mainBg: Color(0xFF181818),
      cardBg: Color(0xFF303030),
      repostBg: Color(0xFF282828),
      divider: Color(0xFF202020),
      textPrimary: Color(0xFFFFFFFF),
      textSecondary: Color(0xFFCCCCCC),
      textTertiary: Color(0xFF888888),
      dark: true,
    ),
    ShareThemePreset(
      key: 'white',
      name: '今夜白',
      themeColor: Color(0xFFFFFFFF),
      themeDarkColor: Color(0xFFFFFFFF),
      accent: Color(0xFF15C6B5),
      textPrimary: Color(0xFF333333),
      isLightTheme: true,
    ),
    ShareThemePreset(
      key: 'light_blue',
      name: '天空蓝',
      themeColor: Color(0xFF638CCC),
      themeDarkColor: Color(0xFF537BBA),
      accent: Color(0xFFF38393),
    ),
    ShareThemePreset(
      key: 'pink',
      name: '少女粉',
      themeColor: Color(0xFFFB7299),
      themeDarkColor: Color(0xFFD66182),
      accent: Color(0xFF859CA3),
    ),
    ShareThemePreset(
      key: 'grey',
      name: '低调灰',
      themeColor: Color(0xFF607D8B),
      themeDarkColor: Color(0xFF4C748A),
      accent: Color(0xFFF9AA33),
    ),
    ShareThemePreset(
      key: 'dark_red',
      name: '暗影红',
      themeColor: Color(0xFFBE3144),
      themeDarkColor: Color(0xFF872341),
      accent: Color(0xFFBE3144),
    ),
    ShareThemePreset(
      key: 'blue',
      name: '知乎蓝',
      themeColor: Color(0xFF2196F3),
      themeDarkColor: Color(0xFF1976D2),
      accent: Color(0xFF916FFF),
    ),
    ShareThemePreset(
      key: 'teal',
      name: '水鸭青',
      themeColor: Color(0xFF009688),
      themeDarkColor: Color(0xFF00796B),
      accent: Color(0xFFFD5523),
    ),
    ShareThemePreset(
      key: 'red',
      name: '姨妈红',
      themeColor: Color(0xFFDB4437),
      themeDarkColor: Color(0xFFC53929),
      accent: Color(0xFFDB615B),
    ),
    ShareThemePreset(
      key: 'orange',
      name: '伊藤橙',
      themeColor: Color(0xFFFF9800),
      themeDarkColor: Color(0xFFF57C00),
      accent: Color(0xFFDB7D98),
    ),
    ShareThemePreset(
      key: 'deep_blue',
      name: '绅士蓝',
      themeColor: Color(0xFF3F51B5),
      themeDarkColor: Color(0xFF303F9F),
      accent: Color(0xFFFF4081),
    ),
    ShareThemePreset(
      key: 'purple',
      name: '基佬紫',
      themeColor: Color(0xFF673AB7),
      themeDarkColor: Color(0xFF4925A0),
      accent: Color(0xFF0BC4B1),
    ),
    ShareThemePreset(
      key: 'brown',
      name: '古铜棕',
      themeColor: Color(0xFF9C6D5C),
      themeDarkColor: Color(0xFFA2624F),
      accent: Color(0xFF3B4B77),
    ),
    ShareThemePreset(
      key: 'black',
      name: '嘿嘿嘿',
      themeColor: Color(0xFF212121),
      themeDarkColor: Color(0xFF000000),
      accent: Color(0xFF000000),
    ),
    ShareThemePreset(
      key: 'amoled',
      name: 'A屏黑',
      themeColor: Color(0xFF000000),
      themeDarkColor: Color(0xFF000000),
      accent: Color(0xFF009688),
      windowBg: Color(0xFF000000),
      mainBg: Color(0xFF000000),
      cardBg: Color(0xFF000000),
      repostBg: Color(0xFF212121),
      divider: Color(0xFF202020),
      textPrimary: Color(0xFFFFFFFF),
      textSecondary: Color(0xFFCCCCCC),
      textTertiary: Color(0xFF888888),
      dark: true,
      pureBlack: true,
    ),
    ShareThemePreset(
      key: 'white_blue',
      name: '微博蓝',
      themeColor: Color(0xFFFFFFFF),
      themeDarkColor: Color(0xFFFFFFFF),
      accent: Color(0xFF5F88BA),
      textPrimary: Color(0xFF333333),
      isLightTheme: true,
    ),
    ShareThemePreset(
      key: 'night_green_black',
      name: '青黑夜',
      themeColor: Color(0xFF00BCD4),
      themeDarkColor: Color(0xFF00ADB5),
      accent: Color(0xFFEEFD54),
      windowBg: Color(0xFF212B30),
      mainBg: Color(0xFF37474F),
      cardBg: Color(0xFF314047),
      repostBg: Color(0xFF2B3940),
      divider: Color(0xFF232E33),
      textPrimary: Color(0xFFE5E7E8),
      textSecondary: Color(0xFFA3ABAE),
      textTertiary: Color(0xFF798F97),
      dark: true,
    ),
  ];

  static ShareThemePreset byKey(String key) {
    final normalized = switch (key) {
      'default' => 'elegant_purple',
      'nightblue' => 'night_blue',
      _ => key,
    };
    return all.firstWhere(
      (e) => e.key == normalized,
      orElse: () => all.firstWhere((e) => e.key == 'elegant_purple'),
    );
  }
}

/// Persisted user preferences mirroring Share v3.9.6 `SharedPreferences`.
class AppSettings {
  final String themeKey;
  final bool followSystemDark;
  final bool showSource;
  final bool showVerified;
  final bool confirmBeforeExit;
  final bool vibrateOnLike;
  final CustomThemeConfig customTheme;
  final Map<String, Object?> prefs;

  const AppSettings({
    this.themeKey = 'elegant_purple',
    this.followSystemDark = false,
    this.showSource = true,
    this.showVerified = true,
    this.confirmBeforeExit = true,
    this.vibrateOnLike = true,
    this.customTheme = const CustomThemeConfig(),
    this.prefs = const <String, Object?>{},
  });

  static const _prefix = 'prefs_';

  static Future<AppSettings> load() async {
    final p = await SharedPreferences.getInstance();
    final prefs = <String, Object?>{};

    for (final entry in prefIndex.entries) {
      final item = entry.value;
      final key = '$_prefix${entry.key}';
      switch (item.kind) {
        case PrefKind.toggle:
          final v = p.getBool(key);
          if (v != null) prefs[entry.key] = v;
        case PrefKind.choice:
        case PrefKind.slider:
          final v = p.get(key);
          if (v is int) {
            prefs[entry.key] = v;
          } else if (v is double) {
            prefs[entry.key] = v.round();
          } else if (v is String) {
            final parsed = int.tryParse(v);
            if (parsed != null) prefs[entry.key] = parsed;
          }
        case PrefKind.multi:
          final v = p.getStringList(key);
          if (v != null) {
            prefs[entry.key] = v.map(int.tryParse).whereType<int>().toList();
          }
        case PrefKind.nav:
          break;
      }
    }

    for (final extraListKey in const [
      'block_keywords',
      'drawer_menu_order',
      'drawer_menu_hidden',
    ]) {
      final val = p.getStringList('$_prefix$extraListKey');
      if (val != null) prefs[extraListKey] = val;
    }
    for (final extraBoolKey in const [
      'accent_color_theme',
      'tool_bar_color_theme',
      'is_developer_unlocked',
      'theme_transparent_font_color',
      'ios_liquid_glass',
    ]) {
      final val = p.getBool('$_prefix$extraBoolKey');
      if (val != null) prefs[extraBoolKey] = val;
    }
    for (final extraStrKey in const [
      'theme_custom_value',
      'auto_night_mode_duration',
      'publish_source',
      'save_photo_path',
      'last_light_theme',
      'night_manual_light_trigger',
    ]) {
      final val = p.getString('$_prefix$extraStrKey');
      if (val != null) prefs[extraStrKey] = val;
    }

    return AppSettings(
      themeKey: p.getString('${_prefix}theme') ?? 'elegant_purple',
      followSystemDark: p.getBool('${_prefix}follow_system_dark') ?? false,
      showSource: p.getBool('${_prefix}show_source') ?? true,
      showVerified: p.getBool('${_prefix}show_verified') ?? true,
      confirmBeforeExit: p.getBool('${_prefix}confirm_exit') ?? true,
      vibrateOnLike: p.getBool('${_prefix}vibrate_like') ?? true,
      customTheme: CustomThemeConfig.fromJsonString(
        p.getString('${_prefix}theme_custom_value'),
      ),
      prefs: prefs,
    );
  }

  Object? pref(String key) {
    if (prefs.containsKey(key)) return prefs[key];
    return prefIndex[key]?.defaultValue;
  }

  bool flag(String key) => pref(key) is bool ? pref(key)! as bool : false;

  int choiceOf(String key) {
    final v = pref(key);
    if (v is int) return v;
    if (v is num) return v.round();
    return 0;
  }

  List<int> multiOf(String key) {
    final v = pref(key);
    if (v is List<int>) return v;
    if (v is List) return v.whereType<int>().toList();
    return const [];
  }

  List<String> stringListOf(String key, [List<String> fallback = const []]) {
    final v = prefs[key];
    if (v is List<String>) return v;
    if (v is List) return v.whereType<String>().toList();
    return fallback;
  }

  List<String> get hiddenKeywords => stringListOf('block_keywords');

  // -- Theme flags & resolution ---------------------------------------------

  bool get accentColorFollowTheme => flag('accent_color_theme');
  bool get toolBarColorTheme => flag('tool_bar_color_theme');
  bool get developerUnlocked => flag('is_developer_unlocked');
  bool get transparentWhiteFont =>
      prefs['theme_transparent_font_color'] as bool? ?? customTheme.lightFont;

  /// User toggle for native iOS 26 / iOS 27 Liquid Glass UI (defaults ON).
  bool get iosLiquidGlassEnabled => prefs['ios_liquid_glass'] as bool? ?? true;

  /// Effective runtime flag: `true` ONLY on iOS 26+ (iOS 26 / 27) when enabled.
  /// Strictly `false` on iOS < 26, Android, and desktop platforms.
  bool get useLiquidGlass =>
      LiquidGlassCapability.instance.isSupported && iosLiquidGlassEnabled;

  bool get autoNight => flag('auto_night_mode');
  bool get nightFollowSystem => flag('auto_night_mode_follow_system');
  String get autoNightDuration =>
      (prefs['auto_night_mode_duration'] as String?) ?? '22:00-07:00';

  String get nightThemeKey => switch (choiceOf('night_theme')) {
        1 => 'night',
        2 => 'amoled',
        4 => 'night_green_black',
        _ => 'night_blue',
      };

  static String? activeNightTriggerKey(
    AppSettings settings,
    Brightness platformBrightness, [
    DateTime? now,
  ]) {
    final parts = <String>[];
    if ((settings.followSystemDark || settings.nightFollowSystem) &&
        platformBrightness == Brightness.dark) {
      parts.add('sys_dark');
    }
    if (settings.autoNight) {
      final winId = _activeNightWindowId(
        settings.autoNightDuration,
        now ?? DateTime.now(),
      );
      if (winId != null) {
        parts.add(winId);
      }
    }
    return parts.isEmpty ? null : parts.join('|');
  }

  ShareThemePreset effectivePreset(
    Brightness platformBrightness, [
    DateTime? now,
  ]) {
    final base = ShareThemePreset.byKey(themeKey);
    if (base.dark) return base;
    final trigger = activeNightTriggerKey(this, platformBrightness, now);
    if (trigger == null) return base;
    final manualOverride = prefs['night_manual_light_trigger'] as String?;
    if (manualOverride != null && manualOverride == trigger) {
      return base;
    }
    return ShareThemePreset.byKey(nightThemeKey);
  }

  // -- Reading / Typography (`xml/q.xml` & `xml/o.xml`) ----------------------

  double get fontSize => choiceOf('font_size').clamp(12, 26).toDouble();
  double get lineSpacing =>
      (1.22 + choiceOf('font_spacing_value') / 220).clamp(1.22, 1.72);
  int get fontWeightChoice => choiceOf('font_weight');
  FontWeight get bodyFontWeight => switch (fontWeightChoice) {
        1 => FontWeight.w300,
        2 => FontWeight.w400,
        3 => FontWeight.w500,
        4 => FontWeight.w600,
        _ => FontWeight.w400,
      };
  FontWeight get nameFontWeight {
    final body = bodyFontWeight;
    if (!nameBold) return body;
    final isApple = defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform == TargetPlatform.macOS;
    if (body == FontWeight.w600) return FontWeight.w700;
    if (isApple || body == FontWeight.w500) return FontWeight.w600;
    return FontWeight.w500;
  }

  int get avatarStyle => choiceOf('avatar_style');
  double get avatarRadius => switch (avatarStyle) {
        1 => 0,
        2 => 6,
        _ => 100,
      };

  bool get cardStyle => flag('show_status_card');
  bool get cardBackground => flag('show_status_card_background');
  bool get cardDivider => flag('show_status_card_divider');
  bool get leftIndent => flag('show_status_space');
  bool get nameIcon => flag('status_icon_show');
  bool get nameBold => flag('status_name_bold');
  bool get nameAccent => flag('status_name_theme');
  bool get nameWithRemark => flag('status_origin_name_show');
  bool get showOptions => flag('show_status_options');
  bool get showCollect => flag('show_status_collect_btn');

  // -- Images / Traffic (`xml/j.xml`) ---------------------------------------

  int get imageQuality => choiceOf('download_image_quality');
  bool shouldLoadImages({bool? isWifi}) {
    final q = imageQuality;
    if (q == 1) return false;
    if (q == 6) return isWifi ?? NetworkStatus.instance.isWifi;
    return true;
  }

  bool get loadImageOnMobile => shouldLoadImages();
  bool get saveImageOriginal => flag('save_image_original');

  /// 自动播放视频和动图: 1 仅Wi-Fi, 2 总是, 3 从不
  int get autoPlayOption => choiceOf('auto_play_options');
  bool shouldAutoPlayMedia({bool? isWifi}) => switch (autoPlayOption) {
        2 => true,
        1 => isWifi ?? NetworkStatus.instance.isWifi,
        _ => false,
      };

  /// 显示评论图片: 1 跟随微博图片, 2 仅Wi-Fi下加载, 3 从不
  int get commentPhotoOption => choiceOf('show_comment_photo_options');
  bool shouldShowCommentPhotos({bool? isWifi}) => switch (commentPhotoOption) {
        3 => false,
        2 => isWifi ?? NetworkStatus.instance.isWifi,
        _ => shouldLoadImages(isWifi: isWifi),
      };

  int? effectiveUploadCompression({bool? isWifi}) =>
      switch (choiceOf('photo_upload_quality')) {
        1 => 85,
        2 => null,
        _ => (isWifi ?? NetworkStatus.instance.isWifi) ? null : 85,
      };

  int? get uploadCompression => effectiveUploadCompression();

  bool get nightShade => flag('night_shade_mode');

  // -- Feed & Layout (`xml/k.xml`, `xml/n.xml`, `xml/i.xml`) -----------------

  int get feedPageSize => switch (choiceOf('load_status_count')) {
        2 => 30,
        3 => 50,
        4 => 88,
        5 => 100,
        _ => 20,
      };

  bool get preread => flag('preread');
  bool get reselectRefresh => flag('reselect_tab_refresh');
  bool get hotCommentPreview => flag('hot_status_comment_preview');
  bool get commentFloor => flag('comment_floor');
  bool get commentByTime => flag('comment_sort_by_time');
  bool get likeLongPress => flag('like_status_long_click');
  bool get fastScroll => flag('fast_scroll_indicator');
  bool get navHideOnScroll => flag('navigation_hide_on_scroll');
  bool get toolbarFixOnScroll => flag('toolbar_fix_on_scroll');
  bool get navigationThemeColor => flag('navigation_theme_color');
  int get navigationPosition => choiceOf('navigation_position') == 3 ? 3 : 2;
  bool get showDrawerFromLeft => flag('show_drawer_from_left');
  bool get showFabFromLeft => flag('show_fab_from_left');
  int get drawerCoverType => choiceOf('drawer_cover_type');
  int get swipeBackMode => choiceOf('swipe_back');
  int get launcherIconIndex => choiceOf('ic_launcher');

  bool get hideHotTab => flag('hide_hot_tab');
  bool get hideHotSearch => flag('hide_hot_search');
  bool get hideOftenVisit => flag('hide_often_visit');
  bool get samePhotoName => flag('same_photo_name');
  bool get hotSearchTag => flag('hot_search_tag');
  bool get statusTranslation => flag('status_translation');
  String get translationLocale => switch (choiceOf('status_translation_default')) {
        1 => 'zh',
        3 => 'ja',
        4 => 'ko',
        _ => 'en',
      };
  bool shouldHideStatusAvatar({bool? isWifi}) {
    final opts = multiOf('show_avatar');
    if (opts.contains(3) && (isWifi ?? NetworkStatus.instance.isWifi)) {
      return false;
    }
    return opts.contains(1);
  }

  bool shouldHideCommentAvatar({bool? isWifi}) {
    final opts = multiOf('show_avatar');
    if (opts.contains(3) && (isWifi ?? NetworkStatus.instance.isWifi)) {
      return false;
    }
    return opts.contains(2);
  }

  bool get hideStatusAvatar => shouldHideStatusAvatar();
  bool get hideCommentAvatar => shouldHideCommentAvatar();

  int get fabOption => choiceOf('fab_options');
  bool get statusDetailTabScroll => flag('status_detail_tab_scroll');

  static const defaultDrawerOrder = <String>[
    'home',
    'message',
    'hot',
    'friends',
    'topic',
    'search',
    'liked',
    'favorites',
    'drafts',
    'dm',
    'groups',
    'new_followers',
    'edit_profile',
    'blacklist',
    'history',
    'theme',
    'accounts',
    'settings',
    'about',
  ];

  List<String> get drawerMenuOrder =>
      stringListOf('drawer_menu_order', defaultDrawerOrder);

  Set<String> get drawerHiddenKeys =>
      stringListOf('drawer_menu_hidden').toSet();

  // -- Messaging / Lab / Privacy / Sound / Basic ----------------------------

  bool get dmEnterToSend => flag('direct_message_enter');
  bool get newDm2Mode => flag('new_dm_2_mode');
  List<int> get redDotTypes => multiOf('remind_unread_type');
  bool get webviewNight => flag('webview_night');
  bool get browserHttps => flag('browser_https');
  bool get textBoom => flag('text_boom');
  bool get soundOff => flag('sound_off');
  List<int> get ringtoneTypes => multiOf('ringtone_type');
  bool get vibrationOn => flag('vibration_on');
  bool get vibrationFeedback => flag('vibration_feedback');
  bool get directRepost => flag('direct_repost') && flag('repost_direct');

  bool get homeBack => flag('home_back');
  int get languageChoice => choiceOf('language');
  Locale? get appLocale => switch (languageChoice) {
        2 => const Locale('zh', 'CN'),
        3 => const Locale('zh', 'TW'),
        4 => const Locale('en', 'US'),
        _ => null,
      };
  int get orientationMode => choiceOf('orientation_new');
  List<DeviceOrientation> get preferredOrientations => switch (orientationMode) {
        2 => const [
            DeviceOrientation.landscapeLeft,
            DeviceOrientation.landscapeRight,
          ],
        3 => const [
            DeviceOrientation.portraitUp,
            DeviceOrientation.portraitDown,
            DeviceOrientation.landscapeLeft,
            DeviceOrientation.landscapeRight,
          ],
        _ => const [
            DeviceOrientation.portraitUp,
            DeviceOrientation.portraitDown,
          ],
      };

  Future<void> applyPreferredOrientation() =>
      SystemChrome.setPreferredOrientations(preferredOrientations);

  bool get internalAppBrowser => flag('internal_app_browser');
  bool get customTabsUi => flag('custom_tabs_ui');

  bool get notifyOpen => flag('notify_open');
  bool get remindDmSubscribeIgnore => flag('remind_dm_subscribe_ignore');
  bool get specialFollowRemind => flag('special_follow_remind');
  List<int> get remindNotifyTypes => multiOf('remind_notify_type');
  bool get remindByVibration => flag('remind_by_vibration');

  bool get readVerseOrder => flag('read_verse_order');
  bool get showRecommendStatus => flag('show_recommend_status');
  bool get videoPlayList => flag('video_play_list');
  bool get autoFullscreenVideo => flag('auto_fullscreen_video');
  bool get floatingVideo => flag('floating_video');
  bool get floatingVideoMove => flag('floating_video_move');
  bool get scrollIdleLoadPhoto => flag('scroll_idle_load_photo');

  bool get flatStatusBar => flag('flat_status_bar');
  bool get showVideoCloseFromLeft => flag('show_video_close_from_left');
  bool get hideShareFriendList => flag('hide_share_friend_list');
  bool get navigationAnim => flag('navigation_anim');
  bool get httpDns => flag('http_dns');
  bool get videoDns => flag('video_dns');
  bool get bigImageImprove => flag('big_image_improve');

  /// Computes filtered unread notice count respecting `notify_open`,
  /// `remind_notify_type` (`1`评论 `2`@我 `3`私信 `5`点赞), and `remind_unread_type`.
  int filteredUnreadCount(UnreadHint hint, {bool applyRedDotFilter = true}) {
    if (!notifyOpen) return 0;
    final allowNotify = remindNotifyTypes;
    bool notifyAllowed(int code) => allowNotify.isEmpty || allowNotify.contains(code);

    var sum = 0;
    final commentAllowed = notifyAllowed(1) &&
        (!applyRedDotFilter || redDotTypes.contains(1));
    final atAllowed = notifyAllowed(2) &&
        (!applyRedDotFilter || redDotTypes.contains(2));
    final likeAllowed = notifyAllowed(5) &&
        (!applyRedDotFilter || redDotTypes.contains(3));

    if (commentAllowed) sum += hint.countFor(NoticeKind.comment);
    if (atAllowed) {
      sum += hint.countFor(NoticeKind.atWeibo) + hint.countFor(NoticeKind.atComment);
    }
    if (likeAllowed) sum += hint.countFor(NoticeKind.like);
    if (notifyAllowed(3)) sum += hint.dm;
    return sum;
  }

  String get publishTail => (prefs['publish_source'] as String?) ?? '';

  static String formatPublishTailLabel(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '默认 (Share)';
    if (trimmed == 'intl' || trimmed == '4215535043') return '微博国际版 (Weibo.intl)';
    if (trimmed == 'weico' || trimmed == '211160679') return 'Weico客户端';
    if (trimmed == 'none' || trimmed == '-1') return '不显示';
    return trimmed;
  }

  AppSettings copyWith({
    String? themeKey,
    bool? followSystemDark,
    bool? showSource,
    bool? showVerified,
    bool? confirmBeforeExit,
    bool? vibrateOnLike,
    CustomThemeConfig? customTheme,
    Map<String, Object?>? prefs,
  }) {
    return AppSettings(
      themeKey: themeKey ?? this.themeKey,
      followSystemDark: followSystemDark ?? this.followSystemDark,
      showSource: showSource ?? this.showSource,
      showVerified: showVerified ?? this.showVerified,
      confirmBeforeExit: confirmBeforeExit ?? this.confirmBeforeExit,
      vibrateOnLike: vibrateOnLike ?? this.vibrateOnLike,
      customTheme: customTheme ?? this.customTheme,
      prefs: prefs ?? this.prefs,
    );
  }

  static String? _activeNightWindowId(String range, DateTime now) {
    final parts = range.split('-');
    if (parts.length != 2) return null;
    final startMin = _parseMinutes(parts[0]);
    final endMin = _parseMinutes(parts[1]);
    if (startMin == null || endMin == null) return null;
    final cur = now.hour * 60 + now.minute;
    final DateTime cycleDate;
    if (startMin <= endMin) {
      if (cur < startMin || cur >= endMin) return null;
      cycleDate = DateTime(now.year, now.month, now.day);
    } else {
      if (cur >= startMin) {
        cycleDate = DateTime(now.year, now.month, now.day);
      } else if (cur < endMin) {
        cycleDate = DateTime(now.year, now.month, now.day)
            .subtract(const Duration(days: 1));
      } else {
        return null;
      }
    }
    final m = cycleDate.month.toString().padLeft(2, '0');
    final d = cycleDate.day.toString().padLeft(2, '0');
    return 'win:${range.trim()}:${cycleDate.year}-$m-$d';
  }

  static int? _parseMinutes(String hhmm) {
    final p = hhmm.trim().split(':');
    if (p.length != 2) return null;
    final h = int.tryParse(p[0]);
    final m = int.tryParse(p[1]);
    if (h == null || m == null) return null;
    return h * 60 + m;
  }
}

class SettingsNotifier extends StateNotifier<AppSettings> {
  SettingsNotifier(super.initial);

  static const _nightTriggerPrefKeys = {
    'auto_night_mode',
    'auto_night_mode_follow_system',
    'auto_night_mode_duration',
    'follow_system_dark',
  };

  void setTheme(
    String key, {
    Brightness? platformBrightness,
    DateTime? now,
  }) {
    final preset = ShareThemePreset.byKey(key);
    final next = Map<String, Object?>.from(state.prefs);
    if (preset.dark) {
      next.remove('night_manual_light_trigger');
      _removePref('night_manual_light_trigger');
    } else {
      next['last_light_theme'] = key;
      _persist('last_light_theme', key);
      final trigger = AppSettings.activeNightTriggerKey(
        state,
        platformBrightness ?? Brightness.light,
        now,
      );
      if (trigger != null) {
        next['night_manual_light_trigger'] = trigger;
        _persist('night_manual_light_trigger', trigger);
      } else {
        next.remove('night_manual_light_trigger');
        _removePref('night_manual_light_trigger');
      }
    }
    state = state.copyWith(themeKey: key, prefs: next);
    _persist('theme', key);
  }

  void setCustomTheme(CustomThemeConfig config) {
    final jsonStr = jsonEncode(config.toJson());
    final next = Map<String, Object?>.from(state.prefs);
    next['theme_custom_value'] = jsonStr;
    next['theme_transparent_font_color'] = config.lightFont;
    state = state.copyWith(customTheme: config, prefs: next);
    _persist('theme_custom_value', jsonStr);
    _persist('theme_transparent_font_color', config.lightFont);
  }

  void setFollowSystemDark(bool value) {
    final next = Map<String, Object?>.from(state.prefs);
    next.remove('night_manual_light_trigger');
    _removePref('night_manual_light_trigger');
    state = state.copyWith(followSystemDark: value, prefs: next);
    _persist('follow_system_dark', value);
    setPref('auto_night_mode_follow_system', value);
  }

  void setFontSize(double value) => setPref('font_size', value.round());

  void setShowSource(bool value) {
    state = state.copyWith(showSource: value);
    _persist('show_source', value);
  }

  void setShowVerified(bool value) {
    state = state.copyWith(showVerified: value);
    _persist('show_verified', value);
  }

  void setConfirmBeforeExit(bool value) {
    state = state.copyWith(confirmBeforeExit: value);
    _persist('confirm_exit', value);
  }

  void setVibrateOnLike(bool value) {
    state = state.copyWith(vibrateOnLike: value);
    _persist('vibrate_like', value);
  }

  void setIosLiquidGlass(bool value) => setPref('ios_liquid_glass', value);

  void setPref(String key, Object value) {
    final next = Map<String, Object?>.from(state.prefs);
    next[key] = value;
    if (_nightTriggerPrefKeys.contains(key)) {
      next.remove('night_manual_light_trigger');
      _removePref('night_manual_light_trigger');
    }
    state = state.copyWith(prefs: next);
    _persist(key, value);

    if (key == 'vibration_feedback' && value is bool) {
      state = state.copyWith(vibrateOnLike: value);
      _persist('vibrate_like', value);
    }
    if (key == 'direct_repost' && value is bool && next['repost_direct'] != value) {
      next['repost_direct'] = value;
      state = state.copyWith(prefs: Map<String, Object?>.from(next));
      _persist('repost_direct', value);
    } else if (key == 'repost_direct' && value is bool && next['direct_repost'] != value) {
      next['direct_repost'] = value;
      state = state.copyWith(prefs: Map<String, Object?>.from(next));
      _persist('direct_repost', value);
    }
    if (key == 'orientation_new') {
      state.applyPreferredOrientation();
    }
    if (key == 'night_theme' && value is int) {
      if (ShareThemePreset.byKey(state.themeKey).dark) {
        setTheme(state.nightThemeKey);
      }
    }
  }

  /// Serializes the full user configuration (theme, custom theme, top-level
  /// toggles, and all `prefs` keys) to a portable Share JSON string.
  String exportConfigJson({bool pretty = true}) {
    final mergedPrefs = <String, Object?>{};
    for (final entry in prefIndex.entries) {
      mergedPrefs[entry.key] = state.pref(entry.key);
    }
    for (final entry in state.prefs.entries) {
      if (entry.value != null) {
        mergedPrefs[entry.key] = entry.value;
      }
    }
    final payload = <String, Object?>{
      'format': 'share_config_v1',
      'app_version': '4.0',
      'exported_at': DateTime.now().toIso8601String(),
      'settings': {
        'theme': state.themeKey,
        'follow_system_dark': state.followSystemDark,
        'show_source': state.showSource,
        'show_verified': state.showVerified,
        'confirm_exit': state.confirmBeforeExit,
        'vibrate_like': state.vibrateOnLike,
        'custom_theme': state.customTheme.toJson(),
        'prefs': mergedPrefs,
      },
    };
    return pretty
        ? const JsonEncoder.withIndent('  ').convert(payload)
        : jsonEncode(payload);
  }

  /// Validates and imports a Share configuration JSON string, persisting all
  /// entries into [SharedPreferences] and applying them live. Returns the count
  /// of imported preference entries.
  Future<int> importConfigJson(String raw) async {
    final decoded = jsonDecode(raw.trim());
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('配置格式无效：根节点必须是 JSON 对象');
    }
    final format = '${decoded['format'] ?? ''}'.trim();
    if (format.isNotEmpty && format != 'share_config_v1') {
      throw FormatException('不支持的配置版本：$format');
    }
    final body = decoded['settings'] is Map<String, dynamic>
        ? decoded['settings'] as Map<String, dynamic>
        : decoded;

    final nextPrefs = Map<String, Object?>.from(state.prefs);
    var importedCount = 0;

    Future<void> saveRaw(String key, Object value) async {
      await _persist(key, value);
    }

    final rawTheme = body['theme'];
    var nextThemeKey = state.themeKey;
    if (rawTheme is String && rawTheme.isNotEmpty) {
      nextThemeKey = ShareThemePreset.byKey(rawTheme).key;
      await saveRaw('theme', nextThemeKey);
      importedCount++;
    }

    var nextFollowSys = state.followSystemDark;
    if (body['follow_system_dark'] is bool) {
      nextFollowSys = body['follow_system_dark'] as bool;
      await saveRaw('follow_system_dark', nextFollowSys);
      importedCount++;
    }

    var nextShowSource = state.showSource;
    if (body['show_source'] is bool) {
      nextShowSource = body['show_source'] as bool;
      await saveRaw('show_source', nextShowSource);
      importedCount++;
    }

    var nextShowVerified = state.showVerified;
    if (body['show_verified'] is bool) {
      nextShowVerified = body['show_verified'] as bool;
      await saveRaw('show_verified', nextShowVerified);
      importedCount++;
    }

    var nextConfirmExit = state.confirmBeforeExit;
    if (body['confirm_exit'] is bool) {
      nextConfirmExit = body['confirm_exit'] as bool;
      await saveRaw('confirm_exit', nextConfirmExit);
      importedCount++;
    }

    var nextVibrateLike = state.vibrateOnLike;
    if (body['vibrate_like'] is bool) {
      nextVibrateLike = body['vibrate_like'] as bool;
      await saveRaw('vibrate_like', nextVibrateLike);
      importedCount++;
    }

    var nextCustom = state.customTheme;
    if (body['custom_theme'] is Map) {
      final rawCustom = jsonEncode(body['custom_theme']);
      nextCustom = CustomThemeConfig.fromJsonString(rawCustom);
      nextPrefs['theme_custom_value'] = rawCustom;
      nextPrefs['theme_transparent_font_color'] = nextCustom.lightFont;
      await saveRaw('theme_custom_value', rawCustom);
      await saveRaw('theme_transparent_font_color', nextCustom.lightFont);
      importedCount++;
    }

    final rawPrefs = body['prefs'];
    if (rawPrefs is Map) {
      for (final entry in rawPrefs.entries) {
        final key = '${entry.key}';
        final val = entry.value;
        if (val == null) continue;
        final spec = prefIndex[key];
        if (spec != null) {
          switch (spec.kind) {
            case PrefKind.toggle:
              if (val is bool) {
                nextPrefs[key] = val;
                await saveRaw(key, val);
                importedCount++;
              }
            case PrefKind.choice:
            case PrefKind.slider:
              if (val is num) {
                final intVal = val.round();
                nextPrefs[key] = intVal;
                await saveRaw(key, intVal);
                importedCount++;
              }
            case PrefKind.multi:
              if (val is List) {
                final ints = val.whereType<num>().map((e) => e.round()).toList();
                nextPrefs[key] = ints;
                await saveRaw(key, ints);
                importedCount++;
              }
            case PrefKind.nav:
              break;
          }
        } else if (val is bool || val is int || val is double || val is String) {
          nextPrefs[key] = val;
          await saveRaw(key, val);
          importedCount++;
        } else if (val is List) {
          final strs = val.map((e) => '$e').toList();
          nextPrefs[key] = strs;
          await saveRaw(key, strs);
          importedCount++;
        }
      }
    }

    if (importedCount == 0) {
      throw const FormatException('配置中没有可导入的有效字段');
    }

    nextPrefs.remove('night_manual_light_trigger');
    await _removePref('night_manual_light_trigger');

    state = AppSettings(
      themeKey: nextThemeKey,
      followSystemDark: nextFollowSys,
      showSource: nextShowSource,
      showVerified: nextShowVerified,
      confirmBeforeExit: nextConfirmExit,
      vibrateOnLike: nextVibrateLike,
      customTheme: nextCustom,
      prefs: nextPrefs,
    );
    await state.applyPreferredOrientation();
    return importedCount;
  }

  void toggleThemeDark(
    bool dark, {
    Brightness? platformBrightness,
    DateTime? now,
  }) {
    if (dark) {
      if (!ShareThemePreset.byKey(state.themeKey).dark) {
        final next = Map<String, Object?>.from(state.prefs);
        next['last_light_theme'] = state.themeKey;
        _persist('last_light_theme', state.themeKey);
        state = state.copyWith(prefs: next);
      }
      setTheme(
        state.nightThemeKey,
        platformBrightness: platformBrightness,
        now: now,
      );
    } else {
      final currentIsLight = !ShareThemePreset.byKey(state.themeKey).dark;
      final savedLight = state.prefs['last_light_theme'] as String?;
      final target = currentIsLight
          ? state.themeKey
          : (savedLight != null && !ShareThemePreset.byKey(savedLight).dark
              ? savedLight
              : 'elegant_purple');
      setTheme(
        target,
        platformBrightness: platformBrightness,
        now: now,
      );
    }
  }

  Future<void> _removePref(String key) async {
    final p = await SharedPreferences.getInstance();
    await p.remove('${AppSettings._prefix}$key');
  }

  Future<void> _persist(String key, Object value) async {
    final p = await SharedPreferences.getInstance();
    final k = '${AppSettings._prefix}$key';
    if (value is bool) {
      await p.setBool(k, value);
    } else if (value is int) {
      await p.setInt(k, value);
    } else if (value is double) {
      await p.setDouble(k, value);
    } else if (value is String) {
      await p.setString(k, value);
    } else if (value is List<int>) {
      await p.setStringList(k, value.map((e) => '$e').toList());
    } else if (value is List<String>) {
      await p.setStringList(k, value);
    }
  }
}

late AppSettings initialSettings;

final settingsProvider =
    StateNotifierProvider<SettingsNotifier, AppSettings>(
        (ref) => SettingsNotifier(initialSettings));
