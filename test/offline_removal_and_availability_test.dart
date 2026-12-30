import 'dart:async';
import 'dart:io';

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/services/common_services.dart';
import 'package:musify/services/download_manager.dart';
import 'package:musify/services/io_service.dart';
import 'package:musify/services/offline_downloads_service.dart';
import 'package:musify/services/playlist_download_service.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/widgets/playlist_page/download_button.dart';

import 'support/app_harness.dart';

void main() {
  useAppSettings(inMemory: true);

  test(
    'removeSongFromOffline waits for an active exclusive storage operation',
    () async {
      final root = Directory.systemTemp.createTempSync('zenify_remove_wait');
      addTearDown(() => root.deleteSync(recursive: true));
      applicationDirPath = downloadsDirPath = root.path;
      Directory('${root.path}/${FilePaths.tracksDir}')
          .createSync(recursive: true);

      const id = 'aaaaaaaaaaa';
      final audio = File(FilePaths.getAudioPath(id))..writeAsStringSync('data');
      userOfflineSongs.value = [
        {'ytid': id, 'audioPath': audio.path},
      ];
      addTearDown(() => userOfflineSongs.value = []);

      final entered = Completer<void>();
      final release = Completer<void>();
      final holder = DownloadManager.instance.withExclusiveStorage(() async {
        entered.complete();
        await release.future;
      });
      await entered.future;

      final removal = removeSongFromOffline(id);
      await Future<void>.delayed(Duration.zero);
      expect(audio.existsSync(), isTrue);

      release.complete();
      await holder;
      expect(await removal, isTrue);
      expect(audio.existsSync(), isFalse);
      expect(userOfflineSongs.value, isEmpty);
    },
  );

  test('removing many downloads writes the registry once', () async {
    final root = Directory.systemTemp.createTempSync('zenify_remove_many');
    addTearDown(() => root.deleteSync(recursive: true));
    applicationDirPath = downloadsDirPath = root.path;
    Directory('${root.path}/${FilePaths.tracksDir}')
        .createSync(recursive: true);

    Map<String, dynamic> stored(String id) {
      final audio = File(FilePaths.getAudioPath(id))..writeAsStringSync('data');
      return {'ytid': id, 'audioPath': audio.path};
    }

    final kept = stored('ccccccccccc');
    userOfflineSongs.value = [
      stored('aaaaaaaaaaa'),
      stored('bbbbbbbbbbb'),
      kept,
    ];
    offlinePlaylistService.offlinePlaylists.value = [
      {
        'ytid': 'playlist',
        'list': [
          {'ytid': 'aaaaaaaaaaa'},
          {'ytid': 'ccccccccccc'},
        ],
      },
    ];
    addTearDown(() {
      userOfflineSongs.value = [];
      offlinePlaylistService.offlinePlaylists.value = [];
    });

    var registryWrites = 0;
    void count() => registryWrites++;
    userOfflineSongs.addListener(count);
    addTearDown(() => userOfflineSongs.removeListener(count));

    final removed = await offlinePlaylistService
        .removeSongsFromOfflineAndResync([
          'aaaaaaaaaaa',
          'bbbbbbbbbbb',
          'ddddddddddd',
        ]);

    // Only the two that were stored count, in one registry write, and the
    // playlist that lost a song is no longer marked offline.
    expect(removed, 2);
    expect(registryWrites, 1);
    expect(userOfflineSongs.value, [kept]);
    expect(File(FilePaths.getAudioPath('aaaaaaaaaaa')).existsSync(), isFalse);
    expect(File(FilePaths.getAudioPath('bbbbbbbbbbb')).existsSync(), isFalse);
    expect(File(FilePaths.getAudioPath('ccccccccccc')).existsSync(), isTrue);
    expect(offlinePlaylistService.offlinePlaylists.value, isEmpty);
  });

  test(
    'an individual download rechecks the file after storage removal',
    () async {
      offlineMode.value = true;
      addTearDown(() => offlineMode.value = false);
      final root = await Directory.systemTemp.createTemp(
        'zenify_download_race',
      );
      addTearDown(() => root.delete(recursive: true));
      applicationDirPath = downloadsDirPath = root.path;
      await Directory('${root.path}/${FilePaths.tracksDir}').create();
      const id = 'abcdefghijk';
      final audio = await File(FilePaths.getAudioPath(id))
          .writeAsString('audio');
      final song = {
        'ytid': id,
        'audioPath': audio.path,
        'playlistOnlyDownload': true,
      };
      userOfflineSongs.value = [song];
      addTearDown(() => userOfflineSongs.value = []);

      final entered = Completer<void>();
      final release = Completer<void>();
      final deletion = DownloadManager.instance.withExclusiveStorage(() async {
        entered.complete();
        await release.future;
        await audio.delete();
        userOfflineSongs.value = [];
      });
      await entered.future;
      var settled = false;
      final individual = makeSongOffline(song)
          .whenComplete(() => settled = true);
      try {
        await Future<void>.delayed(Duration.zero);
        expect(settled, isFalse);
      } finally {
        release.complete();
        await deletion;
      }
      expect(await individual, isFalse);
    },
  );

  test('a cancelled playlist can finish while storage is locked', () async {
    const song = {'ytid': 'abcdefghijk'};
    userOfflineSongs.value = [song];
    addTearDown(() => userOfflineSongs.value = []);

    final completed = await DownloadManager.instance.withExclusiveStorage(
      () => makeSongOffline(
        song,
        fromPlaylist: true,
        cancelled: () => true,
      ).timeout(const Duration(seconds: 2)),
    );
    expect(completed, isFalse);
  });

  testWidgets(
    'PlaylistDownloadButton offers download when a stored playlist has missing audio',
    (tester) async {
      final root = Directory.systemTemp.createTempSync('zenify_unavail_pl');
      addTearDown(() => root.deleteSync(recursive: true));
      offlineMode.value = false;
      addTearDown(() => offlineMode.value = false);
      applicationDirPath = downloadsDirPath = root.path;
      Directory('${root.path}/${FilePaths.tracksDir}')
          .createSync(recursive: true);

      const songId = 'bbbbbbbbbbb';
      const playlistId = 'PL_missing_audio';
      final audio = File(FilePaths.getAudioPath(songId))..writeAsStringSync('');
      final song = {'ytid': songId, 'title': 'Song', 'audioPath': audio.path};
      expect(
        await tester.runAsync(() => hasStoredOfflineAudio(songId, song)),
        isFalse,
      );
      final playlist = {
        'ytid': playlistId,
        'title': 'Offline list',
        'list': [song],
      };

      userOfflineSongs.value = [song];
      offlinePlaylistService.offlinePlaylists.value = [playlist];
      addTearDown(() async {
        userOfflineSongs.value = [];
        offlinePlaylistService.offlinePlaylists.value = [];
        await offlinePlaylistService.validateStoredPlaylists();
      });

      await tester.runAsync(offlinePlaylistService.validateStoredPlaylists);
      expect(offlinePlaylistService.isPlaylistUnavailable(playlistId), isTrue);

      await tester.pumpWidget(
        localizedApp(
          Scaffold(
            body: PlaylistDownloadButton(
              playlistId: playlistId,
              resolvePlaylist: () async => playlist,
              songs: [song],
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byIcon(FluentIcons.arrow_download_24_filled), findsOneWidget);
      expect(
        find.byIcon(FluentIcons.arrow_download_off_24_filled),
        findsNothing,
      );

      // Once the missing audio file is restored, validation marks it offline again.
      audio.writeAsStringSync('restored audio');
      await tester.runAsync(offlinePlaylistService.validateStoredPlaylists);
      await tester.pump();

      expect(offlinePlaylistService.isPlaylistUnavailable(playlistId), isFalse);
      expect(
        find.byIcon(FluentIcons.arrow_download_off_24_filled),
        findsOneWidget,
      );
    },
  );

  test('removeOfflinePlaylist deletes songs in liked or non-offline playlists but keeps songs in other offline playlists', () async {
    final root = Directory.systemTemp.createTempSync('zenify_remove_pl');
    addTearDown(() => root.deleteSync(recursive: true));
    applicationDirPath = downloadsDirPath = root.path;
    Directory('${root.path}/${FilePaths.tracksDir}')
        .createSync(recursive: true);

    final audioLiked = File(FilePaths.getAudioPath('song_liked'))
      ..writeAsStringSync('a');
    final audioCustom = File(FilePaths.getAudioPath('song_custom'))
      ..writeAsStringSync('b');
    final audioShared = File(FilePaths.getAudioPath('song_shared'))
      ..writeAsStringSync('c');

    final likedSong = {
      'ytid': 'song_liked',
      'title': 'Liked',
      'audioPath': audioLiked.path,
      'playlistOnlyDownload': true,
    };
    final customSong = {
      'ytid': 'song_custom',
      'title': 'Custom',
      'audioPath': audioCustom.path,
      'playlistOnlyDownload': true,
    };
    final sharedSong = {
      'ytid': 'song_shared',
      'title': 'Shared',
      'audioPath': audioShared.path,
      'playlistOnlyDownload': true,
    };

    userOfflineSongs.value = [likedSong, customSong, sharedSong];
    userLikedSongsList.value = [likedSong];
    userCustomPlaylists.value = [
      {
        'ytid': 'custom_not_offline',
        'title': 'Online Custom',
        'list': [customSong],
      },
    ];
    offlinePlaylistService.offlinePlaylists.value = [
      {
        'ytid': 'pl_a',
        'title': 'Playlist A',
        'list': [likedSong, customSong, sharedSong],
      },
      {
        'ytid': 'pl_b',
        'title': 'Playlist B',
        'list': [sharedSong],
      },
    ];
    addTearDown(() {
      userOfflineSongs.value = [];
      userLikedSongsList.value = [];
      userCustomPlaylists.value = [];
      offlinePlaylistService.offlinePlaylists.value = [];
    });

    await offlinePlaylistService.removeOfflinePlaylist('pl_a');

    expect(offlinePlaylistService.isPlaylistDownloaded('pl_a'), isFalse);
    expect(offlinePlaylistService.isPlaylistDownloaded('pl_b'), isTrue);
    expect(audioLiked.existsSync(), isFalse);
    expect(audioCustom.existsSync(), isFalse);
    expect(audioShared.existsSync(), isTrue);
    expect(userOfflineSongs.value.map((s) => s['ytid']).toList(), [
      'song_shared',
    ]);
  });

  test(
    'removing a playlist preserves independent and legacy downloads',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'zenify_keep_download',
      );
      addTearDown(() => root.delete(recursive: true));
      applicationDirPath = downloadsDirPath = root.path;
      await Directory('${root.path}/${FilePaths.tracksDir}').create();

      final promoted = await File(FilePaths.getAudioPath('abcdefghijk'))
          .writeAsString('new download');
      final legacy = await File(FilePaths.getAudioPath('bcdefghijkl'))
          .writeAsString('old download');
      final individualSong = {
        'ytid': 'abcdefghijk',
        'audioPath': promoted.path,
        'playlistOnlyDownload': true,
        'sponsorSegments': <Map>[],
      };
      final legacySong = {'ytid': 'bcdefghijkl', 'audioPath': legacy.path};
      final playlist = {
        'ytid': 'pl_a',
        'list': [individualSong, legacySong],
      };
      userOfflineSongs.value = [individualSong, legacySong];
      userCustomPlaylists.value = [playlist];
      offlinePlaylistService.offlinePlaylists.value = [];
      addTearDown(() {
        userOfflineSongs.value = [];
        userCustomPlaylists.value = [];
        offlinePlaylistService.offlinePlaylists.value = [];
      });

      expect(await makeSongOffline(individualSong), isTrue);
      expect(
        isPlaylistOnlyDownload(getOfflineSongByYtid('abcdefghijk')),
        isFalse,
      );
      offlinePlaylistService.checkPlaylistsContainingSong('abcdefghijk');
      expect(offlinePlaylistService.isPlaylistDownloaded('pl_a'), isTrue);
      await offlinePlaylistService.removeOfflinePlaylist('pl_a');

      offlinePlaylistService.offlinePlaylists.value = [playlist];
      await offlinePlaylistService.removeOfflinePlaylist('pl_a');

      expect(offlinePlaylistService.isPlaylistDownloaded('pl_a'), isFalse);
      expect(promoted.existsSync(), isTrue);
      expect(legacy.existsSync(), isTrue);
      expect(userOfflineSongs.value, hasLength(2));
    },
  );

  testWidgets(
    'PlaylistDownloadButton offers download when songs are offline via another playlist but this playlist is not in offlinePlaylists',
    (tester) async {
      final root = Directory.systemTemp.createTempSync('zenify_readd_pl');
      addTearDown(() => root.deleteSync(recursive: true));
      offlineMode.value = false;
      addTearDown(() => offlineMode.value = false);
      applicationDirPath = downloadsDirPath = root.path;
      Directory('${root.path}/${FilePaths.tracksDir}')
          .createSync(recursive: true);

      final audio = File(FilePaths.getAudioPath('song_c'))
        ..writeAsStringSync('audio');
      final song = {
        'ytid': 'song_c',
        'title': 'Song C',
        'audioPath': audio.path,
      };
      final playlistA = {
        'ytid': 'pl_a',
        'title': 'Playlist A',
        'list': [song],
      };

      userOfflineSongs.value = [song];
      offlinePlaylistService.offlinePlaylists.value = [
        {
          'ytid': 'pl_b',
          'title': 'Playlist B',
          'list': [song],
        },
      ];
      addTearDown(() {
        userOfflineSongs.value = [];
        offlinePlaylistService.offlinePlaylists.value = [];
      });

      await tester.pumpWidget(
        localizedApp(
          Scaffold(
            body: PlaylistDownloadButton(
              playlistId: 'pl_a',
              resolvePlaylist: () async => playlistA,
              songs: [song],
            ),
          ),
        ),
      );
      await tester.pump();

      // Playlist A is not in offlinePlaylists, so the button offers download
      // instead of a broken "remove offline" action.
      expect(find.byIcon(FluentIcons.arrow_download_24_filled), findsOneWidget);
      expect(
        find.byIcon(FluentIcons.arrow_download_off_24_filled),
        findsNothing,
      );
    },
  );

  test('checkAndAutoMarkOffline flags a playlist unavailable when a registered song file is missing', () async {
    final root = Directory.systemTemp.createTempSync('zenify_automark_miss');
    addTearDown(() => root.deleteSync(recursive: true));
    applicationDirPath = downloadsDirPath = root.path;
    Directory('${root.path}/${FilePaths.tracksDir}')
        .createSync(recursive: true);

    final presentAudio = File(FilePaths.getAudioPath('song_present'))
      ..writeAsStringSync('audio');
    final missingAudio = File(FilePaths.getAudioPath('song_missing'));

    final songPresent = {
      'ytid': 'song_present',
      'title': 'Present',
      'audioPath': presentAudio.path,
    };
    final songMissing = {
      'ytid': 'song_missing',
      'title': 'Missing',
      'audioPath': missingAudio.path,
    };
    final playlist = {
      'ytid': 'pl_partial_disk',
      'title': 'Partial Disk',
      'list': [songPresent, songMissing],
    };

    userOfflineSongs.value = [songPresent, songMissing];
    offlinePlaylistService.offlinePlaylists.value = [];
    addTearDown(() async {
      userOfflineSongs.value = [];
      offlinePlaylistService.offlinePlaylists.value = [];
      await offlinePlaylistService.validateStoredPlaylists();
    });

    offlinePlaylistService.checkAndAutoMarkOffline(playlist);
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(
      offlinePlaylistService.isPlaylistUnavailable('pl_partial_disk'),
      isTrue,
    );
    expect(
      offlinePlaylistService.isPlaylistDownloaded('pl_partial_disk'),
      isFalse,
    );
  });

  test('checkPlaylistsContainingSong skips empty liked stub and marks loaded catalog copy offline', () async {
    final root = Directory.systemTemp.createTempSync('zenify_empty_stub');
    addTearDown(() => root.deleteSync(recursive: true));
    applicationDirPath = downloadsDirPath = root.path;
    Directory('${root.path}/${FilePaths.tracksDir}')
        .createSync(recursive: true);

    final audio = File(FilePaths.getAudioPath('song_stub'))
      ..writeAsStringSync('audio');
    final song = {
      'ytid': 'song_stub',
      'title': 'Stub Song',
      'audioPath': audio.path,
    };
    userOfflineSongs.value = [song];
    userLikedPlaylists.value = [
      {'ytid': 'pl_dup', 'title': 'Liked Empty Stub', 'list': <Map>[]},
    ];
    playlists.add({
      'ytid': 'pl_dup',
      'title': 'Loaded Catalog Copy',
      'list': [song],
    });
    offlinePlaylistService.offlinePlaylists.value = [];
    addTearDown(() async {
      userOfflineSongs.value = [];
      userLikedPlaylists.value = [];
      playlists.removeWhere((p) => p['ytid'] == 'pl_dup');
      offlinePlaylistService.offlinePlaylists.value = [];
      await offlinePlaylistService.validateStoredPlaylists();
    });

    offlinePlaylistService.checkPlaylistsContainingSong('song_stub');
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(offlinePlaylistService.isPlaylistDownloaded('pl_dup'), isTrue);
  });

  test(
    'a download is found where downloads go now, not only where it was saved',
    () {
      final root = Directory.systemTemp.createTempSync('zenify_download_paths');
      addTearDown(() => root.deleteSync(recursive: true));
      applicationDirPath = downloadsDirPath = root.path;
      const id = 'aaaaaaaaaaa';
      userOfflineSongs.value = [
        {'ytid': id, 'audioPath': '/old/folder/tracks/$id.m4a'},
        {'ytid': 'bbbbbbbbbbb'},
      ];
      addTearDown(() => userOfflineSongs.value = []);

      expect(downloadedAudioPaths(id), [
        '/old/folder/tracks/$id.m4a',
        FilePaths.getAudioPath(id),
      ]);
      // An entry saved before paths were recorded still names its file.
      expect(downloadedAudioPaths('bbbbbbbbbbb'), [
        FilePaths.getAudioPath('bbbbbbbbbbb'),
      ]);
      // Nothing but a YouTube id names a download file.
      expect(downloadedAudioPaths('../outside'), isEmpty);
      // A file left behind by a removal is not a download again.
      expect(downloadedAudioPaths('ccccccccccc'), isEmpty);
    },
  );

  test('POSIX literal backslash filename next to local_files is not treated as an internal copy', () {
    if (Platform.isWindows) return;
    final root = Directory.systemTemp.createTempSync('zenify_posix_bs');
    addTearDown(() => root.deleteSync(recursive: true));
    applicationDirPath = root.path;

    final literalOutside = '${root.path}/local_files\\original.mp3';
    final realInside = '${root.path}/local_files/copy.mp3';
    expect(FilePaths.isLocalFileCopy(literalOutside), isFalse);
    expect(FilePaths.isLocalFileCopy(realInside), isTrue);
  });
}
