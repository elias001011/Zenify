import 'dart:async';
import 'dart:isolate';
import 'dart:math';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:http/http.dart' as http;
import 'package:musify/services/common_services.dart';
import 'package:musify/services/listening_stats_service.dart';
import 'package:musify/services/moods/mix_engine.dart';
import 'package:musify/services/moods/moods_service.dart';
import 'package:musify/services/moods/moods_worker.dart';
import 'package:musify/services/offline_downloads_service.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart'
    show YoutubeHttpClient;
import 'package:youtube_music_explode_dart/youtube_music_explode_dart.dart'
    show MusicMood;

import 'support/app_harness.dart';

List<Map> _songs(String prefix) => [
  for (var i = 0; i < 10; i++)
    {'ytid': '$prefix$i', 'title': '$prefix $i', 'artist': 'Artist $i'},
];

class _FixtureMoods extends MoodsService {
  int made = 0;
  Completer<List<Map>>? pending;

  @override
  Future<List<Map>> mix({
    Discovery? discovery,
    int length = 40,
    Random? random,
  }) async {
    made++;
    return pending == null ? _songs('generation$made') : pending!.future;
  }
}

/// The weekly genre reading, stuck: a mood must not wait for it.
class _StuckGenresMoods extends MoodsService {
  int genreReads = 0;

  @override
  Future<List<DetectedGenre>> detectedGenres() {
    genreReads++;
    return Completer<List<DetectedGenre>>().future;
  }
}

// A top-level factory ensures the worker gets only the ports it needs.
Future<String> Function() _slowReading(SendPort started, SendPort finished) =>
    () async {
      started.send(true);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      finished.send(true);
      return 'finished';
    };

Future<int> _answer() async => 42;

class _FakeHttpClient extends http.BaseClient {
  _FakeHttpClient(this._handler);

  final Future<http.StreamedResponse> Function(http.BaseRequest) _handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _handler(request);
}

void main() {
  late _FixtureMoods service;

  useAppSettings();
  setUp(() async {
    for (final box in ['settings', 'user', 'userNoBackup', 'cache']) {
      await Hive.box(box).clear();
    }
    offlineMode.value = false;
    moodsEnabled.value = true;
    languageSetting = const Locale('en');
    userCustomPlaylists.value = [];
    userPlaylistFolders.value = [];
    userOfflineSongs.value = [];
    userLikedSongsList.value = [];
    userRecentlyPlayed.value = [];
    listeningStatsService.reload();
    service = _FixtureMoods();
  });
  tearDown(() => service.dispose());

  test(
    'legacy tuned playlists are regenerated with automatic settings',
    () async {
      await Hive.box('cache').put('moods:playlist:zenify:daily', {
        'ytid': 'zenify:daily',
        'language': 'en',
        'tuning': 'adventurous',
        'until': DateTime.now().add(const Duration(days: 1)).toIso8601String(),
        'list': _songs('old'),
      });
      final result = await service.playlist('zenify:daily');
      expect(result!['list'], _songs('generation1'));
      await service.playlist('zenify:daily');
      expect(service.made, 1);
    },
  );

  test('a playlist made under the old tuning is not saved as the new one',
      () async {
    service.pending = Completer<List<Map>>();
    final pending = service.playlist('zenify:daily');
    expect(service.made, 1);
    // The user changes the Mix tuning while it is being made: the
    // result was shaped by the old one, so saving it under the new
    // tuning would keep it until expiry instead of remaking it.
    await service.setMixConfig(discovery: Discovery.fresh);
    service.pending!.complete(_songs('old-tuning'));
    expect((await pending)!['list'], _songs('old-tuning'));
    expect(
      (Hive.box('cache').get('moods:playlist:zenify:daily') as Map)['tuning'],
      'balanced|',
    );

    service.pending = null;
    await service.playlist('zenify:daily');
    expect(service.made, 2);
  });

  test('a damaged cached expiry never breaks the playlist page', () async {
    await Hive.box('cache').put('moods:playlist:zenify:daily', {
      'ytid': 'zenify:daily',
      'language': 'en',
      'until': 'not a date',
      'list': _songs('old'),
    });
    final fresh = await service.playlist('zenify:daily');
    expect(fresh!['list'], _songs('generation1'));
  });

  test(
    'an incomplete generation cannot fall back to a tuned playlist',
    () async {
      const id = 'zenify:daily';
      await Hive.box('cache').put('moods:playlist:$id', {
        'ytid': id,
        'tuning': 'adventurous',
        'list': _songs('old'),
      });
      expect(service.cachedPlaylist(id)['list'], isEmpty);

      service.pending = Completer<List<Map>>()..complete([]);
      expect(await service.playlist(id), isNull);
    },
  );

  test(
    'clearing the cache prevents a pending generation from writing back',
    () async {
      service.pending = Completer<List<Map>>();
      final pending = service.playlist('zenify:daily');
      expect(service.made, 1);
      await service.clearCache();
      service.pending!.complete(_songs('late'));
      expect(await pending, isNull);
      expect(Hive.box('cache').keys, isEmpty);
    },
  );

  test(
    'offline entry points never start a mix, mood, radio or catalog read',
    () async {
      final real = MoodsService();
      addTearDown(real.dispose);
      offlineMode.value = true;
      expect(await real.mix(), isEmpty);
      expect(await real.mood(Mood.chill), isEmpty);
      expect(await real.play(Mood.mix), isFalse);
      expect(await real.playRadio(_songs('seed'), title: 'Radio'), isFalse);
      expect(await real.radio('dQw4w9WgXcQ'), isEmpty);
      expect(await real.detectedGenres(), isEmpty);
      expect(await real.playlists().toList(), isEmpty);
      expect(await real.playlist('zenify:daily'), isNull);
    },
  );

  test('an empty moods catalog is read again instead of holding every '
      'mood empty for the session', () async {
    var readings = 0;
    final real = MoodsService(
      catalogReader: () async {
        readings++;
        return const [];
      },
    );
    addTearDown(real.dispose);

    expect(await real.mood(Mood.chill), isEmpty);
    expect(await real.mood(Mood.chill), isEmpty);
    expect(readings, 2);
  });

  test(
    'a good moods catalog in hand is not read again on the next mood',
    () async {
      var readings = 0;
      final real = MoodsService(
        catalogReader: () async {
          readings++;
          // A catalog without Chill: the pool comes back empty, but the
          // catalog itself is good and stands for the session.
          return const [
            MusicMood(title: 'Feel good', params: 'p', isGenre: false),
          ];
        },
      );
      addTearDown(real.dispose);

      expect(await real.mood(Mood.chill), isEmpty);
      expect(await real.mood(Mood.chill), isEmpty);
      expect(readings, 1);
    },
  );

  test('a fresh but empty mood pool cache is read again, not served', () async {
    await Hive.box('cache').put('moods:pool:chill', {
      'at': DateTime.now().toIso8601String(),
      'songs': <Map>[],
    });
    var readings = 0;
    final real = MoodsService(
      catalogReader: () async {
        readings++;
        return const [
          MusicMood(title: 'Feel good', params: 'p', isGenre: false),
        ];
      },
    );
    addTearDown(real.dispose);

    expect(await real.mood(Mood.chill), isEmpty);
    expect(readings, 1);
  });

  test('a fresh but empty chart cache is read again, not served', () async {
    await Hive.box('cache').put('moods:chart:ZZ', {
      'at': DateTime.now().toIso8601String(),
      'songs': <Map>[],
    });
    var readings = 0;
    final real = MoodsService(
      chartReader: (chart) async {
        readings++;
        return _songs('chart');
      },
    );
    addTearDown(real.dispose);

    final top = await real.playlist('zenify:top:ZZ');
    expect(readings, 1);
    expect(top?['list'], hasLength(10));
  });

  test('a fresh but empty genres cache is read again, not served', () async {
    addTearDown(() => userLikedPlaylists.value = []);
    userLikedPlaylists.value = [
      {'ytid': 'UCA', 'title': 'Artist A', 'isArtist': true},
      {'ytid': 'UCB', 'title': 'Artist B', 'isArtist': true},
    ];
    await Hive.box('cache').put('moods:genres', {
      'at': DateTime.now().toIso8601String(),
      'language': 'en',
      'genres': <Map>[],
    });
    var readings = 0;
    final real = MoodsService(
      genreReader: () async {
        readings++;
        return (
          genres: [
            {
              'title': 'Rock',
              'label': 'Rock',
              'artists': ['artista', 'artistb'],
            },
          ],
          failed: const <String>[],
        );
      },
    );
    addTearDown(real.dispose);

    expect((await real.detectedGenres()).map((g) => g.title), ['Rock']);
    expect(readings, 1);
  });

  test('a mood leans on the stale genre cache instead of waiting for its '
      'weekly re-reading, which still starts in the background', () async {
    final stuck = _StuckGenresMoods();
    addTearDown(stuck.dispose);
    addTearDown(() => userLikedPlaylists.value = []);
    // Artist A and B say "Rock"; the repeated top artist keeps their
    // affinity small enough that only the style lean puts A first below.
    userLikedPlaylists.value = [
      {'ytid': 'UCA', 'title': 'Artist A', 'isArtist': true},
      {'ytid': 'UCB', 'title': 'Artist B', 'isArtist': true},
      {'ytid': 'UCT1', 'title': 'Artist Top', 'isArtist': true},
      {'ytid': 'UCT2', 'title': 'Artist Top', 'isArtist': true},
      {'ytid': 'UCT3', 'title': 'Artist Top', 'isArtist': true},
    ];
    await stuck.setMixConfig(discovery: Discovery.balanced, style: 'Rock');
    await Hive.box('cache').put('moods:genres', {
      'at': DateTime.now().subtract(const Duration(days: 8)).toIso8601String(),
      'language': 'en',
      'genres': [
        {
          'title': 'Rock',
          'label': 'Rock',
          'artists': ['artista', 'artistb', 'artistc'],
        },
      ],
    });
    await Hive.box('cache').put('moods:pool:chill', {
      'at': DateTime.now().toIso8601String(),
      'songs': [
        {'ytid': 'other1', 'title': 'Other', 'artist': 'Someone Else', 'n': 2},
        {'ytid': 'style1', 'title': 'Styled', 'artist': 'Artist A', 'n': 1},
      ],
    });

    final queue = await stuck
        .mood(Mood.chill, random: Random(1))
        .timeout(const Duration(seconds: 2));

    // The stale cache still leans the queue towards the chosen style.
    expect(queue.first['ytid'], 'style1');
    expect(stuck.genreReads, 1);
  });

  test('a saved genre playlist opens from the stale genre cache instead of '
      'waiting for its weekly re-reading', () async {
    final real = MoodsService();
    addTearDown(real.dispose);
    await Hive.box('cache').put('moods:genres', {
      'at': DateTime.now().subtract(const Duration(days: 8)).toIso8601String(),
      'language': 'en',
      'genres': [
        {
          'title': 'Rock',
          'label': 'Rock',
          'artists': ['artista', 'artistb'],
        },
      ],
    });
    await Hive.box('cache').put('moods:genre:Rock', {
      'at': DateTime.now().toIso8601String(),
      'songs': [
        for (var i = 0; i < 10; i++)
          {'ytid': 'rock$i', 'title': 'Rock $i', 'artist': 'Artist $i', 'n': 1},
      ],
    });

    // The re-reading is about a hundred requests; opening the saved
    // playlist must not hold on it while a stale cache can name it.
    final playlist = await real
        .playlist('zenify:genre:Rock')
        .timeout(const Duration(seconds: 2));
    expect(playlist, isNotNull);
    expect(playlist!['title'], 'Rock');
    expect((playlist['list'] as List).length, greaterThanOrEqualTo(8));
  });

  test('playlists kept in folders contribute to the taste', () {
    userPlaylistFolders.value = [
      {
        'id': 'folder',
        'playlists': [
          {'ytid': 'customId-inside', 'list': _songs('kept')},
        ],
      },
    ];
    expect(service.taste().known, contains('kept0'));
  });

  test('library edits invalidate the short taste memo', () {
    expect(service.taste().known, isEmpty);
    userLikedSongsList.value = _songs('liked');
    expect(service.taste().known, contains('liked0'));
  });

  test(
    'clearing the cache also forgets learned non-song classifications',
    () async {
      await Hive.box('cache').put('moods:notSongs', ['liked0']);
      userLikedSongsList.value = _songs('liked');
      expect(
        service.taste().seeds.map((s) => s.song['ytid']),
        isNot(contains('liked0')),
      );
      await service.clearCache();
      expect(
        service.taste().seeds.map((s) => s.song['ytid']),
        contains('liked0'),
      );
    },
  );

  test(
    'workers stop their operation on cancellation and can be reused',
    () async {
      final worker = MoodsWorker();
      final started = ReceivePort(), finished = ReceivePort();
      addTearDown(started.close);
      addTearDown(finished.close);
      addTearDown(worker.cancel);
      final lateMessages = <dynamic>[];
      finished.listen(lateMessages.add);
      final result = worker.run(
        _slowReading(started.sendPort, finished.sendPort),
      );
      final cancelled = expectLater(result, throwsA(isA<MoodsCancelled>()));
      await started.first;
      worker.cancel();
      await cancelled;
      await Future<void>.delayed(const Duration(milliseconds: 220));
      expect(lateMessages, isEmpty);
      expect(await worker.run(_answer), 42);
    },
  );

  test(
    'a worker reading that never answers times out, its isolate is '
    'stopped, and the worker can be reused',
    () async {
      final worker = MoodsWorker();
      final started = ReceivePort(), finished = ReceivePort();
      addTearDown(started.close);
      addTearDown(finished.close);
      addTearDown(worker.cancel);
      final lateMessages = <dynamic>[];
      finished.listen(lateMessages.add);
      final result = worker.run(
        _slowReading(started.sendPort, finished.sendPort),
        timeout: const Duration(milliseconds: 50),
      );
      await expectLater(result, throwsA(isA<TimeoutException>()));
      await Future<void>.delayed(const Duration(milliseconds: 220));
      expect(lateMessages, isEmpty);
      expect(await worker.run(_answer), 42);
    },
  );

  test('a reading as a whole has a deadline, the weekly genres apart', () {
    // A pool is several requests in batches, so the per-request
    // deadline alone lets it hold for minutes on a stuck network.
    // The reading gets its own, except the weekly genre reading:
    // about a hundred requests, and it runs behind a stale cache.
    expect(MoodsService.readingTimeout(), const Duration(seconds: 90));
    expect(MoodsService.readingTimeout(weeklyGenres: true), isNull);
  });

  test('a genre whose reading failed keeps its cached entry', () {
    // One genre's playlists timed out on a slow network. It must not
    // vanish from the list for the week the reading is cached for:
    // its cached entry stays, and the merged reading is complete.
    final merged = MoodsService.mergeGenreReading(
      fresh: [
        {
          'title': 'Rock',
          'label': 'Rock',
          'artists': ['a'],
        },
      ],
      failed: const ['Jazz'],
      cached: [
        {
          'title': 'Jazz',
          'label': 'Jazz',
          'artists': ['b'],
        },
        {
          'title': 'Blues',
          'label': 'Blues',
          'artists': ['c'],
        },
      ],
    );
    expect(merged.genres.map((g) => g['title']), ['Rock', 'Jazz']);
    expect(merged.complete, isTrue);

    // With nothing cached to fall back on, what was read is still
    // kept, but the reading is incomplete, so it only stands for a
    // day and the missing genre is asked for again tomorrow. A genre
    // YouTube no longer lists is not a failure: it stays out either
    // way.
    final first = MoodsService.mergeGenreReading(
      fresh: [
        {
          'title': 'Rock',
          'label': 'Rock',
          'artists': ['a'],
        },
      ],
      failed: const ['Jazz'],
      cached: const [],
    );
    expect(first.genres.map((g) => g['title']), ['Rock']);
    expect(first.complete, isFalse);
  });

  test('a genre reading with a genre always failing is kept for a day, '
      'not redone at every opening', () async {
    addTearDown(() => userLikedPlaylists.value = []);
    userLikedPlaylists.value = [
      {'ytid': 'UCA', 'title': 'Artist A', 'isArtist': true},
      {'ytid': 'UCB', 'title': 'Artist B', 'isArtist': true},
    ];
    var readings = 0;
    Future<({List<Map> genres, List<String> failed})> read() async {
      readings++;
      return (
        genres: [
          {
            'title': 'Rock',
            'label': 'Rock',
            'artists': ['artista', 'artistb'],
          },
        ],
        failed: const ['Jazz'],
      );
    }

    // Ten openings, Jazz failing every time and nothing cached for it:
    // what was read is kept, so the hundred requests happen once and
    // the genre that was read is there at every opening.
    for (var opening = 0; opening < 10; opening++) {
      final openingService = MoodsService(genreReader: read);
      final genres = await openingService.detectedGenres();
      openingService.dispose();
      expect(genres.map((g) => g.title), ['Rock']);
    }
    expect(readings, 1);
    final cached = Hive.box('cache').get('moods:genres') as Map;
    expect((cached['genres'] as List).map((g) => (g as Map)['title']), [
      'Rock',
    ]);

    // A day on, Jazz still missing: the reading is asked for again
    // (behind the kept cache), instead of the gap lasting the week.
    await Hive.box('cache').put('moods:genres', {
      ...cached,
      'at': DateTime.now()
          .subtract(const Duration(days: 1, minutes: 1))
          .toIso8601String(),
    });
    final nextDay = MoodsService(genreReader: read);
    addTearDown(nextDay.dispose);
    expect((await nextDay.detectedGenres()).map((g) => g.title), ['Rock']);
    for (var i = 0; i < 100 && readings < 2; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(readings, 2);
  });

  test('a complete genre reading lasts the week', () async {
    addTearDown(() => userLikedPlaylists.value = []);
    userLikedPlaylists.value = [
      {'ytid': 'UCA', 'title': 'Artist A', 'isArtist': true},
      {'ytid': 'UCB', 'title': 'Artist B', 'isArtist': true},
    ];
    var readings = 0;
    Future<({List<Map> genres, List<String> failed})> read() async {
      readings++;
      return (
        genres: [
          {
            'title': 'Rock',
            'label': 'Rock',
            'artists': ['artista', 'artistb'],
          },
        ],
        failed: const <String>[],
      );
    }

    Future<void> ageCache(Duration age) async {
      final cached = Hive.box('cache').get('moods:genres') as Map;
      await Hive.box('cache').put('moods:genres', {
        ...cached,
        'at': DateTime.now().subtract(age).toIso8601String(),
      });
    }

    final first = MoodsService(genreReader: read);
    expect((await first.detectedGenres()).map((g) => g.title), ['Rock']);
    first.dispose();
    expect(readings, 1);

    // Two days on, the complete reading still stands.
    await ageCache(const Duration(days: 2));
    final dayTwo = MoodsService(genreReader: read);
    expect((await dayTwo.detectedGenres()).map((g) => g.title), ['Rock']);
    dayTwo.dispose();
    expect(readings, 1);

    // Past the week it is read again, behind the kept cache.
    await ageCache(const Duration(days: 7, minutes: 1));
    final nextWeek = MoodsService(genreReader: read);
    addTearDown(nextWeek.dispose);
    expect((await nextWeek.detectedGenres()).map((g) => g.title), ['Rock']);
    for (var i = 0; i < 100 && readings < 2; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(readings, 2);
  });

  test('each catalog request has its own deadline too', () async {
    // One request stalls, the next answers: the stalled one fails on
    // its own deadline and the client stays usable for the rest of
    // the reading.
    var requests = 0;
    final inner = _FakeHttpClient((request) async {
      requests++;
      if (request.url.path == '/stall') {
        return http.StreamedResponse(
          StreamController<List<int>>().stream,
          200,
          request: request,
        );
      }
      if (request.url.path == '/slow') {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      return http.StreamedResponse(
        Stream.value([111, 107]),
        200,
        request: request,
      );
    });
    final client = MoodsRequestDeadlineClient(
      inner,
      const Duration(milliseconds: 50),
    );
    addTearDown(client.close);

    await expectLater(
      client.get(Uri.parse('http://example.test/slow')),
      throwsA(isA<TimeoutException>()),
    );
    await expectLater(
      client.get(Uri.parse('http://example.test/stall')),
      throwsA(isA<TimeoutException>()),
    );
    final reply = await client.get(Uri.parse('http://example.test/fast'));
    expect(reply.body, 'ok');
    expect(requests, 3);
  });

  test('a catalog request that times out is not retried', () async {
    // The client under a catalog request retries failures several
    // times: a timed-out request repeated five times holds a pool
    // for minutes, and the reading's own deadline then discards what
    // the pool already got. A request that used up its deadline gets
    // one attempt, and the reading moves on with what it has.
    var requests = 0;
    final inner = _FakeHttpClient((request) {
      requests++;
      return Completer<http.StreamedResponse>().future;
    });
    final client = YoutubeHttpClient(
      MoodsRequestDeadlineClient(inner, const Duration(milliseconds: 50)),
    );
    addTearDown(client.close);

    await expectLater(
      client.sendPost('browse', const {}),
      throwsA(isA<TimeoutException>()),
    );
    expect(requests, 1);
  });

  test(
    'a worker cancelled before spawning never starts its operation',
    () async {
      final worker = MoodsWorker();
      final started = ReceivePort(), finished = ReceivePort();
      addTearDown(started.close);
      addTearDown(finished.close);
      final starts = <dynamic>[];
      started.listen(starts.add);
      final result = worker.run(
        _slowReading(started.sendPort, finished.sendPort),
      );
      final cancelled = expectLater(result, throwsA(isA<MoodsCancelled>()));
      worker.cancel();
      await cancelled;
      await Future<void>.delayed(const Duration(milliseconds: 220));
      expect(starts, isEmpty);
    },
  );
}
