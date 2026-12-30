import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:musify/services/io_service.dart';
import 'package:musify/services/offline_downloads_service.dart';
import 'package:musify/services/settings_manager.dart';

import 'support/app_harness.dart';

const _good = 'goodvideo01';
const _other = 'othervideo1';

Map<String, dynamic> _song(String ytid, {Object? legacySegments}) => {
  'ytid': ytid,
  'title': 'Song $ytid',
  if (legacySegments != null) 'sponsorSegments': legacySegments,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useAppSettings(inMemory: true);

  setUpAll(() async {
    if (!Hive.isBoxOpen('sponsorBlockSegments')) {
      await Hive.openBox('sponsorBlockSegments', bytes: Uint8List(0));
    }
  });

  setUp(() async {
    sponsorBlockSupport.value = true;
    offlineMode.value = false;
    userOfflineSongs.value = [];
    sponsorBlockPreparation.value = const SponsorBlockPreparationState();
    await Hive.box('sponsorBlockSegments').clear();
    await Hive.box('userNoBackup').clear();
  });

  tearDown(() {
    cancelSponsorBlockPreparation();
    userOfflineSongs.value = [];
    sponsorBlockSupport.value = false;
    offlineMode.value = false;
    sponsorBlockPreparation.value = const SponsorBlockPreparationState();
  });

  test(
    'preparation stores segments in their own box, not in the downloads',
    () async {
      final downloads = [_song(_good), _song(_other)];
      userOfflineSongs.value = downloads;
      await Hive.box('userNoBackup').put('offlineSongs', downloads);
      var notified = 0;
      void count() => notified++;
      userOfflineSongs.addListener(count);
      addTearDown(() => userOfflineSongs.removeListener(count));

      final asked = <String>[];
      await http.runWithClient(
        startSponsorBlockPreparation,
        () => MockClient((request) async {
          final id = request.url.queryParameters['videoID']!;
          asked.add(id);
          if (id == _good) {
            return http.Response(
              '[{"segment":[1.2,5.6]},{"segment":[10,12]}]',
              200,
            );
          }
          return http.Response('Not Found', 404);
        }),
      );

      expect(asked, [_good, _other]);
      // The downloads list is neither replaced nor notified per song, and
      // its stored form gains no segments field.
      expect(identical(userOfflineSongs.value, downloads), isTrue);
      expect(notified, 0);
      final storedDownloads =
          Hive.box('userNoBackup').get('offlineSongs') as List;
      for (final song in storedDownloads) {
        expect((song as Map).containsKey('sponsorSegments'), isFalse);
      }
      // Each song's segments sit under its own key, progress included.
      expect(Hive.box('sponsorBlockSegments').get(_good), [
        {'start': 1, 'end': 6},
        {'start': 10, 'end': 12},
      ]);
      expect(Hive.box('sponsorBlockSegments').get(_other), isEmpty);
      expect(getCachedSponsorBlockSegments(_good), [
        {'start': 1, 'end': 6},
        {'start': 10, 'end': 12},
      ]);
      expect(getCachedSponsorBlockSegments(_other), isEmpty);
      final state = sponsorBlockPreparation.value;
      expect((state.checked, state.total, state.running), (2, 2, false));
    },
  );

  test('segments stored in the download entry still count (migration)', () {
    userOfflineSongs.value = [
      _song(
        _good,
        legacySegments: [
          {'start': 3, 'end': 9},
        ],
      ),
      _song(_other, legacySegments: <Map<String, int>>[]),
    ];

    expect(getCachedSponsorBlockSegments(_good), [
      {'start': 3, 'end': 9},
    ]);
    expect(getCachedSponsorBlockSegments(_other), isEmpty);
    expect(sponsorBlockUncheckedDownloads, 0);
    expect(sponsorBlockDownloadCounts, (checked: 2, total: 2));
  });

  test('the segments box wins over a stale entry field', () async {
    userOfflineSongs.value = [
      _song(
        _good,
        legacySegments: [
          {'start': 3, 'end': 9},
        ],
      ),
    ];
    await Hive.box('sponsorBlockSegments').put(_good, [
      {'start': 20, 'end': 25},
    ]);

    expect(getCachedSponsorBlockSegments(_good), [
      {'start': 20, 'end': 25},
    ]);
  });

  test('removing a download removes its stored segments', () async {
    final root = Directory.systemTemp.createTempSync('zenify_sponsor_remove');
    addTearDown(() => root.deleteSync(recursive: true));
    applicationDirPath = downloadsDirPath = root.path;
    Directory('${root.path}/${FilePaths.tracksDir}')
        .createSync(recursive: true);
    final audio = File(FilePaths.getAudioPath(_good))
      ..writeAsStringSync('data');
    userOfflineSongs.value = [
      {'ytid': _good, 'audioPath': audio.path},
      _song(_other),
    ];
    await Hive.box('sponsorBlockSegments').put(_good, [
      {'start': 1, 'end': 6},
    ]);
    await Hive.box('sponsorBlockSegments').put(_other, <Map>[]);

    expect(await removeSongFromOffline(_good), isTrue);

    expect(Hive.box('sponsorBlockSegments').containsKey(_good), isFalse);
    expect(Hive.box('sponsorBlockSegments').containsKey(_other), isTrue);
    expect(getCachedSponsorBlockSegments(_good), isNull);
  });

  group('online segments', () {
    test('a lookup is remembered instead of asked again per play', () async {
      var asked = 0;
      Future<List<Map<String, int>>> lookup() => http.runWithClient(
        () => getSkipSegments(_good),
        () => MockClient((request) async {
          asked++;
          return http.Response('[{"segment":[1.2,5.6]}]', 200);
        }),
      );

      expect(await lookup(), [
        {'start': 1, 'end': 6},
      ]);
      expect(await lookup(), [
        {'start': 1, 'end': 6},
      ]);
      expect(asked, 1);
    });

    test('a confirmed empty result is remembered too', () async {
      var asked = 0;
      Future<List<Map<String, int>>> lookup() => http.runWithClient(
        () => getSkipSegments(_other),
        () => MockClient((request) async {
          asked++;
          return http.Response('Not Found', 404);
        }),
      );

      expect(await lookup(), isEmpty);
      expect(await lookup(), isEmpty);
      expect(asked, 1);
    });

    test('a failed lookup is not remembered as no segments', () async {
      var asked = 0;
      Future<List<Map<String, int>>> lookup() => http.runWithClient(
        () => getSkipSegments('failvideo01'),
        () => MockClient((request) async {
          asked++;
          if (asked == 1) return http.Response('Error', 500);
          return http.Response('[{"segment":[2,4]}]', 200);
        }),
      );

      expect(await lookup(), isEmpty);
      expect(await lookup(), [
        {'start': 2, 'end': 4},
      ]);
      expect(asked, 2);
    });

    test('off means off: nothing is fetched, cached or not', () async {
      sponsorBlockSupport.value = false;
      var asked = 0;
      final segments = await http.runWithClient(
        () => getSkipSegments('offvideo001'),
        () => MockClient((request) async {
          asked++;
          return http.Response('[{"segment":[2,4]}]', 200);
        }),
      );

      expect(segments, isEmpty);
      expect(asked, 0);
    });

    test('stored segments of a download answer without a fetch', () async {
      userOfflineSongs.value = [_song(_good)];
      await Hive.box('sponsorBlockSegments').put(_good, [
        {'start': 7, 'end': 11},
      ]);
      var asked = 0;
      final segments = await http.runWithClient(
        () => getSkipSegments(_good),
        () => MockClient((request) async {
          asked++;
          return http.Response('[{"segment":[2,4]}]', 200);
        }),
      );

      expect(segments, [
        {'start': 7, 'end': 11},
      ]);
      expect(asked, 0);
    });
  });
}
