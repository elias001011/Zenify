/*
 *     Copyright (C) 2026 Valeri Gokadze
 *
 *     Musify is free software: you can redistribute it and/or modify
 *     it under the terms of the GNU General Public License as published by
 *     the Free Software Foundation, either version 3 of the License, or
 *     (at your option) any later version.
 *
 *     Musify is distributed in the hope that it will be useful,
 *     but WITHOUT ANY WARRANTY; without even the implied warranty of
 *     MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 *     GNU General Public License for more details.
 *
 *     You should have received a copy of the GNU General Public License
 *     along with this program.  If not, see <https://www.gnu.org/licenses/>.
 *
 *
 *     For more information about Musify, including how to contribute,
 *     please visit: https://github.com/gokadzev/Musify
 */

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:file_picker/file_picker.dart';
import 'package:hive_ce/hive_ce.dart';
// Hive 2.x exposes neither a strict backup parser nor a public registry factory.
// Parsing in memory avoids its recovery/truncation and failed-open cleanup.
// ignore: implementation_imports
import 'package:hive_ce/src/binary/binary_reader_impl.dart';
// ignore: implementation_imports
import 'package:hive_ce/src/hive_impl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/main.dart' show logger;
import 'package:musify/services/library_merge_service.dart';
import 'package:musify/services/local_sync/restore_guard.dart';

// Cache durations for different types of data
const Duration songCacheDuration = Duration(hours: 1, minutes: 30);
const Duration playlistCacheDuration = Duration(hours: 5);
const Duration searchCacheDuration = Duration(days: 4);
const Duration defaultCacheDuration = Duration(days: 7);

// In-memory cache for frequently accessed items
final _memoryCache = <String, _CacheEntry>{};

class _CacheEntry {
  _CacheEntry(this.data, this.timestamp);
  final dynamic data;
  final DateTime timestamp;

  bool isValid(Duration cacheDuration) {
    return DateTime.now().difference(timestamp) < cacheDuration;
  }
}

DateTime? _parseCacheDate(dynamic value) {
  if (value is DateTime) return value;
  if (value is String) return DateTime.tryParse(value);
  return null;
}

// Maximum number of entries allowed in the memory cache
const int _maxMemoryCacheSize = 500;
const int _memoryCacheTrimSize = 100;

void _setMemoryCacheEntry(String key, _CacheEntry entry) {
  _memoryCache
    ..remove(key)
    ..[key] = entry;
  _trimMemoryCacheIfNeeded();
}

void _touchMemoryCacheEntry(String key) {
  final entry = _memoryCache.remove(key);
  if (entry != null) {
    _memoryCache[key] = entry;
  }
}

void _trimMemoryCacheIfNeeded() {
  if (_memoryCache.length > _maxMemoryCacheSize) {
    final keysToRemove = _memoryCache.keys.take(_memoryCacheTrimSize).toList();
    for (final key in keysToRemove) {
      _memoryCache.remove(key);
    }
  }
}

Future<void> addOrUpdateData<T>(String category, String key, T value) async {
  final _box = await _openBox(category);
  await _box.put(key, value);

  if (category == 'cache') {
    await _box.put('${key}_date', DateTime.now());

    // Update memory cache too
    final cacheKey = '${category}_$key';
    _setMemoryCacheEntry(cacheKey, _CacheEntry(value, DateTime.now()));
  }
}

Future<dynamic> getData(
  String category,
  String key, {
  dynamic defaultValue,
  Duration? cachingDuration,
}) async {
  // Set appropriate cache duration based on key
  cachingDuration ??= _getCacheDurationForKey(key);

  // Check memory cache first
  final cacheKey = '${category}_$key';
  final memCacheEntry = _memoryCache[cacheKey];
  if (memCacheEntry != null && memCacheEntry.isValid(cachingDuration)) {
    _touchMemoryCacheEntry(cacheKey);
    return memCacheEntry.data;
  }
  _trimMemoryCacheIfNeeded();

  final _box = await _openBox(category);
  if (category == 'cache') {
    final cacheIsValid = isCacheValid(_box, key, cachingDuration);
    if (!cacheIsValid) {
      await deleteData(category, key);
      await deleteData(category, '${key}_date');
      return defaultValue;
    }
  }

  final data = await _box.get(key, defaultValue: defaultValue);

  // Store in memory cache for faster access next time
  if (data != null && category == 'cache') {
    final timestamp =
        _parseCacheDate(await _box.get('${key}_date')) ?? DateTime.now();
    _setMemoryCacheEntry(cacheKey, _CacheEntry(data, timestamp));
  }

  return data;
}

Future<void> deleteData(String category, String key) async {
  _memoryCache
    ..remove('${category}_$key')
    ..remove('${category}_${key}_date');

  final _box = await _openBox(category);
  await _box.delete(key);
}

Future<bool> clearCache() async {
  try {
    // Clear memory cache
    _memoryCache.clear();

    final cacheBox = await _openBox('cache');
    await cacheBox.clear();
    return true;
  } catch (e, stackTrace) {
    logger.log('Failed to clear cache', error: e, stackTrace: stackTrace);
    return false;
  }
}

// Clean up old cache entries to prevent excessive storage usage
Future<void> cleanupOldCacheEntries() async {
  try {
    final cacheBox = await _openBox('cache');
    final now = DateTime.now();

    // Get all keys except the ones with _date suffix. The Moods date their
    // own entries and keep some of them past any age, so they are left alone.
    final keys = cacheBox.keys
        .where(
          (k) =>
              !k.toString().endsWith('_date') &&
              !k.toString().startsWith('moods:'),
        )
        .toList();

    for (final key in keys) {
      final dateKey = '${key}_date';
      final date = cacheBox.get(dateKey);
      final cacheKey = 'cache_$key';

      if (_parseCacheDate(date) == null) {
        await cacheBox.delete(key);
        await cacheBox.delete(dateKey);
        _memoryCache.remove(cacheKey);
        continue;
      }

      final age = now.difference(_parseCacheDate(date)!);
      // Very old cache entries (older than 30 days) should be removed
      if (age > const Duration(days: 30)) {
        await cacheBox.delete(key);
        await cacheBox.delete(dateKey);
        _memoryCache.remove(cacheKey);
      }
    }
  } catch (e, stackTrace) {
    logger.log(
      'Error cleaning up old cache entries',
      error: e,
      stackTrace: stackTrace,
    );
  }
}

// Check if the cache is still valid based on the caching duration
bool isCacheValid(Box box, String key, Duration cachingDuration) {
  final date = _parseCacheDate(box.get('${key}_date'));
  if (date == null) {
    return false;
  }
  final age = DateTime.now().difference(date);
  return age < cachingDuration;
}

Duration _getCacheDurationForKey(String key) {
  if (key.startsWith('song_') || key.contains('manifest_')) {
    return songCacheDuration;
  } else if (key.startsWith('playlist_') || key.contains('playlistSongs')) {
    return playlistCacheDuration;
  } else if (key.startsWith('search_')) {
    return searchCacheDuration;
  }
  return defaultCacheDuration;
}

Future<Box> _openBox(String category) async {
  if (Hive.isBoxOpen(category)) {
    return Hive.box(category);
  } else {
    return Hive.openBox(category);
  }
}

Future<({String message, bool success})> backupData(
  BuildContext context,
) async {
  final boxNames = ['user', 'settings'];

  try {
    for (final boxName in boxNames) {
      final box = await _openBox(boxName);

      if (box.path == null) {
        logger.log('Box path is null for $boxName');
        continue;
      }

      // Compact the box before copying
      try {
        await box.compact();
      } catch (e, stackTrace) {
        logger.log(
          'Failed to compact box $boxName',
          error: e,
          stackTrace: stackTrace,
        );
      }

      final sourceFile = File(box.path!);
      if (await sourceFile.exists()) {
        final bytes = await sourceFile.readAsBytes();
        final savedPath = await FilePicker.saveFile(
          fileName: '$boxName.hive',
          bytes: Uint8List.fromList(bytes),
        );
        if (savedPath == null) {
          return (message: '${context.l10n!.chooseBackupDir}!', success: false);
        }
      } else {
        throw StateError('Source file does not exist for $boxName');
      }
    }

    return (message: '${context.l10n!.backedupSuccess}!', success: true);
  } catch (e, stackTrace) {
    logger.log('Backup error', error: e, stackTrace: stackTrace);
    return (message: '${context.l10n!.backupError}: $e', success: false);
  }
}

/// Settings that belong to this device, not to the library: a backup from
/// Musify (which has none of them) or from another device keeps them as they
/// are here.
const _deviceSettings = [
  'offlineMode',
  'localSyncEnabled',
  'remoteControlEnabled',
  'localSyncAutomatic',
  'localSyncCategories',
  'localSyncLastSyncedAt',
  'customTitleBar',
  'startMaximized',
  'interfaceScale',
  'showLocalFiles',
  'globalSearchOnEnter',
  'compactDesktopPlayer',
  'keyboardShortcuts',
  'floatingEffect',
  'waveReading',
  'equalizerEnabled',
  'equalizerBandGains',
  'showPlayerVisualizer',
  'useSystemColor',
  'volume',
];

const _libraryBoxes = ['user', 'settings'];

/// Whether [name] is a backup file of [boxName]: its own name, a numbered
/// copy of it, or the "user (1).hive" an Android file manager gives a second
/// copy saved to the same folder.
bool _isBackupOf(String boxName, String name) =>
    name == '$boxName.hive' ||
    name.startsWith('${boxName}_') ||
    RegExp('^$boxName \\(\\d+\\)\\.hive\$').hasMatch(name);

/// The backup file name each box was picked with: either box can be
/// restored alone.
Map<String, String> matchBackupFiles(Iterable<String> names) => {
  for (final boxName in _libraryBoxes)
    if (names.where((name) => _isBackupOf(boxName, name)).firstOrNull
        case final name?)
      boxName: name,
};

/// Journal of a replace-restore in flight, next to the box files.
///
/// The staged `.restore.tmp` files are written and flushed first, then this
/// journal is renamed into place, and only then are the live files swapped
/// (each live file is renamed to `.restore.bak` and kept). Deleting the
/// journal is the commit point, after both boxes are installed and the
/// device settings above have been put back. A crash anywhere before that
/// leaves the journal behind, and startup either rolls both boxes back to
/// the exact original files or, if an original copy is gone, completes the
/// restore for both boxes. The hashes tell the copies apart, so a leftover
/// temporary file is never mistaken for an active restore.
const _restoreJournalName = 'backup-restore.journal';

/// The restore journal's file name, for code that must not move box
/// files while a restore is still journalled (desktop data migration).
const restoreJournalName = _restoreJournalName;

@visibleForTesting
Future<void> Function(String stage)? restoreFault;

enum BackupRestoreMode { replace, merge }

class _JournalBox {
  const _JournalBox(this.originalHash, this.stagedHash);
  final String originalHash;
  final String stagedHash;
}

class _RestoreJournal {
  const _RestoreJournal({
    required this.markerWasPending,
    required this.boxes,
    required this.deviceSettings,
    this.settingsContentHash,
  });

  /// Whether the sync restore marker was already pending before this
  /// restore, in which case only its own reconciliation may clear it.
  final bool markerWasPending;
  final Map<String, _JournalBox> boxes;

  /// The device settings to put back after installing the backup, or null
  /// when they could not be recorded in the journal. Rolling back does not
  /// need them; completing a restore whose original copy is gone does.
  final Map<String, dynamic>? deviceSettings;

  /// Hash of the staged settings content without the device settings, or
  /// null when it could not be recorded. Once the device settings are put
  /// back the installed file matches neither recorded file hash, so this
  /// is what proves it is the staged settings and not, say, the original
  /// settings beside a restored user box.
  final String? settingsContentHash;
}

Future<({String message, bool success})> restoreData(
  BuildContext context, {
  BackupRestoreMode mode = BackupRestoreMode.replace,
  void Function(bool changed)? onStorageChanged,
}) async {
  final result = await FilePicker.pickFiles(
    type: FileType.custom,
    allowedExtensions: ['hive'],
  );

  if (result.isEmpty) {
    return (message: '${context.l10n!.chooseBackupFiles}!', success: false);
  }

  final matched = matchBackupFiles(result.map((file) => file.name));
  if (matched.isEmpty) {
    return (
      message:
          '${context.l10n!.chooseBackupFiles} '
          '(${_libraryBoxes.map((name) => '$name.hive').join(', ')})!',
      success: false,
    );
  }
  // Merge reads only the library; settings stay this device's own.
  final boxNames = [
    for (final name in matched.keys)
      if (mode == BackupRestoreMode.replace || name == 'user') name,
  ];
  if (boxNames.isEmpty) {
    return (
      message: '${context.l10n!.chooseBackupFiles} (user.hive)!',
      success: false,
    );
  }
  final selectedFiles = {
    for (final boxName in boxNames)
      boxName: result.firstWhere((file) => file.name == matched[boxName]),
  };

  if (mode == BackupRestoreMode.merge) {
    try {
      final bytes = await _readPickedFile(selectedFiles['user']!);
      final backup = await _decodeHiveBackup('user', bytes);
      await LibraryMergeService.mergeBackup(backup);
      return (message: context.l10n!.backupMergedSuccess, success: true);
    } catch (e, stackTrace) {
      logger.log('Backup merge error', error: e, stackTrace: stackTrace);
      return (message: '${context.l10n!.restoreError}: $e', success: false);
    }
  }

  final boxPaths = <String, String>{};
  for (final boxName in boxNames) {
    final box = Hive.isBoxOpen(boxName)
        ? Hive.box(boxName)
        : await _openBox(boxName);
    final path = box.path;
    if (path == null) {
      return (message: context.l10n!.restoreError, success: false);
    }
    boxPaths[boxName] = path;
  }

  final backupBytes = <String, Uint8List>{};
  final originalBytes = <String, Uint8List>{};
  for (final boxName in boxNames) {
    final bytes = await _readPickedFile(selectedFiles[boxName]!);
    backupBytes[boxName] = bytes;
    originalBytes[boxName] = Uint8List.fromList(
      await File(boxPaths[boxName]!).readAsBytes(),
    );
  }

  final restoredBoxes = <String>[];
  var replacementStarted = false;
  var restoreMarkerWasPending = false;
  var staged = false;
  var journalWritten = false;
  var committed = false;
  var deviceSettingsApplied = false;
  var recoveryPending = false;
  String? restoreDir;
  _RestoreJournal? journal;
  // The settings content a completed restore must hold: the backup's own
  // entries with this device's settings put back over them.
  Map<String, dynamic>? expectedSettings;
  Map<String, dynamic>? expectedSettingsContent;
  final settings = Hive.box('settings');
  final deviceSettings = {
    for (final key in _deviceSettings)
      if (settings.containsKey(key)) key: settings.get(key),
  };
  try {
    // Validate before closing live boxes; recovery must never turn a corrupt
    // backup into an apparently valid empty library.
    for (final boxName in boxNames) {
      if (boxName == 'user' && backupBytes[boxName]!.isEmpty) {
        throw const FormatException('Empty backup: user');
      }
      if (boxName == 'settings') {
        expectedSettingsContent = _withoutDeviceSettings(
          await _decodeHiveBackup(boxName, backupBytes[boxName]!),
        );
        expectedSettings = {...expectedSettingsContent, ...deviceSettings};
      } else {
        await validateHiveBackup(boxName, backupBytes[boxName]!);
      }
    }
    for (final boxName in boxNames) {
      if (Hive.isBoxOpen(boxName)) {
        await Hive.box(boxName).flush();
        originalBytes[boxName] = Uint8List.fromList(
          await File(boxPaths[boxName]!).readAsBytes(),
        );
        await Hive.box(boxName).close();
      }
    }

    restoreDir = File(boxPaths[boxNames.first]!).parent.path;
    if (await File('$restoreDir/$_restoreJournalName').exists()) {
      // A previous restore never finished and startup recovery could not
      // settle it either; starting another one would mix the two.
      throw StateError(
        'A previous backup restore has not finished; restart the app so '
        'startup recovery can settle it before restoring again.',
      );
    }

    // Stage both restored files before touching either live file, so a
    // crash can never leave one box restored and the other without its
    // staged copy beside it. A `.restore.bak` still here is a leftover
    // of a committed restore (an uncommitted one keeps the journal,
    // checked above). It must be gone before the journal is written:
    // if it cannot be deleted, aborting now leaves the live files
    // untouched, while pressing on would fail the swap rename onto it
    // mid-restore.
    for (final boxName in boxNames) {
      final targetPath = boxPaths[boxName]!;
      await _deleteStaleRestoreBackup(File('$targetPath.restore.bak'));
      await File('$targetPath.restore.tmp')
          .writeAsBytes(backupBytes[boxName]!, flush: true);
      staged = true;
      await restoreFault?.call('staged:$boxName');
    }

    restoreMarkerWasPending = await storageRestoreWasPending();
    journal = _RestoreJournal(
      markerWasPending: restoreMarkerWasPending,
      boxes: {
        for (final boxName in boxNames)
          boxName: _JournalBox(
            _hashBytes(originalBytes[boxName]!),
            _hashBytes(backupBytes[boxName]!),
          ),
      },
      deviceSettings: _jsonSnapshot(deviceSettings),
      settingsContentHash: expectedSettingsContent == null
          ? null
          : _settingsContentHash(expectedSettingsContent),
    );
    await _writeRestoreJournal(restoreDir, journal);
    journalWritten = true;
    await restoreFault?.call('journal');

    // Persistent before the first swap: a crash after this point leaves the
    // marker for startup to reconcile, instead of a restored library being
    // synced against the old baseline as deletions. If writing it fails,
    // the restore aborts here and rolls back, before anything was replaced.
    await markStorageRestorePending();
    await restoreFault?.call('marker');

    for (final boxName in boxNames) {
      replacementStarted = true;
      onStorageChanged?.call(true);
      await _swapStagedBox(boxPaths[boxName]!, boxName);
      restoredBoxes.add(boxName);
      await restoreFault?.call('restored:$boxName');
      logger.log('Restored $boxName');
    }

    // Put this device's settings back before committing, so a crash
    // here still rolls back to the original settings instead of leaving
    // the other device's preferences in place.
    if (boxNames.contains('settings')) {
      await _applyDeviceSettings(deviceSettings, closeAfter: false);
      deviceSettingsApplied = true;
      await restoreFault?.call('deviceSettingsApplied');
      // Prove the installed settings are the backup's content with this
      // device's values over it before committing; anything else rolls
      // back while the journal can still settle the pair.
      final liveSettings = await _liveSettingsContent(
        File(boxPaths['settings']!),
      );
      if (liveSettings == null ||
          !_deepValueEquals(liveSettings, expectedSettings)) {
        throw StateError('Restored settings do not match the backup');
      }
    }

    // Deleting the journal commits the restore, so everything the commit
    // depends on is final and proven above. The `.restore.bak` originals
    // are removed afterwards; a crash in between leaves them as orphans
    // next to the restored files, which startup cleans up.
    await restoreFault?.call('journalRemoval');
    await File('$restoreDir/$_restoreJournalName').delete();
    committed = true;
    await restoreFault?.call('committed');
    for (final boxName in boxNames) {
      await _deleteQuietly(File('${boxPaths[boxName]}.restore.bak'));
    }
    await restoreFault?.call('cleaned');

    // The marker stays until the caller resumes sync and forgets the
    // baseline; a crash before that is reconciled at startup.
    return (message: '${context.l10n!.restoredSuccess}!', success: true);
  } catch (e, stackTrace) {
    logger.log('Restore error', error: e, stackTrace: stackTrace);
    if (journalWritten && !committed && journal != null && restoreDir != null) {
      try {
        // The settings box may be open with the restored values in memory;
        // rolling the files back under it would leave the app reading and
        // later writing the restored settings over the original file.
        for (final boxName in boxNames) {
          if (Hive.isBoxOpen(boxName)) await Hive.box(boxName).close();
        }
        await _rollbackRestore(restoreDir, journal);
        // The original pair is proven back in place, device settings
        // included; the finally block must not write them again.
        deviceSettingsApplied = true;
      } catch (rollbackError, rollbackStackTrace) {
        logger.log(
          'Failed to roll back the restore',
          error: rollbackError,
          stackTrace: rollbackStackTrace,
        );
        // The journal only goes when the live files provably form one
        // coherent pair: every box back on its original file by hash, or
        // every box on its staged file, with the settings content proven
        // to be the backup's own entries. A whole settings file proves
        // nothing on its own: the original settings beside a restored
        // user box are whole too, and accepting that mixed pair would
        // delete the journal that could still settle it. The device
        // settings and the sync marker are final before the journal is
        // removed, never in the finally block after it. Anything that
        // cannot be proven keeps the journal and the boxes stay closed,
        // so startup recovery settles the pair before anything writes
        // over it.
        try {
          var allOriginal = true;
          var allStaged = true;
          for (final entry in journal.boxes.entries) {
            final liveFile = File(boxPaths[entry.key]!);
            final liveHash = await _fileHash(liveFile);
            allOriginal &= liveHash == entry.value.originalHash;
            var staged = liveHash == entry.value.stagedHash;
            if (!staged && entry.key == 'settings') {
              final liveSettings = await _liveSettingsContent(liveFile);
              staged =
                  liveSettings != null &&
                  _deepValueEquals(
                    _withoutDeviceSettings(liveSettings),
                    expectedSettingsContent,
                  );
            }
            allStaged &= staged;
          }
          if (allOriginal) {
            if (!journal.markerWasPending) {
              try {
                await clearStorageRestorePending();
              } catch (e, stackTrace) {
                logger.log(
                  'Failed to clear the restore marker after rollback',
                  error: e,
                  stackTrace: stackTrace,
                );
              }
            }
            await restoreFault?.call('journalRemoval');
            await _removeRestoreJournal(restoreDir);
            deviceSettingsApplied = true;
          } else if (allStaged) {
            await markStorageRestorePending();
            if (boxNames.contains('settings')) {
              await _applyDeviceSettings(deviceSettings, closeAfter: true);
              final liveSettings = await _liveSettingsContent(
                File(boxPaths['settings']!),
              );
              if (liveSettings == null ||
                  !_deepValueEquals(liveSettings, expectedSettings)) {
                throw StateError('Restored settings do not match the backup');
              }
              deviceSettingsApplied = true;
            }
            await restoreFault?.call('journalRemoval');
            await _removeRestoreJournal(restoreDir);
          } else {
            throw StateError('Restore rollback left a mixed state');
          }
          for (final boxName in boxNames) {
            await _deleteQuietly(File('${boxPaths[boxName]}.restore.tmp'));
            await _deleteQuietly(File('${boxPaths[boxName]}.restore.bak'));
          }
        } catch (acceptError, acceptStackTrace) {
          logger.log(
            'Keeping the restore journal for startup recovery and '
            'leaving the boxes closed',
            error: acceptError,
            stackTrace: acceptStackTrace,
          );
          recoveryPending = true;
          for (final boxName in boxNames) {
            try {
              if (Hive.isBoxOpen(boxName)) await Hive.box(boxName).close();
            } catch (_) {}
          }
        }
      }
    } else if (!journalWritten && staged) {
      // Staged but never journalled, so never committed: the live files
      // were not touched and the staged copies are this attempt's alone.
      for (final boxName in boxNames) {
        await _deleteQuietly(File('${boxPaths[boxName]}.restore.tmp'));
      }
    }
    if (replacementStarted || journalWritten) {
      final unchanged = await _boxesUnchanged(boxPaths, originalBytes);
      if (replacementStarted) onStorageChanged?.call(!unchanged);
    }
    return (message: '${context.l10n!.restoreError}: $e', success: false);
  } finally {
    for (final boxName in _libraryBoxes) {
      try {
        final boxPath =
            boxPaths[boxName] ??
            (restoreDir == null ? null : '$restoreDir/$boxName.hive');
        if (recoveryPending && boxNames.contains(boxName)) {
          logger.log('Not reopening $boxName until startup recovery');
          continue;
        }
        if (!Hive.isBoxOpen(boxName) &&
            boxPath != null &&
            !await File(boxPath).exists()) {
          // Opening it would create a fresh empty box beside the copies
          // startup recovery still needs.
          logger.log('Not reopening missing box $boxName after restore');
          continue;
        }
        final box = await _openBox(boxName);
        if (boxName == 'settings' &&
            restoredBoxes.contains(boxName) &&
            !deviceSettingsApplied) {
          for (final key in _deviceSettings) {
            deviceSettings.containsKey(key)
                ? await box.put(key, deviceSettings[key])
                : await box.delete(key);
          }
          await box.flush();
          deviceSettingsApplied = true;
        }
      } catch (e, stackTrace) {
        logger.log(
          'Failed to reopen box $boxName',
          error: e,
          stackTrace: stackTrace,
        );
      }
    }
  }
}

Future<Uint8List> _readPickedFile(PlatformFile file) async {
  return file.readAsBytes();
}

Future<void> validateHiveBackup(String boxName, Uint8List bytes) async {
  await _decodeHiveBackup(boxName, bytes);
}

Future<Map<String, dynamic>> _decodeHiveBackup(
  String boxName,
  Uint8List bytes,
) async {
  final values = await Isolate.run(() => _parseHiveFrames(boxName, bytes));
  if (boxName == 'user' && values.isEmpty) {
    throw const FormatException('Empty backup: user');
  }
  return {
    for (final entry in values.entries)
      if (entry.key is String) entry.key as String: entry.value,
  };
}

/// Every frame of a Hive box file, applied in order. Throws on a truncated
/// or corrupt frame instead of recovering what is readable, so callers can
/// tell a whole file from a cut-off one.
Map<Object, dynamic> _parseHiveFrames(String boxName, Uint8List bytes) {
  final reader = BinaryReaderImpl(bytes, HiveImpl());
  final values = <Object, dynamic>{};
  while (reader.availableBytes > 0) {
    final frame = reader.readFrame();
    if (frame == null) throw FormatException('Corrupt Hive backup: $boxName');
    if (frame.deleted) {
      values.remove(frame.key);
    } else {
      values[frame.key] = frame.value;
    }
  }
  return values;
}

String _hashBytes(Uint8List bytes) => sha256.convert(bytes).toString();

Future<String?> _fileHash(File file) async =>
    await file.exists() ? _hashBytes(await file.readAsBytes()) : null;

/// The settings entries that come from the backup, without the device
/// settings that are put back over them.
Map<String, dynamic> _withoutDeviceSettings(Map<String, dynamic> content) => {
  for (final entry in content.entries)
    if (!_deviceSettings.contains(entry.key)) entry.key: entry.value,
};

/// The decoded content of a settings file, or null when it is missing or
/// not a whole Hive file. An empty file is empty content.
Future<Map<String, dynamic>?> _liveSettingsContent(File file) async {
  try {
    if (!await file.exists()) return null;
    return await _decodeHiveBackup('settings', await file.readAsBytes());
  } catch (_) {
    return null;
  }
}

/// Hash of settings content in a canonical JSON form, or null when a
/// value is not JSON-shaped and so cannot be recorded in the journal.
String? _settingsContentHash(Map<String, dynamic> content) {
  try {
    return _hashBytes(
      Uint8List.fromList(utf8.encode(jsonEncode(_canonicalValue(content)))),
    );
  } catch (_) {
    return null;
  }
}

Object? _canonicalValue(Object? value) {
  final safe = _jsonSafeValue(value);
  if (safe is Map<String, Object?>) {
    final keys = safe.keys.toList()..sort();
    return {for (final key in keys) key: _canonicalValue(safe[key])};
  }
  if (safe is List) return [for (final item in safe) _canonicalValue(item)];
  return safe;
}

bool _deepValueEquals(Object? a, Object? b) {
  if (a is Map && b is Map) {
    return a.length == b.length &&
        a.entries.every(
          (entry) =>
              b.containsKey(entry.key) &&
              _deepValueEquals(entry.value, b[entry.key]),
        );
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_deepValueEquals(a[i], b[i])) return false;
    }
    return true;
  }
  // A NaN setting round-trips through Hive as NaN, which is not
  // equal to itself; without this the restored settings could never
  // be proven to match such a backup.
  if (a is double && b is double && a.isNaN && b.isNaN) return true;
  return a == b;
}

/// Removes the journal, the commit point of a restore, and proves it is
/// gone; a journal that could not be removed must keep the boxes closed
/// for startup recovery instead of being forgotten.
Future<void> _removeRestoreJournal(String directoryPath) async {
  final journalFile = File('$directoryPath/$_restoreJournalName');
  if (await journalFile.exists()) await journalFile.delete();
  if (await journalFile.exists()) {
    throw StateError('The backup restore journal could not be removed');
  }
}

Future<bool> _boxesUnchanged(
  Map<String, String> boxPaths,
  Map<String, Uint8List> originalBytes,
) async {
  for (final entry in boxPaths.entries) {
    try {
      if (await _fileHash(File(entry.value)) !=
          _hashBytes(originalBytes[entry.key]!)) {
        return false;
      }
    } catch (_) {
      return false;
    }
  }
  return true;
}

Future<void> _deleteQuietly(File file) async {
  try {
    if (await file.exists()) await file.delete();
  } catch (e, stackTrace) {
    logger.log(
      'Failed to delete ${file.path}',
      error: e,
      stackTrace: stackTrace,
    );
  }
}

/// Deletes a leftover `.restore.bak`, throwing when it cannot. Unlike
/// [_deleteQuietly] this is not best-effort: a stale copy that survives
/// into the swap blocks the rename that keeps the original, so the
/// restore must not start while one is in the way. The entity type is
/// checked rather than [File.exists], which is false for a directory
/// or a broken link sitting at that path.
Future<void> _deleteStaleRestoreBackup(File file) async {
  if (await FileSystemEntity.type(file.path, followLinks: false) ==
      FileSystemEntityType.notFound) {
    return;
  }
  await file.delete();
  if (await FileSystemEntity.type(file.path, followLinks: false) !=
      FileSystemEntityType.notFound) {
    throw StateError(
      'Could not remove the leftover restore copy at ${file.path}; '
      'the restore was not started.',
    );
  }
}

/// The device settings as JSON for the journal, or null when a value is not
/// JSON-shaped and so cannot be recorded.
Map<String, dynamic>? _jsonSnapshot(Map<String, dynamic> settings) {
  try {
    return {
      for (final entry in settings.entries)
        entry.key: _jsonSafeValue(entry.value),
    };
  } catch (_) {
    return null;
  }
}

Object? _jsonSafeValue(Object? value) {
  if (value == null || value is bool || value is String) return value;
  if (value is num) {
    if (!value.isFinite) throw const FormatException('Not a finite number');
    return value;
  }
  if (value is List) return [for (final item in value) _jsonSafeValue(item)];
  if (value is Map) {
    final result = <String, Object?>{};
    for (final entry in value.entries) {
      if (entry.key is! String) {
        throw const FormatException('Not a string key');
      }
      result[entry.key as String] = _jsonSafeValue(entry.value);
    }
    return result;
  }
  throw FormatException('Not JSON-shaped: ${value.runtimeType}');
}

Future<void> _writeRestoreJournal(
  String directoryPath,
  _RestoreJournal journal,
) async {
  final temporaryFile = File('$directoryPath/$_restoreJournalName.tmp');
  await temporaryFile.writeAsString(
    jsonEncode({
      'version': 1,
      'markerWasPending': journal.markerWasPending,
      'boxes': {
        for (final entry in journal.boxes.entries)
          entry.key: {
            'original': entry.value.originalHash,
            'staged': entry.value.stagedHash,
          },
      },
      'deviceSettings': journal.deviceSettings,
      'settingsContent': journal.settingsContentHash,
    }),
    flush: true,
  );
  // The journal itself is absent here (checked before staging), so this
  // rename is the single step that makes the restore recoverable, on
  // Windows too, where a rename cannot replace an existing file.
  await temporaryFile.rename('$directoryPath/$_restoreJournalName');
}

_RestoreJournal _parseRestoreJournal(Uint8List bytes) {
  final decoded = jsonDecode(utf8.decode(bytes));
  if (decoded is! Map<String, dynamic> || decoded['version'] != 1) {
    throw const FormatException('Unknown backup restore journal');
  }
  final markerWasPending = decoded['markerWasPending'];
  final rawBoxes = decoded['boxes'];
  if (markerWasPending is! bool ||
      rawBoxes is! Map<String, dynamic> ||
      rawBoxes.isEmpty) {
    throw const FormatException('Corrupt backup restore journal');
  }
  final hashPattern = RegExp(r'^[0-9a-f]{64}$');
  final boxes = <String, _JournalBox>{};
  for (final boxName in _libraryBoxes) {
    final rawBox = rawBoxes[boxName];
    if (rawBox == null) continue;
    if (rawBox is! Map<String, dynamic> ||
        rawBox['original'] is! String ||
        rawBox['staged'] is! String ||
        !hashPattern.hasMatch(rawBox['original'] as String) ||
        !hashPattern.hasMatch(rawBox['staged'] as String)) {
      throw const FormatException('Corrupt backup restore journal');
    }
    boxes[boxName] = _JournalBox(
      rawBox['original'] as String,
      rawBox['staged'] as String,
    );
  }
  if (boxes.length != rawBoxes.length) {
    throw const FormatException('Corrupt backup restore journal');
  }
  final rawSettings = decoded['deviceSettings'];
  Map<String, dynamic>? deviceSettings;
  if (rawSettings != null) {
    if (rawSettings is! Map<String, dynamic> ||
        rawSettings.keys.any((key) => !_deviceSettings.contains(key))) {
      throw const FormatException('Corrupt backup restore journal');
    }
    deviceSettings = rawSettings;
  }
  final rawContentHash = decoded['settingsContent'];
  if (rawContentHash != null &&
      (rawContentHash is! String || !hashPattern.hasMatch(rawContentHash))) {
    throw const FormatException('Corrupt backup restore journal');
  }
  return _RestoreJournal(
    markerWasPending: markerWasPending,
    boxes: boxes,
    deviceSettings: deviceSettings,
    settingsContentHash: rawContentHash as String?,
  );
}

/// Renames the live file aside and the staged file into its place. The
/// `.restore.bak` original is kept until the restore commits or rolls
/// back; deleting it here is what used to leave a crash with one box
/// restored and the other unrestorable.
Future<void> _swapStagedBox(String targetPath, String boxName) async {
  final targetFile = File(targetPath);
  final temporaryFile = File('$targetPath.restore.tmp');
  final backupFile = File('$targetPath.restore.bak');
  // Staging already removed any leftover copy, so one here did not come
  // from this restore. Refuse to rename onto it rather than fail
  // halfway through the swap.
  if (await FileSystemEntity.type(backupFile.path, followLinks: false) !=
      FileSystemEntityType.notFound) {
    throw StateError(
      'A leftover restore copy is in the way at ${backupFile.path}; '
      'the $boxName file was not replaced.',
    );
  }
  await targetFile.rename(backupFile.path);
  await restoreFault?.call('bakMoved:$boxName');
  await temporaryFile.rename(targetPath);
}

/// Puts this device's settings back into the installed settings box.
Future<void> _applyDeviceSettings(
  Map<String, dynamic> deviceSettings, {
  required bool closeAfter,
}) async {
  final wasOpen = Hive.isBoxOpen('settings');
  final box = wasOpen ? Hive.box('settings') : await Hive.openBox('settings');
  for (final key in _deviceSettings) {
    deviceSettings.containsKey(key)
        ? await box.put(key, deviceSettings[key])
        : await box.delete(key);
  }
  await box.flush();
  if (closeAfter && !wasOpen) await box.close();
}

/// Settles a backup restore that did not commit, before the boxes open.
///
/// With a journal, both boxes go back to their exact original files, or
/// both are completed when an original copy is gone; never one of each.
/// Without a journal, only the states older builds could leave are
/// settled: a missing box file gets its valid staged or original copy
/// back (an empty staged settings file is a valid backup and is installed
/// as such), and staged or original copies beside a whole live file are
/// leftovers of a finished or never-committed restore and are removed, so
/// they cannot be mistaken for an active restore later.
///
/// Throws when no consistent state can be reached. The caller must then
/// not open the boxes: opening one would create a fresh empty file beside
/// the copies and skip recovery on every later launch. Everything is left
/// untouched so the next launch can retry.
Future<void> recoverInterruptedRestore(String directoryPath) async {
  final journalFile = File('$directoryPath/$_restoreJournalName');
  if (await journalFile.exists()) {
    final journal = _parseRestoreJournal(await journalFile.readAsBytes());
    await _recoverJournal(directoryPath, journal);
    return;
  }
  await _deleteQuietly(File('$directoryPath/$_restoreJournalName.tmp'));
  for (final boxName in _libraryBoxes) {
    await _recoverLegacyBox(directoryPath, boxName);
  }
}

Future<void> _recoverJournal(
  String directoryPath,
  _RestoreJournal journal,
) async {
  var rollbackPossible = true;
  var forwardPossible = true;
  for (final entry in journal.boxes.entries) {
    final liveFile = File('$directoryPath/${entry.key}.hive');
    final liveHash = await _fileHash(liveFile);
    final stagedHash = await _fileHash(File('${liveFile.path}.restore.tmp'));
    final backupHash = await _fileHash(File('${liveFile.path}.restore.bak'));
    rollbackPossible &=
        liveHash == entry.value.originalHash ||
        backupHash == entry.value.originalHash;
    var forwardBox =
        liveHash == entry.value.stagedHash ||
        stagedHash == entry.value.stagedHash;
    if (!forwardBox &&
        entry.key == 'settings' &&
        stagedHash == null &&
        liveHash != null &&
        liveHash != entry.value.originalHash) {
      // The settings file was already installed and this device's settings
      // put back into it, so it no longer matches the staged hash. The
      // recorded content hash proves the backup's own entries are the
      // ones installed; a whole file alone would also accept the
      // original settings beside a restored user box. Journals written
      // before the content hash existed fall back to wholeness, with an
      // empty file only counting when the staged file was empty too,
      // since otherwise it is a placeholder an earlier startup created.
      if (journal.settingsContentHash != null) {
        final liveSettings = await _liveSettingsContent(liveFile);
        forwardBox =
            liveSettings != null &&
            _settingsContentHash(_withoutDeviceSettings(liveSettings)) ==
                journal.settingsContentHash;
      } else {
        forwardBox = await _isWholeHiveFile(entry.key, liveFile);
        if (forwardBox &&
            await liveFile.length() == 0 &&
            entry.value.stagedHash != _hashBytes(Uint8List(0))) {
          forwardBox = false;
        }
      }
    }
    forwardPossible &= forwardBox;
  }
  if (rollbackPossible) {
    await _rollbackRestore(directoryPath, journal);
  } else if (forwardPossible) {
    await _completeRestore(directoryPath, journal);
  } else {
    throw StateError(
      'An interrupted backup restore cannot be safely finished or undone; '
      'the library files were left untouched.',
    );
  }
}

/// Rolls every journalled box back to its exact original file, then removes
/// the journal. Idempotent: a crash during rollback leaves the journal and
/// enough copies for the next launch to roll back again.
Future<void> _rollbackRestore(
  String directoryPath,
  _RestoreJournal journal,
) async {
  for (final entry in journal.boxes.entries.toList().reversed) {
    await restoreFault?.call('rollback:${entry.key}');
    final liveFile = File('$directoryPath/${entry.key}.hive');
    final temporaryFile = File('${liveFile.path}.restore.tmp');
    final backupFile = File('${liveFile.path}.restore.bak');
    if (await _fileHash(liveFile) != entry.value.originalHash) {
      if (await _fileHash(backupFile) != entry.value.originalHash) {
        throw StateError(
          'The original ${entry.key} file is gone; cannot roll back the '
          'interrupted restore.',
        );
      }
      if (await liveFile.exists()) await liveFile.delete();
      await backupFile.rename(liveFile.path);
    }
    if (await _fileHash(liveFile) != entry.value.originalHash) {
      throw StateError('Rolling back ${entry.key} did not restore it.');
    }
    await _deleteQuietly(temporaryFile);
    await _deleteQuietly(backupFile);
    await restoreFault?.call('rolledBack:${entry.key}');
  }
  if (!journal.markerWasPending) {
    // Back on the exact original files, the sync baseline still describes
    // the library, so this attempt's marker can go. Failing to clear it
    // only costs a baseline reconciliation, never data, so it must not
    // block startup.
    try {
      await clearStorageRestorePending();
    } catch (e, stackTrace) {
      logger.log(
        'Failed to clear the restore marker after rollback',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }
  await restoreFault?.call('journalRemoval');
  await _removeRestoreJournal(directoryPath);
  await restoreFault?.call('journalCleared');
  logger.log('Rolled back an interrupted backup restore');
}

/// Completes every journalled box when rolling back is no longer possible
/// because an original copy is gone. The sync marker is ensured first, so
/// the restored library is never synced against the old baseline.
Future<void> _completeRestore(
  String directoryPath,
  _RestoreJournal journal,
) async {
  final settingsJournal = journal.boxes['settings'];
  // Always reapply when completing: a settings file matching neither
  // hash may be a crash halfway through reapplying, and reapplying is
  // idempotent. Without the recorded values it cannot be completed.
  final deviceSettingsNeeded = settingsJournal != null;
  if (settingsJournal != null) {
    if (journal.deviceSettings == null) {
      throw StateError(
        'An interrupted backup restore cannot be completed without this '
        "device's recorded settings; the files were left untouched.",
      );
    }
  }
  await markStorageRestorePending();
  for (final entry in journal.boxes.entries) {
    await restoreFault?.call('forward:${entry.key}');
    final liveFile = File('$directoryPath/${entry.key}.hive');
    final temporaryFile = File('${liveFile.path}.restore.tmp');
    if (await _fileHash(temporaryFile) == entry.value.stagedHash) {
      if (await liveFile.exists()) await liveFile.delete();
      await temporaryFile.rename(liveFile.path);
      if (await _fileHash(liveFile) != entry.value.stagedHash) {
        throw StateError('Completing the ${entry.key} restore failed.');
      }
    }
    await restoreFault?.call('forwarded:${entry.key}');
  }
  if (deviceSettingsNeeded) {
    await _applyDeviceSettings(journal.deviceSettings!, closeAfter: true);
    await restoreFault?.call('deviceSettingsApplied');
    // Prove the final settings before committing: the backup's own
    // entries by content hash, this device's values exactly as recorded.
    final liveSettings = await _liveSettingsContent(
      File('$directoryPath/settings.hive'),
    );
    final deviceMatches =
        liveSettings != null &&
        _deviceSettings.every(
          (key) =>
              liveSettings.containsKey(key) ==
                  journal.deviceSettings!.containsKey(key) &&
              _deepValueEquals(liveSettings[key], journal.deviceSettings![key]),
        );
    final contentMatches =
        liveSettings != null &&
        (journal.settingsContentHash == null ||
            _settingsContentHash(_withoutDeviceSettings(liveSettings)) ==
                journal.settingsContentHash);
    if (!deviceMatches || !contentMatches) {
      throw StateError(
        'Completing the settings restore did not produce the recorded '
        'content; the journal was kept.',
      );
    }
  }
  // Removing the journal commits the completed restore; the copies are
  // cleaned up afterwards and startup removes any an interruption left.
  await restoreFault?.call('journalRemoval');
  await _removeRestoreJournal(directoryPath);
  await restoreFault?.call('journalCleared');
  for (final boxName in journal.boxes.keys) {
    await _deleteQuietly(File('$directoryPath/$boxName.hive.restore.tmp'));
    await _deleteQuietly(File('$directoryPath/$boxName.hive.restore.bak'));
  }
  logger.log('Completed an interrupted backup restore');
}

/// Settles one box left by a build without a restore journal.
Future<void> _recoverLegacyBox(String directoryPath, String boxName) async {
  final liveFile = File('$directoryPath/$boxName.hive');
  final temporaryFile = File('${liveFile.path}.restore.tmp');
  final backupFile = File('${liveFile.path}.restore.bak');
  final liveExists = await liveFile.exists();
  final liveLength = liveExists ? await liveFile.length() : 0;

  if (liveExists && liveLength > 0) {
    if (!await temporaryFile.exists() && !await backupFile.exists()) return;
    if (!await _isWholeHiveFile(boxName, liveFile)) {
      // The live file is not whole and the copies beside it may be the
      // only rescue; keep everything and let startup stop.
      throw StateError(
        'The $boxName file is damaged and restore copies are beside it; '
        'nothing was overwritten.',
      );
    }
    // A whole live file with copies beside it: the restore either
    // committed or never started swapping this box. The copies are
    // leftovers, and removing them keeps a later launch from mistaking
    // them for an active restore.
    await _deleteQuietly(temporaryFile);
    await _deleteQuietly(backupFile);
    return;
  }

  // The live file is missing, or the zero-byte file an earlier startup
  // created by opening the missing box.
  if (liveExists &&
      await temporaryFile.exists() &&
      !await backupFile.exists()) {
    // An empty live file with a staged copy but no original copy beside
    // it: staging deletes the original copy before writing the staged
    // one and the swap only renames the live file aside first, so this
    // restore never swapped this box and the empty file is the original,
    // not a placeholder. Installing the staged copy would mix the pair
    // (and a staged copy cut off mid-write would block startup), so it
    // is a leftover like the copies beside a whole live file above.
    await _deleteQuietly(temporaryFile);
    return;
  }
  if (await temporaryFile.exists()) {
    if (await _isRecoverableStaged(boxName, temporaryFile)) {
      if (liveExists) await liveFile.delete();
      await temporaryFile.rename(liveFile.path);
      await _deleteQuietly(backupFile);
      logger.log('Recovered $boxName from an interrupted restore (staged)');
      return;
    }
    if (await backupFile.exists() &&
        await _isWholeHiveFile(boxName, backupFile)) {
      if (liveExists) await liveFile.delete();
      await backupFile.rename(liveFile.path);
      await _deleteQuietly(temporaryFile);
      logger.log('Recovered $boxName from an interrupted restore (original)');
      return;
    }
    throw StateError(
      'The $boxName file is missing and its restore copies are not valid; '
      'nothing was overwritten.',
    );
  }
  if (await backupFile.exists()) {
    if (liveExists && boxName == 'settings') {
      // A zero-byte settings file with only the original beside it is
      // an installed empty backup whose cleanup was interrupted, not a
      // missing box: the original is the leftover. An empty user
      // backup is rejected before any swap, so a zero-byte user file
      // is never an installed restore and its original is recovered
      // below instead of discarded.
      await _deleteQuietly(backupFile);
      return;
    }
    if (await _isWholeHiveFile(boxName, backupFile)) {
      if (liveExists) await liveFile.delete();
      await backupFile.rename(liveFile.path);
      logger.log('Recovered $boxName from an interrupted restore (original)');
      return;
    }
    throw StateError(
      'The $boxName file is missing and its restore copy is not valid; '
      'nothing was overwritten.',
    );
  }
}

/// Whether a staged copy is a backup worth installing: held to the same bar
/// as the backup it came from, so an empty user library does not complete,
/// while an empty settings file is a valid backup.
Future<bool> _isRecoverableStaged(String boxName, File candidate) async {
  try {
    final bytes = await candidate.readAsBytes();
    if (bytes.isEmpty) return boxName == 'settings';
    await _decodeHiveBackup(boxName, bytes);
    return true;
  } catch (_) {
    return false;
  }
}

/// Whether a file is a whole Hive file, empty included: the library from
/// before a restore may legitimately hold nothing anymore.
Future<bool> _isWholeHiveFile(String boxName, File candidate) async {
  try {
    final bytes = await candidate.readAsBytes();
    if (bytes.isEmpty) return true;
    await Isolate.run(() => _parseHiveFrames(boxName, bytes));
    return true;
  } catch (_) {
    return false;
  }
}
