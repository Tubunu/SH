import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/api.dart';
import '../../core/image_disk_cache.dart';
import '../../core/models.dart';
import '../app_theme.dart';
import '../common/segment_actions.dart';
import '../media/gallery_page.dart';
import 'pic_grid.dart';

/// Interactive Share-style Weibo poll card (`vote_type == 0/1/4/5`), supporting
/// unvoted single-choice, unvoted multi-choice with submit bar, voted/ended
/// percentage progress bars, image grid polls, and timeline truncation.
class VoteCard extends StatefulWidget {
  final VoteInfo vote;
  final double maxWidth;
  final bool expanded;
  final bool inRetweet;
  final Future<VoteInfo?> Function(List<String> itemIds, {bool cancel})?
      onSubmitVote;
  final ValueChanged<VoteInfo>? onVoteChanged;

  const VoteCard({
    super.key,
    required this.vote,
    required this.maxWidth,
    this.expanded = false,
    this.inRetweet = false,
    this.onSubmitVote,
    this.onVoteChanged,
  });

  @override
  State<VoteCard> createState() => _VoteCardState();
}

class _VoteCardState extends State<VoteCard> {
  static const int _collapsedOptionLimit = 5;

  late VoteInfo _vote;
  late bool _expanded;
  final Set<String> _draftSelected = <String>{};
  bool _submitting = false;

  @override
  void initState() {
    super.initState();
    _vote = widget.vote;
    _expanded = widget.expanded;
  }

  @override
  void didUpdateWidget(covariant VoteCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.vote != oldWidget.vote) {
      final keepLocalVoted = _vote.id == widget.vote.id &&
          _vote.parted &&
          !widget.vote.parted;
      if (!keepLocalVoted) {
        _vote = widget.vote;
        _draftSelected.clear();
      }
    }
    if (widget.expanded && !_expanded) {
      _expanded = true;
    }
  }

  void _toast(String msg) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 2)),
    );
  }

  Future<void> _submitVote(List<String> itemIds, {bool cancel = false}) async {
    if (_submitting || _vote.id.isEmpty) return;
    setState(() => _submitting = true);
    try {
      final updated = widget.onSubmitVote != null
          ? await widget.onSubmitVote!(itemIds, cancel: cancel)
          : await WeiboApi.instance.voteStatus(
              _vote.id,
              itemIds,
              ext: _vote.ext.isNotEmpty ? _vote.ext : '4',
              cancel: cancel,
              fallbackTitle: _vote.title,
            );
      if (!mounted) return;
      setState(() {
        _submitting = false;
        if (updated != null) {
          _vote = updated;
        }
        _draftSelected.clear();
      });
      if (updated != null) {
        widget.onVoteChanged?.call(updated);
      }
      _toast(cancel ? '已撤回投票' : '投票成功');
    } catch (e) {
      if (!mounted) return;
      setState(() => _submitting = false);
      _toast('$e'.replaceFirst('Exception: ', '').replaceFirst('StateError: ', ''));
    }
  }

  Future<void> _handleOptionTap(VoteOption option) async {
    if (_submitting) return;
    if (_vote.isEnded) {
      if (_vote.targetUrl.isNotEmpty) {
        openRichSegment(
          context,
          RichSegment(RichKind.link, '查看投票详情', href: _vote.targetUrl),
        );
      }
      return;
    }
    if (_vote.parted) {
      final confirm = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('是否撤回投票？'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('撤回'),
            ),
          ],
        ),
      );
      if (confirm == true && mounted) {
        await _submitVote(const [], cancel: true);
      }
      return;
    }
    if (option.id.isEmpty) return;
    if (!_vote.isMultiSelect) {
      await _submitVote([option.id]);
      return;
    }
    setState(() {
      if (_draftSelected.contains(option.id)) {
        _draftSelected.remove(option.id);
      } else if (_draftSelected.length >= _vote.maximum) {
        _toast('最多可选 ${_vote.maximum} 项');
      } else {
        _draftSelected.add(option.id);
      }
    });
  }

  void _openCreatorProfile() {
    if (_vote.userId.isNotEmpty) {
      openUserProfile(
        context,
        User(id: _vote.userId, name: _vote.userNick, avatar: ''),
      );
      return;
    }
    if (_vote.userNick.isNotEmpty) {
      openRichSegment(
        context,
        RichSegment(RichKind.mention, '@${_vote.userNick}'),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final containerBg =
        widget.inRetweet ? ShareColors.cardBg : ShareColors.repostBg;
    final optionBg =
        widget.inRetweet ? ShareColors.repostBg : ShareColors.cardBg;

    if (_vote.options.isEmpty) {
      return _buildFallbackLinkCard(containerBg);
    }

    final isImageVote = _vote.voteType == 1 &&
        _vote.options.any((o) => (o.pic ?? '').trim().isNotEmpty);
    final limit = isImageVote ? 6 : _collapsedOptionLimit;
    final canCollapse = !_expanded && _vote.options.length > limit;
    final visibleOptions =
        canCollapse ? _vote.options.take(limit).toList() : _vote.options;

    final rawTitle = _vote.displayTitle.trim();
    final showTitle = rawTitle.isNotEmpty && rawTitle != '#';

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: containerBg,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: ShareColors.divider.withValues(alpha: 0.9),
          width: 0.6,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.poll_outlined,
                size: 14,
                color: ShareColors.link,
              ),
              const SizedBox(width: 5),
              Expanded(
                child: Text(
                  showTitle ? rawTitle : '微博投票',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: showTitle ? FontWeight.w600 : FontWeight.w500,
                    color: showTitle
                        ? ShareColors.textPrimary
                        : ShareColors.textSecondary,
                  ),
                ),
              ),
              if (_submitting)
                SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                    strokeWidth: 1.8,
                    color: ShareColors.accent,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          if (isImageVote)
            _buildImageVoteGrid(visibleOptions, optionBg)
          else
            _buildTextVoteList(visibleOptions, optionBg),
          if (canCollapse) ...[
            const SizedBox(height: 7),
            _buildExpandButton(optionBg),
          ],
          if (!_vote.showResults &&
              _vote.isMultiSelect &&
              _draftSelected.isNotEmpty) ...[
            const SizedBox(height: 8),
            _buildMultiSubmitButton(),
          ],
          const SizedBox(height: 8),
          _buildFooter(),
        ],
      ),
    );
  }

  Widget _buildFallbackLinkCard(Color containerBg) {
    final title =
        _vote.displayTitle.isNotEmpty && _vote.displayTitle != '#'
            ? _vote.displayTitle
            : '微博投票';
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: _vote.targetUrl.isNotEmpty
          ? () => openRichSegment(
                context,
                RichSegment(RichKind.link, title, href: _vote.targetUrl),
              )
          : null,
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: containerBg,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: ShareColors.divider.withValues(alpha: 0.9),
            width: 0.6,
          ),
        ),
        child: Row(
          children: [
            Icon(Icons.poll_outlined, size: 18, color: ShareColors.link),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w500,
                      color: ShareColors.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '${_vote.formattedParticipants} · ${_vote.remainingTextAt()}',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: ShareColors.textHint,
                    ),
                  ),
                ],
              ),
            ),
            Icon(
              Icons.chevron_right_rounded,
              size: 18,
              color: ShareColors.textHint,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTextVoteList(List<VoteOption> options, Color optionBg) {
    final showResults = _vote.showResults;
    return Column(
      children: [
        for (var i = 0; i < options.length; i++) ...[
          if (i > 0) const SizedBox(height: 7),
          _buildTextVoteRow(options[i], showResults, optionBg),
        ],
      ],
    );
  }

  Widget _buildTextVoteRow(
    VoteOption option,
    bool showResults,
    Color optionBg,
  ) {
    final isSelected =
        showResults ? option.selected : _draftSelected.contains(option.id);
    final borderColor = isSelected
        ? ShareColors.accent
        : ShareColors.divider.withValues(alpha: 0.95);
    final fillColor = isSelected
        ? ShareColors.accent.withValues(alpha: 0.16)
        : ShareColors.divider.withValues(alpha: 0.55);

    final innerBox = Container(
      constraints: const BoxConstraints(minHeight: 38),
      decoration: BoxDecoration(
        color: !showResults && isSelected
            ? ShareColors.accent.withValues(alpha: 0.10)
            : optionBg,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: borderColor,
          width: isSelected ? 1.1 : 0.7,
        ),
      ),
      child: Stack(
            children: [
              if (showResults && option.partRatio > 0)
                Positioned.fill(
                  child: FractionallySizedBox(
                    alignment: Alignment.centerLeft,
                    widthFactor: option.partRatio.clamp(0.0, 1.0),
                    child: DecoratedBox(
                      decoration: BoxDecoration(color: fillColor),
                    ),
                  ),
                ),
              Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                child: showResults
                    ? Row(
                        children: [
                          if (option.avatarList.isNotEmpty) ...[
                            _buildAvatarStrip(option.avatarList),
                            const SizedBox(width: 6),
                          ],
                          Expanded(
                            child: Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    option.content,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      fontWeight: isSelected
                                          ? FontWeight.w600
                                          : FontWeight.w400,
                                      color: isSelected
                                          ? ShareColors.textPrimary
                                          : ShareColors.textSecondary,
                                    ),
                                  ),
                                ),
                                if (isSelected) ...[
                                  const SizedBox(width: 4),
                                  Icon(
                                    Icons.check_circle_rounded,
                                    size: 14,
                                    color: ShareColors.accent,
                                  ),
                                ],
                              ],
                            ),
                          ),
                          const SizedBox(width: 10),
                          Text(
                            option.partNumText,
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: isSelected
                                  ? FontWeight.w600
                                  : FontWeight.w500,
                              color: isSelected
                                  ? ShareColors.accent
                                  : ShareColors.textSecondary,
                            ),
                          ),
                        ],
                      )
                    : Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          if (option.avatarList.isNotEmpty) ...[
                            _buildAvatarStrip(option.avatarList),
                            const SizedBox(width: 6),
                          ],
                          Flexible(
                            child: Text(
                              option.content,
                              textAlign: TextAlign.center,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: isSelected
                                    ? FontWeight.w600
                                    : FontWeight.w500,
                                color: isSelected
                                    ? ShareColors.accent
                                    : ShareColors.link,
                              ),
                            ),
                          ),
                          if (_vote.isMultiSelect && isSelected) ...[
                            const SizedBox(width: 6),
                            Icon(
                              Icons.check_rounded,
                              size: 15,
                              color: ShareColors.accent,
                            ),
                          ],
                        ],
                      ),
              ),
            ],
          ),
        );
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => _handleOptionTap(option),
      child: showResults
          ? ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: innerBox,
            )
          : innerBox,
    );
  }

  Widget _buildImageVoteGrid(List<VoteOption> options, Color optionBg) {
    final cols = options.length <= 2 ? 2 : 3;
    const spacing = 8.0;
    final innerWidth = math.max(120.0, widget.maxWidth - 24);
    final tileWidth = (innerWidth - spacing * (cols - 1)) / cols;
    final showResults = _vote.showResults;

    return Wrap(
      spacing: spacing,
      runSpacing: spacing,
      children: [
        for (var i = 0; i < options.length; i++)
          _buildImageVoteTile(
            options,
            i,
            tileWidth,
            showResults,
            optionBg,
          ),
      ],
    );
  }

  Widget _buildImageVoteTile(
    List<VoteOption> allOptions,
    int index,
    double width,
    bool showResults,
    Color optionBg,
  ) {
    final option = allOptions[index];
    final isSelected =
        showResults ? option.selected : _draftSelected.contains(option.id);
    final picUrl = (option.pic ?? '').trim();

    return SizedBox(
      width: width,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: optionBg,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: isSelected
                ? ShareColors.accent
                : ShareColors.divider.withValues(alpha: 0.9),
            width: isSelected ? 1.2 : 0.7,
          ),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              GestureDetector(
                onTap: picUrl.isEmpty
                    ? () => _handleOptionTap(option)
                    : () {
                        final galleryPics = allOptions
                            .where((o) => (o.pic ?? '').isNotEmpty)
                            .map((o) => Pic(url: o.pic!, large: o.pic!, pid: o.pid))
                            .toList();
                        final tappedPicIdx = galleryPics
                            .indexWhere((p) => p.url == picUrl);
                        GalleryPage.open(
                          context,
                          pics: galleryPics,
                          initialIndex: tappedPicIdx < 0 ? 0 : tappedPicIdx,
                        );
                      },
                child: AspectRatio(
                  aspectRatio: 188 / 250,
                  child: picUrl.isEmpty
                      ? ColoredBox(color: ShareColors.placeholder)
                      : shareNetworkImage(
                          PicGrid.thumbUrl(picUrl, width: 360),
                          cacheWidth: 360,
                          headers: PicGrid.imageHttpHeaders,
                          fit: BoxFit.cover,
                          errorBuilder: (_, _, _) =>
                              ColoredBox(color: ShareColors.placeholder),
                        ),
                ),
              ),
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => _handleOptionTap(option),
                child: Stack(
                  children: [
                    if (showResults && option.partRatio > 0)
                      Positioned.fill(
                        child: FractionallySizedBox(
                          alignment: Alignment.centerLeft,
                          widthFactor: option.partRatio.clamp(0.0, 1.0),
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: isSelected
                                  ? ShareColors.accent.withValues(alpha: 0.18)
                                  : ShareColors.divider.withValues(alpha: 0.55),
                            ),
                          ),
                        ),
                      ),
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 7,
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              option.content,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: isSelected
                                    ? FontWeight.w600
                                    : FontWeight.w500,
                                color: isSelected
                                    ? ShareColors.accent
                                    : ShareColors.textPrimary,
                              ),
                            ),
                          ),
                          const SizedBox(width: 4),
                          if (showResults)
                            Text(
                              option.partNumText,
                              style: TextStyle(
                                fontSize: 11,
                                color: isSelected
                                    ? ShareColors.accent
                                    : ShareColors.textSecondary,
                              ),
                            )
                          else
                            Icon(
                              isSelected
                                  ? Icons.check_circle_rounded
                                  : (_vote.isMultiSelect
                                      ? Icons.check_box_outline_blank_rounded
                                      : Icons.radio_button_unchecked_rounded),
                              size: 14,
                              color: isSelected
                                  ? ShareColors.accent
                                  : ShareColors.textHint,
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildAvatarStrip(List<String> urls) {
    final shown = urls.take(3).toList();
    return SizedBox(
      width: shown.length * 14.0 + 6,
      height: 20,
      child: Stack(
        children: [
          for (var i = 0; i < shown.length; i++)
            Positioned(
              left: i * 12.0,
              child: CircleAvatar(
                radius: 9,
                backgroundColor: ShareColors.cardBg,
                backgroundImage:
                    shareNetworkImageProvider(shown[i], cacheWidth: 64),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildExpandButton(Color optionBg) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => setState(() => _expanded = true),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(vertical: 8),
        decoration: BoxDecoration(
          color: optionBg,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: ShareColors.divider.withValues(alpha: 0.9),
            width: 0.7,
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(
              '展开全部选项 (${_vote.options.length})',
              style: TextStyle(
                fontSize: 12.5,
                color: ShareColors.link,
                fontWeight: FontWeight.w500,
              ),
            ),
            const SizedBox(width: 2),
            Icon(
              Icons.keyboard_arrow_down_rounded,
              size: 16,
              color: ShareColors.link,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMultiSubmitButton() {
    final count = _draftSelected.length;
    final canSubmit =
        !_submitting && count >= _vote.minimum && count <= _vote.maximum;
    final label = count < _vote.minimum
        ? '至少选择 ${_vote.minimum} 项 ($count/${_vote.minimum})'
        : '提交投票 ($count/${_vote.maximum})';
    return SizedBox(
      width: double.infinity,
      child: FilledButton(
        onPressed: canSubmit ? () => _submitVote(_draftSelected.toList()) : null,
        style: FilledButton.styleFrom(
          backgroundColor: ShareColors.accent,
          foregroundColor: Colors.white,
          padding: const EdgeInsets.symmetric(vertical: 10),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(6),
          ),
        ),
        child: Text(
          label,
          style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
        ),
      ),
    );
  }

  Widget _buildFooter() {
    final rule = _vote.selectionRuleText;
    final statusStr = _vote.remainingTextAt();
    final infoText = [
      _vote.formattedParticipants,
      if (statusStr.isNotEmpty) statusStr,
      if (rule.isNotEmpty) rule,
    ].join(' · ');

    return Row(
      children: [
        Expanded(
          child: Text(
            infoText,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11.5,
              color: ShareColors.textHint,
            ),
          ),
        ),
        if (_vote.userNick.isNotEmpty) ...[
          const SizedBox(width: 8),
          GestureDetector(
            onTap: _openCreatorProfile,
            child: RichText(
              text: TextSpan(
                style: TextStyle(fontSize: 11.5, color: ShareColors.textHint),
                children: [
                  TextSpan(
                    text: '@${_vote.userNick}',
                    style: TextStyle(color: ShareColors.link),
                  ),
                  const TextSpan(text: ' 创建'),
                ],
              ),
            ),
          ),
        ],
      ],
    );
  }
}
