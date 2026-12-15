/// The `/api/v1/romaji` endpoints, shaped exactly as the App's `RomajiApi`
/// client expects them: top-level fields, `lines` aligned with the request,
/// and errors as `{"error": {...}}` rather than the console's envelope.
library;

import 'dart:convert';
import 'dart:math';

import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../model/api_error.dart';
import '../model/romaji_request.dart';
import '../shared/response.dart';
import '../shared/service_info.dart';
import '../service/romaji_key.dart';
import '../service/romaji_pool.dart';
import '../service/romaji_service.dart';

class RomajiApiRouter {
  RomajiApiRouter({required this.service, required this.pool});

  final RomajiService service;
  final RomajiWorkerPool pool;
  final Random _random = Random.secure();

  Handler get handler {
    final router = Router()
      ..get('/api/v1/health', _health)
      ..post('/api/v1/romaji/convert', _convert)
      ..post('/api/v1/romaji/batch', _batch)
      ..post('/api/v1/romaji/prefetch', _prefetch)
      ..get('/api/v1/romaji/stats', _stats)
      ..get('/api/v1/romaji/<cacheKey>', _getCached)
      ..delete('/api/v1/romaji/<cacheKey>', _deleteCached);
    return router.call;
  }

  // ---- endpoints ----------------------------------------------------------

  Response _health(Request request) {
    final ready = pool.isReady;
    final body = service.healthJson(
      version: serviceVersion,
      dictionaryHash: pool.dictionaryHash ?? 'sha256:unavailable',
      ready: ready,
    );
    return _json(body, status: ready ? 200 : 503);
  }

  Future<Response> _convert(Request request) async {
    try {
      final json = await _readObject(request);
      final converted = await service.convert(RomajiConvertRequest.fromJson(json));
      return _json(
        converted.toJson(dictionaryHash: _dictionaryHash),
        headers: const {'Cache-Control': 'no-store'},
      );
    } on ApiError catch (error) {
      return _error(error);
    } catch (error, stack) {
      _logFailure(request, error, stack);
      return _error(
        ApiError(
          status: 500,
          code: 'internal',
          message: 'conversion failed',
          retryable: true,
        ),
      );
    }
  }

  Future<Response> _batch(Request request) async {
    try {
      final json = await _readObject(request);
      final batch = RomajiBatchRequest.fromJson(json);
      final options = json['options'] is Map
          ? RomajiConvertOptions.fromJson(
              Map<String, Object?>.from(json['options'] as Map),
            )
          : const RomajiConvertOptions();
      final results = await service.convertBatch(batch, options);
      return _json({
        'items': [
          for (final result in results)
            result.toJson(dictionaryHash: _dictionaryHash),
        ],
      });
    } on ApiError catch (error) {
      return _error(error);
    } catch (error, stack) {
      _logFailure(request, error, stack);
      return _error(
        ApiError(
          status: 500,
          code: 'internal',
          message: 'batch conversion failed',
          retryable: true,
        ),
      );
    }
  }

  Future<Response> _prefetch(Request request) async {
    try {
      final json = await _readObject(request);
      final batch = RomajiBatchRequest.fromJson(json);
      final options = json['options'] is Map
          ? RomajiConvertOptions.fromJson(
              Map<String, Object?>.from(json['options'] as Map),
            )
          : const RomajiConvertOptions();
      final outcome = service.prefetch(batch.items, options);
      return _json(outcome.toJson(), status: 202);
    } on ApiError catch (error) {
      return _error(error);
    } catch (error, stack) {
      _logFailure(request, error, stack);
      return _error(
        ApiError(
          status: 500,
          code: 'internal',
          message: 'prefetch failed',
          retryable: true,
        ),
      );
    }
  }

  Response _stats(Request request) => _json(service.statsJson());

  Future<Response> _getCached(Request request, String cacheKey) async {
    if (!isRomajiCacheKey(cacheKey)) {
      return _error(
        const ApiError(
          status: 400,
          code: 'invalid_request',
          message: 'cacheKey must be 32 lowercase hex characters',
        ),
      );
    }
    final hit = service.lookup(cacheKey);
    if (hit != null) {
      return _json(
        hit.toJson(dictionaryHash: _dictionaryHash),
        headers: const {'Cache-Control': 'private, max-age=0'},
      );
    }
    if (boolParam(request, 'wait', fallback: false)) {
      final waited = await service.joinInFlight(cacheKey);
      if (waited != null) {
        return _json(
          waited.toJson(dictionaryHash: _dictionaryHash),
          headers: const {'Cache-Control': 'private, max-age=0'},
        );
      }
    }
    return _error(
      const ApiError(
        status: 404,
        code: 'not_found',
        message: 'no cached conversion for that key',
      ),
      headers: const {'Cache-Control': 'private, max-age=0'},
    );
  }

  Future<Response> _deleteCached(Request request, String cacheKey) async {
    if (!isRomajiCacheKey(cacheKey)) {
      return _error(
        const ApiError(
          status: 400,
          code: 'invalid_request',
          message: 'cacheKey must be 32 lowercase hex characters',
        ),
      );
    }
    service.delete(cacheKey);
    return _json({'deleted': true});
  }

  // ---- helpers ------------------------------------------------------------

  String get _dictionaryHash => pool.dictionaryHash ?? 'sha256:unavailable';

  Future<Map<String, Object?>> _readObject(Request request) async {
    final declared = request.contentLength;
    if (declared != null && declared > romajiMaxBodyBytes) {
      throw const ApiError(
        status: 413,
        code: 'too_many_items',
        message: 'request body exceeds the text budget',
      );
    }
    final text = await request.readAsString();
    if (utf8.encode(text).length > romajiMaxBodyBytes) {
      throw const ApiError(
        status: 413,
        code: 'too_many_items',
        message: 'request body exceeds the text budget',
      );
    }
    Object? raw;
    try {
      raw = jsonDecode(text);
    } on FormatException {
      throw const ApiError(
        status: 400,
        code: 'invalid_request',
        message: 'body must be JSON',
      );
    }
    if (raw is! Map) {
      throw const ApiError(
        status: 400,
        code: 'invalid_request',
        message: 'body must be a JSON object',
      );
    }
    return Map<String, Object?>.from(raw);
  }

  Response _json(
    Object? body, {
    int status = 200,
    Map<String, String>? headers,
  }) => Response(
    status,
    body: jsonEncode(body),
    headers: {...apiHeaders, ...?headers},
  );

  Response _error(ApiError error, {Map<String, String>? headers}) => _json(
    errorBody(
      code: error.code,
      message: error.message,
      retryable: error.retryable,
      requestId: _requestId(),
    ),
    status: error.status,
    headers: headers,
  );

  void _logFailure(Request request, Object error, StackTrace stack) {
    // Path and error type only: request bodies never reach the log.
    stderrLog(
      '${request.requestedUri.path} failed with ${error.runtimeType}\n$stack',
    );
  }

  String _requestId() {
    final bytes = List<int>.generate(8, (_) => _random.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }
}
