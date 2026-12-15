import 'dart:io';

import 'package:lain_romaji_api/model/api_error.dart';
import 'package:lain_romaji_api/model/romaji_request.dart';
import 'package:lain_romaji_api/model/romaji_result.dart';
import 'package:lain_romaji_api/service/memory_guard.dart';
import 'package:lain_romaji_api/service/romaji_metrics.dart';
import 'package:lain_romaji_api/service/romaji_pool.dart';
import 'package:lain_romaji_api/service/romaji_service.dart';
import 'package:lain_romaji_api/service/romaji_store.dart';
import 'package:test/test.dart';

/// A reading that leaves no room for a dictionary: 64 MB free.
MemorySnapshot _tightHost() => const MemorySnapshot(
  rssBytes: 32 * 1024 * 1024,
  availableBytes: 64 * 1024 * 1024,
  limitBytes: 0,
);

void main() {
  late Directory dir;
  late RomajiStore store;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('lain-romaji-guard-');
    store = RomajiStore(
      file: File('${dir.path}/romaji.sqlite3'),
      engineVersion: 1,
    );
    await store.open();
  });

  tearDown(() async {
    store.close();
    await dir.delete(recursive: true);
  });

  test('the engine stays idle when the host has no room for it', () async {
    final pool = RomajiWorkerPool(
      workerCount: 1,
      maxQueue: 4,
      memoryReader: _tightHost,
    );
    await pool.start();
    expect(pool.isReady, isFalse);
    expect(pool.memoryBlocked, isTrue);
    expect(pool.engineState, 'blocked');
    expect(pool.workerTotal, 0);

    final service = RomajiService(
      store: store,
      pool: pool,
      metrics: RomajiMetrics(),
    );
    await expectLater(
      service.convert(
        RomajiConvertRequest.fromJson({
          'songId': 'tight',
          'lines': [
            {'text': '君の名前を呼ぶよ'},
          ],
        }),
      ),
      throwsA(
        isA<ApiError>()
            .having((error) => error.status, 'status', 503)
            .having(
              (error) => error.code,
              'code',
              'engine_unavailable',
            )
            .having(
              (error) => error.message,
              'message',
              contains('low on memory'),
            ),
      ),
    );
    await pool.dispose();
  });

  test('a stored song is served while the engine is idle', () async {
    final pool = RomajiWorkerPool(
      workerCount: 1,
      maxQueue: 4,
      memoryReader: _tightHost,
    );
    await pool.start();
    final service = RomajiService(
      store: store,
      pool: pool,
      metrics: RomajiMetrics(),
    );
    final request = RomajiConvertRequest.fromJson({
      'songId': 'cached',
      'lines': [
        {'text': '君の名前を呼ぶよ'},
      ],
    });
    final key = request.deriveCacheKey();
    store.put(
      key,
      const RomajiConversionResult(
        cacheKey: 'stored',
        lines: [
          RomajiLineResult(text: 'kimi no namae o yobu yo'),
        ],
        failures: 0,
        hit: false,
        stored: true,
        elapsedMs: 3,
      ).toPayload(),
    );

    final result = await service.convert(request);
    expect(result.hit, isTrue);
    expect(result.lines.single!.text, 'kimi no namae o yobu yo');
    await pool.dispose();
  });
}
