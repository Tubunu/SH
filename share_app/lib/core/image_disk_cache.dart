import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';

class _DiskCacheEntry {
  final String path;
  int sizeBytes;
  int lastAccessMs;

  _DiskCacheEntry({
    required this.path,
    required this.sizeBytes,
    required this.lastAccessMs,
  });
}

/// Persistent LRU disk cache for network images (avatars, feed thumbs, large photos,
/// video covers, emoticons) with keep-alive HTTP connection pooling and in-flight
/// request deduplication.
///
/// When [isInitialized] is `false` (for example in isolated `flutter_test` widget tests
/// that do not execute `main()`), [ShareCachedNetworkImageProvider] delegates cleanly to
/// Flutter's standard [NetworkImage], preserving 100% test mock compatibility.
class ShareDiskImageCache {
  ShareDiskImageCache._();

  static final ShareDiskImageCache instance = ShareDiskImageCache._();

  static const Map<String, String> defaultWeiboHeaders = {
    'Referer': 'https://weibo.com/',
    'User-Agent':
        'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36',
  };

  Directory? _dir;
  int _maxBytes = 300 * 1024 * 1024;
  int _maxEntries = 4500;
  int _totalBytes = 0;
  bool _initialized = false;
  bool _scanCompleted = false;
  bool _trimScheduled = false;
  HttpClient? _httpClient;

  final Map<String, _DiskCacheEntry> _index = <String, _DiskCacheEntry>{};
  final Map<String, Future<Uint8List?>> _inFlight =
      <String, Future<Uint8List?>>{};
  final Map<String, Uint8List> _pendingWrites = <String, Uint8List>{};

  bool get isInitialized => _initialized;
  int get entryCount => _index.length;
  int get totalBytes => _totalBytes;

  static String normalizeUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.startsWith('//')) return 'https:$trimmed';
    return trimmed;
  }

  static bool _hostMatches(String host, String domain) =>
      host == domain || host.endsWith('.$domain');

  static bool _isWeiboHost(Uri uri) {
    final h = uri.host.toLowerCase();
    return _hostMatches(h, 'sinaimg.cn') ||
        _hostMatches(h, 'weibocdn.com') ||
        _hostMatches(h, 'weibo.com') ||
        _hostMatches(h, 'weibo.cn') ||
        _hostMatches(h, 'sinajs.cn');
  }

  /// Validates that an HTTP 200 payload looks like a real image rather than
  /// a captive-portal HTML page or CDN JSON/XML error body before caching to disk.
  @visibleForTesting
  static bool isPlausibleImageBytes(Uint8List bytes, {String? contentType}) {
    if (bytes.isEmpty) return false;
    final mime = contentType?.trim().toLowerCase() ?? '';
    final isSvgMime = mime.contains('svg');
    if (mime.isNotEmpty && !isSvgMime) {
      if (mime.startsWith('text/') ||
          mime == 'application/json' ||
          mime == 'application/xml' ||
          mime == 'application/xhtml+xml') {
        return false;
      }
    }
    // JPEG: FF D8 FF
    if (bytes.length >= 3 &&
        bytes[0] == 0xFF &&
        bytes[1] == 0xD8 &&
        bytes[2] == 0xFF) {
      return true;
    }
    // PNG: 89 50 4E 47 0D 0A 1A 0A
    if (bytes.length >= 8 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      return true;
    }
    // GIF: GIF87a / GIF89a
    if (bytes.length >= 6 &&
        bytes[0] == 0x47 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x38) {
      return true;
    }
    // WebP: RIFF....WEBP
    if (bytes.length >= 12 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      return true;
    }
    // BMP: BM
    if (bytes.length >= 2 && bytes[0] == 0x42 && bytes[1] == 0x4D) {
      return true;
    }
    // AVIF / HEIF / HEIC: ....ftyp
    if (bytes.length >= 12 &&
        bytes[4] == 0x66 &&
        bytes[5] == 0x74 &&
        bytes[6] == 0x79 &&
        bytes[7] == 0x70) {
      return true;
    }
    // ICO: 00 00 01 00
    if (bytes.length >= 4 &&
        bytes[0] == 0x00 &&
        bytes[1] == 0x00 &&
        bytes[2] == 0x01 &&
        bytes[3] == 0x00) {
      return true;
    }
    // SVG (only accepted when server declares an SVG MIME type)
    if (isSvgMime) {
      final probeLen = bytes.length < 128 ? bytes.length : 128;
      final head = utf8.decode(bytes.sublist(0, probeLen), allowMalformed: true).trimLeft().toLowerCase();
      if (head.startsWith('<svg') || head.startsWith('<?xml')) {
        return true;
      }
    }
    return false;
  }

  static Map<String, String>? mergeHeaders(
    String url,
    Map<String, String>? headers,
  ) {
    final uri = Uri.tryParse(url);
    if (uri == null || !_isWeiboHost(uri)) return headers;
    if (headers == null || headers.isEmpty) return defaultWeiboHeaders;
    return <String, String>{
      ...defaultWeiboHeaders,
      ...headers,
    };
  }

  static String cacheKeyForUrl(String url) {
    final normalized = normalizeUrl(url);
    return sha256.convert(utf8.encode(normalized)).toString();
  }

  Future<void> init({
    Directory? customDir,
    int maxBytes = 300 * 1024 * 1024,
    int maxEntries = 4500,
  }) async {
    if (_initialized && customDir == null) return;
    _maxBytes = maxBytes;
    _maxEntries = maxEntries;
    _scanCompleted = false;
    // Bind known customDir synchronously before any await so Frame 1 can hit disk immediately.
    if (customDir != null) {
      _dir = customDir;
      _initialized = true;
    }
    try {
      final dir = customDir ??
          Directory(
            '${(await getApplicationSupportDirectory()).path}${Platform.pathSeparator}img_cache',
          );
      _dir = dir;
      _initialized = true;
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      await _scanExistingFiles(dir);
    } catch (_) {
      // If storage is unavailable (e.g. restricted sandbox), stay uninitialized and fall back.
      if (customDir == null) {
        _initialized = false;
        _dir = null;
      }
    } finally {
      _scanCompleted = true;
    }
  }

  Future<void> _scanExistingFiles(Directory dir) async {
    try {
      final scanned = <String, _DiskCacheEntry>{};
      var total = 0;
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.isEmpty
            ? ''
            : entity.uri.pathSegments.last;
        if (name.contains('.tmp.')) {
          unawaited(entity.delete().catchError((_) => entity));
          continue;
        }
        if (!name.endsWith('.img')) continue;
        final key = name.substring(0, name.length - 4);
        final stat = await entity.stat();
        if (stat.size <= 0) {
          unawaited(entity.delete().catchError((_) => entity));
          continue;
        }
        scanned[key] = _DiskCacheEntry(
          path: entity.path,
          sizeBytes: stat.size,
          lastAccessMs: stat.modified.millisecondsSinceEpoch,
        );
        total += stat.size;
      }
      // Preserve any entries written concurrently during scan.
      for (final entry in _index.entries) {
        if (!scanned.containsKey(entry.key)) {
          scanned[entry.key] = entry.value;
          total += entry.value.sizeBytes;
        }
      }
      _index
        ..clear()
        ..addAll(scanned);
      _totalBytes = total;
      _scheduleTrimIfNeeded();
    } catch (_) {}
  }

  HttpClient _client() {
    final existing = _httpClient;
    if (existing != null) return existing;
    final c = HttpClient()
      ..maxConnectionsPerHost = 8
      ..idleTimeout = const Duration(seconds: 30)
      ..connectionTimeout = const Duration(seconds: 15)
      ..autoUncompress = true;
    _httpClient = c;
    return c;
  }

  /// Synchronous O(1) disk cache presence check using the in-memory directory index.
  File? peekCachedFileSync(String url) {
    if (!_initialized) return null;
    final key = cacheKeyForUrl(url);
    final entry = _index[key];
    if (entry == null) return null;
    entry.lastAccessMs = DateTime.now().millisecondsSinceEpoch;
    return File(entry.path);
  }

  /// Returns cached image bytes from disk, or downloads over HTTP once (deduplicating
  /// concurrent requests for the same URL) and persists atomically to disk.
  Future<Uint8List?> getOrFetchBytes(
    String rawUrl, {
    Map<String, String>? headers,
    void Function(int cumulativeBytes, int? expectedTotalBytes)? onProgress,
  }) async {
    final url = normalizeUrl(rawUrl);
    if (url.isEmpty) return null;
    final key = cacheKeyForUrl(url);

    final pending = _pendingWrites[key];
    if (pending != null && pending.isNotEmpty) {
      return pending;
    }

    if (_initialized) {
      final hit = _index[key];
      if (hit != null) {
        try {
          final file = File(hit.path);
          final bytes = await file.readAsBytes();
          if (bytes.isNotEmpty) {
            hit.lastAccessMs = DateTime.now().millisecondsSinceEpoch;
            return bytes;
          }
        } catch (_) {
          _totalBytes = (_totalBytes - hit.sizeBytes).clamp(0, _totalBytes);
          _index.remove(key);
        }
      } else if (!_scanCompleted && _dir != null) {
        // Cold-start fast path: while directory scan is still running in the background,
        // probe the deterministic .img path directly so Frame 1 hits disk instead of re-fetching.
        final candidatePath = '${_dir!.path}${Platform.pathSeparator}$key.img';
        final candidate = File(candidatePath);
        try {
          if (await candidate.exists()) {
            final bytes = await candidate.readAsBytes();
            if (bytes.isNotEmpty) {
              final existing = _index[key];
              if (existing != null) {
                _totalBytes = (_totalBytes - existing.sizeBytes).clamp(0, _totalBytes);
              }
              _index[key] = _DiskCacheEntry(
                path: candidatePath,
                sizeBytes: bytes.length,
                lastAccessMs: DateTime.now().millisecondsSinceEpoch,
              );
              _totalBytes += bytes.length;
              return bytes;
            }
          }
        } catch (_) {}
      }
    }

    final active = _inFlight[key];
    if (active != null) return active;

    final future = _downloadAndPersist(
      url,
      key: key,
      headers: mergeHeaders(url, headers),
      onProgress: onProgress,
    );
    _inFlight[key] = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlight[key], future)) {
        _inFlight.remove(key);
      }
    }
  }

  Future<Uint8List?> _downloadAndPersist(
    String url, {
    required String key,
    Map<String, String>? headers,
    void Function(int cumulativeBytes, int? expectedTotalBytes)? onProgress,
  }) async {
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.hasScheme) return null;
    try {
      final req = await _client().getUrl(uri);
      headers?.forEach((k, v) => req.headers.set(k, v));
      final resp = await req.close();
      if (resp.statusCode != HttpStatus.ok) {
        await resp.drain<void>();
        return null;
      }
      final mimeType = resp.headers.contentType?.mimeType;
      final expected = resp.contentLength > 0 ? resp.contentLength : null;
      final builder = BytesBuilder(copy: false);
      var received = 0;
      await for (final chunk in resp) {
        builder.add(chunk);
        received += chunk.length;
        onProgress?.call(received, expected);
      }
      final bytes = builder.takeBytes();
      if (!isPlausibleImageBytes(bytes, contentType: mimeType)) return null;
      if (_initialized && _dir != null) {
        _pendingWrites[key] = bytes;
        unawaited(
          _writeAtomic(key, bytes).whenComplete(() {
            if (identical(_pendingWrites[key], bytes)) {
              _pendingWrites.remove(key);
            }
          }),
        );
      }
      return bytes;
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeAtomic(String key, Uint8List bytes) async {
    final dir = _dir;
    if (dir == null) return;
    final finalPath = '${dir.path}${Platform.pathSeparator}$key.img';
    final tmpPath =
        '${dir.path}${Platform.pathSeparator}$key.tmp.${DateTime.now().microsecondsSinceEpoch}';
    final tmpFile = File(tmpPath);
    try {
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      await tmpFile.writeAsBytes(bytes, flush: false);
      await tmpFile.rename(finalPath);
      final old = _index[key];
      if (old != null) {
        _totalBytes = (_totalBytes - old.sizeBytes).clamp(0, _totalBytes);
      }
      _index[key] = _DiskCacheEntry(
        path: finalPath,
        sizeBytes: bytes.length,
        lastAccessMs: DateTime.now().millisecondsSinceEpoch,
      );
      _totalBytes += bytes.length;
      _scheduleTrimIfNeeded();
    } catch (_) {
      try {
        if (await tmpFile.exists()) await tmpFile.delete();
      } catch (_) {}
    }
  }

  void _scheduleTrimIfNeeded() {
    if (_trimScheduled) return;
    if (_totalBytes <= _maxBytes && _index.length <= _maxEntries) return;
    _trimScheduled = true;
    scheduleMicrotask(() async {
      try {
        await _trimLru();
      } finally {
        _trimScheduled = false;
      }
    });
  }

  Future<void> _trimLru() async {
    if (_totalBytes <= _maxBytes && _index.length <= _maxEntries) return;
    final targetBytes = (_maxBytes * 0.85).round();
    final targetEntries = (_maxEntries * 0.85).round();
    final sorted = _index.entries.toList()
      ..sort((a, b) => a.value.lastAccessMs.compareTo(b.value.lastAccessMs));
    for (final item in sorted) {
      if (_totalBytes <= targetBytes && _index.length <= targetEntries) break;
      _index.remove(item.key);
      _totalBytes = (_totalBytes - item.value.sizeBytes).clamp(0, _totalBytes);
      try {
        final f = File(item.value.path);
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
  }

  Future<void> clear() async {
    await clearAndCountBytes();
  }

  /// Clears all cached disk images and returns the total bytes freed.
  Future<int> clearAndCountBytes() async {
    var freed = _scanCompleted ? _totalBytes : 0;
    final dir = _dir;
    if (dir != null) {
      try {
        if (await dir.exists()) {
          var measured = 0;
          await for (final entity in dir.list(followLinks: false)) {
            try {
              if (entity is File) {
                measured += await entity.length();
              }
              await entity.delete(recursive: true);
            } catch (_) {}
          }
          if (measured > freed) freed = measured;
        }
      } catch (_) {}
    }
    _pendingWrites.clear();
    _index.clear();
    _totalBytes = 0;
    return freed;
  }

  @visibleForTesting
  void resetForTest() {
    _initialized = false;
    _scanCompleted = false;
    _dir = null;
    _index.clear();
    _inFlight.clear();
    _pendingWrites.clear();
    _totalBytes = 0;
    _trimScheduled = false;
    _httpClient?.close(force: true);
    _httpClient = null;
  }
}

/// Disk-cached [ImageProvider] that serves hits directly from [ShareDiskImageCache]
/// and falls back cleanly to standard [NetworkImage] when the disk cache is not initialized
/// (preserving full compatibility with `flutter_test` widget tests).
@immutable
class ShareCachedNetworkImageProvider
    extends ImageProvider<ShareCachedNetworkImageProvider> {
  final String url;
  final double scale;
  final Map<String, String>? headers;

  const ShareCachedNetworkImageProvider(
    this.url, {
    this.scale = 1.0,
    this.headers,
  });

  @override
  Future<ShareCachedNetworkImageProvider> obtainKey(
    ImageConfiguration configuration,
  ) {
    return SynchronousFuture<ShareCachedNetworkImageProvider>(this);
  }

  @override
  ImageStreamCompleter loadImage(
    ShareCachedNetworkImageProvider key,
    ImageDecoderCallback decode,
  ) {
    final effectiveUrl = ShareDiskImageCache.normalizeUrl(key.url);
    final effectiveHeaders =
        ShareDiskImageCache.mergeHeaders(effectiveUrl, key.headers);
    if (!ShareDiskImageCache.instance.isInitialized) {
      final fallback = NetworkImage(
        effectiveUrl,
        scale: key.scale,
        headers: effectiveHeaders,
      );
      return fallback.loadImage(fallback, decode);
    }

    final chunkEvents = StreamController<ImageChunkEvent>();
    return MultiFrameImageStreamCompleter(
      codec: _loadAsync(effectiveUrl, effectiveHeaders, chunkEvents, decode),
      chunkEvents: chunkEvents.stream,
      scale: key.scale,
      debugLabel: effectiveUrl,
      informationCollector: () => <DiagnosticsNode>[
        DiagnosticsProperty<ImageProvider>('Image provider', this),
        DiagnosticsProperty<ShareCachedNetworkImageProvider>('Image key', key),
      ],
    );
  }

  Future<ui.Codec> _loadAsync(
    String effectiveUrl,
    Map<String, String>? effectiveHeaders,
    StreamController<ImageChunkEvent> chunkEvents,
    ImageDecoderCallback decode,
  ) async {
    try {
      final bytes = await ShareDiskImageCache.instance.getOrFetchBytes(
        effectiveUrl,
        headers: effectiveHeaders,
        onProgress: (received, expected) {
          if (!chunkEvents.isClosed) {
            chunkEvents.add(
              ImageChunkEvent(
                cumulativeBytesLoaded: received,
                expectedTotalBytes: expected,
              ),
            );
          }
        },
      );
      if (bytes == null || bytes.isEmpty) {
        throw StateError('Failed to load cached network image: $effectiveUrl');
      }
      final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      return await decode(buffer);
    } finally {
      await chunkEvents.close();
    }
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is ShareCachedNetworkImageProvider &&
        other.url == url &&
        other.scale == scale;
  }

  @override
  int get hashCode => Object.hash(url, scale);

  @override
  String toString() =>
      '${objectRuntimeType(this, 'ShareCachedNetworkImageProvider')}("$url", scale: $scale)';
}

/// Returns a disk-cached [ImageProvider], optionally wrapped in [ResizeImage].
/// When [ShareDiskImageCache] is uninitialized (such as in isolated widget tests),
/// returns a standard [NetworkImage] directly so `provider is NetworkImage` checks stay 100% compatible.
ImageProvider<Object> shareNetworkImageProvider(
  String url, {
  double scale = 1.0,
  Map<String, String>? headers,
  int? cacheWidth,
  int? cacheHeight,
}) {
  final effectiveUrl = ShareDiskImageCache.normalizeUrl(url);
  final effectiveHeaders =
      ShareDiskImageCache.mergeHeaders(effectiveUrl, headers);
  final ImageProvider<Object> base = ShareDiskImageCache.instance.isInitialized
      ? ShareCachedNetworkImageProvider(
          effectiveUrl,
          scale: scale,
          headers: effectiveHeaders,
        )
      : NetworkImage(
          effectiveUrl,
          scale: scale,
          headers: effectiveHeaders,
        );
  return ResizeImage.resizeIfNeeded(cacheWidth, cacheHeight, base);
}

/// Drop-in replacement for `Image.network(...)` backed by [ShareDiskImageCache].
/// Always returns a standard [Image] widget so widget tree semantics remain identical.
Image shareNetworkImage(
  String url, {
  Key? key,
  double scale = 1.0,
  Map<String, String>? headers,
  int? cacheWidth,
  int? cacheHeight,
  double? width,
  double? height,
  Color? color,
  BlendMode? colorBlendMode,
  BoxFit? fit,
  AlignmentGeometry alignment = Alignment.center,
  ImageRepeat repeat = ImageRepeat.noRepeat,
  FilterQuality filterQuality = FilterQuality.low,
  bool gaplessPlayback = false,
  bool excludeFromSemantics = false,
  String? semanticLabel,
  ImageFrameBuilder? frameBuilder,
  ImageLoadingBuilder? loadingBuilder,
  ImageErrorWidgetBuilder? errorBuilder,
}) {
  return Image(
    key: key,
    image: shareNetworkImageProvider(
      url,
      scale: scale,
      headers: headers,
      cacheWidth: cacheWidth,
      cacheHeight: cacheHeight,
    ),
    width: width,
    height: height,
    color: color,
    colorBlendMode: colorBlendMode,
    fit: fit,
    alignment: alignment,
    repeat: repeat,
    filterQuality: filterQuality,
    gaplessPlayback: gaplessPlayback,
    excludeFromSemantics: excludeFromSemantics,
    semanticLabel: semanticLabel,
    frameBuilder: frameBuilder,
    loadingBuilder: loadingBuilder,
    errorBuilder: errorBuilder,
  );
}

/// Fast zero-decode image dimension sniffer reading only PNG/GIF/JPEG/WebP headers.
/// Returns `null` if bytes are incomplete or an unrecognized format.
({int width, int height})? sniffImageDimensions(Uint8List bytes) {
  if (bytes.length < 10) return null;

  // PNG: 89 50 4E 47 0D 0A 1A 0A, IHDR width@16..20, height@20..24 (big-endian)
  if (bytes.length >= 24 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47) {
    final w = (bytes[16] << 24) | (bytes[17] << 16) | (bytes[18] << 8) | bytes[19];
    final h = (bytes[20] << 24) | (bytes[21] << 16) | (bytes[22] << 8) | bytes[23];
    if (w > 0 && h > 0) return (width: w, height: h);
    return null;
  }

  // GIF: GIF87a / GIF89a, width@6..8, height@8..10 (little-endian)
  if (bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46) {
    final w = bytes[6] | (bytes[7] << 8);
    final h = bytes[8] | (bytes[9] << 8);
    if (w > 0 && h > 0) return (width: w, height: h);
    return null;
  }

  // WebP: RIFF....WEBP
  if (bytes.length >= 30 &&
      bytes[0] == 0x52 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x46 &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x45 &&
      bytes[10] == 0x42 &&
      bytes[11] == 0x50) {
    final c0 = bytes[12];
    final c1 = bytes[13];
    final c2 = bytes[14];
    final c3 = bytes[15];
    // VP8X (extended)
    if (c0 == 0x56 && c1 == 0x50 && c2 == 0x38 && c3 == 0x58) {
      final w = 1 + (bytes[24] | (bytes[25] << 8) | (bytes[26] << 16));
      final h = 1 + (bytes[27] | (bytes[28] << 8) | (bytes[29] << 16));
      if (w > 0 && h > 0) return (width: w, height: h);
    }
    // VP8L (lossless)
    if (c0 == 0x56 && c1 == 0x50 && c2 == 0x38 && c3 == 0x4C && bytes.length >= 25) {
      final b0 = bytes[21];
      final b1 = bytes[22];
      final b2 = bytes[23];
      final b3 = bytes[24];
      final w = 1 + (((b1 & 0x3F) << 8) | b0);
      final h = 1 + (((b3 & 0x0F) << 10) | (b2 << 2) | ((b1 & 0xC0) >> 6));
      if (w > 0 && h > 0) return (width: w, height: h);
    }
    // VP8  (lossy)
    if (c0 == 0x56 && c1 == 0x50 && c2 == 0x38 && c3 == 0x20 && bytes.length >= 30) {
      final w = (bytes[26] | (bytes[27] << 8)) & 0x3FFF;
      final h = (bytes[28] | (bytes[29] << 8)) & 0x3FFF;
      if (w > 0 && h > 0) return (width: w, height: h);
    }
    return null;
  }

  // JPEG: FF D8 ... SOF0..SOF3, SOF5..SOF7, SOF9..SOF11, SOF13..SOF15
  if (bytes[0] == 0xFF && bytes[1] == 0xD8) {
    var i = 2;
    while (i + 3 < bytes.length) {
      if (bytes[i] != 0xFF) {
        i++;
        continue;
      }
      while (i < bytes.length && bytes[i] == 0xFF) {
        i++;
      }
      if (i >= bytes.length) break;
      final marker = bytes[i++];
      if (marker == 0xD9 || marker == 0xDA) break; // EOI / SOS
      if (marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) continue;
      if (i + 1 >= bytes.length) break;
      final segLen = (bytes[i] << 8) | bytes[i + 1];
      if (segLen < 2 || i + segLen > bytes.length) break;
      final isSof = (marker >= 0xC0 && marker <= 0xC3) ||
          (marker >= 0xC5 && marker <= 0xC7) ||
          (marker >= 0xC9 && marker <= 0xCB) ||
          (marker >= 0xCD && marker <= 0xCF);
      if (isSof && segLen >= 7) {
        final h = (bytes[i + 3] << 8) | bytes[i + 4];
        final w = (bytes[i + 5] << 8) | bytes[i + 6];
        if (w > 0 && h > 0) return (width: w, height: h);
        return null;
      }
      i += segLen;
    }
  }

  return null;
}
