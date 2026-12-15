/// Response models for `/api/v1/romaji/*`.
library;

import '../service/romaji_key.dart';

/// One converted line: the romaji text and, for word-level lines, the per-token
/// words (with `null` where nothing could be allocated).
class RomajiLineResult {
  const RomajiLineResult({required this.text, this.words});

  final String text;
  final List<String?>? words;

  Map<String, Object?> toJson() => {
    'text': text,
    if (words != null) 'words': words,
  };

  static RomajiLineResult? fromJson(Object? raw) {
    if (raw is! Map<String, Object?>) {
      return null;
    }
    final text = raw['text'];
    if (text is! String) {
      return null;
    }
    final rawWords = raw['words'];
    final words = <String?>[];
    if (rawWords is List<Object?>) {
      for (final word in rawWords) {
        words.add(word is String ? word : null);
      }
    }
    return RomajiLineResult(
      text: text,
      words: rawWords is List<Object?> ? words : null,
    );
  }
}

/// A completed conversion. `lines` is aligned with the request: an
/// untranslatable line is `null`, never an empty object.
class RomajiConversionResult {
  const RomajiConversionResult({
    required this.cacheKey,
    required this.lines,
    required this.failures,
    required this.hit,
    required this.stored,
    required this.elapsedMs,
  });

  final String cacheKey;
  final List<RomajiLineResult?> lines;
  final int failures;
  final bool hit;
  final bool stored;
  final int elapsedMs;

  /// What goes into the cache table: the durable part only.
  Map<String, Object?> toPayload() => {
    'lines': [for (final line in lines) line?.toJson()],
    'failures': failures,
  };

  /// The wire body of a successful conversion or a cache hit.
  Map<String, Object?> toJson({required String dictionaryHash}) => {
    'cacheKey': cacheKey,
    'engine': {
      'name': romajiEngineName,
      'algorithmVersion': romajiAlgorithmVersion,
      'dictionaryHash': dictionaryHash,
    },
    'lines': [for (final line in lines) line?.toJson()],
    'cache': {'hit': hit, 'stored': stored},
    'elapsedMs': elapsedMs,
    'failures': failures,
  };

  static RomajiConversionResult? fromPayload({
    required String cacheKey,
    required Object? payload,
    required int elapsedMs,
  }) {
    if (payload is! Map<String, Object?>) {
      return null;
    }
    final rawLines = payload['lines'];
    if (rawLines is! List<Object?>) {
      return null;
    }
    final failures = payload['failures'];
    return RomajiConversionResult(
      cacheKey: cacheKey,
      lines: [for (final line in rawLines) RomajiLineResult.fromJson(line)],
      failures: failures is int ? failures : 0,
      hit: true,
      stored: true,
      elapsedMs: elapsedMs,
    );
  }
}
