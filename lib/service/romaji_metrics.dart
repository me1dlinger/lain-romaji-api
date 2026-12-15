/// In-memory counters exposed by `/api/v1/romaji/stats` and `/health`.
///
/// Only aggregates ever leave this class: counts, durations and hit rates. No
/// lyric text, no song ids.
library;

/// Aggregated request and engine counters. Bounded memory: the duration window
/// keeps the last 2000 conversions and the hit rate the last 60 minutes.
class RomajiMetrics {
  int _convert = 0;
  int _cacheHits = 0;
  int _prefetch = 0;
  int _timeouts = 0;
  final List<int> _durations = [];
  final Map<int, int> _minuteLookups = {};
  final Map<int, int> _minuteHits = {};

  int get convertRequests => _convert;

  int get cacheHits => _cacheHits;

  int get prefetchRequests => _prefetch;

  int get timeouts => _timeouts;

  int get avgConvertMs {
    if (_durations.isEmpty) {
      return 0;
    }
    final total = _durations.fold(0, (sum, value) => sum + value);
    return (total / _durations.length).round();
  }

  int get p95ConvertMs {
    if (_durations.isEmpty) {
      return 0;
    }
    final sorted = List<int>.of(_durations)..sort();
    final index = ((sorted.length - 1) * 0.95).round();
    return sorted[index];
  }

  /// Hit ratio over the last hour, or 0 when nothing was looked up.
  double get hitRateLastHour {
    final cutoff = _minuteNow - 59;
    var lookups = 0;
    var hits = 0;
    _minuteLookups.forEach((minute, count) {
      if (minute >= cutoff) {
        lookups += count;
        hits += _minuteHits[minute] ?? 0;
      }
    });
    if (lookups == 0) {
      return 0;
    }
    return hits / lookups;
  }

  void recordConvert(int durationMs) {
    _convert++;
    _durations.add(durationMs);
    if (_durations.length > 2000) {
      _durations.removeAt(0);
    }
  }

  void recordLookup({required bool hit}) {
    if (hit) {
      _cacheHits++;
    }
    final minute = _minuteNow;
    _minuteLookups[minute] = (_minuteLookups[minute] ?? 0) + 1;
    if (hit) {
      _minuteHits[minute] = (_minuteHits[minute] ?? 0) + 1;
    }
    if (_minuteLookups.length > 120) {
      final cutoff = minute - 60;
      _minuteLookups.removeWhere((key, _) => key < cutoff);
      _minuteHits.removeWhere((key, _) => key < cutoff);
    }
  }

  void recordPrefetch() => _prefetch++;

  void recordTimeout() => _timeouts++;

  static int get _minuteNow =>
      DateTime.now().millisecondsSinceEpoch ~/ 60000;
}
