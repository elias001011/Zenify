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

import 'dart:io';

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:musify/services/io_service.dart';

/// Audio files kept on this device and played from it. They stay apart from
/// the library on purpose: no downloads, playlists, likes, recap, history,
/// backups or Local Sync reach them, and the player never looks them up
/// online. Their ids start with [localSongPrefix], which is how the rest of
/// the app tells them apart.
///
/// Each file is copied into the app's own storage when it is added. The
/// picker's paths point at its temporary cache, which Android may clear, so
/// the copy is what keeps the song playable.
const localSongPrefix = 'local:';

const _storageKey = 'localFiles';

const _audioExtensions = {'mp3', 'm4a', 'aac', 'flac', 'ogg', 'opus', 'wav'};

bool isLocalSongId(Object? ytid) =>
    ytid is String && ytid.startsWith(localSongPrefix);

bool isLocalSong(Map? song) => song != null && isLocalSongId(song['ytid']);

/// The local files the user added, newest last. Kept in the device-only box,
/// which backups and Local Sync never read.
final localFiles = ValueNotifier<List<Map>>(_load());

List<Map> _load() {
  try {
    final raw = Hive.box('userNoBackup').get(_storageKey);
    if (raw is List)
      return [
        for (final item in raw)
          if (item is Map) item,
      ];
  } catch (_) {
    // A broken list is treated as empty, not fatal.
  }
  return [];
}

Future<void> _queue = Future.value();

/// Runs [action] after every earlier change to the list. Adding, removing and
/// the startup migration all read and then write the list, so they run one
/// at a time: none can overwrite what another just saved.
Future<T> _serialized<T>(Future<T> Function() action) {
  final result = _queue.then((_) => action());
  _queue = result.then<void>((_) {}, onError: (_) {});
  return result;
}

Directory _storageDirectory() =>
    Directory('$applicationDirPath/$localFilesDirName');

/// Whether [path] is one of our copies, which are ours to delete.
bool _isKeptCopy(String path) => FilePaths.isLocalFileCopy(path);

final _copyName = RegExp(r'^[a-f0-9]{40}\.[a-z0-9]+$');

String? _audioPath(Map entry) {
  final path = entry['audioPath'];
  if (path is! String || path.isEmpty) return null;
  if (_isKeptCopy(path)) return path;
  final parts = path.split(RegExp(r'[\\/]'));
  if (parts.length >= 2 &&
      parts[parts.length - 2] == localFilesDirName &&
      _copyName.hasMatch(parts.last)) {
    return '${_storageDirectory().path}/${parts.last}';
  }
  return path;
}

String? _audioExtensionOf(String path) {
  final name = _baseName(path);
  final dot = name.lastIndexOf('.');
  if (dot <= 0 || dot >= name.length - 1) return null;
  final extension = name.substring(dot + 1).toLowerCase();
  return _audioExtensions.contains(extension) ? extension : null;
}

String _coverPath(String audioPath) => '$audioPath.cover';

/// The cover saved from the file's tags, or null when it has none. The entry
/// is looked up in the list, so a queue entry saved earlier still finds it.
String? localFileArtworkPath(Map song) {
  final file = localFileById(song['ytid']?.toString() ?? '') ?? song;
  final path = _audioPath(file);
  return path != null && file['hasLocalArtwork'] == true
      ? _coverPath(path)
      : null;
}

/// Embedded covers are optional: unsupported or damaged tags leave the track
/// playable with the default artwork.
Future<bool> _extractCover(String path) async {
  final cover = File(_coverPath(path));
  final partial = File('${cover.path}.part');
  try {
    final images = readMetadata(File(path), getImage: true).pictures.where(
      (image) =>
          image.bytes.isNotEmpty && image.bytes.length <= 8 * 1024 * 1024,
    );
    final image =
        images
            .where((image) => image.pictureType == PictureType.coverFront)
            .firstOrNull ??
        images.firstOrNull;
    if (image == null) return false;
    await partial.writeAsBytes(image.bytes, flush: true);
    if (await cover.exists()) await _deleteQuietly(cover);
    await partial.rename(cover.path);
    return true;
  } catch (_) {
    await _deleteQuietly(partial);
    return false;
  }
}

/// What makes two entries the same song: the content digest they were stored
/// with. Entries from earlier builds have none, so their id stands in.
String _digestKey(Map file) => (file['digest'] ?? file['ytid']).toString();

typedef _StagedCopy = ({String path, String digest});

/// Hash the same chunks written to disk, away from the UI isolate.
Future<_StagedCopy> _stageCopy(({String source, String directory}) job) async {
  final source = File(job.source);
  final before = await source.stat();
  if (before.type != FileSystemEntityType.file) {
    throw const FileSystemException('Selected audio is unavailable');
  }
  final partial = File(
    '${job.directory}/import-$pid-${DateTime.now().microsecondsSinceEpoch}.part',
  );
  try {
    final output = partial.openSync(mode: FileMode.write);
    var length = 0;
    final Digest digest;
    try {
      digest = await sha1
          .bind(
            source.openRead().map((bytes) {
              output.writeFromSync(bytes);
              length += bytes.length;
              return bytes;
            }),
          )
          .first;
      output.flushSync();
    } finally {
      output.closeSync();
    }
    final after = await source.stat();
    if (length != before.size ||
        length != after.size ||
        before.modified != after.modified) {
      throw const FileSystemException('Selected audio changed during import');
    }
    return (path: partial.path, digest: digest.toString());
  } catch (_) {
    await _deleteQuietly(partial);
    rethrow;
  }
}

Future<_StagedCopy> _stageLocalCopy(String source) async {
  final directory = await _storageDirectory().create(recursive: true);
  return compute(_stageCopy, (source: source, directory: directory.path));
}

Future<String> _finishCopy(_StagedCopy copy, String extension) async {
  final target = '${_storageDirectory().path}/${copy.digest}.$extension';
  final existing = File(target);
  if (await existing.exists()) {
    // An orphaned copy of the same content: Windows rename would fail.
    if (await existing.length() == await File(copy.path).length()) {
      await _deleteQuietly(File(copy.path));
      return target;
    }
    await _deleteQuietly(existing);
  }
  await File(copy.path).rename(target);
  return target;
}

/// Adds the audio files at [paths] that are not in the list yet. A file is
/// recognised by its content, so the same song picked twice, even under
/// another extension, is added once and copied once; a song already in the
/// list is not a failure. Files that are not audio, or cannot be read or
/// copied, are counted as failed.
Future<({int added, int failed})> addLocalFiles(Iterable<String> paths) =>
    _serialized(() async {
      final updated = List<Map>.of(localFiles.value);
      final known = {
        for (var index = 0; index < updated.length; index++)
          _digestKey(updated[index]): index,
      };
      final added = <Map>[];
      var failed = 0;
      for (final path in paths) {
        final extension = _audioExtensionOf(path);
        if (extension == null) {
          failed++;
          continue;
        }
        _StagedCopy? staged;
        try {
          staged = await _stageLocalCopy(path);
          final key = staged.digest;
          final index = known[key];
          final existing = index == null ? null : updated[index];
          final previousPath = existing == null ? null : _audioPath(existing);
          if (previousPath != null && await File(previousPath).exists()) {
            continue;
          }

          final copy = await _finishCopy(staged, extension);
          final name = _baseName(path);
          final entry = {
            'ytid': '$localSongPrefix$key',
            'digest': key,
            'title': name.substring(0, name.lastIndexOf('.')),
            'artist': '',
            ...?existing,
            'audioPath': copy,
            'hasLocalArtwork': await compute(_extractCover, copy),
          };
          if (index == null) {
            known[key] = updated.length;
            updated.add(entry);
          } else {
            updated[index] = entry;
          }
          added.add(entry);
        } catch (_) {
          failed++;
        } finally {
          if (staged != null) await _deleteQuietly(File(staged.path));
        }
      }
      if (added.isNotEmpty) {
        try {
          await Hive.box('userNoBackup').put(_storageKey, updated);
          localFiles.value = updated;
        } catch (_) {
          // Nothing lists these copies, and the startup cleanup will not find them.
          for (final file in added) {
            final path = file['audioPath']?.toString() ?? '';
            if (_isKeptCopy(path)) {
              await _deleteQuietly(File(path));
              await _deleteQuietly(File(_coverPath(path)));
            }
          }
          return (added: 0, failed: failed + added.length);
        }
      }
      return (added: added.length, failed: failed);
    });

/// The entry of the local file [id], including ids saved in older queues.
Map? localFileById(String id) {
  for (final file in localFiles.value) {
    final aliases = file['aliases'];
    if (file['ytid'] == id || (aliases is List && aliases.contains(id))) {
      return file;
    }
  }
  return null;
}

/// Where the copy of the local file [id] is now, or null if it is not listed.
/// Playback asks here rather than trusting the path a queue kept, which may
/// still point into the picker's cache.
String? localFileCopyPath(String id) {
  final file = localFileById(id);
  return file == null ? null : _audioPath(file);
}

/// Reads the covers of files added before the app kept them (and of copies it
/// moved), once: an entry that was looked at is marked, with or without one.
Future<void> loadLocalFileArtwork() => _serialized(() async {
  final snapshot = localFiles.value;
  final updated = List<Map>.of(snapshot);
  var changed = false;
  for (var index = 0; index < snapshot.length; index++) {
    final file = snapshot[index];
    if (file.containsKey('hasLocalArtwork')) continue;
    final path = _audioPath(file);
    if (path == null || !_isKeptCopy(path) || !await File(path).exists()) {
      continue;
    }
    updated[index] = {
      ...file,
      'hasLocalArtwork': await compute(_extractCover, path),
    };
    changed = true;
  }
  if (!changed) return;
  try {
    await Hive.box('userNoBackup').put(_storageKey, updated);
    localFiles.value = updated;
  } catch (_) {
    // Tried again at the next start.
  }
});

/// Moves entries saved by earlier builds, which pointed at the picker's cache,
/// into the app's own storage. An entry that is a copy of a song already in
/// the list is dropped, so a file saved twice is kept once; the entry kept
/// remembers the dropped id, so a queue saved with it still plays. An entry
/// whose file is gone stays in the list as it is, so the user can see it and
/// remove it.
Future<void> keepLocalFileCopies() => _serialized(() async {
  final stored = _storedFiles();
  if (localFiles.value.isEmpty && stored != null && stored.isNotEmpty) {
    localFiles.value = stored;
  }
  final snapshot = List<Map>.of(localFiles.value);
  final needsCopy = <bool>[];
  for (final file in snapshot) {
    final path = _audioPath(file) ?? '';
    needsCopy.add(
      _audioExtensionOf(path) != null &&
          !_isKeptCopy(path) &&
          await File(path).exists(),
    );
  }
  if (!needsCopy.contains(true)) return;

  // Entries that stay as they are claim their songs first.
  final taken = {
    for (var i = 0; i < snapshot.length; i++)
      if (!needsCopy[i]) _digestKey(snapshot[i]),
  };
  // Each moved entry keeps its id, so a removal that is already on its way
  // still finds it. It becomes its copy, or is dropped as a duplicate; a
  // failed copy leaves the entry as it was.
  final outcome = <Map?>[];
  final dropped = <String, List<String>>{};
  for (var i = 0; i < snapshot.length; i++) {
    final file = snapshot[i];
    if (!needsCopy[i]) {
      outcome.add(file);
      continue;
    }
    final path = file['audioPath'] as String;
    _StagedCopy? staged;
    try {
      staged = await _stageLocalCopy(path);
      final key = staged.digest;
      if (taken.contains(key)) {
        dropped.putIfAbsent(key, () => []).add(file['ytid'].toString());
        outcome.add(null);
        continue;
      }
      final copy = await _finishCopy(staged, _audioExtensionOf(path)!);
      taken.add(key);
      outcome.add({...file, 'digest': key, 'audioPath': copy});
    } catch (_) {
      outcome.add(file);
    } finally {
      if (staged != null) await _deleteQuietly(File(staged.path));
    }
  }

  // Only this queue writes the list, so it still matches the snapshot here.
  final updated = [
    for (final replacement in outcome)
      if (replacement != null)
        if (dropped[_digestKey(replacement)] case final ids?)
          {
            ...replacement,
            'aliases': [...?(replacement['aliases'] as List?), ...ids],
          }
        else
          replacement,
  ];
  try {
    await Hive.box('userNoBackup').put(_storageKey, updated);
    localFiles.value = updated;
  } catch (_) {
    return;
  }
});

List<Map>? _storedFiles() {
  try {
    final raw = Hive.box('userNoBackup').get(_storageKey);
    if (raw == null) return [];
    if (raw is List && raw.every((entry) => entry is Map)) {
      return List<Map>.from(raw);
    }
  } catch (_) {
    // An unreadable list must never trigger deletion.
  }
  return null;
}

/// Finishes what a removal or an import left behind: the copies a removal
/// could not delete (Windows keeps a playing file open) and the temporary
/// files of an interrupted copy. A finished copy is never deleted just
/// because the list does not name it, so a list that was lost or could not be
/// read costs the user no file.
Future<void> removeLocalFileLeftovers() => _serialized(() async {
  final stored = _storedFiles();
  final directory = _storageDirectory();
  if (stored != null && Hive.box('userNoBackup').get(_pendingKey) != null) {
    final listed = _ownedCopyKeys(stored);
    final stillPending = <String>[];
    for (final path in _pendingDeletes()) {
      final key = FilePaths.pathKey(path);
      if (!_isKeptCopy(path) || listed.contains(key)) {
        continue;
      }
      if (_awaitingUndo.contains(key)) {
        stillPending.add(path);
        continue;
      }
      await _deleteQuietly(File(path));
      if (await File(path).exists()) stillPending.add(path);
    }
    await _savePendingDeletes(stillPending);
  }
  if (!await directory.exists()) return;
  await for (final entity in directory.list(followLinks: false)) {
    if (entity is File && entity.path.endsWith('.part')) {
      await _deleteQuietly(entity);
    }
  }
});

const _pendingKey = 'localFilesPendingDelete';

List<String> _pendingDeletes() {
  try {
    final raw = Hive.box('userNoBackup').get(_pendingKey);
    if (raw is List)
      return [
        for (final path in raw)
          if (path is String) path,
      ];
  } catch (_) {
    // A broken note means nothing is pending.
  }
  return const [];
}

Future<void> _savePendingDeletes(List<String> paths) async {
  try {
    final box = Hive.box('userNoBackup');
    if (paths.isEmpty) {
      await box.delete(_pendingKey);
    } else {
      await box.put(_pendingKey, paths);
    }
  } catch (_) {
    // The next start tries again from what is on disk.
  }
}

String _baseName(String path) => path.split(RegExp(r'[\\/]')).last;

Set<String> _ownedCopyKeys(Iterable<Map> files) => {
  for (final file in files)
    if (_audioPath(file) case final String path when _isKeptCopy(path)) ...[
      FilePaths.pathKey(path),
      FilePaths.pathKey(_coverPath(path)),
    ],
};

/// Copies of files removed with `keepCopy` that can still be put back: the
/// sweep of unlisted copies leaves them alone.
final _awaitingUndo = <String>{};

/// The copy and its cover, as the sweep sees them.
List<String> _copyKeys(Map file) {
  final path = _audioPath(file);
  if (path == null) return const [];
  return [FilePaths.pathKey(path), FilePaths.pathKey(_coverPath(path))];
}

/// A file taken out of the list, with the place it had, so it can be put back.
typedef RemovedLocalFile = ({Map file, int index});

/// Takes a file out of the list. Its copy in the app's storage is deleted
/// unless [keepCopy] is set (the caller then deletes it with
/// [discardLocalCopy], or puts the file back with [restoreLocalFile]); the
/// file the user picked is left alone. Returns what was removed, or null when
/// nothing was.
Future<RemovedLocalFile?> removeLocalFile(String id, {bool keepCopy = false}) =>
    _serialized<RemovedLocalFile?>(() async {
      final current = localFiles.value;
      final index = current.indexWhere((file) => file['ytid'] == id);
      if (index < 0) return null;
      final removed = current[index];
      final updated = [
        for (final file in current)
          if (file['ytid'] != id) file,
      ];
      try {
        await Hive.box('userNoBackup').put(_storageKey, updated);
        localFiles.value = updated;
      } catch (_) {
        return null;
      }
      if (keepCopy) {
        _awaitingUndo.addAll(_copyKeys(removed));
        // Noted now, so a copy is still reclaimed if the app closes before Undo
        // expires; an undone removal is listed again and the start skips it.
        if (_audioPath(removed) case final String path when _isKeptCopy(path)) {
          await _savePendingDeletes(
            {..._pendingDeletes(), path, _coverPath(path)}.toList(),
          );
        }
      } else {
        await _deleteUnusedCopy(removed, updated);
      }
      return (file: removed, index: index);
    });

/// Finishes a removal made with `keepCopy`: deletes the copy unless an entry
/// that was added since points to it.
Future<void> discardLocalCopy(Map file) => _serialized(() {
  _awaitingUndo.removeAll(_copyKeys(file));
  return _deleteUnusedCopy(file, localFiles.value);
});

/// Puts back a file removed with `keepCopy`, where it was. False when its
/// copy is gone (the app's storage was cleaned in between) or it cannot be
/// saved.
Future<bool> restoreLocalFile(RemovedLocalFile removed) =>
    _serialized<bool>(() async {
      final path = _audioPath(removed.file);
      _awaitingUndo.removeAll(_copyKeys(removed.file));
      if (path == null || !await File(path).exists()) return false;
      final current = localFiles.value;
      if (current.any((file) => file['ytid'] == removed.file['ytid'])) {
        return true;
      }
      final updated = [...current]
        ..insert(removed.index.clamp(0, current.length), removed.file);
      try {
        await Hive.box('userNoBackup').put(_storageKey, updated);
        localFiles.value = updated;
        return true;
      } catch (_) {
        return false;
      }
    });

Future<void> _deleteUnusedCopy(Map file, List<Map> listed) async {
  final path = _audioPath(file);
  if (path != null &&
      _isKeptCopy(path) &&
      !_ownedCopyKeys(listed).contains(FilePaths.pathKey(path))) {
    for (final target in [path, _coverPath(path)]) {
      await _deleteQuietly(File(target));
      if (await File(target).exists()) {
        await _savePendingDeletes({..._pendingDeletes(), target}.toList());
      }
    }
  }
}

Future<void> _deleteQuietly(File file) async {
  try {
    if (await file.exists()) await file.delete();
  } catch (_) {
    // A copy that cannot be deleted is harmless: it is not listed any more.
  }
}
