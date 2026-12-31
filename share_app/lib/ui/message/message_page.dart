import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/api.dart';
import '../../core/dm.dart';
import '../../core/image_disk_cache.dart';
import '../../core/notice.dart';
import '../../core/session.dart';
import '../../core/settings.dart';
import '../app_theme.dart';
import '../common/in_app_web_page.dart';
import '../dm/dm_chat_page.dart';
import '../login/login_page.dart';
import '../search/search_page.dart';
import '../widgets/liquid_glass.dart';
import 'notice_page.dart';

/// 消息 Tab — 对齐原版 Share (`Sfa` / `WR`)：
/// - 顶栏：左侧抽屉按钮、标题「消息」+ 清除未读（扫帚图标）、右侧搜索按钮
/// - 列表顶部：圆角搜索栏
/// - 顶部三条圆形主题图标入口：「@我的微博和评论」「收到的评论」「收到的赞」
/// - 下方直接混排私信与群聊会话列表（头像、昵称、预览、时间、未读红点）
class MessagePage extends ConsumerStatefulWidget {
  final VoidCallback? onOpenDrawer;
  final VoidCallback? onUnreadUpdated;
  final VoidCallback? onClearUnread;

  const MessagePage({
    super.key,
    this.onOpenDrawer,
    this.onUnreadUpdated,
    this.onClearUnread,
  });

  @override
  ConsumerState<MessagePage> createState() => _MessagePageState();
}

class _MessagePageState extends ConsumerState<MessagePage>
    with WidgetsBindingObserver {
  final TextEditingController _searchController = TextEditingController();
  UnreadHint _hint = const UnreadHint();
  List<DmConversation> _conversations = const [];
  bool _loadingHint = false;
  bool _loadingDm = false;
  String? _dmError;
  String _searchQuery = '';
  bool _clearedLocally = false;
  bool _appResumed = true;
  Timer? _poll;
  Timer? _searchDebounce;

  DateTime? _lastUnreadFetchAt;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) => _refreshAll());
    // When embedded inside MainShell (onOpenDrawer != null), MainShell already runs
    // the lifecycle-aware 60s unread polling timer; avoid duplicate concurrent polling.
    if (widget.onOpenDrawer == null) {
      _poll = Timer.periodic(const Duration(seconds: 60), (_) => _tick());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _poll?.cancel();
    _searchDebounce?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appResumed = state == AppLifecycleState.resumed;
  }

  void _tick() {
    if (!mounted || !_appResumed) return;
    if (!TickerMode.valuesOf(context).enabled) return;
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return;
    _refreshAll(silent: true);
  }

  Future<void> _refreshAll({bool silent = false}) async {
    _clearedLocally = false;
    await Future.wait([
      _loadUnread(silent: silent),
      _loadConversations(silent: silent),
    ]);
  }

  Future<void> _loadUnread({bool silent = false}) async {
    if (!ref.read(sessionProvider).isLoggedIn) {
      if (mounted && (_hint.total != 0 || _loadingHint)) {
        setState(() {
          _hint = const UnreadHint();
          _loadingHint = false;
        });
      }
      return;
    }
    final now = DateTime.now();
    if (silent &&
        _lastUnreadFetchAt != null &&
        now.difference(_lastUnreadFetchAt!) < const Duration(seconds: 15)) {
      return;
    }
    _lastUnreadFetchAt = now;
    if (!silent && mounted) setState(() => _loadingHint = true);
    try {
      final hint = await WeiboApi.instance.unreadHint();
      if (!mounted) return;
      setState(() {
        _hint = hint;
        _loadingHint = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loadingHint = false);
    }
  }

  Future<void> _loadConversations({bool silent = false}) async {
    if (!ref.read(sessionProvider).isLoggedIn) {
      if (mounted && (_conversations.isNotEmpty || _loadingDm || _dmError != null)) {
        setState(() {
          _conversations = const [];
          _loadingDm = false;
          _dmError = null;
        });
      }
      return;
    }
    if (!silent && mounted) {
      setState(() {
        _loadingDm = true;
        _dmError = null;
      });
    }
    try {
      final list = await WeiboApi.instance.dmConversations();
      if (!mounted) return;
      setState(() {
        _conversations = list;
        _loadingDm = false;
        _dmError = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingDm = false;
        if (!silent || _conversations.isEmpty) _dmError = _humanize(e);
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

  Future<void> _openNotice(NoticeKind kind) async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => NoticePage(kind: kind)),
    );
    if (!mounted) return;
    await _loadUnread(silent: true);
    widget.onUnreadUpdated?.call();
  }

  Future<void> _openChat(DmConversation conversation) async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => DmChatPage(
          uid: conversation.uid,
          peerName: conversation.name,
          peerAvatar: conversation.avatar,
          isGroup: conversation.isGroup,
        ),
      ),
    );
    if (!mounted) return;
    await _refreshAll(silent: true);
    widget.onUnreadUpdated?.call();
  }

  Future<void> _confirmClearUnread() async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清除未读'),
        content: const Text('将当前消息页面的未读提醒清零？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('清除'),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted) return;
    setState(() {
      _clearedLocally = true;
      _hint = const UnreadHint();
      _conversations = [
        for (final c in _conversations)
          DmConversation(
            uid: c.uid,
            name: c.name,
            avatar: c.avatar,
            preview: c.preview,
            timeMs: c.timeMs,
            unread: 0,
            conversationId: c.conversationId,
            isGroup: c.isGroup,
            verified: c.verified,
          ),
      ];
    });
    widget.onClearUnread?.call();
  }

  static bool _isSubscribeConversation(DmConversation item) {
    final lower = item.name.toLowerCase();
    return lower.contains('订阅') ||
        lower.contains('服务号') ||
        lower.contains('通知') ||
        lower.contains('小助手') ||
        lower.contains('客服') ||
        lower.contains('微博会员') ||
        lower.contains('粉丝服务');
  }

  int _atWeiboUnread(AppSettings settings) =>
      _clearedLocally ? 0 : _redDot(settings, NoticeKind.atWeibo);

  int _atCommentUnread(AppSettings settings) =>
      _clearedLocally ? 0 : _redDot(settings, NoticeKind.atComment);

  int _atTotalUnread(AppSettings settings) =>
      _atWeiboUnread(settings) + _atCommentUnread(settings);

  int _commentUnread(AppSettings settings) =>
      _clearedLocally ? 0 : _redDot(settings, NoticeKind.comment);

  int _likeUnread(AppSettings settings) =>
      _clearedLocally ? 0 : _redDot(settings, NoticeKind.like);

  int _redDot(AppSettings settings, NoticeKind kind) {
    final raw = _hint.countFor(kind);
    if (!settings.notifyOpen || raw <= 0) return 0;
    final allowNotify = settings.remindNotifyTypes;
    final notifyCode = switch (kind) {
      NoticeKind.comment => 1,
      NoticeKind.atWeibo || NoticeKind.atComment => 2,
      NoticeKind.like => 5,
    };
    if (allowNotify.isNotEmpty && !allowNotify.contains(notifyCode)) return 0;
    final need = switch (kind) {
      NoticeKind.comment => 1,
      NoticeKind.atWeibo || NoticeKind.atComment => 2,
      NoticeKind.like => 3,
    };
    return settings.redDotTypes.contains(need) ? raw : 0;
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<SessionState>(sessionProvider, (previous, next) {
      final prevLoggedIn = previous?.isLoggedIn ?? false;
      final prevUid = previous?.account?.uid ?? '';
      final nextUid = next.account?.uid ?? '';
      if (prevLoggedIn == next.isLoggedIn && prevUid == nextUid) return;
      if (next.isLoggedIn) {
        _refreshAll();
      } else if (mounted) {
        setState(() {
          _hint = const UnreadHint();
          _conversations = const [];
          _dmError = null;
        });
      }
    });

    final session = ref.watch(sessionProvider);
    final settings = ref.watch(settingsProvider);
    final loggedIn = session.isLoggedIn;
    final ignoreSub = settings.remindDmSubscribeIgnore;
    final query = _searchQuery.trim().toLowerCase();

    final nonSub = ignoreSub
        ? _conversations.where((e) => !_isSubscribeConversation(e)).toList()
        : _conversations;
    final hiddenSubCount = _conversations.length - nonSub.length;
    final visibleConversations = query.isEmpty
        ? nonSub
        : nonSub
            .where((e) =>
                e.name.toLowerCase().contains(query) ||
                e.preview.toLowerCase().contains(query))
            .toList();

    final atBadge = _atTotalUnread(settings);
    final cmtBadge = _commentUnread(settings);
    final likeBadge = _likeUnread(settings);

    final circleColor = ShareColors.isDark
        ? ShareColors.accent.withValues(alpha: 0.78)
        : (Color.lerp(ShareColors.accent, Colors.white, 0.24) ?? ShareColors.accent);

    final useGlass = settings.useLiquidGlass;
    final topPad = MediaQuery.paddingOf(context).top;
    final bottomPad = MediaQuery.paddingOf(context).bottom;

    return Scaffold(
      backgroundColor: ShareColors.cardBg,
      extendBodyBehindAppBar: useGlass,
      appBar: useGlass
          ? AppBar(
              backgroundColor: Colors.transparent,
              surfaceTintColor: Colors.transparent,
              elevation: 0,
              scrolledUnderElevation: 0,
              automaticallyImplyLeading: false,
              leadingWidth: widget.onOpenDrawer != null ? 58 : null,
              leading: widget.onOpenDrawer != null
                  ? Padding(
                      padding: const EdgeInsets.only(left: 12),
                      child: Center(
                        child: ShareLiquidGlassButton(
                          width: 40,
                          height: 40,
                          tooltip: '打开侧边栏',
                          onTap: widget.onOpenDrawer,
                          child: Icon(Icons.menu, size: 20, color: ShareColors.textPrimary),
                        ),
                      ),
                    )
                  : null,
              titleSpacing: widget.onOpenDrawer != null ? 4 : 12,
              title: ShareLiquidGlass(
                capsule: true,
                height: 40,
                padding: const EdgeInsets.only(left: 14, right: 6),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '消息',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                        color: ShareColors.textPrimary,
                      ),
                    ),
                    const SizedBox(width: 2),
                    IconButton(
                      icon: Icon(
                        Icons.cleaning_services_outlined,
                        size: 18,
                        color: ShareColors.textPrimary,
                      ),
                      tooltip: '清除未读',
                      visualDensity: VisualDensity.compact,
                      constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                      onPressed: _confirmClearUnread,
                    ),
                  ],
                ),
              ),
              actions: [
                if (_loadingHint || _loadingDm)
                  const Padding(
                    padding: EdgeInsets.only(right: 8),
                    child: Center(
                      child: SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 1.6),
                      ),
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.only(right: 12),
                  child: Center(
                    child: ShareLiquidGlassButton(
                      width: 40,
                      height: 40,
                      tooltip: '搜索',
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute(builder: (_) => const SearchPage()),
                      ),
                      child: Icon(Icons.search, size: 20, color: ShareColors.textPrimary),
                    ),
                  ),
                ),
              ],
            )
          : AppBar(
              leading: widget.onOpenDrawer != null
                  ? IconButton(
                      icon: const Icon(Icons.menu),
                      tooltip: '打开侧边栏',
                      onPressed: widget.onOpenDrawer,
                    )
                  : null,
              titleSpacing: widget.onOpenDrawer != null ? 0 : null,
              title: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('消息'),
                  const SizedBox(width: 4),
                  IconButton(
                    icon: const Icon(Icons.cleaning_services_outlined, size: 19),
                    tooltip: '清除未读',
                    visualDensity: VisualDensity.compact,
                    onPressed: _confirmClearUnread,
                  ),
                ],
              ),
              actions: [
                if (_loadingHint || _loadingDm)
                  const Padding(
                    padding: EdgeInsets.only(right: 6),
                    child: Center(
                      child: SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 1.6),
                      ),
                    ),
                  ),
                IconButton(
                  icon: const Icon(Icons.search),
                  tooltip: '搜索',
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute(builder: (_) => const SearchPage()),
                  ),
                ),
              ],
            ),
      body: RefreshIndicator(
        edgeOffset: useGlass ? topPad + kToolbarHeight : 0,
        color: ShareColors.accent,
        onRefresh: _refreshAll,
        child: CustomScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          slivers: [
            if (useGlass)
              SliverToBoxAdapter(
                child: SizedBox(height: topPad + kToolbarHeight + 4),
              ),
            SliverToBoxAdapter(
              child: Column(
                children: [
                  _searchPill(),
                  _noticeRow(
                    circleColor: circleColor,
                    icon: Icons.alternate_email,
                    title: '@我的微博和评论',
                    badge: atBadge,
                    onTap: () => _openNotice(
                      _atCommentUnread(settings) > 0 && _atWeiboUnread(settings) == 0
                          ? NoticeKind.atComment
                          : NoticeKind.atWeibo,
                    ),
                  ),
                  _noticeRow(
                    circleColor: circleColor,
                    icon: Icons.chat_bubble,
                    title: '收到的评论',
                    badge: cmtBadge,
                    onTap: () => _openNotice(NoticeKind.comment),
                  ),
                  _noticeRow(
                    circleColor: circleColor,
                    icon: Icons.favorite,
                    title: '收到的赞',
                    badge: likeBadge,
                    onTap: () => _openNotice(NoticeKind.like),
                  ),
                  if (!loggedIn)
                    _guestSection()
                  else if (_dmError != null && _conversations.isEmpty)
                    _dmErrorSection()
                  else if (_loadingDm && _conversations.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 28),
                      child: Center(
                        child: SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 1.8),
                        ),
                      ),
                    )
                  else if (visibleConversations.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 28),
                      child: Center(
                        child: Text(
                          query.isNotEmpty
                              ? '没有匹配的私信会话'
                              : (hiddenSubCount > 0
                                  ? '已按设置屏蔽 $hiddenSubCount 个订阅类私信'
                                  : '还没有私信会话'),
                          style: TextStyle(fontSize: 13, color: ShareColors.textHint),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            if (loggedIn && visibleConversations.isNotEmpty)
              SliverList.builder(
                itemCount: visibleConversations.length,
                itemBuilder: (context, index) => _conversationRow(
                  visibleConversations[index],
                  settings,
                  circleColor,
                ),
              ),
            SliverToBoxAdapter(
              child: Column(
                children: [
                  if (loggedIn &&
                      visibleConversations.isNotEmpty &&
                      hiddenSubCount > 0 &&
                      query.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: Center(
                        child: Text(
                          '已按设置屏蔽 $hiddenSubCount 个订阅类私信',
                          style: TextStyle(fontSize: 12, color: ShareColors.textHint),
                        ),
                      ),
                    ),
                  SizedBox(height: useGlass ? 88 + bottomPad : 24),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _searchPill() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 8, 14, 6),
      child: Container(
        height: 34,
        decoration: BoxDecoration(
          color: ShareColors.repostBg,
          borderRadius: BorderRadius.circular(17),
        ),
        child: TextField(
          controller: _searchController,
          onChanged: (v) {
            _searchDebounce?.cancel();
            _searchDebounce = Timer(const Duration(milliseconds: 150), () {
              if (mounted && _searchQuery != v) {
                setState(() => _searchQuery = v);
              }
            });
          },
          textAlignVertical: TextAlignVertical.center,
          style: TextStyle(fontSize: 14, color: ShareColors.textPrimary),
          decoration: InputDecoration(
            isDense: true,
            border: InputBorder.none,
            contentPadding: const EdgeInsets.symmetric(vertical: 7),
            prefixIcon: Icon(Icons.search, size: 17, color: ShareColors.textHint),
            prefixIconConstraints: const BoxConstraints(minWidth: 36, minHeight: 34),
            hintText: '搜索',
            hintStyle: TextStyle(fontSize: 14, color: ShareColors.textHint),
            suffixIcon: _searchQuery.isNotEmpty
                ? IconButton(
                    icon: Icon(Icons.close, size: 16, color: ShareColors.textHint),
                    padding: EdgeInsets.zero,
                    onPressed: () {
                      _searchDebounce?.cancel();
                      _searchController.clear();
                      setState(() => _searchQuery = '');
                    },
                  )
                : null,
          ),
        ),
      ),
    );
  }

  Widget _noticeRow({
    required Color circleColor,
    required IconData icon,
    required String title,
    required int badge,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
        child: Row(
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: circleColor,
                shape: BoxShape.circle,
              ),
              child: Icon(icon, size: 22, color: Colors.white),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Text(
                title,
                style: TextStyle(
                  fontSize: 16,
                  color: ShareColors.textPrimary,
                  fontWeight: FontWeight.w400,
                ),
              ),
            ),
            if (badge > 0) _unreadBadge(badge, circleColor),
          ],
        ),
      ),
    );
  }

  Widget _conversationRow(
    DmConversation item,
    AppSettings settings,
    Color circleColor,
  ) {
    final unread = _clearedLocally ? 0 : item.unread;
    final preview = item.preview.isEmpty ? '[暂无消息]' : item.preview;

    return InkWell(
      onTap: () => _openChat(item),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 9, 16, 9),
        child: Row(
          children: [
            ClipOval(
              child: SizedBox(
                width: 44,
                height: 44,
                child: item.avatar.isNotEmpty
                    ? shareNetworkImage(
                        item.avatar,
                        fit: BoxFit.cover,
                        cacheWidth: 140,
                        errorBuilder: (_, _, _) => ColoredBox(
                          color: ShareColors.placeholder,
                          child: Icon(
                            item.isGroup ? Icons.group : Icons.person,
                            color: ShareColors.textHint,
                          ),
                        ),
                      )
                    : ColoredBox(
                        color: ShareColors.placeholder,
                        child: Icon(
                          item.isGroup ? Icons.group : Icons.person,
                          color: ShareColors.textHint,
                        ),
                      ),
              ),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Flexible(
                              child: Text(
                                item.name.isEmpty ? item.uid : item.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 15.5,
                                  fontWeight: FontWeight.w400,
                                  color: ShareColors.textPrimary,
                                ),
                              ),
                            ),
                            if (item.verified && settings.showVerified) ...[
                              const SizedBox(width: 4),
                              Icon(Icons.verified, size: 14, color: ShareColors.accent),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        formatDmTime(item.timeMs),
                        style: TextStyle(fontSize: 11.5, color: ShareColors.textHint),
                      ),
                    ],
                  ),
                  const SizedBox(height: 3),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          preview,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            color: ShareColors.textSecondary,
                          ),
                        ),
                      ),
                      if (unread > 0) ...[
                        const SizedBox(width: 8),
                        _unreadBadge(unread, circleColor),
                      ],
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _unreadBadge(int count, Color bgColor) {
    return Container(
      height: 18,
      constraints: const BoxConstraints(minWidth: 18),
      padding: const EdgeInsets.symmetric(horizontal: 5),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(9),
      ),
      child: Text(
        count > 99 ? '99+' : '$count',
        style: const TextStyle(
          fontSize: 10.5,
          color: Colors.white,
          fontWeight: FontWeight.w500,
          height: 1.05,
        ),
      ),
    );
  }

  Widget _guestSection() {
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: ShareColors.repostBg,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        children: [
          Icon(Icons.info_outline, size: 16, color: ShareColors.accent),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '当前是访客身份，登录后可查看私信与通知未读。',
              style: TextStyle(fontSize: 12.5, color: ShareColors.textSecondary),
            ),
          ),
          TextButton(
            onPressed: () async {
              final ok = await Navigator.of(context).push<bool>(
                MaterialPageRoute(builder: (_) => const LoginPage()),
              );
              if (ok == true && mounted) _refreshAll();
            },
            child: const Text('去登录'),
          ),
        ],
      ),
    );
  }

  Widget _dmErrorSection() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 24, 24, 16),
      child: Column(
        children: [
          Icon(Icons.cloud_off, size: 36, color: ShareColors.textHint),
          const SizedBox(height: 8),
          Text(
            '$_dmError',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12.5, color: ShareColors.textSecondary, height: 1.4),
          ),
          const SizedBox(height: 8),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 8,
            children: [
              TextButton(onPressed: _loadConversations, child: const Text('重试私信')),
              TextButton(
                onPressed: () async {
                  final ok = await Navigator.of(context).push<bool>(
                    MaterialPageRoute(builder: (_) => const LoginPage()),
                  );
                  if (ok == true && mounted) _refreshAll();
                },
                child: const Text('补充网页授权'),
              ),
              TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => const InAppWebPage(
                      url: 'https://api.weibo.com/chat',
                      title: '私信',
                    ),
                  ),
                ),
                child: const Text('网页版私信'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
