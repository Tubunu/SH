import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import 'models.dart';
import 'share_core.dart';

class _IndexedFollowee {
  final User user;
  final String nameLower;
  final String remarkLower;
  final String verifiedLower;
  final String descLower;
  final List<int> nameLowerRunes;
  final List<int> remarkLowerRunes;

  _IndexedFollowee(User raw)
      : user = raw,
        nameLower = raw.name.toLowerCase(),
        remarkLower = (raw.remark ?? '').trim().toLowerCase(),
        verifiedLower = raw.verifiedReason.toLowerCase(),
        descLower = raw.description.toLowerCase(),
        nameLowerRunes = raw.name.toLowerCase().runes.toList(growable: false),
        remarkLowerRunes =
            (raw.remark ?? '').trim().toLowerCase().runes.toList(growable: false);
}

final RegExp _followingWsRe = RegExp(r'\s+');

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

  final Map<String, Map<String, User>> _cacheMapByUid =
      <String, Map<String, User>>{};
  final Map<String, List<_IndexedFollowee>> _searchIndexByUid =
      <String, List<_IndexedFollowee>>{};
  final Map<String, Map<int, Uint32List>> _runePostingsByUid =
      <String, Map<int, Uint32List>>{};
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
    _cacheMapByUid.clear();
    _searchIndexByUid.clear();
    _runePostingsByUid.clear();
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
  static List<(int start, int end)> _subsequenceRangesLower(
    List<int> textLowerRunes,
    List<int> qLowerRunes,
  ) {
    if (textLowerRunes.isEmpty || qLowerRunes.isEmpty) return const [];
    final ranges = <(int, int)>[];
    var qIndex = 0;
    var target = qLowerRunes[0];
    var unitOffset = 0;

    for (var i = 0; i < textLowerRunes.length; i++) {
      final rune = textLowerRunes[i];
      final unitLen = rune > 0xFFFF ? 2 : 1;
      if (rune == target) {
        if (ranges.isNotEmpty && ranges.last.$2 == unitOffset) {
          final prev = ranges.removeLast();
          ranges.add((prev.$1, unitOffset + unitLen));
        } else {
          ranges.add((unitOffset, unitOffset + unitLen));
        }
        qIndex++;
        if (qIndex >= qLowerRunes.length) {
          return ranges;
        }
        target = qLowerRunes[qIndex];
      }
      unitOffset += unitLen;
    }
    return const [];
  }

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

    final compactQuery = lowerQuery.replaceAll(_followingWsRe, '');
    if (compactQuery.isEmpty) return const [];
    final qLowerRunes = compactQuery.runes.toList(growable: false);
    if (lowerText.length == text.length) {
      return _subsequenceRangesLower(
        lowerText.runes.toList(growable: false),
        qLowerRunes,
      );
    }
    // Slow path for characters whose lowercase expansion changes UTF-16 length
    // (e.g. Turkish 'İ' -> 'i\u0307'): track offsets in original `text` UTF-16 units.
    final ranges = <(int, int)>[];
    var qIndex = 0;
    var unitOffset = 0;
    for (final origRune in text.runes) {
      final origUnitLen = origRune > 0xFFFF ? 2 : 1;
      final lowered = String.fromCharCode(origRune).toLowerCase();
      var matched = false;
      for (final lr in lowered.runes) {
        if (qIndex < qLowerRunes.length && lr == qLowerRunes[qIndex]) {
          matched = true;
          qIndex++;
        }
      }
      if (matched) {
        if (ranges.isNotEmpty && ranges.last.$2 == unitOffset) {
          final prev = ranges.removeLast();
          ranges.add((prev.$1, unitOffset + origUnitLen));
        } else {
          ranges.add((unitOffset, unitOffset + origUnitLen));
        }
        if (qIndex >= qLowerRunes.length) {
          return ranges;
        }
      }
      unitOffset += origUnitLen;
    }
    return const [];
  }

  static List<int> _intersectPostings(
    List<Uint32List> lists,
  ) {
    if (lists.isEmpty) return const [];
    if (lists.length == 1) return lists.first;
    lists.sort((a, b) => a.length.compareTo(b.length));
    var current = lists.first;
    var buf = <int>[];
    for (var li = 1; li < lists.length; li++) {
      final other = lists[li];
      buf = <int>[];
      var i = 0;
      var j = 0;
      while (i < current.length && j < other.length) {
        final a = current[i];
        final b = other[j];
        if (a == b) {
          buf.add(a);
          i++;
          j++;
        } else if (a < b) {
          i++;
        } else {
          j++;
        }
      }
      if (buf.isEmpty) return const [];
      current = Uint32List.fromList(buf);
    }
    return current;
  }

  static List<User> _fuzzyMatchIndexed(
    List<_IndexedFollowee> entries,
    String query, {
    int limit = 6,
    Map<int, Uint32List>? runePostings,
  }) {
    final trimmed = query.trim();
    if (trimmed.isEmpty || limit <= 0 || entries.isEmpty) return const [];
    final qLower = trimmed.toLowerCase();
    final compactQ = qLower.replaceAll(_followingWsRe, '');
    final qRunes = compactQ.isEmpty
        ? const <int>[]
        : compactQ.runes.toList(growable: false);
    final allowBioMatch = trimmed.runes.length >= 2;

    // Narrow candidate set via inverted rune postings when available: every valid
    // exact/prefix/substring/subsequence/bio match must contain every rune in qRunes.
    List<int>? candidateIndices;
    if (runePostings != null && qRunes.isNotEmpty) {
      final uniqueRunes = <int>{...qRunes};
      final lists = <Uint32List>[];
      for (final r in uniqueRunes) {
        final posting = runePostings[r];
        if (posting == null || posting.isEmpty) {
          return const [];
        }
        lists.add(posting);
      }
      candidateIndices = _intersectPostings(lists);
      if (candidateIndices.isEmpty) return const [];
    }

    final scored = <({User user, int tier, int span})>[];
    final iterLen = candidateIndices?.length ?? entries.length;

    for (var idx = 0; idx < iterLen; idx++) {
      final e = entries[candidateIndices != null ? candidateIndices[idx] : idx];
      int? tier;
      var span = 1 << 20;

      if (e.nameLower == qLower ||
          (e.remarkLower.isNotEmpty && e.remarkLower == qLower)) {
        tier = 0;
        span = qLower.length;
      } else if (e.nameLower.startsWith(qLower) ||
          (e.remarkLower.isNotEmpty && e.remarkLower.startsWith(qLower))) {
        tier = 1;
        span = qLower.length;
      } else if (e.nameLower.contains(qLower) ||
          (e.remarkLower.isNotEmpty && e.remarkLower.contains(qLower))) {
        tier = 2;
        span = qLower.length;
      } else if (qRunes.isNotEmpty) {
        final nameRanges = _subsequenceRangesLower(e.nameLowerRunes, qRunes);
        final remarkRanges = e.remarkLowerRunes.isNotEmpty
            ? _subsequenceRangesLower(e.remarkLowerRunes, qRunes)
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
        if (e.verifiedLower.contains(qLower) || e.descLower.contains(qLower)) {
          tier = 4;
          span = qLower.length;
        }
      }

      if (tier != null) {
        scored.add((user: e.user, tier: tier, span: span));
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
    final seen = <String>{};
    final indexed = <_IndexedFollowee>[];
    for (final raw in users) {
      if (raw.id.isEmpty && raw.name.isEmpty) continue;
      if (!seen.add(_userKey(raw))) continue;
      indexed.add(_IndexedFollowee(_asFollowing(raw)));
    }
    return _fuzzyMatchIndexed(indexed, trimmed, limit: limit);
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

  void _rebuildIndex(String uid) {
    final map = _cacheMapByUid[uid];
    if (map == null || map.isEmpty) {
      _searchIndexByUid.remove(uid);
      _runePostingsByUid.remove(uid);
      return;
    }
    final entries = map.values.map(_IndexedFollowee.new).toList(growable: false);
    _searchIndexByUid[uid] = entries;

    final postings = <int, List<int>>{};
    final seenInEntry = <int>{};
    for (var i = 0; i < entries.length; i++) {
      final e = entries[i];
      seenInEntry.clear();
      for (final r in e.nameLowerRunes) {
        if (seenInEntry.add(r)) (postings[r] ??= <int>[]).add(i);
      }
      for (final r in e.remarkLowerRunes) {
        if (seenInEntry.add(r)) (postings[r] ??= <int>[]).add(i);
      }
      if (e.verifiedLower.isNotEmpty) {
        for (final r in e.verifiedLower.runes) {
          if (seenInEntry.add(r)) (postings[r] ??= <int>[]).add(i);
        }
      }
      if (e.descLower.isNotEmpty) {
        for (final r in e.descLower.runes) {
          if (seenInEntry.add(r)) (postings[r] ??= <int>[]).add(i);
        }
      }
    }
    _runePostingsByUid[uid] = <int, Uint32List>{
      for (final entry in postings.entries)
        entry.key: Uint32List.fromList(entry.value),
    };
  }

  Future<void> _replaceSqlFollowersEncoded(String uid, String encodedUsersJson) async {
    if (_replaceSqlOverride != null) {
      await _replaceSqlOverride!(uid, encodedUsersJson);
      return;
    }
    if (!ShareCore.instance.isInitialized) return;
    try {
      await ShareCore.instance.followersReplaceBatch(uid, encodedUsersJson);
    } catch (_) {}
  }

  static ({int syncedAtMs, List<User> users})? _decodeCachePayload(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final syncedAtMs = jsonInt(decoded['syncedAt']);
      final rawUsers = decoded['users'];
      if (rawUsers is! List) return null;

      final loaded = <User>[];
      final seen = <String>{};
      for (final item in rawUsers) {
        if (item is! Map) continue;
        final u = _asFollowing(User.fromJson(Map<String, dynamic>.from(item)));
        if ((u.id.isNotEmpty || u.name.isNotEmpty) && seen.add(_userKey(u))) {
          loaded.add(u);
        }
      }
      return (syncedAtMs: syncedAtMs, users: loaded);
    } catch (_) {
      return null;
    }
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
      final parsed = raw.length >= 16384
          ? await Isolate.run(() => _decodeCachePayload(raw))
          : _decodeCachePayload(raw);
      if (parsed == null || parsed.users.isEmpty) return;

      final existing = _cacheMapByUid[cleanUid];
      if (existing == null || existing.isEmpty) {
        _cacheMapByUid[cleanUid] = <String, User>{
          for (final u in parsed.users) _userKey(u): u,
        };
      } else {
        for (final u in parsed.users) {
          final k = _userKey(u);
          final prev = existing[k];
          existing[k] = prev == null ? u : _mergeUser(u, prev);
        }
      }
      _rebuildIndex(cleanUid);
      if (parsed.syncedAtMs > 0) {
        _syncedAtByUid[cleanUid] =
            DateTime.fromMillisecondsSinceEpoch(parsed.syncedAtMs);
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

    final cached = _cacheMapByUid[uid];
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

      final pageData = raw.length >= 4096
          ? await Isolate.run(() => _parseFriendsPageRaw(raw!))
          : _parseFriendsPageRaw(raw);
      if (pageData == null) break;

      final parsed = pageData.users;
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

      final nextCursor = pageData.nextCursor;
      final totalNumber = pageData.totalNumber;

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
    final existingMap = _cacheMapByUid[uid] ?? const <String, User>{};
    final syncedMap = <String, User>{};
    final syncedUsers = <User>[];
    for (final entry in collected.entries) {
      final prev = existingMap[entry.key];
      final merged = prev == null ? entry.value : _mergeUser(prev, entry.value);
      syncedMap[entry.key] = merged;
      syncedUsers.add(merged);
    }

    final now = DateTime.now();
    _cacheMapByUid[uid] = syncedMap;
    _rebuildIndex(uid);
    _syncedAtByUid[uid] = now;
    _loadedKvUids.add(uid);
    version.value++;

    // Encode once in a background isolate and reuse for both KV and SQLite batch replace.
    final syncedMs = now.millisecondsSinceEpoch;
    final usersJson = syncedUsers.length >= 20
        ? await Isolate.run(
            () => jsonEncode(
              syncedUsers.map((u) => u.toJson()).toList(growable: false),
            ),
          )
        : jsonEncode(
            syncedUsers.map((u) => u.toJson()).toList(growable: false),
          );
    final kvPayload = '{"syncedAt":$syncedMs,"users":$usersJson}';
    await Future.wait([
      _writeKv(_kvKey(uid), kvPayload),
      _replaceSqlFollowersEncoded(uid, usersJson),
    ]);
  }

  Future<void> _persistNow(String uid, List<User> users, DateTime syncedAt) async {
    final syncedMs = syncedAt.millisecondsSinceEpoch;
    final usersJson = users.length >= 20
        ? await Isolate.run(
            () => jsonEncode(
              users.map((u) => u.toJson()).toList(growable: false),
            ),
          )
        : jsonEncode(
            users.map((u) => u.toJson()).toList(growable: false),
          );
    await _writeKv(_kvKey(uid), '{"syncedAt":$syncedMs,"users":$usersJson}');
  }

  void _schedulePersist(String uid) {
    if (_kvSetOverride == null && !ShareCore.instance.isInitialized) return;
    _saveTimers[uid]?.cancel();
    _saveTimers[uid] = Timer(const Duration(milliseconds: 2500), () {
      _saveTimers.remove(uid);
      final map = _cacheMapByUid[uid];
      if (map == null) return;
      final syncedAt = _syncedAtByUid[uid] ?? DateTime.now();
      unawaited(_persistNow(uid, map.values.toList(growable: false), syncedAt));
    });
  }

  static ({List<User> users, int nextCursor, int totalNumber})? _parseFriendsPageRaw(
    String raw,
  ) {
    final res = decodeObject(raw);
    if (res.isEmpty) return null;
    final users = parseFriendsPageUsers(res);
    final nextCursorRaw = res['next_cursor'] ??
        res['next_cursor_str'] ??
        (res['data'] is Map ? (res['data'] as Map)['next_cursor'] : null);
    final nextCursor = int.tryParse('${nextCursorRaw ?? 0}') ?? 0;
    final totalRaw = res['total_number'] ??
        (res['data'] is Map ? (res['data'] as Map)['total_number'] : null);
    final totalNumber = int.tryParse('${totalRaw ?? 0}') ?? 0;
    return (users: users, nextCursor: nextCursor, totalNumber: totalNumber);
  }

  /// Synchronous in-memory lookup (uses inverted rune postings + pre-lowercased index;
  /// safe for frame-1 autocomplete over 5,000+ followees).
  List<User> searchSync(String uid, String query, {int limit = 5}) {
    final cleanUid = uid.trim();
    if (cleanUid.isEmpty) return const [];
    final indexed = _searchIndexByUid[cleanUid];
    if (indexed == null || indexed.isEmpty) return const [];
    return _fuzzyMatchIndexed(
      indexed,
      query,
      limit: limit,
      runePostings: _runePostingsByUid[cleanUid],
    );
  }

  /// Ensures KV cache is loaded, triggers background sync if missing or stale,
  /// and returns fuzzy-matched followed bloggers.
  Future<List<User>> search(String uid, String query, {int limit = 5}) async {
    final cleanUid = uid.trim();
    if (cleanUid.isEmpty || query.trim().isEmpty) return const [];
    await loadCache(cleanUid);

    final cached = _cacheMapByUid[cleanUid];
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
  /// Mutates the in-memory map in O(incoming.length) and ignores volatile follower counts.
  void recordUsers(
    String uid,
    Iterable<User> users, {
    bool onlyMarkedFollowing = true,
  }) {
    final cleanUid = uid.trim();
    if (cleanUid.isEmpty) return;

    final byKey = _cacheMapByUid.putIfAbsent(cleanUid, () => <String, User>{});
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
    _rebuildIndex(cleanUid);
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

    final map = _cacheMapByUid[cleanActive];
    var changed = false;

    if (undo) {
      if (map != null) {
        final keysToRemove = map.entries
            .where((e) => e.value.id == cleanTarget)
            .map((e) => e.key)
            .toList(growable: false);
        for (final k in keysToRemove) {
          map.remove(k);
          changed = true;
        }
        if (changed) _rebuildIndex(cleanActive);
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
      List<User>.unmodifiable(_cacheMapByUid[uid]?.values ?? const <User>[]);
}
