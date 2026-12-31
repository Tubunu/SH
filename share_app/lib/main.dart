import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import 'core/api.dart';
import 'core/feed_cache.dart';
import 'core/image_disk_cache.dart';
import 'core/liquid_glass.dart';
import 'core/network_status.dart';
import 'core/session.dart';
import 'core/settings.dart';
import 'core/share_core.dart';
import 'src/rust/frb_generated.dart';
import 'ui/app_theme.dart';
import 'ui/bootstrap_gate.dart';
import 'ui/deep_link_listener.dart';
import 'ui/widgets/liquid_glass.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  PaintingBinding.instance.imageCache.maximumSize = 2000;
  PaintingBinding.instance.imageCache.maximumSizeBytes = 256 << 20;

  final boot = await Future.wait<Object>([
    RustLib.init().then((_) => true),
    getApplicationSupportDirectory(),
    AppSettings.load(),
    LiquidGlassCapability.instance.init(),
    ShareGlassProgressiveTopEdge.precache().then((_) => true),
  ]);
  final supportDir = boot[1] as Directory;
  initialSettings = boot[2] as AppSettings;

  await Future.wait<void>([
    WeiboApi.instance.init(supportDir.path),
    FeedCacheStore.instance.init(supportDir.path),
  ]);
  try {
    initialSessionAccount = await WeiboApi.instance.currentAccount();
  } catch (_) {}
  initialSessionAccount ??= await SessionNotifier.loadLastActiveAccountHint();
  if (initialSessionAccount != null) {
    await FeedCacheStore.instance.preloadForColdStart(
      initialSessionAccount!.uid,
      startRefresh: initialSettings.flag('start_refresh_status'),
    );
  }

  // Defer ShareCore DB + disk image cache indexing to background so first frame renders immediately.
  unawaited(
    ShareDiskImageCache.instance.init(
      customDir: Directory('${supportDir.path}${Platform.pathSeparator}img_cache'),
    ),
  );
  unawaited(
    ShareCore.instance.init(customDataDir: supportDir.path).then<void>((_) {}, onError: (_) {}),
  );
  unawaited(initialSettings.applyPreferredOrientation());
  unawaited(NetworkStatus.instance.init());

  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  SystemChrome.setSystemUIOverlayStyle(
    SystemUiOverlayStyle(
      statusBarColor: initialSettings.flatStatusBar
          ? Colors.transparent
          : const Color(0x33000000),
      statusBarIconBrightness: Brightness.dark,
      statusBarBrightness: Brightness.light,
      systemNavigationBarColor: Colors.transparent,
      systemNavigationBarIconBrightness: Brightness.dark,
    ),
  );

  runApp(const ProviderScope(child: ShareApp()));
}

class ShareApp extends ConsumerWidget {
  const ShareApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final brightness = MediaQuery.platformBrightnessOf(context);
    final themeSlice = ref.watch(
      settingsProvider.select(
        (s) => (
          themeKey: s.themeKey,
          followSystemDark: s.followSystemDark,
          flatStatusBar: s.flatStatusBar,
          swipeBackMode: s.swipeBackMode,
          nightShade: s.nightShade,
          accentColorFollowTheme: s.accentColorFollowTheme,
          toolBarColorTheme: s.toolBarColorTheme,
          transparentWhiteFont: s.transparentWhiteFont,
          fontWeightChoice: s.fontWeightChoice,
          nameBold: s.nameBold,
          appLocale: s.appLocale,
          customTheme: s.customTheme,
          effectivePreset: s.effectivePreset(brightness),
        ),
      ),
    );
    final settings = ref.read(settingsProvider);
    final preset = themeSlice.effectivePreset;
    final theme = ShareTheme.build(preset, settings: settings);

    return MaterialApp(
      title: 'Share',
      debugShowCheckedModeBanner: false,
      locale: themeSlice.appLocale,
      supportedLocales: const [
        Locale('zh', 'CN'),
        Locale('zh', 'TW'),
        Locale('en', 'US'),
      ],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      theme: theme,
      darkTheme: theme,
      themeMode: preset.dark ? ThemeMode.dark : ThemeMode.light,
      builder: (context, child) {
        if (!preset.isTransparent || child == null) {
          return child ?? const SizedBox.shrink();
        }
        return _TransparentThemeBackdrop(
          custom: themeSlice.customTheme,
          child: child,
        );
      },
      home: const DeepLinkListener(
        child: BootstrapGate(),
      ),
    );
  }
}

class _TransparentThemeBackdrop extends StatefulWidget {
  const _TransparentThemeBackdrop({
    required this.custom,
    required this.child,
  });

  final CustomThemeConfig custom;
  final Widget child;

  @override
  State<_TransparentThemeBackdrop> createState() =>
      _TransparentThemeBackdropState();
}

class _TransparentThemeBackdropState extends State<_TransparentThemeBackdrop> {
  String? _checkedPath;
  bool _fileExists = false;

  @override
  void initState() {
    super.initState();
    _checkFile(widget.custom.backgroundImagePath);
  }

  @override
  void didUpdateWidget(covariant _TransparentThemeBackdrop oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.custom.backgroundImagePath !=
        widget.custom.backgroundImagePath) {
      _fileExists = false;
      _checkFile(widget.custom.backgroundImagePath);
    }
  }

  Widget _gradientBackdrop(CustomThemeConfig custom) => DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            colors: [
              custom.primaryColor,
              Color.lerp(custom.primaryColor, custom.accentColor, 0.5)!,
            ],
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
          ),
        ),
      );

  void _checkFile(String? path) {
    _checkedPath = path;
    if (path == null || path.isEmpty) {
      if (_fileExists) {
        setState(() => _fileExists = false);
      }
      return;
    }
    File(path).exists().then((exists) {
      if (!mounted || _checkedPath != path || exists == _fileExists) return;
      setState(() => _fileExists = exists);
    }).catchError((_) {});
  }

  @override
  Widget build(BuildContext context) {
    final custom = widget.custom;
    final imgPath = custom.backgroundImagePath;
    return Stack(
      fit: StackFit.expand,
      children: [
        RepaintBoundary(
          child: (_fileExists && imgPath != null && imgPath.isNotEmpty)
              ? ImageFiltered(
                  imageFilter: ImageFilter.blur(
                    sigmaX: custom.blurRadius,
                    sigmaY: custom.blurRadius,
                  ),
                  child: Image.file(
                    File(imgPath),
                    fit: BoxFit.cover,
                    cacheWidth: 720,
                    errorBuilder: (_, _, _) => _gradientBackdrop(custom),
                  ),
                )
              : _gradientBackdrop(custom),
        ),
        DecoratedBox(
          decoration: BoxDecoration(
            color: (custom.lightFont ? Colors.black : Colors.white)
                .withValues(alpha: custom.maskAlpha.clamp(0.05, 0.85)),
          ),
        ),
        widget.child,
      ],
    );
  }
}
