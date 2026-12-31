import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/api.dart';
import '../../core/image_disk_cache.dart';
import '../../core/models.dart';
import '../../core/notice.dart';
import '../../core/session.dart';
import '../../core/settings.dart';
import '../app_theme.dart';
import '../detail/status_detail_page.dart';
import '../feed/status_card.dart';
import '../login/login_page.dart';
import '../media/gallery_page.dart';
import '../common/segment_actions.dart';
import '../common/share_actions.dart';
import '../profile/user_page.dart';
import '../widgets/liquid_glass.dart';
import '../widgets/weibo_rich_text.dart';

/// Tab 顺序即原版 `StatusNotifyActivity` 的顺序：@我微博 / @我评论 / 收到的评论 / 收到的赞。
const List<NoticeKind> _tabKinds = [
  NoticeKind.atWeibo,
  NoticeKind.atComment,
  NoticeKind.comment,
  NoticeKind.like,
];

const List<String> _tabLabels = ['@我微博', '@我评论', '收到的评论', '收到的赞'];

String _labelFor(NoticeKind kind) {
  final index = _tabKinds.indexOf(kind);
  return index < 0 ? kind.label : _tabLabels[index];
}

/// 通知中心 — 原版 `StatusNotifyActivity`：四类等宽 Tab，各自独立分页。
///
/// [kind] 非空时是旧调用形态（单类通知入口），此时仍展示四个 Tab，
/// 只是默认落在该类对应的位置，保证老调用点不必改动也不会看错内容。
class NoticePage extends ConsumerStatefulWidget {
  final NoticeKind? kind;

  const NoticePage({super.key, this.kind});

  @override
  ConsumerState<NoticePage> createState() => _NoticePageState();
}

class _NoticePageState extends ConsumerState<NoticePage> with TickerProviderStateMixin {
  late final TabController _tabs;
  late int _index;
  bool _dockVisible = true;
  double _dockScrollAccum = 0.0;
  late final AnimationController _dockController = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 280),
    value: 1.0,
  );
  late final Animation<double> _dockCurve = CurvedAnimation(
    parent: _dockController,
    curve: Curves.easeOutQuart,
    reverseCurve: Curves.easeInOutCubic,
  );
  late final Animation<Offset> _dockSlide = Tween<Offset>(
    begin: const Offset(0, 1.85),
    end: Offset.zero,
  ).animate(_dockCurve);
  final List<GlobalKey<_NoticeFeedViewState>> _feedKeys = List.generate(
    _tabKinds.length,
    (_) => GlobalKey<_NoticeFeedViewState>(),
  );

  /// 登录页是否还压在本页上面（决定登录成功后要不要替用户关掉它）。
  bool _loginPushed = false;

  @override
  void initState() {
    super.initState();
    final initial = widget.kind == null ? 0 : _tabKinds.indexOf(widget.kind!);
    _index = initial < 0 ? 0 : initial;
    _tabs = TabController(length: _tabKinds.length, vsync: this, initialIndex: _index);
    _tabs.addListener(_onTabChanged);
  }

  @override
  void dispose() {
    _tabs.removeListener(_onTabChanged);
    _tabs.dispose();
    _dockController.dispose();
    super.dispose();
  }

  void _setDockVisible(bool visible) {
    if (_dockVisible == visible) return;
    _dockVisible = visible;
    _dockScrollAccum = 0.0;
    if (visible) {
      _dockController.forward();
    } else {
      _dockController.reverse();
    }
  }

  void _onTabChanged() {
    if (_tabs.index == _index) return;
    setState(() => _index = _tabs.index);
    _setDockVisible(true);
  }

  void _selectGlassTab(int index) {
    if (index == _index) {
      _feedKeys[index].currentState?.scrollToTop();
      _setDockVisible(true);
      return;
    }
    _tabs.index = index;
    setState(() => _index = index);
    _setDockVisible(true);
  }

  bool _onFeedScroll(ScrollNotification notification) {
    if (notification.metrics.axis != Axis.vertical) return false;
    if (notification is ScrollUpdateNotification) {
      if (notification.metrics.pixels <= 8) {
        if (!_dockVisible) _setDockVisible(true);
        return false;
      }
      final delta = notification.scrollDelta ?? 0;
      if (delta != 0 && (delta > 0) != (_dockScrollAccum > 0)) {
        _dockScrollAccum = 0;
      }
      _dockScrollAccum += delta;
      if (_dockScrollAccum > 26.0 && _dockVisible) {
        _setDockVisible(false);
      } else if (_dockScrollAccum < -26.0 && !_dockVisible) {
        _setDockVisible(true);
      }
    } else if (notification is UserScrollNotification) {
      if (notification.direction == ScrollDirection.forward && !_dockVisible) {
        _setDockVisible(true);
      }
    }
    return false;
  }

  Future<void> _openLogin() async {
    _loginPushed = true;
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => const LoginPage()),
    );
    _loginPushed = false;
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final loggedIn = ref.watch(sessionProvider).isLoggedIn;

    // LoginPage 登录成功后只改 sessionProvider、自己不出栈；
    // 只有"登录页确实还在栈顶"时才替用户关掉它，避免误关本页。
    ref.listen<SessionState>(sessionProvider, (previous, next) {
      if (!_loginPushed) return;
      if ((previous?.isLoggedIn ?? false) || !next.isLoggedIn) return;
      _loginPushed = false;
      final route = ModalRoute.of(context);
      if (route != null && !route.isCurrent) Navigator.of(context).pop();
    });

    final useGlass = ref.watch(settingsProvider.select((s) => s.useLiquidGlass));
    final topPad = MediaQuery.paddingOf(context).top;
    final bottomPad = MediaQuery.paddingOf(context).bottom;
    final glassTopInset = topPad + 54.0;
    final glassBottomInset = loggedIn ? bottomPad + 84.0 : bottomPad + 16.0;
    final content = loggedIn
        // IndexedStack 让四个列表常驻：切 Tab 保留各自的列表、滚动位置与分页游标。
        ? IndexedStack(
            index: _index,
            children: [
              for (var i = 0; i < _tabKinds.length; i++)
                _NoticeFeedView(
                  key: _feedKeys[i],
                  kind: _tabKinds[i],
                  active: _index == i,
                  topInset: useGlass ? glassTopInset : 0.0,
                  bottomInset: useGlass ? glassBottomInset : 0.0,
                ),
            ],
          )
        : _guestView();

    if (useGlass) {
      final screenW = MediaQuery.sizeOf(context).width;
      final dockW = math.min(math.max(screenW - 36.0, 240.0), 316.0);
      return Scaffold(
        backgroundColor: ShareColors.pageBg,
        body: Stack(
          children: [
            Positioned.fill(
              child: NotificationListener<ScrollNotification>(
                onNotification: _onFeedScroll,
                child: MediaQuery.removePadding(
                  context: context,
                  removeTop: true,
                  child: content,
                ),
              ),
            ),
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: ShareGlassTopBar(
                leading: const ShareGlassBackButton(),
                title: Text(
                  '通知',
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w600,
                    color: ShareColors.textPrimary,
                  ),
                ),
              ),
            ),
            if (loggedIn) ...[
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: FadeTransition(
                  opacity: _dockCurve,
                  child: ShareGlassBottomFade(
                    height: math.max(bottomPad, 12.0) + 60.0,
                  ),
                ),
              ),
              Positioned(
                left: 18,
                right: 18,
                bottom: math.max(bottomPad - 12.0, 10.0),
                child: AnimatedBuilder(
                  animation: _dockController,
                  builder: (context, child) {
                    final ignoring = _dockController.isDismissed ||
                        _dockController.status == AnimationStatus.reverse;
                    return IgnorePointer(
                      ignoring: ignoring,
                      child: SlideTransition(
                        position: _dockSlide,
                        child: RepaintBoundary(child: child),
                      ),
                    );
                  },
                  child: Center(
                    child: SizedBox(
                      width: dockW,
                      child: _buildGlassBottomDock(),
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      );
    }

    return Scaffold(
      backgroundColor: ShareColors.pageBg,
      appBar: AppBar(
        title: const Text('通知'),
        bottom: loggedIn ? _tabBar() : null,
      ),
      body: content,
    );
  }

  Widget _buildGlassBottomDock() {
    const items = <({
      String shortLabel,
      String fullLabel,
      IconData icon,
      IconData activeIcon,
    })>[
      (
        shortLabel: '@微博',
        fullLabel: '@我微博',
        icon: Icons.alternate_email_rounded,
        activeIcon: Icons.alternate_email_rounded,
      ),
      (
        shortLabel: '@评论',
        fullLabel: '@我评论',
        icon: Icons.mark_chat_unread_outlined,
        activeIcon: Icons.mark_chat_unread_rounded,
      ),
      (
        shortLabel: '评论',
        fullLabel: '收到的评论',
        icon: Icons.chat_bubble_outline_rounded,
        activeIcon: Icons.chat_bubble_rounded,
      ),
      (
        shortLabel: '赞',
        fullLabel: '收到的赞',
        icon: Icons.favorite_outline_rounded,
        activeIcon: Icons.favorite_rounded,
      ),
    ];

    return ShareLiquidGlass(
      key: const ValueKey('liquid_glass_notice_bottom_dock'),
      capsule: true,
      height: 58,
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 4),
      child: Row(
        children: [
          for (var i = 0; i < items.length; i++)
            Expanded(
              child: Tooltip(
                message: items[i].fullLabel,
                child: Semantics(
                  label: items[i].fullLabel,
                  selected: _index == i,
                  button: true,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(999),
                    onTap: () => _selectGlassTab(i),
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 220),
                      curve: Curves.easeOutQuart,
                      decoration: BoxDecoration(
                        color: _index == i
                            ? (ShareColors.isDark
                                ? Colors.white.withValues(alpha: 0.16)
                                : Colors.black.withValues(alpha: 0.085))
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            _index == i ? items[i].activeIcon : items[i].icon,
                            size: 21,
                            color: _index == i
                                ? ShareColors.accent
                                : ShareColors.textPrimary.withValues(alpha: 0.82),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            items[i].shortLabel,
                            maxLines: 1,
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight:
                                  _index == i ? FontWeight.w600 : FontWeight.w500,
                              color: _index == i
                                  ? ShareColors.accent
                                  : ShareColors.textPrimary.withValues(alpha: 0.82),
                              height: 1.1,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// AppBar.bottom 需要 PreferredSize，TabBar 本身满足，所以返回类型写窄一点。
  PreferredSizeWidget _tabBar() {
    return TabBar(
      controller: _tabs,
      // isScrollable 保持 false，四个 Tab 才等宽。
      labelColor: ShareColors.accent,
      unselectedLabelColor: ShareColors.textSecondary,
      indicatorColor: ShareColors.accent,
      indicatorSize: TabBarIndicatorSize.label,
      dividerColor: ShareColors.divider,
      labelStyle: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
      unselectedLabelStyle: const TextStyle(fontSize: 14),
      tabs: [for (final label in _tabLabels) Tab(text: label, height: 40)],
    );
  }

  Widget _guestView() {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.notifications_none, size: 46, color: ShareColors.textHint),
          const SizedBox(height: 14),
          Text(
            '登录后查看互动消息',
            style: TextStyle(fontSize: 14, color: ShareColors.textSecondary),
          ),
          const SizedBox(height: 6),
          Text(
            '@我、评论、赞都需要登录态才能读取',
            style: TextStyle(fontSize: 12, color: ShareColors.textHint),
          ),
          const SizedBox(height: 18),
          FilledButton(
            onPressed: _openLogin,
            style: FilledButton.styleFrom(
              backgroundColor: ShareColors.accent,
              minimumSize: const Size(140, 40),
            ),
            child: const Text('去登录'),
          ),
        ],
      ),
    );
  }
}

/// 单个 Tab 的通知流。
///
/// [NoticeKind.atWeibo] 渲染真实 `StatusCard`（返回体本身是微博列表）；
/// 另外三类渲染带引用微博的评论/赞行。
class _NoticeFeedView extends ConsumerStatefulWidget {
  final NoticeKind kind;

  /// 只有被选中的 Tab 才发请求：打开通知页时不一次性打四个接口。
  final bool active;

  /// 液态玻璃模式下的浮动顶栏与底栏留白。
  final double topInset;
  final double bottomInset;

  const _NoticeFeedView({
    super.key,
    required this.kind,
    required this.active,
    this.topInset = 0.0,
    this.bottomInset = 0.0,
  });

  @override
  ConsumerState<_NoticeFeedView> createState() => _NoticeFeedViewState();
}

class _NoticeFeedViewState extends ConsumerState<_NoticeFeedView> {
  final ScrollController _scroll = ScrollController();

  List<Notice> _notices = const [];
  List<Status> _statuses = const [];
  int _page = 1;
  int _total = 0;
  bool _loading = true;
  bool _loadingMore = false;
  bool _hasMore = true;
  bool _started = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    if (widget.active) _start();
  }

  @override
  void didUpdateWidget(covariant _NoticeFeedView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.active && widget.active) _start();
  }

  @override
  void dispose() {
    _scroll.removeListener(_onScroll);
    _scroll.dispose();
    super.dispose();
  }

  void scrollToTop() {
    if (!_scroll.hasClients || _scroll.offset <= 0) return;
    _scroll.animateTo(
      0,
      duration: const Duration(milliseconds: 240),
      curve: Curves.easeOutCubic,
    );
  }

  void _start() {
    if (_started) return;
    _started = true;
    _refresh();
  }

  void _onScroll() {
    if (_scroll.position.pixels > _scroll.position.maxScrollExtent - 320) {
      _loadMore();
    }
  }

  Future<void> _refresh() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final feed = await WeiboApi.instance.notices(widget.kind);
      if (!mounted) return;
      setState(() {
        _notices = feed.notices;
        _statuses = feed.statuses;
        _total = feed.total;
        _page = 1;
        _hasMore = feed.hasMore;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = _humanize(e);
        _loading = false;
      });
    }
  }

  Future<void> _loadMore() async {
    if (_loadingMore || !_hasMore || _loading) return;
    setState(() => _loadingMore = true);
    try {
      final feed = await WeiboApi.instance.notices(widget.kind, page: _page + 1);
      if (!mounted) return;
      setState(() {
        _notices = [..._notices, ...feed.notices];
        _statuses = [..._statuses, ...feed.statuses];
        _page += 1;
        _hasMore = feed.hasMore;
        _loadingMore = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _hasMore = false;
        _loadingMore = false;
      });
    }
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

  void _openStatus(Status status) {
    Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => StatusDetailPage(status: status)),
    );
  }

  void _openGallery(Status status, int index) {
    GalleryPage.open(context, pics: status.pics, initialIndex: index);
  }

  void _openVideo(Status status) {
    ShareActions.openStatusVideo(context, status);
  }

  @override
  Widget build(BuildContext context) {
    return RefreshIndicator(
      edgeOffset: widget.topInset,
      color: ShareColors.accent,
      onRefresh: _refresh,
      child: _body(),
    );
  }

  Widget _body() {
    if (_loading) {
      return Padding(
        padding: EdgeInsets.only(top: widget.topInset),
        child: const Center(
          child: SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2)),
        ),
      );
    }
    if (_error != null) {
      return ListView(
        padding: EdgeInsets.only(top: widget.topInset),
        physics: const AlwaysScrollableScrollPhysics(),
        children: [
          const SizedBox(height: 90),
          Icon(Icons.cloud_off, size: 42, color: ShareColors.textHint),
          const SizedBox(height: 12),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 32),
            child: Text(
              _error!,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13.5, color: ShareColors.textSecondary),
            ),
          ),
          const SizedBox(height: 16),
          Center(
            child: TextButton(onPressed: _refresh, child: const Text('重试')),
          ),
        ],
      );
    }

    final empty = _statuses.isEmpty && _notices.isEmpty;
    if (empty) {
      return ListView(
        padding: EdgeInsets.only(top: widget.topInset),
        physics: const AlwaysScrollableScrollPhysics(),
        children: [
          const SizedBox(height: 120),
          Icon(Icons.notifications_none, size: 44, color: ShareColors.textHint),
          const SizedBox(height: 12),
          Text(
            '暂无${_labelFor(widget.kind)}',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13.5, color: ShareColors.textSecondary),
          ),
        ],
      );
    }

    final isStatus = widget.kind == NoticeKind.atWeibo;
    final count = isStatus ? _statuses.length : _notices.length;

    return ListView.separated(
      controller: _scroll,
      padding: EdgeInsets.only(
        top: widget.topInset,
        bottom: widget.bottomInset > 0
            ? widget.bottomInset
            : MediaQuery.paddingOf(context).bottom + 16,
      ),
      physics: const AlwaysScrollableScrollPhysics(),
      itemCount: count + 1,
      separatorBuilder: (_, _) => Container(height: 0.6, color: ShareColors.divider),
      itemBuilder: (context, index) {
        if (index == count) return _footer();
        if (isStatus) {
          final status = _statuses[index];
          return StatusCard(
            status: status,
            onTap: () => _openStatus(status),
            onComment: () => _openStatus(status),
            onRepost: () => _openStatus(status),
            onAvatarTap: () => _openStatus(status),
            onImageTap: (picIdx) => _openGallery(status, picIdx),
            onVideoTap: () => _openVideo(status),
          );
        }
        final notice = _notices[index];
        return _NoticeTile(
          notice: notice,
          onTap: notice.status == null ? null : () => _openStatus(notice.status!),
        );
      },
    );
  }

  Widget _footer() {
    if (_loadingMore) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 18),
        child: Center(
          child: SizedBox(
            width: 16,
            height: 16,
            child: CircularProgressIndicator(strokeWidth: 1.6, color: ShareColors.textHint),
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 18),
      child: Center(
        child: Text(
          _hasMore ? '上拉加载更多' : (_total > 0 ? '共 ${formatCount(_total)} 条' : '没有更多了'),
          style: TextStyle(fontSize: 11.5, color: ShareColors.textHint),
        ),
      ),
    );
  }
}

class _NoticeTile extends ConsumerWidget {
  final Notice notice;
  final VoidCallback? onTap;

  const _NoticeTile({required this.notice, this.onTap});

  void _openUser(BuildContext context) {
    final user = notice.from;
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

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(settingsProvider);
    final user = notice.from;
    final status = notice.status;
    final isLike = notice.kind == NoticeKind.like;

    final actionLabel = switch (notice.kind) {
      NoticeKind.like => '赞了你的微博',
      NoticeKind.atComment => '在评论里提到了你',
      NoticeKind.comment => notice.myComment != null ? '回复了你的评论' : '评论了你的微博',
      NoticeKind.atWeibo => '提到了你',
    };

    return InkWell(
      onTap: onTap,
      child: Container(
        color: ShareColors.cardBg,
        // 左右 16dp 与原版卡片版式对齐。
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            GestureDetector(
              onTap: () => _openUser(context),
              child: ClipRRect(
              borderRadius: BorderRadius.circular(18),
              child: SizedBox(
                width: 36,
                height: 36,
                child: user != null && user.avatar.isNotEmpty
                    ? shareNetworkImage(
                        user.avatar,
                        fit: BoxFit.cover,
                        cacheWidth: 110,
                        errorBuilder: (_, _, _) => ColoredBox(
                          color: ShareColors.placeholder,
                          child: Icon(Icons.person, size: 18, color: ShareColors.textHint),
                        ),
                      )
                    : ColoredBox(
                        color: ShareColors.placeholder,
                        child: Icon(Icons.person, size: 18, color: ShareColors.textHint),
                      ),
              ),
            ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: GestureDetector(
                          onTap: () => _openUser(context),
                          child: Text(
                            user?.displayName ?? '微博用户',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w500,
                              color: ShareColors.link,
                            ),
                          ),
                        ),
                      ),
                      if (user != null && user.verified && settings.showVerified) ...[
                        const SizedBox(width: 4),
                        Icon(Icons.verified, size: 13, color: ShareColors.accent),
                      ],
                    ],
                  ),
                  const SizedBox(height: 2),
                  Row(
                    children: [
                      if (isLike)
                        Padding(
                          padding: const EdgeInsets.only(right: 3),
                          child: Icon(Icons.favorite, size: 12, color: ShareColors.accent),
                        ),
                      Text(
                        actionLabel,
                        style: TextStyle(fontSize: 12, color: ShareColors.textSecondary),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        formatWeiboTime(notice.createdAt),
                        style: TextStyle(fontSize: 11.5, color: ShareColors.textHint),
                      ),
                    ],
                  ),
                  if (notice.textHtml.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    WeiboRichText(
                      html: notice.textHtml,
                      fontSize: settings.fontSize,
                      color: ShareColors.textPrimary,
                      onTapSegment: (segment) => openRichSegment(context, segment),
                    ),
                  ],
                  if (settings.shouldShowCommentPhotos() && notice.pics.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (int i = 0; i < notice.pics.length; i++)
                          GestureDetector(
                            onTap: () => GalleryPage.open(
                              context,
                              pics: notice.pics,
                              initialIndex: i,
                            ),
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(4),
                              child: shareNetworkImage(
                                notice.pics[i].url,
                                width: 72,
                                height: 72,
                                cacheWidth: 216,
                                fit: BoxFit.cover,
                                errorBuilder: (_, _, _) => Container(
                                  width: 72,
                                  height: 72,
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
                  if (notice.myComment != null && notice.myComment!.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
                      decoration: BoxDecoration(
                        color: ShareColors.repostBg,
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text.rich(
                        TextSpan(children: [
                          TextSpan(
                            text: '我：',
                            style: TextStyle(color: ShareColors.textSecondary, fontSize: 13),
                          ),
                          TextSpan(
                            text: RichTextParser.toPlain(notice.myComment!)
                                .replaceAll(RegExp(r'\s+'), ' ')
                                .trim(),
                            style: TextStyle(color: ShareColors.textSecondary, fontSize: 13),
                          ),
                        ]),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                  if (status != null && !isLike) ...[
                    const SizedBox(height: 6),
                    _quotedStatus(status),
                  ],
                  if (status != null && isLike) ...[
                    const SizedBox(height: 6),
                    _quotedStatus(status),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _quotedStatus(Status status) {
    final author = status.user?.displayName ?? '';
    final text = RichTextParser.toPlain(status.textHtml)
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
      decoration: BoxDecoration(
        color: ShareColors.repostBg,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text.rich(
            TextSpan(children: [
              if (author.isNotEmpty)
                TextSpan(
                  text: '$author：',
                  style: TextStyle(color: ShareColors.link, fontSize: 13),
                ),
              TextSpan(
                text: text,
                style: TextStyle(color: ShareColors.textSecondary, fontSize: 13),
              ),
            ]),
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
          ),
          if (status.pics.isNotEmpty) ...[
            const SizedBox(height: 6),
            ClipRRect(
              borderRadius: BorderRadius.circular(3),
              child: SizedBox(
                width: 66,
                height: 66,
                child: shareNetworkImage(
                  status.pics.first.url,
                  fit: BoxFit.cover,
                  cacheWidth: 200,
                  errorBuilder: (_, _, _) => ColoredBox(color: ShareColors.placeholder),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
