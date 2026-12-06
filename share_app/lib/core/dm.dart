import 'models.dart';

/// 私信 view models.
///
/// Transport is the official WebIM API on `api.weibo.com`. Verified against the
/// shipped `pcweibochat` bundle: it authenticates with cookies only
/// (`withCredentials: true`, no `access_token` anywhere in the code), so the
/// same `SUB`/`SUBP` session captured by the login WebView is enough.
///
/// Response shapes come from that bundle too:
///   conversation.json     -> `conversations[]` with `user` + `last_message`
///   recent_messages.json  -> `direct_messages[]` with `sender_id` / `text`
///   new.json              -> the created message
/// Every parser below therefore accepts the canonical key first and falls back
/// to the flat variants, but **never** fabricates an empty list out of a failed
/// parse — that would silently turn an auth error into "你还没有私信".
class DmConversation {
  final String uid;
  final String name;
  final String avatar;
  final String preview;
  final int timeMs;
  final int unread;
  final String conversationId;
  final bool isGroup;
  final bool verified;

  const DmConversation({
    required this.uid,
    required this.name,
    required this.avatar,
    this.preview = '',
    this.timeMs = 0,
    this.unread = 0,
    this.conversationId = '',
    this.isGroup = false,
    this.verified = false,
  });

  static List<DmConversation> parseList(String raw) {
    final json = decodeObject(raw);
    if (json['error'] is String && (json['error'] as String).isNotEmpty) {
      throw FormatException('${json['error']}');
    }
    if (json['errmsg'] is String &&
        (json['errmsg'] as String).isNotEmpty &&
        json['conversations'] == null &&
        json['contacts'] == null &&
        json['user_list'] == null) {
      throw FormatException('${json['errmsg']}');
    }
    if (json['result'] == false &&
        json['conversations'] == null &&
        json['contacts'] == null &&
        json['user_list'] == null) {
      throw FormatException(
        _str(json, const ['error_msg', 'errmsg', 'msg']).isNotEmpty
            ? _str(json, const ['error_msg', 'errmsg', 'msg'])
            : '私信列表请求被拒绝',
      );
    }
    final list = _firstList(
      json,
      const [
        'conversations',
        'contacts',
        'user_list',
        'direct_messages',
        'msgs',
        'list',
        'data',
      ],
    );
    if (list == null) {
      throw FormatException('私信列表返回了意外的结构：${_preview(raw)}');
    }
    final out = <DmConversation>[];
    for (final item in list.whereType<Map<String, dynamic>>()) {
      final groupMap = item['group'] is Map<String, dynamic>
          ? item['group'] as Map<String, dynamic>
          : null;
      final user = item['user'] is Map<String, dynamic>
          ? item['user'] as Map<String, dynamic>
          : (groupMap ?? item);
      final last = item['last_message'] is Map<String, dynamic>
          ? item['last_message'] as Map<String, dynamic>
          : (item['direct_message'] is Map<String, dynamic>
              ? item['direct_message'] as Map<String, dynamic>
              : (item['message'] is Map<String, dynamic>
                  ? item['message'] as Map<String, dynamic>
                  : item));
      final itemType =
          _str(item, const ['type', 'session_type', 'chat_type']).toLowerCase();
      final userType =
          _str(user, const ['type', 'session_type', 'chat_type']).toLowerCase();
      final hasGroupId = _str(item, const ['gid', 'group_id']).isNotEmpty ||
          _str(user, const ['gid', 'group_id']).isNotEmpty ||
          _str(last, const ['gid', 'group_id']).isNotEmpty;
      final hasGroupCount =
          _int(user, const ['member_count', 'max_member_count']) > 0 ||
              _int(item, const ['member_count', 'max_member_count']) > 0;
      final isGroup = groupMap != null ||
          item['is_group'] == true ||
          user['is_group'] == true ||
          hasGroupId ||
          hasGroupCount ||
          _str(user, const ['round_avatar_large']).isNotEmpty ||
          userType == '3' ||
          userType == '2' ||
          userType == 'group' ||
          userType == 'groupchat' ||
          itemType == '2' ||
          itemType == '3' ||
          itemType == 'group' ||
          itemType == 'groupchat';
      final uid = isGroup
          ? [
              _str(groupMap ?? user, const ['gid', 'group_id', 'id', 'idstr', 'uid']),
              _str(item, const ['gid', 'group_id', 'uid', 'id', 'idstr']),
              _str(last, const ['gid', 'group_id']),
            ].firstWhere((s) => s.isNotEmpty, orElse: () => '')
          : _str(user, const ['id', 'idstr', 'uid']);
      if (uid.isEmpty) continue;
      final name = _str(user, const ['screen_name', 'name', 'nick', 'title', 'remark'])
              .isNotEmpty
          ? _str(user, const ['screen_name', 'name', 'nick', 'title', 'remark'])
          : _str(item, const ['name', 'title', 'screen_name']);
      final avatar = _str(user, const [
        'avatar_hd',
        'avatar_large',
        'round_avatar_large',
        'profile_image_url',
        'avatar',
      ]).isNotEmpty
          ? _str(user, const [
              'avatar_hd',
              'avatar_large',
              'round_avatar_large',
              'profile_image_url',
              'avatar',
            ])
          : _str(item, const ['round_avatar_large', 'avatar_large', 'avatar']);
      final timeMs = _timeMs(last, const ['created_at', 'updated_at', 'mod_time', 'time']);
      out.add(DmConversation(
        uid: uid,
        name: name,
        avatar: avatar,
        preview: _str(last, const ['text', 'content', 'last_message']),
        timeMs: timeMs > 0 ? timeMs : _timeMs(item, const ['created_at', 'updated_at', 'mod_time', 'time']),
        unread: _int(item, const ['unread_count', 'unread', 'new_message_count']),
        conversationId: _str(item, const ['id', 'idstr', 'conversation_id']),
        isGroup: isGroup,
        verified: user['verified'] == true || user['verified'] == 1,
      ));
    }
    // Newest conversation first — the server usually already orders them.
    out.sort((a, b) => b.timeMs.compareTo(a.timeMs));
    return out;
  }
}

class DmMessage {
  final String id;
  final String text;
  final int timeMs;
  final String senderId;
  final String senderName;
  final String senderAvatar;
  final bool fromMe;

  const DmMessage({
    required this.id,
    required this.text,
    required this.timeMs,
    this.senderId = '',
    this.senderName = '',
    this.senderAvatar = '',
    this.fromMe = false,
  });

  static DmMessage fromJson(Map<String, dynamic> json, {required String myUid}) {
    final src = json['message'] is Map<String, dynamic>
        ? json['message'] as Map<String, dynamic>
        : (json['data'] is Map<String, dynamic> &&
                json['text'] == null &&
                json['content'] == null
            ? json['data'] as Map<String, dynamic>
            : json);
    final senderMap = src['sender'] is Map<String, dynamic>
        ? src['sender'] as Map<String, dynamic>
        : (src['from_user'] is Map<String, dynamic>
            ? src['from_user'] as Map<String, dynamic>
            : (src['sender_info'] is Map<String, dynamic>
                ? src['sender_info'] as Map<String, dynamic>
                : (src['user'] is Map<String, dynamic>
                    ? src['user'] as Map<String, dynamic>
                    : null)));
    final directSender = _str(
      src,
      const ['sender_id', 'from_uid', 'sender_uid', 'fuid', 'from_id', 'uid'],
    );
    final sender = directSender.isNotEmpty
        ? directSender
        : (senderMap != null ? _str(senderMap, const ['idstr', 'id', 'uid']) : '');
    final directName =
        _str(src, const ['sender_screen_name', 'from_screen_name', 'screen_name']);
    final senderName = directName.isNotEmpty
        ? directName
        : (senderMap != null ? _str(senderMap, const ['screen_name', 'name', 'nick']) : '');
    final directAvatar = _str(src, const ['sender_avatar', 'avatar']);
    final senderAvatar = directAvatar.isNotEmpty
        ? directAvatar
        : (senderMap != null
            ? _str(senderMap, const [
                'avatar_hd',
                'avatar_large',
                'profile_image_url',
                'avatar',
              ])
            : '');
    return DmMessage(
      id: _str(src, const ['id', 'idstr', 'mid', 'msgid']),
      text: _str(src, const ['text', 'content']),
      timeMs: _timeMs(src, const ['created_at', 'time', 'timestamp']),
      senderId: sender,
      senderName: senderName,
      senderAvatar: senderAvatar,
      fromMe: myUid.isNotEmpty && sender == myUid,
    );
  }
}

class DmHistory {
  final List<DmMessage> items;
  final bool hasMore;

  const DmHistory({this.items = const [], this.hasMore = false});

  static DmHistory parse(String raw, {required String myUid, int count = 0}) {
    final json = decodeObject(raw);
    if (json['error'] is String && (json['error'] as String).isNotEmpty) {
      throw FormatException('${json['error']}');
    }
    if (json['errmsg'] is String &&
        (json['errmsg'] as String).isNotEmpty &&
        json['direct_messages'] == null &&
        json['messages'] == null) {
      throw FormatException('${json['errmsg']}');
    }
    if (json['result'] == false &&
        json['direct_messages'] == null &&
        json['messages'] == null) {
      throw FormatException(
        _str(json, const ['error_msg', 'errmsg', 'msg']).isNotEmpty
            ? _str(json, const ['error_msg', 'errmsg', 'msg'])
            : '消息记录请求被拒绝',
      );
    }
    final list = _firstList(json, const ['direct_messages', 'messages', 'list', 'data']);
    if (list == null) {
      throw FormatException('私信记录返回了意外的结构：${_preview(raw)}');
    }
    final items = <DmMessage>[];
    for (final item in list.whereType<Map<String, dynamic>>()) {
      items.add(DmMessage.fromJson(item, myUid: myUid));
    }
    // WebIM returns newest first; the chat view wants oldest first.
    items.sort((a, b) => a.timeMs.compareTo(b.timeMs));
    return DmHistory(
      items: items,
      hasMore: count <= 0 || items.length >= count,
    );
  }
}

// ---------------------------------------------------------------------------
// helpers
// ---------------------------------------------------------------------------

List<dynamic>? _firstList(Map<String, dynamic> json, List<String> keys) {
  for (final key in keys) {
    final value = json[key];
    if (value is List) return value;
    if (value is Map<String, dynamic>) {
      final nested = _firstList(
        value,
        const ['messages', 'direct_messages', 'conversations', 'user_list', 'list', 'data'],
      );
      if (nested != null) return nested;
    }
  }
  return null;
}

String _str(Map<String, dynamic> map, List<String> keys) {
  for (final key in keys) {
    final value = map[key];
    if (value is String && value.isNotEmpty) return value;
    if (value is num) return '$value';
  }
  return '';
}

int _timeMs(Map<String, dynamic> map, List<String> keys) {
  for (final key in keys) {
    final value = map[key];
    if (value is num) {
      final n = value.toInt();
      if (n > 0) return n < 100000000000 ? n * 1000 : n;
    }
    if (value is String && value.isNotEmpty) {
      final parsedInt = int.tryParse(value);
      if (parsedInt != null && parsedInt > 0) {
        return parsedInt < 100000000000 ? parsedInt * 1000 : parsedInt;
      }
      final parsedWeibo = parseWeiboTimeMs(value);
      if (parsedWeibo > 0) return parsedWeibo;
    }
  }
  return 0;
}

int _int(Map<String, dynamic> map, List<String> keys) {
  for (final key in keys) {
    final value = map[key];
    if (value is num) return value.toInt();
    if (value is String) {
      final parsed = int.tryParse(value);
      if (parsed != null) return parsed;
    }
  }
  return 0;
}

String _preview(String raw) {
  final cut = raw.length > 160 ? raw.substring(0, 160) : raw;
  return cut.replaceAll('\n', ' ');
}

/// WebIM timestamps are epoch **milliseconds** (the official client feeds them
/// straight into `new Date(...)`).
String formatDmTime(int ms) {
  if (ms <= 0) return '';
  final time = DateTime.fromMillisecondsSinceEpoch(ms);
  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  final that = DateTime(time.year, time.month, time.day);
  final dayDiff = today.difference(that).inDays;

  String two(int v) => v.toString().padLeft(2, '0');
  if (dayDiff == 0) return '${two(time.hour)}:${two(time.minute)}';
  if (dayDiff == 1) return '昨天';
  if (dayDiff > 1 && dayDiff < 7) {
    const weekdays = ['星期一', '星期二', '星期三', '星期四', '星期五', '星期六', '星期日'];
    return weekdays[(time.weekday - 1).clamp(0, 6)];
  }
  if (time.year == now.year) return '${two(time.month)}/${two(time.day)}';
  return '${time.year}/${two(time.month)}/${two(time.day)}';
}

/// `HH:mm` used as the timestamp inside a chat bubble row.
String formatDmClock(int ms) {
  if (ms <= 0) return '';
  final time = DateTime.fromMillisecondsSinceEpoch(ms);
  String two(int v) => v.toString().padLeft(2, '0');
  return '${two(time.hour)}:${two(time.minute)}';
}
