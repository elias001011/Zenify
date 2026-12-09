import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:musify/services/lyrics/lyrics_translator.dart';

void main() {
  test(
    'translates lyric lines, omits identical lines, and caches by key + lang',
    () async {
      var calls = 0;
      final client = MockClient((request) async {
        calls++;
        expect(request.url.queryParameters['tl'], 'pt');
        return http.Response(
          jsonEncode([
            [
              ['Eu não sei explicar\n', 'I cannot explain\n'],
              ['Mesmo texto', 'Mesmo texto'],
            ],
            null,
            'en',
          ]),
          200,
          headers: const {'content-type': 'application/json; charset=utf-8'},
        );
      });

      final first = await LyricsTranslator.translate(
        const ['I cannot explain', '', 'Mesmo texto'],
        targetLanguage: 'pt',
        cacheKey: 'song-1',
        client: client,
      );
      expect(first, ['Eu não sei explicar', null, null]);
      expect(calls, 1);

      // Second call hits memory cache without another HTTP request.
      final second = await LyricsTranslator.translate(
        const ['I cannot explain', '', 'Mesmo texto'],
        targetLanguage: 'pt',
        cacheKey: 'song-1',
        client: client,
      );
      expect(second, first);
      expect(calls, 1);
      expect(LyricsTranslator.cached('song-1', 'pt'), first);
    },
  );

  test('a translation identical to the original is a failure', () async {
    final client = MockClient(
      (_) async => http.Response(
        jsonEncode([
          [
            ['Mesmo texto', 'Mesmo texto'],
          ],
        ]),
        200,
      ),
    );
    final result = await LyricsTranslator.translate(
      const ['Mesmo texto'],
      targetLanguage: 'pt',
      cacheKey: 'identical',
      client: client,
    );
    expect(result, isNull);
    expect(LyricsTranslator.cached('identical', 'pt'), isNull);
  });

  test('retries reflowed lines without misaligning translations', () async {
    final queries = <String>[];
    final client = MockClient((request) async {
      final query = request.url.queryParameters['q']!;
      queries.add(query);
      final translated = switch (query) {
        'First line\nSecond line' => 'Primeira linha segunda linha',
        'First line' => 'Primeira linha',
        'Second line' => 'Segunda linha',
        _ => throw StateError(query),
      };
      return http.Response.bytes(
        utf8.encode(
          jsonEncode([
            [
              [translated, query],
            ],
          ]),
        ),
        200,
      );
    });
    final result = await LyricsTranslator.translate(
      const ['First line', '♪', '', 'Second line'],
      targetLanguage: ' PT ',
      cacheKey: 'reflow',
      client: client,
    );
    expect(result, ['Primeira linha', null, null, 'Segunda linha']);
    expect(queries, ['First line\nSecond line', 'First line', 'Second line']);
    expect(LyricsTranslator.cached('reflow', 'PT'), result);
  });

  test('does not send a following chunk after going offline', () async {
    var online = true;
    var calls = 0;
    final client = MockClient((request) async {
      calls++;
      online = false;
      return http.Response('[[["translated"]]]', 200);
    });
    final result = await LyricsTranslator.translate(
      ['a' * 1000, 'b' * 1000],
      targetLanguage: 'pt',
      cacheKey: 'go-offline',
      client: client,
      shouldContinue: () => online,
    );
    expect(result, isNull);
    expect(calls, 1);
    expect(LyricsTranslator.cached('go-offline', 'pt'), isNull);
  });

  test('bounds the HTTP query after escaping Unicode', () async {
    final urls = <Uri>[];
    final client = MockClient((request) async {
      urls.add(request.url);
      return http.Response('[[["translated"]]]', 200);
    });
    final result = await LyricsTranslator.translate(
      ['漢' * 500, '字' * 500],
      targetLanguage: 'pt',
      cacheKey: 'encoded-uri-limit',
      client: client,
    );
    expect(result, ['translated', 'translated']);
    expect(urls, hasLength(2));
    expect(urls.every((url) => url.toString().length < 6000), isTrue);
  });
}
