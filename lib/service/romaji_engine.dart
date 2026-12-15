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
  Future<String?> convertText(String text) async {
    if (text.isEmpty) {
      return null;
    }
    try {
      final raw = await _kuroshiro.convert(
        text,
        to: ConvertTo.romaji,
        mode: ConvertMode.spaced,
      );
      final romaji = normalizeRomajiSpacing(raw);
      if (romaji.isEmpty || containsJapaneseScript(romaji)) {
        return null;
      }
      return romaji;
    } catch (_) {
      return null;
    }
  }
}
