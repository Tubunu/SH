import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../core/api.dart';
import '../../core/deep_link.dart';
import '../../core/models.dart';
import '../../core/settings.dart';
import '../../core/share_core.dart';
import '../../core/stopic.dart';
import '../app_theme.dart';
import '../detail/status_detail_page.dart';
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
      final targetUrl = await _resolveExpandedUrl(rawUrl, settings: settings);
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

      final targetUri = Uri.tryParse(targetUrl);
      final deepLink = targetUri != null ? DeepLinkTarget.parse(targetUri) : null;
      if (deepLink != null) {
        await openDeepLinkTarget(
          context,
          deepLink,
          fallbackUrl: targetUrl,
          title: segment.text,
          settings: settings,
        );
        return;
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
  for (var i = 0; i < 3; i++) {
    final uri = Uri.tryParse(current);
    if (uri == null) break;
    final host = uri.host.toLowerCase();
    final path = uri.path.toLowerCase();
    final isSinaUrl = (host.endsWith('weibo.cn') || host.endsWith('weibo.com')) &&
        path.contains('sinaurl');
    final isVisitor = host == 'passport.weibo.com' && path.contains('visitor');
    if (!isSinaUrl && !isVisitor) break;
    final next = uri.queryParameters['u'] ??
        uri.queryParameters['url'] ??
        uri.queryParameters['toasturl'];
    if (next == null || next.trim().isEmpty) break;
    final trimmed = next.trim();
    if (!trimmed.startsWith('http://') && !trimmed.startsWith('https://')) break;
    current = trimmed;
  }
  return current;
}

bool _isShortOrRedirectUrl(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null) return false;
  final host = uri.host.toLowerCase();
  final path = uri.path.toLowerCase();
  if (host == 't.cn' || host.endsWith('.t.cn')) return true;
  if ((host.endsWith('weibo.cn') || host.endsWith('weibo.com')) &&
      path.contains('sinaurl')) {
    return true;
  }
  return host == 'passport.weibo.com' && path.contains('visitor');
}

Future<String> _resolveExpandedUrl(String rawUrl, {AppSettings? settings}) async {
  var current = unwrapSinaRedirectUrl(rawUrl);
  final host = Uri.tryParse(current)?.host.toLowerCase() ?? '';
  if (host == 't.cn' || host.endsWith('.t.cn')) {
    try {
      final expanded = await ShareCore.instance.shortUrlExpand(current);
      final list = expanded['urls'];
      if (list is List && list.isNotEmpty && list.first is Map) {
        final longUrl = '${list.first['url_long'] ?? ''}'.trim();
        if (longUrl.startsWith('http')) {
          current = unwrapSinaRedirectUrl(longUrl);
        }
      }
    } catch (_) {}
  }

  if (_isShortOrRedirectUrl(current)) {
    current = await _probeHttpRedirects(current);
  }
  return current;
}

Future<String> _probeHttpRedirects(String url) async {
  var current = unwrapSinaRedirectUrl(url);
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 4)
    ..userAgent =
        'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36';
  String cookie = '';
  try {
    cookie = await WeiboApi.instance.activeCookie();
  } catch (_) {}
  try {
    for (var hop = 0; hop < 4; hop++) {
      if (!_isShortOrRedirectUrl(current)) break;
      final parsed = Uri.tryParse(current);
      if (parsed == null) break;
      final parsedLink = DeepLinkTarget.parse(parsed);
      if (parsedLink != null) break;

      String? nextRaw;
      final headReq = await client.openUrl('HEAD', parsed);
      headReq.followRedirects = false;
      headReq.headers.set('Referer', 'https://weibo.com/');
      if (cookie.isNotEmpty) headReq.headers.set('Cookie', cookie);
      final headResp = await headReq.close();
      final headLoc = headResp.headers.value(HttpHeaders.locationHeader);
      final headStatus = headResp.statusCode;
      await headResp.drain<void>().catchError((_) {});

      if (headStatus >= 300 &&
          headStatus < 400 &&
          headLoc != null &&
          headLoc.trim().isNotEmpty) {
        nextRaw = headLoc.trim();
      } else if (headStatus == 405 || headStatus == 200) {
        final getReq = await client.openUrl('GET', parsed);
        getReq.followRedirects = false;
        getReq.headers.set('Referer', 'https://weibo.com/');
        if (cookie.isNotEmpty) getReq.headers.set('Cookie', cookie);
        final getResp = await getReq.close();
        final getStatus = getResp.statusCode;
        final getLoc = getResp.headers.value(HttpHeaders.locationHeader);
        if (getStatus >= 300 &&
            getStatus < 400 &&
            getLoc != null &&
            getLoc.trim().isNotEmpty) {
          await getResp.drain<void>().catchError((_) {});
          nextRaw = getLoc.trim();
        } else if (getStatus == 200) {
          final body = await utf8.decoder
              .bind(getResp)
              .take(16)
              .join()
              .catchError((_) => '');
          nextRaw = _extractMetaOrJsRedirect(body);
        } else {
          await getResp.drain<void>().catchError((_) {});
        }
      }

      if (nextRaw == null || nextRaw.isEmpty) break;
      final nextUri = parsed.resolve(nextRaw);
      final next = unwrapSinaRedirectUrl(nextUri.toString());
      if (next == current) break;
      current = next;
    }
  } catch (_) {
  } finally {
    client.close(force: true);
  }
  return current;
}

String? _extractMetaOrJsRedirect(String html) {
  if (html.isEmpty) return null;
  for (final re in [
    RegExp(r'''http-equiv=["']refresh["'][^>]+url=([^"'\s>]+)''', caseSensitive: false),
    RegExp(r'''location\.(?:replace|href)\s*\(?\s*["'](https?://[^"']+)["']''',
        caseSensitive: false),
    RegExp(r'''(https?:\\?/\\?/(?:m\.)?weibo\.(?:com|cn)/[^\s"'<>\\]+)''',
        caseSensitive: false),
  ]) {
    final m = re.firstMatch(html);
    if (m != null) {
      final candidate = (m.group(1) ?? '').replaceAll(r'\/', '/').trim();
      if (candidate.startsWith('http://') || candidate.startsWith('https://')) {
        return candidate;
      }
    }
  }
  return null;
}

/// Navigates to the native Share page represented by [target], falling back to
/// [InAppWebPage] when [fallbackUrl] is given and native loading fails.
Future<void> openDeepLinkTarget(
  BuildContext context,
  DeepLinkTarget target, {
  String? fallbackUrl,
  String title = '链接',
  AppSettings? settings,
  bool showLoading = true,
  Future<Status> Function(String id)? fetchStatus,
  Future<String?> Function(String name)? resolveUserId,
}) async {
  final navigator = Navigator.of(context);
  final messenger = ScaffoldMessenger.maybeOf(context);
  switch (target.kind) {
    case DeepLinkKind.user:
      navigator.push(MaterialPageRoute(
        builder: (_) => UserPage(uid: target.value),
      ));
      return;

    case DeepLinkKind.search:
      navigator.push(MaterialPageRoute(
        builder: (_) => SearchPage(initialKeyword: target.keyword),
      ));
      return;

    case DeepLinkKind.status:
    case DeepLinkKind.userName:
      var cancelled = false;
      var dialogOpen = false;
      var dismissingProgrammatically = false;
      if (showLoading) {
        dialogOpen = true;
        showDialog<void>(
          context: context,
          useRootNavigator: false,
          barrierDismissible: true,
          barrierColor: Colors.black26,
          builder: (_) => PopScope(
            onPopInvokedWithResult: (didPop, _) {
              if (didPop) {
                dialogOpen = false;
                if (!dismissingProgrammatically) {
                  cancelled = true;
                }
              }
            },
            child: Center(
              child: Container(
                width: 68,
                height: 68,
                decoration: BoxDecoration(
                  color: ShareColors.cardBg,
                  borderRadius: BorderRadius.circular(12),
                ),
                alignment: Alignment.center,
                child: SizedBox(
                  width: 24,
                  height: 24,
                  child: CircularProgressIndicator(
                    strokeWidth: 2.2,
                    color: ShareColors.accent,
                  ),
                ),
              ),
            ),
          ),
        ).whenComplete(() {
          dialogOpen = false;
        });
      }

      void closeDialog() {
        if (dialogOpen && navigator.canPop()) {
          dialogOpen = false;
          dismissingProgrammatically = true;
          navigator.pop();
        }
      }

      try {
        if (target.kind == DeepLinkKind.status) {
          final status = await (fetchStatus ?? WeiboApi.instance.status)(target.value);
          closeDialog();
          if (cancelled || !context.mounted) return;
          navigator.push(MaterialPageRoute(
            builder: (_) => StatusDetailPage(status: status),
          ));
        } else {
          final uid = await (resolveUserId ?? WeiboApi.instance.userIdByName)(target.keyword);
          closeDialog();
          if (cancelled || !context.mounted) return;
          if (uid == null || uid.isEmpty) {
            messenger?.showSnackBar(
              SnackBar(content: Text('找不到用户「${target.keyword}」')),
            );
            return;
          }
          navigator.push(MaterialPageRoute(
            builder: (_) => UserPage(uid: uid, initialName: target.keyword),
          ));
        }
      } catch (e) {
        closeDialog();
        if (cancelled || !context.mounted) return;
        if (fallbackUrl != null && fallbackUrl.isNotEmpty) {
          await ShareActions.openWebUrl(
            context,
            fallbackUrl,
            title: title,
            settings: settings,
            allowNativeIntercept: false,
          );
        } else {
          final text = e.toString();
          final marker = text.indexOf('AnyhowException(');
          final readable = marker >= 0
              ? text
                  .substring(marker + 'AnyhowException('.length)
                  .replaceAll(RegExp(r'\)+$'), '')
                  .trim()
              : text;
          messenger?.showSnackBar(SnackBar(content: Text(readable)));
        }
      }
  }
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
