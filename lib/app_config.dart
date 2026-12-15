import 'dart:io';

import 'shared/service_info.dart';

/// Everything the server reads from the environment and `config.conf`.
///
/// Precedence, highest first:
///
/// 1. environment variables,
/// 2. the INI file named by `CONFIG_FILE` (default `./config.conf`),
/// 3. the defaults in `shared/service_info.dart` and the constants below.
///
/// Defaults are chosen so a plain `docker run -p 8386:8386` works: one data
/// directory holds both SQLite databases, and the API key defaults to
/// `admin@romaji`; without a key every request is rejected.
class AppConfig {
  const AppConfig({
    required this.port,
    required this.apiKey,
    required this.dataDir,
    required this.workers,
    this.requestTimeoutMs = 60000,
    this.maxQueue = 32,
    this.minFreeMemoryMb = 96,
    required this.rateLimitPerMinute,
    required this.requestLogPath,
    this.requestLogEnabled = true,
    this.requestLogRetentionDays = 30,
    this.verifyCacheKey = true,
    this.cacheMaxSongs = 50000,
    this.cacheMaxBytes = 4 * 1024 * 1024 * 1024,
  });

  factory AppConfig.fromEnv([Map<String, String>? environment]) {
    final env = environment ?? Platform.environment;
    final file = _readConfigFile(env['CONFIG_FILE']?.trim());

    String read(
      String envKey,
      String section,
      String configKey,
      String fallback,
    ) {
      final fromEnv = env[envKey]?.trim();
      if (fromEnv != null && fromEnv.isNotEmpty) {
        return fromEnv;
      }
      final fromFile = file[section]?[configKey]?.trim();
      if (fromFile != null && fromFile.isNotEmpty) {
        return fromFile;
      }
      return fallback;
    }

    int readInt(String envKey, String section, String configKey, int fallback) =>
        int.tryParse(read(envKey, section, configKey, '$fallback')) ?? fallback;

    bool readBool(
      String envKey,
      String section,
      String configKey,
      bool fallback,
    ) {
      final value = read(envKey, section, configKey, '$fallback').toLowerCase();
      return switch (value) {
        '1' || 'true' || 'yes' || 'on' => true,
        '0' || 'false' || 'no' || 'off' => false,
        _ => fallback,
      };
    }

    final dataDir = read('DATA_DIR', 'server', 'data_dir', defaultDataDir);
    final workers = readInt('WORKERS', 'engine', 'workers', 1);
    return AppConfig(
      port: readInt('PORT', 'server', 'port', defaultPort),
      apiKey: read('API_KEY', 'api', 'api_key', defaultApiKey),
      dataDir: dataDir,
      workers: workers < 1 ? 1 : workers,
      requestTimeoutMs: readInt(
        'REQUEST_TIMEOUT_MS',
        'engine',
        'request_timeout_ms',
        60000,
      ),
      maxQueue: readInt('MAX_QUEUE', 'engine', 'max_queue', 32),
      minFreeMemoryMb: readInt(
        'MIN_FREE_MEMORY_MB',
        'engine',
        'min_free_memory_mb',
        96,
      ),
      rateLimitPerMinute: readInt(
        'RATE_LIMIT_PER_MINUTE',
        'api',
        'rate_limit',
        120,
      ),
      requestLogPath: read(
        'REQUEST_LOG_PATH',
        'log',
        'path',
        '$dataDir/requests.sqlite3',
      ),
      requestLogEnabled: readBool('REQUEST_LOG_ENABLED', 'log', 'enabled', true),
      requestLogRetentionDays: readInt(
        'REQUEST_LOG_RETENTION_DAYS',
        'log',
        'retention_days',
        30,
      ),
      verifyCacheKey: readBool('VERIFY_CACHE_KEY', 'api', 'verify_cache_key', true),
      cacheMaxSongs: readInt('CACHE_MAX_SONGS', 'cache', 'max_songs', 50000),
      cacheMaxBytes: readInt(
        'CACHE_MAX_BYTES',
        'cache',
        'max_bytes',
        4 * 1024 * 1024 * 1024,
      ),
    );
  }

  final int port;

  /// The key that opens the API and the console. Set `API_KEY` or
  /// `[api] api_key` to replace [defaultApiKey].
  final String apiKey;

  /// Directory holding the cache and request-log databases.
  final String dataDir;

  /// Conversion isolates. Each one loads its own dictionary.
  final int workers;

  /// Budget for one conversion, counted from the moment a worker picks it up.
  final int requestTimeoutMs;

  /// Conversions that may wait for a worker before the queue answers 429.
  final int maxQueue;

  /// Free memory the host must keep after a worker loads. Below this the
  /// engine stays idle instead of pushing the machine into swap.
  final int minFreeMemoryMb;

  final int rateLimitPerMinute;

  /// SQLite database for API request logs.
  final String requestLogPath;

  final bool requestLogEnabled;

  /// How long request log rows are kept. Zero or negative keeps all rows.
  final int requestLogRetentionDays;

  /// When true, a supplied `cacheKey` must match the lyrics it is attached to.
  final bool verifyCacheKey;

  final int cacheMaxSongs;
  final int cacheMaxBytes;

  String get cachePath => '$dataDir/romaji.sqlite3';

  bool get authEnabled => apiKey.isNotEmpty;

  bool get apiKeyIsDefault => apiKey == defaultApiKey;
}

/// Parsed `config.conf`, or an empty map when the file is absent.
///
/// The format is deliberately small and line-based, mirroring the INI grammar
/// the kit documents: `[section]` headers, `key = value` pairs, `#`/`;`
/// comments, optional matching quotes around values. Unknown keys are ignored.
Map<String, Map<String, String>> _readConfigFile(String? configuredPath) {
  final path = configuredPath == null || configuredPath.isEmpty
      ? 'config.conf'
      : configuredPath;
  final file = File(path);
  if (!file.existsSync()) {
    return const {};
  }
  final result = <String, Map<String, String>>{};
  var section = 'default';
  for (final rawLine in file.readAsLinesSync()) {
    final line = rawLine.trim();
    if (line.isEmpty || line.startsWith('#') || line.startsWith(';')) {
      continue;
    }
    if (line.startsWith('[') && line.endsWith(']')) {
      section = line.substring(1, line.length - 1).trim().toLowerCase();
      continue;
    }
    final equals = line.indexOf('=');
    if (equals <= 0) {
      continue;
    }
    final key = line.substring(0, equals).trim().toLowerCase();
    var value = line.substring(equals + 1).trim();
    if (value.length >= 2) {
      final first = value[0];
      final last = value[value.length - 1];
      if ((first == '"' && last == '"') || (first == "'" && last == "'")) {
        value = value.substring(1, value.length - 1);
      }
    }
    result.putIfAbsent(section, () => {})[key] = value;
  }
  return result;
}
