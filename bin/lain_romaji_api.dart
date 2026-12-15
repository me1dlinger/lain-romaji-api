import 'dart:async';
import 'dart:io';

import 'package:shelf/shelf_io.dart' as shelf_io;

import 'package:lain_romaji_api/app.dart';
import 'package:lain_romaji_api/app_config.dart';
import 'package:lain_romaji_api/shared/service_info.dart';

Future<void> main(List<String> args) async {
  final config = AppConfig.fromEnv();
  final app = LainRomajiApi(config: config);

  try {
    await app.start();
  } catch (error) {
    stderr.writeln('failed to open persistent storage: ${error.runtimeType}');
    exitCode = 1;
    return;
  }

  final HttpServer server;
  try {
    server = await shelf_io.serve(
      app.handler,
      InternetAddress.anyIPv4,
      config.port,
      shared: false,
    );
  } on SocketException catch (error) {
    stderr.writeln('cannot bind port ${config.port}: ${error.message}');
    await app.dispose();
    exitCode = 1;
    return;
  }
  server.autoCompress = true;

  stdout.writeln('$serviceTitle $serviceVersion listening on :${config.port}');
  stdout.writeln('data directory: ${config.dataDir}');
  stdout.writeln('workers: ${config.workers}');
  if (config.apiKeyIsDefault) {
    stdout.writeln('warning: using the built-in API key; set API_KEY');
  }
  unawaited(app.warmUp());

  var stopping = false;
  final watchSubscriptions = <StreamSubscription<ProcessSignal>>[];
  Future<void> shutdown(ProcessSignal signal) async {
    if (stopping) {
      return;
    }
    stopping = true;
    stdout.writeln('shutting down (${signal.toString()})');
    try {
      await server.close(force: true);
      await app.dispose().timeout(const Duration(seconds: 10));
    } finally {
      for (final subscription in watchSubscriptions) {
        await subscription.cancel();
      }
      // Open signal subscriptions and isolate ports keep the event loop alive;
      // exit explicitly once the server and the pool are closed.
      exit(0);
    }
  }

  watchSubscriptions.add(ProcessSignal.sigint.watch().listen(shutdown));
  if (!Platform.isWindows) {
    watchSubscriptions.add(ProcessSignal.sigterm.watch().listen(shutdown));
  }
}
