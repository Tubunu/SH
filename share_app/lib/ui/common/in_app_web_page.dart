import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../core/api.dart';
import '../../core/deep_link.dart';
import '../../core/models.dart';
import '../../core/settings.dart';
import '../../core/share_core.dart';
import '../app_theme.dart';
import '../media/gallery_page.dart';
import '../widgets/liquid_glass.dart';
import 'segment_actions.dart';
import 'share_actions.dart';

/// A thin in-app browser that reuses the session the native layer already
/// holds, so pages that require the signed-in account work without a second
/// login.
///
/// Used as a guaranteed-working escape hatch for features whose native API a
/// visitor session cannot reach (currently 私信).
class InAppWebPage extends ConsumerStatefulWidget {
  final String url;
  final String title;
  final bool allowNativeIntercept;

  const InAppWebPage({
    super.key,
    required this.url,
    required this.title,
    this.allowNativeIntercept = true,
  });

  @override
  ConsumerState<InAppWebPage> createState() => _InAppWebPageState();
}

class _InAppWebPageState extends ConsumerState<InAppWebPage> {
  late final WebViewController _controller;
  final WebViewCookieManager _cookies = WebViewCookieManager();

  bool _ready = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(ShareColors.cardBg)
      ..setNavigationDelegate(NavigationDelegate(
        onNavigationRequest: (req) {
          if (req.isMainFrame) {
            final unwrapped = unwrapSinaRedirectUrl(req.url);
            if (isDirectImageUrl(unwrapped) && mounted) {
              final normalized = upgradeSinaImgHttps(unwrapped);
              GalleryPage.open(
                context,
                pics: [Pic(url: normalized, large: ShareActions.originalUrl(normalized))],
              );
              return NavigationDecision.prevent;
            }
            if (widget.allowNativeIntercept && mounted) {
              final uri = Uri.tryParse(unwrapped);
              final deepLink = uri != null ? DeepLinkTarget.parse(uri) : null;
              if (deepLink != null) {
                openDeepLinkTarget(
                  context,
                  deepLink,
                  fallbackUrl: unwrapped,
                  title: widget.title,
                  settings: ref.read(settingsProvider),
                );
                return NavigationDecision.prevent;
              }
            }
          }
          return NavigationDecision.navigate;
        },
        onPageFinished: (_) {
          _injectNightMode();
          if (mounted) setState(() => _ready = true);
        },
        onWebResourceError: (e) {
          if (e.isForMainFrame == true && mounted) {
            setState(() => _error = '页面加载失败：${e.description}');
          }
        },
      ));
    _bootstrap();
  }

  /// 强制内置浏览器跟随应用开启夜间模式 — inverts the page when the app is in a
  /// dark theme, so official pages stop flashing white.
  Future<void> _injectNightMode() async {
    if (!mounted) return;
    final settings = ref.read(settingsProvider);
    final dark = ShareThemePreset.byKey(settings.themeKey).dark;
    if (!dark || !settings.webviewNight) return;
    await _controller.runJavaScript('''
      (function() {
        if (document.getElementById('__share_night')) return;
        var style = document.createElement('style');
        style.id = '__share_night';
        style.innerHTML = 'html{filter:invert(1) hue-rotate(180deg);background:#000}'
          + 'img,video,canvas,svg{filter:invert(1) hue-rotate(180deg)}';
        document.documentElement.appendChild(style);
      })();
    ''');
  }

  Future<void> _bootstrap() async {
    try {
      final header = await WeiboApi.instance.activeCookie();
      if (header.isNotEmpty) {
        for (final pair in header.split(';')) {
          final index = pair.indexOf('=');
          if (index <= 0) continue;
          final name = pair.substring(0, index).trim();
          final value = pair.substring(index + 1).trim();
          if (name.isEmpty || value.isEmpty) continue;
          for (final domain in const ['.weibo.com', '.weibo.cn']) {
            try {
              await _cookies.setCookie(WebViewCookie(
                name: name,
                value: value,
                domain: domain,
                path: '/',
              ));
            } catch (_) {
              // Some WebView implementations reject certain domains; the
              // others still apply.
            }
          }
        }
      }
    } catch (_) {
      // Cookie seeding is best effort — the page may still work anonymously.
    }
    final unwrapped = unwrapSinaRedirectUrl(widget.url);
    if (isDirectImageUrl(unwrapped) && mounted) {
      final normalized = upgradeSinaImgHttps(unwrapped);
      Navigator.of(context).pushReplacement(
        MaterialPageRoute(
          builder: (_) => GalleryPage(
            pics: [Pic(url: normalized, large: ShareActions.originalUrl(normalized))],
          ),
        ),
      );
      return;
    }
    await _controller.loadRequest(
      Uri.parse(unwrapped),
      headers: const {'Referer': 'https://weibo.com/'},
    );
  }

  @override
  Widget build(BuildContext context) {
    final useGlass = ref.watch(settingsProvider.select((s) => s.useLiquidGlass));
    void openExternal() {
      final s = ref.read(settingsProvider);
      ShareCore.instance.openExternalUrl(
        widget.url,
        useCustomTabs: s.customTabsUi,
        toolbarColor: ShareColors.toolbarBg.toARGB32(),
      );
    }

    return ShareGlassScaffold(
      useGlass: useGlass,
      titleText: widget.title,
      trailing: ShareLiquidGlassButton(
        width: 44,
        height: 44,
        tooltip: '在外部浏览器打开',
        onTap: openExternal,
        child: Icon(
          Icons.open_in_new_rounded,
          size: 20,
          color: ShareColors.textPrimary,
        ),
      ),
      classicAppBar: AppBar(
        title: Text(widget.title),
        actions: [
          IconButton(
            tooltip: '在外部浏览器打开',
            icon: const Icon(Icons.open_in_new_rounded, size: 20),
            onPressed: openExternal,
          ),
        ],
      ),
      body: Column(
        children: [
          if (_error != null)
            Container(
              width: double.infinity,
              color: ShareColors.accent.withValues(alpha: 0.10),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              child: Text(
                _error!,
                style: TextStyle(fontSize: 12.5, color: ShareColors.textSecondary),
              ),
            ),
          Expanded(
            child: Stack(
              children: [
                WebViewWidget(controller: _controller),
                if (!_ready)
                  const Center(
                    child: SizedBox(
                      width: 22,
                      height: 22,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
