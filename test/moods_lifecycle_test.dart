import 'dart:async';
import 'dart:isolate';
import 'dart:math';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:musify/services/common_services.dart';
import 'package:musify/services/listening_stats_service.dart';
import 'package:musify/services/moods/mix_engine.dart';
import 'package:musify/services/moods/moods_service.dart';
import 'package:musify/services/moods/moods_worker.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/services/settings_manager.dart';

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
