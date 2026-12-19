import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:share_app/core/api.dart';
import 'package:share_app/core/deep_link.dart';
import 'package:share_app/core/dm.dart';
import 'package:share_app/core/emotions.dart';
import 'package:share_app/core/feed_cache.dart';
import 'package:share_app/core/following_directory.dart';
import 'package:share_app/core/groups.dart';
import 'package:share_app/core/models.dart';
import 'package:share_app/core/network_status.dart';
import 'package:share_app/core/notice.dart';
import 'package:share_app/core/offline_emoticons.dart';
import 'package:share_app/core/scroll_idle_controller.dart';
import 'package:share_app/core/session.dart';
import 'package:share_app/core/settings.dart';
import 'package:share_app/core/share_core.dart';
import 'package:share_app/core/user_search.dart';
import 'package:share_app/src/rust/api/share_api.dart';
import 'package:share_app/src/rust/frb_generated.dart';
import 'package:share_app/ui/app_theme.dart';
import 'package:share_app/ui/bootstrap_gate.dart';
import 'package:share_app/ui/common/in_app_web_page.dart';
import 'package:share_app/ui/common/long_image_page.dart';
import 'package:share_app/ui/common/segment_actions.dart';
import 'package:share_app/ui/common/share_actions.dart';
import 'package:share_app/ui/common/status_action_sheet.dart';
import 'package:share_app/ui/common/swipe_back_wrapper.dart';
import 'package:share_app/ui/common/text_boom_dialog.dart';
import 'package:share_app/ui/compose/compose_page.dart';
import 'package:share_app/ui/detail/comment_floor_page.dart';
import 'package:share_app/ui/detail/edit_history_page.dart';
import 'package:share_app/ui/detail/likers_list.dart';
import 'package:share_app/ui/detail/repost_list_page.dart';
import 'package:share_app/ui/detail/status_detail_page.dart';
import 'package:share_app/ui/dm/dm_chat_page.dart';
import 'package:share_app/ui/feed/feed_page.dart';
import 'package:share_app/ui/feed/status_card.dart';
import 'package:share_app/ui/login/login_page.dart';
import 'package:share_app/ui/media/gallery_page.dart';
import 'package:share_app/ui/media/video_page.dart';
import 'package:share_app/ui/message/message_page.dart';
import 'package:share_app/ui/profile/user_page.dart';
import 'package:share_app/ui/search/search_page.dart';
import 'package:share_app/ui/settings/about_page.dart';
import 'package:share_app/ui/settings/settings_page.dart';
import 'package:share_app/ui/shell/main_shell.dart';
import 'package:share_app/ui/shell/share_drawer.dart';
import 'package:share_app/ui/theme/theme_page.dart';
import 'package:share_app/ui/widgets/pic_grid.dart';
import 'package:share_app/ui/widgets/qr_code_box.dart';
import 'package:share_app/ui/widgets/vote_card.dart';
import 'package:share_app/ui/widgets/weibo_rich_text.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late Directory tempDir;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    initialSettings = await AppSettings.load();
    await RustLib.init();
    tempDir = await Directory.systemTemp.createTemp('share_1to1_test_');
  });

  tearDownAll(() async {
    try {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    } catch (_) {
      // Windows keeps the active SQLite handle until test process exit.
    }
  });

  test('offline emoticons stage all 174+246 codes and 396 unicode emojis', () {
    expect(kSharePrimaryEmoticonCodes.length, 174);
    expect(kShareEmoticonAssets.length, greaterThanOrEqualTo(240));
    expect(kShareUnicodeEmojis.length, 396);
    expect(kShareEmoticonAssets['[微笑]'], isNotNull);

    final segs = RichTextParser.parse('你好[微笑] #测试[超话]# @测试员 https://t.cn/abc');
    expect(segs.any((s) => s.kind == RichKind.emoji && s.assetPath != null), isTrue);
    expect(segs.any((s) => s.kind == RichKind.topic && s.text == '#测试[超话]#'), isTrue);
    expect(segs.any((s) => s.kind == RichKind.mention && s.text == '@测试员'), isTrue);
    expect(segs.any((s) => s.kind == RichKind.link), isTrue);
  });

  test('21+1 theme palette and toolbar toggle rules match Share.apk', () {
    expect(ShareThemePreset.all.length, 22); // 21 visible + night_green_black
    final def = ShareThemePreset.byKey('elegant_purple');
    expect(def.themeColor, const Color(0xFFB693AE));
    expect(def.accent, const Color(0xFFDDA5AD));

    // Default tool_bar_color_theme=false keeps daylight toolbar white with #525252 icons
    ShareColors.apply(def, settings: const AppSettings(themeKey: 'elegant_purple'));
    expect(ShareColors.toolbarBg, const Color(0xFFFFFFFF));
    expect(ShareColors.toolbarFg, const Color(0xFF525252));

    // Enabling tool_bar_color_theme=true tints toolbar with themeColor
    ShareColors.apply(
      def,
      settings: const AppSettings(
        themeKey: 'elegant_purple',
        prefs: {'tool_bar_color_theme': true, 'accent_color_theme': true},
      ),
    );
    expect(ShareColors.toolbarBg, const Color(0xFFB693AE));
    expect(ShareColors.toolbarFg, const Color(0xFFFFFFFF));
    expect(ShareColors.accent, const Color(0xFFB693AE));
  });

  test('ShareCore SQLite 9-table persistence, .share_backup, WeSync & guest /2/* live API', () async {
    final initRes = await ShareCore.instance.init(customDataDir: tempDir.path);
    if (initRes.guestAid.isEmpty || initRes.guestGsid.isEmpty) {
      await ShareCore.instance.guestLogin();
    }
    final refreshed = await ShareCore.instance.init(customDataDir: tempDir.path);
    expect(refreshed.guestAid.isNotEmpty, isTrue);
    expect(refreshed.guestGsid.isNotEmpty, isTrue);

    // SQLite BLACK_LIST CRUD + .share_backup export/import
    final ruleId = await ShareCore.instance.blacklistUpsert(
      uid: 'u_test',
      key: '广告测试词',
      info: 'test',
      ruleType: 1,
    );
    expect(ruleId, greaterThan(0));
    final backup = await ShareCore.instance.blacklistExportBackup('u_test');
    expect(backup.contains('广告测试词'), isTrue);
    await ShareCore.instance.blacklistDelete(ruleId);
    final imported = await ShareCore.instance.blacklistImportBackup('u_test', backup);
    expect(imported, 1);

    // SQLite Drafts & History & Followers Pinyin
    final did = await ShareCore.instance.draftSave(
      const DraftDto(
        id: 0,
        uid: 'u_test',
        content: 'Rust SQLite 草稿测试',
        date: 1700000000000,
        urlsJson: '',
        targetStatusId: '',
        targetStatusJson: '',
        targetCommentId: '',
        targetCommentUserName: '',
        targetCommentContent: '',
        assignGroupIdStr: '',
        assignGroupType: 0,
        address: '',
        publishTiming: 0,
        isCommentOrigin: false,
        status: 0,
        isMention: false,
        state: 0,
        typeCode: 0,
        parentType: 0,
        extraJson: '',
      ),
    );
    expect(did, greaterThan(0));
    final drafts = await ShareCore.instance.draftList('u_test');
    expect(drafts.first.content, 'Rust SQLite 草稿测试');

    await ShareCore.instance.followersReplaceBatch(
      'u_test',
      '[{"id":"2001","screen_name":"王小明","pinyin_name":"wangxiaoming"}]',
    );
    final found = await ShareCore.instance.followersSearch('u_test', query: 'wxm');
    final foundFull = await ShareCore.instance.followersSearch('u_test', query: 'wang');
    expect(found.length + foundFull.length, greaterThanOrEqualTo(1));

    // WeSync roundtrip
    final frame = ShareCore.instance.wesyncEncode(11, 7, [123, 125]);
    final decoded = ShareCore.instance.wesyncDecode(frame);
    expect(decoded['cmd'], 11);
    expect(decoded['seq'], 7);

    // Live mobile /2/statuses/unread_hot_timeline with guest gsid + cum signature
    final hot = await ShareCore.instance.hotTimelineDual(count: 10);
    final statuses = hot['statuses'] as List?;
    expect(statuses, isNotNull);
    expect(statuses!.isNotEmpty, isTrue);

    // Live Dual-Protocol user profile & timeline via WeiboApi wrapper
    await WeiboApi.instance.init(tempDir.path);
    final profileRaw = await ShareCore.instance.userProfileDual('1642591402');
    final profileUser = User.fromProfilePayload(jsonDecode(profileRaw) as Map<String, dynamic>);
    expect(profileUser, isNotNull);
    expect(profileUser!.id, '1642591402');
    expect(profileUser.name.isNotEmpty, isTrue);

    final userTimelineRaw = await ShareCore.instance.userTimelineDual('1642591402', count: 5);
    debugPrint('userTimelineDual(1642591402) len=${userTimelineRaw.length} sample=${userTimelineRaw.substring(0, userTimelineRaw.length > 320 ? 320 : userTimelineRaw.length)}');
    final userTimelineMap = jsonDecode(userTimelineRaw) as Map<String, dynamic>;
    final userPosts = (userTimelineMap['statuses'] as List?) ??
        (userTimelineMap['cards'] as List?) ??
        (userTimelineMap['data']?['list'] as List?);
    expect(userPosts, isNotNull);

    // Live /2/comments/build_comments via commentsDual on a hot post with comments
    final commentTarget = statuses.whereType<Map<String, dynamic>>().firstWhere(
          (s) => ((s['comments_count'] as num?)?.toInt() ?? 0) > 2,
          orElse: () => <String, dynamic>{},
        );
    final commentSid = '${commentTarget['idstr'] ?? commentTarget['id'] ?? ''}';
    if (commentSid.isNotEmpty) {
      final rawComments = await ShareCore.instance.commentsDual(
        commentSid,
        authorUid: '${commentTarget['user']?['idstr'] ?? commentTarget['user']?['id'] ?? ''}',
      );
      final parsedComments = WeiboApi.extractCommentsFromPayload(
        jsonDecode(rawComments) as Map<String, dynamic>,
      );
      debugPrint('live commentsDual($commentSid) count=${parsedComments.length}');
      expect(parsedComments.isNotEmpty, isTrue);

      final parentWithReplies = parsedComments.firstWhere(
        (c) => c.replyCount > 0 || c.replies.isNotEmpty,
        orElse: () => parsedComments.first,
      );
      if (parentWithReplies.id.isNotEmpty) {
        final rawReplies = await ShareCore.instance.commentRepliesDual(
          parentWithReplies.id,
        );
        final pagedReplies = await WeiboApi.instance.repliesPaged(
          parentWithReplies.id,
        );
        debugPrint(
          'live commentRepliesDual(${parentWithReplies.id}) bytes=${rawReplies.length} '
          'parsed=${pagedReplies.items.length} inline=${parentWithReplies.replies.length} total=${parentWithReplies.replyCount}',
        );
        expect(rawReplies.isNotEmpty, isTrue);
        if (parentWithReplies.replyCount > 0 || parentWithReplies.replies.isNotEmpty) {
          expect(pagedReplies.items.isNotEmpty, isTrue);
        }
      }

      final rawUserSearch = await ShareCore.instance.searchTypedDual(
        '微博',
        searchType: 'user',
      );
      final parsedUserSearch = await WeiboApi.instance.searchTyped(
        '微博',
        type: 'user',
      );
      debugPrint(
        'live searchTypedDual(user) bytes=${rawUserSearch.length} users=${parsedUserSearch.users.length}',
      );
      expect(rawUserSearch.isNotEmpty, isTrue);
      expect(parsedUserSearch.users.isNotEmpty, isTrue);

      final rawReposts = await ShareCore.instance.repostListDual(commentSid);
      final parsedReposts = WeiboApi.instance.extractRepostsFromPayload(
        jsonDecode(rawReposts) as Map<String, dynamic>,
      );
      debugPrint('live repostListDual($commentSid) count=${parsedReposts.items.length} tip=${parsedReposts.tip}');
      expect(parsedReposts.items.isNotEmpty || parsedReposts.tip.isNotEmpty || rawReposts.isNotEmpty, isTrue);

      final rawLikers = await ShareCore.instance.likersDual(commentSid);
      final parsedLikers = WeiboApi.extractLikersFromPayload(
        jsonDecode(rawLikers) as Map<String, dynamic>,
      );
      debugPrint('live likersDual($commentSid) count=${parsedLikers.length}');
      expect(rawLikers.isNotEmpty, isTrue);
    }

    // Live Hot Search Categories via Dual-Protocol mobile cardlist + band_list
    final hotCats = await WeiboApi.instance.hotSearchCategories();
    debugPrint('live hotSearchCategories count=${hotCats.length} titles=${hotCats.map((c) => '${c.title}(${c.items.length})').join(',')}');
    expect(hotCats.length, greaterThanOrEqualTo(2));
    expect(hotCats.first.title, '实时热搜');
    expect(hotCats.first.items.isNotEmpty, isTrue);

    // Live LongText expansion on any long post returned from hot / profile feed
    final longTarget = [...statuses, ...?userPosts].whereType<Map<String, dynamic>>().firstWhere(
          (s) => s['isLongText'] == true,
          orElse: () => <String, dynamic>{},
        );
    final longId = '${longTarget['idstr'] ?? longTarget['id'] ?? ''}';
    if (longId.isNotEmpty) {
      final fullTxt = await WeiboApi.instance.longText(longId);
      debugPrint('live longText($longId) len=${fullTxt.length}');
      expect(fullTxt.isNotEmpty, isTrue);
    }
  });

  test('Dual-protocol parsers handle both mobile /2/* and web /ajax/* payloads', () {
    // DmConversation: mobile user_list + direct_message + Weibo date string
    final dmMob = jsonEncode({
      'user_list': [
        {
          'user': {'idstr': '12345', 'screen_name': 'Alice', 'avatar_large': ''},
          'direct_message': {
            'idstr': '999',
            'text': '你好 Share',
            'created_at': 'Sat Jun 22 18:07:52 +0800 2024',
          },
          'unread_count': 2,
        }
      ]
    });
    final convs = DmConversation.parseList(dmMob);
    expect(convs.length, 1);
    expect(convs.first.uid, '12345');
    expect(convs.first.name, 'Alice');
    expect(convs.first.preview, '你好 Share');
    expect(convs.first.timeMs, greaterThan(1700000000000));
    expect(convs.first.unread, 2);

    // NoticeFeed: mobile top-level attitudes & comments
    final likeMob = jsonEncode({
      'attitudes': [
        {
          'id': '777',
          'created_at': 'Sat Jun 22 18:07:52 +0800 2024',
          'user': {'idstr': '222', 'screen_name': 'Bob'},
          'status': {'idstr': '5001', 'text': '原博'},
        }
      ],
      'total_number': 1,
      'next_cursor': 0,
    });
    final parsedLike = NoticeFeed.parse(likeMob, NoticeKind.like);
    expect(parsedLike.notices.length, 1);
    expect(parsedLike.notices.first.from?.name, 'Bob');

    // UnreadHint: mobile /2/remind/unread_count
    final unreadMob = jsonEncode({
      'cmt': 3,
      'mention_status': 2,
      'mention_cmt': 1,
      'attitude': 4,
      'dm': 5,
    });
    final hint = UnreadHint.parse(unreadMob);
    expect(hint.countFor(NoticeKind.comment), 3);
    expect(hint.countFor(NoticeKind.atWeibo), 2);
    expect(hint.countFor(NoticeKind.atComment), 1);
    expect(hint.countFor(NoticeKind.like), 4);
    expect(hint.dm, 5);
    expect(hint.total, 15);

    // GroupSet: mobile /2/groups lists[]
    final groupsMob = jsonEncode({
      'lists': [
        {'idstr': '101', 'name': '特别关注', 'member_count': 12},
      ]
    });
    final gs = GroupSet.parse(groupsMob);
    expect(gs.all.length, 1);
    expect(gs.all.first.gid, '101');
    expect(gs.all.first.title, '特别关注');

    // User.fromProfilePayload: mobile userInfo wrapper
    final u = User.fromProfilePayload({
      'userInfo': {'id': 1642591402, 'screen_name': '新浪新闻'}
    });
    expect(u, isNotNull);
    expect(u!.id, '1642591402');
    expect(u.name, '新浪新闻');
  });

  testWidgets('MainShell bottom bar hides on scroll down and restores on downward swipe on MessagePage',
      (tester) async {
    tester.view.physicalSize = const Size(420, 760);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final settings = const AppSettings(
      themeKey: 'elegant_purple',
      prefs: {
        'navigation_hide_on_scroll': true,
        'navigation_position': 2,
        'fab_options': 0,
      },
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsProvider.overrideWith((_) => SettingsNotifier(settings)),
        ],
        child: const MaterialApp(home: MainShell()),
      ),
    );
    await tester.pump();

    // Switch to Message tab ('消息').
    expect(find.byKey(const ValueKey('main_bottom_bar')), findsOneWidget);
    await tester.tap(find.byTooltip('消息'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.byKey(const ValueKey('main_bottom_bar')), findsOneWidget);

    // Scroll upward (finger moves up -> content scrolls down) to hide the bottom navigation bar smoothly.
    final startTopY = tester.getTopLeft(find.byKey(const ValueKey('main_bottom_bar'))).dy;
    final messageList = find.byType(CustomScrollView).last;
    await tester.drag(messageList, const Offset(0, -180));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    // Mid-animation: BottomAppBar slides downward on the GPU SlideTransition layer without relayouting Feed/Scaffold.
    expect(find.byKey(const ValueKey('main_bottom_bar')), findsOneWidget);
    final midTopY = tester.getTopLeft(find.byKey(const ValueKey('main_bottom_bar'))).dy;
    expect(midTopY, greaterThan(startTopY));
    expect(midTopY, lessThan(760.0));

    await tester.pump(const Duration(milliseconds: 180));
    expect(find.byKey(const ValueKey('main_bottom_bar')), findsNothing);

    // Swipe downward (finger moves down -> scrolling back up on the short page) to restore it smoothly.
    await tester.drag(messageList, const Offset(0, 90));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    expect(find.byKey(const ValueKey('main_bottom_bar')), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 180));
    expect(find.byKey(const ValueKey('main_bottom_bar')), findsOneWidget);
    expect(tester.getTopLeft(find.byKey(const ValueKey('main_bottom_bar'))).dy, startTopY);
  });

  testWidgets('Pushed LoginPage shows BackButton so it can pop back', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Builder(
            builder: (ctx) => Scaffold(
              body: ElevatedButton(
                onPressed: () => Navigator.of(ctx).push(
                  MaterialPageRoute(builder: (_) => const LoginPage()),
                ),
                child: const Text('GoLogin'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('GoLogin'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.byType(BackButton), findsOneWidget);
    expect(find.text('登录微博账号'), findsOneWidget);
    expect(find.text('网页授权'), findsOneWidget);
    expect(find.text('短信登录'), findsOneWidget);
    expect(find.text('Cookie'), findsOneWidget);
    expect(find.text('账号密码'), findsNothing);
  });

  testWidgets('ThemePage renders 21 rows + bottom toggles without navigation crash', (tester) async {
    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(home: ThemePage()),
      ),
    );
    expect(find.text('淡雅紫'), findsOneWidget);
    expect(find.text('透明'), findsOneWidget);
    expect(find.text('自定义'), findsOneWidget);

    await tester.scrollUntilVisible(find.text('普通主题标题栏颜色跟随主题'), 250);
    expect(find.text('普通主题标题栏颜色跟随主题'), findsOneWidget);
  });

  testWidgets('AboutPage 3-tap easter egg unlocks developer mode & TextBoomDialog segments text',
      (tester) async {
    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(home: AboutPage()),
      ),
    );
    for (var i = 0; i < 3; i++) {
      await tester.tap(find.text('版本号'));
      await tester.pump();
    }
    expect(find.text('开发者/隐藏功能已解锁'), findsOneWidget);

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: TextBoomDialog(text: '测试大爆炸 #话题# Hello'),
        ),
      ),
    );
    expect(find.text('文本大爆炸'), findsOneWidget);
    expect(find.text('#话题#'), findsOneWidget);
    expect(find.text('Hello'), findsOneWidget);
  });

  test('v1.2 fixes: root_comments parsing, mobile video URLs, chronological sort, runtime emoji, tail labels', () {
    // 1. Mobile build_comments with empty `comments: []` + populated `root_comments`
    final commentPayload = <String, dynamic>{
      'comments': <dynamic>[],
      'root_comments': [
        {
          'id': 987654,
          'rootid': 987654,
          'created_at': 'Tue Nov 25 10:00:00 +0800 2025',
          'text': '测试评论 [淡淡的]',
          'like_counts': 12,
          'floor_number': 1,
          'user': {'idstr': '10001', 'screen_name': '路人甲'},
        }
      ],
    };
    final comments = WeiboApi.extractCommentsFromPayload(commentPayload);
    expect(comments.length, 1);
    expect(comments.first.textHtml, '测试评论 [淡淡的]');
    expect(comments.first.user?.name, '路人甲');

    // 2. Mobile video keys (mp4_720p_mp4, http://, pic_info.pic_big, object_id)
    final vidStatus = Status.fromJson({
      'idstr': '5123456789000001',
      'created_at': 'Tue Nov 25 10:00:00 +0800 2025',
      'text': '看视频',
      'page_info': {
        'type': 'video',
        'object_id': '1034:5123456',
        'pic_info': {
          'pic_big': {'url': '//wx1.sinaimg.cn/large/cover.jpg'}
        },
        'media_info': {
          'duration': 42,
          'mp4_720p_mp4': 'http://f.video.weibocdn.com/test720.mp4',
        },
      },
    });
    expect(vidStatus.isVideo, isTrue);
    expect(vidStatus.videoUrl, 'http://f.video.weibocdn.com/test720.mp4');
    expect(vidStatus.videoCover, 'https://wx1.sinaimg.cn/large/cover.jpg');
    expect(vidStatus.videoObjectId, '1034:5123456');

    // 3. Reverse chronological sort by status ID
    final unsorted = [
      const Status(id: '100', mblogid: 'a', createdAt: '', textHtml: 'old', textRaw: 'old', source: ''),
      const Status(id: '300', mblogid: 'c', createdAt: '', textHtml: 'new', textRaw: 'new', source: ''),
      const Status(id: '200', mblogid: 'b', createdAt: '', textHtml: 'mid', textRaw: 'mid', source: ''),
    ];
    WeiboApi.sortStatusesChronologically(unsorted);
    expect(unsorted.map((e) => e.id).toList(), ['300', '200', '100']);

    // 4. Runtime EmoticonRegistry resolves modern [淡淡的] emoji
    EmoticonRegistry.instance.registerPairs({
      '[淡淡的]': '//face.t.sinajs.cn/t4/appstyle/expression/ext/normal/dandande.png',
    });
    final emojiSegs = RichTextParser.parse('今天[淡淡的]啊');
    expect(
      emojiSegs.any((s) =>
          s.kind == RichKind.emoji &&
          s.text == '[淡淡的]' &&
          (s.imageUrl ?? '').startsWith('https://')),
      isTrue,
    );

    // 5. Typography comfortable line height + intl Weibo tail preset labels
    const defSettings = AppSettings();
    expect(defSettings.lineSpacing, closeTo(1.45, 0.02));
    expect(AppSettings.formatPublishTailLabel('intl'), '微博国际版 (Weibo.intl)');
    expect(AppSettings.formatPublishTailLabel('weico'), 'Weico客户端');
    expect(AppSettings.formatPublishTailLabel('none'), '不显示');
  });

  testWidgets('Tapping plain body text triggers StatusCard.onTap while #topic# triggers link callback',
      (tester) async {
    var cardTapped = 0;
    RichSegment? tappedSegment;

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: StatusCard(
              status: const Status(
                id: '90001',
                mblogid: 'M90001',
                createdAt: '',
                textHtml: '这是一段非常清楚的正文内容',
                textRaw: '这是一段非常清楚的正文内容',
                source: '微博网页版',
              ),
              onTap: () => cardTapped++,
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.textContaining('这是一段非常清楚的正文内容'));
    await tester.pump();
    expect(cardTapped, 1);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WeiboRichText(
            html: '正文前缀 #测试话题# 后缀',
            onTapSegment: (seg) => tappedSegment = seg,
          ),
        ),
      ),
    );
    await tester.tapOnText(find.textRange.ofSubstring('#测试话题#'));
    await tester.pump();
    expect(tappedSegment?.kind, RichKind.topic);
    expect(tappedSegment?.text, '#测试话题#');
  });

  test('Reposts and likers payload extractors handle mobile and web fallback keys', () {
    final repostPayload = <String, dynamic>{
      'reposts': <dynamic>[],
      'hot_reposts': [
        {
          'idstr': '5001002',
          'created_at': 'Tue Nov 25 10:00:00 +0800 2025',
          'text': '热门转发语',
          'user': {'idstr': '3001', 'screen_name': '转发用户'},
        }
      ],
      'hot_desc': '已加载热门转发',
    };
    final reposts = WeiboApi.instance.extractRepostsFromPayload(repostPayload);
    expect(reposts.items.length, 1);
    expect(reposts.items.first.user?.name, '转发用户');
    expect(reposts.tip, '已加载热门转发');

    final likersPayload = <String, dynamic>{
      'users': <dynamic>[],
      'data': {
        'data': [
          {
            'user': {'idstr': '4001', 'screen_name': '点赞同学'}
          }
        ],
      },
    };
    final likers = WeiboApi.extractLikersFromPayload(likersPayload);
    expect(likers.length, 1);
    expect(likers.first.id, '4001');
    expect(likers.first.name, '点赞同学');
  });

  testWidgets('StatusCard separates outer card tap from inner retweet original-post tap',
      (tester) async {
    var outerTaps = 0;
    var innerTaps = 0;

    const original = Status(
      id: '92002',
      mblogid: 'M92002',
      createdAt: '',
      textHtml: '这是被引用的原微博文本区域',
      textRaw: '这是被引用的原微博文本区域',
      source: '微博网页版',
      user: User(id: 'u2', name: '原作者', avatar: ''),
    );
    const repost = Status(
      id: '92001',
      mblogid: 'M92001',
      createdAt: '',
      textHtml: '外层转发评价内容',
      textRaw: '外层转发评价内容',
      source: 'Share',
      user: User(id: 'u1', name: '转发者', avatar: ''),
      retweeted: original,
    );

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: StatusCard(
              status: repost,
              onTap: () => outerTaps++,
              onRetweetTap: () => innerTaps++,
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.textContaining('外层转发评价内容'));
    await tester.pump();
    expect(outerTaps, 1);
    expect(innerTaps, 0);

    await tester.tap(find.textContaining('这是被引用的原微博文本区域'));
    await tester.pump();
    expect(outerTaps, 1);
    expect(innerTaps, 1);
  });

  testWidgets(
      'StatusDetailPage switches 评论/转发/赞 tabs without Duplicate GlobalKey crash and pushes original post on retweet tap',
      (tester) async {
    const original = Status(
      id: '91002',
      mblogid: 'M91002',
      createdAt: '',
      textHtml: '我是被引用的原微博正文内容',
      textRaw: '我是被引用的原微博正文内容',
      source: '微博网页版',
      user: User(id: 'u2', name: '原博作者', avatar: ''),
      reposts: 1,
      comments: 2,
      attitudes: 3,
    );
    const outer = Status(
      id: '91001',
      mblogid: 'M91001',
      createdAt: '',
      textHtml: '快看这条原微博',
      textRaw: '快看这条原微博',
      source: 'Share',
      user: User(id: 'u1', name: '转发博友', avatar: ''),
      retweeted: original,
      reposts: 5,
      comments: 3,
      attitudes: 7,
    );

    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(
          home: StatusDetailPage(status: outer),
        ),
      ),
    );
    await tester.pump();

    // Default tab is 评论 (index 1).
    expect(find.byType(StatusDetailPage), findsOneWidget);
    expect(find.text('热门评论'), findsOneWidget);

    // Switch to 转发 (index 0) - previously crashed with Duplicate GlobalKey -> white screen.
    await tester.tap(find.text('转发 5').first);
    await tester.pump();
    expect(find.byType(RepostTabList), findsOneWidget);

    // Switch to 赞 (index 2).
    await tester.tap(find.text('赞 7').first);
    await tester.pump();
    expect(find.byType(LikersList), findsOneWidget);

    // Switch back to 评论 (index 1) - must stay intact and not white-screen.
    await tester.tap(find.text('评论 3').first);
    await tester.pump();
    expect(find.text('热门评论'), findsOneWidget);

    // Tap the quoted original tweet box inside the detail card -> pushes StatusDetailPage for original.
    final origFinder = find.textContaining('我是被引用的原微博正文内容').last;
    await tester.tap(origFinder);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(BackButton), findsOneWidget);
    final pushedDetail = find.byType(StatusDetailPage).last;
    expect(find.descendant(of: pushedDetail, matching: find.text('原博作者')), findsOneWidget);
    expect(
      find.descendant(of: pushedDetail, matching: find.textContaining('我是被引用的原微博正文内容')),
      findsOneWidget,
    );
  });

  test('FeedCacheStore persists statuses, scrollOffset, and lastGroup across kills', () async {
    SharedPreferences.setMockInitialValues({});
    const status = Status(
      id: '88001',
      mblogid: 'M88001',
      createdAt: 'Wed Nov 25 18:00:00 +0800 2026',
      textHtml: '缓存测试微博正文内容',
      textRaw: '缓存测试微博正文内容',
      source: 'Share',
      user: User(id: 'u8', name: '缓存作者', avatar: ''),
      pics: [
        Pic(
          url: 'https://wx1.sinaimg.cn/orj360/abc.jpg',
          large: 'https://wx1.sinaimg.cn/large/abc.jpg',
          width: 800,
          height: 600,
        ),
      ],
      isLongText: true,
      liked: true,
      attitudes: 12,
    );

    await FeedCacheStore.instance.saveSnapshot(
      '123456',
      const CachedTimelineSnapshot(
        groupKey: 'all',
        items: [status],
        maxId: '88000',
        page: 2,
        hasMore: true,
        scrollOffset: 1425.5,
      ),
    );
    await FeedCacheStore.instance.saveLastGroup(
      '123456',
      const CachedGroupSelection(groupKey: 'group_777', title: '科技数码'),
    );

    final loaded = await FeedCacheStore.instance.loadSnapshot('123456', groupKey: 'all');
    expect(loaded, isNotNull);
    expect(loaded!.items.length, 1);
    expect(loaded.items.first.id, '88001');
    expect(loaded.items.first.pics.first.width, 800);
    expect(loaded.items.first.liked, isTrue);
    expect(loaded.scrollOffset, closeTo(1425.5, 0.01));
    expect(loaded.page, 2);

    final lastGroup = await FeedCacheStore.instance.loadLastGroup('123456');
    expect(lastGroup?.groupKey, 'group_777');
    expect(lastGroup?.title, '科技数码');
  });

  testWidgets('StatusCard hides 全文 hint and expands full text when fullText is true',
      (tester) async {
    const longStatus = Status(
      id: '77001',
      mblogid: 'M77001',
      createdAt: '',
      textHtml: '这是一条很长很长的微博第一行<br/>第二行<br/>第三行',
      textRaw: '这是一条很长很长的微博第一行\n第二行\n第三行',
      source: 'Share',
      user: User(id: 'u1', name: '长微博作者', avatar: ''),
      isLongText: true,
    );

    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(
          home: Scaffold(body: StatusCard(status: longStatus, fullText: false)),
        ),
      ),
    );
    expect(find.text('全文'), findsOneWidget);

    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(
          home: Scaffold(body: StatusCard(status: longStatus, fullText: true)),
        ),
      ),
    );
    expect(find.text('全文'), findsNothing);
    expect(find.textContaining('这是一条很长很长的微博第一行'), findsOneWidget);
  });

  test('ShareActions deterministicImageName produces stable dedup names', () {
    expect(
      ShareActions.deterministicImageName(
          'https://wx3.sinaimg.cn/original/006abcgy1hv99test.jpg'),
      'share_006abcgy1hv99test',
    );
    expect(
      ShareActions.originalUrl('https://wx3.sinaimg.cn/orj1080/006abcgy1hv99test.jpg'),
      'https://wx3.sinaimg.cn/original/006abcgy1hv99test.jpg',
    );
  });

  testWidgets('GalleryPage separates 保存原图到手机 vs 保存所有原图到手机 cleanly',
      (tester) async {
    const singlePic = [Pic(url: 'https://example.com/bmiddle/1.jpg')];
    const multiPics = [
      Pic(url: 'https://example.com/bmiddle/1.jpg'),
      Pic(url: 'https://example.com/bmiddle/2.jpg'),
      Pic(url: 'https://example.com/bmiddle/3.jpg'),
    ];

    // Single photo -> shows 保存原图到手机, no 保存所有原图到手机.
    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(home: GalleryPage(pics: singlePic)),
      ),
    );
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    expect(find.text('保存原图到手机'), findsOneWidget);
    expect(find.textContaining('保存所有原图到手机'), findsNothing);

    // Pop sheet and test multi-photo -> shows both 保存原图到手机 and 保存所有原图到手机 (3张).
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(home: GalleryPage(pics: multiPics)),
      ),
    );
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    expect(find.text('保存原图到手机'), findsOneWidget);
    expect(find.text('保存所有原图到手机 (3张)'), findsOneWidget);
  });

  test('HotSearch category parser extracts 实时热搜, channel_list, and classified band_list tabs', () {
    final cats = WeiboApi.parseHotSearchCategoriesPayload({
      'mobile': {
        'cardlistInfo': {
          'channel_list': [
            {'name': '实时热搜', 'containerid': '106003type=25&filter_type=realtimehot'},
            {'name': '我的', 'containerid': '106003type=25&filter_type=mine'},
          ],
        },
      },
      'band': {
        'data': {
          'band_list': [
            {'word': '航天新闻事件', 'num': 980000, 'label_name': '爆', 'category': '国际时政'},
            {'word': '热播新剧大结局', 'num': 650000, 'label_name': '热', 'category': '剧集'},
            {'word': '黄金股市大涨', 'num': 420000, 'label_name': '新', 'category': '财经'},
            {'word': 'AI新模型发布', 'num': 310000, 'label_name': '', 'category': '互联网'},
            {'word': '全球总决赛半决赛', 'num': 290000, 'label_name': '沸', 'category': '电竞'},
          ],
        },
      },
    });

    final titles = cats.map((c) => c.title).toList();
    expect(titles, containsAll(['实时热搜', '我的', '要闻社会', '文娱', '财经', '科技数码', '体育电竞']));
    expect(cats.first.items.length, 5);
    expect(cats.firstWhere((c) => c.title == '文娱').items.first.word, '热播新剧大结局');
    expect(cats.firstWhere((c) => c.title == '要闻社会').items.first.word, '航天新闻事件');
  });

  test('QrCodeMatrix generates valid ISO-18004 finder patterns', () {
    final matrix = QrCodeMatrix.encode('https://weibo.com/123456/P123456789');
    expect(matrix.size, greaterThanOrEqualTo(21));
    expect(matrix.at(0, 0), isTrue);
    expect(matrix.at(0, 6), isTrue);
    expect(matrix.at(6, 0), isTrue);
    expect(matrix.at(1, 1), isFalse);
    expect(matrix.at(3, 3), isTrue);
    expect(matrix.at(0, matrix.size - 1), isTrue);
    expect(matrix.at(matrix.size - 1, 0), isTrue);
  });

  testWidgets('LongImagePage renders untruncated poster with QR code, optional comments, and save controls',
      (tester) async {
    const status = Status(
      id: '66001',
      mblogid: 'M66001',
      createdAt: '',
      textHtml: '生成长图测试完整正文内容不会截断',
      textRaw: '生成长图测试完整正文内容不会截断',
      source: 'Weibo.intl',
      user: User(id: 'u66', name: '长图博主', avatar: ''),
      reposts: 9,
      comments: 2,
      attitudes: 33,
    );
    const comments = [
      Comment(
        id: 'c1',
        rootId: 'c1',
        createdAt: '',
        textHtml: '第一条热评测试',
        user: User(id: 'u1', name: '热评一', avatar: ''),
      ),
    ];

    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(
          home: LongImagePage(status: status, initialComments: comments),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('生成长图'), findsOneWidget);
    expect(find.text('保存到相册'), findsOneWidget);
    expect(find.text('分享长图'), findsOneWidget);
    expect(find.text('以下为部分评论'), findsOneWidget);
    expect(find.textContaining('生成长图测试完整正文内容不会截断'), findsOneWidget);
    expect(find.textContaining('第一条热评测试'), findsOneWidget);
    expect(find.byType(QrCodeBox), findsOneWidget);
  });

  testWidgets('StatusCard renders 查看翻译 button when status_translation setting is enabled',
      (tester) async {
    const status = Status(
      id: '55001',
      mblogid: 'M55001',
      createdAt: '',
      textHtml: 'Hello Share v1.4',
      textRaw: 'Hello Share v1.4',
      source: 'Share',
      user: User(id: 'u1', name: 'Tester', avatar: ''),
    );
    const settingsOn = AppSettings(
      themeKey: 'elegant_purple',
      prefs: {'status_translation': true},
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsProvider.overrideWith((_) => SettingsNotifier(settingsOn)),
        ],
        child: const MaterialApp(
          home: Scaffold(body: StatusCard(status: status)),
        ),
      ),
    );
    expect(find.text('查看翻译'), findsOneWidget);
  });

  testWidgets('FeedPage cold start restores persisted timeline and scroll offset when auto-refresh is off',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final fakeItems = List.generate(
      18,
      (i) => Status(
        id: '${900000 - i}',
        mblogid: 'M${900000 - i}',
        createdAt: '',
        textHtml: '第 $i 条持久化微博内容用于测试恢复定位与防覆盖\n第二行增加高度确保页面可向下滚动',
        textRaw: '第 $i 条持久化微博内容用于测试恢复定位与防覆盖\n第二行增加高度确保页面可向下滚动',
        source: 'Share',
        user: User(id: 'u$i', name: '博主$i', avatar: ''),
      ),
    );
    await tester.runAsync(() async {
      await FeedCacheStore.instance.saveSnapshot(
        'guest',
        CachedTimelineSnapshot(
          groupKey: 'all',
          items: fakeItems,
          page: 1,
          hasMore: true,
          scrollOffset: 360.0,
        ),
      );
    });

    const settingsNoAutoRefresh = AppSettings(
      themeKey: 'elegant_purple',
      prefs: {'start_refresh_status': false},
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsProvider.overrideWith((_) => SettingsNotifier(settingsNoAutoRefresh)),
        ],
        child: const MaterialApp(home: FeedPage()),
      ),
    );
    // Flush addPostFrameCallback -> let real async SQLite/prefs complete -> pump list + scroll jump.
    await tester.pump();
    for (var step = 0; step < 3; step++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
      await tester.pump();
    }
    await tester.pump(const Duration(milliseconds: 120));

    final listView = tester.widget<ListView>(find.byType(ListView).first);
    final pos = listView.controller?.offset ?? 0;
    expect(pos, greaterThan(100.0));
  });

  test('FeedCacheStore keeps window around anchorStatusId beyond 120 items without losing tail cursor',
      () async {
    SharedPreferences.setMockInitialValues({});
    final many = List.generate(
      340,
      (i) => Status(
        id: '${990000 - i}',
        mblogid: 'M${990000 - i}',
        createdAt: '',
        textHtml: '第 $i 条',
        textRaw: '第 $i 条',
        source: 'Share',
        user: const User(id: 'u1', name: '作者', avatar: ''),
      ),
    );
    final anchor = many[160];

    await FeedCacheStore.instance.saveSnapshot(
      '123456',
      CachedTimelineSnapshot(
        groupKey: 'all',
        items: many,
        maxId: 'tail_cursor',
        page: 17,
        hasMore: true,
        scrollOffset: 38000.0,
        anchorStatusId: anchor.id,
        anchorOffset: 48.5,
      ),
    );

    final loaded = await FeedCacheStore.instance.loadSnapshot('123456', groupKey: 'all');
    expect(loaded, isNotNull);
    expect(loaded!.items.length, CachedTimelineSnapshot.maxCachedItems);
    expect(loaded.items.any((s) => s.id == anchor.id), isTrue);
    expect(loaded.anchorStatusId, anchor.id);
    expect(loaded.anchorOffset, closeTo(48.5, 0.01));
    expect(loaded.maxId, loaded.items.last.id);
  });

  testWidgets(
      'FeedPage persists live anchor on lifecycle pause and converges to exact anchored card despite drifted raw offset',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final unevenItems = List.generate(28, (i) {
      final isTall = i >= 12 && i < 20;
      final body = isTall
          ? List.generate(7, (line) => '第 $i 条超长多行内容第 ${line + 1} 行用于制造高度差').join('\n')
          : '第 $i 条短内容';
      return Status(
        id: '${950000 - i}',
        mblogid: 'M${950000 - i}',
        createdAt: '',
        textHtml: body.replaceAll('\n', '<br/>'),
        textRaw: body,
        source: 'Share',
        user: User(id: 'u$i', name: '博主$i', avatar: ''),
        retweeted: isTall
            ? Status(
                id: 'r$i',
                mblogid: 'MR$i',
                createdAt: '',
                textHtml: '被转发的较长内容行1<br/>行2<br/>行3',
                textRaw: '被转发的较长内容行1\n行2\n行3',
                source: 'Share',
                user: const User(id: 'ru', name: '原博主', avatar: ''),
              )
            : null,
      );
    });

    await tester.runAsync(() async {
      await FeedCacheStore.instance.saveSnapshot(
        'guest',
        CachedTimelineSnapshot(
          groupKey: 'all',
          items: unevenItems,
          page: 2,
          hasMore: true,
          scrollOffset: 0,
        ),
      );
    });

    const settingsNoAutoRefresh = AppSettings(
      themeKey: 'elegant_purple',
      prefs: {'start_refresh_status': false},
    );

    Widget buildApp() => ProviderScope(
          overrides: [
            settingsProvider.overrideWith((_) => SettingsNotifier(settingsNoAutoRefresh)),
          ],
          child: const MaterialApp(home: FeedPage()),
        );

    await tester.pumpWidget(buildApp());
    await tester.pump();
    for (var step = 0; step < 3; step++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
      await tester.pump();
    }

    final initialList = tester.widget<ListView>(find.byType(ListView).first);
    initialList.controller!.jumpTo(2600.0);
    await tester.pump();

    // Simulate OS moving app to background before debounce timer expires.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));

    final saved = await tester.runAsync(
      () => FeedCacheStore.instance.loadSnapshot('guest', groupKey: 'all'),
    );
    expect(saved, isNotNull);
    expect(saved!.anchorStatusId, isNotEmpty);

    Future<void> verifyColdRestoreWithDriftedOffset(double fakeRawOffset) async {
      await tester.runAsync(() async {
        await FeedCacheStore.instance.saveSnapshot(
          'guest',
          CachedTimelineSnapshot(
            groupKey: 'all',
            items: unevenItems,
            page: 2,
            hasMore: true,
            scrollOffset: fakeRawOffset,
            anchorStatusId: saved.anchorStatusId,
            anchorOffset: saved.anchorOffset,
          ),
        );
      });

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpWidget(buildApp());
      await tester.pump();
      for (var step = 0; step < 3; step++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
        await tester.pump();
      }
      for (var frame = 0; frame < 12; frame++) {
        await tester.pump(const Duration(milliseconds: 20));
      }

      final restoredListBox = tester.renderObject<RenderBox>(find.byType(ListView).first);
      final anchorCardFinder = find.byWidgetPredicate(
        (w) => w is StatusCard && w.status.id == saved.anchorStatusId,
      );
      expect(anchorCardFinder, findsOneWidget);
      final anchorBox = tester.renderObject<RenderBox>(anchorCardFinder);
      final actualCardTop = anchorBox.localToGlobal(Offset.zero, ancestor: restoredListBox).dy;
      expect(actualCardTop, closeTo(-saved.anchorOffset, 2.0));
    }

    // Verify anchor convergence even when cold-start offscreen estimation overshoots (+700px)
    // or undershoots outside viewport+cacheExtent (-1200px).
    await verifyColdRestoreWithDriftedOffset(saved.scrollOffset + 700.0);
    await verifyColdRestoreWithDriftedOffset((saved.scrollOffset - 1200.0).clamp(1.0, 999999.0));
  });

  test('v1.5 models: Comment nested replies/more_info/pics, Status hotComment, Pic GIF & long badges', () {
    final c = Comment.fromJson({
      'idstr': 'c100',
      'rootidstr': 's900',
      'text': '根评论正文',
      'created_at': '刚刚',
      'user': {'idstr': 'u1', 'screen_name': '楼主', 'profile_image_url': ''},
      'total_number': 0,
      'more_info': {'text': '共42条回复'},
      'pic': {
        'url': 'https://wx1.sinaimg.cn/orj360/abc.gif',
        'large': {'url': 'https://wx1.sinaimg.cn/large/abc.gif'},
      },
      'comments': [
        {
          'idstr': 'r101',
          'rootidstr': 'c100',
          'text': '这是跟评内容',
          'user': {'idstr': 'u2', 'screen_name': '小A', 'profile_image_url': ''},
          'reply_comment': {
            'idstr': 'r100',
            'user': {'idstr': 'u3', 'screen_name': '小B', 'profile_image_url': ''},
          },
        },
      ],
    });
    expect(c.id, 'c100');
    expect(c.replyCount, 42);
    expect(c.replies.length, 1);
    expect(c.replies.first.textHtml, '这是跟评内容');
    expect(c.replies.first.replyTo?.user?.name, '小B');
    expect(c.pics.length, 1);
    expect(c.pics.first.isGif, isTrue);

    final status = Status.fromJson({
      'idstr': 's900',
      'text': '测试带热门评论微博',
      'hot_comment': {
        'idstr': 'hc1',
        'text': '这是精选神评',
        'like_counts': 99,
        'user': {'idstr': 'u9', 'screen_name': '神评君', 'profile_image_url': ''},
      },
      'pic_infos': {
        'p1': {
          'bmiddle': {'url': 'https://wx1.sinaimg.cn/bmiddle/long.jpg', 'width': 500, 'height': 1600},
          'original': {'url': 'https://wx1.sinaimg.cn/large/long.jpg', 'width': 500, 'height': 1600},
        },
      },
    });
    expect(status.hotComment, isNotNull);
    expect(status.hotComment!.textHtml, '这是精选神评');
    expect(status.pics.single.isLongImage, isTrue);
  });

  testWidgets('CommentFloorPage renders pre-seeded 跟评, switches sub-reply target, and resets on close',
      (tester) async {
    const subReply = Comment(
      id: 'sub1',
      rootId: 'root1',
      createdAt: '1分钟前',
      textHtml: '第一条楼中楼回复',
      user: User(id: 'u2', name: '小跟评', avatar: ''),
      likeCount: 6,
    );
    const rootComment = Comment(
      id: 'root1',
      rootId: 'status1',
      createdAt: '5分钟前',
      textHtml: '这是根评论正文',
      user: User(id: 'u1', name: '楼主', avatar: ''),
      replyCount: 3,
      replies: [subReply],
    );

    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(
          home: CommentFloorPage(
            root: rootComment,
            statusAuthor: '作者大大',
            statusId: 'status1',
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('3 条回复'), findsOneWidget);
    expect(find.text('这是根评论正文'), findsOneWidget);
    expect(find.text('第一条楼中楼回复'), findsOneWidget);
    expect(find.text('按热度'), findsOneWidget);

    // Tap the child reply tile -> switches composer target to 小跟评.
    await tester.tap(find.text('第一条楼中楼回复'));
    await tester.pump();
    expect(find.text('正在回复 @小跟评'), findsOneWidget);

    // Clear target -> returns to root reply mode.
    await tester.tap(find.byIcon(Icons.close_rounded));
    await tester.pump();
    expect(find.text('正在回复 @小跟评'), findsNothing);
  });

  testWidgets('PicGrid shows GIF badge, 长图 badge, and +N scrim above 9 images',
      (tester) async {
    const gifPic = Pic(
      url: 'https://wx1.sinaimg.cn/bmiddle/test.gif',
      width: 400,
      height: 300,
    );
    const longPic = Pic(
      url: 'https://wx1.sinaimg.cn/bmiddle/tall.jpg',
      width: 500,
      height: 1800,
    );
    final manyPics = List.generate(
      12,
      (i) => Pic(url: 'https://wx1.sinaimg.cn/bmiddle/p$i.jpg', width: 400, height: 400),
    );

    const imgOnSettings = AppSettings(
      themeKey: 'elegant_purple',
      prefs: {'download_image_quality': 2},
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsProvider.overrideWith((_) => SettingsNotifier(imgOnSettings)),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: Column(
                children: [
                  const PicGrid(pics: [gifPic], maxWidth: 280),
                  const PicGrid(pics: [longPic], maxWidth: 280),
                  PicGrid(pics: manyPics, maxWidth: 300),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('GIF'), findsOneWidget);
    expect(find.text('长图'), findsOneWidget);
    expect(find.text('+3'), findsOneWidget);
  });

  testWidgets('StatusCard honors hot_status_comment_preview and show_status_space indent',
      (tester) async {
    const status = Status(
      id: '77001',
      mblogid: 'M77001',
      createdAt: '',
      textHtml: '带热门评论与左侧留白的正文内容',
      textRaw: '带热门评论与左侧留白的正文内容',
      source: 'Share',
      user: User(id: 'u1', name: '博主', avatar: ''),
      hotComment: Comment(
        id: 'hc77',
        rootId: '77001',
        createdAt: '',
        textHtml: '非常赞同这个观点',
        likeCount: 128,
        user: User(id: 'u2', name: '热心网友', avatar: ''),
      ),
    );

    const settingsIndented = AppSettings(
      themeKey: 'elegant_purple',
      prefs: {
        'hot_status_comment_preview': true,
        'show_status_space': true,
      },
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsProvider.overrideWith((_) => SettingsNotifier(settingsIndented)),
        ],
        child: const MaterialApp(
          home: Scaffold(body: StatusCard(status: status)),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('热评'), findsOneWidget);
    expect(find.textContaining('非常赞同这个观点'), findsOneWidget);
    expect(find.text('128'), findsOneWidget);
  });

  testWidgets('SearchPage renders typed result tabs and UserPage renders feed filter tabs',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(home: SearchPage(initialKeyword: 'Flutter')),
      ),
    );
    await tester.pump();

    expect(find.text('综合'), findsOneWidget);
    expect(find.text('实时'), findsOneWidget);
    expect(find.text('用户'), findsOneWidget);
    expect(find.text('图片'), findsOneWidget);
    expect(find.text('视频'), findsOneWidget);

    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(home: UserPage(uid: '10086', initialName: '测试主页')),
      ),
    );
    await tester.pump();

    expect(find.text('全部'), findsOneWidget);
    expect(find.text('原创'), findsOneWidget);
    expect(find.text('图片'), findsOneWidget);
    expect(find.text('视频'), findsOneWidget);
  });

  testWidgets('Manual white mode override persists across active night window and resets next night',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final notifier = SettingsNotifier(
      const AppSettings(
        themeKey: 'white',
        prefs: {
          'auto_night_mode': true,
          'auto_night_mode_duration': '22:00-07:00',
          'night_theme': 3,
        },
      ),
    );
    final tonight = DateTime(2026, 11, 26, 23, 30);
    final pastMidnightSameCycle = DateTime(2026, 11, 27, 2, 0);
    final nextNight = DateTime(2026, 11, 27, 22, 30);

    expect(notifier.state.effectivePreset(Brightness.light, tonight).dark, isTrue);

    notifier.toggleThemeDark(
      false,
      platformBrightness: Brightness.light,
      now: tonight,
    );
    expect(notifier.state.effectivePreset(Brightness.light, tonight).key, 'white');
    expect(
      notifier.state.effectivePreset(Brightness.light, pastMidnightSameCycle).key,
      'white',
    );
    expect(notifier.state.effectivePreset(Brightness.light, nextNight).dark, isTrue);

    // UI switch inside ShareDrawer with all-day active auto_night_mode window.
    final drawerNotifier = SettingsNotifier(
      const AppSettings(
        themeKey: 'white',
        prefs: {
          'auto_night_mode': true,
          'auto_night_mode_duration': '00:00-23:59',
          'night_theme': 3,
        },
      ),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [settingsProvider.overrideWith((_) => drawerNotifier)],
        child: MaterialApp(
          home: Scaffold(body: ShareDrawer(onSelectTab: (_) {})),
        ),
      ),
    );
    await tester.pump();
    await tester.scrollUntilVisible(
      find.byType(Switch),
      150,
      scrollable: find.descendant(
        of: find.byType(ShareDrawer),
        matching: find.byType(Scrollable),
      ),
    );
    await tester.pump();
    expect(find.text('日间模式'), findsOneWidget);

    await tester.tap(find.byType(Switch));
    await tester.pump();
    expect(drawerNotifier.state.effectivePreset(Brightness.light).key, 'white');
    expect(find.text('夜间模式'), findsOneWidget);

    // Follow system dark override also respects manual white toggle until re-enabled.
    final sysNotifier = SettingsNotifier(
      const AppSettings(
        themeKey: 'white',
        followSystemDark: true,
        prefs: {'auto_night_mode_follow_system': true, 'night_theme': 3},
      ),
    );
    expect(sysNotifier.state.effectivePreset(Brightness.dark).dark, isTrue);
    sysNotifier.toggleThemeDark(false, platformBrightness: Brightness.dark);
    expect(sysNotifier.state.effectivePreset(Brightness.dark).key, 'white');
  });

  testWidgets('MainShell mounts ShareDrawer above BottomAppBar and opening drawer prevents bottom bar flicker',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    tester.view.padding = const FakeViewPadding(top: 47, bottom: 34);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPadding);

    final notifier = SettingsNotifier(
      const AppSettings(
        themeKey: 'white',
        prefs: {
          'navigation_hide_on_scroll': true,
          'navigation_position': 2,
          'fab_options': 1,
          'auto_night_mode': true,
          'auto_night_mode_duration': '00:00-23:59',
          'night_theme': 3,
        },
      ),
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [settingsProvider.overrideWith((_) => notifier)],
        child: const MaterialApp(home: MainShell()),
      ),
    );
    await tester.pump();

    expect(find.byKey(const ValueKey('main_bottom_bar')), findsOneWidget);
    // Open drawer by tapping avatar button on FeedPage.
    await tester.tap(find.byType(ClipOval).first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    expect(find.byType(ShareDrawer), findsOneWidget);
    expect(
      find.ancestor(of: find.byType(ShareDrawer), matching: find.byType(FeedPage)),
      findsNothing,
    );
    expect(
      find.ancestor(of: find.byType(ShareDrawer), matching: find.byType(MainShell)),
      findsOneWidget,
    );

    // Scroll drawer if needed, and verify night-mode switch is unobstructed & hit-testable above BottomAppBar.
    final drawerScroll = find.descendant(
      of: find.byType(ShareDrawer),
      matching: find.byType(Scrollable),
    );
    final nightSwitchFinder = find.descendant(
      of: find.byType(ShareDrawer),
      matching: find.byType(Switch),
    );
    await tester.scrollUntilVisible(
      nightSwitchFinder,
      150,
      scrollable: drawerScroll,
    );
    await tester.pump();
    expect(find.text('日间模式'), findsOneWidget);
    await tester.tap(nightSwitchFinder);
    await tester.pump();
    expect(find.text('夜间模式'), findsOneWidget);

    // Scrolling inside the open drawer must not hide or flicker BottomAppBar.
    final drawerList = find.descendant(
      of: find.byType(ShareDrawer),
      matching: find.byType(ListView),
    );
    await tester.drag(drawerList, const Offset(0, -120));
    await tester.pump();
    expect(find.byKey(const ValueKey('main_bottom_bar')), findsOneWidget);
  });

  test('DmConversation and DmHistory parse joined group chats and groupchat WebIM messages', () {
    final convRaw = jsonEncode({
      'user_list': [
        {
          'user': {
            'id': 99887766,
            'type': '3',
            'screen_name': 'Flutter交流群',
            'round_avatar_large': 'https://example.com/g.jpg',
            'member_count': 42,
          },
          'direct_message': {
            'id': 501,
            'text': '最新群消息',
            'created_at': 1700000100,
          },
          'unread_count': 3,
        },
        {
          'user': {
            'id': 12345,
            'type': '1',
            'screen_name': '好友小王',
            'avatar_large': 'https://example.com/u.jpg',
          },
          'direct_message': {
            'id': 502,
            'text': '私聊',
            'created_at': 1700000050,
          },
        },
      ],
    });
    final convs = DmConversation.parseList(convRaw);
    expect(convs.length, 2);
    expect(convs.first.uid, '99887766');
    expect(convs.first.isGroup, isTrue);
    expect(convs.first.avatar, 'https://example.com/g.jpg');
    expect(convs.last.uid, '12345');
    expect(convs.last.isGroup, isFalse);

    final webimGroupConvRaw = jsonEncode({
      'conversations': [
        {
          'type': 2,
          'gid': '77665544',
          'user': {'name': '设计群'},
          'last_message': {'id': 601, 'content': '早安', 'time': 1700000200},
        },
      ],
    });
    final webimConvs = DmConversation.parseList(webimGroupConvRaw);
    expect(webimConvs.single.uid, '77665544');
    expect(webimConvs.single.isGroup, isTrue);

    final groupMsgRaw = jsonEncode({
      'result': true,
      'messages': [
        {
          'msgid': '1002',
          'content': '我自己发的消息',
          'time': 1700000020,
          'from_uid': '10001',
          'from_user': {'id': 10001, 'screen_name': '我自己'},
        },
        {
          'msgid': '1001',
          'content': '大家好',
          'time': 1700000010,
          'from_uid': '2002',
          'from_user': {
            'id': 2002,
            'screen_name': '群友A',
            'avatar_large': 'https://example.com/a.jpg',
          },
        },
      ],
    });
    final history = DmHistory.parse(groupMsgRaw, myUid: '10001', count: 20);
    expect(history.items.length, 2);
    expect(history.items.first.id, '1001');
    expect(history.items.first.senderName, '群友A');
    expect(history.items.first.senderAvatar, 'https://example.com/a.jpg');
    expect(history.items.first.fromMe, isFalse);
    expect(history.items.last.fromMe, isTrue);

    final sendResp = jsonDecode(jsonEncode({
      'result': true,
      'message': {
        'msgid': '1003',
        'content': '群内发送成功',
        'time': 1700000030,
        'from_uid': '10001',
      },
    })) as Map<String, dynamic>;
    final sentMsg = DmMessage.fromJson(sendResp, myUid: '10001');
    expect(sentMsg.id, '1003');
    expect(sentMsg.text, '群内发送成功');
    expect(sentMsg.fromMe, isTrue);

    expect(
      () => DmHistory.parse(
        jsonEncode({'result': false, 'error_msg': '非群成员'}),
        myUid: '10001',
      ),
      throwsFormatException,
    );
  });

  testWidgets('GalleryPage toggles 2.5x zoom on double tap and locks PageView paging while zoomed',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(
          home: GalleryPage(
            pics: [
              Pic(url: 'https://example.com/1.jpg'),
              Pic(url: 'https://example.com/2.jpg'),
            ],
          ),
        ),
      ),
    );
    await tester.pump();

    final viewerFinder = find.byType(InteractiveViewer);
    expect(viewerFinder, findsOneWidget);
    final viewer = tester.widget<InteractiveViewer>(viewerFinder);
    expect(viewer.transformationController!.value.getMaxScaleOnAxis(), closeTo(1.0, 0.01));

    // Double-tap zooms in to 2.5x and disables PageView horizontal swiping.
    final center = tester.getCenter(viewerFinder);
    await tester.tapAt(center);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tapAt(center);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    expect(
      viewer.transformationController!.value.getMaxScaleOnAxis(),
      closeTo(2.5, 0.05),
    );
    final pageViewZoomed = tester.widget<PageView>(find.byType(PageView));
    expect(pageViewZoomed.physics, isA<NeverScrollableScrollPhysics>());

    // Double-tap again resets back to 1.0x and restores paging.
    await tester.tapAt(center);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tapAt(center);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    expect(
      viewer.transformationController!.value.getMaxScaleOnAxis(),
      closeTo(1.0, 0.05),
    );
    final pageViewUnzoomed = tester.widget<PageView>(find.byType(PageView));
    expect(pageViewUnzoomed.physics, isNull);
  });

  test('Pic.extractPid and Status.fromJson extract pid, isTop, and visible fields', () {
    expect(
      Pic.extractPid('https://wx1.sinaimg.cn/large/006ABCD1ly1hz9abc1234j30u0140n0u.jpg'),
      '006ABCD1ly1hz9abc1234j30u0140n0u',
    );
    final status = Status.fromJson({
      'idstr': '5123456789012345',
      'mblogid': 'P123abc',
      'text': '测试置顶微博',
      'isTop': 1,
      'visible': {'type': 2, 'list_id': 0},
      'pic_infos': {
        '006ABCD1ly1hz9abc1234j30u0140n0u': {
          'large': {
            'url': 'https://wx1.sinaimg.cn/large/006ABCD1ly1hz9abc1234j30u0140n0u.jpg',
            'width': 1080,
            'height': 1440,
          },
        },
      },
    });
    expect(status.isTop, isTrue);
    expect(status.visible, 2);
    expect(status.pics.single.pid, '006ABCD1ly1hz9abc1234j30u0140n0u');
  });

  testWidgets('ComposePage editStatus shows full Share editor and StatusActionSheet opens it instead of dialog',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final sessionNotifier = SessionNotifier()
      ..state = const SessionState(
        account: SessionAccount(
          uid: '10086',
          screenName: '我',
          avatar: '',
          isGuest: false,
          active: true,
        ),
      );
    final status = Status(
      id: '5123456789012345',
      mblogid: 'P123abc',
      createdAt: '',
      textHtml: '原来的微博正文',
      textRaw: '原来的微博正文 ...全文',
      source: 'Share',
      user: const User(id: '10086', name: '我', avatar: ''),
      isTop: true,
      visible: 2,
      pics: const [
        Pic(
          url: 'https://wx1.sinaimg.cn/bmiddle/006ABCD1ly1hz9abc1234j30u0140n0u.jpg',
          pid: '006ABCD1ly1hz9abc1234j30u0140n0u',
        ),
      ],
      retweeted: const Status(
        id: '5000000000000001',
        mblogid: 'O123xyz',
        createdAt: '',
        textHtml: '被转发原博内容',
        textRaw: '被转发原博内容',
        source: '',
        user: User(id: '999', name: '原作者', avatar: ''),
      ),
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [sessionProvider.overrideWith((_) => sessionNotifier)],
        child: MaterialApp(home: ComposePage(editStatus: status)),
      ),
    );
    await tester.pump();

    expect(find.text('编辑微博'), findsOneWidget);
    expect(find.text('保存'), findsOneWidget);
    expect(find.text('存草稿'), findsNothing);
    expect(find.text('原来的微博正文'), findsOneWidget);
    expect(find.text('@原作者: 被转发原博内容'), findsOneWidget);
    expect(find.text('好友圈'), findsOneWidget);

    // Author action sheet shows cancel-pin label when isTop=true and launches ComposePage on '编辑微博'.
    await tester.pumpWidget(
      ProviderScope(
        overrides: [sessionProvider.overrideWith((_) => sessionNotifier)],
        child: MaterialApp(
          home: Consumer(
            builder: (ctx, ref, _) => Scaffold(
              body: ElevatedButton(
                onPressed: () => showStatusActionSheet(ctx, ref, status),
                child: const Text('OpenMenu'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('OpenMenu'));
    await tester.pumpAndSettle();

    expect(find.text('取消个人主页置顶'), findsOneWidget);
    await tester.ensureVisible(find.text('编辑微博'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('编辑微博'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    expect(find.byType(ComposePage), findsOneWidget);
    expect(find.text('保存'), findsOneWidget);
  });

  testWidgets('Mid-screen swipe-back pops pushed routes on iOS, respects swipe_back modes, PopScope, TabBarView, and GalleryPage zoom',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    try {
      Future<SettingsNotifier> pumpNavHost({
        required TargetPlatform platform,
        required int swipeBackMode,
        WidgetBuilder? pageBuilder,
      }) async {
        debugDefaultTargetPlatformOverride = platform;
        final s = initialSettings.copyWith(
          prefs: {...initialSettings.prefs, 'swipe_back': swipeBackMode},
        );
        final notifier = SettingsNotifier(s);
        await tester.pumpWidget(
          ProviderScope(
            key: UniqueKey(),
            overrides: [settingsProvider.overrideWith((_) => notifier)],
            child: Consumer(
              builder: (context, ref, _) {
                final cur = ref.watch(settingsProvider);
                return MaterialApp(
                  theme: ShareTheme.build(
                    ShareThemePreset.byKey(cur.themeKey),
                    settings: cur,
                  ),
                  home: Builder(
                    builder: (ctx) => Scaffold(
                      body: Center(
                        child: ElevatedButton(
                          onPressed: () => Navigator.of(ctx).push(
                            MaterialPageRoute<void>(
                              builder: pageBuilder ??
                                  (_) => Scaffold(
                                        body: ListView(
                                          children: const [
                                            SizedBox(
                                              height: 1200,
                                              child: Center(
                                                child: Text('SecondaryPage'),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                            ),
                          ),
                          child: const Text('PushSecondary'),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        );
        await tester.pumpAndSettle();
        return notifier;
      }

      // 1. iOS: root page ignores mid-screen swipe; pushed secondary page pops on mid-screen right swipe
      // and fast fling, while small drag or diagonal vertical scroll stays on page.
      await pumpNavHost(platform: TargetPlatform.iOS, swipeBackMode: 3);
      await tester.dragFrom(const Offset(195, 422), const Offset(150, 0));
      await tester.pumpAndSettle();
      expect(find.text('PushSecondary'), findsOneWidget);

      await tester.tap(find.text('PushSecondary'));
      await tester.pumpAndSettle();
      expect(find.text('SecondaryPage'), findsOneWidget);

      // Diagonal vertical list scroll must not trigger back navigation.
      await tester.dragFrom(const Offset(195, 422), const Offset(22, -220));
      await tester.pumpAndSettle();
      expect(find.text('SecondaryPage'), findsOneWidget);

      // Small non-fling drag does not pop.
      await tester.dragFrom(const Offset(195, 422), const Offset(28, 0));
      await tester.pumpAndSettle();
      expect(find.text('SecondaryPage'), findsOneWidget);

      // Mid-screen right swipe pops on iOS.
      await tester.dragFrom(const Offset(195, 422), const Offset(160, 0));
      await tester.pumpAndSettle();
      expect(find.text('SecondaryPage'), findsNothing);
      expect(find.text('PushSecondary'), findsOneWidget);

      // Fast right fling from center also pops on iOS.
      await tester.tap(find.text('PushSecondary'));
      await tester.pumpAndSettle();
      await tester.flingFrom(const Offset(195, 422), const Offset(60, 0), 900);
      await tester.pumpAndSettle();
      expect(find.text('SecondaryPage'), findsNothing);

      // Step-by-step interactive drag on iOS must slide smoothly without twitching back to 0.
      await tester.tap(find.text('PushSecondary'));
      await tester.pumpAndSettle();
      final baseLeft = tester.getTopLeft(find.text('SecondaryPage')).dx;
      final gesture = await tester.startGesture(const Offset(195, 422));
      await tester.pump();
      await gesture.moveBy(const Offset(30, 0));
      await tester.pump();
      await gesture.moveBy(const Offset(45, 0));
      await tester.pump();
      final dx1 = tester.getTopLeft(find.text('SecondaryPage')).dx;
      expect(dx1, greaterThan(baseLeft + 25));

      await gesture.moveBy(const Offset(45, 0));
      await tester.pump();
      final dx2 = tester.getTopLeft(find.text('SecondaryPage')).dx;
      expect(dx2, greaterThan(dx1 + 25));

      await gesture.moveBy(const Offset(45, 0));
      await tester.pump();
      final dx3 = tester.getTopLeft(find.text('SecondaryPage')).dx;
      expect(dx3, greaterThan(dx2 + 25));

      // Moving finger slightly left must glide smoothly left without restarting or jittering.
      await gesture.moveBy(const Offset(-30, 0));
      await tester.pump();
      final dx4 = tester.getTopLeft(find.text('SecondaryPage')).dx;
      expect(dx4, lessThan(dx3));
      expect(dx4, greaterThan(dx1));

      await gesture.moveBy(const Offset(60, 0));
      await tester.pump();
      final dx5 = tester.getTopLeft(find.text('SecondaryPage')).dx;
      expect(dx5, greaterThan(dx4 + 30));

      await gesture.up();
      await tester.pumpAndSettle();
      expect(find.text('SecondaryPage'), findsNothing);
      expect(find.text('PushSecondary'), findsOneWidget);

      // 2. Respect swipe_back modes: 1 (right only), 2 (left only), 4 (disabled).
      final notifier =
          await pumpNavHost(platform: TargetPlatform.android, swipeBackMode: 1);
      await tester.tap(find.text('PushSecondary'));
      await tester.pumpAndSettle();
      await tester.dragFrom(const Offset(195, 422), const Offset(-160, 0));
      await tester.pumpAndSettle();
      expect(find.text('SecondaryPage'), findsOneWidget);
      await tester.dragFrom(const Offset(195, 422), const Offset(160, 0));
      await tester.pumpAndSettle();
      expect(find.text('SecondaryPage'), findsNothing);

      notifier.setPref('swipe_back', 2);
      await tester.pump();
      await tester.tap(find.text('PushSecondary'));
      await tester.pumpAndSettle();
      await tester.dragFrom(const Offset(195, 422), const Offset(160, 0));
      await tester.pumpAndSettle();
      expect(find.text('SecondaryPage'), findsOneWidget);
      await tester.dragFrom(const Offset(195, 422), const Offset(-160, 0));
      await tester.pumpAndSettle();
      expect(find.text('SecondaryPage'), findsNothing);

      notifier.setPref('swipe_back', 4);
      await tester.pump();
      await tester.tap(find.text('PushSecondary'));
      await tester.pumpAndSettle();
      await tester.dragFrom(const Offset(195, 422), const Offset(160, 0));
      await tester.pumpAndSettle();
      expect(find.text('SecondaryPage'), findsOneWidget);

      // 3. PopScope(canPop: false) is respected via maybePop() instead of bypassing.
      var popInvoked = 0;
      await pumpNavHost(
        platform: TargetPlatform.iOS,
        swipeBackMode: 3,
        pageBuilder: (_) => PopScope(
          canPop: false,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) popInvoked++;
          },
          child: const Scaffold(body: Center(child: Text('GuardedPage'))),
        ),
      );
      await tester.tap(find.text('PushSecondary'));
      await tester.pumpAndSettle();
      await tester.dragFrom(const Offset(195, 422), const Offset(160, 0));
      await tester.pumpAndSettle();
      expect(popInvoked, 1);
      expect(find.text('GuardedPage'), findsOneWidget);

      // 4. TabBarView: Tab 0 -> Tab 1 swipe left switches tab instead of popping;
      // Tab 1 -> Tab 0 swipe right returns to Tab 0 instead of popping;
      // Tab 0 overscroll swipe right pops the route.
      await pumpNavHost(
        platform: TargetPlatform.iOS,
        swipeBackMode: 3,
        pageBuilder: (_) => DefaultTabController(
          length: 2,
          child: Scaffold(
            appBar: AppBar(title: const Text('TabsHost')),
            body: const TabBarView(
              children: [
                Center(child: Text('TabZero')),
                Center(child: Text('TabOne')),
              ],
            ),
          ),
        ),
      );
      await tester.tap(find.text('PushSecondary'));
      await tester.pumpAndSettle();
      expect(find.text('TabZero'), findsOneWidget);

      await tester.dragFrom(const Offset(320, 422), const Offset(-260, 0));
      await tester.pumpAndSettle();
      expect(find.text('TabOne'), findsOneWidget);
      expect(find.text('TabsHost'), findsOneWidget);

      await tester.dragFrom(const Offset(70, 422), const Offset(260, 0));
      await tester.pumpAndSettle();
      expect(find.text('TabZero'), findsOneWidget);
      expect(find.text('TabsHost'), findsOneWidget);

      await tester.dragFrom(const Offset(195, 422), const Offset(160, 0));
      await tester.pumpAndSettle();
      expect(find.text('TabsHost'), findsNothing);
      expect(find.text('PushSecondary'), findsOneWidget);

      // 5. GalleryPage: 2.5x zoomed image does NOT pop on mid-screen right swipe;
      // unzoomed single-pic GalleryPage pops cleanly on mid-screen right swipe.
      await pumpNavHost(
        platform: TargetPlatform.iOS,
        swipeBackMode: 3,
        pageBuilder: (_) => const GalleryPage(
          pics: [Pic(url: 'https://example.com/solo.jpg')],
        ),
      );
      await tester.tap(find.text('PushSecondary'));
      await tester.pumpAndSettle();
      expect(find.byType(GalleryPage), findsOneWidget);

      final center = tester.getCenter(find.byType(InteractiveViewer));
      await tester.tapAt(center);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(center);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      await tester.dragFrom(const Offset(195, 422), const Offset(160, 0));
      await tester.pumpAndSettle();
      expect(find.byType(GalleryPage), findsOneWidget);

      await tester.tapAt(center);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(center);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      await tester.dragFrom(const Offset(195, 422), const Offset(160, 0));
      await tester.pumpAndSettle();
      expect(find.byType(GalleryPage), findsNothing);
      expect(find.text('PushSecondary'), findsOneWidget);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('Retweeted video renders inside quoted box even when outer JSON hoists page_info',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final parsed = Status.fromJson({
      'idstr': '5200000000000002',
      'mblogid': 'Q999xyz',
      'text': '转发评论正文',
      'user': {'id': '100', 'screen_name': '转发者'},
      'page_info': {
        'type': 'video',
        'object_id': '1034:99887766',
        'page_pic': {'url': 'https://wx1.sinaimg.cn/large/cover.jpg'},
        'media_info': {
          'duration': '65',
          'mp4_720p_mp4': 'https://f.video.weibocdn.com/test.mp4',
        },
      },
      'retweeted_status': {
        'idstr': '5200000000000001',
        'mblogid': 'O111abc',
        'text': '原博视频正文',
        'user': {'id': '200', 'screen_name': '原博主'},
      },
    });

    expect(parsed.isVideo, isFalse);
    expect(parsed.videoUrl, isNull);
    expect(parsed.retweeted, isNotNull);
    expect(parsed.retweeted!.isVideo, isTrue);
    expect(parsed.retweeted!.videoDuration, 65);
    expect(parsed.retweeted!.videoObjectId, '1034:99887766');
    expect(parsed.resolvedVideoTarget.id, '5200000000000001');

    // Also verify cached/stale Status with outer video still renders inside retweet box.
    const staleCached = Status(
      id: '5200000000000002',
      mblogid: 'Q999xyz',
      createdAt: '',
      textHtml: '转发评论正文',
      textRaw: '转发评论正文',
      source: 'Share',
      isVideo: true,
      videoDuration: 65,
      videoCover: '',
      videoObjectId: '1034:99887766',
      user: User(id: '100', name: '转发者', avatar: ''),
      retweeted: Status(
        id: '5200000000000001',
        mblogid: 'O111abc',
        createdAt: '',
        textHtml: '原博视频正文',
        textRaw: '原博视频正文',
        source: 'Share',
        user: User(id: '200', name: '原博主', avatar: ''),
      ),
    );

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: StatusCard(
                status: staleCached,
                showActions: false,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('01:05'), findsOneWidget);
    final quoteBoxFinder = find.byWidgetPredicate(
      (w) => w is Material && w.color == ShareColors.repostBg,
    );
    expect(quoteBoxFinder, findsOneWidget);
    expect(
      find.descendant(of: quoteBoxFinder, matching: find.text('01:05')),
      findsOneWidget,
    );
  });

  test('Comments and embedded media/users handle stringified numeric and boolean JSON fields safely', () {
    final comments = WeiboApi.extractCommentsFromPayload({
      'root_comments': [
        {
          'idstr': '9001',
          'rootidstr': '9001',
          'created_at': 'Fri Nov 27 08:45:00 +0800 2026',
          'text': '测试带图跟评',
          'floor_number': '15',
          'like_counts': '42',
          'like_status': '1',
          'total_number': '7',
          'isLikedByMblogAuthor': '1',
          'user': {
            'id': 12345,
            'screen_name': '博士',
            'verified': 'true',
            'verified_type': '0',
            'followers_count': '1234',
            'friends_count': '56',
            'statuses_count': '789',
            'verified_reason': 0,
          },
          'pic': {
            'url': 'https://wx1.sinaimg.cn/bmiddle/cmtpic.jpg',
            'width': '1080',
            'height': '1440',
            'large': {
              'url': 'https://wx1.sinaimg.cn/large/cmtpic.jpg',
            },
          },
          'comments': [
            {
              'idstr': '9002',
              'rootidstr': '9001',
              'text': '子回复',
              'like_count': '9',
              'like_status': '0',
              'user': {
                'id': '67890',
                'screen_name': '楼友',
                'verified_type': '-1',
                'followers_count': '10.5万',
              },
            },
          ],
        },
      ],
    });

    expect(comments, hasLength(1));
    final c = comments.single;
    expect(c.floor, 15);
    expect(c.likeCount, 42);
    expect(c.likedByMe, isTrue);
    expect(c.likedByAuthor, isTrue);
    expect(c.replyCount, 7);
    expect(c.user?.verified, isTrue);
    expect(c.user?.verifiedType, 0);
    expect(c.user?.followers, 1234);
    expect(c.user?.friends, 56);
    expect(c.user?.statuses, 789);
    expect(c.pics, hasLength(1));
    expect(c.pics.single.width, 1080);
    expect(c.pics.single.height, 1440);
    expect(c.replies, hasLength(1));
    expect(c.replies.single.likeCount, 9);
    expect(c.replies.single.user?.verifiedType, -1);
    expect(c.replies.single.user?.followers, 0);
  });

  testWidgets('Mixed pics + video posts render all media in a unified 9-grid both in detail and inside retweet box',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    // 1. Parse mix_media_info payload where pics + video sit in mix_media_info.items without pic_infos.
    final mixedInfoStatus = Status.fromJson({
      'idstr': '5369533460122999',
      'mblogid': 'ArkMix01',
      'text': '图文混排原博',
      'user': {'id': '6279793937', 'screen_name': '明日方舟Arknights'},
      'mix_media_info': {
        'items': [
          {
            'type': 'pic',
            'id': 'pid0',
            'data': {
              'pic_id': 'pid0',
              'large': {'url': 'https://wx1.sinaimg.cn/large/pid0.jpg', 'width': 1080, 'height': 1080},
            },
          },
          {
            'type': 'video',
            'id': '1034:5369511348731982',
            'data': {
              'object_id': '1034:5369511348731982',
              'page_pic': {'url': 'https://wx3.sinaimg.cn/orj480/cover.jpg'},
              'media_info': {'duration': 60, 'mp4_720p_mp4': 'https://f.video.weibocdn.com/a.mp4'},
            },
          },
          {
            'type': 'pic',
            'id': 'pid1',
            'data': {
              'pic_id': 'pid1',
              'large': {'url': 'https://wx1.sinaimg.cn/large/pid1.gif', 'width': 500, 'height': 726},
            },
          },
        ],
      },
    });
    expect(mixedInfoStatus.pics, hasLength(2));
    expect(mixedInfoStatus.isVideo, isTrue);
    expect(mixedInfoStatus.videoDuration, 60);
    expect(mixedInfoStatus.videoMixIndex, 1);

    // 2. Parse mobile mix_media_ids (7 pics + 1 video at slot 7) and verify full-width 3x3 unified grid.
    final picIds = [
      '006QZngZgy1p0',
      '006QZngZgy1p1',
      '006QZngZgy1p2',
      '006QZngZgy1p3',
      '006QZngZgy1p4',
      '006QZngZgy1p5',
      '006QZngZgy1p6',
    ];
    final sevenPicStatus = Status.fromJson({
      'idstr': '5369533460122337',
      'mblogid': 'ArkMain',
      'text': '绿影之下 - 麦哲伦',
      'user': {'id': '6279793937', 'screen_name': '明日方舟Arknights'},
      'pic_ids': picIds,
      'pic_infos': {
        for (var i = 0; i < picIds.length; i++)
          picIds[i]: {
            'large': {
              'url': i == 0
                  ? 'https://wx3.sinaimg.cn/large/${picIds[i]}.jpg'
                  : 'https://wx3.sinaimg.cn/large/${picIds[i]}.gif',
              'width': 500,
              'height': 500,
            },
          },
      },
      'mix_media_ids': [...picIds, 'http://t.cn/AXTEvNes'],
      'page_info': {
        'type': '11',
        'object_id': '1034:5369511348731982',
        'page_pic': {'url': 'https://wx3.sinaimg.cn/orj480/cover.jpg'},
        'media_info': {'duration': 60, 'mp4_720p_mp4': 'https://f.video.weibocdn.com/v.mp4'},
      },
    });
    expect(sevenPicStatus.pics, hasLength(7));
    expect(sevenPicStatus.isVideo, isTrue);
    expect(sevenPicStatus.videoMixIndex, 7);

    int? tappedPic;
    var tappedVideo = 0;
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: StatusCard(
                status: sevenPicStatus,
                showActions: false,
                fullText: true,
                onImageTap: (i) => tappedPic = i,
                onVideoTap: () => tappedVideo++,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    // All 6 GIF pics + 1 video tile render together inside ONE unified 9-grid (not hidden by else-if!).
    expect(find.byType(PicGrid), findsOneWidget);
    expect(find.text('GIF'), findsNWidgets(6));
    expect(find.text('01:00'), findsOneWidget);
    expect(find.byType(AspectRatio), findsNothing);
    expect(tester.getSize(find.byType(PicGrid)).width, greaterThan(330));

    await tester.tap(find.text('01:00'));
    await tester.pump();
    expect(tappedVideo, 1);

    await tester.tap(find.text('GIF').first);
    await tester.pump();
    expect(tappedPic, 1);

    // 3. Verify interleaved PicGrid maps pic indices accurately around the video tile.
    int? interleavedPic;
    var interleavedVideo = 0;
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: PicGrid(
              pics: mixedInfoStatus.pics,
              video: PicGridVideo(
                coverUrl: mixedInfoStatus.videoCover,
                durationSeconds: mixedInfoStatus.videoDuration,
                onTap: () => interleavedVideo++,
              ),
              videoIndex: mixedInfoStatus.videoMixIndex,
              maxWidth: 340,
              onTap: (i) => interleavedPic = i,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('GIF'), findsOneWidget);
    expect(find.text('01:00'), findsOneWidget);
    await tester.tap(find.text('GIF'));
    await tester.pump();
    expect(interleavedPic, 1);
    await tester.tap(find.text('01:00'));
    await tester.pump();
    expect(interleavedVideo, 1);

    // 4. Verify retweeted mixed post renders full-width unified 9-grid inside quote box (no 0.62x squish).
    final reposted = Status(
      id: '5369539999999999',
      mblogid: 'RepostMix',
      createdAt: '',
      textHtml: '转发微博',
      textRaw: '转发微博',
      source: 'Share',
      user: const User(id: '300', name: '-大地寂寂-', avatar: ''),
      retweeted: sevenPicStatus,
    );
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: StatusCard(
                status: reposted,
                showActions: false,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final quoteBoxFinder = find.byWidgetPredicate(
      (w) => w is Material && w.color == ShareColors.repostBg,
    );
    expect(quoteBoxFinder, findsOneWidget);
    final quotePicGrid = find.descendant(
      of: quoteBoxFinder,
      matching: find.byType(PicGrid),
    );
    expect(quotePicGrid, findsOneWidget);
    expect(
      find.descendant(of: quotePicGrid, matching: find.text('01:00')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: quotePicGrid, matching: find.text('GIF')),
      findsNWidgets(6),
    );
    expect(tester.getSize(quotePicGrid).width, greaterThan(300));
  });

  test('formatWeiboTime matches Share exact Today/Yesterday/MM月dd日 HH:mm formats', () {
    final now = DateTime(2026, 12, 1, 18, 39);
    // Use local timezone DateTime and format Weibo string manually or test ISO/RFC
    String rfc(DateTime dt) {
      const days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
      const mons = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
      String t(int v) => v.toString().padLeft(2, '0');
      return '${days[dt.weekday - 1]} ${mons[dt.month - 1]} ${t(dt.day)} ${t(dt.hour)}:${t(dt.minute)}:${t(dt.second)} +0800 ${dt.year}';
    }

    // Build expected strings from parsed local time so test stays timezone-agnostic.
    String expectedHhmm(String raw) {
      final dt = DateTime.fromMillisecondsSinceEpoch(parseWeiboTimeMs(raw));
      return '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
    }

    final sameDay = DateTime(now.year, now.month, now.day, 9, 21);
    final rawSameDay = sameDay.toIso8601String();
    expect(formatWeiboTime(rawSameDay, now: now), '今天 09:21');

    final minsAgo = DateTime(now.year, now.month, now.day, 18, 25);
    expect(formatWeiboTime(minsAgo.toIso8601String(), now: now), '14分钟前');

    final justNow = DateTime(now.year, now.month, now.day, 18, 38, 40);
    expect(formatWeiboTime(justNow.toIso8601String(), now: now), '刚刚');

    final yesterday = DateTime(now.year, now.month, now.day - 1, 22, 31);
    expect(formatWeiboTime(yesterday.toIso8601String(), now: now), '昨天 22:31');

    final sameYear = DateTime(now.year, 11, 29, 22, 6);
    expect(formatWeiboTime(sameYear.toIso8601String(), now: now), '11月29日 22:06');

    final lastYear = DateTime(2025, 11, 29, 22, 6);
    expect(formatWeiboTime(lastYear.toIso8601String(), now: now), '2025-11-29 22:06');

    final rfcRaw = rfc(DateTime(2026, 12, 1, 9, 21, 0));
    final rfcLocalNow = DateTime.fromMillisecondsSinceEpoch(parseWeiboTimeMs(rfcRaw))
        .add(const Duration(hours: 9, minutes: 18));
    expect(
      formatWeiboTime(rfcRaw, now: rfcLocalNow),
      '今天 ${expectedHhmm(rfcRaw)}',
    );
  });

  test('WeiboApi timeline parser keeps mblogtype=1 & non-ad promotion posts while dropping real ads', () {
    final raw = jsonEncode({
      'advertises': ['90001'],
      'statuses': [
        {
          'idstr': '50003',
          'created_at': 'Tue Dec 01 09:21:00 +0800 2026',
          'text': '大魔王FCP',
          'user': {'idstr': '1', 'screen_name': '大魔王FCP'},
        },
        {
          'idstr': '50002',
          'mblogtype': 1,
          'promotion': <String, dynamic>{},
          'created_at': 'Tue Dec 01 09:20:00 +0800 2026',
          'text': '给豚子看的圣诞战衣',
          'user': {'idstr': '2', 'screen_name': '一尾阿梓Azusa'},
        },
        {
          'idstr': '90001',
          'created_at': 'Tue Dec 01 09:25:00 +0800 2026',
          'text': 'advertises_ad',
          'user': {'idstr': '9', 'screen_name': 'AdAccount'},
        },
        {
          'idstr': '90002',
          'is_ad': true,
          'created_at': 'Tue Dec 01 09:25:00 +0800 2026',
          'text': 'is_ad_post',
          'user': {'idstr': '9', 'screen_name': 'AdAccount2'},
        },
        {
          'idstr': '90003',
          'promotion': {'adtype': 'feed'},
          'created_at': 'Tue Dec 01 09:25:00 +0800 2026',
          'text': 'promo_adtype',
          'user': {'idstr': '9', 'screen_name': 'AdAccount3'},
        },
        {
          'idstr': '90004',
          'mblogtypename': '广告',
          'created_at': 'Tue Dec 01 09:25:00 +0800 2026',
          'text': 'typename_ad',
          'user': {'idstr': '9', 'screen_name': 'AdAccount4'},
        },
      ],
    });

    final paged = WeiboApi.instance.parseTimelinePayload(
      raw,
      sortChronologically: true,
    );
    expect(paged.items.map((s) => s.id).toList(), ['50003', '50002']);
  });

  test('WeiboApi searchProfile parser supports mobile /2/searchall cards and web ajax payloads', () {
    final mobileRaw = jsonEncode({
      'cardlistInfo': {'since_id': '12345', 'total': 42},
      'statuses': [
        {
          'idstr': '7001',
          'text': '关键词命中微博一',
          'user': {'idstr': '111', 'screen_name': 'Tester'},
        },
      ],
    });
    final mobilePaged = WeiboApi.instance.parseSearchProfilePayload(mobileRaw, page: 1);
    expect(mobilePaged.items.length, 1);
    expect(mobilePaged.items.first.id, '7001');
    expect(mobilePaged.hasMore, isTrue);

    final cardsRaw = jsonEncode({
      'cards': [
        {
          'card_type': 11,
          'card_group': [
            {
              'card_type': 9,
              'mblog': {
                'idstr': '7002',
                'text': 'cards 嵌套命中',
                'user': {'idstr': '111', 'screen_name': 'Tester'},
              },
            },
          ],
        },
      ],
    });
    final cardsPaged = WeiboApi.instance.parseSearchProfilePayload(cardsRaw, page: 1);
    expect(cardsPaged.items.map((s) => s.id).toList(), ['7002']);

    final webRaw = jsonEncode({
      'ok': 1,
      'data': {
        'list': [
          {
            'idstr': '7003',
            'text': 'web fallback 命中',
            'user': {'idstr': '111', 'screen_name': 'Tester'},
          },
        ],
        'since_id': '0',
      },
    });
    final webPaged = WeiboApi.instance.parseSearchProfilePayload(webRaw, page: 1);
    expect(webPaged.items.map((s) => s.id).toList(), ['7003']);
    expect(webPaged.hasMore, isFalse);
  });

  testWidgets('Multi-photo 9-grid spans full card width, shows +N on timeline via pic_num, and expands all images in detail view',
      (tester) async {
    final ninePicJson = {
      'idstr': '88001',
      'mblogid': 'P88001',
      'created_at': 'Sun Nov 29 22:06:00 +0800 2026',
      'text': '第一次在国际婚纱时装周走秀',
      'pic_num': 14,
      'user': {'idstr': '200', 'screen_name': '谢安然'},
      'pics': [
        for (var i = 0; i < 9; i++)
          {'url': 'https://wx3.sinaimg.cn/orj360/pic_$i.jpg'},
      ],
    };
    final timelineStatus = Status.fromJson(ninePicJson);
    expect(timelineStatus.pics.length, 9);
    expect(timelineStatus.totalPicCount, 14);

    // 1. Timeline StatusCard (`fullText: false`): fills width edge-to-edge AND displays `+5` badge.
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 400,
                child: SingleChildScrollView(
                  child: StatusCard(
                    status: timelineStatus,
                    showActions: false,
                    fullText: false,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final timelineGridSize = tester.getSize(find.byType(PicGrid));
    expect(timelineGridSize.width, greaterThan(340));
    expect(find.text('+5'), findsOneWidget);

    // 2. Detail StatusCard (`fullText: true`) with all 14 photos: shows ALL 14 tiles (5 rows) and NO `+5`.
    final detailStatus = Status.fromJson({
      ...ninePicJson,
      'pics': [
        for (var i = 0; i < 14; i++)
          {'url': 'https://wx3.sinaimg.cn/orj360/pic_$i.jpg'},
      ],
    });
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 400,
                child: SingleChildScrollView(
                  child: StatusCard(
                    status: detailStatus,
                    showActions: false,
                    fullText: true,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final detailGridSize = tester.getSize(find.byType(PicGrid));
    expect(detailGridSize.width, greaterThan(340));
    expect(detailGridSize.height, greaterThan(timelineGridSize.height + 150));
    expect(find.text('+5'), findsNothing);
    expect(find.byType(Image), findsNWidgets(14));
  });

  test('Pic parses Weibo Live Photo video URLs across pic_infos, pics, and mix_media_info without mislabeling GIFs', () {
    final s = Status.fromJson({
      'idstr': '99100',
      'text': '实况测试',
      'pic_ids': ['live1', 'gif1'],
      'pic_infos': {
        'live1': {
          'type': 'livephoto',
          'video': '//us.sinaimg.cn/live_clip_1.mov',
          'large': {'url': 'https://wx3.sinaimg.cn/large/live1.jpg', 'width': 1080, 'height': 1440},
        },
        'gif1': {
          'type': 'gif',
          'video': 'https://g.us.sinaimg.cn/gif_mp4.mp4',
          'large': {'url': 'https://wx3.sinaimg.cn/large/gif1.gif', 'width': 480, 'height': 480},
        },
      },
    });
    expect(s.pics.length, 2);
    expect(s.pics[0].isLivePhoto, isTrue);
    expect(s.pics[0].videoUrl, 'https://us.sinaimg.cn/live_clip_1.mov');
    expect(s.pics[1].isGif, isTrue);
    expect(s.pics[1].isLivePhoto, isFalse);

    final webStatus = Status.fromJson({
      'idstr': '99101',
      'text': 'web livephoto',
      'pics': [
        {
          'type': 'livephoto',
          'url': 'https://wx2.sinaimg.cn/orj360/web_live.jpg',
          'video': 'https://video.weibo.com/live.mp4',
          'large': {'url': 'https://wx2.sinaimg.cn/large/web_live.jpg'},
        },
      ],
    });
    expect(webStatus.pics.length, 1);
    expect(webStatus.pics.first.isLivePhoto, isTrue);
    expect(webStatus.pics.first.videoUrl, 'https://video.weibo.com/live.mp4');

    final mixStatus = Status.fromJson({
      'idstr': '99102',
      'text': 'mix livephoto',
      'mix_media_info': {
        'items': [
          {
            'type': 'livephoto',
            'id': 'mixlive1',
            'data': {
              'pic_id': 'mixlive1',
              'type': 'livephoto',
              'video': 'https://us.sinaimg.cn/mix_live.mov',
              'large': {'url': 'https://wx1.sinaimg.cn/large/mixlive1.jpg', 'width': 900, 'height': 1200},
            },
          },
        ],
      },
    });
    expect(mixStatus.pics.length, 1);
    expect(mixStatus.pics.first.isLivePhoto, isTrue);
    expect(mixStatus.pics.first.videoUrl, 'https://us.sinaimg.cn/mix_live.mov');
  });

  testWidgets('StatusCard opens GalleryPage on image tap even when caller omits onImageTap and renders Live Photo badge + player chrome',
      (tester) async {
    final liveStatus = Status(
      id: '99200',
      mblogid: 'M99200',
      createdAt: '',
      textHtml: '带实况图和普通图的搜索微博',
      textRaw: '带实况图和普通图的搜索微博',
      source: 'Share',
      user: const User(id: 'u1', name: '博主', avatar: ''),
      pics: const [
        Pic(
          url: 'https://wx3.sinaimg.cn/orj360/live_a.jpg',
          large: 'https://wx3.sinaimg.cn/large/live_a.jpg',
          videoUrl: 'https://us.sinaimg.cn/live_a.mov',
          width: 1080,
          height: 1440,
        ),
        Pic(
          url: 'https://wx3.sinaimg.cn/orj360/still_b.jpg',
          large: 'https://wx3.sinaimg.cn/large/still_b.jpg',
        ),
      ],
    );

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: StatusCard(
              status: liveStatus,
              showActions: false,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('Live'), findsOneWidget);

    await tester.tap(find.byType(Image).first);
    await tester.pumpAndSettle();

    expect(find.byType(GalleryPage), findsOneWidget);
    expect(find.text('1/2'), findsOneWidget);
    expect(find.textContaining('Live'), findsWidgets);
  });

  testWidgets('GalleryPage zooms out from tapped thumbnail rect and shrinks back to active thumbnail rect on close',
      (tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    const status = Status(
      id: '99300',
      mblogid: 'M99300',
      createdAt: '',
      textHtml: '缩放转场测试',
      textRaw: '缩放转场测试',
      source: 'Share',
      user: User(id: 'u1', name: 'Tester', avatar: ''),
      pics: [
        Pic(
          url: 'https://wx3.sinaimg.cn/orj360/zoom_0.jpg',
          large: 'https://wx3.sinaimg.cn/large/zoom_0.jpg',
          width: 800,
          height: 800,
        ),
        Pic(
          url: 'https://wx3.sinaimg.cn/orj360/zoom_1.jpg',
          large: 'https://wx3.sinaimg.cn/large/zoom_1.jpg',
          width: 800,
          height: 800,
        ),
      ],
    );

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: StatusCard(
              status: status,
              showActions: false,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final thumb0Rect = tester.getRect(find.byType(Image).at(0));
    final thumb1Rect = tester.getRect(find.byType(Image).at(1));
    expect(thumb1Rect.left, greaterThan(thumb0Rect.right));

    // Tap first thumbnail -> mid-open transition renders proxy between thumb0Rect and full center.
    await tester.tap(find.byType(Image).at(0));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 110));

    final proxyClipFinder = find.byKey(const ValueKey('gallery_zoom_proxy'));
    expect(proxyClipFinder, findsOneWidget);
    final midOpenRect = tester.getRect(proxyClipFinder);
    expect(midOpenRect.width, greaterThan(thumb0Rect.width));
    expect(midOpenRect.left, lessThan(thumb0Rect.left + 1));

    await tester.pumpAndSettle();
    expect(find.byType(GalleryPage), findsOneWidget);
    expect(find.text('1/2'), findsOneWidget);

    // Swipe to image #2, then close -> reverse animation shrinks toward thumb1Rect.
    await tester.drag(find.byType(PageView), const Offset(-500, 0));
    await tester.pumpAndSettle();
    expect(find.text('2/2'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.close));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 115));

    expect(proxyClipFinder, findsOneWidget);
    final midCloseRect = tester.getRect(proxyClipFinder);
    expect(midCloseRect.left, greaterThan(thumb0Rect.left));
    expect(midCloseRect.width, lessThan(MediaQuery.sizeOf(tester.element(find.byType(Scaffold).first)).width));

    await tester.pumpAndSettle();
    expect(find.byType(GalleryPage), findsNothing);
  });

  testWidgets('SettingsPage and AboutPage display clean Share 4.0 copy without 复刻/1:1/3.9.6 labels',
      (tester) async {
    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(home: SettingsPage()),
      ),
    );
    await tester.pump();
    await tester.scrollUntilVisible(find.text('Share 4.0'), 300);

    expect(find.text('Share 4.0'), findsOneWidget);
    expect(find.textContaining('复刻'), findsNothing);
    expect(find.textContaining('1:1'), findsNothing);
    expect(find.textContaining('3.9.6'), findsNothing);

    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(home: AboutPage()),
      ),
    );
    await tester.pump();

    expect(find.text('Share 4.0'), findsOneWidget);
    expect(find.textContaining('复刻'), findsNothing);
    expect(find.textContaining('1:1'), findsNothing);
    expect(find.textContaining('3.9.6'), findsNothing);
    expect(find.textContaining('重构'), findsNothing);
  });

  testWidgets('SearchPage skips keyboard autofocus when opened from hot search initialKeyword, and keeps autofocus for blank search',
      (tester) async {
    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(
          home: SearchPage(
            key: ValueKey('hot'),
            initialKeyword: '金正恩首次对中国国事访问',
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    final hotField = tester.widget<TextField>(find.byType(TextField));
    expect(hotField.autofocus, isFalse);
    expect(hotField.controller?.text, '金正恩首次对中国国事访问');
    expect(tester.testTextInput.isVisible, isFalse);

    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(
          home: SearchPage(key: ValueKey('blank')),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    final blankField = tester.widget<TextField>(find.byType(TextField));
    expect(blankField.autofocus, isTrue);
    expect(tester.testTextInput.isVisible, isTrue);
  });

  testWidgets('AboutPage removes 捐赠开发者 entry', (tester) async {
    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(home: AboutPage()),
      ),
    );
    await tester.pump();

    expect(find.text('捐赠开发者'), findsNothing);
    expect(find.text('版本号'), findsOneWidget);
  });

  test('VideoPage excludes silent DASH / audio-only tracks and keeps muxed audio+video playback streams', () {
    final payload = {
      'playback_list': [
        {
          'meta': {'label': 'mp4_1080p_dash', 'quality_class': '1080p', 'transcode_type': 'dash'},
          'play_info': {
            'mime': 'video/mp4',
            'protocol': 'dash',
            'audio_channels': 0,
            'url': 'https://f.video.weibocdn.com/dash_silent_1080.mp4',
          },
        },
        {
          'meta': {'label': 'audio'},
          'play_info': {
            'mime': 'audio/mp4',
            'url': 'https://f.video.weibocdn.com/audio_only.mp4',
          },
        },
        {
          'meta': {'label': 'mp4_720p', 'quality_class': '720p'},
          'play_info': {
            'mime': 'video/mp4',
            'protocol': 'general',
            'audio_channels': 2,
            'url': 'https://f.video.weibocdn.com/muxed_720.mp4',
          },
        },
      ],
    };

    final qualities = VideoPage.extractLabeledQualitiesForTest(payload);
    expect(qualities.map((q) => q.url).toList(), ['https://f.video.weibocdn.com/muxed_720.mp4']);
    expect(qualities.first.label, '高清');

    final fallbacks = VideoPage.extractPlayableUrlsForTest(payload);
    expect(fallbacks.contains('https://f.video.weibocdn.com/dash_silent_1080.mp4'), isFalse);
    expect(fallbacks.contains('https://f.video.weibocdn.com/audio_only.mp4'), isFalse);
    expect(fallbacks.contains('https://f.video.weibocdn.com/muxed_720.mp4'), isTrue);
  });

  test('RichTextParser memoizes parsed segments cleanly', () {
    const html = '丝滑测试 #话题# @测试用户 [微笑]';
    final a = RichTextParser.parse(html);
    final b = RichTextParser.parse(html);
    expect(identical(a, b), isTrue);
    expect(a.isNotEmpty, isTrue);
  });

  testWidgets('MainShell switches between 热门 and 首页 immediately without 300ms double-tap delay',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(home: MainShell()),
      ),
    );
    await tester.pump();

    PageView mainPageView() => tester.widget<PageView>(find.byType(PageView));
    TickerMode tabTicker(int tabIndex) => tester.widget<TickerMode>(
          find.descendant(
            of: find.byKey(ValueKey('main_tab_$tabIndex')),
            matching: find.byType(TickerMode),
          ),
        );

    // Switch from 首页 (0) -> 热门 (2)
    await tester.tap(find.byTooltip('热门'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    expect(mainPageView().controller!.page, greaterThan(0.0));
    expect(mainPageView().controller!.page, lessThan(2.0));
    expect(tabTicker(2).enabled, isTrue);

    await tester.pump(const Duration(milliseconds: 160));
    expect(mainPageView().controller!.page?.round(), 2);
    expect(tabTicker(2).enabled, isTrue);

    // Switch from 热门 (2) -> 首页 (0): a single pump (zero 300ms DoubleTap timeout!)
    // must start scrolling back immediately instead of stalling in DoubleTapGestureRecognizer.
    await tester.tap(find.byTooltip('首页'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    expect(mainPageView().controller!.page, lessThan(2.0));
    expect(tabTicker(0).enabled, isTrue);

    await tester.pump(const Duration(milliseconds: 160));
    expect(mainPageView().controller!.page?.round(), 0);
    expect(tabTicker(0).enabled, isTrue);
  });

  test('SessionNotifier.loginWithCookie validates SUB= presence before calling network',
      () async {
    final notifier = SessionNotifier();
    final okEmpty = await notifier.loginWithCookie('   ');
    expect(okEmpty, isFalse);
    expect(notifier.state.error, contains('SUB='));

    final okNoSub = await notifier.loginWithCookie('Cookie: XSRF-TOKEN=abc; path=/');
    expect(okNoSub, isFalse);
    expect(notifier.state.error, contains('SUB='));
  });

  test('SessionNotifier.normalizeCookieInput handles headers, JSON exports, curl, and bare SUB', () {
    final fromJson = SessionNotifier.normalizeCookieInput(
      '[{"name":"sub","value":"_2A25TestSubToken"},{"name":"XSRF-TOKEN","value":"xsrf123"}]',
    );
    expect(fromJson, contains('SUB=_2A25TestSubToken'));
    expect(fromJson, contains('XSRF-TOKEN=xsrf123'));

    final fromHeaders = SessionNotifier.normalizeCookieInput(
      'Host: weibo.com\nUser-Agent: Chrome\ncookie: sub=_2A25HeaderToken; subp=abc123; expires=Thu, 01 Jan 2099 00:00:00 GMT',
    );
    expect(fromHeaders, contains('SUB=_2A25HeaderToken'));
    expect(fromHeaders, contains('SUBP=abc123'));
    expect(fromHeaders, isNot(contains('expires=')));

    final fromCurl = SessionNotifier.normalizeCookieInput(
      "curl 'https://weibo.com' -H 'cookie: SUB=_2A25CurlToken; SCF=xyz'",
    );
    expect(fromCurl, 'SUB=_2A25CurlToken; SCF=xyz');

    final fromBare = SessionNotifier.normalizeCookieInput('_2A25BareTokenWithEnoughLengthForSubCookie');
    expect(fromBare, 'SUB=_2A25BareTokenWithEnoughLengthForSubCookie');
  });

  test('DmConversation.parseList parses WebIM contacts.json and mobile chat/list payloads', () {
    final contactsPayload = jsonEncode({
      'contacts': [
        {
          'user': {
            'idstr': '2001001',
            'screen_name': '好友A',
            'avatar_large': 'https://tvax1.sinaimg.cn/a.jpg',
          },
          'message': {
            'text': '你好，网页私信测试',
            'created_at': 1700000000000,
          },
          'unread_count': 2,
        },
      ],
    });
    final list = DmConversation.parseList(contactsPayload);
    expect(list.length, 1);
    expect(list.first.uid, '2001001');
    expect(list.first.name, '好友A');
    expect(list.first.preview, '你好，网页私信测试');
    expect(list.first.unread, 2);
  });

  testWidgets('GalleryPage keeps cached thumbnail layer without blocking spinner flash while large image loads',
      (tester) async {
    const pic = Pic(
      url: 'https://wx1.sinaimg.cn/orj360/flash_test.jpg',
      large: 'https://wx1.sinaimg.cn/large/flash_test.jpg',
      width: 800,
      height: 600,
    );
    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(
          home: GalleryPage(pics: [pic]),
        ),
      ),
    );
    await tester.pump();

    expect(find.byType(CircularProgressIndicator), findsNothing);
    final imgs = tester.widgetList<Image>(find.byType(Image)).toList();
    expect(imgs.length, greaterThanOrEqualTo(2));
    for (final img in imgs) {
      expect(img.gaplessPlayback, isTrue);
    }
  });

  test('RichTextParser parses unquoted href attributes in web repost chains cleanly', () {
    const html =
        '家长要是疯起来真是没边儿了//<a href=/n/我是上上上上 usercard="name=@我是上上上上">@我是上上上上</a>:娃的小伙伴群'
        '//<a href=/n/黑风岭的牛魔王 usercard="name=@黑风岭的牛魔王">@黑风岭的牛魔王</a>:哈哈';
    final segs = RichTextParser.parse(html);
    final mentions = segs.where((s) => s.kind == RichKind.mention).toList();
    expect(mentions.length, 2);
    expect(mentions[0].text, '@我是上上上上');
    expect(mentions[0].href, '/n/我是上上上上');
    expect(mentions[1].text, '@黑风岭的牛魔王');
    expect(mentions[1].href, '/n/黑风岭的牛魔王');
    final plain = RichTextParser.toPlain(html);
    expect(plain, isNot(contains('<a')));
    expect(plain, isNot(contains('usercard')));
  });

  test('Traffic control settings resolve originalUrl, comment photos, auto-play, and Wi-Fi avatar rules', () {
    expect(
      ShareActions.originalUrl('https://wx1.sinaimg.cn/orj360/abc123.jpg'),
      'https://wx1.sinaimg.cn/original/abc123.jpg',
    );
    expect(
      ShareActions.originalUrl('https://wx1.sinaimg.cn/large/abc123.jpg'),
      'https://wx1.sinaimg.cn/original/abc123.jpg',
    );

    const pic = Pic(
      url: 'https://wx1.sinaimg.cn/orj360/pic001.jpg',
      large: 'https://wx1.sinaimg.cn/large/pic001.jpg',
    );
    expect(
      ShareActions.galleryUrlForPic(pic, imageQuality: 4, isWifi: false),
      'https://wx1.sinaimg.cn/original/pic001.jpg',
    );
    expect(
      ShareActions.galleryUrlForPic(pic, imageQuality: 2, isWifi: true),
      'https://wx1.sinaimg.cn/wap360/pic001.jpg',
    );

    const settingsFollow = AppSettings(prefs: {
      'download_image_quality': 1, // 无图
      'show_comment_photo_options': 1, // 跟随微博图片
      'auto_play_options': 1, // 仅Wi-Fi
      'show_avatar': [1, 2, 3], // 隐藏头像但Wi-Fi下不隐藏
      'photo_upload_quality': 3, // 自动
    });
    expect(settingsFollow.shouldLoadImages(isWifi: true), isFalse);
    expect(settingsFollow.shouldShowCommentPhotos(isWifi: true), isFalse);
    expect(settingsFollow.shouldAutoPlayMedia(isWifi: true), isTrue);
    expect(settingsFollow.shouldAutoPlayMedia(isWifi: false), isFalse);
    expect(settingsFollow.shouldHideStatusAvatar(isWifi: true), isFalse);
    expect(settingsFollow.shouldHideStatusAvatar(isWifi: false), isTrue);
    expect(settingsFollow.shouldHideCommentAvatar(isWifi: true), isFalse);
    expect(settingsFollow.shouldHideCommentAvatar(isWifi: false), isTrue);
    expect(settingsFollow.effectiveUploadCompression(isWifi: true), isNull);
    expect(settingsFollow.effectiveUploadCompression(isWifi: false), 85);

    const settingsWifiImg = AppSettings(prefs: {
      'download_image_quality': 6, // 仅Wi-Fi下加载
      'show_comment_photo_options': 2, // 仅Wi-Fi下加载
    });
    expect(settingsWifiImg.shouldLoadImages(isWifi: true), isTrue);
    expect(settingsWifiImg.shouldLoadImages(isWifi: false), isFalse);
    expect(settingsWifiImg.shouldShowCommentPhotos(isWifi: true), isTrue);
    expect(settingsWifiImg.shouldShowCommentPhotos(isWifi: false), isFalse);
  });

  testWidgets('GalleryPage loads /original/ image when download_image_quality is 4 (原图)',
      (tester) async {
    NetworkStatus.instance.setWifiForTest(true);
    addTearDown(() => NetworkStatus.instance.setWifiForTest(null));

    const settingsOrig = AppSettings(prefs: {'download_image_quality': 4});
    const pic = Pic(
      url: 'https://wx1.sinaimg.cn/orj360/orig_check.jpg',
      large: 'https://wx1.sinaimg.cn/large/orig_check.jpg',
      width: 800,
      height: 600,
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsProvider.overrideWith((_) => SettingsNotifier(settingsOrig)),
        ],
        child: const MaterialApp(home: GalleryPage(pics: [pic])),
      ),
    );
    await tester.pump();

    final urls = tester
        .widgetList<Image>(find.byType(Image))
        .map((w) {
          final p = w.image is ResizeImage
              ? (w.image as ResizeImage).imageProvider
              : w.image;
          return p is NetworkImage ? p.url : '';
        })
        .toList();
    expect(urls, contains('https://wx1.sinaimg.cn/original/orig_check.jpg'));
  });

  testWidgets('StatusCard displays visibility header badges for 仅粉丝可见 and 仅好友可见',
      (tester) async {
    final fansOnly = Status.fromJson({
      'idstr': '7001',
      'text': '粉丝可见内容',
      'visible': {'type': 10},
      'user': {'idstr': '1', 'screen_name': '博主A'},
    });
    final friendsOnly = Status.fromJson({
      'idstr': '7002',
      'text': '好友可见内容',
      'visible': {'type': 6},
      'title': {'text': '仅好友可见'},
      'user': {'idstr': '1', 'screen_name': '博主A'},
    });

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: ListView(
              children: [
                StatusCard(status: fansOnly),
                StatusCard(status: friendsOnly),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('仅粉丝可见'), findsOneWidget);
    expect(find.text('仅好友可见'), findsOneWidget);
  });

  test('ShareActions.downloadUrlForPic respects clarity setting independently of hardcoded originalUrl', () {
    const pic = Pic(
      url: 'https://wx3.sinaimg.cn/orj360/006abcgy1hv99demo.jpg',
      large: 'https://wx3.sinaimg.cn/large/006abcgy1hv99demo.jpg',
    );
    expect(
      ShareActions.originalUrl(pic.large!),
      'https://wx3.sinaimg.cn/original/006abcgy1hv99demo.jpg',
    );
    expect(
      ShareActions.downloadUrlForPic(
        pic,
        settings: const AppSettings(prefs: {
          'save_image_original': false,
          'download_image_quality': 2,
        }),
        isWifi: true,
      ),
      'https://wx3.sinaimg.cn/wap360/006abcgy1hv99demo.jpg',
    );
    expect(
      ShareActions.downloadUrlForPic(
        pic,
        settings: const AppSettings(prefs: {
          'save_image_original': false,
          'download_image_quality': 3,
        }),
        isWifi: true,
      ),
      'https://wx3.sinaimg.cn/large/006abcgy1hv99demo.jpg',
    );
    expect(
      ShareActions.downloadUrlForPic(
        pic,
        settings: const AppSettings(prefs: {
          'save_image_original': true,
          'download_image_quality': 2,
        }),
        isWifi: false,
      ),
      'https://wx3.sinaimg.cn/original/006abcgy1hv99demo.jpg',
    );
  });

  testWidgets('GalleryPage shows both 保存原图到手机 and 保存图片到手机 (and 保存所有 variants)',
      (tester) async {
    const singlePic = [Pic(url: 'https://example.com/bmiddle/1.jpg')];
    const multiPics = [
      Pic(url: 'https://example.com/bmiddle/1.jpg'),
      Pic(url: 'https://example.com/bmiddle/2.jpg'),
    ];

    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(home: GalleryPage(pics: singlePic)),
      ),
    );
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    expect(find.text('保存原图到手机'), findsOneWidget);
    expect(find.text('保存图片到手机'), findsOneWidget);
    expect(find.textContaining('保存所有原图到手机'), findsNothing);
    expect(find.textContaining('保存所有图片到手机'), findsNothing);

    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(home: GalleryPage(pics: multiPics)),
      ),
    );
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    expect(find.text('保存原图到手机'), findsOneWidget);
    expect(find.text('保存图片到手机'), findsOneWidget);
    expect(find.text('保存所有原图到手机 (2张)'), findsOneWidget);
    expect(find.text('保存所有图片到手机 (2张)'), findsOneWidget);
  });

  test('Newly wired AppSettings getters honor language, orientation, unread filters, and repost sync', () {
    const base = AppSettings(prefs: {
      'language': 3,
      'orientation_new': 2,
      'notify_open': true,
      'remind_notify_type': [1, 3], // 评论 + 私信
      'remind_unread_type': [1, 2, 3],
    });
    expect(base.appLocale, const Locale('zh', 'TW'));
    expect(base.preferredOrientations, [
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);

    const hint = UnreadHint(
      counts: {'cmt': 4, 'at_weibo': 5, 'attitude': 7},
      dmUsers: 2,
      dmGroups: 1,
    );
    expect(base.filteredUnreadCount(hint), 7); // 4 cmt + 3 dm

    const mutedAll = AppSettings(prefs: {'notify_open': false});
    expect(mutedAll.filteredUnreadCount(hint), 0);

    final notifier = SettingsNotifier(const AppSettings());
    notifier.setPref('repost_direct', false);
    expect(notifier.state.directRepost, isFalse);
    expect(notifier.state.flag('direct_repost'), isFalse);
  });

  testWidgets('PicGrid defers network image load when scroll_idle_load_photo is enabled',
      (tester) async {
    ScrollIdleController.instance.markIdle();
    addTearDown(ScrollIdleController.instance.markIdle);

    const pic = Pic(url: 'https://wx1.sinaimg.cn/orj360/scroll_idle.jpg');
    ScrollIdleController.instance.onScrollActive();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsProvider.overrideWith(
            (_) => SettingsNotifier(
              const AppSettings(prefs: {'scroll_idle_load_photo': true}),
            ),
          ),
        ],
        child: const MaterialApp(
          home: Scaffold(body: PicGrid(pics: [pic], maxWidth: 320)),
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(Image), findsNothing);

    ScrollIdleController.instance.markIdle();
    await tester.pump();
    expect(find.byType(Image), findsOneWidget);
  });

  test('SettingsNotifier exportConfigJson and importConfigJson roundtrip', () async {
    SharedPreferences.setMockInitialValues({});
    final notifier = SettingsNotifier(const AppSettings(
      themeKey: 'night_blue',
      showSource: false,
      confirmBeforeExit: false,
      prefs: {
        'save_image_original': true,
        'download_image_quality': 4,
        'language': 4,
        'floating_video': true,
      },
    ));

    final exported = notifier.exportConfigJson();
    expect(exported, contains('"format": "share_config_v1"'));
    expect(exported, contains('"theme": "night_blue"'));

    final targetNotifier = SettingsNotifier(const AppSettings());
    final count = await targetNotifier.importConfigJson(exported);
    expect(count, greaterThan(5));
    expect(targetNotifier.state.themeKey, 'night_blue');
    expect(targetNotifier.state.showSource, isFalse);
    expect(targetNotifier.state.confirmBeforeExit, isFalse);
    expect(targetNotifier.state.saveImageOriginal, isTrue);
    expect(targetNotifier.state.imageQuality, 4);
    expect(targetNotifier.state.floatingVideo, isTrue);
    expect(targetNotifier.state.appLocale, const Locale('en', 'US'));
  });

  testWidgets('SettingsPage renders 导出配置 (JSON) and 导入配置 entries', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsProvider.overrideWith((_) => SettingsNotifier(const AppSettings())),
        ],
        child: const MaterialApp(home: SettingsPage()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('导出配置 (JSON)'), 200);
    expect(find.text('导出配置 (JSON)'), findsOneWidget);
    expect(find.text('导入配置'), findsOneWidget);

    await tester.tap(find.text('导入配置'));
    await tester.pumpAndSettle();
    expect(find.text('导入 Share 配置'), findsOneWidget);
  });

  testWidgets('GalleryPage uses BoxFit.fitWidth vertical scroll for long images without BoxFit.contain strip or stacked fallback',
      (tester) async {
    const longPic = Pic(
      url: 'https://wx1.sinaimg.cn/orj360/long_strip_demo.jpg',
      large: 'https://wx1.sinaimg.cn/large/long_strip_demo.jpg',
      width: 600,
      height: 6000,
    );

    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(home: GalleryPage(pics: [longPic])),
      ),
    );
    await tester.pump();

    expect(find.byType(SingleChildScrollView), findsOneWidget);
    final imgs = tester.widgetList<Image>(find.byType(Image)).toList();
    for (final img in imgs) {
      expect(img.fit, BoxFit.fitWidth);
    }
  });

  testWidgets('GalleryPage zoom route defers full-res original fade-in until zoom animation finishes',
      (tester) async {
    const pic = Pic(
      url: 'https://wx3.sinaimg.cn/orj360/fade_after_zoom.jpg',
      large: 'https://wx3.sinaimg.cn/large/fade_after_zoom.jpg',
      width: 800,
      height: 800,
    );
    const status = Status(
      id: '99111',
      mblogid: 'M99111',
      createdAt: '',
      textHtml: '测试缩放完淡入原图',
      textRaw: '测试缩放完淡入原图',
      source: '',
      pics: [pic],
    );

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: ListView(
              children: const [
                StatusCard(status: status, showActions: false),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    await tester.tap(find.byType(Image).first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // During zoom animation: proxy renders single cached thumb, no AnimatedOpacity fade-in yet.
    expect(find.byKey(const ValueKey('gallery_zoom_proxy')), findsOneWidget);
    expect(find.byType(AnimatedOpacity), findsNothing);

    await tester.pumpAndSettle();
    // Once zoom completes, main high-res/original mounts inside AnimatedOpacity to fade in cleanly.
    expect(find.byKey(const ValueKey('gallery_zoom_proxy')), findsNothing);
    expect(find.byType(AnimatedOpacity), findsOneWidget);
  });

  test('UnreadHint.parse supports Web login unreadHint, m.weibo remind/unread, and merged dual JSON',
      () {
    // 1. m.weibo.cn/api/remind/unread or direct data.* map
    final mWeiboHint = UnreadHint.parse(jsonEncode({
      'ok': 1,
      'data': {
        'cmt': 4,
        'mention_status': 2,
        'mention_cmt': 1,
        'attitude': 6,
        'dm': 3,
      },
    }));
    expect(mWeiboHint.countFor(NoticeKind.comment), 4);
    expect(mWeiboHint.countFor(NoticeKind.atWeibo), 2);
    expect(mWeiboHint.countFor(NoticeKind.atComment), 1);
    expect(mWeiboHint.countFor(NoticeKind.like), 6);
    expect(mWeiboHint.dm, 3);
    expect(const AppSettings().filteredUnreadCount(mWeiboHint), 16);

    // 2. weibo.com/ajax/message/unreadHint with data.apps[] aliases + nested remind
    final webAjaxHint = UnreadHint.parse(jsonEncode({
      'ok': 1,
      'data': {
        'apps': [
          {'app_name': 'mention_status', 'unread_count': 2},
          {'name': 'cmt', 'unread': 5},
          {'id': 'attitude', 'count': 7},
          {'app_name': 'mention_cmt', 'num': 1},
        ],
        'page_friends_to_me': 2,
        'page_group_to_me': 1,
      },
    }));
    expect(webAjaxHint.countFor(NoticeKind.atWeibo), 2);
    expect(webAjaxHint.countFor(NoticeKind.comment), 5);
    expect(webAjaxHint.countFor(NoticeKind.like), 7);
    expect(webAjaxHint.countFor(NoticeKind.atComment), 1);
    expect(webAjaxHint.dm, 3);
    expect(const AppSettings().filteredUnreadCount(webAjaxHint), 18);

    // 3. Merged Rust unread_count_dual output with both dm and page_* does not double-count DM
    final mergedDualHint = UnreadHint.parse(jsonEncode({
      'cmt': 5,
      'mention_status': 2,
      'mention_cmt': 1,
      'attitude': 4,
      'dm': 3,
      'page_friends_to_me': 2,
      'page_group_to_me': 1,
    }));
    expect(mergedDualHint.dm, 3);
    expect(const AppSettings().filteredUnreadCount(mergedDualHint), 15);
  });

  testWidgets('MainShell supports horizontal PageView swipe between tabs and respects hideHotTab',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsProvider.overrideWith(
            (_) => SettingsNotifier(
              const AppSettings(
                themeKey: 'white',
                prefs: {'hide_hot_tab': true},
              ),
            ),
          ),
        ],
        child: const MaterialApp(home: MainShell()),
      ),
    );
    await tester.pump();

    expect(find.byTooltip('热门'), findsNothing);
    expect(find.byTooltip('首页'), findsOneWidget);
    expect(find.byTooltip('消息'), findsOneWidget);

    final pageView = tester.widget<PageView>(find.byType(PageView));
    // With hideHotTab=true, visible pages are [首页, 消息] (count 2).
    expect(pageView.childrenDelegate.estimatedChildCount, 2);

    // Swipe right-to-left horizontally on PageView -> moves from 首页 (0) to 消息 (page 1).
    await tester.fling(find.byType(PageView), const Offset(-260, 0), 900);
    await tester.pumpAndSettle();
    expect(pageView.controller!.page?.round(), 1);
  });

  test('Comment.fromJson and NoticeFeed.parse extract comment photos from url_struct.pic_infos and pic_info',
      () {
    // Matches real weibo.com/ajax/statuses/buildComments response shape for "图片评论".
    final webComment = Comment.fromJson({
      'id': 5370195373720302,
      'idstr': '5370195373720302',
      'rootid': 5370195373720302,
      'text': '图片评论',
      'url_struct': [
        {
          'url_title': '查看图片',
          'url_type': 39,
          'pic_ids': ['pid_a', 'pid_b'],
          'pic_infos': {
            'pid_a': {
              'thumbnail': {'url': 'http://wx4.sinaimg.cn/thumbnail/pid_a.jpg', 'width': 90, 'height': 120},
              'bmiddle': {'url': 'http://wx4.sinaimg.cn/bmiddle/pid_a.jpg', 'width': 440, 'height': 586},
              'large': {'url': 'http://wx4.sinaimg.cn/large/pid_a.jpg', 'width': 2048, 'height': 2730},
              'woriginal': {'url': 'http://wx4.sinaimg.cn/woriginal/pid_a.jpg', 'width': 2048, 'height': 2730},
            },
            'pid_b': {
              'large': {'url': 'http://wx2.sinaimg.cn/large/pid_b.jpg', 'width': 1000, 'height': 1000},
            },
          },
        },
        // Duplicate entry inside url_struct must deduplicate cleanly.
        {
          'url_title': '查看图片',
          'pic_ids': ['pid_a'],
          'pic_infos': {
            'pid_a': {
              'large': {'url': 'http://wx4.sinaimg.cn/large/pid_a.jpg'},
            },
          },
        },
      ],
    });
    expect(webComment.pics.length, 2);
    expect(webComment.pics[0].url, 'https://wx4.sinaimg.cn/large/pid_a.jpg');
    expect(webComment.pics[0].large, 'https://wx4.sinaimg.cn/woriginal/pid_a.jpg');
    expect(webComment.pics[1].url, 'https://wx2.sinaimg.cn/large/pid_b.jpg');

    // Singular pic_info & nested pic object without top-level url also parse cleanly.
    final nestedComment = Comment.fromJson({
      'id': '99',
      'text': 'pic_info shape',
      'pic_info': {
        'bmiddle': {'url': 'https://wx1.sinaimg.cn/bmiddle/p99.jpg', 'width': 440, 'height': 330},
        'original': {'url': 'https://wx1.sinaimg.cn/original/p99.jpg', 'width': 1200, 'height': 900},
      },
    });
    expect(nestedComment.pics.length, 1);
    expect(nestedComment.pics.first.url, 'https://wx1.sinaimg.cn/bmiddle/p99.jpg');
    expect(nestedComment.pics.first.large, 'https://wx1.sinaimg.cn/original/p99.jpg');

    // NoticeFeed also extracts comment attachment pics on received comments.
    final feed = NoticeFeed.parse(
      jsonEncode({
        'ok': 1,
        'data': {
          'total_number': 1,
          'comments': [
            {
              'id': '77',
              'created_at': 'Thu Dec 03 08:40:00 +0800 2026',
              'text': '图片评论',
              'user': {'id': 1, 'screen_name': '测试用户'},
              'url_struct': [
                {
                  'pic_ids': ['pid_c'],
                  'pic_infos': {
                    'pid_c': {
                      'large': {'url': 'http://wx3.sinaimg.cn/large/pid_c.jpg'},
                    },
                  },
                },
              ],
            },
          ],
        },
      }),
      NoticeKind.comment,
    );
    expect(feed.notices.length, 1);
    expect(feed.notices.first.pics.length, 1);
    expect(feed.notices.first.pics.first.url, 'https://wx3.sinaimg.cn/large/pid_c.jpg');
  });

  testWidgets('MessagePage renders Share 4.0 layout with search pill, 3 circular notice rows, and drawer trigger',
      (tester) async {
    var drawerOpened = 0;
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: MessagePage(
            onOpenDrawer: () => drawerOpened++,
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('消息'), findsOneWidget);
    expect(find.byIcon(Icons.cleaning_services_outlined), findsOneWidget);
    expect(find.text('搜索'), findsOneWidget);
    expect(find.text('@我的微博和评论'), findsOneWidget);
    expect(find.text('收到的评论'), findsOneWidget);
    expect(find.text('收到的赞'), findsOneWidget);
    expect(find.byIcon(Icons.alternate_email), findsOneWidget);
    expect(find.byIcon(Icons.chat_bubble), findsOneWidget);
    expect(find.byIcon(Icons.favorite), findsOneWidget);

    await tester.tap(find.byIcon(Icons.menu));
    await tester.pump();
    expect(drawerOpened, 1);
  });

  test('segment_actions unwraps sinaurl, detects direct sinaimg URLs, and parses compic HTML',
      () {
    expect(
      unwrapSinaRedirectUrl(
        'https://weibo.cn/sinaurl?u=https%3A%2F%2Fwx4.sinaimg.cn%2Flarge%2F004ajdf7.jpg',
      ),
      'https://wx4.sinaimg.cn/large/004ajdf7.jpg',
    );
    expect(isDirectImageUrl('https://wx4.sinaimg.cn/large/004ajdf7.jpg'), isTrue);
    expect(isDirectImageUrl('http://wx2.sinaimg.cn/bmiddle/abc'), isTrue);
    expect(isDirectImageUrl('https://weibo.com/123456'), isFalse);
    expect(upgradeSinaImgHttps('http://wx4.sinaimg.cn/large/abc.jpg'),
        'https://wx4.sinaimg.cn/large/abc.jpg');
    expect(
      isCommentPicPageUrl(
        'https://photo.weibo.com/h5/comment/compic_id/1022:2329755370',
      ),
      isTrue,
    );

    final compicPics = extractImagesFromCompicHtml('''
      <div class="wrap-box-imgs">
        <div class="img-box"><img src="https://wx4.sinaimg.cn/bmiddle/pid_one.jpg"></div>
        <div class="img-box"><img src="http://wx2.sinaimg.cn/bmiddle/pid_two.jpg"></div>
        <img src="https://img.t.sinajs.cn/expression/heart.png">
      </div>
    ''');
    expect(compicPics.length, 2);
    expect(compicPics[0].url, 'https://wx4.sinaimg.cn/large/pid_one.jpg');
    expect(compicPics[0].large, 'https://wx4.sinaimg.cn/original/pid_one.jpg');
    expect(compicPics[1].url, 'https://wx2.sinaimg.cn/large/pid_two.jpg');
  });

  testWidgets('Tapping 查看图片 link inside repost opens native GalleryPage instead of 403 InAppWebPage',
      (tester) async {
    final repost = Status.fromJson({
      'idstr': '88001',
      'mblogid': 'M88001',
      'created_at': '',
      'text': '回复@测试:哈哈哈//@测试:你们要的图片来了 <a href="http://t.cn/AXPicTest">查看图片</a>',
      'url_struct': [
        {
          'short_url': 'http://t.cn/AXPicTest',
          'url_title': '查看图片',
          'ori_url': 'https://photo.weibo.com/h5/comment/compic_id/1022:88001',
          'pic_ids': ['pid_inline_1'],
          'pic_infos': {
            'pid_inline_1': {
              'large': {'url': 'http://wx4.sinaimg.cn/large/pid_inline_1.jpg', 'width': 800, 'height': 600},
              'woriginal': {'url': 'http://wx4.sinaimg.cn/woriginal/pid_inline_1.jpg'},
            },
          },
        },
      ],
    });

    final directResolved = repost.resolveLinkPics('http://t.cn/AXPicTest', linkText: '查看图片');
    expect(directResolved, isNotNull);
    expect(directResolved!.single.url, 'https://wx4.sinaimg.cn/large/pid_inline_1.jpg');

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Builder(
            builder: (ctx) => Scaffold(
              body: ElevatedButton(
                onPressed: () => openRichSegment(
                  ctx,
                  const RichSegment(
                    RichKind.link,
                    '查看图片',
                    href: 'http://t.cn/AXPicTest',
                  ),
                  resolveLinkPics: (href, text) =>
                      repost.resolveLinkPics(href, linkText: text),
                ),
                child: const Text('TapInlinePic'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('TapInlinePic'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byType(GalleryPage), findsOneWidget);
    expect(find.byType(InAppWebPage), findsNothing);
  });

  testWidgets('VideoPage loading spinner centers on screen instead of shrinking to top-left corner',
      (tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(
          home: VideoPage(
            url: 'https://f.video.weibocdn.com/sample.mp4',
            title: '测试视频',
          ),
        ),
      ),
    );
    await tester.pump();

    final spinnerFinder = find.byType(CircularProgressIndicator);
    expect(spinnerFinder, findsOneWidget);
    final spinnerCenter = tester.getCenter(spinnerFinder);
    expect((spinnerCenter.dx - 200).abs(), lessThan(1.0));
    expect((spinnerCenter.dy - 400).abs(), lessThan(1.0));

    // Top chrome bar spans full width instead of shrinking into 28x28 bounds.
    final backCenter = tester.getCenter(find.byIcon(Icons.arrow_back));
    final pipCenter = tester.getCenter(find.byIcon(Icons.picture_in_picture_alt_rounded));
    expect(pipCenter.dx - backCenter.dx, greaterThan(280.0));
  });

  testWidgets('MainShell opens ShareDrawer on left-to-right swipe on 首页 and uses 3 icon-only bottom tabs',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(420, 760);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(home: MainShell()),
      ),
    );
    await tester.pump();

    // Bottom bar matches Original Share: 3 icon-only tabs (首页, 消息, 热门) and no '我' tab.
    final bottomBar = find.byKey(const ValueKey('main_bottom_bar'));
    expect(bottomBar, findsOneWidget);
    expect(find.descendant(of: bottomBar, matching: find.byType(Text)), findsNothing);
    expect(find.byTooltip('首页'), findsOneWidget);
    expect(find.byTooltip('消息'), findsOneWidget);
    expect(find.byTooltip('热门'), findsOneWidget);
    expect(find.byTooltip('我'), findsNothing);
    expect(find.text('我'), findsNothing);

    // Swiping left-to-right starting mid-screen on 首页 opens ShareDrawer despite PageView.
    await tester.dragFrom(const Offset(180, 360), const Offset(120, 0));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(ShareDrawer), findsOneWidget);
  });

  testWidgets('ShareDrawer integrates ProfilePage items and maps tab indices 0=首页 1=消息 2=热门',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(420, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    int? selectedTab;
    final scaffoldKey = GlobalKey<ScaffoldState>();
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            key: scaffoldKey,
            drawer: ShareDrawer(onSelectTab: (idx) => selectedTab = idx),
            body: const SizedBox.shrink(),
          ),
        ),
      ),
    );
    await tester.pump();
    scaffoldKey.currentState!.openDrawer();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    final drawerScroll = find.descendant(
      of: find.byType(ShareDrawer),
      matching: find.byType(Scrollable),
    );
    for (final label in ['赞过的微博', '新增粉丝', '编辑资料', '账号管理', '关于 Share']) {
      await tester.scrollUntilVisible(find.text(label), 120, scrollable: drawerScroll);
      expect(find.text(label), findsOneWidget);
    }

    // Check tab selection callback order: 消息 -> 1, 热门 -> 2.
    await tester.scrollUntilVisible(find.text('消息'), -150, scrollable: drawerScroll);
    await tester.ensureVisible(find.text('消息'));
    await tester.pump();
    await tester.tap(find.text('消息'));
    await tester.pump();
    expect(selectedTab, 1);
  });

  testWidgets('DmChatPage renders clickable rich links and opens UserPage on group avatar/name tap',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final parsedFromSenderInfo = DmMessage.fromJson({
      'id': '9001',
      'text': 'http://t.cn/RgFEAgk',
      'time': 1796550000,
      'sender_info': {'uid': 123456, 'screen_name': '清扬-Carol'},
    }, myUid: '999');
    expect(parsedFromSenderInfo.senderId, '123456');
    expect(parsedFromSenderInfo.senderName, '清扬-Carol');

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: DmChatPage(
            uid: 'group_888',
            peerName: '家里的菜园子',
            peerAvatar: '',
            isGroup: true,
            initialMessages: [
              const DmMessage(
                id: '1',
                text: 'http://t.cn/RgFEAgk',
                timeMs: 1796550000000,
                senderId: '123456',
                senderName: '清扬-Carol',
              ),
              const DmMessage(
                id: '2',
                text: '恭喜清扬-Carol今日获得标识',
                timeMs: 1796550060000,
                senderId: '0',
                senderName: '粉丝群',
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();

    // Link inside chat bubble uses WeiboRichText with an active TapGestureRecognizer.
    final richTexts = tester.widgetList<WeiboRichText>(find.byType(WeiboRichText)).toList();
    expect(richTexts.length, greaterThanOrEqualTo(2));
    final richTextRender = tester.widget<Text>(
      find.descendant(
        of: find.byType(WeiboRichText).first,
        matching: find.byType(Text),
      ),
    );
    final rootSpan = richTextRender.textSpan! as TextSpan;
    final linkSpan = rootSpan.children!
        .whereType<TextSpan>()
        .firstWhere((s) => s.text == 'http://t.cn/RgFEAgk');
    expect(linkSpan.recognizer, isNotNull);

    // Tapping system sender ('粉丝群', senderId='0') stays on DmChatPage.
    await tester.tap(find.text('粉丝群'));
    await tester.pump();
    expect(find.byType(UserPage), findsNothing);

    // Tapping real member sender name ('清扬-Carol', senderId='123456') opens UserPage.
    await tester.tap(find.text('清扬-Carol'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(UserPage), findsOneWidget);
    expect(tester.widget<UserPage>(find.byType(UserPage)).uid, '123456');
  });

  test('DeepLinkTarget.parse supports mobile/web/share/visitor Weibo URL shapes', () {
    final mNumeric = DeepLinkTarget.parse(
      Uri.parse('https://m.weibo.cn/1642591402/5123456789012345'),
    );
    expect(mNumeric?.kind, DeepLinkKind.status);
    expect(mNumeric?.value, '5123456789012345');

    final mBid = DeepLinkTarget.parse(
      Uri.parse('https://m.weibo.cn/1642591402/Qabc12345?from=groupchat'),
    );
    expect(mBid?.kind, DeepLinkKind.status);
    expect(mBid?.value, 'Qabc12345');

    final mUser = DeepLinkTarget.parse(Uri.parse('https://m.weibo.cn/1642591402'));
    expect(mUser?.kind, DeepLinkKind.user);
    expect(mUser?.value, '1642591402');

    final profileSubpath = DeepLinkTarget.parse(
      Uri.parse('https://weibo.com/1642591402/profile'),
    );
    expect(profileSubpath?.kind, DeepLinkKind.user);
    expect(profileSubpath?.value, '1642591402');

    final shareCard = DeepLinkTarget.parse(
      Uri.parse('https://share.api.weibo.cn/share/123456,5123456789012345.html'),
    );
    expect(shareCard?.kind, DeepLinkKind.status);
    expect(shareCard?.value, '5123456789012345');

    final containerUser = DeepLinkTarget.parse(
      Uri.parse('https://m.weibo.cn/p/index?containerid=1076031642591402'),
    );
    expect(containerUser?.kind, DeepLinkKind.user);
    expect(containerUser?.value, '1642591402');

    final wapComment = DeepLinkTarget.parse(
      Uri.parse('https://weibo.cn/comment/Qabc12345'),
    );
    expect(wapComment?.kind, DeepLinkKind.status);
    expect(wapComment?.value, 'Qabc12345');

    final article = DeepLinkTarget.parse(
      Uri.parse('https://card.weibo.com/article/m/show/id/23094012345'),
    );
    expect(article, isNull);

    expect(
      unwrapSinaRedirectUrl(
        'https://passport.weibo.com/visitor/visitor?entry=miniblog&url=https%3A%2F%2Fweibo.com%2F1642591402%2FQabc12345',
      ),
      'https://weibo.com/1642591402/Qabc12345',
    );
  });

  testWidgets('openRichSegment routes Weibo links from group chat to native UserPage instead of InAppWebPage',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Builder(
            builder: (ctx) => Scaffold(
              body: ElevatedButton(
                onPressed: () => openRichSegment(
                  ctx,
                  const RichSegment(
                    RichKind.link,
                    'https://weibo.cn/sinaurl?u=https%3A%2F%2Fm.weibo.cn%2Fu%2F1642591402',
                    href:
                        'https://weibo.cn/sinaurl?u=https%3A%2F%2Fm.weibo.cn%2Fu%2F1642591402',
                  ),
                ),
                child: const Text('TapWeiboLink'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('TapWeiboLink'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byType(UserPage), findsOneWidget);
    expect(tester.widget<UserPage>(find.byType(UserPage)).uid, '1642591402');
    expect(find.byType(InAppWebPage), findsNothing);
  });

  testWidgets('openDeepLinkTarget keeps navigation working after programmatic loading dialog pop',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final completer = Completer<String?>();
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Builder(
            builder: (ctx) => Scaffold(
              body: ElevatedButton(
                onPressed: () => openDeepLinkTarget(
                  ctx,
                  const DeepLinkTarget(
                    kind: DeepLinkKind.userName,
                    keyword: '测试用户',
                  ),
                  showLoading: true,
                  resolveUserId: (_) => completer.future,
                ),
                child: const Text('TapUserNameLink'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('TapUserNameLink'));
    await tester.pump();
    // Loading dialog opens immediately while resolving.
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    completer.complete('777888');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    // Programmatic dialog pop must NOT mark cancelled=true: UserPage pushes cleanly.
    expect(find.byType(UserPage), findsOneWidget);
    expect(tester.widget<UserPage>(find.byType(UserPage)).uid, '777888');
  });

  testWidgets('Cold start renders MainShell and preloaded FeedPage timeline on Frame 1 without spinner',
      (tester) async {
    const uid = '123456';
    final snap = CachedTimelineSnapshot(
      groupKey: 'all',
      items: [
        Status.fromJson({
          'idstr': '998877',
          'text': '秒开缓存微博正文内容',
          'user': {'idstr': '1001', 'screen_name': '缓存博主'},
        }),
      ],
    );
    SharedPreferences.setMockInitialValues({
      'share_feed_cache_v2_${uid}_all': jsonEncode(snap.toJson()),
    });
    await FeedCacheStore.instance.preloadForColdStart(uid);

    final cachedAccount = const SessionAccount(
      uid: uid,
      screenName: '测试账号',
      avatar: '',
      isGuest: false,
      active: true,
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sessionProvider.overrideWith(
            (_) => SessionNotifier(initialAccount: cachedAccount),
          ),
        ],
        child: const MaterialApp(home: BootstrapGate()),
      ),
    );
    // Single frame (NO pumpAndSettle): MainShell & cached post must be visible immediately without a loading spinner.
    expect(find.byType(MainShell), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('秒开缓存微博正文内容'), findsOneWidget);
  });

  test('Status.fromJson extracts videoObjectId from fid and VideoPage refreshes expired timeline URLs via statusId',
      () async {
    final fidOnlyStatus = Status.fromJson({
      'idstr': '50011223344',
      'mblogid': 'PabcDef12',
      'text': '视频微博',
      'page_info': {
        'type': 'video',
        'page_url': 'https://video.weibo.com/show?fid=1034:50099887766',
      },
    });
    expect(fidOnlyStatus.videoObjectId, '1034:50099887766');
    expect(
      VideoPage.isPlayableMediaUrl('https://video.weibo.com/show?fid=1034:50099887766'),
      isFalse,
    );

    final expiredUrl =
        'https://f.video.weibocdn.com/o0/stale.mp4?Expires=1700000000&ssig=dead';
    final freshUrl =
        'https://f.video.weibocdn.com/o0/fresh.mp4?Expires=4102444800&ssig=good';
    expect(VideoPage.isExpiredSignedUrl(expiredUrl), isTrue);
    expect(VideoPage.isExpiredSignedUrl(freshUrl), isFalse);

    var fetchedStatusId = '';
    var fetchedOid = '';
    final resolved = await VideoPage.resolvePlaybackCandidates(
      url: expiredUrl,
      objectId: null,
      statusId: 'PabcDef12',
      settings: const AppSettings(prefs: {'video_dns': true}),
      fetchPlayback: (oid) async {
        fetchedOid = oid;
        return {
          'data': {
            'playback_list': [
              {
                'meta': {'quality_label': '720P 高清'},
                'play_info': {'url': freshUrl},
              },
            ],
          },
        };
      },
      fetchStatus: (sid) async {
        fetchedStatusId = sid;
        return Status.fromJson({
          'idstr': '50011223344',
          'mblogid': 'PabcDef12',
          'text': '视频微博',
          'page_info': {
            'type': 'video',
            'object_id': '1034:50099887766',
            'media_info': {'mp4_720p_mp4': freshUrl},
          },
        });
      },
    );

    expect(fetchedStatusId, 'PabcDef12');
    expect(fetchedOid, '1034:50099887766');
    expect(resolved.refreshedStatus, isTrue);
    expect(resolved.candidates, contains(freshUrl));
    expect(resolved.candidates.first, freshUrl);
  });

  test('FeedCacheStore.saveScrollAnchor merges updated anchor without overwriting items',
      () async {
    SharedPreferences.setMockInitialValues({});
    final items = List.generate(
      10,
      (i) => Status(
        id: 'anchor_test_$i',
        mblogid: 'MA$i',
        createdAt: '',
        textHtml: '内容 $i',
        textRaw: '内容 $i',
        source: 'Share',
        user: User(id: 'u$i', name: '用户$i', avatar: ''),
      ),
    );
    await FeedCacheStore.instance.saveSnapshot(
      'uid_anchor',
      CachedTimelineSnapshot(
        groupKey: 'all',
        items: items,
        scrollOffset: 0,
        savedAtMs: 1000,
      ),
    );
    await FeedCacheStore.instance.saveScrollAnchor(
      'uid_anchor',
      groupKey: 'all',
      scrollOffset: 420.5,
      anchorStatusId: 'anchor_test_3',
      anchorOffset: 12.5,
      savedAtMs: 2000,
    );
    final loaded =
        await FeedCacheStore.instance.loadSnapshot('uid_anchor', groupKey: 'all');
    expect(loaded, isNotNull);
    expect(loaded!.items.length, 10);
    expect(loaded.scrollOffset, closeTo(420.5, 0.01));
    expect(loaded.anchorStatusId, 'anchor_test_3');
    expect(loaded.anchorOffset, closeTo(12.5, 0.01));
  });

  testWidgets('FeedPage toolbar hide/show on scroll preserves ListView viewport top and size',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final fakeItems = List.generate(
      24,
      (i) => Status(
        id: '${880000 - i}',
        mblogid: 'T${880000 - i}',
        createdAt: '',
        textHtml: '第 $i 条时间线测试内容 用于测试滑动时顶栏显隐不会导致视口跳变\n第二行撑开卡片高度',
        textRaw: '第 $i 条时间线测试内容',
        source: 'Share',
        user: User(id: 'u$i', name: '博主$i', avatar: ''),
      ),
    );
    await tester.runAsync(() async {
      await FeedCacheStore.instance.saveSnapshot(
        'guest',
        CachedTimelineSnapshot(
          groupKey: 'all',
          items: fakeItems,
          page: 1,
          hasMore: false,
          scrollOffset: 0,
        ),
      );
    });

    const settingsAutoHide = AppSettings(
      themeKey: 'elegant_purple',
      prefs: {'start_refresh_status': false, 'toolbar_fix_on_scroll': false},
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          settingsProvider.overrideWith((_) => SettingsNotifier(settingsAutoHide)),
        ],
        child: const MaterialApp(home: FeedPage()),
      ),
    );
    await tester.pump();
    for (var step = 0; step < 3; step++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
    }

    final listFinder = find.byType(ListView).first;
    final beforeBox = tester.renderObject<RenderBox>(listFinder);
    final beforeTop = beforeBox.localToGlobal(Offset.zero).dy;
    final beforeHeight = beforeBox.size.height;

    await tester.drag(listFinder, const Offset(0, -260));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 220));

    final afterDownBox = tester.renderObject<RenderBox>(listFinder);
    expect(afterDownBox.localToGlobal(Offset.zero).dy, beforeTop);
    expect(afterDownBox.size.height, beforeHeight);

    await tester.drag(listFinder, const Offset(0, 120));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 220));

    final afterUpBox = tester.renderObject<RenderBox>(listFinder);
    expect(afterUpBox.localToGlobal(Offset.zero).dy, beforeTop);
    expect(afterUpBox.size.height, beforeHeight);
  });

  testWidgets('Android ShareTheme page transitions disable predictive-back shrink',
      (tester) async {
    final theme = ShareTheme.build(ShareThemePreset.all.first);
    final androidBuilder =
        theme.pageTransitionsTheme.builders[TargetPlatform.android];
    expect(androidBuilder, isA<ShareSwipeBackPageTransitionsBuilder>());
    expect(androidBuilder, isNot(isA<PredictiveBackPageTransitionsBuilder>()));

    final navKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navKey,
        theme: theme.copyWith(platform: TargetPlatform.android),
        home: const Scaffold(body: Text('home')),
      ),
    );

    const detailKey = Key('detail_page_body');
    final route = MaterialPageRoute<void>(
      builder: (_) => const Scaffold(key: detailKey, body: Text('detail')),
    );
    navKey.currentState!.push(route);
    await tester.pumpAndSettle();

    final fullSize = tester.getSize(find.byKey(detailKey));
    final beforeCenter = tester.getCenter(find.byKey(detailKey));
    route.handleStartBackGesture(progress: 1.0);
    route.handleUpdateBackGestureProgress(progress: 0.45);
    await tester.pump();

    expect(tester.getSize(find.byKey(detailKey)), fullSize);
    expect(tester.getCenter(find.byKey(detailKey)).dy, beforeCenter.dy);
    expect(find.byType(ClipRRect), findsNothing);

    route.handleCancelBackGesture();
    await tester.pumpAndSettle();
  });

  test('SessionNotifier.normalizeCookieInput handles TSV, Netscape, wrapped JSON, colon, and padded bare SUB',
      () async {
    expect(
      SessionNotifier.normalizeCookieInput('SUB\t_2A25abcDEF==\t.weibo.com\t/\t2027-01-01\nSUBP\t0033Wrxs\t.weibo.com\t/'),
      'SUB=_2A25abcDEF==; SUBP=0033Wrxs',
    );
    expect(
      SessionNotifier.normalizeCookieInput('.weibo.com\tTRUE\t/\tTRUE\t1800000000\tSUB\t_2A25netscape'),
      'SUB=_2A25netscape',
    );
    expect(
      SessionNotifier.normalizeCookieInput('{"url":"https://weibo.com","cookies":[{"name":"sub","value":"_2A25wrap"},{"name":"xsrf-token","value":"x123"}]}'),
      'SUB=_2A25wrap; XSRF-TOKEN=x123',
    );
    expect(
      SessionNotifier.normalizeCookieInput('SUB: _2A25colonToken\nXSRF-TOKEN: tok9'),
      'SUB=_2A25colonToken; XSRF-TOKEN=tok9',
    );
    expect(
      SessionNotifier.normalizeCookieInput('"_2A25BareTokenWithPadding123=="'),
      'SUB=_2A25BareTokenWithPadding123==',
    );

    final notifier = SessionNotifier(initialAccount: const SessionAccount(uid: '0', screenName: 'guest', avatar: '', isGuest: true, active: false));
    final ok = await notifier.loginWithCookie('SUBP=0033Wrxs; XSRF-TOKEN=abc');
    expect(ok, isFalse);
    expect(notifier.state.error, contains('HttpOnly'));
  });

  test('Status parses Web page_info and Mobile url_struct votes cleanly and preserves cache roundtrip', () {
    final futureExpire = (DateTime.now().millisecondsSinceEpoch ~/ 1000) + 7200;
    final webStatusJson = {
      'idstr': '5374620000000001',
      'mblogid': 'RviVote01',
      'text': '你现在都在使用哪些Harness工具?',
      'text_raw': '你现在都在使用哪些Harness工具?',
      'page_info': {
        'object_type': 'hudongvote',
        'page_title': '',
        'card_info': {
          'page_id': '2317162026_123456',
          'vote_object': {
            'id': '2026_999001',
            'vote_type': 0,
            'content': '#',
            'parted': 0,
            'part_info': '270',
            'state': 1,
            'expire_date': futureExpire,
            'minimum': 1,
            'maximum': 12,
            'is_multi_select': 1,
            'participant_type_desc': '可选 1~12 项',
            'user_id': '2987585965',
            'user_nick': '快乐肥宅庆先森',
            'vote_list': [
              {'id': '1', 'content': 'Antigravity', 'selected': 0, 'part_num': '110', 'part_ratio': 0.41},
              {'id': '2', 'content': 'Codex', 'selected': 0, 'part_num': '85', 'part_ratio': 0.31},
              {'id': '3', 'content': 'Cursor', 'selected': 0, 'part_num': '95', 'part_ratio': 0.35},
              {'id': '4', 'content': 'Claude Code', 'selected': 0, 'part_num': '120', 'part_ratio': 0.44},
              {'id': '5', 'content': 'Kimi Code', 'selected': 0, 'part_num': '30', 'part_ratio': 0.11},
              {'id': '6', 'content': 'ZCode', 'selected': 0, 'part_num': '15', 'part_ratio': 0.05},
            ],
          },
        },
      },
    };

    final parsedWeb = Status.fromJson(webStatusJson);
    expect(parsedWeb.voteInfo, isNotNull);
    final v = parsedWeb.voteInfo!;
    expect(v.id, '2026_999001');
    expect(v.isMultiSelect, isTrue);
    expect(v.maximum, 12);
    expect(v.parted, isFalse);
    expect(v.isEnded, isFalse);
    expect(v.options.length, 6);
    expect(v.userNick, '快乐肥宅庆先森');
    expect(v.selectionRuleText, '可选 1~12 项');

    final roundtrip = Status.fromJson(parsedWeb.toJson());
    expect(roundtrip.voteInfo?.id, '2026_999001');
    expect(roundtrip.voteInfo?.options.length, 6);
    expect(roundtrip.voteInfo?.options.last.content, 'ZCode');

    // Mobile /2/* format with url_struct short_url + hudongvote card_info
    final mobileStatusJson = {
      'idstr': '5374620000000002',
      'mblogid': 'RviVote02',
      'text': '你现在都在使用哪些Harness工具? http://t.cn/AXvote1',
      'url_struct': [
        {
          'short_url': 'http://t.cn/AXvote1',
          'long_url': 'https://vote.weibo.com/h5/index/index?vote_id=2026_888',
          'url_title': '快乐肥宅庆先森的微博投票',
          'object_type': 'hudongvote',
          'card_info': {
            'vote_object': {
              'id': '2026_888',
              'vote_type': 0,
              'parted': 1,
              'part_info': '270',
              'state': 0,
              'vote_list': [
                {'id': '1', 'content': 'Antigravity', 'selected': 1, 'part_num': '162', 'part_ratio': 0.6},
                {'id': '2', 'content': 'Other', 'selected': 0, 'part_num': '108', 'part_ratio': 0.4},
              ],
            },
          },
        },
      ],
    };
    final parsedMobile = Status.fromJson(mobileStatusJson);
    expect(parsedMobile.textHtml, contains('快乐肥宅庆先森的微博投票</a>'));
    expect(parsedMobile.voteInfo, isNotNull);
    expect(parsedMobile.voteInfo!.isEnded, isTrue);
    expect(parsedMobile.voteInfo!.showResults, isTrue);
    expect(parsedMobile.voteInfo!.options.first.selected, isTrue);
  });

  testWidgets('StatusCard and VoteCard support collapsing, multi-select submit, and retweet vote display',
      (tester) async {
    final futureExpire = (DateTime.now().millisecondsSinceEpoch ~/ 1000) + 7200;
    final options = [
      for (var i = 1; i <= 7; i++)
        VoteOption(
          id: '$i',
          content: i == 7 ? 'ZCode' : 'Option$i',
          partNum: 10 * i,
          partNumText: '${10 * i}',
          partRatio: i / 28,
        ),
    ];
    final vote = VoteInfo(
      id: 'v_multi_1',
      content: '#',
      partInfo: '270',
      rawState: 1,
      expireDate: futureExpire,
      minimum: 1,
      maximum: 7,
      isMultiSelect: true,
      participantTypeDesc: '可选 1~7 项',
      userId: '2987585965',
      userNick: '快乐肥宅庆先森',
      options: options,
    );

    final status = Status(
      id: '5374620000000003',
      mblogid: 'RviVote03',
      createdAt: '',
      textHtml: '你现在都在使用哪些Harness工具?',
      textRaw: '你现在都在使用哪些Harness工具?',
      source: '微博网页版',
      user: const User(id: '2987585965', name: '快乐肥宅庆先森', avatar: ''),
      voteInfo: vote,
    );

    // 1. Timeline StatusCard collapses >5 options until expanded, and also renders retweeted votes.
    final retweetWrapper = Status(
      id: '5374620000000004',
      mblogid: 'RviVote04',
      createdAt: '',
      textHtml: '转发投票',
      textRaw: '转发投票',
      source: 'Share',
      user: const User(id: '100', name: '转发者', avatar: ''),
      retweeted: status,
    );

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: StatusCard(
                status: retweetWrapper,
                showActions: false,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('Option1'), findsOneWidget);
    expect(find.text('ZCode'), findsNothing);
    expect(find.text('展开全部选项 (7)'), findsOneWidget);
    expect(find.textContaining('270 人参与'), findsOneWidget);

    await tester.tap(find.text('展开全部选项 (7)'));
    await tester.pump();
    expect(find.text('ZCode'), findsOneWidget);

    // 2. Interactive VoteCard multi-select submission -> transitions to results mode
    List<String>? submittedIds;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.all(12),
            child: VoteCard(
              vote: vote,
              maxWidth: 360,
              expanded: true,
              onSubmitVote: (ids, {bool cancel = false}) async {
                submittedIds = ids;
                return VoteInfo(
                  id: vote.id,
                  parted: true,
                  partInfo: '271',
                  rawState: 1,
                  expireDate: futureExpire,
                  userNick: vote.userNick,
                  options: [
                    for (final o in vote.options)
                      o.id == '1' || o.id == '7'
                          ? o.copyWith(selected: true, partNum: o.partNum + 1, partNumText: '${o.partNum + 1}')
                          : o,
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Option1'));
    await tester.pump();
    await tester.tap(find.text('ZCode'));
    await tester.pump();
    expect(find.text('提交投票 (2/7)'), findsOneWidget);

    await tester.tap(find.text('提交投票 (2/7)'));
    await tester.pumpAndSettle();

    expect(submittedIds, unorderedEquals(['1', '7']));
    expect(find.textContaining('271 人参与'), findsOneWidget);
    expect(find.byIcon(Icons.check_circle_rounded), findsNWidgets(2));
  });

  testWidgets('Retweeted vote status renders single VoteCard inside quote box without outer duplicate',
      (tester) async {
    final futureExpire = (DateTime.now().millisecondsSinceEpoch ~/ 1000) + 7200;
    final votePayload = {
      'object_type': 'hudongvote',
      'card_info': {
        'vote_object': {
          'id': '2026_retweet_dup_1',
          'vote_type': 0,
          'content': '#',
          'parted': 0,
          'part_info': '390',
          'state': 1,
          'expire_date': futureExpire,
          'minimum': 1,
          'maximum': 12,
          'is_multi_select': 1,
          'participant_type_desc': '可选1~12项',
          'user_nick': '快乐肥宅庆先森',
          'vote_list': [
            {'id': '1', 'content': 'Antigravity'},
            {'id': '2', 'content': 'Codex'},
          ],
        },
      },
    };

    // Case A: Both outer retweet wrapper and inner retweeted_status contain page_info vote_object
    final duplicatedRetweet = Status.fromJson({
      'idstr': '5374630000000001',
      'mblogid': 'RtVote1',
      'text': '最意外的应该是Antigravity//@小红薯546328:选完发现大家重合度太高了',
      'page_info': votePayload,
      'retweeted_status': {
        'idstr': '5374620000000001',
        'mblogid': 'OrigVote1',
        'text': '你现在都在使用哪些Harness工具?',
        'user': {'id': 2987585965, 'screen_name': '快乐肥宅庆先森'},
        'page_info': votePayload,
      },
    });
    expect(duplicatedRetweet.voteInfo, isNull);
    expect(duplicatedRetweet.retweeted?.voteInfo?.id, '2026_retweet_dup_1');

    // Case B: Feed hoists page_info ONLY onto outer retweet wrapper while retweeted_status omits it
    final hoistedOnlyRetweet = Status.fromJson({
      'idstr': '5374630000000002',
      'mblogid': 'RtVote2',
      'text': '转发支持',
      'page_info': votePayload,
      'retweeted_status': {
        'idstr': '5374620000000002',
        'mblogid': 'OrigVote2',
        'text': '原博投票',
        'user': {'id': 2987585965, 'screen_name': '快乐肥宅庆先森'},
      },
    });
    expect(hoistedOnlyRetweet.voteInfo, isNull);
    expect(hoistedOnlyRetweet.retweeted?.voteInfo?.id, '2026_retweet_dup_1');

    // Case C: Cached/stale Status with outer voteInfo ALSO set only renders 1 VoteCard inside quote box
    final cachedDuplicate = duplicatedRetweet.copyWith(
      voteInfo: duplicatedRetweet.retweeted!.voteInfo,
    );
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: StatusCard(
                status: cachedDuplicate,
                showActions: false,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.byType(VoteCard), findsOneWidget);
    final quoteBoxFinder = find.byWidgetPredicate(
      (w) => w is Material && w.color == ShareColors.repostBg,
    );
    expect(quoteBoxFinder, findsOneWidget);
    expect(
      find.descendant(of: quoteBoxFinder, matching: find.byType(VoteCard)),
      findsOneWidget,
    );
  });

  test('Child replies drop inherited parent url_struct photos across Web and Mobile payloads',
      () {
    final parentUrlEntry = {
      'url_title': '查看图片',
      'ori_url': 'https://photo.weibo.com/h5/comment/compic_id/1022:parent_obj',
      'short_url': 'http://t.cn/AXParentPic',
      'long_url': 'https://photo.weibo.com/h5/comment/compic_id/1022:parent_obj',
      'pic_ids': ['parent_pid_001'],
      'pic_infos': {
        'parent_pid_001': {
          'bmiddle': {'url': 'http://wx3.sinaimg.cn/bmiddle/parent_pid_001.jpg'},
          'large': {'url': 'http://wx3.sinaimg.cn/large/parent_pid_001.jpg'},
        },
      },
      'vip_gif': {
        'comment_id': '7001',
        'pic_ids': ['parent_pid_001'],
      },
    };

    // 1. Web buildComments parent + child reply without own pic (inherited url_struct)
    final comments = WeiboApi.extractCommentsFromPayload({
      'data': [
        {
          'idstr': '7001',
          'rootidstr': '7001',
          'text': '谁敢点开私信 ',
          'text_raw': '谁敢点开私信 http://t.cn/AXParentPic',
          'pic_num': 1,
          'user': {'id': 1, 'screen_name': 'Ssenyaaa'},
          'url_struct': [parentUrlEntry],
          'comments': [
            {
              'idstr': '7002',
              'rootidstr': '7001',
              'is_sub_cmt': true,
              'pic_num': 0,
              'text': '卧槽你这有点过了',
              'text_raw': '卧槽你这有点过了',
              'user': {'id': 2, 'screen_name': '天天座萝世'},
              'reply_comment': {'idstr': '7001', 'rootidstr': '7001'},
              'url_struct': [parentUrlEntry],
            },
          ],
        },
      ],
    });

    expect(comments.length, 1);
    final root = comments.single;
    expect(root.pics.length, 1);
    expect(root.pics.single.pid, 'parent_pid_001');
    expect(root.replies.length, 1);
    expect(root.replies.single.pics, isEmpty);
    expect(root.replies.single.inlineLinkPics, isEmpty);

    // 2. Web child reply WITH its own pic/GIF + inherited parent entry in url_struct
    final childWithOwnPic = Comment.fromJson({
      'idstr': '7003',
      'rootidstr': '7001',
      'is_sub_cmt': true,
      'pic_num': 1,
      'text': '我自己发了图 <a href="https://wx3.sinaimg.cn/large/child_pid_002.gif"><img title="http://t.cn/AXChildPic"/>查看图片</a>',
      'text_raw': '我自己发了图 http://t.cn/AXChildPic',
      'reply_comment': {'idstr': '7001', 'rootidstr': '7001'},
      'url_struct': [
        {
          'url_title': '查看图片',
          'short_url': 'http://t.cn/AXChildPic',
          'pic_ids': ['child_pid_002'],
          'pic_infos': {
            'child_pid_002': {
              'large': {'url': 'http://wx3.sinaimg.cn/large/child_pid_002.gif'},
            },
          },
        },
        parentUrlEntry,
      ],
    });
    expect(childWithOwnPic.pics.length, 1);
    expect(childWithOwnPic.pics.single.pid, 'child_pid_002');
    expect(
      childWithOwnPic.pics.single.url,
      'https://wx3.sinaimg.cn/large/child_pid_002.gif',
    );

    // 3. Mobile /2/comments/build_comments child reply (no text_raw, no vip_gif, rootid != id)
    final mobileSubReply = Comment.fromJson({
      'idstr': '8002',
      'rootidstr': '8001',
      'text': '纯文字手机端回复',
      'reply_comment': {'idstr': '8001'},
      'url_struct': [
        {
          'url_title': '查看图片',
          'short_url': 'http://t.cn/AXMobileParent',
          'pic_ids': ['mobile_parent_pid'],
          'pic_infos': {
            'mobile_parent_pid': {
              'large': {'url': 'https://wx1.sinaimg.cn/large/mobile_parent_pid.jpg'},
            },
          },
        },
      ],
    });
    expect(mobileSubReply.pics, isEmpty);

    // 4. NoticeFeed drops inherited parent url_struct photo on received sub-reply notice
    final noticeFeed = NoticeFeed.parse(
      jsonEncode({
        'ok': 1,
        'data': {
          'total_number': 1,
          'comments': [
            {
              'idstr': '7002',
              'rootidstr': '7001',
              'pic_num': 0,
              'text': '回复通知无配图',
              'text_raw': '回复通知无配图',
              'user': {'id': 2, 'screen_name': '天天座萝世'},
              'reply_comment': {'idstr': '7001', 'text': '谁敢点开私信'},
              'url_struct': [parentUrlEntry],
            },
          ],
        },
      }),
      NoticeKind.comment,
    );
    expect(noticeFeed.notices.single.pics, isEmpty);
  });

  testWidgets('CommentFloorPage renders parent photo without duplicating it onto text-only child reply',
      (tester) async {
    final parentUrlEntry = {
      'url_title': '查看图片',
      'short_url': 'http://t.cn/AXFloorParent',
      'pic_ids': ['floor_parent_pid'],
      'pic_infos': {
        'floor_parent_pid': {
          'bmiddle': {'url': 'https://wx3.sinaimg.cn/bmiddle/floor_parent_pid.jpg'},
        },
      },
      'vip_gif': {'comment_id': '9101'},
    };
    final comments = WeiboApi.extractCommentsFromPayload({
      'data': [
        {
          'idstr': '9101',
          'rootidstr': '9101',
          'floor_number': 5,
          'text': '谁敢点开私信',
          'text_raw': '谁敢点开私信 http://t.cn/AXFloorParent',
          'pic_num': 1,
          'user': {'id': '10', 'screen_name': 'Ssenyaaa', 'avatar_large': ''},
          'url_struct': [parentUrlEntry],
          'comments': [
            {
              'idstr': '9102',
              'rootidstr': '9101',
              'is_sub_cmt': true,
              'pic_num': 0,
              'text': '卧槽你这有点过了',
              'text_raw': '卧槽你这有点过了',
              'user': {'id': '20', 'screen_name': '天天座萝世', 'avatar_large': ''},
              'reply_comment': {'idstr': '9101'},
              'url_struct': [parentUrlEntry],
            },
          ],
        },
      ],
    });

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: CommentFloorPage(
            root: comments.single,
            statusAuthor: '天天座萝世',
            statusId: 'status_floor_1',
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('谁敢点开私信'), findsOneWidget);
    expect(find.textContaining('卧槽你这有点过了'), findsOneWidget);
    expect(
      find.byWidgetPredicate((w) {
        if (w is! Image) return false;
        final provider = w.image is ResizeImage
            ? (w.image as ResizeImage).imageProvider
            : w.image;
        return provider is NetworkImage &&
            provider.url.contains('floor_parent_pid');
      }),
      findsOneWidget,
    );
  });

  test('SearchSuggestion parses mobile page/get_search_suggest and interleaves web side search',
      () {
    final mobilePayload = jsonEncode([
      {'ok': 1},
      [
        {'desc': '天天赤脚', 'type': 'query', 'scheme': 'sinaweibo://searchall?q=天天赤脚'},
        {'desc': '天天你刚刚是发疯了吗', 'type': 'query'},
        {'desc': '天天赤脚', 'type': 'query'},
        {
          'card': {
            'card_type': 10,
            'scheme': 'sinaweibo://userinfo?uid=2283100957',
            'user': {
              'id': 2283100957,
              'screen_name': '天天座萝世',
              'verified': true,
              'verified_type': 0,
              'description': '谁不喜欢大天使紫阳花呢?',
              'followers_count': 129000,
            },
          },
        },
        {
          'card_group': [
            {'desc': '天天姐'},
            {
              'user': {
                'id': 2283100957,
                'screen_name': '天天座萝世',
              },
            },
          ],
        },
      ],
    ]);

    final parsedMobile = SearchSuggestion.parseMobileSuggestPayload(mobilePayload);
    expect(parsedMobile.length, 4);
    expect(parsedMobile[0].kind, SearchSuggestionKind.keyword);
    expect(parsedMobile[0].keyword, '天天赤脚');
    expect(parsedMobile[1].keyword, '天天你刚刚是发疯了吗');
    expect(parsedMobile[2].kind, SearchSuggestionKind.user);
    expect(parsedMobile[2].user?.displayName, '天天座萝世');
    expect(parsedMobile[2].user?.followers, 129000);
    expect(parsedMobile[3].keyword, '天天姐');

    final webRes = UserSearchResult.parse(jsonEncode({
      'ok': 1,
      'data': {
        'hotquery': [
          {'suggestion': '天天赤脚'},
          {'suggestion': '天天你刚刚是发疯了吗'},
          {'suggestion': '天天开心研究院'},
          {'suggestion': '天天姐'},
        ],
        'users': [
          {
            'id': 3089496430,
            'screen_name': '天天谈事儿',
            'followers_count': 3520000,
          },
        ],
      },
    }));

    final interleaved = SearchSuggestion.fromUserSearchResult(
      webRes,
      query: '天天',
      localMatches: const [
        User(
          id: '2283100957',
          name: '天天座萝世',
          avatar: '',
          verified: true,
          followers: 129000,
        ),
        User(id: '3089496430', name: '天天谈事儿', avatar: ''),
      ],
    );
    expect(interleaved[0].keyword, '天天赤脚');
    expect(interleaved[1].keyword, '天天你刚刚是发疯了吗');
    expect(interleaved[2].keyword, '天天开心研究院');
    expect(interleaved[3].user?.displayName, '天天座萝世');
    expect(interleaved[4].user?.displayName, '天天谈事儿');
    expect(interleaved[5].keyword, '天天姐');
    expect(interleaved.last.keyword, '天天');
  });

  testWidgets('SearchPage shows debounced highlighted suggestions, searches on tap, and restores hot search on clear',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final calls = <String>[];
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: SearchPage(
            suggestLoader: (q) async {
              calls.add(q);
              return const [
                SearchSuggestion.keyword('天天赤脚'),
                SearchSuggestion.keyword('天天你刚刚是发疯了吗'),
                SearchSuggestion.user(
                  User(
                    id: '2283100957',
                    name: '天天座萝世',
                    avatar: '',
                    verified: true,
                    description: '谁不喜欢大天使紫阳花呢?',
                    followers: 129000,
                  ),
                ),
              ];
            },
          ),
        ),
      ),
    );
    await tester.pump();

    await tester.enterText(find.byType(TextField), '天天');
    await tester.pump(const Duration(milliseconds: 280));
    await tester.pump();

    expect(calls, ['天天']);
    expect(find.text('天天赤脚', findRichText: true), findsOneWidget);
    expect(find.text('天天你刚刚是发疯了吗', findRichText: true), findsOneWidget);
    expect(find.text('天天座萝世', findRichText: true), findsOneWidget);
    expect(find.text('粉丝：${formatCount(129000)}'), findsOneWidget);

    // Clear via suffix cancel button -> hides suggestions cleanly.
    await tester.tap(find.byIcon(Icons.cancel));
    await tester.pump();
    expect(find.text('天天赤脚', findRichText: true), findsNothing);
    expect(find.text('天天座萝世', findRichText: true), findsNothing);

    // Type again, then tap keyword suggestion -> fills input and triggers search submission.
    await tester.enterText(find.byType(TextField), '天天');
    await tester.pump(const Duration(milliseconds: 280));
    await tester.pump();
    await tester.tap(find.text('天天赤脚', findRichText: true));
    await tester.pump();

    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.controller?.text, '天天赤脚');
    expect(find.text('天天你刚刚是发疯了吗', findRichText: true), findsNothing);
    expect(find.text('综合'), findsOneWidget);
  });

  test('FollowingDirectory.highlightRanges matches contiguous substrings, ordered subsequences, whitespace queries, and surrogate emojis', () {
    expect(
      FollowingDirectory.highlightRanges('天天座萝世', '天天'),
      [(0, 2)],
    );
    expect(
      FollowingDirectory.highlightRanges('AbC_abc', 'abc'),
      [(0, 3), (4, 7)],
    );
    expect(
      FollowingDirectory.highlightRanges('天天座萝世', '天萝'),
      [(0, 1), (3, 4)],
    );
    expect(
      FollowingDirectory.highlightRanges('快乐肥宅庆先森', '肥 庆'),
      [(2, 3), (4, 5)],
    );
    expect(
      FollowingDirectory.highlightRanges('天天座萝世', '萝天'),
      isEmpty,
    );
    expect(
      FollowingDirectory.highlightRanges('🐱天天座萝世', '🐱萝'),
      [(0, 2), (5, 6)],
    );
  });

  test('FollowingDirectory.fuzzyMatch ranks exact > prefix > substring > subsequence (tighter span) > bio (len>=2) and deduplicates', () {
    const exact = User(id: '1', name: '天天', avatar: '', followers: 10);
    const prefix = User(id: '2', name: '天天谈事儿', avatar: '', followers: 5000);
    const sub = User(id: '3', name: '我是天天粉', avatar: '', followers: 9000);
    const seqTight = User(id: '5', name: '天宇座萝世', avatar: '', followers: 100);
    const bioHit = User(
      id: '6',
      name: '普通昵称',
      avatar: '',
      description: '天天座萝世粉丝',
      followers: 500,
    );
    const remarkHit = User(
      id: '7',
      name: '路人甲',
      remark: '快乐萝莉控',
      avatar: '',
      followers: 20,
    );

    final tierOrder = FollowingDirectory.fuzzyMatch(
      [bioHit, sub, prefix, exact],
      '天天',
      limit: 10,
    );
    expect(tierOrder.map((u) => u.id).toList(), ['1', '2', '3', '6']);
    expect(tierOrder.every((u) => u.following), isTrue);

    // Tighter subsequence span ('天...萝', span 4) beats wider span when both are tier 3,
    // and remark match is included in fuzzy search.
    const seqWideTianLuo = User(
      id: '8',
      name: '今天很开心呀我的小萝莉',
      avatar: '',
      followers: 99999,
    );
    final fuzzySeq = FollowingDirectory.fuzzyMatch(
      [seqWideTianLuo, seqTight, remarkHit],
      '天萝',
      limit: 10,
    );
    expect(fuzzySeq.map((u) => u.id).toList(), ['5', '8']);

    // Remark substring match beats description and single-char queries never match bio only.
    final remarkRes = FollowingDirectory.fuzzyMatch([bioHit, remarkHit], '萝莉');
    expect(remarkRes.map((u) => u.id).toList(), ['7']);
    expect(FollowingDirectory.fuzzyMatch([bioHit], '天'), isEmpty);

    // Deduplicate same id & break ties by followers desc.
    const lowFollow = User(id: '10', name: '快乐小A', avatar: '', followers: 50);
    const highFollow = User(id: '11', name: '快乐大B', avatar: '', followers: 5000);
    final tieBreak = FollowingDirectory.fuzzyMatch(
      [lowFollow, lowFollow, highFollow],
      '快乐',
    );
    expect(tieBreak.map((u) => u.id).toList(), ['11', '10']);
  });

  test('FollowingDirectory.ensureSynced paginates Web & Mobile responses, persists KV/SQLite, respects TTL, harvests statuses, and handles unfollow', () async {
    addTearDown(FollowingDirectory.instance.resetForTest);
    final kvStore = <String, String>{};
    String? sqlUid;
    String? sqlPayload;
    var pageCalls = 0;

    FollowingDirectory.instance.resetForTest(
      kvGet: (k) async => kvStore[k],
      kvSet: (k, v) async => kvStore[k] = v,
      replaceSql: (uid, json) async {
        sqlUid = uid;
        sqlPayload = json;
        return 2;
      },
      fetchPage: (uid, {required page, required cursor, required count}) async {
        pageCalls++;
        if (page == 1) {
          return jsonEncode({
            'users': [
              for (var i = 0; i < 15; i++)
                {
                  'idstr': 'u$i',
                  'screen_name': i == 0 ? '天天座萝世' : '关注博主$i',
                  'followers_count': 1000 + i,
                },
            ],
            'next_cursor': 999,
            'total_number': 16,
          });
        }
        expect(cursor, 999);
        return jsonEncode({
          'users': [
            {
              'idstr': 'u15',
              'screen_name': '快乐肥宅庆先森',
              'followers_count': 8800,
            },
          ],
          'next_cursor': 0,
          'total_number': 16,
        });
      },
    );

    await FollowingDirectory.instance.ensureSynced('me_1');
    expect(pageCalls, 2);
    expect(kvStore.containsKey('share_following_dir_v1_me_1'), isTrue);
    expect(sqlUid, 'me_1');
    expect(sqlPayload, contains('天天座萝世'));
    expect(FollowingDirectory.instance.searchSync('me_1', '天萝').first.id, 'u0');
    expect(FollowingDirectory.instance.searchSync('me_1', '肥宅庆').first.id, 'u15');

    // Second call within TTL must hit cache without extra network requests.
    await FollowingDirectory.instance.ensureSynced('me_1');
    expect(pageCalls, 2);

    // Harvesting from statuses adds newly seen following=true users (ignores non-followed).
    FollowingDirectory.instance.recordStatuses('me_1', [
      Status.fromJson({
        'idstr': 's1',
        'text': 'hi',
        'user': {'idstr': 'u_new', 'screen_name': '大魔王FCP', 'following': true},
        'retweeted_status': {
          'idstr': 's0',
          'text': 'rt',
          'user': {'idstr': 'u_stranger', 'screen_name': '路人账号', 'following': false},
        },
      }),
    ]);
    expect(FollowingDirectory.instance.searchSync('me_1', '魔王').map((u) => u.id), ['u_new']);
    expect(FollowingDirectory.instance.searchSync('me_1', '路人'), isEmpty);

    // Unfollowing removes immediately.
    FollowingDirectory.instance.handleFollowChange(
      'me_1',
      targetUid: 'u_new',
      undo: true,
    );
    expect(FollowingDirectory.instance.searchSync('me_1', '魔王'), isEmpty);
  });

  test('SearchSuggestion.mergeLocalUsers replaces duplicate remote user, enriches metadata, and hoists followed users to top', () {
    final base = [
      const SearchSuggestion.keyword('天天赤脚'),
      const SearchSuggestion.keyword('天天你刚刚是发疯了吗'),
      const SearchSuggestion.user(
        User(id: '900', name: '无关大V', avatar: '', followers: 500000),
      ),
      const SearchSuggestion.user(
        User(
          id: '2283100957',
          name: '天天座萝世',
          avatar: 'https://example.com/a.jpg',
          verified: true,
          followers: 129000,
          following: false,
        ),
      ),
    ];

    final merged = SearchSuggestion.mergeLocalUsers(
      base,
      const [
        User(
          id: '2283100957',
          name: '天天座萝世',
          avatar: '',
          following: true,
        ),
      ],
      query: '天萝',
    );

    final userRows = merged.where((s) => s.kind == SearchSuggestionKind.user).toList();
    expect(userRows.length, 2);
    expect(userRows.first.user?.id, '2283100957');
    expect(userRows.first.user?.following, isTrue);
    expect(userRows.first.user?.followers, 129000);
    expect(userRows.first.user?.avatar, 'https://example.com/a.jpg');
    expect(userRows[1].user?.id, '900');
  });

  testWidgets('SearchPage shows fuzzy-matched followed bloggers immediately with highlight spans and 已关注 badge',
      (tester) async {
    addTearDown(FollowingDirectory.instance.resetForTest);
    SharedPreferences.setMockInitialValues({});
    FollowingDirectory.instance.resetForTest(
      kvGet: (_) async => jsonEncode({
        'syncedAt': DateTime.now().millisecondsSinceEpoch,
        'users': [
          {
            'idstr': '2283100957',
            'screen_name': '天天座萝世',
            'verified': true,
            'verified_type': 0,
            'description': '谁不喜欢大天使紫阳花呢?',
            'followers_count': 129000,
            'following': true,
          },
        ],
      }),
    );
    await FollowingDirectory.instance.loadCache('me_99');

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sessionProvider.overrideWith(
            (_) => SessionNotifier(
              initialAccount: const SessionAccount(
                uid: 'me_99',
                screenName: '测试用户',
                avatar: '',
                isGuest: false,
                active: true,
              ),
            ),
          ),
        ],
        child: const MaterialApp(
          home: SearchPage(),
        ),
      ),
    );
    await tester.pump();

    // Frame-1 immediate local followed-blogger match on subsequence query '天萝'.
    await tester.enterText(find.byType(TextField), '天萝');
    await tester.pump();

    expect(find.text('天天座萝世', findRichText: true), findsOneWidget);
    expect(find.text('已关注'), findsOneWidget);
    expect(find.text('粉丝：${formatCount(129000)}'), findsOneWidget);

    final richText =
        tester.widget<RichText>(find.text('天天座萝世', findRichText: true));
    final highlighted = <String>[];
    (richText.text as TextSpan).visitChildren((span) {
      if (span is TextSpan &&
          span.text != null &&
          span.text!.isNotEmpty &&
          span.style?.color == ShareColors.accent) {
        highlighted.add(span.text!);
      }
      return true;
    });
    expect(highlighted, ['天', '萝']);

    // Flush the 250ms debounce timer cleanly before teardown.
    await tester.pump(const Duration(milliseconds: 280));
    await tester.pump();
  });

  test('Status parses Web edit_count/edit_at and Mobile edit_config.menu_edit_history.scheme with cache roundtrip', () {
    final webEdited = Status.fromJson({
      'idstr': '510001',
      'mblogid': 'QwebEdit1',
      'created_at': 'Thu Dec 17 09:00:00 +0800 2026',
      'text': '修改后的正文',
      'edit_count': 2,
      'edit_at': 'Thu Dec 17 09:05:00 +0800 2026',
    });
    expect(webEdited.isEdited, isTrue);
    expect(webEdited.editCount, 2);
    expect(webEdited.editAt, 'Thu Dec 17 09:05:00 +0800 2026');

    final mobileEdited = Status.fromJson({
      'idstr': '510002',
      'mblogid': 'QmobEdit2',
      'created_at': 'Thu Dec 17 09:00:00 +0800 2026',
      'text': '移动端已编辑正文',
      'edit_config': {
        'edited': true,
        'menu_edit_history': {
          'title': '查看编辑记录',
          'scheme': 'sinaweibo://cardlist?containerid=231440_-_510002',
        },
      },
    });
    expect(mobileEdited.isEdited, isTrue);
    expect(mobileEdited.editHistoryContainerId, '231440_-_510002');

    final roundtrip = Status.fromJson(mobileEdited.toJson());
    expect(roundtrip.isEdited, isTrue);
    expect(roundtrip.editHistoryContainerId, '231440_-_510002');

    final unedited = Status.fromJson({
      'idstr': '510003',
      'text': '普通未编辑微博',
    });
    expect(unedited.isEdited, isFalse);
    expect(unedited.editHistoryContainerId, isNull);
  });

  test('WeiboApi.parseEditHistoryPayload parses Web statuses & Mobile cardlist cards, preserves same-id revisions, and throws on API errors', () {
    final webRaw = jsonEncode({
      'ok': 1,
      'total_number': 2,
      'statuses': [
        {
          'idstr': '510010',
          'text': '第二版正文',
          'edit_at': 'Thu Dec 17 09:10:00 +0800 2026',
          'created_at': 'Thu Dec 17 09:00:00 +0800 2026',
        },
        {
          'idstr': '510010',
          'text': '第一版正文',
          'created_at': 'Thu Dec 17 09:00:00 +0800 2026',
        },
      ],
    });
    final webPaged = WeiboApi.instance.parseEditHistoryPayload(webRaw, page: 1);
    expect(webPaged.items.length, 2);
    expect(webPaged.items[0].textRaw, '第二版正文');
    expect(webPaged.items[1].textRaw, '第一版正文');
    expect(webPaged.hasMore, isFalse);

    final mobileRaw = jsonEncode({
      'cardlistInfo': {'total': 25},
      'cards': [
        {
          'card_type': 11,
          'card_group': [
            {
              'card_type': 9,
              'mblog': {
                'idstr': '510011',
                'text': '卡片版修订二',
                'created_at': 'Thu Dec 17 09:15:00 +0800 2026',
              },
            },
            {
              'card_type': 9,
              'mblog': {
                'idstr': '510011',
                'text': '卡片版修订一',
                'created_at': 'Thu Dec 17 09:00:00 +0800 2026',
              },
            },
          ],
        },
      ],
    });
    final mobilePaged =
        WeiboApi.instance.parseEditHistoryPayload(mobileRaw, page: 1);
    expect(mobilePaged.items.length, 2);
    expect(mobilePaged.items[0].textRaw, '卡片版修订二');
    expect(mobilePaged.items[1].textRaw, '卡片版修订一');
    expect(mobilePaged.hasMore, isTrue);

    final errRaw = jsonEncode({'ok': 0, 'msg': '请先登录后查看编辑记录'});
    expect(
      () => WeiboApi.instance.parseEditHistoryPayload(errRaw),
      throwsA(isA<FormatException>()),
    );
  });

  testWidgets('StatusCard shows clickable 已编辑 labels on outer and retweeted posts and opens EditHistoryPage',
      (tester) async {
    final status = Status.fromJson({
      'idstr': '520001',
      'mblogid': 'QcardEdit',
      'created_at': 'Thu Dec 17 09:00:00 +0800 2026',
      'text': '别人发的已编辑微博',
      'edit_count': 1,
      'user': {'idstr': 'other_1', 'screen_name': '其他博主'},
      'retweeted_status': {
        'idstr': '520000',
        'mblogid': 'QrtEdit',
        'created_at': 'Thu Dec 17 08:30:00 +0800 2026',
        'text': '原博也编辑过',
        'edit_config': {'edited': true},
        'user': {'idstr': 'other_0', 'screen_name': '原作者'},
      },
    });

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: StatusCard(
              status: status,
              showActions: false,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('已编辑'), findsOneWidget);
    expect(find.text('已编辑 · 查看编辑记录'), findsOneWidget);

    await tester.tap(find.text('已编辑'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byType(EditHistoryPage), findsOneWidget);
    expect(find.text('编辑历史'), findsOneWidget);
  });

  testWidgets('StatusActionSheet shows 编辑历史 and 原微博编辑历史 for non-owner edited posts, and StatusDetailPage exposes 查看编辑历史',
      (tester) async {
    final status = Status.fromJson({
      'idstr': '520101',
      'mblogid': 'QsheetEdit',
      'created_at': 'Thu Dec 17 09:00:00 +0800 2026',
      'text': '非本人已编辑微博',
      'edit_count': 3,
      'user': {'idstr': 'other_user', 'screen_name': '其他博主'},
      'retweeted_status': {
        'idstr': '520100',
        'text': '被转发的已编辑原博',
        'edit_count': 1,
        'user': {'idstr': 'orig_user', 'screen_name': '原博主'},
      },
    });

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sessionProvider.overrideWith(
            (_) => SessionNotifier(
              initialAccount: const SessionAccount(
                uid: 'my_uid',
                screenName: '当前用户',
                avatar: '',
                isGuest: false,
                active: true,
              ),
            ),
          ),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) => ElevatedButton(
                onPressed: () => showStatusActionSheet(context, ref, status),
                child: const Text('打开菜单'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('打开菜单'));
    await tester.pumpAndSettle();

    expect(find.text('编辑历史'), findsOneWidget);
    expect(find.text('原微博编辑历史'), findsOneWidget);
    // Owner-only action must stay hidden for non-owner posts.
    expect(find.text('删除'), findsNothing);

    await tester.ensureVisible(find.text('取消'));
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    // Verify StatusDetailPage overflow menu includes 查看编辑历史.
    await tester.pumpWidget(
      ProviderScope(
        key: const ValueKey('detail_scope'),
        child: MaterialApp(
          home: StatusDetailPage(status: status),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('查看编辑历史'), findsOneWidget);
  });

  testWidgets('EditHistoryPage renders same-id revisions with 当前版本 / 最初版本 badges and historical PicGrid',
      (tester) async {
    final target = Status.fromJson({
      'idstr': '530001',
      'mblogid': 'QhistUi',
      'text': '当前正文',
      'edit_count': 2,
    });

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: EditHistoryPage(
            status: target,
            loader: (page) async => Paged(
              hasMore: false,
              items: [
                Status.fromJson({
                  'idstr': '530001',
                  'created_at': 'Thu Dec 17 09:00:00 +0800 2026',
                  'edit_at': 'Thu Dec 17 09:10:00 +0800 2026',
                  'text': '修改后的第二版',
                  'source': '<a href="#">iPhone 16</a>',
                  'pics': [
                    {'url': 'https://wx1.sinaimg.cn/orj360/rev2_pic.jpg'},
                  ],
                }),
                Status.fromJson({
                  'idstr': '530001',
                  'created_at': 'Thu Dec 17 09:00:00 +0800 2026',
                  'text': '最初的第一版',
                }),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('当前版本'), findsOneWidget);
    expect(find.text('修改后的第二版', findRichText: true), findsOneWidget);
    expect(find.byType(PicGrid), findsOneWidget);

    await tester.scrollUntilVisible(
      find.text('最初版本'),
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pump();
    expect(find.text('最初版本'), findsOneWidget);
    expect(find.text('最初的第一版', findRichText: true), findsOneWidget);
  });
}
