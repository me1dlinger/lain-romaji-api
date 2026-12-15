import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import 'app_config.dart';
import 'model/api_error.dart';
import 'router/romaji_router.dart';
import 'shared/api_key_auth.dart';
import 'shared/rate_limiter.dart';
import 'shared/request_log.dart';
import 'shared/response.dart';
import 'shared/service_info.dart';
import 'service/romaji_metrics.dart';
import 'service/romaji_pool.dart';
import 'service/romaji_service.dart';
import 'service/romaji_store.dart';
import 'web/common_js.dart';
import 'web/docs_page.dart';
import 'web/home_page.dart';
import 'web/login_page.dart';
import 'web/logs_page.dart';
import 'web/logs_view.dart';
import 'web/theme.dart';

/// The HTTP application: the romaji API, the converter console, the request
/// log and the API reference.
class LainRomajiApi {
  LainRomajiApi._(
    this.config,
    this.store,
    this.pool,
    this.service,
    this.auth,
    this.limiter,
    this.loginLimiter,
    this.requestLog,
    this._ownsPool,
  );

  factory LainRomajiApi({
    required AppConfig config,
    RomajiStore? store,
    RomajiWorkerPool? pool,
    RomajiMetrics? metrics,
    ApiKeyAuth? auth,
    RateLimiter? limiter,
    RateLimiter? loginLimiter,
    RequestLogStore? requestLog,
    bool? requestLogEnabled,
  }) {
    final cache =
        store ??
        RomajiStore(
          file: File(config.cachePath),
          engineVersion: 1,
          maxEntries: config.cacheMaxSongs,
          maxBytes: config.cacheMaxBytes,
        );
    final workerPool =
        pool ??
        RomajiWorkerPool(
          workerCount: config.workers,
          maxQueue: config.maxQueue,
          requestTimeout: Duration(milliseconds: config.requestTimeoutMs),
          minFreeMemoryBytes: config.minFreeMemoryMb * 1024 * 1024,
        );
    final logEnabled = requestLogEnabled ?? config.requestLogEnabled;
    return LainRomajiApi._(
      config,
      cache,
      workerPool,
      RomajiService(
        store: cache,
        pool: workerPool,
        metrics: metrics ?? RomajiMetrics(),
        verifyKeys: config.verifyCacheKey,
      ),
      auth ??
          ApiKeyAuth(
            key: config.apiKey,
            cookiePrefix: 'lain_romaji',
          ),
      limiter ?? RateLimiter(limit: config.rateLimitPerMinute),
      loginLimiter ?? RateLimiter(limit: 10),
      requestLog ??
          (logEnabled && config.requestLogPath.isNotEmpty
              ? RequestLogStore(
                  file: File(config.requestLogPath),
                  retentionDays: config.requestLogRetentionDays,
                )
              : null),
      pool == null,
    );
  }

  final AppConfig config;
  final RomajiStore store;
  final RomajiWorkerPool pool;
  final RomajiService service;
  final ApiKeyAuth auth;
  final RateLimiter limiter;
  final RateLimiter loginLimiter;
  final RequestLogStore? requestLog;
  final bool _ownsPool;

  var _engineStarted = false;

  /// Opens the cache and the request log. The HTTP server can bind right after
  /// this; the conversion engine warms up in the background.
  Future<void> start() async {
    await store.open();
    await requestLog?.open();
  }

  /// Loads the dictionary in every worker. `/health` answers 503 until done.
  Future<void> warmUp() async {
    if (_engineStarted) {
      return;
    }
    _engineStarted = true;
    try {
      await pool.start();
      final memory = pool.memory;
      final budget = memory == null
          ? ''
          : ', available ${memory.availableMb} MB'
                '${memory.limitBytes > 0 ? ', limit ${memory.limitMb} MB' : ''}';
      if (pool.isReady) {
        stderrLog(
          'engine ready (${pool.workerTotal} workers, '
          'rss ${memory?.rssMb ?? 0} MB$budget)',
        );
      } else {
        stderrLog('engine idle: ${pool.engineState}$budget');
      }
    } catch (error) {
      stderrLog('engine failed to start: ${error.runtimeType}');
    }
  }

  Future<void> dispose() async {
    if (_ownsPool) {
      await pool.dispose();
    }
    store.close();
    requestLog?.close();
  }

  Handler get handler {
    final api = RomajiApiRouter(service: service, pool: pool).handler;
    final router = Router()
      ..get('/assets/app.css', (Request request) => _asset(appCss, 'text/css'))
      ..get('/assets/app.js', (Request request) => _asset(appJs, 'application/javascript'))
      ..get('/assets/home.js', (Request request) => _asset(homeJs, 'application/javascript'))
      ..get('/assets/docs.js', (Request request) => _asset(docsJs, 'application/javascript'))
      ..get('/assets/logs.js', (Request request) => _asset(logsJs, 'application/javascript'))
      ..get('/assets/favicon.svg', _favicon)
      ..get('/favicon.svg', _favicon)
      ..get('/health', _health)
      ..get('/', _homePage)
      ..get('/logs', _logsPage)
      ..get('/docs', _docsPage)
      ..post('/api/auth/login', _authLogin)
      ..post('/api/auth/logout', _authLogout)
      ..get('/api/auth/session', _authSession)
      ..get('/api/logs', (Request request) => _authGuarded(request, _logs))
      ..all('/api/v1/<ignored|.*>', (Request request) => api(request));
    return const Pipeline()
        .addMiddleware(_cors())
        .addMiddleware(_requestLogging())
        .addMiddleware(_apiAuth())
        .addMiddleware(_errors())
        .addHandler(router.call);
  }

  // ---- pages ---------------------------------------------------------------

  Response _html(String html) => Response.ok(
    html,
    headers: {
      'Content-Type': 'text/html; charset=utf-8',
      'Cache-Control': 'no-cache',
    },
  );

  Response _asset(String body, String mime) => Response.ok(
    body,
    headers: {
      'Content-Type': '$mime; charset=utf-8',
      'Cache-Control': 'public, max-age=60',
    },
  );

  Response _favicon(Request request) => Response.ok(
    faviconSvg,
    headers: {
      'Content-Type': 'image/svg+xml; charset=utf-8',
      'Cache-Control': 'public, max-age=86400',
    },
  );

  Response _homePage(Request request) => _page(request, renderHomePage);

  Response _logsPage(Request request) => _page(request, renderLogsPage);

  Response _docsPage(Request request) {
    if (!auth.isAuthenticated(request)) {
      return _html(renderLoginPage(returnTo: _returnTarget(request)));
    }
    final file = File('docs/API.md');
    if (!file.existsSync()) {
      return Response.notFound(
        'API 文档位于仓库的 docs/API.md',
        headers: const {'Content-Type': 'text/plain; charset=utf-8'},
      );
    }
    final markdown = file.readAsStringSync();
    if (param(request, 'raw') == '1') {
      return _pageResponse(
        request,
        () => Response.ok(
          markdown,
          headers: const {
            'Content-Type': 'text/markdown; charset=utf-8',
            'Cache-Control': 'no-cache',
          },
        ),
      );
    }
    return _page(
      request,
      () => renderDocsPage(markdown: markdown, version: serviceVersion),
    );
  }

  /// The login target: the requested path with its query, so a signed-out
  /// visitor lands back where they started.
  String _returnTarget(Request request) {
    final uri = request.requestedUri;
    if (uri.path.isEmpty) {
      return '/';
    }
    return uri.hasQuery ? '${uri.path}?${uri.query}' : uri.path;
  }

  Response _page(Request request, String Function() render) =>
      _pageResponse(request, () => _html(render()));

  Response _pageResponse(Request request, Response Function() render) {
    if (!auth.isAuthenticated(request)) {
      return _html(renderLoginPage(returnTo: _returnTarget(request)));
    }
    final renewal = auth.renewalCookies(request);
    final response = render();
    return renewal.isEmpty ? response : _withCookies(response, renewal);
  }

  Response _health(Request request) {
    final ready = pool.isReady;
    return jsonResponse(
      service.healthJson(
        version: serviceVersion,
        dictionaryHash: pool.dictionaryHash ?? 'sha256:unavailable',
        ready: ready,
      ),
      status: ready ? 200 : 503,
    ).change(headers: {'Cache-Control': 'no-store'});
  }

  // ---- auth ----------------------------------------------------------------

  Future<Response> _authLogin(Request request) async {
    final retryAfter = loginLimiter.check(clientAddress(request));
    if (retryAfter != null) {
      return failure(
        429,
        '尝试过于频繁',
      ).change(headers: {'Retry-After': '$retryAfter'});
    }
    Object? raw;
    try {
      raw = jsonDecode(await request.readAsString());
    } catch (_) {
      return failure(400, 'body must be JSON');
    }
    if (raw is! Map) {
      return failure(400, 'body must be a JSON object');
    }
    final key = raw['key']?.toString().trim() ?? '';
    final remember = raw['remember'] == true;
    if (key.isEmpty) {
      return failure(400, '密钥不能为空');
    }
    if (!auth.verifyKey(key)) {
      return failure(401, '密钥不正确');
    }
    final expiresAt = DateTime.now().add(auth.sessionTtl).toUtc();
    return _withCookies(
      jsonResponse(
        envelope({
          'authenticated': true,
          'expiresAt': expiresAt.toIso8601String(),
        }),
        status: 200,
      ),
      auth.loginCookies(request, remember: remember),
    );
  }

  Future<Response> _authLogout(Request request) async => _withCookies(
    jsonResponse(envelope({'authenticated': false}), status: 200),
    auth.logoutCookies(),
  );

  Future<Response> _authSession(Request request) async {
    final expiry = auth.sessionExpiryOf(request);
    if (expiry != null) {
      return jsonResponse(
        envelope({
          'authenticated': true,
          'expiresAt': expiry.toIso8601String(),
        }),
        status: 200,
      );
    }
    if (auth.rememberExpiryOf(request) != null) {
      final renewed = DateTime.now().add(auth.sessionTtl).toUtc();
      return _withCookies(
        jsonResponse(
          envelope({
            'authenticated': true,
            'expiresAt': renewed.toIso8601String(),
          }),
          status: 200,
        ),
        auth.renewalCookies(request),
      );
    }
    return jsonResponse(envelope({'authenticated': false}), status: 401);
  }

  Response _withCookies(Response response, List<String> cookies) =>
      response.change(headers: {'set-cookie': cookies});

  // ---- logs ----------------------------------------------------------------

  Future<Response> _logs(Request request) async {
    final limit = intParam(request, 'limit', fallback: 50, min: 1, max: 200);
    final offset = intParam(request, 'offset', fallback: 0, min: 0, max: 1000000);
    final q = param(request, 'q');
    final status = param(request, 'status');
    if (status != null &&
        !RegExp(r'^[1-5]xx$').hasMatch(status) &&
        int.tryParse(status) == null) {
      return failure(400, 'status must be an HTTP code or 2xx..5xx');
    }
    final rawMethod = param(request, 'method')?.toUpperCase();
    if (rawMethod != null &&
        !const ['GET', 'POST', 'PUT', 'DELETE', 'OPTIONS'].contains(rawMethod)) {
      return failure(400, 'method must be an HTTP method');
    }
    bool? ok;
    final rawOk = param(request, 'ok');
    if (rawOk != null) {
      if (const ['1', 'true', 'yes'].contains(rawOk.toLowerCase())) {
        ok = true;
      } else if (const ['0', 'false', 'no'].contains(rawOk.toLowerCase())) {
        ok = false;
      } else {
        return failure(400, 'ok must be true or false');
      }
    }
    DateTime? since;
    final rawSince = param(request, 'since');
    if (rawSince != null) {
      since = DateTime.tryParse(rawSince);
      if (since == null) {
        return failure(400, 'since must be an ISO-8601 timestamp');
      }
    }
    final store = requestLog;
    if (store == null) {
      return jsonResponse(
        envelope({
          'enabled': false,
          'items': const [],
          'total': 0,
          'limit': limit,
          'offset': offset,
          'summary': {
            'total': 0,
            'success': 0,
            'failed': 0,
            'successRate': 0.0,
            'avgDurationMs': 0.0,
            'maxDurationMs': 0,
          },
        }),
        status: 200,
      );
    }
    return jsonResponse(
      envelope(
        store.query(
          limit: limit,
          offset: offset,
          q: q,
          status: status,
          method: rawMethod,
          ok: ok,
          since: since,
        ),
      ),
      status: 200,
    );
  }

  // ---- guards and middleware ----------------------------------------------

  Future<Response> _authGuarded(
    Request request,
    Future<Response> Function(Request request) body,
  ) async {
    if (auth.enabled && !auth.isAuthenticated(request)) {
      return failure(403, 'invalid api key');
    }
    return body(request);
  }

  Middleware _apiAuth() {
    return (inner) => (request) async {
      final path = request.requestedUri.path;
      if (!path.startsWith('/api/v1/') || path == '/api/v1/health') {
        return inner(request);
      }
      if (auth.enabled && !auth.isAuthenticated(request)) {
        return failure(403, 'invalid api key');
      }
      final retryAfter = limiter.check(clientAddress(request));
      if (retryAfter != null) {
        return failure(
          429,
          'rate limited',
        ).change(headers: {'Retry-After': '$retryAfter'});
      }
      return inner(request);
    };
  }

  Middleware _cors() {
    return (inner) => (request) async {
      if (request.method == 'OPTIONS') {
        return Response.ok('', headers: apiHeaders);
      }
      final response = await inner(request);
      return response.change(
        headers: {
          ...response.headersAll,
          'Access-Control-Allow-Origin': '*',
          'Access-Control-Allow-Methods': 'GET, POST, PUT, OPTIONS',
          'Access-Control-Allow-Headers': '*',
        },
      );
    };
  }

  Middleware _requestLogging() {
    return (inner) => (request) async {
      final watch = Stopwatch()..start();
      Response response;
      try {
        response = await inner(request);
      } catch (_) {
        watch.stop();
        _writeRequestLog(request, 500, watch.elapsedMilliseconds);
        rethrow;
      }
      watch.stop();
      _writeRequestLog(request, response.statusCode, watch.elapsedMilliseconds);
      return response;
    };
  }

  void _writeRequestLog(Request request, int status, int durationMs) {
    final log = requestLog;
    if (log == null || !log.enabled) {
      return;
    }
    final path = request.requestedUri.path;
    if (!path.startsWith('/api/') ||
        path.startsWith('/api/auth/') ||
        path.startsWith('/api/logs')) {
      return;
    }
    final params = Map<String, String>.from(request.requestedUri.queryParameters)
      ..remove('api_key')
      ..remove('apikey')
      ..remove('token')
      ..remove('key');
    var query = params.isEmpty ? '' : Uri(queryParameters: params).query;
    if (query.length > 500) {
      query = query.substring(0, 500);
    }
    try {
      log.record(
        at: DateTime.now(),
        method: request.method,
        path: path,
        query: query,
        ip: clientAddress(request),
        status: status,
        durationMs: durationMs,
        userAgent: request.headers['user-agent'] ?? '',
      );
    } catch (error) {
      stderrLog('request log failed: ${error.runtimeType}');
    }
  }

  Middleware _errors() {
    return (inner) => (request) async {
      try {
        return await inner(request);
      } on ApiError catch (error) {
        final path = request.requestedUri.path;
        if (path.startsWith('/api/v1/')) {
          return jsonResponse(
            errorBody(
              code: error.code,
              message: error.message,
              retryable: error.retryable,
              requestId: _requestId(),
            ),
            status: error.status,
          );
        }
        return failure(error.status, error.message);
      } catch (error, stack) {
        stderrLog(
          '${request.requestedUri.path} failed with ${error.runtimeType}\n$stack',
        );
        if (request.requestedUri.path.startsWith('/api/v1/')) {
          return jsonResponse(
            errorBody(
              code: 'internal',
              message: 'internal error',
              retryable: true,
              requestId: _requestId(),
            ),
            status: 500,
          );
        }
        return failure(500, 'internal error');
      }
    };
  }

  String _requestId() =>
      DateTime.now().microsecondsSinceEpoch.toRadixString(16);
}
