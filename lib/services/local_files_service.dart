import 'dart:io';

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
      var added = 0;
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
          };
          if (index == null) {
            known[key] = updated.length;
            updated.add(entry);
          } else {
            updated[index] = entry;
          }
          added++;
        } catch (_) {
          failed++;
        } finally {
          if (staged != null) await _deleteQuietly(File(staged.path));
        }
      }
      if (added > 0) {
        try {
          await Hive.box('userNoBackup').put(_storageKey, updated);
          localFiles.value = updated;
        } catch (_) {
          return (added: 0, failed: failed + added);
        }
      }
      return (added: added, failed: failed);
    });

/// Where the copy of the local file [id] is now, or null if it is not listed.
/// Playback asks here rather than trusting the path a queue kept, which may
/// still point into the picker's cache.
String? localFileCopyPath(String id) {
  for (final file in localFiles.value) {
    final aliases = file['aliases'];
    if (file['ytid'] == id || (aliases is List && aliases.contains(id))) {
      return _audioPath(file);
    }
  }
  return null;
}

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

/// Deletes the copies in the app's storage that no entry points to: what a
/// removal could not delete (Windows keeps a playing file open) and what an
/// interrupted copy left behind. A list that could not be read deletes
/// nothing.
Future<void> removeUnlistedLocalCopies() => _serialized(() async {
  final stored = _storedFiles();
  if (stored == null || stored.any((entry) => _audioPath(entry) == null)) {
    return;
  }
  final directory = _storageDirectory();
  if (!await directory.exists()) return;
  final listed = _ownedCopyKeys(stored);
  await for (final entity in directory.list(followLinks: false)) {
    if (entity is File && !listed.contains(FilePaths.pathKey(entity.path))) {
      await _deleteQuietly(entity);
    }
  }
});

String _baseName(String path) => path.split(RegExp(r'[\\/]')).last;

Set<String> _ownedCopyKeys(Iterable<Map> files) => {
  for (final file in files)
    if (_audioPath(file) case final String path when _isKeptCopy(path))
      FilePaths.pathKey(path),
};

/// Takes a file out of the list. Its copy in the app's storage is deleted;
/// the file the user picked is left alone.
Future<void> removeLocalFile(String id) => _serialized(() async {
  final removed = [
    for (final file in localFiles.value)
      if (file['ytid'] == id) file,
  ];
  if (removed.isEmpty) return;
  final updated = [
    for (final file in localFiles.value)
      if (file['ytid'] != id) file,
  ];
  try {
    await Hive.box('userNoBackup').put(_storageKey, updated);
    localFiles.value = updated;
  } catch (_) {
    return;
  }
  final kept = _ownedCopyKeys(updated);
  for (final file in removed) {
    final path = _audioPath(file);
    if (path != null &&
        _isKeptCopy(path) &&
        !kept.contains(FilePaths.pathKey(path))) {
      await _deleteQuietly(File(path));
    }
  }
});

Future<void> _deleteQuietly(File file) async {
  try {
    if (await file.exists()) await file.delete();
  } catch (_) {
    // A copy that cannot be deleted is harmless: it is not listed any more.
  }
}
