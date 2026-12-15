/// The orchestration layer: cache reads and writes, single-flight, prefetch,
/// statistics. The engine pool and the SQLite store know nothing about HTTP.
library;

import 'dart:async';
import 'dart:io';

import '../model/api_error.dart';
import '../model/romaji_request.dart';
import '../model/romaji_result.dart';
import 'romaji_key.dart';
import 'romaji_metrics.dart';
import 'romaji_pool.dart';
import 'romaji_store.dart';

/// Counts returned by a prefetch request.
class PrefetchOutcome {
  const PrefetchOutcome({
    required this.accepted,
    required this.cached,
    required this.skipped,
  });

  final int accepted;
  final int cached;
  final int skipped;

  Map<String, Object?> toJson() => {
    'accepted': accepted,
    'cached': cached,
    'skipped': skipped,
  };
}

class RomajiService {
  RomajiService({
    required this.store,
    required this.pool,
    required this.metrics,
    this.verifyKeys = true,
  });

  final RomajiStore store;
  final RomajiWorkerPool pool;
  final RomajiMetrics metrics;

  /// When true, a supplied `cacheKey` must match the lyrics it is attached to.
  final bool verifyKeys;

  final Map<String, Future<RomajiConversionResult>> _inFlight = {};

  /// Number of conversions currently in flight (single-flight groups).
  int get inFlightCount => _inFlight.length;

  /// Applies the version and key rules shared by every conversion entry point.
  String resolveKey(RomajiConvertRequest request) {
    final version = request.options.algorithmVersion;
    if (version != null && version != romajiAlgorithmVersion) {
      throw ApiError(
        status: 409,
        code: 'engine_version_mismatch',
        message: 'algorithmVersion $version is not served; this service speaks '
            'version $romajiAlgorithmVersion',
      );
    }
    final derived = request.deriveCacheKey();
    final supplied = request.cacheKey;
    if (supplied == null) {
      return derived;
    }
    if (verifyKeys && supplied != derived) {
      throw const ApiError(
        status: 400,
        code: 'key_mismatch',
        message: 'cacheKey does not match the supplied lyrics',
      );
    }
    return supplied;
  }

  /// Cache-only lookup for `GET /api/v1/romaji/{cacheKey}`.
  RomajiConversionResult? lookup(String cacheKey) {
    if (!store.enabled) {
      return null;
    }
    final entry = store.get(cacheKey);
    if (entry == null) {
      metrics.recordLookup(hit: false);
      return null;
    }
    final result = RomajiConversionResult.fromPayload(
      cacheKey: cacheKey,
      payload: entry.payload,
      elapsedMs: 0,
    );
    if (result == null) {
      return null;
    }
    metrics.recordLookup(hit: true);
    return result;
  }

  /// True when a conversion for [cacheKey] is running right now.
  bool isInFlight(String cacheKey) => _inFlight.containsKey(cacheKey);

  /// Joins an in-flight conversion, used by `GET ...?wait=true`. A GET cannot
  /// synthesize lyrics, so it can only wait for work another request started.
  Future<RomajiConversionResult?> joinInFlight(
    String cacheKey, {
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final pending = _inFlight[cacheKey];
    if (pending == null) {
      return null;
    }
    try {
      return await pending.timeout(timeout);
    } on TimeoutException {
      metrics.recordTimeout();
      throw const ApiError(
        status: 504,
        code: 'engine_timeout',
        message: 'conversion exceeded the time limit',
        retryable: true,
      );
    }
  }

  /// Converts one song. Reads and writes the cache unless `store=false`.
  ///
  /// The cache is consulted before the engine: a stored song is served even
  /// while the pool is warming up or has stopped for lack of memory, so a
  /// retry costs nothing on a busy host.
  Future<RomajiConversionResult> convert(RomajiConvertRequest request) async {
    final started = Stopwatch()..start();
    final cacheKey = resolveKey(request);
    final persist = request.options.store && store.enabled;
    if (persist) {
      final entry = store.get(cacheKey);
      if (entry != null) {
        final cached = RomajiConversionResult.fromPayload(
          cacheKey: cacheKey,
          payload: entry.payload,
          elapsedMs: started.elapsedMilliseconds,
        );
        metrics.recordLookup(hit: true);
        if (cached != null) {
          return cached;
        }
      } else {
        metrics.recordLookup(hit: false);
      }
    }
    if (!pool.isReady) {
      throw ApiError(
        status: 503,
        code: 'engine_unavailable',
        message: pool.memoryBlocked
            ? 'the conversion engine is idle because the host is low on memory'
            : 'the conversion engine is still warming up',
        retryable: true,
      );
    }
    final pending = _inFlight[cacheKey];
    if (pending != null) {
      return pending;
    }
    return _startConversion(request, cacheKey, persist: persist);
  }

  Future<RomajiConversionResult> _startConversion(
    RomajiConvertRequest request,
    String cacheKey, {
    required bool persist,
  }) {
    final existing = _inFlight[cacheKey];
    if (existing != null) {
      return existing;
    }
    final completer = Completer<RomajiConversionResult>();
    _inFlight[cacheKey] = completer.future;
    _convertOnce(request, cacheKey, persist: persist).then(
      (value) {
        _inFlight.remove(cacheKey);
        if (!completer.isCompleted) {
          completer.complete(value);
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        _inFlight.remove(cacheKey);
        if (error is ApiError && error.code == 'engine_timeout') {
          metrics.recordTimeout();
        }
        if (!completer.isCompleted) {
          completer.completeError(error, stackTrace);
        }
      },
    );
    return completer.future;
  }

  Future<RomajiConversionResult> _convertOnce(
    RomajiConvertRequest request,
    String cacheKey, {
    required bool persist,
  }) async {
    final started = Stopwatch()..start();
    final converted = await pool.convert(
      lines: request.lines,
      preferJapanese: request.preferJapanese,
      includeWords: request.options.includeWords,
    );
    final result = RomajiConversionResult(
      cacheKey: cacheKey,
      lines: converted.lines,
      failures: converted.failures,
      hit: false,
      stored: persist,
      elapsedMs: started.elapsedMilliseconds,
    );
    metrics.recordConvert(converted.convertMs);
    if (persist) {
      store.put(cacheKey, result.toPayload());
    }
    return result;
  }

  /// Converts every item of a batch concurrently. Each item keeps its own
  /// cache key and cache metadata.
  Future<List<RomajiConversionResult>> convertBatch(
    RomajiBatchRequest batch,
    RomajiConvertOptions options,
  ) => Future.wait([
    for (final item in batch.items) convert(item.toRequest(options)),
  ]);

  /// Starts asynchronous conversions for uncached items and returns at once.
  PrefetchOutcome prefetch(
    List<RomajiBatchItem> items,
    RomajiConvertOptions options,
  ) {
    if (!pool.isReady) {
      throw const ApiError(
        status: 503,
        code: 'engine_unavailable',
        message: 'the conversion engine is still warming up',
      );
    }
    var accepted = 0;
    var cached = 0;
    var skipped = 0;
    for (final item in items) {
      final request = item.toRequest(options);
      final cacheKey = resolveKey(request);
      if (store.enabled && store.get(cacheKey) != null) {
        metrics.recordLookup(hit: true);
        cached++;
        continue;
      }
      if (_inFlight.containsKey(cacheKey)) {
        skipped++;
        continue;
      }
      accepted++;
      metrics.recordPrefetch();
      final future = _startConversion(request, cacheKey, persist: true);
      unawaited(
        future.then<void>((_) {}, onError: (Object error) {
          // Background work: the client polls or retries later.
          if (error is ApiError) {
            stderrLog('prefetch failed: ${error.code}');
          }
        }),
      );
    }
    return PrefetchOutcome(
      accepted: accepted,
      cached: cached,
      skipped: skipped,
    );
  }

  /// Returns true when a cached row was removed.
  bool delete(String cacheKey) {
    final removed = store.delete(cacheKey);
    if (removed) {
      metrics.recordLookup(hit: false);
    }
    return removed;
  }

  Map<String, Object?> statsJson() => {
    'requests': {
      'convert': metrics.convertRequests,
      'cacheHits': metrics.cacheHits,
      'prefetch': metrics.prefetchRequests,
    },
    'engine': {
      'avgConvertMs': metrics.avgConvertMs,
      'p95ConvertMs': metrics.p95ConvertMs,
      'timeouts': metrics.timeouts,
    },
    'songs': {'cached': store.entries, 'bytes': store.bytes},
    'workers': {
      'count': pool.workerTotal,
      'busy': pool.busyWorkers,
      'queue': pool.pendingJobs,
    },
  };

  /// Body of `/api/v1/health`, also served (with 503) before warm-up.
  Map<String, Object?> healthJson({
    required String version,
    required String dictionaryHash,
    required bool ready,
  }) => {
    'ok': ready,
    'version': version,
    'engine': {
      'name': romajiEngineName,
      'version': romajiEngineVersion,
      'dictionary': romajiDictionaryName,
      'dictionaryHash': dictionaryHash,
      'algorithmVersion': romajiAlgorithmVersion,
    },
    'cache': {
      'entries': store.entries,
      'bytes': store.bytes,
      'hitRateLastHour': metrics.hitRateLastHour,
    },
    'queue': {'pending': pool.pendingJobs, 'workers': pool.workerTotal},
    'workers': pool.workerTotal,
    'workersReady': pool.readyWorkers,
    'queueDepth': pool.pendingJobs,
    'rssBytes': ProcessInfo.currentRss,
    'engineState': pool.engineState,
    'memory': {
      'rssBytes': pool.memory?.rssBytes ?? ProcessInfo.currentRss,
      'availableBytes': pool.memory?.availableBytes ?? 0,
      'limitBytes': pool.memory?.limitBytes ?? 0,
      'minFreeBytes': pool.minFreeMemoryBytes,
      'workerBytes': pool.workerMemoryBytes,
      'blocked': pool.memoryBlocked,
    },
  };
}

void stderrLog(String message) {
  // Codes and counts only; never request text.
  stderr.writeln('[romaji] $message');
}
