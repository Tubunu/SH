import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../core/api.dart';
import '../../core/models.dart';
import '../../core/settings.dart';
import '../../core/share_core.dart';
import '../../core/stopic.dart';
import '../media/gallery_page.dart';
import '../profile/user_page.dart';
import '../search/search_page.dart';
import '../stopic/stopic_detail_page.dart';
import 'share_actions.dart';

/// Opens whatever a rich-text segment points at, handling:
/// - `#超话名[超话]#` -> Super Topic detail
/// - `#topic#` -> search
/// - `@mention` -> UserPage
/// - inline photo links (`查看图片` / `url_struct` / `sinaimg` / `photo.weibo.com/h5/comment/compic_id`)
///   -> native [GalleryPage] (avoiding Tengine hotlink 403)
/// - `http(s)://...` -> expands `t.cn/` short links via Rust mobile engine when
///   `browser_https` is enabled, then opens in-app browser
Future<void> openRichSegment(
  BuildContext context,
  RichSegment segment, {
  AppSettings? settings,
  List<Pic>? Function(String? href, String text)? resolveLinkPics,
}) async {
  switch (segment.kind) {
    case RichKind.topic:
      final raw = segment.text.replaceAll('#', '').trim();
      if (raw.isEmpty) return;
      if (raw.endsWith('[超话]')) {
        final name = raw.substring(0, raw.length - 4).trim();
        if (name.isNotEmpty) {
          _push(
            context,
            StopicDetailPage(
              stopic: Stopic(pageId: name, title: name),
            ),
          );
          return;
        }
      }
      _push(context, SearchPage(initialKeyword: raw));

    case RichKind.mention:
      final name = segment.text.replaceAll('@', '').trim();
      if (name.isEmpty) return;
      final messenger = ScaffoldMessenger.of(context);
      final navigator = Navigator.of(context);
      String? uid;
      try {
        uid = await WeiboApi.instance.userIdByName(name);
      } catch (_) {
        uid = null;
      }
      if (uid == null || uid.isEmpty) {
        messenger.showSnackBar(SnackBar(content: Text('没有找到 @$name')));
        return;
      }
      navigator.push(
        MaterialPageRoute(
          builder: (_) => UserPage(uid: uid!, initialName: name),
        ),
      );

    case RichKind.link:
      final inlinePics = resolveLinkPics?.call(segment.href, segment.text);
      if (inlinePics != null && inlinePics.isNotEmpty) {
        GalleryPage.open(context, pics: inlinePics);
        return;
      }
      final rawUrl = _absolute(segment.href ?? segment.text);
      if (rawUrl == null) return;
      var targetUrl = unwrapSinaRedirectUrl(rawUrl);
      if ((settings?.browserHttps ?? true) && targetUrl.contains('t.cn/')) {
        try {
          final expanded = await ShareCore.instance.shortUrlExpand(targetUrl);
          final list = expanded['urls'];
          if (list is List && list.isNotEmpty && list.first is Map) {
            final longUrl = '${list.first['url_long'] ?? ''}'.trim();
            if (longUrl.startsWith('http')) {
              targetUrl = unwrapSinaRedirectUrl(longUrl);
            }
          }
        } catch (_) {}
      }
      if (!context.mounted) return;

      final expandedInline = resolveLinkPics?.call(targetUrl, segment.text);
      if (expandedInline != null && expandedInline.isNotEmpty) {
        GalleryPage.open(context, pics: expandedInline);
        return;
      }

      if (isDirectImageUrl(targetUrl)) {
        final normalized = upgradeSinaImgHttps(targetUrl);
        GalleryPage.open(
          context,
          pics: [Pic(url: normalized, large: ShareActions.originalUrl(normalized))],
        );
        return;
      }

      if (isCommentPicPageUrl(targetUrl, linkText: segment.text)) {
        final compicPics = await _fetchCompicImages(targetUrl);
        if (!context.mounted) return;
        if (compicPics.isNotEmpty) {
          GalleryPage.open(context, pics: compicPics);
          return;
        }
      }

      await ShareActions.openWebUrl(
        context,
        targetUrl,
        title: segment.text,
        settings: settings,
      );

    case RichKind.emoji:
    case RichKind.text:
      break;
  }
}

String unwrapSinaRedirectUrl(String url) {
  var current = url.trim();
  for (var i = 0; i < 2; i++) {
    final uri = Uri.tryParse(current);
    if (uri == null) break;
    final host = uri.host.toLowerCase();
    final isRedirector = (host.endsWith('weibo.cn') || host.endsWith('weibo.com')) &&
        uri.path.toLowerCase().contains('sinaurl');
    if (!isRedirector) break;
    final next = uri.queryParameters['u'] ??
        uri.queryParameters['url'] ??
        uri.queryParameters['toasturl'];
    if (next == null || next.trim().isEmpty) break;
    current = next.trim();
  }
  return current;
}

String upgradeSinaImgHttps(String url) {
  final trimmed = url.trim();
  if (trimmed.startsWith('//')) return 'https:$trimmed';
  if (trimmed.startsWith('http://')) {
    final host = Uri.tryParse(trimmed)?.host.toLowerCase() ?? '';
    if (host.endsWith('sinaimg.cn') || host.endsWith('sinaimg.com')) {
      return 'https://${trimmed.substring(7)}';
    }
  }
  return trimmed;
}

bool isDirectImageUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null) return false;
  final host = uri.host.toLowerCase();
  final path = uri.path.toLowerCase();
  if (path.endsWith('.jpg') ||
      path.endsWith('.jpeg') ||
      path.endsWith('.png') ||
      path.endsWith('.gif') ||
      path.endsWith('.webp') ||
      path.endsWith('.bmp') ||
      path.endsWith('.heic')) {
    return true;
  }
  return (host.endsWith('sinaimg.cn') || host.endsWith('sinaimg.com')) &&
      path.isNotEmpty &&
      path != '/';
}

bool isCommentPicPageUrl(String url, {String linkText = ''}) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null) return false;
  final host = uri.host.toLowerCase();
  final path = uri.path.toLowerCase();
  if (host == 'photo.weibo.com' && path.contains('compic_id')) return true;
  final label = linkText.trim();
  return host == 'photo.weibo.com' &&
      (label.contains('查看图片') || label.contains('评论配图'));
}

List<Pic> extractImagesFromCompicHtml(String html) {
  if (html.isEmpty) return const [];
  final imgTagRe = RegExp(
    r'''<img\b[^>]*\bsrc\s*=\s*(?:"([^"]+)"|'([^']+)'|([^\s"'>]+))''',
    caseSensitive: false,
  );
  final seen = <String>{};
  final pics = <Pic>[];
  for (final m in imgTagRe.allMatches(html)) {
    final raw = (m.group(1) ?? m.group(2) ?? m.group(3) ?? '').trim();
    if (raw.isEmpty) continue;
    final lower = raw.toLowerCase();
    if (lower.contains('/expression/') ||
        lower.contains('timeline_card_small_') ||
        lower.contains('img.t.sinajs.cn')) {
      continue;
    }
    var resolved = upgradeSinaImgHttps(raw);
    resolved = ShareActions.hdUrl(resolved);
    if (seen.add(resolved)) {
      pics.add(Pic(
        url: resolved,
        large: ShareActions.originalUrl(resolved),
        pid: Pic.extractPid(resolved),
      ));
    }
  }
  return pics;
}

Future<List<Pic>> _fetchCompicImages(String url) async {
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 6)
    ..userAgent =
        'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36';
  try {
    final req = await client.getUrl(Uri.parse(url));
    req.headers.set('Referer', 'https://weibo.com/');
    try {
      final cookie = await WeiboApi.instance.activeCookie();
      if (cookie.isNotEmpty) {
        req.headers.set('Cookie', cookie);
      }
    } catch (_) {}
    final resp = await req.close();
    if (resp.statusCode != 200) return const [];
    final body = await resp.transform(utf8.decoder).join();
    return extractImagesFromCompicHtml(body);
  } catch (_) {
    return const [];
  } finally {
    client.close(force: true);
  }
}

void _push(BuildContext context, Widget page) {
  Navigator.of(context).push(MaterialPageRoute(builder: (_) => page));
}

void openUserProfile(BuildContext context, User? user) {
  if (user == null || user.id.isEmpty) return;
  _push(
    context,
    UserPage(uid: user.id, initialName: user.name, initialAvatar: user.avatar),
  );
}

String? _absolute(String? href) {
  final raw = href?.trim() ?? '';
  if (raw.isEmpty) return null;
  if (raw.startsWith('http://') || raw.startsWith('https://')) return raw;
  if (raw.startsWith('//')) return 'https:$raw';
  if (raw.startsWith('/')) return 'https://weibo.com$raw';
  return 'https://$raw';
}
