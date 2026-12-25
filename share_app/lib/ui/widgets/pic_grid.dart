import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/image_disk_cache.dart';
import '../../core/models.dart';
import '../../core/network_status.dart';
import '../../core/scroll_idle_controller.dart';
import '../../core/settings.dart';
import '../app_theme.dart';
import '../common/share_actions.dart';
import '../media/gallery_page.dart';

/// 混排九宫格中的视频格子信息。
class PicGridVideo {
  final String? coverUrl;
  final int durationSeconds;
  final VoidCallback? onTap;

  const PicGridVideo({
    this.coverUrl,
    this.durationSeconds = 0,
    this.onTap,
  });
}

class _GridEntry {
  final Pic? pic;
  final int? picIndex;
  final PicGridVideo? video;

  const _GridEntry.pic(this.pic, this.picIndex) : video = null;
  const _GridEntry.video(this.video)
      : pic = null,
        picIndex = null;
}

/// Weibo image (and mixed image + video) grid.
///
/// Mirrors Share/Weibo `GridGalleryView` rules:
/// * 1 image  -> single, max width 72%, aspect ratio clamped to 0.6 .. 1.9
/// * 2 items  -> 2 columns (2x1), ~72% width
/// * 4 items  -> 2 x 2 square grid, ~72% width
/// * 3 / 5..9 -> 3 columns full-width square grid (including mixed video tile)
///
/// Honours 无图模式: a tappable placeholder is shown until the reader asks for
/// the images.
class PicGrid extends ConsumerStatefulWidget {
  final List<Pic> pics;
  final PicGridVideo? video;
  final int? videoIndex;
  final int? totalCount;
  final bool expandAll;
  final void Function(int index)? onTap;
  final void Function(int index)? onLongPress;
  final double maxWidth;

  static const Map<String, String> imageHttpHeaders = {
    'Referer': 'https://weibo.com/',
    'User-Agent':
        'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Mobile Safari/537.36',
  };

  /// Normalizes a Weibo CDN picture URL to the cached thumbnail width variant.
  static String thumbUrl(String url, {int width = 360}) =>
      ShareActions.thumbVariantUrl(url, width: width);

  /// Exact `(url, cacheWidth)` tuple cached by `PicGrid`, shared with
  /// `GalleryPage` and its zoom-route proxy so opening an image hits the warm
  /// `ImageCache` synchronously without a black flash frame.
  /// Intentionally omits `cacheHeight` so Flutter preserves the original aspect
  /// ratio instead of non-uniformly squashing long images (`ResizeImagePolicy.exact`).
  static ({String url, int? cacheWidth}) cachedSpecFor(
    String url, {
    required AppSettings settings,
    required bool isWifi,
    required int width,
    bool isGif = false,
    bool isLongImage = false,
  }) {
    final quality = settings.imageQuality;
    String resolvedUrl;
    final int? decodeWidth;
    if (quality == 4 && width >= 720) {
      resolvedUrl = ShareActions.hdUrl(url);
      decodeWidth = 1080;
    } else if (quality == 2) {
      resolvedUrl = PicGrid.thumbUrl(url, width: 360);
      decodeWidth = 240;
    } else if (quality == 3 || (quality == 5 && isWifi)) {
      resolvedUrl = PicGrid.thumbUrl(url, width: width);
      decodeWidth = width;
    } else {
      resolvedUrl = PicGrid.thumbUrl(url, width: 360);
      decodeWidth = width >= 720 ? 540 : 360;
    }
    if (settings.httpDns && resolvedUrl.startsWith('http://')) {
      resolvedUrl = 'https://${resolvedUrl.substring(7)}';
    }
    return (
      url: resolvedUrl,
      cacheWidth: isGif ? null : decodeWidth,
    );
  }

  const PicGrid({
    super.key,
    required this.pics,
    this.video,
    this.videoIndex,
    this.totalCount,
    this.expandAll = false,
    this.onTap,
    this.onLongPress,
    this.maxWidth = double.infinity,
  });

  @override
  ConsumerState<PicGrid> createState() => _PicGridState();
}

class _PicGridState extends ConsumerState<PicGrid> {
  bool _revealed = false;
  final Map<int, BuildContext> _picContexts = {};

  void _registerPicContext(int index, BuildContext ctx) {
    _picContexts[index] = ctx;
  }

  void _unregisterPicContext(int index, BuildContext ctx) {
    if (identical(_picContexts[index], ctx)) {
      _picContexts.remove(index);
    }
  }

  Rect? _rectForPic(int index) {
    BuildContext? ctx = _picContexts[index];
    if ((ctx == null || !ctx.mounted) && !widget.expandAll && index >= 8) {
      ctx = _picContexts[8];
    }
    if (ctx == null || !ctx.mounted) return null;
    final ro = ctx.findRenderObject();
    if (ro is! RenderBox || !ro.attached || !ro.hasSize) return null;
    return ro.localToGlobal(Offset.zero) & ro.size;
  }

  void _handlePicTap(int index) {
    GallerySourceRects.register(widget.pics, _rectForPic);
    widget.onTap?.call(index);
  }

  List<_GridEntry> _buildEntries() {
    final pics = widget.pics;
    final entries = <_GridEntry>[
      for (var i = 0; i < pics.length; i++) _GridEntry.pic(pics[i], i),
    ];
    final video = widget.video;
    if (video != null) {
      final insertAt = (widget.videoIndex ?? pics.length).clamp(0, entries.length);
      entries.insert(insertAt, _GridEntry.video(video));
    }
    return entries;
  }

  @override
  Widget build(BuildContext context) {
    final pics = widget.pics;
    final video = widget.video;
    if (pics.isEmpty && video == null) return const SizedBox.shrink();

    final settings = ref.read(settingsProvider);
    ref.watch(
      settingsProvider.select(
        (s) => (
          loadImageOnMobile: s.loadImageOnMobile,
          imageQuality: s.imageQuality,
          scrollIdleLoadPhoto: s.scrollIdleLoadPhoto,
          autoPlayOption: s.autoPlayOption,
          httpDns: s.httpDns,
          nightShade: s.nightShade,
          themeKey: s.themeKey,
          followSystemDark: s.followSystemDark,
          autoNight: s.autoNight,
          nightFollowSystem: s.nightFollowSystem,
          nightThemeKey: s.nightThemeKey,
          customTheme: s.customTheme,
          nightManualLight: s.prefs['night_manual_light_trigger'],
        ),
      ),
    );
    final loadImages = settings.loadImageOnMobile;
    if (!loadImages && !_revealed) {
      final label = video != null && pics.isNotEmpty
          ? '${pics.length} 张图片 · 1 个视频 · 点击加载'
          : (pics.isNotEmpty ? '${pics.length} 张图片 · 点击加载' : '1 个视频 · 点击加载');
      return GestureDetector(
        onTap: () => setState(() => _revealed = true),
        child: Container(
          width: widget.maxWidth.isFinite ? widget.maxWidth : double.infinity,
          height: (pics.length + (video != null ? 1 : 0)) == 1 ? 120 : 96,
          decoration: BoxDecoration(
            color: ShareColors.repostBg,
            borderRadius: BorderRadius.circular(4),
          ),
          alignment: Alignment.center,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Icons.image_outlined, size: 18, color: ShareColors.textSecondary),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(fontSize: 12.5, color: ShareColors.textSecondary),
              ),
            ],
          ),
        ),
      );
    }

    final entries = _buildEntries();
    if (widget.maxWidth.isFinite) {
      return _buildGridForWidth(widget.maxWidth, entries, settings);
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final effectiveMaxWidth = constraints.hasBoundedWidth
            ? constraints.maxWidth
            : 300.0;
        return _buildGridForWidth(effectiveMaxWidth, entries, settings);
      },
    );
  }

  Widget _buildGridForWidth(
    double effectiveMaxWidth,
    List<_GridEntry> entries,
    AppSettings settings,
  ) {
    if (effectiveMaxWidth <= 0) return const SizedBox.shrink();

    if (entries.length == 1 && entries.first.pic != null) {
      final pic = entries.first.pic!;
      final ratio = pic.aspectRatio.clamp(0.6, 1.9);
      final badge = _badgeLabel(pic);
      final singleWidth =
          (effectiveMaxWidth * 0.72).clamp(120.0, effectiveMaxWidth).toDouble();
      return Align(
        alignment: Alignment.centerLeft,
        child: SizedBox(
          width: singleWidth,
          child: _PicCellContextAnchor(
            index: 0,
            onMount: _registerPicContext,
            onUnmount: _unregisterPicContext,
            child: GestureDetector(
              onTap: () => _handlePicTap(0),
            onLongPress: widget.onLongPress == null
                ? null
                : () {
                    GallerySourceRects.register(widget.pics, _rectForPic);
                    widget.onLongPress!(0);
                  },
            child: ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: AspectRatio(
                aspectRatio: ratio,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    _image(
                      pic.url,
                      settings: settings,
                      fit: BoxFit.cover,
                      width: 720,
                      isGif: pic.isGif,
                      isLongImage: pic.isLongImage,
                    ),
                    if (badge != null) _badgeOverlay(badge),
                  ],
                ),
              ),
            ),
          ),
          ),
        ),
      );
    }

    final video = widget.video;
    final displayCount =
        widget.expandAll ? entries.length : math.min(entries.length, 9);
    final totalEntries = math.max(
      entries.length,
      (widget.totalCount ?? 0) + (video != null ? 1 : 0),
    );
    final overflowCount =
        widget.expandAll ? 0 : math.max(0, totalEntries - 9);
    final isTwoColumn = displayCount == 2 || displayCount == 4;
    final columns = isTwoColumn ? 2 : 3;
    const spacing = 4.5;
    final double totalWidth = isTwoColumn
        ? (effectiveMaxWidth * 0.72)
            .clamp(math.min(effectiveMaxWidth, 160.0), effectiveMaxWidth)
            .toDouble()
        : effectiveMaxWidth;
    final cellSize = (totalWidth - spacing * (columns - 1)) / columns;
    final rows = (displayCount / columns).ceil();

    return Align(
      alignment: Alignment.centerLeft,
      child: SizedBox(
        width: totalWidth,
        child: Column(
          children: List.generate(rows, (row) {
            final children = <Widget>[];
            for (var col = 0; col < columns; col++) {
              if (col > 0) children.add(const SizedBox(width: spacing));
              final cellIndex = row * columns + col;
              if (cellIndex >= displayCount) {
                children.add(
                  Expanded(
                    child: SizedBox(height: cellSize),
                  ),
                );
                continue;
              }
              final entry = entries[cellIndex];
              final showOverflow = overflowCount > 0 && cellIndex == 8;
              children.add(
                Expanded(
                  child: SizedBox(
                    height: cellSize,
                    child: entry.video != null
                        ? _buildVideoCell(
                            entry.video!,
                            settings: settings,
                            overflowCount: showOverflow ? overflowCount : 0,
                          )
                        : _buildPicCell(
                            entry.pic!,
                            picIndex: entry.picIndex!,
                            settings: settings,
                            overflowCount: showOverflow ? overflowCount : 0,
                          ),
                  ),
                ),
              );
            }
            return Padding(
              padding: EdgeInsets.only(bottom: row == rows - 1 ? 0 : spacing),
              child: Row(children: children),
            );
          }),
        ),
      ),
    );
  }

  Widget _buildPicCell(
    Pic pic, {
    required int picIndex,
    required AppSettings settings,
    required int overflowCount,
  }) {
    final badge = _badgeLabel(pic);
    final showOverflow = overflowCount > 0;
    return _PicCellContextAnchor(
      index: picIndex,
      onMount: _registerPicContext,
      onUnmount: _unregisterPicContext,
      child: GestureDetector(
        onTap: () => _handlePicTap(picIndex),
      onLongPress: widget.onLongPress == null
          ? null
          : () {
              GallerySourceRects.register(widget.pics, _rectForPic);
              widget.onLongPress!(picIndex);
            },
      child: ClipRRect(
        borderRadius: BorderRadius.circular(4),
        child: Stack(
          fit: StackFit.expand,
          children: [
            _image(
              pic.url,
              settings: settings,
              fit: BoxFit.cover,
              width: 360,
              isGif: pic.isGif,
              isLongImage: pic.isLongImage,
            ),
            if (badge != null && !showOverflow) _badgeOverlay(badge),
            if (showOverflow) _overflowScrim(overflowCount),
          ],
        ),
      ),
    ),
    );
  }

  Widget _buildVideoCell(
    PicGridVideo video, {
    required AppSettings settings,
    required int overflowCount,
  }) {
    final showOverflow = overflowCount > 0;
    final cover = video.coverUrl;
    return GestureDetector(
      onTap: video.onTap,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(4),
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (cover != null && cover.isNotEmpty)
              _image(cover, settings: settings, fit: BoxFit.cover, width: 360)
            else
              const ColoredBox(color: Color(0xFF1E1E22)),
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.center,
                  end: Alignment.bottomCenter,
                  colors: [Colors.transparent, Color(0x66000000)],
                ),
              ),
            ),
            if (!showOverflow)
              Center(
                child: Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.45),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.play_arrow_rounded,
                    color: Colors.white,
                    size: 22,
                  ),
                ),
              ),
            if (!showOverflow && video.durationSeconds > 0)
              _badgeOverlay(_formatDuration(video.durationSeconds)),
            if (showOverflow) _overflowScrim(overflowCount),
          ],
        ),
      ),
    );
  }

  Widget _overflowScrim(int overflowCount) {
    return Container(
      color: Colors.black54,
      alignment: Alignment.center,
      child: Text(
        '+$overflowCount',
        style: const TextStyle(
          color: Colors.white,
          fontSize: 20,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  static String _formatDuration(int seconds) {
    final m = seconds ~/ 60;
    final s = seconds % 60;
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  static String? _badgeLabel(Pic pic) {
    if (pic.isLivePhoto) return 'Live';
    if (pic.isGif) return 'GIF';
    if (pic.isLongImage) return '长图';
    return null;
  }

  Widget _badgeOverlay(String label) {
    final isLive = label == 'Live';
    return Positioned(
      right: 4,
      bottom: 4,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.62),
          borderRadius: BorderRadius.circular(3),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (isLive) ...[
              const Icon(
                Icons.motion_photos_on_rounded,
                color: Colors.white,
                size: 10,
              ),
              const SizedBox(width: 2.5),
            ],
            Text(
              label,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 9.5,
                fontWeight: FontWeight.w600,
                height: 1.15,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _image(
    String url, {
    required AppSettings settings,
    BoxFit fit = BoxFit.cover,
    int width = 360,
    bool isGif = false,
    bool isLongImage = false,
  }) {
    final isWifi = NetworkStatus.instance.isWifi;
    final spec = PicGrid.cachedSpecFor(
      url,
      settings: settings,
      isWifi: isWifi,
      width: width,
      isGif: isGif,
      isLongImage: isLongImage,
    );
    final resolvedUrl = spec.url;
    final decodeWidth = spec.cacheWidth;
    final staticGifWidth = width >= 720 ? 540 : 360;

    final pauseGif = isGif && !settings.shouldAutoPlayMedia(isWifi: isWifi);
    final dimForNight = ShareColors.isDark && ShareColors.nightShade;

    Widget buildNetImage() {
      if (pauseGif) {
        final img = _StaticGifFrameImage(
          url: resolvedUrl,
          fit: fit,
          decodeWidth: staticGifWidth,
        );
        if (!dimForNight) return img;
        return Stack(
          fit: StackFit.expand,
          children: [
            img,
            const IgnorePointer(child: ColoredBox(color: Color(0x55000000))),
          ],
        );
      }
      return shareNetworkImage(
        resolvedUrl,
        cacheWidth: decodeWidth,
        color: dimForNight ? const Color(0x55000000) : null,
        colorBlendMode: dimForNight ? BlendMode.darken : null,
        headers: PicGrid.imageHttpHeaders,
        fit: fit,
        gaplessPlayback: true,
        frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
          if (wasSynchronouslyLoaded || frame != null) return child;
          return ColoredBox(color: ShareColors.placeholder, child: child);
        },
        errorBuilder: (_, _, _) => ColoredBox(
          color: ShareColors.placeholder,
          child: Icon(Icons.broken_image_outlined, color: ShareColors.textHint, size: 24),
        ),
      );
    }

    if (!settings.scrollIdleLoadPhoto ||
        ShareDiskImageCache.instance.peekCachedFileSync(resolvedUrl) != null) {
      return buildNetImage();
    }
    return ScrollIdleDeferredImage(identity: resolvedUrl, builder: buildNetImage);
  }
}

/// Defers initiating *new* image loads during fast scrolling while keeping
/// already-mounted/loaded images visible (eliminating scroll-time flash & remount storms).
class ScrollIdleDeferredImage extends StatefulWidget {
  final Widget Function() builder;
  final Object? identity;

  const ScrollIdleDeferredImage({
    super.key,
    required this.builder,
    this.identity,
  });

  @override
  State<ScrollIdleDeferredImage> createState() => _ScrollIdleDeferredImageState();
}

class _ScrollIdleDeferredImageState extends State<ScrollIdleDeferredImage> {
  late bool _allowed;

  @override
  void initState() {
    super.initState();
    _allowed = !ScrollIdleController.instance.scrolling.value;
    if (!_allowed) {
      ScrollIdleController.instance.scrolling.addListener(_onScrollingChanged);
    }
  }

  @override
  void didUpdateWidget(covariant ScrollIdleDeferredImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.identity != widget.identity) {
      if (ScrollIdleController.instance.scrolling.value) {
        if (_allowed) {
          _allowed = false;
          ScrollIdleController.instance.scrolling.addListener(_onScrollingChanged);
        }
      } else if (!_allowed) {
        ScrollIdleController.instance.scrolling.removeListener(_onScrollingChanged);
        _allowed = true;
      }
    }
  }

  void _onScrollingChanged() {
    if (!ScrollIdleController.instance.scrolling.value && mounted) {
      ScrollIdleController.instance.scrolling.removeListener(_onScrollingChanged);
      setState(() => _allowed = true);
    }
  }

  @override
  void dispose() {
    ScrollIdleController.instance.scrolling.removeListener(_onScrollingChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_allowed) return ColoredBox(color: ShareColors.placeholder);
    return widget.builder();
  }
}

/// Captures and renders only frame 0 of an animated GIF when `auto_play_options`
/// disables auto-playback on feed cards.
class _StaticGifFrameImage extends StatefulWidget {
  final String url;
  final BoxFit fit;
  final int? decodeWidth;

  const _StaticGifFrameImage({
    required this.url,
    required this.fit,
    this.decodeWidth,
  });

  @override
  State<_StaticGifFrameImage> createState() => _StaticGifFrameImageState();
}

class _StaticGifFrameImageState extends State<_StaticGifFrameImage> {
  ImageStream? _stream;
  ImageStreamListener? _listener;
  ImageInfo? _firstFrame;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _resolve();
  }

  @override
  void didUpdateWidget(covariant _StaticGifFrameImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.url != oldWidget.url || widget.decodeWidth != oldWidget.decodeWidth) {
      _disposeStream();
      _firstFrame?.dispose();
      _firstFrame = null;
      _failed = false;
      _resolve();
    }
  }

  @override
  void dispose() {
    _disposeStream();
    _firstFrame?.dispose();
    _firstFrame = null;
    super.dispose();
  }

  void _disposeStream() {
    if (_stream != null && _listener != null) {
      _stream!.removeListener(_listener!);
    }
    _stream = null;
    _listener = null;
  }

  void _resolve() {
    final ImageProvider provider = shareNetworkImageProvider(
      widget.url,
      headers: PicGrid.imageHttpHeaders,
      cacheWidth: widget.decodeWidth,
    );
    final stream = provider.resolve(const ImageConfiguration());
    _stream = stream;
    var resolving = true;
    _listener = ImageStreamListener(
      (info, _) {
        final cloned = info.clone();
        _disposeStream();
        if (!mounted) {
          cloned.dispose();
          return;
        }
        if (resolving) {
          _firstFrame?.dispose();
          _firstFrame = cloned;
          return;
        }
        setState(() {
          _firstFrame?.dispose();
          _firstFrame = cloned;
        });
      },
      onError: (_, _) {
        _disposeStream();
        if (!mounted) return;
        if (resolving) {
          _failed = true;
          return;
        }
        setState(() => _failed = true);
      },
    );
    stream.addListener(_listener!);
    resolving = false;
  }

  @override
  Widget build(BuildContext context) {
    final frame = _firstFrame;
    if (frame != null) {
      return RawImage(
        image: frame.image,
        scale: frame.scale,
        fit: widget.fit,
      );
    }
    if (_failed) {
      return ColoredBox(
        color: ShareColors.placeholder,
        child: Icon(Icons.broken_image_outlined, color: ShareColors.textHint, size: 24),
      );
    }
    return ColoredBox(color: ShareColors.placeholder);
  }
}

class _PicCellContextAnchor extends StatefulWidget {
  final int index;
  final void Function(int index, BuildContext context) onMount;
  final void Function(int index, BuildContext context) onUnmount;
  final Widget child;

  const _PicCellContextAnchor({
    required this.index,
    required this.onMount,
    required this.onUnmount,
    required this.child,
  });

  @override
  State<_PicCellContextAnchor> createState() => _PicCellContextAnchorState();
}

class _PicCellContextAnchorState extends State<_PicCellContextAnchor> {
  @override
  void initState() {
    super.initState();
    widget.onMount(widget.index, context);
  }

  @override
  void didUpdateWidget(covariant _PicCellContextAnchor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.index != widget.index) {
      oldWidget.onUnmount(oldWidget.index, context);
      widget.onMount(widget.index, context);
    }
  }

  @override
  void dispose() {
    widget.onUnmount(widget.index, context);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
