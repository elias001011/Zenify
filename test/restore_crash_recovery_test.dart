import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:file_picker/file_picker.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/localization/app_localizations.dart';
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/local_sync/restore_guard.dart';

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

const originalUser = {
  'likedSongs': ['original'],
  'customPlaylists': [
    {'id': 'keep', 'list': <String>[]},
  ],
};
const restoredUser = {
  'likedSongs': ['restored'],
};
const deviceSettings = {
  'offlineMode': true,
  'localSyncEnabled': true,
  'localSyncAutomatic': false,
  'localSyncCategories': ['favourites'],
  'localSyncLastSyncedAt': '2026-01-01T00:00:00.000Z',
  'interfaceScale': 1.25,
  'equalizerBandGains': [1.0, -2.5, 0.0],
  'volume': 0.7,
};
const originalSettings = {'theme': 'light', ...deviceSettings};
const backupSettings = {
  'theme': 'dark',
  'offlineMode': false,
  'localSyncEnabled': false,
  'localSyncAutomatic': true,
  'localSyncCategories': ['recap'],
  'localSyncLastSyncedAt': '2020-01-01T00:00:00.000Z',
  'interfaceScale': 0.75,
  'equalizerBandGains': [9.0],
  'volume': 0.1,
};
const restoredSettings = {'theme': 'dark', ...deviceSettings};

const restoreFileNames = [
  'user.hive',
  'settings.hive',
  'usernobackup.hive',
  'user.hive.restore.tmp',
  'user.hive.restore.bak',
  'settings.hive.restore.tmp',
  'settings.hive.restore.bak',
  'backup-restore.journal',
  'backup-restore.journal.tmp',
];

void main() {
  late Directory root;
  late FilePickerPlatform originalPicker;
  var counter = 0;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('restore_crash_test');
    originalPicker = FilePickerPlatform.instance;
  });
  tearDown(() async {
    restoreFault = null;
    FilePickerPlatform.instance = originalPicker;
    await Hive.close();
    await root.delete(recursive: true);
  });

  Future<Directory> freshDir(String label) =>
      Directory('${root.path}/${label}_${counter++}').create();

  /// Bytes of a real Hive box holding [entries].
  Future<Uint8List> boxBytes(
    String boxName,
    Map<String, dynamic> entries,
  ) async {
    final seedDir = await freshDir('seed');
    Hive.init(seedDir.path);
    final box = await Hive.openBox(boxName);
    await box.putAll(entries);
    await box.flush();
    final bytes = await File(box.path!).readAsBytes();
    await Hive.close();
    return bytes;
  }

  Future<Map<String, Uint8List>> snapshotDir(Directory dir) async {
    final snapshot = <String, Uint8List>{};
    for (final name in restoreFileNames) {
      final file = File('${dir.path}/$name');
      if (await file.exists()) snapshot[name] = await file.readAsBytes();
    }
    return snapshot;
  }

  Future<Directory> writeSnapshot(Map<String, Uint8List> snapshot) async {
    final dir = await freshDir('replay');
    for (final entry in snapshot.entries) {
      await File('${dir.path}/${entry.key}')
          .writeAsBytes(entry.value, flush: true);
    }
    return dir;
  }

  Map<String, List<int>> comparable(Map<String, Uint8List> snapshot) => {
    for (final entry in snapshot.entries) entry.key: entry.value.toList(),
  };

  /// Opens the boxes the way startup does after recovery and reads them.
  Future<({Map user, Map settings, bool marker})> readState(
    Directory dir,
  ) async {
    Hive.init(dir.path);
    final user = await Hive.openBox('user');
    final settings = await Hive.openBox('settings');
    final store = await Hive.openBox('userNoBackup');
    final state = (
      user: {for (final key in user.keys) key: user.get(key)},
      settings: {for (final key in settings.keys) key: settings.get(key)},
      marker: store.containsKey(storageRestorePendingKey),
    );
    await Hive.close();
    return state;
  }

  Future<void> expectNoRestoreFiles(Directory dir) async {
    for (final name in restoreFileNames.skip(3)) {
      expect(
        await File('${dir.path}/$name').exists(),
        isFalse,
        reason: '$name should be gone',
      );
    }
  }

  Future<BuildContext> contextFor(WidgetTester tester) async {
    late BuildContext result;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [
          AppLocalizations.delegate,
          ...GlobalMaterialLocalizations.delegates,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) {
            result = context;
            return const SizedBox();
          },
        ),
      ),
    );
    return result;
  }

  /// A live app directory with the original boxes open, as restoreData
  /// finds it.
  Future<Directory> setUpApp({
    Map<String, dynamic> settingsEntries = originalSettings,
    bool markerPending = false,
  }) async {
    final dir = await freshDir('app');
    Hive.init(dir.path);
    final user = await Hive.openBox('user');
    await user.putAll(originalUser);
    final settings = await Hive.openBox('settings');
    await settings.putAll(settingsEntries);
    final store = await Hive.openBox('userNoBackup');
    if (markerPending) await store.put(storageRestorePendingKey, true);
    await user.flush();
    await settings.flush();
    await store.flush();
    return dir;
  }

  void pickBackup(Uint8List? userBytes, Uint8List? settingsBytes) {
    FilePickerPlatform.instance = FakePicker([
      if (userBytes != null) MemoryFile('user.hive', userBytes),
      if (settingsBytes != null) MemoryFile('settings.hive', settingsBytes),
    ]);
  }

  /// Runs a restore while snapshotting the directory at every stage, then
  /// replays each snapshot as a crash at that point: recovery must land on
  /// the original pair or the restored pair, never a mix.
  Future<void> crashMatrix(
    BuildContext context, {
    required Uint8List settingsBackup,
    required Map<String, dynamic> settingsBefore,
    required Map<String, dynamic> settingsAfter,
    bool markerPending = false,
    bool pickUser = true,
    bool pickSettings = true,
  }) async {
    final userBackup = await boxBytes('user', restoredUser);
    final dir = await setUpApp(
      settingsEntries: settingsBefore,
      markerPending: markerPending,
    );
    pickBackup(
      pickUser ? userBackup : null,
      pickSettings ? settingsBackup : null,
    );
    final snapshots = <String, Map<String, Uint8List>>{
      'initial': await snapshotDir(dir),
    };
    restoreFault = (stage) async {
      snapshots[stage] = await snapshotDir(dir);
    };
    final result = await restoreData(context);
    restoreFault = null;
    expect(result.success, isTrue, reason: result.message);
    expect(
      Hive.box('user').get('likedSongs'),
      pickUser ? ['restored'] : ['original'],
    );
    await Hive.close();

    final pickedBoxes = [if (pickUser) 'user', if (pickSettings) 'settings'];
    final originalStages = [
      'initial',
      for (final box in pickedBoxes) 'staged:$box',
      'journal',
      'marker',
      for (final box in pickedBoxes) ...['bakMoved:$box', 'restored:$box'],
      if (pickSettings) 'deviceSettingsApplied',
      'journalRemoval',
    ];
    const restoredStages = ['committed', 'cleaned'];
    expect(snapshots.keys, containsAll([...originalStages, ...restoredStages]));

    for (final stage in [...originalStages, ...restoredStages]) {
      final replayDir = await writeSnapshot(snapshots[stage]!);
      Hive.init(replayDir.path);
      await recoverInterruptedRestore(replayDir.path);
      await Hive.close();
      final state = await readState(replayDir);
      final expectRestored = restoredStages.contains(stage);
      expect(
        state.user,
        expectRestored && pickUser ? restoredUser : originalUser,
        reason: 'user after crash at $stage',
      );
      expect(
        state.settings,
        expectRestored ? settingsAfter : settingsBefore,
        reason: 'settings after crash at $stage',
      );
      // A rolled-back restore clears its own marker; a committed one and a
      // marker that was already pending stay for sync reconciliation.
      expect(
        state.marker,
        expectRestored || markerPending,
        reason: 'marker after crash at $stage',
      );
      await expectNoRestoreFiles(replayDir);
    }
  }

  testWidgets('crash at every restore stage lands on one consistent pair', (
    tester,
  ) async {
    final context = await contextFor(tester);
    await tester.runAsync(() async {
      final settingsBackup = await boxBytes('settings', backupSettings);
      await crashMatrix(
        context,
        settingsBackup: settingsBackup,
        settingsBefore: originalSettings,
        settingsAfter: restoredSettings,
      );
    });
  });

  testWidgets('crash matrix with an empty settings backup', (tester) async {
    final context = await contextFor(tester);
    await tester.runAsync(() async {
      await crashMatrix(
        context,
        settingsBackup: Uint8List(0),
        settingsBefore: originalSettings,
        // Only this device's settings survive an empty backup.
        settingsAfter: deviceSettings,
      );
    });
  });

  testWidgets('crash matrix without device settings to preserve', (
    tester,
  ) async {
    final context = await contextFor(tester);
    await tester.runAsync(() async {
      final settingsBackup = await boxBytes('settings', backupSettings);
      await crashMatrix(
        context,
        settingsBackup: settingsBackup,
        settingsBefore: const {'theme': 'light'},
        // The other device's settings must not arrive either.
        settingsAfter: const {'theme': 'dark'},
      );
    });
  });

  testWidgets('crash matrix with empty original settings', (tester) async {
    final context = await contextFor(tester);
    await tester.runAsync(() async {
      final settingsBackup = await boxBytes('settings', backupSettings);
      await crashMatrix(
        context,
        settingsBackup: settingsBackup,
        // A zero-byte settings file: a crash while staging, before the
        // journal exists, must not install the staged copy beside the
        // original user box.
        settingsBefore: const {},
        settingsAfter: const {'theme': 'dark'},
      );
    });
  });

  testWidgets('crash matrix with a NaN setting in the backup', (tester) async {
    final context = await contextFor(tester);
    await tester.runAsync(() async {
      // Not a device setting: this device's own values are put back
      // over those, so a NaN there never has to be proven against
      // the backup. A NaN elsewhere round-trips through Hive as NaN.
      final settingsBackup = await boxBytes('settings', {
        ...backupSettings,
        'bandGains': [0.0, double.nan],
      });
      await crashMatrix(
        context,
        settingsBackup: settingsBackup,
        settingsBefore: originalSettings,
        settingsAfter: {
          ...restoredSettings,
          'bandGains': [0.0, double.nan],
        },
      );
    });
  });

  testWidgets('crash matrix keeps a marker that was already pending', (
    tester,
  ) async {
    final context = await contextFor(tester);
    await tester.runAsync(() async {
      final settingsBackup = await boxBytes('settings', backupSettings);
      await crashMatrix(
        context,
        settingsBackup: settingsBackup,
        settingsBefore: originalSettings,
        settingsAfter: restoredSettings,
        markerPending: true,
      );
    });
  });

  testWidgets('crash matrix restoring the user box alone', (tester) async {
    final context = await contextFor(tester);
    await tester.runAsync(() async {
      await crashMatrix(
        context,
        settingsBackup: Uint8List(0),
        settingsBefore: originalSettings,
        settingsAfter: originalSettings,
        pickSettings: false,
      );
    });
  });

  testWidgets('crash matrix restoring the settings box alone', (tester) async {
    final context = await contextFor(tester);
    await tester.runAsync(() async {
      final settingsBackup = await boxBytes('settings', backupSettings);
      await crashMatrix(
        context,
        settingsBackup: settingsBackup,
        settingsBefore: originalSettings,
        settingsAfter: restoredSettings,
        pickUser: false,
      );
    });
  });

  testWidgets('a failure at every pre-commit stage rolls both boxes back', (
    tester,
  ) async {
    final context = await contextFor(tester);
    await tester.runAsync(() async {
      final userBackup = await boxBytes('user', restoredUser);
      final settingsBackup = await boxBytes('settings', backupSettings);
      for (final stage in [
        'staged:user',
        'staged:settings',
        'journal',
        'marker',
        'bakMoved:user',
        'restored:user',
        'bakMoved:settings',
        'restored:settings',
        'deviceSettingsApplied',
      ]) {
        final dir = await setUpApp();
        pickBackup(userBackup, settingsBackup);
        var changed = false;
        restoreFault = (current) async {
          if (current == stage) throw StateError(stage);
        };
        final result = await restoreData(
          context,
          onStorageChanged: (value) => changed = value,
        );
        restoreFault = null;
        expect(result.success, isFalse, reason: stage);
        expect(changed, isFalse, reason: 'changed after failure at $stage');
        expect(Hive.box('user').get('likedSongs'), ['original'], reason: stage);
        expect(Hive.box('settings').get('theme'), 'light', reason: stage);
        expect(
          Hive.box('settings').get('localSyncEnabled'),
          isTrue,
          reason: stage,
        );
        expect(
          Hive.box('userNoBackup').containsKey(storageRestorePendingKey),
          isFalse,
          reason: 'marker after failure at $stage',
        );
        await Hive.close();
        await expectNoRestoreFiles(dir);
      }
    });
  });

  testWidgets('a failure after commit reports the restored state', (
    tester,
  ) async {
    final context = await contextFor(tester);
    await tester.runAsync(() async {
      final userBackup = await boxBytes('user', restoredUser);
      final settingsBackup = await boxBytes('settings', backupSettings);
      for (final stage in ['committed', 'cleaned']) {
        final dir = await setUpApp();
        pickBackup(userBackup, settingsBackup);
        var changed = false;
        restoreFault = (current) async {
          if (current == stage) throw StateError(stage);
        };
        final result = await restoreData(
          context,
          onStorageChanged: (value) => changed = value,
        );
        restoreFault = null;
        expect(result.success, isFalse, reason: stage);
        expect(changed, isTrue, reason: stage);
        expect(Hive.box('user').get('likedSongs'), ['restored'], reason: stage);
        expect(Hive.box('settings').get('theme'), 'dark', reason: stage);
        expect(
          Hive.box('settings').get('localSyncEnabled'),
          isTrue,
          reason: stage,
        );
        await Hive.close();
        // Startup recovery cleans any originals the interruption left.
        Hive.init(dir.path);
        await recoverInterruptedRestore(dir.path);
        await Hive.close();
        await expectNoRestoreFiles(dir);
        final state = await readState(dir);
        expect(state.user, restoredUser, reason: stage);
        expect(state.settings, restoredSettings, reason: stage);
        expect(state.marker, isTrue, reason: stage);
      }
    });
  });

  testWidgets('consecutive restores work and keep device settings', (
    tester,
  ) async {
    final context = await contextFor(tester);
    await tester.runAsync(() async {
      final backups = <String, (Uint8List, Uint8List)>{};
      for (final theme in ['dark', 'sepia']) {
        backups[theme] = (
          await boxBytes('user', {
            'likedSongs': [theme],
          }),
          await boxBytes('settings', {...backupSettings, 'theme': theme}),
        );
      }
      final dir = await setUpApp();
      for (final theme in ['dark', 'sepia']) {
        pickBackup(backups[theme]!.$1, backups[theme]!.$2);
        final result = await restoreData(context);
        expect(result.success, isTrue, reason: result.message);
        expect(Hive.box('user').get('likedSongs'), [theme]);
        expect(Hive.box('settings').get('theme'), theme);
        expect(Hive.box('settings').get('localSyncEnabled'), isTrue);
      }
      await Hive.close();
      await expectNoRestoreFiles(dir);
    });
  });

  testWidgets(
    'a failed rollback keeps the journal unless the pair is coherent',
    (tester) async {
      final context = await contextFor(tester);
      await tester.runAsync(() async {
        final userBackup = await boxBytes('user', restoredUser);
        final settingsBackup = await boxBytes('settings', backupSettings);

        // Mixed pair: settings rolls back, user does not. The journal
        // stays, the boxes stay closed, and startup recovery settles
        // the original pair.
        final mixedDir = await setUpApp();
        pickBackup(userBackup, settingsBackup);
        restoreFault = (stage) async {
          if (stage == 'restored:settings' || stage == 'rollback:user') {
            throw StateError(stage);
          }
        };
        var result = await restoreData(context);
        restoreFault = null;
        expect(result.success, isFalse);
        expect(
          await File('${mixedDir.path}/backup-restore.journal').exists(),
          isTrue,
        );
        expect(Hive.isBoxOpen('user'), isFalse);
        expect(Hive.isBoxOpen('settings'), isFalse);
        await Hive.close();
        Hive.init(mixedDir.path);
        await recoverInterruptedRestore(mixedDir.path);
        await Hive.close();
        var state = await readState(mixedDir);
        expect(state.user, originalUser);
        expect(state.settings, originalSettings);
        expect(state.marker, isFalse);
        await expectNoRestoreFiles(mixedDir);

        // Coherent restored pair: rollback fails before touching
        // anything, both boxes are staged, so the journal goes and
        // the restored pair is accepted with device settings applied.
        final stagedDir = await setUpApp();
        pickBackup(userBackup, settingsBackup);
        restoreFault = (stage) async {
          if (stage == 'restored:settings' || stage == 'rollback:settings') {
            throw StateError(stage);
          }
        };
        result = await restoreData(context);
        restoreFault = null;
        expect(result.success, isFalse);
        expect(Hive.box('user').get('likedSongs'), ['restored']);
        expect(Hive.box('settings').get('theme'), 'dark');
        expect(Hive.box('settings').get('localSyncEnabled'), isTrue);
        await Hive.close();
        await expectNoRestoreFiles(stagedDir);
        state = await readState(stagedDir);
        expect(state.user, restoredUser);
        expect(state.settings, restoredSettings);
      });
    },
  );

  testWidgets(
    'a failure after device settings are applied cannot accept a mixed pair',
    (tester) async {
      final context = await contextFor(tester);
      await tester.runAsync(() async {
        final userBackup = await boxBytes('user', restoredUser);
        final settingsBackup = await boxBytes('settings', backupSettings);
        final dir = await setUpApp();
        pickBackup(userBackup, settingsBackup);
        // Device settings are already back in the restored settings box
        // when the failure hits; rollback then restores the original
        // settings but cannot restore the user box. The live pair is
        // restored user + original settings, which must not be accepted
        // as the staged pair just because the settings file is whole.
        restoreFault = (stage) async {
          if (stage == 'deviceSettingsApplied' || stage == 'rollback:user') {
            throw StateError(stage);
          }
        };
        final result = await restoreData(context);
        restoreFault = null;
        expect(result.success, isFalse);
        expect(
          await File('${dir.path}/backup-restore.journal').exists(),
          isTrue,
        );
        expect(Hive.isBoxOpen('user'), isFalse);
        expect(Hive.isBoxOpen('settings'), isFalse);
        await Hive.close();
        Hive.init(dir.path);
        await recoverInterruptedRestore(dir.path);
        await Hive.close();
        final state = await readState(dir);
        expect(state.user, originalUser);
        expect(state.settings, originalSettings);
        expect(state.marker, isFalse);
        await expectNoRestoreFiles(dir);
      });
    },
  );

  testWidgets(
    'device settings are final before the journal removal is attempted',
    (tester) async {
      final context = await contextFor(tester);
      await tester.runAsync(() async {
        final userBackup = await boxBytes('user', restoredUser);
        final settingsBackup = await boxBytes('settings', backupSettings);
        final dir = await setUpApp();
        pickBackup(userBackup, settingsBackup);
        // Failure before device settings are applied, rollback fails
        // before touching anything, and the interruption lands right
        // before the journal would be removed to accept the staged
        // pair. At that point the live settings must already carry
        // this device's values, because removing the journal is the
        // commit and nothing after it may be load-bearing.
        Map<String, Uint8List>? atRemoval;
        restoreFault = (stage) async {
          if (stage == 'journalRemoval') {
            atRemoval = await snapshotDir(dir);
            throw StateError(stage);
          }
          if (stage == 'restored:settings' || stage == 'rollback:settings') {
            throw StateError(stage);
          }
        };
        final result = await restoreData(context);
        restoreFault = null;
        expect(result.success, isFalse);
        expect(atRemoval, isNotNull);
        expect(atRemoval!.containsKey('backup-restore.journal'), isTrue);
        final replayDir = await writeSnapshot(atRemoval!);
        Hive.init(replayDir.path);
        final settings = await Hive.openBox('settings');
        expect({
          for (final key in settings.keys) key: settings.get(key),
        }, restoredSettings);
        await Hive.close();
        // The interrupted removal keeps the journal and the boxes
        // closed; startup recovery settles one consistent pair, here
        // the original one because its copies are still beside it.
        expect(
          await File('${dir.path}/backup-restore.journal').exists(),
          isTrue,
        );
        expect(Hive.isBoxOpen('user'), isFalse);
        expect(Hive.isBoxOpen('settings'), isFalse);
        await Hive.close();
        Hive.init(dir.path);
        await recoverInterruptedRestore(dir.path);
        await Hive.close();
        final state = await readState(dir);
        expect(state.user, originalUser);
        expect(state.settings, originalSettings);
        expect(state.marker, isFalse);
        await expectNoRestoreFiles(dir);
      });
    },
  );

  testWidgets(
    'journal recovery proves the installed settings content, not wholeness',
    (tester) async {
      final context = await contextFor(tester);
      await tester.runAsync(() async {
        final userBackup = await boxBytes('user', restoredUser);
        final settingsBackup = await boxBytes('settings', backupSettings);
        final dir = await setUpApp();
        pickBackup(userBackup, settingsBackup);
        Map<String, Uint8List>? atApplied;
        restoreFault = (stage) async {
          if (stage == 'deviceSettingsApplied') {
            atApplied = await snapshotDir(dir);
          }
        };
        final result = await restoreData(context);
        restoreFault = null;
        expect(result.success, isTrue, reason: result.message);
        await Hive.close();
        expect(atApplied, isNotNull);

        // The user original is gone, so recovery would have to complete
        // forwards, but the live settings hold this device's original
        // entries in a whole file that matches neither recorded hash.
        // Completing would accept a mixed pair; recovery must refuse
        // and preserve every file.
        final mixedDir = await writeSnapshot(atApplied!);
        await File('${mixedDir.path}/user.hive.restore.bak').delete();
        await File('${mixedDir.path}/settings.hive').writeAsBytes(
          await boxBytes('settings', {...originalSettings, 'extra': true}),
          flush: true,
        );
        final before = comparable(await snapshotDir(mixedDir));
        Hive.init(mixedDir.path);
        await expectLater(
          recoverInterruptedRestore(mixedDir.path),
          throwsStateError,
        );
        await Hive.close();
        expect(comparable(await snapshotDir(mixedDir)), before);

        // The same journal with the backup's settings only partly
        // reapplied still completes: the backup's own entries prove
        // the file, and reapplying the device settings is idempotent.
        final partialDir = await writeSnapshot(atApplied!);
        await File('${partialDir.path}/user.hive.restore.bak').delete();
        await File('${partialDir.path}/settings.hive').writeAsBytes(
          await boxBytes('settings', {
            ...backupSettings,
            'localSyncEnabled': true,
          }),
          flush: true,
        );
        Hive.init(partialDir.path);
        await recoverInterruptedRestore(partialDir.path);
        await Hive.close();
        final state = await readState(partialDir);
        expect(state.user, restoredUser);
        expect(state.settings, restoredSettings);
        expect(state.marker, isTrue);
        await expectNoRestoreFiles(partialDir);
      });
    },
  );

  testWidgets('a restore refuses to start over an unfinished journal', (
    tester,
  ) async {
    final context = await contextFor(tester);
    await tester.runAsync(() async {
      final userBackup = await boxBytes('user', restoredUser);
      final settingsBackup = await boxBytes('settings', backupSettings);
      final dir = await setUpApp();
      await File('${dir.path}/backup-restore.journal')
          .writeAsString('{"version":1}', flush: true);
      pickBackup(userBackup, settingsBackup);
      final result = await restoreData(context);
      expect(result.success, isFalse);
      expect(Hive.box('user').get('likedSongs'), ['original']);
      expect(Hive.box('settings').get('theme'), 'light');
      await Hive.close();
      expect(await File('${dir.path}/backup-restore.journal').exists(), isTrue);
    });
  });

  testWidgets('a stale restore copy that cannot be deleted aborts the '
      'restore before it starts', (tester) async {
    final context = await contextFor(tester);
    await tester.runAsync(() async {
      final userBackup = await boxBytes('user', restoredUser);
      final settingsBackup = await boxBytes('settings', backupSettings);
      final dir = await setUpApp();
      // A directory at the stale copy's path stands in for a locked
      // leftover file: deleting it fails, and on Windows renaming the
      // live file onto it would fail too, mid-swap.
      await Directory('${dir.path}/settings.hive.restore.bak').create();
      pickBackup(userBackup, settingsBackup);
      final stages = <String>[];
      restoreFault = (stage) async => stages.add(stage);
      final result = await restoreData(context);
      restoreFault = null;
      expect(result.success, isFalse);
      expect(stages, isNot(contains('journal')));
      expect(stages, isNot(contains('marker')));
      expect(Hive.box('user').get('likedSongs'), ['original']);
      expect(Hive.box('settings').get('theme'), 'light');
      expect(
        Hive.box('userNoBackup').containsKey(storageRestorePendingKey),
        isFalse,
      );
      await Hive.close();
      expect(
        await File('${dir.path}/backup-restore.journal').exists(),
        isFalse,
      );
      expect(await File('${dir.path}/user.hive.restore.tmp').exists(), isFalse);
      expect(
        await Directory('${dir.path}/settings.hive.restore.bak').exists(),
        isTrue,
      );
    });
  });

  String hash(Uint8List bytes) => sha256.convert(bytes).toString();

  Future<void> writeJournal(
    Directory dir, {
    required Map<String, (Uint8List, Uint8List)> boxes,
    Map<String, dynamic>? deviceSettings = deviceSettings,
    bool markerWasPending = false,
  }) => File('${dir.path}/backup-restore.journal').writeAsString(
    jsonEncode({
      'version': 1,
      'markerWasPending': markerWasPending,
      'boxes': {
        for (final entry in boxes.entries)
          entry.key: {
            'original': hash(entry.value.$1),
            'staged': hash(entry.value.$2),
          },
      },
      'deviceSettings': deviceSettings,
    }),
    flush: true,
  );

  Future<void> putFile(Directory dir, String name, Uint8List bytes) =>
      File('${dir.path}/$name').writeAsBytes(bytes, flush: true);

  test(
    'journal recovery completes both boxes when an original is gone',
    () async {
      final dir = await freshDir('app');
      final userOriginal = await boxBytes('user', originalUser);
      final userStaged = await boxBytes('user', restoredUser);
      final settingsOriginal = await boxBytes('settings', originalSettings);
      final settingsStaged = await boxBytes('settings', backupSettings);
      // User already swapped and its original lost; settings not yet swapped.
      await putFile(dir, 'user.hive', userStaged);
      await putFile(dir, 'settings.hive', settingsOriginal);
      await putFile(dir, 'settings.hive.restore.tmp', settingsStaged);
      await putFile(dir, 'settings.hive.restore.bak', settingsOriginal);
      await writeJournal(
        dir,
        boxes: {
          'user': (userOriginal, userStaged),
          'settings': (settingsOriginal, settingsStaged),
        },
      );

      Hive.init(dir.path);
      await recoverInterruptedRestore(dir.path);
      await Hive.close();

      final state = await readState(dir);
      expect(state.user, restoredUser);
      expect(state.settings, restoredSettings);
      expect(state.marker, isTrue);
      await expectNoRestoreFiles(dir);
    },
  );

  test('journal recovery completes an empty settings backup', () async {
    final dir = await freshDir('app');
    final userOriginal = await boxBytes('user', originalUser);
    final userStaged = await boxBytes('user', restoredUser);
    final settingsOriginal = await boxBytes('settings', originalSettings);
    await putFile(dir, 'user.hive', userStaged);
    await putFile(dir, 'settings.hive.restore.tmp', Uint8List(0));
    await putFile(dir, 'settings.hive.restore.bak', settingsOriginal);
    await writeJournal(
      dir,
      boxes: {
        'user': (userOriginal, userStaged),
        'settings': (settingsOriginal, Uint8List(0)),
      },
    );

    Hive.init(dir.path);
    await recoverInterruptedRestore(dir.path);
    await Hive.close();

    final state = await readState(dir);
    expect(state.user, restoredUser);
    expect(state.settings, deviceSettings);
    await expectNoRestoreFiles(dir);
  });

  test(
    'journal recovery rolls back a settings swap interrupted midway',
    () async {
      final dir = await freshDir('app');
      final userOriginal = await boxBytes('user', originalUser);
      final userStaged = await boxBytes('user', restoredUser);
      final settingsOriginal = await boxBytes('settings', originalSettings);
      final settingsStaged = await boxBytes('settings', backupSettings);
      // User swapped, settings live file renamed aside but staged not in.
      await putFile(dir, 'user.hive', userStaged);
      await putFile(dir, 'user.hive.restore.bak', userOriginal);
      await putFile(dir, 'settings.hive.restore.tmp', settingsStaged);
      await putFile(dir, 'settings.hive.restore.bak', settingsOriginal);
      await writeJournal(
        dir,
        boxes: {
          'user': (userOriginal, userStaged),
          'settings': (settingsOriginal, settingsStaged),
        },
      );

      Hive.init(dir.path);
      await recoverInterruptedRestore(dir.path);
      await Hive.close();

      final state = await readState(dir);
      expect(state.user, originalUser);
      expect(state.settings, originalSettings);
      expect(state.marker, isFalse);
      await expectNoRestoreFiles(dir);
    },
  );

  test(
    'journal recovery refuses an impossible state and preserves it',
    () async {
      final dir = await freshDir('app');
      final userOriginal = await boxBytes('user', originalUser);
      final userStaged = await boxBytes('user', restoredUser);
      final settingsOriginal = await boxBytes('settings', originalSettings);
      final settingsStaged = await boxBytes('settings', backupSettings);
      // Neither direction is possible: the user original and the staged
      // settings are both gone.
      await putFile(dir, 'user.hive', userStaged);
      await putFile(dir, 'settings.hive', settingsOriginal);
      await putFile(dir, 'settings.hive.restore.bak', settingsOriginal);
      await writeJournal(
        dir,
        boxes: {
          'user': (userOriginal, userStaged),
          'settings': (settingsOriginal, settingsStaged),
        },
      );
      final before = comparable(await snapshotDir(dir));

      Hive.init(dir.path);
      await expectLater(recoverInterruptedRestore(dir.path), throwsStateError);
      await Hive.close();
      expect(comparable(await snapshotDir(dir)), before);

      // Once the staged settings are back, the next launch completes both.
      await putFile(dir, 'settings.hive.restore.tmp', settingsStaged);
      Hive.init(dir.path);
      await recoverInterruptedRestore(dir.path);
      await Hive.close();
      final state = await readState(dir);
      expect(state.user, restoredUser);
      expect(state.settings, restoredSettings);
    },
  );

  test('a corrupt journal blocks recovery and preserves every file', () async {
    final dir = await freshDir('app');
    await putFile(dir, 'user.hive', await boxBytes('user', originalUser));
    await putFile(
      dir,
      'settings.hive',
      await boxBytes('settings', originalSettings),
    );
    for (final journal in [
      'not json',
      '{"version":2,"markerWasPending":false,"boxes":{},"deviceSettings":null}',
      // ignore: no_adjacent_strings_in_list
      '{"version":1,"markerWasPending":false,"boxes":{"cache":'
          '{"original":"${'a' * 64}","staged":"${'b' * 64}"}},'
          '"deviceSettings":null}',
      // ignore: no_adjacent_strings_in_list
      '{"version":1,"markerWasPending":false,"boxes":{"user":'
          '{"original":"xyz","staged":"${'b' * 64}"}},"deviceSettings":null}',
    ]) {
      await File('${dir.path}/backup-restore.journal')
          .writeAsString(journal, flush: true);
      final before = comparable(await snapshotDir(dir));
      Hive.init(dir.path);
      await expectLater(
        recoverInterruptedRestore(dir.path),
        throwsFormatException,
        reason: journal,
      );
      await Hive.close();
      expect(comparable(await snapshotDir(dir)), before, reason: journal);
    }
  });

  test('a tampered staged file is never installed over the original', () async {
    final dir = await freshDir('app');
    final userOriginal = await boxBytes('user', originalUser);
    final userStaged = await boxBytes('user', restoredUser);
    final settingsOriginal = await boxBytes('settings', originalSettings);
    final settingsStaged = await boxBytes('settings', backupSettings);
    final tampered = Uint8List.fromList(userStaged)..[10] ^= 0xff;
    await putFile(dir, 'user.hive.restore.tmp', tampered);
    await putFile(dir, 'user.hive.restore.bak', userOriginal);
    await putFile(dir, 'settings.hive', settingsOriginal);
    await putFile(dir, 'settings.hive.restore.tmp', settingsStaged);
    await writeJournal(
      dir,
      boxes: {
        'user': (userOriginal, userStaged),
        'settings': (settingsOriginal, settingsStaged),
      },
    );

    Hive.init(dir.path);
    await recoverInterruptedRestore(dir.path);
    await Hive.close();

    final state = await readState(dir);
    expect(state.user, originalUser);
    expect(state.settings, originalSettings);
  });

  test('a tampered original copy makes recovery complete instead', () async {
    final dir = await freshDir('app');
    final userOriginal = await boxBytes('user', originalUser);
    final userStaged = await boxBytes('user', restoredUser);
    final settingsOriginal = await boxBytes('settings', originalSettings);
    final settingsStaged = await boxBytes('settings', backupSettings);
    final tampered = Uint8List.fromList(userOriginal)..[10] ^= 0xff;
    await putFile(dir, 'user.hive.restore.tmp', userStaged);
    await putFile(dir, 'user.hive.restore.bak', tampered);
    await putFile(dir, 'settings.hive', settingsOriginal);
    await putFile(dir, 'settings.hive.restore.tmp', settingsStaged);
    await writeJournal(
      dir,
      boxes: {
        'user': (userOriginal, userStaged),
        'settings': (settingsOriginal, settingsStaged),
      },
    );

    Hive.init(dir.path);
    await recoverInterruptedRestore(dir.path);
    await Hive.close();

    final state = await readState(dir);
    expect(state.user, restoredUser);
    expect(state.settings, restoredSettings);
    expect(state.marker, isTrue);
  });

  test('a zero-byte placeholder beside a journal still rolls back', () async {
    final dir = await freshDir('app');
    final userOriginal = await boxBytes('user', originalUser);
    final userStaged = await boxBytes('user', restoredUser);
    final settingsOriginal = await boxBytes('settings', originalSettings);
    final settingsStaged = await boxBytes('settings', backupSettings);
    // A startup that opened the missing user box left a zero-byte file and
    // the settings box already swapped.
    await putFile(dir, 'user.hive', Uint8List(0));
    await putFile(dir, 'user.hive.restore.tmp', userStaged);
    await putFile(dir, 'user.hive.restore.bak', userOriginal);
    await putFile(dir, 'settings.hive', settingsStaged);
    await putFile(dir, 'settings.hive.restore.bak', settingsOriginal);
    await writeJournal(
      dir,
      boxes: {
        'user': (userOriginal, userStaged),
        'settings': (settingsOriginal, settingsStaged),
      },
    );

    Hive.init(dir.path);
    await recoverInterruptedRestore(dir.path);
    await Hive.close();

    final state = await readState(dir);
    expect(state.user, originalUser);
    expect(state.settings, originalSettings);
  });

  test('completing without recorded device settings is refused', () async {
    final dir = await freshDir('app');
    final userOriginal = await boxBytes('user', originalUser);
    final userStaged = await boxBytes('user', restoredUser);
    final settingsOriginal = await boxBytes('settings', originalSettings);
    final settingsStaged = await boxBytes('settings', backupSettings);
    await putFile(dir, 'user.hive', userStaged);
    await putFile(dir, 'settings.hive', settingsOriginal);
    await putFile(dir, 'settings.hive.restore.tmp', settingsStaged);
    await writeJournal(
      dir,
      boxes: {
        'user': (userOriginal, userStaged),
        'settings': (settingsOriginal, settingsStaged),
      },
      deviceSettings: null,
    );
    final before = comparable(await snapshotDir(dir));

    Hive.init(dir.path);
    await expectLater(recoverInterruptedRestore(dir.path), throwsStateError);
    await Hive.close();
    expect(comparable(await snapshotDir(dir)), before);
  });

  test(
    'completing reapplies device settings over a partial third state',
    () async {
      final dir = await freshDir('app');
      final userOriginal = await boxBytes('user', originalUser);
      final userStaged = await boxBytes('user', restoredUser);
      final settingsOriginal = await boxBytes('settings', originalSettings);
      final settingsStaged = await boxBytes('settings', backupSettings);
      // User original is gone, so recovery must complete; settings is
      // the backup with only one device value reapplied, as a crash
      // halfway through reapplying leaves it.
      await putFile(dir, 'user.hive', userStaged);
      await putFile(
        dir,
        'settings.hive',
        await boxBytes('settings', {
          ...backupSettings,
          'localSyncEnabled': true,
        }),
      );
      await putFile(dir, 'settings.hive.restore.bak', settingsOriginal);
      await writeJournal(
        dir,
        boxes: {
          'user': (userOriginal, userStaged),
          'settings': (settingsOriginal, settingsStaged),
        },
      );

      Hive.init(dir.path);
      await recoverInterruptedRestore(dir.path);
      await Hive.close();

      final state = await readState(dir);
      expect(state.user, restoredUser);
      expect(state.settings, restoredSettings);
      await expectNoRestoreFiles(dir);
    },
  );

  test(
    'an empty settings placeholder is not a reapplied third state',
    () async {
      final dir = await freshDir('app');
      final userOriginal = await boxBytes('user', originalUser);
      final userStaged = await boxBytes('user', restoredUser);
      final settingsOriginal = await boxBytes('settings', originalSettings);
      final settingsStaged = await boxBytes('settings', backupSettings);
      await putFile(dir, 'user.hive', userStaged);
      await putFile(dir, 'settings.hive', Uint8List(0));
      await putFile(dir, 'settings.hive.restore.bak', settingsOriginal);
      await writeJournal(
        dir,
        boxes: {
          'user': (userOriginal, userStaged),
          'settings': (settingsOriginal, settingsStaged),
        },
      );
      final before = comparable(await snapshotDir(dir));

      Hive.init(dir.path);
      await expectLater(recoverInterruptedRestore(dir.path), throwsStateError);
      await Hive.close();
      expect(comparable(await snapshotDir(dir)), before);
    },
  );

  test(
    'a third-state settings file without recorded values is refused',
    () async {
      final dir = await freshDir('app');
      final userOriginal = await boxBytes('user', originalUser);
      final userStaged = await boxBytes('user', restoredUser);
      final settingsOriginal = await boxBytes('settings', originalSettings);
      final settingsStaged = await boxBytes('settings', backupSettings);
      await putFile(dir, 'user.hive', userStaged);
      await putFile(
        dir,
        'settings.hive',
        await boxBytes('settings', {
          ...backupSettings,
          'localSyncEnabled': true,
        }),
      );
      await putFile(dir, 'settings.hive.restore.bak', settingsOriginal);
      await writeJournal(
        dir,
        boxes: {
          'user': (userOriginal, userStaged),
          'settings': (settingsOriginal, settingsStaged),
        },
        deviceSettings: null,
      );
      final before = comparable(await snapshotDir(dir));

      Hive.init(dir.path);
      await expectLater(recoverInterruptedRestore(dir.path), throwsStateError);
      await Hive.close();
      expect(comparable(await snapshotDir(dir)), before);
    },
  );

  test('single-box journals settle that box alone', () async {
    final userOriginal = await boxBytes('user', originalUser);
    final userStaged = await boxBytes('user', restoredUser);
    final settingsOriginal = await boxBytes('settings', originalSettings);
    final settingsStaged = await boxBytes('settings', backupSettings);

    final rollbackDir = await freshDir('app');
    await putFile(rollbackDir, 'user.hive', userStaged);
    await putFile(rollbackDir, 'user.hive.restore.bak', userOriginal);
    await putFile(rollbackDir, 'settings.hive', settingsOriginal);
    await writeJournal(
      rollbackDir,
      boxes: {'user': (userOriginal, userStaged)},
    );
    Hive.init(rollbackDir.path);
    await recoverInterruptedRestore(rollbackDir.path);
    await Hive.close();
    var state = await readState(rollbackDir);
    expect(state.user, originalUser);
    expect(state.settings, originalSettings);

    final forwardDir = await freshDir('app');
    await putFile(forwardDir, 'user.hive', userOriginal);
    await putFile(forwardDir, 'settings.hive.restore.tmp', settingsStaged);
    await writeJournal(
      forwardDir,
      boxes: {'settings': (settingsOriginal, settingsStaged)},
    );
    Hive.init(forwardDir.path);
    await recoverInterruptedRestore(forwardDir.path);
    await Hive.close();
    state = await readState(forwardDir);
    expect(state.user, originalUser);
    expect(state.settings, restoredSettings);
    expect(state.marker, isTrue);
  });

  test(
    'crashing during rollback or completion still settles consistently',
    () async {
      final userOriginal = await boxBytes('user', originalUser);
      final userStaged = await boxBytes('user', restoredUser);
      final settingsOriginal = await boxBytes('settings', originalSettings);
      final settingsStaged = await boxBytes('settings', backupSettings);

      Future<void> replayRecoverySnapshots(
        Directory dir, {
        required Map expectedUser,
        required Map expectedSettings,
      }) async {
        final snapshots = <String, Map<String, Uint8List>>{};
        restoreFault = (stage) async {
          snapshots[stage] = await snapshotDir(dir);
        };
        Hive.init(dir.path);
        await recoverInterruptedRestore(dir.path);
        await Hive.close();
        restoreFault = null;
        expect(snapshots, isNotEmpty);
        for (final entry in snapshots.entries) {
          final replayDir = await writeSnapshot(entry.value);
          Hive.init(replayDir.path);
          await recoverInterruptedRestore(replayDir.path);
          await Hive.close();
          final state = await readState(replayDir);
          expect(state.user, expectedUser, reason: 'crash at ${entry.key}');
          expect(
            state.settings,
            expectedSettings,
            reason: 'crash at ${entry.key}',
          );
          await expectNoRestoreFiles(replayDir);
        }
      }

      final rollbackDir = await freshDir('app');
      await putFile(rollbackDir, 'user.hive', userStaged);
      await putFile(rollbackDir, 'user.hive.restore.bak', userOriginal);
      await putFile(rollbackDir, 'settings.hive.restore.tmp', settingsStaged);
      await putFile(rollbackDir, 'settings.hive.restore.bak', settingsOriginal);
      await writeJournal(
        rollbackDir,
        boxes: {
          'user': (userOriginal, userStaged),
          'settings': (settingsOriginal, settingsStaged),
        },
      );
      await replayRecoverySnapshots(
        rollbackDir,
        expectedUser: originalUser,
        expectedSettings: originalSettings,
      );

      final forwardDir = await freshDir('app');
      await putFile(forwardDir, 'user.hive', userStaged);
      await putFile(forwardDir, 'settings.hive', settingsOriginal);
      await putFile(forwardDir, 'settings.hive.restore.tmp', settingsStaged);
      await putFile(forwardDir, 'settings.hive.restore.bak', settingsOriginal);
      await writeJournal(
        forwardDir,
        boxes: {
          'user': (userOriginal, userStaged),
          'settings': (settingsOriginal, settingsStaged),
        },
      );
      await replayRecoverySnapshots(
        forwardDir,
        expectedUser: restoredUser,
        expectedSettings: restoredSettings,
      );
    },
  );

  group('states left by builds without a journal', () {
    test('an empty staged settings file is installed, not skipped', () async {
      final dir = await freshDir('app');
      await putFile(dir, 'user.hive', await boxBytes('user', originalUser));
      await putFile(dir, 'settings.hive.restore.tmp', Uint8List(0));
      await putFile(
        dir,
        'settings.hive.restore.bak',
        await boxBytes('settings', originalSettings),
      );

      Hive.init(dir.path);
      await recoverInterruptedRestore(dir.path);
      await Hive.close();

      final state = await readState(dir);
      expect(state.settings, isEmpty);
      await expectNoRestoreFiles(dir);
    });

    test(
      'a zero-byte settings file with only its original beside it stays',
      () async {
        final dir = await freshDir('app');
        await putFile(dir, 'user.hive', await boxBytes('user', originalUser));
        await putFile(dir, 'settings.hive', Uint8List(0));
        await putFile(
          dir,
          'settings.hive.restore.bak',
          await boxBytes('settings', originalSettings),
        );

        Hive.init(dir.path);
        await recoverInterruptedRestore(dir.path);
        await Hive.close();

        final state = await readState(dir);
        expect(state.settings, isEmpty);
        await expectNoRestoreFiles(dir);
      },
    );

    test('a zero-byte user file recovers its original beside it', () async {
      final dir = await freshDir('app');
      await putFile(dir, 'user.hive', Uint8List(0));
      await putFile(
        dir,
        'user.hive.restore.bak',
        await boxBytes('user', originalUser),
      );
      await putFile(
        dir,
        'settings.hive',
        await boxBytes('settings', originalSettings),
      );

      Hive.init(dir.path);
      await recoverInterruptedRestore(dir.path);
      await Hive.close();

      final state = await readState(dir);
      expect(state.user, originalUser);
      expect(state.settings, originalSettings);
      await expectNoRestoreFiles(dir);
    });

    test(
      'a zero-byte user file with an invalid original blocks and keeps it',
      () async {
        final dir = await freshDir('app');
        await putFile(dir, 'user.hive', Uint8List(0));
        await putFile(dir, 'user.hive.restore.bak', Uint8List.fromList([1, 2]));
        await putFile(
          dir,
          'settings.hive',
          await boxBytes('settings', originalSettings),
        );
        final before = comparable(await snapshotDir(dir));

        Hive.init(dir.path);
        await expectLater(
          recoverInterruptedRestore(dir.path),
          throwsStateError,
        );
        await Hive.close();
        expect(comparable(await snapshotDir(dir)), before);
      },
    );

    test('a staged copy beside an empty live file without its original '
        'is a leftover, not an install', () async {
      // Staging deletes the original copy before writing the staged
      // one, so an empty live file with only a staged copy beside it
      // was never swapped: the empty file is the original. Installing
      // the copy would mix the pair, and a copy cut off mid-write
      // must not block startup either.
      for (final boxName in ['user', 'settings']) {
        for (final cutOff in [false, true]) {
          final dir = await freshDir('app');
          final other = boxName == 'user' ? 'settings' : 'user';
          await putFile(
            dir,
            '$other.hive',
            await boxBytes(
              other,
              other == 'user' ? originalUser : originalSettings,
            ),
          );
          await putFile(dir, '$boxName.hive', Uint8List(0));
          final staged = await boxBytes(
            boxName,
            boxName == 'user' ? restoredUser : backupSettings,
          );
          await putFile(
            dir,
            '$boxName.hive.restore.tmp',
            cutOff
                ? Uint8List.sublistView(staged, 0, staged.length - 2)
                : staged,
          );

          Hive.init(dir.path);
          await recoverInterruptedRestore(dir.path);
          await Hive.close();

          final state = await readState(dir);
          expect(
            boxName == 'user' ? state.user : state.settings,
            isEmpty,
            reason: '$boxName cutOff=$cutOff',
          );
          await expectNoRestoreFiles(dir);
        }
      }
    });

    test('leftover copies beside whole live files are removed', () async {
      final dir = await freshDir('app');
      await putFile(dir, 'user.hive', await boxBytes('user', originalUser));
      await putFile(
        dir,
        'settings.hive',
        await boxBytes('settings', originalSettings),
      );
      await putFile(
        dir,
        'user.hive.restore.tmp',
        await boxBytes('user', restoredUser),
      );
      await putFile(
        dir,
        'settings.hive.restore.bak',
        await boxBytes('settings', backupSettings),
      );
      await File('${dir.path}/backup-restore.journal.tmp')
          .writeAsString('partial', flush: true);

      Hive.init(dir.path);
      await recoverInterruptedRestore(dir.path);
      // A second launch finds nothing to mistake for an active restore.
      await recoverInterruptedRestore(dir.path);
      await Hive.close();

      final state = await readState(dir);
      expect(state.user, originalUser);
      expect(state.settings, originalSettings);
      await expectNoRestoreFiles(dir);
    });

    test(
      'a missing box falls back to its original when staged is cut off',
      () async {
        final dir = await freshDir('app');
        final staged = await boxBytes('user', restoredUser);
        await putFile(
          dir,
          'user.hive.restore.tmp',
          Uint8List.sublistView(staged, 0, staged.length - 2),
        );
        await putFile(
          dir,
          'user.hive.restore.bak',
          await boxBytes('user', originalUser),
        );
        await putFile(
          dir,
          'settings.hive',
          await boxBytes('settings', originalSettings),
        );

        Hive.init(dir.path);
        await recoverInterruptedRestore(dir.path);
        await Hive.close();

        final state = await readState(dir);
        expect(state.user, originalUser);
        await expectNoRestoreFiles(dir);
      },
    );

    test(
      'invalid copies beside a missing box block and are preserved',
      () async {
        final dir = await freshDir('app');
        await putFile(
          dir,
          'user.hive.restore.tmp',
          Uint8List.fromList([1, 2, 3, 4, 5]),
        );
        await putFile(
          dir,
          'user.hive.restore.bak',
          Uint8List.fromList([6, 7, 8]),
        );
        await putFile(
          dir,
          'settings.hive',
          await boxBytes('settings', originalSettings),
        );
        final before = comparable(await snapshotDir(dir));

        Hive.init(dir.path);
        await expectLater(
          recoverInterruptedRestore(dir.path),
          throwsStateError,
        );
        await Hive.close();
        expect(comparable(await snapshotDir(dir)), before);
        expect(await File('${dir.path}/user.hive').exists(), isFalse);

        // The next launch retries and succeeds once a valid copy is there.
        await putFile(
          dir,
          'user.hive.restore.bak',
          await boxBytes('user', originalUser),
        );
        Hive.init(dir.path);
        await recoverInterruptedRestore(dir.path);
        await Hive.close();
        final state = await readState(dir);
        expect(state.user, originalUser);
      },
    );

    test('a damaged live file keeps its rescue copies and blocks', () async {
      final dir = await freshDir('app');
      await putFile(dir, 'user.hive', Uint8List.fromList([1, 2, 3, 4, 5]));
      await putFile(
        dir,
        'user.hive.restore.bak',
        await boxBytes('user', originalUser),
      );
      await putFile(
        dir,
        'settings.hive',
        await boxBytes('settings', originalSettings),
      );
      final before = comparable(await snapshotDir(dir));

      Hive.init(dir.path);
      await expectLater(recoverInterruptedRestore(dir.path), throwsStateError);
      await Hive.close();
      expect(comparable(await snapshotDir(dir)), before);
    });

    test('no files at all is a fresh start, not an error', () async {
      final dir = await freshDir('app');
      Hive.init(dir.path);
      await recoverInterruptedRestore(dir.path);
      await Hive.close();
      expect(await dir.list().toList(), isEmpty);
    });
  });
}
