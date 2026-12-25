import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../../core/emotions.dart';
import '../../core/image_disk_cache.dart';
import '../../core/models.dart';
import '../../core/offline_emoticons.dart';
import '../app_theme.dart';

/// Renders Weibo rich text: plain text + offline/online emoticon images + tappable
/// #topics#, @mentions, and links.
///
/// Prioritizes Share's offline bundled emoticons (`kShareEmoticonAssets`) and
/// falls back to runtime [EmoticonRegistry] URLs so modern emojis like `[淡淡的]`
/// render seamlessly while keeping plain-text taps unobstructed.
class WeiboRichText extends StatefulWidget {
  final String html;
  final double fontSize;
  final int? maxLines;
  final Color color;
  final Color linkColor;
  final FontWeight? fontWeight;
  final double height;
  final void Function(RichSegment segment)? onTapSegment;

  const WeiboRichText({
    super.key,
    required this.html,
    this.fontSize = 16,
    this.maxLines,
    this.color = const Color(0xFF1A1A1A),
    this.linkColor = const Color(0xFF507DAF),
    this.fontWeight,
    this.height = 1.45,
    this.onTapSegment,
  });

  @override
  State<WeiboRichText> createState() => _WeiboRichTextState();
}

class _WeiboRichTextState extends State<WeiboRichText> {
  final List<TapGestureRecognizer> _recognizers = <TapGestureRecognizer>[];
  List<InlineSpan>? _cachedSpans;
  bool _listeningEmotions = false;
  int _builtEmoticonVersion = -1;
  FontWeight? _builtFontWeight;

  bool get _mightNeedEmotions =>
      widget.html.contains('[') || widget.html.contains('<img');

  void _syncEmotionListener() {
    final shouldListen = _mightNeedEmotions;
    if (shouldListen == _listeningEmotions) return;
    _listeningEmotions = shouldListen;
    if (shouldListen) {
      EmoticonRegistry.instance.version.addListener(_onEmotionsUpdated);
    } else {
      EmoticonRegistry.instance.version.removeListener(_onEmotionsUpdated);
    }
  }

  @override
  void initState() {
    super.initState();
    _syncEmotionListener();
  }

  @override
  void didUpdateWidget(covariant WeiboRichText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.html != widget.html) {
      _syncEmotionListener();
    }
    if (oldWidget.html != widget.html ||
        oldWidget.fontSize != widget.fontSize ||
        oldWidget.color != widget.color ||
        oldWidget.linkColor != widget.linkColor ||
        oldWidget.fontWeight != widget.fontWeight ||
        oldWidget.height != widget.height ||
        (oldWidget.onTapSegment == null) != (widget.onTapSegment == null)) {
      _cachedSpans = null;
    }
  }

  @override
  void dispose() {
    if (_listeningEmotions) {
      EmoticonRegistry.instance.version.removeListener(_onEmotionsUpdated);
    }
    _disposeRecognizers();
    super.dispose();
  }

  void _onEmotionsUpdated() {
    if (!mounted) return;
    setState(() {
      _cachedSpans = null;
    });
  }

  void _disposeRecognizers() {
    for (final r in _recognizers) {
      r.dispose();
    }
    _recognizers.clear();
  }

  List<InlineSpan> _buildSpans(FontWeight effectiveWeight) {
    final version = EmoticonRegistry.instance.version.value;
    final cached = _cachedSpans;
    if (cached != null &&
        _builtEmoticonVersion == version &&
        _builtFontWeight == effectiveWeight) {
      return cached;
    }
    _builtEmoticonVersion = version;
    _builtFontWeight = effectiveWeight;
    _disposeRecognizers();
    final segments = RichTextParser.parse(widget.html);
    final emojiSize = widget.fontSize * 1.24;
    final onlineCacheWidth = (emojiSize * 3).round();

    final spans = <InlineSpan>[];
    for (final seg in segments) {
      if (seg.kind == RichKind.emoji) {
        final assetPath = seg.assetPath ??
            kShareEmoticonAssets[seg.text] ??
            kShareEmoticonAssets['[${seg.text}]'];
        final onlineUrl = seg.imageUrl ?? EmoticonRegistry.instance.urlFor(seg.text);
        if (assetPath != null) {
          spans.add(WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 1),
              child: Image.asset(
                assetPath,
                width: emojiSize,
                height: emojiSize,
                fit: BoxFit.contain,
                gaplessPlayback: true,
                errorBuilder: (_, _, _) => Text(
                  seg.text,
                  style: TextStyle(
                    fontSize: widget.fontSize,
                    color: widget.color,
                    fontWeight: effectiveWeight,
                  ),
                ),
              ),
            ),
          ));
          continue;
        } else if (onlineUrl != null && onlineUrl.isNotEmpty) {
          spans.add(WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 1),
              child: shareNetworkImage(
                onlineUrl,
                cacheWidth: onlineCacheWidth,
                width: emojiSize,
                height: emojiSize,
                fit: BoxFit.contain,
                gaplessPlayback: true,
                errorBuilder: (_, _, _) => Text(
                  seg.text,
                  style: TextStyle(
                    fontSize: widget.fontSize,
                    color: widget.color,
                    fontWeight: effectiveWeight,
                  ),
                ),
              ),
            ),
          ));
          continue;
        }
      }

      // Only attach TapGestureRecognizer on genuine links (@mention, #topic#, URL);
      // leaving plain text without a recognizer lets card/status taps pass through cleanly.
      final isLink = seg.kind == RichKind.mention ||
          seg.kind == RichKind.topic ||
          seg.kind == RichKind.link;
      TapGestureRecognizer? recognizer;
      if (isLink && widget.onTapSegment != null) {
        recognizer = TapGestureRecognizer()..onTap = () => widget.onTapSegment!(seg);
        _recognizers.add(recognizer);
      }

      spans.add(TextSpan(
        text: seg.text,
        style: TextStyle(
          fontSize: widget.fontSize,
          height: widget.height,
          color: isLink ? widget.linkColor : widget.color,
          fontWeight: effectiveWeight,
        ),
        recognizer: recognizer,
      ));
    }
    _cachedSpans = spans;
    return spans;
  }

  @override
  Widget build(BuildContext context) {
    final effectiveWeight = widget.fontWeight ??
        Theme.of(context).extension<ShareTypography>()?.bodyFontWeight ??
        FontWeight.w400;
    final spans = _buildSpans(effectiveWeight);
    return Text.rich(
      TextSpan(children: spans),
      maxLines: widget.maxLines,
      overflow: widget.maxLines == null ? TextOverflow.clip : TextOverflow.ellipsis,
    );
  }
}
