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

import 'package:flutter/widgets.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:musify/database/albums.db.dart';
import 'package:musify/database/playlists.db.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/main.dart' show logger;
import 'package:musify/services/artist_service.dart';
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/moods/moods_service.dart';
import 'package:musify/services/playlist_download_service.dart';
import 'package:musify/services/playlist_song_load.dart';
import 'package:musify/services/proxy_manager.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/utilities/app_utils.dart';
import 'package:musify/utilities/flutter_toast.dart';
import 'package:musify/utilities/formatter.dart';
import 'package:musify/utilities/playlist_utils.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

List<Map> playlists = [...playlistsDB, ...albumsDB];
final userPlaylists = ValueNotifier<List<String>>(
  List<String>.from(Hive.box('user').get('playlists', defaultValue: [])),
);
final userCustomPlaylists = ValueNotifier<List<Map>>(
  List<Map>.from(Hive.box('user').get('customPlaylists', defaultValue: [])),
);
final userLikedPlaylists = ValueNotifier<List<Map>>(
  List<Map>.from(Hive.box('user').get('likedPlaylists', defaultValue: [])),
);
final userPlaylistFolders = ValueNotifier<List<Map>>(
  List<Map>.from(Hive.box('user').get('playlistFolders', defaultValue: [])),
);
final pinnedPlaylistIds = ValueNotifier<List<String>>(
  List<String>.from(
    Hive.box('user').get('pinnedPlaylistIds', defaultValue: <String>[]),
  ),
);
final onlinePlaylists = ValueNotifier<List<Map>>([]);

/// Playlists whose last load came back partial; the next open retries.
final _partialPlaylistSongIds = <String>{};

bool isArtistPlaylist(dynamic playlist) =>
    PlaylistUtils.isArtistPlaylist(playlist);

String? _playlistId(dynamic playlistId) {
  final normalized = playlistId?.toString().trim();
  return normalized == null || normalized.isEmpty ? null : normalized;
}

List<Map> getLikedPlaylistItems({bool includeArtists = false}) {
  return userLikedPlaylists.value
      .where((playlist) => includeArtists || !isArtistPlaylist(playlist))
      .toList();
}

List<Map> getLikedArtistItems({bool offlineOnly = false}) {
  final artists = <Map>[];
  for (final playlist in userLikedPlaylists.value.where(isArtistPlaylist)) {
    if (!offlineOnly) {
      artists.add(playlist);
      continue;
    }

    final offlineArtist = _findOfflinePlaylist(
      playlist['ytid']?.toString() ?? '',
    );
    if (offlineArtist != null) {
      artists.add(offlineArtist);
    }
  }
  return artists;
}

void reloadPlaylistLibraryStateFromStorage() {
  final userBox = Hive.box('user');
  userPlaylists.value = List<String>.from(
    userBox.get('playlists', defaultValue: []),
  );
  userCustomPlaylists.value = List<Map>.from(
    userBox.get('customPlaylists', defaultValue: []),
  );
  userLikedPlaylists.value = List<Map>.from(
    userBox.get('likedPlaylists', defaultValue: []),
  );
  userPlaylistFolders.value = List<Map>.from(
    userBox.get('playlistFolders', defaultValue: []),
  );
  pinnedPlaylistIds.value = List<String>.from(
    userBox.get('pinnedPlaylistIds', defaultValue: <String>[]),
  );
}

void _updateOnlineCache(Map? p) {
  final playlistId = _playlistId(p?['ytid']);
  if (p == null || playlistId == null) return;

  final current = onlinePlaylists.value;
  final index = current.indexWhere((x) => _playlistId(x['ytid']) == playlistId);
  if (index == -1) {
    onlinePlaylists.value = [...current, p];
  } else if (current[index]['title'] != p['title'] ||
      current[index]['image'] != p['image']) {
    // Only notify when the content changed, so listeners don't refetch in a loop.
    final updated = [...current];
    updated[index] = p;
    onlinePlaylists.value = updated;
  }
}

Map? _searchAppPlaylistsById(String id) {
  for (final p in userCustomPlaylists.value) {
    if (p['ytid']?.toString() == id) return p;
  }
  for (final f in userPlaylistFolders.value) {
    for (final p in (f['playlists'] as List? ?? [])) {
      if (p is Map && p['ytid']?.toString() == id) return p;
    }
  }
  for (final p in userLikedPlaylists.value) {
    if (p['ytid']?.toString() == id) return p;
  }
  for (final p in onlinePlaylists.value) {
    if (p['ytid']?.toString() == id) return p;
  }
  for (final p in offlinePlaylistService.availableOfflinePlaylists) {
    if (p['ytid']?.toString() == id) return p;
  }
  for (final p in playlists) {
    if (p['ytid']?.toString() == id) return p;
  }
  // Zenify's own playlists are made by the Moods and kept in its cache, not
  // in the library: a pin on one would be dropped as gone otherwise.
  if (MoodsService.isZenifyPlaylist(id) && moodsEnabled.value) {
    return moodsService.cachedPlaylist(id);
  }
  return null;
}

List<Map> resolvePinnedPlaylists(List<String> ids) {
  if (ids.isEmpty) return [];
  final result = <Map>[];
  for (final id in ids) {
    final match = _searchAppPlaylistsById(id);
    if (match != null) result.add(match);
  }
  return result;
}

const pinnedPlaylistsLimit = 5;

var _playlistLikeUpdateToken = 0;
final _latestPlaylistLikeUpdateTokens = <String, int>{};

/// The title of a playlist of the user's that could not be fetched.
const failedPlaylistTitle = 'Failed playlist';

Future<List<dynamic>> getUserPlaylists() async {
  final futures = userPlaylists.value.map((playlistID) async {
    try {
      final plist = await ytClient.playlists.get(playlistID);
      final playlist = {
        'ytid': plist.id.toString(),
        'title': plist.title,
        'image': plist.thumbnails.mediumResUrl,
        'source': 'user-youtube',
        'list': [],
      };
      _updateOnlineCache(playlist);
      return playlist;
    } catch (e, stackTrace) {
      logger.log(
        'Error occurred while fetching the playlist:',
        error: e,
        stackTrace: stackTrace,
      );
      return {
        'ytid': playlistID,
        'title': failedPlaylistTitle,
        'image': null,
        'source': 'user-youtube',
        'list': [],
      };
    }
  });

  return Future.wait(futures);
}

Future<String> addUserPlaylist(String input, BuildContext context) async {
  String? playlistId = input;

  if (input.startsWith('http://') || input.startsWith('https://')) {
    playlistId = extractYoutubePlaylistId(input);

    if (playlistId == null) {
      return '${context.l10n!.notYTlist}!';
    }
  }

  try {
    if (playlistExistsAnywhere(playlistId)) {
      return '${context.l10n!.playlistAlreadyExists}!';
    }

    final playlist = await ytClient.playlists.get(playlistId);
    if (playlist.title.isEmpty) {
      return '${context.l10n!.invalidYouTubePlaylist}!';
    }

    // A second tap while this one was fetching got here too.
    if (playlistExistsAnywhere(playlistId)) {
      return '${context.l10n!.playlistAlreadyExists}!';
    }
    userPlaylists.value = [...userPlaylists.value, playlistId];
    unawaited(addOrUpdateData<List>('user', 'playlists', userPlaylists.value));
    return '${context.l10n!.addedSuccess}!';
  } catch (e, stackTrace) {
    logger.log('Error adding user playlist', error: e, stackTrace: stackTrace);
    return '${context.l10n!.error}: $e';
  }
}

Future<String> createCustomPlaylist(
  String playlistName,
  String? image, {
  List<Map> songs = const [],
}) async {
  final newPlaylistId = PlaylistUtils.generateCustomPlaylistId();
  final creationTime = DateTime.now().millisecondsSinceEpoch;
  final customPlaylist = <String, dynamic>{
    'ytid': newPlaylistId,
    'title': playlistName,
    'source': 'user-created',
    if (image != null && image.isNotEmpty) 'image': image,
    'list': List<Map>.of(songs),
    'createdAt': creationTime,
  };
  await _writeCustomPlaylistCollection(userCustomPlaylists, 'customPlaylists', [
    ...userCustomPlaylists.value,
    customPlaylist,
  ]);
  if (songs.isNotEmpty) {
    offlinePlaylistService.checkAndAutoMarkOffline(customPlaylist);
  }
  return newPlaylistId;
}

String addSongInCustomPlaylist(
  BuildContext context,
  String playlistId,
  Map song, {
  int? indexToInsert,
}) {
  final found = _findCustomPlaylist(playlistId);
  final customPlaylist = found?.playlist;
  final isFromFolder = found?.folderIndex != null;

  if (customPlaylist != null) {
    final playlistSongs = List<dynamic>.of(customPlaylist['list'] as List);
    if (playlistSongs.any(
      (playlistElement) => playlistElement['ytid'] == song['ytid'],
    )) {
      return context.l10n!.songAlreadyInPlaylist;
    }
    if (indexToInsert != null) {
      final safeIndex = indexToInsert.clamp(0, playlistSongs.length);
      playlistSongs.insert(safeIndex, song);
    } else {
      playlistSongs.add(song);
    }
    customPlaylist['list'] = playlistSongs;
    unawaited(_saveCustomPlaylist(isFromFolder));

    offlinePlaylistService.checkAndAutoMarkOffline(customPlaylist);
    return context.l10n!.songAdded;
  } else {
    logger.log('Custom playlist not found for ytid: $playlistId');
    return context.l10n!.error;
  }
}

List<Map> getUserCustomPlaylists() {
  return [
    ...userCustomPlaylists.value
        .where((p) => p['source'] == 'user-created')
        .cast<Map>(),
    for (final folder in userPlaylistFolders.value)
      ...(folder['playlists'] as List<dynamic>? ?? [])
          .where((p) => p['source'] == 'user-created')
          .cast<Map>(),
  ];
}

/// The ytids of every song in [playlists].
Set<String> songIdsOf(Iterable<Map> playlists) => {
  for (final playlist in playlists)
    for (final song in playlist['list'] as List? ?? const [])
      song['ytid'].toString(),
};

String addSongsInCustomPlaylist(
  BuildContext context,
  String playlistId,
  List<dynamic> songs,
) {
  final found = _findCustomPlaylist(playlistId);
  final customPlaylist = found?.playlist;
  final isFromFolder = found?.folderIndex != null;

  if (customPlaylist != null) {
    final playlistSongs = List<dynamic>.of(customPlaylist['list'] as List);

    final newSongs = <dynamic>[];
    for (final song in songs) {
      final alreadyExists = playlistSongs.any(
        (playlistElement) => playlistElement['ytid'] == song['ytid'],
      );
      if (!alreadyExists) {
        playlistSongs.add(song);
        newSongs.add(song);
      }
    }

    if (newSongs.isNotEmpty) {
      customPlaylist['list'] = playlistSongs;
      unawaited(_saveCustomPlaylist(isFromFolder));
      offlinePlaylistService.checkAndAutoMarkOffline(customPlaylist);
      return context.l10n!.addedSuccess;
    } else {
      return context.l10n!.songAlreadyInPlaylist;
    }
  } else {
    logger.log('Custom playlist not found for ytid: $playlistId');
    return context.l10n!.error;
  }
}

/// Persist the destination before removing anything from the source.
/// One occurrence moves per song handed over: a song that sits twice in
/// the source keeps its other copy there, and the destination, which
/// holds a song once, gains it only when it did not have it.
Future<int> moveSongsToCustomPlaylist(
  String from,
  String to,
  List<Map> songs,
) async {
  final source = _findCustomPlaylist(from);
  final target = _findCustomPlaylist(to);
  if (from == to ||
      source == null ||
      target == null ||
      source.playlist['source'] != 'user-created' ||
      target.playlist['source'] != 'user-created')
    return 0;
  // The occurrences actually in the source, in selection order.
  final remaining = List<dynamic>.of(source.playlist['list'] as List);
  final moving = <Map>[];
  for (final song in songs) {
    var index = remaining.indexWhere((entry) => identical(entry, song));
    if (index < 0) {
      index = remaining.indexWhere((entry) => entry['ytid'] == song['ytid']);
    }
    if (index < 0) continue;
    moving.add(remaining.removeAt(index) as Map);
  }
  final destination = List<dynamic>.of(target.playlist['list'] as List);
  final present = destination.map((song) => song['ytid']).toSet();
  // Preserve the order of selection, including when the source is sorted.
  final added = <Map>[];
  for (final song in moving) {
    if (present.add(song['ytid'])) {
      destination.add(song);
      added.add(song);
    }
  }
  target.playlist['list'] = destination;
  try {
    await _saveCustomPlaylist(target.folderIndex != null);
  } catch (_) {
    // The destination was already published with the added songs: take
    // back out only the copies this move added, and publish that, so a
    // later save does not persist a ghost copy of a move that failed.
    final back = _findCustomPlaylist(to);
    if (back != null && added.isNotEmpty) {
      final restored = List<dynamic>.of(back.playlist['list'] as List);
      for (final song in added) {
        var index = restored.indexWhere((entry) => identical(entry, song));
        if (index < 0) {
          index = restored.lastIndexWhere(
            (entry) => entry['ytid'] == song['ytid'],
          );
        }
        if (index >= 0) restored.removeAt(index);
      }
      back.playlist['list'] = restored;
      try {
        await _saveCustomPlaylist(back.folderIndex != null);
      } catch (_) {
        // Saving is what just failed; the published list is corrected
        // either way, which is what a later save would write.
      }
    }
    rethrow;
  }
  // Read the source again: an undo or another move may have changed it.
  final current = _findCustomPlaylist(from);
  if (current != null) {
    final before = List<dynamic>.of(current.playlist['list'] as List);
    final after = List<dynamic>.of(before);
    for (final song in moving) {
      var index = after.indexWhere((entry) => identical(entry, song));
      if (index < 0) {
        index = after.indexWhere((entry) => entry['ytid'] == song['ytid']);
      }
      if (index >= 0) after.removeAt(index);
    }
    current.playlist['list'] = after;
    final inFolder = current.folderIndex != null;
    try {
      await _saveCustomPlaylist(inFolder);
    } catch (_) {
      current.playlist['list'] = before;
      if (inFolder) {
        userPlaylistFolders.value = [...userPlaylistFolders.value];
      } else {
        userCustomPlaylists.value = [...userCustomPlaylists.value];
      }
      // The songs stay where they were, not in both playlists: only the
      // copies this move added come back out of the destination.
      final back = _findCustomPlaylist(to);
      if (back != null && added.isNotEmpty) {
        final destination = List<dynamic>.of(back.playlist['list'] as List);
        for (final song in added) {
          var index = destination.indexWhere((entry) => identical(entry, song));
          if (index < 0) {
            index = destination.lastIndexWhere(
              (entry) => entry['ytid'] == song['ytid'],
            );
          }
          if (index >= 0) destination.removeAt(index);
        }
        back.playlist['list'] = destination;
        try {
          await _saveCustomPlaylist(back.folderIndex != null);
        } catch (_) {
          // The move failed already; this is only the cleanup.
        }
      }
      rethrow;
    }
    offlinePlaylistService.checkAndAutoMarkOffline(current.playlist);
  }
  offlinePlaylistService.checkAndAutoMarkOffline(target.playlist);
  return moving.length;
}

/// Stores [updated] as the playlist you made with [playlistId], wherever it
/// lives (the main list or a folder). False when there is none.
Future<bool> replaceCustomPlaylist(String playlistId, Map updated) async {
  final found = _findCustomPlaylist(playlistId);
  if (found == null) return false;
  final songs = updated['list'] ?? found.playlist['list'] ?? <dynamic>[];
  if (songs is! List) return false;
  final replacement = <String, dynamic>{
    ...updated,
    'ytid': found.playlist['ytid'],
    'list': List<dynamic>.of(songs),
  };

  if (found.folderIndex case final folderIndex?) {
    final folders = [...userPlaylistFolders.value];
    final folder = folders[folderIndex];
    final members = List<dynamic>.of(folder['playlists'] as List)
      ..[found.index] = replacement;
    folders[folderIndex] = {...folder, 'playlists': members};
    await _writeCustomPlaylistCollection(
      userPlaylistFolders,
      'playlistFolders',
      folders,
    );
  } else {
    final playlists = [...userCustomPlaylists.value]
      ..[found.index] = replacement;
    await _writeCustomPlaylistCollection(
      userCustomPlaylists,
      'customPlaylists',
      playlists,
    );
  }
  return true;
}

Future<void> _writeCustomPlaylistCollection(
  ValueNotifier<List<Map>> playlists,
  String key,
  List<Map> next,
) async {
  final previous = playlists.value;
  playlists.value = next;
  try {
    await addOrUpdateData<List<Map>>('user', key, next);
  } catch (_) {
    if (identical(playlists.value, next)) playlists.value = previous;
    rethrow;
  }
}

/// Saves the name and cover against the current playlist, including changes
/// to its songs made while the editor was open.
Future<bool> updateCustomPlaylistMetadata(String playlistId, Map edit) async {
  final current = _findCustomPlaylist(playlistId)?.playlist;
  if (current == null) return false;
  final updated = <String, dynamic>{...current, 'title': edit['title']}
    ..remove('image');
  if (edit['image'] case final String image when image.isNotEmpty) {
    updated['image'] = image;
  }
  if (!await replaceCustomPlaylist(playlistId, updated)) return false;
  await syncOfflinePlaylistMetadata(updated);
  return true;
}

Future<void> _saveCustomPlaylist(bool inFolder) async {
  if (inFolder) {
    userPlaylistFolders.value = [...userPlaylistFolders.value];
    await addOrUpdateData<List>(
      'user',
      'playlistFolders',
      userPlaylistFolders.value,
    );
  } else {
    userCustomPlaylists.value = [...userCustomPlaylists.value];
    await addOrUpdateData<List>(
      'user',
      'customPlaylists',
      userCustomPlaylists.value,
    );
  }
}

/// Inserts manual CSV matches next to the remaining imports. Existing tracks
/// keep their relative order, and tracks removed during review stay removed.
Future<int> insertReviewedPlaylistSongs(
  String playlistId,
  Map<int, Map> imported,
  Map<int, Map> reviewed,
) async {
  final found = _findCustomPlaylist(playlistId);
  final stored = found?.playlist['list'];
  if (found == null || stored is! List) return 0;
  final songs = List<dynamic>.of(stored);
  final remainingIds = songIdsOf([found.playlist]);
  final csvPositions = <String, int>{};
  final importedRows = imported.keys.toList()..sort();
  for (final row in importedRows) {
    final id = imported[row]?['ytid']?.toString();
    if (id != null) csvPositions.putIfAbsent(id, () => row);
  }

  var inserted = 0;
  final reviewedRows = reviewed.keys.toList()..sort();
  for (final row in reviewedRows) {
    final song = reviewed[row]!;
    final id = song['ytid']?.toString();
    if (id == null || id.isEmpty || !remainingIds.add(id)) continue;
    int? previousIndex;
    int? previousRow;
    int? nextIndex;
    int? nextRow;
    for (final (index, current) in songs.indexed) {
      if (current is! Map) continue;
      final position = csvPositions[current['ytid']?.toString()];
      if (position == null) continue;
      if (position < row && (previousRow == null || position > previousRow)) {
        previousIndex = index;
        previousRow = position;
      }
      if (position > row && (nextRow == null || position < nextRow)) {
        nextIndex = index;
        nextRow = position;
      }
    }
    final index =
        nextIndex ?? (previousIndex == null ? songs.length : previousIndex + 1);
    songs.insert(index, song);
    csvPositions[id] = row;
    inserted++;
  }
  if (inserted > 0) {
    final updated = {...found.playlist, 'list': songs};
    if (!await replaceCustomPlaylist(playlistId, updated)) return 0;
    offlinePlaylistService.checkAndAutoMarkOffline(updated);
  }
  return inserted;
}

/// Reorder the full stored playlist, refusing a stale or filtered subset.
/// The same song may sit in the playlist twice: the copies asked for must
/// be the copies stored, each place taking the stored song, so metadata
/// renamed since the request was taken is kept.
bool reorderCustomPlaylist(String playlistId, List<dynamic> orderedSongs) {
  final found = _findCustomPlaylist(playlistId);
  if (found == null || found.playlist['source'] != 'user-created') return false;
  final current = found.playlist['list'] as List? ?? [];
  if (current.length != orderedSongs.length) return false;
  // Stored copies indexed three ways, each queue in stored order: the very
  // map, the metadata it carries, and its id. Taking a copy marks its
  // place, so the other queues skip it.
  final byIdentity = Map<dynamic, List<int>>.identity();
  final byMetadata = <(dynamic, dynamic, dynamic), List<int>>{};
  final byId = <dynamic, List<int>>{};
  for (final (index, song) in current.indexed) {
    (byIdentity[song] ??= []).add(index);
    (byMetadata[(song['ytid'], song['title'], song['artist'])] ??= []).add(
      index,
    );
    (byId[song['ytid']] ??= []).add(index);
  }
  final taken = List<bool>.filled(current.length, false);
  final asked = Set<dynamic>.identity();
  int? take(List<int>? queue) {
    if (queue == null) return null;
    for (final index in queue) {
      if (!taken[index]) {
        taken[index] = true;
        return index;
      }
    }
    return null;
  }

  final reordered = <dynamic>[];
  for (final song in orderedSongs) {
    // The very copy that was dragged, when it is still stored: with the
    // same song twice under different titles, taking the first copy by id
    // would put the wrong occurrence where the dragged one was dropped.
    var index = take(byIdentity[song]);
    if (index == null && asked.contains(song)) {
      // The same occurrence asked for twice is a stale request, not a
      // reorder of the copies that are stored.
      return false;
    }
    // An older snapshot holds copies of the maps: tell its duplicates
    // apart by the metadata they carried, and keep the stored song, so
    // a rename since the snapshot is not written back over it.
    index ??= take(byMetadata[(song['ytid'], song['title'], song['artist'])]);
    index ??= take(byId[song['ytid']]);
    if (index == null) return false;
    asked.add(song);
    reordered.add(current[index]);
  }
  found.playlist['list'] = reordered;
  unawaited(_saveCustomPlaylist(found.folderIndex != null));
  return true;
}

/// Removes [songToRemove] from [playlist] as stored, keeping tracks added
/// since the caller's copy was taken. With [removeOneAtIndex], only that
/// occurrence goes, and only if it still holds the song; without it, every
/// copy goes.
bool removeSongFromPlaylist(
  Map playlist,
  Map songToRemove, {
  int? removeOneAtIndex,
}) {
  try {
    final current = _currentPlaylist(playlist);
    if (current == null || current['list'] == null) return false;

    final playlistSongs = List<dynamic>.from(current['list']);
    if (removeOneAtIndex != null) {
      if (removeOneAtIndex < 0 ||
          removeOneAtIndex >= playlistSongs.length ||
          playlistSongs[removeOneAtIndex]['ytid'] != songToRemove['ytid']) {
        return false;
      }
      playlistSongs.removeAt(removeOneAtIndex);
    } else {
      final initialLength = playlistSongs.length;
      playlistSongs.removeWhere((song) => song['ytid'] == songToRemove['ytid']);
      if (playlistSongs.length == initialLength) return false;
    }

    return _storePlaylistSongs(playlist, playlistSongs);
  } catch (e, stackTrace) {
    logger.log(
      'Error while removing song from playlist: ',
      error: e,
      stackTrace: stackTrace,
    );
    return false;
  }
}

/// [playlist] as stored now, wherever it lives; null when a playlist the
/// user made is gone. Other playlists are their own stored copy.
Map? _currentPlaylist(Map playlist) {
  if (playlist['source'] != 'user-created') return playlist;
  return _findCustomPlaylist(playlist['ytid']?.toString() ?? '')?.playlist;
}

/// Removes one occurrence of each of [songs] from [playlist] in one write,
/// the very map handed over when it is still there, so ticking the second
/// copy of a song takes that copy and not the first. Returns how many went.
int removeSongsFromPlaylist(Map playlist, Iterable<Map> songs) {
  final current = _currentPlaylist(playlist);
  if (current == null) return 0;
  final remaining = List<dynamic>.from(current['list'] as List? ?? const []);
  var removed = 0;
  for (final song in songs) {
    var index = remaining.indexWhere((s) => identical(s, song));
    if (index < 0) {
      index = remaining.indexWhere((s) => s['ytid'] == song['ytid']);
    }
    if (index < 0) continue;
    remaining.removeAt(index);
    removed++;
  }
  if (removed == 0 || !_storePlaylistSongs(playlist, remaining)) return 0;
  return removed;
}

/// A song taken out of a playlist, the place it had in it, and how many
/// copies of it the playlist held before the removal, so putting it back
/// never makes more copies than there were.
typedef RemovedPlaylistSong = ({int index, Map song, int copies});

/// Where each of [songs] stands in [playlist]'s stored songs, to put them
/// back with [restoreSongsInPlaylist] after a removal. One occurrence per
/// song, the very map handed over when it is still there; with [allCopies],
/// every occurrence, for a removal that takes every copy.
List<RemovedPlaylistSong> playlistSongPlaces(
  Map playlist,
  Iterable<Map> songs, {
  bool allCopies = false,
}) {
  final current = _currentPlaylist(playlist);
  if (current == null) return const [];
  final remaining = List<dynamic>.from(current['list'] as List? ?? const []);
  final places = List<int>.generate(remaining.length, (i) => i);
  final copies = <dynamic, int>{};
  for (final song in remaining) {
    copies[song['ytid']] = (copies[song['ytid']] ?? 0) + 1;
  }
  final found = <RemovedPlaylistSong>[];
  void take(int index, dynamic ytid) {
    found.add((
      index: places[index],
      song: remaining[index] as Map,
      copies: copies[ytid] ?? 0,
    ));
    remaining.removeAt(index);
    places.removeAt(index);
  }

  for (final song in songs) {
    if (allCopies) {
      var index = remaining.indexWhere((s) => s['ytid'] == song['ytid']);
      while (index >= 0) {
        take(index, song['ytid']);
        index = remaining.indexWhere((s) => s['ytid'] == song['ytid']);
      }
      continue;
    }
    var index = remaining.indexWhere((s) => identical(s, song));
    if (index < 0) {
      index = remaining.indexWhere((s) => s['ytid'] == song['ytid']);
    }
    if (index >= 0) take(index, song['ytid']);
  }
  return found;
}

/// The place of the song at [index] in [playlist]'s stored songs, to put
/// that occurrence back with [restoreSongsInPlaylist] after removing it.
/// Null when the stored songs have no such place.
RemovedPlaylistSong? playlistSongPlaceAt(Map playlist, int index) {
  final current = _currentPlaylist(playlist);
  final songs = current?['list'] as List? ?? const [];
  if (index < 0 || index >= songs.length || songs[index] is! Map) return null;
  final song = songs[index] as Map;
  return (
    index: index,
    song: song,
    copies: songs.where((s) => s is Map && s['ytid'] == song['ytid']).length,
  );
}

/// Puts [removed] back in [playlist], each where it was, in one write.
/// A copy that is in it again, or never left, counts towards how many
/// copies there were, so an undo restores the multiplicity it took and
/// no more. Returns how many came back.
int restoreSongsInPlaylist(
  Map playlist,
  Iterable<RemovedPlaylistSong> removed,
) {
  final current = _currentPlaylist(playlist);
  if (current == null) return 0;
  final songs = List<dynamic>.from(current['list'] as List? ?? const []);
  final present = <dynamic, int>{};
  for (final song in songs) {
    present[song['ytid']] = (present[song['ytid']] ?? 0) + 1;
  }
  var restored = 0;
  for (final entry in [...removed]..sort((a, b) => a.index - b.index)) {
    final ytid = entry.song['ytid'];
    if ((present[ytid] ?? 0) >= entry.copies) continue;
    songs.insert(entry.index.clamp(0, songs.length), entry.song);
    present[ytid] = (present[ytid] ?? 0) + 1;
    restored++;
  }
  if (restored == 0 || !_storePlaylistSongs(playlist, songs)) return 0;
  return restored;
}

/// Swaps songs of [playlist] for others, each in its own place: the keys of
/// [replacements] are the ytids to leave, the values the songs to take over.
/// A replacement already in the playlist just removes the old song. Returns
/// the ytids that were swapped: none when nothing changed.
Set<String> replaceSongsInPlaylist(
  Map playlist,
  Map<String, Map> replacements,
) {
  final songs = List<dynamic>.from(playlist['list'] as List? ?? const []);
  final present = {for (final song in songs) song['ytid']?.toString()};
  final replaced = <String>{};
  final result = <dynamic>[];
  for (final song in songs) {
    final id = song['ytid']?.toString();
    final replacement = replacements[id];
    if (replacement == null || replacement['ytid']?.toString() == id) {
      result.add(song);
      continue;
    }
    replaced.add(id!);
    if (present.add(replacement['ytid']?.toString())) result.add(replacement);
  }
  if (replaced.isEmpty || !_storePlaylistSongs(playlist, result)) return {};
  return replaced;
}

/// Saves [playlistSongs] as [playlist]'s songs, wherever it is kept.
bool _storePlaylistSongs(Map playlist, List<dynamic> playlistSongs) {
  playlist['list'] = playlistSongs;
  try {
    if (playlist['source'] == 'user-created') {
      final stored = _findCustomPlaylist(playlist['ytid']?.toString() ?? '');
      if (stored == null) return false;
      stored.playlist['list'] = playlistSongs;
      unawaited(_saveCustomPlaylist(stored.folderIndex != null));
    } else {
      final playlistId = playlist['ytid']?.toString();

      final likedIndex = userLikedPlaylists.value.indexWhere(
        (p) => p['ytid']?.toString() == playlistId,
      );
      if (likedIndex != -1) {
        final updatedLiked = List<Map>.from(userLikedPlaylists.value);
        updatedLiked[likedIndex] = {
          ...updatedLiked[likedIndex],
          'list': playlistSongs,
        };
        userLikedPlaylists.value = updatedLiked;
        unawaited(
          addOrUpdateData<List>(
            'user',
            'likedPlaylists',
            userLikedPlaylists.value,
          ),
        );
      }

      if (playlistId != null && playlistId.isNotEmpty) {
        unawaited(
          addOrUpdateData<List>(
            'cache',
            'playlistSongs$playlistId',
            playlistSongs,
          ),
        );
      }
    }
  } catch (e, stackTrace) {
    logger.log(
      'Error saving playlist changes',
      error: e,
      stackTrace: stackTrace,
    );
    return false;
  }

  return true;
}

void removeUserPlaylist(String playlistId) {
  final normalizedId = playlistId.trim();
  if (normalizedId.isEmpty) return;

  final updatedPlaylists = List<String>.from(userPlaylists.value)
    ..removeWhere((id) => id == normalizedId);
  userPlaylists.value = updatedPlaylists;

  final foldersChanged = _removePlaylistFromFolders(normalizedId);
  final likedChanged = _removePlaylistFromLikedPlaylists(normalizedId);
  _unpinPlaylist(normalizedId);

  unawaited(addOrUpdateData<List>('user', 'playlists', userPlaylists.value));
  if (foldersChanged) {
    unawaited(
      addOrUpdateData<List>(
        'user',
        'playlistFolders',
        userPlaylistFolders.value,
      ),
    );
  }
  if (likedChanged) {
    unawaited(
      addOrUpdateData<List>('user', 'likedPlaylists', userLikedPlaylists.value),
    );
  }
}

void removeUserPlaylistEntry(Map playlist) {
  final playlistId = playlist['ytid']?.toString().trim() ?? '';
  if (playlistId.isEmpty) return;

  final source = playlist['source']?.toString();
  if (PlaylistUtils.isCustomPlaylist(playlist)) {
    removeUserCustomPlaylist(playlistId);
    return;
  }

  if (source == 'user-youtube') {
    removeUserPlaylist(playlistId);
    return;
  }

  final existsInCustom = userCustomPlaylists.value.any(
    (p) => p['ytid']?.toString() == playlistId,
  );

  if (existsInCustom) {
    removeUserCustomPlaylist(playlistId);
  } else {
    removeUserPlaylist(playlistId);
  }
}

void removeUserCustomPlaylist(dynamic playlist) {
  try {
    final playlistId = (playlist is Map ? playlist['ytid'] : playlist)
        ?.toString()
        .trim();
    if (playlistId == null || playlistId.isEmpty) return;

    final updatedPlaylists = List<Map>.from(userCustomPlaylists.value)
      ..removeWhere((p) => p['ytid']?.toString() == playlistId);
    userCustomPlaylists.value = updatedPlaylists;

    final foldersChanged = _removePlaylistFromFolders(playlistId);
    final likedChanged = _removePlaylistFromLikedPlaylists(playlistId);
    _unpinPlaylist(playlistId);

    unawaited(
      addOrUpdateData<List>(
        'user',
        'customPlaylists',
        userCustomPlaylists.value,
      ),
    );
    if (foldersChanged) {
      unawaited(
        addOrUpdateData<List>(
          'user',
          'playlistFolders',
          userPlaylistFolders.value,
        ),
      );
    }
    if (likedChanged) {
      unawaited(
        addOrUpdateData<List>(
          'user',
          'likedPlaylists',
          userLikedPlaylists.value,
        ),
      );
    }
  } catch (e, stackTrace) {
    logger.log(
      'Error removing custom playlist',
      error: e,
      stackTrace: stackTrace,
    );
  }
}

bool _removePlaylistFromFolders(String playlistId) {
  var changed = false;
  final updatedFolders = List<Map>.from(userPlaylistFolders.value);

  for (final folder in updatedFolders) {
    final folderPlaylists = List<Map>.from(folder['playlists'] ?? []);
    final previousLength = folderPlaylists.length;
    folderPlaylists.removeWhere(
      (playlist) => playlist['ytid']?.toString() == playlistId,
    );

    if (folderPlaylists.length != previousLength) {
      folder['playlists'] = folderPlaylists;
      changed = true;
    }
  }

  if (changed) {
    userPlaylistFolders.value = updatedFolders;
  }

  return changed;
}

bool _removePlaylistFromLikedPlaylists(String playlistId) {
  final updatedLikedPlaylists = _deduplicateLikedPlaylists(
    userLikedPlaylists.value,
  )..removeWhere((playlist) => playlist['ytid']?.toString() == playlistId);

  if (_likedPlaylistIdsAreEqual(
    userLikedPlaylists.value,
    updatedLikedPlaylists,
  )) {
    return false;
  }
  userLikedPlaylists.value = List<Map>.from(updatedLikedPlaylists);
  return true;
}

String createPlaylistFolder(String folderName, [BuildContext? context]) {
  if (folderName.trim().isEmpty) {
    return context?.l10n?.enterFolderName ?? 'Please enter a folder name';
  }

  final exists = userPlaylistFolders.value.any(
    (folder) =>
        folder['name'].toString().toLowerCase() ==
        folderName.trim().toLowerCase(),
  );

  if (exists) {
    return context?.l10n?.folderAlreadyExists ?? 'Folder already exists';
  }

  final newFolder = {
    'id': DateTime.now().millisecondsSinceEpoch.toString(),
    'name': folderName.trim(),
    'playlists': <Map>[],
    'createdAt': DateTime.now().millisecondsSinceEpoch,
  };

  userPlaylistFolders.value = [...userPlaylistFolders.value, newFolder];
  unawaited(
    addOrUpdateData<List>('user', 'playlistFolders', userPlaylistFolders.value),
  );
  return context?.l10n?.addedSuccess ?? 'Added successfully';
}

String renamePlaylistFolder(
  String folderId,
  String newName, [
  BuildContext? context,
]) {
  if (newName.trim().isEmpty) {
    return context?.l10n?.enterFolderName ?? 'Please enter a folder name';
  }

  final updatedFolders = List<Map>.from(userPlaylistFolders.value);
  final folderIndex = updatedFolders.indexWhere((f) => f['id'] == folderId);

  if (folderIndex == -1) {
    return context?.l10n?.error ?? 'Error';
  }

  final exists = updatedFolders.any(
    (folder) =>
        folder['id'] != folderId &&
        folder['name'].toString().toLowerCase() == newName.trim().toLowerCase(),
  );

  if (exists) {
    return context?.l10n?.folderAlreadyExists ?? 'Folder already exists';
  }

  updatedFolders[folderIndex]['name'] = newName.trim();
  userPlaylistFolders.value = updatedFolders;

  unawaited(
    addOrUpdateData<List>('user', 'playlistFolders', userPlaylistFolders.value),
  );
  return context?.l10n?.folderUpdated ?? 'Folder updated successfully';
}

String movePlaylistToFolder(
  Map playlist,
  String? folderId,
  BuildContext context,
) {
  try {
    // Move the stored playlist, not a possibly stale copy.
    if (playlist['source'] == 'user-created') {
      playlist =
          _findCustomPlaylist(playlist['ytid']?.toString() ?? '')?.playlist ??
          playlist;
    }
    final updatedFolders = List<Map>.from(userPlaylistFolders.value);
    final updatedCustomPlaylists = List<Map>.from(userCustomPlaylists.value);
    final updatedYoutubePlaylists = List<String>.from(userPlaylists.value);

    for (final folder in updatedFolders) {
      final folderPlaylists = List<Map>.from(
        folder['playlists'] ?? [],
      )..removeWhere((p) => p['ytid'] != null && p['ytid'] == playlist['ytid']);
      folder['playlists'] = folderPlaylists;
    }

    if (folderId != null) {
      final targetFolder = updatedFolders.firstWhere(
        (folder) => folder['id'] == folderId,
        orElse: () => {},
      );

      if (targetFolder.isNotEmpty) {
        final folderPlaylists = List<Map>.from(targetFolder['playlists'] ?? [])
          ..add(playlist);
        targetFolder['playlists'] = folderPlaylists;

        if (playlist['source'] == 'user-created') {
          updatedCustomPlaylists.removeWhere(
            (p) => p['ytid'] == playlist['ytid'],
          );
        } else if (playlist['source'] == 'user-youtube') {
          updatedYoutubePlaylists.removeWhere((p) => p == playlist['ytid']);
        }
      } else {
        logger.log(
          'Target folder with id $folderId not found for moving playlist',
        );
        return context.l10n!.error;
      }
    } else {
      if (playlist['source'] == 'user-created') {
        if (!updatedCustomPlaylists.any((p) => p['ytid'] == playlist['ytid'])) {
          updatedCustomPlaylists.add(playlist);
        }
      } else if (playlist['source'] == 'user-youtube') {
        if (!updatedYoutubePlaylists.contains(playlist['ytid'])) {
          updatedYoutubePlaylists.add(playlist['ytid']);
        }
      }
    }

    userPlaylistFolders.value = updatedFolders;
    userCustomPlaylists.value = updatedCustomPlaylists;
    userPlaylists.value = updatedYoutubePlaylists;

    unawaited(
      addOrUpdateData<List>(
        'user',
        'playlistFolders',
        userPlaylistFolders.value,
      ),
    );
    unawaited(
      addOrUpdateData<List>(
        'user',
        'customPlaylists',
        userCustomPlaylists.value,
      ),
    );
    unawaited(addOrUpdateData<List>('user', 'playlists', userPlaylists.value));

    return '${context.l10n!.addedSuccess}!';
  } catch (e, stackTrace) {
    logger.log(
      'Error moving playlist to folder',
      error: e,
      stackTrace: stackTrace,
    );
    return context.l10n!.error;
  }
}

String deletePlaylistFolder(String folderId, [BuildContext? context]) {
  try {
    final updatedFolders = List<Map>.from(userPlaylistFolders.value);
    final folderToDelete = updatedFolders.firstWhere(
      (folder) => folder['id'] == folderId,
      orElse: () => {},
    );

    if (folderToDelete.isNotEmpty) {
      final folderPlaylists = List<Map>.from(folderToDelete['playlists'] ?? []);
      final updatedCustomPlaylists = List<Map>.from(userCustomPlaylists.value);
      final updatedYoutubePlaylists = List<String>.from(userPlaylists.value);

      for (final playlist in folderPlaylists) {
        if (playlist['source'] == 'user-created') {
          if (playlist['ytid'] != null &&
              !updatedCustomPlaylists.any(
                (p) => p['ytid'] == playlist['ytid'],
              )) {
            updatedCustomPlaylists.add(playlist);
          }
        } else if (playlist['source'] == 'user-youtube') {
          if (playlist['ytid'] != null &&
              !updatedYoutubePlaylists.contains(playlist['ytid'])) {
            updatedYoutubePlaylists.add(playlist['ytid']);
          }
        }
      }

      updatedFolders.removeWhere((folder) => folder['id'] == folderId);

      userPlaylistFolders.value = updatedFolders;
      userCustomPlaylists.value = updatedCustomPlaylists;
      userPlaylists.value = updatedYoutubePlaylists;

      unawaited(
        addOrUpdateData<List>(
          'user',
          'playlistFolders',
          userPlaylistFolders.value,
        ),
      );
      unawaited(
        addOrUpdateData<List>(
          'user',
          'customPlaylists',
          userCustomPlaylists.value,
        ),
      );
      unawaited(
        addOrUpdateData<List>('user', 'playlists', userPlaylists.value),
      );

      return context?.l10n?.folderDeleted ?? 'Folder deleted successfully';
    }
    return context?.l10n?.error ?? 'Error';
  } catch (e, stackTrace) {
    logger.log(
      'Error deleting playlist folder',
      error: e,
      stackTrace: stackTrace,
    );
    return context?.l10n?.error ?? 'Error';
  }
}

List<Map> getPlaylistsInFolder(String folderId) {
  try {
    final folder = userPlaylistFolders.value.firstWhere(
      (folder) => folder['id'] == folderId,
      orElse: () => {},
    );
    return List<Map>.from(folder['playlists'] ?? []);
  } catch (e, stackTrace) {
    logger.log(
      'Error getting playlists in folder',
      error: e,
      stackTrace: stackTrace,
    );
    return [];
  }
}

List<Map> getPlaylistsNotInFolders() {
  final playlistsInFolders = <String>{};
  for (final folder in userPlaylistFolders.value) {
    final folderPlaylists = folder['playlists'] as List<dynamic>? ?? [];
    for (final playlist in folderPlaylists) {
      final playlistId = _playlistId(playlist is Map ? playlist['ytid'] : null);
      if (playlistId != null) {
        playlistsInFolders.add(playlistId);
      }
    }
  }

  return userCustomPlaylists.value
      .where((playlist) {
        final playlistId = _playlistId(playlist['ytid']);
        return playlistId == null || !playlistsInFolders.contains(playlistId);
      })
      .toList()
      .cast<Map>();
}

Future<List> getPlaylists({
  String? query,
  int? playlistsNum,
  String type = 'all',
}) async {
  if (playlists.isEmpty || (playlistsNum == null && query == null)) {
    logger.log('No playlists available');
    return [];
  }

  if (query != null && playlistsNum == null) {
    final lowercaseQuery = query.toLowerCase();
    final filteredPlaylists = playlists.where((playlist) {
      final title = playlist['title'].toLowerCase();
      final matchesQuery = title.contains(lowercaseQuery);
      final matchesType =
          type == 'all' ||
          (type == 'album' && playlist['isAlbum'] == true) ||
          (type == 'playlist' && playlist['isAlbum'] != true);
      return matchesQuery && matchesType;
    }).toList();

    final searchTerm = type == 'album' ? '$query album' : query;

    late final Iterable searchResultsIterable;
    try {
      searchResultsIterable = await ytClient.search.searchContent(
        searchTerm,
        filter: TypeFilters.playlist,
      );
    } catch (e, st) {
      logger.log(
        'Error while searching online songs:',
        error: e,
        stackTrace: st,
      );
      if (useProxy.value) {
        final proxyYt = await ProxyManager().getYoutubeExplodeClient();
        if (proxyYt != null) {
          try {
            searchResultsIterable = await proxyYt.search.searchContent(
              searchTerm,
              filter: TypeFilters.playlist,
            );
          } catch (e2, st2) {
            logger.log('Proxy search failed:', error: e2, stackTrace: st2);
            searchResultsIterable = <dynamic>[];
          } finally {
            try {
              proxyYt.close();
            } catch (_) {}
          }
        } else {
          searchResultsIterable = <dynamic>[];
        }
      } else {
        searchResultsIterable = <dynamic>[];
      }
    }

    final existingYtIds = onlinePlaylists.value
        .map((p) => _playlistId(p['ytid']))
        .whereType<String>()
        .toSet();

    final newPlaylists = searchResultsIterable
        .whereType<SearchPlaylist>()
        .map((playlist) {
          final playlistMap = {
            'ytid': playlist.id.toString(),
            'title': playlist.title,
            // A playlist without thumbnails keeps its place with no
            // cover, like a failed fetch does, instead of taking the
            // whole section down with it.
            'image': playlist.thumbnails.firstOrNull?.url.toString(),
            'source': 'youtube',
            'list': [],
          };
          if (!existingYtIds.contains(playlistMap['ytid'])) {
            existingYtIds.add(playlistMap['ytid'].toString());
            return playlistMap;
          }
          return null;
        })
        .whereType<Map<String, dynamic>>()
        .toList();
    onlinePlaylists.value = [...onlinePlaylists.value, ...newPlaylists];
    return filteredPlaylists.isNotEmpty
        ? filteredPlaylists
        : onlinePlaylists.value
              .where((p) => p['title'].toLowerCase().contains(lowercaseQuery))
              .toList();
  }

  if (playlistsNum != null && query == null) {
    final suggestedPlaylists = List<Map>.from(playlists)..shuffle();
    return suggestedPlaylists.take(playlistsNum).toList();
  }

  if (type != 'all') {
    return playlists.where((playlist) {
      return type == 'album'
          ? playlist['isAlbum'] == true
          : playlist['isAlbum'] != true;
    }).toList();
  }

  return playlists;
}

Future<List<Map<String, dynamic>>> searchArtists(
  String query, {
  int limit = 5,
  bool verifiedOnly = true,
}) async {
  return searchVerifiedArtists(query, limit: limit);
}

Future<List<dynamic>> getUserPlaylistsNotInFolders() async {
  final playlistsInFolders = <String>{};
  for (final folder in userPlaylistFolders.value) {
    final folderPlaylists = folder['playlists'] as List<dynamic>? ?? [];
    for (final playlist in folderPlaylists) {
      if (playlist is Map && playlist['source'] == 'user-youtube') {
        final playlistId = _playlistId(playlist['ytid']);
        if (playlistId != null) playlistsInFolders.add(playlistId);
      }
    }
  }

  final allUserPlaylists = await getUserPlaylists();
  return allUserPlaylists.where((playlist) {
    return !playlistsInFolders.contains(_playlistId(playlist['ytid']));
  }).toList();
}

bool playlistExistsAnywhere(String playlistId) {
  final normalizedId = playlistId.trim();
  if (normalizedId.isEmpty) return false;

  if (userPlaylists.value.any((id) => id == normalizedId)) {
    return true;
  }

  if (userCustomPlaylists.value.any(
    (p) => p['ytid']?.toString() == normalizedId,
  )) {
    return true;
  }

  for (final folder in userPlaylistFolders.value) {
    final folderPlaylists = folder['playlists'] as List<dynamic>? ?? [];
    if (folderPlaylists.any((p) => p['ytid']?.toString() == normalizedId)) {
      return true;
    }
  }

  return false;
}

int findPlaylistIndexByYtId(String ytid) {
  for (var i = 0; i < playlists.length; i++) {
    if (playlists[i]['ytid'] == ytid) {
      return i;
    }
  }
  return -1;
}

Future<Map?> getPlaylistInfoForWidget(
  dynamic id, {
  bool isArtist = false,
  String? artistName,
  String? artistImage,
  String? sourceSongId,
  String? sourceVideoAuthor,
  bool preferredVerified = false,
  bool forceRefresh = false,
}) async {
  if (id == null) return null;
  final normalizedId = id.toString().trim();
  if (normalizedId.isEmpty || normalizedId == 'null') return null;
  if (isArtist) {
    final offlineArtist = _findOfflinePlaylist(normalizedId);
    if (offlineMode.value) return offlineArtist;

    // An offline artist is a snapshot of the last successful download, not an
    // online cache. Prefer the current catalog while online so a new release
    // cannot disappear again immediately after the artist is refreshed.
    final catalog = await getArtistCatalog(
      normalizedId,
      preferredName: artistName,
      preferredImage: artistImage,
      sourceSongId: sourceSongId,
      sourceVideoAuthor: sourceVideoAuthor,
      forceRefresh: forceRefresh,
      preferredVerified: preferredVerified,
    );
    if (catalog == null || catalog['catalogStatus'] == 'failed') {
      return forceRefresh ? catalog : offlineArtist ?? catalog;
    }
    return catalog;
  }
  if (normalizedId.startsWith('customId-')) {
    return _findCustomPlaylist(normalizedId)?.playlist;
  }

  final offlinePlaylist = _findOfflinePlaylist(normalizedId);
  if (offlinePlaylist != null && (!forceRefresh || offlineMode.value)) {
    return offlinePlaylist;
  }

  if (normalizedId.startsWith('MPRE')) {
    // A YouTube Music release, opened from an artist page: it reads its own
    // title, artwork and artist, so nothing else has to be passed along. Only
    // the copy above is available offline, a release is never fetched there.
    if (offlineMode.value) return null;
    return getArtistAlbum(normalizedId, forceRefresh: forceRefresh);
  }

  return _fetchYouTubePlaylist(normalizedId);
}

({Map playlist, int index, int? folderIndex})? _findCustomPlaylist(
  String playlistId,
) {
  final normalizedId = _playlistId(playlistId);
  if (normalizedId == null) return null;

  for (final (index, playlist) in userCustomPlaylists.value.indexed) {
    if (_playlistId(playlist['ytid']) == normalizedId) {
      return (playlist: playlist, index: index, folderIndex: null);
    }
  }
  for (final (folderIndex, folder) in userPlaylistFolders.value.indexed) {
    final folderPlaylists = folder['playlists'] as List<dynamic>? ?? [];
    for (final (index, playlist) in folderPlaylists.indexed) {
      if (playlist is Map && _playlistId(playlist['ytid']) == normalizedId) {
        return (playlist: playlist, index: index, folderIndex: folderIndex);
      }
    }
  }
  return null;
}

Map? _findOfflinePlaylist(String id) {
  return offlinePlaylistService.getOfflinePlaylist(id);
}

Map? _findPlaylistById(Iterable<dynamic> playlists, String id) {
  for (final playlist in playlists) {
    if (playlist is Map && playlist['ytid']?.toString() == id) {
      return playlist;
    }
  }

  return null;
}

Future<Map?> _fetchYouTubePlaylist(String id) async {
  // 1. Local DB / in-memory caches (no network).
  var playlist = _findPlaylistById(playlists, id);

  // 2. Previously fetched online playlists.
  playlist ??= _findPlaylistById(onlinePlaylists.value, id);

  // 3. Fetch from YouTube as a last resort: only this playlist, an added one
  // included, never every playlist the user added.
  if (playlist == null) {
    try {
      final ytPlaylist = await ytClient.playlists.get(id);
      playlist = {
        'ytid': ytPlaylist.id.toString(),
        'title': ytPlaylist.title,
        'image': ytPlaylist.thumbnails.mediumResUrl,
        'source': 'user-youtube',
        'list': [],
      };
      _updateOnlineCache(playlist);
    } catch (e, stackTrace) {
      logger.log(
        'Failed to fetch playlist info for id $id',
        error: e,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  // 4. Populate the song list if it is absent or empty.
  final list = playlist['list'];
  if (list == null ||
      (list is List && list.isEmpty) ||
      playlist['playlistSongsIncomplete'] == true ||
      _partialPlaylistSongIds.contains(id)) {
    await _loadSongsForPlaylist(playlist);
  }

  return playlist;
}

Future<void> _loadSongsForPlaylist(Map playlist) async {
  try {
    final playlistImage = playlist['isAlbum'] == true
        ? playlist['image'] as String?
        : null;
    final result = await _getSongsFromPlaylist(
      playlist['ytid'],
      playlistImage: playlistImage,
    );
    applyPlaylistSongLoad(
      playlist,
      songs: result.songs,
      isPartial: result.isPartial,
    );
    final playlistId = _playlistId(playlist['ytid']);
    if (playlistId != null &&
        !playlists.any((p) => _playlistId(p['ytid']) == playlistId)) {
      playlists.add(playlist);
    }
  } catch (e, stackTrace) {
    logger.log(
      'Error fetching songs for playlist ${playlist['ytid']}',
      error: e,
      stackTrace: stackTrace,
    );
    final playlistId = _playlistId(playlist['ytid']);
    if (playlistId != null) _partialPlaylistSongIds.add(playlistId);
    applyPlaylistSongLoad(playlist, songs: [], isPartial: true);
  }
}

/// Stands in for a failing cache write in tests.
@visibleForTesting
Future<void> Function(String key)? playlistSongsCacheFault;

/// Caches [songs] for the next opening. Best effort: the songs are
/// already read, and a cache that cannot be written must not throw
/// them away with it.
Future<void> _cachePlaylistSongs(String playlistId, List songs) async {
  try {
    final key = 'playlistSongs$playlistId';
    await playlistSongsCacheFault?.call(key);
    await addOrUpdateData<List>('cache', key, songs);
    // Only a completed stream reaches this cache, so an empty list here
    // is a playlist confirmed empty. The marker tells it apart from an
    // empty result whose rows were all discarded, which never caches.
    if (songs.isEmpty) {
      await addOrUpdateData<bool>('cache', '${key}_emptyConfirmed', true);
    } else {
      await deleteData('cache', '${key}_emptyConfirmed');
    }
  } catch (e, stackTrace) {
    logger.log(
      'Could not cache songs for playlist $playlistId',
      error: e,
      stackTrace: stackTrace,
    );
  }
}

Future<List> getSongsFromPlaylist(
  dynamic playlistId, {
  String? playlistImage,
}) async {
  final result = await _getSongsFromPlaylist(
    playlistId,
    playlistImage: playlistImage,
  );
  return result.songs;
}

Future<void> _readPlaylistSongs(
  dynamic playlistId,
  List<dynamic> songs, {
  String? playlistImage,
}) async {
  await for (final song in ytClient.playlists.getVideos(playlistId)) {
    songs.add(
      returnSongLayout(songs.length, song, playlistImage: playlistImage),
    );
  }
}

Future<({List songs, bool isPartial})> _getSongsFromPlaylist(
  dynamic playlistId, {
  String? playlistImage,
}) async {
  // A cached empty list only stands when it was confirmed empty; an
  // unmarked one may be rows that were all discarded, so it refetches.
  final cached = await getData('cache', 'playlistSongs$playlistId');
  if (cached is List &&
      (cached.isNotEmpty ||
          await getData(
                'cache',
                'playlistSongs${playlistId}_emptyConfirmed',
              ) ==
              true)) {
    _partialPlaylistSongIds.remove(playlistId.toString());
    return (songs: cached, isPartial: false);
  }

  // Fetch into a fresh list: a stream that fails halfway (a continuation
  // page answering an HTTP error, say) must not cache its partial songs,
  // nor an empty list for a playlist that could not be read at all. A
  // playlist that really is empty completes the stream and is cached
  // as empty.
  final songList = [];
  try {
    await _readPlaylistSongs(playlistId, songList, playlistImage: playlistImage);
    _partialPlaylistSongIds.remove(playlistId.toString());
    await _cachePlaylistSongs(playlistId.toString(), songList);
    return (songs: songList, isPartial: false);
  } catch (e, stackTrace) {
    logger.log(
      'Error fetching songs from playlist $playlistId',
      error: e,
      stackTrace: stackTrace,
    );
    // Keep what arrived, marked partial so the next open retries.
    _partialPlaylistSongIds.add(playlistId.toString());
    return (songs: songList, isPartial: true);
  }
}

Future updatePlaylistList(BuildContext context, String playlistId) async {
  final normalizedId = _playlistId(playlistId);
  if (normalizedId == null) return null;

  final index = findPlaylistIndexByYtId(normalizedId);
  Map? playlist;
  if (index != -1) {
    playlist = playlists[index];
  } else {
    playlist = _searchAppPlaylistsById(normalizedId);
    if (playlist == null && userPlaylists.value.contains(normalizedId)) {
      playlist = await _fetchYouTubePlaylist(normalizedId);
    }
  }

  if (playlist == null) {
    logger.log('Playlist with id $playlistId not found for update');
    return null;
  }

  try {
    final songList = [];
    await _readPlaylistSongs(normalizedId, songList);

    // Only a stream that completed replaces the previous list: a page
    // failing halfway leaves it as it was. The cache follows the new
    // list best effort, never the other way round.
    playlist['list'] = songList;
    playlist.remove('playlistSongsIncomplete');
    _partialPlaylistSongIds.remove(normalizedId);
    await _cachePlaylistSongs(normalizedId, songList);
    if (context.mounted) showToast(context, context.l10n!.playlistUpdated);
    return playlist;
  } catch (e, stackTrace) {
    logger.log(
      'Error updating playlist list for $playlistId',
      error: e,
      stackTrace: stackTrace,
    );
    return null;
  }
}

Future<void> renameSongInPlaylist(
  dynamic playlistId,
  dynamic songId,
  String newTitle,
  String newArtist,
) async {
  try {
    final found = _findCustomPlaylist(playlistId.toString());
    final playlist = found?.playlist;
    final isFromFolder = found?.folderIndex != null;

    if (playlist != null && playlist['list'] != null) {
      final songIndex = (playlist['list'] as List).indexWhere(
        (song) => song['ytid'] == songId,
      );

      if (songIndex != -1) {
        final updatedSongs = List<dynamic>.from(playlist['list'] as List);
        updatedSongs[songIndex] =
            Map<String, dynamic>.from(updatedSongs[songIndex] as Map)
              ..['title'] = newTitle
              ..['artist'] = newArtist;

        playlist['list'] = updatedSongs;

        if (isFromFolder) {
          userPlaylistFolders.value = List<Map>.from(userPlaylistFolders.value);
          unawaited(
            addOrUpdateData<List>(
              'user',
              'playlistFolders',
              userPlaylistFolders.value,
            ),
          );
        } else {
          final updatedPlaylists = userCustomPlaylists.value
              .map((p) => p['ytid'] == playlistId ? playlist : p)
              .toList();
          userCustomPlaylists.value = updatedPlaylists;
          unawaited(
            addOrUpdateData<List>('user', 'customPlaylists', updatedPlaylists),
          );
        }
      }
    }
  } catch (e, stackTrace) {
    logger.log(
      'Error renaming song in playlist',
      error: e,
      stackTrace: stackTrace,
    );
    rethrow;
  }
}

Future<void> updatePlaylistLikeStatus(
  String playlistId,
  bool add, {
  Map? playlistData,
}) async {
  try {
    final normalizedPlaylistId = playlistId.trim();
    if (normalizedPlaylistId.isEmpty) return;

    final updateToken = ++_playlistLikeUpdateToken;
    _latestPlaylistLikeUpdateTokens[normalizedPlaylistId] = updateToken;

    final playlistToAdd = add
        ? await _resolvePlaylistForLikedStatus(
            normalizedPlaylistId,
            playlistData,
          )
        : null;

    if (_latestPlaylistLikeUpdateTokens[normalizedPlaylistId] != updateToken) {
      return;
    }

    final updatedLikedPlaylists = _deduplicateLikedPlaylists(
      userLikedPlaylists.value,
    );

    if (add) {
      if (playlistToAdd != null &&
          !updatedLikedPlaylists.any(
            (playlist) => playlist['ytid']?.toString() == normalizedPlaylistId,
          )) {
        updatedLikedPlaylists.add(playlistToAdd);
        offlinePlaylistService.checkAndAutoMarkOffline(playlistToAdd);
      }
    } else {
      updatedLikedPlaylists.removeWhere(
        (playlist) => playlist['ytid']?.toString() == normalizedPlaylistId,
      );
    }

    if (_likedPlaylistIdsAreEqual(
      userLikedPlaylists.value,
      updatedLikedPlaylists,
    )) {
      return;
    }

    userLikedPlaylists.value = List<Map>.from(updatedLikedPlaylists);
    unawaited(
      addOrUpdateData<List>('user', 'likedPlaylists', userLikedPlaylists.value),
    );
  } catch (e, stackTrace) {
    logger.log(
      'Error updating playlist like status: ',
      error: e,
      stackTrace: stackTrace,
    );
  }
}

List<Map> _deduplicateLikedPlaylists(Iterable<Map> likedPlaylists) {
  final seenPlaylistIds = <String>{};
  final deduplicatedPlaylists = <Map>[];

  for (final playlist in likedPlaylists) {
    final playlistId = playlist['ytid']?.toString();
    if (playlistId == null || playlistId.isEmpty) {
      deduplicatedPlaylists.add(playlist);
      continue;
    }

    if (seenPlaylistIds.add(playlistId)) {
      deduplicatedPlaylists.add(playlist);
    }
  }

  return deduplicatedPlaylists;
}

bool _likedPlaylistIdsAreEqual(List<Map> previous, List<Map> updated) {
  if (previous.length != updated.length) return false;

  for (var i = 0; i < previous.length; i++) {
    if (previous[i]['ytid']?.toString() != updated[i]['ytid']?.toString()) {
      return false;
    }
  }

  return true;
}

Future<Map?> _resolvePlaylistForLikedStatus(
  String playlistId,
  Map? playlistData,
) async {
  if (playlistData?['ytid']?.toString() == playlistId) {
    return Map<String, dynamic>.from(playlistData!);
  }

  final cachedPlaylist = _searchAppPlaylistsById(playlistId);
  if (cachedPlaylist != null) {
    return Map<String, dynamic>.from(cachedPlaylist);
  }

  final playlistInfo = await getPlaylistInfoForWidget(playlistId);
  return playlistInfo == null ? null : Map<String, dynamic>.from(playlistInfo);
}

bool isPlaylistPinned(String playlistId) =>
    pinnedPlaylistIds.value.contains(playlistId);

bool togglePinnedPlaylist(String playlistId, BuildContext context) {
  final current = List<String>.from(pinnedPlaylistIds.value);
  if (current.contains(playlistId)) {
    current.remove(playlistId);
    pinnedPlaylistIds.value = current;
    unawaited(addOrUpdateData<List>('user', 'pinnedPlaylistIds', current));
    return false;
  }
  // Pins whose playlist is gone (deleted, unliked, restored from another
  // device) are not listed, so they must not take a place from a new one. They
  // are only left out of the count: a playlist that has not loaded yet (the
  // app is offline) looks gone too, and its pin has to stay.
  if (resolvePinnedPlaylists(current).length >= pinnedPlaylistsLimit) {
    return false;
  }
  current.add(playlistId);
  pinnedPlaylistIds.value = current;
  unawaited(addOrUpdateData<List>('user', 'pinnedPlaylistIds', current));
  return true;
}

void _unpinPlaylist(String playlistId) {
  if (!pinnedPlaylistIds.value.contains(playlistId)) return;
  final updated = List<String>.from(pinnedPlaylistIds.value)
    ..remove(playlistId);
  pinnedPlaylistIds.value = updated;
  unawaited(addOrUpdateData<List>('user', 'pinnedPlaylistIds', updated));
}

/// Updates the offline playlist metadata (title, image, source) when a custom
/// playlist is renamed or modified. This ensures the offline playlist section
/// in the library displays the updated information.
Future<void> syncOfflinePlaylistMetadata(Map updatedPlaylist) async {
  final playlistId = updatedPlaylist['ytid']?.toString();
  if (playlistId == null) return;

  final offlinePlaylists = List<dynamic>.from(
    offlinePlaylistService.offlinePlaylists.value,
  );
  final offlineIndex = offlinePlaylists.indexWhere(
    (p) => p['ytid']?.toString() == playlistId,
  );

  if (offlineIndex == -1) return;

  // Update the offline playlist with the new metadata
  offlinePlaylists[offlineIndex] = {
    ...offlinePlaylists[offlineIndex],
    'title': updatedPlaylist['title'],
    'image': updatedPlaylist['image'],
    'source': updatedPlaylist['source'],
  };

  // Create a new list to trigger ValueNotifier listeners
  offlinePlaylistService.offlinePlaylists.value = List<dynamic>.from(
    offlinePlaylists,
  );
  unawaited(
    addOrUpdateData<List>('userNoBackup', 'offlinePlaylists', offlinePlaylists),
  );
}
