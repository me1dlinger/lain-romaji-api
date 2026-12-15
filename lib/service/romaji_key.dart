/// The cache-key formula from the client (`romaji_cache.dart`), reproduced
/// byte for byte so the App's key and this service's key are the same string.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Bumped together with the client's `romajiCacheVersion`.
const int romajiCacheVersion = 1;

/// The server's algorithm version. Bump whenever the rules or the dictionary
/// change; the App compares it against its own record.
const int romajiAlgorithmVersion = 1;

/// The engine identity shared by health and conversion responses.
const String romajiEngineName = 'kuroshiro+kuromoji';
const String romajiEngineVersion = 'kuroshiro@1.0.5/kuromoji@1.0.5 (Dart)';
const String romajiDictionaryName = 'ipadic';

/// `md5` of every line text plus its token texts.
String romajiContentSignature(
  List<String> lineTexts, [
  List<List<String>> tokenTexts = const [],
]) {
  final buffer = StringBuffer();
  for (var i = 0; i < lineTexts.length; i++) {
    buffer.write(lineTexts[i]);
    buffer.write('\u0001');
    if (i < tokenTexts.length) {
      buffer.write(tokenTexts[i].join('\u0002'));
    }
    buffer.write('\u0003');
  }
  return md5.convert(utf8.encode(buffer.toString())).toString();
}

/// `md5` of the song metadata the client uses for the Japanese judgement.
String romajiSongInfoSignature(String info) =>
    md5.convert(utf8.encode(info)).toString();

/// The client's cache key: version, song id, content signature, info signature
/// and the Japanese preference, joined with NUL bytes and hashed with md5.
String romajiCacheKey({
  required String songId,
  required String contentSignature,
  required String infoSignature,
  required bool preferJapanese,
}) {
  final raw = [
    romajiCacheVersion,
    songId,
    contentSignature,
    infoSignature,
    preferJapanese,
  ].join('\u0000');
  return md5.convert(utf8.encode(raw)).toString();
}

/// Recomputes the key for a request, used to reject a key that does not match
/// the lyrics it is attached to.
String romajiExpectedCacheKey({
  required String songId,
  required String songInfo,
  required bool preferJapanese,
  required List<String> lineTexts,
  required List<List<String>> tokenTexts,
}) => romajiCacheKey(
  songId: songId,
  contentSignature: romajiContentSignature(lineTexts, tokenTexts),
  infoSignature: romajiSongInfoSignature(songInfo),
  preferJapanese: preferJapanese,
);

/// True when [cacheKey] is a 32-character lowercase hex md5.
bool isRomajiCacheKey(String cacheKey) =>
    RegExp(r'^[0-9a-f]{32}$').hasMatch(cacheKey);
