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
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/widgets.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:http/http.dart' as http;
import 'package:musify/constants/clients.dart';
import 'package:musify/main.dart' show logger;
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/download_manager.dart';
import 'package:musify/services/io_service.dart';
import 'package:musify/services/local_files_service.dart';
import 'package:musify/services/lyrics_manager.dart';
import 'package:musify/services/playlist_download_service.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/services/proxy_manager.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/services/unavailable_songs.dart';
import 'package:musify/utilities/app_utils.dart';
import 'package:musify/utilities/formatter.dart';
import 'package:musify/utilities/map_utils.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

const _autoPickMaxDuration = Duration(minutes: 8);
const _autoPickMinDuration = Duration(seconds: 30);

List globalSongs = [];

ValueNotifier<List> userLikedSongsList = ValueNotifier<List>(
  Hive.box('user').get('likedSongs', defaultValue: []),
);

ValueNotifier<List<String>> userLikedRadioStations =
    ValueNotifier<List<String>>(
      List<String>.from(
        Hive.box('user').get('likedRadioStations', defaultValue: []),
      ),
    );

ValueNotifier<List> userRecentlyPlayed = ValueNotifier<List>(
  Hive.box('user').get('recentlyPlayedSongs', defaultValue: []),
);
ValueNotifier<List> userOfflineSongs = ValueNotifier<List>(
  Hive.box('userNoBackup').get('offlineSongs', defaultValue: []),
);

Set<String> _songIds(Iterable songs) =>
    songs.whereType<Map>().map(songYtid).whereType<String>().toSet();

/// The ids of a song list, indexed on the first ask after the list
/// changes, like [offlineArtworkPath]. A listener keeping the set fresh
/// runs in registration order, so whoever registered first would read
/// the set from before the change: the notification heart stayed one
/// tap behind. Checking the list on read cannot be late.
class _SongIdIndex {
  List? _indexedFrom;
  Set<String> _ids = const {};

  Set<String> of(List songs) {
    if (!identical(songs, _indexedFrom)) {
      _indexedFrom = songs;
      _ids = _songIds(songs);
    }
    return _ids;
  }
}

final _likedSongIdIndex = _SongIdIndex();
final _offlineSongIdIndex = _SongIdIndex();
final _offlineArtworkPaths = <String, String>{};
List? _offlineArtworkIndexedFrom;

/// The downloaded cover of a downloaded song. A list keeps its own copy of
/// a song, made before the download, so rows ask the download instead. The
/// index is made on the first ask after the downloads change.
String? offlineArtworkPath(Object? ytid) {
  final songs = userOfflineSongs.value;
  if (!identical(songs, _offlineArtworkIndexedFrom)) {
    _offlineArtworkIndexedFrom = songs;
    _offlineArtworkPaths.clear();
    for (final song in songs.whereType<Map>()) {
      final id = songYtid(song);
      final path = song['artworkPath'];
      if (id != null && path is String && path.isNotEmpty) {
        _offlineArtworkPaths[id] = path;
      }
    }
  }
  return _offlineArtworkPaths[ytid];
}

var _songLikeUpdateToken = 0;
final _latestSongLikeUpdateTokens = <String, int>{};

void reloadSongLibraryStateFromStorage() {
  final userBox = Hive.box('user');
  userLikedRadioStations.value = List<String>.from(
    userBox.get('likedRadioStations', defaultValue: []),
  );
  userLikedSongsList.value = List.from(
    userBox.get('likedSongs', defaultValue: []),
  );
  userRecentlyPlayed.value = List.from(
    userBox.get('recentlyPlayedSongs', defaultValue: []),
  );
}

// Timeouts and durations used across manifest fetching and cache validation.
const Duration _manifestTimeout = Duration(seconds: 30);
const Duration _cacheValidationDuration = Duration(hours: 1);
const Duration _urlValidationTimeout = Duration(seconds: 3);
const Duration _urlExpiryMargin = Duration(minutes: 1);

// Suffix of the cache entry holding the headers that belong to a cached URL.
const String _streamHeadersSuffix = '_headers';

/// Whether another address could get what this one was refused: a refused
/// stream (a 403 is a plain [YoutubeExplodeException]), a limit, a block, a
/// video closed to this country, a bot check. Only a video that is removed or
/// restricted for everyone is not worth it: it fails the same through any
/// proxy.
bool _proxyMayHelp(Exception error) =>
    error is! VideoUnplayableException || isDeviceBlock(error);

/// Fetches a stream manifest for a song, honoring proxy settings.
Future<StreamManifestWithHeaders?> _fetchStreamManifest(String songId) async {
  if (useProxy.value) {
    return ProxyManager().getSongManifest(songId).timeout(_manifestTimeout);
  }

  try {
    return await getManifestWithFallback(
      ytClient,
      songId,
      timeout: _manifestTimeout,
    );
  } on Exception catch (error, stackTrace) {
    // A removed or restricted video fails the same way through any proxy;
    // trying several only costs half a minute per song.
    if (!_proxyMayHelp(error)) rethrow;
    logger.log(
      'Direct stream lookup failed for $songId; trying proxy fallback',
      error: error,
      stackTrace: stackTrace,
    );
    try {
      final manifest = await ProxyManager()
          .getSongManifestViaProxy(songId)
          .timeout(_manifestTimeout);
      if (manifest != null) return manifest;
    } catch (_) {
      // Only a second chance: the direct error is the one that tells why.
    }
    Error.throwWithStackTrace(error, stackTrace);
  }
}

/// Where stream manifests come from.
@visibleForTesting
var manifestOf = _fetchStreamManifest;

/// Where a manifest carrying progressive muxed streams comes from, for
/// casting to a DLNA TV. Its own lookup, not the proxy manifest path:
/// that resolves through the playback clients, which serve no muxed
/// stream, and a refused muxed lookup only falls back to those. The
/// wait is bounded well inside a cast load's own timeout, so a slow
/// lookup falls back instead of failing the connection.
@visibleForTesting
var muxedManifestOf = (String songId) =>
    getMuxedManifest(ytClient, songId, timeout: const Duration(seconds: 8));

typedef ResolvedSongStream = ({String url, Map<String, String>? headers});

final Map<String, Future<void>> _streamCacheLocks = {};

Future<T> _withStreamCacheLock<T>(
  String songId,
  Future<T> Function() action,
) async {
  final previous = _streamCacheLocks[songId] ?? Future<void>.value();
  final done = Completer<void>();
  _streamCacheLocks[songId] = done.future;
  await previous;
  try {
    return await action();
  } finally {
    done.complete();
    if (identical(_streamCacheLocks[songId], done.future)) {
      unawaited(_streamCacheLocks.remove(songId));
    }
  }
}

/// Returns a cached stream and its own headers if both are still valid.
Future<ResolvedSongStream?> _getCachedSongStream(
  String songId,
  String cacheKey,
  String quality,
  int generation,
  Duration cacheDuration,
) => _withStreamCacheLock(songId, () async {
  if (generation != _streamGeneration(songId)) return null;
  Future<void> dropCheckedUrl() async {
    if (generation != _streamGeneration(songId)) return;
    _selectedAudioStreams.remove(_selectedAudioStreamKey(songId, quality));
    await deleteData('cache', cacheKey);
    await deleteData('cache', '${cacheKey}_date');
    // Headers of the older cache format, stored next to the URL.
    await deleteData('cache', '$cacheKey$_streamHeadersSuffix');
    await deleteData('cache', '$cacheKey${_streamHeadersSuffix}_date');
  }

  final cached = await getData(
    'cache',
    cacheKey,
    cachingDuration: cacheDuration,
  );

  if (cached == null) return null;
  if (cached is! Map ||
      cached['url'] is! String ||
      (cached['url'] as String).isEmpty ||
      cached['headers'] is! Map ||
      (cached['headers'] as Map).entries.any(
        (entry) => entry.key is! String || entry.value is! String,
      )) {
    // Older backups contain only a URL, so its client cannot be identified.
    await dropCheckedUrl();
    return null;
  }
  if (generation != _streamGeneration(songId)) {
    return null;
  }

  final cachedUrl = cached['url'] as String;
  final headers = Map<String, String>.from(cached['headers'] as Map);
  if (_isUrlExpired(cachedUrl)) {
    await dropCheckedUrl();
    return null;
  }

  final cacheBox = await Hive.openBox('cache');
  final cacheDate = cacheBox.get('${cacheKey}_date') as DateTime?;
  final now = DateTime.now();
  final isOld =
      cacheDate != null && now.difference(cacheDate) > _cacheValidationDuration;

  if (!isOld) {
    return generation == _streamGeneration(songId)
        ? (url: cachedUrl, headers: headers)
        : null;
  }

  if (await _validateCachedUrl(cachedUrl, headers)) {
    return generation == _streamGeneration(songId)
        ? (url: cachedUrl, headers: headers)
        : null;
  }

  await dropCheckedUrl();
  return null;
});

/// Whether a stream URL's `expire` timestamp (Unix seconds) has passed.
/// URLs without a parsable `expire` are reported as not expired.
bool _isUrlExpired(String url) {
  final expire = int.tryParse(
    Uri.tryParse(url)?.queryParameters['expire'] ?? '',
  );
  if (expire == null) return false;
  final expiresAt = DateTime.fromMillisecondsSinceEpoch(expire * 1000)
      .subtract(_urlExpiryMargin);
  return DateTime.now().isAfter(expiresAt);
}

/// Checks if a cached URL still responds successfully.
Future<bool> _validateCachedUrl(
  String cachedUrl,
  Map<String, String> headers,
) async {
  try {
    final response = await http
        .head(Uri.parse(cachedUrl), headers: headers)
        .timeout(_urlValidationTimeout);
    return response.statusCode >= 200 && response.statusCode < 300;
  } catch (_) {
    return false;
  }
}

/// The songs YouTube finds for [searchQuery]. A search that fails gives an
/// empty list, like one that finds nothing, unless [rethrowErrors] is set for
/// a caller that has to tell them apart.
Future<List> fetchSongsList(
  String searchQuery, {
  bool rethrowErrors = false,
}) async {
  try {
    // If not in cache, perform the search
    final List<Video> searchResults = await ytClient.search.search(searchQuery);
    final songsList = searchResults
        .map((video) => returnSongLayout(0, video))
        .toList();

    return songsList;
  } catch (e, stackTrace) {
    logger.log('Error in fetchSongsList', error: e, stackTrace: stackTrace);
    if (rethrowErrors) rethrow;
    return [];
  }
}

Future<List> getRecommendedSongs() async {
  // Offline mode keeps the app off the network.
  if (offlineMode.value) return [];
  try {
    if (externalRecommendations.value && userRecentlyPlayed.value.isNotEmpty) {
      return await _getRecommendationsFromRecentlyPlayed();
    } else {
      return await _getRecommendationsFromMixedSources();
    }
  } catch (e, stackTrace) {
    logger.log(
      'Error in getRecommendedSongs',
      error: e,
      stackTrace: stackTrace,
    );
    return [];
  }
}

Future<List> _getRecommendationsFromRecentlyPlayed() async {
  final latest = userRecentlyPlayed.value.take(20).toList();
  final picks = latest.asMap().entries.toList()..shuffle();
  final seeds = (picks.take(5).toList()..sort((a, b) => a.key.compareTo(b.key)))
      .map((entry) => entry.value)
      .toList();

  return _getRecommendationsFromSeedSongs(seeds);
}

/// Expands seed songs into related videos and ranks them for home and playlist recommendations.
Future<List> _getRecommendationsFromSeedSongs(List seedSongs) async {
  final seeds = seedSongs
      .whereType<Map>()
      .where((song) => (song['ytid']?.toString() ?? '').isNotEmpty)
      .toList();
  if (seeds.isEmpty) return [];

  final seedIds = seeds.map((song) => song['ytid'].toString()).toSet();
  final scores = <String, double>{};
  final songMap = <String, Map>{};

  final futures = seeds.asMap().entries.map((entry) async {
    final seedIndex = entry.key;
    final songData = entry.value;
    try {
      await () async {
        final song = await ytClient.videos.get(songData['ytid']);
        final related = await ytClient.videos.getRelatedVideos(song) ?? [];
        var rank = 0;
        for (final video in related) {
          if (rank >= 8) break;
          if (!_looksLikeSingleSong(video)) continue;
          final s = returnSongLayout(0, video);
          final id = s['ytid']?.toString();
          if (id == null || seedIds.contains(id)) continue;
          final positionWeight = 1.0 - (rank / 8);
          final recencyWeight = 1.0 - (seedIndex / seeds.length);
          scores[id] = (scores[id] ?? 0) + positionWeight * recencyWeight;
          songMap[id] = s;
          rank++;
        }
      }().timeout(const Duration(seconds: 10));
    } catch (e, st) {
      logger.log(
        'related videos error for ${songData['ytid']}',
        error: e,
        stackTrace: st,
      );
    }
  }).toList();

  await Future.wait(futures);

  final sorted = scores.entries.toList()
    ..sort((a, b) => b.value.compareTo(a.value));
  return sorted.take(15).map((e) => songMap[e.key]!).toList();
}

/// Number of playlist tracks used to seed recommendations while keeping network cost bounded.
const _playlistRecommendationSeedCount = 5;

/// In-memory recommendations cache keyed by playlist ytid and cleared on app restart.
final Map<String, List> _playlistRecommendationsCache = {};

/// Gets playlist-seeded recommendations, reusing cached results and returning an empty list on failure.
Future<List> getRecommendedSongsForPlaylist(
  String playlistId,
  List playlistSongs,
) async {
  try {
    final existingIds = playlistSongs
        .whereType<Map>()
        .map((song) => song['ytid']?.toString())
        .toSet();

    final cached = _playlistRecommendationsCache[playlistId];
    if (cached != null) {
      final stillFresh = cached
          .where((song) => !existingIds.contains(song['ytid']?.toString()))
          .toList();
      if (stillFresh.isNotEmpty) return stillFresh;
    }

    final seeds = sampleSeedSongs(
      playlistSongs,
      _playlistRecommendationSeedCount,
    );
    final recommendations = await _getRecommendationsFromSeedSongs(seeds);
    final filtered = recommendations
        .where((song) => !existingIds.contains(song['ytid']?.toString()))
        .toList();

    _playlistRecommendationsCache[playlistId] = filtered;
    return filtered;
  } catch (e, stackTrace) {
    logger.log(
      'Error in getRecommendedSongsForPlaylist',
      error: e,
      stackTrace: stackTrace,
    );
    return [];
  }
}

/// Uniformly samples up to [count] valid songs in one pass without copying or shuffling the playlist.
List<Map> sampleSeedSongs(List songs, int count) {
  final random = Random();
  final reservoir = <Map>[];
  var seen = 0;

  for (final song in songs) {
    if (song is! Map || (song['ytid']?.toString() ?? '').isEmpty) continue;
    seen++;
    if (reservoir.length < count) {
      reservoir.add(song);
    } else {
      final slot = random.nextInt(seen);
      if (slot < count) reservoir[slot] = song;
    }
  }

  return reservoir;
}

Future<List> _getRecommendationsFromMixedSources() async {
  final recommendationSources = <Iterable<dynamic>>[
    userLikedSongsList.value,
    userRecentlyPlayed.value,
  ];

  if (globalSongs.isEmpty) {
    const playlistId = 'PLgzTt0k8mXzEk586ze4BjvDXR7c-TUSnx';
    globalSongs = await getSongsFromPlaylist(playlistId);
  }
  recommendationSources.add(globalSongs.take(10));

  for (final userPlaylist in userCustomPlaylists.value) {
    final playlistSongs = userPlaylist['list'];
    if (playlistSongs is List) {
      recommendationSources.add(sampleSeedSongs(playlistSongs, 5));
    }
  }

  return sampleUniqueSongs(recommendationSources, 15);
}

Future<void> updateSongLikeStatus(
  dynamic songId,
  bool add, {
  Map? songData,
}) async {
  final normalizedSongId = songId?.toString().trim() ?? '';
  if (normalizedSongId.isEmpty || isLocalSongId(normalizedSongId)) return;

  final updateToken = ++_songLikeUpdateToken;
  _latestSongLikeUpdateTokens[normalizedSongId] = updateToken;

  try {
    final songToAdd = add
        ? await _resolveSongForLikedStatus(normalizedSongId, songData)
        : null;

    if (_latestSongLikeUpdateTokens[normalizedSongId] != updateToken) {
      return;
    }

    final updatedLikedSongs = _deduplicateLikedSongs(userLikedSongsList.value);

    if (add) {
      if (songToAdd != null &&
          !updatedLikedSongs.any(
            (song) => song['ytid']?.toString() == normalizedSongId,
          )) {
        updatedLikedSongs.insert(0, songToAdd);
      }
    } else {
      updatedLikedSongs.removeWhere(
        (song) => song['ytid']?.toString() == normalizedSongId,
      );
    }

    if (_likedSongIdsAreEqual(userLikedSongsList.value, updatedLikedSongs)) {
      return;
    }

    userLikedSongsList.value = updatedLikedSongs;
    unawaited(
      addOrUpdateData<List>('user', 'likedSongs', userLikedSongsList.value),
    );
  } catch (e, stackTrace) {
    logger.log(
      'Error updating song like status',
      error: e,
      stackTrace: stackTrace,
    );
  } finally {
    // Only the newest request for a song may clear its entry; an older one
    // that finishes late still sees a different token and is ignored above.
    if (_latestSongLikeUpdateTokens[normalizedSongId] == updateToken) {
      _latestSongLikeUpdateTokens.remove(normalizedSongId);
    }
  }
}

Future<Map?> _resolveSongForLikedStatus(String songId, Map? songData) async {
  if (songData?['ytid']?.toString() == songId) {
    return Map<String, dynamic>.from(songData!);
  }

  final cachedSong = findSongByYtid(userLikedSongsList.value, songId);
  if (cachedSong != null) return Map<String, dynamic>.from(cachedSong);

  return getSongDetails(userLikedSongsList.value.length, songId);
}

List _deduplicateLikedSongs(Iterable<dynamic> likedSongs) {
  final seenSongIds = <String>{};
  final deduplicatedSongs = [];

  for (final song in likedSongs) {
    if (song is! Map) {
      deduplicatedSongs.add(song);
      continue;
    }

    final songId = song['ytid']?.toString();
    if (songId == null || songId.isEmpty) {
      deduplicatedSongs.add(song);
      continue;
    }

    if (seenSongIds.add(songId)) {
      deduplicatedSongs.add(song);
    }
  }

  return deduplicatedSongs;
}

bool _likedSongIdsAreEqual(List previous, List updated) {
  if (previous.length != updated.length) return false;

  for (var i = 0; i < previous.length; i++) {
    final previousSong = previous[i];
    final updatedSong = updated[i];
    if (previousSong is! Map || updatedSong is! Map) {
      if (previousSong != updatedSong) return false;
      continue;
    }

    if (previousSong['ytid']?.toString() != updatedSong['ytid']?.toString()) {
      return false;
    }
  }

  return true;
}

Future<void> renameSongInLikedSongs(
  dynamic songId,
  String newTitle,
  String newArtist,
) async {
  try {
    final songIndex = userLikedSongsList.value.indexWhere(
      (song) => song['ytid'] == songId,
    );

    if (songIndex != -1) {
      final updatedList = List.from(userLikedSongsList.value);
      updatedList[songIndex] = Map.from(updatedList[songIndex] as Map)
        ..['title'] = newTitle
        ..['artist'] = newArtist;
      userLikedSongsList.value = updatedList;

      unawaited(
        addOrUpdateData<List>('user', 'likedSongs', userLikedSongsList.value),
      );
    }
  } catch (e, stackTrace) {
    logger.log(
      'Error renaming song in liked songs',
      error: e,
      stackTrace: stackTrace,
    );
    rethrow;
  }
}

bool isSongAlreadyLiked(songIdToCheck) {
  final songId = songIdToCheck?.toString();
  return songId != null &&
      _likedSongIdIndex.of(userLikedSongsList.value).contains(songId);
}

bool isPlaylistAlreadyLiked(playlistIdToCheck) {
  final playlistId = playlistIdToCheck?.toString();
  if (playlistId == null || playlistId.isEmpty) return false;
  return userLikedPlaylists.value.any(
    (playlist) => playlist['ytid']?.toString() == playlistId,
  );
}

bool isRadioStationLiked(String radioStationId) {
  return userLikedRadioStations.value.contains(radioStationId);
}

Future<void> addRadioStationToLiked(String radioStationId) async {
  if (!userLikedRadioStations.value.contains(radioStationId)) {
    final updatedList = List<String>.from(userLikedRadioStations.value)
      ..add(radioStationId);
    userLikedRadioStations.value = updatedList;
    await addOrUpdateData<List<String>>(
      'user',
      'likedRadioStations',
      updatedList,
    );
  }
}

Future<void> removeRadioStationFromLiked(String radioStationId) async {
  if (userLikedRadioStations.value.contains(radioStationId)) {
    final updatedList = List<String>.from(userLikedRadioStations.value)
      ..remove(radioStationId);
    userLikedRadioStations.value = updatedList;
    unawaited(
      addOrUpdateData<List<String>>('user', 'likedRadioStations', updatedList),
    );
  }
}

bool isSongAlreadyOffline(songIdToCheck) {
  final songId = songIdToCheck?.toString();
  return songId != null &&
      _offlineSongIdIndex.of(userOfflineSongs.value).contains(songId);
}

bool isPlaylistFullyOffline(List songs) {
  if (songs.isEmpty) return false;
  final offlineIds = _offlineSongIdIndex.of(userOfflineSongs.value);
  return songs.every((s) => offlineIds.contains(songYtid(s)));
}

Map<String, dynamic> getOfflineSongByYtid(String ytid) {
  try {
    final song = userOfflineSongs.value.firstWhere(
      (s) => s['ytid'] == ytid,
      orElse: () => <String, dynamic>{},
    );
    return Map<String, dynamic>.from(song);
  } catch (_) {
    return <String, dynamic>{};
  }
}

/// Where a downloaded song's file may sit, best first: the path saved with
/// the download, then the place downloads go now. An entry saved before
/// paths were recorded, or before the downloads folder moved, names a
/// place the file no longer is; the file itself is still on the device.
List<String> downloadedAudioPaths(String ytid) {
  final paths = <String>[];
  final entry = getOfflineSongByYtid(ytid);
  // No entry, no download: a file left behind by a removal must not
  // come back as one.
  if (entry.isEmpty) return paths;
  final stored = entry['audioPath']?.toString();
  if (stored != null && stored.isNotEmpty) paths.add(stored);
  // Only a YouTube id names a download file; anything else could walk
  // out of the tracks folder.
  if (RegExp(r'^[A-Za-z0-9_-]{11}$').hasMatch(ytid)) {
    try {
      final current = FilePaths.getAudioPath(ytid);
      if (!paths.contains(current)) paths.add(current);
    } catch (_) {
      // The downloads folder is not known yet.
    }
  }
  return paths;
}

Future<List<String>> getSearchSuggestions(String query) async {
  // Custom implementation:

  // const baseUrl = 'https://suggestqueries.google.com/complete/search';
  // final parameters = {
  //   'client': 'firefox',
  //   'ds': 'yt',
  //   'q': query,
  // };

  // final uri = Uri.parse(baseUrl).replace(queryParameters: parameters);

  // try {
  //   final response = await http.get(
  //     uri,
  //     headers: {
  //       'User-Agent':
  //           'Mozilla/5.0 (Windows NT 10.0; rv:96.0) Gecko/20100101 Firefox/96.0',
  //     },
  //   );

  //   if (response.statusCode == 200) {
  //     final suggestions = jsonDecode(response.body)[1] as List<dynamic>;
  //     final suggestionStrings = suggestions.cast<String>().toList();
  //     return suggestionStrings;
  //   }
  // } catch (e, stackTrace) {
  //   logger.log('Error in getSearchSuggestions:$e\n$stackTrace');
  // }

  // Built-in implementation:

  final suggestions = await ytClient.search.getQuerySuggestions(query);

  return suggestions;
}

List<Map<String, int>> _mergeSkipSegments(List<Map<String, int>> segments) {
  final sorted = [...segments]
    ..sort((a, b) => a['start']!.compareTo(b['start']!));
  final merged = <Map<String, int>>[];
  for (final segment in sorted) {
    if (segment['end']! <= segment['start']!) continue;
    if (merged.isNotEmpty && segment['start']! <= merged.last['end']!) {
      merged.last['end'] = max(merged.last['end']!, segment['end']!);
    } else {
      merged.add({...segment});
    }
  }
  return merged;
}

Future<List<Map<String, int>>> _fetchSkipSegments(
  String id, {
  int timeoutSeconds = 10,
}) async {
  // A local file's id is never sent out, so it has no segments to fetch.
  if (isLocalSongId(id)) return [];
  final res = await ProxyManager().getProxiedResponse(
    Uri(
      scheme: 'https',
      host: 'sponsor.ajay.app',
      path: '/api/skipSegments',
      queryParameters: {
        'videoID': id,
        'category': [
          'sponsor',
          'selfpromo',
          'interaction',
          'intro',
          'outro',
          'music_offtopic',
        ],
        'actionType': 'skip',
      },
    ),
    timeoutSeconds: timeoutSeconds,
  );
  // 404 is how the API answers "this video has no segments", so it is a real
  // empty result and safe to remember. Any other non-200 is a failure, and
  // throwing keeps it from being stored as a confirmed "no segments".
  if (res.statusCode == 404 || res.body == 'Not Found') return [];
  if (res.statusCode != 200) {
    throw HttpException('SponsorBlock responded ${res.statusCode} for $id');
  }

  final data = jsonDecode(res.body) as List;
  return _mergeSkipSegments([
    for (final obj in data)
      {
        'start': (obj['segment'].first as num).floor(),
        'end': (obj['segment'].last as num).ceil(),
      },
  ]);
}

/// Segments looked up while streaming, remembered for the session so
/// replaying a song does not ask SponsorBlock again before it can start.
/// A confirmed empty result is remembered too; a failed lookup is not.
final _onlineSkipSegments =
    <String, ({List<Map<String, int>> segments, DateTime fetchedAt})>{};
final _onlineSkipSegmentsInFlight = <String, Future<List<Map<String, int>>>>{};
const _onlineSkipSegmentsTtl = Duration(hours: 6);
const _maxOnlineSkipSegments = 100;

/// The play waits on this lookup, so it gives up sooner than the offline
/// preparation, which retries in the background and keeps the longer wait.
const _onlineSkipSegmentsTimeoutSeconds = 3;

/// The SponsorBlock segments of a song about to stream. Off means off:
/// nothing is fetched and nothing remembered is served. A downloaded
/// song answers from its stored segments, a song already looked up this
/// session from memory; only the rest ask, and a failure or a slow answer
/// plays the song unskipped instead of holding it up.
Future<List<Map<String, int>>> getSkipSegments(String id) async {
  if (!sponsorBlockSupport.value || isLocalSongId(id)) return [];
  final stored = getCachedSponsorBlockSegments(id);
  if (stored != null) return stored;
  final cached = _onlineSkipSegments[id];
  if (cached != null &&
      DateTime.now().difference(cached.fetchedAt) < _onlineSkipSegmentsTtl) {
    return cached.segments;
  }
  if (offlineMode.value) return [];
  final inFlight = _onlineSkipSegmentsInFlight[id];
  if (inFlight != null) return inFlight;

  final lookup = () async {
    try {
      final segments = await _fetchSkipSegments(
        id,
        timeoutSeconds: _onlineSkipSegmentsTimeoutSeconds,
      );
      // Turned off while this was in flight: the song plays unskipped
      // and the answer is not kept for a later play either.
      if (!sponsorBlockSupport.value) return <Map<String, int>>[];
      if (_onlineSkipSegments.length >= _maxOnlineSkipSegments) {
        _onlineSkipSegments.remove(_onlineSkipSegments.keys.first);
      }
      _onlineSkipSegments[id] = (segments: segments, fetchedAt: DateTime.now());
      return segments;
    } catch (e, stackTrace) {
      logger.log('Error in getSkipSegments', error: e, stackTrace: stackTrace);
      return <Map<String, int>>[];
    }
  }();
  _onlineSkipSegmentsInFlight[id] = lookup;
  try {
    return await lookup;
  } finally {
    if (identical(_onlineSkipSegmentsInFlight[id], lookup)) {
      _onlineSkipSegmentsInFlight.remove(id)?.ignore();
    }
  }
}

bool _looksLikeSingleSong(Video video) {
  if (video.isLive) return false;
  final duration = video.duration;
  // Unknown length: keep it, rather than drop every candidate.
  if (duration == null) return true;
  return duration >= _autoPickMinDuration && duration <= _autoPickMaxDuration;
}

/// The first song related to [songYtId] whose ytid is not in [excludedYtIds].
Future<Map<String, dynamic>?> getSimilarSong(
  String songYtId, {
  Set<String> excludedYtIds = const {},
}) async {
  try {
    final song = await ytClient.videos.get(songYtId);
    final relatedSongs = await ytClient.videos.getRelatedVideos(song) ?? [];

    for (final video in relatedSongs) {
      if (!_looksLikeSingleSong(video)) continue;
      final candidate = returnSongLayout(0, video);
      if (!excludedYtIds.contains(candidate['ytid']?.toString())) {
        return candidate;
      }
    }
  } catch (e, stackTrace) {
    logger.log(
      'Error while fetching next similar song:',
      error: e,
      stackTrace: stackTrace,
    );
  }
  return null;
}

typedef _SelectedAudioStream = ({
  AudioOnlyStreamInfo stream,
  Map<String, String> headers,
});

/// Keeps stream metadata for callers that also need the bitrate or codec.
final Map<String, ({_SelectedAudioStream selected, DateTime resolvedAt})>
_selectedAudioStreams = {};

const _maxSelectedAudioStreams = 50;

String _selectedAudioStreamKey(String songId, String quality) =>
    '${songId}_$quality';

/// The stream resolved earlier for a song at [quality], if still fresh.
_SelectedAudioStream? _getSelectedAudioStream(String songId, String quality) {
  final key = _selectedAudioStreamKey(songId, quality);
  final entry = _selectedAudioStreams[key];
  if (entry == null) return null;

  if (DateTime.now().difference(entry.resolvedAt) > _cacheValidationDuration) {
    _selectedAudioStreams.remove(key);
    return null;
  }

  return entry.selected;
}

void _cacheSelectedAudioStream(
  String songId,
  String quality,
  _SelectedAudioStream selected,
) {
  if (_selectedAudioStreams.length >= _maxSelectedAudioStreams) {
    _selectedAudioStreams.remove(_selectedAudioStreams.keys.first);
  }

  _selectedAudioStreams[_selectedAudioStreamKey(songId, quality)] = (
    selected: selected,
    resolvedAt: DateTime.now(),
  );
}

/// Resolutions under way by song and quality, forgotten when they settle.
final Map<String, Future<ResolvedSongStream?>> _streamUrlsInFlight = {};

/// Bumped on invalidation so a stale resolution cannot refill the caches.
final Map<String, int> _streamGenerations = {};

int _streamGeneration(String songId) => _streamGenerations[songId] ?? 0;

/// Drops both cached forms of a song's stream, so the next request resolves
/// it again. Used when a cached URL turns out to be dead. A resolution
/// already under way is detached too: the retry must start a new one
/// instead of joining the one that may be carrying the dead URL, and the
/// detached one landing late must not cache its URL over the fresh one.
Future<void> invalidateSongStreamCache(String songId) async {
  // Detach any resolution under way: the retry must start a new one.
  _streamGenerations[songId] = _streamGeneration(songId) + 1;
  _streamUrlsInFlight.removeWhere((key, _) => key.startsWith('$songId|'));
  final quality = audioQualitySetting.value;
  await _withStreamCacheLock(songId, () async {
    _selectedAudioStreams.remove(_selectedAudioStreamKey(songId, quality));
    final cacheKey = 'song_${songId}_${quality}_url';
    await deleteData('cache', cacheKey);
    await deleteData('cache', '${cacheKey}_date');
    await deleteData('cache', '$cacheKey$_streamHeadersSuffix');
    await deleteData('cache', '$cacheKey${_streamHeadersSuffix}_date');
  });
}

/// The best audio stream of a song at [quality], or the current setting
/// when none is given. Throws what YouTube answered: a
/// [VideoUnplayableException] means the song itself is unavailable, and an
/// [ArgumentError] means a local file, which has no stream.
Future<AudioOnlyStreamInfo> resolveBestAudioStream(
  String songId, {
  String? quality,
}) async => (await _resolveBestAudioStream(songId, quality: quality)).stream;

Future<_SelectedAudioStream> _resolveBestAudioStream(
  String songId, {
  String? quality,
}) async {
  if (isLocalSongId(songId)) {
    throw ArgumentError.value(songId, 'songId', 'a local file has no stream');
  }
  final pickedQuality = quality ?? audioQualitySetting.value;
  final cachedStream = _getSelectedAudioStream(songId, pickedQuality);
  if (cachedStream != null) return cachedStream;

  final generation = _streamGeneration(songId);
  final manifest = await manifestOf(songId);
  if (manifest == null) throw StateError('No stream manifest for $songId');
  final selectedStream = manifest.manifest.audioOnly.isEmpty
      ? null
      : selectAudioOnlyStreamForQuality(
          manifest.manifest.audioOnly,
          quality: pickedQuality,
        );
  if (selectedStream == null) {
    throw VideoUnavailableException('No audio streams for "$songId"');
  }
  // Invalidated while this resolved: its caller still gets the stream,
  // but the cache belongs to the fresh resolution the retry started.
  final selected = (stream: selectedStream, headers: manifest.headers);
  if (generation == _streamGeneration(songId)) {
    _cacheSelectedAudioStream(songId, pickedQuality, selected);
  }
  // It plays: whatever a download said before no longer holds.
  unavailableSongs.markAvailable(songId);
  return selected;
}

/// Fetches the best available audio stream for a song, or null when it
/// cannot be had.
Future<AudioOnlyStreamInfo?> fetchBestAudioStream(
  String? songId, {
  String? quality,
}) async => (await _fetchBestAudioStream(songId, quality: quality))?.stream;

Future<_SelectedAudioStream?> _fetchBestAudioStream(
  String? songId, {
  String? quality,
}) async {
  if (songId == null || songId.isEmpty) {
    logger.log('fetchBestAudioStream: songId is null or empty');
    return null;
  }
  try {
    return await _resolveBestAudioStream(songId, quality: quality);
  } on TimeoutException catch (_) {
    logger.log('fetchBestAudioStream request timed out for $songId');
    return null;
  } catch (e, stackTrace) {
    logger.log(
      'Error while fetching best audio stream',
      error: e,
      stackTrace: stackTrace,
    );
    return null;
  }
}

/// Resolves a playable URL and its client headers, sharing an in-flight lookup.
Future<ResolvedSongStream?> fetchSongStream(String songId, bool isLive) {
  if (isLocalSongId(songId)) return Future<ResolvedSongStream?>.value();
  if (songId.isEmpty) {
    logger.log('fetchSongStreamUrl: songId is empty');
    return Future<ResolvedSongStream?>.value();
  }

  final quality = audioQualitySetting.value;
  final key = isLive ? '$songId|live' : '$songId|$quality';
  final inFlight = _streamUrlsInFlight[key];
  if (inFlight != null) return inFlight;

  final resolution = _resolveSongStreamUrl(songId, isLive, quality);
  _streamUrlsInFlight[key] = resolution;
  // Forgotten as soon as it settles, success or failure, unless an
  // invalidation already detached it and a newer resolution took its
  // place: that one is not this one's to remove.
  void forget() {
    if (identical(_streamUrlsInFlight[key], resolution)) {
      _streamUrlsInFlight.remove(key);
    }
  }

  unawaited(resolution.then((_) => forget(), onError: (_) => forget()));
  return resolution;
}

/// The URL of [fetchSongStream], for callers that need nothing else.
Future<String?> fetchSongStreamUrl(String songId, bool isLive) async =>
    (await fetchSongStream(songId, isLive))?.url;

Future<ResolvedSongStream?> _resolveSongStreamUrl(
  String songId,
  bool isLive,
  String quality,
) async {
  try {
    if (isLive) {
      final streamInfo = await ytClient.videos.streamsClient
          .getHttpLiveStreamUrl(VideoId(songId));
      return (url: streamInfo, headers: null);
    }

    const cacheDuration = Duration(hours: 3);
    final cacheKey = 'song_${songId}_${quality}_url';
    final generation = _streamGeneration(songId);

    // Try to get from cache
    final cached = await _getCachedSongStream(
      songId,
      cacheKey,
      quality,
      generation,
      cacheDuration,
    );
    if (cached != null) {
      return cached;
    }
    if (generation != _streamGeneration(songId)) return null;

    // Get fresh URL, reusing the stream already resolved for this song.
    final selected = await _fetchBestAudioStream(songId, quality: quality);
    if (selected == null) {
      logger.log('fetchSongStreamUrl: no audio streams for $songId');
      return null;
    }
    if (generation != _streamGeneration(songId)) return null;

    final url = selected.stream.url.toString();
    final headers = Map<String, String>.of(selected.headers);

    await _withStreamCacheLock(songId, () async {
      if (generation == _streamGeneration(songId)) {
        try {
          await addOrUpdateData<Map>('cache', cacheKey, {
            'url': url,
            'headers': headers,
          });
        } catch (e, stackTrace) {
          logger.log(
            'Failed to cache stream for $songId',
            error: e,
            stackTrace: stackTrace,
          );
        }
      }
    });

    if (generation != _streamGeneration(songId)) return null;
    return (url: url, headers: headers);
  } on TimeoutException catch (_) {
    logger.log('fetchSongStreamUrl request timed out for $songId');
    return null;
  } catch (e, stackTrace) {
    logger.log(
      'Error in fetchSongStreamUrl for $songId:',
      error: e,
      stackTrace: stackTrace,
    );
    return null;
  }
}

/// Resolves a stream suitable for Chromecast and DLNA devices, with the
/// headers of the client that minted its URL: when [preferMuxed] is true
/// (DLNA TVs, where `dart_cast` advertises `video/mp4`), prefers a
/// progressive muxed MP4 stream (H.264/AAC), then falls back to an
/// MP4/M4A audio-only stream and finally [fetchSongStream].
///
/// The muxed stream is asked for first, from its own lookup: the
/// playback manifest never carries one, so looking for it there only
/// ever found the audio-only stream a TV cannot recognize.
Future<ResolvedSongStream?> fetchCastStream(
  String songId, {
  bool preferMuxed = false,
}) async {
  if (offlineMode.value || songId.isEmpty || isLocalSongId(songId)) return null;
  final quality = audioQualitySetting.value;
  if (!preferMuxed) {
    final cached = _getSelectedAudioStream(songId, quality);
    if (cached != null && _isMp4AudioStream(cached.stream)) {
      return (url: cached.stream.url.toString(), headers: cached.headers);
    }
  }
  if (preferMuxed) {
    try {
      final muxed = _pickMuxedMp4(await muxedManifestOf(songId));
      if (muxed != null) return muxed;
    } catch (e, stackTrace) {
      logger.log(
        'Muxed stream lookup for casting $songId failed; falling back',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }
  try {
    final resolved = await manifestOf(songId);
    if (resolved != null) {
      if (preferMuxed) {
        final muxed = _pickMuxedMp4(resolved);
        if (muxed != null) return muxed;
      }
      final mp4Streams = [
        for (final stream in resolved.manifest.audioOnly)
          if (_isMp4AudioStream(stream)) stream,
      ];
      final chosen = selectAudioOnlyStreamForQuality(
        mp4Streams,
        quality: quality,
      );
      if (chosen != null) {
        return (url: chosen.url.toString(), headers: resolved.headers);
      }
    }
  } catch (e, stackTrace) {
    logger.log(
      'MP4 stream lookup for casting $songId failed; falling back',
      error: e,
      stackTrace: stackTrace,
    );
  }
  return fetchSongStream(songId, false);
}

/// The smallest progressive muxed MP4 in [resolved], with the headers of
/// the client that minted it, or null when it carries none. Smallest is
/// enough for a song and the quickest for a TV to start.
ResolvedSongStream? _pickMuxedMp4(StreamManifestWithHeaders? resolved) {
  if (resolved == null) return null;
  final muxedMp4 = [
    for (final stream in resolved.manifest.muxed)
      if (stream.container.name.toLowerCase() == 'mp4') stream,
  ]..sort((a, b) => a.bitrate.bitsPerSecond.compareTo(b.bitrate.bitsPerSecond));
  if (muxedMp4.isEmpty) return null;
  return (url: muxedMp4.first.url.toString(), headers: resolved.headers);
}

bool _isMp4AudioStream(AudioOnlyStreamInfo stream) {
  final container = stream.container.name.toLowerCase();
  return container == 'mp4' || container == 'm4a';
}

Future<Map<String, dynamic>> getSongDetails(
  int songIndex,
  String songId,
) async {
  if (isLocalSongId(songId)) return {};
  try {
    final song = await ytClient.videos.get(songId);
    return returnSongLayout(songIndex, song);
  } catch (e, stackTrace) {
    logger.log(
      'Error while getting song details',
      error: e,
      stackTrace: stackTrace,
    );
    rethrow;
  }
}

/// Plain-text version of [result] as shown for unsynced lyrics.
String formatPlainLyrics(Lyrics result, {bool includeAttribution = true}) {
  final text = result.text
      .replaceAll('\r\n', '\n')
      .replaceAll(RegExp(r'\n{3,}'), '\n\n')
      .trim();
  return includeAttribution ? '$text\n\n© ${result.source}' : text;
}

/// Fetches lyrics for a song, keeping timestamps when the provider has them.
Future<Lyrics?> getSongLyricsResult(
  String? artist,
  String title, {
  String? recordingId,
  Duration? duration,
  String? album,
}) async {
  if (artist == null) return null;
  return LyricsManager().fetchLyricsResult(
    TrackInfo(title: title, artist: artist, album: album, duration: duration),
    recordingId: recordingId,
    canUseNetwork: () => !offlineMode.value,
  );
}

/// Whether a download can be reclaimed when no offline playlist needs it.
/// Older entries lack source information, so they are kept until explicitly
/// removed as individual downloads.
bool isPlaylistOnlyDownload(Map song) => song['playlistOnlyDownload'] == true;

/// Downloads [song] for offline use through the [DownloadManager]. A song
/// already downloaded counts as done, and an individual request keeps the
/// track available independently of its playlists.
Future<bool> makeSongOffline(
  dynamic song, {
  bool fromPlaylist = false,
  bool Function()? cancelled,
}) async {
  final ytid = song is Map ? songYtid(song) : null;
  if (ytid == null) {
    logger.log('makeSongOffline: song["ytid"] is null or empty');
    return false;
  }
  // Local files are never downloaded.
  if (isLocalSongId(ytid)) return false;
  if (cancelled?.call() == true) return false;

  final existing = getOfflineSongByYtid(ytid);
  if (existing.isNotEmpty &&
      (fromPlaylist
          ? await hasStoredOfflineAudio(ytid, existing)
          : await _keepStoredOfflineDownload(ytid, cancelled: cancelled))) {
    if (cancelled?.call() == true) return false;
    unawaited(cacheSponsorBlockSegments(ytid));
    return true;
  }
  if (cancelled?.call() == true) return false;

  final saved = await DownloadManager.instance.download(
    song as Map,
    (song, progress) =>
        saveSongFiles(song, progress, fromPlaylist: fromPlaylist),
    cancelled: cancelled,
    fromPlaylist: fromPlaylist,
  );
  // The manager shares downloads across callers. A single-track request may
  // have joined a transfer started by a playlist, so record its intent too.
  return saved &&
      (fromPlaylist ||
          await _keepStoredOfflineDownload(ytid, cancelled: cancelled));
}

Future<bool> hasStoredOfflineAudio(String ytid, Map song) async {
  final path = song['audioPath'];
  final file = File(
    path is String && path.isNotEmpty ? path : FilePaths.getAudioPath(ytid),
  );
  try {
    return await file.length() > 0;
  } on FileSystemException {
    return false;
  }
}

Future<bool> _keepStoredOfflineDownload(
  String ytid, {
  bool Function()? cancelled,
}) => DownloadManager.instance.withOfflineRegistryLock(() async {
  final song = getOfflineSongByYtid(ytid);
  if (song.isEmpty) return false;
  if (!await hasStoredOfflineAudio(ytid, song) || cancelled?.call() == true) {
    return false;
  }

  if (isPlaylistOnlyDownload(song)) {
    final songs = userOfflineSongs.value;
    final updated = [
      for (final entry in songs)
        if (entry['ytid'] == ytid)
          {...entry, 'playlistOnlyDownload': false}
        else
          entry,
    ];
    final writing = Hive.box('userNoBackup').put('offlineSongs', updated);
    userOfflineSongs.value = updated;
    await writing;
  }
  return true;
});

/// How long a download may go without receiving anything before it fails.
const _transferStall = Duration(seconds: 60);

/// How long finding the stream may take: two direct clients of 30 seconds
/// each, then a proxy.
const _resolveLimit = Duration(minutes: 2);

/// Saves the audio and the cover of [song] and records it as offline,
/// reporting the audio's progress from 0 to 1. Throws when it cannot.
Future<void> saveSongFiles(
  Map<String, dynamic> song,
  void Function(double) onProgress, {
  bool fromPlaylist = false,
}) async {
  // Read before anything waits: the caller has just checked that no stop came,
  // so a stop from here on is one this transfer must honour, even one that
  // arrives while the folder is being created.
  final stopEpoch = DownloadManager.instance.stopEpoch;
  final ytid = song['ytid'].toString();
  bool stopped() =>
      DownloadManager.instance.stopEpoch != stopEpoch ||
      DownloadManager.instance.isCancelled(ytid);

  final audioFile = File(FilePaths.getAudioPath(ytid));
  await _prepareDownloadParent(audioFile);
  // Offline mode, deleting every download or a cancel stops this transfer,
  // even before the first byte: the manifest lookup can take a while.
  if (stopped()) throw const DownloadStopped();

  final audio = await resolveBestAudioStream(ytid).timeout(_resolveLimit);
  if (stopped()) throw const DownloadStopped();
  final staging = await audioFile.parent.createTemp('.zenify-download-');
  final partial = File('${staging.path}/audio.part');
  IOSink? fileStream;
  try {
    final total = audio.size.totalBytes;
    var received = 0;
    var reported = -1;
    fileStream = partial.openWrite();
    await ytClient.videos.streamsClient
        .get(audio)
        .timeout(
          _transferStall,
          onTimeout: (sink) => sink
            ..addError(TimeoutException('The download stalled for $ytid'))
            ..close(),
        )
        .map((chunk) {
          if (stopped()) throw const DownloadStopped();
          received += chunk.length;
          // Whole percents only, so listeners do not rebuild per chunk.
          final percent = total > 0 ? received * 100 ~/ total : reported;
          if (percent != reported) {
            reported = percent;
            onProgress(percent / 100);
          }
          return chunk;
        })
        .pipe(fileStream);
    fileStream = null;
    if (stopped()) throw const DownloadStopped();
    if (received == 0 ||
        (audio.fragments.isEmpty && total > 0 && received != total)) {
      throw HttpException('Incomplete audio download for $ytid');
    }
    // The song's file is ours alone: a half-written one left by an older
    // build must be replaced, or the retry would fail after the transfer.
    _publishDownload(partial, audioFile, replace: true);
  } catch (_) {
    try {
      await fileStream?.close();
    } catch (_) {}
    rethrow;
  } finally {
    await _discardDownloadStaging(staging);
  }

  final offlineSong = {
    ...song,
    'audioPath': audioFile.path,
    'audioBitrateKbps': audio.bitrate.kiloBitsPerSecond.round(),
    'audioCodec': audio.audioCodec,
    'dateAdded': DateTime.now().millisecondsSinceEpoch,
  };
  final cover = [song['highResImage'], song['lowResImage'], song['image']]
      .map((url) => url?.toString() ?? '')
      .firstWhere((url) => url.isNotEmpty, orElse: () => '');
  if (cover.isNotEmpty) {
    offlineSong['artworkPath'] = await _saveArtwork(
      cover,
      FilePaths.getArtworkPath(ytid),
    );
  }

  // Stopped while the artwork was saved: drop the audio so it is not left
  // behind without a song entry.
  if (stopped()) {
    await Future.wait([
      _deleteFileIfExists(audioFile, 'audio file'),
      if (offlineSong['artworkPath'] case final String path)
        _deleteFileIfExists(File(path), 'artwork file'),
    ]);
    throw const DownloadStopped();
  }

  final updated = List.of(userOfflineSongs.value);
  final index = updated.indexWhere((s) => s['ytid'] == ytid);
  offlineSong['playlistOnlyDownload'] =
      fromPlaylist && (index == -1 || isPlaylistOnlyDownload(updated[index]));
  index == -1 ? updated.add(offlineSong) : updated[index] = offlineSong;
  final writing = Hive.box('userNoBackup').put('offlineSongs', updated);
  userOfflineSongs.value = updated;
  await writing;
  unawaited(cacheSponsorBlockSegments(ytid));
  if (!fromPlaylist) {
    offlinePlaylistService.checkPlaylistsContainingSong(ytid);
    if (offlinePlaylistService.hasUnavailablePlaylists) {
      unawaited(offlinePlaylistService.validateStoredPlaylists());
    }
  }
}

/// The path of the cover saved from [url], or null when it could not be.
Future<String?> _saveArtwork(String url, String path) async {
  if (await FilePaths.canDeleteDownload(path)) {
    final existing = File(path);
    try {
      if (await existing.length() > 0) return path;
      await existing.delete();
    } on FileSystemException {
      // Fall through and fetch a fresh copy when the file cannot be read.
    }
  }
  // Set when the wait gives up. The download itself cannot be stopped, so it
  // checks this before it keeps what it wrote.
  var abandoned = false;
  try {
    final file =
        await _downloadAndSaveArtworkFile(
          url,
          path,
          abandoned: () => abandoned,
        ).timeout(
          _transferStall,
          onTimeout: () {
            abandoned = true;
            return null;
          },
        );
    if (file != null && await file.exists()) return path;
  } catch (e, stackTrace) {
    logger.log('Error downloading artwork', error: e, stackTrace: stackTrace);
  }
  return null;
}

Future<void> _deleteFileIfExists(File file, String errorDescription) async {
  try {
    if (await file.exists()) {
      await file.delete();
    }
  } catch (e, stackTrace) {
    logger.log(
      'Error deleting $errorDescription',
      error: e,
      stackTrace: stackTrace,
    );
  }
}

/// The path an offline song was saved to; it outlives a moved downloads folder.
String _storedOfflinePath(String ytid, String key, String fallback) {
  final stored = getOfflineSongByYtid(ytid)[key];
  return stored is String && stored.isNotEmpty ? stored : fallback;
}

Future<bool> removeSongFromOffline(dynamic songId) => DownloadManager.instance
    .withExclusiveStorage(() => _removeSongFromOffline(songId));

Future<void> removeUnneededPlaylistDownloads(
  Set<String> songIds, {
  required Set<String> Function() retainedSongIds,
}) => DownloadManager.instance.withOfflineRegistryLock(() async {
  final retained = retainedSongIds();
  final toRemove = <String>{
    for (final id in songIds)
      if (isPlaylistOnlyDownload(getOfflineSongByYtid(id)) &&
          !retained.contains(id))
        id,
  };
  if (toRemove.isEmpty) return;

  final deletions = <(String, String)>[
    for (final ytid in toRemove)
      for (final (path, description) in [
        (
          _storedOfflinePath(ytid, 'audioPath', FilePaths.getAudioPath(ytid)),
          'audio file',
        ),
        (
          _storedOfflinePath(
            ytid,
            'artworkPath',
            FilePaths.getArtworkPath(ytid),
          ),
          'artwork file',
        ),
      ])
        if (await FilePaths.canDeleteDownload(path)) (path, description),
  ];

  // Update the offline registry once before removing files from disk.
  try {
    final updatedList = List<dynamic>.from(userOfflineSongs.value)
      ..removeWhere((song) => toRemove.contains(song['ytid']?.toString()));
    userOfflineSongs.value = updatedList;
    await addOrUpdateData<List>('userNoBackup', 'offlineSongs', updatedList);
  } catch (e, st) {
    logger.log(
      'Error updating offline songs registry after playlist removal',
      error: e,
      stackTrace: st,
    );
    return;
  }

  await _deleteStoredSponsorSegments(toRemove);
  await Future.wait([
    for (final (path, description) in deletions)
      _deleteFileIfExists(File(path), description),
  ]);
});

/// Removes every song in [songIds] from offline storage in one exclusive
/// pass: one registry write, then the files. Returns how many of them were
/// stored.
Future<int> removeSongsFromOffline(Iterable<String> songIds) => DownloadManager
    .instance
    .withExclusiveStorage(() => _removeSongsFromOffline(songIds));

Future<int> _removeSongsFromOffline(Iterable<String> songIds) async {
  final wanted = songIds.where((id) => id.isNotEmpty).toSet();
  if (wanted.isEmpty) return 0;
  try {
    final stored = {
      for (final song in userOfflineSongs.value.whereType<Map>())
        if (song['ytid']?.toString() case final id? when wanted.contains(id))
          id,
    };

    // The paths come from the entries, so they are read before they go. An
    // older entry may name no path: the file still sits where downloads
    // have always gone for that song.
    final deletions = <(String, String)>[];
    await Future.wait([
      for (final ytid in wanted)
        for (final (path, description) in [
          (
            _storedOfflinePath(ytid, 'audioPath', FilePaths.getAudioPath(ytid)),
            'audio file',
          ),
          (
            _storedOfflinePath(
              ytid,
              'artworkPath',
              FilePaths.getArtworkPath(ytid),
            ),
            'artwork file',
          ),
        ])
          FilePaths.canDeleteDownload(path).then((can) {
            if (can) deletions.add((path, description));
          }),
    ]);

    // The entries are saved before their files go: an interruption in
    // between leaves unlisted files, not listed songs without their audio.
    try {
      userOfflineSongs.value = List.from(userOfflineSongs.value)
        ..removeWhere((song) => wanted.contains(song['ytid']?.toString()));
      await addOrUpdateData<List>(
        'userNoBackup',
        'offlineSongs',
        userOfflineSongs.value,
      );
    } catch (e, st) {
      logger.log(
        'Error updating offline songs registry after removal',
        error: e,
        stackTrace: st,
      );
      // Kept listed, the files must stay with them.
      return 0;
    }

    // Their stored SponsorBlock segments go with the entries.
    await _deleteStoredSponsorSegments(wanted);
    await Future.wait([
      for (final (path, description) in deletions)
        _deleteFileIfExists(File(path), description),
    ]);

    return stored.length;
  } catch (e, stackTrace) {
    logger.log(
      'Error removing songs from offline storage',
      error: e,
      stackTrace: stackTrace,
    );
    return 0;
  }
}

Future<bool> _removeSongFromOffline(dynamic songId) async =>
    await _removeSongsFromOffline([songId.toString()]) > 0;

const _sponsorCallSpacing = Duration(seconds: 1);
Future<void> _sponsorSerialChain = Future.value();

/// Runs SponsorBlock lookups one at a time, spaced out, so that a playlist
/// download finishing several songs at once does not fire them all together.
Future<T> _sponsorSerialCall<T>(Future<T> Function() action) {
  final result = _sponsorSerialChain.then((_) => action());
  _sponsorSerialChain = result
      .then((_) {}, onError: (_) {})
      .then((_) => Future<void>.delayed(_sponsorCallSpacing));
  return result;
}

/// The box holding each downloaded song's SponsorBlock segments under its
/// own key, apart from the downloads list: storing one song's segments
/// writes a few bytes and notifies nobody, instead of rewriting and
/// re-notifying the whole list per song. Like the downloads themselves it
/// is not backed up, and removing a song removes its key. Opened at
/// startup; a read before that (or in a test that opened only some boxes)
/// falls back to the entry field below.
const _sponsorSegmentsBox = 'sponsorBlockSegments';

Box? get _sponsorSegmentsBoxIfOpen =>
    Hive.isBoxOpen(_sponsorSegmentsBox) ? Hive.box(_sponsorSegmentsBox) : null;

Future<Box> _openSponsorSegmentsBox() async =>
    _sponsorSegmentsBoxIfOpen ?? await Hive.openBox(_sponsorSegmentsBox);

/// The stored segments of a downloaded song: its box entry, or the
/// `sponsorSegments` field older builds kept in the download entry
/// itself, so songs checked before the box existed stay checked. Null
/// when the song was never looked up; an empty list is a confirmed
/// "no segments".
List<Map<String, int>>? _storedSponsorSegments(String ytid, {Map? entry}) {
  final boxed = _sponsorSegmentsBoxIfOpen?.get(ytid);
  final stored = boxed is List
      ? boxed
      : (entry ?? getOfflineSongByYtid(ytid))['sponsorSegments'];
  if (stored is! List) return null;
  try {
    return [
      for (final segment in stored) Map<String, int>.from(segment as Map),
    ];
  } catch (_) {
    return null;
  }
}

bool _hasStoredSponsorSegments(String ytid, {Map? entry}) =>
    _sponsorSegmentsBoxIfOpen?.get(ytid) is List ||
    (entry ?? getOfflineSongByYtid(ytid))['sponsorSegments'] is List;

/// Drops the stored segments of removed downloads. Best effort: a key
/// left behind is never served without its download entry, and a later
/// removal of the same song tries again.
Future<void> _deleteStoredSponsorSegments(Iterable<String> ytids) async {
  try {
    await (await _openSponsorSegmentsBox()).deleteAll(ytids);
  } catch (e, stackTrace) {
    logger.log(
      'Error deleting stored sponsor segments',
      error: e,
      stackTrace: stackTrace,
    );
  }
}

/// Drops every stored segment, with every download.
Future<void> clearStoredSponsorSegments() async {
  try {
    await (await _openSponsorSegmentsBox()).clear();
  } catch (e, stackTrace) {
    logger.log(
      'Error clearing stored sponsor segments',
      error: e,
      stackTrace: stackTrace,
    );
  }
}

/// Stores the SponsorBlock segments of a downloaded song in their own box,
/// so they last exactly as long as the download does: they are not backed
/// up, they never expire, and removing the song removes them.
///
/// Looked up once per song: a stored result — including a confirmed empty one —
/// is never fetched again.
Future<void> cacheSponsorBlockSegments(String ytid) async {
  await _cacheSponsorBlockSegments(ytid);
}

/// True when the song ends up with stored segments, false when the lookup
/// failed, was cancelled, or SponsorBlock went off meanwhile.
Future<bool> _cacheSponsorBlockSegments(
  String ytid, {
  bool Function()? cancelled,
}) async {
  try {
    // Off means off: a download does not ask SponsorBlock anything while
    // it is off. Turning it on later looks the song up on its next play,
    // like a song downloaded before segments were stored.
    if (!sponsorBlockSupport.value ||
        offlineMode.value ||
        isLocalSongId(ytid)) {
      return false;
    }
    if (_hasStoredSponsorSegments(ytid)) return true;

    // Two attempts, spaced out by the queue above; a failure stores nothing so
    // it is not mistaken for a confirmed "no segments", and is looked up again
    // the next time the song plays.
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final segments = await _sponsorSerialCall(() async {
          // Turned off (or offline, or cancelled) while this waited its
          // turn: no fetch.
          if (!sponsorBlockSupport.value ||
              offlineMode.value ||
              (cancelled?.call() ?? false)) {
            return null;
          }
          final song = getOfflineSongByYtid(ytid);
          if (song.isEmpty || _hasStoredSponsorSegments(ytid, entry: song)) {
            return null;
          }
          return _fetchSkipSegments(ytid);
        });
        if (segments == null) {
          // Already stored by a lookup that ran first counts as checked;
          // turned off or cancelled while waiting does not.
          return _hasStoredSponsorSegments(ytid);
        }
        if (!sponsorBlockSupport.value || offlineMode.value) return false;
        await _storeSponsorBlockSegments(ytid, segments);
        return _hasStoredSponsorSegments(ytid);
      } catch (_) {
        continue;
      }
    }
  } catch (e, stackTrace) {
    logger.log(
      'Error caching sponsor block for $ytid',
      error: e,
      stackTrace: stackTrace,
    );
  }
  return false;
}

final _youtubeVideoId = RegExp(r'^[A-Za-z0-9_-]{11}$');

/// How far checking the downloaded songs against SponsorBlock has got.
/// [checked] of [total] downloaded songs with a YouTube id have stored
/// segments; [failed] of the rest could not be checked on the last run.
class SponsorBlockPreparationState {
  const SponsorBlockPreparationState({
    this.checked = 0,
    this.total = 0,
    this.running = false,
    this.failed = 0,
  });

  final int checked;
  final int total;
  final bool running;
  final int failed;

  int get remaining => total - checked;
}

/// The preparation state, kept outside any screen: closing the dialog or
/// leaving the settings keeps the run and its progress.
final sponsorBlockPreparation = ValueNotifier<SponsorBlockPreparationState>(
  const SponsorBlockPreparationState(),
);

({int checked, int total, List<String> unchecked})
_sponsorBlockPreparationCounts() {
  final seen = <String>{};
  final unchecked = <String>[];
  var checked = 0;
  for (final song in userOfflineSongs.value.whereType<Map>()) {
    final ytid = song['ytid'];
    // A local file, or anything without a YouTube id, has nothing to ask
    // SponsorBlock about and never enters the preparation.
    if (ytid is! String || !_youtubeVideoId.hasMatch(ytid)) continue;
    if (!seen.add(ytid)) continue;
    if (!_hasStoredSponsorSegments(ytid, entry: song)) {
      unchecked.add(ytid);
    } else {
      checked++;
    }
  }
  return (checked: checked, total: seen.length, unchecked: unchecked);
}

/// Downloaded songs SponsorBlock has not been asked about yet.
int get sponsorBlockUncheckedDownloads =>
    _sponsorBlockPreparationCounts().unchecked.length;

/// Checked and total downloaded songs, counted from the downloads as they
/// stand, so a screen opening after songs were added or removed is right.
({int checked, int total}) get sponsorBlockDownloadCounts {
  final counts = _sponsorBlockPreparationCounts();
  return (checked: counts.checked, total: counts.total);
}

void _publishSponsorBlockPreparation({required bool running, int? failed}) {
  final counts = _sponsorBlockPreparationCounts();
  sponsorBlockPreparation.value = SponsorBlockPreparationState(
    checked: counts.checked,
    total: counts.total,
    running: running,
    failed: failed ?? sponsorBlockPreparation.value.failed,
  );
}

var _sponsorBlockPreparationRun = 0;
Future<void>? _sponsorBlockPreparationFuture;

/// Checks every downloaded song without stored segments, one at a time
/// through the same queue as the download and playback lookups. Songs
/// already checked are never asked again, so running it after a failure
/// retries only the songs that failed. Stops when cancelled, when
/// SponsorBlock is turned off, or when offline mode starts; the segments
/// already stored stay stored either way.
Future<void> startSponsorBlockPreparation() {
  if (sponsorBlockPreparation.value.running) {
    return _sponsorBlockPreparationFuture ?? Future.value();
  }
  if (!sponsorBlockSupport.value || offlineMode.value) {
    _publishSponsorBlockPreparation(running: false);
    return Future.value();
  }
  final run = ++_sponsorBlockPreparationRun;
  bool cancelled() => run != _sponsorBlockPreparationRun;
  final future = () async {
    var failed = 0;
    _publishSponsorBlockPreparation(running: true, failed: 0);
    for (final ytid in _sponsorBlockPreparationCounts().unchecked) {
      if (cancelled() || !sponsorBlockSupport.value || offlineMode.value) {
        break;
      }
      final checked = await _cacheSponsorBlockSegments(
        ytid,
        cancelled: cancelled,
      );
      if (cancelled()) return;
      if (!checked &&
          sponsorBlockSupport.value &&
          !offlineMode.value &&
          !_hasStoredSponsorSegments(ytid) &&
          getOfflineSongByYtid(ytid).isNotEmpty) {
        failed++;
      }
      _publishSponsorBlockPreparation(running: true, failed: failed);
    }
    if (!cancelled()) {
      _publishSponsorBlockPreparation(running: false, failed: failed);
    }
  }();
  _sponsorBlockPreparationFuture = future;
  return future;
}

/// Stops the preparation where it is; what was checked stays checked.
void cancelSponsorBlockPreparation() {
  _sponsorBlockPreparationRun++;
  if (sponsorBlockPreparation.value.running) {
    _publishSponsorBlockPreparation(running: false);
  }
}

Future<void> _storeSponsorBlockSegments(
  String ytid,
  List<Map<String, int>> segments,
) async {
  // The song was removed while the lookup was in flight: storing its
  // segments would leave a key no download owns.
  if (getOfflineSongByYtid(ytid).isEmpty) return;
  final box = await _openSponsorSegmentsBox();
  if (getOfflineSongByYtid(ytid).isEmpty) return;
  // One small write under the song's own key; the downloads list is
  // neither rewritten nor notified. A failed write throws, so the song
  // stays unchecked and is looked up again instead of counting as done.
  await box.put(ytid, segments);
}

/// The stored segments of a downloaded song, or null when it has none stored
/// yet. An empty list means the song was looked up and has no segments.
/// No download entry, no segments: a key left behind by a removal must
/// not come back as a checked song.
List<Map<String, int>>? getCachedSponsorBlockSegments(String ytid) {
  final entry = getOfflineSongByYtid(ytid);
  if (entry.isEmpty) return null;
  return _storedSponsorSegments(ytid, entry: entry);
}

/// Writes [bytes] to [filePath] through a temporary name of its own, so a
/// late attempt that was [abandoned] never touches what a newer attempt saved.
/// Returns null when nothing was kept.
@visibleForTesting
Future<File?> writeArtworkFile(
  String filePath,
  List<int> bytes, {
  bool Function()? abandoned,
}) async {
  final output = File(filePath);
  await _prepareDownloadParent(output);
  final staging = await output.parent.createTemp('.zenify-download-');
  final partial = File('${staging.path}/artwork.part');
  try {
    await partial.writeAsBytes(bytes);
    if ((abandoned?.call() ?? false) || bytes.isEmpty) return null;
    return _publishDownload(partial, output);
  } finally {
    await _discardDownloadStaging(staging);
  }
}

Future<void> _prepareDownloadParent(File output) async {
  final parent = output.parent;
  await parent.create(recursive: true);
  if (await FileSystemEntity.type(parent.path, followLinks: false) !=
      FileSystemEntityType.directory) {
    throw FileSystemException(
      'Download folder is not a directory',
      parent.path,
    );
  }
}

File _publishDownload(File partial, File output, {bool replace = false}) {
  // Reserved first, so two writers of the same cover keep both attempts and
  // the second one is told its name is taken.
  if (replace) return partial.renameSync(output.path);
  output.createSync(exclusive: true);
  try {
    return partial.renameSync(output.path);
  } catch (_) {
    output.deleteSync();
    rethrow;
  }
}

Future<void> _discardDownloadStaging(Directory staging) async {
  try {
    await staging.delete(recursive: true);
  } on FileSystemException catch (error, stackTrace) {
    logger.log(
      'Could not clean up download staging',
      error: error,
      stackTrace: stackTrace,
    );
  }
}

Future<File?> _downloadAndSaveArtworkFile(
  String url,
  String filePath, {
  bool Function()? abandoned,
}) async {
  try {
    final response = await ProxyManager().getProxiedResponse(Uri.parse(url));
    if (abandoned?.call() ?? false) return null;

    if (response.statusCode == 200) {
      final file = await writeArtworkFile(
        filePath,
        response.bodyBytes,
        abandoned: abandoned,
      );
      if (file == null) {
        logger.log('Artwork file was not kept: $filePath');
      }
      return file;
    } else {
      logger.log(
        'Failed to download file. Status code: ${response.statusCode}',
      );
    }
  } catch (e, stackTrace) {
    logger.log(
      'Error downloading and saving file',
      error: e,
      stackTrace: stackTrace,
    );
  }

  return null;
}

const recentlyPlayedSongsLimit = 100;

/// Updates the recently played list and listening count for [songId].
///
/// When [songFallback] is provided, its metadata is used to seed the history
/// entry if the song has never been played before. This avoids a network
/// request when registering offline songs whose metadata is already available
/// locally (e.g. from [userOfflineSongs]).
Future<void> updateRecentlyPlayed(dynamic songId, {Map? songFallback}) async {
  if (isLocalSongId(songId)) return;
  try {
    final now = DateTime.now();

    if (userRecentlyPlayed.value.isNotEmpty &&
        userRecentlyPlayed.value[0]['ytid'] == songId) {
      final updatedList = List.from(userRecentlyPlayed.value);
      final existing = Map.from(updatedList[0] as Map);
      existing['listeningCount'] = (existing['listeningCount'] ?? 0) + 1;
      existing['lastPlayed'] = now;
      updatedList[0] = existing;
      userRecentlyPlayed.value = updatedList;
      unawaited(
        addOrUpdateData<List>(
          'user',
          'recentlyPlayedSongs',
          userRecentlyPlayed.value,
        ),
      );
      return;
    }

    final existingIndex = userRecentlyPlayed.value.indexWhere(
      (song) => song['ytid'] == songId,
    );

    final updatedList = List.from(userRecentlyPlayed.value);

    if (existingIndex == -1 && updatedList.length >= recentlyPlayedSongsLimit) {
      updatedList.removeLast();
    }

    if (existingIndex != -1) {
      final song = Map.from(updatedList.removeAt(existingIndex) as Map);
      song['listeningCount'] = (song['listeningCount'] ?? 0) + 1;
      song['lastPlayed'] = now;
      updatedList.insert(0, song);
    } else {
      final dynamic fetchedSongDetails = songFallback != null
          ? Map<String, dynamic>.from(songFallback)
          : await getSongDetails(0, songId);

      if (fetchedSongDetails is! Map) {
        logger.log('Failed to update recently played: invalid song details');
        return;
      }

      final newSongDetails = Map<String, dynamic>.from(fetchedSongDetails);
      newSongDetails['ytid'] ??= songId;
      newSongDetails['listeningCount'] = 1;
      newSongDetails['lastPlayed'] = now;
      updatedList.insert(0, newSongDetails);
    }

    userRecentlyPlayed.value = updatedList;
    unawaited(
      addOrUpdateData<List>(
        'user',
        'recentlyPlayedSongs',
        userRecentlyPlayed.value,
      ),
    );
  } catch (e, stackTrace) {
    logger.log(
      'Error updating recently played',
      error: e,
      stackTrace: stackTrace,
    );
  }
}

Future<void> removeFromRecentlyPlayed(dynamic songId) async {
  if (userRecentlyPlayed.value.any((song) => song['ytid'] == songId)) {
    userRecentlyPlayed.value = List.from(userRecentlyPlayed.value)
      ..removeWhere((song) => song['ytid'] == songId);
    unawaited(
      addOrUpdateData<List>(
        'user',
        'recentlyPlayedSongs',
        userRecentlyPlayed.value,
      ),
    );
  }
}
