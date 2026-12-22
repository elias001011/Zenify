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

import 'package:musify/utilities/listening_stats_utils.dart';

const wrappedTopLimit = 5;

class WrappedSongStat {
  WrappedSongStat(this.song)
    : plays = _readInt(song['playCount']),
      seconds = _readInt(song['seconds']);

  final Map<String, dynamic> song;
  final int plays;
  final int seconds;
}

class WrappedArtistStat {
  WrappedArtistStat(this.name);

  /// The artist's name: for a credited group, the solo credit inside its
  /// most played credit line, or that line when there is none.
  String name;
  int plays = 0;
  int seconds = 0;
}

enum WrappedRepeatLevel { takeover, clearFavorite, neckAndNeck, soloFavorite }

class WrappedSummary {
  const WrappedSummary({
    required this.year,
    required this.totalSeconds,
    required this.topSongs,
    required this.topArtists,
    required this.topSongByMonth,
    required this.topMonth,
  });

  final int year;
  final int totalSeconds;
  final List<WrappedSongStat> topSongs;
  final List<WrappedArtistStat> topArtists;

  /// Month number (1-12) to that month's most played song.
  final Map<int, WrappedSongStat> topSongByMonth;

  /// Month number (1-12) with the most listening time, or null.
  final int? topMonth;

  int get totalMinutes => totalSeconds ~/ Duration.secondsPerMinute;

  bool get isEmpty => topSongs.isEmpty;

  WrappedRepeatLevel get repeatLevel {
    if (topSongs.length < 2 || topSongs[1].plays <= 0) {
      return WrappedRepeatLevel.soloFavorite;
    }

    final topPlays = topSongs.first.plays;
    final runnerUpPlays = topSongs[1].plays;
    if (topPlays == runnerUpPlays) return WrappedRepeatLevel.neckAndNeck;
    if (topPlays >= runnerUpPlays * 2) return WrappedRepeatLevel.takeover;
    return WrappedRepeatLevel.clearFavorite;
  }

  int get topSongMonthCount {
    if (topSongs.isEmpty) return 0;
    final songId = topSongs.first.song['ytid']?.toString();
    if (songId == null || songId.isEmpty) return 0;

    return topSongByMonth.values
        .where((song) => song.song['ytid']?.toString() == songId)
        .length;
  }
}

/// Builds the yearly Wrapped from the Time Machine months of [year]
/// (month key such as `2026-03` to that month's stats).
///
/// Finished months only keep their top songs, so artists are ranked from
/// those songs, which is what decides the top anyway.
WrappedSummary buildWrappedSummary(
  Map<String, dynamic> months,
  int year, {
  int limit = wrappedTopLimit,

  /// Artists in the annual recap's order, each with the credited id
  /// behind it when it has one. When given, the Wrapped follows it
  /// instead of ranking by plays, so the two never disagree on the
  /// most listened artist; plays shown stay the Wrapped's own. The
  /// id tells two credited artists who share a name apart: by name
  /// alone both would take the first one's rank, ahead of whoever
  /// the recap lists between them.
  List<({String name, String? id})> artistOrder = const [],
}) {
  final artists = <String, WrappedArtistStat>{};
  // Each credited group's credit lines and its most played one, to name
  // the group the way the recap does (see creditedArtistName).
  final credits = <String, ({Set<String> lines, String top, int plays})>{};
  final topSongByMonth = <int, WrappedSongStat>{};
  var totalSeconds = 0;
  int? topMonth;
  var topMonthSeconds = 0;
  final yearMonths = <String, dynamic>{};

  for (final entry in months.entries) {
    final parts = entry.key.split('-');
    final keyYear = parts.length == 2 ? int.tryParse(parts.first) : null;
    final month = parts.length == 2 ? int.tryParse(parts.last) : null;
    if (keyYear != year || month == null || month < 1 || month > 12) continue;

    final stats = entry.value is Map
        ? Map<String, dynamic>.from(entry.value as Map)
        : null;
    if (stats == null) continue;
    yearMonths[entry.key] = stats;

    final seconds = monthTotalSeconds(stats);
    totalSeconds += seconds;
    if (seconds > topMonthSeconds) {
      topMonth = month;
      topMonthSeconds = seconds;
    }

    final songs = sortedListeningSongs(
      stats['songs'] is Map
          ? Map<String, dynamic>.from(stats['songs'] as Map)
          : null,
      limit: 1,
    );
    if (songs.isNotEmpty) topSongByMonth[month] = WrappedSongStat(songs.first);
  }

  // Artists are summed over the annual recap's own list (its 250 songs,
  // each song already merged across months), not month by month: a song
  // heard before credited ids were stored and again after would
  // otherwise list its artist twice, plays split between the months.
  // An artist spread over many songs below a month's top 30 is the
  // recap's number one and must be here for artistOrder to place.
  final annualSongs = annualListeningSongsFromMonths(
    yearMonths,
    limit: wrappedCurrentMonthSongsLimit,
  );
  final creditedIds = creditedArtistIdsByName(annualSongs);
  for (final song in annualSongs) {
    final artist = song['artist']?.toString().trim() ?? '';
    if (artist.isEmpty) continue;
    // Group by the credited artist like the annual recap does, so a
    // collaboration counts toward her instead of listing 'Anitta' at
    // 2 plays beside 'Anitta & Pedro Sampaio' at 50. A song without a
    // credited id joins the credited group of its name; without one,
    // it stays grouped by its name.
    final storedId = song['creditedArtistId']?.toString().trim() ?? '';
    final creditedId = storedId.isEmpty
        ? creditedIds[artist.toLowerCase()] ?? ''
        : storedId;
    final key = creditedId.isEmpty
        ? 'name:${artist.toLowerCase()}'
        : 'credited:$creditedId';
    final stat = artists.putIfAbsent(key, () => WrappedArtistStat(artist));
    if (storedId.isNotEmpty) {
      final plays = _readInt(song['playCount']);
      final group = credits[key];
      credits[key] = (
        lines: {...?group?.lines, artist},
        top: group == null || plays > group.plays ? artist : group.top,
        plays: group == null || plays > group.plays ? plays : group.plays,
      );
    }
    stat
      ..plays += _readInt(song['playCount'])
      ..seconds += _readInt(song['seconds']);
  }

  for (final entry in credits.entries) {
    artists[entry.key]!.name = creditedArtistName(
      entry.value.top,
      entry.value.lines,
    );
  }

  final order = <String, int>{};
  for (var i = 0; i < artistOrder.length; i++) {
    final artist = artistOrder[i];
    final id = artist.id?.trim() ?? '';
    // The same key the songs above grouped by, so a credited group
    // matches its own recap entry and no namesake's.
    final key = id.isEmpty
        ? 'name:${artist.name.trim().toLowerCase()}'
        : 'credited:$id';
    order.putIfAbsent(key, () => i);
  }
  final rankedArtists = artists.entries.toList()
    ..sort((a, b) {
      final byOrder = (order[a.key] ?? order.length).compareTo(
        order[b.key] ?? order.length,
      );
      if (byOrder != 0) return byOrder;
      final byPlays = b.value.plays.compareTo(a.value.plays);
      return byPlays != 0
          ? byPlays
          : b.value.seconds.compareTo(a.value.seconds);
    });

  return WrappedSummary(
    year: year,
    totalSeconds: totalSeconds,
    topSongs: annualSongs.take(limit).map(WrappedSongStat.new).toList(),
    topArtists: rankedArtists.take(limit).map((e) => e.value).toList(),
    topSongByMonth: topSongByMonth,
    topMonth: topMonth,
  );
}

int _readInt(dynamic value) =>
    value is int ? value : int.tryParse(value?.toString() ?? '') ?? 0;
