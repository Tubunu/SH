import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/session.dart';
import '../../core/image_disk_cache.dart';
import '../../core/liquid_glass.dart';
import '../../core/settings.dart';
import '../../core/settings_spec.dart';
import '../app_theme.dart';
import '../theme/theme_page.dart';
import '../widgets/liquid_glass.dart';
import 'about_page.dart';
import 'accounts_page.dart';
import '../compose/drafts_page.dart';
import 'pref_page.dart';

/// 设置 —— the original `SettingsActivity` hub (g.xml): three categories and
/// eleven entries, in the same order and with the same titles. Every entry now
/// opens a real screen built from `settings_spec.dart`.
class SettingsPage extends ConsumerWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final session = ref.watch(sessionProvider);

    final settings = ref.watch(settingsProvider);
    final rows = <Widget>[];
    String? category;
    for (var i = 0; i < settingsRoot.length; i++) {
      final entry = settingsRoot[i];
      if (entry.category != null) {
        category = entry.category;
        rows.add(_section(category!));
      }
      rows.add(_navRow(
        entry.title,
        trailing: _countLabel(entry.route ?? ''),
        onTap: () => _openPage(context, entry.route ?? ''),
      ));
      final lastOfCategory =
          i == settingsRoot.length - 1 || settingsRoot[i + 1].category != null;
      if (lastOfCategory) {
        switch (category) {
          case '显示设置':
            rows.add(_navRow(
              '主题外观',
              trailing: ShareThemePreset.byKey(settings.themeKey).name,
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const ThemePage()),
              ),
            ));
            if (LiquidGlassCapability.instance.isSupported) {
              rows.add(
                SwitchListTile.adaptive(
                  key: const ValueKey('settings_ios_liquid_glass_switch'),
                  dense: true,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                  title: const Text('液态玻璃 UI', style: TextStyle(fontSize: 15)),
                  subtitle: Text(
                    'iOS 26 / 27 原生液态玻璃外观，关闭可切回经典界面',
                    style: TextStyle(
                      fontSize: 12,
                      color: ShareColors.textSecondary,
                    ),
                  ),
                  value: settings.iosLiquidGlassEnabled,
                  onChanged: (v) =>
                      ref.read(settingsProvider.notifier).setIosLiquidGlass(v),
                ),
              );
            }
          case '其他':
            rows.add(_navRow('草稿箱', trailing: '', onTap: () {
              Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const DraftsPage()),
              );
            }));
            rows.add(_navRow('导出配置 (JSON)', trailing: '备份', onTap: () {
              _exportConfigSheet(context, ref);
            }));
            rows.add(_navRow('导入配置', trailing: '恢复', onTap: () {
              _importConfigSheet(context, ref);
            }));
            rows.add(_navRow('分享', trailing: '', onTap: () => _shareSheet(context)));
        }
      }
    }

    final useGlass = settings.useLiquidGlass;
    final topPad = MediaQuery.paddingOf(context).top;
    final list = ListView(
      key: const PageStorageKey<String>('settings_page_list'),
      padding: EdgeInsets.only(
        top: useGlass ? topPad + 56 : 0,
        bottom: 28,
      ),
      children: [
        _accountStrip(context, ref, session),
        ...rows,
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 22, 16, 0),
          child: Text(
            'Share 4.0',
            style: TextStyle(fontSize: 11.5, color: ShareColors.textHint),
          ),
        ),
      ],
    );

    if (useGlass) {
      return Scaffold(
        body: Stack(
          children: [
            Positioned.fill(child: list),
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: ShareGlassTopBar(
                leading: const ShareGlassBackButton(),
                title: Text(
                  '设置',
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w600,
                    color: ShareColors.textPrimary,
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    }

    return Scaffold(
      appBar: AppBar(title: const Text('设置')),
      body: list,
    );
  }

  /// Item count read straight from the spec so the hub never drifts.
  String _countLabel(String route) {
    final page = PrefPage.byKey(route);
    if (page == null) return '';
    final n = page.all.where((i) => i.kind != PrefKind.nav).length +
        _extra(route).expand((g) => g.items).length;
    return '$n 项';
  }

  void _openPage(BuildContext context, String route) {
    if (route == 'about') {
      Navigator.of(context).push(
        MaterialPageRoute(builder: (_) => const AboutPage()),
      );
      return;
    }
    final page = PrefPage.byKey(route);
    if (page == null) return;
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => PrefPageView(page: page, extra: _extra(page.key), bridges: sharedBridges),
    ));
  }

  /// Rows that are Flutter-port specific and therefore have no counterpart in
  /// `res/xml/g..q.xml`.
  List<PrefGroup> _extra(String pageKey) {
    switch (pageKey) {
      case 'basic':
        return const [
          PrefGroup(title: '更多选项', items: [
            PrefItem.toggle('confirm_exit', '退出前确认',
                defaultOn: true, live: true, note: '在首页按返回键时先弹确认框'),
          ]),
        ];
      case 'card':
        return const [
          PrefGroup(title: '更多选项', items: [
            PrefItem.toggle('show_source', '显示微博来源', defaultOn: true, live: true),
            PrefItem.toggle('show_verified', '显示认证标识', defaultOn: true, live: true),
          ]),
        ];
      default:
        return const [];
    }
  }

  static final Map<String, PrefBridge> sharedBridges = {
    'confirm_exit': PrefBridge(
      read: (s) => s.confirmBeforeExit,
      write: (n, v) => n.setConfirmBeforeExit(v),
    ),
    'show_source': PrefBridge(
      read: (s) => s.showSource,
      write: (n, v) => n.setShowSource(v),
    ),
    'show_verified': PrefBridge(
      read: (s) => s.showVerified,
      write: (n, v) => n.setShowVerified(v),
    ),
  };

  Widget _accountStrip(BuildContext context, WidgetRef ref, SessionState session) {
    final account = session.account;
    final name = account == null || account.isGuest ? '未登录（访客）' : account.screenName;
    return InkWell(
      onTap: () => Navigator.of(context).push(
        MaterialPageRoute(builder: (_) => const AccountsPage()),
      ),
      child: Container(
        color: ShareColors.cardBg,
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
        child: Row(
          children: [
            CircleAvatar(
              radius: 22,
              backgroundColor: ShareColors.inputBg,
              backgroundImage: (account != null && account.avatar.isNotEmpty)
                  ? shareNetworkImageProvider(account.avatar, cacheWidth: 120)
                  : null,
              child: (account == null || account.avatar.isEmpty)
                  ? Icon(Icons.person, size: 22, color: ShareColors.textHint)
                  : null,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(name,
                      style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 2),
                  Text('账号管理 · 多账号切换',
                      style: TextStyle(fontSize: 11.5, color: ShareColors.textSecondary)),
                ],
              ),
            ),
            Icon(Icons.chevron_right, size: 18, color: ShareColors.textHint),
          ],
        ),
      ),
    );
  }

  Future<void> _exportConfigSheet(BuildContext context, WidgetRef ref) async {
    final jsonStr = ref.read(settingsProvider.notifier).exportConfigJson();
    await showShareGlassBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      classicBackgroundColor: ShareColors.cardBg,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 18, 18, 22),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '导出 Share 配置',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 6),
              Text(
                '包含全部主题、排版、流量、通知与实验室开关，可跨设备或重装后导入恢复。',
                style: TextStyle(fontSize: 12, color: ShareColors.textSecondary),
              ),
              const SizedBox(height: 12),
              Container(
                constraints: const BoxConstraints(maxHeight: 220),
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: ShareColors.inputBg,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: ShareColors.divider),
                ),
                child: SingleChildScrollView(
                  child: SelectableText(
                    jsonStr,
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11.5,
                      height: 1.4,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      icon: const Icon(Icons.copy_rounded, size: 17),
                      label: const Text('复制 JSON'),
                      onPressed: () async {
                        await Clipboard.setData(ClipboardData(text: jsonStr));
                        if (ctx.mounted) Navigator.pop(ctx);
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text('已复制配置 JSON 到剪贴板'),
                              behavior: SnackBarBehavior.floating,
                            ),
                          );
                        }
                      },
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton.icon(
                      icon: const Icon(Icons.ios_share_rounded, size: 17),
                      label: const Text('导出配置文件'),
                      onPressed: () async {
                        try {
                          final dir = await getTemporaryDirectory();
                          final ts = DateTime.now().millisecondsSinceEpoch;
                          final file = File('${dir.path}/share_config_$ts.json');
                          await file.writeAsString(jsonStr);
                          if (ctx.mounted) Navigator.pop(ctx);
                          await SharePlus.instance.share(
                            ShareParams(
                              files: [
                                XFile(file.path, mimeType: 'application/json'),
                              ],
                              subject: 'Share 4.0 配置文件',
                            ),
                          );
                        } catch (e) {
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text('导出文件失败：$e'),
                                behavior: SnackBarBehavior.floating,
                              ),
                            );
                          }
                        }
                      },
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _importConfigSheet(BuildContext context, WidgetRef ref) async {
    final controller = TextEditingController();
    String? errorMsg;

    await showShareGlassBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      classicBackgroundColor: ShareColors.cardBg,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          final bottomInset = MediaQuery.viewInsetsOf(ctx).bottom;
          return SafeArea(
            child: Padding(
              padding: EdgeInsets.fromLTRB(18, 18, 18, 18 + bottomInset),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '导入 Share 配置',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '粘贴导出的配置 JSON，将自动校验并立即应用到所有设置项。',
                    style: TextStyle(fontSize: 12, color: ShareColors.textSecondary),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: controller,
                    maxLines: 7,
                    minLines: 4,
                    style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                    decoration: InputDecoration(
                      hintText: '{"format":"share_config_v1","settings":{...}}',
                      filled: true,
                      fillColor: ShareColors.inputBg,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                  ),
                  if (errorMsg != null) ...[
                    const SizedBox(height: 6),
                    Text(
                      errorMsg!,
                      style: const TextStyle(fontSize: 12, color: Colors.redAccent),
                    ),
                  ],
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      OutlinedButton.icon(
                        icon: const Icon(Icons.paste_rounded, size: 17),
                        label: const Text('粘贴剪贴板'),
                        onPressed: () async {
                          final data = await Clipboard.getData(Clipboard.kTextPlain);
                          final text = data?.text ?? '';
                          if (text.trim().isNotEmpty) {
                            setSheetState(() {
                              controller.text = text.trim();
                              errorMsg = null;
                            });
                          }
                        },
                      ),
                      const Spacer(),
                      TextButton(
                        onPressed: () => Navigator.pop(ctx),
                        child: const Text('取消'),
                      ),
                      const SizedBox(width: 6),
                      FilledButton(
                        onPressed: () async {
                          try {
                            final count = await ref
                                .read(settingsProvider.notifier)
                                .importConfigJson(controller.text);
                            if (ctx.mounted) Navigator.pop(ctx);
                            if (context.mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text('已成功导入 $count 项配置'),
                                  behavior: SnackBarBehavior.floating,
                                ),
                              );
                            }
                          } catch (e) {
                            setSheetState(() {
                              errorMsg = '导入失败：$e';
                            });
                          }
                        },
                        child: const Text('确认导入'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
    controller.dispose();
  }

  void _shareSheet(BuildContext context) {
    showShareGlassBottomSheet<void>(
      context: context,
      builder: (ctx) => Padding(
        padding: const EdgeInsets.fromLTRB(20, 20, 20, 30),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('分享', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
            const SizedBox(height: 12),
            Text(
              'Share 4.0 —— 简洁轻快的第三方微博客户端。',
              style: TextStyle(fontSize: 13, height: 1.6, color: ShareColors.textSecondary),
            ),
            const SizedBox(height: 14),
            SelectableText(
              'Share 4.0',
              style: TextStyle(fontSize: 12.5, height: 1.7, color: ShareColors.textPrimary),
            ),
          ],
        ),
      ),
    );
  }

  Widget _section(String title) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 18, 16, 8),
      child: Text(title, style: TextStyle(fontSize: 12.5, color: ShareColors.textSecondary)),
    );
  }

  Widget _navRow(String title, {String? trailing, VoidCallback? onTap}) {
    return ListTile(
      dense: true,
      title: Text(title, style: const TextStyle(fontSize: 15)),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (trailing != null && trailing.isNotEmpty && trailing != '0')
            Text(trailing,
                style: TextStyle(fontSize: 12.5, color: ShareColors.textSecondary)),
          if (onTap != null) ...[
            const SizedBox(width: 4),
            Icon(Icons.chevron_right, size: 18, color: ShareColors.textHint),
          ],
        ],
      ),
      onTap: onTap,
    );
  }
}
