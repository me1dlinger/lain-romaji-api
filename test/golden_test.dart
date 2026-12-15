import 'dart:convert';
import 'dart:io';

import 'package:lain_romaji_api/model/romaji_request.dart';
import 'package:lain_romaji_api/service/romaji_engine.dart';
import 'package:test/test.dart';

/// Asserts the real engine against the committed corpus. The corpus pins
/// behaviour, not the implementation: a diff here is a user-visible change to
/// every cached reading.
void main() {
  late RomajiEngine engine;

  final raw =
      jsonDecode(File('test/golden/golden.json').readAsStringSync())
          as Map<String, Object?>;
  final cases = (raw['cases'] as List<Object?>).cast<Map<String, Object?>>();

  setUpAll(() async {
    engine = await RomajiEngine.create();
    await engine.warmUp();
  });

  for (final testCase in cases) {
    final name = testCase['name']! as String;
    test('golden: $name', () async {
      final lines = (testCase['lines']! as List<Object?>)
          .cast<Map<String, Object?>>();
      final inputs = [
        for (final line in lines)
          RomajiLineInput(
            text: line['text']! as String,
            tokens: (line['tokens'] as List<Object?>?)
                ?.cast<String>(),
          ),
      ];
      final preferJapanese = testCase['preferJapanese']! as bool;
      final includeWords = testCase['includeWords']! as bool;

      final first = await engine.convertLines(
        lines: inputs,
        preferJapanese: preferJapanese,
        includeWords: includeWords,
      );
      final second = await engine.convertLines(
        lines: inputs,
        preferJapanese: preferJapanese,
        includeWords: includeWords,
      );

      final expected = testCase['expected']! as List<Object?>;
      expect(first.lines.length, expected.length);
      for (var i = 0; i < expected.length; i++) {
        final want = expected[i];
        final got = first.lines[i];
        if (want == null) {
          expect(got, isNull, reason: 'line $i must stay null');
          continue;
        }
        final wantMap = want as Map<String, Object?>;
        expect(got, isNotNull, reason: 'line $i must convert');
        expect(got!.text, wantMap['text'], reason: 'line $i text');
        expect(got.words, wantMap['words'], reason: 'line $i words');
      }
      expect(first.failures, testCase['failures'], reason: 'failure count');

      // Determinism: the second run is byte-for-byte the same JSON.
      expect(
        jsonEncode([for (final line in second.lines) line?.toJson()]),
        jsonEncode([for (final line in first.lines) line?.toJson()]),
      );
      expect(second.failures, first.failures);
    });
  }

  test('the recorded corpus covers the requested shapes', () {
    final names = [for (final testCase in cases) testCase['name']];
    expect(
      names,
      containsAll([
        'spec-example',
        'kana-only',
        'kanji-heavy',
        'mixed-english',
        'credits',
        'inline-annotations',
        'empty-and-placeholder',
      ]),
    );
  });
}
