import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/library_merge_service.dart';
import 'package:musify/services/local_sync_service.dart';
import 'package:musify/services/settings_manager.dart'
    show localSyncAutomatic, localSyncEnabled, reloadSettingsFromStorage;

import '../support/app_harness.dart';
import 'fixtures.dart';

final class MemoryFile extends PlatformFile {
  MemoryFile(this.name, this.data);
  @override
  final String name;
  final Uint8List data;
  @override
  Uri get uri => Uri.parse('memory:///$name');
  @override
  Never get xFile => throw UnimplementedError();
  @override
  int? lengthSync() => data.length;
  @override
  Future<int?> length() async => data.length;
  @override
  Future<Uint8List> readAsBytes() async => data;
  @override
  Stream<Uint8List> readAsByteStream() => Stream.value(data);
}

class FakePicker extends FilePickerPlatform {
  FakePicker(this.files);
  final List<PlatformFile> files;
  @override
  Future<List<PlatformFile>> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async => files;
}

void main() {
  late Directory dir;
  late FilePickerPlatform originalPicker;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('restore_changed_test');
    Hive.init(dir.path);
    await Hive.openBox('user');
    await Hive.openBox('userNoBackup');
    await Hive.openBox('settings');
    await Hive.openBox('userNoBackup');
    await Hive.box('user').put('likedSongs', ['original']);
    localSyncEnabled.value = false;
    localSyncAutomatic.value = false;
    originalPicker = FilePickerPlatform.instance;
  });
  tearDown(() async {
    restoreFault = null;
    LibraryMergeService.fault = null;
    localSyncEnabled.value = false;
    localSyncAutomatic.value = false;
    FilePickerPlatform.instance = originalPicker;
    await Hive.close();
    await dir.delete(recursive: true);
  });

  Future<BuildContext> contextFor(WidgetTester tester) async {
    late BuildContext result;
    await tester.pumpWidget(
      localizedApp(
        Builder(
          builder: (context) {
            result = context;
            return const SizedBox();
          },
        ),
      ),
    );
    return result;
  }

  testWidgets('a cancelled picker leaves the storage-change flag untouched', (
    tester,
  ) async {
    FilePickerPlatform.instance = FakePicker([]);
    final context = await contextFor(tester);
    var changed = false;
    final result = await restoreData(
      context,
      onStorageChanged: (value) => changed = value,
    );
    expect(result.success, isFalse);
    expect(changed, isFalse);
    expect(Hive.box('user').get('likedSongs'), ['original']);
  });

  testWidgets('a successful restore reports changed storage', (tester) async {
    await tester.runAsync(() async {
      final sourceUser = await Hive.openBox('sourceuser');
      await sourceUser.put('likedSongs', ['restored']);
      await sourceUser.flush();
      final userBytes = await File(sourceUser.path!).readAsBytes();
      final sourceSettings = await Hive.openBox('sourcesettings');
      await sourceSettings.put('theme', 'dark');
      await sourceSettings.flush();
      final settingsBytes = await File(sourceSettings.path!).readAsBytes();
      FilePickerPlatform.instance = FakePicker([
        MemoryFile('user.hive', userBytes),
        MemoryFile('settings.hive', settingsBytes),
      ]);
    });
    final context = await contextFor(tester);
    var changed = false;
    final result = await tester.runAsync(
      () => restoreData(context, onStorageChanged: (value) => changed = value),
    );
    expect(result!.success, isTrue);
    expect(changed, isTrue);
    expect(Hive.box('user').get('likedSongs'), ['restored']);
  });
  testWidgets('a restore keeps the settings that belong to this device', (
    tester,
  ) async {
    await tester.runAsync(() async {
      // This device: the visualizer is on and the system colour is off.
      await Hive.box('settings').put('showPlayerVisualizer', true);
      await Hive.box('settings').put('useSystemColor', false);
      final sourceUser = await Hive.openBox('sourceuser');
      await sourceUser.put('likedSongs', ['restored']);
      await sourceUser.flush();
      // The backup comes from another device with the opposite choices.
      final sourceSettings = await Hive.openBox('sourcesettings');
      await sourceSettings.put('showPlayerVisualizer', false);
      await sourceSettings.put('useSystemColor', true);
      await sourceSettings.put('theme', 'dark');
      await sourceSettings.flush();
      FilePickerPlatform.instance = FakePicker([
        MemoryFile('user.hive', await File(sourceUser.path!).readAsBytes()),
        MemoryFile(
          'settings.hive',
          await File(sourceSettings.path!).readAsBytes(),
        ),
      ]);
    });
    final context = await contextFor(tester);
    final result = await tester.runAsync(() => restoreData(context));
    expect(result!.success, isTrue);
    final settings = Hive.box('settings');
    // What is about the library comes from the backup...
    expect(settings.get('theme'), 'dark');
    // ...what is about this device stays as it was.
    expect(settings.get('showPlayerVisualizer'), isTrue);
    expect(settings.get('useSystemColor'), isFalse);
  });

  testWidgets('merge adds backup songs and playlists without replacing data', (
    tester,
  ) async {
    await tester.runAsync(() async {
      final user = Hive.box('user');
      await user.putAll({
        'likedSongs': [
          {
            'ytid': 'shared',
            'title': 'Local',
            'audioPath': '/local/audio',
            'hasLocalArtwork': true,
          },
        ],
        'likedPlaylists': [
          {'ytid': 'local-playlist', 'downloadedAt': 123, 'isOffline': true},
        ],
        'customPlaylists': [
          {
            'ytid': 'shared-playlist',
            'title': 'Same name',
            'source': 'user-created',
            'list': [
              {'ytid': 'local'},
              {'ytid': 'local'},
            ],
          },
        ],
        'searchHistory': ['keep'],
      });
      await Hive.box('settings').put('theme', 'local');
      await Hive.box('userNoBackup').put('localSyncBaselineV2', {
        'likedSongs': ['baseline'],
      });
      final source = await Hive.openBox('sourceuser');
      await source.putAll({
        'likedSongs': [
          {'ytid': 'shared', 'title': 'Backup'},
          {
            'ytid': 'new',
            'audioPath': '/other/device',
            'hasLocalArtwork': true,
            'title': 'New',
          },
          {'ytid': 'new', 'title': 'Duplicate'},
        ],
        'customPlaylists': [
          {
            'ytid': 'shared-playlist',
            'title': 'Backup name',
            'source': 'user-created',
            'list': [
              {'ytid': 'local'},
              {'ytid': 'new'},
            ],
          },
          {
            'ytid': 'different-playlist',
            'title': 'Same name',
            'source': 'user-created',
            'list': [
              {'ytid': 'new'},
              {'ytid': 'new'},
            ],
          },
        ],
        'playlistFolders': [
          {
            'id': 'folder',
            'playlists': [
              {
                'ytid': 'shared-playlist',
                'source': 'user-created',
                'list': [
                  {'ytid': 'folder-song'},
                ],
              },
            ],
          },
        ],
        'likedPlaylists': [
          {
            'ytid': 'imported-playlist',
            'downloadedAt': 456,
            'isOffline': true,
            'list': [
              {'ytid': 'new', 'audioPath': '/other/device'},
              {'ytid': 'new'},
            ],
          },
        ],
        'searchHistory': ['not imported'],
      });
      await source.flush();
      FilePickerPlatform.instance = FakePicker([
        MemoryFile('user.hive', await File(source.path!).readAsBytes()),
      ]);
    });
    final context = await contextFor(tester);
    var changed = false;
    for (var i = 0; i < 2; i++) {
      final result = await tester.runAsync(
        () => restoreData(
          context,
          mode: BackupRestoreMode.merge,
          onStorageChanged: (value) => changed = value,
        ),
      );
      expect(result!.success, isTrue, reason: result.message);
    }
    final user = Hive.box('user');
    final liked = user.get('likedSongs') as List;
    expect(liked.map((song) => song['ytid']), ['shared', 'new']);
    expect(liked.first['title'], 'Local');
    expect(liked.first['audioPath'], '/local/audio');
    expect(liked.first['hasLocalArtwork'], isTrue);
    expect(liked.last.containsKey('audioPath'), isFalse);
    expect(liked.last.containsKey('hasLocalArtwork'), isFalse);
    final likedPlaylists = user.get('likedPlaylists') as List;
    expect(likedPlaylists.first['downloadedAt'], 123);
    expect(likedPlaylists.first['isOffline'], isTrue);
    expect(likedPlaylists.last.containsKey('downloadedAt'), isFalse);
    expect(likedPlaylists.last.containsKey('isOffline'), isFalse);
    expect(likedPlaylists.last['list'], [
      {'ytid': 'new'},
    ]);
    final playlists = user.get('customPlaylists') as List;
    expect(playlists.map((playlist) => playlist['ytid']), [
      'shared-playlist',
      'different-playlist',
    ]);
    expect((playlists.first['list'] as List).map((song) => song['ytid']), [
      'local',
      'local',
      'new',
      'folder-song',
    ]);
    expect((playlists.last['list'] as List).length, 1);
    expect(user.get('searchHistory'), ['keep']);
    expect(Hive.box('settings').get('theme'), 'local');
    expect(Hive.box('userNoBackup').get('localSyncBaselineV2'), {
      'likedSongs': ['baseline'],
    });
    expect(changed, isFalse);
  });

  testWidgets('merge rejects corrupt backups without changing the library', (
    tester,
  ) async {
    FilePickerPlatform.instance = FakePicker([
      MemoryFile('user.hive', Uint8List.fromList([1, 2, 3])),
    ]);
    final context = await contextFor(tester);
    final result = await tester.runAsync(
      () => restoreData(context, mode: BackupRestoreMode.merge),
    );
    expect(result!.success, isFalse);
    expect(Hive.box('user').get('likedSongs'), ['original']);
  });

  testWidgets('failed merge rolls back library writes', (tester) async {
    await tester.runAsync(() async {
      await Hive.box('user').put('likedSongs', [
        {'ytid': 'local'},
      ]);
      final source = await Hive.openBox('sourceuser');
      await source.put('likedSongs', [
        {'ytid': 'backup'},
      ]);
      await source.flush();
      FilePickerPlatform.instance = FakePicker([
        MemoryFile('user.hive', await File(source.path!).readAsBytes()),
      ]);
    });

    LibraryMergeService.fault = (stage) async {
      if (stage == 'backupWritten') throw StateError('injected failure');
    };
    final context = await contextFor(tester);
    final result = await tester.runAsync(
      () => restoreData(context, mode: BackupRestoreMode.merge),
    );
    expect(result!.success, isFalse);
    expect(Hive.box('user').get('likedSongs'), [
      {'ytid': 'local'},
    ]);
    expect(
      Hive.box('userNoBackup').containsKey('localSyncPendingMergeV2'),
      isFalse,
    );
  });
  test(
    'a concurrent edit matching the intended merge is not rolled back',
    () async {
      final user = Hive.box('user');
      await user.put('likedSongs', [
        {'ytid': 'local'},
      ]);
      LibraryMergeService.fault = (stage) async {
        if (stage == 'backupPrepared') {
          await user.put('likedSongs', [
            {'ytid': 'local'},
            {'ytid': 'backup'},
          ]);
        }
      };
      await expectLater(
        LibraryMergeService.mergeBackup({
          'likedSongs': [
            {'ytid': 'backup'},
          ],
        }),
        throwsStateError,
      );
      expect(user.get('likedSongs'), [
        {'ytid': 'local'},
        {'ytid': 'backup'},
      ]);
      expect(
        Hive.box('userNoBackup').containsKey('localSyncPendingMergeV2'),
        isFalse,
      );
    },
  );

  for (final entry in {
    'customPlaylists': {'title': 'Missing ID', 'list': []},
    'likedPlaylists': {'title': 'Missing ID'},
    'playlistFolders': {'name': 'Missing ID', 'playlists': []},
  }.entries) {
    test('merge rejects ${entry.key} without IDs without writing', () async {
      final user = Hive.box('user');
      await expectLater(
        LibraryMergeService.mergeBackup({
          'likedSongs': [
            {'ytid': 'backup'},
          ],
          entry.key: [entry.value],
        }),
        throwsFormatException,
      );
      expect(user.get('likedSongs'), ['original']);
    });
  }
  for (final failRollback in [false, true]) {
    testWidgets(
      'a failed restore reports whether rollback failed: $failRollback',
      (tester) async {
        await tester.runAsync(() async {
          final sourceUser = await Hive.openBox('sourceuser');
          await sourceUser.put('likedSongs', ['restored']);
          await sourceUser.flush();
          final sourceSettings = await Hive.openBox('sourcesettings');
          await sourceSettings.put('theme', 'dark');
          await sourceSettings.flush();
          FilePickerPlatform.instance = FakePicker([
            MemoryFile('user.hive', await File(sourceUser.path!).readAsBytes()),
            MemoryFile(
              'settings.hive',
              await File(sourceSettings.path!).readAsBytes(),
            ),
          ]);
        });
        final context = await contextFor(tester);
        var changed = false;
        restoreFault = (stage) async {
          if (stage == 'restored:user' ||
              (failRollback && stage == 'rollback:user')) {
            throw StateError(stage);
          }
        };
        final result = await tester.runAsync(
          () => restoreData(
            context,
            onStorageChanged: (value) => changed = value,
          ),
        );
        expect(result!.success, isFalse);
        expect(changed, failRollback);
        if (failRollback) {
          // A mixed pair is never reopened: the journal stays and the
          // boxes stay closed until startup recovery settles them.
          expect(Hive.isBoxOpen('user'), isFalse);
          await tester.runAsync(() async {
            restoreFault = null;
            final directory = File(Hive.box('userNoBackup').path!).parent.path;
            await recoverInterruptedRestore(directory);
            await Hive.openBox('user');
            await Hive.openBox('settings');
          });
        }
        expect(Hive.box('user').get('likedSongs'), ['original']);
      },
    );
  }

  group('interrupted restore and the sync baseline', () {
    const markerKey = 'localSyncPendingRestoreV2';
    bool markerPresent() => Hive.box('userNoBackup').containsKey(markerKey);
    Object? baseline() => Hive.box('userNoBackup').get('localSyncBaselineV2');

    /// A synced library with songs a and b, so a backup holding only a
    /// would read as "b was deleted" against the baseline.
    Future<void> seedBaseline() async {
      await Hive.box('user').put('likedSongs', [song('a'), song('b')]);
      await LibraryMergeService.exportLibrary();
      expect(baseline(), isNotNull);
    }

    Future<void> pickBackupWithOnlyA() async {
      final sourceUser = await Hive.openBox('sourceuser');
      await sourceUser.put('likedSongs', [song('a')]);
      await sourceUser.flush();
      FilePickerPlatform.instance = FakePicker([
        MemoryFile('user.hive', await File(sourceUser.path!).readAsBytes()),
      ]);
    }

    testWidgets('a restore interrupted before resume blocks sync until startup '
        'reconciles it without propagating deletions', (tester) async {
      final context = await contextFor(tester);
      await tester.runAsync(() async {
        await Hive.box('settings')
            .putAll({'localSyncEnabled': true, 'localSyncAutomatic': true});
        await seedBaseline();
        await pickBackupWithOnlyA();

        var markerAtSwap = false;
        final result = await restoreData(
          context,
          onStorageChanged: (_) =>
              markerAtSwap = markerAtSwap || markerPresent(),
        );
        expect(result.success, isTrue);
        // The protection is persistent before the first file is swapped,
        // and survives the box being closed and reopened (a crash).
        expect(markerAtSwap, isTrue);
        await Hive.box('userNoBackup').close();
        await Hive.openBox('userNoBackup');
        expect(markerPresent(), isTrue);

        // No resume happened: neither direction may capture the restored
        // library against the old baseline.
        await expectLater(
          LibraryMergeService.exportLibrary(),
          throwsStateError,
        );
        await expectLater(
          LibraryMergeService.mergeLibrary(
            payload(
              document({
                'likedSongs': [song('c')],
              }),
            ),
          ),
          throwsStateError,
        );
        expect(baseline(), isNotNull);

        // Startup reconciles: marker consumed, baseline forgotten, and
        // only then does sync start.
        reloadSettingsFromStorage();
        final service = LocalSyncService.forTesting();
        try {
          await service.initialise();
          expect(markerPresent(), isFalse);
          expect(baseline(), isNull);
          expect(service.serverPort, isNotNull);
          expect(service.hasBackgroundWork, isTrue);
          final exported = await LibraryMergeService.exportLibrary();
          final records = (exported['document'] as Map)['records'] as Map;
          final deleted = records.values.whereType<Map>().where(
            (cell) => cell['deleted'] == true,
          );
          expect(deleted, isEmpty, reason: 'b must not sync as deleted');
        } finally {
          await service.dispose();
        }
      });
    });

    testWidgets(
      'an orphan marker is reconciled at startup even with sync off',
      (tester) async {
        await tester.runAsync(() async {
          await seedBaseline();
          // Whatever value a crashed or older build left behind.
          await Hive.box('userNoBackup').put(markerKey, 'orphan');
          await Hive.box('userNoBackup').flush();

          final service = LocalSyncService.forTesting();
          try {
            await service.initialise();
            expect(markerPresent(), isFalse);
            expect(baseline(), isNull);
            expect(service.serverPort, isNull);
            expect(service.hasBackgroundWork, isFalse);

            // Turning sync on afterwards starts from the reconciled state.
            expect(await service.setEnabled(true), isTrue);
            await service.setAutomatic(true);
            expect(service.serverPort, isNotNull);
            expect(service.hasBackgroundWork, isTrue);
          } finally {
            await service.dispose();
          }
        });
      },
    );

    testWidgets(
      'a successful restore with sync off consumes the marker on resume',
      (tester) async {
        final context = await contextFor(tester);
        await tester.runAsync(() async {
          await seedBaseline();
          await pickBackupWithOnlyA();
          final result = await restoreData(context);
          expect(result.success, isTrue);
          expect(markerPresent(), isTrue);

          final service = LocalSyncService.forTesting();
          try {
            await service.resumeAfterStorageRestore();
            expect(markerPresent(), isFalse);
            expect(baseline(), isNull);
            expect(service.serverPort, isNull);
            expect(service.hasBackgroundWork, isFalse);
          } finally {
            await service.dispose();
          }
        });
      },
    );

    testWidgets('a rolled-back restore keeps the baseline and no marker', (
      tester,
    ) async {
      final context = await contextFor(tester);
      await tester.runAsync(() async {
        await seedBaseline();
        await pickBackupWithOnlyA();
        restoreFault = (stage) async {
          if (stage == 'restored:user') throw StateError(stage);
        };
        var changed = true;
        final result = await restoreData(
          context,
          onStorageChanged: (value) => changed = value,
        );
        expect(result.success, isFalse);
        expect(changed, isFalse);
        expect(markerPresent(), isFalse);
        expect(baseline(), isNotNull);

        final service = LocalSyncService.forTesting();
        try {
          await service.resumeAfterStorageRestore(storageChanged: false);
          expect(markerPresent(), isFalse);
          expect(baseline(), isNotNull);
          await LibraryMergeService.exportLibrary();
        } finally {
          await service.dispose();
        }
      });
    });

    testWidgets(
      'a failed rollback keeps the marker until resume forgets the baseline',
      (tester) async {
        final context = await contextFor(tester);
        await tester.runAsync(() async {
          await seedBaseline();
          await pickBackupWithOnlyA();
          restoreFault = (stage) async {
            if (stage == 'restored:user' || stage == 'rollback:user') {
              throw StateError(stage);
            }
          };
          var changed = false;
          final result = await restoreData(
            context,
            onStorageChanged: (value) => changed = value,
          );
          expect(result.success, isFalse);
          expect(changed, isTrue);
          expect(markerPresent(), isTrue);
          await expectLater(
            LibraryMergeService.exportLibrary(),
            throwsStateError,
          );

          final service = LocalSyncService.forTesting();
          try {
            await service.resumeAfterStorageRestore();
            expect(markerPresent(), isFalse);
            expect(baseline(), isNull);
          } finally {
            await service.dispose();
          }
        });
      },
    );

    testWidgets(
      'cancelling the picker writes no marker and does not clear an orphan',
      (tester) async {
        final context = await contextFor(tester);
        await tester.runAsync(() async {
          await seedBaseline();
          FilePickerPlatform.instance = FakePicker([]);
          final cancelled = await restoreData(context);
          expect(cancelled.success, isFalse);
          expect(markerPresent(), isFalse);
          expect(baseline(), isNotNull);

          // Validation runs before the marker is written.
          FilePickerPlatform.instance = FakePicker([
            MemoryFile('user.hive', Uint8List.fromList([1, 2, 3])),
          ]);
          final invalid = await restoreData(context);
          expect(invalid.success, isFalse);
          expect(markerPresent(), isFalse);
          expect(baseline(), isNotNull);

          // An orphan from an earlier crash is not this attempt's to clear:
          // resuming as "unchanged" must leave sync blocked, not unguarded.
          await Hive.box('userNoBackup').put(markerKey, true);
          await Hive.box('userNoBackup').flush();
          final service = LocalSyncService.forTesting();
          try {
            await service.resumeAfterStorageRestore(storageChanged: false);
            expect(markerPresent(), isTrue);
            expect(baseline(), isNotNull);
            expect(service.serverPort, isNull);
            await expectLater(
              LibraryMergeService.exportLibrary(),
              throwsStateError,
            );
          } finally {
            await service.dispose();
          }
        });
      },
    );

    testWidgets('recovering an interrupted merge does not resurrect a baseline '
        'forgotten for an interrupted restore', (tester) async {
      await tester.runAsync(() async {
        await seedBaseline();
        final store = Hive.box('userNoBackup');
        await store.put('localSyncPendingMergeV2', {
          'user': <String, dynamic>{},
          'absent': <String>[],
          'after': <String, dynamic>{},
          'localSyncDocumentV2': store.get('localSyncDocumentV2'),
          'localSyncBaselineV2': baseline(),
        });
        await store.put(markerKey, true);
        await store.flush();

        // Either recovery order ends with no baseline and no marker.
        await LibraryMergeService.recoverInterruptedRestore();
        await LibraryMergeService.recoverPendingMerge();
        expect(markerPresent(), isFalse);
        expect(baseline(), isNull);
        expect(store.containsKey('localSyncPendingMergeV2'), isFalse);
      });
    });

    testWidgets(
      'a startup reconciliation that fails leaves sync stopped until it '
      'can be retried',
      (tester) async {
        await tester.runAsync(() async {
          await Hive.box('settings')
              .putAll({'localSyncEnabled': true, 'localSyncAutomatic': true});
          reloadSettingsFromStorage();
          await seedBaseline();
          await Hive.box('userNoBackup').put(markerKey, true);
          await Hive.box('userNoBackup').flush();
          LibraryMergeService.fault = (stage) async {
            if (stage == 'forgetBaseline') throw StateError(stage);
          };

          final service = LocalSyncService.forTesting();
          try {
            await service.initialise();
            expect(markerPresent(), isTrue);
            expect(baseline(), isNotNull);
            expect(service.serverPort, isNull);
            expect(service.hasBackgroundWork, isFalse);
            await expectLater(
              LibraryMergeService.exportLibrary(),
              throwsStateError,
            );

            LibraryMergeService.fault = null;
            await service.pageOpened();
            expect(markerPresent(), isFalse);
            expect(baseline(), isNull);
            expect(service.serverPort, isNotNull);
            await service.pageClosed();
          } finally {
            LibraryMergeService.fault = null;
            await service.dispose();
          }
        });
      },
    );

    testWidgets('a resume that cannot forget the baseline keeps sync stopped '
        'instead of throwing, and a later retry recovers', (tester) async {
      await tester.runAsync(() async {
        await Hive.box('settings')
            .putAll({'localSyncEnabled': true, 'localSyncAutomatic': true});
        reloadSettingsFromStorage();
        await seedBaseline();
        await Hive.box('userNoBackup').put(markerKey, true);
        await Hive.box('userNoBackup').flush();
        LibraryMergeService.fault = (stage) async {
          if (stage == 'forgetBaseline') throw StateError(stage);
        };

        final service = LocalSyncService.forTesting();
        try {
          await service.pauseForStorageRestore();
          // No error escapes the resume: the marker and the baseline
          // both stay, so nothing may sync against the old baseline.
          await service.resumeAfterStorageRestore();
          expect(markerPresent(), isTrue);
          expect(baseline(), isNotNull);
          expect(service.serverPort, isNull);
          expect(service.hasBackgroundWork, isFalse);
          await expectLater(
            LibraryMergeService.exportLibrary(),
            throwsStateError,
          );

          LibraryMergeService.fault = null;
          await service.pageOpened();
          expect(markerPresent(), isFalse);
          expect(baseline(), isNull);
          expect(service.serverPort, isNotNull);
          await service.pageClosed();
        } finally {
          LibraryMergeService.fault = null;
          await service.dispose();
        }
      });
    });
  });
}
