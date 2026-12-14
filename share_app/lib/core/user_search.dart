import 'dart:convert';

import 'models.dart';

/// 用户 / 话题联想结果 —— `/ajax/side/search?q=`。
///
/// 实测返回：`user`（精确匹配 1 条）、`users`（完整用户对象）、
/// `hotquery`（约 49 条联想词）、`query_relates`、`real_hot`、`history`。
/// 访客身份就能用，因此「用户搜索」和发布页的 `@` 联想都不需要登录。
class UserSearchResult {
  /// 精确命中（服务端只给 1 条）。
  final User? exact;

  /// 模糊匹配的候选用户。
  final List<User> users;

  /// 联想词（热搜/话题），用于 `#` 联想和搜索建议。
  final List<String> suggestions;

  const UserSearchResult({
    this.exact,
    this.users = const [],
    this.suggestions = const [],
  });

  static const empty = UserSearchResult();

  bool get isEmpty => users.isEmpty && exact == null && suggestions.isEmpty;

  /// @ 联想用：精确命中优先，其次候选列表，按 uid 去重。
  List<User> get mentionCandidates {
    final seen = <String>{};
    final list = <User>[];
    for (final user in [?exact, ...users]) {
      if (seen.add(user.id)) list.add(user);
    }
    return list;
  }

  static UserSearchResult parse(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return empty;

    final data = decoded['data'];
    if (data is! Map) return empty;

    final users = <User>[];
    for (final item in (data['users'] is List ? data['users'] as List : const [])) {
      if (item is Map<String, dynamic>) {
        users.add(User.fromJson(item));
      } else if (item is Map) {
        users.add(User.fromJson(Map<String, dynamic>.from(item)));
      }
    }

    User? exact;
    final single = data['user'];
    if (single is List && single.isNotEmpty) {
      final first = single.first;
      exact = first is Map<String, dynamic>
          ? User.fromJson(first)
          : (first is Map ? User.fromJson(Map<String, dynamic>.from(first)) : null);
    }

    final suggestions = <String>[];
    for (final item in (data['hotquery'] is List ? data['hotquery'] as List : const [])) {
      if (item is Map) {
        final word = '${item['suggestion'] ?? ''}';
        if (word.isNotEmpty) suggestions.add(word);
      }
    }

    return UserSearchResult(exact: exact, users: users, suggestions: suggestions);
  }
}

enum SearchSuggestionKind { keyword, user }

/// Live autocomplete suggestion item for `SearchPage` matching original Share's
/// `page/get_search_suggest` (`C5605oo00Oo0O`) + Web `/ajax/side/search` fallback.
class SearchSuggestion {
  final SearchSuggestionKind kind;
  final String keyword;
  final User? user;
  final String? scheme;

  const SearchSuggestion.keyword(this.keyword, {this.scheme})
      : kind = SearchSuggestionKind.keyword,
        user = null;

  const SearchSuggestion.user(User this.user, {this.scheme})
      : kind = SearchSuggestionKind.user,
        keyword = '';

  /// Parses mobile `/2/page/get_search_suggest` responses (`[meta, [items...]]`
  /// or `{cards: [...]}` / `{data: [...]}`).
  static List<SearchSuggestion> parseMobileSuggestPayload(String raw) {
    if (raw.trim().isEmpty) return const [];
    dynamic decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      return const [];
    }

    List<dynamic> rawItems = const [];
    if (decoded is List) {
      if (decoded.length >= 2 && decoded[1] is List) {
        rawItems = decoded[1] as List;
      } else {
        final nestedList = decoded.whereType<List>().firstOrNull;
        rawItems = nestedList ?? decoded;
      }
    } else if (decoded is Map) {
      final map = Map<String, dynamic>.from(decoded);
      if (map['cards'] is List) {
        rawItems = map['cards'] as List;
      } else if (map['data'] is List) {
        rawItems = map['data'] as List;
      } else if (map['data'] is Map && (map['data'] as Map)['cards'] is List) {
        rawItems = (map['data'] as Map)['cards'] as List;
      } else if (map['items'] is List) {
        rawItems = map['items'] as List;
      }
    }

    final results = <SearchSuggestion>[];
    final seenKeywords = <String>{};
    final seenUserKeys = <String>{};

    void consumeEntry(dynamic rawEntry) {
      final entry = jsonMap(rawEntry);
      if (entry == null) return;
      if (entry['card_group'] is List) {
        for (final sub in (entry['card_group'] as List)) {
          consumeEntry(sub);
        }
        return;
      }
      final card = jsonMap(entry['card']);
      final userMap = jsonMap(card?['user']) ?? jsonMap(entry['user']);
      final scheme =
          jsonNullableStr(card?['scheme']) ?? jsonNullableStr(entry['scheme']);
      if (userMap != null) {
        final user = User.fromJson(userMap);
        final key = user.id.isNotEmpty
            ? 'id:${user.id}'
            : 'name:${user.displayName.toLowerCase()}';
        if ((user.id.isNotEmpty || user.displayName.isNotEmpty) &&
            seenUserKeys.add(key)) {
          results.add(SearchSuggestion.user(user, scheme: scheme));
        }
        return;
      }
      final cardDesc = jsonStr(card?['desc']).trim();
      final desc =
          cardDesc.isNotEmpty ? cardDesc : jsonStr(entry['desc']).trim();
      if (desc.isNotEmpty && seenKeywords.add(desc.toLowerCase())) {
        results.add(SearchSuggestion.keyword(desc, scheme: scheme));
      }
    }

    for (final item in rawItems) {
      consumeEntry(item);
    }
    return results;
  }

  static String _userKey(User u) =>
      u.id.isNotEmpty ? 'id:${u.id}' : 'name:${u.displayName.toLowerCase()}';

  static User _mergeUserDetails(User local, User remote) {
    final remark = (local.remark != null && local.remark!.isNotEmpty)
        ? local.remark
        : remote.remark;
    return User(
      id: local.id.isNotEmpty ? local.id : remote.id,
      name: local.name.isNotEmpty ? local.name : remote.name,
      avatar: local.avatar.isNotEmpty ? local.avatar : remote.avatar,
      remark: remark,
      verified: local.verified || remote.verified,
      verifiedType:
          local.verifiedType >= 0 ? local.verifiedType : remote.verifiedType,
      verifiedReason: local.verifiedReason.isNotEmpty
          ? local.verifiedReason
          : remote.verifiedReason,
      description: local.description.isNotEmpty
          ? local.description
          : remote.description,
      followers: local.followers > 0 ? local.followers : remote.followers,
      friends: local.friends > 0 ? local.friends : remote.friends,
      statuses: local.statuses > 0 ? local.statuses : remote.statuses,
      following: local.following || remote.following,
      gender: local.gender.isNotEmpty ? local.gender : remote.gender,
      location: local.location.isNotEmpty ? local.location : remote.location,
      cover: local.cover.isNotEmpty ? local.cover : remote.cover,
    );
  }

  /// Interleaves `/ajax/side/search` keywords + matched users (plus optional
  /// local followed-user hits) in original Share's layout:
  /// top 3 keywords -> matched users -> remaining keywords -> raw query fallback.
  static List<SearchSuggestion> fromUserSearchResult(
    UserSearchResult res, {
    String query = '',
    List<User> localMatches = const [],
  }) {
    final trimmedQuery = query.trim();
    final remoteByKey = <String, User>{};
    for (final u in res.mentionCandidates) {
      if (u.id.isEmpty && u.displayName.isEmpty) continue;
      remoteByKey.putIfAbsent(_userKey(u), () => u);
    }

    final users = <User>[];
    final seenUserKeys = <String>{};
    for (final rawLocal in localMatches) {
      if (rawLocal.id.isEmpty && rawLocal.displayName.isEmpty) continue;
      final key = _userKey(rawLocal);
      if (!seenUserKeys.add(key)) continue;
      final remote = remoteByKey[key];
      users.add(remote == null ? rawLocal : _mergeUserDetails(rawLocal, remote));
      if (users.length >= 5) break;
    }
    if (users.length < 5) {
      for (final u in res.mentionCandidates) {
        if (u.id.isEmpty && u.displayName.isEmpty) continue;
        final key = _userKey(u);
        if (seenUserKeys.add(key)) {
          users.add(u);
        }
        if (users.length >= 5) break;
      }
    }

    final keywords = <String>[];
    final seenKeywords = <String>{};
    for (final rawWord in res.suggestions) {
      final word = rawWord.trim();
      if (word.isEmpty) continue;
      if (seenKeywords.add(word.toLowerCase())) {
        keywords.add(word);
      }
      if (keywords.length >= 12) break;
    }

    final out = <SearchSuggestion>[];
    final headCount = keywords.length < 3 ? keywords.length : 3;
    for (var i = 0; i < headCount; i++) {
      out.add(SearchSuggestion.keyword(keywords[i]));
    }
    for (final u in users) {
      out.add(SearchSuggestion.user(u));
    }
    for (var i = headCount; i < keywords.length; i++) {
      out.add(SearchSuggestion.keyword(keywords[i]));
    }
    if (trimmedQuery.isNotEmpty &&
        seenKeywords.add(trimmedQuery.toLowerCase())) {
      out.add(SearchSuggestion.keyword(trimmedQuery));
    }
    return out;
  }

  /// Merges locally cached followed users ahead of existing user rows,
  /// deduplicating and enriching any matching remote user entry.
  static List<SearchSuggestion> mergeLocalUsers(
    List<SearchSuggestion> base,
    List<User> localMatches, {
    String query = '',
  }) {
    final out = List<SearchSuggestion>.from(base);
    if (localMatches.isNotEmpty) {
      final localKeys = <String>{};
      for (final u in localMatches) {
        if (u.id.isNotEmpty || u.displayName.isNotEmpty) {
          localKeys.add(_userKey(u));
        }
      }

      final remoteDetailsByKey = <String, User>{};
      var firstUserIdx = -1;
      for (var i = out.length - 1; i >= 0; i--) {
        final u = out[i].user;
        if (u == null) continue;
        firstUserIdx = i;
        final key = _userKey(u);
        if (localKeys.contains(key)) {
          remoteDetailsByKey.putIfAbsent(key, () => u);
          out.removeAt(i);
        }
      }
      if (firstUserIdx > out.length) {
        firstUserIdx = out.length;
      }

      final insertedKeys = <String>{};
      final toInsert = <SearchSuggestion>[];
      for (final u in localMatches) {
        if (u.id.isEmpty && u.displayName.isEmpty) continue;
        final key = _userKey(u);
        if (insertedKeys.add(key)) {
          final remote = remoteDetailsByKey[key];
          toInsert.add(
            SearchSuggestion.user(
              remote == null ? u : _mergeUserDetails(u, remote),
            ),
          );
        }
      }
      if (toInsert.isNotEmpty) {
        final insertAt = firstUserIdx >= 0
            ? firstUserIdx
            : (out.length < 3 ? out.length : 3);
        out.insertAll(insertAt, toInsert);
      }
    }
    final trimmedQuery = query.trim();
    if (trimmedQuery.isNotEmpty &&
        !out.any(
          (item) =>
              item.kind == SearchSuggestionKind.keyword &&
              item.keyword.toLowerCase() == trimmedQuery.toLowerCase(),
        )) {
      out.add(SearchSuggestion.keyword(trimmedQuery));
    }
    return out;
  }
}
