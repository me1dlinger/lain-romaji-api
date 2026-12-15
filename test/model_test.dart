import 'dart:convert';

import 'package:lain_romaji_api/model/api_error.dart';
import 'package:lain_romaji_api/model/romaji_request.dart';
import 'package:test/test.dart';

Map<String, Object?> convertJson({
  List<Object?>? lines,
  Object? options,
  Object? tokens,
  String? cacheKey,
}) => {
  'songId': 'song',
  'songInfo': 'artist title',
  'preferJapanese': false,
  'lines':
      lines ??
      [
        {'text': '君の名前を呼ぶよ'},
      ],
  'options': ?options,
  'tokens': ?tokens,
  'cacheKey': ?cacheKey,
};

void expectApiError(void Function() body, int status, String code) {
  try {
    body();
    fail('expected an ApiError');
  } on ApiError catch (error) {
    expect(error.status, status);
    expect(error.code, code);
  }
}

void main() {
  group('convert request parsing', () {
    test('parses the documented shape', () {
      final request = RomajiConvertRequest.fromJson({
        ...convertJson(lines: [
          {'text': '作詞 : A'},
          {
            'text': '君の名前を呼ぶよ',
            'tokens': ['君', 'の', '名前', 'を', '呼ぶよ'],
          },
        ]),
        'cacheKey': '4cdd2334a95cc3c4a9677feca05b256b',
        'preferJapanese': true,
        'options': {
          'includeWords': true,
          'store': false,
          'algorithmVersion': 1,
        },
      });
      expect(request.songId, 'song');
      expect(request.songInfo, 'artist title');
      expect(request.preferJapanese, isTrue);
      expect(request.cacheKey, '4cdd2334a95cc3c4a9677feca05b256b');
      expect(request.lines, hasLength(2));
      expect(request.lines[1].tokens, ['君', 'の', '名前', 'を', '呼ぶよ']);
      expect(request.options.includeWords, isTrue);
      expect(request.options.store, isFalse);
      expect(request.options.algorithmVersion, 1);
    });

    test('defaults are the protocol defaults', () {
      final request = RomajiConvertRequest.fromJson(convertJson());
      expect(request.cacheKey, isNull);
      expect(request.preferJapanese, isFalse);
      expect(request.options.includeWords, isFalse);
      expect(request.options.store, isTrue);
      expect(request.options.algorithmVersion, isNull);
    });

    test('empty tokens means no tokens', () {
      final request = RomajiConvertRequest.fromJson(
        convertJson(lines: [
          {'text': '君', 'tokens': <Object?>[]},
        ]),
      );
      expect(request.lines.single.tokens, isNull);
    });

    test('rejects a malformed cache key', () {
      expectApiError(
        () => RomajiConvertRequest.fromJson(
          convertJson(cacheKey: 'not-a-key'),
        ),
        400,
        'invalid_request',
      );
    });

    test('rejects top-level tokens on a single conversion', () {
      expectApiError(
        () => RomajiConvertRequest.fromJson(
          convertJson(tokens: [
            <Object?>[],
          ]),
        ),
        400,
        'invalid_request',
      );
    });

    test('rejects wrong option types', () {
      expectApiError(
        () => RomajiConvertRequest.fromJson(
          convertJson(options: {'includeWords': 'yes'}),
        ),
        400,
        'invalid_request',
      );
      expectApiError(
        () => RomajiConvertRequest.fromJson(
          convertJson(options: {'algorithmVersion': '1'}),
        ),
        400,
        'invalid_request',
      );
      expectApiError(
        () => RomajiConvertRequest.fromJson(
          convertJson(options: {'store': 1}),
        ),
        400,
        'invalid_request',
      );
    });

    test('rejects a non-string line text', () {
      expectApiError(
        () => RomajiConvertRequest.fromJson(
          convertJson(lines: [
            {'text': 42},
          ]),
        ),
        400,
        'invalid_request',
      );
    });
  });

  group('protocol limits', () {
    test('500 lines are allowed, 501 are not', () {
      final lines = [
        for (var i = 0; i < 500; i++) {'text': '君の名前'},
      ];
      expect(
        RomajiConvertRequest.fromJson(convertJson(lines: lines)).lines,
        hasLength(500),
      );
      expectApiError(
        () => RomajiConvertRequest.fromJson(
          convertJson(lines: [...lines, {'text': '君の名前'}]),
        ),
        413,
        'too_many_items',
      );
    });

    test('2000 characters are allowed, 2001 are not', () {
      final ok = 'あ' * 2000;
      final tooLong = 'あ' * 2001;
      expect(
        RomajiConvertRequest.fromJson(
          convertJson(lines: [
            {'text': ok},
          ]),
        ).lines.single.text.length,
        2000,
      );
      expectApiError(
        () => RomajiConvertRequest.fromJson(
          convertJson(lines: [
            {'text': tooLong},
          ]),
        ),
        413,
        'too_many_items',
      );
    });

    test('the 512 KiB text budget is enforced', () {
      // 300 lines of 1800 characters is 540,000 bytes.
      final lines = [
        for (var i = 0; i < 300; i++) {'text': 'あ' * 1800},
      ];
      expectApiError(
        () => RomajiConvertRequest.fromJson(convertJson(lines: lines)),
        413,
        'too_many_items',
      );
    });

    test('a batch accepts 8 songs and rejects 9', () {
      Map<String, Object?> item(String id) => {
        'songId': id,
        'songInfo': 'info',
        'preferJapanese': false,
        'lines': [
          {'text': 'きみのなまえ'},
        ],
      };
      final eight = RomajiBatchRequest.fromJson({
        'items': [for (var i = 0; i < 8; i++) item('$i')],
      });
      expect(eight.items, hasLength(8));
      expectApiError(
        () => RomajiBatchRequest.fromJson({
          'items': [for (var i = 0; i < 9; i++) item('$i')],
        }),
        413,
        'too_many_items',
      );
    });

    test('a batch item merges top-level tokens over inline tokens', () {
      final batch = RomajiBatchRequest.fromJson({
        'options': {'includeWords': true},
        'items': [
          {
            'songId': 'song',
            'songInfo': 'info',
            'lines': [
              {
                'text': '君の名前',
                'tokens': ['君', 'の'],
              },
              {'text': '呼ぶよ'},
            ],
            'tokens': [
              ['君', 'の', '名前'],
              ['呼ぶよ'],
            ],
          },
        ],
      });
      expect(batch.items.single.lines[0].tokens, ['君', 'の', '名前']);
      expect(batch.items.single.lines[1].tokens, ['呼ぶよ']);
    });

    test('a batch item requires lines', () {
      expectApiError(
        () => RomajiBatchRequest.fromJson({
          'items': [
            {'songId': 'song'},
          ],
        }),
        400,
        'invalid_request',
      );
    });
  });

  test('derived keys follow the documented formula', () {
    final request = RomajiConvertRequest.fromJson({
      'songId': 'local:/music/椎名林檎/三文ゴシップ/01.flac',
      'songInfo': '丸の内サディスティック 椎名林檎 三文ゴシップ',
      'preferJapanese': false,
      'lines': [
        {'text': '作詞 : 椎名林檎'},
        {
          'text': '君の名前を呼ぶよ',
          'tokens': ['君', 'の', '名前', 'を', '呼ぶよ'],
        },
        {'text': 'Hello world'},
      ],
    });
    expect(request.deriveCacheKey(), '4cdd2334a95cc3c4a9677feca05b256b');
  });

  test('batch options parse once for every item', () {
    final options = RomajiConvertOptions.fromJson(
      jsonDecode('{"includeWords":true,"store":false,"algorithmVersion":1}')
          as Map<String, Object?>,
    );
    expect(options.includeWords, isTrue);
    expect(options.store, isFalse);
    expect(options.algorithmVersion, 1);
  });
}
