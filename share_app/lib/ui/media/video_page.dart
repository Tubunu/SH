import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:video_player/video_player.dart';

import '../../core/api.dart';
import '../../core/image_disk_cache.dart';
import '../../core/models.dart';
import '../../core/network_status.dart';
import '../../core/settings.dart';
import '../../core/share_core.dart';
import '../app_theme.dart';
import '../common/in_app_web_page.dart';
import '../common/share_actions.dart';
import '../widgets/liquid_glass.dart';
import 'floating_video_overlay.dart';

typedef VideoResolveResult = ({
  List<String> candidates,
  List<({String label, String url})> qualities,
  String? activeQualityLabel,
  String? updatedUrl,
  String? updatedObjectId,
  String? updatedCover,
  bool refreshedStatus,
});

/// Full-screen player for Weibo videos — `MediaPlayerActivity` 的等价实现。
///
/// 手势对齐原版：单击显隐控件、双击播放/暂停、横滑调进度、长按 2 倍速；
/// 右下角可选 0.5×–2× 倍速，点击视频进入全屏播放器后立即自动播放。
class VideoPage extends ConsumerStatefulWidget {
  final String url;
  final String? objectId;
  final String? statusId;
  final String? cover;
  final String? title;
  final List<Status> playlist;
  final int playlistIndex;
  final bool bypassFloating;
  final VideoPlayerController? transferredController;

  const VideoPage({
    super.key,
    required this.url,
    this.objectId,
    this.statusId,
    this.cover,
    this.title,
    this.playlist = const [],
    this.playlistIndex = 0,
    this.bypassFloating = false,
    this.transferredController,
  });

  static bool isPlayableMediaUrl(String url) =>
      _VideoPageState._isPlayableMediaUrl(url);

  /// Detects signed Weibo video CDN URLs (`Expires=<unixSec>`) that have
  /// already expired so cached timeline cards skip straight to fresh stream lookup.
  static bool isExpiredSignedUrl(String url, {DateTime? now}) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null) return false;
    final rawExp = uri.queryParameters['Expires'] ?? uri.queryParameters['expires'];
    if (rawExp == null || rawExp.isEmpty) return false;
    final expSec = int.tryParse(rawExp);
    if (expSec == null || expSec <= 0) return false;
    final nowSec = (now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000;
    return nowSec >= expSec - 30;
  }

  /// Resolves ordered playable video stream candidates across:
  /// 1) `videoPlayback(objectId)` quality map
  /// 2) non-expired direct playable [url]
  /// 3) fresh `WeiboApi.status(statusId)` + its `objectId` when [candidates] are
  ///    empty or [forceStatusRefresh] is requested (mirrors opening detail first).
  static Future<VideoResolveResult> resolvePlaybackCandidates({
    required String url,
    String? objectId,
    String? statusId,
    required AppSettings settings,
    bool isWifi = false,
    bool forceStatusRefresh = false,
    Future<Map<String, dynamic>> Function(String oid)? fetchPlayback,
    Future<Status> Function(String sid)? fetchStatus,
  }) async {
    final preferHttps = settings.videoDns || settings.httpDns;
    final candidates = <String>[];
    List<({String label, String url})> qualities = const [];
    String? activeQualityLabel;
    String? updatedUrl;
    String? updatedObjectId;
    String? updatedCover;
    var refreshedStatus = false;

    final qualityChoice = settings.choiceOf('video_play_quality');
    final playbackFn = fetchPlayback ?? ShareCore.instance.videoPlayback;
    final statusFn = fetchStatus ?? WeiboApi.instance.status;

    Future<void> collectFromPlayback(String oid) async {
      try {
        final playback = await playbackFn(oid).timeout(const Duration(seconds: 6));
        final qList = _VideoPageState._extractLabeledQualities(playback);
        if (qList.isNotEmpty) {
          final ordered = orderQualitiesForSettings(
            qList,
            choice: qualityChoice,
            isWifi: isWifi,
          );
          if (qualities.isEmpty) {
            qualities = qList;
            activeQualityLabel = ordered.first.label;
          }
          for (final q in ordered) {
            _VideoPageState._addProtocolVariants(candidates, q.url,
                preferHttps: preferHttps);
          }
        }
        for (final u in _VideoPageState._extractFromPlaybackMap(playback)) {
          _VideoPageState._addProtocolVariants(candidates, u,
              preferHttps: preferHttps);
        }
      } catch (_) {}
    }

    final initialOid = objectId?.trim() ?? '';
    if (!forceStatusRefresh && initialOid.isNotEmpty) {
      await collectFromPlayback(initialOid);
    }

    final trimmedUrl = url.trim();
    final directIsPlayable = _VideoPageState._isPlayableMediaUrl(trimmedUrl);
    final directIsExpired = directIsPlayable && isExpiredSignedUrl(trimmedUrl);
    if (!forceStatusRefresh && directIsPlayable && !directIsExpired) {
      _VideoPageState._addProtocolVariants(candidates, trimmedUrl,
          preferHttps: preferHttps);
    }

    final sid = statusId?.trim() ?? '';
    if (sid.isNotEmpty && (candidates.isEmpty || forceStatusRefresh)) {
      try {
        refreshedStatus = true;
        final fresh = await statusFn(sid).timeout(const Duration(seconds: 8));
        final target = fresh.resolvedVideoTarget;
        final freshOid = target.videoObjectId?.trim() ?? '';
        final freshUrl = target.videoUrl?.trim() ?? '';
        if (freshOid.isNotEmpty) {
          updatedObjectId = freshOid;
          if (forceStatusRefresh || freshOid != initialOid) {
            await collectFromPlayback(freshOid);
          }
        }
        if (_VideoPageState._isPlayableMediaUrl(freshUrl) &&
            !isExpiredSignedUrl(freshUrl)) {
          updatedUrl = freshUrl;
          _VideoPageState._addProtocolVariants(candidates, freshUrl,
              preferHttps: preferHttps);
        }
        if ((target.videoCover ?? '').isNotEmpty) {
          updatedCover = target.videoCover;
        }
      } catch (_) {}
    }

    // Only keep an expired CDN URL as an absolute last resort if refresh produced nothing.
    if (candidates.isEmpty && directIsPlayable) {
      _VideoPageState._addProtocolVariants(candidates, trimmedUrl,
          preferHttps: preferHttps);
    }

    return (
      candidates: candidates,
      qualities: qualities,
      activeQualityLabel: activeQualityLabel,
      updatedUrl: updatedUrl,
      updatedObjectId: updatedObjectId,
      updatedCover: updatedCover,
      refreshedStatus: refreshedStatus,
    );
  }

  static List<({String label, String url})> extractLabeledQualities(
    Map<String, dynamic> map,
  ) =>
      _VideoPageState._extractLabeledQualities(map);

  static List<String> extractPlayableUrls(Map<String, dynamic> map) =>
      _VideoPageState._extractFromPlaybackMap(map);

  @visibleForTesting
  static List<({String label, String url})> extractLabeledQualitiesForTest(
    Map<String, dynamic> map,
  ) =>
      extractLabeledQualities(map);

  @visibleForTesting
  static List<String> extractPlayableUrlsForTest(Map<String, dynamic> map) =>
      extractPlayableUrls(map);

  static void collectVariants(
    List<String> out,
    String raw, {
    bool preferHttps = false,
  }) =>
      _VideoPageState._addProtocolVariants(out, raw, preferHttps: preferHttps);

  static List<({String label, String url})> orderQualitiesForSettings(
    List<({String label, String url})> qualities, {
    required int choice,
    required bool isWifi,
  }) {
    final preferredRank = _VideoPageState._preferredRankForChoice(
      choice,
      isWifi: isWifi,
    );
    final ordered = List<({String label, String url})>.from(qualities)
      ..sort((a, b) {
        int rankOf(String lbl) => switch (lbl) {
              '超清' => 1,
              '高清' => 2,
              '标清' => 3,
              '流畅' => 4,
              _ => 5,
            };
        return (rankOf(a.label) - preferredRank)
            .abs()
            .compareTo((rankOf(b.label) - preferredRank).abs());
      });
    return ordered;
  }

  @override
  ConsumerState<VideoPage> createState() => _VideoPageState();
}

class _VideoPageState extends ConsumerState<VideoPage> {
  static const Map<String, String> _httpHeaders = {
    'Referer': 'https://weibo.com/',
    'User-Agent':
        'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Mobile Safari/537.36',
  };

  VideoPlayerController? _controller;
  bool _handedOffToOverlay = false;
  bool _consumedTransferredController = false;
  bool _ready = false;
  bool _showChrome = true;
  bool _autoClosing = false;
  String? _error;

  late String _activeUrl = widget.url;
  late String? _activeObjectId = widget.objectId;
  late String? _activeStatusId = widget.statusId;
  late String? _activeCover = widget.cover;
  late String? _activeTitle = widget.title;
  late int _playlistIndex = widget.playlistIndex;
  bool _enteredFullscreen = false;

  double _speed = 1;
  bool _longPressBoost = false;
  List<({String label, String url})> _qualities = const [];
  List<String> _resolvedCandidates = const [];
  String? _activeQualityLabel;
  String? _playingUrl;
  bool _downloading = false;
  double? _downloadProgress;

  /// 拖动进度时的临时位置（毫秒），null 表示没有在拖。
  double? _seekPreview;

  Timer? _chromeTimer;
  Timer? _hudTimer;
  String? _hud;

  @override
  void initState() {
    super.initState();
    final settings = ref.read(settingsProvider);
    if (settings.autoFullscreenVideo) {
      _enteredFullscreen = true;
      SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    }
    _init();
  }

  static bool _isPlayableMediaUrl(String url) {
    final lower = url.toLowerCase();
    if (!lower.startsWith('http')) return false;
    if (lower.contains('weibo.com/tv/show') ||
        lower.contains('video.weibo.com/show') ||
        lower.contains('h5.video.weibo.com/show')) {
      return false;
    }
    return lower.contains('.mp4') ||
        lower.contains('.m3u8') ||
        lower.contains('.mov') ||
        lower.contains('weibocdn.com') ||
        lower.contains('miaopai') ||
        lower.contains('f.video.');
  }

  static void _addProtocolVariants(
    List<String> out,
    String raw, {
    bool preferHttps = false,
  }) {
    var u = raw.trim();
    if (u.isEmpty) return;
    if (u.startsWith('//')) u = 'https:$u';
    if (!u.startsWith('http')) return;
    if (preferHttps && u.startsWith('http://')) {
      final https = 'https://${u.substring(7)}';
      if (!out.contains(https)) out.add(https);
    }
    if (!out.contains(u)) out.add(u);
    if (!preferHttps && u.startsWith('http://')) {
      final https = 'https://${u.substring(7)}';
      if (!out.contains(https)) out.add(https);
    } else if (u.startsWith('https://')) {
      final http = 'http://${u.substring(8)}';
      if (!out.contains(http)) out.add(http);
    }
  }

  static int? _rankForLabel(String text) {
    final lower = text.toLowerCase();
    if (lower.contains('1080') || lower.contains('超清')) return 1;
    if (lower.contains('720') || lower.contains('高清')) return 2;
    if (lower.contains('480') || lower.contains('5_5') || lower.contains('标清') || lower == 'hd') {
      return 3;
    }
    if (lower.contains('360') || lower.contains('sd') || lower.contains('ld') || lower.contains('流畅')) {
      return 4;
    }
    return null;
  }

  static String _labelForRank(int rank) => switch (rank) {
        1 => '超清',
        2 => '高清',
        3 => '标清',
        _ => '流畅',
      };

  static List<({String label, String url})> _extractLabeledQualities(
    Map<String, dynamic> map,
  ) {
    final ordered = <({int rank, String label, String url})>[];
    final seenUrls = <String>{};

    void record(int rank, String label, dynamic raw) {
      if (raw is! String) return;
      final trimmed = raw.trim();
      if (!_isPlayableMediaUrl(trimmed)) return;
      final normalized =
          trimmed.startsWith('//') ? 'https:$trimmed' : trimmed;
      if (seenUrls.add(normalized)) {
        ordered.add((rank: rank, label: label, url: normalized));
      }
    }

    void scan(dynamic node) {
      if (node is List) {
        for (final item in node) {
          scan(item);
        }
      } else if (node is Map) {
        if (_isSilentOrSplitPlaybackMap(node)) return;
        final playInfo = node['play_info'];
        if (playInfo is Map) {
          final meta = node['meta'] is Map ? node['meta'] as Map : const {};
          final tag = '${meta['quality_label'] ?? meta['quality_class'] ?? meta['label'] ?? playInfo['quality_label'] ?? ''}';
          final rank = _rankForLabel(tag);
          if (rank != null) {
            record(rank, _labelForRank(rank), playInfo['url']);
          }
        }
        record(1, '超清', node['mp4_1080p_mp4'] ?? node['1080p'] ?? node['1080']);
        record(
          2,
          '高清',
          node['mp4_720p_mp4'] ?? node['stream_url_hd'] ?? node['720p'] ?? node['720'],
        );
        record(
          3,
          '标清',
          node['mp4_hd_mp4'] ?? node['inch_5_5_mp4_hd'] ?? node['stream_url'] ?? node['480p'],
        );
        record(
          4,
          '流畅',
          node['mp4_sd_mp4'] ?? node['mp4_ld_mp4'] ?? node['360p'],
        );
        for (final v in node.values) {
          scan(v);
        }
      }
    }

    scan(map);
    ordered.sort((a, b) => a.rank.compareTo(b.rank));
    final dedupLabels = <String>{};
    final result = <({String label, String url})>[];
    for (final q in ordered) {
      if (dedupLabels.add(q.label)) {
        result.add((label: q.label, url: q.url));
      }
    }
    return result;
  }

  static int _preferredRankForChoice(int choice, {required bool isWifi}) {
    return switch (choice) {
      1 => 1, // 超清
      2 => 2, // 高清
      3 => 3, // 标清
      4 => 4, // 流畅
      5 => isWifi ? 2 : 3, // 自动：Wi-Fi 高清，移动网络标清
      _ => 3,
    };
  }

  static bool _isSilentOrSplitPlaybackMap(Map node) {
    final playInfo = node['play_info'];
    final info = playInfo is Map ? playInfo : node;
    final meta = node['meta'] is Map ? node['meta'] as Map : const {};
    final mime = '${info['mime'] ?? ''}'.toLowerCase();
    if (mime.startsWith('audio/')) return true;
    final protocol = '${info['protocol'] ?? meta['transcode_type'] ?? ''}'.toLowerCase();
    if (protocol.contains('dash')) return true;
    final label = '${meta['label'] ?? meta['quality_label'] ?? ''}'.toLowerCase();
    if (label.contains('dash')) return true;
    final audioChannels = info['audio_channels'];
    if (audioChannels is num && audioChannels == 0) return true;
    if (info['has_audio'] == false) return true;
    return false;
  }

  static List<String> _extractFromPlaybackMap(Map<String, dynamic> map) {
    final urls = <String>[];
    void scan(dynamic node) {
      if (node is String) {
        if (_isPlayableMediaUrl(node)) _addProtocolVariants(urls, node);
      } else if (node is List) {
        for (final item in node) {
          scan(item);
        }
      } else if (node is Map) {
        if (_isSilentOrSplitPlaybackMap(node)) return;
        for (final preferred in const [
          'mp4_720p_mp4',
          'mp4_hd_mp4',
          'inch_5_5_mp4_hd',
          'mp4_sd_mp4',
          'mp4_ld_mp4',
          'stream_url_hd',
          'stream_url',
          'url',
          'urls',
          'data',
          'media_info',
        ]) {
          if (node.containsKey(preferred)) scan(node[preferred]);
        }
        for (final v in node.values) {
          scan(v);
        }
      }
    }

    scan(map);
    return urls;
  }

  String? get _fallbackWebUrl {
    final oid = _activeObjectId?.trim();
    if (oid != null && oid.isNotEmpty) {
      return 'https://h5.video.weibo.com/show/$oid';
    }
    var u = _activeUrl.trim();
    if (u.startsWith('//')) u = 'https:$u';
    if (u.startsWith('http') && !_isPlayableMediaUrl(u)) return u;
    return null;
  }

  Future<void> _init() async {
    setState(() {
      _error = null;
      _ready = false;
      _autoClosing = false;
    });

    final settings = ref.read(settingsProvider);
    final qualityChoice = settings.choiceOf('video_play_quality');
    final isWifi = qualityChoice == 5 ? NetworkStatus.instance.isWifi : false;

    // 1. Adopt an already-playing controller handed off from FloatingVideoOverlay (0ms transition).
    // Consume widget.transferredController at most once so playlist auto-advance or Retry never
    // re-adopts the previous (or already disposed) controller.
    VideoPlayerController? leased;
    if (!_consumedTransferredController && widget.transferredController != null) {
      _consumedTransferredController = true;
      leased = widget.transferredController;
    } else {
      leased = FloatingVideoOverlay.claimControllerForFullscreen(_activeUrl);
    }
    if (leased != null && leased.value.isInitialized) {
      _controller = leased;
      _playingUrl = _activeUrl;
      _resetTickTracking();
      leased.addListener(_onTick);
      if (mounted) {
        setState(() {
          _ready = true;
          _error = null;
        });
        _scheduleChromeHide();
      }
      // Populate quality options in background without interrupting playback.
      unawaited(_resolveQualitiesInBackground(settings, isWifi));
      return;
    }

    // 2. Fast-start path: if we already have a non-expired direct MP4 stream URL,
    // start buffering/playing immediately while fetching multi-quality metadata in parallel.
    final directUrl = _activeUrl.trim();
    final tried = <String>{};
    if (VideoPage.isPlayableMediaUrl(directUrl) &&
        !VideoPage.isExpiredSignedUrl(directUrl)) {
      final fastCandidates = <String>[];
      _addProtocolVariants(
        fastCandidates,
        directUrl,
        preferHttps: settings.videoDns || settings.httpDns,
      );
      final bgResolve = VideoPage.resolvePlaybackCandidates(
        url: _activeUrl,
        objectId: _activeObjectId,
        statusId: _activeStatusId,
        settings: settings,
        isWifi: isWifi,
      );
      final fastErr = await _tryPlayCandidates(fastCandidates, tried);
      if (!mounted) return;
      if (_ready) {
        unawaited(
          bgResolve.then((resolved) {
            if (mounted) setState(() => _applyResolvedMeta(resolved));
          }).catchError((_) {}),
        );
        return;
      }
      // Direct URL failed (e.g. CDN error): fall through to the already-started resolver.
      final resolved = await bgResolve;
      if (!mounted) return;
      _applyResolvedMeta(resolved);
      Object? lastError = await _tryPlayCandidates(resolved.candidates, tried) ?? fastErr;
      if (!mounted || _ready) return;
      if (!resolved.refreshedStatus && (_activeStatusId?.trim().isNotEmpty ?? false)) {
        final refreshed = await VideoPage.resolvePlaybackCandidates(
          url: _activeUrl,
          objectId: _activeObjectId,
          statusId: _activeStatusId,
          settings: settings,
          isWifi: isWifi,
          forceStatusRefresh: true,
        );
        if (!mounted) return;
        _applyResolvedMeta(refreshed);
        final retryErr = await _tryPlayCandidates(refreshed.candidates, tried);
        lastError = retryErr ?? lastError;
        if (!mounted || _ready) return;
      }
      setState(() {
        _error = lastError != null ? '视频加载失败：$lastError' : '该视频暂无可播放流';
      });
      return;
    }

    final resolved = await VideoPage.resolvePlaybackCandidates(
      url: _activeUrl,
      objectId: _activeObjectId,
      statusId: _activeStatusId,
      settings: settings,
      isWifi: isWifi,
    );
    if (!mounted) return;
    _applyResolvedMeta(resolved);

    Object? lastError = await _tryPlayCandidates(resolved.candidates, tried);
    if (!mounted) return;
    if (_ready) return;

    // If stale timeline stream failed/timed out and we didn't refresh Status yet,
    // fetch fresh Status metadata just like opening StatusDetailPage first.
    if (!resolved.refreshedStatus && (_activeStatusId?.trim().isNotEmpty ?? false)) {
      final refreshed = await VideoPage.resolvePlaybackCandidates(
        url: _activeUrl,
        objectId: _activeObjectId,
        statusId: _activeStatusId,
        settings: settings,
        isWifi: isWifi,
        forceStatusRefresh: true,
      );
      if (!mounted) return;
      _applyResolvedMeta(refreshed);
      final retryErr = await _tryPlayCandidates(refreshed.candidates, tried);
      lastError = retryErr ?? lastError;
      if (!mounted || _ready) return;
    }

    setState(() {
      _error = lastError != null ? '视频加载失败：$lastError' : '该视频暂无可播放流';
    });
  }

  Future<void> _resolveQualitiesInBackground(
    AppSettings settings,
    bool isWifi,
  ) async {
    try {
      final resolved = await VideoPage.resolvePlaybackCandidates(
        url: _activeUrl,
        objectId: _activeObjectId,
        statusId: _activeStatusId,
        settings: settings,
        isWifi: isWifi,
      );
      if (mounted) {
        setState(() => _applyResolvedMeta(resolved));
      }
    } catch (_) {}
  }

  void _applyResolvedMeta(VideoResolveResult resolved) {
    if (resolved.candidates.isNotEmpty) {
      _resolvedCandidates = resolved.candidates;
    }
    if (resolved.qualities.isNotEmpty) {
      _qualities = resolved.qualities;
      _activeQualityLabel = resolved.activeQualityLabel;
    }
    if ((resolved.updatedObjectId ?? '').isNotEmpty) {
      _activeObjectId = resolved.updatedObjectId;
    }
    if ((resolved.updatedUrl ?? '').isNotEmpty) {
      _activeUrl = resolved.updatedUrl!;
    }
    if ((resolved.updatedCover ?? '').isNotEmpty && (_activeCover ?? '').isEmpty) {
      _activeCover = resolved.updatedCover;
    }
  }

  Future<Object?> _tryPlayCandidates(
    List<String> candidates,
    Set<String> tried,
  ) async {
    Object? lastError;
    for (final url in candidates) {
      if (!mounted) return lastError;
      if (!tried.add(url)) continue;
      VideoPlayerController? controller;
      try {
        controller = VideoPlayerController.networkUrl(
          Uri.parse(url),
          httpHeaders: _httpHeaders,
          videoPlayerOptions: VideoPlayerOptions(mixWithOthers: false),
        );
        await controller.initialize().timeout(const Duration(seconds: 8));
        if (!mounted) {
          await controller.dispose();
          return lastError;
        }
        final prev = _controller;
        _controller = controller;
        _playingUrl = url;
        prev?.removeListener(_onTick);
        await prev?.dispose();
        _resetTickTracking();
        controller.addListener(_onTick);
        await controller.setVolume(1.0);
        await controller.play();
        if (!mounted) return null;
        setState(() {
          _ready = true;
          _error = null;
        });
        _scheduleChromeHide();
        return null;
      } catch (e) {
        lastError = e;
        await controller?.dispose();
      }
    }
    return lastError;
  }

  bool _lastIsPlaying = false;
  bool _lastIsBuffering = false;
  bool _lastHasError = false;
  bool _lastInitialized = false;
  double _lastAspectRatio = 0;

  void _resetTickTracking() {
    _lastIsPlaying = false;
    _lastIsBuffering = false;
    _lastHasError = false;
    _lastInitialized = false;
    _lastAspectRatio = 0;
  }

  void _onTick() {
    if (!mounted) return;
    final c = _controller;
    if (c == null) return;
    final v = c.value;
    if (!_autoClosing &&
        v.isInitialized &&
        !v.isPlaying &&
        v.duration > Duration.zero &&
        v.position >= v.duration - const Duration(milliseconds: 250)) {
      final settings = ref.read(settingsProvider);
      if (settings.videoPlayList && _playlistIndex + 1 < widget.playlist.length) {
        _autoClosing = true;
        final nextIdx = _playlistIndex + 1;
        final next = widget.playlist[nextIdx].resolvedVideoTarget;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          _playlistIndex = nextIdx;
          _activeUrl = next.videoUrl ?? '';
          _activeObjectId = next.videoObjectId;
          _activeStatusId = next.mblogid.isNotEmpty ? next.mblogid : next.id;
          _activeCover = next.videoCover;
          _activeTitle = next.textRaw;
          _flashHud('即将播放下一个视频 (${nextIdx + 1}/${widget.playlist.length})');
          unawaited(_init());
        });
        return;
      }
      if (settings.flag('auto_close_video')) {
        _autoClosing = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) Navigator.of(context).maybePop();
        });
        return;
      }
    }
    if (v.isPlaying != _lastIsPlaying ||
        v.isBuffering != _lastIsBuffering ||
        v.hasError != _lastHasError ||
        v.isInitialized != _lastInitialized ||
        v.aspectRatio != _lastAspectRatio) {
      _lastIsPlaying = v.isPlaying;
      _lastIsBuffering = v.isBuffering;
      _lastHasError = v.hasError;
      _lastInitialized = v.isInitialized;
      _lastAspectRatio = v.aspectRatio;
      setState(() {});
    }
  }

  @override
  void dispose() {
    if (_enteredFullscreen) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      ref.read(settingsProvider).applyPreferredOrientation();
    }
    _chromeTimer?.cancel();
    _hudTimer?.cancel();
    _controller?.removeListener(_onTick);
    if (!_handedOffToOverlay) {
      _controller?.dispose();
    }
    super.dispose();
  }

  void _scheduleChromeHide() {
    _chromeTimer?.cancel();
    if (!_showChrome) return;
    _chromeTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _showChrome = false);
    });
  }

  void _togglePlay() {
    final controller = _controller;
    if (controller == null || !_ready) return;
    setState(() {
      controller.value.isPlaying ? controller.pause() : controller.play();
    });
    _flashHud(controller.value.isPlaying ? null : '已暂停');
  }

  void _flashHud(String? text, {Duration duration = const Duration(milliseconds: 700)}) {
    _hudTimer?.cancel();
    if (!mounted) return;
    setState(() => _hud = text);
    if (text == null) return;
    _hudTimer = Timer(duration, () {
      if (mounted) setState(() => _hud = null);
    });
  }

  Future<void> _pickSpeed() async {
    const speeds = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0];
    final picked = await showShareGlassBottomSheet<double>(
      context: context,
      classicBackgroundColor: ShareColors.cardBg,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
              child: Row(
                children: [
                  Text('播放速度',
                      style: TextStyle(fontSize: 13, color: ShareColors.textSecondary)),
                ],
              ),
            ),
            for (final speed in speeds)
              ListTile(
                dense: true,
                title: Text('${speed}x', style: const TextStyle(fontSize: 15)),
                trailing: (_speed == speed)
                    ? Icon(Icons.check, size: 18, color: ShareColors.accent)
                    : null,
                onTap: () => Navigator.pop(ctx, speed),
              ),
          ],
        ),
      ),
    );
    if (picked == null) return;
    await _setSpeed(picked);
  }

  Future<void> _pickQuality() async {
    if (_qualities.length < 2) return;
    final picked = await showShareGlassBottomSheet<({String label, String url})>(
      context: context,
      classicBackgroundColor: ShareColors.cardBg,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
              child: Row(
                children: [
                  Text('视频清晰度',
                      style: TextStyle(fontSize: 13, color: ShareColors.textSecondary)),
                ],
              ),
            ),
            for (final q in _qualities)
              ListTile(
                dense: true,
                title: Text(q.label, style: const TextStyle(fontSize: 15)),
                trailing: (_activeQualityLabel == q.label)
                    ? Icon(Icons.check, size: 18, color: ShareColors.accent)
                    : null,
                onTap: () => Navigator.pop(ctx, q),
              ),
          ],
        ),
      ),
    );
    if (picked == null || picked.label == _activeQualityLabel) return;

    final prev = _controller;
    final resumePos = prev?.value.position ?? Duration.zero;
    final wasPlaying = prev?.value.isPlaying ?? true;

    final urls = <String>[];
    _addProtocolVariants(urls, picked.url);
    for (final u in urls) {
      VideoPlayerController? nextCtrl;
      try {
        nextCtrl = VideoPlayerController.networkUrl(
          Uri.parse(u),
          httpHeaders: _httpHeaders,
          videoPlayerOptions: VideoPlayerOptions(mixWithOthers: false),
        );
        await nextCtrl.initialize();
        if (!mounted) {
          await nextCtrl.dispose();
          return;
        }
        await nextCtrl.setVolume(1.0);
        await nextCtrl.setPlaybackSpeed(_speed);
        if (resumePos > Duration.zero && resumePos < nextCtrl.value.duration) {
          await nextCtrl.seekTo(resumePos);
        }
        if (wasPlaying) await nextCtrl.play();
        prev?.removeListener(_onTick);
        await prev?.dispose();
        _resetTickTracking();
        nextCtrl.addListener(_onTick);
        if (!mounted) {
          await nextCtrl.dispose();
          return;
        }
        setState(() {
          _controller = nextCtrl;
          _playingUrl = u;
          _activeQualityLabel = picked.label;
        });
        _flashHud('已切换 ${picked.label}');
        _scheduleChromeHide();
        return;
      } catch (_) {
        await nextCtrl?.dispose();
      }
    }
    if (mounted) _flashHud('切换清晰度失败');
  }

  Future<void> _setSpeed(double speed) async {
    _speed = speed;
    await _controller?.setPlaybackSpeed(speed);
    if (!mounted) return;
    _flashHud('${speed}x');
    _scheduleChromeHide();
  }

  Future<void> _downloadCurrentVideo() async {
    if (_downloading) return;
    final settings = ref.read(settingsProvider);

    List<String> collectValidCandidates({
      String? activeUrl,
      List<({String label, String url})>? qualities,
      List<String>? resolved,
    }) {
      final qList = qualities ?? _qualities;
      final activeLabel = _activeQualityLabel;
      final orderedHighest = VideoPage.orderQualitiesForSettings(
        qList,
        choice: 1,
        isWifi: true,
      );
      final raw = <String>[
        if (activeLabel != null)
          for (final q in qList)
            if (q.label == activeLabel) q.url,
        if ((activeUrl ?? _playingUrl ?? '').isNotEmpty) (activeUrl ?? _playingUrl!),
        for (final q in orderedHighest) q.url,
        ...(resolved ?? _resolvedCandidates),
        _activeUrl,
      ];
      return ShareActions.pickDownloadableVideoCandidates(raw)
          .where((u) => !VideoPage.isExpiredSignedUrl(u))
          .toList();
    }

    var candidates = collectValidCandidates();
    if (candidates.isEmpty && (_activeStatusId?.trim().isNotEmpty ?? false)) {
      final refreshed = await VideoPage.resolvePlaybackCandidates(
        url: _activeUrl,
        objectId: _activeObjectId,
        statusId: _activeStatusId,
        settings: settings,
        isWifi: true,
        forceStatusRefresh: true,
      );
      if (!mounted) return;
      _applyResolvedMeta(refreshed);
      candidates = collectValidCandidates(
        activeUrl: refreshed.updatedUrl,
        qualities: refreshed.qualities,
        resolved: refreshed.candidates,
      );
    }
    if (candidates.isEmpty) {
      _flashHud('该视频暂不支持直接下载');
      return;
    }

    setState(() {
      _downloading = true;
      _downloadProgress = null;
      _showChrome = true;
    });
    _chromeTimer?.cancel();
    try {
      final nameKey = (_activeObjectId?.isNotEmpty == true)
          ? _activeObjectId!
          : (_activeStatusId ?? '');
      final ok = await ShareActions.saveVideo(
        context,
        candidates.first,
        fallbackUrls: candidates.skip(1).toList(),
        name: (settings.samePhotoName && nameKey.isNotEmpty)
            ? ShareActions.deterministicImageName(nameKey)
            : null,
        label: '视频',
        settings: settings,
        onProgress: (received, total) {
          if (!mounted) return;
          final next = total > 0 ? (received / total).clamp(0.0, 1.0) : null;
          setState(() => _downloadProgress = next);
        },
      );
      if (mounted && ok) {
        _flashHud('视频已保存到相册');
      }
    } finally {
      if (mounted) {
        setState(() {
          _downloading = false;
          _downloadProgress = null;
        });
        _scheduleChromeHide();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    final disableGestures = ref.watch(settingsProvider).flag('video_controller_hide');

    return Scaffold(
      backgroundColor: Colors.black,
      body: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          setState(() => _showChrome = !_showChrome);
          _scheduleChromeHide();
        },
        onDoubleTap: _togglePlay,
        onLongPressStart: disableGestures
            ? null
            : (_) async {
                _longPressBoost = true;
                await _controller?.setPlaybackSpeed(2.0);
                if (mounted) _flashHud('2.0x 倍速中');
              },
        onLongPressEnd: disableGestures
            ? null
            : (_) async {
                if (!_longPressBoost) return;
                _longPressBoost = false;
                await _controller?.setPlaybackSpeed(_speed);
                if (mounted) _flashHud(null);
              },
        onHorizontalDragStart: disableGestures
            ? null
            : (details) {
                if (!_ready) return;
                setState(() {
                  _showChrome = true;
                  _seekPreview = _positionMs.toDouble();
                });
                _chromeTimer?.cancel();
              },
        onHorizontalDragUpdate: disableGestures
            ? null
            : (details) {
                if (_seekPreview == null) return;
                // 全屏宽度对应全片时长，手指移动的距离直接换算成时间。
                final width = MediaQuery.sizeOf(context).width;
                final delta = details.delta.dx / width * _durationMs;
                final next =
                    (_seekPreview! + delta * 1.6).clamp(0.0, _durationMs.toDouble());
                setState(() => _seekPreview = next);
              },
        onHorizontalDragEnd: disableGestures
            ? null
            : (_) async {
                final preview = _seekPreview;
                if (preview == null) return;
                await _controller?.seekTo(Duration(milliseconds: preview.round()));
                if (!mounted) return;
                setState(() => _seekPreview = null);
                _scheduleChromeHide();
              },
        child: Stack(
          fit: StackFit.expand,
          alignment: Alignment.center,
          children: [
            if (_error != null)
              Center(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 32),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        _error!,
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: Colors.white70, fontSize: 13.5),
                      ),
                      const SizedBox(height: 16),
                      Wrap(
                        spacing: 12,
                        runSpacing: 8,
                        alignment: WrapAlignment.center,
                        children: [
                          OutlinedButton(
                            style: OutlinedButton.styleFrom(
                              foregroundColor: Colors.white,
                              side: const BorderSide(color: Colors.white54),
                            ),
                            onPressed: _init,
                            child: const Text('重试'),
                          ),
                          if (_fallbackWebUrl != null)
                            FilledButton(
                              onPressed: () {
                                Navigator.of(context).pushReplacement(
                                  MaterialPageRoute(
                                    builder: (_) => InAppWebPage(
                                      url: _fallbackWebUrl!,
                                      title: (widget.title ?? '').isNotEmpty
                                          ? widget.title!
                                          : '视频播放',
                                    ),
                                  ),
                                );
                              },
                              child: const Text('在网页中播放'),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              )
            else if (!_ready || controller == null)
              Positioned.fill(
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (_activeCover != null && _activeCover!.isNotEmpty)
                      Positioned.fill(
                        child: shareNetworkImage(
                          _activeCover!,
                          fit: BoxFit.contain,
                          headers: _httpHeaders,
                          errorBuilder: (_, _, _) => const SizedBox.shrink(),
                        ),
                      ),
                    const Center(
                      child: SizedBox(
                        width: 28,
                        height: 28,
                        child: CircularProgressIndicator(
                          strokeWidth: 2.2,
                          color: Colors.white70,
                        ),
                      ),
                    ),
                  ],
                ),
              )
            else
              Center(
                child: AspectRatio(
                  aspectRatio: controller.value.aspectRatio == 0
                      ? 16 / 9
                      : controller.value.aspectRatio,
                  child: VideoPlayer(controller),
                ),
              ),

            if (_ready && controller != null && controller.value.isBuffering)
              const Center(
                child: SizedBox(
                  width: 28,
                  height: 28,
                  child: CircularProgressIndicator(
                    strokeWidth: 2.2,
                    color: Colors.white70,
                  ),
                ),
              ),

            // 暂停时的大播放按钮
            if (_ready && controller != null && !controller.value.isPlaying && _hud == null)
              Center(
                child: GestureDetector(
                  onTap: _togglePlay,
                  child: Container(
                    width: 64,
                    height: 64,
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.45),
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(Icons.play_arrow_rounded,
                        color: Colors.white, size: 40),
                  ),
                ),
              ),

            if (_hud != null) Center(child: _hudPill(_hud!)),
            if (_downloading && _hud == null && _seekPreview == null)
              Center(
                child: _hudPill(
                  _downloadProgress != null
                      ? '正在下载 ${(_downloadProgress! * 100).round()}%'
                      : '正在下载视频…',
                ),
              ),
            if (_seekPreview != null)
              Center(
                child: _hudPill(
                  '${_fmt(Duration(milliseconds: _seekPreview!.round()))} / ${_fmt(Duration(milliseconds: _durationMs))}',
                ),
              ),

            if (_showChrome) ...[
              Positioned(
                top: MediaQuery.paddingOf(context).top + 4,
                left: 4,
                right: 4,
                child: Row(
                  children: [
                    IconButton(
                      icon: const Icon(Icons.arrow_back, color: Colors.white),
                      onPressed: () => Navigator.of(context).maybePop(),
                    ),
                    Expanded(
                      child: Text(
                        _activeTitle ?? '',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Colors.white, fontSize: 14),
                      ),
                    ),
                    IconButton(
                      tooltip: '保存视频到手机',
                      icon: _downloading
                          ? SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(
                                value: _downloadProgress,
                                strokeWidth: 2.2,
                                color: Colors.white,
                              ),
                            )
                          : const Icon(
                              Icons.download_rounded,
                              color: Colors.white,
                              size: 21,
                            ),
                      onPressed: _downloading ? null : _downloadCurrentVideo,
                    ),
                    IconButton(
                      tooltip: '悬浮窗播放',
                      icon: const Icon(Icons.picture_in_picture_alt_rounded,
                          color: Colors.white, size: 20),
                      onPressed: () {
                        final nav = Navigator.of(context);
                        final ctrl = _controller;
                        if (ctrl != null && ctrl.value.isInitialized) {
                          _handedOffToOverlay = true;
                          ctrl.removeListener(_onTick);
                          _controller = null;
                          _ready = false;
                        }
                        FloatingVideoOverlay.show(
                          context,
                          url: _playingUrl ?? _activeUrl,
                          objectId: _activeObjectId,
                          statusId: _activeStatusId,
                          cover: _activeCover,
                          title: _activeTitle,
                          playlist: widget.playlist,
                          playlistIndex: _playlistIndex,
                          existingController: _handedOffToOverlay ? ctrl : null,
                        );
                        nav.maybePop();
                      },
                    ),
                  ],
                ),
              ),
              if (_ready && controller != null)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: Container(
                    padding: EdgeInsets.fromLTRB(
                        12, 20, 12, MediaQuery.paddingOf(context).bottom + 10),
                    decoration: const BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [Colors.transparent, Colors.black54],
                      ),
                    ),
                    child: Row(
                      children: [
                        IconButton(
                          icon: Icon(
                            controller.value.isPlaying
                                ? Icons.pause
                                : Icons.play_arrow,
                            color: Colors.white,
                          ),
                          onPressed: _togglePlay,
                        ),
                        Expanded(
                          child: ValueListenableBuilder<VideoPlayerValue>(
                            valueListenable: controller,
                            builder: (context, value, _) {
                              final durMs = value.duration.inMilliseconds;
                              final posMs = _seekPreview?.round() ??
                                  value.position.inMilliseconds;
                              return Row(
                                children: [
                                  Text(
                                    _fmt(value.position),
                                    style: const TextStyle(color: Colors.white, fontSize: 12),
                                  ),
                                  Expanded(
                                    child: Slider(
                                      value: posMs.clamp(0, durMs).toDouble(),
                                      max: durMs.clamp(1, 1 << 31).toDouble(),
                                      activeColor: Colors.white,
                                      inactiveColor: Colors.white24,
                                      onChanged: (v) => _controller
                                          ?.seekTo(Duration(milliseconds: v.toInt())),
                                    ),
                                  ),
                                  Text(
                                    _fmt(value.duration),
                                    style: const TextStyle(color: Colors.white, fontSize: 12),
                                  ),
                                ],
                              );
                            },
                          ),
                        ),
                        if (_qualities.length >= 2)
                          TextButton(
                            onPressed: _pickQuality,
                            style: TextButton.styleFrom(
                              minimumSize: const Size(42, 32),
                              padding: const EdgeInsets.symmetric(horizontal: 6),
                            ),
                            child: Text(
                              _activeQualityLabel ?? '画质',
                              style: const TextStyle(color: Colors.white, fontSize: 12.5),
                            ),
                          ),
                        TextButton(
                          onPressed: _pickSpeed,
                          child: Text(
                            '${_speed}x',
                            style: const TextStyle(color: Colors.white, fontSize: 12.5),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }

  int get _positionMs => _seekPreview?.round() ??
      _controller?.value.position.inMilliseconds ??
      0;

  int get _durationMs => _controller?.value.duration.inMilliseconds ?? 0;

  Widget _hudPill(String text) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(18),
      ),
      child: Text(text, style: const TextStyle(color: Colors.white, fontSize: 13)),
    );
  }

  String _fmt(Duration d) {
    final m = d.inMinutes;
    final s = d.inSeconds % 60;
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }
}
