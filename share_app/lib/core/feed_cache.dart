import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:shared_preferences/shared_preferences.dart';

import 'models.dart';
import 'share_core.dart';

class CachedTimelineSnapshot {
  static const int maxCachedItems = 240;
  static const int _headContextItems = 80;

  final String groupKey;
  final List<Status> items;
  final String? maxId;
  final int page;
  final bool hasMore;
  final bool usingGuestFeed;
  final double scrollOffset;
  final String anchorStatusId;
  final double anchorOffset;
  final int savedAtMs;

  const CachedTimelineSnapshot({
    required this.groupKey,
    required this.items,
    this.maxId,
    this.page = 1,
    this.hasMore = true,
    this.usingGuestFeed = false,
    this.scrollOffset = 0,
    this.anchorStatusId = '',
    this.anchorOffset = 0,
    this.savedAtMs = 0,
  });

  /// Keeps a window of up to [maxItems] items centered around [anchorStatusId]
  /// so deep scrolls past 120+ items never truncate away the user's anchor.
  CachedTimelineSnapshot trimmedForCache({int maxItems = maxCachedItems}) {
    if (items.length <= maxItems) return this;
    final anchorIdx = anchorStatusId.isEmpty
        ? 0
        : math.max(0, items.indexWhere((s) => s.id == anchorStatusId));
    final maxStart = items.length - maxItems;
    final start = anchorIdx > _headContextItems
        ? math.min(anchorIdx - _headContextItems, maxStart)
        : 0;
    final end = start + maxItems;
    final sliced = items.sublist(start, end);
    final trimmedMaxId =
        (end < items.length && !usingGuestFeed && sliced.isNotEmpty)
            ? sliced.last.id
            : maxId;
    final adjustedOffset = (start > 0 && anchorIdx > 0)
        ? scrollOffset * ((anchorIdx - start) / anchorIdx)
        : scrollOffset;
    return CachedTimelineSnapshot(
      groupKey: groupKey,
      items: sliced,
      maxId: trimmedMaxId,
      page: page,
      hasMore: hasMore,
      usingGuestFeed: usingGuestFeed,
      scrollOffset: adjustedOffset,
      anchorStatusId: anchorStatusId,
      anchorOffset: anchorOffset,
      savedAtMs: savedAtMs,
    );
  }

  Map<String, dynamic> toJson() => {
        'groupKey': groupKey,
        'items': items.take(maxCachedItems).map((s) => s.toJson()).toList(),
        if (maxId != null) 'maxId': maxId,
        'page': page,
        'hasMore': hasMore,
        'usingGuestFeed': usingGuestFeed,
        'scrollOffset': scrollOffset,
        'anchorStatusId': anchorStatusId,
        'anchorOffset': anchorOffset,
        'savedAtMs': savedAtMs,
      };

  static const int _isolateThresholdBytes = 16384;

  static CachedTimelineSnapshot? tryParse(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      final rawItems = decoded['items'];
      final items = <Status>[];
      if (rawItems is List) {
        for (final entry in rawItems) {
          if (entry is Map<String, dynamic>) {
            final status = Status.fromJson(entry);
            if (status.id.isNotEmpty) items.add(status);
          } else if (entry is Map) {
            final status = Status.fromJson(Map<String, dynamic>.from(entry));
            if (status.id.isNotEmpty) items.add(status);
          }
        }
      }
      return CachedTimelineSnapshot(
        groupKey: '${decoded['groupKey'] ?? 'all'}',
        items: items,
        maxId: decoded['maxId']?.toString(),
        page: jsonInt(decoded['page'], 1),
        hasMore: jsonBool(decoded['hasMore'], true),
        usingGuestFeed: jsonBool(decoded['usingGuestFeed']),
        scrollOffset: jsonDouble(decoded['scrollOffset']),
        anchorStatusId: '${decoded['anchorStatusId'] ?? ''}',
        anchorOffset: jsonDouble(decoded['anchorOffset']),
        savedAtMs: jsonInt(decoded['savedAtMs']),
      );
    } catch (_) {
      return null;
    }
  }

  /// Parses large snapshots in a background isolate so cold start / group switch
  /// never stalls the UI isolate.
  static Future<CachedTimelineSnapshot?> parseAsync(String? raw) async {
    if (raw == null || raw.isEmpty) return null;
    if (raw.length < _isolateThresholdBytes) return tryParse(raw);
    try {
      return await Isolate.run(() => tryParse(raw));
    } catch (_) {
      return tryParse(raw);
    }
  }
}

class CachedGroupSelection {
  final String groupKey;
  final String title;
  final bool isHotChannel;

  const CachedGroupSelection({
    required this.groupKey,
    this.title = '',
    this.isHotChannel = false,
  });

  Map<String, dynamic> toJson() => {
        'groupKey': groupKey,
        'title': title,
        'isHotChannel': isHotChannel,
      };

  static CachedGroupSelection? tryParse(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final map = jsonDecode(raw);
      if (map is! Map) return null;
      final key = '${map['groupKey'] ?? ''}'.trim();
      if (key.isEmpty) return null;
      return CachedGroupSelection(
        groupKey: key,
        title: '${map['title'] ?? ''}',
        isHotChannel: map['isHotChannel'] == true,
      );
    } catch (_) {
      return null;
    }
  }
}

class PreloadedFeedCache {
  final CachedGroupSelection? lastGroup;
  final CachedTimelineSnapshot? snapshot;

  const PreloadedFeedCache({this.lastGroup, this.snapshot});
}

class _CachedScrollAnchor {
  final double scrollOffset;
  final String anchorStatusId;
  final double anchorOffset;
  final int savedAtMs;

  const _CachedScrollAnchor({
    required this.scrollOffset,
    required this.anchorStatusId,
    required this.anchorOffset,
    required this.savedAtMs,
  });

  Map<String, dynamic> toJson() => {
        'scrollOffset': scrollOffset,
        'anchorStatusId': anchorStatusId,
        'anchorOffset': anchorOffset,
        'savedAtMs': savedAtMs,
      };

  static _CachedScrollAnchor? tryParse(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final map = jsonDecode(raw);
      if (map is! Map) return null;
      return _CachedScrollAnchor(
        scrollOffset: jsonDouble(map['scrollOffset']),
        anchorStatusId: '${map['anchorStatusId'] ?? ''}',
        anchorOffset: jsonDouble(map['anchorOffset']),
        savedAtMs: jsonInt(map['savedAtMs']),
      );
    } catch (_) {
      return null;
    }
  }
}

/// Persists feed items and exact scroll offset per account and group so killing
/// the app and reopening resumes seamlessly where the user stopped reading
/// (Share's `start_refresh_status == false` behavior).
class FeedCacheStore {
  FeedCacheStore._();

  static final FeedCacheStore instance = FeedCacheStore._();

  static const _kvPrefix = 'share_feed_cache_v2_';
  static const _anchorPrefix = 'share_feed_anchor_v2_';
  static const _groupSelPrefix = 'share_feed_group_v2_';

  final Map<String, PreloadedFeedCache> _preloadedByUid = {};
  Directory? _cacheDir;
  bool _legacyPrefsPurged = false;

  /// Initializes dedicated per-key file storage under `<supportDir>/feed_cache/`
  /// so multi-MB feed snapshots never pollute the single `SharedPreferences` XML file.
  Future<void> init(String supportDirPath) async {
    try {
      final dir = Directory('$supportDirPath${Platform.pathSeparator}feed_cache');
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      _cacheDir = dir;
    } catch (_) {}
  }

  static int _tmpWriteSeq = 0;
  final Map<String, Future<void>> _writeQueues = {};

  Future<T> _serializeKey<T>(String key, Future<T> Function() action) {
    final prev = _writeQueues[key] ?? Future<void>.value();
    final completer = Completer<T>();
    final next = prev.catchError((_) {}).then((_) async {
      try {
        completer.complete(await action());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    _writeQueues[key] = next;
    next.whenComplete(() {
      if (identical(_writeQueues[key], next)) {
        _writeQueues.remove(key);
      }
    });
    return completer.future;
  }

  Future<void> _atomicWriteFile(File file, String value) async {
    final tmp = File('${file.path}.${++_tmpWriteSeq}.tmp');
    try {
      await tmp.writeAsString(value, flush: false);
      await tmp.rename(file.path);
    } catch (_) {
      try {
        if (await tmp.exists()) {
          await tmp.delete();
        }
      } catch (_) {}
      await file.writeAsString(value, flush: false);
    }
  }

  Future<void> _migrateToFileIfMissing(String key, String value) async {
    final file = _fileForKey(key);
    if (file == null) return;
    await _serializeKey<void>(key, () async {
      try {
        if (!await file.exists()) {
          await _atomicWriteFile(file, value);
        }
      } catch (_) {}
    });
  }

  File? _fileForKey(String key) {
    final dir = _cacheDir;
    if (dir == null) return null;
    final safe = key.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    return File('${dir.path}${Platform.pathSeparator}$safe.json');
  }

  void _scheduleLegacyPrefsPurge() {
    if (_legacyPrefsPurged || _cacheDir == null) return;
    _legacyPrefsPurged = true;
    unawaited(() async {
      try {
        final prefs = await SharedPreferences.getInstance();
        final legacyKeys = prefs
            .getKeys()
            .where((k) =>
                k.startsWith(_kvPrefix) ||
                k.startsWith(_anchorPrefix) ||
                k.startsWith(_groupSelPrefix))
            .toList(growable: false);
        for (final k in legacyKeys) {
          final val = prefs.getString(k);
          if (val != null && val.isNotEmpty) {
            await _migrateToFileIfMissing(k, val);
          }
          await prefs.remove(k);
        }
      } catch (_) {}
    }());
  }

  String _scopeUid(String uid) => uid.trim().isEmpty ? 'guest' : uid.trim();

  String _snapshotKey(String uid, String groupKey) =>
      '$_kvPrefix${_scopeUid(uid)}_${groupKey.isEmpty ? 'all' : groupKey}';

  String _anchorKey(String uid, String groupKey) =>
      '$_anchorPrefix${_scopeUid(uid)}_${groupKey.isEmpty ? 'all' : groupKey}';

  String _groupKey(String uid) => '$_groupSelPrefix${_scopeUid(uid)}';

  CachedTimelineSnapshot? _mergeAnchor(
    CachedTimelineSnapshot? snap,
    _CachedScrollAnchor? anchor,
  ) {
    if (snap == null || anchor == null) return snap;
    if (anchor.savedAtMs < snap.savedAtMs) return snap;
    if (anchor.anchorStatusId.isNotEmpty &&
        !snap.items.any((s) => s.id == anchor.anchorStatusId)) {
      return snap;
    }
    return CachedTimelineSnapshot(
      groupKey: snap.groupKey,
      items: snap.items,
      maxId: snap.maxId,
      page: snap.page,
      hasMore: snap.hasMore,
      usingGuestFeed: snap.usingGuestFeed,
      scrollOffset: anchor.scrollOffset < 0 ? 0 : anchor.scrollOffset,
      anchorStatusId: anchor.anchorStatusId,
      anchorOffset: anchor.anchorOffset,
      savedAtMs: anchor.savedAtMs,
    );
  }

  /// Pre-parses the saved feed cache from dedicated per-group file storage (with
  /// background isolate JSON decoding for large snapshots) so `FeedPage` renders
  /// cached statuses immediately without stalling `runApp()`.
  @visibleForTesting
  void resetForTest() {
    _cacheDir = null;
    _legacyPrefsPurged = false;
    _preloadedByUid.clear();
    _writeQueues.clear();
  }

  Future<void> preloadForColdStart(
    String uid, {
    bool startRefresh = false,
  }) async {
    try {
      final rawGroup = await _readRaw(_groupKey(uid), allowSqlFallback: false);
      final lastGroup = CachedGroupSelection.tryParse(rawGroup);
      final groupKey = lastGroup?.groupKey ?? 'all';
      final results = await Future.wait<String?>([
        _readRaw(_snapshotKey(uid, groupKey), allowSqlFallback: false),
        _readRaw(_anchorKey(uid, groupKey), allowSqlFallback: false),
      ]);
      final rawSnap = await CachedTimelineSnapshot.parseAsync(results[0]);
      final anchor = _CachedScrollAnchor.tryParse(results[1]);
      final snapshot = _mergeAnchor(rawSnap, anchor);
      if (lastGroup != null || snapshot != null) {
        _preloadedByUid[_scopeUid(uid)] = PreloadedFeedCache(
          lastGroup: lastGroup,
          snapshot: snapshot,
        );
      }
    } catch (_) {}
    _scheduleLegacyPrefsPurge();
  }

  PreloadedFeedCache? takePreloaded(String uid) =>
      _preloadedByUid.remove(_scopeUid(uid));

  Future<String?> _readRaw(String key, {bool allowSqlFallback = true}) async {
    // Primary: dedicated per-key file (never touches SharedPreferences XML).
    final file = _fileForKey(key);
    if (file != null) {
      try {
        if (await file.exists()) {
          final v = await file.readAsString();
          if (v.isNotEmpty) return v;
        }
      } catch (_) {}
    }
    // Secondary (read-only O(1) in-memory map lookup): legacy SharedPreferences migration.
    try {
      final prefs = await SharedPreferences.getInstance();
      final prefVal = prefs.getString(key);
      if (prefVal != null && prefVal.isNotEmpty) {
        unawaited(_migrateToFileIfMissing(key, prefVal));
        return prefVal;
      }
    } catch (_) {}
    // Tertiary: SQLite KV fallback (skipped during cold-start preload to avoid FFI blocking).
    if (allowSqlFallback && ShareCore.instance.isInitialized) {
      try {
        final v = await ShareCore.instance.kvGet(key);
        if (v != null && v.isNotEmpty) {
          unawaited(_migrateToFileIfMissing(key, v));
          return v;
        }
      } catch (_) {}
    }
    return null;
  }

  Future<void> _writeRaw(String key, String value) async {
    final file = _fileForKey(key);
    if (file != null) {
      final wrote = await _serializeKey<bool>(key, () async {
        try {
          await _atomicWriteFile(file, value);
          return true;
        } catch (_) {
          return false;
        }
      });
      if (wrote) return;
    }
    if (ShareCore.instance.isInitialized) {
      try {
        await ShareCore.instance.kvSet(key, value);
      } catch (_) {}
    }
  }

  Future<CachedTimelineSnapshot?> loadSnapshot(
    String uid, {
    String groupKey = 'all',
  }) async {
    final results = await Future.wait<String?>([
      _readRaw(_snapshotKey(uid, groupKey)),
      _readRaw(_anchorKey(uid, groupKey)),
    ]);
    final snap = await CachedTimelineSnapshot.parseAsync(results[0]);
    final anchor = _CachedScrollAnchor.tryParse(results[1]);
    return _mergeAnchor(snap, anchor);
  }

  /// Lightweight ~100-byte scroll position save that avoids re-serializing up
  /// to 240 full [Status] objects on every scroll pause.
  Future<void> saveScrollAnchor(
    String uid, {
    String groupKey = 'all',
    required double scrollOffset,
    String anchorStatusId = '',
    double anchorOffset = 0,
    int? savedAtMs,
  }) async {
    final anchor = _CachedScrollAnchor(
      scrollOffset: scrollOffset < 0 ? 0 : scrollOffset,
      anchorStatusId: anchorStatusId,
      anchorOffset: anchorOffset,
      savedAtMs: savedAtMs ?? DateTime.now().millisecondsSinceEpoch,
    );
    await _writeRaw(
      _anchorKey(uid, groupKey),
      jsonEncode(anchor.toJson()),
    );
  }

  Future<void> saveSnapshot(
    String uid,
    CachedTimelineSnapshot snapshot,
  ) async {
    if (snapshot.items.isEmpty) return;
    final savedAt = snapshot.savedAtMs > 0
        ? snapshot.savedAtMs
        : DateTime.now().millisecondsSinceEpoch;
    final trimmed = CachedTimelineSnapshot(
      groupKey: snapshot.groupKey,
      items: snapshot.items,
      maxId: snapshot.maxId,
      page: snapshot.page,
      hasMore: snapshot.hasMore,
      usingGuestFeed: snapshot.usingGuestFeed,
      scrollOffset: snapshot.scrollOffset < 0 ? 0 : snapshot.scrollOffset,
      anchorStatusId: snapshot.anchorStatusId,
      anchorOffset: snapshot.anchorOffset,
      savedAtMs: savedAt,
    ).trimmedForCache();
    final anchor = _CachedScrollAnchor(
      scrollOffset: trimmed.scrollOffset,
      anchorStatusId: trimmed.anchorStatusId,
      anchorOffset: trimmed.anchorOffset,
      savedAtMs: savedAt,
    );
    final snapJson = trimmed.items.length >= 20
        ? await Isolate.run(() => jsonEncode(trimmed.toJson()))
        : jsonEncode(trimmed.toJson());
    await Future.wait<void>([
      _writeRaw(_snapshotKey(uid, trimmed.groupKey), snapJson),
      _writeRaw(_anchorKey(uid, trimmed.groupKey), jsonEncode(anchor.toJson())),
    ]);
  }

  Future<CachedGroupSelection?> loadLastGroup(String uid) async {
    final raw = await _readRaw(_groupKey(uid));
    return CachedGroupSelection.tryParse(raw);
  }

  Future<void> saveLastGroup(String uid, CachedGroupSelection selection) async {
    await _writeRaw(_groupKey(uid), jsonEncode(selection.toJson()));
  }
}
