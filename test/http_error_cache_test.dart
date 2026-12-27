import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart' show Scaffold;
import 'package:musify/services/playlists_manager.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

import 'support/app_harness.dart';

Map<String, dynamic> _musicRow(String id, String title) => {
  'musicResponsiveListItemRenderer': {
    'playlistItemData': {'videoId': id},
    'flexColumns': [
      {
        'musicResponsiveListItemFlexColumnRenderer': {
          'text': {
            'runs': [
              {'text': title},
            ],
          },
        },
      },
      {
        'musicResponsiveListItemFlexColumnRenderer': {
          'text': {
            'runs': [
              {'text': 'Artist'},
            ],
          },
        },
      },
    ],
    'fixedColumns': [
      {
        'musicResponsiveListItemFixedColumnRenderer': {
          'text': {
            'runs': [
              {'text': '3:00'},
            ],
          },
        },
      },
    ],
  },
};

Map<String, dynamic> _musicFirstPage({
  bool continuation = true,
  String token = 'tok2',
  bool empty = false,
}) => {
  'contents': {
    'twoColumnBrowseResultsRenderer': {
      'secondaryContents': {
        'sectionListRenderer': {
          'contents': [
            {
              'musicPlaylistShelfRenderer': {
                'contents': [
                  if (!empty) _musicRow('aaaaaaaaaaa', 'Song A'),
                  if (continuation)
                    {
                      'continuationItemRenderer': {
                        'continuationEndpoint': {
                          'continuationCommand': {'token': token},
                        },
                      },
                    },
                ],
              },
            },
          ],
        },
      },
    },
  },
};

/// A YouTube that serves one music playlist page and then fails the
/// continuation, serves a titled empty playlist, or refuses the browse
/// fallback, depending on the playlist id asked for.
/// Browse requests by id, across every mock: the app's client keeps
/// the first mock it was built with for the whole file.
final _browses = <String, int>{};

http.Client _youtube() => MockClient((request) async {
  if (request.method == 'GET') {
    final id = request.url.queryParameters['list'] ?? '';
    final data = id.startsWith('PLgone')
        ? {
            'alerts': [
              {
                'alertRenderer': {'type': 'ERROR'},
              },
            ],
          }
        : {
            'metadata': {
              'playlistMetadataRenderer': {'title': 'Title of $id'},
            },
          };
    return http.Response(
      '<script id="yt-initial-data">${jsonEncode(data)}</script>',
      200,
      request: request,
    );
  }
  final body = jsonDecode(request.body) as Map<String, dynamic>;
  if (body.containsKey('continuation')) {
    // A 200 whose body carries no item container at all, and a 200
    // whose recognized container is simply empty.
    if (body['continuation'] == 'tok-structure') {
      return http.Response(
        jsonEncode({'responseContext': <String, dynamic>{}}),
        200,
        request: request,
      );
    }
    if (body['continuation'] == 'tok-empty') {
      return http.Response(
        jsonEncode({
          'onResponseReceivedActions': [
            {
              'appendContinuationItemsAction': {
                'continuationItems': <dynamic>[],
              },
            },
          ],
        }),
        200,
        request: request,
      );
    }
    return http.Response(
      jsonEncode({
        'error': {'code': 403, 'message': 'Forbidden'},
      }),
      403,
      request: request,
    );
  }
  final browseId = body['browseId']?.toString() ?? '';
  _browses[browseId] = (_browses[browseId] ?? 0) + 1;
  if (browseId.startsWith('VLPLfirstempty')) {
    return http.Response(
      jsonEncode(_musicFirstPage(continuation: false, empty: true)),
      200,
      request: request,
    );
  }
  if (browseId.startsWith('VLPLstructure')) {
    return http.Response(
      jsonEncode(_musicFirstPage(token: 'tok-structure')),
      200,
      request: request,
    );
  }
  if (browseId.startsWith('VLPLemptycont')) {
    return http.Response(
      jsonEncode(_musicFirstPage(token: 'tok-empty')),
      200,
      request: request,
    );
  }
  if (browseId.startsWith('VLPLcachefail') ||
      browseId.startsWith('VLPLupdatecachefail')) {
    return http.Response(
      jsonEncode(_musicFirstPage(continuation: false)),
      200,
      request: request,
    );
  }
  if (browseId.startsWith('VLPLpartial') || browseId.startsWith('VLPLupdate')) {
    return http.Response(jsonEncode(_musicFirstPage()), 200, request: request);
  }
  if (browseId == 'PLbrowsefail') {
    return http.Response(
      jsonEncode({
        'error': {'code': 403, 'message': 'Forbidden'},
      }),
      403,
      request: request,
    );
  }
  // The music client knows nothing of the other playlists, and the web
  // browse fallback answers empty: a titled playlist with no songs.
  return http.Response('{}', 200, request: request);
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useAppSettings(inMemory: true);

  setUp(() async {
    await Hive.box('cache').clear();
  });

  test(
    'a failed continuation page does not cache the partial playlist',
    () async {
      final songs = await http.runWithClient(
        () => getSongsFromPlaylist('PLpartial1'),
        _youtube,
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(songs, isEmpty);
      expect(Hive.box('cache').containsKey('playlistSongsPLpartial1'), isFalse);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test('a continuation page without an item container does not cache '
      'the partial playlist', () async {
    final songs = await http.runWithClient(
      () => getSongsFromPlaylist('PLstructure1'),
      _youtube,
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(songs, isEmpty);
    expect(Hive.box('cache').containsKey('playlistSongsPLstructure1'), isFalse);
  }, timeout: const Timeout(Duration(seconds: 30)));

  testWidgets(
    'a continuation page without an item container keeps the previous '
    'list and cache',
    (tester) async {
      const oldSongs = [
        {'ytid': 'oldoldoldol', 'title': 'Old', 'artist': 'Artist'},
      ];
      final playlist = <String, dynamic>{
        'ytid': 'PLstructureupdate1',
        'title': 'Old playlist',
        'list': oldSongs,
      };
      playlists.add(playlist);
      addTearDown(() => playlists.remove(playlist));
      await tester.runAsync(
        () =>
            Hive.box('cache').put('playlistSongsPLstructureupdate1', oldSongs),
      );

      late BuildContext context;
      await tester.pumpWidget(
        localizedApp(
          Builder(
            builder: (ctx) {
              context = ctx;
              return const SizedBox();
            },
          ),
        ),
      );

      final updated = await tester.runAsync(
        () => http.runWithClient(
          () => updatePlaylistList(context, 'PLstructureupdate1'),
          _youtube,
        ),
      );

      expect(updated, isNull);
      expect(playlist['list'], oldSongs);
      expect(
        Hive.box('cache').get('playlistSongsPLstructureupdate1'),
        oldSongs,
      );
      await tester.pump(const Duration(seconds: 4));
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'a recognized empty continuation page ends the playlist normally',
    () async {
      final songs = await http.runWithClient(
        () => getSongsFromPlaylist('PLemptycont1'),
        _youtube,
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(songs, hasLength(1));
      expect(songs.single['title'], 'Song A');
      expect(Hive.box('cache').get('playlistSongsPLemptycont1'), hasLength(1));
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'a first page with a recognized empty container is cached as empty',
    () async {
      final songs = await http.runWithClient(
        () => getSongsFromPlaylist('PLfirstempty1'),
        _youtube,
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(songs, isEmpty);
      expect(Hive.box('cache').get('playlistSongsPLfirstempty1'), isEmpty);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test('a really empty playlist is cached as empty', () async {
    final songs = await http.runWithClient(
      () => getSongsFromPlaylist('PLempty1'),
      _youtube,
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(songs, isEmpty);
    expect(Hive.box('cache').get('playlistSongsPLempty1'), isEmpty);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test(
    'a playlist whose browse fallback fails is not cached as empty',
    () async {
      final songs = await http.runWithClient(
        () => getSongsFromPlaylist('PLbrowsefail'),
        _youtube,
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(songs, isEmpty);
      expect(
        Hive.box('cache').containsKey('playlistSongsPLbrowsefail'),
        isFalse,
      );
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test('a gone playlist is not cached as empty', () async {
    final songs = await http.runWithClient(
      () => getSongsFromPlaylist('PLgone1'),
      _youtube,
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(songs, isEmpty);
    expect(Hive.box('cache').containsKey('playlistSongsPLgone1'), isFalse);
  }, timeout: const Timeout(Duration(seconds: 30)));

  testWidgets('a failed intermediate page keeps the previous list and cache', (
    tester,
  ) async {
    const oldSongs = [
      {'ytid': 'oldoldoldol', 'title': 'Old', 'artist': 'Artist'},
    ];
    final playlist = <String, dynamic>{
      'ytid': 'PLupdate1',
      'title': 'Old playlist',
      'list': oldSongs,
    };
    playlists.add(playlist);
    addTearDown(() => playlists.remove(playlist));
    await tester.runAsync(
      () => Hive.box('cache').put('playlistSongsPLupdate1', oldSongs),
    );

    late BuildContext context;
    await tester.pumpWidget(
      localizedApp(
        Builder(
          builder: (ctx) {
            context = ctx;
            return const SizedBox();
          },
        ),
      ),
    );

    final updated = await tester.runAsync(
      () => http.runWithClient(
        () => updatePlaylistList(context, 'PLupdate1'),
        _youtube,
      ),
    );

    expect(updated, isNull);
    expect(playlist['list'], oldSongs);
    expect(Hive.box('cache').get('playlistSongsPLupdate1'), oldSongs);
    await tester.pump(const Duration(seconds: 4));
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('a really empty playlist is served from its empty cache', () async {
    _browses.clear();
    final first = await http.runWithClient(
      () => getSongsFromPlaylist('PLempty2'),
      _youtube,
    );
    final second = await http.runWithClient(
      () => getSongsFromPlaylist('PLempty2'),
      _youtube,
    );

    expect(first, isEmpty);
    expect(second, isEmpty);
    expect(_browses['VLPLempty2'], 1);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('a failing cache write does not discard the songs just read', () async {
    playlistSongsCacheFault = (key) async => throw StateError('cache write');
    addTearDown(() => playlistSongsCacheFault = null);

    final songs = await http.runWithClient(
      () => getSongsFromPlaylist('PLcachefail1'),
      _youtube,
    );

    expect(songs, hasLength(1));
    expect(songs.single['title'], 'Song A');
  }, timeout: const Timeout(Duration(seconds: 30)));

  testWidgets('a failing cache write does not discard a playlist update', (
    tester,
  ) async {
    final playlist = <String, dynamic>{
      'ytid': 'PLupdatecachefail1',
      'title': 'Old playlist',
      'list': [
        {'ytid': 'oldoldoldol', 'title': 'Old', 'artist': 'Artist'},
      ],
    };
    playlists.add(playlist);
    addTearDown(() => playlists.remove(playlist));
    playlistSongsCacheFault = (key) async => throw StateError('cache write');
    addTearDown(() => playlistSongsCacheFault = null);

    late BuildContext context;
    await tester.pumpWidget(
      localizedApp(
        Scaffold(
          body: Builder(
            builder: (ctx) {
              context = ctx;
              return const SizedBox();
            },
          ),
        ),
      ),
    );

    final updated = await tester.runAsync(
      () => http.runWithClient(
        () => updatePlaylistList(context, 'PLupdatecachefail1'),
        _youtube,
      ),
    );

    expect(updated, isNotNull);
    expect(playlist['list'] as List, hasLength(1));
    expect((playlist['list'] as List).single['title'], 'Song A');
    await tester.pump(const Duration(seconds: 4));
  }, timeout: const Timeout(Duration(seconds: 30)));

  test(
    'sendPost with validate throws on an error payload sent with 200',
    () async {
      final client = YoutubeHttpClient(
        MockClient(
          (request) async => http.Response(
            jsonEncode({
              'error': {'code': 403, 'message': 'Forbidden'},
            }),
            200,
            request: request,
          ),
        ),
      );
      addTearDown(client.close);

      await expectLater(
        client.sendPost('browse', const {}, validate: true),
        throwsA(isA<FatalFailureException>()),
      );
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );
}
