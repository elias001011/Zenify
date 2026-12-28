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

import 'dart:math';

const wrappedListeningStatsSchemaVersion = 2;

/// How many songs of the current month go with the stats that are backed up
/// and synced.
const wrappedCurrentMonthSongsLimit = 250;

/// How many songs of the current month this device keeps counting: the best
/// [wrappedCurrentMonthSongsLimit] are the stats that are backed up and
/// synced (see [splitCurrentMonthSongs]), the rest stay on the device, so a
/// month with more songs than that does not stop counting the new ones.
const wrappedWorkingSongsLimit = 4000;
const wrappedMonthlyHistorySongsLimit = 15;
const wrappedAnnualSongsLimit = 30;
const wrappedExpandedSongsLimit = wrappedAnnualSongsLimit;
const wrappedShareSongsLimit = 5;
const wrappedTopArtistsLimit = 5;
const wrappedAnnualRecapStartDay = 20;

const qualifiedListeningThreshold = Duration(seconds: 30);
const shortSongBoundary = Duration(seconds: 60);

Duration qualifiedPlaybackThreshold(Duration? duration) {
  if (duration == null || duration <= Duration.zero) {
    return qualifiedListeningThreshold;
  }

  if (duration < shortSongBoundary) {
    final halfDuration = Duration(milliseconds: duration.inMilliseconds ~/ 2);
    const minThreshold = Duration(milliseconds: 500);
    return halfDuration > minThreshold ? halfDuration : minThreshold;
  }

  return qualifiedListeningThreshold;
}

String listeningStatsMonthKey(DateTime date) =>
    '${date.year}-${date.month.toString().padLeft(2, '0')}';

/// A stretch of listening inside a single month, cut at the boundaries.
typedef ListeningIntervalSegment = ({DateTime start, DateTime end});

/// [start]..[end] cut at every month boundary it crosses, so each part is
/// credited to the month it was heard in instead of the month the interval
/// happened to be recorded in.
List<ListeningIntervalSegment> splitListeningInterval(
  DateTime start,
  DateTime end,
) {
  final segments = <ListeningIntervalSegment>[];
  var segmentStart = start;
  while (segmentStart.isBefore(end)) {
    final nextMonth = DateTime(segmentStart.year, segmentStart.month + 1);
    final segmentEnd = nextMonth.isBefore(end) ? nextMonth : end;
    segments.add((start: segmentStart, end: segmentEnd));
    segmentStart = segmentEnd;
  }
  return segments;
}

/// The date to normalize [source] as of for a credit heard at [listenedAt]:
/// never before the month the stats already call current, or crediting an
/// earlier month after the turn would move the current month into history
/// and drop it there.
DateTime statsDateNotBeforeCurrentMonth(
  Map<String, dynamic> source,
  DateTime listenedAt,
) {
  final currentMonth = _parseMonthKey(_readString(source['currentMonthKey']));
  if (currentMonth == null) return listenedAt;
  final listenedMonth = DateTime(listenedAt.year, listenedAt.month);
  return listenedMonth.isBefore(currentMonth) ? currentMonth : listenedAt;
}

int listeningStatsAnnualYear(DateTime date) =>
    date.month == DateTime.january ? date.year - 1 : date.year;

bool isListeningStatsAnnualWindow(DateTime date) {
  return date.month == DateTime.january ||
      date.month == DateTime.december ||
      (date.month == DateTime.november &&
          date.day >= wrappedAnnualRecapStartDay);
}

Map<String, dynamic> createEmptyListeningStats(
  int year, {
  String? currentMonthKey,
}) {
  final monthKey = currentMonthKey ?? listeningStatsMonthKey(DateTime(year));

  return {
    'schemaVersion': wrappedListeningStatsSchemaVersion,
    'year': year,
    'currentMonthKey': monthKey,
    'currentMonth': _createEmptyMonth(),
    'history': <String, dynamic>{},
  };
}

Map<String, dynamic> normalizeListeningStats(dynamic raw, DateTime now) {
  final currentMonthKey = listeningStatsMonthKey(now);
  if (raw is! Map) {
    return createEmptyListeningStats(
      now.year,
      currentMonthKey: currentMonthKey,
    );
  }

  final stats = Map<String, dynamic>.from(raw);
  var currentMonthKeyFromStats = _readString(stats['currentMonthKey']);
  if (_parseMonthKey(currentMonthKeyFromStats) == null) {
    currentMonthKeyFromStats = currentMonthKey;
  }

  var currentMonth = _normalizeMonth(stats['currentMonth']);
  var currentMonthFromHistory = _createEmptyMonth();
  final history = <String, dynamic>{};

  void absorbStoredMonth(String monthKey, dynamic value) {
    final parsedKey = _parseMonthKey(monthKey);
    if (parsedKey == null) return;

    final month = _normalizeMonth(value);
    if (!_hasMonthStats(month)) return;

    if (monthKey == currentMonthKey) {
      currentMonthFromHistory = _mergeMonthStats(
        currentMonthFromHistory,
        month,
        songLimit: wrappedWorkingSongsLimit,
      );
      return;
    }

    _storeHistoryMonth(history, monthKey, month);
  }

  _normalizeMonths(stats['history']).forEach(absorbStoredMonth);
  _normalizeMonths(stats['months']).forEach(absorbStoredMonth);

  if (currentMonthKeyFromStats != currentMonthKey) {
    _storeHistoryMonth(history, currentMonthKeyFromStats, currentMonth);
    currentMonthKeyFromStats = currentMonthKey;
    currentMonth = _createEmptyMonth();
  }

  currentMonth = _mergeMonthStats(
    currentMonth,
    currentMonthFromHistory,
    songLimit: wrappedWorkingSongsLimit,
  );

  final normalized = {
    if (stats['syncResetId'] is String) 'syncResetId': stats['syncResetId'],
    'schemaVersion': wrappedListeningStatsSchemaVersion,
    'year': now.year,
    'currentMonthKey': currentMonthKeyFromStats,
    'currentMonth': _trimmedMonth(
      currentMonth,
      songLimit: wrappedWorkingSongsLimit,
    ),
    'history': _retainedHistory(history, now),
  };

  return normalized;
}

Map<String, dynamic> applyListeningTimeDelta(
  Map<String, dynamic> source, {
  required Duration listenedDuration,
  required DateTime listenedAt,
}) {
  final seconds = listenedDuration.inSeconds;
  final stats = normalizeListeningStats(
    source,
    statsDateNotBeforeCurrentMonth(source, listenedAt),
  );
  if (seconds <= 0) return stats;

  final monthStats = _monthStatsForDelta(stats, listenedAt);
  monthStats['totalSeconds'] = _readInt(monthStats['totalSeconds']) + seconds;

  return _storeDeltaMonth(stats, listenedAt, monthStats);
}

Map<String, dynamic> applyListeningStatsDelta(
  Map<String, dynamic> source, {
  required Map song,
  required Duration listenedDuration,
  required DateTime listenedAt,
  required bool incrementPlayCount,
  bool countTotalSeconds = true,
}) {
  final seconds = listenedDuration.inSeconds;
  final stats = countTotalSeconds
      ? applyListeningTimeDelta(
          source,
          listenedDuration: listenedDuration,
          listenedAt: listenedAt,
        )
      : normalizeListeningStats(
          source,
          statsDateNotBeforeCurrentMonth(source, listenedAt),
        );

  if (seconds <= 0 && !incrementPlayCount) return stats;

  final ytid = song['ytid']?.toString();
  if (ytid == null || ytid.isEmpty) return stats;

  final monthStats = _monthStatsForDelta(stats, listenedAt);
  _upsertSongStats(
    monthStats['songs'] as Map<String, dynamic>,
    song,
    seconds,
    listenedAt,
    incrementPlayCount: incrementPlayCount,
  );

  return _storeDeltaMonth(stats, listenedAt, monthStats, keep: ytid);
}

Map<String, dynamic> _monthStatsForDelta(
  Map<String, dynamic> stats,
  DateTime listenedAt,
) {
  final currentMonthKey = stats['currentMonthKey']?.toString();
  final listenedMonthKey = listeningStatsMonthKey(listenedAt);
  final writesToCurrentMonth = currentMonthKey == listenedMonthKey;
  return writesToCurrentMonth
      ? _normalizeMonth(stats['currentMonth'])
      : _normalizeMonth(_normalizeMap(stats['history'])[listenedMonthKey]);
}

/// [keep] is the song being written; a full month never drops it.
Map<String, dynamic> _storeDeltaMonth(
  Map<String, dynamic> stats,
  DateTime listenedAt,
  Map<String, dynamic> monthStats, {
  String? keep,
}) {
  final currentMonthKey = stats['currentMonthKey']?.toString();
  final listenedMonthKey = listeningStatsMonthKey(listenedAt);
  final writesToCurrentMonth = currentMonthKey == listenedMonthKey;
  final songLimit = writesToCurrentMonth
      ? wrappedWorkingSongsLimit
      : wrappedMonthlyHistorySongsLimit;
  final trimmedMonth = _trimmedMonth(
    monthStats,
    songLimit: songLimit,
    keep: keep,
  );

  if (writesToCurrentMonth) {
    stats['currentMonth'] = trimmedMonth;
  } else {
    final history = _normalizeMap(stats['history']);
    final writtenMonth = _trimmedMonth(
      trimmedMonth,
      songLimit: wrappedMonthlyHistorySongsLimit,
      keep: keep,
    );
    history[listenedMonthKey] = writtenMonth;
    // Re-pin the just-written month: retention is evaluated as of listenedAt,
    // under which this month isn't "before" now and would otherwise be pruned.
    // Crediting an earlier month after the turn retains as of the current
    // month instead, so the months between are not pruned either.
    final retained = _retainedHistory(
      history,
      statsDateNotBeforeCurrentMonth(stats, listenedAt),
    )..[listenedMonthKey] = writtenMonth;
    stats['history'] = retained;
  }

  return stats;
}

List<Map<String, dynamic>> annualListeningSongsFromMonths(
  Map<String, dynamic> months, {
  int limit = wrappedExpandedSongsLimit,
}) {
  final songs = <String, dynamic>{};

  for (final month in months.values) {
    final monthSongs = _normalizeMap(_normalizeMonth(month)['songs']);
    for (final entry in monthSongs.entries) {
      final ytid = entry.key;
      final source = _normalizeMap(entry.value);
      final existing = _normalizeMap(songs[ytid]);
      if (existing.isEmpty) {
        songs[ytid] = Map<String, dynamic>.from(source);
        continue;
      }

      existing['seconds'] =
          _readInt(existing['seconds']) + _readInt(source['seconds']);
      existing['playCount'] =
          _readInt(existing['playCount']) + _readInt(source['playCount']);
      existing['listeningCount'] = existing['playCount'];
      if (_readDate(source['lastPlayed'])
          .isAfter(_readDate(existing['lastPlayed']))) {
        _copyLatestSongMetadata(existing, source);
      }
      songs[ytid] = existing;
    }
  }

  return sortedListeningSongs(songs, limit: limit);
}

Map<String, dynamic> annualListeningMonthsFromStats(
  Map<String, dynamic> source,
  DateTime now,
) {
  final stats = normalizeListeningStats(source, now);
  final recapYear = listeningStatsAnnualYear(now);
  final months = <String, dynamic>{};

  final history = _normalizeMap(stats['history']);
  for (final entry in history.entries) {
    final parsed = _parseMonthKey(entry.key);
    if (parsed?.year != recapYear) continue;
    final month = _normalizeMonth(entry.value);
    if (_hasMonthStats(month)) months[entry.key] = month;
  }

  final currentMonthKey = stats['currentMonthKey']?.toString() ?? '';
  final currentMonthDate = _parseMonthKey(currentMonthKey);
  if (currentMonthDate?.year == recapYear) {
    final currentMonth = _normalizeMonth(stats['currentMonth']);
    if (_hasMonthStats(currentMonth)) {
      months[currentMonthKey] = currentMonth;
    }
  }

  return months;
}

int annualTotalSecondsFromStats(Map<String, dynamic> source, DateTime now) {
  final months = annualListeningMonthsFromStats(source, now);
  return months.values.fold<int>(
    0,
    (total, month) => total + monthTotalSeconds(_normalizeMap(month)),
  );
}

bool hasDisplayableAnnualListeningStats(
  Map<String, dynamic> source,
  DateTime now,
) {
  final months = annualListeningMonthsFromStats(source, now);
  final totalSeconds = months.values.fold<int>(
    0,
    (total, month) => total + monthTotalSeconds(_normalizeMap(month)),
  );
  if (totalSeconds >= Duration.secondsPerMinute) return true;

  return annualListeningSongsFromMonths(months, limit: 1).isNotEmpty;
}

List<String> visibleListeningStatsMonthKeys(
  Map<String, dynamic> source,
  DateTime now,
) {
  final stats = normalizeListeningStats(source, now);
  final keys = <String>[];
  final currentMonthKey = stats['currentMonthKey']?.toString() ?? '';
  final currentMonth = _normalizeMonth(stats['currentMonth']);
  if (hasDisplayableListeningStats(currentMonth)) keys.add(currentMonthKey);

  final history = _normalizeMap(stats['history']);
  for (final entry in history.entries) {
    if (!_shouldRetainHistoryMonth(entry.key, now)) continue;
    final month = _normalizeMonth(entry.value);
    if (hasDisplayableListeningStats(month)) keys.add(entry.key);
  }

  return keys..sort((a, b) => b.compareTo(a));
}

List<Map<String, dynamic>> sortedListeningSongs(
  Map<String, dynamic>? songs, {
  int limit = wrappedExpandedSongsLimit,
}) {
  if (songs == null || songs.isEmpty) return const [];

  final values =
      songs.values.whereType<Map>().map(Map<String, dynamic>.from).toList()
        ..sort(_compareSongStats);

  return values.take(limit).toList();
}

/// What to call a credited artist whose songs credit [topCredit] most:
/// the shortest credit in the group that the top line itself contains,
/// which is the solo one ('Anitta' inside 'Anitta & Pedro Sampaio').
/// A group heard only in collaborations keeps its most heard line: the
/// shortest credit there is another collaboration, heard less.
String creditedArtistName(String topCredit, Iterable<String> credits) {
  var name = topCredit;
  for (final credit in credits) {
    final trimmed = credit.trim();
    if (trimmed.isEmpty || trimmed.length >= name.length) continue;
    // Whole words only: 'Ana' is not inside 'Anitta & Pedro'.
    final contained = RegExp(
      r'(^|[^\p{L}\p{N}])' + RegExp.escape(trimmed) + r'($|[^\p{L}\p{N}])',
      caseSensitive: false,
      unicode: true,
    ).hasMatch(topCredit);
    if (contained) name = trimmed;
  }
  return name;
}

/// The credited artist id behind each artist name in [songs], keyed by
/// the name lowercased, for songs stored without one: a song credited
/// only 'Anitta' (heard from search or a playlist) belongs with the
/// credited Anitta group (from Moods or her page), not beside it as a
/// second Anitta. A name two credited artists share maps to neither:
/// which of them a song without an id belongs to cannot be told, so it
/// stays grouped by its name.
Map<String, String> creditedArtistIdsByName(
  Iterable<Map<String, dynamic>> songs,
) {
  final byId = <String, List<Map<String, dynamic>>>{};
  for (final song in songs) {
    final name = _readString(song['artist']).trim();
    final id = _readString(song['creditedArtistId']).trim();
    if (name.isEmpty || id.isEmpty) continue;
    byId.putIfAbsent(id, () => []).add(song);
  }

  final byName = <String, String>{};
  final shared = <String>{};
  for (final entry in byId.entries) {
    final group = entry.value..sort(_compareSongStats);
    final name = creditedArtistName(_readString(group.first['artist']).trim(), [
      for (final song in group) _readString(song['artist']),
    ]).toLowerCase();
    if (byName.containsKey(name)) {
      shared.add(name);
    } else {
      byName[name] = entry.key;
    }
  }
  byName.removeWhere((name, _) => shared.contains(name));
  return byName;
}

/// An artist's share of a listening period, worked out from its songs.
typedef ListeningArtist = ({
  String name,
  String? id,
  int seconds,
  int songCount,

  /// The artist's most played song, for its artwork.
  Map<String, dynamic> topSong,
});

/// The most listened artists in [songs] (song stats). Time listened counts,
/// boosted by how many different songs of the artist were played, so one
/// song on repeat does not outrank an artist heard across many.
List<ListeningArtist> topListeningArtists(
  Iterable<Map<String, dynamic>> songs, {
  int limit = wrappedTopArtistsLimit,
}) {
  final eligible = [
    for (final song in songs)
      if (_readString(song['artist']).trim().isNotEmpty &&
          _readInt(song['seconds']) > 0)
        song,
  ];
  final creditedIds = creditedArtistIdsByName(eligible);
  final byArtist = <(String?, String?), List<Map<String, dynamic>>>{};
  for (final song in eligible) {
    final name = _readString(song['artist']).trim();
    final storedId = _readString(song['creditedArtistId']).trim();
    // A song without a credited id joins the credited group of its
    // name; without one, it stays grouped by its name, whatever its
    // case: "ANITTA" and "Anitta" are one artist here.
    final id = storedId.isEmpty
        ? creditedIds[name.toLowerCase()] ?? ''
        : storedId;
    final key = id.isEmpty ? (null, name.toLowerCase()) : (id, null);
    byArtist.putIfAbsent(key, () => []).add(song);
  }

  final artists = <ListeningArtist>[];
  for (final entry in byArtist.entries) {
    final songs = entry.value..sort(_compareSongStats);
    final top = songs.first;
    // A credited group is one artist, but a collaboration's artist field
    // is the whole credit line ('A & B'). Artwork still comes from the
    // top song.
    final topCredit = _readString(top['artist']).trim();
    final name = entry.key.$1 == null
        ? topCredit
        : creditedArtistName(topCredit, [
            for (final song in songs) _readString(song['artist']),
          ]);
    artists.add((
      name: name,
      id: entry.key.$1,
      seconds: songs.fold<int>(
        0,
        (sum, song) => sum + _readInt(song['seconds']),
      ),
      songCount: songs.length,
      topSong: top,
    ));
  }
  double score(ListeningArtist artist) =>
      artist.seconds * sqrt(artist.songCount);
  artists.sort((a, b) => score(b).compareTo(score(a)));
  return artists.take(limit).toList();
}

int monthTotalSeconds(Map<String, dynamic>? monthStats) {
  if (monthStats == null) return 0;
  return _readInt(monthStats['totalSeconds']);
}

bool hasDisplayableListeningStats(Map<String, dynamic>? monthStats) {
  final month = _normalizeMonth(monthStats);
  return monthTotalSeconds(month) >= Duration.secondsPerMinute ||
      _hasQualifiedSongStats(month);
}

int listeningStatsDisplayMinutes(
  int seconds, {
  bool hasQualifiedSongs = false,
}) {
  if (seconds < Duration.secondsPerMinute) {
    return hasQualifiedSongs ? 1 : 0;
  }

  return seconds ~/ Duration.secondsPerMinute;
}

int monthDisplayMinutes(Map<String, dynamic>? monthStats) {
  final month = _normalizeMonth(monthStats);
  return listeningStatsDisplayMinutes(
    monthTotalSeconds(month),
    hasQualifiedSongs: _hasQualifiedSongStats(month),
  );
}

Map<String, dynamic> _createEmptyMonth() => {
  'totalSeconds': 0,
  'songs': <String, dynamic>{},
};

Map<String, dynamic> _normalizeMonths(dynamic raw) {
  final months = _normalizeMap(raw);
  return months.map((key, value) => MapEntry(key, _normalizeMonth(value)));
}

Map<String, dynamic> _normalizeMonth(dynamic raw) {
  final month = _normalizeMap(raw);
  return {
    'totalSeconds': _readInt(month['totalSeconds']),
    'songs': _normalizeMap(month['songs']),
  };
}

Map<String, dynamic> _mergeMonthStats(
  Map<String, dynamic> target,
  Map<String, dynamic> source, {
  required int songLimit,
}) {
  final merged = _normalizeMonth(target);
  final sourceMonth = _normalizeMonth(source);

  merged['totalSeconds'] =
      _readInt(merged['totalSeconds']) + _readInt(sourceMonth['totalSeconds']);

  final mergedSongs = _normalizeMap(merged['songs']);
  final sourceSongs = _normalizeMap(sourceMonth['songs']);
  for (final entry in sourceSongs.entries) {
    final ytid = entry.key;
    final sourceSong = _normalizeMap(entry.value);
    if (sourceSong.isEmpty) continue;

    final existing = _normalizeMap(mergedSongs[ytid]);
    if (existing.isEmpty) {
      mergedSongs[ytid] = Map<String, dynamic>.from(sourceSong);
      continue;
    }

    existing['seconds'] =
        _readInt(existing['seconds']) + _readInt(sourceSong['seconds']);
    existing['playCount'] =
        _readInt(existing['playCount']) + _readInt(sourceSong['playCount']);
    existing['listeningCount'] = existing['playCount'];

    if (_readDate(sourceSong['lastPlayed'])
        .isAfter(_readDate(existing['lastPlayed']))) {
      _copyLatestSongMetadata(existing, sourceSong);
    }

    mergedSongs[ytid] = existing;
  }

  merged['songs'] = mergedSongs;
  return _trimmedMonth(merged, songLimit: songLimit);
}

Map<String, dynamic> _normalizeMap(dynamic raw) {
  if (raw is! Map) return <String, dynamic>{};
  return raw.map((key, value) => MapEntry(key.toString(), value));
}

void _upsertSongStats(
  Map<String, dynamic> songs,
  Map song,
  int seconds,
  DateTime listenedAt, {
  required bool incrementPlayCount,
}) {
  final ytid = song['ytid']?.toString();
  if (ytid == null || ytid.isEmpty) return;

  final entry = _normalizeMap(songs[ytid]);
  entry
    ..['ytid'] = ytid
    ..['title'] = _readString(song['title'], fallback: entry['title'])
    ..['artist'] = _readString(song['artist'], fallback: entry['artist'])
    ..['image'] = _readString(song['image'], fallback: entry['image'])
    ..['lowResImage'] = _readString(
      song['lowResImage'],
      fallback: entry['lowResImage'],
    )
    ..['highResImage'] = _readString(
      song['highResImage'],
      fallback: entry['highResImage'],
    )
    // Both spellings are intentional and load-bearing: the app stores the
    // offline artwork path as 'artworkPath' in most places but as 'artWorkPath'
    // in MediaItem extras (see mediaitem.dart / song_artwork.dart). Keep both so
    // a recap song retains its offline cover whichever spelling fed it in.
    ..['artworkPath'] = _readString(
      song['artworkPath'],
      fallback: entry['artworkPath'],
    )
    ..['artWorkPath'] = _readString(
      song['artWorkPath'],
      fallback: entry['artWorkPath'],
    )
    ..['seconds'] = _readInt(entry['seconds']) + seconds
    ..['playCount'] =
        _readInt(entry['playCount']) + (incrementPlayCount ? 1 : 0)
    ..['lastPlayed'] = listenedAt.toIso8601String();

  if (song['creditedArtistId'] case final String id when id.isNotEmpty) {
    entry['creditedArtistId'] = id;
  }

  final duration = _readPersistableDuration(
    song['duration'] ?? entry['duration'],
  );
  if (duration != null) entry['duration'] = duration;

  entry['listeningCount'] = entry['playCount'];
  songs[ytid] = entry;
}

Map<String, dynamic> _trimmedMonth(
  Map<String, dynamic> month, {
  required int songLimit,
  String? keep,
}) {
  final normalized = _normalizeMonth(month);
  final songs = _normalizeMap(normalized['songs'])
    ..removeWhere((_, value) {
      final song = _normalizeMap(value);
      // Seconds with no play of their own stay: a play that qualified in
      // the month before still leaves the listening heard in this one.
      // Only an entry with neither ever counted goes.
      return _readInt(song['playCount']) <= 0 && _readInt(song['seconds']) <= 0;
    });
  _trimSongs(songs, songLimit, keep: keep);
  normalized['songs'] = songs;
  return normalized;
}

/// The stats for storing: the current month with only the best [limit] songs
/// (what is backed up and synced), and the others as `extra`, to be kept on
/// the device alone and given back with [withExtraSongs].
({Map<String, dynamic> stats, Map<String, dynamic> extra})
splitCurrentMonthSongs(
  Map<String, dynamic> stats, {
  int limit = wrappedCurrentMonthSongsLimit,
}) {
  final month = _normalizeMonth(stats['currentMonth']);
  final songs = _normalizeMap(month['songs']);
  if (songs.length <= limit) return (stats: stats, extra: const {});

  final ranked = songs.entries.toList()
    ..sort(
      (a, b) =>
          _compareSongStats(_normalizeMap(a.value), _normalizeMap(b.value)),
    );
  return (
    stats: {
      ...stats,
      'currentMonth': {
        ...month,
        'songs': {
          for (final entry in ranked.take(limit)) entry.key: entry.value,
        },
      },
    },
    extra: {for (final entry in ranked.skip(limit)) entry.key: entry.value},
  );
}

/// [stats] with the [extra] songs of its current month given back: those it
/// does not have already, as it may have newer figures for the others.
Map<String, dynamic> withExtraSongs(
  Map<String, dynamic> stats,
  Map<String, dynamic> extra,
) {
  final month = _normalizeMonth(stats['currentMonth']);
  final songs = _normalizeMap(month['songs']);
  final missing = {
    for (final entry in extra.entries)
      if (!songs.containsKey(entry.key)) entry.key: entry.value,
  };
  if (missing.isEmpty) return stats;
  return {
    ...stats,
    'currentMonth': {
      ...month,
      'songs': _trimmedMonth({
        ...month,
        'songs': {...songs, ...missing},
      }, songLimit: wrappedWorkingSongsLimit)['songs'],
    },
  };
}

void _trimSongs(Map<String, dynamic> songs, int limit, {String? keep}) {
  if (songs.length <= limit) return;

  final entries = songs.entries.toList()
    ..sort((a, b) {
      final aMap = _normalizeMap(a.value);
      final bMap = _normalizeMap(b.value);
      return _compareSongStats(aMap, bMap);
    });

  final kept = entries.take(limit).toList();
  final protected = keep == null ? null : songs[keep];
  if (protected != null && !kept.any((entry) => entry.key == keep)) {
    // The least listened of the others makes room.
    kept
      ..removeLast()
      ..add(MapEntry(keep!, protected));
  }

  songs
    ..clear()
    ..addEntries(kept);
}

void _storeHistoryMonth(
  Map<String, dynamic> history,
  String monthKey,
  Map<String, dynamic> month,
) {
  if (_parseMonthKey(monthKey) == null) return;
  if (!_hasMonthStats(month)) return;

  final existing = _normalizeMonth(history[monthKey]);
  history[monthKey] = _mergeMonthStats(
    existing,
    month,
    songLimit: wrappedMonthlyHistorySongsLimit,
  );
}

Map<String, dynamic> _retainedHistory(
  Map<String, dynamic> history,
  DateTime now,
) {
  final retained = <String, dynamic>{};

  for (final entry in history.entries) {
    if (!_shouldRetainHistoryMonth(entry.key, now)) continue;
    final month = _trimmedMonth(
      _normalizeMonth(entry.value),
      songLimit: wrappedMonthlyHistorySongsLimit,
    );
    if (_hasMonthStats(month)) retained[entry.key] = month;
  }

  return retained;
}

// A history month is kept on disk (and shown in the UI) only while it stays
// relevant: earlier months of the current year, plus — during January — the
// whole previous year so its annual recap is still available. Anything older is
// dropped on the next normalize (e.g. in February the prior year is pruned),
// which bounds stored history and the backup to ~13 months. Retention and
// visibility deliberately share this one rule: a pruned month can't be shown.
bool _shouldRetainHistoryMonth(String monthKey, DateTime now) {
  final parsed = _parseMonthKey(monthKey);
  if (parsed == null) return false;

  if (parsed.year == now.year) return parsed.month < now.month;
  return now.month == DateTime.january && parsed.year == now.year - 1;
}

bool _hasMonthStats(Map<String, dynamic> month) {
  return _readInt(month['totalSeconds']) > 0;
}

bool _hasQualifiedSongStats(Map<String, dynamic> month) {
  final songs = _normalizeMap(month['songs']);
  return songs.values.any((value) {
    final song = _normalizeMap(value);
    return _readInt(song['playCount']) > 0;
  });
}

DateTime? _parseMonthKey(String monthKey) {
  final parts = monthKey.split('-');
  if (parts.length != 2) return null;

  final year = int.tryParse(parts[0]);
  final month = int.tryParse(parts[1]);
  if (year == null || month == null) return null;
  if (month < DateTime.january || month > DateTime.december) return null;

  return DateTime(year, month);
}

void _copyLatestSongMetadata(
  Map<String, dynamic> target,
  Map<String, dynamic> source,
) {
  target
    ..['title'] = _readString(source['title'], fallback: target['title'])
    ..['artist'] = _readString(source['artist'], fallback: target['artist'])
    ..['image'] = _readString(source['image'], fallback: target['image'])
    ..['lowResImage'] = _readString(
      source['lowResImage'],
      fallback: target['lowResImage'],
    )
    ..['highResImage'] = _readString(
      source['highResImage'],
      fallback: target['highResImage'],
    )
    ..['artworkPath'] = _readString(
      source['artworkPath'],
      fallback: target['artworkPath'],
    )
    ..['artWorkPath'] = _readString(
      source['artWorkPath'],
      fallback: target['artWorkPath'],
    )
    ..['lastPlayed'] = source['lastPlayed'];

  if (source['creditedArtistId'] case final String id when id.isNotEmpty) {
    target['creditedArtistId'] = id;
  }

  final duration = _readPersistableDuration(source['duration']);
  if (duration != null) target['duration'] = duration;
}

int _compareSongStats(Map<String, dynamic> a, Map<String, dynamic> b) {
  final playComparison = _readInt(b['playCount'])
      .compareTo(_readInt(a['playCount']));
  if (playComparison != 0) return playComparison;

  final secondsComparison = _readInt(b['seconds'])
      .compareTo(_readInt(a['seconds']));
  if (secondsComparison != 0) return secondsComparison;

  return _readDate(b['lastPlayed']).compareTo(_readDate(a['lastPlayed']));
}

int _readInt(dynamic value, {int fallback = 0}) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  return int.tryParse(value?.toString() ?? '') ?? fallback;
}

String _readString(dynamic value, {dynamic fallback}) {
  final text = value?.toString();
  if (text != null && text.isNotEmpty) return text;
  return fallback?.toString() ?? '';
}

dynamic _readPersistableDuration(dynamic value) {
  if (value == null) return null;
  if (value is String || value is int || value is double) return value;
  if (value is Duration) return value.inSeconds;
  return value.toString();
}

DateTime _readDate(dynamic value) {
  if (value is DateTime) return value;
  return DateTime.tryParse(value?.toString() ?? '') ??
      DateTime.fromMillisecondsSinceEpoch(0);
}
