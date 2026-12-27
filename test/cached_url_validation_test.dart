import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:musify/constants/clients.dart'
    show rememberStreamHeaders, streamPlaybackHeaders;
import 'package:musify/services/common_services.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

import 'support/app_harness.dart';

void main() {
  // The binding blocks real HTTP requests, so only the check below is heard.
  TestWidgetsFlutterBinding.ensureInitialized();
  useAppSettings();

  test(
    'a cached URL that never answers is dropped instead of waited on',
    () async {
      const songId = 'cachedUrlSong';
      final key = 'song_${songId}_${audioQualitySetting.value}_url';
      final cache = Hive.box('cache');
      await cache.put(key, 'https://example.com/stream');
      // Older than the hour after which the URL is asked about again.
      await cache.put(
        '${key}_date',
        DateTime.now().subtract(const Duration(hours: 2)),
      );

      var asked = 0;
      await http.runWithClient(
        () async {
          await fetchSongStreamUrl(songId, false);
        },
        () => MockClient((_) {
          asked++;
          return Completer<http.Response>().future;
        }),
      );

      expect(asked, 1);
      expect(cache.containsKey(key), isFalse);
    },
    timeout: const Timeout(Duration(seconds: 20)),
  );

  test(
    'an old cached URL is checked with its minting client headers',
    () async {
      const songId = 'cachedHeadersSong';
      final key = 'song_${songId}_${audioQualitySetting.value}_url';
      final cache = Hive.box('cache');
      await cache.put(key, 'https://example.com/stream');
      await cache.put(
        '${key}_date',
        DateTime.now().subtract(const Duration(hours: 2)),
      );
      await cache.put(
        '${key}_headers',
        jsonEncode({'user-agent': 'MintingClient/1.0'}),
      );

      String? seenUserAgent;
      final url = await http.runWithClient(
        () => fetchSongStreamUrl(songId, false),
        () => MockClient((request) async {
          seenUserAgent = request.headers['user-agent'];
          return http.Response('', 200);
        }),
      );

      expect(url, 'https://example.com/stream');
      expect(seenUserAgent, 'MintingClient/1.0');
    },
  );

  test('a fresh cached URL restores its headers without a check', () async {
    const songId = 'freshCachedHeadersSong';
    final key = 'song_${songId}_${audioQualitySetting.value}_url';
    final cache = Hive.box('cache');
    await cache.put(key, 'https://example.com/stream');
    await cache.put('${key}_date', DateTime.now());
    await cache.put(
      '${key}_headers',
      jsonEncode({'user-agent': 'MintingClient/1.0'}),
    );

    var asked = 0;
    final url = await http.runWithClient(
      () => fetchSongStreamUrl(songId, false),
      () => MockClient((_) async {
        asked++;
        return http.Response('', 200);
      }),
    );

    expect(url, 'https://example.com/stream');
    expect(asked, 0);
    expect(streamPlaybackHeaders(songId)['user-agent'], 'MintingClient/1.0');
  });

  test('dropping a cached URL drops its headers date too', () async {
    const songId = 'droppedHeadersSong';
    final key = 'song_${songId}_${audioQualitySetting.value}_url';
    final cache = Hive.box('cache');
    await cache.put(key, 'https://example.com/stream');
    await cache.put('${key}_date', DateTime.now());
    await cache.put(
      '${key}_headers',
      jsonEncode({'user-agent': 'MintingClient/1.0'}),
    );
    await cache.put('${key}_headers_date', DateTime.now());

    await invalidateSongStreamCache(songId);

    expect(cache.containsKey(key), isFalse);
    expect(cache.containsKey('${key}_date'), isFalse);
    expect(cache.containsKey('${key}_headers'), isFalse);
    expect(cache.containsKey('${key}_headers_date'), isFalse);
  });

  test(
    'a slow HEAD check does not drop the fresh URL that replaced it',
    () async {
      const songId = 'staleHeadSong';
      final quality = audioQualitySetting.value;
      audioQualitySetting.value = 'high';
      addTearDown(() => audioQualitySetting.value = quality);
      const key = 'song_${songId}_high_url';
      final cache = Hive.box('cache');
      await cache.put(key, 'https://example.com/old');
      await cache.put(
        '${key}_date',
        DateTime.now().subtract(const Duration(hours: 2)),
      );
      await cache.put(
        '${key}_headers',
        jsonEncode({'user-agent': 'MintingClient/1.0'}),
      );

      final realManifestOf = manifestOf;
      manifestOf = (_) async => StreamManifest([
        AudioOnlyStreamInfo.fromJson({
          'videoId': {'value': songId},
          'tag': 160000,
          'url': 'https://example.com/resolved',
          'container': {'name': 'mp4'},
          'size': {'totalBytes': 1000},
          'bitrate': {'bitsPerSecond': 160000},
          'audioCodec': 'mp4a.40.2',
          'qualityLabel': '',
          'fragments': <dynamic>[],
          'codec': 'audio/mp4; codecs="mp4a.40.2"',
          'audioTrack': null,
        }),
      ]);
      addTearDown(() => manifestOf = realManifestOf);

      final head = Completer<http.Response>();
      var asked = 0;
      final pending = http.runWithClient(
        () => fetchSongStreamUrl(songId, false),
        () => MockClient((_) {
          asked++;
          return head.future;
        }),
      );
      await pumpEventQueue();
      expect(asked, 1);

      // The stream died while the check was out: it is invalidated and the
      // retry caches a fresh URL with its own headers.
      await invalidateSongStreamCache(songId);
      await cache.put(key, 'https://example.com/fresh');
      await cache.put('${key}_date', DateTime.now());
      await cache.put(
        '${key}_headers',
        jsonEncode({'user-agent': 'FreshClient/1.0'}),
      );
      rememberStreamHeaders(songId, {'user-agent': 'FreshClient/1.0'});

      // The old URL answers dead. That verdict is about the old URL only:
      // the fresh cache and its headers stay, and this caller resolves its
      // own URL without writing over the fresh one.
      head.complete(http.Response('', 403));
      expect(await pending, 'https://example.com/resolved');
      await pumpEventQueue();
      expect(cache.get(key), 'https://example.com/fresh');
      expect(
        cache.get('${key}_headers'),
        jsonEncode({'user-agent': 'FreshClient/1.0'}),
      );
      expect(streamPlaybackHeaders(songId)['user-agent'], 'FreshClient/1.0');
    },
  );
}
