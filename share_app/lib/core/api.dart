import 'dart:convert';
import 'dart:isolate';

import '../src/rust/api/web_api.dart' as rust;
import 'dm.dart';
import 'emotions.dart';
import 'following_directory.dart';
import 'groups.dart';
import 'models.dart';
import 'notice.dart';
import 'share_core.dart';
import 'stopic.dart';
import 'user_search.dart';

/// Everything the UI needs from the Rust core, already parsed into view models.
class WeiboApi {
  WeiboApi._();

  static final WeiboApi instance = WeiboApi._();

  bool get _useDual => ShareCore.instance.isInitialized;

  // -------------------------------------------------------------------------
  // Bootstrap / session
  // -------------------------------------------------------------------------

  Future<void> init(String dataDir) => rust.initCore(dataDir: dataDir);

  Future<SessionAccount?> currentAccount() async {
    final dto = await rust.currentAccount();
    return dto == null ? null : SessionAccount.fromDto(dto);
  }

  Future<List<SessionAccount>> accounts() async {
    final webList = (await rust.accounts()).map(SessionAccount.fromDto).toList();
    if (!_useDual) return webList;
    try {
      final activeUid = ShareCore.instance.lastInit?.activeUid ?? '';
      final sqlList = await ShareCore.instance.accounts();
      final byUid = <String, SessionAccount>{
        for (final w in webList) w.uid: w,
      };
      for (final s in sqlList) {
        final existing = byUid[s.uid];
        byUid[s.uid] = SessionAccount(
          uid: s.uid,
          screenName: s.name.isNotEmpty
              ? s.name
              : (existing?.screenName.isNotEmpty == true ? existing!.screenName : s.uid),
          avatar: s.avatar.isNotEmpty ? s.avatar : (existing?.avatar ?? ''),
          isGuest: false,
          active: s.uid == activeUid || s.isActive || (existing?.active ?? false),
        );
      }
      return byUid.values.toList();
    } catch (_) {
      return webList;
    }
  }

  /// Creates an anonymous session so the app can show public content before login.
  Future<void> ensureGuestSession() async {
    if (await rust.isLoggedIn()) return;
    await rust.guestLogin();
  }

  Future<SessionAccount> loginWithCookie(String cookie) async {
    final dto = await rust.loginWithCookie(cookie: cookie);
    return SessionAccount.fromDto(dto);
  }

  Future<SessionAccount> syncAccountCookie({
    required String uid,
    required String screenName,
    required String avatar,
    required String cookie,
  }) async {
    final dto = await rust.syncAccountCookie(
      uid: uid,
      screenName: screenName,
      avatar: avatar,
      cookie: cookie,
    );
    return SessionAccount.fromDto(dto);
  }

  Future<void> logout() => rust.logout();

  Future<void> switchAccount(String uid) async {
    await rust.switchAccount(uid: uid);
  }

  Future<void> removeAccount(String uid) => rust.removeAccount(uid: uid);

  Future<bool> isLoggedIn() => rust.isLoggedIn();

  // -------------------------------------------------------------------------
  // Timelines
  // -------------------------------------------------------------------------

  Future<Paged<Status>> homeTimeline({
    String? maxId,
    int count = 20,
    int page = 1,
  }) async {
    final effectivePage =
        (maxId != null && maxId.isNotEmpty && maxId != '0') ? 1 : page;
    if (_useDual) {
      final raw = await ShareCore.instance.friendsTimelineDualRaw(
        maxId: maxId,
        count: count,
        page: effectivePage,
      );
      return _parseTimelineAsync(raw, sortChronologically: true);
    }
    final raw = await rust.homeTimeline(maxId: maxId, count: count);
    return _parseTimelineAsync(raw, sortChronologically: true);
  }

  Future<Paged<Status>> cachedHome() async {
    final raw = await rust.cachedHomeTimeline();
    if (raw == null || raw.isEmpty) return const Paged(items: [], hasMore: false);
    return _parseTimelineAsync(raw, hasMore: false, sortChronologically: true);
  }

  Future<Paged<Status>> hotTimeline({String? maxId, int count = 20}) async {
    if (_useDual) {
      final raw = await ShareCore.instance.hotTimelineDualRaw(
        maxId: maxId,
        count: count,
      );
      return _parseTimelineAsync(raw);
    }
    final raw = await rust.hotTimeline(maxId: maxId, count: count);
    return _parseTimelineAsync(raw);
  }

  /// 分组时间线 —— 全部关注 / 好友圈 / 自定义分组。
  Future<Paged<Status>> feedTimeline({
    required String gid,
    String? maxId,
    int count = 20,
    int page = 1,
  }) async {
    final isHot = gid == 'hot' || gid == '102803';
    final effectivePage =
        (maxId != null && maxId.isNotEmpty && maxId != '0') ? 1 : page;
    if (_useDual) {
      if (isHot) {
        return hotTimeline(maxId: maxId, count: count);
      }
      final listId = (gid.isEmpty || gid == 'all' || gid == 'friends') ? null : gid;
      final raw = await ShareCore.instance.friendsTimelineDualRaw(
        listId: listId,
        maxId: maxId,
        count: count,
        page: effectivePage,
      );
      return _parseTimelineAsync(raw, sortChronologically: true);
    }
    final raw = await rust.feedTimeline(gid: gid, maxId: maxId, count: count);
    return _parseTimelineAsync(raw, sortChronologically: !isHot);
  }

  static const int _isolateParseThreshold = 4096;

  static Paged<Status> _parseLikedStatusesRaw(String raw, int page) {
    final json = decodeObject(raw);
    final data = json['data'];
    final list = (data is Map ? data['list'] : null) as List? ??
        (json['statuses'] as List?) ??
        (json['cards'] as List?) ??
        const [];
    final items = _extractStatusesFromListStatic(list);
    final total = (data is Map ? jsonNullableInt(data['total']) : null) ??
        jsonNullableInt(json['total_number']) ??
        0;
    return Paged(
      items: items,
      maxId: '${page + 1}',
      hasMore: items.length >= 10 && (total == 0 || page * 10 < total),
    );
  }

  /// 我赞过的微博。
  Future<Paged<Status>> likedStatuses(String uid, {int page = 1}) async {
    final raw = _useDual
        ? await ShareCore.instance.likedStatusesDual(uid, page: page)
        : await rust.likedStatuses(uid: uid, page: page);
    return raw.length >= _isolateParseThreshold
        ? Isolate.run(() => _parseLikedStatusesRaw(raw, page))
        : _parseLikedStatusesRaw(raw, page);
  }

  /// 删除自己的微博。
  Future<void> deleteStatus(String id) =>
      _useDual ? ShareCore.instance.deleteStatusDual(id) : rust.deleteStatus(id: id);

  /// 谁赞了这条微博（详情页「赞」Tab）。
  Future<List<User>> statusLikers(String id, {int page = 1, int count = 20}) async {
    final raw = _useDual
        ? await ShareCore.instance.likersDual(id, page: page, count: count)
        : await rust.statusLikers(id: id, page: page, count: count);
    return raw.length >= _isolateParseThreshold
        ? Isolate.run(() => extractLikersFromPayload(decodeObject(raw)))
        : extractLikersFromPayload(decodeObject(raw));
  }

  static List<User> extractLikersFromPayload(Map<String, dynamic> json) {
    final data = json['data'];
    final candidates = <dynamic>[
      data,
      if (data is Map) data['data'],
      if (data is Map) data['users'],
      if (data is Map) data['list'],
      json['users'],
      json['attitudes'],
    ];
    List<dynamic>? list;
    for (final c in candidates) {
      if (c is List && c.isNotEmpty) {
        list = c;
        break;
      }
    }
    if (list == null) return const [];
    final users = <User>[];
    for (final e in list) {
      if (e is Map<String, dynamic>) {
        final nested = e['user'];
        users.add(User.fromJson(nested is Map<String, dynamic> ? nested : e));
      }
    }
    return users;
  }

  /// 主页内搜索某人的微博 —— 优先原版 Share `/2/searchall`，回退 `/ajax/profile/searchblog`。
  Future<Paged<Status>> searchProfile(String uid, String q, {int page = 1}) async {
    final raw = await rust.searchProfile(uid: uid, q: q, page: page);
    return raw.length >= _isolateParseThreshold
        ? Isolate.run(() => _parseSearchProfilePayloadStatic(raw, page: page))
        : _parseSearchProfilePayloadStatic(raw, page: page);
  }

  /// 解析主页内搜索响应（兼容 `/2/searchall` 与 Web `ajax/profile/searchblog`）。
  Paged<Status> parseSearchProfilePayload(String raw, {int page = 1}) =>
      _parseSearchProfilePayloadStatic(raw, page: page);

  static Paged<Status> _parseSearchProfilePayloadStatic(String raw, {int page = 1}) {
    final json = decodeObject(raw);
    final data = json['data'];
    final list = (json['statuses'] as List?) ??
        (json['cards'] as List?) ??
        (data is Map ? (data['list'] ?? data['statuses'] ?? data['cards']) as List? : null) ??
        (data is List ? data : null) ??
        const [];
    final items = _extractStatusesFromListStatic(list);
    final cardInfo = json['cardlistInfo'];
    final sinceId = (cardInfo is Map ? cardInfo['since_id'] : null)?.toString() ??
        json['since_id']?.toString() ??
        (data is Map ? data['since_id']?.toString() : null);
    final total = jsonInt(
      (cardInfo is Map ? cardInfo['total'] : null) ??
          (data is Map ? data['total'] : null) ??
          json['total_number'],
    );
    final explicitHasMore = json['hasmore'] == true;
    final hasMore = items.isNotEmpty &&
        (explicitHasMore ||
            (sinceId != null && sinceId.isNotEmpty && sinceId != '0') ||
            (total > 0 && page * 20 < total) ||
            items.length >= 10);
    return Paged(
      items: items,
      maxId: '$page',
      hasMore: hasMore,
    );
  }

  /// 新增粉丝 —— `data.new_follows` 是用户数组。
  Future<List<User>> newFollowers(
    String uid, {
    int page = 1,
    int count = 20,
    int newFollowerCount = 0,
  }) async {
    final raw = await rust.newFollowers(
      uid: uid,
      page: page,
      count: count,
      newFollowerCount: newFollowerCount,
    );
    final json = decodeObject(raw);
    final data = json['data'];
    final list = data is Map
        ? (data['new_follows'] ?? data['followers'] ?? data['users'])
        : data;
    if (list is! List) return const [];
    return list
        .whereType<Map<String, dynamic>>()
        .map((e) {
          final nested = e['user'];
          return User.fromJson(nested is Map<String, dynamic> ? nested : e);
        })
        .toList();
  }

  /// 解析编辑历史响应（兼容 Web `/ajax/statuses/editHistory` 与 Mobile `/2/cardlist`）。
  Paged<Status> parseEditHistoryPayload(String raw, {int page = 1}) {
    final json = decodeObject(raw);
    final data = json['data'];
    final listCandidates = <dynamic>[
      json['statuses'],
      if (data is Map) ...[data['statuses'], data['list'], data['cards']],
      if (data is List) data,
      json['cards'],
    ];
    List<dynamic> rawList = const [];
    for (final c in listCandidates) {
      if (c is List && c.isNotEmpty) {
        rawList = c;
        break;
      }
    }
    var items = _extractStatusesFromList(rawList);
    if (items.isEmpty && rawList.isNotEmpty) {
      // Fallback for minimal revision maps that carry text / edit_at without user/created_at.
      final fallbackItems = <Status>[];
      for (final entry in rawList) {
        if (entry is! Map) continue;
        final map = Map<String, dynamic>.from(entry);
        final nested = map['mblog'] ?? map['status'];
        final target =
            nested is Map ? Map<String, dynamic>.from(nested) : map;
        if (target['text'] != null ||
            target['edit_at'] != null ||
            target['created_at'] != null) {
          fallbackItems.add(Status.fromJson(target));
        }
      }
      items = fallbackItems;
    }

    if (items.isEmpty) {
      final okVal = json['ok'];
      final errno = json['errno'];
      final msg =
          '${json['errmsg'] ?? json['msg'] ?? json['error'] ?? ''}'.trim();
      if ((okVal != null && jsonInt(okVal, 1) <= 0) ||
          errno != null ||
          msg.isNotEmpty) {
        throw FormatException(msg.isNotEmpty ? msg : '获取编辑历史失败');
      }
    }

    final cardInfo = json['cardlistInfo'];
    final sinceId = (cardInfo is Map ? cardInfo['since_id'] : null)?.toString() ??
        (data is Map ? data['since_id']?.toString() : null);
    final total = jsonInt(
      json['total_number'] ??
          (data is Map ? (data['total_number'] ?? data['total']) : null) ??
          (cardInfo is Map ? cardInfo['total'] : null),
    );
    final hasMore = items.isNotEmpty &&
        ((sinceId != null && sinceId.isNotEmpty && sinceId != '0') ||
            (total > 0 && page * items.length < total) ||
            (total == 0 && items.length >= 15));
    return Paged(
      items: items,
      maxId: '${page + 1}',
      hasMore: hasMore,
    );
  }

  /// 编辑历史（兼容仅传入 mid 的旧调用方）。
  Future<List<Status>> editHistory(String mid, {int page = 1}) async {
    final res = await editHistoryPaged(mid: mid, page: page);
    return res.items;
  }

  /// 分页获取编辑历史，支持 Web `/ajax/statuses/editHistory` 与 Mobile `/2/cardlist`。
  Future<Paged<Status>> editHistoryPaged({
    required String mid,
    String? mblogid,
    String? containerId,
    int page = 1,
  }) async {
    final numericMid =
        mid.trim().isNotEmpty ? mid.trim() : (mblogid?.trim() ?? '');
    var cid = containerId?.trim() ?? '';
    if (numericMid.isEmpty && cid.isEmpty) {
      return const Paged(items: [], hasMore: false);
    }

    Future<Paged<Status>> tryWeb() async {
      final raw = await rust.editHistory(mid: numericMid, page: page);
      return parseEditHistoryPayload(raw, page: page);
    }

    Future<Paged<Status>> tryMobile(String targetCid) async {
      final raw = await ShareCore.instance.mobileGetRaw('cardlist', {
        'containerid': targetCid,
        'page': '$page',
        'count': '20',
      });
      return parseEditHistoryPayload(raw, page: page);
    }

    final hasMobileGsid = await _hasActiveMobileGsid();
    Object? lastError;

    if (hasMobileGsid && cid.isNotEmpty && _useDual) {
      try {
        final mobileRes = await tryMobile(cid);
        if (mobileRes.items.isNotEmpty) return mobileRes;
      } catch (e) {
        lastError = e;
      }
      if (numericMid.isNotEmpty) {
        try {
          return await tryWeb();
        } catch (e) {
          lastError ??= e;
        }
      }
      if (lastError != null) throw lastError;
      return const Paged(items: [], hasMore: false);
    }

    if (numericMid.isNotEmpty) {
      try {
        final webRes = await tryWeb();
        if (webRes.items.isNotEmpty) return webRes;
      } catch (e) {
        lastError = e;
      }
    }

    if (_useDual) {
      if (cid.isEmpty && page == 1 && numericMid.isNotEmpty) {
        try {
          final fresh = await status(numericMid);
          cid = fresh.editHistoryContainerId ?? '';
        } catch (_) {}
      }
      if (cid.isNotEmpty) {
        try {
          return await tryMobile(cid);
        } catch (e) {
          lastError ??= e;
        }
      }
    }

    if (lastError != null) throw lastError;
    return const Paged(items: [], hasMore: false);
  }

  /// 按 `Status` 获取编辑历史（自动提取数字 `id` 与移动端的 `editHistoryContainerId`）。
  Future<Paged<Status>> editHistoryForStatus(
    Status target, {
    int page = 1,
  }) =>
      editHistoryPaged(
        mid: target.id,
        mblogid: target.mblogid,
        containerId: target.editHistoryContainerId,
        page: page,
      );

  /// 机器翻译，返回译文纯文本。
  Future<({String text, String source})> translate(String idstr,
      {String locale = 'zh'}) async {
    final raw = _useDual
        ? await ShareCore.instance.translateStatusDual(idstr, locale: locale)
        : await rust.translateStatus(idstr: idstr, locale: locale);
    final json = decodeObject(raw);
    final ok = jsonInt(json['ok'], 1);
    if (ok <= 0 && json['data'] == null) {
      throw FormatException('${json['msg'] ?? '翻译失败'}');
    }
    final data = json['data'];
    final text = data is String
        ? data
        : (data is Map ? '${data['trans'] ?? data['text'] ?? data['translation'] ?? ''}' : '${json['trans'] ?? ''}');
    if (text.trim().isEmpty) {
      throw FormatException('${json['msg'] ?? '暂无可用翻译'}');
    }
    return (
      text: text,
      source: '${(data is Map ? data['source'] : null) ?? json['source'] ?? ''}',
    );
  }

  static Set<String> _collectAdIds(Map<String, dynamic> root) {
    final ids = <String>{};
    for (final key in const ['advertises', 'ad']) {
      final arr = root[key];
      if (arr is! List) continue;
      for (final entry in arr) {
        if (entry is Map) {
          final id = '${entry['idstr'] ?? entry['id'] ?? entry['mid'] ?? ''}'.trim();
          if (id.isNotEmpty && id != '0') ids.add(id);
        } else {
          final id = '$entry'.trim();
          if (id.isNotEmpty && id != '0') ids.add(id);
        }
      }
    }
    return ids;
  }

  static bool _isPromotedJson(
    Map<String, dynamic> target, {
    Set<String> adIds = const {},
  }) {
    if (target['is_ad'] == true) return true;
    final id = '${target['idstr'] ?? target['id'] ?? ''}'.trim();
    if (id.isNotEmpty && adIds.contains(id)) return true;
    final promo = target['promotion'];
    if (promo is Map) {
      if (promo['is_ad'] == true || promo['type'] == 'ad') return true;
      final adtype = '${promo['adtype'] ?? ''}'.trim();
      if (adtype.isNotEmpty && adtype != '0' && adtype != 'false') return true;
    }
    const adLabels = ['广告', '推荐', '关注了', '大家', '最近', '同城', '兴趣推荐', '热推'];
    final typename = '${target['mblogtypename'] ?? ''}'.trim();
    if (typename.isNotEmpty && adLabels.any(typename.contains)) return true;
    final titleObj = target['title'];
    final titleText = titleObj is Map ? '${titleObj['text'] ?? ''}'.trim() : '';
    if (titleText.isNotEmpty && adLabels.any(titleText.contains)) return true;
    return false;
  }

  List<Status> _extractStatusesFromList(
    List<dynamic> list, {
    bool dropAds = false,
    Set<String> adIds = const {},
  }) =>
      _extractStatusesFromListStatic(list, dropAds: dropAds, adIds: adIds);

  static List<Status> _extractStatusesFromListStatic(
    List<dynamic> list, {
    bool dropAds = false,
    Set<String> adIds = const {},
  }) {
    final nonAds = <Status>[];
    final all = <Status>[];
    for (final e in list) {
      if (e is! Map<String, dynamic>) continue;
      final cardGroup = e['card_group'];
      if (cardGroup is List) {
        final nestedItems = _extractStatusesFromListStatic(
          cardGroup,
          dropAds: dropAds,
          adIds: adIds,
        );
        nonAds.addAll(nestedItems);
        all.addAll(nestedItems);
        continue;
      }
      final nested = e['mblog'] ?? e['status'];
      final target = nested is Map<String, dynamic> ? nested : e;
      final looksLikeStatus = nested is Map<String, dynamic> ||
          target['created_at'] != null ||
          target['user'] is Map ||
          target['reposts_count'] != null;
      if (!looksLikeStatus) continue;
      final s = Status.fromJson(target);
      if (s.id.isEmpty) continue;
      all.add(s);
      if (!dropAds || !_isPromotedJson(target, adIds: adIds)) {
        nonAds.add(s);
      }
    }
    return nonAds.isNotEmpty ? nonAds : all;
  }

  static bool _isAsciiDigits(String s) {
    if (s.isEmpty) return false;
    for (var i = 0; i < s.length; i++) {
      final c = s.codeUnitAt(i);
      if (c < 0x30 || c > 0x39) return false;
    }
    return true;
  }

  static String _stripLeadingZeros(String s) {
    var i = 0;
    while (i < s.length - 1 && s.codeUnitAt(i) == 0x30) {
      i++;
    }
    return i == 0 ? s : s.substring(i);
  }

  static void sortStatusesChronologically(List<Status> items) {
    items.sort((a, b) {
      final aTrim = a.id.trim();
      final bTrim = b.id.trim();
      final aDigits = _isAsciiDigits(aTrim);
      final bDigits = _isAsciiDigits(bTrim);
      if (aDigits && bDigits) {
        final aNorm = _stripLeadingZeros(aTrim);
        final bNorm = _stripLeadingZeros(bTrim);
        if (bNorm.length != aNorm.length) {
          return bNorm.length.compareTo(aNorm.length);
        }
        return bNorm.compareTo(aNorm);
      }
      if (aDigits != bDigits) return bDigits ? 1 : -1;
      return bTrim.compareTo(aTrim);
    });
  }

  Paged<Status> parseTimelinePayload(
    String raw, {
    bool hasMore = true,
    bool sortChronologically = false,
  }) =>
      _parseTimelineStatic(
        raw,
        hasMore: hasMore,
        sortChronologically: sortChronologically,
      );

  Future<Paged<Status>> _parseTimelineAsync(
    String raw, {
    bool hasMore = true,
    bool sortChronologically = false,
  }) {
    if (raw.length < _isolateParseThreshold) {
      return Future<Paged<Status>>.value(
        _parseTimelineStatic(
          raw,
          hasMore: hasMore,
          sortChronologically: sortChronologically,
        ),
      );
    }
    return Isolate.run(
      () => _parseTimelineStatic(
        raw,
        hasMore: hasMore,
        sortChronologically: sortChronologically,
      ),
    );
  }

  static Paged<Status> _parseTimelineStatic(
    String raw, {
    bool hasMore = true,
    bool sortChronologically = false,
  }) {
    final json = decodeObject(raw);
    final data = json['data'];
    final list = (json['statuses'] as List?) ??
        (data is Map ? (data['list'] as List?) : null) ??
        (json['cards'] as List?) ??
        const [];
    final adIds = _collectAdIds(json);
    final items = _extractStatusesFromListStatic(
      list,
      dropAds: sortChronologically,
      adIds: adIds,
    );
    if (sortChronologically && items.length > 1) {
      sortStatusesChronologically(items);
    }

    var next = (json['max_id_str'] ?? json['max_id'] ?? json['next_cursor'])?.toString();
    if ((next == null || next.isEmpty || next == '0') && data is Map) {
      next = data['since_id']?.toString();
    }
    if ((next == null || next.isEmpty || next == '0') &&
        json['hasmore'] == true &&
        items.isNotEmpty) {
      next = items.last.id;
    }
    final cleanNext = (next == null || next.isEmpty || next == '0') ? null : next;
    final cardPage = (json['cardlistInfo'] is Map)
        ? json['cardlistInfo']['since_id']?.toString()
        : null;
    final resolvedNext = cleanNext ??
        ((cardPage != null && cardPage.isNotEmpty && cardPage != '0')
            ? cardPage
            : (hasMore && items.length >= 15 ? items.last.id : null));
    return Paged(
      items: items,
      maxId: resolvedNext,
      hasMore: hasMore && items.isNotEmpty && resolvedNext != null && resolvedNext != '0',
    );
  }

  // -------------------------------------------------------------------------
  // Detail
  // -------------------------------------------------------------------------

  Future<Status> status(String id) async {
    final raw = _useDual
        ? await ShareCore.instance.statusShowDual(id)
        : await rust.statusShow(id: id);
    final obj = decodeObject(raw);
    final payload = (obj['data'] is Map<String, dynamic> &&
            obj['idstr'] == null &&
            obj['id'] == null)
        ? obj['data'] as Map<String, dynamic>
        : obj;
    final parsed = Status.fromJson(payload);
    if (parsed.id.isEmpty && parsed.mblogid.isEmpty) {
      final msg = '${obj['msg'] ?? obj['error'] ?? obj['errmsg'] ?? ''}'.trim();
      throw FormatException(msg.isNotEmpty ? msg : '未能解析微博详情');
    }
    return expandStatusLongText(parsed);
  }

  /// Ensures long statuses (and their quoted retweeted status if long) carry full untruncated text.
  /// Fetches both in parallel when both require expansion.
  Future<Status> expandStatusLongText(Status status) async {
    final needSelf = status.id.isNotEmpty && _needsLongTextExpand(status);
    final rt = status.retweeted;
    final needRt = rt != null && rt.id.isNotEmpty && _needsLongTextExpand(rt);
    if (!needSelf && !needRt) return status;

    final futures = await Future.wait<String?>([
      needSelf
          ? longText(status.id).catchError((_) => '')
          : Future<String?>.value(null),
      needRt
          ? longText(rt.id).catchError((_) => '')
          : Future<String?>.value(null),
    ]);

    var result = status;
    final selfFull = futures[0];
    if (selfFull != null && selfFull.isNotEmpty && selfFull.length >= result.textRaw.length) {
      result = result.copyWith(
        textHtml: selfFull,
        textRaw: RichTextParser.toPlain(selfFull),
        isLongText: false,
      );
    }
    final rtFull = futures[1];
    if (rt != null && rtFull != null && rtFull.isNotEmpty && rtFull.length >= rt.textRaw.length) {
      result = result.copyWith(
        retweeted: rt.copyWith(
          textHtml: rtFull,
          textRaw: RichTextParser.toPlain(rtFull),
          isLongText: false,
        ),
      );
    }
    return result;
  }

  static bool _needsLongTextExpand(Status status) {
    if (status.isLongText) return true;
    final raw = status.textRaw.trimRight();
    return raw.endsWith('全文') || status.textHtml.contains('全文</a>');
  }

  Future<String> longText(String id) =>
      _useDual ? ShareCore.instance.statusLongtextDual(id) : rust.statusLongText(id: id);

  static Paged<Comment> _parseCommentsRaw(String raw, int flow) {
    final json = decodeObject(raw);
    final items = extractCommentsFromPayload(json, flow: flow);
    final rawNext = json['max_id_str'] ?? json['max_id'] ?? json['next_cursor'];
    final next = rawNext?.toString();
    final hasValidCursor = next != null && next.isNotEmpty && next != '0';
    return Paged(
      items: items,
      maxId: hasValidCursor ? next : null,
      hasMore: hasValidCursor && items.isNotEmpty,
    );
  }

  Future<Paged<Comment>> comments({
    required String statusId,
    required String authorUid,
    int flow = 0,
    String? maxId,
    int count = 20,
    int page = 1,
  }) async {
    final raw = _useDual
        ? await ShareCore.instance.commentsDual(
            statusId,
            authorUid: authorUid,
            flow: flow,
            maxId: maxId,
            page: page,
            count: count,
          )
        : await rust.comments(
            statusId: statusId,
            uid: authorUid,
            flow: flow,
            maxId: maxId,
            count: count,
          );
    return raw.length >= _isolateParseThreshold
        ? Isolate.run(() => _parseCommentsRaw(raw, flow))
        : _parseCommentsRaw(raw, flow);
  }

  /// Parses comments from any mobile (`/2/comments/build_comments` `root_comments`
  /// / `datas`, `/2/comments/show` `comments`) or web (`/ajax/statuses/buildComments`
  /// `data`) response without letting an empty sibling array block non-empty ones.
  static List<Comment> extractCommentsFromPayload(
    Map<String, dynamic> json, {
    int flow = 0,
  }) {
    final items = <Comment>[];
    for (final key in const ['root_comments', 'data', 'comments']) {
      final list = json[key];
      if (list is List && list.isNotEmpty) {
        for (final rawItem in list) {
          final e = jsonMap(rawItem);
          if (e == null) continue;
          if (e['text'] != null || e['user'] != null || e['id'] != null) {
            items.add(Comment.fromJson(e));
          }
        }
        if (items.isNotEmpty) return items;
      }
    }
    if (json['datas'] is List) {
      for (final rawEntry in (json['datas'] as List)) {
        final e = jsonMap(rawEntry);
        if (e == null) continue;
        final target = jsonMap(e['data']) ?? e;
        if (target['text'] != null || target['user'] != null || target['id'] != null) {
          items.add(Comment.fromJson(target));
        }
      }
      if (items.isNotEmpty) return items;
    }
    if (flow == 0 && json['hot_comments'] is List) {
      for (final rawItem in (json['hot_comments'] as List)) {
        final e = jsonMap(rawItem);
        if (e != null) {
          items.add(Comment.fromJson(e));
        }
      }
    }
    return items;
  }

  /// Forwarding list of a status.
  Future<({List<Status> items, String tip})> repostList(
    String statusId, {
    int page = 1,
  }) async {
    final raw = _useDual
        ? await ShareCore.instance.repostListDual(statusId, page: page)
        : await rust.reposts(statusId: statusId, page: page);
    return raw.length >= _isolateParseThreshold
        ? Isolate.run(() => _extractRepostsFromPayloadStatic(decodeObject(raw)))
        : _extractRepostsFromPayloadStatic(decodeObject(raw));
  }

  ({List<Status> items, String tip}) extractRepostsFromPayload(
    Map<String, dynamic> json,
  ) =>
      _extractRepostsFromPayloadStatic(json);

  static ({List<Status> items, String tip}) _extractRepostsFromPayloadStatic(
    Map<String, dynamic> json,
  ) {
    final data = json['data'];
    final candidates = <dynamic>[
      json['reposts'],
      json['hot_reposts'],
      data,
      if (data is Map) data['list'],
      if (data is Map) data['reposts'],
      if (data is Map) data['data'],
      json['datas'],
    ];
    List<dynamic> picked = const [];
    for (final c in candidates) {
      if (c is List && c.isNotEmpty) {
        picked = c;
        break;
      }
    }
    final items = _extractStatusesFromListStatic(picked);
    final tip = '${json['empty_tip'] ?? json['hot_desc'] ?? ''}';
    return (items: items, tip: tip == 'null' ? '' : tip);
  }

  static Paged<Comment> _parseRepliesRaw(String raw, int flow) {
    final json = decodeObject(raw);
    var items = extractCommentsFromPayload(json, flow: flow);
    if (items.isEmpty) {
      final rootObj = json['rootComment'] ?? json['root_comment'];
      if (rootObj is Map) {
        final rootParsed = Comment.fromJson(Map<String, dynamic>.from(rootObj));
        items = rootParsed.replies;
      }
    }
    final rawNext = json['max_id_str'] ?? json['max_id'] ?? json['next_cursor'];
    final next = rawNext?.toString();
    final hasValidCursor = next != null && next.isNotEmpty && next != '0';
    return Paged(
      items: items,
      maxId: hasValidCursor ? next : null,
      hasMore: hasValidCursor && items.isNotEmpty,
    );
  }

  Future<List<Comment>> replies(
    String commentId, {
    String? maxId,
    int flow = 0,
    int count = 20,
  }) async {
    final paged = await repliesPaged(
      commentId,
      maxId: maxId,
      flow: flow,
      count: count,
    );
    return paged.items;
  }

  /// Paginated floor/child replies (跟评 / 楼中楼) supporting both mobile
  /// `/2/comments/build_comments?fetch_level=1` and web `ajax/statuses/buildComments`.
  Future<Paged<Comment>> repliesPaged(
    String commentId, {
    String? maxId,
    int flow = 0,
    int count = 20,
  }) async {
    final raw = _useDual
        ? await ShareCore.instance.commentRepliesDual(
            commentId,
            maxId: maxId,
            flow: flow,
            count: count,
          )
        : await rust.commentReplies(commentId: commentId, maxId: maxId);
    return raw.length >= _isolateParseThreshold
        ? Isolate.run(() => _parseRepliesRaw(raw, flow))
        : _parseRepliesRaw(raw, flow);
  }

  // -------------------------------------------------------------------------
  // Interactions
  // -------------------------------------------------------------------------

  Future<void> like(String statusId, bool undo) => _useDual
      ? ShareCore.instance.likeDual(statusId, undo: undo)
      : rust.like(statusId: statusId, undo: undo);

  Future<void> favorite(String statusId, bool undo) => _useDual
      ? ShareCore.instance.favoriteDual(statusId, undo: undo)
      : rust.favorite(statusId: statusId, undo: undo);

  /// Submits (or cancels, on Web cookie sessions) a poll vote and returns the
  /// updated [VoteInfo] payload from `vote_object`.
  Future<VoteInfo?> voteStatus(
    String voteId,
    List<String> optionIds, {
    String? ext,
    bool cancel = false,
    String fallbackTitle = '',
  }) async {
    final raw = await ShareCore.instance.voteStatusDual(
      voteId,
      optionIds.join(','),
      ext: ext,
      cancel: cancel,
    );
    final json = decodeObject(raw);
    final updated = VoteInfo.tryFromVoteObject(
      json['vote_object'] ?? json['data']?['vote_object'] ?? json,
      fallbackTitle: fallbackTitle,
    );
    if (updated != null && updated.errorMsg.isNotEmpty) {
      throw StateError(updated.errorMsg);
    }
    return updated;
  }

  Future<void> repost(String statusId, String text, {bool alsoComment = false}) =>
      _useDual
          ? ShareCore.instance.repostDual(statusId, text, alsoComment: alsoComment)
          : rust.repost(statusId: statusId, text: text, alsoComment: alsoComment);

  Future<void> comment(String statusId, String text) => _useDual
      ? ShareCore.instance.commentCreateDual(statusId, text)
      : rust.createComment(statusId: statusId, text: text);

  Future<void> commentReply(String statusId, String commentId, String text) async {
    if (_useDual) {
      await ShareCore.instance.commentReplyDual(statusId, commentId, text);
      return;
    }
    await rust.createComment(statusId: statusId, text: text);
  }

  Future<void> likeComment(String commentId, {bool undo = false}) async {
    if (_useDual) {
      await ShareCore.instance.commentLikeDual(commentId, undo: undo);
      return;
    }
    await rust.like(statusId: commentId, undo: undo);
  }

  Future<void> publish(
    String text, {
    int visible = 0,
    String picIds = '',
    String tail = '',
  }) =>
      _useDual
          ? ShareCore.instance.publishDual(
              text,
              visible: visible,
              picIds: picIds,
              tail: tail,
            )
          : rust.publish(text: text, visible: visible, picIds: picIds);

  // -------------------------------------------------------------------------
  // Discovery
  // -------------------------------------------------------------------------

  Future<List<HotSearchItem>> hotSearch() async {
    final categories = await hotSearchCategories();
    if (categories.isNotEmpty && categories.first.items.isNotEmpty) {
      return categories.first.items;
    }
    return const [];
  }

  /// Fetches Hot Search categories matching Share's `HotSearchActivity`:
  /// Tab 0 `实时热搜`, dynamic mobile `channel_list` bands if available, plus
  /// curated topic categories derived from Sina's live `hot_band`.
  Future<List<HotSearchCategory>> hotSearchCategories() async {
    if (!_useDual) {
      final raw = await rust.hotSearch();
      if (raw.length >= _isolateParseThreshold) {
        return Isolate.run(() {
          final json = decodeObject(raw);
          final items = _parseWebHotList(json['data']?['realtime'] as List?);
          return [HotSearchCategory(id: 'realtimehot', title: '实时热搜', items: items)];
        });
      }
      final json = decodeObject(raw);
      final items = _parseWebHotList(json['data']?['realtime'] as List?);
      return [HotSearchCategory(id: 'realtimehot', title: '实时热搜', items: items)];
    }
    final raw = await ShareCore.instance.hotSearchBandsDual();
    return raw.length >= _isolateParseThreshold
        ? Isolate.run(() => parseHotSearchCategoriesPayload(decodeObject(raw)))
        : parseHotSearchCategoriesPayload(decodeObject(raw));
  }

  Future<List<HotSearchItem>> hotSearchCategoryItems(HotSearchCategory cat) async {
    if (cat.items.isNotEmpty) return cat.items;
    final cid = cat.containerid?.trim() ?? '';
    if (cid.isEmpty || !_useDual) return const [];
    final raw = await ShareCore.instance.cardlist(cid, page: 1);
    return _parseMobileHotCards(raw);
  }

  static List<HotSearchCategory> parseHotSearchCategoriesPayload(
    Map<String, dynamic> payload,
  ) {
    final mobile = payload['mobile'];
    final band = payload['band'];
    final realtime = payload['realtime'];

    final bandList = (band is Map && band['data'] is Map)
        ? (band['data']['band_list'] as List?)
        : null;
    final realtimeList = (realtime is Map && realtime['data'] is Map)
        ? (realtime['data']['realtime'] as List?)
        : null;

    var primaryItems = _parseWebHotList(bandList);
    if (primaryItems.isEmpty) {
      primaryItems = _parseWebHotList(realtimeList);
    }
    if (primaryItems.isEmpty && mobile is Map<String, dynamic>) {
      primaryItems = _parseMobileHotCards(mobile);
    }

    final categories = <HotSearchCategory>[
      HotSearchCategory(id: 'realtimehot', title: '实时热搜', items: primaryItems),
    ];

    final seenTitles = <String>{'实时热搜'};
    if (mobile is Map<String, dynamic>) {
      final info = mobile['cardlistInfo'];
      final channels = info is Map ? info['channel_list'] : null;
      if (channels is List) {
        for (final ch in channels) {
          if (ch is! Map) continue;
          final name = '${ch['name'] ?? ch['title'] ?? ''}'.trim();
          final cid = '${ch['containerid'] ?? ''}'.trim();
          if (name.isEmpty || cid.isEmpty || !seenTitles.add(name)) continue;
          categories.add(HotSearchCategory(
            id: cid,
            title: name,
            containerid: cid,
            items: const [],
          ));
        }
      }
    }

    if (primaryItems.isNotEmpty) {
      final buckets = <String, List<HotSearchItem>>{
        '要闻社会': [],
        '文娱': [],
        '财经': [],
        '科技数码': [],
        '体育电竞': [],
        '生活': [],
      };
      for (final item in primaryItems) {
        final bucket = _classifyHotCategory(item.category);
        if (bucket != null) {
          final list = buckets[bucket]!;
          list.add(HotSearchItem(
            rank: list.length + 1,
            word: item.word,
            hot: item.hot,
            label: item.label,
            category: item.category,
          ));
        }
      }
      for (final entry in buckets.entries) {
        if (entry.value.isEmpty || !seenTitles.add(entry.key)) continue;
        categories.add(HotSearchCategory(
          id: 'band_${entry.key}',
          title: entry.key,
          items: entry.value,
        ));
      }
    }
    return categories;
  }

  static String? _classifyHotCategory(String rawCategory) {
    final c = rawCategory.trim();
    if (c.isEmpty) return null;
    if (c.contains('财经') || c.contains('股市') || c.contains('金融')) return '财经';
    if (c.contains('文娱') ||
        c.contains('艺人') ||
        c.contains('剧集') ||
        c.contains('综艺') ||
        c.contains('电影') ||
        c.contains('音乐') ||
        c.contains('明星') ||
        c.contains('动漫') ||
        c.contains('演出')) {
      return '文娱';
    }
    if (c.contains('电竞') || c.contains('游戏') || c.contains('体育') || c.contains('赛事')) {
      return '体育电竞';
    }
    if (c.contains('科技') || c.contains('互联网') || c.contains('数码') || c.contains('AI') || c.contains('手机')) {
      return '科技数码';
    }
    if (c.contains('时政') || c.contains('新闻') || c.contains('国际') || c.contains('社会') || c.contains('民生') || c.contains('法律') || c.contains('军事')) {
      return '要闻社会';
    }
    return '生活';
  }

  static List<HotSearchItem> _parseWebHotList(List<dynamic>? list) {
    if (list == null || list.isEmpty) return const [];
    final items = <HotSearchItem>[];
    for (final e in list) {
      if (e is! Map) continue;
      final word = '${e['word'] ?? e['note'] ?? ''}'.trim();
      if (word.isEmpty) continue;
      final rawLabel = '${e['label_name'] ?? e['icon_desc'] ?? ''}'.trim();
      items.add(HotSearchItem(
        rank: items.length + 1,
        word: word,
        hot: jsonInt(e['num']),
        label: rawLabel,
        category: '${e['category'] ?? e['flag_desc'] ?? ''}'.trim(),
      ));
    }
    return items;
  }

  static List<HotSearchItem> _parseMobileHotCards(Map<String, dynamic> json) {
    final cards = json['cards'] as List? ?? const [];
    final items = <HotSearchItem>[];
    void visit(List<dynamic> list) {
      for (final c in list) {
        if (c is! Map) continue;
        final cg = c['card_group'];
        if (cg is List) {
          visit(cg);
          continue;
        }
        final word = '${c['desc'] ?? c['title_sub'] ?? ''}'.trim();
        if (word.isEmpty || word.contains('查看完整热搜') || word.contains('更多热搜')) continue;
        final extr = '${c['desc_extr'] ?? ''}'.replaceAll(RegExp(r'[^\d]'), '');
        final icon = '${c['icon'] ?? ''}';
        var label = '';
        if (icon.contains('hot_')) label = '热';
        if (icon.contains('new_')) label = '新';
        if (icon.contains('boil_')) label = '沸';
        if (icon.contains('boom_')) label = '爆';
        items.add(HotSearchItem(
          rank: items.length + 1,
          word: word,
          hot: int.tryParse(extr) ?? 0,
          label: label,
        ));
      }
    }
    visit(cards);
    return items;
  }

  static Paged<Status> _parseSearchStatusesRaw(String raw, int page) {
    final json = decodeObject(raw);
    final list = (json['statuses'] as List?) ?? (json['cards'] as List?) ?? const [];
    final items = _extractStatusesFromListStatic(list);
    return Paged(items: items, maxId: '$page', hasMore: items.isNotEmpty);
  }

  Future<Paged<Status>> search(String keyword, {int page = 1}) async {
    final raw = _useDual
        ? await ShareCore.instance.searchStatusesDual(keyword, page: page)
        : await rust.search(keyword: keyword, page: page);
    return raw.length >= _isolateParseThreshold
        ? Isolate.run(() => _parseSearchStatusesRaw(raw, page))
        : _parseSearchStatusesRaw(raw, page);
  }

  static ({List<Status> statuses, List<User> users, bool hasMore})
      _parseSearchTypedStatusesRaw(String raw, String type) {
    final json = decodeObject(raw);
    final list = (json['statuses'] as List?) ?? (json['cards'] as List?) ?? const [];
    var items = _extractStatusesFromListStatic(list);
    if (type == 'pic') {
      items = items
          .where((s) => s.pics.isNotEmpty || (s.retweeted?.pics.isNotEmpty ?? false))
          .toList();
    } else if (type == 'video') {
      final onlyVideo = items
          .where((s) => s.isVideo || (s.retweeted?.isVideo ?? false))
          .toList();
      if (onlyVideo.isNotEmpty) items = onlyVideo;
    }
    return (
      statuses: items,
      users: const <User>[],
      hasMore: list.isNotEmpty,
    );
  }

  /// Categorized search matching `SearchActivity`: `all`, `realtime`, `user`, `pic`, `video`.
  Future<({List<Status> statuses, List<User> users, bool hasMore})> searchTyped(
    String keyword, {
    String type = 'all',
    int page = 1,
  }) async {
    if (type == 'user') {
      if (_useDual) {
        final raw = await ShareCore.instance.searchTypedDual(
          keyword,
          searchType: 'user',
          page: page,
        );
        final users = raw.length >= _isolateParseThreshold
            ? await Isolate.run(() {
                final json = decodeObject(raw);
                final rawUsers = (json['users'] as List?) ??
                    (json['data'] is Map ? (json['data']['users'] as List?) : null) ??
                    const [];
                return rawUsers
                    .whereType<Map>()
                    .map((e) => User.fromJson(Map<String, dynamic>.from(e)))
                    .where((u) => u.id.isNotEmpty || u.name.isNotEmpty)
                    .toList();
              })
            : (() {
                final json = decodeObject(raw);
                final rawUsers = (json['users'] as List?) ??
                    (json['data'] is Map ? (json['data']['users'] as List?) : null) ??
                    const [];
                return rawUsers
                    .whereType<Map>()
                    .map((e) => User.fromJson(Map<String, dynamic>.from(e)))
                    .where((u) => u.id.isNotEmpty || u.name.isNotEmpty)
                    .toList();
              })();
        if (users.isNotEmpty) {
          return (statuses: const <Status>[], users: users, hasMore: users.length >= 10);
        }
      }
      final fallback = await searchUsers(keyword);
      return (
        statuses: const <Status>[],
        users: fallback.users,
        hasMore: false,
      );
    }

    final reqType = type == 'pic' ? 'all' : type;
    final raw = _useDual
        ? await ShareCore.instance.searchTypedDual(
            keyword,
            searchType: reqType,
            page: page,
          )
        : await rust.search(keyword: keyword, page: page);
    return raw.length >= _isolateParseThreshold
        ? Isolate.run(() => _parseSearchTypedStatusesRaw(raw, type))
        : _parseSearchTypedStatusesRaw(raw, type);
  }

  /// Nickname -> uid, for tapping an `@名字` inside rich text.
  Future<String?> userIdByName(String name) async {
    if (_useDual) {
      try {
        final mob = await ShareCore.instance.mobileGet('profile', {'screen_name': name});
        final user = User.fromProfilePayload(mob);
        if (user != null && user.id.isNotEmpty) return user.id;
      } catch (_) {}
    }
    final raw = await rust.resolveNickname(name: name);
    final json = decodeObject(raw);
    final user = json['data']?['user'];
    if (user is List && user.isNotEmpty) {
      final first = user.first;
      if (first is Map) {
        final uid = first['uid'] ?? first['id'];
        if (uid != null) return '$uid';
      }
    }
    return null;
  }

  Future<User?> profile(String uid) async {
    final raw = _useDual
        ? await ShareCore.instance.userProfileDual(uid)
        : await rust.userProfile(uid: uid);
    return User.fromProfilePayload(decodeObject(raw));
  }

  static Paged<Status> _parseUserStatusesRaw(String raw, int page) {
    final json = decodeObject(raw);
    final data = json['data'];
    final list = (data is Map ? data['list'] : null) as List? ??
        (json['statuses'] as List?) ??
        (json['cards'] as List?) ??
        const [];
    final items = _extractStatusesFromListStatic(list);
    final nextCursor = (json['max_id_str'] ?? json['max_id'] ?? json['next_cursor'])?.toString() ??
        (data is Map ? data['since_id']?.toString() : null);
    final hasNext = items.isNotEmpty &&
        ((nextCursor != null && nextCursor.isNotEmpty && nextCursor != '0') ||
            items.length >= 15);
    return Paged(
      items: items,
      maxId: (nextCursor != null && nextCursor.isNotEmpty && nextCursor != '0')
          ? nextCursor
          : (items.isNotEmpty ? items.last.id : '$page'),
      hasMore: hasNext,
    );
  }

  Future<Paged<Status>> userStatuses(
    String uid, {
    int page = 1,
    int feature = 0,
    String? maxId,
  }) async {
    final raw = _useDual
        ? await ShareCore.instance.userTimelineDual(
            uid,
            maxId: maxId,
            page: page,
            feature: feature,
          )
        : await rust.userStatuses(uid: uid, page: page, feature: feature);
    return raw.length >= _isolateParseThreshold
        ? Isolate.run(() => _parseUserStatusesRaw(raw, page))
        : _parseUserStatusesRaw(raw, page);
  }

  Future<void> follow(String uid, bool undo) async {
    if (_useDual) {
      await ShareCore.instance.followDual(uid, undo: undo);
    } else {
      await rust.follow(uid: uid, undo: undo);
    }
    final activeUid = ShareCore.instance.lastInit?.activeUid ?? '';
    FollowingDirectory.instance.handleFollowChange(
      activeUid,
      targetUid: uid,
      undo: undo,
    );
  }

  // -------------------------------------------------------------------------
  // 收藏 / 图片上传
  // -------------------------------------------------------------------------

  static Paged<Status> _parseFavoritesRaw(String raw, int page) {
    final json = decodeObject(raw);
    final list = (json['data'] as List?) ?? (json['favorites'] as List?) ?? const [];
    final items = _extractStatusesFromListStatic(list);
    final count = jsonNullableInt(json['count']) ??
        jsonNullableInt(json['total_number']) ??
        items.length;
    return Paged(
      items: items,
      maxId: '$page',
      hasMore: items.isNotEmpty && count > 0,
    );
  }

  Future<Paged<Status>> favorites({int page = 1}) async {
    final raw = _useDual
        ? await ShareCore.instance.favoritesDual(page: page)
        : await rust.favorites(page: page);
    return raw.length >= _isolateParseThreshold
        ? Isolate.run(() => _parseFavoritesRaw(raw, page))
        : _parseFavoritesRaw(raw, page);
  }

  /// Uploads one picture and returns the `pid` for `publish(picIds:)`.
  Future<String> uploadPicture(List<int> bytes, String filename, String mime) async {
    if (_useDual) {
      try {
        final res = await ShareCore.instance.mobileUploadPic(
          bytes,
          filename: filename,
          mime: mime,
        );
        final pid = '${res['pic_id'] ?? res['pid'] ?? ''}';
        if (pid.isNotEmpty) return pid;
      } catch (_) {}
    }
    return rust.uploadPicture(bytes: bytes, filename: filename, mime: mime);
  }

  // -------------------------------------------------------------------------
  // 分组 / 表情 / 用户搜索
  // -------------------------------------------------------------------------

  Future<GroupSet> groups() async {
    final raw = _useDual ? await ShareCore.instance.groupsDual() : await rust.groups();
    return GroupSet.parse(raw);
  }

  static const _emoticonFlatKvKey = 'share_emoticons_flat_v1';
  EmoticonSet? _emoticonCache;
  Future<void>? _warmingEmotions;

  /// Loads cached online emoticons immediately and fetches `/ajax/statuses/config`
  /// in the background so modern emojis (`[淡淡的]` etc.) render right away.
  Future<void> warmEmotions() async {
    if (!EmoticonRegistry.instance.isEmpty) return;
    _warmingEmotions ??= _doWarmEmotions();
    return _warmingEmotions;
  }

  Future<void> _doWarmEmotions() async {
    try {
      if (_useDual) {
        final cached = await ShareCore.instance.kvGet(_emoticonFlatKvKey);
        if (cached != null && cached.isNotEmpty) {
          final pairs = cached.length >= _isolateParseThreshold
              ? await Isolate.run(() => EmoticonRegistry.decodeFlatJsonMap(cached))
              : EmoticonRegistry.decodeFlatJsonMap(cached);
          if (pairs.isNotEmpty) {
            EmoticonRegistry.instance.registerPairs(pairs);
          }
        }
      }
      if (EmoticonRegistry.instance.isEmpty) {
        await emotions();
      }
    } catch (_) {
      // Best effort: never block startup when offline or rate-limited.
    } finally {
      _warmingEmotions = null;
    }
  }

  /// 表情配置（约 750KB，进程内只取一次，后台 isolate 解析，同时写入 EmoticonRegistry 与本地 KV 缓存）。
  Future<EmoticonSet> emotions({bool refresh = false}) async {
    final cached = _emoticonCache;
    if (cached != null && !refresh) {
      EmoticonRegistry.instance.registerSet(cached);
      return cached;
    }
    final raw = await rust.emotions();
    final set = raw.length >= 16384
        ? await Isolate.run(() => EmoticonSet.parse(raw))
        : EmoticonSet.parse(raw);
    if (!set.isEmpty) {
      _emoticonCache = set;
      EmoticonRegistry.instance.registerSet(set);
      if (_useDual) {
        ShareCore.instance
            .kvSet(_emoticonFlatKvKey, EmoticonRegistry.instance.exportFlatJson())
            .catchError((_) {});
      }
    }
    return set;
  }

  /// 用户 / 话题联想。
  Future<UserSearchResult> searchUsers(String keyword) async {
    final query = keyword.trim();
    if (query.isEmpty) return UserSearchResult.empty;
    return UserSearchResult.parse(await rust.searchUsers(keyword: query));
  }

  Future<bool> _hasActiveMobileGsid() async {
    if (!_useDual) return false;
    final cached = ShareCore.instance.cachedHasActiveMobileGsid;
    if (cached != null) return cached;
    try {
      final list = await ShareCore.instance.accounts();
      final activeUid = ShareCore.instance.lastInit?.activeUid ?? '';
      final has = list.any(
        (a) =>
            a.hasGsid &&
            (a.isActive || (activeUid.isNotEmpty && a.uid == activeUid)),
      );
      ShareCore.instance.setCachedHasActiveMobileGsid(has);
      return has;
    } catch (_) {
      return false;
    }
  }

  /// 搜索实时联想：
  /// 1. 优先模糊匹配本地已关注的博主（内存 + SQLite KV + FOLLOWER 表）；
  /// 2. 拥有移动端 `gsid` 时优先走 `/2/page/get_search_suggest`，
  ///    Web Cookie / OAuth 账号优先走已同步 Cookie 的 Web `/ajax/side/search`，
  ///    避免游客 `gsid` 屏蔽登录态关注关系联想；
  /// 3. 将命中的关注博主置顶并去重合并。
  Future<List<SearchSuggestion>> searchSuggestions(
    String keyword, {
    String? localUid,
  }) async {
    final query = keyword.trim();
    if (query.isEmpty) return const [];

    final trimmedLocal = localUid?.trim() ?? '';
    final uid = trimmedLocal.isNotEmpty
        ? trimmedLocal
        : (ShareCore.instance.lastInit?.activeUid ?? '');

    var localUsers = uid.isNotEmpty
        ? await FollowingDirectory.instance.search(uid, query, limit: 5)
        : const <User>[];

    if (localUsers.isEmpty && _useDual && uid.isNotEmpty) {
      try {
        final cached = await ShareCore.instance.followersSearch(
          uid,
          query: query,
          limit: 5,
        );
        localUsers = cached
            .where((f) => f.tid.isNotEmpty || f.name.isNotEmpty)
            .map(
              (f) => User(
                id: f.tid,
                name: f.name,
                avatar: f.avatar,
                description: f.description,
                verified: f.verified,
                following: true,
              ),
            )
            .toList(growable: false);
      } catch (_) {}
    }

    Future<List<SearchSuggestion>?> tryMobileSuggest() async {
      if (!_useDual) return null;
      try {
        final raw = await ShareCore.instance.mobileGetRaw(
          'page/get_search_suggest',
          {
            'page_id': '100303type=1&q=$query&t=3',
            'wb_search_suggest_cardlist_enable': '1',
            'count': '20',
          },
        );
        final mobileItems = SearchSuggestion.parseMobileSuggestPayload(raw);
        if (mobileItems.isNotEmpty) {
          return SearchSuggestion.mergeLocalUsers(
            mobileItems,
            localUsers,
            query: query,
          );
        }
      } catch (_) {}
      return null;
    }

    Future<List<SearchSuggestion>?> tryWebSuggest() async {
      try {
        final webRes = await searchUsers(query);
        if (!webRes.isEmpty) {
          return SearchSuggestion.fromUserSearchResult(
            webRes,
            query: query,
            localMatches: localUsers,
          );
        }
      } catch (_) {}
      return null;
    }

    final hasMobileGsid = await _hasActiveMobileGsid();
    if (hasMobileGsid) {
      final mobileRes = await tryMobileSuggest();
      if (mobileRes != null) return mobileRes;
      final webRes = await tryWebSuggest();
      if (webRes != null) return webRes;
    } else {
      final webRes = await tryWebSuggest();
      if (webRes != null) return webRes;
      final mobileRes = await tryMobileSuggest();
      if (mobileRes != null) return mobileRes;
    }

    return SearchSuggestion.fromUserSearchResult(
      UserSearchResult.empty,
      query: query,
      localMatches: localUsers,
    );
  }

  // -------------------------------------------------------------------------
  // 超话
  // -------------------------------------------------------------------------

  Future<List<StopicCate>> stopicCates() async {
    final raw = await rust.stopicCates();
    return StopicCate.parseList(raw);
  }

  Future<({List<Stopic> items, int pages})> stopicList({
    int sortId = 0,
    String keyword = '',
    int page = 1,
  }) async {
    final raw = await rust.stopicList(sortId: sortId, keyword: keyword, page: page);
    return Stopic.parse(raw);
  }

  // -------------------------------------------------------------------------
  // Message centre (通知中心)
  // -------------------------------------------------------------------------

  Future<NoticeFeed> notices(NoticeKind kind, {int page = 1}) async {
    final raw = _useDual
        ? await ShareCore.instance.noticesDual(kind.name, page: page)
        : switch (kind) {
            NoticeKind.atWeibo => await rust.atWeibo(page: page),
            NoticeKind.comment => await rust.receivedComments(page: page),
            NoticeKind.like => await rust.receivedLikes(page: page),
            NoticeKind.atComment => await rust.atComments(page: page),
          };
    return raw.length >= _isolateParseThreshold
        ? Isolate.run(() => NoticeFeed.parse(raw, kind))
        : NoticeFeed.parse(raw, kind);
  }

  Future<UnreadHint> unreadHint() async {
    final raw = _useDual ? await ShareCore.instance.unreadCountDual() : await rust.unreadHint();
    return UnreadHint.parse(raw);
  }

  // -------------------------------------------------------------------------
  // 私信 (WebIM / 移动端双协议)
  // -------------------------------------------------------------------------

  Future<List<DmConversation>> dmConversations({int count = 20}) async {
    final raw = _useDual
        ? await ShareCore.instance.dmConversationsDual(count: count)
        : await rust.dmConversations(count: count);
    return raw.length >= _isolateParseThreshold
        ? Isolate.run(() => DmConversation.parseList(raw))
        : DmConversation.parseList(raw);
  }

  Future<DmHistory> dmHistory(
    String uid, {
    String? maxId,
    int count = 20,
    bool isGroup = false,
    required String myUid,
  }) async {
    final raw = _useDual
        ? await ShareCore.instance.dmHistoryDual(
            uid,
            maxId: maxId,
            count: count,
            isGroup: isGroup,
          )
        : await rust.dmHistory(uid: uid, maxId: maxId, count: count);
    return raw.length >= _isolateParseThreshold
        ? Isolate.run(() => DmHistory.parse(raw, myUid: myUid, count: count))
        : DmHistory.parse(raw, myUid: myUid, count: count);
  }

  /// Sends a message and returns the server's own copy of it.
  Future<DmMessage> dmSend(
    String uid,
    String text, {
    bool isGroup = false,
    required String myUid,
  }) async {
    final raw = _useDual
        ? await ShareCore.instance.dmSendDual(uid, text, isGroup: isGroup)
        : await rust.dmSend(uid: uid, text: text);
    final json = decodeObject(raw);
    if (json['error'] is String && (json['error'] as String).isNotEmpty) {
      throw FormatException('${json['error']}');
    }
    if (json['result'] == false) {
      final msg = json['error_msg'] ?? json['errmsg'] ?? json['msg'] ?? '发送失败';
      throw FormatException('$msg');
    }
    return DmMessage.fromJson(json, myUid: myUid);
  }

  /// Cookie header currently held by the native session (used to seed WebView).
  Future<String> activeCookie() async {
    if (_useDual) {
      final dualCookie = await ShareCore.instance.getActiveWebCookie();
      if (dualCookie != null && dualCookie.isNotEmpty) return dualCookie;
    }
    return rust.activeCookie();
  }
}

class SessionAccount {
  final String uid;
  final String screenName;
  final String avatar;
  final bool isGuest;
  final bool active;

  const SessionAccount({
    required this.uid,
    required this.screenName,
    required this.avatar,
    this.isGuest = false,
    this.active = false,
  });

  factory SessionAccount.fromDto(rust.AccountDto dto) => SessionAccount(
        uid: dto.uid,
        screenName: dto.screenName,
        avatar: dto.avatar,
        isGuest: dto.isGuest,
        active: dto.active,
      );
}

class HotSearchCategory {
  final String id;
  final String title;
  final String? containerid;
  final List<HotSearchItem> items;

  const HotSearchCategory({
    required this.id,
    required this.title,
    this.containerid,
    this.items = const [],
  });

  HotSearchCategory copyWith({List<HotSearchItem>? items}) => HotSearchCategory(
        id: id,
        title: title,
        containerid: containerid,
        items: items ?? this.items,
      );
}

class HotSearchItem {
  final int rank;
  final String word;
  final int hot;
  final String label;
  final String category;

  const HotSearchItem({
    required this.rank,
    required this.word,
    required this.hot,
    this.label = '',
    this.category = '',
  });
}

/// Debug helper: pretty-prints a raw payload when the shape surprises us.
String prettyJson(String raw) {
  try {
    return const JsonEncoder.withIndent('  ').convert(jsonDecode(raw));
  } catch (_) {
    return raw;
  }
}
