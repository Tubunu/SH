import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/api.dart';
import '../../core/feedback.dart';
import '../../core/notice.dart';
import '../../core/session.dart';
import '../../core/settings.dart';
import '../app_theme.dart';
import '../compose/compose_page.dart';
import '../discover/discover_page.dart';
import '../feed/feed_page.dart';
import '../message/message_page.dart';
import '../widgets/liquid_glass.dart';
import 'share_drawer.dart';

class MainShell extends ConsumerStatefulWidget {
  const MainShell({super.key});

  @override
  ConsumerState<MainShell> createState() => _MainShellState();
}

class _MainShellState extends ConsumerState<MainShell>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  int _index = 0;
  int? _animatingTargetTab;
  bool _navVisible = true;
  late final AnimationController _navController = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 240),
    value: 1.0,
  );
  late final Animation<double> _navCurve = CurvedAnimation(
    parent: _navController,
    curve: Curves.easeOutQuart,
    reverseCurve: Curves.easeInOutCubic,
  );
  late final Animation<Offset> _navSlide = Tween<Offset>(
    begin: const Offset(0, 1),
    end: Offset.zero,
  ).animate(_navCurve);
  late final Animation<Offset> _glassNavSlide = Tween<Offset>(
    begin: const Offset(0, 1.85),
    end: Offset.zero,
  ).animate(_navCurve);
  late final Animation<Offset> _fabSlide = Tween<Offset>(
    begin: const Offset(0, 48 / 52),
    end: Offset.zero,
  ).animate(_navCurve);
  bool _drawerOpen = false;
  bool _lastHideHotTab = false;
  Offset? _dragStart;
  double _scrollAccum = 0;
  bool _drawerSwipeHandled = false;
  DateTime? _lastHomeTapAt;
  final _scaffoldKey = GlobalKey<ScaffoldState>();
  final _feedKey = GlobalKey<FeedPageState>();
  late final PageController _pageController = PageController(initialPage: 0);
  UnreadHint _hint = const UnreadHint();
  int _lastUnreadCount = -1;
  DateTime? _lastBackPressAt;
  Timer? _unreadTimer;

  late final _pages = [
    FeedPage(
      key: _feedKey,
      onSelectTab: _goToTab,
      onOpenDrawer: _openDrawer,
    ),
    MessagePage(
      onOpenDrawer: _openDrawer,
      onUnreadUpdated: _loadUnread,
      onClearUnread: _clearLocalUnread,
    ),
    const DiscoverPage(),
  ];

  void _clearLocalUnread() {
    if (!mounted) return;
    setState(() {
      _hint = const UnreadHint();
      _lastUnreadCount = 0;
    });
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _lastHideHotTab = ref.read(settingsProvider).hideHotTab;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _loadUnread();
      WeiboApi.instance.warmEmotions();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _unreadTimer?.cancel();
    _navController.dispose();
    _pageController.dispose();
    super.dispose();
  }

  void _setNavVisible(bool visible) {
    if (_navVisible == visible) return;
    _navVisible = visible;
    _scrollAccum = 0;
    final dur = ref.read(settingsProvider).useLiquidGlass
        ? const Duration(milliseconds: 300)
        : const Duration(milliseconds: 240);
    _navController.duration = dur;
    if (visible) {
      _navController.forward();
    } else {
      _navController.reverse();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted) {
      _loadUnread();
    }
  }

  List<int> _visibleTabs(bool hideHotTab) => [0, 1, if (!hideHotTab) 2];

  int _pageIndexForTab(int tab, bool hideHotTab) {
    final visible = _visibleTabs(hideHotTab);
    final pos = visible.indexOf(tab);
    return pos >= 0 ? pos : 0;
  }

  DateTime? _lastUnreadFetchAt;

  Future<void> _loadUnread({bool force = false}) async {
    if (!ref.read(sessionProvider).isLoggedIn) {
      if (mounted && _hint.total != 0) {
        setState(() {
          _hint = const UnreadHint();
          _lastUnreadCount = 0;
        });
      }
      return;
    }
    final now = DateTime.now();
    if (!force &&
        _lastUnreadFetchAt != null &&
        now.difference(_lastUnreadFetchAt!) < const Duration(seconds: 15)) {
      return;
    }
    _lastUnreadFetchAt = now;
    try {
      final hint = await WeiboApi.instance.unreadHint();
      if (!mounted) return;
      final settings = ref.read(settingsProvider);
      final nextCount = settings.filteredUnreadCount(hint, applyRedDotFilter: true);
      if (_lastUnreadCount >= 0 && nextCount > _lastUnreadCount) {
        ShareFeedback.notifyNewUnread(settings);
      }
      setState(() {
        _hint = hint;
        _lastUnreadCount = nextCount;
      });
    } catch (_) {}
  }

  void _tickUnread() {
    if (!mounted || _index != 1) return;
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return;
    _loadUnread();
  }

  void _syncUnreadPolling() {
    _unreadTimer?.cancel();
    _unreadTimer = null;
    if (_index != 1) return;
    _unreadTimer = Timer.periodic(const Duration(seconds: 60), (_) => _tickUnread());
  }

  void _select(int index) {
    final hideHotTab = ref.read(settingsProvider).hideHotTab;
    var target = index.clamp(0, _pages.length - 1);
    if (hideHotTab && target == 2) target = 0;
    final prev = _index;
    if (target != prev) {
      setState(() {
        _index = target;
      });
      _setNavVisible(true);
      if (target == 1 || target == 0 || prev == 1) _loadUnread();
      _syncUnreadPolling();
      final targetPage = _pageIndexForTab(target, hideHotTab);
      if (_pageController.hasClients) {
        _animatingTargetTab = target;
        _pageController
            .animateToPage(
              targetPage,
              duration: const Duration(milliseconds: 240),
              curve: Curves.easeOutCubic,
            )
            .whenComplete(() {
          if (mounted && _animatingTargetTab == target) {
            _animatingTargetTab = null;
          }
        });
      }
    }
  }

  void _onPageChanged(int pageIndex, bool hideHotTab) {
    final visible = _visibleTabs(hideHotTab);
    if (pageIndex < 0 || pageIndex >= visible.length) return;
    final tab = visible[pageIndex];
    if (_animatingTargetTab != null) {
      if (tab == _animatingTargetTab) {
        _animatingTargetTab = null;
      }
      return;
    }
    if (tab != _index) {
      final prev = _index;
      setState(() {
        _index = tab;
      });
      _setNavVisible(true);
      if (tab == 1 || tab == 0 || prev == 1) _loadUnread();
      _syncUnreadPolling();
    }
  }

  void _goToTab(int index) {
    if (!mounted) return;
    _select(index);
  }

  void _openDrawer() {
    if (ref.read(settingsProvider).showDrawerFromLeft) {
      _scaffoldKey.currentState?.openDrawer();
    } else {
      _scaffoldKey.currentState?.openEndDrawer();
    }
  }

  void _onDrawerChanged(bool isOpened) {
    if (!mounted) return;
    setState(() {
      _drawerOpen = isOpened;
      _dragStart = null;
      _drawerSwipeHandled = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.read(settingsProvider);
    ref.watch(
      settingsProvider.select(
        (s) => (
          navigationPosition: s.navigationPosition,
          navHideOnScroll: s.navHideOnScroll,
          navigationThemeColor: s.navigationThemeColor,
          toolBarColorTheme: s.toolBarColorTheme,
          navigationAnim: s.navigationAnim,
          notifyOpen: s.notifyOpen,
          remindNotifyRaw: s.prefs['remind_notify_type'],
          redDotRaw: s.prefs['remind_unread_type'],
          showFabFromLeft: s.showFabFromLeft,
          hideHotTab: s.hideHotTab,
          showDrawerFromLeft: s.showDrawerFromLeft,
          fabOption: s.fabOption,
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

    ref.listen<SessionState>(sessionProvider, (previous, next) {
      final prevUid = previous?.account?.uid ?? '';
      final nextUid = next.account?.uid ?? '';
      if ((previous?.isLoggedIn ?? false) == next.isLoggedIn &&
          prevUid == nextUid &&
          (previous?.loading ?? false) == next.loading) {
        return;
      }
      if (next.isLoggedIn) {
        _loadUnread();
      } else {
        setState(() {
          _hint = const UnreadHint();
          _lastUnreadCount = 0;
        });
      }
      _syncUnreadPolling();
    });

    final useLiquidGlass = settings.useLiquidGlass;
    final hideBottomNav = settings.navigationPosition == 3;
    if (!settings.navHideOnScroll && (!_navVisible || _navController.value < 1.0)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _setNavVisible(true);
      });
    }
    final fab = _buildFab(settings);
    final fabLeft = settings.showFabFromLeft;
    final hideHotTab = settings.hideHotTab;
    final visibleTabs = _visibleTabs(hideHotTab);
    if (_lastHideHotTab != hideHotTab) {
      _lastHideHotTab = hideHotTab;
      if (hideHotTab && _index == 2) {
        _index = 0;
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_pageController.hasClients) return;
        final expectedPage = _pageIndexForTab(_index, hideHotTab);
        if (_pageController.page?.round() != expectedPage) {
          _animatingTargetTab = null;
          _pageController.jumpToPage(expectedPage);
        }
      });
    }
    final unread = settings.filteredUnreadCount(_hint, applyRedDotFilter: true);
    final mediaPadding = MediaQuery.paddingOf(context);
    final bottomInset = mediaPadding.bottom;

    final coloredNav =
        settings.navigationThemeColor && settings.toolBarColorTheme && !ShareColors.isDark;
    final navBg = coloredNav ? ShareColors.toolbarBg : ShareColors.cardBg;
    final navAnimDuration =
        settings.navigationAnim ? const Duration(milliseconds: 220) : Duration.zero;
    final barDecor = BoxDecoration(
      color: navBg,
      border: Border(
        top: BorderSide(
          color: coloredNav ? Colors.transparent : ShareColors.divider,
          width: 0.5,
        ),
      ),
      boxShadow: coloredNav || ShareColors.isDark
          ? null
          : [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.04),
                blurRadius: 4,
                offset: const Offset(0, -1),
              ),
            ],
    );
    // 不用 BottomAppBar：Flutter 3.47 在它内部写死了 SafeArea（top/left/right/bottom 全开），
    // 而 MainShell 的 Scaffold 没有 appBar、body 不会剥离顶部 padding，于是状态栏高度
    // 被算进底栏，图标被挤到很靠下。高度与内边距改为显式声明。
    final barContent = SizedBox(
      key: const ValueKey('main_bottom_bar'),
      height: 48,
      child: Row(
        children: [
          _tab(
            0,
            label: '首页',
            onColoredBg: coloredNav,
            iconBuilder: (selected, color) => _TimelinePulseIcon(
              color: color,
              selected: selected,
            ),
          ),
          _tab(
            1,
            label: '消息',
            badge: unread > 0 ? (unread > 99 ? '99+' : '$unread') : null,
            onColoredBg: coloredNav,
            iconBuilder: (selected, color) => Icon(
              selected ? Icons.mail : Icons.mail_outline,
              size: 22,
              color: color,
            ),
          ),
          if (!hideHotTab)
            _tab(
              2,
              label: '热门',
              onColoredBg: coloredNav,
              iconBuilder: (selected, color) => Icon(
                selected
                    ? Icons.local_fire_department
                    : Icons.local_fire_department_outlined,
                size: 22,
                color: color,
              ),
            ),
        ],
      ),
    );

    final barPadding = EdgeInsets.only(
      left: mediaPadding.left,
      right: mediaPadding.right,
      bottom: bottomInset,
    );
    // 保留一层透明 Material：tab 里的 InkWell 要靠它画水波纹，
    // 而它必须压在 barDecor 的底色之上。
    final barInner = Padding(
      padding: barPadding,
      child: Material(type: MaterialType.transparency, child: barContent),
    );

    final bar = hideBottomNav
        ? null
        : (navAnimDuration > Duration.zero
            ? AnimatedContainer(
                duration: navAnimDuration,
                curve: Curves.easeOutCubic,
                decoration: barDecor,
                child: barInner,
              )
            : DecoratedBox(
                decoration: barDecor,
                child: barInner,
              ));

    final fromLeft = settings.showDrawerFromLeft;
    final drawer = ShareDrawer(onSelectTab: _goToTab);

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_drawerOpen) {
          Navigator.of(context).maybePop();
          return;
        }
        final curSettings = ref.read(settingsProvider);
        if (_index != 0 && !curSettings.homeBack) {
          _select(0);
          return;
        }
        if (curSettings.confirmBeforeExit) {
          final now = DateTime.now();
          if (_lastBackPressAt == null ||
              now.difference(_lastBackPressAt!) > const Duration(seconds: 2)) {
            _lastBackPressAt = now;
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('再按一次退出 Share'),
                duration: Duration(seconds: 2),
                behavior: SnackBarBehavior.floating,
              ),
            );
            return;
          }
        }
        SystemNavigator.pop();
      },
      child: Scaffold(
      key: _scaffoldKey,
      drawer: fromLeft ? drawer : null,
      endDrawer: fromLeft ? null : drawer,
      drawerEdgeDragWidth: 80,
      drawerEnableOpenDragGesture: _index == 0,
      endDrawerEnableOpenDragGesture: _index == 0,
      onDrawerChanged: fromLeft ? _onDrawerChanged : null,
      onEndDrawerChanged: fromLeft ? null : _onDrawerChanged,
      body: LiquidGlassActiveScope(
        active: !_drawerOpen,
        child: Stack(
          children: [
          RepaintBoundary(
            child: Listener(
              behavior: HitTestBehavior.translucent,
              onPointerDown: (e) {
                if (_drawerOpen) return;
                _dragStart = e.position;
                _drawerSwipeHandled = false;
              },
              onPointerMove: (e) {
                if (_drawerOpen) return;
                final start = _dragStart;
                if (start == null) return;
                final dx = e.position.dx - start.dx;
                final dy = e.position.dy - start.dy;
                // Match Original Share: swiping left-to-right anywhere on 首页 opens the drawer even inside PageView.
                if (_index == 0 &&
                    fromLeft &&
                    !_drawerSwipeHandled &&
                    dx > 28 &&
                    dx > dy.abs() * 1.4) {
                  _drawerSwipeHandled = true;
                  _dragStart = null;
                  _openDrawer();
                  return;
                }
                if (_navVisible) return;
                if (!ref.read(settingsProvider).navHideOnScroll) return;
                // Dragging finger downward (scrolling back up) restores the bar even on short non-scrollable pages.
                if (dy > 14 && dy > dx.abs() * 1.2) {
                  _dragStart = null;
                  _setNavVisible(true);
                }
              },
              onPointerUp: (_) {
                _dragStart = null;
                _drawerSwipeHandled = false;
              },
              onPointerCancel: (_) {
                _dragStart = null;
                _drawerSwipeHandled = false;
              },
              child: NotificationListener<ScrollNotification>(
                onNotification: (notification) {
                  if (_drawerOpen || notification.metrics.axis != Axis.vertical) {
                    return false;
                  }
                  if (!ref.read(settingsProvider).navHideOnScroll) {
                    return false;
                  }
                  if (notification is ScrollUpdateNotification) {
                    if (notification.metrics.outOfRange &&
                        notification.metrics.pixels <=
                            notification.metrics.minScrollExtent) {
                      if (!_navVisible) _setNavVisible(true);
                      return false;
                    }
                    final delta = notification.scrollDelta ?? 0;
                    if (delta != 0 && (delta > 0) != (_scrollAccum > 0)) {
                      _scrollAccum = 0;
                    }
                    _scrollAccum += delta;
                    final threshold =
                        ref.read(settingsProvider).useLiquidGlass ? 28.0 : 10.0;
                    if (_scrollAccum > threshold && _navVisible) {
                      _setNavVisible(false);
                    } else if (_scrollAccum < -threshold && !_navVisible) {
                      _setNavVisible(true);
                    }
                  } else if (notification is OverscrollNotification) {
                    if (notification.overscroll < -1.5 && !_navVisible) {
                      _setNavVisible(true);
                    } else if (notification.overscroll > 1.5 && _navVisible) {
                      _setNavVisible(false);
                    }
                  } else if (notification is UserScrollNotification) {
                    if (notification.direction == ScrollDirection.forward && !_navVisible) {
                      _setNavVisible(true);
                    }
                  }
                  return false;
                },
                child: PageView.builder(
                  controller: _pageController,
                  physics: const ClampingScrollPhysics(parent: PageScrollPhysics()),
                  itemCount: visibleTabs.length,
                  onPageChanged: (pageIndex) => _onPageChanged(pageIndex, hideHotTab),
                  itemBuilder: (_, pageIndex) {
                    final tabIndex = visibleTabs[pageIndex];
                    return _KeepAliveTabPage(
                      key: ValueKey('main_tab_$tabIndex'),
                      active: _index == tabIndex,
                      child: _pages[tabIndex],
                    );
                  },
                ),
              ),
            ),
          ),
          if (useLiquidGlass) ...[
            if (!hideBottomNav) ...[
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: FadeTransition(
                  opacity: _navCurve,
                  child: ShareGlassBottomFade(
                    height: math.max(bottomInset, 12.0) + 66.0,
                  ),
                ),
              ),
              Positioned(
                left: 20.0 + mediaPadding.left,
                right: 20.0 + mediaPadding.right,
                bottom: math.max(bottomInset - 14.0, 10.0),
                child: _AnimatedBottomNavHost(
                  controller: _navController,
                  slide: _glassNavSlide,
                  keepAliveWhenDismissed: true,
                  child: _buildLiquidGlassBottomDock(
                    hideHotTab: hideHotTab,
                    unread: unread,
                  ),
                ),
              ),
            ],
          ] else ...[
            if (fab != null)
              Positioned(
                bottom: (hideBottomNav ? bottomInset : 48.0 + bottomInset) + 16.0,
                left: fabLeft ? 16.0 : null,
                right: fabLeft ? null : 16.0,
                child: hideBottomNav
                    ? RepaintBoundary(child: fab)
                    : SlideTransition(
                        position: _fabSlide,
                        child: RepaintBoundary(child: fab),
                      ),
              ),
            if (!hideBottomNav && bar != null)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: _AnimatedBottomNavHost(
                  controller: _navController,
                  slide: _navSlide,
                  child: bar,
                ),
              ),
          ],
        ],
      ),
      ),
    ),
    );
  }

  Widget? _buildFab(AppSettings settings) {
    final option = settings.fabOption;
    if (option == 1) return null;
    return SizedBox(
      width: 52,
      height: 52,
      child: FloatingActionButton(
        elevation: 3,
        highlightElevation: 5,
        onPressed: () => switch (option) {
          2 => _pickGroup(),
          3 => _refresh(),
          _ => _compose(),
        },
        shape: const CircleBorder(),
        child: Icon(
          switch (option) {
            2 => Icons.swap_horiz,
            3 => Icons.refresh,
            _ => Icons.edit,
          },
          size: 22,
        ),
      ),
    );
  }

  void _compose() {
    Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => const ComposePage()),
    );
  }

  void _refresh() {
    if (_index == 0) {
      _feedKey.currentState?.scrollToTopAndRefresh();
      return;
    }
    setState(() {});
  }

  void _pickGroup() {
    final feed = _feedKey.currentState;
    if (feed == null) return;
    feed.openGroupMenu();
  }

  Widget _buildLiquidGlassBottomDock({
    required bool hideHotTab,
    required int unread,
  }) {
    final screenW = MediaQuery.sizeOf(context).width;
    // Match QQ iOS 26/27 compact centered 3-tab glass pill (~66% width -> ~268pt).
    final dockWidth = math.min(
      math.max(screenW - 44.0, 180.0),
      hideHotTab ? 196.0 : 268.0,
    );
    final tabCapsule = ShareLiquidGlass(
      key: const ValueKey('liquid_glass_bottom_bar'),
      capsule: true,
      height: 60,
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 4),
      child: Row(
        key: const ValueKey('main_bottom_bar'),
        children: [
          _glassTab(
            0,
            label: '首页',
            iconBuilder: (selected, color) => _TimelinePulseIcon(
              color: color,
              selected: selected,
              size: const Size(24, 20),
            ),
          ),
          _glassTab(
            1,
            label: '消息',
            badge: unread > 0 ? (unread > 99 ? '99+' : '$unread') : null,
            iconBuilder: (selected, color) => Icon(
              selected ? Icons.mail : Icons.mail_outline,
              size: 23,
              color: color,
            ),
          ),
          if (!hideHotTab)
            _glassTab(
              2,
              label: '热门',
              iconBuilder: (selected, color) => Icon(
                selected
                    ? Icons.local_fire_department
                    : Icons.local_fire_department_outlined,
                size: 23,
                color: color,
              ),
            ),
        ],
      ),
    );

    return Center(
      child: SizedBox(
        width: dockWidth,
        child: tabCapsule,
      ),
    );
  }

  Widget _glassTab(
    int index, {
    required String label,
    required Widget Function(bool selected, Color color) iconBuilder,
    String? badge,
  }) {
    final selected = _index == index;
    final color = selected
        ? ShareColors.accent
        : ShareColors.textPrimary.withValues(alpha: 0.85);
    final iconWidget = _badgedWidget(iconBuilder(selected, color), badge);
    final pillColor = selected
        ? (ShareColors.isDark
            ? Colors.white.withValues(alpha: 0.16)
            : Colors.black.withValues(alpha: 0.085))
        : Colors.transparent;

    return Expanded(
      child: Tooltip(
        message: label,
        child: Semantics(
          label: label,
          selected: selected,
          button: true,
          child: InkWell(
            borderRadius: BorderRadius.circular(999),
            onTap: () => _handleTabTap(index),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeOutQuart,
              decoration: BoxDecoration(
                color: pillColor,
                borderRadius: BorderRadius.circular(999),
              ),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  iconWidget,
                  const SizedBox(height: 2.5),
                  Text(
                    label,
                    maxLines: 1,
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                      color: color,
                      height: 1.1,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _handleTabTap(int index) {
    if (_index == index) {
      if (index == 0) {
        final now = DateTime.now();
        final last = _lastHomeTapAt;
        if (ref.read(settingsProvider).reselectRefresh) {
          _lastHomeTapAt = null;
          _feedKey.currentState?.scrollToTopAndRefresh();
        } else if (last != null &&
            now.difference(last) <= const Duration(milliseconds: 300)) {
          _lastHomeTapAt = null;
          _feedKey.currentState?.scrollToTopAndRefresh();
        } else {
          _lastHomeTapAt = now;
          _feedKey.currentState?.toggleTopOrLastPosition();
        }
      }
      return;
    }
    _lastHomeTapAt = null;
    _select(index);
  }

  Widget _tab(
    int index, {
    required String label,
    required Widget Function(bool selected, Color color) iconBuilder,
    String? badge,
    bool onColoredBg = false,
  }) {
    final selected = _index == index;
    final color = onColoredBg
        ? (selected ? Colors.white : Colors.white.withValues(alpha: 0.72))
        : (selected ? ShareColors.accent : ShareColors.textSecondary);
    final iconWidget = _badgedWidget(iconBuilder(selected, color), badge);
    return Expanded(
      child: Tooltip(
        message: label,
        child: Semantics(
          label: label,
          selected: selected,
          button: true,
          child: InkWell(
            onTap: () => _handleTabTap(index),
            child: Center(child: iconWidget),
          ),
        ),
      ),
    );
  }

  Widget _badgedWidget(Widget icon, String? badge) {
    if (badge == null) return icon;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        icon,
        Positioned(top: -4, right: -9, child: _badge(badge)),
      ],
    );
  }

  Widget _badge(String text) {
    return Container(
      height: 14,
      constraints: const BoxConstraints(minWidth: 14),
      padding: const EdgeInsets.symmetric(horizontal: 4),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: ShareColors.accent,
        borderRadius: BorderRadius.circular(7),
      ),
      child: Text(
        text,
        style: const TextStyle(fontSize: 9.5, color: Colors.white, height: 1.05),
      ),
    );
  }
}

class _KeepAliveTabPage extends StatefulWidget {
  final bool active;
  final Widget child;

  const _KeepAliveTabPage({
    super.key,
    required this.active,
    required this.child,
  });

  @override
  State<_KeepAliveTabPage> createState() => _KeepAliveTabPageState();
}

class _KeepAliveTabPageState extends State<_KeepAliveTabPage>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final effectiveActive =
        widget.active && LiquidGlassActiveScope.isActiveOf(context);
    return LiquidGlassActiveScope(
      active: effectiveActive,
      child: TickerMode(
        enabled: widget.active,
        child: RepaintBoundary(child: widget.child),
      ),
    );
  }
}

class _TimelinePulseIcon extends StatelessWidget {
  final Color color;
  final bool selected;
  final Size size;

  const _TimelinePulseIcon({
    required this.color,
    required this.selected,
    this.size = const Size(22, 18),
  });

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: size,
      painter: _TimelinePulsePainter(color: color, selected: selected),
    );
  }
}

class _TimelinePulsePainter extends CustomPainter {
  final Color color;
  final bool selected;

  const _TimelinePulsePainter({required this.color, required this.selected});

  @override
  void paint(Canvas canvas, Size size) {
    final points = [
      Offset(size.width * 0.10, size.height * 0.76),
      Offset(size.width * 0.36, size.height * 0.32),
      Offset(size.width * 0.62, size.height * 0.64),
      Offset(size.width * 0.90, size.height * 0.20),
    ];
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = selected ? 2.2 : 1.7
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final path = Path()..moveTo(points[0].dx, points[0].dy);
    for (final p in points.skip(1)) {
      path.lineTo(p.dx, p.dy);
    }
    canvas.drawPath(path, stroke);

    final fill = Paint()
      ..color = color
      ..style = PaintingStyle.fill;
    final radius = selected ? 2.0 : 1.5;
    canvas.drawCircle(points.first, radius, fill);
    canvas.drawCircle(points.last, radius, fill);
  }

  @override
  bool shouldRepaint(_TimelinePulsePainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.selected != selected;
}

/// Hosts the bottom navigation bar in a pure GPU [SlideTransition] layer so
/// hiding/showing it on scroll never triggers [Scaffold] relayout or [MediaQuery]
/// invalidation inside the scrollable feed.
class _AnimatedBottomNavHost extends StatefulWidget {
  final AnimationController controller;
  final Animation<Offset> slide;
  final Widget child;
  final bool keepAliveWhenDismissed;

  const _AnimatedBottomNavHost({
    required this.controller,
    required this.slide,
    required this.child,
    this.keepAliveWhenDismissed = false,
  });

  @override
  State<_AnimatedBottomNavHost> createState() => _AnimatedBottomNavHostState();
}

class _AnimatedBottomNavHostState extends State<_AnimatedBottomNavHost> {
  late bool _dismissed = widget.controller.isDismissed;
  late bool _ignoring = widget.controller.isDismissed ||
      widget.controller.status == AnimationStatus.reverse;

  @override
  void initState() {
    super.initState();
    widget.controller.addStatusListener(_onStatus);
  }

  @override
  void didUpdateWidget(_AnimatedBottomNavHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeStatusListener(_onStatus);
      widget.controller.addStatusListener(_onStatus);
    }
    _syncFlags();
  }

  @override
  void dispose() {
    widget.controller.removeStatusListener(_onStatus);
    super.dispose();
  }

  void _syncFlags() {
    _dismissed = widget.controller.isDismissed;
    _ignoring = widget.controller.isDismissed ||
        widget.controller.status == AnimationStatus.reverse;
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
