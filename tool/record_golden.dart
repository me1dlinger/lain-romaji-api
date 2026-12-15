/// Records `test/golden/golden.json` with the real engine.
///
///   dart run tool/record_golden.dart [--check]
///
/// `--check` compares the recorded values with the current engine and exits
/// non-zero on a difference instead of writing.
library;

import 'dart:convert';
import 'dart:io';

import 'package:lain_romaji_api/model/romaji_request.dart';
import 'package:lain_romaji_api/service/romaji_engine.dart';

import 'golden_cases.dart';

Future<void> main(List<String> args) async {
  final check = args.contains('--check');
  stdout.writeln('loading the engine...');
  final engine = await RomajiEngine.create();
  await engine.warmUp();

  final cases = <Map<String, Object?>>[];
  for (final testCase in goldenCases) {
    final conversion = await engine.convertLines(
      lines: [
        for (final line in testCase.lines)
          RomajiLineInput(text: line.text, tokens: line.tokens),
      ],
      preferJapanese: testCase.preferJapanese,
      includeWords: testCase.includeWords,
    );
    cases.add({
      'name': testCase.name,
      'preferJapanese': testCase.preferJapanese,
      'includeWords': testCase.includeWords,
      'lines': [
        for (final line in testCase.lines)
          {
            'text': line.text,
            if (line.tokens != null) 'tokens': line.tokens,
          },
      ],
      'expected': [for (final line in conversion.lines) line?.toJson()],
      'failures': conversion.failures,
    });
    stdout.writeln('${testCase.name}: ${conversion.lines.length} lines');
  }

  final document = jsonEncode({'version': 1, 'cases': cases});
  final file = File('test/golden/golden.json');
  if (check) {
    final existing = file.readAsStringSync().trim();
    if (existing == document.trim()) {
      stdout.writeln('golden corpus matches');
      return;
    }
    stderr.writeln('golden corpus differs; run without --check to update');
    exitCode = 1;
    return;
  }
  file.parent.createSync(recursive: true);
  file.writeAsStringSync('${const JsonEncoder.withIndent('  ').convert({'version': 1, 'cases': cases})}\n');
  stdout.writeln('wrote ${file.path} (${cases.length} cases)');
}
