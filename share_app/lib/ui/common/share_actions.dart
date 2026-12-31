import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:gal/gal.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/api.dart';
import '../../core/dm.dart';
import '../../core/feedback.dart';
import '../../core/image_disk_cache.dart';
import '../../core/models.dart';
import '../../core/network_status.dart';
import '../../core/settings.dart';
import '../../core/share_core.dart';
import '../app_theme.dart';
import '../dm/dm_chat_page.dart';
import '../media/floating_video_overlay.dart';
import '../media/video_page.dart';
import '../widgets/liquid_glass.dart';
import 'in_app_web_page.dart';

/// 保存图片 / 系统分享 / 复制文本。
///
/// These are the three actions the original client puts behind a long-press on
/// any status card and inside `GalleryActivity`. They need no Weibo endpoint —
/// the image bytes come straight from `*.sinaimg.cn`, which is why they work
/// without a login.
class ShareActions {
  ShareActions._();

  static const _nonOriginalSegments = <String>[
    '/orj1080/',
    '/orj960/',
    '/orj480/',
    '/orj360/',
    '/large/',
    '/mw2000/',
    '/mw1024/',
    '/mw690/',
    '/bmiddle/',
    '/wap720/',
    '/wap360/',
    '/wap180/',
    '/thumb300/',
    '/thumb180/',
    '/thumb150/',
    '/thumbnail/',
    '/small/',
    '/square/',
  ];

  static const _thumbToHdSegments = <String>[
    '/orj480/',
    '/orj360/',
    '/mw690/',
    '/bmiddle/',
    '/wap720/',
    '/wap360/',
    '/wap180/',
    '/thumb300/',
    '/thumb180/',
    '/thumb150/',
    '/thumbnail/',
    '/small/',
    '/square/',
  ];

  /// 保存图片时默认保存原图 (`save_image_original`) 或加载质量选择「原图」时，
  /// 将微博图床尺寸段统一替换为 `/original/`。
  static String originalUrl(String url) {
    for (final size in _nonOriginalSegments) {
      if (url.contains(size)) {
        return url.replaceFirst(size, '/original/');
      }
    }
    return url;
  }

  /// 将小尺寸缩略图段升级为 `/large/`（保留 `/original/` 或 `/orj1080/` 等更高规格）。
  static String hdUrl(String url) {
    for (final size in _thumbToHdSegments) {
      if (url.contains(size)) {
        return url.replaceFirst(size, '/large/');
      }
    }
    return url;
  }

  /// 将微博图床地址转换为指定宽度的 `/wap{width}/` 缩略图（若原图为 GIF 且请求大于 360，保留动图尺寸）。
  static String thumbVariantUrl(String url, {int width = 360}) {
    for (final size in const [
      '/original/',
      '/mw2000/',
      '/orj1080/',
      '/orj960/',
      '/orj480/',
      '/orj360/',
      '/mw1024/',
      '/large/',
      '/mw690/',
      '/bmiddle/',
      '/wap720/',
      '/thumb300/',
      '/thumb180/',
      '/thumb150/',
      '/thumbnail/',
      '/small/',
      '/square/',
    ]) {
      if (url.contains(size)) {
        return url.replaceFirst(size, '/wap$width/');
      }
    }
    return url;
  }

  /// 根据「微博图片加载质量 (`download_image_quality`)」解析大图查看器最终加载地址。
  /// 1=无图 2=缩略图 3=高清图 4=原图 5=自动 6=仅Wi-Fi下加载
  static String galleryUrlForPic(
    Pic pic, {
    required int imageQuality,
    required bool isWifi,
    bool forceOriginal = false,
  }) {
    final base = pic.large ?? pic.url;
    if (forceOriginal || imageQuality == 4) {
      return originalUrl(base);
    }
    return switch (imageQuality) {
      2 => thumbVariantUrl(pic.url, width: 360),
      3 => hdUrl(base),
      5 || 6 => isWifi ? hdUrl(base) : thumbVariantUrl(base, width: 720),
      _ => base,
    };
  }

  /// Resolves the image download URL according to the configured settings
  /// (`save_image_original` and `download_image_quality`).
  static String downloadUrlForPic(
    Pic pic, {
    AppSettings? settings,
    bool? isWifi,
  }) {
    final effective = settings ?? const AppSettings();
    return galleryUrlForPic(
      pic,
      imageQuality: effective.imageQuality,
      isWifi: isWifi ?? NetworkStatus.instance.isWifi,
      forceOriginal: effective.saveImageOriginal,
    );
  }

  /// Opens a web link either in the in-app WebView or in an external browser
  /// (with optional Custom Tabs UI styling on Android), per `internal_app_browser`
  /// and `custom_tabs_ui`.
  static Future<void> openWebUrl(
    BuildContext context,
    String url, {
    String title = '网页',
    AppSettings? settings,
    bool allowNativeIntercept = true,
  }) async {
    final effective = settings ?? const AppSettings();
    if (!effective.internalAppBrowser) {
      final launched = await ShareCore.instance.openExternalUrl(
        url,
        useCustomTabs: effective.customTabsUi,
        toolbarColor: ShareColors.toolbarBg.toARGB32(),
      );
      if (launched || !context.mounted) return;
    }
    if (!context.mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => InAppWebPage(
          url: url,
          title: title,
          allowNativeIntercept: allowNativeIntercept,
        ),
      ),
    );
  }

  static Future<Uint8List?> _download(String url, {HttpClient? client}) async {
    if (ShareDiskImageCache.instance.isInitialized) {
      final cached = await ShareDiskImageCache.instance.getOrFetchBytes(url);
      if (cached != null && cached.isNotEmpty) return cached;
    }
    final ownsClient = client == null;
    final http = client ??
        (HttpClient()
          ..connectionTimeout = const Duration(seconds: 20)
          ..userAgent = 'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 '
              '(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36');
    try {
      final request = await http.getUrl(Uri.parse(url));
      request.headers.set('Referer', 'https://weibo.com/');
      final response = await request.close();
      if (response.statusCode != 200) {
        await response.drain<void>();
        return null;
      }
      final builder = BytesBuilder(copy: false);
      await response.forEach(builder.add);
      return builder.takeBytes();
    } catch (_) {
      return null;
    } finally {
      if (ownsClient) {
        http.close(force: true);
      }
    }
  }

  /// Deterministic filename derived from the CDN URL basename so re-saving
  /// the same photo overwrites/skips duplicates when `same_photo_name` is on.
  static String deterministicImageName(String url) {
    final uri = Uri.tryParse(url);
    final last = (uri != null && uri.pathSegments.isNotEmpty)
        ? uri.pathSegments.last
        : url.split('/').last.split('?').first;
    final stem = last.replaceFirst(RegExp(r'\.[a-zA-Z0-9]+$'), '').trim();
    final safe = stem.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '');
    if (safe.isNotEmpty) return 'share_$safe';
    return 'share_${url.hashCode.toUnsigned(32)}';
  }

  /// Writes one image into the system gallery. Returns `false` when permission
  /// was refused or the CDN did not answer, so the caller can show the truth.
  static Future<bool> saveImage(
    BuildContext context,
    String url, {
    bool original = false,
    bool deduplicateName = false,
    String? name,
  }) {
    final resolved = original ? originalUrl(url) : url;
    final effectiveName =
        name ?? (deduplicateName ? deterministicImageName(resolved) : null);
    return _saveResolved(context, resolved, name: effectiveName);
  }

  static Future<bool> _saveResolved(BuildContext context, String url, {String? name}) async {
    final granted = await Gal.hasAccess() || await Gal.requestAccess();
    if (!granted) {
      if (context.mounted) _toast(context, '没有相册权限，无法保存图片');
      return false;
    }
    final bytes = await _download(url);
    if (bytes == null) {
      if (context.mounted) _toast(context, '图片下载失败，请稍后再试');
      return false;
    }
    try {
      await Gal.putImageBytes(
        bytes,
        album: 'Share',
        name: name ?? 'share_${DateTime.now().millisecondsSinceEpoch}',
      );
      if (context.mounted) _toast(context, '已保存到相册');
      return true;
    } on GalException catch (e) {
      if (context.mounted) _toast(context, '保存失败：${e.type.message}');
      return false;
    }
  }

  static const _rejectedVideoMimePrefixes = <String>[
    'text/html',
    'text/plain',
    'application/json',
    'application/xml',
    'application/vnd.apple.mpegurl',
    'application/x-mpegurl',
  ];

  static bool _isHlsUrl(String url) {
    final lower = url.toLowerCase();
    return lower.contains('.m3u8') ||
        lower.contains('format=hls') ||
        lower.contains('mpegurl');
  }

  static bool _isDirectVideoExtUrl(String url) {
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? url.toLowerCase();
    return path.endsWith('.mp4') || path.endsWith('.mov');
  }

  /// Filters out non-HTTP and HLS playlist URLs, deduplicates, and prioritizes
  /// direct `.mp4`/`.mov` URLs ahead of other Weibo video CDN URLs.
  static List<String> pickDownloadableVideoCandidates(Iterable<String> urls) {
    final seen = <String>{};
    final direct = <String>[];
    final cdn = <String>[];
    for (final raw in urls) {
      final url = raw.trim();
      if (url.isEmpty) continue;
      final lower = url.toLowerCase();
      if (!lower.startsWith('http://') && !lower.startsWith('https://')) continue;
      if (_isHlsUrl(lower)) continue;
      if (!seen.add(url)) continue;
      if (_isDirectVideoExtUrl(url)) {
        direct.add(url);
      } else if (lower.contains('weibocdn.com') ||
          lower.contains('f.video.') ||
          lower.contains('miaopai')) {
        cdn.add(url);
      }
    }
    return [...direct, ...cdn];
  }

  /// Streams a remote video/file straight into [targetFile] without buffering the
  /// entire payload in memory, rejecting non-200 and non-media MIME responses.
  static Future<bool> downloadToFile(
    String url,
    File targetFile, {
    void Function(int received, int total)? onProgress,
    HttpClient? client,
  }) async {
    final ownsClient = client == null;
    final http = client ??
        (HttpClient()
          ..connectionTimeout = const Duration(seconds: 20)
          ..userAgent = 'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 '
              '(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36');
    IOSink? sink;
    try {
      final request = await http.getUrl(Uri.parse(url));
      request.headers.set('Referer', 'https://weibo.com/');
      final response = await request.close();
      if (response.statusCode != 200) {
        await response.drain<void>();
        return false;
      }
      final mime = response.headers.contentType?.mimeType.toLowerCase() ?? '';
      if (_rejectedVideoMimePrefixes.any(mime.startsWith)) {
        await response.drain<void>();
        return false;
      }

      final total = response.contentLength;
      var received = 0;
      var lastNotifyMs = 0;
      final sw = Stopwatch()..start();
      sink = targetFile.openWrite();
      await for (final chunk in response) {
        sink.add(chunk);
        received += chunk.length;
        if (onProgress != null) {
          final nowMs = sw.elapsedMilliseconds;
          if (nowMs - lastNotifyMs >= 120) {
            lastNotifyMs = nowMs;
            onProgress(received, total);
          }
        }
      }
      await sink.flush();
      await sink.close();
      sink = null;
      if (received <= 0) {
        if (await targetFile.exists()) {
          await targetFile.delete();
        }
        return false;
      }
      onProgress?.call(received, total > 0 ? total : received);
      return true;
    } catch (_) {
      try {
        await sink?.close();
      } catch (_) {}
      try {
        if (await targetFile.exists()) {
          await targetFile.delete();
        }
      } catch (_) {}
      return false;
    } finally {
      if (ownsClient) {
        http.close(force: true);
      }
    }
  }

  /// Downloads and saves a video / Live Photo clip into the system gallery
  /// using streaming disk writes so long videos never exhaust memory.
  static Future<bool> saveVideo(
    BuildContext context,
    String url, {
    List<String> fallbackUrls = const [],
    String? name,
    String label = '实况视频',
    AppSettings? settings,
    void Function(int received, int total)? onProgress,
    bool showStartToast = false,
  }) async {
    final granted = await Gal.hasAccess() || await Gal.requestAccess();
    if (!granted) {
      if (context.mounted) _toast(context, '没有相册权限，无法保存$label');
      return false;
    }
    final candidates = pickDownloadableVideoCandidates([url, ...fallbackUrls]);
    if (candidates.isEmpty) {
      if (context.mounted) _toast(context, '该$label暂不支持直接下载');
      return false;
    }
    if (showStartToast && context.mounted) {
      _toast(context, '正在下载$label…');
    }

    final dir = await getTemporaryDirectory();
    final safeName = name ?? 'share_video_${DateTime.now().millisecondsSinceEpoch}';
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20)
      ..userAgent = 'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 '
          '(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36';
    File? tempFile;
    var downloaded = false;
    try {
      for (final candidate in candidates) {
        final pathLower = Uri.tryParse(candidate)?.path.toLowerCase() ?? '';
        final ext = pathLower.endsWith('.mov') ? 'mov' : 'mp4';
        final file = File('${dir.path}/$safeName.$ext');
        tempFile = file;
        if (await downloadToFile(
          candidate,
          file,
          onProgress: onProgress,
          client: client,
        )) {
          downloaded = true;
          break;
        }
      }
    } finally {
      client.close(force: true);
    }

    if (!downloaded || tempFile == null) {
      if (context.mounted) _toast(context, '$label下载失败，请稍后再试');
      return false;
    }

    try {
      await Gal.putVideo(tempFile.path, album: 'Share');
      if (settings != null) {
        ShareFeedback.playSound(settings, ShareFeedback.soundVideoSaved);
      }
      if (context.mounted) _toast(context, '$label已保存到相册');
      return true;
    } on GalException catch (e) {
      if (context.mounted) _toast(context, '保存失败：${e.type.message}');
      return false;
    } catch (_) {
      if (context.mounted) _toast(context, '$label保存失败');
      return false;
    } finally {
      if (await tempFile.exists()) {
        try {
          await tempFile.delete();
        } catch (_) {}
      }
    }
  }

  /// Resolves fresh highest-quality downloadable MP4 URLs for a Weibo status
  /// video (handling expired timeline links and retweets) and saves to gallery.
  static Future<bool> saveStatusVideo(
    BuildContext context,
    Status status, {
    AppSettings? settings,
    void Function(int received, int total)? onProgress,
  }) async {
    final target = status.resolvedVideoTarget;
    final effectiveSettings = settings ?? const AppSettings();
    final granted = await Gal.hasAccess() || await Gal.requestAccess();
    if (!granted) {
      if (context.mounted) _toast(context, '没有相册权限，无法保存视频');
      return false;
    }

    final statusId = target.mblogid.isNotEmpty ? target.mblogid : target.id;
    List<String> buildCandidates(VideoResolveResult resolved) {
      final highestQualities = VideoPage.orderQualitiesForSettings(
        resolved.qualities,
        choice: 1,
        isWifi: true,
      );
      return pickDownloadableVideoCandidates([
        for (final q in highestQualities) q.url,
        ...resolved.candidates,
      ]).where((u) => !VideoPage.isExpiredSignedUrl(u)).toList();
    }

    var resolved = await VideoPage.resolvePlaybackCandidates(
      url: target.videoUrl ?? '',
      objectId: target.videoObjectId,
      statusId: statusId,
      settings: effectiveSettings,
      isWifi: true,
    );
    var candidates = buildCandidates(resolved);
    if (candidates.isEmpty &&
        !resolved.refreshedStatus &&
        statusId.trim().isNotEmpty) {
      resolved = await VideoPage.resolvePlaybackCandidates(
        url: target.videoUrl ?? '',
        objectId: target.videoObjectId,
        statusId: statusId,
        settings: effectiveSettings,
        isWifi: true,
        forceStatusRefresh: true,
      );
      candidates = buildCandidates(resolved);
    }
    if (candidates.isEmpty) {
      if (context.mounted) {
        _toast(context, '该视频暂不支持直接下载（仅提供流媒体）');
      }
      return false;
    }
    if (!context.mounted) return false;
    final name = effectiveSettings.samePhotoName
        ? deterministicImageName(target.videoObjectId ?? statusId)
        : null;
    return saveVideo(
      context,
      candidates.first,
      fallbackUrls: candidates.skip(1).toList(),
      name: name,
      label: '视频',
      settings: effectiveSettings,
      onProgress: onProgress,
      showStartToast: true,
    );
  }

  /// Long-press action sheet for feed video covers.
  static Future<void> showVideoLongPressMenu(
    BuildContext context,
    Status status, {
    AppSettings? settings,
  }) async {
    await showShareGlassBottomSheet<void>(
      context: context,
      classicBackgroundColor: ShareColors.cardBg,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 6),
            ListTile(
              leading: const Icon(Icons.download_rounded, size: 20),
              title: const Text('保存视频到手机'),
              onTap: () {
                Navigator.pop(ctx);
                saveStatusVideo(context, status, settings: settings);
              },
            ),
            ListTile(
              leading: const Icon(Icons.link_rounded, size: 20),
              title: const Text('复制微博链接'),
              onTap: () {
                Navigator.pop(ctx);
                copyText(context, statusLink(status), toast: '链接已复制');
              },
            ),
            const SizedBox(height: 6),
          ],
        ),
      ),
    );
  }

  /// Saves every picture of a status using a pooled [HttpClient], a single
  /// permission check, bounded 3-way concurrency, and one summary SnackBar.
  static Future<void> saveImages(
    BuildContext context,
    List<String> urls, {
    required bool original,
    bool deduplicateName = false,
  }) async {
    if (urls.isEmpty) return;
    final granted = await Gal.hasAccess() || await Gal.requestAccess();
    if (!granted) {
      if (context.mounted) _toast(context, '没有相册权限，无法保存图片');
      return;
    }
    if (!context.mounted) return;
    _toast(
      context,
      original
          ? '正在保存 ${urls.length} 张原图…'
          : '正在保存 ${urls.length} 张图片…',
    );
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20)
      ..userAgent = 'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 '
          '(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36';
    final downloaded = List<Uint8List?>.filled(urls.length, null);
    final names = List<String>.filled(urls.length, '');
    var saved = 0;
    var downloadFailed = 0;
    var saveFailed = 0;
    var nextIdx = 0;
    const concurrency = 3;
    try {
      Future<void> worker() async {
        while (true) {
          final i = nextIdx++;
          if (i >= urls.length) return;
          final url = original ? originalUrl(urls[i]) : urls[i];
          names[i] = deduplicateName
              ? deterministicImageName(url)
              : 'share_${DateTime.now().millisecondsSinceEpoch}_$i';
          final bytes = await _download(url, client: client);
          if (bytes == null) {
            downloadFailed++;
          } else {
            downloaded[i] = bytes;
          }
        }
      }
      await Future.wait(
        List.generate(
          urls.length < concurrency ? urls.length : concurrency,
          (_) => worker(),
        ),
      );
    } finally {
      client.close(force: true);
    }
    // Save to gallery sequentially in original order to prevent album-creation
    // races and out-of-order timestamps in the system photo library.
    for (var i = 0; i < urls.length; i++) {
      final bytes = downloaded[i];
      if (bytes == null) continue;
      try {
        await Gal.putImageBytes(bytes, album: 'Share', name: names[i]);
        saved++;
      } catch (_) {
        saveFailed++;
      }
    }
    final failed = downloadFailed + saveFailed;
    if (!context.mounted) return;
    if (failed == 0) {
      _toast(context, urls.length == 1 ? '已保存到相册' : '已保存 $saved 张图片');
    } else if (saved > 0) {
      _toast(context, '已保存 $saved 张，$failed 张失败');
    } else if (downloadFailed == 0 && saveFailed > 0) {
      _toast(context, '保存失败，请检查相册权限或存储空间');
    } else {
      _toast(context, '图片下载失败，请稍后再试');
    }
  }

  /// Image long-press menu cleanly separating explicit hardcoded Original
  /// downloads (`保存原图到手机` / `保存所有原图到手机`) from clarity-configured
  /// downloads (`保存图片到手机` / `保存所有图片到手机`).
  static Future<void> showPicLongPressMenu(
    BuildContext context,
    List<Pic> pics,
    int index, {
    bool deduplicateName = false,
    AppSettings? settings,
    VoidCallback? onViewOriginal,
  }) async {
    if (index < 0 || index >= pics.length) return;
    final effective = settings ?? const AppSettings();
    final current = pics[index];
    final currentRawUrl = current.large ?? current.url;
    final allRawUrls = pics.map((p) => p.large ?? p.url).toList();
    final currentConfiguredUrl = downloadUrlForPic(current, settings: effective);
    final allConfiguredUrls =
        pics.map((p) => downloadUrlForPic(p, settings: effective)).toList();

    await showShareGlassBottomSheet<void>(
      context: context,
      classicBackgroundColor: ShareColors.cardBg,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
            if (onViewOriginal != null)
              ListTile(
                leading: const Icon(Icons.zoom_in_rounded, size: 20),
                title: const Text('查看原图'),
                onTap: () {
                  Navigator.pop(ctx);
                  onViewOriginal();
                },
              ),
            ListTile(
              leading: const Icon(Icons.download_rounded, size: 20),
              title: const Text('保存原图到手机'),
              onTap: () {
                Navigator.pop(ctx);
                saveImage(
                  context,
                  currentRawUrl,
                  original: true,
                  deduplicateName: deduplicateName,
                );
              },
            ),
            ListTile(
              leading: const Icon(Icons.save_alt_rounded, size: 20),
              title: const Text('保存图片到手机'),
              onTap: () {
                Navigator.pop(ctx);
                saveImage(
                  context,
                  currentConfiguredUrl,
                  original: false,
                  deduplicateName: deduplicateName,
                );
              },
            ),
            if (current.isLivePhoto)
              ListTile(
                leading: const Icon(Icons.motion_photos_on_rounded, size: 20),
                title: const Text('保存实况视频到手机'),
                onTap: () {
                  Navigator.pop(ctx);
                  saveVideo(
                    context,
                    current.videoUrl!,
                    name: deduplicateName
                        ? deterministicImageName(current.videoUrl!)
                        : null,
                    settings: effective,
                  );
                },
              ),
            if (pics.length > 1) ...[
              ListTile(
                leading: const Icon(Icons.collections_bookmark_outlined, size: 20),
                title: Text('保存所有原图到手机 (${pics.length}张)'),
                onTap: () {
                  Navigator.pop(ctx);
                  saveImages(
                    context,
                    allRawUrls,
                    original: true,
                    deduplicateName: deduplicateName,
                  );
                },
              ),
              ListTile(
                leading: const Icon(Icons.collections_outlined, size: 20),
                title: Text('保存所有图片到手机 (${pics.length}张)'),
                onTap: () {
                  Navigator.pop(ctx);
                  saveImages(
                    context,
                    allConfiguredUrls,
                    original: false,
                    deduplicateName: deduplicateName,
                  );
                },
              ),
            ],
            ListTile(
              leading: const Icon(Icons.ios_share_rounded, size: 20),
              title: const Text('分享图片'),
              onTap: () {
                Navigator.pop(ctx);
                shareImage(context, originalUrl(currentRawUrl));
              },
            ),
            ListTile(
              leading: const Icon(Icons.link_rounded, size: 20),
              title: const Text('复制图片链接'),
              onTap: () {
                Navigator.pop(ctx);
                copyText(context, originalUrl(currentRawUrl), toast: '图片链接已复制');
              },
            ),
            ],
          ),
        ),
      ),
    );
  }

  /// Shares image bytes through the system sheet (WeChat, QQ, …).
  static Future<void> shareImage(BuildContext context, String url, {String? text}) async {
    final bytes = await _download(url);
    if (bytes == null) {
      if (context.mounted) _toast(context, '图片下载失败，请稍后再试');
      return;
    }
    final dir = await getTemporaryDirectory();
    final file = File('${dir.path}/share_${DateTime.now().millisecondsSinceEpoch}.jpg');
    await file.writeAsBytes(bytes);
    if (!context.mounted) return;
    await SharePlus.instance.share(ShareParams(
      files: [XFile(file.path, mimeType: 'image/jpeg')],
      text: text,
      sharePositionOrigin: _originOf(context),
    ));
  }

  static Future<void> shareStatus(
    BuildContext context,
    Status status, {
    AppSettings? settings,
  }) async {
    final effective = settings ?? const AppSettings();
    final showFriends = !effective.hideShareFriendList;
    if (showFriends) {
      List<DmConversation> friends = const [];
      try {
        friends = await WeiboApi.instance.dmConversations();
      } catch (_) {}
      if (!context.mounted) return;
      if (friends.isNotEmpty) {
        final topFriends = friends.take(8).toList();
        await showShareGlassBottomSheet<void>(
          context: context,
          classicBackgroundColor: ShareColors.cardBg,
          builder: (ctx) => SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
                  child: Text(
                    '分享给好友',
                    style: TextStyle(
                      fontSize: 13,
                      color: ShareColors.textSecondary,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
                SizedBox(
                  height: 82,
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    itemCount: topFriends.length,
                    separatorBuilder: (_, _) => const SizedBox(width: 14),
                    itemBuilder: (_, i) {
                      final f = topFriends[i];
                      return InkWell(
                        onTap: () {
                          Navigator.pop(ctx);
                          Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) => DmChatPage(
                                uid: f.uid,
                                peerName: f.name,
                                peerAvatar: f.avatar,
                                isGroup: f.isGroup,
                                initialDraftText: statusShareText(status),
                              ),
                            ),
                          );
                        },
                        child: SizedBox(
                          width: 56,
                          child: Column(
                            children: [
                              CircleAvatar(
                                radius: 22,
                                backgroundColor: ShareColors.placeholder,
                                backgroundImage: f.avatar.isNotEmpty
                                    ? shareNetworkImageProvider(f.avatar, cacheWidth: 120)
                                    : null,
                                child: f.avatar.isEmpty
                                    ? Icon(Icons.person,
                                        size: 18, color: ShareColors.textHint)
                                    : null,
                              ),
                              const SizedBox(height: 5),
                              Text(
                                f.name.isEmpty ? f.uid : f.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: ShareColors.textPrimary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
                Divider(height: 0.5, color: ShareColors.divider),
                ListTile(
                  leading: const Icon(Icons.ios_share_rounded, size: 20),
                  title: const Text('调用系统分享…'),
                  onTap: () {
                    Navigator.pop(ctx);
                    _shareStatusToSystem(context, status);
                  },
                ),
              ],
            ),
          ),
        );
        return;
      }
    }
    await _shareStatusToSystem(context, status);
  }

  static Future<void> _shareStatusToSystem(
    BuildContext context,
    Status status,
  ) async {
    final text = statusShareText(status);
    if (status.pics.isNotEmpty) {
      await shareImage(
        context,
        status.pics.first.large ?? status.pics.first.url,
        text: text,
      );
      return;
    }
    await SharePlus.instance.share(ShareParams(
      text: text,
      subject: '分享微博',
      sharePositionOrigin: _originOf(context),
    ));
  }

  static String statusShareText(Status status) {
    final name = status.user?.displayName ?? '';
    final link = statusLink(status);
    return '${name.isEmpty ? '' : '@$name：'}${status.textRaw}\n$link';
  }

  static String statusLink(Status status) {
    final uid = status.user?.id ?? '';
    return uid.isEmpty
        ? 'https://m.weibo.cn/detail/${status.id}'
        : 'https://weibo.com/$uid/${status.mblogid}';
  }

  static Future<void> copyText(BuildContext context, String text, {String toast = '已复制'}) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (context.mounted) _toast(context, toast);
  }

  /// The long-press menu every status card shows.
  static Future<void> showStatusMenu(
    BuildContext context,
    Status status, {
    required bool saveOriginal,
    bool deduplicateName = false,
  }) async {
    final pics = status.pics.map((p) => p.large ?? p.url).toList();
    await showShareGlassBottomSheet<void>(
      context: context,
      classicBackgroundColor: ShareColors.cardBg,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
            ListTile(
              leading: const Icon(Icons.copy_rounded, size: 20),
              title: const Text('复制微博内容'),
              onTap: () {
                Navigator.pop(ctx);
                copyText(context, status.textRaw, toast: '微博内容已复制');
              },
            ),
            ListTile(
              leading: const Icon(Icons.link_rounded, size: 20),
              title: const Text('复制链接'),
              onTap: () {
                Navigator.pop(ctx);
                copyText(context, statusLink(status), toast: '链接已复制');
              },
            ),
            ListTile(
              leading: const Icon(Icons.ios_share_rounded, size: 20),
              title: const Text('分享…'),
              onTap: () {
                Navigator.pop(ctx);
                shareStatus(context, status);
              },
            ),
            if (pics.length == 1) ...[
              ListTile(
                leading: const Icon(Icons.download_rounded, size: 20),
                title: const Text('保存原图到手机'),
                onTap: () {
                  Navigator.pop(ctx);
                  saveImage(
                    context,
                    pics.first,
                    original: true,
                    deduplicateName: deduplicateName,
                  );
                },
              ),
              ListTile(
                leading: const Icon(Icons.save_alt_rounded, size: 20),
                title: const Text('保存图片到手机'),
                onTap: () {
                  Navigator.pop(ctx);
                  saveImage(
                    context,
                    pics.first,
                    original: saveOriginal,
                    deduplicateName: deduplicateName,
                  );
                },
              ),
            ],
            if (pics.length > 1) ...[
              ListTile(
                leading: const Icon(Icons.collections_bookmark_outlined, size: 20),
                title: Text('保存所有原图到手机 (${pics.length}张)'),
                onTap: () {
                  Navigator.pop(ctx);
                  saveImages(
                    context,
                    pics,
                    original: true,
                    deduplicateName: deduplicateName,
                  );
                },
              ),
              ListTile(
                leading: const Icon(Icons.collections_outlined, size: 20),
                title: Text('保存所有图片到手机 (${pics.length}张)'),
                onTap: () {
                  Navigator.pop(ctx);
                  saveImages(
                    context,
                    pics,
                    original: saveOriginal,
                    deduplicateName: deduplicateName,
                  );
                },
              ),
            ],
            ],
          ),
        ),
      ),
    );
  }

  static Rect? _originOf(BuildContext context) {
    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return null;
    return box.localToGlobal(Offset.zero) & box.size;
  }

  static void openStatusVideo(
    BuildContext context,
    Status status, {
    AppSettings? settings,
    List<Status> playlist = const [],
    int playlistIndex = 0,
  }) {
    final target = status.resolvedVideoTarget;
    final url = target.videoUrl ?? '';
    final statusId = target.mblogid.isNotEmpty ? target.mblogid : target.id;
    if (url.isEmpty && (target.videoObjectId ?? '').isEmpty && statusId.isEmpty) {
      _toast(context, '该视频暂不支持播放');
      return;
    }
    if (settings?.floatingVideo == true) {
      FloatingVideoOverlay.show(
        context,
        url: url,
        objectId: target.videoObjectId,
        statusId: statusId,
        cover: target.videoCover,
        title: target.textRaw,
        playlist: playlist,
        playlistIndex: playlistIndex,
      );
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => VideoPage(
          url: url,
          objectId: target.videoObjectId,
          statusId: statusId,
          cover: target.videoCover,
          title: target.textRaw,
          playlist: playlist,
          playlistIndex: playlistIndex,
        ),
      ),
    );
  }

  static void _toast(BuildContext context, String text) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text), behavior: SnackBarBehavior.floating),
    );
  }
}

/// Reads 保存图片时默认保存原图 from the settings map.
bool saveImageOriginal(AppSettings settings) => settings.flag('save_image_original');
