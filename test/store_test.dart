import 'dart:io';

import 'package:lain_romaji_api/service/romaji_store.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late RomajiStore store;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('lain-romaji-store-');
    store = RomajiStore(file: File('${dir.path}/romaji.sqlite3'), engineVersion: 1);
    await store.open();
  });

  tearDown(() async {
    store.close();
    await dir.delete(recursive: true);
  });

  test('opens the database in WAL mode', () {
    expect(store.enabled, isTrue);
    expect(File('${dir.path}/romaji.sqlite3').existsSync(), isTrue);
    final raw = sqlite3.open('${dir.path}/romaji.sqlite3');
    expect(raw.select('PRAGMA journal_mode').first.values.first, 'wal');
    raw.dispose();
  });

  test('put then get returns the payload and bumps used_at', () {
    store.put('a' * 32, {
      'lines': [
        {'text': 'kimi no namae'},
        null,
      ],
      'failures': 0,
    });
    expect(store.entries, 1);
    final entry = store.get('a' * 32);
    expect(entry, isNotNull);
    expect(entry!.payload['failures'], 0);
    expect((entry.payload['lines']! as List<Object?>).first, {
      'text': 'kimi no namae',
    });
    expect(entry.usedAt, greaterThanOrEqualTo(entry.createdAt));
  });

  test('a miss returns null', () {
    expect(store.get('b' * 32), isNull);
  });

  test('delete reports whether a row was removed', () {
    store.put('a' * 32, {'lines': [], 'failures': 0});
    expect(store.delete('a' * 32), isTrue);
    expect(store.delete('a' * 32), isFalse);
    expect(store.get('a' * 32), isNull);
    expect(store.entries, 0);
  });

  test('rows from another engine version are invisible and dropped', () async {
    store.put('a' * 32, {'lines': [], 'failures': 0});
    store.close();

    final next = RomajiStore(
      file: File('${dir.path}/romaji.sqlite3'),
      engineVersion: 2,
    );
    await next.open();
    expect(next.get('a' * 32), isNull);
    expect(next.entries, 0);
    next.close();

    // Reopening the old version finds nothing either: the row was deleted.
    store = RomajiStore(
      file: File('${dir.path}/romaji.sqlite3'),
      engineVersion: 1,
    );
    await store.open();
    expect(store.get('a' * 32), isNull);
  });

  test('LRU eviction respects maxEntries', () async {
    store.close();
    final small = RomajiStore(
      file: File('${dir.path}/small.sqlite3'),
      engineVersion: 1,
      maxEntries: 2,
    );
    await small.open();
    small.put('a' * 32, {'lines': [], 'failures': 0});
    small.put('b' * 32, {'lines': [], 'failures': 0});
    small.get('a' * 32); // touch a, so b is least recently used
    small.put('c' * 32, {'lines': [], 'failures': 0});
    expect(small.entries, lessThanOrEqualTo(2));
    expect(small.get('a' * 32), isNotNull);
    expect(small.get('c' * 32), isNotNull);
    expect(small.get('b' * 32), isNull);
    small.close();
  });

  test('the byte cap evicts until the payload fits', () async {
    store.close();
    final small = RomajiStore(
      file: File('${dir.path}/bytes.sqlite3'),
      engineVersion: 1,
      maxBytes: 400,
    );
    await small.open();
    small.put('a' * 32, {'lines': [{'text': 'x' * 150}], 'failures': 0});
    small.put('b' * 32, {'lines': [{'text': 'y' * 150}], 'failures': 0});
    small.put('c' * 32, {'lines': [{'text': 'z' * 150}], 'failures': 0});
    expect(small.bytes, lessThanOrEqualTo(400));
    expect(small.entries, lessThanOrEqualTo(2));
    small.put('d' * 32, {'lines': [{'text': 'w' * 150}], 'failures': 0});
    expect(small.bytes, lessThanOrEqualTo(400));
    small.close();
  });

  test('clear removes every row', () {
    store.put('a' * 32, {'lines': [], 'failures': 0});
    store.put('b' * 32, {'lines': [], 'failures': 0});
    store.clear();
    expect(store.entries, 0);
    expect(store.get('a' * 32), isNull);
  });

  test('a corrupt payload is dropped instead of being served', () {
    store.put('a' * 32, {'lines': [], 'failures': 0});
    final raw = sqlite3.open('${dir.path}/romaji.sqlite3');
    raw.execute("UPDATE romaji SET payload = 'not-json' WHERE cache_key = ?", [
      'a' * 32,
    ]);
    raw.dispose();
    expect(store.get('a' * 32), isNull);
    expect(store.entries, 0);
  });
}
