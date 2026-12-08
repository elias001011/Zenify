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

import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'package:hive_ce/hive_ce.dart';
import 'package:musify/main.dart' show logger;
import 'package:musify/utilities/media_duration.dart';

typedef SavedQueue = ({
  List<Map> songs,
  List<Map> original,
  int index,
  Duration position,
  bool keepGoing,
});

/// Device-local playback state. Queue edits are coalesced; position is a
/// separate small record, so playback never rewrites the whole song list.
class QueuePersistenceService {
  static const queueKey = 'playbackQueue';
  static const positionKey = 'playbackQueuePosition';
  static const limit = 500;
  Timer? _timer;
  ({List<Map> songs, List<Map>? original, int index, bool keepGoing})? _pending;

  /// The entries and order last saved; a track change within the same queue
  /// only moves the small position record.
  String? _savedShape;
  int _start = 0;
  // Something was put in the box since it was last flushed to disk.
  bool _unflushed = false;

  Map _song(Map song) => {
    for (final key in const [
      'ytid',
      'queueEntryId',
      'title',
      'artist',
      'artistId',
      'creditedArtistId',
      'videoAuthor',
      'image',
      'lowResImage',
      'highResImage',
      'audioPath',
      'artworkPath',
      'artWorkPath',
      'isLive',
      'isManuallyAdded',
      'isAutoPicked',
    ])
      if (song[key] is String || song[key] is bool || song[key] is num)
        key: song[key],
    if (readMediaDuration(song['duration']) case final duration?)
      'duration': duration.inMilliseconds / 1000,
  };

  // The window only moves when the current song gets near its edge, so a long
  // queue is not rewritten on every track.
  int _windowStart(int index, int length) {
    final last = max(0, length - limit);
    const margin = limit ~/ 10;
    final inside =
        _start <= last &&
        (_start == 0 || index >= _start + margin) &&
        (_start == last || index < _start + limit - margin);
    return inside ? _start : (index - limit ~/ 2).clamp(0, last);
  }

  ({List<Map> window, List<Map> original, bool shuffled, String shape})
  _snapshot(List<Map> songs, List<Map> original, int start, bool keepGoing) {
    final window = songs.skip(start).take(limit).toList();
    final ids = [for (final song in window) song['queueEntryId']];
    final idSet = ids.toSet();
    final kept = [
      for (final song in original)
        if (idSet.contains(song['queueEntryId'])) song,
    ];
    final originalIds = [for (final song in kept) song['queueEntryId']];
    // Unshuffled, the original order is the queue itself: not saved twice.
    final shuffled = !listEquals(ids, originalIds);
    // A duration found after the first save must be saved too.
    final durations = [
      for (final song in window) readMediaDuration(song['duration'])?.inSeconds,
    ];
    return (
      window: window,
      original: kept,
      shuffled: shuffled,
      shape:
          '$start|$keepGoing|${ids.join(',')}|${shuffled ? originalIds.join(',') : ''}|${durations.join(',')}',
    );
  }

  /// Marks a queue just read from the box as saved, so opening writes nothing.
  void restored(List<Map> songs, List<Map> original, {bool keepGoing = false}) {
    _start = 0;
    _savedShape = _snapshot(songs, original, 0, keepGoing).shape;
  }

  void saveQueue(
    List<Map> songs,
    List<Map> original,
    int index, {
    bool keepGoing = false,
  }) {
    final start = _start = _windowStart(index, songs.length);
    final (:window, original: kept, :shuffled, :shape) = _snapshot(
      songs,
      original,
      start,
      keepGoing,
    );

    if (shape == _savedShape && _pending == null) {
      // Same queue, another song: remember which, cheaply.
      if (index >= 0 && index < songs.length) {
        final entry = songs[index]['queueEntryId'];
        final saved = Hive.isBoxOpen('userNoBackup')
            ? Hive.box('userNoBackup').get(positionKey)
            : null;
        if (entry is String && (saved is! Map || saved['entry'] != entry)) {
          savePosition(entry, Duration.zero);
        }
      }
      return;
    }
    _savedShape = shape;
    // The position record names the current song; keep it so.
    if (index >= 0 && index < songs.length && Hive.isBoxOpen('userNoBackup')) {
      final entry = songs[index]['queueEntryId'];
      final saved = Hive.box('userNoBackup').get(positionKey);
      if (entry is String && (saved is! Map || saved['entry'] != entry)) {
        savePosition(entry, Duration.zero);
      }
    }
    _pending = (
      keepGoing: keepGoing,
      songs: window,
      original: shuffled ? kept : null,
      index: window.isEmpty ? 0 : (index - start).clamp(0, window.length - 1),
    );
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 300), () => unawaited(flush()));
  }

  void savePosition(String entryId, Duration position) {
    if (!Hive.isBoxOpen('userNoBackup')) return;
    final ms = max(0, position.inMilliseconds);
    final saved = Hive.box('userNoBackup').get(positionKey);
    if (saved is Map && saved['entry'] == entryId && saved['ms'] == ms) return;
    _unflushed = true;
    unawaited(
      Hive.box('userNoBackup')
          .put(positionKey, {'entry': entryId, 'ms': ms})
          .catchError((Object error, StackTrace stack) {
            logger.log(
              'Could not remember playback position',
              error: error,
              stackTrace: stack,
            );
          }),
    );
  }

  SavedQueue? read() {
    if (!Hive.isBoxOpen('userNoBackup')) return null;
    final box = Hive.box('userNoBackup');
    final data = box.get(queueKey);
    if (data is! Map || data['version'] != 1 || data['songs'] is! List)
      return null;
    List<Map> songsOf(dynamic value) => value is List
        ? value
              .take(limit)
              .whereType<Map>()
              .where(
                (song) =>
                    song['ytid'] is String &&
                    (song['ytid'] as String).isNotEmpty &&
                    song['queueEntryId'] is String &&
                    (song['queueEntryId'] as String).isNotEmpty,
              )
              .map(_song)
              .toList()
        : [];
    final songs = songsOf(data['songs']);
    if (songs.isEmpty ||
        songs.length != (data['songs'] as List).length ||
        songs.map((song) => song['queueEntryId']).toSet().length !=
            songs.length)
      return null;
    var index = data['index'];
    if (index is! int || index < 0 || index >= songs.length) return null;
    // The position record names the song last played, which track changes
    // update without rewriting the queue.
    final saved = box.get(positionKey);
    if (saved is Map) {
      final at = songs.indexWhere(
        (song) => song['queueEntryId'] == saved['entry'],
      );
      if (at != -1) index = at;
    }
    final ids = songs.map((song) => song['queueEntryId']).toSet();
    final original = songsOf(data['original']);
    // Songs added while shuffled are in the queue only, as in the live queue.
    final validOriginal =
        original.isNotEmpty &&
        original.map((song) => song['queueEntryId']).toSet().length ==
            original.length &&
        original.every((song) => ids.contains(song['queueEntryId']));
    var position = Duration.zero;
    if (saved is Map &&
        saved['entry'] == songs[index]['queueEntryId'] &&
        saved['ms'] is int) {
      position = Duration(milliseconds: max(0, saved['ms'] as int));
      final duration = readMediaDuration(songs[index]['duration']);
      if (songs[index]['isLive'] == true ||
          (duration != null && position >= duration))
        position = Duration.zero;
    }
    return (
      songs: songs,
      original: validOriginal ? original : List<Map>.of(songs),
      index: index,
      position: position,
      keepGoing: data['keepGoing'] == true,
    );
  }

  Future<void> flush() async {
    _timer?.cancel();
    _timer = null;
    final pending = _pending;
    _pending = null;
    if (pending == null && !_unflushed) return;
    if (!Hive.isBoxOpen('userNoBackup')) {
      if (pending != null) _savedShape = null;
      return;
    }
    try {
      final box = Hive.box('userNoBackup');
      if (pending != null) {
        // Copied now, after the burst of changes, not on every call.
        await box.put(queueKey, {
          'version': 1,
          'songs': pending.songs.map(_song).toList(),
          'original': pending.original?.map(_song).toList(),
          'index': pending.index,
          'keepGoing': pending.keepGoing,
        });
      }
      _unflushed = false;
      await box.flush();
    } catch (error, stack) {
      _unflushed = true;
      // Forgotten, so the next change writes the queue again.
      if (pending != null) _savedShape = null;
      logger.log(
        'Could not remember playback queue',
        error: error,
        stackTrace: stack,
      );
    }
  }
}
