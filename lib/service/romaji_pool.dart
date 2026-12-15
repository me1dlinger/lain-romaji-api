/// A pool of conversion isolates with two-level priority, a bounded queue and a
/// hard per-request ceiling.
///
/// The HTTP isolate only routes and caches; every dictionary load and every
/// Kuroshiro call happens inside one of these workers, so a slow song never
/// blocks the event loop.
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import '../model/api_error.dart';
import '../model/romaji_request.dart';
import '../model/romaji_result.dart';
import 'romaji_dictionary.dart';
import 'romaji_worker.dart';

/// User-initiated work runs before prefetch.
const int romajiPriorityUser = 0;
const int romajiPriorityPrefetch = 1;

/// The result of one worker conversion.
class RomajiPoolResult {
  const RomajiPoolResult({
    required this.lines,
    required this.failures,
    required this.convertMs,
  });

  final List<RomajiLineResult?> lines;
  final int failures;
  final int convertMs;
}

class _Job {
  _Job({
    required this.id,
    required this.lines,
    required this.preferJapanese,
    required this.includeWords,
    required this.priority,
    required this.completer,
  });

  final int id;
  final List<RomajiLineInput> lines;
  final bool preferJapanese;
  final bool includeWords;
  final int priority;
  final Completer<RomajiPoolResult> completer;
  Timer? timer;
}

class _Slot {
  _Slot({
    required this.isolate,
    required this.inbox,
    required this.replies,
    required this.exitPort,
  });

  final Isolate isolate;
  final SendPort inbox;
  final ReceivePort replies;
  final ReceivePort exitPort;
  final Completer<void> readyCompleter = Completer<void>();
  bool ready = false;
  bool dead = false;
  int? jobId;
}

/// Isolate pool. One instance per process, created by the app.
class RomajiWorkerPool {
  RomajiWorkerPool({
    required this.workerCount,
    this.maxQueue = 64,
    this.requestTimeout = const Duration(seconds: 15),
  });

  final int workerCount;
  final int maxQueue;
  final Duration requestTimeout;

  final List<_Slot> _slots = [];
  final List<_Job> _pending = [];
  final Map<int, _Job> _jobs = {};
  int _nextJobId = 1;
  bool _shuttingDown = false;
  String? _dictionaryHash;

  /// `sha256:...` of the embedded IPADIC payloads, known once [start] ran.
  String? get dictionaryHash => _dictionaryHash;

  bool get isReady => _slots.any((slot) => slot.ready && !slot.dead);

  int get workerTotal => _slots.length;

  int get busyWorkers => _slots.where((slot) => slot.jobId != null).length;

  int get pendingJobs => _pending.length;

  /// Loads the dictionary in every worker and warms it up. Completes when each
  /// slot either became ready or failed; readiness needs at least one slot.
  Future<void> start() async {
    _shuttingDown = false;
    _dictionaryHash ??= computeDictionaryHash();
    await Future.wait([
      for (var i = 0; i < workerCount; i++) _startOne(),
    ]);
    if (!isReady) {
      throw StateError('no romaji worker became ready');
    }
  }

  Future<void> _startOne() async {
    final slot = await _spawn();
    if (slot == null) {
      _log('worker failed to start');
      return;
    }
    _slots.add(slot);
    try {
      await slot.readyCompleter.future.timeout(const Duration(seconds: 180));
    } on Object catch (error) {
      _log('worker not ready: $error');
      _dropSlot(slot, kill: true);
    }
  }

  Future<_Slot?> _spawn() async {
    final handshake = ReceivePort();
    final exitPort = ReceivePort();
    Isolate isolate;
    try {
      isolate = await Isolate.spawn(
        romajiWorkerMain,
        handshake.sendPort,
        onExit: exitPort.sendPort,
      );
    } on Object {
      handshake.close();
      exitPort.close();
      return null;
    }
    SendPort? inbox;
    try {
      final first = await handshake.first.timeout(const Duration(seconds: 60));
      if (first is SendPort) {
        inbox = first;
      }
    } on Object {
      inbox = null;
    } finally {
      handshake.close();
    }
    if (inbox == null) {
      isolate.kill(priority: Isolate.immediate);
      exitPort.close();
      return null;
    }
    final replies = ReceivePort();
    final slot = _Slot(
      isolate: isolate,
      inbox: inbox,
      replies: replies,
      exitPort: exitPort,
    );
    replies.listen((message) => _onMessage(slot, message));
    exitPort.listen((_) => _onExit(slot));
    inbox.send(replies.sendPort);
    return slot;
  }

  void _onMessage(_Slot slot, Object? message) {
    if (message is! Map<Object?, Object?>) {
      return;
    }
    switch (message['type']) {
      case 'ready':
        slot.ready = true;
        if (!slot.readyCompleter.isCompleted) {
          slot.readyCompleter.complete();
        }
        _dispatch();
      case 'failed':
        if (!slot.readyCompleter.isCompleted) {
          slot.readyCompleter.completeError(
            StateError(message['message'] as String? ?? 'worker failed'),
          );
        }
        _dropSlot(slot, kill: true);
      case 'result':
        _finishJob(slot, message);
      case 'error':
        _failJob(
          slot,
          ApiError(
            status: 500,
            code: 'internal',
            message: message['message'] as String? ?? 'worker error',
          ),
        );
    }
  }

  void _onExit(_Slot slot) {
    if (slot.dead) {
      return;
    }
    if (!_shuttingDown) {
      _log('worker exited');
    }
    _dropSlot(slot, kill: false);
  }

  /// Removes a slot and fails any job it was running; respawns unless the pool
  /// is shutting down.
  void _dropSlot(_Slot slot, {required bool kill}) {
    if (slot.dead) {
      return;
    }
    slot.dead = true;
    _slots.remove(slot);
    slot.replies.close();
    slot.exitPort.close();
    if (kill) {
      slot.isolate.kill(priority: Isolate.immediate);
    }
    final jobId = slot.jobId;
    if (jobId != null) {
      _failJobById(
        jobId,
        ApiError(
          status: 503,
          code: 'engine_unavailable',
          message: 'language engine is restarting',
          retryable: true,
        ),
      );
    }
    if (!_shuttingDown) {
      unawaited(_startOne());
    }
  }

  void _finishJob(_Slot slot, Map<Object?, Object?> message) {
    final id = message['id'];
    final job = id is int ? _jobs.remove(id) : null;
    slot.jobId = null;
    if (job == null) {
      _dispatch();
      return;
    }
    job.timer?.cancel();
    final rawLines = message['lines'];
    final lines = <RomajiLineResult?>[];
    if (rawLines is List<Object?>) {
      for (final raw in rawLines) {
        lines.add(RomajiLineResult.fromJson(raw));
      }
    }
    final elapsedMs = message['elapsedMs'];
    final failures = message['failures'];
    if (!job.completer.isCompleted) {
      job.completer.complete(
        RomajiPoolResult(
          lines: lines,
          failures: failures is int ? failures : 0,
          convertMs: elapsedMs is int ? elapsedMs : 0,
        ),
      );
    }
    _dispatch();
  }

  void _failJob(_Slot slot, ApiError error) {
    final id = slot.jobId;
    slot.jobId = null;
    if (id != null) {
      _failJobById(id, error);
    } else {
      _dispatch();
    }
  }

  void _failJobById(int id, ApiError error) {
    final job = _jobs.remove(id);
    if (job == null) {
      _dispatch();
      return;
    }
    job.timer?.cancel();
    if (!job.completer.isCompleted) {
      job.completer.completeError(error);
    }
    _dispatch();
  }

  void _dispatch() {
    while (true) {
      final slot = _idleSlot();
      if (slot == null || _pending.isEmpty) {
        return;
      }
      _pending.sort((a, b) {
        if (a.priority != b.priority) {
          return a.priority - b.priority;
        }
        return a.id - b.id;
      });
      final job = _pending.removeAt(0);
      if (job.completer.isCompleted) {
        _jobs.remove(job.id);
        continue;
      }
      slot.jobId = job.id;
      slot.inbox.send({
        'type': 'convert',
        'id': job.id,
        'lines': [
          for (final line in job.lines)
            {
              'text': line.text,
              if (line.tokens != null) 'tokens': line.tokens,
            },
        ],
        'preferJapanese': job.preferJapanese,
        'includeWords': job.includeWords,
      });
    }
  }

  _Slot? _idleSlot() {
    for (final slot in _slots) {
      if (slot.ready && !slot.dead && slot.jobId == null) {
        return slot;
      }
    }
    return null;
  }

  /// Queues a conversion. Throws [ApiError] when the pool is shutting down or
  /// when the queue is full.
  Future<RomajiPoolResult> convert({
    required List<RomajiLineInput> lines,
    required bool preferJapanese,
    required bool includeWords,
    int priority = romajiPriorityUser,
  }) {
    if (_shuttingDown) {
      throw const ApiError(
        status: 503,
        code: 'engine_unavailable',
        message: 'language engine is not available',
        retryable: true,
      );
    }
    if (_pending.length >= maxQueue) {
      throw const ApiError(
        status: 429,
        code: 'queue_full',
        message: 'too many pending conversions',
        retryable: true,
      );
    }
    final id = _nextJobId++;
    final job = _Job(
      id: id,
      lines: lines,
      preferJapanese: preferJapanese,
      includeWords: includeWords,
      priority: priority,
      completer: Completer<RomajiPoolResult>(),
    );
    _jobs[id] = job;
    job.timer = Timer(requestTimeout, () {
      if (job.completer.isCompleted) {
        return;
      }
      final pendingIndex = _pending.indexOf(job);
      if (pendingIndex >= 0) {
        _pending.removeAt(pendingIndex);
      }
      final slot = _slotFor(id);
      if (slot != null) {
        _log('conversion exceeded ${requestTimeout.inSeconds}s; replacing worker');
        slot.jobId = null;
        _dropSlot(slot, kill: true);
      }
      _jobs.remove(id);
      if (!job.completer.isCompleted) {
        job.completer.completeError(
          const ApiError(
            status: 504,
            code: 'engine_timeout',
            message: 'conversion exceeded the time limit',
          ),
        );
      }
    });
    _pending.add(job);
    _dispatch();
    return job.completer.future;
  }

  _Slot? _slotFor(int jobId) {
    for (final slot in _slots) {
      if (slot.jobId == jobId) {
        return slot;
      }
    }
    return null;
  }

  Future<void> dispose() async {
    _shuttingDown = true;
    for (final job in _pending) {
      job.timer?.cancel();
      if (!job.completer.isCompleted) {
        job.completer.completeError(
          const ApiError(
            status: 503,
            code: 'engine_unavailable',
            message: 'service is shutting down',
          ),
        );
      }
    }
    _pending.clear();
    for (final job in _jobs.values) {
      job.timer?.cancel();
      if (!job.completer.isCompleted) {
        job.completer.completeError(
          const ApiError(
            status: 503,
            code: 'engine_unavailable',
            message: 'service is shutting down',
          ),
        );
      }
    }
    _jobs.clear();
    final slots = List<_Slot>.of(_slots);
    _slots.clear();
    for (final slot in slots) {
      slot.dead = true;
      slot.replies.close();
      slot.exitPort.close();
      slot.isolate.kill(priority: Isolate.immediate);
    }
  }
}

void _log(String message) {
  // Engine lifecycle only; never input text.
  stderr.writeln('[romaji] $message');
}
