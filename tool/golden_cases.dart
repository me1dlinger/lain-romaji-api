/// The golden corpus: lyrics shapes that pin the conversion behaviour.
///
/// `tool/record_golden.dart` runs the real engine over these cases and writes
/// `test/golden/golden.json`; `test/golden_test.dart` asserts that the engine
/// still produces exactly those lines. Regenerate only when the rules or the
/// dictionary change on purpose, together with `romajiAlgorithmVersion`.
library;

class GoldenLine {
  const GoldenLine(this.text, [this.tokens]);

  final String text;
  final List<String>? tokens;
}

class GoldenCase {
  const GoldenCase({
    required this.name,
    required this.lines,
    this.preferJapanese = false,
    this.includeWords = false,
  });

  final String name;
  final List<GoldenLine> lines;
  final bool preferJapanese;
  final bool includeWords;
}

const goldenCases = <GoldenCase>[
  GoldenCase(
    name: 'spec-example',
    includeWords: true,
    lines: [
      GoldenLine('作詞 : 椎名林檎'),
      GoldenLine('君の名前を呼ぶよ', ['君', 'の', '名前', 'を', '呼ぶよ']),
      GoldenLine('Hello world'),
    ],
  ),
  GoldenCase(
    name: 'kana-only',
    lines: [
      GoldenLine('きみのなまえをよぶよ'),
      GoldenLine('あのひのことはをわすれない'),
    ],
  ),
  GoldenCase(
    name: 'kanji-heavy',
    lines: [
      GoldenLine('東京の夜は静かだ'),
      GoldenLine('彼女の心は深い'),
      GoldenLine('僕は君を愛している', ['僕', 'は', '君', 'を', '愛して', 'いる']),
    ],
    includeWords: true,
  ),
  GoldenCase(
    name: 'kanji-only-song',
    lines: [
      GoldenLine('君の名前'),
      GoldenLine('呼ぶよ'),
    ],
  ),
  GoldenCase(
    name: 'mixed-english',
    lines: [
      GoldenLine('君の名前を呼ぶよ'),
      GoldenLine('Hello world'),
      GoldenLine('I love you 東京'),
      GoldenLine('Baby, 愛してる'),
    ],
  ),
  GoldenCase(
    name: 'credits',
    includeWords: false,
    lines: [
      GoldenLine('作词 : A'),
      GoldenLine('作詞：B'),
      GoldenLine('Lyrics by: C'),
      GoldenLine('composed by：D'),
      GoldenLine('Arranged by: E'),
      GoldenLine('混音 : F'),
      GoldenLine('母带：G'),
      GoldenLine('Translation by: H'),
      GoldenLine('君の名前を呼ぶよ'),
    ],
  ),
  GoldenCase(
    name: 'inline-annotations',
    lines: [
      GoldenLine('君（きみ）の名前を呼ぶよ'),
      GoldenLine('僕(ぼく)は君(きみ)を愛してる'),
    ],
  ),
  GoldenCase(
    name: 'empty-and-placeholder',
    lines: [
      GoldenLine(''),
      GoldenLine('   '),
      GoldenLine('纯音乐'),
      GoldenLine('暂无歌词'),
      GoldenLine('//'),
      GoldenLine('---'),
      GoldenLine('君の名前を呼ぶよ'),
    ],
  ),
  GoldenCase(
    name: 'invisible-characters',
    lines: [
      GoldenLine('君\u200bの\u00a0名前\u3000を呼ぶよ'),
      GoldenLine('\ufeff君の名前を呼ぶよ'),
    ],
  ),
  GoldenCase(
    name: 'word-tokens',
    includeWords: true,
    lines: [
      GoldenLine('その夢の続きを見たい', ['その', '夢', 'の', '続き', 'を', '見たい']),
      GoldenLine('何もない', ['何', 'も', 'ない']),
    ],
  ),
  GoldenCase(
    name: 'prefer-japanese-chinese',
    preferJapanese: true,
    lines: [
      GoldenLine('我爱你'),
      GoldenLine('月亮代表我的心'),
    ],
  ),
  GoldenCase(
    name: 'half-width-katakana',
    lines: [
      GoldenLine('ｷﾐﾉﾅﾏｴ'),
      GoldenLine('君の名前を呼ぶよ'),
    ],
  ),
];
