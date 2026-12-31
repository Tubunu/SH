import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../core/session.dart';
import '../../core/settings.dart';
import '../../core/share_core.dart';
import '../app_theme.dart';
import '../common/in_app_web_page.dart';
import '../widgets/liquid_glass.dart';
import 'qr_scan_page.dart';

/// 1:1 复刻原版完整登录中心 (`WeiboWebAuthorizeActivity` + `WeiboSmsVerifyActivity` +
/// `QRCodeScanActivity` + `OP.java` 游客引导)。
///
/// 支持 4 种入口（已隐藏易被风控跳网页的账号密码 Tab）：
/// 1. WebView 网页授权（Android `CookieManager` / iOS `WKHTTPCookieStore` 原生提取完整 `HttpOnly` Cookie）
/// 2. 短信验证码免密登录（区号选择 + 获取验证码倒计时）
/// 3. Cookie 手动粘贴导入（`SUB=...`）
/// 4. 游客免登录先逛逛（`/2/guest/login` 浏览热门与超话）
class LoginPage extends ConsumerStatefulWidget {
  const LoginPage({super.key});

  @override
  ConsumerState<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends ConsumerState<LoginPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;
  WebViewController? _webController;
  WebViewCookieManager? _cookieManager;

  // SMS form
  final _phoneCtrl = TextEditingController();
  final _smsCodeCtrl = TextEditingController();
  String _areaCode = '0086';
  String _smsNumber = '';
  int _smsCountdown = 0;
  Timer? _smsTimer;

  // Manual cookie
  final _cookieCtrl = TextEditingController();

  bool _busy = false;
  bool _webViewReady = false;
  String _currentWebUrl = _loginUrl;
  String? _hint;

  static const _loginUrl =
      'https://passport.weibo.com/sso/signin?entry=wapsso&source=wapssowb&url=https%3A%2F%2Fweibo.com%2F';

  static const _areaChoices = <({String code, String label})>[
    (code: '0086', label: '+86 中国大陆'),
    (code: '00852', label: '+852 中国香港'),
    (code: '00853', label: '+853 中国澳门'),
    (code: '00886', label: '+886 中国台湾'),
    (code: '001', label: '+1 北美'),
    (code: '0081', label: '+81 日本'),
    (code: '0082', label: '+82 韩国'),
    (code: '0044', label: '+44 英国'),
  ];

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 3, vsync: this);
    try {
      _cookieManager = WebViewCookieManager();
      final controller = WebViewController()
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        ..setBackgroundColor(Colors.white)
        ..setNavigationDelegate(NavigationDelegate(
          onPageStarted: (url) {
            _currentWebUrl = url;
            if (!_webViewReady && mounted) setState(() => _webViewReady = true);
          },
          onUrlChange: (change) {
            final next = change.url;
            if (next != null && next.isNotEmpty) {
              _currentWebUrl = next;
            }
          },
          onPageFinished: (url) {
            _currentWebUrl = url;
            _tryCaptureWebView(silent: true);
          },
          onWebResourceError: (error) {
            if (mounted && error.isForMainFrame == true) {
              setState(() => _hint = '网页加载失败：${error.description}');
            }
          },
        ));
      _webController = controller;
      unawaited(_prepareAndLoadWebLogin(controller));
    } catch (_) {
      _webController = null;
      _cookieManager = null;
    }
  }

  Future<void> _prepareAndLoadWebLogin(WebViewController controller) async {
    // Clear stale/visitor cookies from prior sessions before starting OAuth so we
    // don't accidentally capture an expired or anonymous SUB cookie.
    try {
      await _cookieManager?.clearCookies();
    } catch (_) {}
    await ShareCore.instance.clearNativeWebCookies().catchError((_) => false);
    if (!mounted) return;
    await controller.loadRequest(Uri.parse(_loginUrl));
  }

  @override
  void dispose() {
    _tabs.dispose();
    _phoneCtrl.dispose();
    _smsCodeCtrl.dispose();
    _cookieCtrl.dispose();
    _smsTimer?.cancel();
    super.dispose();
  }

  Future<void> _sendSmsCode() async {
    final phone = _phoneCtrl.text.trim();
    if (phone.isEmpty) {
      setState(() => _hint = '请输入手机号码');
      return;
    }
    setState(() {
      _busy = true;
      _hint = null;
    });
    try {
      final res = await ShareCore.instance.loginSmsSend(phone: phone, area: _areaCode);
      if (!mounted) return;
      setState(() {
        _smsNumber = '${res['number'] ?? ''}';
        _busy = false;
        _smsCountdown = 60;
      });
      _smsTimer?.cancel();
      _smsTimer = Timer.periodic(const Duration(seconds: 1), (t) {
        if (!mounted || _smsCountdown <= 1) {
          t.cancel();
          if (mounted) setState(() => _smsCountdown = 0);
        } else {
          setState(() => _smsCountdown -= 1);
        }
      });
    } catch (e) {
      if (mounted) setState(() => _hint = '发送验证码失败：$e');
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _submitSmsLogin() async {
    final phone = _phoneCtrl.text.trim();
    final code = _smsCodeCtrl.text.trim();
    if (phone.isEmpty || code.isEmpty) {
      setState(() => _hint = '请输入手机号和短信验证码');
      return;
    }
    setState(() {
      _busy = true;
      _hint = null;
    });
    final ok = await ref.read(sessionProvider.notifier).completeSmsLogin(
          phone: phone,
          area: _areaCode,
          number: _smsNumber,
          code: code,
          isSmsLogin: true,
        );
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (!ok) _hint = ref.read(sessionProvider).error ?? '短信登录失败';
    });
    if (ok && Navigator.of(context).canPop()) {
      Navigator.of(context).pop(true);
    }
  }

  Future<String?> _collectCookiesAllLayers() async {
    // 1. Native Android CookieManager / iOS WKHTTPCookieStore (preserves HttpOnly SUB)
    final nativeHeader = await ShareCore.instance.getNativeWebCookies(allDomains: true);
    if (nativeHeader != null && nativeHeader.contains('SUB=')) {
      return nativeHeader;
    }

    // 2. Fallback: Flutter WebViewCookieManager (weibo.com last so its SUB/XSRF wins)
    final values = <String, String>{};
    final manager = _cookieManager;
    if (manager == null) return null;
    for (final uri in const [
      'https://login.sina.com.cn',
      'https://passport.weibo.cn',
      'https://passport.weibo.com',
      'https://api.weibo.cn',
      'https://m.weibo.cn',
      'https://weibo.com',
    ]) {
      try {
        final cookies = await manager.getCookies(domain: Uri.parse(uri));
        for (final cookie in cookies) {
          if (cookie.value.isNotEmpty) {
            values[cookie.name] = cookie.value;
          }
        }
      } catch (_) {}
    }
    if (!values.containsKey('SUB')) return null;
    return values.entries.map((e) => '${e.key}=${e.value}').join('; ');
  }

  bool _isPostLoginLandingUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return false;
    final host = uri.host.toLowerCase();
    return host == 'weibo.com' ||
        host == 'www.weibo.com' ||
        host == 'm.weibo.cn' ||
        host.endsWith('.weibo.cn') && !host.startsWith('passport.');
  }

  Future<void> _tryCaptureWebView({bool silent = false}) async {
    if (_busy) return;
    if (silent && !_isPostLoginLandingUrl(_currentWebUrl)) {
      return;
    }
    if (!silent) setState(() => _busy = true);
    try {
      final cookie = await _collectCookiesAllLayers();
      if (cookie == null) {
        if (!silent && mounted) {
          setState(() {
            _busy = false;
            _hint = '尚未获取到 SUB 登录态，请完成微博登录后再点击完成';
          });
        }
        return;
      }
      final ok = await ref.read(sessionProvider.notifier).loginWithCookie(cookie);
      if (!mounted) return;
      setState(() => _busy = false);
      if (!ok) {
        if (!silent) {
          setState(() => _hint = ref.read(sessionProvider).error ?? 'Cookie 验证失败');
        }
      } else if (Navigator.of(context).canPop()) {
        Navigator.of(context).pop(true);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        if (!silent) _hint = '$e';
      });
    }
  }

  Future<void> _importPastedCookie() async {
    final text = _cookieCtrl.text.trim();
    if (text.isEmpty) {
      setState(() => _hint = '请粘贴包含 SUB= 的微博 Cookie');
      return;
    }
    setState(() {
      _busy = true;
      _hint = null;
    });
    final ok = await ref.read(sessionProvider.notifier).loginWithCookie(text);
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (!ok) _hint = ref.read(sessionProvider).error ?? 'Cookie 无效或已过期';
    });
    if (ok && Navigator.of(context).canPop()) {
      Navigator.of(context).pop(true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final canPop = Navigator.of(context).canPop();
    final useGlass = ref.watch(settingsProvider.select((s) => s.useLiquidGlass));
    return ShareGlassScaffold(
      useGlass: useGlass,
      leading: canPop ? const ShareGlassBackButton() : null,
      titleText: '登录微博账号',
      trailing: ShareGlassActionPill(
        children: [
          ShareGlassActionPill.iconButton(
            icon: Icons.qr_code_scanner_rounded,
            iconSize: 21,
            tooltip: '扫码登录/解析二维码',
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const QrScanPage()),
            ),
          ),
          ShareGlassActionPill.iconButton(
            icon: Icons.help_outline_rounded,
            iconSize: 21,
            tooltip: '登录疑问',
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => const InAppWebPage(
                  url:
                      'https://kefu.weibo.com/?entry=client&sinainternalbrowser=topnav&showmenu=1&share_menu=1&lang=zh_CN',
                  title: '登录疑问',
                ),
              ),
            ),
          ),
        ],
      ),
      glassBottom: ShareGlassTabBar(
        controller: _tabs,
        tabs: const ['网页授权', '短信登录', 'Cookie'],
      ),
      classicAppBar: AppBar(
        title: const Text('登录微博账号'),
        leading: canPop ? const BackButton() : null,
        actions: [
          IconButton(
            tooltip: '扫码登录/解析二维码',
            icon: const Icon(Icons.qr_code_scanner),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const QrScanPage()),
            ),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => const InAppWebPage(
                  url:
                      'https://kefu.weibo.com/?entry=client&sinainternalbrowser=topnav&showmenu=1&share_menu=1&lang=zh_CN',
                  title: '登录疑问',
                ),
              ),
            ),
            child: Text('登录疑问', style: TextStyle(color: ShareColors.toolbarFg)),
          ),
        ],
        bottom: TabBar(
          controller: _tabs,
          labelColor: ShareColors.accent,
          unselectedLabelColor: ShareColors.textSecondary,
          indicatorColor: ShareColors.accent,
          tabs: const [
            Tab(text: '网页授权'),
            Tab(text: '短信登录'),
            Tab(text: 'Cookie'),
          ],
        ),
      ),
      body: Column(
        children: [
          if (_hint != null)
            MaterialBanner(
              content: Text(_hint!, style: const TextStyle(fontSize: 13)),
              backgroundColor: ShareColors.repostBg,
              actions: [
                TextButton(
                  onPressed: () => setState(() => _hint = null),
                  child: const Text('关闭'),
                ),
              ],
            ),
          Expanded(
            child: TabBarView(
              controller: _tabs,
              children: [
                _buildWebViewTab(),
                _buildSmsTab(),
                _buildCookieTab(),
              ],
            ),
          ),
          SafeArea(
            top: false,
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              decoration: BoxDecoration(
                color: ShareColors.cardBg,
                border: Border(top: BorderSide(color: ShareColors.divider)),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: _busy
                          ? null
                          : () async {
                              await ref.read(sessionProvider.notifier).continueAsGuest();
                              if (!context.mounted) return;
                              if (Navigator.of(context).canPop()) {
                                Navigator.of(context).pop(true);
                              }
                            },
                      child: const Text('先以游客身份逛逛（免登录看热门）'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildWebViewTab() {
    final controller = _webController;
    if (controller == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            '当前环境不支持内置网页组件，请使用上方“短信登录 / Cookie”方式登录。',
            textAlign: TextAlign.center,
            style: TextStyle(color: ShareColors.textSecondary, fontSize: 13.5),
          ),
        ),
      );
    }
    return Stack(
      children: [
        WebViewWidget(controller: controller),
        if (!_webViewReady) const LinearProgressIndicator(minHeight: 2),
        Positioned(
          right: 16,
          bottom: 16,
          child: FloatingActionButton.extended(
            onPressed: _busy ? null : () => _tryCaptureWebView(silent: false),
            icon: _busy
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                  )
                : const Icon(Icons.check),
            label: Text(_busy ? '提取中…' : '我已登录，导入凭证'),
          ),
        ),
      ],
    );
  }

  Widget _buildSmsTab() {
    return ListView(
      padding: const EdgeInsets.all(20),
      children: [
        DropdownButtonFormField<String>(
          initialValue: _areaCode,
          decoration: const InputDecoration(
            labelText: '国家/地区',
            border: OutlineInputBorder(),
          ),
          items: [
            for (final a in _areaChoices)
              DropdownMenuItem(value: a.code, child: Text(a.label)),
          ],
          onChanged: (v) {
            if (v != null) setState(() => _areaCode = v);
          },
        ),
        const SizedBox(height: 14),
        TextField(
          controller: _phoneCtrl,
          keyboardType: TextInputType.phone,
          decoration: const InputDecoration(
            labelText: '手机号码',
            prefixIcon: Icon(Icons.phone_android),
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 14),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _smsCodeCtrl,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: '短信验证码',
                  border: OutlineInputBorder(),
                ),
              ),
            ),
            const SizedBox(width: 10),
            SizedBox(
              height: 52,
              child: OutlinedButton(
                onPressed: (_busy || _smsCountdown > 0) ? null : _sendSmsCode,
                child: Text(_smsCountdown > 0 ? '${_smsCountdown}s' : '获取验证码'),
              ),
            ),
          ],
        ),
        const SizedBox(height: 20),
        SizedBox(
          height: 46,
          child: FilledButton(
            onPressed: _busy ? null : _submitSmsLogin,
            child: Text(_busy ? '验证中…' : '短信验证码登录'),
          ),
        ),
      ],
    );
  }

  Widget _buildCookieTab() {
    return ListView(
      padding: const EdgeInsets.all(20),
      children: [
        Text(
          '支持粘贴 weibo.com 或 m.weibo.cn 的完整 Cookie、Cookie-Editor JSON、DevTools 表格行、curl 命令或裸 SUB 值（需包含 HttpOnly 的 SUB=，注意浏览器 document.cookie 默认不含 SUB）。',
          style: TextStyle(fontSize: 12.5, height: 1.5, color: ShareColors.textSecondary),
        ),
        const SizedBox(height: 14),
        TextField(
          controller: _cookieCtrl,
          maxLines: 5,
          decoration: const InputDecoration(
            labelText: 'SUB=...; SUBP=...; XSRF-TOKEN=...',
            border: OutlineInputBorder(),
            alignLabelWithHint: true,
          ),
        ),
        const SizedBox(height: 16),
        SizedBox(
          height: 46,
          child: FilledButton(
            onPressed: _busy ? null : _importPastedCookie,
            child: Text(_busy ? '验证并导入中…' : '验证并导入账号'),
          ),
        ),
      ],
    );
  }
}
