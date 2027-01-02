import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:share_app/core/api.dart';
import 'package:share_app/core/liquid_glass.dart';
import 'package:share_app/core/models.dart';
import 'package:share_app/core/session.dart';
import 'package:share_app/core/settings.dart';
import 'package:share_app/ui/common/long_image_page.dart';
import 'package:share_app/ui/compose/compose_page.dart';
import 'package:share_app/ui/detail/status_detail_page.dart';
import 'package:share_app/ui/media/gallery_page.dart';
import 'package:share_app/ui/message/notice_page.dart';
import 'package:share_app/ui/search/search_page.dart';
import 'package:share_app/ui/settings/settings_page.dart';
import 'package:share_app/ui/shell/main_shell.dart';
import 'package:share_app/ui/widgets/liquid_glass.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LiquidGlassCapability.instance.resetForTest();
    initialSettings = const AppSettings();
    initialSessionAccount = null;
  });

  tearDown(() {
    LiquidGlassOverlaySuppression.resetForTest();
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
    expect(find.byKey(const ValueKey('liquid_glass_progressive_top_edge')), findsNothing);
    expect(find.text('液态玻璃 UI'), findsNothing);
  });

  testWidgets('SettingsPage shows Liquid Glass toggle & progressive top blur on iOS 26/27',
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

    expect(find.byKey(const ValueKey('liquid_glass_progressive_top_edge')), findsOneWidget);

    final toggleFinder = find.byKey(const ValueKey('settings_ios_liquid_glass_switch'));
    await tester.scrollUntilVisible(toggleFinder, 200);
    await tester.pumpAndSettle();
    expect(toggleFinder, findsOneWidget);
    expect(container.read(settingsProvider).useLiquidGlass, isTrue);

    await tester.tap(toggleFinder);
    await tester.pumpAndSettle();
    expect(container.read(settingsProvider).iosLiquidGlassEnabled, isFalse);
    expect(container.read(settingsProvider).useLiquidGlass, isFalse);
    expect(find.byKey(const ValueKey('liquid_glass_progressive_top_edge')), findsNothing);

    await tester.scrollUntilVisible(toggleFinder, 200);
    await tester.pumpAndSettle();
    await tester.tap(toggleFinder);
    await tester.pumpAndSettle();
    expect(container.read(settingsProvider).iosLiquidGlassEnabled, isTrue);
    expect(container.read(settingsProvider).useLiquidGlass, isTrue);
    expect(find.byKey(const ValueKey('liquid_glass_progressive_top_edge')), findsOneWidget);
  });

  testWidgets('MainShell centers compact QQ-width 60px bottom bar without FAB, wide top pill, single progressive blur edge, and Liquid Glass group dropdown',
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

    // Default ON on iOS 26/27: centered QQ-width 268x60 bottom bar, NO bottom FAB,
    // ONE seamless progressive top blur edge (never two overlapping layers),
    // and roomy WeChat-proportioned top-right action pill.
    final bottomBarFinder = find.byKey(const ValueKey('liquid_glass_bottom_bar'));
    expect(bottomBarFinder, findsOneWidget);
    final bottomBarSize = tester.getSize(bottomBarFinder);
    expect(bottomBarSize.height, 60.0);
    expect(bottomBarSize.width, lessThanOrEqualTo(272.0));
    expect(find.byKey(const ValueKey('liquid_glass_fab')), findsNothing);
    expect(find.byType(FloatingActionButton), findsNothing);
    expect(find.byKey(const ValueKey('liquid_glass_feed_toolbar')), findsOneWidget);
    expect(find.byKey(const ValueKey('liquid_glass_progressive_top_edge')), findsOneWidget);
    expect(find.byKey(const ValueKey('main_bottom_bar')), findsOneWidget);

    final actionPillFinder = find.byType(ShareGlassActionPill);
    expect(actionPillFinder, findsOneWidget);
    final pillSize = tester.getSize(actionPillFinder);
    expect(pillSize.height, 44.0);
    expect(pillSize.width, greaterThanOrEqualTo(100.0));

    // Tapping 全部关注 in Liquid Glass mode opens Liquid Glass top dropdown popover
    // (wait past kDoubleTapTimeout=300ms since _groupSelector supports double-tap refresh).
    await tester.tap(find.text('全部关注'));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('liquid_glass_group_dropdown')), findsOneWidget);
    await tester.tapAt(const Offset(10, 560));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('liquid_glass_group_dropdown')), findsNothing);

    // Toggle OFF -> switches live to Classic UI (classic bottom sheet on group tap, classic FAB restored).
    container.read(settingsProvider.notifier).setIosLiquidGlass(false);
    await tester.pump();

    expect(find.byKey(const ValueKey('liquid_glass_bottom_bar')), findsNothing);
    expect(find.byKey(const ValueKey('liquid_glass_feed_toolbar')), findsNothing);
    expect(find.byKey(const ValueKey('liquid_glass_progressive_top_edge')), findsNothing);
    expect(find.byKey(const ValueKey('main_bottom_bar')), findsOneWidget);
    expect(find.byType(FloatingActionButton), findsOneWidget);

    await tester.tap(find.text('全部关注'));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('liquid_glass_group_dropdown')), findsNothing);
    expect(find.text('切换分组'), findsOneWidget);
  });

  testWidgets('ShareLiquidGlass uses blur-matched transition surface across push/pop and hibernates offscreen tabs',
      (tester) async {
    LiquidGlassCapability.instance.debugSupportedOverride = true;
    const status = Status(
      id: '5001234567890124',
      mblogid: 'RouteTest',
      createdAt: 'Sun Nov 01 00:17:50 +0800 2026',
      textHtml: '转场无缝玻璃测试微博',
      textRaw: '转场无缝玻璃测试微博',
      source: 'iPhone 17 Pro',
    );
    final navKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          navigatorKey: navKey,
          home: const MainShell(),
        ),
      ),
    );
    await tester.pump();

    // At rest on MainShell -> native glass surfaces active.
    expect(find.byKey(const ValueKey('liquid_glass_native_surface')), findsWidgets);
    expect(find.byKey(const ValueKey('liquid_glass_transition_surface')), findsNothing);

    // Mid-push -> BOTH routes use zero-UiKitView transition glass surface (no Frame-0 freeze or overlap clip).
    navKey.currentState!.push(
      MaterialPageRoute<void>(builder: (_) => const StatusDetailPage(status: status)),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    expect(find.byKey(const ValueKey('liquid_glass_native_surface')), findsNothing);
    expect(find.byKey(const ValueKey('liquid_glass_transition_surface')), findsWidgets);

    // Settled -> promotes back to native glass.
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('liquid_glass_native_surface')), findsWidgets);

    // Mid-pop -> BOTH routes swap cleanly to blurred transition surface, then settle back on MainShell.
    navKey.currentState!.pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    expect(find.byKey(const ValueKey('liquid_glass_native_surface')), findsNothing);
    expect(find.byKey(const ValueKey('liquid_glass_transition_surface')), findsWidgets);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('liquid_glass_native_surface')), findsWidgets);
    expect(find.byKey(const ValueKey('liquid_glass_transition_surface')), findsNothing);

    // Offscreen scope still hibernates cleanly.
    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(
          home: LiquidGlassActiveScope(
            active: false,
            child: ShareLiquidGlass(child: SizedBox(width: 44, height: 44)),
          ),
        ),
      ),
    );
    expect(find.byKey(const ValueKey('liquid_glass_hibernated_surface')), findsOneWidget);
  });

  testWidgets('StatusDetailPage renders WeChat-style progressive top blur and Liquid Glass popover menu',
      (tester) async {
    LiquidGlassCapability.instance.debugSupportedOverride = true;
    const status = Status(
      id: '5001234567890123',
      mblogid: 'AbCdEfG',
      createdAt: 'Sun Nov 01 00:17:50 +0800 2026',
      textHtml: '测试液态玻璃微博正文页',
      textRaw: '测试液态玻璃微博正文页',
      source: 'iPhone 17 Pro',
    );
    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(home: StatusDetailPage(status: status)),
      ),
    );
    await tester.pump();

    expect(find.byKey(const ValueKey('liquid_glass_progressive_top_edge')), findsOneWidget);
    expect(find.byKey(const ValueKey('liquid_glass_detail_input')), findsOneWidget);
    expect(find.byType(ShareGlassPopupMenuButton<String>), findsOneWidget);

    // Tapping more button opens floating Liquid Glass popover menu (not opaque Material popup).
    await tester.tap(find.byType(ShareGlassPopupMenuButton<String>));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('liquid_glass_popover_menu')), findsOneWidget);
    expect(find.text('生成长图'), findsOneWidget);
  });

  testWidgets('LongImagePage, ComposePage, SearchPage, and showShareGlassBottomSheet adapt to Liquid Glass',
      (tester) async {
    LiquidGlassCapability.instance.debugSupportedOverride = true;
    const status = Status(
      id: '5001234567890125',
      mblogid: 'LongImg',
      createdAt: 'Sun Nov 01 00:17:50 +0800 2026',
      textHtml: '长图测试',
      textRaw: '长图测试',
      source: 'iPhone 17 Pro',
    );

    // 1. LongImagePage uses floating Liquid Glass top bar & bottom control bar.
    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(home: LongImagePage(status: status)),
      ),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('liquid_glass_progressive_top_edge')), findsOneWidget);
    expect(find.byKey(const ValueKey('liquid_glass_long_image_bar')), findsOneWidget);

    // 2. ComposePage adapts top bar and toolbar to Liquid Glass.
    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(home: ComposePage()),
      ),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('liquid_glass_progressive_top_edge')), findsOneWidget);
    expect(find.byType(ShareGlassTextPillButton), findsNWidgets(2));

    // 3. SearchPage vertically centers TextField cursor and hint inside glass capsule.
    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(home: SearchPage()),
      ),
    );
    await tester.pump();
    final tf = tester.widget<TextField>(find.byType(TextField).first);
    expect(tf.textAlignVertical, TextAlignVertical.center);

    // 4. showShareGlassBottomSheet wraps sheet in floating Liquid Glass card.
    late BuildContext captured;
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Builder(
            builder: (ctx) {
              captured = ctx;
              return const Scaffold(body: SizedBox.expand());
            },
          ),
        ),
      ),
    );
    showShareGlassBottomSheet<void>(
      context: captured,
      builder: (_) => const Padding(
        padding: EdgeInsets.all(16),
        child: Text('玻璃选项'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('liquid_glass_bottom_sheet')), findsOneWidget);
    expect(find.text('玻璃选项'), findsOneWidget);
  });

  testWidgets('NoticePage uses floating auto-hiding bottom Liquid Glass dock instead of top tab plank',
      (tester) async {
    LiquidGlassCapability.instance.debugSupportedOverride = true;
    initialSessionAccount = const SessionAccount(
      uid: '12345',
      screenName: '测试用户',
      avatar: '',
      isGuest: false,
    );
    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(home: NoticePage()),
      ),
    );
    await tester.pump();

    expect(find.byKey(const ValueKey('liquid_glass_progressive_top_edge')), findsOneWidget);
    expect(find.byKey(const ValueKey('liquid_glass_notice_bottom_dock')), findsOneWidget);
    expect(find.byKey(const ValueKey('liquid_glass_tab_bar')), findsNothing);
    expect(find.text('@微博'), findsOneWidget);
    expect(find.text('@评论'), findsOneWidget);
    expect(find.text('评论'), findsOneWidget);
    expect(find.text('赞'), findsOneWidget);
  });

  testWidgets('ShareLiquidGlass keeps fixed keyed Stack slots so native & content elements never remount',
      (tester) async {
    LiquidGlassCapability.instance.debugSupportedOverride = true;
    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: ShareLiquidGlass(
              capsule: true,
              height: 44,
              child: TextField(key: ValueKey('glass_inner_tf')),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.byKey(const ValueKey('liquid_glass_fallback_slot')), findsOneWidget);
    expect(find.byKey(const ValueKey('liquid_glass_native_slot')), findsOneWidget);
    expect(find.byKey(const ValueKey('liquid_glass_content_slot')), findsOneWidget);

    final stack = tester.widget<Stack>(
      find.ancestor(
        of: find.byKey(const ValueKey('liquid_glass_content_slot')),
        matching: find.byType(Stack),
      ).first,
    );
    expect(stack.children.length, 3);
    expect(stack.children[0].key, const ValueKey('liquid_glass_fallback_slot'));
    expect(stack.children[1].key, const ValueKey('liquid_glass_native_slot'));
    expect(stack.children[2].key, const ValueKey('liquid_glass_content_slot'));
  });

  testWidgets('GalleryPage non-opaque overlay hibernates underlying Liquid Glass throughout open, viewing, and close',
      (tester) async {
    LiquidGlassCapability.instance.debugSupportedOverride = true;
    final navKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          navigatorKey: navKey,
          home: const MainShell(),
        ),
      ),
    );
    await tester.pump();

    // Baseline: MainShell native glass surfaces are active.
    expect(find.byKey(const ValueKey('liquid_glass_native_surface')), findsWidgets);

    // Push non-opaque GalleryPage route on top of MainShell.
    navKey.currentState!.push(
      GalleryPage.route<void>(
        pics: const [
          Pic(url: 'https://wx1.sinaimg.cn/orj360/test1.jpg'),
        ],
      ),
    );
    await tester.pump();
    // Immediately on push, underlying native glass hibernates so specular rims
    // cannot bleed through the dark photo viewer.
    expect(find.byKey(const ValueKey('liquid_glass_native_surface')), findsNothing);
    expect(find.byKey(const ValueKey('liquid_glass_transition_surface')), findsWidgets);

    // Even after GalleryPage finishes its open animation (opaque == false keeps
    // MainShell onstage!), underlying native glass MUST remain hibernated.
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byKey(const ValueKey('liquid_glass_native_surface')), findsNothing);

    // Popping GalleryPage keeps underlying native glass hibernated during the
    // 210ms reverse zoom-out animation, then restores it once disposed.
    navKey.currentState!.pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byKey(const ValueKey('liquid_glass_native_surface')), findsNothing);

    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();
    expect(find.byKey(const ValueKey('liquid_glass_native_surface')), findsWidgets);
  });
}
