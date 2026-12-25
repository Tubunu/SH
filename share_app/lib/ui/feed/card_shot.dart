import 'package:flutter/widgets.dart';

/// Tracks mounted [StatusCard] [BuildContext]s per status id WITHOUT allocating
/// a [GlobalKey] per card (eliminating Flutter's global key registry overhead
/// during 120Hz feed scrolling while still supporting O(visible) scroll-anchor
/// capture and viewport restoration).
final Map<String, List<BuildContext>> _mountedContexts = {};

void registerStatusCardContext(String statusId, BuildContext context) {
  if (statusId.isEmpty) return;
  final list = _mountedContexts.putIfAbsent(statusId, () => <BuildContext>[]);
  if (!list.contains(context)) {
    list.add(context);
  }
}

void unregisterStatusCardContext(String statusId, BuildContext context) {
  if (statusId.isEmpty) return;
  final list = _mountedContexts[statusId];
  if (list == null) return;
  list.remove(context);
  if (list.isEmpty) {
    _mountedContexts.remove(statusId);
  }
}

/// Iterates only currently mounted status card entries (O(visible) instead of O(total loaded)).
Iterable<MapEntry<String, BuildContext>> get mountedStatusCardEntries sync* {
  for (final entry in _mountedContexts.entries) {
    final list = entry.value;
    for (var i = list.length - 1; i >= 0; i--) {
      final ctx = list[i];
      if (ctx.mounted) {
        yield MapEntry<String, BuildContext>(entry.key, ctx);
        break;
      }
    }
  }
}

/// Locates a mounted [StatusCard]'s [RenderBox] inside [ancestor] without any [GlobalKey].
RenderBox? findStatusCardRenderBox(String statusId, {RenderObject? ancestor}) {
  final list = _mountedContexts[statusId];
  if (list == null || list.isEmpty) return null;
  for (var i = list.length - 1; i >= 0; i--) {
    final ctx = list[i];
    if (!ctx.mounted) continue;
    final ro = ctx.findRenderObject();
    if (ro is! RenderBox || !ro.attached || !ro.hasSize) continue;
    if (ancestor != null) {
      var found = false;
      Object? p = ro.parent;
      while (p != null) {
        if (identical(p, ancestor)) {
          found = true;
          break;
        }
        p = p is RenderObject ? p.parent : null;
      }
      if (!found) continue;
    }
    return ro;
  }
  return null;
}
