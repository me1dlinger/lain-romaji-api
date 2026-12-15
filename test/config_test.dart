import 'dart:io';

import 'package:lain_romaji_api/app_config.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('lain-romaji-config-');
  });

  tearDown(() async {
    await dir.delete(recursive: true);
  });

  AppConfig load({Map<String, String>? env, String? file}) {
    if (file != null) {
      File('${dir.path}/config.conf').writeAsStringSync(file);
    }
    return AppConfig.fromEnv({
      'CONFIG_FILE': '${dir.path}/config.conf',
      ...?env,
    });
  }

  test('defaults match service_info', () {
    final config = load();
    expect(config.port, 8386);
    expect(config.apiKey, 'admin@romaji');
    expect(config.dataDir, './data');
    expect(config.workers, 2);
    expect(config.rateLimitPerMinute, 120);
    expect(config.verifyCacheKey, isTrue);
    expect(config.requestLogEnabled, isTrue);
    expect(config.requestLogRetentionDays, 30);
    expect(config.cacheMaxSongs, 50000);
    expect(config.cacheMaxBytes, 4 * 1024 * 1024 * 1024);
    expect(config.cachePath, './data/romaji.sqlite3');
    expect(config.requestLogPath, './data/requests.sqlite3');
  });

  test('the config file overrides the defaults', () {
    final config = load(
      file: '''
[server]
port = 9000
data_dir = /srv/romaji

[api]
api_key = from-file
rate_limit = 30
verify_cache_key = false

[engine]
workers = 3

[log]
enabled = false
path = /var/log/romaji.sqlite3
retention_days = 7

[cache]
max_songs = 10
max_bytes = 1024
''',
    );
    expect(config.port, 9000);
    expect(config.dataDir, '/srv/romaji');
    expect(config.apiKey, 'from-file');
    expect(config.rateLimitPerMinute, 30);
    expect(config.verifyCacheKey, isFalse);
    expect(config.workers, 3);
    expect(config.requestLogEnabled, isFalse);
    expect(config.requestLogPath, '/var/log/romaji.sqlite3');
    expect(config.requestLogRetentionDays, 7);
    expect(config.cacheMaxSongs, 10);
    expect(config.cacheMaxBytes, 1024);
    expect(config.cachePath, '/srv/romaji/romaji.sqlite3');
  });

  test('environment variables win over the file', () {
    final config = load(
      env: {
        'PORT': '9100',
        'API_KEY': 'from-env',
        'DATA_DIR': '/data',
        'WORKERS': '4',
        'RATE_LIMIT_PER_MINUTE': '44',
        'REQUEST_LOG_ENABLED': '0',
        'VERIFY_CACHE_KEY': '0',
        'CACHE_MAX_SONGS': '5',
        'CACHE_MAX_BYTES': '55',
      },
      file: '''
[server]
port = 9000
data_dir = /srv/romaji

[api]
api_key = from-file
rate_limit = 30

[engine]
workers = 3
''',
    );
    expect(config.port, 9100);
    expect(config.apiKey, 'from-env');
    expect(config.dataDir, '/data');
    expect(config.workers, 4);
    expect(config.rateLimitPerMinute, 44);
    expect(config.requestLogEnabled, isFalse);
    expect(config.verifyCacheKey, isFalse);
    expect(config.cacheMaxSongs, 5);
    expect(config.cacheMaxBytes, 55);
  });

  test('empty environment values fall through to the file', () {
    final config = load(
      env: {'API_KEY': '   '},
      file: '''
[api]
api_key = from-file
''',
    );
    expect(config.apiKey, 'from-file');
  });

  test('comments, sections and quoted values parse', () {
    final config = load(
      file: '''
# a comment
; another
[server]
port = "8080"
[api]
api_key = 'quoted key'
''',
    );
    expect(config.port, 8080);
    expect(config.apiKey, 'quoted key');
  });

  test('workers are clamped to at least one', () {
    expect(load(env: {'WORKERS': '0'}).workers, 1);
    expect(load(env: {'WORKERS': '-2'}).workers, 1);
  });

  test('an empty key disables authentication', () {
    final config = load(env: {'API_KEY': ' '});
    // A truly empty env value falls through to the file/default, so test the
    // parsed result directly instead.
    expect(config.apiKey, 'admin@romaji');
    expect(
      const AppConfig(
        port: 1,
        apiKey: '',
        dataDir: '.',
        workers: 1,
        rateLimitPerMinute: 1,
        requestLogPath: 'x',
      ).authEnabled,
      isFalse,
    );
  });

  test('a missing CONFIG_FILE is not an error', () {
    final config = AppConfig.fromEnv({
      'CONFIG_FILE': '${dir.path}/does-not-exist.conf',
    });
    expect(config.port, 8386);
  });
}
