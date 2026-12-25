import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:share_app/core/api.dart';
import 'package:share_app/core/emotions.dart';
import 'package:share_app/core/feed_cache.dart';
import 'package:share_app/core/following_directory.dart';
import 'package:share_app/core/image_disk_cache.dart';
import 'package:share_app/core/keyword_filter.dart';
import 'package:share_app/core/models.dart';
import 'package:share_app/core/settings.dart';
import 'package:share_app/ui/app_theme.dart';
import 'package:share_app/ui/common/share_actions.dart';
import 'package:share_app/ui/common/status_action_sheet.dart';
import 'package:share_app/ui/common/swipe_back_wrapper.dart';
import 'package:share_app/ui/feed/card_shot.dart';
import 'package:share_app/ui/feed/status_card.dart';
import 'package:share_app/ui/media/floating_video_overlay.dart';
import 'package:share_app/ui/media/video_page.dart';
import 'package:share_app/ui/widgets/pic_grid.dart';
import 'package:share_app/ui/widgets/weibo_rich_text.dart';
import 'package:shared_preferences/shared_preferences.dart';

Status _status(
  String id, {
  String textHtml = 'hello',
  String textRaw = '',
  String source = '<a href="x">iPhone 16 Pro</a>',
  String createdAt = 'Sun Nov 01 00:17:50 +0800 2026',
  User? user,
  Status? retweeted,
}) {
  return Status(
    id: id,
    mblogid: 'm$id',
    createdAt: createdAt,
    textHtml: textHtml,
    textRaw: textRaw,
    source: source,
    user: user,
    retweeted: retweeted,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('FeedCacheStore persists snapshots to dedicated files without writing SharedPreferences', () async {
    SharedPreferences.setMockInitialValues({});
    final tmpDir = await Directory.systemTemp.createTemp('share_feed_cache_test_');
    addTearDown(() async {
      FeedCacheStore.instance.resetForTest();
      if (await tmpDir.exists()) {
        await tmpDir.delete(recursive: true);
      }
    });

    await FeedCacheStore.instance.init(tmpDir.path);
    final items = List<Status>.generate(
      25,
      (i) => _status('${5000000000000000 + i}', textRaw: 'item $i'),
    );
    await FeedCacheStore.instance.saveSnapshot(
      '10086',
      CachedTimelineSnapshot(
        groupKey: 'all',
        items: items,
        scrollOffset: 320,
        anchorStatusId: items[5].id,
        anchorOffset: 12,
        savedAtMs: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    await FeedCacheStore.instance.saveScrollAnchor(
      '10086',
      groupKey: 'all',
      scrollOffset: 640,
      anchorStatusId: items[10].id,
      anchorOffset: 24,
      savedAtMs: DateTime.now().millisecondsSinceEpoch + 1000,
    );

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getKeys(), isEmpty);

    final loaded = await FeedCacheStore.instance.loadSnapshot('10086', groupKey: 'all');
    expect(loaded, isNotNull);
    expect(loaded!.items.length, 25);
    expect(loaded.anchorStatusId, items[10].id);
    expect(loaded.scrollOffset, 640);
  });

  test('FollowingDirectory indexed fuzzyMatch, highlightRanges, and volatile followers check', () {
    final dir = FollowingDirectory.instance;
    dir.resetForTest();
    final u1 = User(id: '1', name: '科技美学', avatar: '', followers: 100, following: true);
    final u2 = User(id: '2', name: 'OpenAI News', avatar: '', remark: 'AI', followers: 500, following: true);
    dir.recordUsers('u1', [u1, u2]);

    final v0 = dir.version.value;
    // Volatile follower count delta must not trigger cache dirty / rewrite.
    dir.recordUsers('u1', [User(id: '1', name: '科技美学', avatar: '', followers: 999, following: true)]);
    expect(dir.version.value, v0);

    final exact = dir.searchSync('u1', 'ai');
    expect(exact.first.id, '2');

    final subseq = dir.searchSync('u1', '科美');
    expect(subseq.first.id, '1');

    final ranges = FollowingDirectory.highlightRanges('科技美学', '科美');
    expect(ranges, [(0, 1), (2, 3)]);
  });

  test('keyword_filter handles empty keywords fast path and multi-keyword regex', () {
    final items = [
      _status('1', textHtml: '<b>正常内容</b>', textRaw: '正常内容', source: 'Android'),
      _status('2', textHtml: '推广广告内容', textRaw: '推广广告内容', source: 'Web'),
      _status(
        '3',
        textHtml: '转发',
        textRaw: '转发',
        retweeted: _status('4', textHtml: 'Spam Promo', textRaw: 'Spam Promo'),
      ),
    ];

    final emptyKwSettings = const AppSettings(prefs: {'muted_sources': ['Web']});
    final bySource = applyStatusFilters(items, emptyKwSettings);
    expect(bySource.map((e) => e.id).toList(), ['1', '3']);

    final kwSettings = const AppSettings(prefs: {'block_keywords': ['广告', 'spam']});
    final byKw = applyStatusFilters(items, kwSettings);
    expect(byKw.map((e) => e.id).toList(), ['1']);
  });

  test('WeiboApi.sortStatusesChronologically orders numeric IDs without BigInt', () {
    final list = [
      _status('999'),
      _status('5123456789012345'),
      _status('1000'),
      _status('5123456789012346'),
      _status('abc'),
    ];
    WeiboApi.sortStatusesChronologically(list);
    expect(
      list.map((s) => s.id).toList(),
      ['5123456789012346', '5123456789012345', '1000', '999', 'abc'],
    );
  });

  test('ShareTheme.build returns identical ThemeData when theme inputs are unchanged', () {
    final preset = ShareThemePreset.byKey('default');
    final s1 = const AppSettings(prefs: {'vibrate_like': true});
    final s2 = const AppSettings(prefs: {'vibrate_like': false, 'block_keywords': ['x']});
    final t1 = ShareTheme.build(preset, settings: s1);
    final t2 = ShareTheme.build(preset, settings: s2);
    expect(identical(t1, t2), isTrue);
  });

  test('Status.fromJson precomputes cleanSource and createdAtMs and copyWith preserves them', () {
    final s = Status.fromJson({
      'idstr': '5001234567890123',
      'mblogid': 'AbCdEfG',
      'created_at': 'Sun Nov 01 00:17:50 +0800 2026',
      'text': 'hello',
      'source': '<a href="https://weibo.com">Share客户端</a>',
    });
    expect(s.cleanSource, 'Share客户端');
    expect(s.createdAtMs, greaterThan(0));
    final liked = s.copyWith(liked: true, attitudes: 1);
    expect(liked.cleanSource, 'Share客户端');
    expect(liked.createdAtMs, s.createdAtMs);
  });

  test('PicGrid.cachedSpecFor preserves aspect ratio for long images (no non-uniform cacheHeight)', () {
    const settings = AppSettings();
    final spec = PicGrid.cachedSpecFor(
      'https://wx1.sinaimg.cn/mw690/abc.jpg',
      settings: settings,
      isWifi: true,
      width: 690,
      isLongImage: true,
    );
    expect(spec.cacheWidth, isNotNull);
    // Record type intentionally has only `(url, cacheWidth)` so ResizeImage never squashes long images.
    expect(spec.url, contains('sinaimg.cn'));
  });

  test('FollowingDirectory.highlightRanges stays within original UTF-16 bounds for Turkish İ', () {
    const text = 'İab';
    final ranges = FollowingDirectory.highlightRanges(text, 'ab');
    expect(ranges, [(1, 3)]);
    expect(text.substring(ranges.first.$1, ranges.first.$2), 'ab');

    const text2 = 'İaX';
    final ranges2 = FollowingDirectory.highlightRanges(text2, 'a');
    expect(ranges2, [(1, 2)]);
    expect(text2.substring(ranges2.first.$1, ranges2.first.$2), 'a');
  });

  test('keyword_filter matches expanded textHtml / url_struct titles even when textRaw is non-empty', () {
    final items = [
      _status(
        '1',
        textRaw: 'truncated...',
        textHtml: 'truncated... <a href="https://weibo.com">抽奖推广链接</a>',
      ),
      _status(
        '2',
        textRaw: '普通微博',
        textHtml: '普通微博',
      ),
    ];
    final settings = const AppSettings(prefs: {'block_keywords': ['抽奖']});
    expect(applyStatusFilters(items, settings).map((s) => s.id).toList(), ['2']);
    expect(hideStatusesByKeyword(items, ['抽奖']).map((s) => s.id).toList(), ['2']);
  });

  test('Status.resolvedRetweeted merges outer video metadata even when rt.isVideo is true', () {
    final rt = const Status(
      id: '10',
      mblogid: 'rt10',
      createdAt: '',
      textHtml: '',
      textRaw: '',
      source: '',
      isVideo: true,
      videoCover: 'https://cover.example/rt.jpg',
    );
    final outer = Status(
      id: '20',
      mblogid: 'ou20',
      createdAt: '',
      textHtml: '',
      textRaw: '',
      source: '',
      isVideo: true,
      videoUrl: 'https://video.example/play.mp4',
      videoObjectId: '1034:12345',
      videoDuration: 42,
      retweeted: rt,
    );
    final resolved = outer.resolvedRetweeted!;
    expect(resolved.videoUrl, 'https://video.example/play.mp4');
    expect(resolved.videoObjectId, '1034:12345');
    expect(resolved.videoDuration, 42);
    expect(resolved.videoCover, 'https://cover.example/rt.jpg');
  });

  test('WeiboApi.sortStatusesChronologically strips leading zeros before length compare', () {
    final list = [_status('009'), _status('10'), _status('0005')];
    WeiboApi.sortStatusesChronologically(list);
    expect(list.map((s) => s.id).toList(), ['10', '009', '0005']);
  });

  test('ShareTheme.build refreshes cache when ShareColors.apply was called externally or transparentWhiteFont changes', () {
    final preset = ShareThemePreset.byKey('transparent');
    final sDark = const AppSettings(prefs: {'theme_transparent_font_color': false});
    final sLight = const AppSettings(prefs: {'theme_transparent_font_color': true});
    ShareTheme.build(preset, settings: sDark);
    expect(ShareColors.textPrimary, const Color(0xFF333333));

    ShareTheme.build(preset, settings: sLight);
    expect(ShareColors.textPrimary, const Color(0xFFFFFFFF));

    // External ShareColors.apply mutation must invalidate ShareTheme's cache hit.
    ShareColors.apply(ShareThemePreset.byKey('default'));
    ShareTheme.build(preset, settings: sLight);
    expect(ShareColors.textPrimary, const Color(0xFFFFFFFF));
  });

  test('FeedCacheStore preloadForColdStart with startRefresh=true still preloads cached snapshot and handles concurrent writes', () async {
    SharedPreferences.setMockInitialValues({});
    final tmpDir = await Directory.systemTemp.createTemp('share_feed_cache_conc_');
    addTearDown(() async {
      FeedCacheStore.instance.resetForTest();
      if (await tmpDir.exists()) {
        await tmpDir.delete(recursive: true);
      }
    });

    await FeedCacheStore.instance.init(tmpDir.path);
    final items = [_status('5000000000000001', textRaw: 'cached post')];
    await FeedCacheStore.instance.saveSnapshot(
      'u_conc',
      CachedTimelineSnapshot(
        groupKey: 'all',
        items: items,
        savedAtMs: 1000,
      ),
    );

    // Concurrent anchor writes must serialize without colliding on a shared .tmp file.
    await Future.wait(
      List.generate(
        10,
        (i) => FeedCacheStore.instance.saveScrollAnchor(
          'u_conc',
          groupKey: 'all',
          scrollOffset: i * 10.0,
          anchorStatusId: items.first.id,
          anchorOffset: i.toDouble(),
          savedAtMs: 2000 + i,
        ),
      ),
    );

    await FeedCacheStore.instance.preloadForColdStart('u_conc', startRefresh: true);
    final preloaded = FeedCacheStore.instance.takePreloaded('u_conc');
    expect(preloaded?.snapshot, isNotNull);
    expect(preloaded!.snapshot!.items.length, 1);
    expect(preloaded.snapshot!.anchorOffset, 9.0);
  });

  testWidgets('SwipeBack pill renders inside Stack without ParentDataWidget error', (tester) async {
    final navKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          navigatorKey: navKey,
          theme: ThemeData(
            pageTransitionsTheme: const PageTransitionsTheme(
              builders: {
                TargetPlatform.android: ShareSwipeBackPageTransitionsBuilder(
                  platform: TargetPlatform.android,
                  fallbackSwipeBackMode: 3,
                ),
                TargetPlatform.windows: ShareSwipeBackPageTransitionsBuilder(
                  platform: TargetPlatform.windows,
                  fallbackSwipeBackMode: 3,
                ),
              },
            ),
          ),
          home: const Scaffold(body: Center(child: Text('Home'))),
        ),
      ),
    );
    await tester.pumpAndSettle();

    navKey.currentState!.push(
      MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Center(child: Text('Detail'))),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Detail'), findsOneWidget);

    // Drag right by 48px to show the swipe-back indicator pill (previously crashed with Positioned in RepaintBoundary).
    final gesture = await tester.startGesture(const Offset(200, 300));
    await gesture.moveBy(const Offset(24, 0));
    await tester.pump();
    await gesture.moveBy(const Offset(24, 0));
    await tester.pump();
    expect(tester.takeException(), isNull);
    await gesture.up();
    await tester.pumpAndSettle();
  });

  test('ShareTheme configures PingFang SC and deepened textPrimary on iOS without affecting Android', () {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final preset = ShareThemePreset.byKey('default');

    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    const iosSettings = AppSettings(prefs: {'status_name_bold': true});
    final iosTheme = ShareTheme.build(preset, settings: iosSettings);
    expect(iosTheme.textTheme.bodyMedium?.fontFamily, 'PingFang SC');
    expect(iosTheme.appBarTheme.titleTextStyle?.fontFamily, 'PingFang SC');
    expect(iosSettings.nameFontWeight, FontWeight.w600);
    final iosTextPrimary = ShareColors.textPrimary;
    expect(iosTextPrimary, Color.lerp(preset.textPrimary, Colors.black, 0.28));

    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    const androidSettings = AppSettings(prefs: {'status_name_bold': true});
    final androidTheme = ShareTheme.build(preset, settings: androidSettings);
    expect(androidTheme.textTheme.bodyMedium?.fontFamily, 'Roboto');
    expect(androidTheme.appBarTheme.titleTextStyle?.fontFamily, isNull);
    expect(androidSettings.nameFontWeight, FontWeight.w500);
    expect(ShareColors.textPrimary, preset.textPrimary);

    // font_weight choices 0..4 and nameFontWeight scaling.
    expect(const AppSettings(prefs: {'font_weight': 0}).bodyFontWeight, FontWeight.w400);
    expect(const AppSettings(prefs: {'font_weight': 1}).bodyFontWeight, FontWeight.w300);
    expect(const AppSettings(prefs: {'font_weight': 2}).bodyFontWeight, FontWeight.w400);
    expect(const AppSettings(prefs: {'font_weight': 3}).bodyFontWeight, FontWeight.w500);
    expect(const AppSettings(prefs: {'font_weight': 4}).bodyFontWeight, FontWeight.w600);
    expect(
      const AppSettings(prefs: {'font_weight': 3, 'status_name_bold': true}).nameFontWeight,
      FontWeight.w600,
    );
    expect(
      const AppSettings(prefs: {'font_weight': 4, 'status_name_bold': true}).nameFontWeight,
      FontWeight.w700,
    );
    expect(
      const AppSettings(prefs: {'font_weight': 3, 'status_name_bold': false}).nameFontWeight,
      FontWeight.w500,
    );

    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('WeiboRichText inherits ShareTypography.bodyFontWeight and updates cached spans live', (tester) async {
    Future<void> pumpWithWeight(FontWeight weight) => tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(
              extensions: [
                ShareTypography(bodyFontWeight: weight, nameFontWeight: FontWeight.w600),
              ],
            ),
            home: const Scaffold(
              body: WeiboRichText(html: '测试正文字重'),
            ),
          ),
        );

    FontWeight? renderedWeight() {
      final text = tester.widget<Text>(find.byType(Text));
      final root = text.textSpan! as TextSpan;
      return root.children!.first.style?.fontWeight;
    }

    await pumpWithWeight(FontWeight.w400);
    expect(renderedWeight(), FontWeight.w400);

    await pumpWithWeight(FontWeight.w500);
    await tester.pumpAndSettle();
    expect(renderedWeight(), FontWeight.w500);
  });

  test('ShareActions.pickDownloadableVideoCandidates filters HLS/non-HTTP and prioritizes MP4/MOV', () {
    final res = ShareActions.pickDownloadableVideoCandidates([
      '',
      'ftp://example.com/v.mp4',
      'https://f.video.weibocdn.com/hls/playlist.m3u8?Expires=123',
      'https://f.video.weibocdn.com/stream?format=hls',
      'https://f.video.weibocdn.com/cdn_fallback_id',
      'https://f.video.weibocdn.com/main.mp4?Expires=999',
      'https://f.video.weibocdn.com/main.mp4?Expires=999',
      'https://f.video.weibocdn.com/clip.mov',
      'https://example.com/not_weibo_unknown',
    ]);
    expect(res, [
      'https://f.video.weibocdn.com/main.mp4?Expires=999',
      'https://f.video.weibocdn.com/clip.mov',
      'https://f.video.weibocdn.com/cdn_fallback_id',
    ]);
  });

  test('ShareActions.downloadToFile streams bytes with progress and rejects non-200 or HTML', () async {
    await HttpOverrides.runZoned(
      () async {
        final tmpDir = await Directory.systemTemp.createTemp('share_video_dl_test_');
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        try {
          final payload = List<int>.generate(16 * 1024, (i) => i % 256);
          server.listen((req) async {
            if (req.uri.path == '/ok.mp4') {
              req.response.statusCode = 200;
              req.response.headers.contentType = ContentType('video', 'mp4');
              req.response.contentLength = payload.length;
              req.response.add(payload);
            } else if (req.uri.path == '/forbidden') {
              req.response.statusCode = 403;
              req.response.write('denied');
            } else {
              req.response.statusCode = 200;
              req.response.headers.contentType = ContentType.html;
              req.response.write('<html>error</html>');
            }
            await req.response.close();
          });

          final okFile = File('${tmpDir.path}/ok.mp4');
          final progressCalls = <(int, int)>[];
          final ok = await ShareActions.downloadToFile(
            'http://127.0.0.1:${server.port}/ok.mp4',
            okFile,
            onProgress: (r, t) => progressCalls.add((r, t)),
          );
          expect(ok, isTrue);
          expect(await okFile.readAsBytes(), payload);
          expect(progressCalls, isNotEmpty);
          expect(progressCalls.last, (payload.length, payload.length));

          final bad403 = File('${tmpDir.path}/bad403.mp4');
          expect(
            await ShareActions.downloadToFile(
              'http://127.0.0.1:${server.port}/forbidden',
              bad403,
            ),
            isFalse,
          );
          expect(await bad403.exists(), isFalse);

          final badHtml = File('${tmpDir.path}/badHtml.mp4');
          expect(
            await ShareActions.downloadToFile(
              'http://127.0.0.1:${server.port}/html',
              badHtml,
            ),
            isFalse,
          );
          expect(await badHtml.exists(), isFalse);
        } finally {
          await server.close(force: true);
          if (await tmpDir.exists()) {
            await tmpDir.delete(recursive: true);
          }
        }
      },
      createHttpClient: (ctx) => _RealHttpOverrides().createHttpClient(ctx),
    );
  });

  testWidgets('VideoPage displays download button in top chrome', (tester) async {
    initialSettings = const AppSettings();
    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(
          home: VideoPage(
            url: '',
            title: '测试视频',
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byTooltip('保存视频到手机'), findsOneWidget);
    expect(find.byIcon(Icons.download_rounded), findsOneWidget);
  });

  testWidgets('StatusActionSheet shows video save option for direct and retweeted video statuses', (tester) async {
    initialSettings = const AppSettings();
    const textOnly = Status(
      id: '1',
      mblogid: 'm1',
      createdAt: '',
      textHtml: '纯文本',
      textRaw: '纯文本',
      source: '',
    );
    const rtVideo = Status(
      id: '2',
      mblogid: 'm2',
      createdAt: '',
      textHtml: '转发视频',
      textRaw: '转发视频',
      source: '',
      retweeted: Status(
        id: '3',
        mblogid: 'm3',
        createdAt: '',
        textHtml: '原博视频',
        textRaw: '原博视频',
        source: '',
        isVideo: true,
        videoUrl: 'https://f.video.weibocdn.com/test.mp4',
      ),
    );

    Future<void> openSheet(Status status) async {
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Consumer(
              builder: (context, ref, _) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () => showStatusActionSheet(context, ref, status),
                    child: const Text('open'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
    }

    await openSheet(textOnly);
    expect(find.text('保存视频到手机'), findsNothing);
    Navigator.of(tester.element(find.text('分享'))).pop();
    await tester.pumpAndSettle();

    await openSheet(rtVideo);
    expect(find.text('保存视频到手机'), findsOneWidget);
  });

  test('ShareDiskImageCache persists to disk, serves cache hits, and deduplicates in-flight HTTP',
      () async {
    addTearDown(() => ShareDiskImageCache.instance.resetForTest());
    await HttpOverrides.runZoned(
      () async {
        final tmpDir = await Directory.systemTemp.createTemp('share_img_disk_cache_');
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        var hitCount = 0;
        final payload = Uint8List.fromList([
          0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
          0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
          0x00, 0x00, 0x00, 0x10, 0x00, 0x00, 0x00, 0x20,
        ]);
        server.listen((req) async {
          hitCount++;
          await Future<void>.delayed(const Duration(milliseconds: 25));
          req.response.statusCode = 200;
          req.response.headers.contentType = ContentType('image', 'png');
          req.response.add(payload);
          await req.response.close();
        });
        try {
          await ShareDiskImageCache.instance.init(customDir: tmpDir);
          final url = 'http://127.0.0.1:${server.port}/avatar.png';

          // 5 concurrent fetches for the same URL must coalesce into 1 HTTP request.
          final batch = await Future.wait(
            List.generate(5, (_) => ShareDiskImageCache.instance.getOrFetchBytes(url)),
          );
          expect(hitCount, 1);
          for (final bytes in batch) {
            expect(bytes, payload);
          }

          // Allow atomic disk persistence to finish, then verify cold disk hit avoids HTTP.
          await Future<void>.delayed(const Duration(milliseconds: 60));
          expect(ShareDiskImageCache.instance.peekCachedFileSync(url), isNotNull);
          final second = await ShareDiskImageCache.instance.getOrFetchBytes(url);
          expect(second, payload);
          expect(hitCount, 1);

          // Re-initialize from disk on simulated cold start and confirm hit persists across restarts.
          ShareDiskImageCache.instance.resetForTest();
          await ShareDiskImageCache.instance.init(customDir: tmpDir);
          final afterRestart = await ShareDiskImageCache.instance.getOrFetchBytes(url);
          expect(afterRestart, payload);
          expect(hitCount, 1);
        } finally {
          await server.close(force: true);
          ShareDiskImageCache.instance.resetForTest();
          if (await tmpDir.exists()) {
            await tmpDir.delete(recursive: true);
          }
        }
      },
      createHttpClient: (ctx) => _RealHttpOverrides().createHttpClient(ctx),
    );
  });

  test('sniffImageDimensions parses PNG, GIF, JPEG SOF0, and WebP VP8X headers without full decode',
      () {
    // PNG 600 x 6000
    final png = Uint8List(24)
      ..setAll(0, [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
      ..[16] = 0x00
      ..[17] = 0x00
      ..[18] = 0x02
      ..[19] = 0x58
      ..[20] = 0x00
      ..[21] = 0x00
      ..[22] = 0x17
      ..[23] = 0x70;
    expect(sniffImageDimensions(png), (width: 600, height: 6000));

    // GIF 320 x 240 (little-endian)
    final gif = Uint8List.fromList([
      0x47, 0x49, 0x46, 0x38, 0x39, 0x61,
      0x40, 0x01, 0xF0, 0x00,
    ]);
    expect(sniffImageDimensions(gif), (width: 320, height: 240));

    // JPEG SOF0 1080 x 1920
    final jpeg = Uint8List.fromList([
      0xFF, 0xD8,
      0xFF, 0xC0, 0x00, 0x0B, 0x08,
      0x07, 0x80, // height 1920
      0x04, 0x38, // width 1080
      0x03, 0x01, 0x11, 0x00,
    ]);
    expect(sniffImageDimensions(jpeg), (width: 1080, height: 1920));

    // WebP VP8X 800 x 1200 (stored as w-1, h-1 in 24-bit LE at bytes 24..30)
    final webp = Uint8List(30)
      ..setAll(0, [0x52, 0x49, 0x46, 0x46])
      ..setAll(8, [0x57, 0x45, 0x42, 0x50])
      ..setAll(12, [0x56, 0x50, 0x38, 0x58])
      ..[24] = (799 & 0xFF)
      ..[25] = ((799 >> 8) & 0xFF)
      ..[26] = 0
      ..[27] = (1199 & 0xFF)
      ..[28] = ((1199 >> 8) & 0xFF)
      ..[29] = 0;
    expect(sniffImageDimensions(webp), (width: 800, height: 1200));
  });

  test('FollowingDirectory inverted rune index matches linear fuzzyMatch identically at 2,000+ users',
      () {
    FollowingDirectory.instance.resetForTest();
    addTearDown(() => FollowingDirectory.instance.resetForTest());

    final users = <User>[
      for (var i = 0; i < 2000; i++)
        User(
          id: 'u_$i',
          name: i == 1337
              ? '天天座萝世'
              : (i == 777 ? '王小明科技' : '博主_${i}_频道'),
          avatar: '',
          description: i == 500 ? '专注 Flutter 与 Rust 性能优化' : '日常分享 $i',
          followers: i == 1337 ? 5000 : i,
          following: true,
        ),
    ];
    FollowingDirectory.instance.recordUsers('me_perf', users);

    for (final q in ['天萝', '王小明', 'Flutter', '不存在的查询词']) {
      final indexed = FollowingDirectory.instance.searchSync('me_perf', q, limit: 6);
      final linear = FollowingDirectory.fuzzyMatch(users, q, limit: 6);
      expect(
        indexed.map((u) => u.id).toList(),
        linear.map((u) => u.id).toList(),
        reason: 'Inverted index must match linear fuzzyMatch exactly for "$q"',
      );
    }
  });

  test('RichTextParser selective eviction keeps plain entries warm while re-parsing unresolved emojis',
      () {
    const plainHtml = '纯文本微博没有任何表情括号_cache_probe';
    const bracketHtml = '带自定义表情 [测试新表情_perf_99] 文本';

    final plainBefore = RichTextParser.parse(plainHtml);
    final bracketBefore = RichTextParser.parse(bracketHtml);
    expect(
      bracketBefore.any((s) => s.kind == RichKind.emoji),
      isFalse,
    );

    EmoticonRegistry.instance.registerPairs({
      '[测试新表情_perf_99]': 'https://face.t.sinajs.cn/test_perf_99.png',
    });

    final plainAfter = RichTextParser.parse(plainHtml);
    final bracketAfter = RichTextParser.parse(bracketHtml);
    expect(identical(plainBefore, plainAfter), isTrue);
    expect(
      bracketAfter.any((s) => s.kind == RichKind.emoji && s.text == '[测试新表情_perf_99]'),
      isTrue,
    );
  });

  test('FloatingVideoOverlay.computeLongPressDragDelta computes incremental delta without cumulative runaway',
      () {
    var pos = Offset.zero;
    var last = Offset.zero;
    for (final offsetFromOrigin in const [
      Offset(10, 15),
      Offset(20, 30),
      Offset(25, 40),
    ]) {
      final delta = FloatingVideoOverlay.computeLongPressDragDelta(offsetFromOrigin, last);
      last = offsetFromOrigin;
      pos += delta;
    }
    expect(pos, const Offset(25, 40));
  });

  testWidgets('Zero-GlobalKey StatusCard registers mounted context and resolves RenderBox',
      (tester) async {
    final s = _status('card_zero_gk_1', textHtml: '无 GlobalKey 卡片定位测试');
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: StatusCard(status: s, showActions: false),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(
      mountedStatusCardEntries.any((e) => e.key == 'card_zero_gk_1'),
      isTrue,
    );
    final ro = findStatusCardRenderBox('card_zero_gk_1');
    expect(ro, isNotNull);
    expect(ro!.hasSize, isTrue);
    expect(ro.size.height, greaterThan(20));

    // Unmounting removes context cleanly.
    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    await tester.pump();
    expect(findStatusCardRenderBox('card_zero_gk_1'), isNull);
  });

  test('ShareDiskImageCache cold-start pre-scan hits disk immediately without network', () async {
    final tmpDir = await Directory.systemTemp.createTemp('share_img_cache_cold_');
    addTearDown(() async {
      ShareDiskImageCache.instance.resetForTest();
      if (await tmpDir.exists()) {
        await tmpDir.delete(recursive: true);
      }
    });

    const url = 'https://wx1.sinaimg.cn/mw690/cold_start_test.png';
    final key = ShareDiskImageCache.cacheKeyForUrl(url);
    // Minimal valid PNG header bytes.
    final payload = Uint8List.fromList(<int>[
      0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4,
    ]);
    await File('${tmpDir.path}${Platform.pathSeparator}$key.img').writeAsBytes(payload);

    final initFuture = ShareDiskImageCache.instance.init(customDir: tmpDir);
    expect(ShareDiskImageCache.instance.isInitialized, isTrue);

    final bytes = await ShareDiskImageCache.instance.getOrFetchBytes(url);
    await initFuture;
    expect(bytes, equals(payload));

    final freed = await ShareDiskImageCache.instance.clearAndCountBytes();
    expect(freed, equals(payload.length));
    expect(ShareDiskImageCache.instance.entryCount, equals(0));
    expect(ShareDiskImageCache.instance.totalBytes, equals(0));
  });

  test('ShareDiskImageCache validates image payloads and enforces host domain boundaries', () {
    final htmlBytes = Uint8List.fromList('<html><body>portal</body></html>'.codeUnits);
    final jsonBytes = Uint8List.fromList('{"error":"blocked"}'.codeUnits);
    final jpegBytes = Uint8List.fromList(<int>[0xFF, 0xD8, 0xFF, 0xE0, 0, 16]);
    final pngBytes = Uint8List.fromList(<int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
    final gifBytes = Uint8List.fromList('GIF89a\x01\x00'.codeUnits);
    final webpBytes = Uint8List.fromList('RIFF\x10\x00\x00\x00WEBP'.codeUnits);
    final svgBytes = Uint8List.fromList('<svg xmlns="http://www.w3.org/2000/svg"></svg>'.codeUnits);

    expect(ShareDiskImageCache.isPlausibleImageBytes(htmlBytes, contentType: 'text/html'), isFalse);
    expect(ShareDiskImageCache.isPlausibleImageBytes(htmlBytes), isFalse);
    expect(ShareDiskImageCache.isPlausibleImageBytes(jsonBytes, contentType: 'application/json'), isFalse);
    expect(ShareDiskImageCache.isPlausibleImageBytes(Uint8List(0)), isFalse);

    expect(ShareDiskImageCache.isPlausibleImageBytes(jpegBytes, contentType: 'image/jpeg'), isTrue);
    expect(ShareDiskImageCache.isPlausibleImageBytes(pngBytes, contentType: 'image/png'), isTrue);
    expect(ShareDiskImageCache.isPlausibleImageBytes(gifBytes, contentType: 'image/gif'), isTrue);
    expect(ShareDiskImageCache.isPlausibleImageBytes(webpBytes, contentType: 'image/webp'), isTrue);
    expect(ShareDiskImageCache.isPlausibleImageBytes(svgBytes, contentType: 'image/svg+xml'), isTrue);
    expect(ShareDiskImageCache.isPlausibleImageBytes(svgBytes, contentType: 'text/html'), isFalse);

    expect(
      ShareDiskImageCache.mergeHeaders('https://wx1.sinaimg.cn/mw690/a.jpg', null)?['Referer'],
      'https://weibo.com/',
    );
    expect(
      ShareDiskImageCache.mergeHeaders('https://sinaimg.cn/mw690/a.jpg', null)?['Referer'],
      'https://weibo.com/',
    );
    expect(
      ShareDiskImageCache.mergeHeaders('https://evilsinaimg.cn/mw690/a.jpg', null),
      isNull,
    );
  });
}

class _RealHttpOverrides extends HttpOverrides {}
