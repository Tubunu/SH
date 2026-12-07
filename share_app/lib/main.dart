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
import 'core/network_status.dart';
import 'core/session.dart';
import 'core/settings.dart';
import 'core/share_core.dart';
import 'src/rust/frb_generated.dart';
import 'ui/app_theme.dart';
import 'ui/bootstrap_gate.dart';
import 'ui/deep_link_listener.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  PaintingBinding.instance.imageCache.maximumSize = 2000;
  PaintingBinding.instance.imageCache.maximumSizeBytes = 256 << 20;

  final boot = await Future.wait<Object>([
    RustLib.init().then((_) => true),
    getApplicationSupportDirectory(),
    AppSettings.load(),
  ]);
  final supportDir = boot[1] as Directory;
  initialSettings = boot[2] as AppSettings;

  await WeiboApi.instance.init(supportDir.path);
  try {
    initialSessionAccount = await WeiboApi.instance.currentAccount();
  } catch (_) {}
  if (initialSessionAccount != null) {
    await FeedCacheStore.instance.preloadForColdStart(
      initialSessionAccount!.uid,
      startRefresh: initialSettings.flag('start_refresh_status'),
    );
  }

  // Defer ShareCore DB + mobile guest handshake to background so first frame renders immediately.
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
    final settings = ref.watch(settingsProvider);
    final preset = settings.effectivePreset(MediaQuery.platformBrightnessOf(context));
    final theme = ShareTheme.build(preset, settings: settings);

    return MaterialApp(
      title: 'Share',
      debugShowCheckedModeBanner: false,
      locale: settings.appLocale,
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
        final custom = settings.customTheme;
        final imgPath = custom.backgroundImagePath;
        final hasFile = imgPath != null && File(imgPath).existsSync();
        return Stack(
          fit: StackFit.expand,
          children: [
            if (hasFile)
              ImageFiltered(
                imageFilter: ImageFilter.blur(
                  sigmaX: custom.blurRadius,
                  sigmaY: custom.blurRadius,
                ),
                child: Image.file(File(imgPath), fit: BoxFit.cover),
              )
            else
              DecoratedBox(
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
              ),
            DecoratedBox(
              decoration: BoxDecoration(
                color: (custom.lightFont ? Colors.black : Colors.white)
                    .withValues(alpha: custom.maskAlpha.clamp(0.05, 0.85)),
              ),
            ),
            child,
          ],
        );
      },
      home: const DeepLinkListener(
        child: BootstrapGate(),
      ),
    );
  }
}
