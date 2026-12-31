// ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member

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

import 'package:flutter/foundation.dart' show setEquals;
import 'package:hive_ce/hive_ce.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/main.dart';
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/download_manager.dart';
import 'package:musify/services/io_service.dart';
import 'package:musify/services/offline_downloads_service.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/utilities/flutter_toast.dart';

class OfflinePlaylistService {
  factory OfflinePlaylistService() => _instance;
  OfflinePlaylistService._internal();
  static final OfflinePlaylistService _instance =
      OfflinePlaylistService._internal();

  // Playlist download state notifiers
  final Map<String, ValueNotifier<DownloadProgress>> downloadProgressNotifiers =
      {};
  final List<String> activeDownloads = [];
  final _playlistRuns = <String, ({Completer<void> done, Set<String> songs})>{};

  // List of playlists that are fully available offline
  final offlinePlaylists = ValueNotifier<List<dynamic>>(
    Hive.box('userNoBackup').get('offlinePlaylists', defaultValue: []),
  );

  ValueNotifier<DownloadProgress> getProgressNotifier(String playlistId) {
    if (!downloadProgressNotifiers.containsKey(playlistId)) {
      downloadProgressNotifiers[playlistId] = ValueNotifier<DownloadProgress>(
        DownloadProgress(total: 0),
      );
    }
    return downloadProgressNotifiers[playlistId]!;
  }

  var _unavailablePlaylists = <String>{};

  Iterable<Map> get availableOfflinePlaylists => offlinePlaylists.value
      .whereType<Map>()
      .where((playlist) => !_unavailablePlaylists.contains(playlist['ytid']));

  bool isPlaylistDownloaded(String playlistId) =>
      getOfflinePlaylist(playlistId) != null;

  bool isPlaylistUnavailable(String playlistId) =>
      _unavailablePlaylists.contains(playlistId);

  bool get hasUnavailablePlaylists => _unavailablePlaylists.isNotEmpty;

  Map? getOfflinePlaylist(String playlistId) => availableOfflinePlaylists
      .where((playlist) => playlist['ytid'] == playlistId)
      .firstOrNull;

  /// Rechecks old flags against the registry and the files. A registered song
  /// on a disconnected disk keeps its playlist entry for the next check.
  Future<void> validateStoredPlaylists() async {
    final current = offlinePlaylists.value;
    if (current.isEmpty) {
      _unavailablePlaylists.clear();
      return;
    }
    final registered = <String, Map>{
      for (final song in userOfflineSongs.value.whereType<Map>())
        if (song['ytid'] case final String id when id.isNotEmpty) id: song,
    };
    final files = <String, bool>{};
    final kept = <Map>[];
    final unavailable = <String>{};
    for (final playlist in current.whereType<Map>()) {
      final id = playlist['ytid'];
      final songs = playlist['list'];
      if (id is! String || id.isEmpty || songs is! List || songs.isEmpty) {
        continue;
      }
      final ids = <String>[];
      var valid = true;
      for (final song in songs) {
        final songId = song is Map ? song['ytid'] : null;
        if (songId is! String ||
            songId.isEmpty ||
            !registered.containsKey(songId)) {
          valid = false;
          break;
        }
        ids.add(songId);
      }
      if (!valid) continue;
      kept.add(playlist);
      for (final songId in ids.toSet()) {
        final exists = files[songId] ??= await hasStoredOfflineAudio(
          songId,
          registered[songId]!,
        );
        if (exists) {
          continue;
        }
        unavailable.add(id);
        break;
      }
    }

    // Downloads and removals can publish a new list while a file is checked.
    if (!identical(current, offlinePlaylists.value)) return;
    final lostFlags = kept.length != current.length;
    if (!lostFlags && setEquals(_unavailablePlaylists, unavailable)) return;
    _unavailablePlaylists = unavailable;
    offlinePlaylists.value = kept;
    if (lostFlags) {
      await addOrUpdateData<List>('userNoBackup', 'offlinePlaylists', kept);
    }
  }

  bool isPlaylistDownloading(String playlistId) {
    return activeDownloads.contains(playlistId);
  }

  /// Marks any user playlist containing [songId] as offline once all of its
  /// songs are stored locally, batching persistence and disk validation into a
  /// single pass.
  void checkPlaylistsContainingSong(String songId) {
    if (songId.isEmpty) return;
    _autoMarkPlaylists(_userPlaylistSources, changedIds: {songId});
  }

  Iterable<Map> get _userPlaylistSources sync* {
    yield* userCustomPlaylists.value.whereType<Map>();
    yield* userLikedPlaylists.value.whereType<Map>();
    yield* _folderPlaylistSources();
    yield* playlists.whereType<Map>();
  }

  /// Marks [playlist] offline when all of its songs are available locally.
  void checkAndAutoMarkOffline(Map playlist) {
    if (playlist['playlistSongsIncomplete'] == true) return;
    final pList = playlist['pList'];
    if (pList != null && pList is! List) {
      logger.log('Invalid song pList for playlist ${playlist['ytid']}');
      return;
    }
    _autoMarkPlaylists([playlist]);
  }

  void _autoMarkPlaylists(Iterable<Map> sources, {Set<String>? changedIds}) {
    final current = offlinePlaylists.value;
    final added = _offlineSnapshots(sources, current, changedIds: changedIds);
    if (added.isEmpty) return;
    unawaited(_saveAutoMarkedPlaylists([...current, ...added]));
  }

  Future<void> _saveAutoMarkedPlaylists(List<dynamic> playlists) async {
    try {
      await _storeOfflinePlaylists(playlists);
      await validateStoredPlaylists();
    } catch (error, stackTrace) {
      logger.log(
        'Could not save offline playlists',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> _storeOfflinePlaylists(List<dynamic> playlists) async {
    final writing = Hive.box('userNoBackup').put('offlinePlaylists', playlists);
    offlinePlaylists.value = playlists;
    await writing;
  }

  List<Map> _offlineSnapshots(
    Iterable<Map> sources,
    Iterable current, {
    Set<String>? changedIds,
  }) {
    final offlineSongIds = <String>{
      for (final song in userOfflineSongs.value.whereType<Map>())
        if (song['ytid'] case final String id when id.isNotEmpty) id,
    };
    final alreadyOfflineIds = {
      ...activeDownloads,
      for (final p in current.whereType<Map>())
        if (p['ytid'] case final String id when id.isNotEmpty) id,
    };
    final added = <Map>[];
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final playlist in sources) {
      if (playlist['playlistSongsIncomplete'] == true) continue;
      final id = playlist['ytid'];
      if (id is! String || id.isEmpty || alreadyOfflineIds.contains(id)) {
        continue;
      }
      final list = playlist['list'];
      if (list is! List || list.isEmpty) continue;
      if (changedIds != null &&
          !list.any((s) => s is Map && changedIds.contains(s['ytid']))) {
        continue;
      }
      if (!list.every((s) {
        if (s is! Map) return false;
        final songId = s['ytid'];
        return songId is String && offlineSongIds.contains(songId);
      })) {
        continue;
      }
      alreadyOfflineIds.add(id);
      _unavailablePlaylists.remove(id);
      added.add({...playlist, 'downloadedAt': now});
    }
    return added;
  }

  Future<void> downloadPlaylist(BuildContext context, Map playlist) async {
    if (DownloadManager.instance.storageBusy) {
      showToast(context, context.l10n!.downloadsFolderBusy);
      return;
    }
    final rawId = playlist['ytid'];
    final rawTitle = playlist['title'];
    final playlistId = rawId is String
        ? rawId
        : rawId == null && rawTitle is String
        ? rawTitle
        : null;

    if (playlistId == null || playlistId.isEmpty) {
      showToast(context, context.l10n!.error);
      return;
    }

    // Check if already downloading
    if (isPlaylistDownloading(playlistId)) {
      showToast(context, context.l10n!.alreadyDownloading);
      return;
    }

    // Initialize download state
    final rawList = playlist['list'];
    if (rawList != null && rawList is! List) {
      logger.log('Invalid song list for playlist $playlistId');
      showToast(context, context.l10n!.error);
      return;
    }
    final songsList = rawList is List ? rawList : const <dynamic>[];
    if (songsList.isEmpty) {
      showToast(context, context.l10n!.playlistEmpty);
      return;
    }

    // Set up progress tracking
    final progressNotifier = getProgressNotifier(playlistId)
      ..value = DownloadProgress(total: songsList.length);
    activeDownloads.add(playlistId);
    final run = _playlistRuns[playlistId] = (
      done: Completer<void>(),
      songs: _songIds(songsList),
    );

    try {
      // The manager queues them with every other download.
      await Future.wait([
        for (final song in songsList) _downloadSong(song, progressNotifier),
      ]);

      // Handle completion
      await _handleDownloadCompletion(
        context,
        playlistId,
        playlist,
        progressNotifier,
        run.songs,
      );
    } catch (e, stackTrace) {
      logger.log(
        'Error during playlist download',
        error: e,
        stackTrace: stackTrace,
      );
      if (context.mounted) {
        showToast(context, '${context.l10n!.error}: $e');
      }
    } finally {
      activeDownloads.remove(playlistId);
      cleanupProgressNotifier(playlistId);
      _playlistRuns.remove(playlistId);
      run.done.complete();
    }
  }

  Future<void> _handleDownloadCompletion(
    BuildContext context,
    String playlistId,
    Map playlist,
    ValueNotifier<DownloadProgress> progressNotifier,
    Set<String> requestedSongs,
  ) async {
    final progress = progressNotifier.value;
    final current = offlinePlaylists.value;
    final updated = List<dynamic>.of(current);
    final songsList = playlist['list'] as List<dynamic>? ?? const [];
    if (progress.isComplete &&
        playlist['playlistSongsIncomplete'] != true &&
        songsList.length == progress.total &&
        songsList.every(
          (song) => song is Map && isSongAlreadyOffline(song['ytid']),
        )) {
      final snapshot = {
        ...playlist,
        'ytid': playlistId,
        'downloadedAt': DateTime.now().millisecondsSinceEpoch,
      };
      final index = updated.indexWhere(
        (p) => p is Map && p['ytid'] == playlistId,
      );
      index < 0 ? updated.add(snapshot) : updated[index] = snapshot;
      _unavailablePlaylists.remove(playlistId);
    }
    if (progress.completed > 0) {
      updated.addAll(
        _offlineSnapshots(
          _userPlaylistSources,
          updated,
          changedIds: requestedSongs,
        ),
      );
    }
    if (progress.isComplete || updated.length != current.length) {
      await _storeOfflinePlaylists(updated);
    }
    if (progress.completed > 0) await validateStoredPlaylists();
    if (context.mounted && progress.isComplete) {
      showToast(
        context,
        '${context.l10n!.playlistDownloaded}: ${progress.completed}/${progress.total}',
      );
    }
  }

  Iterable<Map> _folderPlaylistSources() sync* {
    for (final folder in userPlaylistFolders.value) {
      final entries = folder['playlists'];
      if (entries == null) continue;
      if (entries is! List) {
        logger.log('Invalid playlist list in folder ${folder['id']}');
        continue;
      }
      for (final playlist in entries) {
        if (playlist is Map) {
          yield playlist;
        } else {
          logger.log('Invalid playlist entry in folder ${folder['id']}');
        }
      }
    }
  }

  Future<void> cancelDownload(BuildContext context, String playlistId) async {
    final run = _playlistRuns[playlistId];
    if (run == null) return;
    final progressNotifier = getProgressNotifier(playlistId);
    if (progressNotifier.value.isCancelled) return;
    progressNotifier.value.isCancelled = true;
    progressNotifier.notifyListeners();
    // The queued songs leave the list now, not as their turns come.
    DownloadManager.instance.dropAbandoned();
    showToast(context, context.l10n!.cancellingDownload);
    await run.done.future;
    if (context.mounted) showToast(context, context.l10n!.downloadCancelled);
  }

  Future<void> removeOfflinePlaylist(String playlistId) async {
    try {
      final normalizedPlaylistId = playlistId.trim();
      if (normalizedPlaylistId.isEmpty) {
        logger.log('Invalid playlistId for removal');
        return;
      }

      final currentPlaylists = offlinePlaylists.value;
      bool matches(Object? playlist) =>
          playlist is Map && playlist['ytid'] == normalizedPlaylistId;
      final playlist = currentPlaylists
          .whereType<Map>()
          .where(matches)
          .firstOrNull;
      if (playlist == null) {
        logger.log('Playlist not found for removal: $normalizedPlaylistId');
        return;
      }
      _unavailablePlaylists.remove(normalizedPlaylistId);
      final updated = currentPlaylists.where((p) => !matches(p)).toList();
      await _storeOfflinePlaylists(updated);

      List<dynamic>? lastSnapshots;
      var snapshotRetained = <String>{};
      await removeUnneededPlaylistDownloads(
        _songIds(playlist['list']),
        retainedSongIds: () {
          final snapshots = offlinePlaylists.value;
          if (!identical(lastSnapshots, snapshots)) {
            lastSnapshots = snapshots;
            snapshotRetained = {
              for (final snapshot in snapshots.whereType<Map>())
                ..._songIds(snapshot['list']),
            };
          }
          if (_playlistRuns.isEmpty) return snapshotRetained;
          return {
            ...snapshotRetained,
            for (final run in _playlistRuns.values) ...run.songs,
          };
        },
      );
    } catch (e, stackTrace) {
      logger.log(
        'Error removing offline playlist',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  /// Removes [songId] from offline storage and updates offline playlist flags.
  Future<bool> removeSongFromOfflineAndResync(String songId) async {
    final success = await removeSongFromOffline(songId);
    if (success) await validateStoredPlaylists();
    return success;
  }

  /// Removes every song in [songIds] from offline storage, checking the
  /// offline playlist flags once for the lot. Returns how many were stored.
  Future<int> removeSongsFromOfflineAndResync(Iterable<String> songIds) async {
    final removed = await removeSongsFromOffline(songIds);
    if (removed > 0) await validateStoredPlaylists();
    return removed;
  }

  Set<String> _songIds(Object? songs) => {
    if (songs is List)
      for (final song in songs.whereType<Map>())
        if (song['ytid'] case final String id when id.isNotEmpty) id,
  };

  Future<void> deleteAllDownloads() =>
      DownloadManager.instance.withExclusiveStorage(_deleteAllDownloads);

  Future<void> _deleteAllDownloads() async {
    // Cancel all active downloads first and wait for them to stop
    final activeIds = List<String>.from(activeDownloads);
    for (final id in activeIds) {
      final notifier = downloadProgressNotifiers[id];
      if (notifier != null) {
        notifier.value.isCancelled = true;
        notifier.notifyListeners();
      }
    }

    DownloadManager.instance.dropAbandoned();

    // Wait for transfers to release their files before clearing the library.
    await DownloadManager.instance.stopAll();

    await Future.wait([
      for (final run in _playlistRuns.values) run.done.future,
    ]);

    try {
      final removed = List<Map>.from(userOfflineSongs.value);
      userOfflineSongs.value = [];

      _unavailablePlaylists.clear();
      offlinePlaylists.value = [];
      DownloadManager.instance.clearHistory();

      for (final notifier in downloadProgressNotifiers.values) {
        notifier.dispose();
      }
      downloadProgressNotifiers.clear();
      activeDownloads.clear();

      await addOrUpdateData<List>('userNoBackup', 'offlineSongs', []);
      await addOrUpdateData<List>('userNoBackup', 'offlinePlaylists', []);
      await clearStoredSponsorSegments();

      // The lists are saved first: an interruption leaves unlisted files, not
      // listed songs without their audio.
      await FilePaths.deleteDownloadedFiles(removed);
      await FilePaths.ensureDirectoriesExist();

      logger.log('All downloads deleted successfully');
    } catch (e, stackTrace) {
      logger.log(
        'Error deleting all downloads',
        error: e,
        stackTrace: stackTrace,
      );
      rethrow;
    }
  }

  void cleanupProgressNotifier(String playlistId) {
    try {
      if (downloadProgressNotifiers.containsKey(playlistId)) {
        final notifier = downloadProgressNotifiers[playlistId];
        notifier?.value = DownloadProgress(total: 0);
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error cleaning up progress notifier',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> _downloadSong(
    dynamic song,
    ValueNotifier<DownloadProgress> progressNotifier,
  ) async {
    final progress = progressNotifier.value;
    try {
      final id = song is Map ? song['ytid'] : null;
      if (id is! String || id.isEmpty) {
        logger.log('Invalid song data in playlist download');
        progress.failed++;
      } else {
        final offlineSong = getOfflineSongByYtid(id);
        if (offlineSong.isNotEmpty &&
            await hasStoredOfflineAudio(id, offlineSong)) {
          song['audioPath'] = offlineSong['audioPath'];
          song['artworkPath'] = offlineSong['artworkPath'];
          progress.completed++;
        } else if (await makeSongOffline(
          song,
          fromPlaylist: true,
          cancelled: () => progress.isCancelled,
        )) {
          progress.completed++;
        } else {
          progress.failed++;
        }
      }
    } catch (e, stackTrace) {
      logger.log(
        'Failed to download song: ${song?['title']}',
        error: e,
        stackTrace: stackTrace,
      );
      progress.failed++;
    }
    progressNotifier.notifyListeners();
  }
}

class DownloadProgress {
  DownloadProgress({
    required this.total,
    this.completed = 0,
    this.failed = 0,
    this.isCancelled = false,
  });

  final int total;
  int completed;
  int failed;
  bool isCancelled;

  bool get isComplete =>
      !isCancelled && total > 0 && failed == 0 && completed == total;

  double get progress {
    if (total <= 0) return 0;
    final totalProcessed = completed + failed;
    return totalProcessed > total ? 1.0 : totalProcessed / total;
  }

  @override
  String toString() {
    final percentage = (progress * 100).toStringAsFixed(1);
    return '$percentage% ($completed/$total)';
  }
}

// Global instance for easy access
final offlinePlaylistService = OfflinePlaylistService();
