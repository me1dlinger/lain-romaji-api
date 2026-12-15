import 'package:lain_romaji_api/service/romaji_key.dart';
import 'package:test/test.dart';

/// Values computed by the App's `romaji_cache.dart` formula. They pin the
/// separator characters and the md5 encoding; if a test fails here, the App and
/// the service would compute different keys for the same song.
void main() {
  test('content signature includes line and token separators', () {
    expect(
      romajiContentSignature(['君の名前を呼ぶよ']),
      'c6db706ebfd880e02bd76cc1bfe3b785',
    );
    expect(
      romajiContentSignature(['君の名前を呼ぶよ'], [
        ['君', 'の', '名前', 'を', '呼ぶよ'],
      ]),
      isNot(romajiContentSignature(['君の名前を呼ぶよ'])),
    );
    expect(
      romajiContentSignature(['君の名前を呼ぶよ']),
      isNot(romajiContentSignature(['きみのなまえをよぶよ'])),
    );
  });

  test('song info signature is the md5 of the info string', () {
    expect(
      romajiSongInfoSignature('丸の内サディスティック 椎名林檎 三文ゴシップ'),
      '141ff085bc98ead25b87fa87c81c12b6',
    );
    expect(romajiSongInfoSignature('a'), isNot(romajiSongInfoSignature('b')));
  });

  test('the full spec-example key', () {
    expect(
      romajiExpectedCacheKey(
        songId: 'local:/music/椎名林檎/三文ゴシップ/01.flac',
        songInfo: '丸の内サディスティック 椎名林檎 三文ゴシップ',
        preferJapanese: false,
        lineTexts: ['作詞 : 椎名林檎', '君の名前を呼ぶよ', 'Hello world'],
        tokenTexts: [
          [],
          ['君', 'の', '名前', 'を', '呼ぶよ'],
          [],
        ],
      ),
      '4cdd2334a95cc3c4a9677feca05b256b',
    );
  });

  test('preferJapanese changes the key', () {
    final off = romajiCacheKey(
      songId: 's',
      contentSignature: 'c',
      infoSignature: 'i',
      preferJapanese: false,
    );
    final on = romajiCacheKey(
      songId: 's',
      contentSignature: 'c',
      infoSignature: 'i',
      preferJapanese: true,
    );
    expect(off, '4fda2c474a728e043f664e7e04b7046d');
    expect(on, '7571656066dcaea3401d77f1b36a5ebd');
    expect(on, isNot(off));
  });

  test('every input changes the key', () {
    String key({
      String songId = 's',
      String content = 'c',
      String info = 'i',
      bool preferJapanese = false,
    }) => romajiCacheKey(
      songId: songId,
      contentSignature: content,
      infoSignature: info,
      preferJapanese: preferJapanese,
    );
    final base = key();
    expect(key(songId: 'other'), isNot(base));
    expect(key(content: 'other'), isNot(base));
    expect(key(info: 'other'), isNot(base));
    expect(key(preferJapanese: true), isNot(base));
  });

  test('cache keys are lowercase hex of 32 characters', () {
    expect(isRomajiCacheKey('4cdd2334a95cc3c4a9677feca05b256b'), isTrue);
    expect(isRomajiCacheKey('4CDD2334A95CC3C4A9677FECA05B256B'), isFalse);
    expect(isRomajiCacheKey('abc'), isFalse);
    expect(isRomajiCacheKey(''), isFalse);
  });
}
