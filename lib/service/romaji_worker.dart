/// The worker isolate: one Kuroshiro instance, one conversion at a time.
///
/// The main isolate never loads the dictionary. Each worker loads its own copy,
/// so a crash or a timeout can be contained by killing and replacing a single
/// isolate.
library;

import 'dart:async';
import 'dart:isolate';

import '../model/romaji_request.dart';
import 'romaji_engine.dart';

/// Entry point passed to [Isolate.spawn].
Future<void> romajiWorkerMain(SendPort handshake) async {
  final inbox = ReceivePort();
  handshake.send(inbox.sendPort);
  SendPort? outbox;
  RomajiEngine? engine;
  await for (final message in inbox) {
    if (message is SendPort && outbox == null) {
      outbox = message;
      try {
        final created = await RomajiEngine.create();
        await created.warmUp();
        engine = created;
        outbox.send({'type': 'ready'});
      } catch (error) {
        outbox.send({
          'type': 'failed',
          'message': 'engine init failed: ${error.runtimeType}',
        });
        inbox.close();
        return;
      }
      continue;
    }
    if (outbox == null || message is! Map<Object?, Object?>) {
      continue;
    }
    if (message['type'] != 'convert') {
      continue;
    }
    final id = message['id'];
    if (id is! int) {
      continue;
    }
    final active = engine;
    if (active == null) {
      outbox.send({'type': 'error', 'id': id, 'message': 'engine_unavailable'});
      continue;
    }
    try {
      final stopwatch = Stopwatch()..start();
      final converted = await active.convertLines(
        lines: _decodeLines(message['lines']),
        preferJapanese: message['preferJapanese'] == true,
        includeWords: message['includeWords'] == true,
      );
      outbox.send({
        'type': 'result',
        'id': id,
        'lines': [for (final line in converted.lines) line?.toJson()],
        'failures': converted.failures,
        'elapsedMs': stopwatch.elapsedMilliseconds,
      });
    } catch (error) {
      // Deliberately not the message: it can contain the input text.
      outbox.send({
        'type': 'error',
        'id': id,
        'message': 'conversion failed: ${error.runtimeType}',
      });
    }
  }
}

List<RomajiLineInput> _decodeLines(Object? raw) {
  if (raw is! List<Object?>) {
    return const [];
  }
  final lines = <RomajiLineInput>[];
  for (final item in raw) {
    if (item is! Map<Object?, Object?>) {
      lines.add(const RomajiLineInput(text: ''));
      continue;
    }
    final text = item['text'];
    final rawTokens = item['tokens'];
    List<String>? tokens;
    if (rawTokens is List<Object?>) {
      tokens = [
        for (final token in rawTokens)
          if (token is String) token,
      ];
      if (tokens.isEmpty) {
        tokens = null;
      }
    }
    lines.add(
      RomajiLineInput(text: text is String ? text : '', tokens: tokens),
    );
  }
  return lines;
}
