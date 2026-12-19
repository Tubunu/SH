import 'models.dart';
import 'settings.dart';

/// 关键词屏蔽 (original key `black_content`).
///
/// The APK drops statuses whose body matches a stored keyword before they reach
/// the adapter. This build does the same at the point where a page of data is
/// accepted, so the filter covers 时间线 / 搜索 / 评论 alike.
final RegExp _htmlTagRe = RegExp(r'<[^>]*>');

String _plainText(String html) => html.replaceAll(_htmlTagRe, ' ');

RegExp? _cachedKwPattern;
String _cachedKwKey = '';

RegExp? _compileKeywords(List<String> loweredKeywords) {
  if (loweredKeywords.isEmpty) return null;
  final key = loweredKeywords.map((k) => '${k.length}:$k').join(',');
  if (key == _cachedKwKey) return _cachedKwPattern;
  final parts = <String>[];
  for (final k in loweredKeywords) {
    if (k.isNotEmpty) parts.add(RegExp.escape(k));
  }
  _cachedKwKey = key;
  _cachedKwPattern =
      parts.isEmpty ? null : RegExp(parts.join('|'), caseSensitive: false);
  return _cachedKwPattern;
}

bool matchesKeyword(String text, List<String> loweredKeywords) {
  if (loweredKeywords.isEmpty || text.isEmpty) return false;
  final re = _compileKeywords(loweredKeywords);
  return re != null && re.hasMatch(text);
}

bool _statusMatchesKeyword(Status status, RegExp kwRe) {
  if (status.textRaw.isNotEmpty && kwRe.hasMatch(status.textRaw)) {
    return true;
  }
  if (status.textHtml.isNotEmpty && status.textHtml != status.textRaw) {
    return kwRe.hasMatch(_plainText(status.textHtml));
  }
  return false;
}

/// 卡片菜单「屏蔽」写入的三张名单：
///  * `block_keywords` 关键词
///  * `muted_uids`     博主
///  * `muted_sources`  来源小尾巴
List<String> mutedUids(AppSettings settings) => _stringList(settings, 'muted_uids');
List<String> mutedSources(AppSettings settings) => _stringList(settings, 'muted_sources');

List<String> _stringList(AppSettings settings, String key) {
  final v = settings.prefs[key];
  if (v is List<String>) return v;
  if (v is List) return v.whereType<String>().toList();
  return const [];
}

/// 关键词 + 博主 + 来源 三段过滤，时间线统一走这里。
List<Status> applyStatusFilters(List<Status> source, AppSettings settings) {
  final rawKeywords = settings.hiddenKeywords;
  final uids = mutedUids(settings).toSet();
  final sources = mutedSources(settings).toSet();
  if (rawKeywords.isEmpty && uids.isEmpty && sources.isEmpty) return source;

  final kwRe = rawKeywords.isEmpty
      ? null
      : _compileKeywords(rawKeywords.map((w) => w.toLowerCase()).toList());

  bool drop(Status status) {
    final uid = status.user?.id ?? '';
    if (uids.isNotEmpty && uids.contains(uid)) return true;
    if (sources.isNotEmpty && sources.contains(status.source)) return true;
    if (kwRe != null && _statusMatchesKeyword(status, kwRe)) return true;
    final original = status.retweeted;
    if (original != null) {
      if (uids.isNotEmpty && uids.contains(original.user?.id ?? '')) return true;
      if (kwRe != null && _statusMatchesKeyword(original, kwRe)) return true;
    }
    return false;
  }

  return source.where((s) => !drop(s)).toList();
}

/// Keeps 微博 whose body *and* retweeted body avoid every keyword.
List<Status> hideStatusesByKeyword(List<Status> source, List<String> keywords) {
  if (keywords.isEmpty) return source;
  final kwRe = _compileKeywords(keywords.map((w) => w.toLowerCase()).toList());
  if (kwRe == null) return source;
  return source.where((status) {
    if (_statusMatchesKeyword(status, kwRe)) return false;
    final original = status.retweeted;
    if (original != null && _statusMatchesKeyword(original, kwRe)) {
      return false;
    }
    return true;
  }).toList();
}

List<Comment> hideCommentsByKeyword(List<Comment> source, List<String> keywords) {
  if (keywords.isEmpty) return source;
  final kwRe = _compileKeywords(keywords.map((w) => w.toLowerCase()).toList());
  if (kwRe == null) return source;
  return source
      .where((comment) => !kwRe.hasMatch(_plainText(comment.textHtml)))
      .toList();
}
