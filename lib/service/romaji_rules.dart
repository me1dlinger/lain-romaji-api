/// The client-side rules, copied verbatim in behaviour.
///
/// The App computes romanization locally today; this service replaces that
/// computation, so every judgement here is copied from the App's existing
/// implementation and must not be "improved". A single different decision
/// would make the App's cached readings and the service's answers disagree
/// for the same song.
library;

/// Hiragana and katakana.
final RegExp _kanaPattern = RegExp(r'[\u3040-\u30ff\u31f0-\u31ff]');

/// CJK unified ideographs.
final RegExp _cjkPattern = RegExp(r'[㐀-鿿]');

/// A single kana or ideograph, used for weights and mixed-output detection.
final RegExp _japaneseCharPattern = RegExp(
  r'[\u3040-\u30ff\u31f0-\u31ff㐀-鿿々]',
);

/// Credit lines ("作詞 : …", "Composed by …") are metadata, not lyrics.
final RegExp _creditPattern = RegExp(
  r'^(作词|作詞|作曲|编曲|編曲|制作|製作|混音|母带|母帶|翻译|翻譯|演唱|和声|和聲|录音|錄音|'
  r'lyrics?|composed|arranged|produced|mixed|mastered|translated)(\s+by)?\s*[:：]',
  caseSensitive: false,
);

/// Placeholder lines that carry no lyrics at all.
final RegExp _placeholderPattern = RegExp(
  r'^(纯音乐|純音樂|暂无歌词|暫無歌詞|无歌词|無歌詞|instrumental|no lyrics|//|'
  r'[\s\*＊・.。…\-—_=~]+)$',
  caseSensitive: false,
);

/// Invisible characters that make Kuroshiro throw or echo the input back:
/// control characters, zero-width marks, bidi controls, NBSP, the ideographic
/// space and the BOM.
final RegExp _invisiblePattern = RegExp(
  r'[\u0000-\u001F\u007F-\u009F\u00A0\u200B-\u200F\u2028\u2029\u202A-\u202E'
  r'\u2060\u3000\uFEFF]',
);

/// Inline reading annotations: `運命(さだめ)`, `溶(な)くなる`.
final RegExp _annotatedReadingPattern = RegExp(
  r'([㐀-鿿々]+)[（(]([぀-ヿー]+)[）)]',
);

/// A leading LRC timestamp tag, e.g. `[00:01.00]` or `[1:02:03.456]`.
final RegExp _lrcTagPattern = RegExp(r'\[\d{1,3}:\d{1,2}(?:[.:]\d{1,3})?\]');

/// The timestamp prefix of a karaoke line, including the spaces that follow
/// it; empty when the line carries no timestamp.
String lrcPrefixOf(String text) {
  var index = 0;
  while (true) {
    final match = _lrcTagPattern.matchAsPrefix(text, index);
    if (match == null) {
      break;
    }
    index = match.end;
  }
  while (index < text.length && (text[index] == ' ' || text[index] == '\t')) {
    index++;
  }
  return text.substring(0, index);
}

/// [text] without its timestamp prefix — what the converter must judge.
String withoutLrcPrefix(String text) => text.substring(lrcPrefixOf(text).length);

/// True when [text] contains hiragana or katakana.
bool hasJapaneseKana(String text) => _kanaPattern.hasMatch(text);

/// True when [text] contains CJK ideographs.
bool hasCjkIdeographs(String text) => _cjkPattern.hasMatch(text);

/// True when [text] still contains kana or ideographs — the signal that a
/// conversion result must not be published (it would mix Japanese and romaji).
bool containsJapaneseScript(String text) => _japaneseCharPattern.hasMatch(text);

/// True when [text] is a lyric line: non-empty after trimming, and neither a
/// credit line nor an instrumental/empty placeholder.
bool isLyricContentLine(String text) {
  final trimmed = withoutLrcPrefix(text).trim();
  if (trimmed.isEmpty) {
    return false;
  }
  return !_creditPattern.hasMatch(trimmed) &&
      !_placeholderPattern.hasMatch(trimmed);
}

/// Whether one line is romanized.
///
/// A line qualifies when it is lyric content and either contains kana itself,
/// or belongs to a Japanese song and contains ideographs (a kanji-only line
/// inside an otherwise kana-rich song still gets a reading).
bool shouldRomanise(String raw, {required bool songIsJapanese}) {
  if (!isLyricContentLine(raw)) {
    return false;
  }
  return hasJapaneseKana(raw) ||
      (songIsJapanese && hasCjkIdeographs(raw));
}

/// Whether the song counts as Japanese.
///
/// Only lyric content lines are inspected: a Chinese credit line mentioning a
/// Japanese name must not flip the whole song.
bool detectSongIsJapanese({
  required bool preferJapanese,
  required List<String> lineTexts,
}) {
  if (preferJapanese) {
    return true;
  }
  for (final line in lineTexts) {
    if (isLyricContentLine(line) && hasJapaneseKana(line)) {
      return true;
    }
  }
  return false;
}

/// Replaces invisible characters with spaces, collapses runs of whitespace and
/// trims.
String sanitizeRomajiText(String raw) => raw
    .replaceAll(_invisiblePattern, ' ')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

/// Replaces `漢字(かな)` with the reading in the brackets, so the tokenizer does
/// not have to guess an irregular reading.
String normalizeAnnotatedReading(String text) =>
    text.replaceAllMapped(_annotatedReadingPattern, (match) => match[2]!);

/// Collapses any whitespace run in a romaji result to a single space.
String normalizeRomajiSpacing(String text) =>
    text.replaceAll(RegExp(r'\s+'), ' ').trim();

/// How much of a token is actually spoken: kana and ideographs count, latin
/// letters and punctuation do not.
int romajiSpokenWeight(String text) => _japaneseCharPattern.allMatches(text).length;

/// Splits [lineRomaji] across [tokens] by spoken weight, using the largest
/// remainder method; unassignable tokens get `null`.
///
/// Allocation is contiguous and in token order, so the concatenation of the
/// non-null words is always the whole line.
List<String?> distributeRomajiAcrossTokens(
  String lineRomaji,
  List<String> tokens,
) {
  final result = List<String?>.filled(tokens.length, null);
  final words = lineRomaji
      .split(RegExp(r'\s+'))
      .where((word) => word.isNotEmpty)
      .toList();
  if (tokens.isEmpty || words.isEmpty) {
    return result;
  }
  final weights = [for (final token in tokens) romajiSpokenWeight(token)];
  final total = weights.fold(0, (sum, weight) => sum + weight);
  if (total == 0) {
    return result;
  }
  final quotas = [for (final weight in weights) words.length * weight / total];
  final counts = [for (final quota in quotas) quota.floor()];
  var remainder = words.length - counts.fold(0, (sum, count) => sum + count);
  final order = List<int>.generate(tokens.length, (index) => index)
    ..sort((a, b) {
      final byFraction = (quotas[b] - counts[b]).compareTo(
        quotas[a] - counts[a],
      );
      return byFraction != 0 ? byFraction : a.compareTo(b);
    });
  for (var i = 0; i < order.length && remainder > 0; i++) {
    counts[order[i]]++;
    remainder--;
  }
  var cursor = 0;
  for (var i = 0; i < tokens.length; i++) {
    if (counts[i] <= 0 || cursor >= words.length) {
      continue;
    }
    final take = counts[i] > words.length - cursor
        ? words.length - cursor
        : counts[i];
    result[i] = words.sublist(cursor, cursor + take).join(' ');
    cursor += take;
  }
  return result;
}

/// Per-token words: the token's own conversion when it succeeded, otherwise
/// the slice of the whole-line romaji.
List<String?> mergeRomajiWords(
  List<String?> own,
  List<String?> fallback,
) => [
  for (var i = 0; i < own.length; i++)
    own[i] ?? (i < fallback.length ? fallback[i] : null),
];
