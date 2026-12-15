import 'package:lain_romaji_api/model/api_error.dart';
import 'package:lain_romaji_api/model/romaji_request.dart';
import 'package:lain_romaji_api/service/romaji_engine.dart';
import 'package:lain_romaji_api/service/romaji_pool.dart';
import 'package:test/test.dart';

/// A line long enough that one conversion outruns a 60 ms budget.
const String _slowLine = 'ララララララララララララ'
    'ララララララララララララ'
    'ララララララララララララ'
    'ララララララララララララ'
    'ララララララララララララ'
    'ララララララララララララ'
    'ララララララララララララ'
    'ララララララララララララ'
    'ララララララララララララ'
    'ララララララララララララ'
    'ララララララララララララ'
    'ララララララララララララ'
    'ララララララララララララ'
    'ララララララララララララ'
    'ララララララララララララ'
    'ララララララララララララ'
    'ララララララララララララ'
    'ララララララララララララ'
    'ララララララララララララ'
    'ララララララララララララ';

Future<void> _waitUntilReady(RomajiWorkerPool pool, {int attempts = 120}) async {
  for (var i = 0; i < attempts; i++) {
    if (pool.isReady) {
      return;
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

void main() {
  test('a conversion that overruns its budget replaces the worker', () async {
    final pool = RomajiWorkerPool(
      workerCount: 1,
      maxQueue: 4,
      requestTimeout: const Duration(milliseconds: 60),
    );
    await pool.start();
    expect(pool.isReady, isTrue);

    await expectLater(
      pool.convert(
        lines: const [RomajiLineInput(text: _slowLine)],
        preferJapanese: false,
        includeWords: false,
      ),
      throwsA(
        isA<ApiError>()
            .having((error) => error.status, 'status', 504)
            .having((error) => error.code, 'code', 'engine_timeout'),
      ),
    );

    // The stuck isolate is gone; the pool loads a fresh one and keeps serving.
    await _waitUntilReady(pool);
    expect(pool.isReady, isTrue);
    final result = await pool.convert(
      lines: const [RomajiLineInput(text: '君の名前を呼ぶよ')],
      preferJapanese: false,
      includeWords: false,
    );
    expect(result.lines.single?.text, 'kimi no namae o yobu yo');
    await pool.dispose();
  });

  test('sentences are converted separately so a boundary separator is safe', () async {
    final engine = await RomajiEngine.create();
    await engine.warmUp();
    Future<String?> convert(String text) async {
      final watch = Stopwatch()..start();
      final line = await engine.convertLine(
        RomajiLineInput(text: text),
        songIsJapanese: true,
        includeWords: false,
      );
      // A hang used to happen here: the tokenizer never returned for a
      // separator at either end of the string.
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
      return line?.text;
    }

    expect(await convert('あ、'), 'a');
    expect(await convert('、あ'), 'a');
    expect(await convert('あ。'), 'a');
    expect(await convert('あ。あ'), 'a a');
    expect(await convert('あ、あ'), 'a a');
    expect(await convert('、'), isNull);
  });
}
