import 'package:lain_romaji_api/model/api_error.dart';
import 'package:lain_romaji_api/model/romaji_request.dart';
import 'package:lain_romaji_api/service/romaji_pool.dart';
import 'package:test/test.dart';

void main() {
  group('worker pool resilience', () {
    late RomajiWorkerPool pool;

    setUpAll(() async {
      pool = RomajiWorkerPool(workerCount: 1, maxQueue: 4);
      await pool.start();
    });

    tearDownAll(() async {
      await pool.dispose();
    });

    test('a killed worker is respawned and work still completes', () async {
      expect(pool.readyWorkers, 1);
      final killedAt = DateTime.now();
      pool.killWorkerForTest();

      // The next job may land on the dying isolate (and fail retryably) or wait
      // for the replacement; either way it must settle quickly and a retry must
      // succeed on the respawned worker.
      Object? outcome;
      try {
        outcome = await pool
            .convert(
              lines: const [RomajiLineInput(text: '君の名前を呼ぶよ')],
              preferJapanese: false,
              includeWords: false,
            )
            .timeout(const Duration(seconds: 60));
      } on ApiError catch (error) {
        expect(error.retryable, isTrue);
        outcome = error;
      }
      expect(outcome, anyOf(isA<RomajiPoolResult>(), isA<ApiError>()));

      if (outcome is ApiError) {
        outcome = await pool
            .convert(
              lines: const [RomajiLineInput(text: '君の名前を呼ぶよ')],
              preferJapanese: false,
              includeWords: false,
            )
            .timeout(const Duration(seconds: 60));
      }
      expect(outcome, isA<RomajiPoolResult>());
      expect(
        (outcome as RomajiPoolResult).lines.single!.text,
        'kimi no namae o yobu yo',
      );
      expect(pool.readyWorkers, 1);
      expect(
        DateTime.now().difference(killedAt),
        lessThan(const Duration(seconds: 60)),
      );
    });
  });

  test(
    'a job with no live worker times out retryably instead of hanging',
    () async {
      final pool = RomajiWorkerPool(
        workerCount: 1,
        maxQueue: 4,
        requestTimeout: const Duration(milliseconds: 150),
      );
      final started = Stopwatch()..start();
      final future = pool.convert(
        lines: const [RomajiLineInput(text: '君')],
        preferJapanese: false,
        includeWords: false,
      );
      await expectLater(
        future,
        throwsA(
          isA<ApiError>()
              .having((error) => error.status, 'status', 504)
              .having((error) => error.code, 'code', 'engine_timeout')
              .having((error) => error.retryable, 'retryable', isTrue),
        ),
      );
      expect(started.elapsed, lessThan(const Duration(seconds: 5)));
      expect(pool.pendingJobs, 0);
      await pool.dispose();
    },
  );
}
