import 'dart:convert';
import 'dart:io';

import 'package:lain_romaji_api/app.dart';
import 'package:lain_romaji_api/app_config.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

const key = 'admin@romaji';

void main() {
  late Directory dir;
  late LainRomajiApi app;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('romaji-pages');
    app = LainRomajiApi(
      config: AppConfig(
        port: 8386,
        apiKey: key,
        dataDir: dir.path,
        workers: 1,
        rateLimitPerMinute: 100000,
        requestLogPath: '${dir.path}/requests.sqlite3',
      ),
      requestLogEnabled: false,
    );
    await app.start();
  });

  tearDown(() async {
    await app.dispose();
    await dir.delete(recursive: true);
  });

  Future<Response> get(String path, {String? cookie}) async => app.handler(
    Request(
      'GET',
      Uri.parse('http://localhost:8386$path'),
      headers: {'cookie': ?cookie},
    ),
  );

  Future<Response> login({bool remember = false}) async => app.handler(
    Request(
      'POST',
      Uri.parse('http://localhost:8386/api/auth/login'),
      body: jsonEncode({'key': key, 'remember': remember}),
      headers: {'content-type': 'application/json'},
    ),
  );

  List<String> setCookies(Response response) =>
      response.headersAll['set-cookie'] ?? const [];

  String cookieNamed(Response response, String name) => setCookies(
    response,
  ).firstWhere((cookie) => cookie.startsWith('$name=')).split(';').first;

  Future<String> sessionCookie() async {
    final response = await login();
    expect(response.statusCode, 200);
    return cookieNamed(response, 'lain_romaji_session');
  }

  /// Every HTML route the server serves.
  const pageRoutes = <String, String>{
    '/': 'converter-lines',
    '/logs': 'log-table',
    '/docs': 'api/v1/romaji/convert',
  };

  test('every page shows the login card without a session', () async {
    for (final path in [
      '/',
      '/?raw=1',
      '/logs',
      '/logs?limit=10',
      '/docs',
      '/docs?raw=1',
    ]) {
      final response = await get(path);
      expect(response.statusCode, 200, reason: path);
      expect(response.headers['content-type'], contains('text/html'));
      final html = await response.readAsString();
      expect(html, contains('id="login-form"'), reason: path);
      expect(html, contains('/api/auth/login'), reason: path);
      for (final marker in pageRoutes.values) {
        expect(html, isNot(contains(marker)), reason: '$path: $marker');
      }
    }
  });

  test('the login page keeps the requested path and query', () async {
    final html = await (await get('/docs?raw=1&tab=keys')).readAsString();
    expect(html, contains('var target = "/docs?raw=1\\u0026tab=keys"'));
  });

  test('a session opens every page', () async {
    final cookie = await sessionCookie();
    for (final entry in pageRoutes.entries) {
      for (final path in [entry.key, '${entry.key}?raw=1']) {
        final response = await get(path, cookie: cookie);
        expect(response.statusCode, 200, reason: path);
        expect(response.headers['content-type'], contains('text/html'));
        final html = await response.readAsString();
        expect(html, contains(entry.value), reason: path);
        expect(html, isNot(contains('id="login-form"')), reason: path);
        expect(html, isNot(contains('id="api-key"')), reason: path);
      }
    }
  });

  test('a remember cookie renews the session cookie on a page load', () async {
    final response = await login(remember: true);
    final remember = cookieNamed(response, 'lain_romaji_remember');
    final page = await get('/', cookie: remember);
    expect(page.statusCode, 200);
    expect(setCookies(page).join('\n'), contains('lain_romaji_session='));
  });

  test('a tampered session cookie gets the login page', () async {
    final response = await get('/', cookie: 'lain_romaji_session=broken');
    expect(response.statusCode, 200);
    final html = await response.readAsString();
    expect(html, contains('id="login-form"'));
    expect(html, isNot(contains('converter-lines')));
  });

  test('/health, /assets and /favicon.svg do not require a session', () async {
    final assets = await get('/assets/app.css');
    expect(assets.statusCode, 200);
    expect(assets.headers['content-type'], contains('text/css'));

    final favicon = await get('/favicon.svg');
    expect(favicon.statusCode, 200);
    expect(favicon.headers['content-type'], contains('image/svg+xml'));

    final health = await get('/health');
    expect([200, 503], contains(health.statusCode));
    expect(health.headers['content-type'], contains('application/json'));
  });

  test('/api/v1/romaji/convert without a key is forbidden', () async {
    final response = await app.handler(
      Request(
        'POST',
        Uri.parse('http://localhost:8386/api/v1/romaji/convert'),
        body: jsonEncode({'songId': 'x', 'lines': []}),
        headers: {'content-type': 'application/json'},
      ),
    );
    expect(response.statusCode, 403);
  });
}
