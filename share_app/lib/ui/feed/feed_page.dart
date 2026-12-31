import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/api.dart';
import '../../core/feedback.dart';
import '../../core/feed_cache.dart';
import '../../core/following_directory.dart';
import '../../core/image_disk_cache.dart';
import '../../core/groups.dart';
import '../../core/keyword_filter.dart';
import '../../core/models.dart';
import '../../core/scroll_idle_controller.dart';
import '../../core/session.dart';
import '../../core/settings.dart';
import '../../core/share_core.dart';
import '../app_theme.dart';
import '../common/share_actions.dart';
import '../common/status_action_sheet.dart';
import '../detail/status_detail_page.dart';
import '../login/login_page.dart';
import '../media/gallery_page.dart';
import '../profile/user_page.dart';
import '../search/search_page.dart';
import '../shell/share_drawer.dart';
import '../widgets/liquid_glass.dart';
import 'card_shot.dart';
import 'status_card.dart';

class FeedPage extends ConsumerStatefulWidget {
  /// 抽屉里点「首页 / 热门 / 消息」时由外壳切 tab。
  final void Function(int index)? onSelectTab;

  /// 外壳提供宿主抽屉回调，避免被底部导航栏遮挡。
  final VoidCallback? onOpenDrawer;

  const FeedPage({super.key, this.onSelectTab, this.onOpenDrawer});

  @override
  ConsumerState<FeedPage> createState() => FeedPageState();
}

/// 首页两个固定时间线（其余分组统一走 [WeiboGroup]）。
enum FeedGroup { follow, hot }

class FeedPageState extends ConsumerState<FeedPage>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  final List<Status> _items = [];
  final ScrollController _controller = ScrollController();
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();

  bool _loading = true;
  bool _loadingMore = false;
  final ValueNotifier<bool> _loadingMoreNotifier = ValueNotifier<bool>(false);
  final Set<String> _seenIds = <String>{};
  bool _hasMore = true;
  int _page = 1;
  String? _maxId;
  String? _error;
  bool _usingGuestFeed = false;
  FeedGroup? _forcedGroup;
  double _lastKnownOffset = 0;
  String _lastKnownAnchorId = '';
  double _lastKnownAnchorOffset = 0;
  double _rememberedTopToggleOffset = 0;
  String _cachedAccountUid = '';
  bool _disposing = false;
  bool _isRestoringScroll = false;
  int _restoreToken = 0;
  Timer? _saveDebounce;
  Timer? _snapshotDebounce;
  String _lastSavedSig = '';
  String _lastSavedItemsSig = '';
  bool _cachedScrollIdleLoadPhoto = false;
  bool _cachedToolbarFixOnScroll = true;
  bool _toolbarVisible = true;
  double _toolbarScrollAccum = 0;
  late final AnimationController _toolbarController = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 300),
    value: 1.0,
  );
  late final Animation<double> _toolbarCurve = CurvedAnimation(
    parent: _toolbarController,
    curve: Curves.easeOutQuart,
    reverseCurve: Curves.easeInOutCubic,
  );
  late final Animation<Offset> _toolbarSlide = Tween<Offset>(
    begin: const Offset(0, -1),
    end: Offset.zero,
  ).animate(_toolbarCurve);
  late final Animation<Offset> _glassToolbarSlide = Tween<Offset>(
    begin: const Offset(0, -1.5),
    end: Offset.zero,
  ).animate(_toolbarCurve);

  /// 当前分组；`null` = 全部关注。
  WeiboGroup? _group;
  List<WeiboGroup> _groups = const [];
  bool _groupsLoaded = false;

  void _setToolbarVisible(bool visible) {
    if (_toolbarVisible == visible) return;
    _toolbarVisible = visible;
    _toolbarScrollAccum = 0;
    if (visible) {
      _toolbarController.forward();
    } else {
      _toolbarController.reverse();
    }
  }

  RenderBox? _viewportBox() {
    if (!_controller.hasClients) return null;
    final ro = _controller.position.context.storageContext.findRenderObject();
    if (ro is! RenderBox || !ro.attached || !ro.hasSize) return null;
    return ro;
  }

  ({String statusId, double anchorOffset})? _captureAnchor() {
    if (_items.isEmpty) return null;
    final viewportBox = _viewportBox();
    if (viewportBox == null) return null;

    String? bestId;
    double bestTop = double.infinity;
    final vpHeight = viewportBox.size.height;
    for (final entry in mountedStatusCardEntries) {
      final ro = findStatusCardRenderBox(entry.key, ancestor: viewportBox);
      if (ro == null) continue;
      final top = ro.localToGlobal(Offset.zero, ancestor: viewportBox).dy;
      final bottom = top + ro.size.height;
      if (bottom <= 0.5 || top > vpHeight) continue;
      if (top < bestTop) {
        bestTop = top;
        bestId = entry.key;
      }
    }
    if (bestId == null) return null;
    var anchorOffset = -bestTop;
    if (_controller.offset <= 0.5 && anchorOffset < 0) {
      anchorOffset = 0;
    }
    return (statusId: bestId, anchorOffset: anchorOffset);
  }

  void _cancelRestore() {
    _restoreToken++;
    _isRestoringScroll = false;
  }

  @override
  void initState() {
    super.initState();
    _cachedAccountUid = ref.read(sessionProvider).account?.uid ?? '';
    WidgetsBinding.instance.addObserver(this);
    _controller.addListener(_onScroll);

    final preloaded = FeedCacheStore.instance.takePreloaded(_cachedAccountUid);
    final startRefresh = ref.read(settingsProvider).flag('start_refresh_status');
    var hasSyncCache = false;
    CachedTimelineSnapshot? preloadedSnap;
    if (preloaded != null) {
      final last = preloaded.lastGroup;
      if (last != null && !startRefresh) {
        if (last.groupKey == 'hot') {
          _forcedGroup = FeedGroup.hot;
        } else if (last.groupKey.startsWith('group_')) {
          final gid = last.groupKey.substring('group_'.length);
          if (gid.isNotEmpty) {
            _group = WeiboGroup(
              gid: gid,
              title: last.title.isEmpty ? '分组' : last.title,
              containerId: last.isHotChannel ? '102803' : '',
              type: last.isHotChannel ? '8888' : '',
            );
          }
        }
      }
      preloadedSnap = preloaded.snapshot;
      if (preloadedSnap != null && preloadedSnap.items.isNotEmpty) {
        _applyRestoredSnapshotFields(preloadedSnap);
        hasSyncCache = true;
      }
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      _loadGroups();
      if (hasSyncCache && !startRefresh) {
        _restoreScrollPosition(
          preloadedSnap!.scrollOffset,
          anchorStatusId: preloadedSnap.anchorStatusId,
          anchorOffset: preloadedSnap.anchorOffset,
        );
      } else if (hasSyncCache && startRefresh) {
        unawaited(_loadFirst(scrollToTopAfter: true, force: true));
      } else {
        _restoreOrLoadFirst();
      }
    });
  }

  @override
  void dispose() {
    _disposing = true;
    _cancelRestore();
    _saveDebounce?.cancel();
    _snapshotDebounce?.cancel();
    _loadingMoreNotifier.dispose();
    if (_items.isNotEmpty) {
      unawaited(_saveCacheSnapshot());
    }
    WidgetsBinding.instance.removeObserver(this);
    _toolbarController.dispose();
    _controller.removeListener(_onScroll);
    _controller.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached ||
        state == AppLifecycleState.hidden) {
      _saveDebounce?.cancel();
      _snapshotDebounce?.cancel();
      if (_items.isNotEmpty) {
        unawaited(_saveCacheSnapshot());
      }
    }
  }

  void _onScroll() {
    if (!mounted || _disposing || _isRestoringScroll || !_controller.hasClients) {
      return;
    }
    final position = _controller.position;
    _lastKnownOffset = position.pixels;
    if (_lastKnownOffset <= 0.5 && _items.isNotEmpty) {
      _lastKnownAnchorId = _items.first.id;
      _lastKnownAnchorOffset = 0;
    }
    // 预读模式 loads the next page earlier so the reader never waits; only read
    // settingsProvider once scrolled within 900px of the bottom to avoid extra
    // Riverpod reads on every scroll frame.
    final remaining = position.maxScrollExtent - position.pixels;
    if (remaining < 900.0) {
      final margin = ref.read(settingsProvider).preread ? 900.0 : 200.0;
      if (remaining < margin) {
        _loadMore();
      }
    }
  }

  void _scheduleAnchorSave() {
    _saveDebounce?.cancel();
    _saveDebounce = Timer(const Duration(milliseconds: 180), () {
      if (mounted && !_disposing && _items.isNotEmpty) {
        unawaited(_saveCacheAnchorOnly());
      }
    });
  }

  bool get _loggedIn => ref.read(sessionProvider).isLoggedIn;
  String get _accountUid => (mounted && !_disposing)
      ? (_cachedAccountUid = ref.read(sessionProvider).account?.uid ?? '')
      : _cachedAccountUid;

  String get _currentGroupKey {
    if (_forcedGroup == FeedGroup.hot || (_group?.isHotChannel ?? false)) {
      return 'hot';
    }
    final gid = _group?.gid.trim() ?? '';
    return gid.isNotEmpty ? 'group_$gid' : 'all';
  }

  /// 关键词 / 博主 / 来源 / 推荐赞过 三段过滤 + 逆序排序 (`read_verse_order`)。
  List<Status> _filter(List<Status> source) {
    final settings = ref.read(settingsProvider);
    var out = applyStatusFilters(source, settings);
    if (!settings.showRecommendStatus) {
      out = out
          .where((s) =>
              !s.visibleTitle.contains('赞过') &&
              !s.visibleTitle.contains('推荐') &&
              !s.visibleTitle.contains('打赏'))
          .toList();
    }
    if (settings.readVerseOrder && out.length > 1) {
      out = out.reversed.toList();
    }
    return out;
  }

  Future<void> _restoreOrLoadFirst() async {
    final settings = ref.read(settingsProvider);
    final startRefresh = settings.flag('start_refresh_status');
    final uid = _accountUid;

    CachedGroupSelection? last;
    CachedTimelineSnapshot? snap;
    if (!startRefresh && _forcedGroup == null && _group == null) {
      final results = await Future.wait<Object?>([
        FeedCacheStore.instance.loadLastGroup(uid),
        FeedCacheStore.instance.loadSnapshot(uid, groupKey: 'all'),
      ]);
      last = results[0] as CachedGroupSelection?;
      snap = results[1] as CachedTimelineSnapshot?;

      if (last != null && mounted) {
        if (last.groupKey == 'hot') {
          setState(() => _forcedGroup = FeedGroup.hot);
          snap = await FeedCacheStore.instance.loadSnapshot(uid, groupKey: 'hot');
        } else if (last.groupKey.startsWith('group_')) {
          final gid = last.groupKey.substring('group_'.length);
          if (gid.isNotEmpty) {
            setState(() {
              _group = WeiboGroup(
                gid: gid,
                title: last!.title.isEmpty ? '分组' : last.title,
                containerId: last.isHotChannel ? '102803' : '',
                type: last.isHotChannel ? '8888' : '',
              );
            });
            snap = await FeedCacheStore.instance.loadSnapshot(uid, groupKey: last.groupKey);
          }
        }
      }
    } else {
      snap = await FeedCacheStore.instance.loadSnapshot(
        uid,
        groupKey: _currentGroupKey,
      );
    }

    if (!mounted) return;
    final restored = snap;

    if (restored != null && restored.items.isNotEmpty && !startRefresh) {
      _applyRestoredSnapshot(restored);
      return;
    }

    await _loadFirst(scrollToTopAfter: true, force: true);
  }

  String _computeItemsSig() => _items.isEmpty
      ? ''
      : '$_cachedAccountUid|$_currentGroupKey|${_items.length}|${_items.first.id}|${_items.last.id}|$_maxId|$_page|$_hasMore';

  void _replaceItems(List<Status> next) {
    _items
      ..clear()
      ..addAll(next);
    _seenIds
      ..clear()
      ..addAll(next.map((s) => s.id));
  }

  void _clearItems() {
    _items.clear();
    _seenIds.clear();
  }

  void _applyRestoredSnapshotFields(CachedTimelineSnapshot snap) {
    final filtered = _filter(snap.items);
    _replaceItems(filtered);
    _maxId = snap.maxId;
    _page = snap.page;
    _hasMore = snap.hasMore;
    _usingGuestFeed = snap.usingGuestFeed;
    _loading = false;
    _error = null;
    _lastKnownOffset = snap.scrollOffset;
    _lastKnownAnchorId = snap.anchorStatusId;
    _lastKnownAnchorOffset = snap.anchorOffset;
    _lastSavedItemsSig = _computeItemsSig();
  }

  void _applyRestoredSnapshot(CachedTimelineSnapshot snap) {
    setState(() => _applyRestoredSnapshotFields(snap));
    if (_loggedIn && !_usingGuestFeed && _accountUid.isNotEmpty) {
      FollowingDirectory.instance.recordStatuses(_accountUid, _items);
    }
    _restoreScrollPosition(
      snap.scrollOffset,
      anchorStatusId: snap.anchorStatusId,
      anchorOffset: snap.anchorOffset,
    );
  }

  void _restoreScrollPosition(
    double offset, {
    String anchorStatusId = '',
    double anchorOffset = 0,
  }) {
    final token = ++_restoreToken;
    final anchorIndex = anchorStatusId.isEmpty
        ? -1
        : _items.indexWhere((s) => s.id == anchorStatusId);
    if (offset <= 0.5 &&
        (anchorIndex < 0 || (anchorIndex == 0 && anchorOffset <= 0.5))) {
      _isRestoringScroll = false;
      return;
    }
    _isRestoringScroll = true;

    var controllerWaitAttempts = 0;
    var layoutAttempts = 0;
    var didInitialJump = false;
    var stalledCount = 0;
    double? lastJumpTarget;

    void finish() {
      if (!mounted || token != _restoreToken) return;
      _isRestoringScroll = false;
      if (_controller.hasClients) {
        _lastKnownOffset = _controller.offset;
        final live = _captureAnchor();
        if (live != null) {
          _lastKnownAnchorId = live.statusId;
          _lastKnownAnchorOffset = live.anchorOffset;
        }
      }
    }

    void step() {
      if (!mounted || token != _restoreToken) return;
      if (!_controller.hasClients) {
        if (controllerWaitAttempts < 6) {
          controllerWaitAttempts++;
          WidgetsBinding.instance.addPostFrameCallback((_) => step());
        } else {
          finish();
        }
        return;
      }

      final position = _controller.position;
      final maxExtent = position.maxScrollExtent;

      if (!didInitialJump) {
        didInitialJump = true;
        final initialGuess = offset > 0.5
            ? offset
            : (anchorIndex > 0 ? anchorIndex * 240.0 + anchorOffset : anchorOffset);
        final initialTarget = initialGuess.clamp(0.0, maxExtent);
        if ((_controller.offset - initialTarget).abs() > 0.5) {
          _controller.jumpTo(initialTarget);
        }
        if (anchorIndex < 0) {
          if (maxExtent < offset && layoutAttempts < 4) {
            layoutAttempts++;
            Future<void>.delayed(const Duration(milliseconds: 50), step);
          } else {
            finish();
          }
          return;
        }
        WidgetsBinding.instance.addPostFrameCallback((_) => step());
        return;
      }

      if (anchorIndex < 0) {
        final target = offset.clamp(0.0, maxExtent);
        if ((_controller.offset - target).abs() > 0.5) {
          _controller.jumpTo(target);
        }
        if (maxExtent < offset && layoutAttempts < 4) {
          layoutAttempts++;
          Future<void>.delayed(const Duration(milliseconds: 50), step);
        } else {
          finish();
        }
        return;
      }

      final viewportBox = _viewportBox();
      if (viewportBox == null) {
        if (layoutAttempts < 6) {
          layoutAttempts++;
          WidgetsBinding.instance.addPostFrameCallback((_) => step());
        } else {
          finish();
        }
        return;
      }

      final anchorRo = findStatusCardRenderBox(anchorStatusId, ancestor: viewportBox);
      if (anchorRo != null) {
        final cardTop = anchorRo.localToGlobal(Offset.zero, ancestor: viewportBox).dy;
        final desiredTop = -anchorOffset;
        final delta = cardTop - desiredTop;
        final target = (_controller.offset + delta).clamp(0.0, maxExtent);
        final move = target - _controller.offset;
        if (move.abs() > 0.75 && layoutAttempts < 12) {
          layoutAttempts++;
          _controller.jumpTo(target);
          WidgetsBinding.instance.addPostFrameCallback((_) => step());
          return;
        }
        finish();
        return;
      }

      if (layoutAttempts >= 12) {
        finish();
        return;
      }

      int? minIdx;
      int? maxIdx;
      double minTop = 0;
      double maxBottom = 0;
      final indexMap = <String, int>{
        for (var i = 0; i < _items.length; i++) _items[i].id: i,
      };
      for (final entry in mountedStatusCardEntries) {
        final i = indexMap[entry.key];
        if (i == null) continue;
        final ro = findStatusCardRenderBox(entry.key, ancestor: viewportBox);
        if (ro == null) continue;
        final top = ro.localToGlobal(Offset.zero, ancestor: viewportBox).dy;
        final bottom = top + ro.size.height;
        if (minIdx == null || i < minIdx) {
          minIdx = i;
          minTop = top;
        }
        if (maxIdx == null || i > maxIdx) {
          maxIdx = i;
          maxBottom = bottom;
        }
      }

      if (minIdx == null || maxIdx == null) {
        layoutAttempts++;
        WidgetsBinding.instance.addPostFrameCallback((_) => step());
        return;
      }

      final visibleSpan = maxBottom - minTop;
      final visibleCount = maxIdx - minIdx + 1;
      final avgStride = (visibleCount > 0 && visibleSpan > 20)
          ? visibleSpan / visibleCount
          : 240.0;

      final double estimatedDelta;
      if (anchorIndex > maxIdx) {
        final remaining = anchorIndex - maxIdx - 1;
        estimatedDelta = math.max(
          viewportBox.size.height * 0.5,
          maxBottom + remaining * avgStride + anchorOffset,
        );
      } else {
        final remaining = minIdx - anchorIndex;
        estimatedDelta = math.min(
          -viewportBox.size.height * 0.5,
          minTop - remaining * avgStride + anchorOffset,
        );
      }

      final nextTarget = (_controller.offset + estimatedDelta).clamp(0.0, maxExtent);
      final prevTarget = lastJumpTarget;
      if (prevTarget != null &&
          (nextTarget - prevTarget).abs() < 0.5 &&
          (nextTarget - _controller.offset).abs() < 0.5) {
        stalledCount++;
        if (stalledCount >= 2) {
          finish();
          return;
        }
      } else {
        stalledCount = 0;
      }
      lastJumpTarget = nextTarget;
      layoutAttempts++;
      _controller.jumpTo(nextTarget);
      WidgetsBinding.instance.addPostFrameCallback((_) => step());
    }

    WidgetsBinding.instance.addPostFrameCallback((_) => step());
  }

  ({double offset, String anchorId, double anchorOffset}) _resolveSaveAnchor({
    double? offsetOverride,
    String? anchorIdOverride,
    double? anchorOffsetOverride,
  }) {
    final offset = offsetOverride ??
        (_controller.hasClients ? _controller.offset : _lastKnownOffset);
    _lastKnownOffset = offset;

    String anchorId;
    double anchorOffset;
    if (offset <= 0.5) {
      anchorId = _items.first.id;
      anchorOffset = 0;
    } else if (anchorIdOverride != null) {
      anchorId = anchorIdOverride;
      anchorOffset = anchorOffsetOverride ?? 0;
    } else {
      final live = _captureAnchor();
      if (live != null) {
        anchorId = live.statusId;
        anchorOffset = live.anchorOffset;
      } else {
        final keepLast = _lastKnownAnchorId.isNotEmpty &&
            _items.any((s) => s.id == _lastKnownAnchorId);
        anchorId = keepLast ? _lastKnownAnchorId : '';
        anchorOffset = keepLast ? _lastKnownAnchorOffset : 0;
      }
    }
    _lastKnownAnchorId = anchorId;
    _lastKnownAnchorOffset = anchorOffset;
    return (offset: offset, anchorId: anchorId, anchorOffset: anchorOffset);
  }

  Future<void> _saveCacheAnchorOnly() async {
    if (_items.isEmpty) return;
    final uid = _cachedAccountUid;
    final pos = _resolveSaveAnchor();
    final itemsSig = _computeItemsSig();
    final sig = '$itemsSig|${pos.offset.toStringAsFixed(1)}|${pos.anchorId}|${pos.anchorOffset.toStringAsFixed(1)}';
    if (sig == _lastSavedSig) return;
    _lastSavedSig = sig;
    await FeedCacheStore.instance.saveScrollAnchor(
      uid,
      groupKey: _currentGroupKey,
      scrollOffset: pos.offset,
      anchorStatusId: pos.anchorId,
      anchorOffset: pos.anchorOffset,
    );
  }

  Future<void> _saveCacheSnapshot({
    double? offsetOverride,
    String? anchorIdOverride,
    double? anchorOffsetOverride,
    bool forceItems = false,
  }) async {
    _saveDebounce?.cancel();
    if (_items.isEmpty) return;
    final uid = _cachedAccountUid;
    final pos = _resolveSaveAnchor(
      offsetOverride: offsetOverride,
      anchorIdOverride: anchorIdOverride,
      anchorOffsetOverride: anchorOffsetOverride,
    );

    final itemsSig = _computeItemsSig();
    final sig =
        '$itemsSig|${pos.offset.toStringAsFixed(1)}|${pos.anchorId}|${pos.anchorOffset.toStringAsFixed(1)}';
    if (!forceItems && sig == _lastSavedSig) return;
    _lastSavedSig = sig;

    if (!forceItems && itemsSig == _lastSavedItemsSig) {
      await FeedCacheStore.instance.saveScrollAnchor(
        uid,
        groupKey: _currentGroupKey,
        scrollOffset: pos.offset,
        anchorStatusId: pos.anchorId,
        anchorOffset: pos.anchorOffset,
      );
      return;
    }
    _lastSavedItemsSig = itemsSig;

    await FeedCacheStore.instance.saveSnapshot(
      uid,
      CachedTimelineSnapshot(
        groupKey: _currentGroupKey,
        items: List<Status>.from(_items),
        maxId: _maxId,
        page: _page,
        hasMore: _hasMore,
        usingGuestFeed: _usingGuestFeed,
        scrollOffset: pos.offset,
        anchorStatusId: pos.anchorId,
        anchorOffset: pos.anchorOffset,
      ),
    );
    await FeedCacheStore.instance.saveLastGroup(
      uid,
      CachedGroupSelection(
        groupKey: _currentGroupKey,
        title: _group?.label ?? '',
        isHotChannel: _group?.isHotChannel ?? (_forcedGroup == FeedGroup.hot),
      ),
    );
  }

  Future<void> _loadGroups() async {
    try {
      final set = await WeiboApi.instance.groups();
      if (!mounted) return;
      final loaded = set.categories
          .expand((c) => c.groups)
          .where((g) => g.gid.isNotEmpty && !g.isHotChannel)
          .toList();
      setState(() {
        _groups = loaded;
        // Refresh cached group's display title once full groups list arrives.
        if (_group != null) {
          for (final g in loaded) {
            if (g.gid == _group!.gid) {
              _group = g;
              break;
            }
          }
        }
        _groupsLoaded = true;
      });
    } catch (_) {
      if (mounted) setState(() => _groupsLoaded = true);
    }
  }

  /// Called by the shell when the FAB asks for a different group.
  Future<void> switchGroup(FeedGroup group) async {
    if (_forcedGroup == group && _group == null) return;
    unawaited(_saveCacheSnapshot());
    setState(() {
      _forcedGroup = group;
      _group = null;
    });
    await _loadAfterGroupChange();
  }

  Future<void> selectGroup(WeiboGroup? group) async {
    unawaited(_saveCacheSnapshot());
    if (group == null) {
      setState(() {
        _group = null;
        _forcedGroup = null;
      });
      await _loadAfterGroupChange();
      return;
    }
    if (group.isHotChannel) {
      setState(() => _group = group);
      return switchGroup(FeedGroup.hot);
    }
    if (!_loggedIn) {
      _toast('分组时间线需要登录后查看');
      return;
    }
    setState(() {
      _group = group;
      _forcedGroup = null;
    });
    await _loadAfterGroupChange();
  }

  Future<void> _loadAfterGroupChange() async {
    final uid = _accountUid;
    final key = _currentGroupKey;
    unawaited(FeedCacheStore.instance.saveLastGroup(
      uid,
      CachedGroupSelection(
        groupKey: key,
        title: _group?.label ?? '',
        isHotChannel: _group?.isHotChannel ?? (_forcedGroup == FeedGroup.hot),
      ),
    ));

    final autoRefresh = ref.read(settingsProvider).flag('auto_refresh_status');
    final snap = autoRefresh
        ? null
        : await FeedCacheStore.instance.loadSnapshot(uid, groupKey: key);
    if (!mounted) return;
    if (snap != null && snap.items.isNotEmpty) {
      _applyRestoredSnapshot(snap);
      return;
    }
    await _reload();
  }

  Future<void> _reload() async {
    _cancelRestore();
    _setToolbarVisible(true);
    setState(() {
      _clearItems();
      _maxId = null;
      _hasMore = true;
      _lastKnownOffset = 0;
      _lastKnownAnchorId = '';
      _lastKnownAnchorOffset = 0;
    });
    await _loadFirst(scrollToTopAfter: true);
  }

  Future<void> refresh() => _loadFirst(scrollToTopAfter: true);

  Future<void> scrollToTopAndRefresh() async {
    _cancelRestore();
    _setToolbarVisible(true);
    if (_controller.hasClients && _controller.offset > 0) {
      _rememberedTopToggleOffset = _controller.offset;
      unawaited(_controller.animateTo(
        0,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
      ));
    }
    await _loadFirst(scrollToTopAfter: true);
  }

  void scrollToTop() {
    _cancelRestore();
    _setToolbarVisible(true);
    if (!_controller.hasClients) return;
    if (_controller.offset > 40) {
      _rememberedTopToggleOffset = _controller.offset;
    }
    _controller.animateTo(0,
        duration: const Duration(milliseconds: 260), curve: Curves.easeOut);
  }

  void toggleTopOrLastPosition() {
    if (!_controller.hasClients) return;
    if (_controller.offset > 40) {
      _setToolbarVisible(true);
      _rememberedTopToggleOffset = _controller.offset;
      _controller.animateTo(0,
          duration: const Duration(milliseconds: 260), curve: Curves.easeOut);
    } else if (_rememberedTopToggleOffset > 40) {
      final target = _rememberedTopToggleOffset.clamp(
        0.0,
        _controller.position.maxScrollExtent,
      );
      _controller.animateTo(
        target,
        duration: const Duration(milliseconds: 260),
        curve: Curves.easeOut,
      );
    }
  }

  void openDrawer() {
    if (widget.onOpenDrawer != null) {
      widget.onOpenDrawer!();
      return;
    }
    if (ref.read(settingsProvider).showDrawerFromLeft) {
      _scaffoldKey.currentState?.openDrawer();
    } else {
      _scaffoldKey.currentState?.openEndDrawer();
    }
  }

  /// FAB / 顶栏共用同一个分组浮层。
  void openGroupMenu() => _showGroupMenu();

  Future<void> _loadFirst({bool scrollToTopAfter = false, bool force = false}) async {
    if (_loading && !force) return;
    setState(() {
      _loading = true;
      _error = null;
      _page = 1;
    });
    try {
      final api = WeiboApi.instance;

      final count = ref.read(settingsProvider).feedPageSize;
      final wantHot = _forcedGroup == FeedGroup.hot ||
          (_group?.isHotChannel ?? false) ||
          !_loggedIn;
      Paged<Status> page;
      if (wantHot) {
        page = await api.hotTimeline(count: count);
        _usingGuestFeed = true;
      } else if (_group != null) {
        page = await api.feedTimeline(gid: _group!.gid, count: count, page: 1);
        _usingGuestFeed = false;
      } else {
        page = await api.homeTimeline(count: count, page: 1);
        _usingGuestFeed = false;
      }

      if (!mounted) return;
      final filtered = _filter(page.items);
      if (scrollToTopAfter) {
        _cancelRestore();
      }
      setState(() {
        _replaceItems(filtered);
        _maxId = page.maxId;
        _hasMore = page.hasMore;
        _page = 1;
        _loading = false;
        _error = null;
        if (scrollToTopAfter) {
          _lastKnownOffset = 0;
          _lastKnownAnchorId = filtered.isNotEmpty ? filtered.first.id : '';
          _lastKnownAnchorOffset = 0;
        }
      });
      if (scrollToTopAfter && _controller.hasClients && _controller.offset > 0) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _controller.hasClients) {
            _controller.jumpTo(0);
          }
        });
      }
      if (filtered.isNotEmpty) {
        if (!_usingGuestFeed && _loggedIn && _accountUid.isNotEmpty) {
          FollowingDirectory.instance.recordStatuses(_accountUid, filtered);
        }
        ShareFeedback.playSound(
          ref.read(settingsProvider),
          ShareFeedback.soundNewFeed,
        );
      }
      unawaited(_saveCacheSnapshot(
        offsetOverride: scrollToTopAfter ? 0.0 : null,
        forceItems: true,
      ));
    } catch (e) {
      if (!mounted) return;
      final msg = _humanize(e);
      final isAuthFailure = _isAuthFailureMessage(msg);
      // Only fall back to public hot feed on non-auth transient errors while empty.
      if (_loggedIn && _items.isEmpty && !isAuthFailure) {
        try {
          final page = await WeiboApi.instance
              .hotTimeline(count: ref.read(settingsProvider).feedPageSize);
          if (!mounted) return;
          setState(() {
            _replaceItems(_filter(page.items));
            _maxId = page.maxId;
            _hasMore = page.hasMore;
            _loading = false;
            _usingGuestFeed = true;
            _error = null;
          });
          return;
        } catch (_) {}
      }
      setState(() {
        _loading = false;
        if (_items.isEmpty) _error = msg;
      });
      if (_items.isNotEmpty) _toast(msg);
    }
  }

  bool _isAuthFailureMessage(String msg) =>
      msg.contains('登录状态已失效') ||
      msg.contains('未登录') ||
      msg.contains('请重新登录') ||
      msg.contains('暂无网页版 SUB Cookie') ||
      msg.contains('HTTP 401') ||
      msg.contains('HTTP 403');

  void _scheduleSnapshotSave() {
    _snapshotDebounce?.cancel();
    _snapshotDebounce = Timer(const Duration(milliseconds: 2500), () {
      _snapshotDebounce = null;
      if (!mounted || _disposing || _items.isEmpty) return;
      unawaited(_saveCacheSnapshot());
    });
  }

  Future<void> _loadMore() async {
    if (_loadingMore || !_hasMore || _loading) return;
    _loadingMore = true;
    _loadingMoreNotifier.value = true;
    try {
      final api = WeiboApi.instance;
      final count = ref.read(settingsProvider).feedPageSize;
      final nextPage = _page + 1;
      final useCursor = _maxId != null && _maxId!.isNotEmpty && _maxId != '0';
      final reqPage = useCursor ? 1 : nextPage;
      final Paged<Status> page;
      if (_loggedIn && !_usingGuestFeed) {
        page = _group != null
            ? await api.feedTimeline(
                gid: _group!.gid,
                maxId: _maxId,
                count: count,
                page: reqPage,
              )
            : await api.homeTimeline(maxId: _maxId, count: count, page: reqPage);
      } else {
        page = await api.hotTimeline(maxId: _maxId, count: count);
      }
      if (!mounted) return;
      late final List<Status> appended;
      setState(() {
        appended = _filter(page.items).where((s) => _seenIds.add(s.id)).toList();
        if (!_usingGuestFeed && _group?.isHotChannel != true && appended.length > 1) {
          WeiboApi.sortStatusesChronologically(appended);
        }
        _items.addAll(appended);
        _maxId = page.maxId;
        _hasMore = page.hasMore;
        _page = nextPage;
        _loadingMore = false;
        _loadingMoreNotifier.value = false;
      });
      if (!_usingGuestFeed &&
          _loggedIn &&
          _accountUid.isNotEmpty &&
          appended.isNotEmpty) {
        FollowingDirectory.instance.recordStatuses(_accountUid, appended);
      }
      _scheduleSnapshotSave();
    } catch (_) {
      if (!mounted) return;
      _loadingMore = false;
      _loadingMoreNotifier.value = false;
    }
  }

  Future<void> _toggleLike(Status status) async {
    final settings = ref.read(settingsProvider);
    ShareFeedback.vibrateLike(settings);
    final index = _items.indexWhere((e) => e.id == status.id);
    if (index < 0) return;
    final current = _items[index];
    final optimistic = current.copyWith(
      liked: !current.liked,
      attitudes: current.attitudes + (current.liked ? -1 : 1),
    );
    setState(() => _items[index] = optimistic);
    try {
      await WeiboApi.instance.like(current.id, current.liked);
    } catch (e) {
      if (!mounted) return;
      if (settings.flag('show_like_status_error')) {
        setState(() => _items[index] = current);
        _toast(_humanize(e));
      }
    }
  }

  void _removeStatus(String id) {
    setState(() {
      _items.removeWhere((e) => e.id == id);
      _seenIds.remove(id);
    });
    unawaited(_saveCacheSnapshot(forceItems: true));
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), behavior: SnackBarBehavior.floating),
    );
  }

  String _humanize(Object error) {
    final text = error.toString();
    final marker = text.indexOf('AnyhowException(');
    if (marker >= 0) {
      return text
          .substring(marker + 'AnyhowException('.length)
          .replaceAll(RegExp(r'\)+$'), '')
          .trim();
    }
    return text;
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<SessionState>(sessionProvider, (previous, next) {
      final prevUid = previous?.account?.uid ?? '';
      final nextUid = next.account?.uid ?? '';
      if (prevUid != nextUid || (previous?.isLoggedIn ?? false) != next.isLoggedIn) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          _cancelRestore();
          _setToolbarVisible(true);
          _clearItems();
          _maxId = null;
          _group = null;
          _forcedGroup = null;
          _lastKnownOffset = 0;
          _lastKnownAnchorId = '';
          _lastKnownAnchorOffset = 0;
          _lastSavedItemsSig = '';
          _lastSavedSig = '';
          _loadGroups();
          _restoreOrLoadFirst();
        });
      }
    });
    final feedSlice = ref.watch(
      settingsProvider.select(
        (s) => (
          showDrawerFromLeft: s.showDrawerFromLeft,
          toolbarFixOnScroll: s.toolbarFixOnScroll,
          scrollIdleLoadPhoto: s.scrollIdleLoadPhoto,
          fastScroll: s.fastScroll,
          cardStyle: s.cardStyle,
          cardBackground: s.cardBackground,
          themeKey: s.themeKey,
          followSystemDark: s.followSystemDark,
          autoNight: s.autoNight,
          nightFollowSystem: s.nightFollowSystem,
          nightThemeKey: s.nightThemeKey,
          customTheme: s.customTheme,
          nightManualLight: s.prefs['night_manual_light_trigger'],
          useLiquidGlass: s.useLiquidGlass,
        ),
      ),
    );
    _cachedScrollIdleLoadPhoto = feedSlice.scrollIdleLoadPhoto;
    _cachedToolbarFixOnScroll = feedSlice.toolbarFixOnScroll;
    final fromLeft = feedSlice.showDrawerFromLeft;
    if (feedSlice.toolbarFixOnScroll &&
        (!_toolbarVisible || _toolbarController.value < 1.0)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _setToolbarVisible(true);
      });
    }
    final drawer = widget.onOpenDrawer == null
        ? ShareDrawer(onSelectTab: widget.onSelectTab ?? (_) {})
        : null;
    final topPad = MediaQuery.paddingOf(context).top;
    final useGlass = feedSlice.useLiquidGlass;
    final toolbar = useGlass
        ? _buildLiquidGlassToolbar()
        : AppBar(
            primary: false,
            toolbarHeight: 52,
            automaticallyImplyLeading: false,
            leadingWidth: 50,
            leading: _avatarButton(),
            titleSpacing: 0,
            title: _groupSelector(),
            shape: Border(
              bottom: BorderSide(
                color: ShareColors.divider.withValues(alpha: 0.7),
                width: 0.5,
              ),
            ),
            actions: [
              IconButton(
                icon: const Icon(Icons.edit_outlined, size: 22),
                tooltip: '发微博',
                onPressed: () => openComposer(context),
              ),
              IconButton(
                icon: const Icon(Icons.search, size: 22),
                tooltip: '搜索',
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => const SearchPage()),
                ),
              ),
              const SizedBox(width: 4),
            ],
          );

    return Scaffold(
      key: _scaffoldKey,
      drawer: fromLeft ? drawer : null,
      endDrawer: fromLeft ? null : drawer,
      body: Stack(
        children: [
          Positioned.fill(
            top: useGlass ? 0 : topPad,
            child: MediaQuery.removePadding(
              context: context,
              removeTop: true,
              child: _buildBody(
                cardStyle: feedSlice.cardStyle,
                fastScroll: feedSlice.fastScroll,
                useLiquidGlass: useGlass,
                topPad: topPad,
              ),
            ),
          ),
          if (!useGlass && !ShareColors.isTransparent && topPad > 0)
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              height: topPad,
              child: ColoredBox(color: ShareColors.toolbarBg),
            ),
          if (useGlass) ...[
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: ShareGlassProgressiveTopEdge(
                height: topPad + 16,
              ),
            ),
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: FadeTransition(
                opacity: _toolbarCurve,
                child: ShareGlassProgressiveTopEdge(
                  height: topPad + 64,
                ),
              ),
            ),
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: _AnimatedToolbarHost(
                controller: _toolbarController,
                slide: _glassToolbarSlide,
                keepAliveWhenDismissed: true,
                child: Padding(
                  padding: EdgeInsets.only(top: topPad + 2),
                  child: toolbar,
                ),
              ),
            ),
          ] else
            Positioned(
              top: topPad,
              left: 0,
              right: 0,
              height: 52,
              child: ClipRect(
                child: _AnimatedToolbarHost(
                  controller: _toolbarController,
                  slide: _toolbarSlide,
                  child: toolbar,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildLiquidGlassToolbar() {
    return SizedBox(
      key: const ValueKey('liquid_glass_feed_toolbar'),
      height: 44,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Row(
          children: [
            SizedBox(
              width: 88,
              child: Align(
                alignment: Alignment.centerLeft,
                child: _avatarButton(compact: true),
              ),
            ),
            Expanded(
              child: Center(
                child: Material(
                  type: MaterialType.transparency,
                  child: _groupSelector(compact: true),
                ),
              ),
            ),
            SizedBox(
              width: 88,
              child: Align(
                alignment: Alignment.centerRight,
                child: ShareLiquidGlass(
                  capsule: true,
                  height: 38,
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        padding: EdgeInsets.zero,
                        visualDensity: VisualDensity.compact,
                        style: IconButton.styleFrom(
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                        icon: Icon(
                          Icons.edit_outlined,
                          size: 19,
                          color: ShareColors.textPrimary,
                        ),
                        tooltip: '发微博',
                        onPressed: () => openComposer(context),
                      ),
                      IconButton(
                        padding: EdgeInsets.zero,
                        visualDensity: VisualDensity.compact,
                        style: IconButton.styleFrom(
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                        icon: Icon(
                          Icons.search,
                          size: 20,
                          color: ShareColors.textPrimary,
                        ),
                        tooltip: '搜索',
                        onPressed: () => Navigator.of(context).push(
                          MaterialPageRoute(builder: (_) => const SearchPage()),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 顶栏左侧头像 —— 单击滑出抽屉，长按快速切账号（独立 Consumer 避免触发整页重建）。
  Widget _avatarButton({bool compact = false}) {
    return Consumer(
      builder: (context, ref, _) {
        final account = ref.watch(sessionProvider).account;
        final profile = ref.watch(meProfileProvider).valueOrNull;
        final avatar = profile?.avatar.isNotEmpty == true
            ? profile!.avatar
            : (account?.avatar ?? '');
        final avatarPic = ClipOval(
          child: SizedBox(
            width: compact ? 32 : 30,
            height: compact ? 32 : 30,
            child: avatar.isEmpty
                ? ColoredBox(
                    color: ShareColors.placeholder,
                    child: Icon(Icons.person,
                        size: 18, color: ShareColors.textSecondary),
                  )
                : shareNetworkImage(
                    avatar,
                    cacheWidth: 96,
                    fit: BoxFit.cover,
                    errorBuilder: (_, _, _) => ColoredBox(
                      color: ShareColors.placeholder,
                      child: Icon(Icons.person,
                          size: 18, color: ShareColors.textSecondary),
                    ),
                  ),
          ),
        );
        if (compact) {
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: openDrawer,
            onLongPress: openDrawer,
            child: Padding(
              padding: const EdgeInsets.all(2),
              child: Container(
                padding: const EdgeInsets.all(1.5),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: (ShareColors.isDark ? Colors.white : Colors.black)
                      .withValues(alpha: ShareColors.isDark ? 0.16 : 0.08),
                ),
                child: avatarPic,
              ),
            ),
          );
        }
        return InkWell(
          onTap: openDrawer,
          onLongPress: openDrawer,
          child: Padding(
            padding: const EdgeInsets.only(left: 14, right: 6),
            child: Center(child: avatarPic),
          ),
        );
      },
    );
  }

  /// 顶栏中间的「分组 ▾」，点开就是原版的分组浮层（液态玻璃模式为顶部液态玻璃下拉框）。
  Widget _groupSelector({bool compact = false}) {
    final title = _group?.label ?? (switch (_forcedGroup) {
      FeedGroup.hot => '热门',
      _ => '全部关注',
    });

    final inner = InkWell(
      borderRadius: compact ? BorderRadius.circular(18) : null,
      onTap: _showGroupMenu,
      onDoubleTap: refresh,
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: compact ? 8 : 4, vertical: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: compact ? 17 : 16.5,
                  fontWeight: compact ? FontWeight.w600 : FontWeight.w500,
                  color: compact ? ShareColors.textPrimary : null,
                ),
              ),
            ),
            Icon(
              Icons.keyboard_arrow_down_rounded,
              size: compact ? 19 : 20,
              color: compact
                  ? ShareColors.textPrimary.withValues(alpha: 0.72)
                  : ShareColors.textSecondary,
            ),
          ],
        ),
      ),
    );
    if (compact) return inner;
    return Align(
      alignment: Alignment.centerLeft,
      child: inner,
    );
  }

  Future<void> _showGroupMenu() async {
    if (!_groupsLoaded) _loadGroups();
    if (ref.read(settingsProvider).useLiquidGlass) {
      return _showLiquidGlassGroupDropdown();
    }
    final picked = await showModalBottomSheet<Object>(
      context: context,
      backgroundColor: ShareColors.cardBg,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
              child: Row(
                children: [
                  Text('切换分组',
                      style: TextStyle(fontSize: 13, color: ShareColors.textSecondary)),
                  const Spacer(),
                  if (_groups.isNotEmpty)
                    Text('${_groups.length + 2} 个',
                        style: TextStyle(fontSize: 11.5, color: ShareColors.textHint)),
                ],
              ),
            ),
            ListTile(
              dense: true,
              leading: Icon(Icons.dynamic_feed_outlined,
                  size: 20,
                  color: _group == null && _forcedGroup == null
                      ? ShareColors.accent
                      : ShareColors.textSecondary),
              title: const Text('全部关注', style: TextStyle(fontSize: 15)),
              subtitle: const Text('按关注时间排序', style: TextStyle(fontSize: 11.5)),
              onTap: () => Navigator.pop(ctx, 'follow'),
            ),
            ListTile(
              dense: true,
              leading: Icon(Icons.local_fire_department_outlined,
                  size: 20,
                  color: _forcedGroup == FeedGroup.hot
                      ? ShareColors.accent
                      : ShareColors.textSecondary),
              title: const Text('热门', style: TextStyle(fontSize: 15)),
              subtitle: const Text('公开时间线，未登录也可看', style: TextStyle(fontSize: 11.5)),
              onTap: () => Navigator.pop(ctx, 'hot'),
            ),
            for (final g in _groups)
              ListTile(
                dense: true,
                leading: Icon(
                  g.title.contains('好友') ? Icons.people_outline : Icons.folder_outlined,
                  size: 20,
                  color: _group?.gid == g.gid
                      ? ShareColors.accent
                      : ShareColors.textSecondary,
                ),
                title: Text(g.label, style: const TextStyle(fontSize: 15)),
                subtitle: g.count > 0
                    ? Text('${g.count} 个分组成员',
                        style: const TextStyle(fontSize: 11.5))
                    : null,
                onTap: () => Navigator.pop(ctx, g),
              ),
            const SizedBox(height: 10),
          ],
        ),
      ),
    );
    if (!mounted || picked == null) return;
    return _applyGroupPick(picked);
  }

  /// iOS 26/27 液态玻璃风格的顶部下拉分组框（仅在液态玻璃模式下使用）。
  Future<void> _showLiquidGlassGroupDropdown() async {
    final topPad = MediaQuery.paddingOf(context).top;
    final screenH = MediaQuery.sizeOf(context).height;
    final maxH = math.min(430.0, math.max(220.0, screenH - topPad - 130.0));
    final dividerColor = (ShareColors.isDark ? Colors.white : Colors.black)
        .withValues(alpha: ShareColors.isDark ? 0.10 : 0.07);

    Widget itemRow({
      required BuildContext ctx,
      required Object value,
      required IconData icon,
      required String title,
      String? subtitle,
      required bool selected,
    }) {
      return InkWell(
        onTap: () => Navigator.of(ctx).pop(value),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
          color: selected
              ? ShareColors.accent.withValues(alpha: ShareColors.isDark ? 0.16 : 0.10)
              : Colors.transparent,
          child: Row(
            children: [
              Icon(
                icon,
                size: 19,
                color: selected ? ShareColors.accent : ShareColors.textPrimary.withValues(alpha: 0.72),
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                        color: selected ? ShareColors.accent : ShareColors.textPrimary,
                      ),
                    ),
                    if (subtitle != null && subtitle.isNotEmpty)
                      Text(
                        subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          color: ShareColors.textSecondary,
                        ),
                      ),
                  ],
                ),
              ),
              if (selected)
                Icon(Icons.check_rounded, size: 18, color: ShareColors.accent),
            ],
          ),
        ),
      );
    }

    final picked = await showGeneralDialog<Object>(
      context: context,
      barrierDismissible: true,
      barrierLabel: '切换分组',
      barrierColor: Colors.black.withValues(alpha: ShareColors.isDark ? 0.34 : 0.14),
      transitionDuration: const Duration(milliseconds: 220),
      transitionBuilder: (ctx, anim, _, child) {
        final curved = CurvedAnimation(
          parent: anim,
          curve: Curves.easeOutQuart,
          reverseCurve: Curves.easeInCubic,
        );
        return FadeTransition(
          opacity: curved,
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.90, end: 1.0).animate(curved),
            alignment: Alignment.topCenter,
            child: child,
          ),
        );
      },
      pageBuilder: (ctx, _, _) {
        final rows = <Widget>[
          itemRow(
            ctx: ctx,
            value: 'follow',
            icon: Icons.dynamic_feed_outlined,
            title: '全部关注',
            subtitle: '按关注时间排序',
            selected: _group == null && _forcedGroup == null,
          ),
          Divider(height: 0.5, thickness: 0.5, color: dividerColor),
          itemRow(
            ctx: ctx,
            value: 'hot',
            icon: Icons.local_fire_department_outlined,
            title: '热门',
            subtitle: '公开时间线，未登录也可看',
            selected: _forcedGroup == FeedGroup.hot,
          ),
          for (final g in _groups) ...[
            Divider(height: 0.5, thickness: 0.5, color: dividerColor),
            itemRow(
              ctx: ctx,
              value: g,
              icon: g.title.contains('好友')
                  ? Icons.people_outline
                  : Icons.folder_outlined,
              title: g.label,
              subtitle: g.count > 0 ? '${g.count} 个分组成员' : null,
              selected: _group?.gid == g.gid,
            ),
          ],
        ];

        return Align(
          alignment: Alignment.topCenter,
          child: Padding(
            padding: EdgeInsets.only(top: topPad + 50, left: 16, right: 16),
            child: ShareLiquidGlass(
              key: const ValueKey('liquid_glass_group_dropdown'),
              capsule: false,
              borderRadius: 22,
              deferUntilRouteSettled: false,
              width: 256,
              constraints: BoxConstraints(maxHeight: maxH),
              tintColor: ShareColors.isDark
                  ? const Color(0x881E1E22)
                  : const Color(0x88FFFFFF),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
                    child: Row(
                      children: [
                        Text(
                          '切换分组',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w500,
                            color: ShareColors.textSecondary,
                          ),
                        ),
                        const Spacer(),
                        Text(
                          '${_groups.length + 2} 个',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: ShareColors.textHint,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Divider(height: 0.5, thickness: 0.5, color: dividerColor),
                  Flexible(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: rows,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
    if (!mounted || picked == null) return;
    return _applyGroupPick(picked);
  }

  Future<void> _applyGroupPick(Object picked) async {
    if (picked == 'follow') return selectGroup(null);
    if (picked == 'hot') {
      setState(() => _group = null);
      return switchGroup(FeedGroup.hot);
    }
    if (picked is WeiboGroup) return selectGroup(picked);
  }

  Widget _buildBody({
    required bool cardStyle,
    required bool fastScroll,
    required bool useLiquidGlass,
    required double topPad,
  }) {
    final topInset = useLiquidGlass ? topPad + 58.0 : 52.0;
    if (_loading && _items.isEmpty) {
      return Padding(
        padding: EdgeInsets.only(top: topInset),
        child: const Center(child: CircularProgressIndicator(strokeWidth: 2)),
      );
    }
    if (_error != null && _items.isEmpty) {
      return Padding(
        padding: EdgeInsets.only(top: topInset),
        child: _ErrorView(
          message: _error!,
          onRetry: _loadFirst,
          onRelogin: _isAuthFailureMessage(_error!)
              ? () => Navigator.of(context).push(
                    MaterialPageRoute(builder: (_) => const LoginPage()),
                  )
              : null,
        ),
      );
    }
    if (_items.isEmpty) {
      return Padding(
        padding: EdgeInsets.only(top: topInset),
        child: Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 28),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.dynamic_feed_outlined, size: 42, color: ShareColors.textHint),
                const SizedBox(height: 12),
                Text(
                  '当前关注时间线暂无动态',
                  style: TextStyle(fontSize: 14, color: ShareColors.textPrimary),
                ),
                const SizedBox(height: 6),
                Text(
                  '如果你刚关注了博主或刚登录，可刷新重试或先浏览热门微博',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12.5, color: ShareColors.textSecondary),
                ),
                const SizedBox(height: 14),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    OutlinedButton(onPressed: _loadFirst, child: const Text('刷新')),
                    const SizedBox(width: 10),
                    FilledButton(
                      onPressed: () {
                        setState(() => _group = null);
                        switchGroup(FeedGroup.hot);
                      },
                      child: const Text('浏览热门微博'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
    }

    // 底栏实际占 48 + 系统手势条高度，列表尾部留白必须按这个算，
    // 否则最后一条微博的尾部会被底栏盖住。
    final navPad = 48 + MediaQuery.paddingOf(context).bottom;
    final list = RepaintBoundary(
      child: ListView.separated(
        controller: _controller,
        scrollCacheExtent: const ScrollCacheExtent.pixels(500),
        addRepaintBoundaries: false,
        physics: const AlwaysScrollableScrollPhysics(),
        padding: EdgeInsets.only(
          top: topInset,
          bottom: navPad + (useLiquidGlass ? 30 : (cardStyle ? 28 : 20)),
        ),
        itemCount: _items.length + 1,
        separatorBuilder: (_, index) {
          if (index == _items.length - 1) return const SizedBox.shrink();
          if (cardStyle) return const SizedBox.shrink();
          return Divider(height: 8, thickness: 8, color: ShareColors.pageBg);
        },
        itemBuilder: (context, index) {
          if (index == _items.length) return _footer();
          final status = _items[index];
          return StatusCard(
            key: ValueKey<String>(status.id),
            status: status,
            onTap: () => _openDetail(status),
            onComment: () => _openDetail(status),
            onLike: () => _toggleLike(status),
            onRepost: () => _openDetail(status),
            onAvatarTap: () => _openUser(status),
            onMore: () => showStatusActionSheet(
              context,
              ref,
              status,
              onDeleted: () => _removeStatus(status.id),
            ),
            onDeleted: () => _removeStatus(status.id),
            onImageTap: (i) => _openGallery(status, i),
            onVideoTap: () => _openVideo(status),
          );
        },
      ),
    );

    final scrollableChild = NotificationListener<ScrollNotification>(
      onNotification: (notification) {
        if (notification.depth != 0) return false;
        if (notification is ScrollStartNotification &&
            _isRestoringScroll &&
            notification.dragDetails != null) {
          _cancelRestore();
        }
        if (_cachedScrollIdleLoadPhoto && notification.metrics.axis == Axis.vertical) {
          if (notification is ScrollUpdateNotification &&
              (notification.scrollDelta?.abs() ?? 0) > 4.0) {
            ScrollIdleController.instance.onScrollActive();
          } else if (notification is ScrollEndNotification) {
            ScrollIdleController.instance.markIdle();
          }
        }
        if (notification is ScrollEndNotification &&
            notification.metrics.axis == Axis.vertical &&
            !_isRestoringScroll &&
            _items.isNotEmpty) {
          _scheduleAnchorSave();
        }
        if (!_cachedToolbarFixOnScroll && notification.metrics.axis == Axis.vertical) {
          if (notification is ScrollUpdateNotification) {
            if (notification.metrics.pixels <= 8 && !_toolbarVisible) {
              _setToolbarVisible(true);
            } else {
              final d = notification.scrollDelta ?? 0;
              if (d != 0 && (d > 0) != (_toolbarScrollAccum > 0)) {
                _toolbarScrollAccum = 0;
              }
              _toolbarScrollAccum += d;
              final threshold = useLiquidGlass ? 28.0 : 18.0;
              if (_toolbarScrollAccum > threshold && _toolbarVisible) {
                _setToolbarVisible(false);
              } else if (_toolbarScrollAccum < -threshold && !_toolbarVisible) {
                _setToolbarVisible(true);
              }
            }
          }
        } else if (_cachedToolbarFixOnScroll && !_toolbarVisible) {
          _setToolbarVisible(true);
        }
        return false;
      },
      child: fastScroll
          ? Scrollbar(
              controller: _controller,
              interactive: true,
              thumbVisibility: false,
              thickness: 5,
              radius: const Radius.circular(3),
              child: list,
            )
          : list,
    );

    return RefreshIndicator(
      edgeOffset: topInset,
      color: ShareColors.accent,
      onRefresh: () => _loadFirst(scrollToTopAfter: true),
      child: scrollableChild,
    );
  }

  void _openDetail(Status status) {
    final uid = ref.read(sessionProvider).account?.uid ?? '';
    ShareCore.instance
        .historyRecordStatus(
          uid: uid,
          statusId: status.id,
          username: status.user?.displayName ?? '',
          avatar: status.user?.avatar ?? '',
          totalText: status.textRaw,
          statusJson:
              '{"id":"${status.id}","mblogid":"${status.mblogid}","text":"","text_raw":""}',
        )
        .catchError((_) {});
    Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => StatusDetailPage(status: status)),
    );
  }

  void _openUser(Status status) {
    final user = status.user;
    if (user == null) return;
    final uid = ref.read(sessionProvider).account?.uid ?? '';
    ShareCore.instance
        .historyRecordUser(
          uid: uid,
          targetUid: user.id,
          targetUserName: user.displayName,
          targetUserAvatar: user.avatar,
        )
        .catchError((_) {});
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => UserPage(
          uid: user.id,
          initialName: user.name,
          initialAvatar: user.avatar,
        ),
      ),
    );
  }

  void _openGallery(Status status, int index) {
    if (status.pics.isEmpty) return;
    GalleryPage.open(context, pics: status.pics, initialIndex: index);
  }

  void _openVideo(Status status) {
    final playlist = _items.where((s) => s.hasPlayableVideo).toList();
    final idx = playlist.indexWhere((s) => s.id == status.id);
    ShareActions.openStatusVideo(
      context,
      status,
      settings: ref.read(settingsProvider),
      playlist: playlist,
      playlistIndex: idx < 0 ? 0 : idx,
    );
  }

  Widget _footer() {
    return ValueListenableBuilder<bool>(
      valueListenable: _loadingMoreNotifier,
      builder: (context, loadingMore, _) {
        if (loadingMore) {
          return const Padding(
            padding: EdgeInsets.symmetric(vertical: 18),
            child: Center(
              child: SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 1.8),
              ),
            ),
          );
        }
        if (!_hasMore && _items.isNotEmpty) {
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 18),
            child: Center(
              child: Text('没有更多了', style: TextStyle(fontSize: 12, color: ShareColors.textHint)),
            ),
          );
        }
        return const SizedBox(height: 24);
      },
    );
  }
}

class _ErrorView extends StatelessWidget {
  final String message;
  final VoidCallback onRetry;
  final VoidCallback? onRelogin;

  const _ErrorView({
    required this.message,
    required this.onRetry,
    this.onRelogin,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 40),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.cloud_off_outlined, size: 42, color: ShareColors.textHint),
            const SizedBox(height: 12),
            Text(
              message,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: ShareColors.textSecondary),
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 10,
              children: [
                OutlinedButton(onPressed: onRetry, child: const Text('重试')),
                if (onRelogin != null)
                  FilledButton(onPressed: onRelogin, child: const Text('重新登录')),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Hosts the feed AppBar in a GPU [SlideTransition] layer so hiding/showing it
/// on scroll never shifts [ListView] geometry or rebuilds cards.
class _AnimatedToolbarHost extends StatefulWidget {
  final AnimationController controller;
  final Animation<Offset> slide;
  final Widget child;
  final bool keepAliveWhenDismissed;

  const _AnimatedToolbarHost({
    required this.controller,
    required this.slide,
    required this.child,
    this.keepAliveWhenDismissed = false,
  });

  @override
  State<_AnimatedToolbarHost> createState() => _AnimatedToolbarHostState();
}

class _AnimatedToolbarHostState extends State<_AnimatedToolbarHost> {
  late bool _dismissed = widget.controller.isDismissed;
  late bool _ignoring = widget.controller.isDismissed ||
      widget.controller.status == AnimationStatus.reverse;

  @override
  void initState() {
    super.initState();
    widget.controller.addStatusListener(_onStatus);
  }

  @override
  void didUpdateWidget(_AnimatedToolbarHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeStatusListener(_onStatus);
      widget.controller.addStatusListener(_onStatus);
    }
    _dismissed = widget.controller.isDismissed;
    _ignoring = widget.controller.isDismissed ||
        widget.controller.status == AnimationStatus.reverse;
  }

  @override
  void dispose() {
    widget.controller.removeStatusListener(_onStatus);
    super.dispose();
  }

  void _onStatus(AnimationStatus _) {
    final nextDismissed = widget.controller.isDismissed;
    final nextIgnoring = widget.controller.isDismissed ||
        widget.controller.status == AnimationStatus.reverse;
    if (nextDismissed != _dismissed || nextIgnoring != _ignoring) {
      setState(() {
        _dismissed = nextDismissed;
        _ignoring = nextIgnoring;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_dismissed && !widget.keepAliveWhenDismissed) {
      return const SizedBox.shrink();
    }
    return IgnorePointer(
      ignoring: _ignoring,
      child: SlideTransition(
        position: widget.slide,
        child: RepaintBoundary(child: widget.child),
      ),
    );
  }
}
