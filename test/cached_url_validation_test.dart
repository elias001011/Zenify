import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:musify/services/common_services.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

import 'support/app_harness.dart';

void main() {
  // The binding blocks real HTTP requests, so only the check below is heard.
  TestWidgetsFlutterBinding.ensureInitialized();
  useAppSettings();

  Future<void> putCached(
    Box cache,
    String key,
    String url,
    String userAgent, {
    DateTime? date,
  }) async {
    await cache.put(key, {
      'url': url,
      'headers': {'user-agent': userAgent},
    });
    await cache.put('${key}_date', date ?? DateTime.now());
  }

  test(
    'a cached URL that never answers is dropped instead of waited on',
    () async {
      const songId = 'cachedUrlSong';
      final key = 'song_${songId}_${audioQualitySetting.value}_url';
      final cache = Hive.box('cache');
      // Older than the hour after which the URL is asked about again.
      await putCached(
        cache,
        key,
        'https://example.com/stream',
        'MintingClient/1.0',
        date: DateTime.now().subtract(const Duration(hours: 2)),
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
      await putCached(
        cache,
        key,
        'https://example.com/stream',
        'MintingClient/1.0',
        date: DateTime.now().subtract(const Duration(hours: 2)),
      );

      String? seenUserAgent;
      final stream = await http.runWithClient(
        () => fetchSongStream(songId, false),
        () => MockClient((request) async {
          seenUserAgent = request.headers['user-agent'];
          return http.Response('', 200);
        }),
      );

      expect(stream?.url, 'https://example.com/stream');
      expect(stream?.headers, {'user-agent': 'MintingClient/1.0'});
      expect(seenUserAgent, 'MintingClient/1.0');
    },
  );

  test('a fresh cached URL keeps its headers without a check', () async {
    const songId = 'freshCachedHeadersSong';
    final key = 'song_${songId}_${audioQualitySetting.value}_url';
    final cache = Hive.box('cache');
    await putCached(
      cache,
      key,
      'https://example.com/stream',
      'MintingClient/1.0',
    );

    var asked = 0;
    final stream = await http.runWithClient(
      () => fetchSongStream(songId, false),
      () => MockClient((_) async {
        asked++;
        return http.Response('', 200);
      }),
    );

    expect(stream?.url, 'https://example.com/stream');
    expect(stream?.headers, {'user-agent': 'MintingClient/1.0'});
    expect(asked, 0);
  });

  test('dropping a cached URL drops the legacy headers entries too', () async {
    const songId = 'droppedHeadersSong';
    final key = 'song_${songId}_${audioQualitySetting.value}_url';
    final cache = Hive.box('cache');
    await putCached(
      cache,
      key,
      'https://example.com/stream',
      'MintingClient/1.0',
    );
    await cache.put('${key}_headers', '{"user-agent":"MintingClient/1.0"}');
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
      await putCached(
        cache,
        key,
        'https://example.com/old',
        'MintingClient/1.0',
        date: DateTime.now().subtract(const Duration(hours: 2)),
      );

      final realManifestOf = manifestOf;
      manifestOf = (_) async => (
        manifest: StreamManifest([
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
        ]),
        headers: {'user-agent': 'FreshClient/1.0'},
      );
      addTearDown(() => manifestOf = realManifestOf);

      final head = Completer<http.Response>();
      var asked = 0;
      final pending = http.runWithClient(
        () => fetchSongStream(songId, false),
        () => MockClient((_) {
          asked++;
          return head.future;
        }),
      );
      await pumpEventQueue();
      expect(asked, 1);

      // The stream died while the check was out. Invalidation waits for
      // the check, so the verdict on the old URL cannot land on the
      // fresh one the retry caches.
      final invalidation = invalidateSongStreamCache(songId);
      final retry = fetchSongStream(songId, false);
      head.complete(http.Response('', 403));

      expect(await pending, isNull);
      await invalidation;
      final fresh = await retry;
      expect(fresh?.url, 'https://example.com/resolved');
      expect(fresh?.headers, {'user-agent': 'FreshClient/1.0'});
      expect(cache.get(key), {
        'url': 'https://example.com/resolved',
        'headers': {'user-agent': 'FreshClient/1.0'},
      });
    },
  );
}
