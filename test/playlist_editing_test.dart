import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/localization/app_localizations.dart';
import 'package:musify/main.dart' show audioHandler;
import 'package:musify/screens/playlist_page.dart';
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/keyboard_shortcuts_manager.dart';
import 'package:musify/services/local_sync/sync_merge.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/services/router_service.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/widgets/floating_island.dart';
import 'package:musify/widgets/song_bar.dart';
import 'package:musify/widgets/song_selection_bar.dart';

import 'support/app_harness.dart';

Map playlist(String id, {List<String> ids = const ['a', 'b', 'c']}) => {
  'ytid': id,
  'title': 'Playlist $id',
  'source': 'user-created',
  'list': [
    for (final id in ids)
      {'ytid': id, 'title': 'Track $id', 'artist': 'Artist'},
  ],
};

class _Handler extends MusifyAudioHandler {
  final added = <String>[];
  @override
  Future<void> addToQueue(Map song, {bool playNext = false}) async =>
      added.add(song['ytid']);
}

void main() {
  useAppSettings();
  setUp(() {
    offlineMode.value = true;
    userCustomPlaylists.value = [playlist('source')];
    userPlaylistFolders.value = [
      {
        'id': 'folder',
        'name': 'Folder',
        'playlists': [
          playlist('target', ids: ['b']),
        ],
      },
    ];
  });

  test('batch removal keeps tracks added since the page opened', () async {
    final snapshot = playlist('source');
    userCustomPlaylists.value = [
      playlist('source', ids: ['a', 'b', 'c', 'new']),
    ];

    expect(removeSongsFromPlaylist(snapshot, [snapshot['list'][0]]), 1);
    await Hive.box('user').flush();
    final stored = (Hive.box('user').get('customPlaylists') as List).single;
    expect((stored['list'] as List).map((song) => song['ytid']), [
      'b',
      'c',
      'new',
    ]);
    expect((snapshot['list'] as List).map((song) => song['ytid']), [
      'b',
      'c',
      'new',
    ]);
  });

  test('single removal keeps tracks added since the page opened', () async {
    final snapshot = playlist('source');
    userCustomPlaylists.value = [
      playlist('source', ids: ['a', 'b', 'c', 'new']),
    ];

    expect(removeSongFromPlaylist(snapshot, snapshot['list'][0]), isTrue);
    await Hive.box('user').flush();
    final stored = (Hive.box('user').get('customPlaylists') as List).single;
    expect((stored['list'] as List).map((song) => song['ytid']), [
      'b',
      'c',
      'new',
    ]);
    expect((snapshot['list'] as List).map((song) => song['ytid']), [
      'b',
      'c',
      'new',
    ]);
  });

  test('single removal takes every copy, in a folder too', () {
    final snapshot = playlist('target', ids: ['b', 'x', 'b']);
    userPlaylistFolders.value = [
      {
        'id': 'folder',
        'name': 'Folder',
        'playlists': [
          playlist('target', ids: ['b', 'x', 'b', 'new']),
        ],
      },
    ];

    expect(removeSongFromPlaylist(snapshot, {'ytid': 'b'}), isTrue);
    final stored =
        (userPlaylistFolders.value.single['playlists'] as List).single;
    expect((stored['list'] as List).map((song) => song['ytid']), ['x', 'new']);
  });

  test('removing one occurrence checks the index on the stored list', () {
    final snapshot = playlist('source', ids: ['a', 'b', 'a']);
    userCustomPlaylists.value = [
      playlist('source', ids: ['a', 'b', 'a', 'new']),
    ];

    // Only the second copy goes; the track added meanwhile stays.
    expect(
      removeSongFromPlaylist(snapshot, {'ytid': 'a'}, removeOneAtIndex: 2),
      isTrue,
    );
    expect(
      (userCustomPlaylists.value.single['list'] as List).map(
        (song) => song['ytid'],
      ),
      ['a', 'b', 'new'],
    );

    // A track inserted at the front meanwhile shifts every index: the
    // stale index no longer holds the song, so nothing is removed.
    userCustomPlaylists.value = [
      playlist('source', ids: ['new', 'a', 'b']),
    ];
    expect(
      removeSongFromPlaylist(snapshot, {'ytid': 'a'}, removeOneAtIndex: 0),
      isFalse,
    );
    expect(
      removeSongFromPlaylist(snapshot, {'ytid': 'b'}, removeOneAtIndex: 9),
      isFalse,
    );
    expect(
      (userCustomPlaylists.value.single['list'] as List).map(
        (song) => song['ytid'],
      ),
      ['new', 'a', 'b'],
    );
  });

  test('removing from a playlist that is gone changes nothing', () {
    final snapshot = playlist('ghost');

    expect(removeSongFromPlaylist(snapshot, snapshot['list'][0]), isFalse);
    expect((snapshot['list'] as List).map((song) => song['ytid']), [
      'a',
      'b',
      'c',
    ]);
    expect(
      (userCustomPlaylists.value.single['list'] as List).map(
        (song) => song['ytid'],
      ),
      ['a', 'b', 'c'],
    );
  });

  test('undoing a single removal restores the stored place', () {
    final snapshot = playlist('source');
    userCustomPlaylists.value = [
      playlist('source', ids: ['new', 'a', 'b', 'c']),
    ];

    final places = playlistSongPlaces(snapshot, [snapshot['list'][0]]);
    expect(places.single.index, 1);
    expect(removeSongFromPlaylist(snapshot, {'ytid': 'a'}), isTrue);
    expect(restoreSongsInPlaylist(snapshot, places), 1);
    expect(
      (userCustomPlaylists.value.single['list'] as List).map(
        (song) => song['ytid'],
      ),
      ['new', 'a', 'b', 'c'],
    );
  });

  testWidgets('moving to a folder keeps songs added after the download', (
    tester,
  ) async {
    // The offline copy a search hands over, from when the playlist was
    // downloaded; the stored playlist has gained a song since.
    final staleCopy = playlist('source', ids: ['a', 'b']);
    userCustomPlaylists.value = [
      playlist('source', ids: ['a', 'b', 'new']),
    ];
    late BuildContext context;
    await tester.pumpWidget(
      localizedApp(
        Builder(
          builder: (buildContext) {
            context = buildContext;
            return const SizedBox();
          },
        ),
      ),
    );

    await tester.runAsync(() async {
      movePlaylistToFolder(staleCopy, 'folder', context);
      await Hive.box('user').flush();
    });

    expect(userCustomPlaylists.value, isEmpty);
    final inFolder = getPlaylistsInFolder('folder')
        .firstWhere((p) => p['ytid'] == 'source');
    expect((inFolder['list'] as List).map((song) => song['ytid']), [
      'a',
      'b',
      'new',
    ]);

    // Moving back out with the same stale copy keeps them too.
    await tester.runAsync(() async {
      movePlaylistToFolder(staleCopy, null, context);
      await Hive.box('user').flush();
    });
    expect(
      (userCustomPlaylists.value.single['list'] as List).map(
        (song) => song['ytid'],
      ),
      ['a', 'b', 'new'],
    );
  });

  test('undoing a removal puts each track back in its place', () async {
    final snapshot = playlist('source', ids: ['a', 'b', 'c', 'd', 'e']);
    userCustomPlaylists.value = [snapshot];
    final picked = <Map>[snapshot['list'][1], snapshot['list'][3]];

    final places = playlistSongPlaces(snapshot, picked);
    expect(places.map((entry) => entry.index), [1, 3]);
    expect(removeSongsFromPlaylist(snapshot, picked), 2);
    // Edited meanwhile: the restore works on what is stored now.
    userCustomPlaylists.value = [
      playlist('source', ids: ['a', 'c', 'e', 'new']),
    ];

    expect(restoreSongsInPlaylist(snapshot, places), 2);
    await Hive.box('user').flush();
    final stored = (Hive.box('user').get('customPlaylists') as List).single;
    expect((stored['list'] as List).map((song) => song['ytid']), [
      'a',
      'b',
      'c',
      'd',
      'e',
      'new',
    ]);
    expect(restoreSongsInPlaylist(snapshot, places), 0);
  });

  test('undoing the dialog removal restores every copy it took', () {
    // The add-to-playlist dialog toggles a song out: every copy goes, so
    // the undo has to bring every copy back, each in its place.
    userPlaylistFolders.value = [
      {
        'id': 'folder',
        'name': 'Folder',
        'playlists': [
          playlist('target', ids: ['b', 'x', 'b', 'new']),
        ],
      },
    ];
    final stored =
        (userPlaylistFolders.value.single['playlists'] as List).single as Map;
    List<String> ids() => [
      for (final song in stored['list'] as List) song['ytid'] as String,
    ];
    final held = (stored['list'] as List).first as Map;

    final places = playlistSongPlaces(stored, [held], allCopies: true);
    expect(places.map((entry) => entry.index), [0, 2]);
    expect(removeSongFromPlaylist(stored, held), isTrue);
    expect(ids(), ['x', 'new']);

    expect(restoreSongsInPlaylist(stored, places), 2);
    expect(ids(), ['b', 'x', 'b', 'new']);
    expect(restoreSongsInPlaylist(stored, places), 0);
    expect(ids(), ['b', 'x', 'b', 'new']);
  });

  test('undoing after one copy came back restores no extra copy', () {
    final stored = playlist('source', ids: ['b', 'x', 'b']);
    userCustomPlaylists.value = [stored];
    List<String> ids() => [
      for (final song in stored['list'] as List) song['ytid'] as String,
    ];
    final held = (stored['list'] as List).first as Map;

    final places = playlistSongPlaces(stored, [held], allCopies: true);
    expect(removeSongFromPlaylist(stored, held), isTrue);
    // One copy is put back by hand before the undo is pressed.
    stored['list'] = [
      ...(stored['list'] as List),
      {'ytid': 'b', 'title': 'Track b', 'artist': 'Artist'},
    ];

    expect(restoreSongsInPlaylist(stored, places), 1);
    expect(ids(), ['b', 'x', 'b']);
  });

  test('batch undo works on the stored songs, duplicates included', () {
    // The page snapshot is stale: a track was added at the front since,
    // and its copy of the ticked song is not the stored map.
    final snapshot = playlist('source', ids: ['a', 'b', 'a']);
    userCustomPlaylists.value = [
      playlist('source', ids: ['new', 'a', 'b', 'a']),
    ];
    List<String> ids() => [
      for (final song in userCustomPlaylists.value.single['list'] as List)
        song['ytid'] as String,
    ];
    final ticked = (snapshot['list'] as List).first as Map;

    final places = playlistSongPlaces(snapshot, [ticked]);
    expect(removeSongsFromPlaylist(snapshot, [ticked]), 1);
    expect(ids(), ['new', 'b', 'a']);

    expect(restoreSongsInPlaylist(snapshot, places), 1);
    expect(ids(), ['new', 'a', 'b', 'a']);
  });

  testWidgets('adding a song already in the playlist is still refused', (
    tester,
  ) async {
    late BuildContext context;
    await tester.pumpWidget(
      localizedApp(
        Builder(
          builder: (buildContext) {
            context = buildContext;
            return const SizedBox();
          },
        ),
      ),
    );
    List<String> ids() => [
      for (final song in userCustomPlaylists.value.single['list'] as List)
        song['ytid'] as String,
    ];

    // Adding saves without awaiting; run it in the real zone and flush,
    // so the write lands before the boxes close.
    await tester.runAsync(() async {
      expect(
        addSongInCustomPlaylist(context, 'source', {
          'ytid': 'a',
          'title': 'Track a again',
        }),
        'Song is already in the playlist',
      );
      expect(ids(), ['a', 'b', 'c']);
      expect(
        addSongInCustomPlaylist(context, 'source', {
          'ytid': 'd',
          'title': 'Track d',
        }),
        'Song added',
      );
      await Hive.box('user').flush();
    });
    expect(ids(), ['a', 'b', 'c', 'd']);
  });

  test('undoing a batch removal restores the copy that was ticked', () {
    final stored = <String, dynamic>{
      'ytid': 'source',
      'title': 'Playlist source',
      'source': 'user-created',
      'list': [
        {'ytid': 'a', 'title': 'Track a first', 'artist': 'Artist'},
        {'ytid': 'b', 'title': 'Track b', 'artist': 'Artist'},
        {'ytid': 'a', 'title': 'Track a second', 'artist': 'Artist'},
      ],
    };
    userCustomPlaylists.value = [stored];
    List<String> titles() => [
      for (final song in stored['list'] as List) song['title'] as String,
    ];
    final ticked = (stored['list'] as List)[2] as Map;

    final places = playlistSongPlaces(stored, [ticked]);
    expect(removeSongsFromPlaylist(stored, [ticked]), 1);
    expect(titles(), ['Track a first', 'Track b']);

    expect(restoreSongsInPlaylist(stored, places), 1);
    expect(titles(), ['Track a first', 'Track b', 'Track a second']);
    expect(restoreSongsInPlaylist(stored, places), 0);
    expect(titles(), ['Track a first', 'Track b', 'Track a second']);
  });

  test('reorder preserves the canonical list and latest metadata in root and folder', () async {
    final root = userCustomPlaylists.value.single;
    final songs = root['list'] as List;
    final requested = [songs[2], songs[0], songs[1]];
    songs[0] = Map<String, String>.from(songs[0])..['title'] = 'Renamed';
    expect(reorderCustomPlaylist('source', requested), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final stored = (Hive.box('user').get('customPlaylists') as List).single;
    expect((stored['list'] as List).map((s) => s['ytid']), ['c', 'a', 'b']);
    expect(stored['list'][1]['title'], 'Renamed');
    expect(reorderCustomPlaylist('source', [requested.first]), isFalse);
    expect(
      reorderCustomPlaylist('source', [
        requested.first,
        requested.first,
        requested.first,
      ]),
      isFalse,
    );
    expect(
      reorderCustomPlaylist('target', [
        playlist('x', ids: ['b'])['list'][0],
      ]),
      isTrue,
    );
  });

  test('reorder keeps a playlist that holds the same song twice', () {
    userCustomPlaylists.value = [
      playlist('source', ids: ['a', 'b', 'a']),
    ];
    final songs = userCustomPlaylists.value.single['list'] as List;
    expect(
      reorderCustomPlaylist('source', [songs[1], songs[0], songs[2]]),
      isTrue,
    );
    final stored = userCustomPlaylists.value.single['list'] as List;
    expect(stored.map((s) => s['ytid']), ['b', 'a', 'a']);
    // A different set of copies is still a stale request, not a reorder.
    expect(
      reorderCustomPlaylist('source', [songs[0], songs[0], songs[0]]),
      isFalse,
    );
    expect(reorderCustomPlaylist('source', [songs[0], songs[1]]), isFalse);
  });

  test('reorder moves the duplicate copy that was dragged', () {
    userCustomPlaylists.value = [
      {
        'ytid': 'source',
        'title': 'Playlist source',
        'source': 'user-created',
        'list': [
          {'ytid': 'a', 'title': 'First copy', 'artist': 'Artist'},
          {'ytid': 'b', 'title': 'Track b', 'artist': 'Artist'},
          {'ytid': 'a', 'title': 'Second copy', 'artist': 'Artist'},
        ],
      },
    ];
    final songs = userCustomPlaylists.value.single['list'] as List;
    List<String> titles() => [
      for (final song in userCustomPlaylists.value.single['list'] as List)
        song['title'] as String,
    ];

    // Dragging the last copy to the front keeps that copy first.
    expect(
      reorderCustomPlaylist('source', [songs[2], songs[0], songs[1]]),
      isTrue,
    );
    expect(titles(), ['Second copy', 'First copy', 'Track b']);

    // An older snapshot holds copies of the maps, not the maps themselves:
    // the copies are still told apart, and stored metadata wins.
    final snapshot = [
      for (final song in songs) Map<String, dynamic>.from(song as Map),
    ];
    (songs[0] as Map)['title'] = 'Renamed copy';
    expect(
      reorderCustomPlaylist('source', [snapshot[1], snapshot[2], snapshot[0]]),
      isTrue,
    );
    expect(titles(), ['Track b', 'Second copy', 'Renamed copy']);
  });

  test('a saved playlist cover survives reopen and Local Sync', () async {
    const cover = 'data:image/jpeg;base64,AA==';
    final source = userCustomPlaylists.value.single;
    final target =
        (userPlaylistFolders.value.single['playlists'] as List).single;

    expect(
      await updateCustomPlaylistMetadata('source', {
        'title': 'New cover',
        'image': cover,
        'list': [],
      }),
      isTrue,
    );
    expect(
      await updateCustomPlaylistMetadata('target', {
        'title': 'Folder cover',
        'image': cover,
      }),
      isTrue,
    );
    expect(source['title'], 'Playlist source');
    expect(target['title'], 'Playlist target');

    await Hive.box('user').close();
    final user = await Hive.openBox('user');
    final document = SyncDocument()
      ..capture(
        {
          'customPlaylists': user.get('customPlaylists'),
          'playlistFolders': user.get('playlistFolders'),
        },
        null,
        'device',
      );
    final synced = document.materialize();
    final root = (synced['customPlaylists'] as List).single;
    final folder = (synced['playlistFolders'] as List).single;
    final nested = (folder['playlists'] as List).single;
    expect(root['image'], cover);
    expect(root['list'], hasLength(3));
    expect(nested['image'], cover);
    expect(nested['list'], hasLength(1));
  });

  test('manual CSV rows keep their position across concurrent edits', () async {
    final stored = playlist(
      'source',
      ids: ['user-first', 'a', 'c', 'user-last'],
    );
    userCustomPlaylists.value = [stored];
    final count = await insertReviewedPlaylistSongs(
      'source',
      {
        0: {'ytid': 'a'},
        2: {'ytid': 'c'},
        3: {'ytid': 'removed'},
      },
      {
        1: {'ytid': 'b'},
        4: {'ytid': 'e'},
        5: {'ytid': 'c'},
      },
    );

    expect(count, 2);
    final saved = (Hive.box('user').get('customPlaylists') as List).single;
    expect((saved['list'] as List).map((song) => song['ytid']), [
      'user-first',
      'a',
      'b',
      'c',
      'e',
      'user-last',
    ]);
  });

  test('creating with a cover saves it with an empty song list', () async {
    const cover = 'data:image/jpeg;base64,AA==';
    final id = await createCustomPlaylist('New playlist', cover);
    await Hive.box('user').close();
    final user = await Hive.openBox('user');
    final saved = (user.get('customPlaylists') as List).last;
    expect(saved['ytid'], id);
    expect(saved['image'], cover);
    expect(saved['list'], isEmpty);
  });

  test(
    'moving across folders preserves selection order and handles duplicates',
    () async {
      final source = userCustomPlaylists.value.single;
      final songs = source['list'] as List;
      expect(
        await moveSongsToCustomPlaylist('source', 'target', [
          songs[2],
          songs[1],
        ]),
        2,
      );
      expect((source['list'] as List).map((s) => s['ytid']), ['a']);
      final storedFolders = Hive.box('user').get('playlistFolders') as List;
      final targetSongs = storedFolders.single['playlists'][0]['list'] as List;
      expect(targetSongs.map((s) => s['ytid']), ['b', 'c']);
      expect(
        await moveSongsToCustomPlaylist('source', 'source', [songs.first]),
        0,
      );
    },
  );

  test('moving a song that sits twice in the source moves one copy', () async {
    userCustomPlaylists.value = [
      playlist('source', ids: ['a', 'b', 'a']),
    ];
    final source = userCustomPlaylists.value.single;
    final songs = source['list'] as List;
    expect(await moveSongsToCustomPlaylist('source', 'target', [songs[2]]), 1);
    expect((source['list'] as List).map((s) => s['ytid']), ['a', 'b']);
    final storedFolders = Hive.box('user').get('playlistFolders') as List;
    final targetSongs = storedFolders.single['playlists'][0]['list'] as List;
    expect(targetSongs.map((s) => s['ytid']), ['b', 'a']);
  });

  test(
    'a move whose source cannot be saved leaves the songs where they were',
    () async {
      final source = userCustomPlaylists.value.single;
      final songs = source['list'] as List;
      // Storage cannot encode this playlist, so saving the source fails.
      userCustomPlaylists.value = [
        ...userCustomPlaylists.value,
        {'ytid': 'unwritable', 'bad': Object()},
      ];

      await expectLater(
        moveSongsToCustomPlaylist('source', 'target', [songs[1], songs[2]]),
        throwsA(anything),
      );

      expect((source['list'] as List).map((s) => s['ytid']), ['a', 'b', 'c']);
      final storedFolders = Hive.box('user').get('playlistFolders') as List;
      final targetSongs = storedFolders.single['playlists'][0]['list'] as List;
      // It already listed b before the move; only c was added and taken back.
      expect(targetSongs.map((s) => s['ytid']), ['b']);
    },
  );

  test(
    'a move whose destination cannot be saved leaves no ghost copy',
    () async {
      final source = userCustomPlaylists.value.single;
      final songs = source['list'] as List;
      final target =
          (userPlaylistFolders.value.single['playlists'] as List).single as Map;
      // Storage cannot encode the folders, so saving the destination fails.
      userPlaylistFolders.value = [
        ...userPlaylistFolders.value,
        {'id': 'unwritable', 'playlists': [], 'bad': Object()},
      ];

      await expectLater(
        moveSongsToCustomPlaylist('source', 'target', [songs[1], songs[2]]),
        throwsA(anything),
      );

      expect((source['list'] as List).map((s) => s['ytid']), ['a', 'b', 'c']);
      // It already listed b before the move; c must not stay behind in the
      // published destination, or a later save would persist the ghost.
      expect((target['list'] as List).map((s) => s['ytid']), ['b']);
      final published =
          (userPlaylistFolders.value.first['playlists'] as List).single as Map;
      expect((published['list'] as List).map((s) => s['ytid']), ['b']);

      // A later successful save writes the destination without the ghost.
      userPlaylistFolders.value = [userPlaylistFolders.value.first];
      expect(await replaceCustomPlaylist('target', {...target}), isTrue);
      final storedFolders = Hive.box('user').get('playlistFolders') as List;
      final targetSongs = storedFolders.single['playlists'][0]['list'] as List;
      expect(targetSongs.map((s) => s['ytid']), ['b']);
    },
  );

  testWidgets('moving keeps what changed in the source meanwhile', (
    tester,
  ) async {
    late BuildContext context;
    await tester.pumpWidget(
      localizedApp(
        Builder(
          builder: (built) {
            context = built;
            return const SizedBox();
          },
        ),
      ),
    );
    // Lists read from storage hold any map, as here.
    Map editable(Map p) => {...p, 'list': List<dynamic>.of(p['list'] as List)};
    userCustomPlaylists.value = [
      editable(playlist('source', ids: ['a', 'b'])),
      editable(playlist('other', ids: [])),
    ];
    List<String> ids(Map playlist) => [
      for (final song in playlist['list'] as List) song['ytid'] as String,
    ];
    List<String> stored(String id) => ids(
      (Hive.box('user').get('customPlaylists') as List).firstWhere(
        (playlist) => playlist['ytid'] == id,
      ),
    );

    await tester.runAsync(() async {
      // An undo puts a removed song back while the move is being saved.
      final moving = moveSongsToCustomPlaylist('source', 'target', [
        {'ytid': 'a'},
      ]);
      addSongInCustomPlaylist(context, 'source', {
        'ytid': 'restored',
        'title': 'Track restored',
      }, indexToInsert: 1);
      await moving;
    });
    expect(stored('source'), ['restored', 'b']);

    await tester.runAsync(
      () => Future.wait([
        moveSongsToCustomPlaylist('source', 'target', [
          {'ytid': 'restored'},
        ]),
        moveSongsToCustomPlaylist('source', 'other', [
          {'ytid': 'b'},
        ]),
      ]),
    );
    expect(stored('source'), isEmpty);
    expect(stored('other'), ['b']);
  });

  Future<void> mount(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    audioHandler = _Handler();
    await tester.pumpWidget(
      localizedApp(
        PlaylistPage(playlistData: userCustomPlaylists.value.single),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.scrollUntilVisible(
      find.byType(SongBar).first,
      200,
      scrollable: find.byType(Scrollable).first,
    );
  }

  testWidgets(
    'removing the second copy removes that copy and undo restores it',
    (tester) async {
      userCustomPlaylists.value = [
        <String, dynamic>{
          'ytid': 'source',
          'title': 'Playlist source',
          'source': 'user-created',
          'list': [
            {'ytid': 'a', 'title': 'Track a first', 'artist': 'Artist'},
            {'ytid': 'b', 'title': 'Track b', 'artist': 'Artist'},
            {'ytid': 'a', 'title': 'Track a second', 'artist': 'Artist'},
          ],
        },
      ];
      List<String> titles() => [
        for (final song in userCustomPlaylists.value.single['list'] as List)
          song['title'] as String,
      ];
      await mount(tester);

      final bars = tester.widgetList<SongBar>(find.byType(SongBar)).toList();
      expect(bars, hasLength(3));
      // The removal and the undo each save without awaiting; run them in
      // the real zone and flush, so the writes land before the boxes close.
      await tester.runAsync(() async {
        bars.last.onRemove!();
        await Hive.box('user').flush();
      });
      await tester.pump();
      expect(titles(), ['Track a first', 'Track b']);

      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('UNDO'), findsOneWidget);
      final undo = tester.widget<SnackBarAction>(find.byType(SnackBarAction));
      await tester.runAsync(() async {
        undo.onPressed();
        await Hive.box('user').flush();
      });
      await tester.pump();
      expect(titles(), ['Track a first', 'Track b', 'Track a second']);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 30));
    },
  );

  testWidgets('a failed move rolls back the open playlist page', (
    tester,
  ) async {
    await mount(tester);
    expect(find.text('Track a'), findsOneWidget);
    userCustomPlaylists.value = [
      ...userCustomPlaylists.value,
      {'ytid': 'unwritable', 'bad': Object()},
    ];

    Object? failure;
    await tester.runAsync(() async {
      try {
        await moveSongsToCustomPlaylist('source', 'target', [
          {'ytid': 'a'},
        ]);
      } catch (error) {
        failure = error;
      }
    });
    expect(failure, isNotNull);
    await tester.pump();
    expect(find.text('Track a'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 30));
  });

  testWidgets(
    'long press selects songs, checkbox taps preserve order when queueing',
    (tester) async {
      await mount(tester);
      await tester.longPress(find.text('Track c'));
      await tester.pump();
      await tester.tap(find.text('Track a'));
      await tester.pump();
      expect(find.byType(SongSelectionBar), findsOneWidget);
      expect(find.text('2 songs selected'), findsOneWidget);
      expect(find.byType(ReorderableDragStartListener), findsNothing);
      await tester.tap(find.widgetWithText(TextButton, 'Add to queue'));
      await tester.pump();
      expect((audioHandler as _Handler).added, ['c', 'a']);
      expect(find.byType(SongSelectionBar), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 30));
    },
  );

  testWidgets(
    'manual reorder uses final insertion index and search hides handles',
    (tester) async {
      await mount(tester);
      expect(find.byType(ReorderableDragStartListener), findsNothing);
      expect(find.byTooltip('Select songs'), findsNothing);
      expect(
        tester.widget<IslandScaffold>(find.byType(IslandScaffold)).actions,
        isEmpty,
      );
      await tester.ensureVisible(find.byTooltip('Reorder songs'));
      await tester.tap(find.byTooltip('Reorder songs'));
      await tester.pump();
      expect(find.byType(ReorderableDragStartListener), findsWidgets);
      await tester.ensureVisible(find.byTooltip('Finish reordering'));
      await tester.tap(find.byTooltip('Finish reordering'));
      await tester.pump();
      expect(find.byType(ReorderableDragStartListener), findsNothing);
      await tester.ensureVisible(find.byTooltip('Reorder songs'));
      await tester.tap(find.byTooltip('Reorder songs'));
      await tester.pump();

      await tester.runAsync(() async {
        tester
            .widget<SliverReorderableList>(find.byType(SliverReorderableList))
            .onReorderItem!(0, 2);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        await Hive.box('user').flush();
      });
      await tester.pump();
      expect(
        (userCustomPlaylists.value.single['list'] as List).map(
          (s) => s['ytid'],
        ),
        ['b', 'c', 'a'],
      );
      tester.widget<IslandScaffold>(find.byType(IslandScaffold)).onFilter!(
        'Track b',
      );
      await tester.pump();
      expect(find.byType(ReorderableDragStartListener), findsNothing);
      tester.widget<IslandScaffold>(find.byType(IslandScaffold)).onFilter!('');
      await tester.pump();
      expect(find.byType(ReorderableDragStartListener), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 30));
    },
  );

  testWidgets('leaving the playlist by shortcut cancels the pending move', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    audioHandler = _Handler();
    dynamicBackground.value = false;
    addTearDown(() => dynamicBackground.value = true);
    final source = playlist('source', ids: ['a']);
    final target = playlist('target', ids: []);
    userCustomPlaylists.value = [source, target];
    userPlaylistFolders.value = [];

    final router = GoRouter(
      initialLocation: '/home/playlist/source',
      routes: [
        ShellRoute(
          builder: (_, _, child) => child,
          routes: [
            GoRoute(
              path: '/home',
              builder: (_, _) => const Scaffold(body: Text('Home')),
              routes: [
                GoRoute(
                  path: 'playlist/:id',
                  builder: (_, _) => PlaylistPage(playlistData: source),
                ),
              ],
            ),
          ],
        ),
      ],
    );
    addTearDown(router.dispose);
    NavigationManager.router = router;
    await tester.pumpWidget(
      MaterialApp.router(
        routerConfig: router,
        localizationsDelegates: const [
          AppLocalizations.delegate,
          ...GlobalMaterialLocalizations.delegates,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (_, child) => GlobalShortcuts(child: child!),
      ),
    );
    await tester.pumpAndSettle();
    await tester.longPress(find.text('Track a'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Move to playlist'));
    await tester.pumpAndSettle();

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.digit1);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(router.state.uri.path, '/home');
    expect(find.text('Playlist target'), findsOneWidget);

    await tester.tap(find.text('Playlist target'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byType(AlertDialog), findsNothing);
    expect(source['list'], hasLength(1));
    expect(target['list'], isEmpty);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  }, variant: const TargetPlatformVariant({TargetPlatform.linux}));
}
