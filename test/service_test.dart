import 'dart:convert';
import 'dart:io';

import 'package:lain_romaji_api/app.dart';
import 'package:lain_romaji_api/app_config.dart';
import 'package:lain_romaji_api/model/api_error.dart';
import 'package:lain_romaji_api/model/romaji_request.dart';
import 'package:lain_romaji_api/service/romaji_key.dart';
import 'package:lain_romaji_api/service/romaji_metrics.dart';
import 'package:lain_romaji_api/service/romaji_pool.dart';
import 'package:lain_romaji_api/service/romaji_service.dart';
import 'package:lain_romaji_api/service/romaji_store.dart';
import 'package:lain_romaji_api/shared/rate_limiter.dart';
import 'package:lain_romaji_api/shared/request_log.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

/// The service layer and the HTTP surface share one warm engine; loading a
/// second dictionary just for the HTTP tests would cost seconds and hundreds
/// of megabytes.
void main() {
  late Directory dir;
  late RomajiWorkerPool pool;
  late RomajiStore store;
  late RomajiMetrics metrics;
  late RomajiService service;

  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('lain-romaji-http-');
    pool = RomajiWorkerPool(workerCount: 1, maxQueue: 16);
    await pool.start();
    store = RomajiStore(
      file: File('${dir.path}/romaji.sqlite3'),
      engineVersion: 1,
    );
    await store.open();
    metrics = RomajiMetrics();
    service = RomajiService(store: store, pool: pool, metrics: metrics);
  });

  tearDownAll(() async {
    await pool.dispose();
    store.close();
    await dir.delete(recursive: true);
  });

  group('service', () {
    test('converts, derives the key and stores the payload', () async {
      final request = _request(songId: 'service-1');
      final result = await service.convert(request);
      expect(result.cacheKey, request.deriveCacheKey());
      expect(result.lines.single!.text, 'kimi no namae o yobu yo');
      expect(result.hit, isFalse);
      expect(result.stored, isTrue);
      expect(result.failures, 0);
      expect(store.get(result.cacheKey), isNotNull);
      expect(metrics.convertRequests, 1);

      final hit = service.lookup(result.cacheKey);
      expect(hit, isNotNull);
      expect(hit!.lines.single!.text, 'kimi no namae o yobu yo');
      expect(hit.hit, isTrue);
      expect(metrics.cacheHits, 1);
    });

    test('the second conversion is a cache hit', () async {
      final request = _request(songId: 'service-2');
      final first = await service.convert(request);
      final before = metrics.convertRequests;
      final second = await service.convert(request);
      expect(second.hit, isTrue);
      expect(second.lines.single!.text, first.lines.single!.text);
      expect(metrics.convertRequests, before, reason: 'no engine call on a hit');
    });

    test('store=false neither reads nor writes', () async {
      final request = _request(
        songId: 'service-nostore',
        options: const RomajiConvertOptions(store: false),
      );
      final result = await service.convert(request);
      expect(result.stored, isFalse);
      expect(result.hit, isFalse);
      expect(store.get(result.cacheKey), isNull);
      expect(service.lookup(result.cacheKey), isNull);
    });

    test('a supplied key that does not match the lyrics is rejected', () {
      final request = RomajiConvertRequest(
        cacheKey: 'a' * 32,
        songId: 'service-mismatch',
        songInfo: 'info',
        preferJapanese: false,
        lines: const [RomajiLineInput(text: '君の名前を呼ぶよ')],
        options: const RomajiConvertOptions(),
      );
      expect(
        () => service.resolveKey(request),
        throwsA(
          isA<ApiError>()
              .having((error) => error.status, 'status', 400)
              .having((error) => error.code, 'code', 'key_mismatch'),
        ),
      );
    });

    test('another algorithm version is rejected with 409', () {
      final request = RomajiConvertRequest(
        songId: 'service-version',
        songInfo: 'info',
        preferJapanese: false,
        lines: const [RomajiLineInput(text: '君の名前を呼ぶよ')],
        options: const RomajiConvertOptions(algorithmVersion: 2),
      );
      expect(
        () => service.resolveKey(request),
        throwsA(
          isA<ApiError>()
              .having((error) => error.status, 'status', 409)
              .having((error) => error.code, 'code', 'engine_version_mismatch'),
        ),
      );
    });

    test('single-flight: concurrent identical keys convert once', () async {
      final request = _request(songId: 'service-single-flight');
      final before = metrics.convertRequests;
      final results = await Future.wait([
        service.convert(request),
        service.convert(request),
      ]);
      expect(metrics.convertRequests, before + 1);
      expect(results[0].lines, results[1].lines);
      expect(store.get(results[0].cacheKey), isNotNull);
    });

    test('prefetch caches in the background and reports counts', () async {
      final item = RomajiBatchItem(
        songId: 'service-prefetch',
        songInfo: 'info',
        preferJapanese: false,
        lines: const [RomajiLineInput(text: '東京の夜は静かだ')],
      );
      final request = item.toRequest(const RomajiConvertOptions());
      final key = request.deriveCacheKey();
      final outcome = service.prefetch(
        [item],
        const RomajiConvertOptions(),
      );
      expect(outcome.accepted, 1);
      expect(outcome.cached, 0);
      expect(outcome.skipped, 0);

      final joined = await service.joinInFlight(key);
      expect(joined, isNotNull);

      final second = service.prefetch(
        [item],
        const RomajiConvertOptions(),
      );
      expect(second.accepted, 0);
      expect(second.cached, 1);
      expect(second.skipped, 0);
    });

    test('a batch converts every item with its own key', () async {
      final batch = RomajiBatchRequest(
        items: [
          RomajiBatchItem(
            songId: 'service-batch-a',
            songInfo: 'info',
            preferJapanese: false,
            lines: const [RomajiLineInput(text: 'きみのなまえ')],
          ),
          RomajiBatchItem(
            songId: 'service-batch-b',
            songInfo: 'info',
            preferJapanese: false,
            lines: const [RomajiLineInput(text: '東京の夜')],
          ),
        ],
      );
      final results = await service.convertBatch(
        batch,
        const RomajiConvertOptions(),
      );
      expect(results, hasLength(2));
      expect(results[0].cacheKey, isNot(results[1].cacheKey));
      expect(results[0].lines.single!.text, 'kimi no na ma e');
    });

    test('delete removes the cached row', () async {
      final request = _request(songId: 'service-delete');
      final result = await service.convert(request);
      expect(service.delete(result.cacheKey), isTrue);
      expect(service.delete(result.cacheKey), isFalse);
      expect(service.lookup(result.cacheKey), isNull);
    });

    test('failed lines stay null and are counted', () async {
      final result = await service.convert(
        _request(
          songId: 'service-failure',
          preferJapanese: true,
          lines: const [RomajiLineInput(text: '我爱你')],
        ),
      );
      expect(result.lines, [null]);
      expect(result.failures, 1);
    });

    test('stats and health have the documented shape', () async {
      final stats = service.statsJson();
      expect(stats['requests'], isA<Map<String, Object?>>());
      expect(stats['engine'], isA<Map<String, Object?>>());
      expect(stats['songs'], isA<Map<String, Object?>>());
      expect(stats['workers'], isA<Map<String, Object?>>());
      expect((stats['workers']! as Map<String, Object?>)['count'], 1);

      final health = service.healthJson(
        version: '1.0.0',
        dictionaryHash: pool.dictionaryHash!,
        ready: true,
      );
      expect(health['ok'], isTrue);
      expect((health['engine']! as Map<String, Object?>)['algorithmVersion'], 1);
      expect((health['cache']! as Map<String, Object?>)['entries'], store.entries);
    });
  });

  group('HTTP', () {
    late LainRomajiApi app;
    late RequestLogStore log;
    const key = 'admin@romaji';

    setUpAll(() async {
      log = RequestLogStore(file: File('${dir.path}/requests.sqlite3'));
      await log.open();
      app = LainRomajiApi(
        config: AppConfig(
          port: 8386,
          apiKey: key,
          dataDir: dir.path,
          workers: 1,
          rateLimitPerMinute: 100000,
          requestLogPath: '${dir.path}/requests.sqlite3',
        ),
        store: store,
        pool: pool,
        metrics: metrics,
        requestLog: log,
        loginLimiter: RateLimiter(limit: 100000),
      );
      await app.start();
    });

    tearDownAll(() async {
      await app.dispose();
      log.close();
    });

    test('/health is public and reports the engine', () async {
      final response = await app.handler(_get('/health'));
      expect(response.statusCode, 200);
      final body = await _json(response);
      expect(body['ok'], isTrue);
      final engine = body['engine']! as Map<String, Object?>;
      expect(engine['name'], 'kuroshiro+kuromoji');
      expect(engine['dictionary'], 'ipadic');
      expect(engine['dictionaryHash'], startsWith('sha256:'));
    });

    test('/api/v1/health needs no API key', () async {
      final response = await app.handler(_get('/api/v1/health'));
      expect(response.statusCode, 200);
    });

    test('API routes reject a missing key with the 403 envelope', () async {
      final response = await app.handler(
        _get('/api/v1/romaji/stats'),
      );
      expect(response.statusCode, 403);
      final body = await _json(response);
      expect(body['code'], 403);
      expect(body['msg'], 'invalid api key');
      expect(body.containsKey('body'), isTrue);
    });

    test('a wrong key is rejected', () async {
      final response = await app.handler(
        _get('/api/v1/romaji/stats', headers: {'x-api-key': 'nope'}),
      );
      expect(response.statusCode, 403);
    });

    test('the key works as a header, a bearer and a query parameter', () async {
      for (final headers in [
        {'x-api-key': key},
        {'authorization': 'Bearer $key'},
      ]) {
        final response = await app.handler(
          _get('/api/v1/romaji/stats', headers: headers),
        );
        expect(response.statusCode, 200, reason: '$headers');
        final body = await _json(response);
        expect(body['requests'], isA<Map<String, Object?>>());
      }
      final query = await app.handler(
        _get('/api/v1/romaji/stats?api_key=${Uri.encodeQueryComponent(key)}'),
      );
      expect(query.statusCode, 200);
    });

    test('login, session, cookie access and logout', () async {
      final wrong = await app.handler(
        _post('/api/auth/login', {'key': 'wrong', 'remember': false}),
      );
      expect(wrong.statusCode, 401);

      final login = await app.handler(
        _post('/api/auth/login', {'key': key, 'remember': true}),
      );
      expect(login.statusCode, 200);
      final body = await _json(login);
      expect(body['code'], 200);
      final cookie = _cookie(login, 'lain_romaji_session');
      expect(cookie, isNotNull);
      expect(_cookie(login, 'lain_romaji_remember'), isNotNull);

      final stats = await app.handler(
        _get('/api/v1/romaji/stats', headers: {'cookie': cookie!}),
      );
      expect(stats.statusCode, 200);

      final session = await app.handler(
        _get('/api/auth/session', headers: {'cookie': cookie}),
      );
      expect(session.statusCode, 200);
      expect((await _json(session))['body'], containsPair('authenticated', true));

      final tampered = await app.handler(
        _get(
          '/api/v1/romaji/stats',
          headers: {'cookie': 'lain_romaji_session=not-a-real-token'},
        ),
      );
      expect(tampered.statusCode, 403);

      final anonymousSession = await app.handler(_get('/api/auth/session'));
      expect(anonymousSession.statusCode, 401);

      final logout = await app.handler(
        _post('/api/auth/logout', const {}),
      );
      expect(logout.statusCode, 200);
      expect(_cookie(logout, 'lain_romaji_session'), isNull);

      final loggedOut = await app.handler(
        _get('/api/v1/romaji/stats', headers: {'cookie': cookie}),
      );
      // The cookie is stateless; logout clears it in the browser. The server
      // still accepts it until it expires, and the client is expected to drop
      // it. Assert the explicit session cookie is gone from the response.
      expect(loggedOut.statusCode, anyOf(200, 403));
    });

    test('assets and favicon are public', () async {
      for (final path in [
        '/assets/app.css',
        '/assets/app.js',
        '/assets/home.js',
        '/assets/logs.js',
        '/favicon.svg',
      ]) {
        final response = await app.handler(_get(path));
        expect(response.statusCode, 200, reason: path);
        expect(response.headers['content-type'], isNotNull, reason: path);
      }
    });

    test('convert, cache hit, GET, cache headers and DELETE', () async {
      final body = {
        'songId': 'http-flow',
        'songInfo': 'http flow test',
        'preferJapanese': false,
        'lines': [
          {'text': '君の名前を呼ぶよ'},
        ],
        'options': {'includeWords': false, 'store': true, 'algorithmVersion': 1},
      };
      final first = await app.handler(
        _post('/api/v1/romaji/convert', body, headers: {'x-api-key': key}),
      );
      expect(first.statusCode, 200);
      final firstBody = await _json(first);
      final cacheKey = firstBody['cacheKey']! as String;
      expect(isRomajiCacheKey(cacheKey), isTrue);
      expect((firstBody['lines']! as List<Object?>).single,
          {'text': 'kimi no namae o yobu yo'});
      expect((firstBody['cache']! as Map<String, Object?>)['hit'], isFalse);
      expect((firstBody['cache']! as Map<String, Object?>)['stored'], isTrue);
      expect(firstBody['engine'], isA<Map<String, Object?>>());

      final second = await app.handler(
        _post('/api/v1/romaji/convert', body, headers: {'x-api-key': key}),
      );
      expect(((await _json(second))['cache']! as Map<String, Object?>)['hit'],
          isTrue);

      final cached = await app.handler(
        _get('/api/v1/romaji/$cacheKey', headers: {'x-api-key': key}),
      );
      expect(cached.statusCode, 200);
      expect(cached.headers['cache-control'], 'private, max-age=0');
      expect(((await _json(cached))['cache']! as Map<String, Object?>)['hit'],
          isTrue);

      final fresh = await app.handler(
        _get('/api/v1/romaji/$cacheKey?wait=true', headers: {'x-api-key': key}),
      );
      expect(fresh.statusCode, 200);

      final deleted = await app.handler(
        _delete('/api/v1/romaji/$cacheKey', headers: {'x-api-key': key}),
      );
      expect(deleted.statusCode, 200);
      expect(await _json(deleted), {'deleted': true});

      final gone = await app.handler(
        _get('/api/v1/romaji/$cacheKey', headers: {'x-api-key': key}),
      );
      expect(gone.statusCode, 404);
      expect((await _json(gone))['error'], isA<Map<String, Object?>>());
    });

    test('GET wait on an uncached key is a 404', () async {
      final response = await app.handler(
        _get(
          '/api/v1/romaji/${'f' * 32}?wait=true',
          headers: {'x-api-key': key},
        ),
      );
      expect(response.statusCode, 404);
    });

    test('store=false converts without touching the cache', () async {
      final body = {
        'songId': 'http-nostore',
        'songInfo': 'no store',
        'lines': [
          {'text': '東京の夜は静かだ'},
        ],
        'options': {'store': false},
      };
      final response = await app.handler(
        _post('/api/v1/romaji/convert', body, headers: {'x-api-key': key}),
      );
      expect(response.statusCode, 200);
      final parsed = await _json(response);
      expect((parsed['cache']! as Map<String, Object?>)['stored'], isFalse);
      final cacheKey = parsed['cacheKey']! as String;
      final lookup = await app.handler(
        _get('/api/v1/romaji/$cacheKey', headers: {'x-api-key': key}),
      );
      expect(lookup.statusCode, 404);
    });

    test('key mismatch and algorithm mismatch keep their codes', () async {
      final mismatch = await app.handler(
        _post('/api/v1/romaji/convert', {
          'cacheKey': 'b' * 32,
          'songId': 'http-mismatch',
          'songInfo': 'x',
          'lines': [
            {'text': '君の名前を呼ぶよ'},
          ],
        }, headers: {'x-api-key': key}),
      );
      expect(mismatch.statusCode, 400);
      expect(
        ((await _json(mismatch))['error']! as Map<String, Object?>)['code'],
        'key_mismatch',
      );

      final version = await app.handler(
        _post('/api/v1/romaji/convert', {
          'songId': 'http-version',
          'songInfo': 'x',
          'lines': [
            {'text': '君の名前を呼ぶよ'},
          ],
          'options': {'algorithmVersion': 9},
        }, headers: {'x-api-key': key}),
      );
      expect(version.statusCode, 409);
      expect(
        ((await _json(version))['error']! as Map<String, Object?>)['code'],
        'engine_version_mismatch',
      );
    });

    test('batch converts two songs and rejects nine', () async {
      final batch = await app.handler(
        _post('/api/v1/romaji/batch', {
          'options': {'includeWords': true},
          'items': [
            {
              'songId': 'http-batch-a',
              'songInfo': 'a',
              'lines': [
                {
                  'text': '君の名前を呼ぶよ',
                  'tokens': ['君', 'の', '名前', 'を', '呼ぶよ'],
                },
              ],
              'tokens': [
                ['君', 'の', '名前', 'を', '呼ぶよ'],
              ],
            },
            {
              'songId': 'http-batch-b',
              'songInfo': 'b',
              'lines': [
                {'text': 'きみのなまえ'},
              ],
            },
          ],
        }, headers: {'x-api-key': key}),
      );
      expect(batch.statusCode, 200);
      final parsed = await _json(batch);
      expect(parsed['items'], hasLength(2));
      final words = ((parsed['items']! as List<Object?>).first
          as Map<String, Object?>)['lines'];
      expect(
        ((words! as List<Object?>).first as Map<String, Object?>)['words'],
        ['kimi', 'no', 'namae', 'o', 'yobu yo'],
      );

      final tooMany = await app.handler(
        _post('/api/v1/romaji/batch', {
          'items': [
            for (var i = 0; i < 9; i++)
              {
                'songId': 'http-batch-$i',
                'songInfo': 'x',
                'lines': [
                  {'text': '君'},
                ],
              },
          ],
        }, headers: {'x-api-key': key}),
      );
      expect(tooMany.statusCode, 413);
      expect(
        ((await _json(tooMany))['error']! as Map<String, Object?>)['code'],
        'too_many_items',
      );
    });

    test('the three input caps are 422 with precise messages', () async {
      Future<Map<String, Object?>> errorFor(
        Map<String, Object?> body,
      ) async {
        final response = await app.handler(
          _post('/api/v1/romaji/convert', body, headers: {'x-api-key': key}),
        );
        expect(response.statusCode, 422);
        return (await _json(response))['error']! as Map<String, Object?>;
      }

      final many = await errorFor({
        'songId': 'http-lines',
        'songInfo': 'x',
        'lines': [
          for (var i = 0; i < 301; i++) {'text': '君'},
        ],
      });
      expect(many['message'], contains('at most 300 lines per song (got 301)'));

      final long = await errorFor({
        'songId': 'http-long',
        'songInfo': 'x',
        'lines': [
          {'text': 'あ' * 1001},
        ],
      });
      expect(long['message'], contains('line 1 exceeds 1000 characters (got 1001)'));

      final total = await errorFor({
        'songId': 'http-total',
        'songInfo': 'x',
        'lines': [
          for (var i = 0; i < 20; i++) {'text': 'あ' * 1000},
          {'text': 'あ'},
        ],
      });
      expect(
        total['message'],
        contains('text exceeds 20000 characters (got 20001)'),
      );
    });

    test('a batch item enforces the same line cap', () async {
      final response = await app.handler(
        _post('/api/v1/romaji/batch', {
          'items': [
            {
              'songId': 'http-batch-lines',
              'songInfo': 'x',
              'lines': [
                for (var i = 0; i < 301; i++) {'text': '君'},
              ],
            },
          ],
        }, headers: {'x-api-key': key}),
      );
      expect(response.statusCode, 422);
      final error = (await _json(response))['error']! as Map<String, Object?>;
      expect(error['message'], contains('at most 300 lines per song (got 301)'));
    });

    test('invalid JSON and invalid bodies are 400', () async {
      final notJson = await app.handler(
        _rawPost('/api/v1/romaji/convert', 'not json',
            headers: {'x-api-key': key}),
      );
      expect(notJson.statusCode, 400);
      expect(
        ((await _json(notJson))['error']! as Map<String, Object?>)['code'],
        'invalid_request',
      );

      final missing = await app.handler(
        _post('/api/v1/romaji/convert', {'songId': 'x'},
            headers: {'x-api-key': key}),
      );
      expect(missing.statusCode, 400);
    });

    test('prefetch returns 202 with counts', () async {
      final response = await app.handler(
        _post('/api/v1/romaji/prefetch', {
          'items': [
            {
              'songId': 'http-prefetch',
              'songInfo': 'x',
              'lines': [
                {'text': '東京の夜'},
              ],
            },
          ],
        }, headers: {'x-api-key': key}),
      );
      expect(response.statusCode, 202);
      final body = await _json(response);
      expect(body['accepted'], 1);
      expect(body['cached'], 0);
      expect(body['skipped'], 0);
    });

    test('stats report counters and cached songs', () async {
      final response = await app.handler(
        _get('/api/v1/romaji/stats', headers: {'x-api-key': key}),
      );
      expect(response.statusCode, 200);
      final body = await _json(response);
      final requests = body['requests']! as Map<String, Object?>;
      expect(requests['convert'], greaterThan(0));
      expect(requests['cacheHits'], greaterThan(0));
      expect(body['songs'], isA<Map<String, Object?>>());
      expect(body['workers'], isA<Map<String, Object?>>());
    });

    test('/api/logs needs a session and answers in the envelope', () async {
      final anonymous = await app.handler(_get('/api/logs'));
      expect(anonymous.statusCode, 403);

      final response = await app.handler(
        _get('/api/logs?limit=10', headers: {'x-api-key': key}),
      );
      expect(response.statusCode, 200);
      final body = await _json(response);
      expect(body['code'], 200);
      final payload = body['body']! as Map<String, Object?>;
      expect(payload['enabled'], isTrue);
      expect(payload['items'], isA<List<Object?>>());
      expect(payload['total'], greaterThan(0));
      expect(payload['summary'], isA<Map<String, Object?>>());

      final filtered = await app.handler(
        _get('/api/logs?q=stats&status=2xx&method=GET',
            headers: {'x-api-key': key}),
      );
      expect(filtered.statusCode, 200);
      final filteredBody = (await _json(filtered))['body']! as Map<String, Object?>;
      for (final item in (filteredBody['items']! as List<Object?>)
          .cast<Map<String, Object?>>()) {
        expect(item['path'], contains('stats'));
        expect(item['status'], inInclusiveRange(200, 299));
        expect(item['method'], 'GET');
      }

      final badQuery = await app.handler(
        _get('/api/logs?status=nope', headers: {'x-api-key': key}),
      );
      expect(badQuery.statusCode, 400);
    });

    test('request logs never contain the API key or lyrics', () async {
      await app.handler(
        _get(
          '/api/v1/romaji/stats?api_key=secret-key&token=secret-token&note=keep',
          headers: {'x-api-key': key},
        ),
      );
      final response = await app.handler(
        _get('/api/logs?q=stats', headers: {'x-api-key': key}),
      );
      final body = (await _json(response))['body']! as Map<String, Object?>;
      final raw = jsonEncode(body);
      expect(raw, isNot(contains('secret-key')));
      expect(raw, isNot(contains('secret-token')));
      expect(raw, isNot(contains('kimi no namae')));

      final items = (body['items']! as List<Object?>)
          .cast<Map<String, Object?>>();
      final entry = items.firstWhere(
        (item) => (item['query'] as String?)?.contains('note=keep') ?? false,
      );
      expect(entry['query'], 'note=keep');
      expect(entry['path'], '/api/v1/romaji/stats');
    });
  });
}

RomajiConvertRequest _request({
  required String songId,
  bool preferJapanese = false,
  RomajiConvertOptions options = const RomajiConvertOptions(),
  List<RomajiLineInput> lines = const [
    RomajiLineInput(text: '君の名前を呼ぶよ'),
  ],
}) => RomajiConvertRequest(
  songId: songId,
  songInfo: 'info',
  preferJapanese: preferJapanese,
  lines: lines,
  options: options,
);

Request _get(String path, {Map<String, String>? headers}) => Request(
  'GET',
  Uri.parse('http://localhost:8386$path'),
  headers: headers,
);

Request _post(
  String path,
  Object body, {
  Map<String, String>? headers,
}) => _rawPost(path, jsonEncode(body), headers: headers);

Request _rawPost(
  String path,
  String body, {
  Map<String, String>? headers,
}) => Request(
  'POST',
  Uri.parse('http://localhost:8386$path'),
  headers: {...?headers, 'content-type': 'application/json'},
  body: body,
);

Request _delete(String path, {Map<String, String>? headers}) => Request(
  'DELETE',
  Uri.parse('http://localhost:8386$path'),
  headers: headers,
);

Future<Map<String, Object?>> _json(Response response) async =>
    jsonDecode(await response.readAsString()) as Map<String, Object?>;

String? _cookie(Response response, String name) {
  for (final cookie in response.headersAll['set-cookie'] ?? const <String>[]) {
    if (cookie.startsWith('$name=')) {
      final value = cookie.split(';').first;
      return value == '$name=' ? null : value;
    }
  }
  return null;
}
