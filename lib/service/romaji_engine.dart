/// The conversion engine: one warm Kuroshiro instance and the conversion
/// algorithm on top of it. This class is used inside a worker isolate; it is not shared
/// between isolates.
library;

import 'package:kuroshiro/kuroshiro.dart';

import '../model/romaji_request.dart';
import '../model/romaji_result.dart';
import 'romaji_rules.dart';

/// The outcome of converting one song: aligned lines plus the number of
/// Japanese lines that could not be converted.
class EngineConversion {
  const EngineConversion({required this.lines, required this.failures});

  final List<RomajiLineResult?> lines;
  final int failures;
}

/// A ready engine. Building it loads the dictionary (seconds, hundreds of MB),
/// so the service builds exactly one per worker at startup.
class RomajiEngine {
  RomajiEngine._(this._kuroshiro);

  final Kuroshiro _kuroshiro;

  static Future<RomajiEngine> create() async {
    final kuroshiro = await Kuroshiro().init();
    return RomajiEngine._(kuroshiro);
  }

  /// Warms up the tokenizer with a fixed sentence; a failure here means the
  /// engine is not usable and must not answer `/health` as ready.
  Future<void> warmUp() async {
    await convertText('今日はいい天気ですね');
  }

  /// Converts every line of one song, preserving alignment.
  ///
  /// A line that cannot be converted becomes `null`; the caller counts it as a
  /// failure. A line that is not Japanese is `null` without being a failure.
  Future<EngineConversion> convertLines({
    required List<RomajiLineInput> lines,
    required bool preferJapanese,
    required bool includeWords,
  }) async {
    final songIsJapanese = detectSongIsJapanese(
      preferJapanese: preferJapanese,
      lineTexts: [for (final line in lines) line.text],
    );
    final results = <RomajiLineResult?>[];
    var failures = 0;
    for (final line in lines) {
      if (!shouldRomanise(line.text, songIsJapanese: songIsJapanese)) {
        results.add(null);
        continue;
      }
      final result = await convertLine(
        line,
        songIsJapanese: songIsJapanese,
        includeWords: includeWords,
      );
      if (result == null) {
        failures++;
      }
      results.add(result);
    }
    return EngineConversion(lines: results, failures: failures);
  }

  /// Convert one line: clean, convert, reject mixed output, retry per
  /// whitespace part.
  Future<RomajiLineResult?> convertLine(
    RomajiLineInput line, {
    required bool songIsJapanese,
    required bool includeWords,
  }) async {
    final prefix = lrcPrefixOf(line.text);
    final text = normalizeAnnotatedReading(
      sanitizeRomajiText(line.text.substring(prefix.length)),
    );
    if (text.isEmpty) {
      return null;
    }
    var romaji = await convertText(text);
    if (romaji == null) {
      final parts = text
          .split(RegExp(r'\s+'))
          .where((part) => part.isNotEmpty)
          .toList();
      if (parts.length < 2) {
        return null;
      }
      final converted = <String>[];
      for (final part in parts) {
        final piece = await convertText(part);
        if (piece == null) {
          return null;
        }
        converted.add(piece);
      }
      romaji = normalizeRomajiSpacing(converted.join(' '));
      if (romaji.isEmpty) {
        return null;
      }
    }
    final tokens = line.tokens;
    List<String?>? words;
    if (includeWords && tokens != null && tokens.length > 1) {
      words = await convertWords(
        romaji,
        tokens,
        songIsJapanese: songIsJapanese,
      );
    }
    return RomajiLineResult(text: '$prefix$romaji', words: words);
  }

  /// Convert each token on its own, falling back to slicing the line romaji.
  Future<List<String?>> convertWords(
    String lineRomaji,
    List<String> tokens, {
    required bool songIsJapanese,
  }) async {
    final own = <String?>[];
    for (final token in tokens) {
      final text = normalizeAnnotatedReading(sanitizeRomajiText(token));
      if (text.isEmpty || !shouldRomanise(token, songIsJapanese: songIsJapanese)) {
        own.add(null);
        continue;
      }
      own.add(await convertText(text));
    }
    return mergeRomajiWords(
      own,
      distributeRomajiAcrossTokens(lineRomaji, tokens),
    );
  }

  /// One Kuroshiro conversion; `null` when the output is empty or still
  /// contains Japanese script (never publish half-converted output).
  ///
  /// The tokenizer never returns when a sentence separator sits at the very
  /// start or the very end of the string: it spins at 100 % CPU and grows the
  /// heap until the host dies. Sentence separators that Kuroshiro drops from
  /// its output anyway are therefore split off first, and each sentence is
  /// converted on its own. A separator in the middle of a string is already
  /// handled by the tokenizer, so a line without boundary separators keeps a
  /// single call and an unchanged result.
  Future<String?> convertText(String text) async {
    if (text.isEmpty) {
      return null;
    }
    final sentences = _splitOnSentenceSeparators(text);
    if (sentences.isEmpty) {
      return null;
    }
    final converted = <String>[];
    for (final sentence in sentences) {
      final piece = await _convertTextOnce(sentence);
      if (piece == null) {
        return null;
      }
      if (piece.isNotEmpty) {
        converted.add(piece);
      }
    }
    final romaji = normalizeRomajiSpacing(converted.join(' '));
    if (romaji.isEmpty || containsJapaneseScript(romaji)) {
      return null;
    }
    return romaji;
  }

  Future<String?> _convertTextOnce(String text) async {
    try {
      final raw = await _kuroshiro.convert(
        text,
        to: ConvertTo.romaji,
        mode: ConvertMode.spaced,
      );
      return normalizeRomajiSpacing(raw);
    } catch (_) {
      return null;
    }
  }
}

/// Splits [text] on the sentence separators Kuroshiro cannot see at a string
/// boundary. Empty pieces are dropped, so `あ、` and `、あ` both become `あ`.
List<String> _splitOnSentenceSeparators(String text) => [
  for (final piece in text.split(_sentenceSeparator))
    if (piece.trim().isNotEmpty) piece,
];

final RegExp _sentenceSeparator = RegExp('[\u3001\u3002]');
