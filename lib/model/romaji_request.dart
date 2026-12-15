/// Request models for `/api/v1/romaji/*`, parsed with the service limits.
library;

import '../model/api_error.dart';
import '../service/romaji_key.dart';

/// Request limits. The console applies the same numbers before it sends.
const int romajiMaxLines = 300;
const int romajiMaxLineChars = 1000;
const int romajiMaxTextChars = 20000;

/// Tokens are converted one by one, so their count is a CPU cost of its own.
const int romajiMaxTokens = 8000;
const int romajiMaxBatchItems = 8;
const int romajiMaxBodyBytes = 1024 * 1024;

/// One lyric line with an optional word-level token list.
class RomajiLineInput {
  const RomajiLineInput({required this.text, this.tokens});

  final String text;
  final List<String>? tokens;
}

/// `options` of a conversion request.
class RomajiConvertOptions {
  const RomajiConvertOptions({
    this.includeWords = false,
    this.store = true,
    this.algorithmVersion,
  });

  final bool includeWords;

  /// `false` bypasses the cache entirely: no read, no write.
  final bool store;

  final int? algorithmVersion;

  static RomajiConvertOptions fromJson(Map<String, Object?> json) =>
      _parseOptions(json);
}

/// A single-song conversion request.
class RomajiConvertRequest {
  const RomajiConvertRequest({
    this.cacheKey,
    required this.songId,
    required this.songInfo,
    required this.preferJapanese,
    required this.lines,
    required this.options,
  });

  final String? cacheKey;
  final String songId;
  final String songInfo;
  final bool preferJapanese;
  final List<RomajiLineInput> lines;
  final RomajiConvertOptions options;

  List<String> get lineTexts => [for (final line in lines) line.text];

  List<List<String>> get tokenTexts => [
    for (final line in lines) line.tokens ?? const <String>[],
  ];

  /// The key the client would have computed for these lyrics.
  String deriveCacheKey() => romajiExpectedCacheKey(
    songId: songId,
    songInfo: songInfo,
    preferJapanese: preferJapanese,
    lineTexts: lineTexts,
    tokenTexts: tokenTexts,
  );

  static RomajiConvertRequest fromJson(Map<String, Object?> json) {
    final lines = _parseLines(json['lines']);
    final tokens = json['tokens'];
    if (tokens != null) {
      throw _invalid('`tokens` is only accepted on batch items');
    }
    return RomajiConvertRequest(
      cacheKey: _optionalCacheKey(json),
      songId: _optionalString(json, 'songId') ?? '',
      songInfo: _optionalString(json, 'songInfo') ?? '',
      preferJapanese: _optionalBool(json, 'preferJapanese') ?? false,
      lines: lines,
      options: _parseOptions(json['options']),
    );
  }
}

/// One item of a batch or prefetch request: the same fields as a single
/// request, plus `tokens` as a list of per-line token lists.
class RomajiBatchItem {
  RomajiBatchItem({
    this.cacheKey,
    required this.songId,
    required this.songInfo,
    required this.preferJapanese,
    required this.lines,
  });

  final String? cacheKey;
  final String songId;
  final String songInfo;
  final bool preferJapanese;
  final List<RomajiLineInput> lines;

  RomajiConvertRequest toRequest(RomajiConvertOptions options) =>
      RomajiConvertRequest(
        cacheKey: cacheKey,
        songId: songId,
        songInfo: songInfo,
        preferJapanese: preferJapanese,
        lines: lines,
        options: options,
      );

  static RomajiBatchItem fromJson(Map<String, Object?> json) {
    final rawLines = json['lines'];
    if (rawLines == null) {
      throw _invalid('`lines` is required');
    }
    if (rawLines is! List<Object?>) {
      throw _invalid('`lines` must be a list');
    }
    _checkLineCount(rawLines.length);
    final tokens = json['tokens'];
    List<List<String>> tokenLists;
    if (tokens == null) {
      tokenLists = const [];
    } else if (tokens is! List<Object?>) {
      throw _invalid('`tokens` must be a list of lists');
    } else {
      tokenLists = [
        for (final tokens in tokens)
          tokens is List<Object?>
              ? _strings(tokens, '`tokens`')
              : throw _invalid('`tokens` must be a list of lists'),
      ];
    }
    final parsed = <RomajiLineInput>[];
    for (var i = 0; i < rawLines.length; i++) {
      final line = _parseLine(rawLines[i]);
      final tokens = i < tokenLists.length ? tokenLists[i] : null;
      parsed.add(
        RomajiLineInput(
          text: line.text,
          tokens: tokens == null || tokens.isEmpty ? line.tokens : tokens,
        ),
      );
    }
    _checkSongLimits(parsed);
    return RomajiBatchItem(
      cacheKey: _optionalCacheKey(json),
      songId: _optionalString(json, 'songId') ?? '',
      songInfo: _optionalString(json, 'songInfo') ?? '',
      preferJapanese: _optionalBool(json, 'preferJapanese') ?? false,
      lines: parsed,
    );
  }
}

/// A batch of up to [romajiMaxBatchItems] songs.
class RomajiBatchRequest {
  const RomajiBatchRequest({required this.items});

  final List<RomajiBatchItem> items;

  static RomajiBatchRequest fromJson(Map<String, Object?> json) {
    final raw = json['items'];
    if (raw == null) {
      throw _invalid('`items` is required');
    }
    if (raw is! List<Object?>) {
      throw _invalid('`items` must be a list');
    }
    if (raw.length > romajiMaxBatchItems) {
      throw ApiError(
        status: 413,
        code: 'too_many_items',
        message: 'at most $romajiMaxBatchItems songs per batch',
      );
    }
    final items = <RomajiBatchItem>[];
    for (final item in raw) {
      if (item is! Map<String, Object?>) {
        throw _invalid('each batch item must be an object');
      }
      items.add(RomajiBatchItem.fromJson(item));
    }
    return RomajiBatchRequest(items: items);
  }
}

RomajiConvertOptions _parseOptions(Object? raw) {
  if (raw == null) {
    return const RomajiConvertOptions();
  }
  if (raw is! Map<String, Object?>) {
    throw _invalid('`options` must be an object');
  }
  final algorithmVersion = raw['algorithmVersion'];
  if (algorithmVersion != null && algorithmVersion is! int) {
    throw _invalid('`options.algorithmVersion` must be an integer');
  }
  return RomajiConvertOptions(
    includeWords: _optionalBool(raw, 'includeWords') ?? false,
    store: _optionalBool(raw, 'store') ?? true,
    algorithmVersion: algorithmVersion as int?,
  );
}

List<RomajiLineInput> _parseLines(Object? raw) {
  if (raw == null) {
    throw _invalid('`lines` is required');
  }
  if (raw is! List<Object?>) {
    throw _invalid('`lines` must be a list');
  }
  _checkLineCount(raw.length);
  final lines = <RomajiLineInput>[];
  for (final item in raw) {
    lines.add(_parseLine(item));
  }
  _checkSongLimits(lines);
  return lines;
}

RomajiLineInput _parseLine(Object? raw) {
  if (raw is! Map<String, Object?>) {
    throw _invalid('each line must be an object');
  }
  final text = raw['text'];
  if (text is! String) {
    throw _invalid('each line needs a string `text`');
  }
  final rawTokens = raw['tokens'];
  List<String>? tokens;
  if (rawTokens != null) {
    if (rawTokens is! List<Object?>) {
      throw _invalid('`tokens` must be a list of strings');
    }
    tokens = _strings(rawTokens, '`tokens`');
    if (tokens.isEmpty) {
      tokens = null;
    }
  }
  return RomajiLineInput(text: text, tokens: tokens);
}

/// Rejects a song with more lines than the cap, before any line is parsed.
void _checkLineCount(int count) {
  if (count > romajiMaxLines) {
    throw ApiError(
      status: 422,
      code: 'too_many_items',
      message: 'at most $romajiMaxLines lines per song (got $count)',
    );
  }
}

/// Validates per-line and total limits for one song.
void _checkSongLimits(List<RomajiLineInput> lines) {
  var total = 0;
  for (var index = 0; index < lines.length; index++) {
    final length = lines[index].text.runes.length;
    if (length > romajiMaxLineChars) {
      throw ApiError(
        status: 422,
        code: 'too_many_items',
        message:
            'line ${index + 1} exceeds $romajiMaxLineChars characters '
            '(got $length)',
      );
    }
    total += length;
  }
  final tokens = lines.fold<int>(
    0,
    (sum, line) => sum + (line.tokens?.length ?? 0),
  );
  if (tokens > romajiMaxTokens) {
    throw ApiError(
      status: 422,
      code: 'too_many_items',
      message: 'at most $romajiMaxTokens tokens per song (got $tokens)',
    );
  }
  if (total > romajiMaxTextChars) {
    throw ApiError(
      status: 422,
      code: 'too_many_items',
      message: 'text exceeds $romajiMaxTextChars characters (got $total)',
    );
  }
}

List<String> _strings(List<Object?> raw, String field) {
  final result = <String>[];
  for (final item in raw) {
    if (item is! String) {
      throw _invalid('$field must contain strings');
    }
    result.add(item);
  }
  return result;
}

String? _optionalString(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value == null) {
    return null;
  }
  if (value is! String) {
    throw _invalid('`$key` must be a string');
  }
  return value;
}

String? _optionalCacheKey(Map<String, Object?> json) {
  final value = _optionalString(json, 'cacheKey');
  if (value == null) {
    return null;
  }
  if (!isRomajiCacheKey(value)) {
    throw _invalid('`cacheKey` must be a 32-character md5 hex string');
  }
  return value;
}

bool? _optionalBool(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value == null) {
    return null;
  }
  if (value is! bool) {
    throw _invalid('`$key` must be a boolean');
  }
  return value;
}

ApiError _invalid(String message) =>
    ApiError(status: 400, code: 'invalid_request', message: message);
