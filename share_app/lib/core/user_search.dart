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

  /// Interleaves `/ajax/side/search` keywords + matched users (plus optional
  /// local SQLite followed-user hits) in original Share's layout:
  /// top 3 keywords -> matched users -> remaining keywords -> raw query fallback.
  static List<SearchSuggestion> fromUserSearchResult(
    UserSearchResult res, {
    String query = '',
    List<User> localMatches = const [],
  }) {
    final trimmedQuery = query.trim();
    final users = <User>[];
    final seenUserKeys = <String>{};
    for (final u in [...localMatches, ...res.mentionCandidates]) {
      final key = u.id.isNotEmpty
          ? 'id:${u.id}'
          : 'name:${u.displayName.toLowerCase()}';
      if ((u.id.isNotEmpty || u.displayName.isNotEmpty) &&
          seenUserKeys.add(key)) {
        users.add(u);
      }
      if (users.length >= 4) break;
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

  /// Merges locally cached followed users ahead of existing user rows without
  /// duplicating already-present users.
  static List<SearchSuggestion> mergeLocalUsers(
    List<SearchSuggestion> base,
    List<User> localMatches, {
    String query = '',
  }) {
    final out = List<SearchSuggestion>.from(base);
    if (localMatches.isNotEmpty) {
      final existingUserKeys = <String>{};
      var firstUserIdx = -1;
      for (var i = 0; i < out.length; i++) {
        final u = out[i].user;
        if (u != null) {
          if (firstUserIdx < 0) firstUserIdx = i;
          existingUserKeys.add(
            u.id.isNotEmpty ? 'id:${u.id}' : 'name:${u.displayName.toLowerCase()}',
          );
        }
      }
      final toInsert = <SearchSuggestion>[];
      for (final u in localMatches) {
        final key = u.id.isNotEmpty
            ? 'id:${u.id}'
            : 'name:${u.displayName.toLowerCase()}';
        if ((u.id.isNotEmpty || u.displayName.isNotEmpty) &&
            existingUserKeys.add(key)) {
          toInsert.add(SearchSuggestion.user(u));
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
