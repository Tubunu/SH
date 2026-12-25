import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:video_player/video_player.dart';

import '../../core/image_disk_cache.dart';
import '../../core/models.dart';
import '../../core/network_status.dart';
import '../../core/settings.dart';
import '../app_theme.dart';
import 'video_page.dart';

/// In-app draggable floating mini video player overlay honoring:
/// - `floating_video`: open videos inside floating mini-window
/// - `floating_video_move`: direct single-finger drag vs long-press drag
/// - `show_video_close_from_left`: close button on top-left vs top-right
/// - `video_play_list` / `auto_close_video`: album playlist advance or close on end
class FloatingVideoOverlay {
  FloatingVideoOverlay._();

  static OverlayEntry? _entry;
  static _FloatingVideoWindowState? _activeState;

  static bool get isShowing => _entry != null;

  static void dismiss() {
    _activeState = null;
    _entry?.remove();
    _entry = null;
  }

  /// Detaches the active [VideoPlayerController] from the floating window without
  /// disposing it and closes the overlay, enabling 0ms fullscreen handoff.
  static VideoPlayerController? claimControllerForFullscreen([String? matchingUrl]) {
    final state = _activeState;
    if (state == null) return null;
    if (matchingUrl != null &&
        matchingUrl.isNotEmpty &&
        state._url != matchingUrl) {
      return null;
    }
    final ctrl = state._detachControllerForHandoff();
    dismiss();
    return ctrl;
  }

  /// Computes incremental long-press drag delta from cumulative `offsetFromOrigin`.
  @visibleForTesting
  static Offset computeLongPressDragDelta(
    Offset currentOffsetFromOrigin,
    Offset previousOffsetFromOrigin,
  ) =>
      currentOffsetFromOrigin - previousOffsetFromOrigin;

  static void show(
    BuildContext context, {
    required String url,
    String? objectId,
    String? statusId,
    String? cover,
    String? title,
    List<Status> playlist = const [],
    int playlistIndex = 0,
    VideoPlayerController? existingController,
  }) {
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    if (overlay == null) {
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => VideoPage(
            url: url,
            objectId: objectId,
            statusId: statusId,
            cover: cover,
            title: title,
            playlist: playlist,
            playlistIndex: playlistIndex,
            transferredController: existingController,
          ),
        ),
      );
      return;
    }
    dismiss();
    late final OverlayEntry entry;
    entry = OverlayEntry(
      builder: (_) => _FloatingVideoWindow(
        initialUrl: url,
        initialObjectId: objectId,
        initialStatusId: statusId,
        initialCover: cover,
        initialTitle: title,
        playlist: playlist,
        initialPlaylistIndex: playlistIndex,
        existingController: existingController,
        onClose: () {
          if (_entry == entry) {
            dismiss();
          } else {
            entry.remove();
          }
        },
        onExpand: (curUrl, curObjId, curSid, curCover, curTitle, curIdx, handedOffCtrl) {
          if (_entry == entry) {
            dismiss();
          } else {
            entry.remove();
          }
          Navigator.of(context, rootNavigator: true).push(
            MaterialPageRoute(
              builder: (_) => VideoPage(
                url: curUrl,
                objectId: curObjId,
                statusId: curSid,
                cover: curCover,
                title: curTitle,
                playlist: playlist,
                playlistIndex: curIdx,
                bypassFloating: true,
                transferredController: handedOffCtrl,
              ),
            ),
          );
        },
      ),
    );
    _entry = entry;
    overlay.insert(entry);
  }
}

class _FloatingVideoWindow extends ConsumerStatefulWidget {
  final String initialUrl;
  final String? initialObjectId;
  final String? initialStatusId;
  final String? initialCover;
  final String? initialTitle;
  final List<Status> playlist;
  final int initialPlaylistIndex;
  final VideoPlayerController? existingController;
  final VoidCallback onClose;
  final void Function(
    String url,
    String? objectId,
    String? statusId,
    String? cover,
    String? title,
    int playlistIndex,
    VideoPlayerController? controller,
  ) onExpand;

  const _FloatingVideoWindow({
    required this.initialUrl,
    this.initialObjectId,
    this.initialStatusId,
    this.initialCover,
    this.initialTitle,
    this.playlist = const [],
    this.initialPlaylistIndex = 0,
    this.existingController,
    required this.onClose,
    required this.onExpand,
  });

  @override
  ConsumerState<_FloatingVideoWindow> createState() =>
      _FloatingVideoWindowState();
}

class _FloatingVideoWindowState extends ConsumerState<_FloatingVideoWindow> {
  static const Map<String, String> _httpHeaders = {
    'Referer': 'https://weibo.com/',
    'User-Agent':
        'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Mobile Safari/537.36',
  };

  late String _url;
  String? _objectId;
  String? _statusId;
  String? _cover;
  String? _title;
  late int _playlistIndex;

  final ValueNotifier<Offset> _offsetNotifier =
      ValueNotifier<Offset>(const Offset(16, 120));
  bool _positioned = false;
  bool _longPressDragActive = false;
  Offset _lastLongPressOffset = Offset.zero;

  VideoPlayerController? _controller;
  bool _handedOff = false;
  bool _ready = false;
  bool _advancing = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    FloatingVideoOverlay._activeState = this;
    _url = widget.initialUrl;
    _objectId = widget.initialObjectId;
    _statusId = widget.initialStatusId;
    _cover = widget.initialCover;
    _title = widget.initialTitle;
    _playlistIndex = widget.initialPlaylistIndex;
    final existing = widget.existingController;
    if (existing != null && existing.value.isInitialized) {
      _controller = existing;
      _ready = true;
      existing.addListener(_onTick);
      _lastIsPlaying = existing.value.isPlaying;
      _lastAspectRatio = existing.value.aspectRatio;
      _lastHasError = existing.value.hasError;
      _lastInitialized = existing.value.isInitialized;
    } else {
      _initPlayer();
    }
  }

  VideoPlayerController? _detachControllerForHandoff() {
    final ctrl = _controller;
    if (ctrl == null) return null;
    ctrl.removeListener(_onTick);
    _controller = null;
    _handedOff = true;
    return ctrl;
  }

  @override
  void dispose() {
    if (identical(FloatingVideoOverlay._activeState, this)) {
      FloatingVideoOverlay._activeState = null;
    }
    _offsetNotifier.dispose();
    _controller?.removeListener(_onTick);
    if (!_handedOff) {
      _controller?.dispose();
    }
    super.dispose();
  }

  Future<void> _initPlayer() async {
    setState(() {
      _ready = false;
      _error = null;
      _advancing = false;
    });

    final settings = ref.read(settingsProvider);
    final resolved = await VideoPage.resolvePlaybackCandidates(
      url: _url,
      objectId: _objectId,
      statusId: _statusId,
      settings: settings,
      isWifi: NetworkStatus.instance.isWifi,
    );
    if (!mounted) return;
    if ((resolved.updatedObjectId ?? '').isNotEmpty) _objectId = resolved.updatedObjectId;
    if ((resolved.updatedUrl ?? '').isNotEmpty) _url = resolved.updatedUrl!;

    final tried = <String>{};
    if (await _tryCandidates(resolved.candidates, tried)) return;
    if (!mounted) return;

    if (!resolved.refreshedStatus && (_statusId?.trim().isNotEmpty ?? false)) {
      final refreshed = await VideoPage.resolvePlaybackCandidates(
        url: _url,
        objectId: _objectId,
        statusId: _statusId,
        settings: settings,
        isWifi: NetworkStatus.instance.isWifi,
        forceStatusRefresh: true,
      );
      if (!mounted) return;
      if ((refreshed.updatedObjectId ?? '').isNotEmpty) _objectId = refreshed.updatedObjectId;
      if ((refreshed.updatedUrl ?? '').isNotEmpty) _url = refreshed.updatedUrl!;
      if (await _tryCandidates(refreshed.candidates, tried)) return;
      if (!mounted) return;
    }

    setState(() => _error = '加载失败');
  }

  Future<bool> _tryCandidates(List<String> candidates, Set<String> tried) async {
    for (final candidate in candidates) {
      if (!mounted) return false;
      if (!tried.add(candidate)) continue;
      VideoPlayerController? ctrl;
      try {
        ctrl = VideoPlayerController.networkUrl(
          Uri.parse(candidate),
          httpHeaders: _httpHeaders,
          videoPlayerOptions: VideoPlayerOptions(mixWithOthers: false),
        );
        await ctrl.initialize().timeout(const Duration(seconds: 8));
        if (!mounted) {
          await ctrl.dispose();
          return false;
        }
        final prev = _controller;
        _controller = ctrl;
        prev?.removeListener(_onTick);
        await prev?.dispose();
        ctrl.addListener(_onTick);
        await ctrl.setVolume(1.0);
        await ctrl.play();
        if (mounted) setState(() => _ready = true);
        return true;
      } catch (_) {
        await ctrl?.dispose();
      }
    }
    return false;
  }

  bool _lastIsPlaying = false;
  double _lastAspectRatio = 0;
  bool _lastHasError = false;
  bool _lastInitialized = false;

  void _onTick() {
    if (!mounted) return;
    final c = _controller;
    if (c == null || _advancing) return;
    final v = c.value;
    if (v.isInitialized &&
        !v.isPlaying &&
        v.duration > Duration.zero &&
        v.position >= v.duration - const Duration(milliseconds: 250)) {
      final settings = ref.read(settingsProvider);
      if (settings.videoPlayList && _playlistIndex + 1 < widget.playlist.length) {
        _advancing = true;
        final nextIdx = _playlistIndex + 1;
        final next = widget.playlist[nextIdx].resolvedVideoTarget;
        _playlistIndex = nextIdx;
        _url = next.videoUrl ?? '';
        _objectId = next.videoObjectId;
        _statusId = next.mblogid.isNotEmpty ? next.mblogid : next.id;
        _cover = next.videoCover;
        _title = next.textRaw;
        unawaited(_initPlayer());
        return;
      }
      if (settings.flag('auto_close_video')) {
        _advancing = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) widget.onClose();
        });
        return;
      }
    }
    if (v.isPlaying != _lastIsPlaying ||
        v.aspectRatio != _lastAspectRatio ||
        v.hasError != _lastHasError ||
        v.isInitialized != _lastInitialized) {
      _lastIsPlaying = v.isPlaying;
      _lastAspectRatio = v.aspectRatio;
      _lastHasError = v.hasError;
      _lastInitialized = v.isInitialized;
      setState(() {});
    }
  }

  void _moveBy(Offset delta, Size screenSize, EdgeInsets padding) {
    const winW = 216.0;
    const winH = 122.0;
    final cur = _offsetNotifier.value;
    final nextX = (cur.dx + delta.dx)
        .clamp(8.0, (screenSize.width - winW - 8).clamp(8.0, 9999.0));
    final nextY = (cur.dy + delta.dy).clamp(
      padding.top + 8,
      (screenSize.height - winH - padding.bottom - 8).clamp(8.0, 9999.0),
    );
    _offsetNotifier.value = Offset(nextX, nextY);
  }

  @override
  Widget build(BuildContext context) {
    final floatingSlice = ref.watch(
      settingsProvider.select(
        (s) => (
          floatingVideoMove: s.floatingVideoMove,
          showVideoCloseFromLeft: s.showVideoCloseFromLeft,
        ),
      ),
    );
    final size = MediaQuery.sizeOf(context);
    final padding = MediaQuery.paddingOf(context);
    const winW = 216.0;
    const winH = 122.0;
    if (!_positioned) {
      _offsetNotifier.value = Offset(size.width - winW - 14, padding.top + 76);
      _positioned = true;
    }

    final directMove = floatingSlice.floatingVideoMove;
    final closeOnLeft = floatingSlice.showVideoCloseFromLeft;
    final c = _controller;

    final closeBtn = _MiniCornerButton(
      icon: Icons.close,
      tooltip: '关闭悬浮窗',
      onTap: widget.onClose,
    );
    final expandBtn = _MiniCornerButton(
      icon: Icons.open_in_full_rounded,
      tooltip: '全屏播放',
      onTap: () {
        final handedOff = _detachControllerForHandoff();
        widget.onExpand(
          _url,
          _objectId,
          _statusId,
          _cover,
          _title,
          _playlistIndex,
          handedOff,
        );
      },
    );

    final windowContent = Material(
      elevation: 10,
      borderRadius: BorderRadius.circular(10),
      clipBehavior: Clip.antiAlias,
      color: Colors.black,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          if (c == null || !_ready) return;
          c.value.isPlaying ? c.pause() : c.play();
        },
        onPanUpdate: directMove
            ? (details) => _moveBy(details.delta, size, padding)
            : null,
        onLongPressStart: !directMove
            ? (_) {
                _lastLongPressOffset = Offset.zero;
                setState(() => _longPressDragActive = true);
              }
            : null,
        onLongPressMoveUpdate: !directMove
            ? (details) {
                if (_longPressDragActive) {
                  final delta = FloatingVideoOverlay.computeLongPressDragDelta(
                    details.offsetFromOrigin,
                    _lastLongPressOffset,
                  );
                  _lastLongPressOffset = details.offsetFromOrigin;
                  _moveBy(delta, size, padding);
                }
              }
            : null,
        onLongPressEnd: !directMove
            ? (_) {
                _lastLongPressOffset = Offset.zero;
                setState(() => _longPressDragActive = false);
              }
            : null,
        onLongPressCancel: !directMove
            ? () {
                _lastLongPressOffset = Offset.zero;
                if (_longPressDragActive && mounted) {
                  setState(() => _longPressDragActive = false);
                }
              }
            : null,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (_ready && c != null)
              RepaintBoundary(
                child: Center(
                  child: AspectRatio(
                    aspectRatio: c.value.aspectRatio == 0
                        ? 16 / 9
                        : c.value.aspectRatio,
                    child: VideoPlayer(c),
                  ),
                ),
              )
            else if (_cover != null && _cover!.isNotEmpty)
              shareNetworkImage(_cover!, fit: BoxFit.cover),
              if (_error != null)
                Center(
                  child: Text(
                    _error!,
                    style: const TextStyle(color: Colors.white70, fontSize: 11.5),
                  ),
                )
              else if (!_ready)
                const Center(
                  child: SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white70,
                    ),
                  ),
                )
              else if (c != null && !c.value.isPlaying)
                Center(
                  child: Container(
                    width: 34,
                    height: 34,
                    decoration: BoxDecoration(
                      color: Colors.black45,
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.play_arrow_rounded,
                      color: Colors.white,
                      size: 22,
                    ),
                  ),
                ),
              Positioned(
                top: 4,
                left: 4,
                right: 4,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: closeOnLeft
                      ? [closeBtn, expandBtn]
                      : [expandBtn, closeBtn],
                ),
              ),
              if (!directMove && _longPressDragActive)
                Positioned(
                  bottom: 4,
                  left: 0,
                  right: 0,
                  child: Center(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: ShareColors.accent.withValues(alpha: 0.85),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: const Text(
                        '拖动中',
                        style: TextStyle(color: Colors.white, fontSize: 10),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      );

    return ValueListenableBuilder<Offset>(
      valueListenable: _offsetNotifier,
      child: windowContent,
      builder: (context, offset, child) => Stack(
        children: [
          Positioned(
            left: offset.dx,
            top: offset.dy,
            width: winW,
            height: winH,
            child: child!,
          ),
        ],
      ),
    );
  }
}

class _MiniCornerButton extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  const _MiniCornerButton({
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Tooltip(
        message: tooltip,
        child: Container(
          width: 24,
          height: 24,
          decoration: BoxDecoration(
            color: Colors.black54,
            shape: BoxShape.circle,
          ),
          child: Icon(icon, size: 14, color: Colors.white),
        ),
      ),
    );
  }
}
