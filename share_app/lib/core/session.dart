import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../src/rust/api/share_api.dart' show CoreInitResult;
import 'api.dart';
import 'following_directory.dart';
import 'share_core.dart';

class SessionState {
  final SessionAccount? account;
  final bool loading;
  final String? error;

  const SessionState({this.account, this.loading = false, this.error});

  bool get isLoggedIn => account != null && !account!.isGuest;

  SessionState copyWith({
    SessionAccount? account,
    bool? loading,
    String? error,
    bool clearError = false,
    bool clearAccount = false,
  }) {
    return SessionState(
      account: clearAccount ? null : (account ?? this.account),
      loading: loading ?? this.loading,
      error: clearError ? null : (error ?? this.error),
    );
  }
}

SessionAccount? initialSessionAccount;

class SessionNotifier extends StateNotifier<SessionState> {
  static const _lastActiveAccountKey = 'share_last_active_account_v1';

  SessionNotifier({SessionAccount? initialAccount})
      : super(
          SessionState(
            account: initialAccount,
            loading: initialAccount == null,
          ),
        );

  /// Fast SharedPreferences hint so mobile-only SQLite accounts also get Frame-1
  /// cached feed preloading in `main()` before Rust SQLite initialization completes.
  static Future<SessionAccount?> loadLastActiveAccountHint() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_lastActiveAccountKey);
      if (raw == null || raw.isEmpty) return null;
      final map = jsonDecode(raw);
      if (map is! Map) return null;
      final uid = '${map['uid'] ?? ''}'.trim();
      if (uid.isEmpty) return null;
      return SessionAccount(
        uid: uid,
        screenName: '${map['screenName'] ?? uid}',
        avatar: '${map['avatar'] ?? ''}',
        isGuest: false,
        active: true,
      );
    } catch (_) {
      return null;
    }
  }

  static Future<void> _persistLastActiveAccountHint(SessionAccount? account) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (account == null || account.isGuest || account.uid.isEmpty) {
        await prefs.remove(_lastActiveAccountKey);
      } else {
        await prefs.setString(
          _lastActiveAccountKey,
          jsonEncode({
            'uid': account.uid,
            'screenName': account.screenName,
            'avatar': account.avatar,
          }),
        );
      }
    } catch (_) {}
  }

  Future<void> bootstrap({bool silent = false}) async {
    if (!silent) {
      state = state.copyWith(loading: true, clearError: true);
    }
    try {
      CoreInitResult? coreInit;
      try {
        coreInit = await ShareCore.instance.init();
      } catch (_) {}
      final webAccount = await _safeCurrentAccount();
      var account = webAccount;

      if (coreInit != null && coreInit.hasAuthenticatedUser && coreInit.activeUid.isNotEmpty) {
        String resolvedName = coreInit.activeName;
        String resolvedAvatar = coreInit.activeAvatar;
        if (resolvedName.isEmpty) {
          try {
            final sqlAccounts = await ShareCore.instance.accounts();
            final active = sqlAccounts.where((a) => a.uid == coreInit!.activeUid).firstOrNull ??
                sqlAccounts.firstOrNull;
            if (active != null) {
              if (active.name.isNotEmpty) resolvedName = active.name;
              if (resolvedAvatar.isEmpty) resolvedAvatar = active.avatar;
            }
          } catch (_) {}
        }
        if (resolvedName.isEmpty) resolvedName = coreInit.activeUid;

        if (account == null || account.uid != coreInit.activeUid || account.isGuest) {
          account = SessionAccount(
            uid: coreInit.activeUid,
            screenName: resolvedName,
            avatar: resolvedAvatar,
            isGuest: false,
            active: true,
          );
        }

        // Sync SQLite mobile account + cleaned cookie back into WebClient only when needed.
        final needsCookieSync = webAccount == null ||
            webAccount.uid != coreInit.activeUid ||
            webAccount.isGuest ||
            (coreInit.activeCookie.isNotEmpty && !silent);
        if (needsCookieSync &&
            (coreInit.activeCookie.isNotEmpty ||
                webAccount == null ||
                webAccount.uid != coreInit.activeUid ||
                webAccount.isGuest)) {
          try {
            final synced = await WeiboApi.instance.syncAccountCookie(
              uid: coreInit.activeUid,
              screenName: resolvedName,
              avatar: resolvedAvatar,
              cookie: coreInit.activeCookie,
            );
            account = synced;
          } catch (_) {}
        }
      } else if (account != null && account.isGuest) {
        await WeiboApi.instance.ensureGuestSession().catchError((_) {});
      }

      if (!silent ||
          state.loading ||
          state.account?.uid != account?.uid ||
          state.account?.isGuest != account?.isGuest ||
          state.account?.screenName != account?.screenName ||
          state.account?.avatar != account?.avatar) {
        state = SessionState(account: account, loading: false);
      }
      if (account != null && !account.isGuest && account.uid.isNotEmpty) {
        unawaited(_persistLastActiveAccountHint(account));
        unawaited(FollowingDirectory.instance.ensureSynced(account.uid));
      } else if (account == null) {
        unawaited(_persistLastActiveAccountHint(null));
      }
    } catch (e) {
      if (!silent || state.loading) {
        state = SessionState(account: state.account, loading: false, error: _humanize(e));
      }
    }
  }

  Future<SessionAccount?> _safeCurrentAccount() async {
    try {
      return await WeiboApi.instance.currentAccount();
    } catch (_) {
      return null;
    }
  }

  /// Authenticates with Weibo username/password via official mobile RSA `/2/account/login`.
  ///
  /// Returns raw result map: `status == 'ok'` means logged in cleanly;
  /// `status == 'challenge'` means caller must open Safety Verify / SMS / Captcha UI.
  Future<Map<String, dynamic>> loginWithPassword({
    required String username,
    required String password,
    String? cptId,
    String? cptCode,
    String? alt,
  }) async {
    state = state.copyWith(loading: true, clearError: true);
    try {
      final res = await ShareCore.instance.loginPassword(
        username: username,
        password: password,
        cptId: cptId,
        cptCode: cptCode,
        alt: alt,
      );
      if (res['status'] == 'ok') {
        await _syncAfterMobileAuth(res);
      } else {
        state = state.copyWith(
          loading: false,
          error: res['errmsg']?.toString(),
        );
      }
      return res;
    } catch (e) {
      final msg = _humanize(e);
      state = state.copyWith(loading: false, error: msg);
      return {'status': 'error', 'errmsg': msg};
    }
  }

  /// Completes SMS login or risk-control secondary SMS check via `/2/account/login`.
  Future<bool> completeSmsLogin({
    required String phone,
    required String area,
    required String number,
    required String code,
    required bool isSmsLogin,
    String? username,
    String? password,
    String? retcode,
  }) async {
    state = state.copyWith(loading: true, clearError: true);
    try {
      final res = await ShareCore.instance.loginSmsVerify(
        phone: phone,
        area: area,
        number: number,
        code: code,
        isSmsLogin: isSmsLogin,
        username: username,
        password: password,
        retcode: retcode,
      );
      if (res['status'] == 'ok') {
        await _syncAfterMobileAuth(res);
        return true;
      }
      state = state.copyWith(
        loading: false,
        error: res['errmsg']?.toString() ?? '验证失败',
      );
      return false;
    } catch (e) {
      state = state.copyWith(loading: false, error: _humanize(e));
      return false;
    }
  }

  Future<void> _syncAfterMobileAuth(Map<String, dynamic> res) async {
    final acc = res['account'] as Map<String, dynamic>? ?? const {};
    final raw = res['raw'] as Map<String, dynamic>? ?? const {};
    final uid = '${acc['uid'] ?? raw['uid'] ?? ''}';
    final name = '${acc['name'] ?? raw['user']?['screen_name'] ?? uid}';
    final avatar = '${acc['avatar'] ?? raw['user']?['avatar_hd'] ?? ''}';

    // Always synchronize mobile account & sanitized Cookie into WebClient/session.json.
    final flatCookie = _extractCookieHeader(raw['cookie']) ??
        (await ShareCore.instance.getActiveWebCookie().catchError((_) => null)) ??
        '';
    SessionAccount syncedAccount = SessionAccount(
      uid: uid,
      screenName: name.isEmpty ? uid : name,
      avatar: avatar,
      isGuest: false,
      active: true,
    );
    if (uid.isNotEmpty) {
      try {
        syncedAccount = await WeiboApi.instance.syncAccountCookie(
          uid: uid,
          screenName: syncedAccount.screenName,
          avatar: avatar,
          cookie: flatCookie,
        );
      } catch (_) {}
    }

    state = SessionState(
      account: syncedAccount,
      loading: false,
    );
    if (!syncedAccount.isGuest && syncedAccount.uid.isNotEmpty) {
      unawaited(_persistLastActiveAccountHint(syncedAccount));
      unawaited(
        FollowingDirectory.instance.ensureSynced(syncedAccount.uid, force: true),
      );
    }
  }

  Future<bool> loginWithCookie(String cookie) async {
    state = state.copyWith(loading: true, clearError: true);
    final normalized = _extractCookieHeader(cookie) ?? cookie.trim();
    if (normalized.isEmpty || !normalized.contains('SUB=')) {
      final hasCompanionOnly = normalized.contains('SUBP=') ||
          normalized.contains('XSRF-TOKEN=') ||
          normalized.contains('SCF=');
      state = state.copyWith(
        loading: false,
        error: hasCompanionOnly
            ? '缺少核心 HttpOnly 字段 SUB=（浏览器控制台 document.cookie 看不到 SUB）。请从 F12「Network 请求头 Cookie:」或「Application -> Cookies -> SUB」或 Cookie-Editor 复制完整 Cookie'
            : 'Cookie 中未找到有效的 SUB= 字段，请粘贴包含 SUB= 的完整 Cookie 或裸 SUB 值',
      );
      return false;
    }
    try {
      final account = await WeiboApi.instance.loginWithCookie(normalized);
      var resolvedAccount = account;
      try {
        final sqlAccount = await ShareCore.instance.importCookie(
          normalized,
          uidHint: account.uid,
          nameHint: account.screenName,
        );
        final refreshedCookie =
            await ShareCore.instance.getActiveWebCookie().catchError((_) => null);
        if (refreshedCookie != null && refreshedCookie.isNotEmpty) {
          resolvedAccount = await WeiboApi.instance
              .syncAccountCookie(
                uid: sqlAccount.uid.isNotEmpty ? sqlAccount.uid : account.uid,
                screenName: sqlAccount.name.isNotEmpty
                    ? sqlAccount.name
                    : account.screenName,
                avatar: sqlAccount.avatar.isNotEmpty
                    ? sqlAccount.avatar
                    : account.avatar,
                cookie: refreshedCookie,
              )
              .catchError((_) => account);
        }
      } catch (_) {}
      state = SessionState(account: resolvedAccount, loading: false);
      if (!resolvedAccount.isGuest && resolvedAccount.uid.isNotEmpty) {
        unawaited(_persistLastActiveAccountHint(resolvedAccount));
        unawaited(
          FollowingDirectory.instance
              .ensureSynced(resolvedAccount.uid, force: true),
        );
      }
      return true;
    } catch (e) {
      try {
        final sqlAccount = await ShareCore.instance.importCookie(normalized);
        final activeCookie =
            await ShareCore.instance.getActiveWebCookie().catchError((_) => null);
        final displayName =
            sqlAccount.name.isEmpty ? sqlAccount.uid : sqlAccount.name;
        final synced = await WeiboApi.instance
            .syncAccountCookie(
              uid: sqlAccount.uid,
              screenName: displayName,
              avatar: sqlAccount.avatar,
              cookie: activeCookie ?? normalized,
            )
            .catchError(
              (_) => SessionAccount(
                uid: sqlAccount.uid,
                screenName: displayName,
                avatar: sqlAccount.avatar,
                isGuest: false,
                active: true,
              ),
            );
        state = SessionState(account: synced, loading: false);
        if (!synced.isGuest && synced.uid.isNotEmpty) {
          unawaited(_persistLastActiveAccountHint(synced));
          unawaited(
            FollowingDirectory.instance.ensureSynced(synced.uid, force: true),
          );
        }
        return true;
      } catch (sqlErr) {
        state = state.copyWith(loading: false, error: _humanize(sqlErr));
        return false;
      }
    }
  }

  Future<void> continueAsGuest() async {
    state = state.copyWith(loading: true, clearError: true);
    try {
      await ShareCore.instance.guestLogin().catchError((_) => <String, dynamic>{});
      await WeiboApi.instance.ensureGuestSession().catchError((_) {});
      final account = SessionAccount(
        uid: '',
        screenName: '访客',
        avatar: '',
        isGuest: true,
        active: true,
      );
      unawaited(_persistLastActiveAccountHint(null));
      state = SessionState(account: account, loading: false);
    } catch (e) {
      state = state.copyWith(loading: false, error: _humanize(e));
    }
  }

  Future<void> switchTo(String uid) async {
    try {
      await ShareCore.instance.switchAccount(uid);
    } catch (_) {}
    await WeiboApi.instance.switchAccount(uid).catchError((_) {});
    await bootstrap();
  }

  Future<bool> remove(String uid) async {
    try {
      await ShareCore.instance.deleteAccount(uid).catchError((_) => false);
      await WeiboApi.instance.removeAccount(uid).catchError((_) {});
      await bootstrap();
      return true;
    } catch (e) {
      state = state.copyWith(error: _humanize(e));
      return false;
    }
  }

  Future<void> logout() async {
    await ShareCore.instance.logoutCurrent().catchError((_) => null);
    await ShareCore.instance.clearNativeWebCookies().catchError((_) => false);
    await WeiboApi.instance.logout().catchError((_) {});
    unawaited(_persistLastActiveAccountHint(null));
    state = const SessionState();
  }

  static const _cookieAttrNames = {
    'expires',
    'max-age',
    'domain',
    'path',
    'samesite',
    'priority',
    'httponly',
    'secure',
  };

  static const _canonicalCookieNames = {
    'sub': 'SUB',
    'subp': 'SUBP',
    'scf': 'SCF',
    'alf': 'ALF',
    'ssologinstate': 'SSOLoginState',
    'xsrf-token': 'XSRF-TOKEN',
    'weibocn_from': 'WEIBOCN_FROM',
    'mlogin': 'MLOGIN',
    '_t_wm': '_T_WM',
    'wbpsess': 'WBPSESS',
    'sinaglobal': 'SINAGLOBAL',
    'ulv': 'ULV',
    'uor': 'UOR',
  };

  /// Parses raw cookies copied from browser DevTools, Cookie-Editor JSON exports,
  /// `curl` commands, HTTP header blocks, or bare `SUB` tokens into a canonical header.
  static String? normalizeCookieInput(String raw) => _extractCookieHeaderStatic(raw);

  static String? _extractCookieHeaderStatic(dynamic cookieObj) {
    final jar = <String, String>{};
    if (cookieObj is String && cookieObj.isNotEmpty) {
      _collectCleanCookiesStatic(cookieObj, jar);
    } else if (cookieObj is Map) {
      final inner = cookieObj['cookie'] is Map ? cookieObj['cookie'] as Map : cookieObj;
      final keys = inner.keys.map((k) => '$k').toList()
        ..sort((a, b) => _cookieDomainPriorityStatic(a).compareTo(_cookieDomainPriorityStatic(b)));
      for (final key in keys) {
        final val = inner[key];
        if (val is String && val.isNotEmpty) {
          _collectCleanCookiesStatic(val, jar);
        }
      }
    }
    if (jar.isEmpty) return null;
    return jar.entries.map((e) => '${e.key}=${e.value}').join('; ');
  }

  static String _sanitizeCookieValue(String raw) {
    var v = raw.trim().replaceAll(RegExp(r'[\r\n\t\u200B-\u200D\uFEFF]'), '');
    if ((v.startsWith('"') && v.endsWith('"') && v.length >= 2) ||
        (v.startsWith("'") && v.endsWith("'") && v.length >= 2)) {
      v = v.substring(1, v.length - 1).trim();
    }
    return v;
  }

  static bool _isAsciiHeaderSafe(String value) {
    if (value.isEmpty) return false;
    for (final unit in value.codeUnits) {
      if (unit < 0x20 || unit >= 0x7F) return false;
    }
    return true;
  }

  static void _putCookiePair(String rawName, String rawValue, Map<String, String> out) {
    final k = rawName.trim();
    final v = _sanitizeCookieValue(rawValue);
    if (k.isEmpty || v.isEmpty || _cookieAttrNames.contains(k.toLowerCase())) {
      return;
    }
    if (!_isAsciiHeaderSafe(k) || !_isAsciiHeaderSafe(v)) return;
    final canonical = _canonicalCookieNames[k.toLowerCase()] ?? k;
    out[canonical] = v;
  }

  static void _collectJsonCookies(dynamic decoded, Map<String, String> out) {
    if (decoded is List) {
      for (final item in decoded) {
        if (item is Map) {
          final name = '${item['name'] ?? item['Name'] ?? ''}'.trim();
          final value = '${item['value'] ?? item['Value'] ?? ''}'.trim();
          if (name.isNotEmpty && value.isNotEmpty) {
            _putCookiePair(name, value, out);
          }
        }
      }
      return;
    }
    if (decoded is Map) {
      final nestedCookies = decoded['cookies'] ??
          (decoded['data'] is Map ? (decoded['data'] as Map)['cookies'] : null);
      if (nestedCookies is List) {
        _collectJsonCookies(nestedCookies, out);
        if (out.isNotEmpty) return;
      }
      for (final entry in decoded.entries) {
        final k = '${entry.key}'.trim();
        final v = '${entry.value ?? ''}'.trim();
        if (k.isNotEmpty && v.isNotEmpty && entry.value is! Map && entry.value is! List) {
          _putCookiePair(k, v, out);
        }
      }
    }
  }

  static void _collectCleanCookiesStatic(String raw, Map<String, String> out) {
    final trimmed = raw.trim().replaceAll(RegExp(r'[\u200B-\u200D\uFEFF]'), '');
    if (trimmed.isEmpty) return;

    // 1. Browser extension JSON exports: [{"name":"SUB","value":"..."}],
    //    {"cookies": [...]}, or {"SUB":"..."}
    if ((trimmed.startsWith('[') && trimmed.endsWith(']')) ||
        (trimmed.startsWith('{') && trimmed.endsWith('}'))) {
      try {
        final decoded = jsonDecode(trimmed);
        _collectJsonCookies(decoded, out);
        if (out.isNotEmpty) return;
      } catch (_) {}
    }

    // 2. cURL command paste: extract `-H 'cookie: ...'` or `-b '...'`
    var effective = trimmed;
    final curlMatch = RegExp(
      r'''(?:-H\s+['"]cookie:\s*|-b\s+['"]|--cookie\s+['"])([^'"]+)['"]''',
      caseSensitive: false,
    ).firstMatch(effective);
    if (curlMatch != null && curlMatch.group(1) != null) {
      effective = curlMatch.group(1)!.trim();
    }

    // 2.5. Bare SUB token copied directly without `SUB=` (must run before `=` pair
    //      splitting so trailing base64 `=` / `==` padding is not misread as `key=value`,
    //      while leaving TSV / `Name: value` / multi-line strings to step 3).
    if (!effective.contains('\t') && !effective.contains(':')) {
      final bareCandidate = _sanitizeCookieValue(effective);
      if (!bareCandidate.contains(';') &&
          !bareCandidate.contains(RegExp(r'\s')) &&
          bareCandidate.length >= 20 &&
          _isAsciiHeaderSafe(bareCandidate) &&
          (!bareCandidate.contains('=') ||
              RegExp(r'^[A-Za-z0-9._\-+/%]+={1,3}$').hasMatch(bareCandidate))) {
        out['SUB'] = bareCandidate;
        return;
      }
    }

    // 3. Multi-line HTTP headers / DevTools TSV tables / Netscape cookies.txt / Cookie strings
    for (var line in effective.split(RegExp(r'[\r\n]+'))) {
      line = line.trim();
      if (line.isEmpty || line.startsWith('#')) continue;

      // Tab-separated DevTools Application->Cookies rows or Netscape cookies.txt
      if (line.contains('\t')) {
        final cols = line.split('\t');
        if (cols.length >= 7 &&
            (cols[1].trim().toUpperCase() == 'TRUE' ||
                cols[1].trim().toUpperCase() == 'FALSE')) {
          _putCookiePair(cols[5], cols[6], out);
          continue;
        }
        if (cols.length >= 2) {
          final c0 = cols[0].trim();
          final c1 = cols[1].trim();
          if (c0.toLowerCase() != 'name' &&
              c0.isNotEmpty &&
              c1.isNotEmpty &&
              !c0.contains(' ')) {
            _putCookiePair(c0, c1, out);
            continue;
          }
        }
      }

      final headerMatch = RegExp(r'^([A-Za-z0-9\-_]+)\s*:\s*(.*)$').firstMatch(line);
      if (headerMatch != null) {
        final hdrName = headerMatch.group(1)!.toLowerCase();
        if (hdrName == 'cookie' || hdrName == 'set-cookie') {
          line = headerMatch.group(2)!.trim();
        } else if (_canonicalCookieNames.containsKey(hdrName)) {
          _putCookiePair(headerMatch.group(1)!, headerMatch.group(2)!, out);
          continue;
        } else {
          // Skip unrelated pasted HTTP headers such as User-Agent:, Referer:, Accept:, etc.
          continue;
        }
      }
      for (final seg in line.split(';')) {
        final t = seg.trim();
        final eq = t.indexOf('=');
        if (eq <= 0) continue;
        final k = t.substring(0, eq).trim();
        final v = t.substring(eq + 1).trim();
        if (k.contains(' ')) continue;
        _putCookiePair(k, v, out);
      }
    }
  }

  static int _cookieDomainPriorityStatic(String domain) => switch (domain) {
        '.weibo.com' || 'weibo.com' => 3,
        '.weibo.cn' || 'weibo.cn' => 2,
        '.sina.com.cn' => 1,
        _ => 0,
      };

  String? _extractCookieHeader(dynamic cookieObj) => _extractCookieHeaderStatic(cookieObj);

  String _humanize(Object error) {
    final text = error.toString();
    final marker = text.indexOf('AnyhowException(');
    if (marker >= 0) {
      return text
          .substring(marker + 'AnyhowException('.length)
          .replaceAll(RegExp(r'\)+$'), '')
          .trim();
    }
    return text;
  }
}

final sessionProvider = StateNotifierProvider<SessionNotifier, SessionState>((ref) {
  return SessionNotifier(initialAccount: initialSessionAccount);
});
