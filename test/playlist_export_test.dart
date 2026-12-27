import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:musify/services/common_services.dart';
import 'package:musify/services/moods/moods_preferences.dart';
import 'package:musify/services/playlist_export_service.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/services/settings_manager.dart';

void main() {
  late Directory directory;
  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('zenify_export');
    Hive.init(directory.path);
    for (final name in ['settings', 'user', 'userNoBackup', 'cache']) {
      await Hive.openBox(name);
    }
  });
  tearDownAll(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  test('the CSV has Song and Artist columns and quotes what needs it', () {
    final csv = playlistCsv([
      {'ytid': 'abcdefghijk', 'title': 'Hello, "World"', 'artist': 'A\nB'},
      {'ytid': '', 'title': 'No id', 'artist': 'C', 'duration': 90},
      {'title': '   ', 'artist': 'skipped'},
    ]);

    expect(csv.startsWith('﻿Song,Artist,Duration (ms),YouTube ID,'), isTrue);
    expect(
      csv,
      contains(
        '"Hello, ""World""","A\nB",,abcdefghijk,'
        'https://music.youtube.com/watch?v=abcdefghijk\r\n',
      ),
    );
    expect(csv, contains('No id,C,90000,,\r\n'));
    expect(csv, isNot(contains('skipped')));
  });

  test('file names are safe and never repeat', () {
    final taken = <String>{};

    expect(csvFileName('Road trip', taken), 'Road trip.csv');
    expect(csvFileName('road trip', taken), 'road trip (2).csv');
    expect(csvFileName('a/b:c*?"<>|', taken), 'a_b_c______.csv');
    expect(csvFileName('  ...', taken), 'playlist.csv');
    expect(csvFileName('x' * 200, taken).length, 84);
  });

  test('Windows reads the part before the dot as the device name', () {
    final taken = <String>{};
    expect(csvFileName('Aux. Mix', taken), '_Aux. Mix.csv');
    expect(csvFileName('Con.Tempo', taken), '_Con.Tempo.csv');
    expect(csvFileName('Auxiliar', taken), 'Auxiliar.csv');
  });

  test('a title that looks like a formula is shown, not run', () {
    final csv = playlistCsv([
      {'ytid': '-abcdefghij', 'title': '=HYPERLINK("x")', 'artist': '+1'},
    ]);

    expect(csv, contains('"\'=HYPERLINK(""x"")",\'+1,,\'-abcdefghij,'));
  });

  test('names avoid Windows devices and files already in the folder', () {
    final taken = <String>{};

    expect(csvFileName('CON', taken), '_CON.csv');
    expect(
      csvFileName('Mine', taken, exists: (name) => name == 'Mine.csv'),
      'Mine (2).csv',
    );
  });

  test(
    'concurrent exports keep existing files and get distinct names',
    () async {
      userLikedSongsList.value = [
        {'ytid': 'likedlikedl', 'title': 'Liked', 'artist': 'Me'},
      ];
      final out = await Directory('${directory.path}/concurrent').create();
      final existing = await File('${out.path}/Liked.csv').writeAsString('old');
      final partial = await File('${out.path}/Liked (2).csv.part')
          .writeAsString('keep this partial file');
      const entry = (
        id: likedSongsExportId,
        title: 'Liked',
        source: ExportSource.likedSongs,
        artwork: null,
      );

      final results = await Future.wait([
        writePlaylistCsvs([entry], out),
        writePlaylistCsvs([entry], out),
      ]);

      expect(results.map((result) => result.failed), everyElement(0));
      expect(results.expand((result) => result.files).toSet(), {
        '${out.path}/Liked (2).csv',
        '${out.path}/Liked (3).csv',
      });
      expect(await existing.readAsString(), 'old');
      expect(await partial.readAsString(), 'keep this partial file');
      expect(await out.list().length, 4);
    },
  );

  test(
    'liked songs and custom playlists are written, the rest counted',
    () async {
      userLikedSongsList.value = [
        {'ytid': 'likedlikedl', 'title': 'Liked', 'artist': 'Me'},
      ];
      userCustomPlaylists.value = [
        {
          'ytid': 'customId-1',
          'title': 'Mine',
          'source': 'user-created',
          'list': [
            {'ytid': 'customcusto', 'title': 'Custom song', 'artist': 'You'},
          ],
        },
        {
          'ytid': 'customId-2',
          'title': 'Empty',
          'source': 'user-created',
          'list': [],
        },
      ];
      final entries = [
        (
          id: likedSongsExportId,
          title: 'Liked',
          source: ExportSource.likedSongs,
          artwork: null,
        ),
        (
          id: 'customId-1',
          title: 'Mine',
          source: ExportSource.custom,
          artwork: null,
        ),
        (
          id: 'customId-2',
          title: 'Empty',
          source: ExportSource.custom,
          artwork: null,
        ),
      ];
      final out = Directory('${directory.path}/out');

      final result = await writePlaylistCsvs(entries, out);

      expect(result.failed, 1);
      expect(
        out.listSync().map((e) => e.path.split('/').last).toList()..sort(),
        ['Liked.csv', 'Mine.csv'],
      );
      expect(
        File('${out.path}/Mine.csv').readAsStringSync(),
        contains('Custom song,You'),
      );
      // A second export leaves the first files alone.
      final again = await writePlaylistCsvs(entries.take(2), out);
      expect(again.files.map((path) => path.split('/').last).toList()..sort(), [
        'Liked (2).csv',
        'Mine (2).csv',
      ]);
    },
  );

  test(
    'a partial playlist is counted failed, not exported truncated',
    () async {
      userCustomPlaylists.value = [
        {
          'ytid': 'customId-3',
          'title': 'Partial',
          'source': 'user-created',
          'playlistSongsIncomplete': true,
          'list': [
            {'ytid': 'customcusto', 'title': 'Custom song', 'artist': 'You'},
          ],
        },
      ];
      final out = Directory('${directory.path}/partial-out');

      final result = await writePlaylistCsvs([
        (
          id: 'customId-3',
          title: 'Partial',
          source: ExportSource.custom,
          artwork: null,
        ),
      ], out);

      expect(result.failed, 1);
      expect(result.files, isEmpty);
    },
  );

  test('saved Zenify playlists are listed only with the Moods on', () async {
    userLikedSongsList.value = [];
    userCustomPlaylists.value = [];
    userLikedPlaylists.value = [];
    userPlaylists.value = [];
    savedZenifyPlaylists.value = ['zenify:daily'];
    addTearDown(() {
      savedZenifyPlaylists.value = [];
      moodsEnabled.value = false;
    });

    moodsEnabled.value = false;
    expect(await exportableLibrary(likedSongsTitle: 'Liked songs'), isEmpty);

    moodsEnabled.value = true;
    final entries = await exportableLibrary(likedSongsTitle: 'Liked songs');
    expect(entries.map((e) => e.id), ['zenify:daily']);
    expect(entries.single.source, ExportSource.zenify);
  });

  test('every untrusted CSV cell is escaped, including ids and URLs', () {
    final csv = playlistCsv([
      {'ytid': '=1+1', 'title': '  =1+1', 'artist': '@SUM(1)'},
      {'ytid': 'id,with\nlines', 'title': 'Song', 'artist': 'Artist'},
    ]);
    expect(csv, contains("'  =1+1,'@SUM(1),,'=1+1,"));
    expect(
      csv,
      contains(
        '"id,with\nlines","https://music.youtube.com/watch?v=id,with\nlines"',
      ),
    );
  });
}
