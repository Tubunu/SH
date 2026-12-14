import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'models.dart';
import 'share_core.dart';

typedef FollowingKvGetter = Future<String?> Function(String key);
typedef FollowingKvSetter = Future<void> Function(String key, String value);
typedef FollowingPageFetcher = Future<String> Function(
  String uid, {
  required int page,
  required int cursor,
  required int count,
});
typedef FollowingSqlReplacer = Future<int> Function(
  String uid,
  String usersJson,
);

/// Maintains a local directory of accounts followed by each signed-in user,
/// persisted in SQLite (`SHARE_JSON` KV + `FOLLOWER` table) and indexed in
/// memory for instant fuzzy search suggestions in `SearchPage`.
class FollowingDirectory {
  FollowingDirectory._();

  static final FollowingDirectory instance = FollowingDirectory._();

  static const Duration syncTtl = Duration(hours: 6);
  static const int maxSyncPages = 20;

  /// Incremented whenever the in-memory following cache changes (sync finished,
  /// KV cache loaded, timeline user harvested, or follow state toggled).
  final ValueNotifier<int> version = ValueNotifier<int>(0);

  final Map<String, List<User>> _cacheByUid = <String, List<User>>{};
  final Map<String, DateTime> _syncedAtByUid = <String, DateTime>{};
  final Set<String> _loadedKvUids = <String>{};
  final Map<String, Future<void>> _inFlight = <String, Future<void>>{};
  final Map<String, Timer> _saveTimers = <String, Timer>{};

  FollowingKvGetter? _kvGetOverride;
  FollowingKvSetter? _kvSetOverride;
  FollowingPageFetcher? _fetchPageOverride;
  FollowingSqlReplacer? _replaceSqlOverride;
  Duration _interPageDelay = const Duration(milliseconds: 40);

  @visibleForTesting
  void resetForTest({
    FollowingKvGetter? kvGet,
    FollowingKvSetter? kvSet,
    FollowingPageFetcher? fetchPage,
    FollowingSqlReplacer? replaceSql,
    Duration interPageDelay = Duration.zero,
  }) {
    for (final t in _saveTimers.values) {
      t.cancel();
    }
    _saveTimers.clear();
    _cacheByUid.clear();
    _syncedAtByUid.clear();
    _loadedKvUids.clear();
    _inFlight.clear();
    _kvGetOverride = kvGet;
    _kvSetOverride = kvSet;
    _fetchPageOverride = fetchPage;
    _replaceSqlOverride = replaceSql;
    _interPageDelay = interPageDelay;
    version.value = 0;
  }

  static String _kvKey(String uid) => 'share_following_dir_v1_$uid';

  static String _userKey(User u) =>
      u.id.isNotEmpty ? 'id:${u.id}' : 'name:${u.name.toLowerCase()}';

  static User _asFollowing(User u) {
    if (u.following) return u;
    return User(
      id: u.id,
      name: u.name,
      avatar: u.avatar,
      remark: u.remark,
      verified: u.verified,
      verifiedType: u.verifiedType,
      verifiedReason: u.verifiedReason,
      description: u.description,
      followers: u.followers,
      friends: u.friends,
      statuses: u.statuses,
      following: true,
      gender: u.gender,
      location: u.location,
      cover: u.cover,
    );
  }

  static User _mergeUser(User existing, User incoming) {
    final remark = (incoming.remark != null && incoming.remark!.isNotEmpty)
        ? incoming.remark
        : existing.remark;
    return User(
      id: incoming.id.isNotEmpty ? incoming.id : existing.id,
      name: incoming.name.isNotEmpty ? incoming.name : existing.name,
      avatar: incoming.avatar.isNotEmpty ? incoming.avatar : existing.avatar,
      remark: remark,
      verified: incoming.verified || existing.verified,
      verifiedType: incoming.verifiedType >= 0
          ? incoming.verifiedType
          : existing.verifiedType,
      verifiedReason: incoming.verifiedReason.isNotEmpty
          ? incoming.verifiedReason
          : existing.verifiedReason,
      description: incoming.description.isNotEmpty
          ? incoming.description
          : existing.description,
      followers:
          incoming.followers > 0 ? incoming.followers : existing.followers,
      friends: incoming.friends > 0 ? incoming.friends : existing.friends,
      statuses: incoming.statuses > 0 ? incoming.statuses : existing.statuses,
      following: true,
      gender: incoming.gender.isNotEmpty ? incoming.gender : existing.gender,
      location:
          incoming.location.isNotEmpty ? incoming.location : existing.location,
      cover: incoming.cover.isNotEmpty ? incoming.cover : existing.cover,
    );
  }

  /// Computes UTF-16 `(start, end)` highlight ranges in [text] for [query].
  ///
  /// Prefers exact contiguous case-insensitive substring occurrences; if none
  /// match, falls back to ordered character subsequence matching (e.g. `天萝`
  /// matching `天天座萝世`), returning `const []` when not all query
  /// characters appear in order.
  static List<(int start, int end)> highlightRanges(
    String text,
    String query,
  ) {
    final trimmed = query.trim();
    if (text.isEmpty || trimmed.isEmpty) return const [];

    final lowerText = text.toLowerCase();
    final lowerQuery = trimmed.toLowerCase();
    if (lowerText.length == text.length && lowerQuery.isNotEmpty) {
      final contiguous = <(int, int)>[];
      var start = 0;
      while (start < lowerText.length) {
        final idx = lowerText.indexOf(lowerQuery, start);
        if (idx < 0) break;
        contiguous.add((idx, idx + lowerQuery.length));
        start = idx + lowerQuery.length;
      }
      if (contiguous.isNotEmpty) return contiguous;
    }

    final compactQuery = trimmed.replaceAll(RegExp(r'\s+'), '');
    if (compactQuery.isEmpty) return const [];
    final qRunes = compactQuery.runes.toList(growable: false);
    if (qRunes.isEmpty) return const [];

    final ranges = <(int, int)>[];
    var qIndex = 0;
    var targetLower = String.fromCharCode(qRunes[0]).toLowerCase();
    var unitOffset = 0;

    for (final rune in text.runes) {
      final unitLen = rune > 0xFFFF ? 2 : 1;
      final chLower = String.fromCharCode(rune).toLowerCase();
      if (chLower == targetLower) {
        if (ranges.isNotEmpty && ranges.last.$2 == unitOffset) {
          final prev = ranges.removeLast();
          ranges.add((prev.$1, unitOffset + unitLen));
        } else {
          ranges.add((unitOffset, unitOffset + unitLen));
        }
        qIndex++;
        if (qIndex >= qRunes.length) {
          return ranges;
        }
        targetLower = String.fromCharCode(qRunes[qIndex]).toLowerCase();
      }
      unitOffset += unitLen;
    }
    return const [];
  }

  /// Fuzzy-matches [users] against [query] across multiple relevance tiers:
  /// 0: exact name/remark, 1: prefix, 2: contiguous substring,
  /// 3: ordered character subsequence (tighter span preferred),
  /// 4: bio/verifiedReason substring (only when `query.runes.length >= 2`).
  static List<User> fuzzyMatch(
    Iterable<User> users,
    String query, {
    int limit = 6,
  }) {
    final trimmed = query.trim();
    if (trimmed.isEmpty || limit <= 0) return const [];
    final qLower = trimmed.toLowerCase();
    final compactQ = qLower.replaceAll(RegExp(r'\s+'), '');
    final allowBioMatch = trimmed.runes.length >= 2;

    final seen = <String>{};
    final scored = <({User user, int tier, int span})>[];

    for (final raw in users) {
      if (raw.id.isEmpty && raw.name.isEmpty) continue;
      final key = _userKey(raw);
      if (!seen.add(key)) continue;

      final u = _asFollowing(raw);
      final nameLower = u.name.toLowerCase();
      final remarkLower = (u.remark ?? '').trim().toLowerCase();

      int? tier;
      var span = 1 << 20;

      if (nameLower == qLower ||
          (remarkLower.isNotEmpty && remarkLower == qLower)) {
        tier = 0;
        span = qLower.length;
      } else if (nameLower.startsWith(qLower) ||
          (remarkLower.isNotEmpty && remarkLower.startsWith(qLower))) {
        tier = 1;
        span = qLower.length;
      } else if (nameLower.contains(qLower) ||
          (remarkLower.isNotEmpty && remarkLower.contains(qLower))) {
        tier = 2;
        span = qLower.length;
      } else if (compactQ.isNotEmpty) {
        final nameRanges = highlightRanges(u.name, compactQ);
        final remarkRanges = (u.remark ?? '').trim().isNotEmpty
            ? highlightRanges(u.remark!, compactQ)
            : const <(int, int)>[];
        if (nameRanges.isNotEmpty || remarkRanges.isNotEmpty) {
          tier = 3;
          final nameSpan = nameRanges.isNotEmpty
              ? nameRanges.last.$2 - nameRanges.first.$1
              : (1 << 20);
          final remarkSpan = remarkRanges.isNotEmpty
              ? remarkRanges.last.$2 - remarkRanges.first.$1
              : (1 << 20);
          span = nameSpan < remarkSpan ? nameSpan : remarkSpan;
        }
      }

      if (tier == null && allowBioMatch) {
        final reasonLower = u.verifiedReason.toLowerCase();
        final descLower = u.description.toLowerCase();
        if (reasonLower.contains(qLower) || descLower.contains(qLower)) {
          tier = 4;
          span = qLower.length;
        }
      }

      if (tier != null) {
        scored.add((user: u, tier: tier, span: span));
      }
    }

    scored.sort((a, b) {
      final tCmp = a.tier.compareTo(b.tier);
      if (tCmp != 0) return tCmp;
      final sCmp = a.span.compareTo(b.span);
      if (sCmp != 0) return sCmp;
      final fCmp = b.user.followers.compareTo(a.user.followers);
      if (fCmp != 0) return fCmp;
      return a.user.displayName.length.compareTo(b.user.displayName.length);
    });

    if (scored.length <= limit) {
      return scored.map((e) => e.user).toList(growable: false);
    }
    return scored.take(limit).map((e) => e.user).toList(growable: false);
  }

  /// Parses `users` arrays returned by mobile `/2/friendships/friends` or
  /// Web `/ajax/friendships/friends`.
  static List<User> parseFriendsPageUsers(Map<String, dynamic> res) {
    final out = <User>[];
    final seen = <String>{};
    final raw = (res['users'] as List?) ??
        (res['data'] is Map ? (res['data'] as Map)['users'] as List? : null) ??
        const [];
    for (final item in raw) {
      if (item is! Map) continue;
      final map = Map<String, dynamic>.from(item);
      final nested = map['user'];
      final userMap =
          nested is Map ? Map<String, dynamic>.from(nested) : map;
      final u = _asFollowing(User.fromJson(userMap));
      if ((u.id.isNotEmpty || u.name.isNotEmpty) && seen.add(_userKey(u))) {
        out.add(u);
      }
    }
    return out;
  }

  Future<String?> _readKv(String key) async {
    if (_kvGetOverride != null) return _kvGetOverride!(key);
    if (!ShareCore.instance.isInitialized) return null;
    try {
      return await ShareCore.instance.kvGet(key);
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeKv(String key, String value) async {
    if (_kvSetOverride != null) {
      await _kvSetOverride!(key, value);
      return;
    }
    if (!ShareCore.instance.isInitialized) return;
    try {
      await ShareCore.instance.kvSet(key, value);
    } catch (_) {}
  }

  Future<String?> _fetchFriendsPage(
    String uid, {
    required int page,
    required int cursor,
    required int count,
  }) async {
    if (_fetchPageOverride != null) {
      return _fetchPageOverride!(
        uid,
        page: page,
        cursor: cursor,
        count: count,
      );
    }
    if (!ShareCore.instance.isInitialized) return null;
    return ShareCore.instance.friendsListDual(
      uid,
      page: page,
      cursor: cursor,
      count: count,
      followers: false,
    );
  }

  Future<void> _replaceSqlFollowers(String uid, List<User> users) async {
    final encoded = jsonEncode(
      users.map((u) => u.toJson()).toList(growable: false),
    );
    if (_replaceSqlOverride != null) {
      await _replaceSqlOverride!(uid, encoded);
      return;
    }
    if (!ShareCore.instance.isInitialized) return;
    try {
      await ShareCore.instance.followersReplaceBatch(uid, encoded);
    } catch (_) {}
  }

  /// Loads cached followed bloggers for [uid] from SQLite KV into memory once.
  Future<void> loadCache(String uid) async {
    final cleanUid = uid.trim();
    if (cleanUid.isEmpty) return;
    if (_loadedKvUids.contains(cleanUid)) return;
    _loadedKvUids.add(cleanUid);

    try {
      final raw = await _readKv(_kvKey(cleanUid));
      if (raw == null || raw.trim().isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final syncedAtMs = jsonInt(decoded['syncedAt']);
      final rawUsers = decoded['users'];
      if (rawUsers is! List) return;

      final loaded = <User>[];
      final seen = <String>{};
      for (final item in rawUsers) {
        if (item is! Map) continue;
        final u = _asFollowing(User.fromJson(Map<String, dynamic>.from(item)));
        if ((u.id.isNotEmpty || u.name.isNotEmpty) && seen.add(_userKey(u))) {
          loaded.add(u);
        }
      }
      if (loaded.isEmpty) return;

      final existing = _cacheByUid[cleanUid];
      if (existing == null || existing.isEmpty) {
        _cacheByUid[cleanUid] = loaded;
      } else {
        final mergedByKey = <String, User>{
          for (final u in loaded) _userKey(u): u,
        };
        for (final u in existing) {
          final k = _userKey(u);
          final prev = mergedByKey[k];
          mergedByKey[k] = prev == null ? u : _mergeUser(prev, u);
        }
        _cacheByUid[cleanUid] = mergedByKey.values.toList(growable: false);
      }
      if (syncedAtMs > 0) {
        _syncedAtByUid[cleanUid] =
            DateTime.fromMillisecondsSinceEpoch(syncedAtMs);
      }
      version.value++;
    } catch (_) {}
  }

  /// Ensures followed bloggers for [uid] are synced in SQLite and memory.
  /// Deduplicates concurrent calls and respects [syncTtl] unless [force] is true.
  Future<void> ensureSynced(String uid, {bool force = false}) {
    final cleanUid = uid.trim();
    if (cleanUid.isEmpty) return Future<void>.value();
    final pending = _inFlight[cleanUid];
    if (pending != null) return pending;

    final future = _syncInternal(cleanUid, force: force).whenComplete(() {
      _inFlight.remove(cleanUid);
    });
    _inFlight[cleanUid] = future;
    return future;
  }

  Future<void> _syncInternal(String uid, {required bool force}) async {
    await loadCache(uid);

    final cached = _cacheByUid[uid];
    final syncedAt = _syncedAtByUid[uid];
    if (!force &&
        cached != null &&
        cached.isNotEmpty &&
        syncedAt != null &&
        DateTime.now().difference(syncedAt) < syncTtl) {
      return;
    }

    final collected = <String, User>{};
    var cursor = -1;
    var page = 1;
    while (page <= maxSyncPages) {
      String? raw;
      try {
        raw = await _fetchFriendsPage(
          uid,
          page: page,
          cursor: cursor,
          count: 100,
        );
      } catch (_) {
        break;
      }
      if (raw == null || raw.trim().isEmpty) break;

      final res = decodeObject(raw);
      if (res.isEmpty) break;

      final parsed = parseFriendsPageUsers(res);
      var addedOnPage = 0;
      for (final u in parsed) {
        final key = _userKey(u);
        final prev = collected[key];
        if (prev == null) {
          collected[key] = u;
          addedOnPage++;
        } else {
          collected[key] = _mergeUser(prev, u);
        }
      }

      final nextCursorRaw = res['next_cursor'] ??
          res['next_cursor_str'] ??
          (res['data'] is Map ? (res['data'] as Map)['next_cursor'] : null);
      final nextCursor = int.tryParse('${nextCursorRaw ?? 0}') ?? 0;
      final totalRaw = res['total_number'] ??
          (res['data'] is Map ? (res['data'] as Map)['total_number'] : null);
      final totalNumber = int.tryParse('${totalRaw ?? 0}') ?? 0;

      if (parsed.isEmpty ||
          addedOnPage == 0 ||
          (totalNumber > 0 && collected.length >= totalNumber) ||
          (nextCursor == 0 && parsed.length < 15) ||
          page >= maxSyncPages) {
        break;
      }

      cursor = (nextCursor > 0 && nextCursor != cursor) ? nextCursor : -1;
      page++;
      if (_interPageDelay > Duration.zero) {
        await Future<void>.delayed(_interPageDelay);
      }
    }

    if (collected.isEmpty) return;

    // Preserve any richer cached metadata (e.g. remark/followers harvested earlier).
    final existingMap = <String, User>{
      for (final u in (_cacheByUid[uid] ?? const <User>[])) _userKey(u): u,
    };
    final syncedUsers = collected.entries.map((entry) {
      final prev = existingMap[entry.key];
      return prev == null ? entry.value : _mergeUser(prev, entry.value);
    }).toList(growable: false);

    final now = DateTime.now();
    _cacheByUid[uid] = syncedUsers;
    _syncedAtByUid[uid] = now;
    _loadedKvUids.add(uid);
    version.value++;

    await _persistNow(uid, syncedUsers, now);
    await _replaceSqlFollowers(uid, syncedUsers);
  }

  Future<void> _persistNow(String uid, List<User> users, DateTime syncedAt) {
    final payload = jsonEncode({
      'syncedAt': syncedAt.millisecondsSinceEpoch,
      'users': users.map((u) => u.toJson()).toList(growable: false),
    });
    return _writeKv(_kvKey(uid), payload);
  }

  void _schedulePersist(String uid) {
    if (_kvSetOverride == null && !ShareCore.instance.isInitialized) return;
    _saveTimers[uid]?.cancel();
    _saveTimers[uid] = Timer(const Duration(milliseconds: 800), () {
      _saveTimers.remove(uid);
      final users = _cacheByUid[uid];
      if (users == null) return;
      final syncedAt = _syncedAtByUid[uid] ?? DateTime.now();
      unawaited(_persistNow(uid, users, syncedAt));
    });
  }

  /// Synchronous in-memory lookup (safe for frame-1 search autocomplete).
  List<User> searchSync(String uid, String query, {int limit = 5}) {
    final cleanUid = uid.trim();
    if (cleanUid.isEmpty) return const [];
    final list = _cacheByUid[cleanUid];
    if (list == null || list.isEmpty) return const [];
    return fuzzyMatch(list, query, limit: limit);
  }

  /// Ensures KV cache is loaded, triggers background sync if missing or stale,
  /// and returns fuzzy-matched followed bloggers.
  Future<List<User>> search(String uid, String query, {int limit = 5}) async {
    final cleanUid = uid.trim();
    if (cleanUid.isEmpty || query.trim().isEmpty) return const [];
    await loadCache(cleanUid);

    final cached = _cacheByUid[cleanUid];
    final syncedAt = _syncedAtByUid[cleanUid];
    if (cached == null ||
        cached.isEmpty ||
        syncedAt == null ||
        DateTime.now().difference(syncedAt) >= syncTtl) {
      unawaited(ensureSynced(cleanUid));
    }
    return searchSync(cleanUid, query, limit: limit);
  }

  /// Opportunistically harvests followed bloggers from timeline/friends feeds.
  void recordUsers(
    String uid,
    Iterable<User> users, {
    bool onlyMarkedFollowing = true,
  }) {
    final cleanUid = uid.trim();
    if (cleanUid.isEmpty) return;

    final current = _cacheByUid[cleanUid] ?? const <User>[];
    final byKey = <String, User>{
      for (final u in current) _userKey(u): u,
    };
    var changed = false;

    for (final raw in users) {
      if (raw.id.isEmpty && raw.name.isEmpty) continue;
      if (onlyMarkedFollowing && !raw.following) continue;
      final normalized = _asFollowing(raw);
      final key = _userKey(normalized);
      final prev = byKey[key];
      if (prev == null) {
        byKey[key] = normalized;
        changed = true;
      } else {
        final merged = _mergeUser(prev, normalized);
        if (merged.name != prev.name ||
            merged.remark != prev.remark ||
            merged.avatar != prev.avatar ||
            merged.followers != prev.followers ||
            merged.verified != prev.verified ||
            merged.verifiedType != prev.verifiedType ||
            merged.verifiedReason != prev.verifiedReason ||
            merged.description != prev.description) {
          byKey[key] = merged;
          changed = true;
        }
      }
    }

    if (!changed) return;
    _cacheByUid[cleanUid] = byKey.values.toList(growable: false);
    version.value++;
    _schedulePersist(cleanUid);
  }

  /// Extracts followed authors (including retweeted authors) from [statuses].
  void recordStatuses(String uid, Iterable<Status> statuses) {
    final cleanUid = uid.trim();
    if (cleanUid.isEmpty) return;
    final candidates = <User>[];
    for (final s in statuses) {
      final author = s.user;
      if (author != null && author.following) candidates.add(author);
      final rtAuthor = s.retweeted?.user;
      if (rtAuthor != null && rtAuthor.following) candidates.add(rtAuthor);
    }
    if (candidates.isNotEmpty) {
      recordUsers(cleanUid, candidates, onlyMarkedFollowing: true);
    }
  }

  /// Updates the cached directory immediately when the user follows or unfollows.
  void handleFollowChange(
    String activeUid, {
    required String targetUid,
    User? targetUser,
    required bool undo,
  }) {
    final cleanActive = activeUid.trim();
    final cleanTarget = targetUid.trim();
    if (cleanActive.isEmpty || cleanTarget.isEmpty) return;

    final list = List<User>.from(_cacheByUid[cleanActive] ?? const <User>[]);
    var changed = false;

    if (undo) {
      final before = list.length;
      list.removeWhere((u) => u.id == cleanTarget);
      changed = list.length != before;
      if (changed) {
        _cacheByUid[cleanActive] = list;
      }
    } else {
      if (targetUser != null &&
          (targetUser.id.isNotEmpty || targetUser.name.isNotEmpty)) {
        recordUsers(cleanActive, [targetUser], onlyMarkedFollowing: false);
      } else {
        // Invalidate sync freshness so next search refreshes the new followee.
        _syncedAtByUid.remove(cleanActive);
        unawaited(ensureSynced(cleanActive, force: true));
      }
      return;
    }

    if (!changed) return;
    version.value++;
    _schedulePersist(cleanActive);
  }

  @visibleForTesting
  List<User> cachedUsersForTest(String uid) =>
      List<User>.unmodifiable(_cacheByUid[uid] ?? const <User>[]);
}
