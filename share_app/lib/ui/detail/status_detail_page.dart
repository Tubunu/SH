import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/api.dart';
import '../../core/feedback.dart';
import '../../core/image_disk_cache.dart';
import '../../core/keyword_filter.dart';
import '../../core/settings.dart';
import '../../core/models.dart';
import '../../core/session.dart';
import '../app_theme.dart';
import '../common/long_image_page.dart';
import '../common/segment_actions.dart';
import '../common/share_actions.dart';
import '../compose/emoji_panel.dart';
import '../feed/status_card.dart';
import '../profile/user_page.dart';
import '../media/gallery_page.dart';
import 'comment_floor_page.dart';
import 'edit_history_page.dart';
import 'likers_list.dart';
import 'repost_list_page.dart';
import '../widgets/liquid_glass.dart';
import '../widgets/weibo_rich_text.dart';

class StatusDetailPage extends ConsumerStatefulWidget {
  final Status status;

  const StatusDetailPage({super.key, required this.status});

  @override
  ConsumerState<StatusDetailPage> createState() => _StatusDetailPageState();
}

class _StatusDetailPageState extends ConsumerState<StatusDetailPage> {
  late Status _status;
  final List<Comment> _comments = [];
  final TextEditingController _input = TextEditingController();
  final ScrollController _commentScroll = ScrollController();

  /// 当前吸顶 Tab：0 转发 / 1 评论 / 2 赞。原版详情页默认落在「评论」。
  int _tab = 1;

  /// 只挂载访问过的 Tab（IndexedStack 会保留已挂载子树的 State 与滚动位置），
  /// 首次进入时不必同时打三个列表接口。
  final Set<int> _visited = {1};

  bool _loadingComments = true;
  bool _loadingMore = false;
  bool _sending = false;
  String? _commentError;
  String? _nextMaxId;
  int _commentPage = 1;
  bool _hasMore = true;
  int _flow = 0;
  Comment? _replyTarget;
  PageController? _pageController;
  final FocusNode _inputFocus = FocusNode();
  Future<void>? _pushTransitionFuture;
  final ValueNotifier<bool> _showTopTabs = ValueNotifier<bool>(false);
  final List<GlobalKey> _inlineTabKeys = List.generate(3, (_) => GlobalKey());

  @override
  void initState() {
    super.initState();
    _status = widget.status;
    _flow = ref.read(settingsProvider).commentByTime ? 1 : 0;
    _pageController = PageController(initialPage: _tab);
    _commentScroll.addListener(_onScroll);
    _bootstrap();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _pushTransitionFuture ??= waitForRouteTransition(context);
  }

  Future<void> _awaitPushSettled() async {
    final future = _pushTransitionFuture;
    if (future != null) await future;
  }

  @override
  void dispose() {
    _commentScroll.removeListener(_onScroll);
    _commentScroll.dispose();
    _pageController?.dispose();
    _inputFocus.dispose();
    _input.dispose();
    _showTopTabs.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (_commentScroll.position.pixels > _commentScroll.position.maxScrollExtent - 300) {
      _loadMoreComments();
    }
  }

  void _selectTab(int index, {bool animatePage = true}) {
    if (index == _tab) return;
    setState(() {
      _tab = index;
      _visited.add(index);
    });
    if (animatePage && _pageController?.hasClients == true) {
      _pageController!.animateToPage(
        index,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
      );
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncTopTabsFromInlineAnchor();
    });
  }

  void _syncTopTabsFromInlineAnchor({double? fallbackScrollPixels}) {
    final topPad = MediaQuery.paddingOf(context).top;
    final ro = _inlineTabKeys[_tab].currentContext?.findRenderObject();
    if (ro is RenderBox && ro.attached && ro.hasSize) {
      final dy = ro.localToGlobal(Offset.zero).dy;
      final threshold = topPad + 50.0;
      if (!_showTopTabs.value && dy <= threshold) {
        _showTopTabs.value = true;
      } else if (_showTopTabs.value && dy > threshold + 10.0) {
        _showTopTabs.value = false;
      }
      return;
    }
    if (fallbackScrollPixels != null) {
      final next = fallbackScrollPixels > 160.0;
      if (_showTopTabs.value != next) _showTopTabs.value = next;
    }
  }

  Future<void> _bootstrap() async {
    final detailKey = _status.mblogid.isNotEmpty ? _status.mblogid : _status.id;
    final silentInitialComments = _status.comments == 0;
    if (silentInitialComments && mounted) {
      setState(() => _loadingComments = false);
    }
    final commentsFuture = _loadComments(
      reset: true,
      silentLoading: silentInitialComments,
    );
    var gotFresh = false;
    try {
      final fresh = await WeiboApi.instance.status(detailKey);
      await _awaitPushSettled();
      if (mounted && fresh.id.isNotEmpty) {
        gotFresh = true;
        var merged = fresh;
        if (merged.voteInfo == null && _status.voteInfo != null) {
          merged = merged.copyWith(voteInfo: _status.voteInfo);
        }
        final origRt = _status.retweeted;
        final freshRt = merged.retweeted;
        if (freshRt != null && origRt != null) {
          var nextRt = freshRt;
          var changedRt = false;
          if (nextRt.voteInfo == null && origRt.voteInfo != null) {
            nextRt = nextRt.copyWith(voteInfo: origRt.voteInfo);
            changedRt = true;
          }
          if (!nextRt.isEdited && origRt.isEdited) {
            nextRt = nextRt.copyWith(
              edited: origRt.edited,
              editCount: origRt.editCount,
              editAt: origRt.editAt,
              editHistoryScheme: origRt.editHistoryScheme,
            );
            changedRt = true;
          }
          if (changedRt) {
            merged = merged.copyWith(retweeted: nextRt);
          }
        }
        if (!merged.isEdited && _status.isEdited) {
          merged = merged.copyWith(
            edited: _status.edited,
            editCount: _status.editCount,
            editAt: _status.editAt,
            editHistoryScheme: _status.editHistoryScheme,
          );
        }
        setState(() => _status = merged);
      }
    } catch (_) {
      // Keep the timeline copy when the detail request is rate limited.
    }
    if (!gotFresh) {
      try {
        final expanded = await WeiboApi.instance.expandStatusLongText(_status);
        await _awaitPushSettled();
        if (mounted) setState(() => _status = expanded);
      } catch (_) {}
    }
    await commentsFuture;
  }

  Future<void> _loadComments({
    bool reset = false,
    bool silentLoading = false,
  }) async {
    if (reset) {
      setState(() {
        _loadingComments = !silentLoading;
        _commentError = null;
        _hasMore = true;
        _nextMaxId = null;
        _commentPage = 1;
      });
      _comments.clear();
    }
    final targetPage = reset ? 1 : _commentPage;
    try {
      final page = await WeiboApi.instance.comments(
        statusId: _status.id,
        authorUid: _status.user?.id ?? '',
        flow: _flow,
        maxId: reset ? null : _nextMaxId,
        page: targetPage,
      );
      if (reset) await _awaitPushSettled();
      if (!mounted) return;
      setState(() {
        final existing = _comments.map((c) => c.id).toSet();
        final fresh = hideCommentsByKeyword(
          page.items,
          ref.read(settingsProvider).hiddenKeywords,
        ).where((c) => c.id.isEmpty || !existing.contains(c.id));
        _comments.addAll(fresh);
        _nextMaxId = page.maxId;
        _commentPage = targetPage + 1;
        _hasMore = page.hasMore;
        _loadingComments = false;
        _loadingMore = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingComments = false;
        _loadingMore = false;
        _commentError = _humanize(e);
      });
    }
  }

  Future<void> _loadMoreComments() async {
    // 上一页失败时先停住，避免滚动反复触发同一个失败请求。
    if (_loadingMore || !_hasMore || _loadingComments || _commentError != null) return;
    setState(() => _loadingMore = true);
    await _loadComments();
  }

  Future<void> _sendComment() async {
    final text = _input.text.trim();
    if (text.isEmpty || _sending) return;
    if (!ref.read(sessionProvider).isLoggedIn) {
      _toast('请先登录后再评论');
      return;
    }
    setState(() => _sending = true);
    final focus = FocusScope.of(context);
    final replyTo = _replyTarget;
    try {
      if (replyTo != null && replyTo.id.isNotEmpty) {
        await WeiboApi.instance.commentReply(_status.id, replyTo.id, text);
      } else {
        await WeiboApi.instance.comment(_status.id, text);
      }
      if (!mounted) return;
      final account = ref.read(sessionProvider).account;
      ShareFeedback.vibrateSend(ref.read(settingsProvider));
      _input.clear();
      focus.unfocus();
      setState(() {
        _status = _status.copyWith(comments: _status.comments + 1);
        if (replyTo != null) {
          final idx = _comments.indexWhere((c) => c.id == replyTo.id);
          if (idx >= 0) {
            final target = _comments[idx];
            final optimisticReply = Comment(
              id: 'local_${DateTime.now().millisecondsSinceEpoch}',
              rootId: target.id,
              createdAt: '刚刚',
              textHtml: text,
              user: account == null
                  ? null
                  : User(
                      id: account.uid,
                      name: account.screenName.isNotEmpty
                          ? account.screenName
                          : '我',
                      avatar: account.avatar,
                    ),
            );
            _comments[idx] = target.copyWith(
              replyCount: target.replyCount + 1,
              replies: [...target.replies, optimisticReply],
            );
          }
        }
        _replyTarget = null;
        _sending = false;
      });
      await _loadComments(reset: true);
    } catch (e) {
      if (!mounted) return;
      setState(() => _sending = false);
      _toast(_humanize(e));
    }
  }

  Future<void> _toggleCommentLike(Comment comment) async {
    final index = _comments.indexWhere((c) => c.id == comment.id);
    if (index < 0) return;
    final prev = _comments[index];
    final nextLiked = !prev.likedByMe;
    final nextCount = (prev.likeCount + (nextLiked ? 1 : -1)).clamp(0, 1 << 30);
    setState(() {
      _comments[index] = prev.copyWith(likedByMe: nextLiked, likeCount: nextCount);
    });
    try {
      await WeiboApi.instance.likeComment(prev.id, undo: prev.likedByMe);
    } catch (e) {
      if (!mounted) return;
      setState(() => _comments[index] = prev);
      _toast(_humanize(e));
    }
  }

  void _toast(String message) {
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
    final detailSlice = ref.watch(
      settingsProvider.select(
        (s) => (
          statusDetailTabScroll: s.statusDetailTabScroll,
          hideCommentAvatar: s.hideCommentAvatar,
          commentFloor: s.commentFloor,
          commentPhotoOption: s.commentPhotoOption,
          samePhotoName: s.samePhotoName,
          imageQuality: s.imageQuality,
          loadImageOnMobile: s.loadImageOnMobile,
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
    final swipeTabs = detailSlice.statusDetailTabScroll;
    final useGlass = detailSlice.useLiquidGlass;
    final topPad = MediaQuery.paddingOf(context).top;
    final bottomPad = MediaQuery.paddingOf(context).bottom;
    final repostSlivers = _visited.contains(0)
        ? _headSlivers(useGlass: useGlass, topPad: topPad, tabIndex: 0)
        : const <Widget>[];
    final likersSlivers = _visited.contains(2)
        ? _headSlivers(useGlass: useGlass, topPad: topPad, tabIndex: 2)
        : const <Widget>[];
    void onMoreAction(String action) {
      switch (action) {
        case 'edit_history':
          Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => EditHistoryPage(status: _status),
            ),
          );
        case 'long_image':
          _openLongImage();
        case 'copy':
          ShareActions.copyText(context, _status.textRaw, toast: '微博内容已复制');
        case 'link':
          ShareActions.copyText(
            context,
            ShareActions.statusLink(_status),
            toast: '链接已复制',
          );
        case 'share':
          ShareActions.shareStatus(
            context,
            _status,
            settings: ref.read(settingsProvider),
          );
      }
    }

    final moreMenu = PopupMenuButton<String>(
      onSelected: onMoreAction,
      itemBuilder: (_) => [
        if (_status.isEdited)
          const PopupMenuItem(value: 'edit_history', child: Text('查看编辑历史')),
        const PopupMenuItem(value: 'long_image', child: Text('生成长图')),
        const PopupMenuItem(value: 'copy', child: Text('复制全文')),
        const PopupMenuItem(value: 'link', child: Text('复制链接')),
        const PopupMenuItem(value: 'share', child: Text('分享微博')),
      ],
    );

    final glassMoreMenu = ShareGlassPopupMenuButton<String>(
      onSelected: onMoreAction,
      itemBuilder: (_) => [
        if (_status.isEdited)
          const ShareGlassMenuItem(
            value: 'edit_history',
            label: '查看编辑历史',
            icon: Icons.history_rounded,
          ),
        const ShareGlassMenuItem(
          value: 'long_image',
          label: '生成长图',
          icon: Icons.image_outlined,
        ),
        const ShareGlassMenuItem(
          value: 'copy',
          label: '复制全文',
          icon: Icons.copy_rounded,
        ),
        const ShareGlassMenuItem(
          value: 'link',
          label: '复制链接',
          icon: Icons.link_rounded,
        ),
        const ShareGlassMenuItem(
          value: 'share',
          label: '分享微博',
          icon: Icons.ios_share_rounded,
        ),
      ],
    );

    final tabsBody = swipeTabs
        ? PageView(
            controller: _pageController,
            onPageChanged: (i) => _selectTab(i, animatePage: false),
            children: [
              _tabSlot(0, RepostTabList(statusId: _status.id, headSlivers: repostSlivers)),
              _tabSlot(1, _commentView(useGlass: useGlass, topPad: topPad, bottomPad: bottomPad)),
              _tabSlot(2, LikersList(statusId: _status.id, headSlivers: likersSlivers)),
            ],
          )
        : IndexedStack(
            index: _tab,
            children: [
              _tabSlot(0, RepostTabList(statusId: _status.id, headSlivers: repostSlivers)),
              _tabSlot(1, _commentView(useGlass: useGlass, topPad: topPad, bottomPad: bottomPad)),
              _tabSlot(2, LikersList(statusId: _status.id, headSlivers: likersSlivers)),
            ],
          );

    if (useGlass) {
      return Scaffold(
        body: Stack(
          children: [
            Positioned.fill(
              child: NotificationListener<ScrollNotification>(
                onNotification: (notification) {
                  if (notification.metrics.axis == Axis.vertical &&
                      notification is ScrollUpdateNotification) {
                    _syncTopTabsFromInlineAnchor(
                      fallbackScrollPixels: notification.metrics.pixels,
                    );
                  }
                  return false;
                },
                child: MediaQuery.removePadding(
                  context: context,
                  removeTop: true,
                  child: tabsBody,
                ),
              ),
            ),
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: ShareGlassTopBar(
                expandTitle: true,
                leading: const ShareGlassBackButton(),
                title: ValueListenableBuilder<bool>(
                  valueListenable: _showTopTabs,
                  builder: (context, showTabs, _) {
                    return AnimatedSwitcher(
                      duration: const Duration(milliseconds: 200),
                      switchInCurve: Curves.easeOutQuart,
                      switchOutCurve: Curves.easeInCubic,
                      transitionBuilder: (child, anim) => FadeTransition(
                        opacity: anim,
                        child: ScaleTransition(
                          scale: Tween<double>(begin: 0.94, end: 1.0)
                              .animate(anim),
                          child: child,
                        ),
                      ),
                      child: showTabs
                          ? _buildTopGlassSegmentedTabs()
                          : Padding(
                              key: const ValueKey('detail_title_text'),
                              padding: const EdgeInsets.only(left: 60),
                              child: Text(
                                '微博正文',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 17,
                                  fontWeight: FontWeight.w600,
                                  color: ShareColors.textPrimary,
                                ),
                              ),
                            ),
                    );
                  },
                ),
                trailing: ShareGlassActionPill(
                  children: [
                    ShareGlassActionPill.iconButton(
                      icon: Icons.image_outlined,
                      iconSize: 21,
                      tooltip: '生成长图',
                      onPressed: _openLongImage,
                    ),
                    glassMoreMenu,
                  ],
                ),
              ),
            ),
            if (_tab == 1) ...[
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: ShareGlassBottomFade(height: bottomPad + 64),
              ),
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: _inputBar(useGlass: true),
              ),
            ],
          ],
        ),
      );
    }

    return Scaffold(
      appBar: AppBar(
        title: const Text('微博正文'),
        actions: [
          IconButton(
            tooltip: '生成长图',
            icon: const Icon(Icons.image_outlined, size: 21),
            onPressed: _openLongImage,
          ),
          moreMenu,
        ],
      ),
      body: Column(
        children: [
          Expanded(child: tabsBody),
          // 输入框只属于「评论」，转发 / 赞 两个 Tab 底部没有东西。
          if (_tab == 1) _inputBar(useGlass: false),
        ],
      ),
    );
  }

  void _openLongImage() {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => LongImagePage(status: _status, initialComments: _comments),
      ),
    );
  }

  /// 未访问过的 Tab 用空盒子占位，避免一进详情页就打满三个接口。
  Widget _tabSlot(int index, Widget child) {
    if (!_visited.contains(index)) return const SizedBox.shrink();
    return child;
  }

  Widget _buildTopGlassSegmentedTabs() {
    const labels = ['转发', '评论', '赞'];
    final isDark = ShareColors.isDark;
    return ConstrainedBox(
      key: const ValueKey('liquid_glass_detail_top_tabs'),
      constraints: const BoxConstraints(maxWidth: 196),
      child: ShareLiquidGlass(
        capsule: true,
        height: 42,
        padding: const EdgeInsets.all(3),
        child: Row(
          children: [
            for (var i = 0; i < labels.length; i++)
              Expanded(
                child: InkWell(
                  borderRadius: BorderRadius.circular(999),
                  onTap: () => _selectTab(i),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 200),
                    curve: Curves.easeOutQuart,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: _tab == i
                          ? (isDark
                              ? Colors.white.withValues(alpha: 0.18)
                              : Colors.black.withValues(alpha: 0.085))
                          : Colors.transparent,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      labels[i],
                      maxLines: 1,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight:
                            _tab == i ? FontWeight.w600 : FontWeight.w500,
                        color: _tab == i
                            ? ShareColors.accent
                            : ShareColors.textPrimary.withValues(alpha: 0.78),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// 三个 Tab 共用的头部：正文卡片 + 互动条，然后是 Tab 栏。
  /// 经典模式吸顶钉在 AppBar 下沿；液态玻璃模式不悬空白条，而是随列表顺滑
  /// 滚入顶部渐进模糊，同时顶栏中央平滑切换为紧凑液态玻璃分段胶囊 `[转发|评论|赞]`。
  List<Widget> _headSlivers({
    bool useGlass = false,
    double topPad = 0,
    int tabIndex = 1,
  }) {
    final counts = [_status.reposts, _status.comments, _status.attitudes];
    return [
      if (useGlass) SliverToBoxAdapter(child: SizedBox(height: topPad + 54.0)),
      SliverToBoxAdapter(
        child: Column(
          children: [
            StatusCard(
              status: _status,
              showActions: false,
              fullText: true,
              onAvatarTap: () => _openUser(_status.user),
              onImageTap: (i) => GalleryPage.open(
                context,
                pics: _status.pics,
                initialIndex: i,
              ),
              onVideoTap: () => ShareActions.openStatusVideo(context, _status),
            ),
            _interactionBar(),
          ],
        ),
      ),
      SliverToBoxAdapter(
        child: SizedBox(height: 8, child: ColoredBox(color: ShareColors.pageBg)),
      ),
      if (useGlass)
        SliverToBoxAdapter(
          child: KeyedSubtree(
            key: _inlineTabKeys[tabIndex],
            child: _DetailTabBarRow(
              index: _tab,
              counts: counts,
              onTap: _selectTab,
            ),
          ),
        )
      else
        _stickyTabBar(),
    ];
  }

  Widget _stickyTabBar() {
    return SliverPersistentHeader(
      pinned: true,
      delegate: _DetailTabBarDelegate(
        index: _tab,
        counts: [_status.reposts, _status.comments, _status.attitudes],
        onTap: _selectTab,
      ),
    );
  }

  Widget _commentView({
    bool useGlass = false,
    double topPad = 0,
    double bottomPad = 0,
  }) {
    return CustomScrollView(
      controller: _commentScroll,
      slivers: [
        ..._headSlivers(useGlass: useGlass, topPad: topPad, tabIndex: 1),
        SliverToBoxAdapter(child: _commentsHeader()),
        ..._commentSlivers(),
        if (useGlass)
          SliverToBoxAdapter(child: SizedBox(height: bottomPad + 68)),
      ],
    );
  }

  Widget _interactionBar() {
    return Container(
      color: ShareColors.cardBg,
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          _barAction(Icons.repeat_rounded, formatCount(_status.reposts), _repostMenu),
          _barAction(Icons.mode_comment_outlined, formatCount(_status.comments), null),
          _barAction(
            _status.liked ? Icons.thumb_up_alt : Icons.thumb_up_alt_outlined,
            formatCount(_status.attitudes),
            () => _like(),
            highlighted: _status.liked,
          ),
          _barAction(
            _status.favorited ? Icons.star : Icons.star_border,
            '收藏',
            () => _favorite(),
            highlighted: _status.favorited,
          ),
        ],
      ),
    );
  }

  Widget _barAction(IconData icon, String label, VoidCallback? onTap, {bool highlighted = false}) {
    final color = highlighted ? ShareColors.accent : ShareColors.textSecondary;
    return Expanded(
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 18, color: color),
              SizedBox(width: 5),
              Text(label, style: TextStyle(fontSize: 13, color: color)),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _like() async {
    final settings = ref.read(settingsProvider);
    ShareFeedback.vibrateLike(settings);
    final previous = _status;
    setState(() {
      _status = _status.copyWith(
        liked: !previous.liked,
        attitudes: previous.attitudes + (previous.liked ? -1 : 1),
      );
    });
    try {
      await WeiboApi.instance.like(previous.id, previous.liked);
    } catch (e) {
      if (!mounted) return;
      if (settings.flag('show_like_status_error')) {
        setState(() => _status = previous);
        _toast(_humanize(e));
      }
    }
  }

  Future<void> _favorite() async {
    final previous = _status;
    setState(() => _status = _status.copyWith(favorited: !previous.favorited));
    try {
      await WeiboApi.instance.favorite(previous.id, previous.favorited);
    } catch (e) {
      if (!mounted) return;
      setState(() => _status = previous);
      _toast(_humanize(e));
    }
  }

  void _repostMenu() {
    showShareGlassBottomSheet<void>(
      context: context,
      classicBackgroundColor: ShareColors.cardBg,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.repeat_rounded, size: 20),
              title: const Text('转发微博'),
              onTap: () {
                Navigator.pop(ctx);
                _repost();
              },
            ),
            ListTile(
              leading: const Icon(Icons.forum_outlined, size: 20),
              title: Text('查看转发列表（${formatCount(_status.reposts)}）'),
              onTap: () {
                Navigator.pop(ctx);
                Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => RepostListPage(status: _status)),
                );
              },
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _repost() async {
    if (!ref.read(sessionProvider).isLoggedIn) {
      _toast('请先登录后再转发');
      return;
    }
    final controller = TextEditingController();
    var alsoComment = false;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: Row(
            children: [
              const Expanded(child: Text('转发微博')),
              IconButton(
                icon: const Icon(Icons.sentiment_satisfied_alt_outlined, size: 20),
                tooltip: '插入表情',
                onPressed: () => showEmojiPanel(ctx, (token) {
                  final sel = controller.selection;
                  final current = controller.text;
                  final start = sel.start < 0 ? current.length : sel.start;
                  final end = sel.end < 0 ? current.length : sel.end;
                  final next = current.replaceRange(start, end, token);
                  controller.value = TextEditingValue(
                    text: next,
                    selection: TextSelection.collapsed(offset: start + token.length),
                  );
                }),
              ),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: controller,
                maxLines: 3,
                decoration: const InputDecoration(hintText: '说点什么…（可留空）'),
              ),
              const SizedBox(height: 6),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                controlAffinity: ListTileControlAffinity.leading,
                value: alsoComment,
                onChanged: (v) => setDialogState(() => alsoComment = v ?? false),
                title: const Text('同时评论给原作者', style: TextStyle(fontSize: 13.5)),
              ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
            TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('转发')),
          ],
        ),
      ),
    );
    final repostText = controller.text.trim();
    controller.dispose();
    if (confirmed != true) return;
    try {
      await WeiboApi.instance.repost(
        _status.id,
        repostText,
        alsoComment: alsoComment,
      );
      if (!mounted) return;
      setState(() => _status = _status.copyWith(reposts: _status.reposts + 1));
      _toast('转发成功');
    } catch (e) {
      _toast(_humanize(e));
    }
  }

  Widget _commentsHeader() {
    return Container(
      color: ShareColors.cardBg,
      padding: const EdgeInsets.fromLTRB(14, 12, 8, 8),
      child: Row(
        children: [
          Text(
            // 计数已经显示在吸顶 Tab 上，这里只标排序，不重复数字。
            _flow == 0 ? '热门评论' : '最新评论',
            style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
          ),
          Spacer(),
          TextButton(
            onPressed: () {
              setState(() => _flow = _flow == 0 ? 1 : 0);
              _loadComments(reset: true);
            },
            child: Text(_flow == 0 ? '按热度' : '按时间',
                style: TextStyle(fontSize: 13, color: ShareColors.textSecondary)),
          ),
        ],
      ),
    );
  }

  List<Widget> _commentSlivers() {
    if (_loadingComments) {
      return const [
        SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.symmetric(vertical: 30),
            child: Center(
              child: SizedBox(
                width: 22,
                height: 22,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ),
          ),
        ),
      ];
    }
    if (_commentError != null && _comments.isEmpty) {
      return [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
            child: Column(
              children: [
                // 服务端原话直接展示，不替换成「加载失败」之类的空话。
                Text(
                  _commentError!,
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 13, color: ShareColors.textSecondary),
                ),
                const SizedBox(height: 12),
                OutlinedButton(
                  onPressed: () => _loadComments(reset: true),
                  child: const Text('重试'),
                ),
              ],
            ),
          ),
        ),
      ];
    }
    if (_comments.isEmpty) {
      return [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 28),
            child: Center(
              child: Text('还没有评论，快来抢沙发',
                  style: TextStyle(fontSize: 13, color: ShareColors.textHint)),
            ),
          ),
        ),
      ];
    }
    final commentSettings = ref.read(settingsProvider);
    return [
      SliverList(
        delegate: SliverChildBuilderDelegate(
          (context, index) {
            if (index.isOdd) {
              return Divider(
                height: 1,
                thickness: 1,
                indent: 58,
                color: ShareColors.divider,
              );
            }
            return _commentTile(_comments[index ~/ 2], commentSettings);
          },
          childCount: _comments.length * 2 - 1,
        ),
      ),
      SliverToBoxAdapter(child: _commentsFooter()),
    ];
  }

  void _openUser(User? user) {
    if (user == null || user.id.isEmpty) return;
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

  void _openCommentFloor(Comment comment, {bool focusReply = false}) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => CommentFloorPage(
          root: comment,
          statusAuthor: _status.user?.name ?? '',
          statusId: _status.id,
          focusReplyInput: focusReply,
        ),
      ),
    );
  }

  Widget _commentTile(Comment comment, AppSettings settings) {
    final hideAvatar = settings.hideCommentAvatar;
    final allowCommentPics = settings.shouldShowCommentPhotos();
    final inlineReplies = settings.commentFloor ? comment.replies : const <Comment>[];
    final totalReplies =
        comment.replyCount > inlineReplies.length ? comment.replyCount : inlineReplies.length;

    return InkWell(
      onTap: () => _openCommentFloor(comment),
      child: Container(
      color: ShareColors.cardBg,
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!hideAvatar) ...[
            GestureDetector(
              onTap: () => _openUser(comment.user),
              child: ClipRRect(
              borderRadius: BorderRadius.circular(17),
              child: SizedBox(
                width: 34,
                height: 34,
                child: comment.user?.avatar.isNotEmpty == true
                    ? shareNetworkImage(comment.user!.avatar, cacheWidth: 102, fit: BoxFit.cover,
                        errorBuilder: (_, _, _) => ColoredBox(
                              color: ShareColors.placeholder,
                              child: Icon(Icons.person, size: 18, color: ShareColors.textHint),
                            ))
                    : ColoredBox(color: ShareColors.placeholder),
              ),
            ),
            ),
            const SizedBox(width: 10),
          ],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        comment.user?.displayName ?? '',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13.5,
                          color: ShareColors.link,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                    if (comment.likedByAuthor) ...[
                      const SizedBox(width: 5),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 1),
                        decoration: BoxDecoration(
                          color: ShareColors.accent.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(3),
                        ),
                        child: Text('博主',
                            style: TextStyle(fontSize: 9, color: ShareColors.accent)),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 4),
                WeiboRichText(
                  html: comment.textHtml,
                  fontSize: 15,
                  color: ShareColors.textPrimary,
                  onTapSegment: (segment) => openRichSegment(
                    context,
                    segment,
                    settings: ref.read(settingsProvider),
                    resolveLinkPics: (href, text) =>
                        comment.resolveLinkPics(href, linkText: text),
                  ),
                ),
                if (allowCommentPics && comment.pics.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (int i = 0; i < comment.pics.length; i++)
                        GestureDetector(
                          onTap: () => GalleryPage.open(
                            context,
                            pics: comment.pics,
                            initialIndex: i,
                          ),
                          onLongPress: () => ShareActions.showPicLongPressMenu(
                            context,
                            comment.pics,
                            i,
                            deduplicateName: settings.samePhotoName,
                            settings: ref.read(settingsProvider),
                          ),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(4),
                            child: shareNetworkImage(
                              comment.pics[i].url,
                              width: 78,
                              height: 78,
                              cacheWidth: 234,
                              fit: BoxFit.cover,
                              errorBuilder: (_, _, _) => Container(
                                width: 78,
                                height: 78,
                                color: ShareColors.placeholder,
                                child: Icon(
                                  Icons.broken_image_outlined,
                                  size: 18,
                                  color: ShareColors.textHint,
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
                const SizedBox(height: 6),
                Row(
                  children: [
                    Text(
                      formatWeiboTime(comment.createdAt),
                      style: TextStyle(fontSize: 11.5, color: ShareColors.textHint),
                    ),
                    const SizedBox(width: 12),
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () {
                        setState(() => _replyTarget = comment);
                        _inputFocus.requestFocus();
                      },
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                        child: Text(
                          comment.replyCount > 0 ? '回复 (${comment.replyCount})' : '回复',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: Theme.of(context).colorScheme.primary,
                          ),
                        ),
                      ),
                    ),
                    const Spacer(),
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => _toggleCommentLike(comment),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              comment.likedByMe
                                  ? Icons.thumb_up_alt
                                  : Icons.thumb_up_alt_outlined,
                              size: 13,
                              color: comment.likedByMe
                                  ? ShareColors.accent
                                  : ShareColors.textHint,
                            ),
                            const SizedBox(width: 4),
                            Text(
                              comment.likeCount > 0 ? formatCount(comment.likeCount) : '',
                              style: TextStyle(
                                fontSize: 11.5,
                                color: comment.likedByMe
                                    ? ShareColors.accent
                                    : ShareColors.textHint,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
                if (inlineReplies.isNotEmpty)
                  GestureDetector(
                    onTap: () => _openCommentFloor(comment),
                    child: Container(
                      width: double.infinity,
                      margin: const EdgeInsets.only(top: 8),
                      padding: const EdgeInsets.fromLTRB(10, 7, 10, 7),
                      decoration: BoxDecoration(
                        color: ShareColors.repostBg,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          for (int i = 0; i < inlineReplies.length && i < 3; i++) ...[
                            if (i > 0) const SizedBox(height: 5),
                            _inlineReplyPreview(inlineReplies[i], settings),
                          ],
                          if (totalReplies > 0) ...[
                            const SizedBox(height: 6),
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  '共 ${formatCount(totalReplies)} 条回复',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: ShareColors.link,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                                Icon(
                                  Icons.chevron_right_rounded,
                                  size: 15,
                                  color: ShareColors.link,
                                ),
                              ],
                            ),
                          ],
                        ],
                      ),
                    ),
                  )
                else if (comment.replyCount > 0)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: GestureDetector(
                      onTap: () => _openCommentFloor(comment),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '查看 ${formatCount(comment.replyCount)} 条回复',
                            style: TextStyle(
                              fontSize: 12,
                              color: ShareColors.link,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                          Icon(
                            Icons.chevron_right_rounded,
                            size: 15,
                            color: ShareColors.link,
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
      ),
    );
  }

  Widget _inlineReplyPreview(Comment reply, AppSettings settings) {
    final author = reply.user?.displayName.trim() ?? '';
    final replyTo = reply.replyTo?.user?.displayName.trim() ?? '';
    final plainBody = RichTextParser.toPlain(reply.textHtml).trimLeft();
    final hasExplicitTarget = replyTo.isNotEmpty &&
        !plainBody.startsWith('回复@$replyTo') &&
        !plainBody.startsWith('回复 @$replyTo');
    final prefix = author.isEmpty
        ? (hasExplicitTarget ? '回复 @$replyTo：' : '')
        : (hasExplicitTarget ? '@$author 回复 @$replyTo：' : '@$author：');

    final rich = WeiboRichText(
      html: '$prefix${reply.textHtml}',
      fontSize: 13,
      maxLines: 3,
      color: ShareColors.textPrimary,
      onTapSegment: (segment) => openRichSegment(
        context,
        segment,
        settings: settings,
        resolveLinkPics: (href, text) => reply.resolveLinkPics(href, linkText: text),
      ),
    );
    if (!settings.shouldShowCommentPhotos() || reply.pics.isEmpty) {
      return rich;
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        rich,
        const SizedBox(height: 4),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (int i = 0; i < reply.pics.length; i++)
              GestureDetector(
                onTap: () => GalleryPage.open(
                  context,
                  pics: reply.pics,
                  initialIndex: i,
                ),
                onLongPress: () => ShareActions.showPicLongPressMenu(
                  context,
                  reply.pics,
                  i,
                  deduplicateName: settings.samePhotoName,
                  settings: settings,
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: shareNetworkImage(
                    reply.pics[i].url,
                    width: 56,
                    height: 56,
                    cacheWidth: 168,
                    fit: BoxFit.cover,
                    errorBuilder: (_, _, _) => Container(
                      width: 56,
                      height: 56,
                      color: ShareColors.placeholder,
                      child: Icon(
                        Icons.broken_image_outlined,
                        size: 16,
                        color: ShareColors.textHint,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ],
    );
  }

  Widget _commentsFooter() {
    if (_commentError != null) {
      // 已经有评论时翻页失败只占页脚，不清空已加载的内容。
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
        child: Column(
          children: [
            Text(
              _commentError!,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: ShareColors.textSecondary),
            ),
            const SizedBox(height: 8),
            OutlinedButton(
              onPressed: () => _loadComments(reset: true),
              child: const Text('重试'),
            ),
          ],
        ),
      );
    }
    if (_loadingMore) {
      return Padding(
        padding: EdgeInsets.symmetric(vertical: 16),
        child: Center(
          child: SizedBox(
              width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 1.8)),
        ),
      );
    }
    return SizedBox(height: 20);
  }

  Widget _inputBar({bool useGlass = false}) {
    final reply = _replyTarget;
    final content = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (reply != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Row(
              children: [
                Text(
                  '正在回复 @${reply.user?.displayName ?? ''}',
                  style: TextStyle(fontSize: 12, color: ShareColors.accent),
                ),
                const Spacer(),
                GestureDetector(
                  onTap: () => setState(() => _replyTarget = null),
                  child: Icon(Icons.close, size: 16, color: ShareColors.textHint),
                ),
              ],
            ),
          ),
        Row(
          children: [
            IconButton(
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 32, minHeight: 34),
              icon: Icon(
                Icons.sentiment_satisfied_alt_outlined,
                size: 21,
                color: ShareColors.textSecondary,
              ),
              tooltip: '插入表情',
              onPressed: () => showEmojiPanel(context, (token) {
                final sel = _input.selection;
                final current = _input.text;
                final start = sel.start < 0 ? current.length : sel.start;
                final end = sel.end < 0 ? current.length : sel.end;
                final updated = current.replaceRange(start, end, token);
                _input.value = TextEditingValue(
                  text: updated,
                  selection: TextSelection.collapsed(
                    offset: start + token.length,
                  ),
                );
              }),
            ),
            const SizedBox(width: 4),
            Expanded(
              child: Container(
                height: 36,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                decoration: useGlass
                    ? null
                    : BoxDecoration(
                        color: ShareColors.inputBg,
                        borderRadius: BorderRadius.circular(18),
                      ),
                alignment: Alignment.centerLeft,
                child: TextField(
                  controller: _input,
                  focusNode: _inputFocus,
                  textInputAction: TextInputAction.send,
                  textAlignVertical: TextAlignVertical.center,
                  onSubmitted: (_) => _sendComment(),
                  style: const TextStyle(fontSize: 14, height: 1.2),
                  decoration: InputDecoration(
                    isDense: true,
                    border: InputBorder.none,
                    contentPadding: const EdgeInsets.symmetric(vertical: 8),
                    hintText: reply != null
                        ? '回复 @${reply.user?.displayName ?? ''}…'
                        : '写评论…',
                    hintStyle: TextStyle(fontSize: 14, height: 1.2, color: ShareColors.textHint),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            TextButton(
              onPressed: _sending ? null : _sendComment,
              child: _sending
                  ? const SizedBox(
                      width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Text('发送'),
            ),
          ],
        ),
      ],
    );

    if (useGlass) {
      return SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 4, 14, 6),
          child: ShareLiquidGlass(
            key: const ValueKey('liquid_glass_detail_input'),
            capsule: reply == null,
            borderRadius: 22,
            padding: const EdgeInsets.fromLTRB(10, 3, 6, 3),
            child: content,
          ),
        ),
      );
    }

    return SafeArea(
      top: false,
      child: Container(
        decoration: BoxDecoration(
          color: ShareColors.cardBg,
          border: Border(top: BorderSide(color: ShareColors.line, width: 0.5)),
        ),
        padding: const EdgeInsets.fromLTRB(12, 6, 8, 6),
        child: content,
      ),
    );
  }
}

/// 详情页吸顶 Tab 栏：三等分，选中项 accent 文字 + 2dp 短下划线（原版
/// `StatusDetailActivity` 的 `tab_detail` 就是这个规格）。
class _DetailTabBarDelegate extends SliverPersistentHeaderDelegate {
  final int index;
  final List<int> counts;
  final ValueChanged<int> onTap;

  const _DetailTabBarDelegate({
    required this.index,
    required this.counts,
    required this.onTap,
  });

  static const double _height = 44;

  @override
  double get minExtent => _height;

  @override
  double get maxExtent => _height;

  @override
  Widget build(BuildContext context, double shrinkOffset, bool overlapsContent) {
    return _DetailTabBarRow(index: index, counts: counts, onTap: onTap);
  }

  @override
  bool shouldRebuild(covariant _DetailTabBarDelegate old) {
    if (old.index != index) return true;
    for (var i = 0; i < counts.length; i++) {
      if (old.counts[i] != counts[i]) return true;
    }
    return false;
  }
}

class _DetailTabBarRow extends StatelessWidget {
  final int index;
  final List<int> counts;
  final ValueChanged<int> onTap;

  const _DetailTabBarRow({
    required this.index,
    required this.counts,
    required this.onTap,
  });

  static const double _height = 44;
  static const List<String> _labels = ['转发', '评论', '赞'];

  @override
  Widget build(BuildContext context) {
    return Material(
      color: ShareColors.cardBg,
      child: Container(
        height: _height,
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: ShareColors.divider, width: 1)),
        ),
        child: Row(
          children: [
            for (var i = 0; i < _labels.length; i++)
              Expanded(
                child: InkWell(
                  onTap: () => onTap(i),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Text(
                        '${_labels[i]} ${formatCount(counts[i])}',
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: i == index ? FontWeight.w600 : FontWeight.w400,
                          color: i == index ? ShareColors.accent : ShareColors.textSecondary,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Container(
                        width: 18,
                        height: 2,
                        color: i == index ? ShareColors.accent : Colors.transparent,
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
