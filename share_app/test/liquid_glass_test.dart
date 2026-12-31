import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:share_app/core/liquid_glass.dart';
import 'package:share_app/core/session.dart';
import 'package:share_app/core/settings.dart';
import 'package:share_app/ui/settings/settings_page.dart';
import 'package:share_app/ui/shell/main_shell.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LiquidGlassCapability.instance.resetForTest();
    initialSettings = const AppSettings();
    initialSessionAccount = null;
  });

  tearDown(() {
    LiquidGlassCapability.instance.resetForTest();
  });

  test('useLiquidGlass defaults ON on iOS 26/27 and is strictly OFF on Android / older iOS',
      () {
    const settings = AppSettings();
    expect(settings.iosLiquidGlassEnabled, isTrue);

    // Unsupported platform (Android / iOS < 26 / desktop) -> strictly classic UI.
    LiquidGlassCapability.instance.debugSupportedOverride = false;
    expect(settings.useLiquidGlass, isFalse);

    // Supported platform (iOS 26 / iOS 27) -> default ON.
    LiquidGlassCapability.instance.debugSupportedOverride = true;
    expect(settings.useLiquidGlass, isTrue);

    // Turning user preference off switches back to classic UI on iOS 26/27.
    const disabled = AppSettings(prefs: {'ios_liquid_glass': false});
    expect(disabled.iosLiquidGlassEnabled, isFalse);
    expect(disabled.useLiquidGlass, isFalse);
  });

  test('ios_liquid_glass persists through AppSettings.load and JSON export/import',
      () async {
    LiquidGlassCapability.instance.debugSupportedOverride = true;
    final notifier = SettingsNotifier(const AppSettings());
    expect(notifier.state.useLiquidGlass, isTrue);

    notifier.setIosLiquidGlass(false);
    expect(notifier.state.iosLiquidGlassEnabled, isFalse);
    expect(notifier.state.useLiquidGlass, isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    final reloaded = await AppSettings.load();
    expect(reloaded.iosLiquidGlassEnabled, isFalse);
    expect(reloaded.useLiquidGlass, isFalse);

    final exported = notifier.exportConfigJson();
    final fresh = SettingsNotifier(const AppSettings());
    expect(fresh.state.iosLiquidGlassEnabled, isTrue);
    await fresh.importConfigJson(exported);
    expect(fresh.state.iosLiquidGlassEnabled, isFalse);
    expect(fresh.state.useLiquidGlass, isFalse);
  });

  testWidgets('SettingsPage hides Liquid Glass toggle on Android / iOS < 26',
      (tester) async {
    LiquidGlassCapability.instance.debugSupportedOverride = false;
    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(home: SettingsPage()),
      ),
    );
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(find.text('主题外观'), 200);
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('settings_ios_liquid_glass_switch')), findsNothing);
    expect(find.text('液态玻璃 UI'), findsNothing);
  });

  testWidgets('SettingsPage shows Liquid Glass toggle on iOS 26/27 and toggles live',
      (tester) async {
    LiquidGlassCapability.instance.debugSupportedOverride = true;
    final container = ProviderContainer();
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: SettingsPage()),
      ),
    );
    await tester.pumpAndSettle();

    final toggleFinder = find.byKey(const ValueKey('settings_ios_liquid_glass_switch'));
    await tester.scrollUntilVisible(toggleFinder, 200);
    await tester.pumpAndSettle();
    expect(toggleFinder, findsOneWidget);
    expect(container.read(settingsProvider).useLiquidGlass, isTrue);

    await tester.tap(toggleFinder);
    await tester.pumpAndSettle();
    expect(container.read(settingsProvider).iosLiquidGlassEnabled, isFalse);
    expect(container.read(settingsProvider).useLiquidGlass, isFalse);

    await tester.tap(toggleFinder);
    await tester.pumpAndSettle();
    expect(container.read(settingsProvider).iosLiquidGlassEnabled, isTrue);
    expect(container.read(settingsProvider).useLiquidGlass, isTrue);
  });

  testWidgets('MainShell and FeedPage switch live between Liquid Glass UI and Classic UI',
      (tester) async {
    LiquidGlassCapability.instance.debugSupportedOverride = true;
    final container = ProviderContainer();
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: MainShell()),
      ),
    );
    await tester.pump();

    // Default ON on iOS 26/27 -> Liquid Glass bottom dock & top capsules mounted.
    expect(find.byKey(const ValueKey('liquid_glass_bottom_bar')), findsOneWidget);
    expect(find.byKey(const ValueKey('liquid_glass_fab')), findsOneWidget);
    expect(find.byKey(const ValueKey('liquid_glass_feed_toolbar')), findsOneWidget);
    expect(find.byKey(const ValueKey('main_bottom_bar')), findsOneWidget);

    // Toggle OFF -> switches live to Classic UI with zero Liquid Glass chrome.
    container.read(settingsProvider.notifier).setIosLiquidGlass(false);
    await tester.pump();

    expect(find.byKey(const ValueKey('liquid_glass_bottom_bar')), findsNothing);
    expect(find.byKey(const ValueKey('liquid_glass_fab')), findsNothing);
    expect(find.byKey(const ValueKey('liquid_glass_feed_toolbar')), findsNothing);
    expect(find.byKey(const ValueKey('main_bottom_bar')), findsOneWidget);
  });
}
