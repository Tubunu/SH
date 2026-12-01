import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:video_player/video_player.dart';

import '../../core/models.dart';
import '../../core/settings.dart';
import '../common/share_actions.dart';
import '../common/swipe_back_wrapper.dart';

/// Full-screen image viewer: swipe horizontally, pinch to zoom, drag down to
/// dismiss — the same gesture set as the original `GalleryActivity`.
class GalleryPage extends ConsumerStatefulWidget {
  final List<Pic> pics;
  final int initialIndex;

  const GalleryPage({super.key, required this.pics, this.initialIndex = 0});

  @override
  ConsumerState<GalleryPage> createState() => _GalleryPageState();
}

class _GalleryPageState extends ConsumerState<GalleryPage> {
  final Set<int> _originalIndexes = {};

  String _urlForIndex(int index) {
    final pic = widget.pics[index];
    final base = pic.large ?? pic.url;
    return _originalIndexes.contains(index) ? ShareActions.originalUrl(base) : base;
  }

  String get _currentUrl => _urlForIndex(_index);
  late final PageController _controller;
  late int _index;
  double _dragOffset = 0;
  bool _isZoomed = false;

  @override
  void initState() {
    super.initState();
    _index = widget.initialIndex;
    _controller = PageController(initialPage: _index);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _showImageMenu(int index) async {
    final pic = widget.pics[index];
    final baseUrl = pic.large ?? pic.url;
    final origUrl = ShareActions.originalUrl(baseUrl);
    final isShowingOrig = _originalIndexes.contains(index) || baseUrl == origUrl;
    final dedup = ref.read(settingsProvider).samePhotoName;
    await ShareActions.showPicLongPressMenu(
      context,
      widget.pics,
      index,
      deduplicateName: dedup,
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
    final settings = ref.watch(settingsProvider);
    final allowDragBack = settings.flag('drag_photo_back');
    final canDragDismiss = allowDragBack && !_isZoomed;
    final allowClickBack = settings.flag('click_photo_back');
    final opacity = (1 - _dragOffset.abs() / 400).clamp(0.2, 1.0);

    return SwipeBackGuard(
      disabled: _isZoomed,
      child: Scaffold(
        backgroundColor: Colors.black.withValues(alpha: opacity),
        body: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onVerticalDragUpdate: canDragDismiss
              ? (details) => setState(() => _dragOffset += details.delta.dy)
              : null,
          onVerticalDragEnd: canDragDismiss
              ? (_) {
                  if (_dragOffset.abs() > 120) {
                    Navigator.of(context).maybePop();
                  } else {
                    setState(() => _dragOffset = 0);
                  }
                }
              : null,
          child: Transform.translate(
            offset: Offset(0, _dragOffset),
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
                }),
                itemBuilder: (context, index) {
                  final pic = widget.pics[index];
                  final imgUrl = _urlForIndex(index);
                  return _ZoomableGalleryImage(
                    imageUrl: imgUrl,
                    liveVideoUrl: pic.isLivePhoto ? pic.videoUrl : null,
                    isActive: index == _index,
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
                        ShareActions.saveImage(
                          context,
                          _currentUrl,
                          original: true,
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
        ),
      ),
    );
  }
}

class _ZoomableGalleryImage extends StatefulWidget {
  final String imageUrl;
  final String? liveVideoUrl;
  final bool isActive;
  final VoidCallback? onTap;
  final VoidCallback onLongPress;
  final ValueChanged<bool> onZoomChanged;

  const _ZoomableGalleryImage({
    required this.imageUrl,
    this.liveVideoUrl,
    this.isActive = true,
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
  late final AnimationController _animController;
  Animation<Matrix4>? _animation;
  Offset _doubleTapPosition = Offset.zero;

  VideoPlayerController? _videoController;
  bool _videoReady = false;
  bool _userPaused = false;
  bool _muted = false;
  int _initEpoch = 0;

  @override
  void initState() {
    super.initState();
    _animController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 260),
    )..addListener(() {
        final anim = _animation;
        if (anim != null) {
          _transformController.value = anim.value;
        }
      });
    if (widget.liveVideoUrl != null) {
      _initLiveVideo(widget.liveVideoUrl!);
    }
  }

  @override
  void didUpdateWidget(covariant _ZoomableGalleryImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.liveVideoUrl != oldWidget.liveVideoUrl) {
      _disposeVideo();
      if (widget.liveVideoUrl != null) {
        _initLiveVideo(widget.liveVideoUrl!);
      }
      return;
    }
    if (widget.isActive != oldWidget.isActive) {
      _syncPlaybackForActiveState();
    }
  }

  @override
  void dispose() {
    _initEpoch++;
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
            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: widget.onTap,
              onLongPress: widget.onLongPress,
              onDoubleTapDown: (details) =>
                  _doubleTapPosition = details.localPosition,
              onDoubleTap: () => _handleDoubleTap(viewportSize),
              child: InteractiveViewer(
                transformationController: _transformController,
                minScale: 1,
                maxScale: 4,
                onInteractionUpdate: (_) => widget.onZoomChanged(_isZoomed),
                onInteractionEnd: (_) => widget.onZoomChanged(_isZoomed),
                child: SizedBox(
                  width: viewportSize.width,
                  height: viewportSize.height,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      Image.network(
                        widget.imageUrl,
                        fit: BoxFit.contain,
                        loadingBuilder: (context, child, progress) {
                          if (progress == null) return child;
                          return const Center(
                            child: SizedBox(
                              width: 22,
                              height: 22,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white70,
                              ),
                            ),
                          );
                        },
                        errorBuilder: (_, _, _) => const Icon(
                          Icons.broken_image_outlined,
                          color: Colors.white38,
                          size: 40,
                        ),
                      ),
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
}
