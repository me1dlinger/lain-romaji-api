/// Reads how much memory this process already holds and how much the host (or
/// the container's cgroup) can still hand out.
///
/// The language engine needs one dictionary per worker — roughly 270 MB. On a
/// machine that is already swapping, loading it can push the whole host over
/// the edge, so the pool asks this module before it spawns a worker.
library;

import 'dart:io';

/// One reading of the process and its memory ceiling.
class MemorySnapshot {
  const MemorySnapshot({
    required this.rssBytes,
    required this.availableBytes,
    required this.limitBytes,
  });

  /// Resident set size of this process.
  final int rssBytes;

  /// Bytes the process may still allocate: the host's `MemAvailable`, capped by
  /// the remaining cgroup budget when a limit exists. Zero means "unknown".
  final int availableBytes;

  /// The cgroup ceiling, zero when unlimited or unknown.
  final int limitBytes;

  int get rssMb => rssBytes ~/ (1024 * 1024);
  int get availableMb => availableBytes ~/ (1024 * 1024);
  int get limitMb => limitBytes ~/ (1024 * 1024);
}

/// Reads a snapshot from the running kernel.
typedef MemoryReader = MemorySnapshot Function();

/// Real reading of `/proc` and, when present, the cgroup files.
MemorySnapshot readMemorySnapshot() {
  final status = _readFile('/proc/self/status');
  final meminfo = _readFile('/proc/meminfo');
  final v2Max = _readFile('/sys/fs/cgroup/memory.max');
  final v2Current = _readFile('/sys/fs/cgroup/memory.current');
  String? v1Max;
  String? v1Current;
  if (v2Max == null) {
    v1Max = _readFile('/sys/fs/cgroup/memory/memory.limit_in_bytes');
    v1Current = _readFile('/sys/fs/cgroup/memory/memory.usage_in_bytes');
  }
  return parseMemorySnapshot(
    status: status,
    meminfo: meminfo,
    cgroupMax: v2Max ?? v1Max,
    cgroupCurrent: v2Current ?? v1Current,
  );
}

/// Pure parser, also used by tests.
MemorySnapshot parseMemorySnapshot({
  required String? status,
  required String? meminfo,
  String? cgroupMax,
  String? cgroupCurrent,
}) {
  final rss = _kilobytes(status, 'VmRSS') * 1024;
  final available = _kilobytes(meminfo, 'MemAvailable') * 1024;
  final limit = _cgroupLimit(cgroupMax);
  final used = int.tryParse((cgroupCurrent ?? '').trim()) ?? 0;
  var budget = available;
  if (limit > 0 && used > 0) {
    final remaining = limit - used;
    if (budget == 0 || (remaining > 0 && remaining < budget)) {
      budget = remaining > 0 ? remaining : 0;
    }
  }
  return MemorySnapshot(
    rssBytes: rss,
    availableBytes: budget,
    limitBytes: limit,
  );
}

String? _readFile(String path) {
  try {
    final file = File(path);
    if (!file.existsSync()) {
      return null;
    }
    return file.readAsStringSync();
  } on Object {
    return null;
  }
}

/// Reads `Key: 123 kB` style lines.
int _kilobytes(String? text, String key) {
  if (text == null) {
    return 0;
  }
  for (final line in text.split('\n')) {
    if (!line.startsWith(key)) {
      continue;
    }
    final match = RegExp(r'(\d+)').firstMatch(line.substring(key.length));
    if (match != null) {
      return int.parse(match.group(1)!);
    }
  }
  return 0;
}

/// cgroup v2 writes `max`; v1 writes a huge number for "unlimited".
int _cgroupLimit(String? raw) {
  final text = (raw ?? '').trim();
  if (text.isEmpty || text == 'max') {
    return 0;
  }
  final value = int.tryParse(text) ?? 0;
  // v1 reports ~2^63 for "no limit".
  if (value <= 0 || value > (1 << 50)) {
    return 0;
  }
  return value;
}
