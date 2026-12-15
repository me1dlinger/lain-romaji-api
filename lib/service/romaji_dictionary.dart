/// The dictionary fingerprint exposed by `/health`.
///
/// The kuromoji package embeds IPADIC as gzipped byte arrays inside
/// `lib/src/dict/data/*.dat.dart`. Hashing those payloads (rather than a
/// decompressed copy) is cheap, needs no dictionary instance, and is stable
/// across runs, which is exactly what the client needs to detect a dictionary
/// change on the server.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

// ignore_for_file: implementation_imports
import 'package:kuromoji/src/dict/data/base.dat.dart';
import 'package:kuromoji/src/dict/data/cc.dat.dart';
import 'package:kuromoji/src/dict/data/char.dart';
import 'package:kuromoji/src/dict/data/check.dat.dart';
import 'package:kuromoji/src/dict/data/tid.dat.dart';
import 'package:kuromoji/src/dict/data/tid_map.dat.dart';
import 'package:kuromoji/src/dict/data/tid_pos.dat.dart';
import 'package:kuromoji/src/dict/data/unk.dat.dart';
import 'package:kuromoji/src/dict/data/unk_char.dat.dart';
import 'package:kuromoji/src/dict/data/unk_compat.dat.dart';
import 'package:kuromoji/src/dict/data/unk_invoke.dat.dart';
import 'package:kuromoji/src/dict/data/unk_map.dat.dart';
import 'package:kuromoji/src/dict/data/unk_pos.dat.dart';

/// `sha256:<hex>` over every embedded dictionary payload, in file-name order.
String computeDictionaryHash() {
  final payloads = <String, Uint8List>{
    'base.dat': baseData,
    'cc.dat': ccData,
    'char.dat': charData,
    'check.dat': checkData,
    'tid.dat': tidData,
    'tid_map.dat': tid_mapData,
    'tid_pos.dat': tid_posData,
    'unk.dat': unkData,
    'unk_char.dat': unk_charData,
    'unk_compat.dat': unk_compatData,
    'unk_invoke.dat': unk_invokeData,
    'unk_map.dat': unk_mapData,
    'unk_pos.dat': unk_posData,
  };
  final names = payloads.keys.toList()..sort();
  final builder = BytesBuilder(copy: false);
  for (final name in names) {
    builder.add(utf8.encode(name));
    builder.add(payloads[name]!);
  }
  return 'sha256:${sha256.convert(builder.takeBytes())}';
}
