import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/image_disk_cache.dart';

/// Clears every image cache this build owns: Flutter's in-memory [ImageCache],
/// [ShareDiskImageCache] (`img_cache/`), and any scratch files under `cache/`.
Future<int> clearImageCache() async {
  final cache = PaintingBinding.instance.imageCache;
  var freed = cache.currentSizeBytes;
  cache.clear();
  cache.clearLiveImages();

  if (ShareDiskImageCache.instance.isInitialized) {
    freed += await ShareDiskImageCache.instance.clearAndCountBytes();
  }

  try {
    final dir = await getApplicationSupportDirectory();
    if (!ShareDiskImageCache.instance.isInitialized) {
      final imgCache = Directory('${dir.path}${Platform.pathSeparator}img_cache');
      freed += await _deleteDirAndCountBytes(imgCache);
    }
    final scratch = Directory('${dir.path}${Platform.pathSeparator}cache');
    freed += await _deleteDirAndCountBytes(scratch);
  } catch (_) {
    // A missing or locked cache directory is not worth surfacing.
  }
  return freed;
}

Future<int> _deleteDirAndCountBytes(Directory dir) async {
  var bytes = 0;
  try {
    if (!await dir.exists()) return 0;
    await for (final entity in dir.list(recursive: true, followLinks: false)) {
      if (entity is File) {
        try {
          bytes += await entity.length();
        } catch (_) {}
      }
    }
    await dir.delete(recursive: true);
  } catch (_) {}
  return bytes;
}

/// Human-readable size used by the settings footer.
String formatBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB'];
  var value = bytes.toDouble();
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  return '${value.toStringAsFixed(value >= 10 || unit == 0 ? 0 : 1)} ${units[unit]}';
}
