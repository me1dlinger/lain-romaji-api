import 'package:lain_romaji_api/service/romaji_rules.dart';
import 'package:test/test.dart';

void main() {
  group('hasJapaneseKana', () {
    test('detects hiragana, katakana and the kana extensions', () {
      expect(hasJapaneseKana('きみ'), isTrue);
      expect(hasJapaneseKana('キミ'), isTrue);
      expect(hasJapaneseKana('ㇰ'), isTrue);
    });

    test('does not detect kanji, latin or half-width katakana', () {
      expect(hasJapaneseKana('君'), isFalse);
      expect(hasJapaneseKana('Hello world'), isFalse);
      // The client range is U+3040–U+30FF; half-width katakana is U+FF66–U+FF9D.
      expect(hasJapaneseKana('ｷﾐ'), isFalse);
    });
  });

  group('hasCjkIdeographs', () {
    test('detects unified ideographs only', () {
      expect(hasCjkIdeographs('君'), isTrue);
      expect(hasCjkIdeographs('東京'), isTrue);
      expect(hasCjkIdeographs('々'), isFalse);
      expect(hasCjkIdeographs('きみ'), isFalse);
      expect(hasCjkIdeographs('Hello'), isFalse);
    });
  });

  group('isLyricContentLine', () {
    test('rejects credit lines in Chinese and English', () {
      for (final line in [
        '作詞 : 椎名林檎',
        '作词：A',
        '作曲：B',
        'Lyrics by: C',
        'LYRICS: D',
        'Composed by：E',
        'Arranged by: F',
        'Produced by: G',
        'Mixed by: H',
        'Mastered by: I',
        '录音：K',
        '和聲：L',
      ]) {
        expect(isLyricContentLine(line), isFalse, reason: line);
      }
    });

    test('a credit word inside a lyric is not a credit line', () {
      expect(isLyricContentLine('君の名前を呼ぶよ'), isTrue);
      expect(isLyricContentLine('I wrote the lyrics for you'), isTrue);
      // The credit list includes `translated`, not `translation`; this line is
      // lyric content that simply has nothing to romanize.
      expect(isLyricContentLine('Translation by: J'), isTrue);
    });

    test('rejects empty lines and placeholders', () {
      for (final line in [
        '',
        '   ',
        '\u3000',
        '纯音乐',
        '純音樂',
        '暂无歌词',
        'instrumental',
        'no lyrics',
        '//',
        '---',
        '***',
        '…',
      ]) {
        expect(isLyricContentLine(line), isFalse, reason: line);
      }
    });

    test('accepts ordinary lyric lines', () {
      expect(isLyricContentLine('Hello world'), isTrue);
      expect(isLyricContentLine('君の名前を呼ぶよ'), isTrue);
      expect(isLyricContentLine(' 君の名前 '), isTrue);
    });
  });

  group('detectSongIsJapanese', () {
    test('preferJapanese wins over the lyrics', () {
      expect(
        detectSongIsJapanese(preferJapanese: true, lineTexts: ['我爱你']),
        isTrue,
      );
    });

    test('one kana lyric line makes the song Japanese', () {
      expect(
        detectSongIsJapanese(
          preferJapanese: false,
          lineTexts: ['君の名前', '呼ぶよ'],
        ),
        isTrue,
      );
    });

    test('kanji-only lyrics are not Japanese by themselves', () {
      expect(
        detectSongIsJapanese(preferJapanese: false, lineTexts: ['我爱你']),
        isFalse,
      );
    });

    test('a kana credit line does not make the song Japanese', () {
      expect(
        detectSongIsJapanese(
          preferJapanese: false,
          lineTexts: ['作詞 : 椎名林檎', 'Hello world'],
        ),
        isFalse,
      );
    });
  });

  group('LRC lines', () {
    test('keeps the timestamp out of the converted text', () {
      expect(lrcPrefixOf('[00:01.00]作曲 : A'), '[00:01.00]');
      expect(lrcPrefixOf('[00:01.00][00:05.00] 歌詞'), '[00:01.00][00:05.00] ');
      expect(lrcPrefixOf('歌詞'), '');
      expect(withoutLrcPrefix('[00:25.92]ベッドの中'), 'ベッドの中');
    });

    test('a timestamped credit line is metadata, not lyrics', () {
      expect(isLyricContentLine('[00:01.00]作曲 : 3rd Productions'), isFalse);
      expect(isLyricContentLine('[00:01.00]作词：A'), isFalse);
      expect(isLyricContentLine('[00:01.00]'), isFalse);
      expect(shouldRomanise('[00:01.00]作曲 : 3rd Productions', songIsJapanese: true), isFalse);
    });

    test('a timestamped lyric line still converts', () {
      expect(isLyricContentLine('[00:25.92]ベッドの中一人で'), isTrue);
      expect(shouldRomanise('[00:25.92]ベッドの中一人で', songIsJapanese: true), isTrue);
    });
  });

  group('shouldRomanise', () {
    test('kana lines always convert', () {
      expect(shouldRomanise('きみのなまえ', songIsJapanese: false), isTrue);
    });

    test('kanji-only lines convert only in a Japanese song', () {
      expect(shouldRomanise('君の名前', songIsJapanese: true), isTrue);
      expect(shouldRomanise('我爱你', songIsJapanese: false), isFalse);
    });

    test('non-lyric lines never convert', () {
      expect(shouldRomanise('作詞 : A', songIsJapanese: true), isFalse);
      expect(shouldRomanise('Hello world', songIsJapanese: true), isFalse);
      expect(shouldRomanise('', songIsJapanese: true), isFalse);
    });
  });

  group('sanitizeRomajiText', () {
    test('replaces invisible characters with spaces', () {
      expect(sanitizeRomajiText('君\u200bの\u00a0名前\u3000を呼ぶよ'),
          '君 の 名前 を呼ぶよ');
      expect(sanitizeRomajiText('\ufeff君の名前'), '君の名前');
      expect(sanitizeRomajiText('a\u202eb'), 'a b');
      expect(sanitizeRomajiText('a\nb\tc'), 'a b c');
    });

    test('collapses runs and trims', () {
      expect(sanitizeRomajiText('  君   の 名前  '), '君 の 名前');
      expect(sanitizeRomajiText('\u0000\u0001'), '');
    });

    test('keeps visible punctuation', () {
      expect(sanitizeRomajiText('君の名前を、呼ぶよ！'), '君の名前を、呼ぶよ！');
    });
  });

  group('normalizeAnnotatedReading', () {
    test('unwraps full-width and half-width annotations', () {
      expect(normalizeAnnotatedReading('君（きみ）の名前'), 'きみの名前');
      expect(normalizeAnnotatedReading('僕(ぼく)は'), 'ぼくは');
      expect(normalizeAnnotatedReading('運命（さだめ）'), 'さだめ');
    });

    test('leaves latin parentheses and plain text alone', () {
      expect(normalizeAnnotatedReading('Hello (world)'), 'Hello (world)');
      expect(normalizeAnnotatedReading('君の名前'), '君の名前');
    });
  });

  group('normalizeRomajiSpacing', () {
    test('collapses whitespace', () {
      expect(normalizeRomajiSpacing('  kimi   no  namae '), 'kimi no namae');
      expect(normalizeRomajiSpacing(''), '');
    });
  });

  group('romajiSpokenWeight', () {
    test('counts kana, ideographs and the iteration mark', () {
      expect(romajiSpokenWeight('君'), 1);
      expect(romajiSpokenWeight('きみ'), 2);
      expect(romajiSpokenWeight('々'), 1);
      expect(romajiSpokenWeight('ABC'), 0);
      expect(romajiSpokenWeight('、。!'), 0);
      expect(romajiSpokenWeight('君の'), 2);
    });
  });

  group('distributeRomajiAcrossTokens', () {
    test('allocates by spoken weight, contiguous and in order', () {
      expect(
        distributeRomajiAcrossTokens(
          'kimi no namae o yobu yo',
          ['君', 'の', '名前', 'を', '呼ぶよ'],
        ),
        ['kimi', 'no', 'namae', 'o', 'yobu yo'],
      );
    });

    test('breaks equal remainders by token order', () {
      // Two tokens with the same weight and one word: the first gets it.
      expect(
        distributeRomajiAcrossTokens('kimi', ['君', 'の']),
        ['kimi', null],
      );
      // One word, two words: both tokens get one each.
      expect(
        distributeRomajiAcrossTokens('kimi no', ['君', 'の']),
        ['kimi', 'no'],
      );
    });

    test('returns nulls for every token when nothing is spoken', () {
      expect(
        distributeRomajiAcrossTokens('hello world', ['ABC', '!']),
        [null, null],
      );
    });

    test('handles fewer words than tokens and vice versa', () {
      expect(
        distributeRomajiAcrossTokens('namae', ['君', 'の', '名前']),
        [null, null, 'namae'],
      );
      expect(
        distributeRomajiAcrossTokens('kimi no namae', ['君']),
        ['kimi no namae'],
      );
    });

    test('returns a full-length list for empty input', () {
      expect(distributeRomajiAcrossTokens('', ['君']), [null]);
      expect(distributeRomajiAcrossTokens('kimi', []), isEmpty);
    });
  });

  group('mergeRomajiWords', () {
    test('prefers the token conversion and falls back to the slice', () {
      expect(
        mergeRomajiWords(['kimi', null, 'namae'], ['a', 'b', 'c']),
        ['kimi', 'b', 'namae'],
      );
    });

    test('null when neither side has a value', () {
      expect(mergeRomajiWords([null, null], [null]), [null, null]);
    });
  });
}
