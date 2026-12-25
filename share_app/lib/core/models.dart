import 'dart:collection';
import 'dart:convert';
import 'dart:isolate';

import 'emotions.dart';
import 'offline_emoticons.dart';

/// View models supporting BOTH Weibo web API (`weibo.com/ajax/*`) AND
/// mobile API (`api.weibo.cn/2/*`).
// ---------------------------------------------------------------------------
// Rich text
// ---------------------------------------------------------------------------

enum RichKind { text, mention, topic, link, emoji }

class RichSegment {
  final RichKind kind;
  final String text;
  final String? imageUrl;
  final String? assetPath;

  /// Target of an `<a>` tag or link URL.
  final String? href;

  const RichSegment(
    this.kind,
    this.text, {
    this.imageUrl,
    this.assetPath,
    this.href,
  });
}

class _CachedRichParse {
  final List<RichSegment> segments;
  final bool hasUnresolvedBracket;

  const _CachedRichParse(this.segments, this.hasUnresolvedBracket);
}

class RichTextParser {
  static const int _maxParseCache = 2000;
  static int _cachedEmotionVersion = -1;
  static final LinkedHashMap<String, _CachedRichParse> _parseCache =
      LinkedHashMap<String, _CachedRichParse>();

  static final _token = RegExp(
    r'<img\b([^>]*)>'
    r'|<a\b([^>]*)>(.*?)</a>'
    r'|(<br\s*/?>)'
    r'|(</?(?:span|i|em|b|strong|font)\b[^>]*>)',
    dotAll: true,
    caseSensitive: false,
  );

  static RegExp _compileAttrRe(String name) => RegExp(
        '\\b$name\\s*=\\s*(?:"([^"]*)"|\'([^\']*)\'|([^\\s"\'>]+))',
        caseSensitive: false,
      );
  static final _attrSrcRe = _compileAttrRe('src');
  static final _attrAltRe = _compileAttrRe('alt');
  static final _attrHrefRe = _compileAttrRe('href');
  static final _stripTagsRe = RegExp(r'<[^>]+>');

  static String? _extractAttr(String attrs, String name) {
    final re = switch (name) {
      'src' => _attrSrcRe,
      'alt' => _attrAltRe,
      'href' => _attrHrefRe,
      _ => RegExp(
          '\\b${RegExp.escape(name)}\\s*=\\s*(?:"([^"]*)"|\'([^\']*)\'|([^\\s"\'>]+))',
          caseSensitive: false,
        ),
    };
    final m = re.firstMatch(attrs);
    if (m == null) return null;
    final raw = m.group(1) ?? m.group(2) ?? m.group(3) ?? '';
    return _decodeEntities(raw);
  }

  static final _plainToken = RegExp(
    r'(\[[^\]\r\n]{1,16}\])'
    r'|(#[^#\r\n]{1,64}#)'
    r'|(@[\u4e00-\u9fa5A-Za-z0-9_\-]+)'
    r'|(https?://[^\s<>\[\]"' "'" r'\u4e00-\u9fa5]+)',
  );

  static List<RichSegment> parse(String html) {
    final version = EmoticonRegistry.instance.version.value;
    if (_cachedEmotionVersion != version) {
      _cachedEmotionVersion = version;
      // Only evict entries that contained unresolved `[...]` tokens instead of
      // wiping thousands of cached plain-text / link / mention posts.
      _parseCache.removeWhere((_, entry) => entry.hasUnresolvedBracket);
    }
    final cached = _parseCache.remove(html);
    if (cached != null) {
      _parseCache[html] = cached;
      return cached.segments;
    }
    final segments = _parseUncached(html);
    var hasUnresolvedBracket = false;
    for (final s in segments) {
      if (s.kind == RichKind.text &&
          s.text.contains('[') &&
          s.text.contains(']')) {
        hasUnresolvedBracket = true;
        break;
      }
    }
    if (_parseCache.length >= _maxParseCache) {
      _parseCache.remove(_parseCache.keys.first);
    }
    _parseCache[html] = _CachedRichParse(segments, hasUnresolvedBracket);
    return segments;
  }

  static List<RichSegment> _parseUncached(String html) {
    final segments = <RichSegment>[];
    var cursor = 0;

    void addPlainWithInlineTokens(String raw, {String? link}) {
      if (raw.isEmpty) return;
      final text = _decodeEntities(raw);
      if (text.isEmpty) return;
      if (link != null && link.isNotEmpty) {
        segments.add(RichSegment(RichKind.link, text, href: link));
        return;
      }
      var pCursor = 0;
      for (final m in _plainToken.allMatches(text)) {
        if (m.start > pCursor) {
          segments.add(RichSegment(RichKind.text, text.substring(pCursor, m.start)));
        }
        pCursor = m.end;
        final bracket = m.group(1);
        final topic = m.group(2);
        final mention = m.group(3);
        final url = m.group(4);
        if (bracket != null) {
          final asset = kShareEmoticonAssets[bracket];
          if (asset != null) {
            segments.add(RichSegment(RichKind.emoji, bracket, assetPath: asset));
          } else {
            final onlineUrl = EmoticonRegistry.instance.urlFor(bracket);
            if (onlineUrl != null && onlineUrl.isNotEmpty) {
              segments.add(RichSegment(RichKind.emoji, bracket, imageUrl: onlineUrl));
            } else {
              segments.add(RichSegment(RichKind.text, bracket));
            }
          }
        } else if (topic != null) {
          segments.add(RichSegment(RichKind.topic, topic));
        } else if (mention != null) {
          segments.add(RichSegment(RichKind.mention, mention));
        } else if (url != null) {
          segments.add(RichSegment(RichKind.link, url, href: url));
        }
      }
      if (pCursor < text.length) {
        segments.add(RichSegment(RichKind.text, text.substring(pCursor)));
      }
    }

    for (final match in _token.allMatches(html)) {
      if (match.start > cursor) {
        addPlainWithInlineTokens(html.substring(cursor, match.start));
      }
      cursor = match.end;

      if (match.group(1) != null) {
        final attrs = match.group(1)!;
        final url = _extractAttr(attrs, 'src') ?? '';
        final alt = _decodeEntities(_extractAttr(attrs, 'alt') ?? '');
        if (alt.isEmpty && url.isEmpty) continue;
        final localAsset = kShareEmoticonAssets[alt] ??
            (alt.isNotEmpty ? kShareEmoticonAssets['[$alt]'] : null);
        segments.add(RichSegment(
          RichKind.emoji,
          alt,
          imageUrl: url,
          assetPath: localAsset,
        ));
      } else if (match.group(3) != null) {
        final attrs = match.group(2) ?? '';
        final href = _extractAttr(attrs, 'href');
        final body = _decodeEntities(_stripTags(match.group(3)!));
        final kind = body.startsWith('#')
            ? RichKind.topic
            : body.startsWith('@')
                ? RichKind.mention
                : RichKind.link;
        if (body.isNotEmpty) {
          segments.add(RichSegment(kind, body, href: href));
        }
      } else if (match.group(4) != null) {
        segments.add(const RichSegment(RichKind.text, '\n'));
      }
    }

    if (cursor < html.length) {
      addPlainWithInlineTokens(html.substring(cursor));
    }

    return _mergeText(segments);
  }

  static List<RichSegment> _mergeText(List<RichSegment> input) {
    final out = <RichSegment>[];
    for (final seg in input) {
      if (seg.kind == RichKind.text && out.isNotEmpty && out.last.kind == RichKind.text) {
        out[out.length - 1] = RichSegment(RichKind.text, out.last.text + seg.text);
      } else {
        out.add(seg);
      }
    }
    return out;
  }

  static String _stripTags(String input) => input.replaceAll(_stripTagsRe, '');

  static String _decodeEntities(String input) {
    if (!input.contains('&')) return input;
    return input
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&apos;', "'");
  }

  /// Plain text version, used for previews and the composer quote.
  static String toPlain(String html) {
    return parse(html).map((s) => s.kind == RichKind.emoji ? s.text : s.text).join();
  }
}

// ---------------------------------------------------------------------------
// User
// ---------------------------------------------------------------------------

class User {
  final String id;
  final String name;
  final String avatar;
  final String? remark;
  final bool verified;
  final int verifiedType;
  final String verifiedReason;
  final String description;
  final int followers;
  final int friends;
  final int statuses;
  final bool following;
  final String gender;
  final String location;

  /// `/ajax/profile/info` exposes a profile cover (`cover_image_phone`).
  final String cover;

  const User({
    required this.id,
    required this.name,
    required this.avatar,
    this.remark,
    this.verified = false,
    this.verifiedType = -1,
    this.verifiedReason = '',
    this.description = '',
    this.followers = 0,
    this.friends = 0,
    this.statuses = 0,
    this.following = false,
    this.gender = '',
    this.location = '',
    this.cover = '',
  });

  factory User.fromJson(Map<String, dynamic> json) {
    // 三种接口的字段名并不统一：
    //   /ajax/statuses/*        -> screen_name + id
    //   /ajax/side/search       -> name / nick + uid（没有 screen_name，也没有 id）
    //   webim / 私信用户卡片    -> nick + uid
    // 所以每个字段都走「取第一个非空值」，不能只看 null。
    final avatar = _firstNonEmpty(json, const [
      'avatar_hd',
      'avatar_large',
      'profile_image_url',
    ]);
    return User(
      id: _firstNonEmpty(json, const ['id', 'idstr', 'uid']),
      name: _firstNonEmpty(json, const [
        'screen_name',
        'name',
        'nick',
        'remark',
      ]),
      avatar: _bigAvatar(avatar),
      remark: jsonNullableStr(json['remark']),
      verified: jsonBool(json['verified']),
      verifiedType: jsonInt(json['verified_type'], -1),
      verifiedReason: jsonStr(json['verified_reason']),
      description: jsonStr(json['description']),
      followers: jsonInt(json['followers_count']),
      friends: jsonInt(json['friends_count']),
      statuses: jsonInt(json['statuses_count']),
      following: jsonBool(json['following']),
      gender: jsonStr(json['gender']),
      location: jsonStr(json['location']),
      cover: jsonStr(json['cover_image_phone']),
    );
  }

  /// Parses mobile (`/2/profile` -> `userInfo` or top-level) and web (`/ajax/profile/info` -> `data.user`) payloads.
  static User? fromProfilePayload(Map<String, dynamic> json) {
    final candidates = <dynamic>[
      json['userInfo'],
      json['data'] is Map ? (json['data'] as Map)['user'] : null,
      json['user'],
      json,
    ];
    for (final c in candidates) {
      if (c is Map<String, dynamic>) {
        final u = User.fromJson(c);
        if (u.id.isNotEmpty || u.name.isNotEmpty) return u;
      }
    }
    return null;
  }

  String get displayName => (remark != null && remark!.isNotEmpty) ? remark! : name;

  Map<String, dynamic> toJson() => {
        'id': id,
        'idstr': id,
        'screen_name': name,
        'avatar_large': avatar,
        if (remark != null) 'remark': remark,
        'verified': verified,
        'verified_type': verifiedType,
        'verified_reason': verifiedReason,
        'description': description,
        'followers_count': followers,
        'friends_count': friends,
        'statuses_count': statuses,
        'following': following,
        'gender': gender,
        'location': location,
        'cover_image_phone': cover,
      };

  /// 依次尝试 [keys]，返回**第一个非空**的字符串值。
  ///
  /// 用 `json[k] ?? fallback` 是不够的：接口经常把 `screen_name` 返回成 `""`
  /// 而不是省略字段，那样 `??` 不会回退，名字就成了空白。
  static String _firstNonEmpty(Map<String, dynamic> json, List<String> keys) {
    for (final key in keys) {
      final value = json[key];
      if (value == null) continue;
      final text = '$value'.trim();
      if (text.isNotEmpty && text != 'null') return text;
    }
    return '';
  }

  static String _bigAvatar(String url) {
    if (url.isEmpty) return url;
    // profile_image_url is served at 50px; /avatar/ is 180px.
    return url.replaceFirst('/crop.0.0.1080.1080.50/', '/crop.0.0.1080.1080.180/');
  }
}

// ---------------------------------------------------------------------------
// Media
// ---------------------------------------------------------------------------

class Pic {
  final String url;
  final String? large;
  final int width;
  final int height;
  final String? videoUrl;
  final String? pid;

  const Pic({
    required this.url,
    this.large,
    this.width = 0,
    this.height = 0,
    this.videoUrl,
    this.pid,
  });

  static final RegExp _pidRe = RegExp(r'^[A-Za-z0-9]{16,40}$');

  static String? extractPid(String url) {
    final uri = Uri.tryParse(url);
    final seg = (uri != null && uri.pathSegments.isNotEmpty)
        ? uri.pathSegments.last
        : url;
    final dot = seg.indexOf('.');
    final stem = dot > 0 ? seg.substring(0, dot) : seg;
    return _pidRe.hasMatch(stem) ? stem : null;
  }

  double get aspectRatio => (width > 0 && height > 0) ? width / height : 1;

  bool get isGif {
    final u = (large ?? url).toLowerCase();
    return u.contains('.gif');
  }

  bool get isLivePhoto => videoUrl != null && videoUrl!.trim().isNotEmpty;

  bool get isLongImage => width > 0 && height > 0 && (height / width) >= 2.2;

  static String? _extractLiveVideoUrl(Map<dynamic, dynamic> raw, String stillUrl) {
    final type = jsonStr(raw['type']).toLowerCase();
    final isGifUrl = stillUrl.toLowerCase().contains('.gif');
    if (type == 'gif' || (type != 'livephoto' && isGifUrl)) return null;
    if (type.isNotEmpty && type != 'pic' && type != 'livephoto') return null;
    final rawVideo = raw['video'] ?? raw['video_url'] ?? raw['live_photo_url'];
    var url = '';
    if (rawVideo is String) {
      url = rawVideo.trim();
    } else if (rawVideo is Map) {
      url = jsonStr(rawVideo['url'] ?? rawVideo['mp4']).trim();
    }
    if (url.isEmpty) return null;
    if (url.startsWith('//')) url = 'https:$url';
    return url;
  }

  static String _normalizeImageUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    if (trimmed.startsWith('//')) return 'https:$trimmed';
    if (trimmed.startsWith('http://')) {
      final uri = Uri.tryParse(trimmed);
      final host = uri?.host.toLowerCase() ?? '';
      if (host.endsWith('sinaimg.cn') || host.endsWith('sinaimg.com')) {
        return 'https://${trimmed.substring(7)}';
      }
    }
    return trimmed;
  }

  static String? _normalizeNullableUrl(String? raw) {
    if (raw == null) return null;
    final normalized = _normalizeImageUrl(raw);
    return normalized.isEmpty ? null : normalized;
  }

  static Pic? _fromPicInfoEntry(String id, dynamic rawInfo) {
    if (rawInfo is! Map) return null;
    final large = rawInfo['large'] ??
        rawInfo['bmiddle'] ??
        rawInfo['thumbnail'] ??
        rawInfo['woriginal'] ??
        rawInfo['original'] ??
        rawInfo['largest'] ??
        rawInfo['mw2000'];
    if (large is! Map) return null;
    Map<dynamic, dynamic>? origMap;
    for (final k in const ['woriginal', 'original', 'largest', 'mw2000']) {
      if (rawInfo[k] is Map && jsonStr((rawInfo[k] as Map)['url']).isNotEmpty) {
        origMap = rawInfo[k] as Map;
        break;
      }
    }
    final origUrl = _normalizeNullableUrl(
      jsonNullableStr(origMap != null ? origMap['url'] : large['url']),
    );
    final urlStr = _normalizeImageUrl(jsonStr(large['url']));
    if (urlStr.isEmpty) return null;
    return Pic(
      url: urlStr,
      large: origUrl,
      width: jsonInt(large['width']),
      height: jsonInt(large['height']),
      videoUrl: _extractLiveVideoUrl(rawInfo, urlStr),
      pid: id.isNotEmpty ? id : extractPid(urlStr),
    );
  }

  static Pic? _fromSinglePicMap(Map<dynamic, dynamic> raw) {
    final geo = raw['geo'];
    final largeMap = raw['large'];
    final largeGeo = largeMap is Map ? largeMap['geo'] : null;
    final largeUrl = _normalizeNullableUrl(
      largeMap is Map ? jsonNullableStr(largeMap['url']) : null,
    );
    final thumbUrl = _normalizeImageUrl(jsonStr(raw['url']));
    final resolvedUrl = thumbUrl.isNotEmpty ? thumbUrl : (largeUrl ?? '');
    if (resolvedUrl.isNotEmpty) {
      return Pic(
        url: resolvedUrl,
        large: largeUrl,
        width: jsonInt(raw['width'] ??
            (geo is Map ? geo['width'] : null) ??
            (largeGeo is Map ? largeGeo['width'] : null)),
        height: jsonInt(raw['height'] ??
            (geo is Map ? geo['height'] : null) ??
            (largeGeo is Map ? largeGeo['height'] : null)),
        videoUrl: _extractLiveVideoUrl(raw, largeUrl ?? resolvedUrl),
        pid: jsonNullableStr(raw['pid']) ?? extractPid(largeUrl ?? resolvedUrl),
      );
    }
    // Nested { thumbnail, bmiddle, large, original, woriginal } without top-level url.
    return _fromPicInfoEntry(jsonStr(raw['pid']), raw);
  }

  static List<Pic> parseFromMapList(
    Map<String, dynamic> json, {
    List<dynamic>? urlStructOverride,
  }) {
    final pics = <Pic>[];
    final seen = <String>{};

    void addPic(Pic? pic) {
      if (pic == null || pic.url.isEmpty) return;
      final key = (pic.pid != null && pic.pid!.isNotEmpty) ? pic.pid! : pic.url;
      if (seen.add(key)) {
        pics.add(pic);
      }
    }

    final infoMap = jsonMap(json['pic_infos']) ??
        (json['pic_info'] is Map &&
                !(json['pic_info'] as Map).containsKey('url') &&
                !(json['pic_info'] as Map).containsKey('large') &&
                !(json['pic_info'] as Map).containsKey('bmiddle') &&
                !(json['pic_info'] as Map).containsKey('thumbnail')
            ? jsonMap(json['pic_info'])
            : null);
    if (infoMap != null) {
      final rawIds = (json['pic_ids'] as List?)?.map((e) => '$e').toList() ??
          const <String>[];
      final orderedKeys = <String>[
        ...rawIds,
        for (final k in infoMap.keys)
          if (!rawIds.contains(k)) k,
      ];
      for (final id in orderedKeys) {
        addPic(_fromPicInfoEntry(id, infoMap[id]));
      }
    }

    final picInfoSingle = json['pic_info'];
    if (picInfoSingle is Map &&
        ((picInfoSingle).containsKey('url') ||
            picInfoSingle.containsKey('large') ||
            picInfoSingle.containsKey('bmiddle') ||
            picInfoSingle.containsKey('thumbnail'))) {
      addPic(_fromSinglePicMap(picInfoSingle));
    }

    final singlePic = json['pic'];
    if (singlePic is Map) {
      addPic(_fromSinglePicMap(singlePic));
    } else if (singlePic is String && singlePic.trim().isNotEmpty) {
      final u = _normalizeImageUrl(singlePic);
      if (u.isNotEmpty) addPic(Pic(url: u, pid: extractPid(u)));
    }

    for (final listKey in const ['pics', 'comment_pics']) {
      if (json[listKey] is List) {
        for (final p in (json[listKey] as List)) {
          if (p is Map) {
            addPic(_fromSinglePicMap(p));
          } else if (p is String && p.trim().isNotEmpty) {
            final u = _normalizeImageUrl(p);
            if (u.isNotEmpty) addPic(Pic(url: u, pid: extractPid(u)));
          }
        }
      }
    }

    // Web `/ajax/statuses/buildComments` & mobile `/2/comments/build_comments`
    // often attach comment pictures inside `url_struct[].pic_infos`.
    final urlStructList = urlStructOverride ??
        (json['url_struct'] is List ? json['url_struct'] as List : null);
    if (urlStructList != null) {
      for (final rawStruct in urlStructList) {
        final structMap = jsonMap(rawStruct);
        if (structMap == null) continue;
        for (final p in parseFromMapList(structMap)) {
          addPic(p);
        }
      }
    }

    if (pics.isEmpty && json['pic_urls'] is List) {
      for (final p in (json['pic_urls'] as List)) {
        if (p is! Map) continue;
        final thumb = _normalizeImageUrl(jsonStr(p['thumbnail_pic']));
        if (thumb.isNotEmpty) {
          addPic(Pic(
            url: thumb.replaceFirst('/thumbnail/', '/bmiddle/'),
            large: thumb.replaceFirst('/thumbnail/', '/large/'),
            pid: extractPid(thumb),
          ));
        }
      }
    }

    return pics;
  }

  /// Filters out inherited `url_struct` attachments copied from a parent /
  /// replied comment onto child replies across Web `buildComments` and mobile
  /// `/2/comments/build_comments`.
  static List<dynamic> ownCommentUrlStruct(Map<String, dynamic> json) {
    final rawList = json['url_struct'];
    if (rawList is! List || rawList.isEmpty) return const [];

    final commentId = '${json['idstr'] ?? json['id'] ?? ''}'.trim();
    final rootId = '${json['rootidstr'] ?? json['rootid'] ?? ''}'.trim();
    final replyMap = jsonMap(json['reply_comment']);
    final replyId =
        replyMap != null ? '${replyMap['idstr'] ?? replyMap['id'] ?? ''}'.trim() : '';
    final isSubReply = jsonBool(json['is_sub_cmt']) ||
        replyMap != null ||
        (rootId.isNotEmpty && commentId.isNotEmpty && rootId != commentId);
    final text = jsonStr(json['text']);
    final textRaw = jsonStr(json['text_raw']);
    final picNum = jsonNullableInt(json['pic_num']);

    final owned = <dynamic>[];
    for (final rawEntry in rawList) {
      final entry = jsonMap(rawEntry);
      if (entry == null) continue;

      final vipGif = jsonMap(entry['vip_gif']);
      final ownerId =
          '${vipGif?['comment_id'] ?? entry['comment_id'] ?? ''}'.trim();
      // Rule 1: explicit comment_id mismatch means this entry belongs to another comment.
      if (ownerId.isNotEmpty && commentId.isNotEmpty && ownerId != commentId) {
        continue;
      }

      final shortUrl = jsonStr(entry['short_url']).trim();
      final oriUrl = jsonStr(entry['ori_url']).trim();
      final longUrl = jsonStr(entry['long_url']).trim();
      final picIds = <String>[
        if (entry['pic_ids'] is List)
          for (final id in (entry['pic_ids'] as List))
            if ('$id'.trim().isNotEmpty) '$id'.trim(),
        if (entry['pic_infos'] is Map)
          for (final key in (entry['pic_infos'] as Map).keys)
            if ('$key'.trim().isNotEmpty) '$key'.trim(),
      ];

      bool inText(String token) =>
          token.isNotEmpty && (text.contains(token) || textRaw.contains(token));
      final referencedInText = inText(shortUrl) ||
          inText(oriUrl) ||
          inText(longUrl) ||
          picIds.any(inText);

      // Rule 2: Weibo Web keeps own http://t.cn/... in text_raw even when stripped from HTML text.
      if (shortUrl.isNotEmpty && textRaw.isNotEmpty && !referencedInText) {
        continue;
      }

      // Rule 3: Child reply carrying unreferenced parent attachment.
      if (isSubReply && !referencedInText) {
        if (picNum == 0) continue;
        if (shortUrl.isNotEmpty && (ownerId.isEmpty || ownerId != commentId)) {
          continue;
        }
        if (replyId.isNotEmpty && ownerId == replyId) {
          continue;
        }
      }

      owned.add(entry);
    }
    return owned;
  }

  static List<Pic> parseFromCommentJson(Map<String, dynamic> json) =>
      parseFromMapList(json, urlStructOverride: ownCommentUrlStruct(json));

  /// Indexes pictures inside `url_struct[]` by `short_url`, `ori_url`, `long_url`,
  /// `h5_target_url`, and fallback `url_title` so clicking inline `查看图片` links
  /// opens the native gallery immediately without hitting Tengine 403.
  static Map<String, List<Pic>> parseUrlStructLinks(dynamic rawUrlStruct) {
    if (rawUrlStruct is! List) return const {};
    final map = <String, List<Pic>>{};
    final titleCounts = <String, int>{};

    for (final rawEntry in rawUrlStruct) {
      final entry = jsonMap(rawEntry);
      if (entry == null) continue;
      final pics = parseFromMapList(entry);
      if (pics.isEmpty) continue;
      for (final keyField in const [
        'short_url',
        'ori_url',
        'long_url',
        'h5_target_url',
        'url',
      ]) {
        final rawKey = jsonStr(entry[keyField]).trim();
        if (rawKey.isEmpty) continue;
        map[rawKey] = pics;
        final stripped = _stripUrlForLookup(rawKey);
        if (stripped.isNotEmpty) map.putIfAbsent(stripped, () => pics);
      }
      final title = jsonStr(entry['url_title']).trim();
      if (title.isNotEmpty) {
        final tKey = '__title:$title';
        titleCounts[tKey] = (titleCounts[tKey] ?? 0) + 1;
        if (titleCounts[tKey] == 1) {
          map[tKey] = pics;
        } else {
          map.remove(tKey);
        }
      }
    }
    return map;
  }

  static List<Pic>? resolveUrlStructPics(
    Map<String, List<Pic>> map,
    String? href, {
    String? linkText,
  }) {
    if (map.isEmpty) return null;
    if (href != null && href.trim().isNotEmpty) {
      final trimmed = href.trim();
      final direct = map[trimmed] ?? map[_stripUrlForLookup(trimmed)];
      if (direct != null && direct.isNotEmpty) return direct;
      final uri = Uri.tryParse(trimmed);
      final uParam = uri?.queryParameters['u'] ??
          uri?.queryParameters['url'] ??
          uri?.queryParameters['toasturl'];
      if (uParam != null && uParam.trim().isNotEmpty) {
        final decoded = uParam.trim();
        final unwrapped = map[decoded] ?? map[_stripUrlForLookup(decoded)];
        if (unwrapped != null && unwrapped.isNotEmpty) return unwrapped;
      }
    }
    final label = linkText?.trim() ?? '';
    if (label.isNotEmpty) {
      final byTitle = map['__title:$label'];
      if (byTitle != null && byTitle.isNotEmpty) return byTitle;
    }
    return null;
  }

  static String _stripUrlForLookup(String url) {
    var s = url.trim();
    if (s.startsWith('http://')) {
      s = s.substring(7);
    } else if (s.startsWith('https://')) {
      s = s.substring(8);
    } else if (s.startsWith('//')) {
      s = s.substring(2);
    }
    final q = s.indexOf('?');
    if (q > 0) s = s.substring(0, q);
    while (s.endsWith('/')) {
      s = s.substring(0, s.length - 1);
    }
    return s;
  }

  Map<String, dynamic> toJson() => {
        'url': url,
        if (large != null) 'large': {'url': large},
        if (width > 0) 'width': width,
        if (height > 0) 'height': height,
        if (videoUrl != null) 'video_url': videoUrl,
        if (pid != null) 'pid': pid,
      };
}

// ---------------------------------------------------------------------------
// VoteInfo / VoteOption
// ---------------------------------------------------------------------------

class VoteOption {
  final String id;
  final String content;
  final bool selected;
  final int partNum;
  final String partNumText;
  final double partRatio;
  final String? pic;
  final String? pid;
  final List<String> avatarList;

  const VoteOption({
    required this.id,
    required this.content,
    this.selected = false,
    this.partNum = 0,
    this.partNumText = '',
    this.partRatio = 0.0,
    this.pic,
    this.pid,
    this.avatarList = const [],
  });

  factory VoteOption.fromJson(Map<String, dynamic> json, {int totalCount = 0}) {
    final id = jsonStr(json['id']).trim();
    final content =
        RichTextParser._decodeEntities(jsonStr(json['content'])).trim();
    final selected = jsonInt(json['selected']) == 1 || jsonBool(json['selected']);
    final rawPartNum = jsonStr(json['part_num']).trim();
    final partNum = _parseCompactCount(
      rawPartNum,
      fallback: jsonInt(json['part_num']),
    );
    var ratio = jsonDouble(json['part_ratio']);
    if (ratio <= 0 && json['part_ratio'] is String) {
      final cleaned =
          (json['part_ratio'] as String).replaceAll('%', '').trim();
      ratio = double.tryParse(cleaned) ?? 0.0;
    }
    if (ratio > 1.0 && ratio <= 100.0) {
      ratio = ratio / 100.0;
    }
    if (ratio <= 0 && partNum > 0 && totalCount > 0) {
      ratio = partNum / totalCount;
    }
    ratio = ratio.clamp(0.0, 1.0).toDouble();

    final avatars = <String>[];
    if (json['avatar_list'] is List) {
      for (final raw in (json['avatar_list'] as List)) {
        final u = _normalizeMediaUrl(raw?.toString());
        if (u != null && u.isNotEmpty) {
          avatars.add(u.replaceFirst('http://', 'https://'));
        }
      }
    }

    return VoteOption(
      id: id,
      content: content,
      selected: selected,
      partNum: partNum,
      partNumText: rawPartNum.isNotEmpty ? rawPartNum : '$partNum',
      partRatio: ratio,
      pic: _picUrl(json['pic']),
      pid: jsonNullableStr(json['pid']),
      avatarList: avatars,
    );
  }

  VoteOption copyWith({
    bool? selected,
    int? partNum,
    String? partNumText,
    double? partRatio,
  }) =>
      VoteOption(
        id: id,
        content: content,
        selected: selected ?? this.selected,
        partNum: partNum ?? this.partNum,
        partNumText: partNumText ?? this.partNumText,
        partRatio: partRatio ?? this.partRatio,
        pic: pic,
        pid: pid,
        avatarList: avatarList,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'content': content,
        'selected': selected ? 1 : 0,
        'part_num': partNumText.isNotEmpty ? partNumText : '$partNum',
        'part_ratio': partRatio,
        if (pic != null) 'pic': pic,
        if (pid != null) 'pid': pid,
        if (avatarList.isNotEmpty) 'avatar_list': avatarList,
      };
}

class VoteInfo {
  final String id;
  final int voteType;
  final String title;
  final String content;
  final bool parted;
  final String partInfo;
  final int? rawState;
  final int expireDate;
  final int minimum;
  final int maximum;
  final bool isMultiSelect;
  final String participantTypeDesc;
  final String userId;
  final String userNick;
  final String ext;
  final String targetUrl;
  final String shareScheme;
  final String errorMsg;
  final List<VoteOption> options;

  const VoteInfo({
    required this.id,
    this.voteType = 0,
    this.title = '',
    this.content = '',
    this.parted = false,
    this.partInfo = '0',
    this.rawState,
    this.expireDate = 0,
    this.minimum = 1,
    this.maximum = 1,
    this.isMultiSelect = false,
    this.participantTypeDesc = '',
    this.userId = '',
    this.userNick = '',
    this.ext = '',
    this.targetUrl = '',
    this.shareScheme = '',
    this.errorMsg = '',
    this.options = const [],
  });

  /// Parses `vote_object` from either `/2/*` (`card_info.vote_object` or `url_struct`)
  /// or `/ajax/*` (`page_info.card_info.vote_object`).
  static VoteInfo? tryFromVoteObject(
    dynamic rawVoteObj, {
    String fallbackTitle = '',
  }) {
    final m = jsonMap(rawVoteObj);
    if (m == null) return null;

    final rawList = m['vote_list'];
    final list = rawList is List ? rawList : const <dynamic>[];
    final id = jsonStr(m['id']).trim();
    if (id.isEmpty && list.isEmpty) return null;

    final partInfo = jsonStr(m['part_info']).trim();
    final totalCount = _parseCompactCount(partInfo);
    final options = <VoteOption>[];
    for (final item in list) {
      final optMap = jsonMap(item);
      if (optMap != null) {
        options.add(VoteOption.fromJson(optMap, totalCount: totalCount));
      }
    }

    final choiceCount = jsonInt(m['choice_count']);
    var minimum = jsonInt(m['minimum'], 1);
    if (minimum <= 0) minimum = 1;
    var maximum = jsonInt(m['maximum']);
    if (maximum <= 0) {
      maximum = choiceCount > 0 ? choiceCount : 1;
    }
    final isMulti =
        jsonInt(m['is_multi_select']) == 1 || jsonBool(m['is_multi_select']) || maximum > 1;
    if (isMulti && maximum <= 1 && options.length > 1) {
      maximum = options.length;
    }
    if (maximum < minimum) maximum = minimum;

    final rawState = jsonNullableInt(m['state']);
    final content =
        RichTextParser._decodeEntities(jsonStr(m['content'])).trim();
    final title = RichTextParser._decodeEntities(
      jsonStr(m['title']).trim().isNotEmpty
          ? jsonStr(m['title']).trim()
          : fallbackTitle.trim(),
    );

    return VoteInfo(
      id: id,
      voteType: jsonInt(m['vote_type']),
      title: title,
      content: content,
      parted: jsonInt(m['parted']) > 0 || jsonBool(m['parted']),
      partInfo: partInfo.isNotEmpty ? partInfo : '0',
      rawState: rawState,
      expireDate: jsonInt(m['expire_date']),
      minimum: minimum,
      maximum: maximum,
      isMultiSelect: isMulti,
      participantTypeDesc: jsonStr(m['participant_type_desc']).trim(),
      userId: jsonStr(m['user_id']).trim(),
      userNick: jsonStr(m['user_nick']).trim(),
      ext: jsonStr(m['ext']).trim(),
      targetUrl: jsonStr(m['target_url']).trim(),
      shareScheme: jsonStr(m['share_scheme']).trim(),
      errorMsg: jsonStr(m['error_msg']).trim(),
      options: options,
    );
  }

  /// Extracts a [VoteInfo] from any supported status envelope (`page_info`,
  /// `url_struct`, `card_info`, or direct `vote_object`).
  static VoteInfo? tryFromStatusJson(Map<String, dynamic> json) {
    final pageInfo = jsonMap(json['page_info']);
    final pageTitle = jsonStr(pageInfo?['page_title']).trim();
    if (pageInfo != null) {
      final pageCardInfo = jsonMap(pageInfo['card_info']);
      final fromPageCard = tryFromVoteObject(
        pageCardInfo?['vote_object'],
        fallbackTitle: pageTitle,
      );
      if (fromPageCard != null) return fromPageCard;

      final fromPageDirect = tryFromVoteObject(
        pageInfo['vote_object'],
        fallbackTitle: pageTitle,
      );
      if (fromPageDirect != null) return fromPageDirect;

      if (pageInfo['cards'] is List) {
        for (final entry in (pageInfo['cards'] as List)) {
          final cardMap = jsonMap(entry);
          if (cardMap == null) continue;
          final cTitle = jsonStr(cardMap['page_title']).trim();
          final found = tryFromVoteObject(
            jsonMap(cardMap['card_info'])?['vote_object'] ??
                cardMap['vote_object'],
            fallbackTitle: cTitle.isNotEmpty ? cTitle : pageTitle,
          );
          if (found != null) return found;
        }
      }
    }

    final topCardInfo = jsonMap(json['card_info']);
    final fromTopCard = tryFromVoteObject(
      topCardInfo?['vote_object'],
      fallbackTitle: pageTitle,
    );
    if (fromTopCard != null) return fromTopCard;

    final fromDirect = tryFromVoteObject(
      json['vote_object'],
      fallbackTitle: pageTitle,
    );
    if (fromDirect != null) return fromDirect;

    if (json['url_struct'] is List) {
      for (final rawEntry in (json['url_struct'] as List)) {
        final entry = jsonMap(rawEntry);
        if (entry == null) continue;
        final uTitle = jsonStr(entry['url_title']).trim();
        final entryCard = jsonMap(entry['card_info']);
        final found = tryFromVoteObject(
          entryCard?['vote_object'] ?? entry['vote_object'],
          fallbackTitle: uTitle,
        );
        if (found != null) return found;
      }
    }
    return null;
  }

  /// Note: in both Share mobile (`/2/*`) and Weibo Web (`/ajax/*`), `state == 0`
  /// marks an ended poll (alongside `expire_date * 1000 <= now`).
  bool isEndedAt([DateTime? now]) {
    if (rawState == 0) return true;
    if (expireDate > 0) {
      final ms = expireDate * 1000;
      if (ms <= (now ?? DateTime.now()).millisecondsSinceEpoch) return true;
    }
    return false;
  }

  bool get isEnded => isEndedAt();

  bool get showResults => parted || isEnded;

  int get partCount => _parseCompactCount(
        partInfo,
        fallback: options.fold<int>(0, (sum, o) => sum + o.partNum),
      );

  String get formattedParticipants {
    final trimmed = partInfo.trim();
    if (trimmed.isEmpty) return '0 人参与';
    if (trimmed.contains('人')) return trimmed;
    return '$trimmed 人参与';
  }

  String remainingTextAt([DateTime? now]) {
    if (isEndedAt(now)) return '投票已结束';
    if (expireDate <= 0) return '进行中';
    final diffMs =
        expireDate * 1000 - (now ?? DateTime.now()).millisecondsSinceEpoch;
    if (diffMs <= 0) return '投票已结束';
    final hours = diffMs ~/ 3600000;
    if (hours > 50) {
      final days = diffMs ~/ 86400000;
      return '还有$days天结束';
    }
    if (hours >= 1) return '还有$hours小时结束';
    final mins = (diffMs ~/ 60000).clamp(1, 59);
    return '还有$mins分结束';
  }

  String get selectionRuleText {
    if (participantTypeDesc.isNotEmpty) return participantTypeDesc;
    if (isMultiSelect && maximum > 1) return '可选 $minimum~$maximum 项';
    return '';
  }

  String get displayTitle {
    if (content.isNotEmpty) return content;
    if (title.isNotEmpty) return title;
    return '';
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'vote_type': voteType,
        if (title.isNotEmpty) 'title': title,
        'content': content,
        'parted': parted ? 1 : 0,
        'part_info': partInfo,
        if (rawState != null) 'state': rawState,
        'expire_date': expireDate,
        'minimum': minimum,
        'maximum': maximum,
        'choice_count': maximum,
        'is_multi_select': isMultiSelect ? 1 : 0,
        if (participantTypeDesc.isNotEmpty)
          'participant_type_desc': participantTypeDesc,
        if (userId.isNotEmpty) 'user_id': userId,
        if (userNick.isNotEmpty) 'user_nick': userNick,
        if (ext.isNotEmpty) 'ext': ext,
        if (targetUrl.isNotEmpty) 'target_url': targetUrl,
        if (shareScheme.isNotEmpty) 'share_scheme': shareScheme,
        if (errorMsg.isNotEmpty) 'error_msg': errorMsg,
        'vote_list': options.map((o) => o.toJson()).toList(),
      };
}

int _parseCompactCount(String raw, {int fallback = 0}) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return fallback;
  final direct = int.tryParse(trimmed);
  if (direct != null) return direct;
  if (trimmed.endsWith('万')) {
    final n = double.tryParse(trimmed.substring(0, trimmed.length - 1).trim());
    if (n != null) return (n * 10000).round();
  }
  if (trimmed.endsWith('亿')) {
    final n = double.tryParse(trimmed.substring(0, trimmed.length - 1).trim());
    if (n != null) return (n * 100000000).round();
  }
  return fallback;
}

// ---------------------------------------------------------------------------
// Status
// ---------------------------------------------------------------------------

class Status {
  final String id;
  final String mblogid;
  final String createdAt;
  final String textHtml;
  final String textRaw;
  final String source;
  final User? user;
  final Status? retweeted;
  final List<Pic> pics;
  final int picNum;
  final int reposts;
  final int comments;
  final int attitudes;
  final bool isLongText;
  final bool favorited;
  final bool liked;
  final bool isTop;
  final int visible;
  final String visibleTitle;
  final String region;
  final bool isVideo;
  final int videoDuration;
  final String? videoCover;
  final String? videoUrl;
  final String? videoObjectId;
  final int? videoMixIndex;
  final String? topic;
  final Comment? hotComment;
  final Map<String, List<Pic>> inlineLinkPics;
  final VoteInfo? voteInfo;
  final int editCount;
  final String editAt;
  final bool edited;
  final String? editHistoryScheme;
  /// Precomputed plain source tail (HTML tags stripped once in `fromJson`).
  final String? _cleanSource;
  /// Precomputed epoch milliseconds for `createdAt` (`0` if unparseable).
  final int? _createdAtMs;

  String get cleanSource =>
      _cleanSource ??
      (source.isEmpty ? '' : source.replaceAll(_htmlTagRe, '').trim());

  int get createdAtMs => _createdAtMs ?? parseWeiboTimeMs(createdAt);

  const Status({
    required this.id,
    required this.mblogid,
    required this.createdAt,
    required this.textHtml,
    required this.textRaw,
    required this.source,
    this.user,
    this.retweeted,
    this.pics = const [],
    this.picNum = 0,
    this.reposts = 0,
    this.comments = 0,
    this.attitudes = 0,
    this.isLongText = false,
    this.favorited = false,
    this.liked = false,
    this.isTop = false,
    this.visible = 0,
    this.visibleTitle = '',
    this.region = '',
    this.isVideo = false,
    this.videoDuration = 0,
    this.videoCover,
    this.videoUrl,
    this.videoObjectId,
    this.videoMixIndex,
    this.topic,
    this.hotComment,
    this.inlineLinkPics = const {},
    this.voteInfo,
    this.editCount = 0,
    this.editAt = '',
    this.edited = false,
    this.editHistoryScheme,
    String? cleanSource,
    int? createdAtMs,
    // ignore: prefer_initializing_formals
  })  : _cleanSource = cleanSource,
        // ignore: prefer_initializing_formals
        _createdAtMs = createdAtMs;

  factory Status.fromJson(Map<String, dynamic> json) {
    final pageInfo = jsonMap(json['page_info']);
    final mixMediaInfo = jsonMap(json['mix_media_info']);
    final mixItems = (mixMediaInfo?['items'] is List)
        ? (mixMediaInfo!['items'] as List)
        : const <dynamic>[];

    Map<String, dynamic>? mixVideoData;
    var outerIsVideo = pageInfo != null &&
        (pageInfo['type'] == 'video' ||
            pageInfo['object_type'] == 'video' ||
            pageInfo['media_info'] is Map);

    final pics = <Pic>[];
    final infoMap = jsonMap(json['pic_infos']);
    if (infoMap != null) {
      final ids = (json['pic_ids'] as List?)?.map((e) => '$e').toList() ??
          infoMap.keys.toList();
      for (final id in ids) {
        final pic = Pic._fromPicInfoEntry(id, infoMap[id]);
        if (pic != null) pics.add(pic);
      }
    } else if (json['pics'] is List) {
      for (final p in (json['pics'] as List)) {
        if (p is Map) {
          final geo = p['geo'];
          final largeMap = p['large'];
          final largeGeo = largeMap is Map ? largeMap['geo'] : null;
          final u = jsonStr(p['url']);
          final largeUrl = largeMap is Map ? jsonNullableStr(largeMap['url']) : null;
          pics.add(Pic(
            url: u,
            large: largeUrl,
            width: jsonInt(p['width'] ??
                (geo is Map ? geo['width'] : null) ??
                (largeGeo is Map ? largeGeo['width'] : null)),
            height: jsonInt(p['height'] ??
                (geo is Map ? geo['height'] : null) ??
                (largeGeo is Map ? largeGeo['height'] : null)),
            videoUrl: Pic._extractLiveVideoUrl(p, largeUrl ?? u),
            pid: jsonNullableStr(p['pid']) ?? Pic.extractPid(largeUrl ?? u),
          ));
        }
      }
    } else if (json['pic_urls'] is List) {
      for (final p in (json['pic_urls'] as List)) {
        if (p is Map) {
          final thumb = jsonStr(p['thumbnail_pic']).trim();
          if (thumb.isNotEmpty) {
            pics.add(Pic(
              url: thumb.replaceFirst('/thumbnail/', '/bmiddle/'),
              large: thumb.replaceFirst('/thumbnail/', '/large/'),
              pid: Pic.extractPid(thumb),
            ));
          }
        }
      }
    }

    // 兼容 `/ajax/statuses/show` 等仅把图文混排放在 `mix_media_info.items` 的响应，
    // 并精确记录视频在混排九宫格中的插入位置。
    int? videoMixIndex;
    if (mixItems.isNotEmpty) {
      final mixPics = <Pic>[];
      var picCountBeforeVideo = 0;
      for (final rawEntry in mixItems) {
        final entry = jsonMap(rawEntry);
        if (entry == null) continue;
        final type = jsonStr(entry['type']).toLowerCase();
        final data = jsonMap(entry['data']);
        if ((type == 'pic' || type == 'livephoto') && data != null) {
          final pid = jsonStr(data['pic_id'] ?? entry['id']);
          final pic = Pic._fromPicInfoEntry(pid, data);
          if (pic != null) mixPics.add(pic);
          if (videoMixIndex == null) picCountBeforeVideo++;
        } else if (type == 'video' || (data != null && data['media_info'] is Map)) {
          videoMixIndex ??= picCountBeforeVideo;
          mixVideoData ??= data;
        }
      }
      if (pics.isEmpty && mixPics.isNotEmpty) {
        pics.addAll(mixPics);
      }
    }

    if (videoMixIndex == null && json['mix_media_ids'] is List && pics.isNotEmpty) {
      final pidSet = pics.map((p) => p.pid).whereType<String>().toSet();
      var picCountBefore = 0;
      for (final rawId in (json['mix_media_ids'] as List)) {
        final entryId = '$rawId'.trim();
        if (entryId.isEmpty) continue;
        if (pidSet.contains(entryId)) {
          picCountBefore++;
        } else {
          videoMixIndex = picCountBefore;
          break;
        }
      }
    }

    final pageInfoIsVideo = pageInfo != null &&
        (pageInfo['type'] == 'video' ||
            pageInfo['object_type'] == 'video' ||
            pageInfo['media_info'] is Map);
    final videoSourceMap = pageInfoIsVideo ? pageInfo : (mixVideoData ?? pageInfo);
    if (!outerIsVideo && mixVideoData != null) {
      outerIsVideo = true;
    }

    final retweetedMap = jsonMap(json['retweeted_status']);
    var retweeted = retweetedMap != null ? Status.fromJson(retweetedMap) : null;
    final userMap = jsonMap(json['user']);
    final longTextObj = jsonMap(json['longText']);
    final longTextStr =
        longTextObj != null ? jsonStr(longTextObj['longTextContent']) : '';
    var resolvedText =
        longTextStr.isNotEmpty ? longTextStr : jsonStr(json['text']);
    resolvedText = _rewriteUrlStructShortLinks(resolvedText, json['url_struct']);
    final attStatus = jsonInt(json['attitudes_status']);

    final picInfoMap = videoSourceMap?['pic_info'];
    final outerVideoCover = _picUrl(videoSourceMap?['page_pic']) ??
        _picUrl(picInfoMap is Map
            ? (picInfoMap['pic_big'] ?? picInfoMap['pic_middle'] ?? picInfoMap['pic_small'])
            : null);
    final mediaInfoMap = jsonMap(videoSourceMap?['media_info']);
    var rawObjectId = jsonStr(videoSourceMap?['object_id']).trim();
    if (rawObjectId.isEmpty && mediaInfoMap != null) {
      rawObjectId = jsonStr(mediaInfoMap['object_id']).trim();
    }
    if (rawObjectId.isEmpty) {
      final pageUrl =
          jsonStr(videoSourceMap?['page_url'] ?? videoSourceMap?['url']).trim();
      final fid = Uri.tryParse(pageUrl)?.queryParameters['fid']?.trim() ?? '';
      if (fid.contains(':')) {
        rawObjectId = fid;
      }
    }
    final outerVideoObjectId = rawObjectId.isNotEmpty ? rawObjectId : null;
    final outerVideoDuration = jsonInt(mediaInfoMap?['duration']);
    final outerVideoUrl = _videoUrl(videoSourceMap, allowPageUrlFallback: outerIsVideo);

    var effectiveIsVideo = outerIsVideo;
    var effectiveVideoDuration = outerVideoDuration;
    String? effectiveVideoCover = outerVideoCover;
    String? effectiveVideoUrl = outerVideoUrl;
    String? effectiveVideoObjectId = outerVideoObjectId;
    int? effectiveVideoMixIndex = videoMixIndex;

    // 转发微博时，微博接口常把原博的视频 page_info 挂在外层转发微博对象上（而非 retweeted_status 内）。
    // 将此类视频元数据归并回被转发的原微博内部，使视频显示在引用框内部而非外层。
    if (retweeted != null && outerIsVideo) {
      retweeted = _mergeRetweetVideo(
        retweeted,
        outerDuration: outerVideoDuration,
        outerCover: outerVideoCover,
        outerUrl: outerVideoUrl,
        outerObjectId: outerVideoObjectId,
        outerMixIndex: effectiveVideoMixIndex,
      );
      effectiveIsVideo = false;
      effectiveVideoDuration = 0;
      effectiveVideoCover = null;
      effectiveVideoUrl = null;
      effectiveVideoObjectId = null;
      effectiveVideoMixIndex = null;
    }

    var effectiveVoteInfo = VoteInfo.tryFromStatusJson(json);
    if (retweeted != null && effectiveVoteInfo != null) {
      final origVote = retweeted.voteInfo;
      if (origVote == null ||
          (origVote.options.isEmpty && effectiveVoteInfo.options.isNotEmpty)) {
        retweeted = retweeted.copyWith(voteInfo: effectiveVoteInfo);
      }
      effectiveVoteInfo = null;
    }

    final rawHotComment = json['hot_comment'] ??
        json['recommend_comment'] ??
        (json['hot_comments'] is List && (json['hot_comments'] as List).isNotEmpty
            ? (json['hot_comments'] as List).first
            : null);
    final hotCommentMap = jsonMap(rawHotComment);
    final hotComment =
        hotCommentMap != null ? Comment.fromJson(hotCommentMap) : null;
    final titleObj = json['title'];
    final titleText = titleObj is Map
        ? jsonStr(titleObj['text'])
        : (titleObj is String ? titleObj.trim() : '');
    final isTop = jsonBool(json['isTop']) ||
        jsonBool(json['is_top']) ||
        jsonInt(json['mblogtype']) == 2 ||
        titleText.contains('置顶');
    final rawVisible = json['visible'];
    final visible = rawVisible is Map
        ? jsonInt(rawVisible['type'])
        : jsonInt(rawVisible);
    final rawVisibleName = rawVisible is Map
        ? jsonStr(rawVisible['name'] ?? rawVisible['title'])
        : '';
    final resolvedVisibleTitle = rawVisibleName.isNotEmpty
        ? rawVisibleName
        : (!titleText.contains('置顶') ? titleText : '');
    final textRawStr = jsonStr(json['text_raw']);
    final rawPicNum = jsonInt(json['pic_num']);
    final picIdsLen =
        json['pic_ids'] is List ? (json['pic_ids'] as List).length : 0;
    var effectivePicNum = pics.length;
    if (rawPicNum > effectivePicNum) effectivePicNum = rawPicNum;
    if (picIdsLen > effectivePicNum) effectivePicNum = picIdsLen;

    final editConfig = jsonMap(json['edit_config']);
    final editCount = jsonInt(json['edit_count']);
    final editAt = jsonStr(json['edit_at']);
    final menuHistory = jsonMap(editConfig?['menu_edit_history']);
    final rawHistoryScheme = jsonStr(
      menuHistory?['scheme'] ?? json['edit_history_scheme'],
    ).trim();
    final editHistoryScheme =
        rawHistoryScheme.isNotEmpty ? rawHistoryScheme : null;
    final edited = jsonBool(editConfig?['edited']) ||
        editCount > 0 ||
        editAt.isNotEmpty ||
        editHistoryScheme != null;

    return Status(
      id: '${json['idstr'] ?? json['id'] ?? json['mid'] ?? ''}',
      mblogid: '${json['mblogid'] ?? json['mid'] ?? json['idstr'] ?? json['id'] ?? ''}',
      createdAt: jsonStr(json['created_at']),
      textHtml: resolvedText,
      textRaw: textRawStr.isNotEmpty
          ? textRawStr
          : RichTextParser.toPlain(resolvedText),
      source: jsonStr(json['source']),
      cleanSource: jsonStr(json['source']).isEmpty
          ? ''
          : jsonStr(json['source']).replaceAll(_htmlTagRe, '').trim(),
      createdAtMs: parseWeiboTimeMs(jsonStr(json['created_at'])),
      user: userMap != null ? User.fromJson(userMap) : null,
      retweeted: retweeted,
      pics: pics,
      picNum: effectivePicNum,
      reposts: jsonInt(json['reposts_count']),
      comments: jsonInt(json['comments_count']),
      attitudes: jsonInt(json['attitudes_count']),
      isLongText: jsonBool(json['isLongText']) || (longTextObj != null),
      favorited: jsonBool(json['favorited']),
      liked: jsonBool(json['liked']) || attStatus == 1,
      isTop: isTop,
      visible: visible,
      visibleTitle: resolvedVisibleTitle,
      region: jsonStr(json['region_name']),
      isVideo: effectiveIsVideo,
      videoDuration: effectiveVideoDuration,
      videoCover: effectiveVideoCover,
      videoUrl: effectiveVideoUrl,
      videoObjectId: effectiveVideoObjectId,
      videoMixIndex: effectiveVideoMixIndex,
      topic: _topicTitle(json['topic_struct']),
      hotComment: (hotComment != null && hotComment.textHtml.isNotEmpty) ? hotComment : null,
      inlineLinkPics: Pic.parseUrlStructLinks(json['url_struct']),
      voteInfo: effectiveVoteInfo,
      editCount: editCount,
      editAt: editAt,
      edited: edited,
      editHistoryScheme: editHistoryScheme,
    );
  }

  /// Replaces bare short links (`http://t.cn/...`) outside HTML tags when
  /// `url_struct` provides a human-readable `url_title` (e.g. `xxx的微博投票`).
  /// Combines all matching short URLs into a single regex pass per status.
  static String _rewriteUrlStructShortLinks(String text, dynamic rawUrlStruct) {
    if (text.isEmpty || rawUrlStruct is! List || rawUrlStruct.isEmpty) {
      return text;
    }
    final replacements = <String, String>{};
    for (final rawEntry in rawUrlStruct) {
      final entry = jsonMap(rawEntry);
      if (entry == null) continue;
      final shortUrl = jsonStr(entry['short_url']).trim();
      final title = jsonStr(entry['url_title']).trim();
      if (shortUrl.isEmpty || title.isEmpty || !text.contains(shortUrl)) {
        continue;
      }
      final href = jsonStr(
        entry['long_url'] ?? entry['ori_url'] ?? entry['url'] ?? shortUrl,
      ).trim();
      final safeHref = (href.isNotEmpty ? href : shortUrl).replaceAll('"', '&quot;');
      final escapedTitle = title
          .replaceAll('&', '&amp;')
          .replaceAll('<', '&lt;')
          .replaceAll('>', '&gt;');
      replacements.putIfAbsent(
        shortUrl.toLowerCase(),
        () => '<a href="$safeHref">$escapedTitle</a>',
      );
    }
    if (replacements.isEmpty) return text;
    final sortedKeys = replacements.keys.toList()
      ..sort((a, b) => b.length.compareTo(a.length));
    final alt = sortedKeys.map(RegExp.escape).join('|');
    final tokenPattern = RegExp(
      '<a\\b[^>]*>.*?</a>|<[^>]+>|($alt)',
      dotAll: true,
      caseSensitive: false,
    );
    return text.replaceAllMapped(tokenPattern, (m) {
      final hit = m.group(1);
      if (hit != null) {
        return replacements[hit.toLowerCase()] ?? m.group(0)!;
      }
      return m.group(0)!;
    });
  }

  static Status _mergeRetweetVideo(
    Status original, {
    required int outerDuration,
    required String? outerCover,
    required String? outerUrl,
    required String? outerObjectId,
    int? outerMixIndex,
  }) {
    final origCover =
        (original.videoCover != null && original.videoCover!.isNotEmpty)
            ? original.videoCover
            : outerCover;
    final origUrl =
        (original.videoUrl != null && original.videoUrl!.isNotEmpty)
            ? original.videoUrl
            : outerUrl;
    final origObjectId =
        (original.videoObjectId != null && original.videoObjectId!.isNotEmpty)
            ? original.videoObjectId
            : outerObjectId;
    return original.copyWith(
      isVideo: true,
      videoDuration:
          original.videoDuration > 0 ? original.videoDuration : outerDuration,
      videoCover: origCover,
      videoUrl: origUrl,
      videoObjectId: origObjectId,
      videoMixIndex: original.videoMixIndex ?? outerMixIndex,
    );
  }

  int get totalPicCount => pics.length > picNum ? pics.length : picNum;

  bool get hasPlayableVideo =>
      (videoUrl != null && videoUrl!.isNotEmpty) ||
      (videoObjectId != null && videoObjectId!.isNotEmpty);

  bool get hasVideoMedia =>
      isVideo &&
      (hasPlayableVideo || (videoCover != null && videoCover!.isNotEmpty));

  /// Returns a visibility/pin annotation label such as `仅粉丝可见`, `仅好友可见`,
  /// `好友圈可见`, `仅自己可见`, or `置顶` (matching original Share card header strips).
  String? get visibilityLabel {
    final vt = visibleTitle.trim();
    switch (visible) {
      case 1:
        return vt.isNotEmpty ? vt : '仅自己可见';
      case 10:
        return vt.isNotEmpty ? vt : '仅粉丝可见';
      case 6:
        return vt.isNotEmpty ? vt : '仅好友可见';
      case 2:
        if (vt.isNotEmpty) return vt;
        return '仅好友可见';
      case 3:
        return vt.isNotEmpty ? vt : '仅分组可见';
      default:
        if (vt.isNotEmpty &&
            (vt.contains('可见') ||
                vt.contains('好友圈') ||
                vt.contains('粉丝') ||
                vt.contains('群成员'))) {
          return vt;
        }
        return isTop ? '置顶' : null;
    }
  }

  static final Expando<Status> _resolvedRetweetMemo =
      Expando<Status>('status_resolved_retweeted');

  /// Prefer full original post when outer `retweeted_status` is present, and
  /// preserve merged video metadata if the feed hoisted `page_info` onto the wrapper.
  /// Memoized per non-const [Status] instance so 120Hz `StatusCard.build` never reallocates.
  Status? get resolvedRetweeted {
    final baseRt = retweeted;
    if (baseRt == null) return null;
    final needsVideoMerge = isVideo;
    final needsVoteMerge = voteInfo != null &&
        (baseRt.voteInfo == null ||
            (baseRt.voteInfo!.options.isEmpty && voteInfo!.options.isNotEmpty));
    if (!needsVideoMerge && !needsVoteMerge) return baseRt;

    try {
      final cached = _resolvedRetweetMemo[this];
      if (cached != null) return cached;
    } catch (_) {}

    var rt = baseRt;
    if (needsVideoMerge) {
      rt = _mergeRetweetVideo(
        rt,
        outerDuration: videoDuration,
        outerCover: videoCover,
        outerUrl: videoUrl,
        outerObjectId: videoObjectId,
        outerMixIndex: videoMixIndex,
      );
    }
    if (needsVoteMerge) {
      rt = rt.copyWith(voteInfo: voteInfo);
    }
    try {
      _resolvedRetweetMemo[this] = rt;
    } catch (_) {}
    return rt;
  }

  /// 点击播放时定位真实视频所在的微博（优先外层可播视频，否则回退至引用原博）。
  Status get resolvedVideoTarget {
    if (hasPlayableVideo) return this;
    final rt = resolvedRetweeted;
    if (rt != null && rt.hasPlayableVideo) return rt;
    return rt ?? this;
  }

  static final RegExp _htmlTagRe = RegExp(r'<[^>]+>');

  List<Pic>? resolveLinkPics(String? href, {String? linkText}) {
    return Pic.resolveUrlStructPics(inlineLinkPics, href, linkText: linkText) ??
        retweeted?.resolveLinkPics(href, linkText: linkText);
  }

  bool get isEdited =>
      edited ||
      editCount > 0 ||
      editAt.isNotEmpty ||
      (editHistoryScheme != null && editHistoryScheme!.isNotEmpty);

  String? get editHistoryContainerId {
    final raw = editHistoryScheme?.trim() ?? '';
    if (raw.isEmpty) return null;
    final cid = Uri.tryParse(raw)?.queryParameters['containerid']?.trim();
    if (cid != null && cid.isNotEmpty) return cid;
    if (!raw.contains('://')) return raw;
    return null;
  }

  Status copyWith({
    int? reposts,
    int? comments,
    int? attitudes,
    bool? liked,
    bool? favorited,
    bool? isTop,
    int? visible,
    String? visibleTitle,
    String? textHtml,
    String? textRaw,
    bool? isLongText,
    Status? retweeted,
    bool? isVideo,
    int? videoDuration,
    String? videoCover,
    String? videoUrl,
    String? videoObjectId,
    int? videoMixIndex,
    VoteInfo? voteInfo,
    int? editCount,
    String? editAt,
    bool? edited,
    String? editHistoryScheme,
  }) {
    return Status(
      id: id,
      mblogid: mblogid,
      createdAt: createdAt,
      textHtml: textHtml ?? this.textHtml,
      textRaw: textRaw ?? this.textRaw,
      source: source,
      user: user,
      retweeted: retweeted ?? this.retweeted,
      pics: pics,
      picNum: picNum,
      reposts: reposts ?? this.reposts,
      comments: comments ?? this.comments,
      attitudes: attitudes ?? this.attitudes,
      isLongText: isLongText ?? this.isLongText,
      favorited: favorited ?? this.favorited,
      liked: liked ?? this.liked,
      isTop: isTop ?? this.isTop,
      visible: visible ?? this.visible,
      visibleTitle: visibleTitle ?? this.visibleTitle,
      region: region,
      isVideo: isVideo ?? this.isVideo,
      videoDuration: videoDuration ?? this.videoDuration,
      videoCover: videoCover ?? this.videoCover,
      videoUrl: videoUrl ?? this.videoUrl,
      videoObjectId: videoObjectId ?? this.videoObjectId,
      videoMixIndex: videoMixIndex ?? this.videoMixIndex,
      topic: topic,
      hotComment: hotComment,
      inlineLinkPics: inlineLinkPics,
      voteInfo: voteInfo ?? this.voteInfo,
      editCount: editCount ?? this.editCount,
      editAt: editAt ?? this.editAt,
      edited: edited ?? this.edited,
      editHistoryScheme: editHistoryScheme ?? this.editHistoryScheme,
      cleanSource: _cleanSource,
      createdAtMs: _createdAtMs,
    );
  }

  Map<String, dynamic> toJson() {
    final serializedPageInfo = <String, dynamic>{
      if (isVideo || hasPlayableVideo) ...{
        'type': 'video',
        if (videoCover != null) 'page_pic': videoCover,
        if (videoObjectId != null) 'object_id': videoObjectId,
        'media_info': {
          'duration': videoDuration,
          if (videoUrl != null) 'mp4_720p_mp4': videoUrl,
        },
      },
      if (voteInfo != null) ...{
        if (!isVideo && !hasPlayableVideo) 'type': 'hudongvote',
        'object_type': 'hudongvote',
        if (voteInfo!.title.isNotEmpty) 'page_title': voteInfo!.title,
        'card_info': {
          'vote_object': voteInfo!.toJson(),
        },
      },
    };
    return {
        'idstr': id,
        'mblogid': mblogid,
        'created_at': createdAt,
        'text': textHtml,
        'text_raw': textRaw,
        'source': source,
        if (user != null) 'user': user!.toJson(),
        if (retweeted != null) 'retweeted_status': retweeted!.toJson(),
        if (pics.isNotEmpty) 'pics': pics.map((p) => p.toJson()).toList(),
        if (totalPicCount > pics.length) 'pic_num': totalPicCount,
        'reposts_count': reposts,
        'comments_count': comments,
        'attitudes_count': attitudes,
        'isLongText': isLongText,
        'favorited': favorited,
        'liked': liked,
        if (isTop) 'isTop': 1,
        if (visible != 0) 'visible': visible,
        if (visibleTitle.isNotEmpty) 'title': {'text': visibleTitle},
        if (region.isNotEmpty) 'region_name': region,
        if (serializedPageInfo.isNotEmpty) 'page_info': serializedPageInfo,
        if (videoMixIndex != null && pics.isNotEmpty)
          'mix_media_ids': [
            for (var i = 0; i <= pics.length; i++) ...[
              if (i == videoMixIndex) videoObjectId ?? 'video',
              if (i < pics.length) pics[i].pid ?? 'p$i',
            ],
          ],
        if (topic != null && topic!.isNotEmpty)
          'topic_struct': [
            {'topic_title': topic},
          ],
        if (editCount > 0) 'edit_count': editCount,
        if (editAt.isNotEmpty) 'edit_at': editAt,
        if (isEdited)
          'edit_config': {
            'edited': true,
            if (editHistoryScheme != null)
              'menu_edit_history': {'scheme': editHistoryScheme},
          },
      };
  }
}

// ---------------------------------------------------------------------------
// Comment
// ---------------------------------------------------------------------------

class Comment {
  final String id;
  final String rootId;
  final String createdAt;
  final String textHtml;
  final User? user;
  final int likeCount;
  final int replyCount;
  final int floor;
  final Comment? replyTo;
  final bool likedByAuthor;
  final bool likedByMe;
  final List<Comment> replies;
  final List<Pic> pics;
  final Map<String, List<Pic>> inlineLinkPics;

  const Comment({
    required this.id,
    required this.rootId,
    required this.createdAt,
    required this.textHtml,
    this.user,
    this.likeCount = 0,
    this.replyCount = 0,
    this.floor = 0,
    this.replyTo,
    this.likedByAuthor = false,
    this.likedByMe = false,
    this.replies = const [],
    this.pics = const [],
    this.inlineLinkPics = const {},
  });

  factory Comment.fromJson(Map<String, dynamic> json) {
    final reply = json['reply_comment'];
    final floor = jsonInt(json['floor_number']);
    final likeFlag = jsonBool(json['liked']) ||
        jsonBool(json['is_liked']) ||
        jsonInt(json['like_status']) == 1;

    final rawSubList = json['comments'] ??
        json['commentFloors'] ??
        json['sub_comments'];
    final parsedReplies = <Comment>[];
    if (rawSubList is List) {
      for (final item in rawSubList) {
        final itemMap = jsonMap(item);
        if (itemMap != null) {
          parsedReplies.add(Comment.fromJson(itemMap));
        }
      }
    }

    var replyCount = jsonInt(json['total_number']);
    if (replyCount <= 0 && json['more_info'] is Map) {
      final moreText = '${(json['more_info'] as Map)['text'] ?? ''}';
      final digits = _digitsRe.firstMatch(moreText)?.group(0);
      if (digits != null) {
        replyCount = int.tryParse(digits) ?? 0;
      }
    }
    if (replyCount < parsedReplies.length) {
      replyCount = parsedReplies.length;
    }

    final userMap = jsonMap(json['user']);
    final replyMap = jsonMap(reply);
    final ownUrlStruct = Pic.ownCommentUrlStruct(json);

    return Comment(
      id: '${json['idstr'] ?? json['id'] ?? ''}',
      rootId: '${json['rootidstr'] ?? json['rootid'] ?? json['idstr'] ?? json['id'] ?? ''}',
      createdAt: jsonStr(json['created_at']),
      textHtml: jsonStr(json['text']),
      user: userMap != null ? User.fromJson(userMap) : null,
      likeCount: jsonNullableInt(json['like_counts']) ??
          jsonNullableInt(json['like_count']) ??
          0,
      replyCount: replyCount,
      floor: floor,
      replyTo: replyMap != null ? Comment.fromJson(replyMap) : null,
      likedByAuthor: jsonBool(json['isLikedByMblogAuthor']),
      likedByMe: likeFlag,
      replies: parsedReplies,
      pics: Pic.parseFromMapList(json, urlStructOverride: ownUrlStruct),
      inlineLinkPics: Pic.parseUrlStructLinks(ownUrlStruct),
    );
  }

  List<Pic>? resolveLinkPics(String? href, {String? linkText}) {
    final direct = Pic.resolveUrlStructPics(inlineLinkPics, href, linkText: linkText);
    if (direct != null && direct.isNotEmpty) return direct;
    return pics.isNotEmpty &&
            (linkText?.contains('图片') == true || (href?.contains('compic_id') ?? false))
        ? pics
        : null;
  }

  Comment copyWith({
    int? likeCount,
    bool? likedByMe,
    List<Comment>? replies,
    int? replyCount,
  }) =>
      Comment(
        id: id,
        rootId: rootId,
        createdAt: createdAt,
        textHtml: textHtml,
        user: user,
        likeCount: likeCount ?? this.likeCount,
        replyCount: replyCount ?? this.replyCount,
        floor: floor,
        replyTo: replyTo,
        likedByAuthor: likedByAuthor,
        likedByMe: likedByMe ?? this.likedByMe,
        replies: replies ?? this.replies,
        pics: pics,
        inlineLinkPics: inlineLinkPics,
      );
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

class Paged<T> {
  final List<T> items;
  final String? maxId;
  final bool hasMore;

  const Paged({required this.items, this.maxId, this.hasMore = true});
}

final RegExp _digitsRe = RegExp(r'\d+');
final RegExp _wsSplitRe = RegExp(r'\s+');

Map<String, dynamic> decodeObject(String raw) {
  final decoded = jsonDecode(raw);
  if (decoded is Map<String, dynamic>) return decoded;
  throw const FormatException('接口返回格式异常');
}

/// Decodes large JSON payloads (>= 16 KB) on a background isolate so the UI thread stays smooth.
Future<Map<String, dynamic>> decodeObjectAsync(String raw) async {
  if (raw.length < 16384) return decodeObject(raw);
  return Isolate.run(() => decodeObject(raw));
}

Map<String, dynamic>? jsonMap(dynamic value) {
  if (value is Map<String, dynamic>) return value;
  if (value is Map) return Map<String, dynamic>.from(value);
  return null;
}

int jsonInt(dynamic value, [int fallback = 0]) {
  return jsonNullableInt(value) ?? fallback;
}

int? jsonNullableInt(dynamic value) {
  if (value == null) return null;
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return null;
    return int.tryParse(trimmed) ?? double.tryParse(trimmed)?.toInt();
  }
  if (value is bool) return value ? 1 : 0;
  return null;
}

double jsonDouble(dynamic value, [double fallback = 0.0]) {
  if (value == null) return fallback;
  if (value is double) return value;
  if (value is num) return value.toDouble();
  if (value is String) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return fallback;
    return double.tryParse(trimmed) ?? fallback;
  }
  return fallback;
}

bool jsonBool(dynamic value, [bool fallback = false]) {
  if (value is bool) return value;
  if (value is num) return value != 0;
  if (value is String) {
    final lower = value.trim().toLowerCase();
    if (lower == 'true' || lower == '1') return true;
    if (lower == 'false' || lower == '0' || lower.isEmpty) return false;
  }
  return fallback;
}

String jsonStr(dynamic value, [String fallback = '']) {
  if (value == null) return fallback;
  if (value is String) return value;
  return value.toString();
}

String? jsonNullableStr(dynamic value) {
  if (value == null) return null;
  if (value is String) return value;
  return value.toString();
}

/// `page_pic` is sometimes `{url: ...}` and sometimes a bare string (or a list)
/// depending on the card type, so normalise defensively.
String? _picUrl(dynamic value) {
  if (value == null) return null;
  if (value is String) return _normalizeMediaUrl(value);
  if (value is Map) {
    return _normalizeMediaUrl(value['url']);
  }
  if (value is List && value.isNotEmpty) return _picUrl(value.first);
  return null;
}

String? _normalizeMediaUrl(dynamic value) {
  if (value is! String) return null;
  final trimmed = value.trim();
  if (trimmed.isEmpty) return null;
  if (trimmed.startsWith('//')) return 'https:$trimmed';
  return trimmed;
}

String? _pickFromUrlMap(dynamic map) {
  if (map is! Map) return null;
  for (final key in const [
    'mp4_720p_mp4',
    'mp4_720p_url',
    'mp4_hd_mp4',
    'mp4_hd_url',
    'inch_5_5_mp4_hd',
    'inch_5_mp4_hd',
    'mp4_sd_mp4',
    'mp4_sd_url',
    'mp4_ld_mp4',
    'hevc_mp4_hd',
  ]) {
    final u = _normalizeMediaUrl(map[key]);
    if (u != null && u.startsWith('http')) return u;
  }
  for (final v in map.values) {
    final u = _normalizeMediaUrl(v);
    if (u != null && u.startsWith('http')) return u;
  }
  return null;
}

String? _pickFromPlaybackList(dynamic list) {
  if (list is! List) return null;
  String? fallback;
  for (final entry in list) {
    if (entry is! Map) continue;
    final playInfo = entry['play_info'];
    final u = _normalizeMediaUrl(
      playInfo is Map ? playInfo['url'] : entry['url'],
    );
    if (u == null || !u.startsWith('http')) continue;
    final meta = (entry['meta'] is Map) ? entry['meta'] as Map : const {};
    final quality = '${meta['quality_class'] ?? meta['label'] ?? ''}';
    if (quality.contains('720') || (!u.contains('.m3u8') && quality.contains('HD'))) {
      return u;
    }
    fallback ??= u;
    if (!u.contains('.m3u8') && fallback.contains('.m3u8')) {
      fallback = u;
    }
  }
  return fallback;
}

String? _videoUrl(dynamic pageInfo, {bool allowPageUrlFallback = true}) {
  if (pageInfo is! Map) return null;
  final media = pageInfo['media_info'];
  if (media is Map) {
    for (final key in const [
      'mp4_720p_mp4',
      'mp4_720p_url',
      'inch_5_5_mp4_hd',
      'inch_5_mp4_hd',
      'inch_4_mp4_hd',
      'mp4_hd_mp4',
      'mp4_hd_url',
      'mp4_sd_mp4',
      'mp4_sd_url',
      'mp4_ld_mp4',
      'stream_url_hd',
      'stream_url',
      'h264_mp4_720p',
      'h264_mp4_hd',
      'h265_mp4_hd',
      'h265_mp4_ld',
      'hevc_mp4_hd',
    ]) {
      final u = _normalizeMediaUrl(media[key]);
      if (u != null && u.startsWith('http')) return u;
    }
    final fromPlayback = _pickFromPlaybackList(media['playback_list']);
    if (fromPlayback != null) return fromPlayback;
    final fromMediaUrls = _pickFromUrlMap(media['urls']);
    if (fromMediaUrls != null) return fromMediaUrls;
  }
  final fromPageUrls = _pickFromUrlMap(pageInfo['urls']);
  if (fromPageUrls != null) return fromPageUrls;
  if (allowPageUrlFallback) {
    final fallback = _normalizeMediaUrl(pageInfo['page_url'] ?? pageInfo['url']);
    if (fallback != null) return fallback;
  }
  return null;
}

String? _topicTitle(dynamic value) {
  if (value is! List || value.isEmpty) return null;
  final first = value.first;
  if (first is Map) {
    final title = first['topic_title'];
    if (title is String && title.isNotEmpty) return title;
  }
  return null;
}

String formatCount(int value) {
  if (value < 10000) return '$value';
  final wan = value / 10000;
  if (wan < 10) return '${wan.toStringAsFixed(1).replaceAll('.0', '')}万';
  return '${wan.toStringAsFixed(0)}万';
}

final _months = {
  'Jan': 1, 'Feb': 2, 'Mar': 3, 'Apr': 4, 'May': 5, 'Jun': 6,
  'Jul': 7, 'Aug': 8, 'Sep': 9, 'Oct': 10, 'Nov': 11, 'Dec': 12,
};

/// Parses `Sun Nov 01 00:17:50 +0800 2026` or ISO-8601 dates to epoch milliseconds (`0` if invalid).
int parseWeiboTimeMs(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return 0;
  final parts = trimmed.split(_wsSplitRe);
  if (parts.length >= 6) {
    final month = _months[parts[1]];
    if (month != null) {
      final day = int.tryParse(parts[2]) ?? 1;
      final hms = parts[3].split(':');
      final year = int.tryParse(parts[5]) ?? DateTime.now().year;
      final tz = parts[4];
      final sign = tz.startsWith('-') ? -1 : 1;
      final offH = tz.length >= 3 ? (int.tryParse(tz.substring(1, 3)) ?? 8) : 8;
      final offM = tz.length >= 5 ? (int.tryParse(tz.substring(3, 5)) ?? 0) : 0;
      return DateTime.utc(
        year,
        month,
        day,
        hms.isNotEmpty ? (int.tryParse(hms[0]) ?? 0) : 0,
        hms.length > 1 ? (int.tryParse(hms[1]) ?? 0) : 0,
        hms.length > 2 ? (int.tryParse(hms[2]) ?? 0) : 0,
      )
          .subtract(Duration(hours: sign * offH, minutes: sign * offM))
          .millisecondsSinceEpoch;
    }
  }
  final parsedIso = DateTime.tryParse(trimmed);
  return parsedIso?.millisecondsSinceEpoch ?? 0;
}

/// Formats a precomputed epoch millisecond timestamp into Share-style relative time.
String formatWeiboTimeMs(int ms, String fallbackRaw, {DateTime? now}) {
  if (ms <= 0) return fallbackRaw;
  final local = DateTime.fromMillisecondsSinceEpoch(ms);
  final current = now ?? DateTime.now();
  final diff = current.difference(local);

  final today = DateTime(current.year, current.month, current.day);
  final that = DateTime(local.year, local.month, local.day);
  final dayDiff = today.difference(that).inDays;

  final hhmm = '${_two(local.hour)}:${_two(local.minute)}';
  if (dayDiff == 0 && !diff.isNegative) {
    if (diff.inHours >= 1) return '今天 $hhmm';
    if (diff.inMinutes > 1) return '${diff.inMinutes}分钟前';
    return '刚刚';
  }
  if (dayDiff == 1) return '昨天 $hhmm';
  if (local.year == current.year) {
    return '${_two(local.month)}月${_two(local.day)}日 $hhmm';
  }
  return '${local.year}-${_two(local.month)}-${_two(local.day)} $hhmm';
}

/// Parses `Sun Nov 01 00:17:50 +0800 2026` and renders exact Share-style time
/// (`刚刚` / `N分钟前` / `今天 HH:mm` / `昨天 HH:mm` / `MM月dd日 HH:mm` / `yyyy-MM-dd HH:mm`).
String formatWeiboTime(String raw, {DateTime? now}) =>
    formatWeiboTimeMs(parseWeiboTimeMs(raw), raw, now: now);

String _two(int v) => v.toString().padLeft(2, '0');
