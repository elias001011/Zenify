import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:musify/services/io_service.dart';
import 'package:musify/services/playlist_download_service.dart';

void main() {
  test('only a complete successful playlist is marked downloaded', () {
    expect(
      DownloadProgress(total: 3, completed: 2, failed: 1).isComplete,
      isFalse,
    );
    expect(DownloadProgress(total: 3, completed: 3).isComplete, isTrue);
    expect(
      DownloadProgress(total: 3, completed: 3, isCancelled: true).isComplete,
      isFalse,
    );
  });

  test('recognises only files Musify downloaded', () {
    expect(
      FilePaths.isDownloadedFile('/a/tracks/dQw4w9WgXcQ.m4a', artwork: false),
      isTrue,
    );
    expect(
      FilePaths.isDownloadedFile(
        r'C:\a\artworks\dQw4w9WgXcQ.jpg',
        artwork: true,
      ),
      isTrue,
    );
    expect(
      FilePaths.isDownloadedFile('/a/tracks/my song.m4a', artwork: false),
      isFalse,
    );
    expect(
      FilePaths.isDownloadedFile('/a/tracks/dQw4w9WgXcQ.jpg', artwork: false),
      isFalse,
    );
  });

  test('only paths inside our folders count as ours', () {
    downloadsDirPath = '/data/custom';
    applicationDirPath = '/home/u/.local/share/app';
    expect(FilePaths.isOwnDownload('/data/custom/tracks/x.m4a'), isTrue);
    expect(
      FilePaths.isOwnDownload('/home/u/.local/share/app/tracks/x.m4a'),
      isTrue,
    );
    expect(FilePaths.isOwnDownload('/home/u/Documents/tracks/x.m4a'), isFalse);
    expect(FilePaths.isOwnDownload('/data/custom-other/x.m4a'), isFalse);
  });

  test('one file that cannot be deleted does not keep the others', () async {
    final root = await Directory.systemTemp.createTemp('musify_downloads');
    addTearDown(() => root.delete(recursive: true));
    downloadsDirPath = root.path;
    applicationDirPath = root.path;
    final tracks = Directory('${root.path}/${FilePaths.tracksDir}')
      ..createSync();
    final locked = Directory('${root.path}/locked')..createSync();
    final stuck = File('${locked.path}/aaaaaaaaaaa.m4a')..writeAsStringSync('');
    final swept = File('${tracks.path}/dQw4w9WgXcQ.m4a')..writeAsStringSync('');
    await Process.run('chmod', ['555', locked.path]);
    addTearDown(() => Process.run('chmod', ['755', locked.path]));

    await expectLater(
      FilePaths.deleteDownloadedFiles([
        {'ytid': 'aaaaaaaaaaa', 'audioPath': stuck.path},
      ]),
      throwsA(isA<FileSystemException>()),
    );

    expect(stuck.existsSync(), isTrue);
    expect(swept.existsSync(), isFalse);
  }, skip: Platform.isWindows);

  test('deleteDownloadedFiles removes ours and keeps the user files', () async {
    final root = await Directory.systemTemp.createTemp('musify_downloads');
    addTearDown(() => root.delete(recursive: true));
    final other = await Directory.systemTemp.createTemp('musify_other');
    addTearDown(() => other.delete(recursive: true));
    downloadsDirPath = root.path;
    applicationDirPath = root.path;
    final tracks = Directory('${root.path}/${FilePaths.tracksDir}')
      ..createSync();
    final legacy = Directory('${root.path}/legacy')..createSync();

    final ours = File('${tracks.path}/dQw4w9WgXcQ.m4a')..writeAsStringSync('');
    final mine = File('${tracks.path}/holiday.m4a')..writeAsStringSync('');
    final elsewhere = File('${legacy.path}/aaaaaaaaaaa.m4a')
      ..writeAsStringSync('');

    // Another app's library, e.g. copied over from Musify's documents folder.
    final foreign = File('${other.path}/bbbbbbbbbbb.m4a')
      ..writeAsStringSync('');

    await FilePaths.deleteDownloadedFiles([
      {'ytid': 'aaaaaaaaaaa', 'audioPath': elsewhere.path},
      {'ytid': 'bbbbbbbbbbb', 'audioPath': foreign.path},
    ]);

    expect(ours.existsSync(), isFalse);
    expect(elsewhere.existsSync(), isFalse);
    expect(mine.existsSync(), isTrue);
    expect(foreign.existsSync(), isTrue);
  });

  test(
    'bulk deletion preserves unregistered files in a custom folder',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'zenify_custom_downloads',
      );
      addTearDown(() => root.delete(recursive: true));
      applicationDirPath = '${root.path}/app';
      downloadsDirPath = '${root.path}/custom';
      await FilePaths.ensureDirectoriesExist();
      final registered = File(FilePaths.getAudioPath('aaaaaaaaaaa'))
        ..writeAsStringSync('download');
      final other = File(FilePaths.getAudioPath('bbbbbbbbbbb'))
        ..writeAsStringSync('different file');

      await FilePaths.deleteDownloadedFiles([
        {'audioPath': registered.path},
      ]);

      expect(registered.existsSync(), isFalse);
      expect(other.readAsStringSync(), 'different file');
    },
  );

  test(
    'download cleanup keeps files reached by traversal or symlink',
    () async {
      final root = await Directory.systemTemp.createTemp('zenify_cleanup');
      addTearDown(() => root.delete(recursive: true));
      final app = Directory('${root.path}/app')..createSync();
      final outside = Directory('${root.path}/personal')..createSync();
      downloadsDirPath = app.path;
      applicationDirPath = app.path;
      final personal = File('${outside.path}/aaaaaaaaaaa.m4a')
        ..writeAsStringSync('personal recording');
      final traversal = '${app.path}/../personal/aaaaaaaaaaa.m4a';
      expect(FilePaths.isOwnDownload(traversal), isFalse);
      final link = Link('${app.path}/legacy');
      await link.create(outside.path);
      await FilePaths.deleteDownloadedFiles([
        {'audioPath': traversal},
        {'audioPath': '${link.path}/aaaaaaaaaaa.m4a'},
      ]);
      expect(personal.readAsStringSync(), 'personal recording');
    },
  );

  test('staging left by a killed download is swept, the rest stays', () async {
    final root = await Directory.systemTemp.createTemp('zenify_staging');
    addTearDown(() => root.delete(recursive: true));
    final outside = await Directory.systemTemp.createTemp('zenify_outside');
    addTearDown(() => outside.delete(recursive: true));
    downloadsDirPath = root.path;
    applicationDirPath = root.path;
    final tracks = Directory('${root.path}/${FilePaths.tracksDir}')
      ..createSync();
    final artworks = Directory('${root.path}/${FilePaths.artworksDir}')
      ..createSync();
    final staging = Directory('${tracks.path}/.zenify-download-abc123')
      ..createSync();
    File('${staging.path}/audio.part').writeAsStringSync('half a song');
    final artworkStaging = Directory('${artworks.path}/.zenify-download-def456')
      ..createSync();
    File('${artworkStaging.path}/artwork.part').writeAsStringSync('half');
    final kept = File('${tracks.path}/dQw4w9WgXcQ.m4a')
      ..writeAsStringSync('whole');
    final mine = Directory('${tracks.path}/my own folder')..createSync();
    File('${outside.path}/precious.txt').writeAsStringSync('mine');
    final link = Link('${tracks.path}/.zenify-download-link');
    await link.create(outside.path);

    await FilePaths.sweepStaging(root.path);

    expect(staging.existsSync(), isFalse);
    expect(artworkStaging.existsSync(), isFalse);
    expect(kept.readAsStringSync(), 'whole');
    expect(mine.existsSync(), isTrue);
    // A link wearing our name must not take what it points at with it.
    expect(File('${outside.path}/precious.txt').existsSync(), isTrue);
  });

  test(
    'an unreadable downloads folder does not stop deleting the rest',
    () async {
      final root = await Directory.systemTemp.createTemp('zenify_unreadable');
      addTearDown(() => root.delete(recursive: true));
      applicationDirPath = '${root.path}/app';
      downloadsDirPath = '${root.path}/custom';
      final orphan = File(
        '$applicationDirPath/${FilePaths.tracksDir}/dQw4w9WgXcQ.m4a',
      )..createSync(recursive: true);
      final appStaging = Directory(
        '$applicationDirPath/${FilePaths.tracksDir}/.zenify-download-abc',
      )..createSync(recursive: true);
      final customTracks = Directory('$downloadsDirPath/${FilePaths.tracksDir}')
        ..createSync(recursive: true);
      final customStaging = Directory(
        '$downloadsDirPath/${FilePaths.artworksDir}/.zenify-download-def',
      )..createSync(recursive: true);
      await Process.run('chmod', ['000', customTracks.path]);
      addTearDown(() => Process.run('chmod', ['755', customTracks.path]));

      await FilePaths.deleteDownloadedFiles(const []);

      expect(orphan.existsSync(), isFalse);
      expect(appStaging.existsSync(), isFalse);
      expect(customStaging.existsSync(), isFalse);
    },
    skip: Platform.isWindows,
  );

  test('deleting every download also removes staging leftovers', () async {
    final root = await Directory.systemTemp.createTemp('zenify_staging_all');
    addTearDown(() => root.delete(recursive: true));
    downloadsDirPath = '${root.path}/custom';
    applicationDirPath = '${root.path}/app';
    for (final base in [downloadsDirPath, applicationDirPath]) {
      final staging = Directory(
        '$base/${FilePaths.tracksDir}/.zenify-download-xyz',
      )..createSync(recursive: true);
      File('${staging.path}/audio.part').writeAsStringSync('half');
    }

    await FilePaths.deleteDownloadedFiles(const []);

    for (final base in [downloadsDirPath, applicationDirPath]) {
      expect(
        Directory('$base/${FilePaths.tracksDir}/.zenify-download-xyz')
            .existsSync(),
        isFalse,
      );
    }
  });
}
