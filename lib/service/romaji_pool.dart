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
import 'memory_guard.dart';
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
    required this.errorPort,
  });

  final Isolate isolate;
  final SendPort inbox;
  final ReceivePort replies;
  final ReceivePort exitPort;
  final ReceivePort errorPort;
  final Completer<void> readyCompleter = Completer<void>();
  bool ready = false;
  bool dead = false;
  int? jobId;

  /// Armed after a job on this slot exceeded the timeout: if the same job is
  /// still running when it fires, the isolate is wedged and gets replaced.
  Timer? watchdog;
}

/// Isolate pool. One instance per process, created by the app.
class RomajiWorkerPool {
  RomajiWorkerPool({
    required this.workerCount,
    this.maxQueue = 64,
    this.requestTimeout = const Duration(seconds: 20),
    this.minFreeMemoryBytes = 96 * 1024 * 1024,
    this.workerMemoryBytes = 300 * 1024 * 1024,
    MemoryReader? memoryReader,
  }) : _memoryReader = memoryReader ?? readMemorySnapshot;

  final int workerCount;
  final int maxQueue;

  /// Budget for one conversion, counted from the moment it reaches a worker.
  /// Queue waiting has its own budget and does not eat into this one.
  final Duration requestTimeout;

  /// Free memory the host must keep after a worker is loaded. Below this the
  /// pool stays idle rather than pushing the machine into swap.
  final int minFreeMemoryBytes;

  /// Expected resident cost of one worker, used for the same decision.
  final int workerMemoryBytes;

  final MemoryReader _memoryReader;

  final List<_Slot> _slots = [];
  final List<_Job> _pending = [];
  final Map<int, _Job> _jobs = {};
  int _nextJobId = 1;
  bool _shuttingDown = false;
  int _respawnAttempts = 0;
  String? _dictionaryHash;
  MemorySnapshot? _memory;
  bool _memoryBlocked = false;
  Timer? _memoryRetry;

  /// Kill timestamps of the last five minutes, and until when a burst of them
  /// keeps the pool from respawning. A worker that dies again and again reloads
  /// the dictionary every time, which is what turns a single stuck conversion
  /// into a machine-wide CPU spike.
  final List<DateTime> _recentKills = [];
  DateTime? _breakerUntil;
  Timer? _breakerRetry;

  /// How many consecutive respawns may fail before the pool stops trying. A
  /// worker that comes up resets the counter.
  static const int _maxRespawnAttempts = 5;

  /// `sha256:...` of the embedded IPADIC payloads, known once [start] ran.
  String? get dictionaryHash => _dictionaryHash;

  bool get isReady => _slots.any((slot) => slot.ready && !slot.dead);

  int get workerTotal => _slots.length;

  int get busyWorkers => _slots.where((slot) => slot.jobId != null).length;

  int get readyWorkers =>
      _slots.where((slot) => slot.ready && !slot.dead).length;

  int get pendingJobs => _pending.length;

  /// True while the pool refuses to spawn a worker because the host is low on
  /// memory. The service stays up and answers 503 instead of thrashing.
  bool get memoryBlocked => _memoryBlocked;

  /// Last memory reading, null before the pool looked.
  MemorySnapshot? get memory => _memory;

  /// `ready`, `starting` or `blocked`; shown by `/api/v1/health`.
  String get engineState {
    if (isReady) {
      return 'ready';
    }
    if (_breakerActive) {
      return 'recovering';
    }
    return _memoryBlocked ? 'blocked' : 'starting';
  }

  bool get _breakerActive =>
      _breakerUntil != null && DateTime.now().isBefore(_breakerUntil!);

  /// Loads the dictionary in every worker and warms it up. Completes when each
  /// slot either became ready or failed; readiness needs at least one slot.
  Future<void> start() async {
    _shuttingDown = false;
    _respawnAttempts = 0;
    _dictionaryHash ??= computeDictionaryHash();
    // One worker at a time: spawning them together doubles the peak while both
    // dictionaries are being built.
    for (var i = 0; i < workerCount; i++) {
      await _startOne();
    }
    if (!isReady && !_memoryBlocked) {
      throw StateError('no romaji worker became ready');
    }
  }

  Future<void> _startOne() async {
    if (!_hasMemoryForWorker()) {
      _memoryBlocked = true;
      _scheduleMemoryRetry();
      return;
    }
    _memoryBlocked = false;
    final slot = await _spawn();
    if (slot == null) {
      _log('worker failed to start');
      _scheduleRespawn();
      return;
    }
    if (slot.dead) {
      // It died (or errored) during the handshake; its exit handler already
      // scheduled a replacement.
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

  /// Compares the last reading against what one worker costs. An unknown
  /// reading (zero) never blocks: a missing `/proc` must not disable the API.
  bool _hasMemoryForWorker() {
    final MemorySnapshot snapshot;
    try {
      snapshot = _memoryReader();
    } on Object {
      _memory = null;
      return true;
    }
    _memory = snapshot;
    if (snapshot.availableBytes <= 0) {
      return true;
    }
    final needed = workerMemoryBytes + minFreeMemoryBytes;
    if (snapshot.availableBytes >= needed) {
      return true;
    }
    final limit = snapshot.limitBytes > 0
        ? ' (container limit ${snapshot.limitMb} MB)'
        : '';
    _log(
      'not enough free memory$limit: ${snapshot.availableMb} MB available, '
      '${needed ~/ (1024 * 1024)} MB needed for one worker; engine idle',
    );
    if (snapshot.limitBytes > 0 && snapshot.limitBytes < needed) {
      _log(
        'the container limit cannot hold one worker; raise it to at least '
        '${(needed + 64 * 1024 * 1024) ~/ (1024 * 1024)} MB or set '
        'MIN_FREE_MEMORY_MB=0 to disable this guard',
      );
    }
    return false;
  }

  /// Retries the memory check on a fixed interval. The retry does no work until
  /// the host has room, so a tight machine is not woken every few seconds.
  void _scheduleMemoryRetry() {
    if (_shuttingDown || _memoryRetry != null) {
      return;
    }
    _memoryRetry = Timer(const Duration(seconds: 30), () {
      _memoryRetry = null;
      if (_shuttingDown) {
        return;
      }
      if (_slots.any((slot) => !slot.dead)) {
        return;
      }
      unawaited(_startOne());
    });
  }

  /// Counts one worker kill by timeout and opens the breaker when they pile up.
  void _noteTimeoutKill() {
    final now = DateTime.now();
    _recentKills.removeWhere(
      (at) => now.difference(at) > const Duration(minutes: 5),
    );
    _recentKills.add(now);
    if (_recentKills.length >= 3) {
      _breakerUntil = now.add(const Duration(seconds: 60));
      _log(
        'engine was killed ${_recentKills.length} times in five minutes; '
        'pausing for 60 s instead of reloading the dictionary again',
      );
    }
  }

  /// Schedules one retry for when the breaker closes; nothing is spawned until
  /// then, so a stuck input cannot keep the host busy.
  void _waitForBreaker() {
    if (_breakerRetry != null) {
      return;
    }
    final until = _breakerUntil;
    if (until == null) {
      return;
    }
    final delay = until.difference(DateTime.now());
    _breakerRetry = Timer(delay.isNegative ? Duration.zero : delay, () {
      _breakerRetry = null;
      _breakerUntil = null;
      _recentKills.clear();
      if (!_shuttingDown && !_slots.any((slot) => !slot.dead)) {
        unawaited(_startOne());
      }
    });
  }

  /// Starts a replacement after a short backoff, so a worker that dies during
  /// dictionary load cannot turn into a tight spawn loop or leave the pool
  /// permanently empty.
  void _scheduleRespawn() {
    if (_shuttingDown) {
      return;
    }
    if (_breakerActive) {
      _waitForBreaker();
      return;
    }
    if (_respawnAttempts >= _maxRespawnAttempts) {
      _log('giving up after $_maxRespawnAttempts respawn attempts');
      return;
    }
    _respawnAttempts++;
    final exponent = _respawnAttempts - 1;
    final delay = Duration(milliseconds: 250 * (1 << exponent));
    Timer(delay, () {
      if (!_shuttingDown) {
        unawaited(_startOne());
      }
    });
  }

  Future<_Slot?> _spawn() async {
    final handshake = ReceivePort();
    final exitPort = ReceivePort();
    final errorPort = ReceivePort();
    Isolate isolate;
    try {
      isolate = await Isolate.spawn(
        romajiWorkerMain,
        handshake.sendPort,
        onExit: exitPort.sendPort,
      );
      isolate.addErrorListener(errorPort.sendPort);
    } on Object {
      handshake.close();
      exitPort.close();
      errorPort.close();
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
      errorPort.close();
      return null;
    }
    final replies = ReceivePort();
    final slot = _Slot(
      isolate: isolate,
      inbox: inbox,
      replies: replies,
      exitPort: exitPort,
      errorPort: errorPort,
    );
    replies.listen((message) => _onMessage(slot, message));
    exitPort.listen((_) => _onExit(slot));
    errorPort.listen((error) => _onWorkerError(slot, error));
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
        _respawnAttempts = 0;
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

  void _onWorkerError(_Slot slot, Object? error) {
    if (slot.dead) {
      return;
    }
    final text = error is List<Object?> && error.isNotEmpty
        ? '${error.first.runtimeType}: ${_trim(error.first.toString())}'
        : _trim(error.toString());
    if (!_shuttingDown) {
      _log('worker error: $text');
    }
    _dropSlot(slot, kill: true);
  }

  /// Removes a slot and fails any job it was running; respawns unless the pool
  /// is shutting down.
  void _dropSlot(_Slot slot, {required bool kill}) {
    if (slot.dead) {
      return;
    }
    slot.dead = true;
    slot.watchdog?.cancel();
    slot.watchdog = null;
    _slots.remove(slot);
    slot.replies.close();
    slot.exitPort.close();
    slot.errorPort.close();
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
      _scheduleRespawn();
    }
  }

  void _finishJob(_Slot slot, Map<Object?, Object?> message) {
    final id = message['id'];
    final job = id is int ? _jobs.remove(id) : null;
    slot.watchdog?.cancel();
    slot.watchdog = null;
    if (id is int && slot.jobId == id) {
      slot.jobId = null;
    }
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
      job.timer?.cancel();
      job.timer = Timer(requestTimeout, () => _failTimeout(job));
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
    job.timer = Timer(requestTimeout, () => _failTimeout(job));
    _pending.add(job);
    _dispatch();
    return job.completer.future;
  }

  /// Fails one job with a retryable 504.
  ///
  /// A job still queued is simply dropped. A job that reached a worker keeps
  /// the worker: killing it would reload the dictionary (minutes of CPU on a
  /// small machine) for what may just be a slow song. Only a worker that stays
  /// silent for a second full budget is replaced.
  void _failTimeout(_Job job) {
    if (job.completer.isCompleted) {
      return;
    }
    final pendingIndex = _pending.indexOf(job);
    if (pendingIndex >= 0) {
      _pending.removeAt(pendingIndex);
    }
    final slot = _slotFor(job.id);
    _jobs.remove(job.id);
    if (slot != null) {
      final budget = requestTimeout.inSeconds >= 1
          ? '${requestTimeout.inSeconds}s'
          : '${requestTimeout.inMilliseconds}ms';
      _log(
        'conversion exceeded $budget; replacing the worker '
        'so a stuck input cannot keep burning CPU',
      );
      _noteTimeoutKill();
      slot.jobId = null;
      _dropSlot(slot, kill: true);
    }
    if (!job.completer.isCompleted) {
      job.completer.completeError(
        const ApiError(
          status: 504,
          code: 'engine_timeout',
          message: 'conversion exceeded the time limit',
          retryable: true,
        ),
      );
    }
    _dispatch();
  }

  _Slot? _slotFor(int jobId) {
    for (final slot in _slots) {
      if (slot.jobId == jobId) {
        return slot;
      }
    }
    return null;
  }

  /// Test hook: kills one worker isolate directly, without going through the
  /// pool. Exercises the exit-listener and respawn path.
  void killWorkerForTest({int index = 0}) {
    if (index < 0 || index >= _slots.length) {
      return;
    }
    _slots[index].isolate.kill(priority: Isolate.immediate);
  }

  Future<void> dispose() async {
    _shuttingDown = true;
    _memoryRetry?.cancel();
    _memoryRetry = null;
    _breakerRetry?.cancel();
    _breakerRetry = null;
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
      slot.errorPort.close();
      slot.isolate.kill(priority: Isolate.immediate);
    }
  }
}

void _log(String message) {
  // Engine lifecycle only; never input text.
  stderr.writeln('[romaji] $message');
}

String _trim(String value) =>
    value.length <= 200 ? value : '${value.substring(0, 200)}...';
