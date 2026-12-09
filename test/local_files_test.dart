import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:musify/services/common_services.dart';
import 'package:musify/services/io_service.dart';
import 'package:musify/services/local_files_service.dart';

void main() {
  late Directory directory;
  late Directory music;
  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('zenify_local_files');
    music = Directory('${directory.path}/music')..createSync();
    applicationDirPath = directory.path;
    Hive.init(directory.path);
    for (final name in ['settings', 'user', 'userNoBackup', 'cache']) {
      await Hive.openBox(name);
    }
  });
  tearDownAll(
    () => directory.delete(recursive: true).catchError((_) => directory),
  );

  setUp(() async {
    localFiles.value = [];
    await Hive.box('userNoBackup').delete('localFiles');
    userRecentlyPlayed.value = [];
  });

  String makeFile(String name, String content) {
    final file = File('${music.path}/$name')..writeAsStringSync(content);
    return file.path;
  }

  test('only audio files are added, once each, under a local id', () async {
    final a = makeFile('a.mp3', 'first song');
    final notes = makeFile('notes.txt', 'not audio');
    final b = makeFile('B.FLAC', 'second song');

    final result = await addLocalFiles([a, notes, a, b]);

    expect(result.added, 2);
    expect(result.failed, 1);
    expect(localFiles.value.map((f) => f['title']), ['a', 'B']);
    for (final file in localFiles.value) {
      expect(isLocalSong(file), isTrue);
      expect(file['ytid'].toString(), startsWith(localSongPrefix));
    }
    expect((await addLocalFiles([a])).added, 0);
    // Kept on the device only: not in the library's backed-up box.
    expect((Hive.box('userNoBackup').get('localFiles') as List).length, 2);
  });

  test('the picked file is kept, and its copy is never the original', () async {
    final original = makeFile('keep.mp3', 'kept audio');
    await addLocalFiles([original]);
    final file = localFiles.value.single;
    final copy = file['audioPath'].toString();

    expect(copy, isNot(original));
    expect(copy, startsWith('${directory.path}/$localFilesDirName/'));
    expect(File(copy).readAsStringSync(), 'kept audio');
  });

  test(
    'removing takes the file out of the list and deletes only its copy',
    () async {
      final a = makeFile('gone.mp3', 'to remove');
      await addLocalFiles([a, makeFile('stays.mp3', 'stays')]);
      final removed = localFiles.value.first;
      final copy = removed['audioPath'].toString();

      await removeLocalFile(removed['ytid'].toString());

      expect(localFiles.value.map((f) => f['title']), ['stays']);
      expect(File(copy).existsSync(), isFalse);
      expect(File(a).existsSync(), isTrue);
    },
  );

  test('removing one legacy entry keeps a copy another entry uses', () async {
    await addLocalFiles([makeFile('shared.mp3', 'shared audio')]);
    final entry = localFiles.value.single;
    final copy = File(entry['audioPath'] as String);
    final aliasPath = '${copy.parent.path}/./${copy.uri.pathSegments.last}';
    localFiles.value = [
      entry,
      {...entry, 'ytid': 'local:legacy', 'audioPath': aliasPath},
    ];

    await removeLocalFile(entry['ytid'] as String);
    expect(copy.existsSync(), isTrue);
    expect(localFileCopyPath('local:legacy'), aliasPath);
    await removeLocalFile('local:legacy');
    expect(copy.existsSync(), isFalse);
  });

  test('reimporting reuses an orphaned copy already on disk', () async {
    final original = makeFile('orphan.mp3', 'orphan audio');
    await addLocalFiles([original]);
    final copy = localFiles.value.single['audioPath'].toString();
    // The entry is gone but the copy stayed, as an undo window leaves it.
    localFiles.value = [];
    await Hive.box('userNoBackup').delete('localFiles');

    final result = await addLocalFiles([original]);

    expect(result.added, 1);
    expect(result.failed, 0);
    expect(localFiles.value.single['audioPath'], copy);
    expect(File(copy).readAsStringSync(), 'orphan audio');
  });

  test('entries from an older build move their copy off the cache', () async {
    final original = makeFile('old.mp3', 'old audio');
    localFiles.value = [
      {
        'ytid': 'local:oldpathid',
        'title': 'old',
        'artist': '',
        'audioPath': original,
      },
    ];

    await keepLocalFileCopies();

    final file = localFiles.value.single;
    expect(file['audioPath'].toString(), startsWith(directory.path));
    expect(file['audioPath'].toString(), isNot(original));
    expect(isLocalSong(file), isTrue);
    expect(File(file['audioPath'].toString()).readAsStringSync(), 'old audio');
  });

  test(
    'the same song under another extension is one entry and one copy',
    () async {
      final mp3 = makeFile('same.mp3', 'identical audio');
      final flac = makeFile('same.flac', 'identical audio');

      expect((await addLocalFiles([mp3, flac])).added, 1);

      final digest = sha1.convert(utf8.encode('identical audio')).toString();
      final storage = Directory('${directory.path}/$localFilesDirName');
      final copies = storage
          .listSync()
          .whereType<File>()
          .map((file) => file.uri.pathSegments.last)
          .where((name) => name.startsWith(digest));
      expect(localFiles.value, hasLength(1));
      expect(copies, ['$digest.mp3']);
    },
  );

  test(
    'a removal made while the old entries are moved is not undone',
    () async {
      final keep = makeFile('race-keep.mp3', 'keep me');
      final gone = makeFile('race-gone.mp3', 'remove me');
      localFiles.value = [
        {
          'ytid': 'local:racekeep',
          'title': 'keep',
          'artist': '',
          'audioPath': keep,
        },
        {
          'ytid': 'local:racegone',
          'title': 'gone',
          'artist': '',
          'audioPath': gone,
        },
      ];

      final migration = keepLocalFileCopies();
      final removal = removeLocalFile('local:racegone');
      await Future.wait([migration, removal]);

      expect(localFiles.value.map((f) => f['title']), ['keep']);
      expect(
        File(localFiles.value.single['audioPath'].toString())
            .readAsStringSync(),
        'keep me',
      );
    },
  );

  test('playback finds the current copy of a file a queue saved', () async {
    final original = makeFile('queued.mp3', 'queued audio');
    localFiles.value = [
      {
        'ytid': 'local:queuedold',
        'title': 'queued',
        'artist': '',
        'audioPath': original,
      },
    ];

    await keepLocalFileCopies();

    final current = localFileCopyPath('local:queuedold');
    expect(current, startsWith(directory.path));
    expect(current, isNot(original));
    expect(localFileCopyPath('local:unknown'), isNull);
  });

  test(
    'a queue entry for a dropped duplicate still finds the kept copy',
    () async {
      final first = makeFile('twin1.mp3', 'same song');
      final second = makeFile('twin2.mp3', 'same song');
      localFiles.value = [
        {'ytid': 'local:twin1', 'title': 'twin', 'audioPath': first},
        {'ytid': 'local:twin2', 'title': 'twin', 'audioPath': second},
      ];

      await keepLocalFileCopies();

      final kept = localFiles.value.single;
      final copy = kept['audioPath'].toString();
      expect(copy, startsWith(directory.path));
      expect(localFileCopyPath('local:twin1'), copy);
      expect(localFileCopyPath('local:twin2'), copy);

      await removeLocalFile(kept['ytid'].toString());

      expect(localFileCopyPath('local:twin1'), isNull);
      expect(localFileCopyPath('local:twin2'), isNull);
    },
  );

  test(
    'startup deletes only what a removal left pending and temp files',
    () async {
      await addLocalFiles([makeFile('listed.mp3', 'listed song')]);
      final kept = File(localFiles.value.single['audioPath'].toString());
      final stray = File('${kept.parent.path}/stray.mp3')
        ..writeAsStringSync('left behind');
      final pending = File('${kept.parent.path}/pending.mp3')
        ..writeAsStringSync('a removal could not delete it');
      final partial = File('${kept.parent.path}/half.mp3.123.part')
        ..writeAsStringSync('cut off');
      await Hive.box('userNoBackup')
          .put('localFilesPendingDelete', [pending.path, kept.path]);

      await removeLocalFileLeftovers();

      expect(kept.existsSync(), isTrue, reason: 'it is listed');
      expect(stray.existsSync(), isTrue, reason: 'nobody left it pending');
      expect(pending.existsSync(), isFalse);
      expect(partial.existsSync(), isFalse);
      expect(Hive.box('userNoBackup').get('localFilesPendingDelete'), isNull);
    },
  );

  test(
    'a removal waiting for Undo is noted, and an undone one survives',
    () async {
      await addLocalFiles([makeFile('undo.mp3', 'undo song')]);
      final kept = File(localFiles.value.single['audioPath'].toString());
      final box = Hive.box('userNoBackup');

      final removed = await removeLocalFile(
        localFiles.value.single['ytid'].toString(),
        keepCopy: true,
      );

      expect(kept.existsSync(), isTrue);
      expect(box.get('localFilesPendingDelete'), contains(kept.path));

      expect(await restoreLocalFile(removed!), isTrue);
      await removeLocalFileLeftovers();

      expect(kept.existsSync(), isTrue, reason: 'it is listed again');
      expect(localFiles.value, hasLength(1));
    },
  );

  test('a lost or unreadable list deletes no finished copy', () async {
    await addLocalFiles([makeFile('safe.mp3', 'safe song')]);
    final kept = File(localFiles.value.single['audioPath'].toString());
    await Hive.box('userNoBackup').put('localFiles', 'broken');
    localFiles.value = [];
    await removeLocalFileLeftovers();
    expect(kept.existsSync(), isTrue);

    await Hive.box('userNoBackup').delete('localFiles');
    await removeLocalFileLeftovers();
    expect(kept.existsSync(), isTrue);
  });

  test('a list that cannot be saved adds nothing', () async {
    final path = makeFile('unsaved.mp3', 'unsaved song');
    await Hive.box('userNoBackup').close();

    final result = await addLocalFiles([path]);
    await Hive.openBox('userNoBackup');

    expect(result.added, 0);
    expect(result.failed, 1);
    expect(localFiles.value, isEmpty);
  });

  test('a local file never becomes recently played', () async {
    await addLocalFiles([makeFile('recent.mp3', 'recent')]);
    final file = localFiles.value.single;

    await updateRecentlyPlayed(file['ytid'], songFallback: file);

    expect(userRecentlyPlayed.value, isEmpty);
  });

  test('ids of online songs are not local', () {
    expect(isLocalSongId('dQw4w9WgXcQ'), isFalse);
    expect(isLocalSongId(null), isFalse);
    expect(isLocalSong({'ytid': 'local:x'}), isTrue);
    expect(isLocalSong(null), isFalse);
  });
}
