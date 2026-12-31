import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/api.dart';
import '../../core/models.dart';
import '../../core/settings.dart';
import '../app_theme.dart';
import '../common/segment_actions.dart';
import '../common/share_actions.dart';
import '../media/gallery_page.dart';
import '../widgets/liquid_glass.dart';
import '../widgets/pic_grid.dart';
import '../widgets/weibo_rich_text.dart';

/// 微博编辑历史 —— 兼容 Web `/ajax/statuses/editHistory` 与 Mobile `/2/cardlist`。
///
/// 原版从「已编辑」标签、详情菜单或卡片「编辑历史」进入，按版本倒序列出
/// 每一次修改的正文、配图与编辑时间。
class EditHistoryPage extends ConsumerStatefulWidget {
  final Status status;

  /// Optional test hook for loading revision pages without hitting network/FFI.
  final Future<Paged<Status>> Function(int page)? loader;

  const EditHistoryPage({super.key, required this.status, this.loader});

  @override
  ConsumerState<EditHistoryPage> createState() => _EditHistoryPageState();
}

class _EditHistoryPageState extends ConsumerState<EditHistoryPage> {
  final List<Status> _items = [];
  final Set<String> _seenRevisions = <String>{};
  final ScrollController _scroll = ScrollController();

  bool _loading = true;
  bool _loadingMore = false;
  bool _hasMore = false;
  int _page = 1;
  String? _error;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    _load(reset: true);
  }

  @override
  void dispose() {
    _scroll.removeListener(_onScroll);
    _scroll.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (_scroll.hasClients &&
        _scroll.position.pixels > _scroll.position.maxScrollExtent - 320) {
      _loadMore();
    }
  }

  static String _revisionKey(Status s) =>
      '${s.id}|${s.editAt}|${s.createdAt}|${s.textRaw}|${s.pics.length}';

  Future<void> _load({bool reset = false}) async {
    if (reset) {
      setState(() {
        _loading = true;
        _loadingMore = false;
        _error = null;
        _page = 1;
        _hasMore = false;
      });
    }
    final targetPage = reset ? 1 : _page + 1;
    try {
      final res = widget.loader != null
          ? await widget.loader!(targetPage)
          : await WeiboApi.instance.editHistoryForStatus(
              widget.status,
              page: targetPage,
            );
      if (!mounted) return;
      setState(() {
        if (reset) {
          _items.clear();
          _seenRevisions.clear();
        }
        var added = 0;
        for (final rev in res.items) {
          if (_seenRevisions.add(_revisionKey(rev))) {
            _items.add(rev);
            added++;
          }
        }
        _page = targetPage;
        _hasMore = res.hasMore && added > 0;
        _loading = false;
        _loadingMore = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadingMore = false;
        if (_items.isEmpty) {
          _error = _humanize(e);
        } else {
          _hasMore = false;
        }
      });
    }
  }

  Future<void> _loadMore() async {
    if (_loading || _loadingMore || !_hasMore) return;
    setState(() => _loadingMore = true);
    await _load(reset: false);
  }

  @override
  Widget build(BuildContext context) {
    final useGlass = ref.watch(settingsProvider.select((s) => s.useLiquidGlass));
    return ShareGlassScaffold(
      useGlass: useGlass,
      titleText: '编辑历史',
      classicAppBar: AppBar(title: const Text('编辑历史')),
      body: _buildBody(),
    );
  }

  Widget _buildBody() {
    if (_loading) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 40),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.history_toggle_off, size: 40, color: ShareColors.textHint),
              const SizedBox(height: 12),
              Text(
                _error!,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, color: ShareColors.textSecondary),
              ),
              const SizedBox(height: 16),
              OutlinedButton(
                onPressed: () => _load(reset: true),
                child: const Text('重试'),
              ),
            ],
          ),
        ),
      );
    }
    if (_items.isEmpty) {
      return Center(
        child: Text(
          '这条微博没有编辑记录',
          style: TextStyle(fontSize: 13, color: ShareColors.textSecondary),
        ),
      );
    }

    final settings = ref.watch(settingsProvider);
    final gridWidth = math.max(120.0, MediaQuery.sizeOf(context).width - 32);

    return RefreshIndicator(
      onRefresh: () => _load(reset: true),
      child: ListView.separated(
        controller: _scroll,
        physics: const AlwaysScrollableScrollPhysics(),
        itemCount: _items.length + (_loadingMore ? 1 : 0),
        separatorBuilder: (_, _) => Divider(
          height: 8,
          thickness: 8,
          color: ShareColors.pageBg,
        ),
        itemBuilder: (context, index) {
          if (index >= _items.length) {
            return const Padding(
              padding: EdgeInsets.symmetric(vertical: 16),
              child: Center(
                child: SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            );
          }

          final item = _items[index];
          final version = _items.length - index;
          final badgeLabel = (index == 0 && _items.length > 1)
              ? '当前版本'
              : (index == _items.length - 1 && !_hasMore && _items.length > 1)
                  ? '最初版本'
                  : '第 $version 版';
          final timeRaw = item.editAt.isNotEmpty ? item.editAt : item.createdAt;
          final metaParts = <String>[
            if (timeRaw.isNotEmpty) formatWeiboTime(timeRaw),
            if (item.cleanSource.isNotEmpty) '来自 ${item.cleanSource}',
          ].join('  ');

          return Container(
            color: ShareColors.cardBg,
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: ShareColors.accent.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(3),
                      ),
                      child: Text(
                        badgeLabel,
                        style: TextStyle(fontSize: 11, color: ShareColors.accent),
                      ),
                    ),
                    if (metaParts.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          metaParts,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.5,
                            color: ShareColors.textSecondary,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                if (item.textHtml.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  WeiboRichText(
                    html: item.textHtml,
                    fontSize: settings.fontSize,
                    height: settings.lineSpacing,
                    color: ShareColors.textPrimary,
                    linkColor: ShareColors.link,
                    onTapSegment: (segment) => openRichSegment(
                      context,
                      segment,
                      settings: settings,
                      resolveLinkPics: (href, text) =>
                          item.resolveLinkPics(href, linkText: text),
                    ),
                  ),
                ],
                if (item.pics.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  PicGrid(
                    pics: item.pics,
                    totalCount: item.totalPicCount,
                    expandAll: true,
                    maxWidth: gridWidth,
                    onTap: (i) => GalleryPage.open(
                      context,
                      pics: item.pics,
                      initialIndex: i,
                    ),
                    onLongPress: (i) => ShareActions.showPicLongPressMenu(
                      context,
                      item.pics,
                      i,
                      deduplicateName: settings.samePhotoName,
                      settings: settings,
                      onViewOriginal: () => GalleryPage.open(
                        context,
                        pics: item.pics,
                        initialIndex: i,
                      ),
                    ),
                  ),
                ],
                if (item.retweeted != null &&
                    (item.retweeted!.textHtml.isNotEmpty ||
                        item.retweeted!.pics.isNotEmpty)) ...[
                  const SizedBox(height: 8),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: ShareColors.repostBg,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: WeiboRichText(
                      html: (item.retweeted!.user?.displayName.isNotEmpty ?? false)
                          ? '@${item.retweeted!.user!.displayName} ${item.retweeted!.textHtml}'
                          : item.retweeted!.textHtml,
                      fontSize: (settings.fontSize - 1).clamp(12, 22).toDouble(),
                      height: settings.lineSpacing,
                      color: ShareColors.textPrimary,
                      linkColor: ShareColors.link,
                      onTapSegment: (segment) => openRichSegment(
                        context,
                        segment,
                        settings: settings,
                        resolveLinkPics: (href, text) =>
                            item.retweeted!.resolveLinkPics(href, linkText: text),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          );
        },
      ),
    );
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
