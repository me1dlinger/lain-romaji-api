/// The SQLite cache of conversion results (WAL, LRU-bounded).
///
/// The table is keyed by the client's `cacheKey`; the server never re-derives a
/// key for storage. Payloads are the durable part of a response (lines and the
/// failure count), so a hit can be answered without touching the engine.
/// Lyrics are written here and nowhere else — never to the request log.
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:sqlite3/open.dart' as sqlite_open;
import 'package:sqlite3/sqlite3.dart';

/// One cached song.
class RomajiCacheEntry {
  const RomajiCacheEntry({
    required this.cacheKey,
    required this.payload,
    required this.createdAt,
    required this.usedAt,
  });

  final String cacheKey;
  final Map<String, Object?> payload;
  final int createdAt;
  final int usedAt;
}

class RomajiStore {
  RomajiStore({
    required this.file,
    required this.engineVersion,
    this.maxEntries = 50000,
    this.maxBytes = 4 * 1024 * 1024 * 1024,
  });

  final File file;
  final int engineVersion;
  final int maxEntries;
  final int maxBytes;

  Database? _db;
  bool _attempted = false;
  int _lastStamp = 0;
  int _entries = 0;
  int _bytes = 0;
  String? error;

  bool get enabled => _db != null;

  int get entries => _entries;

  int get bytes => _bytes;

  Future<void> open() async {
    if (_attempted) {
      return;
    }
    _attempted = true;
    try {
      await file.parent.create(recursive: true);
      _configureLinuxLoader();
      final db = sqlite3.open(file.path);
      db.execute('PRAGMA journal_mode = WAL');
      db.execute('PRAGMA synchronous = NORMAL');
      db.execute('PRAGMA busy_timeout = 3000');
      db.execute('''
        CREATE TABLE IF NOT EXISTS romaji (
          cache_key TEXT PRIMARY KEY,
          payload TEXT NOT NULL,
          engine_version INTEGER NOT NULL,
          created_at INTEGER NOT NULL,
          used_at INTEGER NOT NULL,
          bytes INTEGER NOT NULL
        )
      ''');
      db.execute(
        'CREATE INDEX IF NOT EXISTS romaji_used_at ON romaji(used_at)',
      );
      _db = db;
      _entries = _scalar('SELECT COUNT(*) FROM romaji');
      _bytes = _scalar('SELECT COALESCE(SUM(bytes), 0) FROM romaji');
      _lastStamp = _scalar('SELECT COALESCE(MAX(used_at), 0) FROM romaji');
      _evict();
    } catch (e) {
      error = '$e';
      _db = null;
      stderr.writeln('[lain-romaji-api] romaji cache disabled: $e');
    }
  }

  /// Looks a song up and marks it as used. Returns `null` on a miss, and also
  /// when the row belongs to another engine version (that row is dropped, so
  /// old and new results can never be mixed).
  RomajiCacheEntry? get(String cacheKey) {
    final db = _db;
    if (db == null) {
      return null;
    }
    final rows = db.select(
      'SELECT payload, engine_version, created_at, used_at FROM romaji '
      'WHERE cache_key = ?',
      [cacheKey],
    );
    if (rows.isEmpty) {
      return null;
    }
    final row = rows.first;
    final version = row['engine_version'] as int;
    if (version != engineVersion) {
      delete(cacheKey);
      return null;
    }
    final now = _stamp();
    db.execute('UPDATE romaji SET used_at = ? WHERE cache_key = ?', [
      now,
      cacheKey,
    ]);
    final raw = row['payload'] as String;
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      delete(cacheKey);
      return null;
    }
    if (decoded is! Map<String, Object?>) {
      delete(cacheKey);
      return null;
    }
    return RomajiCacheEntry(
      cacheKey: cacheKey,
      payload: decoded,
      createdAt: row['created_at'] as int,
      usedAt: now,
    );
  }

  /// Inserts or replaces a payload. `cacheKey` is the client's key.
  void put(String cacheKey, Map<String, Object?> payload) {
    final db = _db;
    if (db == null) {
      return;
    }
    final encoded = jsonEncode(payload);
    final bytes = utf8.encode(encoded).length;
    final now = _stamp();
    final previous = db.select(
      'SELECT bytes FROM romaji WHERE cache_key = ?',
      [cacheKey],
    );
    if (previous.isEmpty) {
      _entries++;
    } else {
      _bytes -= previous.first['bytes'] as int;
    }
    db.execute(
      'INSERT OR REPLACE INTO romaji '
      '(cache_key, payload, engine_version, created_at, used_at, bytes) '
      'VALUES (?, ?, ?, ?, ?, ?)',
      [cacheKey, encoded, engineVersion, now, now, bytes],
    );
    _bytes += bytes;
    _evict();
  }

  /// Returns true when a row was removed.
  bool delete(String cacheKey) {
    final db = _db;
    if (db == null) {
      return false;
    }
    final rows = db.select('SELECT bytes FROM romaji WHERE cache_key = ?', [
      cacheKey,
    ]);
    if (rows.isEmpty) {
      return false;
    }
    _bytes -= rows.first['bytes'] as int;
    _entries--;
    db.execute('DELETE FROM romaji WHERE cache_key = ?', [cacheKey]);
    return true;
  }

  void clear() {
    final db = _db;
    if (db == null) {
      return;
    }
    db.execute('DELETE FROM romaji');
    _entries = 0;
    _bytes = 0;
  }

  void close() {
    _db?.dispose();
    _db = null;
  }

  /// Strictly increasing timestamp in microseconds, so two rows written in the
  /// same millisecond still have a defined recency order.
  int _stamp() {
    final now = DateTime.now().microsecondsSinceEpoch;
    _lastStamp = now > _lastStamp ? now : _lastStamp + 1;
    return _lastStamp;
  }

  int _scalar(String sql) {
    final rows = _db!.select(sql);
    if (rows.isEmpty) {
      return 0;
    }
    final value = rows.first.values.first;
    return value is int ? value : 0;
  }

  /// Deletes least-recently-used rows until both caps are satisfied.
  void _evict() {
    if (_entries <= maxEntries && _bytes <= maxBytes) {
      return;
    }
    final rows = _db!.select(
      'SELECT cache_key, bytes FROM romaji ORDER BY used_at ASC LIMIT 64',
    );
    for (final row in rows) {
      if (_entries <= maxEntries && _bytes <= maxBytes) {
        break;
      }
      _db!.execute('DELETE FROM romaji WHERE cache_key = ?', [
        row['cache_key'] as String,
      ]);
      _bytes -= row['bytes'] as int;
      _entries--;
    }
    if (_entries < 0) {
      _entries = 0;
    }
    if (_bytes < 0) {
      _bytes = 0;
    }
  }

  static void _configureLinuxLoader() {
    if (_loaderConfigured || !Platform.isLinux) {
      return;
    }
    _loaderConfigured = true;
    sqlite_open.open.overrideFor(sqlite_open.OperatingSystem.linux, () {
      try {
        return DynamicLibrary.open('libsqlite3.so');
      } catch (_) {
        return DynamicLibrary.open('libsqlite3.so.0');
      }
    });
  }

  static bool _loaderConfigured = false;
}
