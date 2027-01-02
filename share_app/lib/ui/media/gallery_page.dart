import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:video_player/video_player.dart';

import '../../core/image_disk_cache.dart';
import '../../core/models.dart';
import '../../core/network_status.dart';
import '../../core/settings.dart';
import '../../core/share_core.dart';
import '../../src/rust/api/share_api.dart' show ImageTileDto;
import '../common/share_actions.dart';
import '../common/swipe_back_wrapper.dart';
import '../widgets/liquid_glass.dart';
import '../widgets/pic_grid.dart';

/// Records screen-coordinate rect resolvers for recently tapped thumbnails
/// (`PicGrid`), so `GalleryPage.open` can zoom out from—and shrink back to—the
/// exact thumbnail position even after swiping between photos.
class GallerySourceRects {
  GallerySourceRects._();

  static List<Pic>? _pics;
  static Rect? Function(int index)? _resolver;

  static void register(List<Pic> pics, Rect? Function(int index) resolver) {
    _pics = pics;
    _resolver = resolver;
  }

  static Rect? Function(int index)? resolverFor(List<Pic> pics) {
    final active = _resolver;
    final registered = _pics;
    if (active == null || registered == null) return null;
    if (!identical(registered, pics)) {
      if (registered.length != pics.length) return null;
      for (var i = 0; i < pics.length; i++) {
        if (registered[i].url != pics[i].url) return null;
      }
    }
    return active;
  }
}

/// Full-screen image viewer: blooms from the tapped thumbnail position and
/// shrinks back to the active thumbnail on close, with swipe, pinch-to-zoom,
/// double-tap zoom, Live Photo playback, and vertical drag-to-dismiss.
class GalleryPage extends ConsumerStatefulWidget {
  final List<Pic> pics;
  final int initialIndex;
  final ValueNotifier<int>? activeIndexNotifier;
  final ValueNotifier<Offset>? dismissOffsetNotifier;
  final ValueNotifier<bool>? zoomFinishedNotifier;

  const GalleryPage({
    super.key,
    required this.pics,
    this.initialIndex = 0,
    this.activeIndexNotifier,
    this.dismissOffsetNotifier,
    this.zoomFinishedNotifier,
  });

  static Route<T> route<T>({
    required List<Pic> pics,
    int initialIndex = 0,
    Rect? Function(int index)? rectResolver,
  }) {
    final safeIndex = pics.isEmpty
        ? 0
        : initialIndex.clamp(0, pics.length - 1);
    final activeIndex = ValueNotifier<int>(safeIndex);
    final dismissOffset = ValueNotifier<Offset>(Offset.zero);
    return _GalleryZoomPageRoute<T>(
      pics: pics,
      initialIndex: safeIndex,
      rectResolver: rectResolver ?? GallerySourceRects.resolverFor(pics),
      activeIndexNotifier: activeIndex,
      dismissOffsetNotifier: dismissOffset,
    );
  }

  static Future<T?> open<T>(
    BuildContext context, {
    required List<Pic> pics,
    int initialIndex = 0,
    Rect? Function(int index)? rectResolver,
  }) {
    return Navigator.of(context).push<T>(
      route<T>(
        pics: pics,
        initialIndex: initialIndex,
        rectResolver: rectResolver,
      ),
    );
  }

  @override
  ConsumerState<GalleryPage> createState() => _GalleryPageState();
}

class _GalleryPageState extends ConsumerState<GalleryPage> {
  final Set<int> _originalIndexes = {};
  final Set<int> _detectedLongIndexes = {};

  String _urlForIndex(int index) {
    final pic = widget.pics[index];
    final settings = ref.read(settingsProvider);
    return ShareActions.galleryUrlForPic(
      pic,
      imageQuality: settings.imageQuality,
      isWifi: NetworkStatus.instance.isWifi,
      forceOriginal: _originalIndexes.contains(index),
    );
  }

  late final PageController _controller;
  late int _index;
  final ValueNotifier<double> _dragOffsetNotifier = ValueNotifier<double>(0);
  bool _isZoomed = false;

  @override
  void initState() {
    super.initState();
    _index = widget.pics.isEmpty
        ? 0
        : widget.initialIndex.clamp(0, widget.pics.length - 1);
    widget.activeIndexNotifier?.value = _index;
    _controller = PageController(initialPage: _index);
  }

  @override
  void dispose() {
    _dragOffsetNotifier.dispose();
    _controller.dispose();
    super.dispose();
  }

  Future<void> _showImageMenu(int index) async {
    final pic = widget.pics[index];
    final baseUrl = pic.large ?? pic.url;
    final origUrl = ShareActions.originalUrl(baseUrl);
    final isShowingOrig =
        _originalIndexes.contains(index) || _urlForIndex(index) == origUrl;
    final settings = ref.read(settingsProvider);
    final dedup = settings.samePhotoName;
    await ShareActions.showPicLongPressMenu(
      context,
      widget.pics,
      index,
      deduplicateName: dedup,
      settings: settings,
      onViewOriginal: isShowingOrig
          ? null
          : () {
              setState(() => _originalIndexes.add(index));
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('正在加载原图'), behavior: SnackBarBehavior.floating),
              );
            },
    );
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.read(settingsProvider);
    final gallerySlice = ref.watch(
      settingsProvider.select(
        (s) => (
          dragPhotoBack: s.flag('drag_photo_back'),
          clickPhotoBack: s.flag('click_photo_back'),
          imageQuality: s.imageQuality,
          bigImageImprove: s.bigImageImprove,
          autoPlayOption: s.autoPlayOption,
          httpDns: s.httpDns,
          saveImageOriginal: s.saveImageOriginal,
          samePhotoName: s.samePhotoName,
        ),
      ),
    );
    final allowDragBack = gallerySlice.dragPhotoBack;
    final isCurrentLong = widget.pics.isNotEmpty &&
        (widget.pics[_index].isLongImage ||
            _detectedLongIndexes.contains(_index));
    final canDragDismiss = allowDragBack && !_isZoomed && !isCurrentLong;
    final allowClickBack = gallerySlice.clickPhotoBack;
    return SwipeBackGuard(
      disabled: _isZoomed,
      child: ValueListenableBuilder<double>(
        valueListenable: _dragOffsetNotifier,
        builder: (context, dragOffset, scaffoldContent) {
          final opacity = (1 - dragOffset.abs() / 400).clamp(0.2, 1.0);
          return Scaffold(
            backgroundColor: Colors.black.withValues(alpha: opacity),
            body: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onVerticalDragUpdate: canDragDismiss
                  ? (details) {
                      final next = _dragOffsetNotifier.value + details.delta.dy;
                      widget.dismissOffsetNotifier?.value = Offset(0, next);
                      _dragOffsetNotifier.value = next;
                    }
                  : null,
              onVerticalDragEnd: canDragDismiss
                  ? (_) {
                      final offset = _dragOffsetNotifier.value;
                      if (offset.abs() > 120) {
                        widget.dismissOffsetNotifier?.value = Offset(0, offset);
                        Navigator.of(context).maybePop();
                      } else {
                        widget.dismissOffsetNotifier?.value = Offset.zero;
                        _dragOffsetNotifier.value = 0;
                      }
                    }
                  : null,
              child: Transform.translate(
                offset: Offset(0, dragOffset),
                child: scaffoldContent,
              ),
            ),
          );
        },
        child: Stack(
          children: [
            PageView.builder(
              controller: _controller,
              physics: (_isZoomed || widget.pics.length <= 1)
                  ? const NeverScrollableScrollPhysics()
                  : null,
              itemCount: widget.pics.length,
              onPageChanged: (i) => setState(() {
                _index = i;
                _isZoomed = false;
                widget.activeIndexNotifier?.value = i;
              }),
              itemBuilder: (context, index) {
                final pic = widget.pics[index];
                final imgUrl = _urlForIndex(index);
                final isLong = pic.isLongImage ||
                    _detectedLongIndexes.contains(index);
                final cachedSpec = PicGrid.cachedSpecFor(
                  pic.url,
                  settings: settings,
                  isWifi: NetworkStatus.instance.isWifi,
                  width: widget.pics.length == 1 ? 720 : 360,
                  isGif: pic.isGif,
                  isLongImage: pic.isLongImage,
                );
                final fallbackUrl = (pic.large != null && pic.large != imgUrl)
                    ? pic.large!
                    : pic.url;
                return _ZoomableGalleryImage(
                  imageUrl: imgUrl,
                  thumbUrl: cachedSpec.url,
                  thumbCacheWidth: cachedSpec.cacheWidth,
                  fallbackUrl: fallbackUrl,
                    isLongImage: isLong,
                    liveVideoUrl: pic.isLivePhoto ? pic.videoUrl : null,
                    autoPlayLive: settings.shouldAutoPlayMedia(),
                    improveQuality: settings.bigImageImprove,
                    isActive: index == _index,
                    zoomFinishedNotifier: widget.zoomFinishedNotifier,
                    onLongImageDetected: () {
                      if (mounted && !_detectedLongIndexes.contains(index)) {
                        setState(() => _detectedLongIndexes.add(index));
                      }
                    },
                    onTap: allowClickBack ? () => Navigator.of(context).maybePop() : null,
                    onLongPress: () => _showImageMenu(index),
                    onZoomChanged: (zoomed) {
                      if (index == _index && _isZoomed != zoomed && mounted) {
                        setState(() => _isZoomed = zoomed);
                      }
                    },
                  );
                },
              ),
              Positioned(
                top: MediaQuery.paddingOf(context).top + 8,
                left: 8,
                right: 8,
                child: Row(
                  children: [
                    IconButton(
                      icon: const Icon(Icons.close, color: Colors.white),
                      onPressed: () => Navigator.of(context).maybePop(),
                    ),
                    const Spacer(),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                      decoration: BoxDecoration(
                        color: Colors.black45,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        '${_index + 1}/${widget.pics.length}',
                        style: const TextStyle(color: Colors.white, fontSize: 12.5),
                      ),
                    ),
                    const SizedBox(width: 4),
                    IconButton(
                      tooltip: '保存图片',
                      icon: const Icon(Icons.download_rounded, color: Colors.white),
                      onPressed: () {
                        if (widget.pics.length > 1) {
                          _showImageMenu(_index);
                          return;
                        }
                        final pic = widget.pics[_index];
                        final resolved = ShareActions.downloadUrlForPic(
                          pic,
                          settings: settings,
                        );
                        ShareActions.saveImage(
                          context,
                          resolved,
                          original: settings.saveImageOriginal,
                          deduplicateName: settings.samePhotoName,
                        );
                      },
                    ),
                    IconButton(
                      tooltip: '更多操作',
                      icon: const Icon(Icons.more_horiz_rounded, color: Colors.white),
                      onPressed: () => _showImageMenu(_index),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _GalleryZoomPageRoute<T> extends PageRoute<T> {
  _GalleryZoomPageRoute({
    required this.pics,
    required this.initialIndex,
    required this.rectResolver,
    required this.activeIndexNotifier,
    required this.dismissOffsetNotifier,
  });

  final List<Pic> pics;
  final int initialIndex;
  final Rect? Function(int index)? rectResolver;
  final ValueNotifier<int> activeIndexNotifier;
  final ValueNotifier<Offset> dismissOffsetNotifier;
  final ValueNotifier<bool> zoomFinishedNotifier = ValueNotifier<bool>(false);
  final Map<int, double> _resolvedRatios = {};

  static const Map<String, String> _httpHeaders = PicGrid.imageHttpHeaders;

  @override
  bool get opaque => false;

  @override
  bool get barrierDismissible => false;

  @override
  Color? get barrierColor => null;

  @override
  String? get barrierLabel => null;

  @override
  bool get maintainState => true;

  @override
  Duration get transitionDuration => const Duration(milliseconds: 240);

  @override
  Duration get reverseTransitionDuration => const Duration(milliseconds: 210);

  void _onRouteAnimationStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed && !zoomFinishedNotifier.value) {
      zoomFinishedNotifier.value = true;
    } else if (status == AnimationStatus.dismissed) {
      LiquidGlassOverlaySuppression.pop(this);
    }
  }

  @override
  Animation<double> createAnimation() {
    final anim = super.createAnimation();
    anim.addStatusListener(_onRouteAnimationStatus);
    return anim;
  }

  @override
  void install() {
    super.install();
    LiquidGlassOverlaySuppression.push(this);
  }

  @override
  void dispose() {
    LiquidGlassOverlaySuppression.pop(this);
    activeIndexNotifier.dispose();
    dismissOffsetNotifier.dispose();
    zoomFinishedNotifier.dispose();
    super.dispose();
  }

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) {
    return GalleryPage(
      pics: pics,
      initialIndex: initialIndex,
      activeIndexNotifier: activeIndexNotifier,
      dismissOffsetNotifier: dismissOffsetNotifier,
      zoomFinishedNotifier: zoomFinishedNotifier,
    );
  }

  void _ensureAspectRatioResolved(int idx, Pic pic) {
    if (_resolvedRatios.containsKey(idx) || (pic.width > 0 && pic.height > 0)) return;
    _resolvedRatios[idx] = pic.aspectRatio;
    final provider = shareNetworkImageProvider(
      PicGrid.thumbUrl(pic.url),
      headers: _httpHeaders,
      cacheWidth: 360,
    );
    final stream = provider.resolve(const ImageConfiguration());
    late final ImageStreamListener listener;
    listener = ImageStreamListener(
      (info, _) {
        final w = info.image.width.toDouble();
        final h = info.image.height.toDouble();
        if (w > 0 && h > 0) {
          _resolvedRatios[idx] = w / h;
        }
        stream.removeListener(listener);
      },
      onError: (_, _) => stream.removeListener(listener),
    );
    stream.addListener(listener);
  }

  Rect _containDestRect(int idx, Pic pic, Size viewport) {
    _ensureAspectRatioResolved(idx, pic);
    if (pic.isLongImage) {
      return Rect.fromLTWH(0, 0, viewport.width, viewport.height);
    }
    final rawAr = (pic.width > 0 && pic.height > 0)
        ? pic.aspectRatio
        : (_resolvedRatios[idx] ?? pic.aspectRatio);
    final ar = rawAr.clamp(0.25, 4.0);
    final screenAr = viewport.width / math.max(1.0, viewport.height);
    final double w;
    final double h;
    if (ar > screenAr) {
      w = viewport.width;
      h = w / ar;
    } else {
      h = viewport.height;
      w = h * ar;
    }
    return Rect.fromCenter(
      center: Offset(viewport.width / 2, viewport.height / 2),
      width: w,
      height: h,
    );
  }

  AppSettings _safeSettings(BuildContext context) {
    try {
      return ProviderScope.containerOf(context, listen: false).read(settingsProvider);
    } catch (_) {
      return const AppSettings();
    }
  }

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    return AnimatedBuilder(
      animation: animation,
      child: child,
      builder: (context, builtChild) {
        if (animation.status == AnimationStatus.completed) {
          return builtChild!;
        }
        final curvedT = animation.status == AnimationStatus.reverse
            ? Curves.easeInCubic.transform(animation.value)
            : Curves.easeOutCubic.transform(animation.value);
        final t = curvedT.clamp(0.0, 1.0);
        final size = MediaQuery.sizeOf(context);
        final idx = pics.isEmpty
            ? 0
            : activeIndexNotifier.value.clamp(0, pics.length - 1);
        var thumbRect = rectResolver?.call(idx);
        if (thumbRect != null &&
            (thumbRect.isEmpty ||
                !thumbRect.overlaps(Offset.zero & size))) {
          thumbRect = null;
        }

        if (thumbRect == null || pics.isEmpty) {
          final scale = 0.86 + 0.14 * t;
          return Opacity(
            opacity: t,
            child: Transform.scale(scale: scale, child: builtChild),
          );
        }

        final pic = pics[idx];
        final destRect = _containDestRect(idx, pic, size)
            .shift(dismissOffsetNotifier.value);
        final currentRect = Rect.lerp(thumbRect, destRect, t)!;
        final dragFade = (1 - dismissOffsetNotifier.value.dy.abs() / 400)
            .clamp(0.2, 1.0);
        final settings = _safeSettings(context);
        final cachedSpec = PicGrid.cachedSpecFor(
          pic.url,
          settings: settings,
          isWifi: NetworkStatus.instance.isWifi,
          width: pics.length == 1 ? 720 : 360,
          isGif: pic.isGif,
          isLongImage: pic.isLongImage,
        );

        // During the zoom animation render ONLY the already-cached PicGrid
        // GPU texture with no full-screen Opacity saveLayer and no full-res
        // network decode, keeping the zoom buttery smooth.
        return Stack(
          children: [
            Positioned.fill(
              child: IgnorePointer(
                child: ColoredBox(
                  color: Colors.black.withValues(alpha: (t * dragFade).clamp(0.0, 1.0)),
                ),
              ),
            ),
            Visibility(
              visible: false,
              maintainState: true,
              maintainAnimation: true,
              maintainSize: false,
              child: builtChild!,
            ),
            Positioned.fromRect(
              key: const ValueKey('gallery_zoom_proxy'),
              rect: currentRect,
              child: IgnorePointer(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(5.0 * (1.0 - t)),
                  child: shareNetworkImage(
                    cachedSpec.url,
                    cacheWidth: cachedSpec.cacheWidth,
                    headers: _httpHeaders,
                    fit: BoxFit.cover,
                    gaplessPlayback: true,
                    errorBuilder: (_, _, _) => const SizedBox.shrink(),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// 双指一落下就把手势竞技场判给自己。
///
/// 见 `_ZoomableGalleryImageState` 里 `_onPinchStart` 上方的说明：祖先链上的
/// drag recognizer 会跟 `InteractiveViewer` 的 `ScaleGestureRecognizer` 抢
/// arena，谁先 `resolve(accepted)` 谁赢。这里在第二根手指落下的瞬间就
/// `resolve(accepted)`；arena 在该 pointer 的 down 事件路由完后 `close()`，
/// `close()` 发现已有 eagerWinner 就立刻 `_resolveInFavorOf`，此时别的
/// recognizer 还没收到任何 move 事件，根本来不及达标。
///
/// 单指不抢：翻页、下拉关闭、双击放大都保持原有行为。
class _PinchScaleRecognizer extends ScaleGestureRecognizer {
  int _pointers = 0;

  @override
  void addAllowedPointer(PointerDownEvent event) {
    super.addAllowedPointer(event);
    _pointers++;
    if (_pointers >= 2) {
      resolve(GestureDisposition.accepted);
    }
  }

  @override
  void stopTrackingPointer(int pointer) {
    if (_pointers > 0) _pointers--;
    super.stopTrackingPointer(pointer);
  }
}

class _ZoomableGalleryImage extends StatefulWidget {
  final String imageUrl;
  final String thumbUrl;
  final int? thumbCacheWidth;
  final String fallbackUrl;
  final bool isLongImage;
  final String? liveVideoUrl;
  final bool autoPlayLive;
  final bool improveQuality;
  final bool isActive;
  final ValueNotifier<bool>? zoomFinishedNotifier;
  final VoidCallback? onLongImageDetected;
  final VoidCallback? onTap;
  final VoidCallback onLongPress;
  final ValueChanged<bool> onZoomChanged;

  const _ZoomableGalleryImage({
    required this.imageUrl,
    required this.thumbUrl,
    this.thumbCacheWidth,
    required this.fallbackUrl,
    this.isLongImage = false,
    this.liveVideoUrl,
    this.autoPlayLive = true,
    this.improveQuality = false,
    this.isActive = true,
    this.zoomFinishedNotifier,
    this.onLongImageDetected,
    required this.onTap,
    required this.onLongPress,
    required this.onZoomChanged,
  });

  @override
  State<_ZoomableGalleryImage> createState() => _ZoomableGalleryImageState();
}

class _ZoomableGalleryImageState extends State<_ZoomableGalleryImage>
    with SingleTickerProviderStateMixin {
  static const double _doubleTapScale = 2.5;
  static const Map<String, String> _httpHeaders = {
    'Referer': 'https://weibo.com/',
    'User-Agent':
        'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Mobile Safari/537.36',
  };

  final TransformationController _transformController = TransformationController();
  final ScrollController _longScrollController = ScrollController();
  final ValueNotifier<bool> _mainLoaded = ValueNotifier<bool>(false);
  final ValueNotifier<bool> _fadeDone = ValueNotifier<bool>(false);
  final ValueNotifier<bool> _detectedLong = ValueNotifier<bool>(false);
  bool _wasSyncLoaded = false;
  int _probeEpoch = 0;
  bool _longTileFallbackToRaw = false;
  List<ImageTileDto>? _longTiles;
  String? _tiledForUrl;
  late final AnimationController _animController;
  Animation<Matrix4>? _animation;
  Offset _doubleTapPosition = Offset.zero;

  VideoPlayerController? _videoController;
  bool _videoReady = false;
  late bool _userPaused;
  bool _muted = false;
  int _initEpoch = 0;

  @override
  void initState() {
    super.initState();
    _userPaused = !widget.autoPlayLive;
    _animController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 260),
    )..addListener(() {
        final anim = _animation;
        if (anim != null) {
          _transformController.value = anim.value;
        }
      });
    if (widget.isActive && widget.liveVideoUrl != null) {
      _initLiveVideo(widget.liveVideoUrl!);
    }
    if (widget.isLongImage) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _probeAndTileFromDiskCache();
      });
    }
  }

  static bool _isGifUrl(String url) {
    final uri = Uri.tryParse(url.trim());
    final path = (uri?.path ?? url).toLowerCase();
    return path.endsWith('.gif');
  }

  static bool _isGifBytes(Uint8List bytes) {
    return bytes.length >= 6 &&
        bytes[0] == 0x47 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x38;
  }

  /// Header-only dimension sniff + off-thread Rust vertical strip slicing for ultra-long
  /// images (`height > 4096`) without decoding a full 200 MB bitmap on the GPU.
  Future<void> _probeAndTileFromDiskCache() async {
    if (!ShareDiskImageCache.instance.isInitialized) return;
    final url = widget.imageUrl.trim();
    if (url.isEmpty || _tiledForUrl == url) return;
    if (_isGifUrl(url)) {
      _tiledForUrl = url;
      if (widget.isLongImage && !_longTileFallbackToRaw && mounted) {
        setState(() => _longTileFallbackToRaw = true);
      }
      return;
    }
    final epoch = ++_probeEpoch;
    try {
      final bytes = await ShareDiskImageCache.instance.getOrFetchBytes(
        url,
        headers: _httpHeaders,
      );
      if (!mounted || epoch != _probeEpoch || widget.imageUrl.trim() != url) {
        return;
      }
      if (bytes == null || bytes.isEmpty || _isGifBytes(bytes)) {
        _tiledForUrl = url;
        if (widget.isLongImage && !_longTileFallbackToRaw) {
          setState(() => _longTileFallbackToRaw = true);
        }
        return;
      }
      final dims = sniffImageDimensions(bytes);
      final isLong = widget.isLongImage ||
          (dims != null && dims.width > 0 && dims.height >= dims.width * 2.2);
      if (isLong) {
        if (!_detectedLong.value) {
          _detectedLong.value = true;
        }
        widget.onLongImageDetected?.call();
      }
      if (dims != null && dims.height > 4096) {
        _tiledForUrl = url;
        final dpr = MediaQuery.devicePixelRatioOf(context);
        final logicalW = _viewportSize.width > 0 ? _viewportSize.width : 390.0;
        final targetW = (logicalW * dpr).round().clamp(360, 1440);
        final tiles = await ShareCore.instance.trySliceLongImageTiles(
          bytes,
          targetWidth: targetW,
          maxTileHeight: 2048,
          quality: 88,
        );
        if (!mounted || epoch != _probeEpoch || widget.imageUrl.trim() != url) {
          return;
        }
        if (tiles != null && tiles.length > 1) {
          setState(() {
            _longTiles = tiles;
            _wasSyncLoaded = true;
            _mainLoaded.value = true;
            _fadeDone.value = true;
          });
        } else if (widget.isLongImage && !_longTileFallbackToRaw) {
          setState(() => _longTileFallbackToRaw = true);
        }
      } else {
        _tiledForUrl = url;
        if (widget.isLongImage && !_longTileFallbackToRaw) {
          setState(() => _longTileFallbackToRaw = true);
        }
      }
    } catch (_) {
      if (mounted &&
          epoch == _probeEpoch &&
          widget.imageUrl.trim() == url &&
          widget.isLongImage &&
          !_longTileFallbackToRaw) {
        _tiledForUrl = url;
        setState(() => _longTileFallbackToRaw = true);
      }
    }
  }

  @override
  void didUpdateWidget(covariant _ZoomableGalleryImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.imageUrl != oldWidget.imageUrl) {
      _probeEpoch++;
      _longTiles = null;
      _tiledForUrl = null;
      _longTileFallbackToRaw = false;
      _wasSyncLoaded = false;
      _mainLoaded.value = false;
      _fadeDone.value = false;
      _detectedLong.value = false;
      if (widget.isLongImage) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _probeAndTileFromDiskCache();
        });
      }
    }
    if (widget.liveVideoUrl != oldWidget.liveVideoUrl) {
      _disposeVideo();
      if (widget.isActive && widget.liveVideoUrl != null) {
        _initLiveVideo(widget.liveVideoUrl!);
      }
      return;
    }
    if (widget.isActive != oldWidget.isActive) {
      if (widget.isActive && _videoController == null && widget.liveVideoUrl != null) {
        _initLiveVideo(widget.liveVideoUrl!);
      } else {
        _syncPlaybackForActiveState();
      }
    }
  }

  @override
  void dispose() {
    _initEpoch++;
    _longScrollController.dispose();
    _mainLoaded.dispose();
    _fadeDone.dispose();
    _detectedLong.dispose();
    _disposeVideo();
    _animController.dispose();
    _transformController.dispose();
    super.dispose();
  }

  void _disposeVideo() {
    final c = _videoController;
    _videoController = null;
    _videoReady = false;
    if (c != null) {
      try {
        c.dispose();
      } catch (_) {}
    }
  }

  List<String> _liveCandidates(String raw) {
    final out = <String>[];
    var u = raw.trim();
    if (u.startsWith('//')) u = 'https:$u';
    if (u.isEmpty) return out;
    out.add(u);
    if (u.startsWith('http://')) {
      out.add('https://${u.substring(7)}');
    } else if (u.startsWith('https://')) {
      out.add('http://${u.substring(8)}');
    }
    return out;
  }

  Future<void> _initLiveVideo(String rawUrl) async {
    final epoch = ++_initEpoch;
    for (final candidate in _liveCandidates(rawUrl)) {
      if (!mounted || epoch != _initEpoch) return;
      VideoPlayerController? controller;
      try {
        controller = VideoPlayerController.networkUrl(
          Uri.parse(candidate),
          httpHeaders: _httpHeaders,
        );
        await controller.initialize();
        if (!mounted || epoch != _initEpoch) {
          await controller.dispose();
          return;
        }
        await controller.setLooping(true);
        await controller.setVolume(_muted ? 0.0 : 1.0);
        if (widget.isActive && !_userPaused) {
          await controller.play();
        }
        setState(() {
          _videoController = controller;
          _videoReady = true;
        });
        return;
      } catch (_) {
        try {
          await controller?.dispose();
        } catch (_) {}
      }
    }
  }

  void _syncPlaybackForActiveState() {
    final c = _videoController;
    if (c == null || !_videoReady) return;
    try {
      if (widget.isActive && !_userPaused) {
        c.play();
      } else {
        c.pause();
        if (!widget.isActive) {
          c.seekTo(Duration.zero);
        }
      }
    } catch (_) {}
  }

  void _toggleLivePlay() {
    final c = _videoController;
    if (c == null || !_videoReady) return;
    setState(() {
      _userPaused = !_userPaused;
    });
    try {
      if (_userPaused) {
        c.pause();
      } else {
        c.play();
      }
    } catch (_) {}
  }

  void _toggleLiveMute() {
    final c = _videoController;
    setState(() => _muted = !_muted);
    if (c == null || !_videoReady) return;
    try {
      c.setVolume(_muted ? 0.0 : 1.0);
    } catch (_) {}
  }

  bool get _isZoomed => _transformController.value.getMaxScaleOnAxis() > 1.05;

  // ---- 双指捏合：自己抢手势竞技场 ----------------------------------------
  //
  // 祖先链上有三个 drag recognizer 跟 InteractiveViewer 内部的
  // ScaleGestureRecognizer 抢同一个 arena：页面转场的中屏滑动返回
  // （swipe_back_wrapper）、body 的下拉关闭、PageView 的横向翻页。
  // arena 的规则是「谁先 resolve(accepted) 谁赢」，捏合时它们一旦先越过
  // touch slop，缩放就被判给拖拽 —— 表现就是双指没反应、只有双击能放大。
  //
  // _PinchScaleRecognizer 在第二根手指落下的瞬间就 resolve(accepted)，
  // arena 关闭时直接把胜利判给缩放，祖先链上的 drag 全部被 reject。
  static const double _minScale = 1.0;
  static const double _maxScale = 4.0;
  Size _viewportSize = Size.zero;
  Matrix4? _pinchBase;
  Offset _pinchFocal = Offset.zero;
  Offset _pinchLastFocal = Offset.zero;
  Offset _pinchPan = Offset.zero;

  void _onPinchStart(ScaleStartDetails details) {
    _pinchBase = _transformController.value.clone();
    _pinchFocal = details.localFocalPoint;
    _pinchLastFocal = details.localFocalPoint;
    _pinchPan = Offset.zero;
  }

  void _onPinchUpdate(ScaleUpdateDetails details) {
    final base = _pinchBase;
    if (base == null) return;
    _pinchPan += details.localFocalPoint - _pinchLastFocal;
    _pinchLastFocal = details.localFocalPoint;
    final baseScale = base.getMaxScaleOnAxis();
    if (baseScale <= 0) return;
    final nextScale = (baseScale * details.scale).clamp(_minScale, _maxScale);
    final ratio = nextScale / baseScale;
    // 以手势起点为锚点缩放，再叠加累计平移；顺序是 T·S·T·base，
    // 这样缩放发生在视口坐标系里，和 _zoomMatrixFor 的约定一致。
    final matrix = Matrix4.identity()
      ..translateByDouble(
        _pinchFocal.dx + _pinchPan.dx,
        _pinchFocal.dy + _pinchPan.dy,
        0,
        1,
      )
      ..scaleByDouble(ratio, ratio, 1, 1)
      ..translateByDouble(-_pinchFocal.dx, -_pinchFocal.dy, 0, 1)
      ..multiply(base);
    _transformController.value = _clampToViewport(matrix);
    widget.onZoomChanged(_isZoomed);
  }

  void _onPinchEnd(ScaleEndDetails details) {
    _pinchBase = null;
    widget.onZoomChanged(_isZoomed);
  }

  /// 不让图片被拖出屏幕：比视口小就居中，比视口大就把平移夹在可见范围内。
  Matrix4 _clampToViewport(Matrix4 m) {
    final viewport = _viewportSize;
    if (viewport.width <= 0 || viewport.height <= 0) return m;
    final scale = m.getMaxScaleOnAxis();
    final w = viewport.width * scale;
    final h = viewport.height * scale;
    final tx = m.entry(0, 3);
    final ty = m.entry(1, 3);
    final nx = w <= viewport.width
        ? (viewport.width - w) / 2
        : tx.clamp(viewport.width - w, 0.0);
    final ny = h <= viewport.height
        ? (viewport.height - h) / 2
        : ty.clamp(viewport.height - h, 0.0);
    return m.clone()
      ..setEntry(0, 3, nx)
      ..setEntry(1, 3, ny);
  }

  Matrix4 _zoomMatrixFor(Offset focalPoint, double scale, Size viewportSize) {
    final maxDx = (viewportSize.width * (scale - 1)).clamp(0.0, double.infinity);
    final maxDy = (viewportSize.height * (scale - 1)).clamp(0.0, double.infinity);
    final dx = (-focalPoint.dx * (scale - 1)).clamp(-maxDx, 0.0);
    final dy = (-focalPoint.dy * (scale - 1)).clamp(-maxDy, 0.0);
    return Matrix4.identity()
      ..setEntry(0, 0, scale)
      ..setEntry(1, 1, scale)
      ..setEntry(2, 2, 1.0)
      ..setEntry(0, 3, dx)
      ..setEntry(1, 3, dy);
  }

  void _animateTo(Matrix4 target, {required bool zoomed}) {
    _animation = Matrix4Tween(
      begin: _transformController.value,
      end: target,
    ).animate(
      CurvedAnimation(parent: _animController, curve: Curves.easeOutCubic),
    );
    _animController.forward(from: 0);
    widget.onZoomChanged(zoomed);
  }

  void _handleDoubleTap(Size viewportSize) {
    if (_isZoomed) {
      _animateTo(Matrix4.identity(), zoomed: false);
    } else {
      final target = _zoomMatrixFor(
        _doubleTapPosition,
        _doubleTapScale,
        viewportSize,
      );
      _animateTo(target, zoomed: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isLive = widget.liveVideoUrl != null;
    final videoController = _videoController;
    final showVideo = isLive &&
        _videoReady &&
        videoController != null &&
        videoController.value.isInitialized;
    final videoSize = showVideo ? videoController.value.size : Size.zero;

    return Stack(
      children: [
        LayoutBuilder(
          builder: (context, constraints) {
            final viewportSize = constraints.biggest;
            _viewportSize = viewportSize;
            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: widget.onTap,
              onLongPress: widget.onLongPress,
              onDoubleTapDown: (details) =>
                  _doubleTapPosition = details.localPosition,
              onDoubleTap: () => _handleDoubleTap(viewportSize),
              child: RawGestureDetector(
                behavior: HitTestBehavior.opaque,
                gestures: <Type, GestureRecognizerFactory>{
                  _PinchScaleRecognizer:
                      GestureRecognizerFactoryWithHandlers<_PinchScaleRecognizer>(
                    _PinchScaleRecognizer.new,
                    (instance) {
                      instance
                        ..onStart = _onPinchStart
                        ..onUpdate = _onPinchUpdate
                        ..onEnd = _onPinchEnd;
                    },
                  ),
                },
                child: InteractiveViewer(
                transformationController: _transformController,
                panEnabled: _isZoomed || !widget.isLongImage,
                minScale: 1,
                maxScale: 4,
                onInteractionUpdate: (_) => widget.onZoomChanged(_isZoomed),
                onInteractionEnd: (_) => widget.onZoomChanged(_isZoomed),
                child: ValueListenableBuilder<bool>(
                  valueListenable: _detectedLong,
                  builder: (context, detectedLong, _) {
                    final longMode = widget.isLongImage || detectedLong;
                    final mainFit = longMode ? BoxFit.fitWidth : BoxFit.contain;

                    final placeholderLayers = ValueListenableBuilder<bool>(
                      valueListenable: _fadeDone,
                      builder: (context, done, _) {
                        if (done) return const SizedBox.shrink();
                        return Stack(
                          fit: StackFit.expand,
                          children: [
                            if (widget.thumbUrl.isNotEmpty)
                              shareNetworkImage(
                                widget.thumbUrl,
                                cacheWidth: widget.thumbCacheWidth,
                                width: longMode ? viewportSize.width : null,
                                alignment: longMode
                                    ? Alignment.topCenter
                                    : Alignment.center,
                                headers: _httpHeaders,
                                fit: mainFit,
                                gaplessPlayback: true,
                                errorBuilder: (_, _, _) =>
                                    const SizedBox.shrink(),
                              ),
                          ],
                        );
                      },
                    );

                    final zoomNotifier = widget.zoomFinishedNotifier;
                    final Widget mainImage = (zoomNotifier == null)
                        ? _buildMainNetworkImage(viewportSize, longMode, mainFit)
                        : ValueListenableBuilder<bool>(
                            valueListenable: zoomNotifier,
                            builder: (context, zoomFinished, _) {
                              if (!zoomFinished) {
                                return const SizedBox.shrink();
                              }
                              return _buildMainNetworkImage(
                                viewportSize,
                                longMode,
                                mainFit,
                              );
                            },
                          );

                    if (longMode) {
                      return SizedBox(
                        width: viewportSize.width,
                        height: viewportSize.height,
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            placeholderLayers,
                            SingleChildScrollView(
                              controller: _longScrollController,
                              physics: _isZoomed
                                  ? const NeverScrollableScrollPhysics()
                                  : const BouncingScrollPhysics(),
                              child: ConstrainedBox(
                                constraints: BoxConstraints(
                                  minHeight: viewportSize.height,
                                  minWidth: viewportSize.width,
                                ),
                                child: Align(
                                  alignment: Alignment.topCenter,
                                  child: mainImage,
                                ),
                              ),
                            ),
                          ],
                        ),
                      );
                    }

                    return SizedBox(
                      width: viewportSize.width,
                      height: viewportSize.height,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          placeholderLayers,
                          mainImage,
                          if (showVideo &&
                              videoSize.width > 0 &&
                              videoSize.height > 0)
                            FittedBox(
                              fit: BoxFit.contain,
                              child: SizedBox(
                                width: videoSize.width,
                                height: videoSize.height,
                                child: VideoPlayer(videoController),
                              ),
                            ),
                        ],
                      ),
                    );
                  },
                ),
              ),
              ),
            );
          },
        ),
        if (isLive)
          Positioned(
            left: 16,
            bottom: MediaQuery.paddingOf(context).bottom + 24,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: Colors.black54,
                borderRadius: BorderRadius.circular(18),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: _videoReady ? _toggleLivePlay : null,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          !_videoReady
                              ? Icons.motion_photos_on_rounded
                              : (_userPaused
                                  ? Icons.play_arrow_rounded
                                  : Icons.pause_rounded),
                          color: Colors.white,
                          size: 16,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          _videoReady
                              ? (_userPaused ? 'Live 已暂停' : 'Live')
                              : 'Live 加载中',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (_videoReady) ...[
                    const SizedBox(width: 8),
                    Container(width: 1, height: 12, color: Colors.white24),
                    const SizedBox(width: 8),
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: _toggleLiveMute,
                      child: Icon(
                        _muted
                            ? Icons.volume_off_rounded
                            : Icons.volume_up_rounded,
                        color: Colors.white,
                        size: 16,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildMainNetworkImage(
    Size viewportSize,
    bool longMode,
    BoxFit mainFit,
  ) {
    final tiles = _longTiles;
    if (longMode && tiles != null && tiles.length > 1) {
      return ListenableBuilder(
        listenable: _longScrollController,
        builder: (context, _) {
          final offset = _longScrollController.hasClients
              ? _longScrollController.offset
              : 0.0;
          final minVisible = offset - viewportSize.height * 1.5;
          final maxVisible = offset + viewportSize.height * 2.5;
          var y = 0.0;
          final children = <Widget>[];
          for (final tile in tiles) {
            final tileH = tile.width > 0
                ? viewportSize.width * (tile.height / tile.width)
                : viewportSize.height;
            final inWindow = (y + tileH) >= minVisible && y <= maxVisible;
            if (inWindow) {
              children.add(
                Image.memory(
                  tile.jpegBytes,
                  width: viewportSize.width,
                  height: tileH,
                  fit: BoxFit.fitWidth,
                  gaplessPlayback: true,
                  filterQuality: widget.improveQuality
                      ? FilterQuality.high
                      : FilterQuality.medium,
                ),
              );
            } else {
              children.add(SizedBox(width: viewportSize.width, height: tileH));
            }
            y += tileH;
          }
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: children,
          );
        },
      );
    }

    // Defer uncapped full-bitmap GPU decode for known long images until disk probe/Rust slicing finishes.
    if (widget.isLongImage &&
        ShareDiskImageCache.instance.isInitialized &&
        !_isGifUrl(widget.imageUrl) &&
        !_longTileFallbackToRaw) {
      return const SizedBox.shrink();
    }

    final netImg = shareNetworkImage(
      widget.imageUrl,
      width: longMode ? viewportSize.width : null,
      headers: _httpHeaders,
      fit: mainFit,
      filterQuality:
          widget.improveQuality ? FilterQuality.high : FilterQuality.medium,
      gaplessPlayback: true,
      frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
        if (wasSynchronouslyLoaded || frame != null) {
          if (wasSynchronouslyLoaded) {
            _wasSyncLoaded = true;
          }
          if (!_mainLoaded.value) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted) return;
              _mainLoaded.value = true;
              if (wasSynchronouslyLoaded && !_fadeDone.value) {
                _fadeDone.value = true;
              }
              unawaited(_probeAndTileFromDiskCache());
            });
          }
          return child;
        }
        return const SizedBox.shrink();
      },
      errorBuilder: (_, _, _) => (widget.fallbackUrl.isNotEmpty &&
              widget.fallbackUrl != widget.imageUrl)
          ? shareNetworkImage(
              widget.fallbackUrl,
              width: longMode ? viewportSize.width : null,
              headers: _httpHeaders,
              fit: mainFit,
              filterQuality: widget.improveQuality
                  ? FilterQuality.high
                  : FilterQuality.medium,
              gaplessPlayback: true,
              errorBuilder: (_, _, _) => widget.thumbUrl.isNotEmpty
                  ? const SizedBox.shrink()
                  : const Icon(
                      Icons.broken_image_outlined,
                      color: Colors.white38,
                      size: 40,
                    ),
            )
          : (widget.thumbUrl.isNotEmpty
              ? const SizedBox.shrink()
              : const Icon(
                  Icons.broken_image_outlined,
                  color: Colors.white38,
                  size: 40,
                )),
    );

    return ValueListenableBuilder<bool>(
      valueListenable: _mainLoaded,
      builder: (context, loaded, child) {
        return AnimatedOpacity(
          opacity: loaded ? 1.0 : 0.0,
          duration: _wasSyncLoaded
              ? Duration.zero
              : const Duration(milliseconds: 200),
          curve: Curves.easeOut,
          onEnd: () {
            if (mounted && _mainLoaded.value && !_fadeDone.value) {
              _fadeDone.value = true;
            }
          },
          child: child,
        );
      },
      child: netImg,
    );
  }
}
