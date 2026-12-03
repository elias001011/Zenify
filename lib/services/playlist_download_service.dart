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
import 'dart:io';

import 'package:flutter/foundation.dart' show setEquals;
import 'package:hive_ce/hive_ce.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/main.dart';
import 'package:musify/services/common_services.dart';
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/download_manager.dart';
import 'package:musify/services/io_service.dart';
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
  final _playlistRuns = <String, Completer<void>>{};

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

  Iterable<Map> get availableOfflinePlaylists =>
      offlinePlaylists.value.whereType<Map>().where(
        (playlist) =>
            !_unavailablePlaylists.contains(playlist['ytid']?.toString()),
      );

  bool isPlaylistDownloaded(String playlistId) =>
      getOfflinePlaylist(playlistId) != null;

  bool isPlaylistUnavailable(String playlistId) =>
      _unavailablePlaylists.contains(playlistId);

  bool get hasUnavailablePlaylists => _unavailablePlaylists.isNotEmpty;

  Map? getOfflinePlaylist(String playlistId) => availableOfflinePlaylists
      .where((playlist) => playlist['ytid']?.toString() == playlistId)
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
      final id = playlist['ytid']?.toString();
      final songs = playlist['list'];
      if (id == null || songs is! List || songs.isEmpty) continue;
      final ids = songs.whereType<Map>().map((s) => s['ytid']?.toString());
      if (ids.length != songs.length || !ids.every(registered.containsKey)) {
        continue;
      }
      kept.add(playlist);
      for (final songId in ids.whereType<String>().toSet()) {
        final exists = files[songId] ??= await _registeredAudioExists(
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

  Future<bool> _registeredAudioExists(String id, Map song) async {
    final path = song['audioPath'];
    final file = File(
      path is String && path.isNotEmpty ? path : FilePaths.getAudioPath(id),
    );
    try {
      return await file.length() > 0;
    } on FileSystemException {
      return false;
    }
  }

  bool isPlaylistDownloading(String playlistId) {
    return activeDownloads.contains(playlistId);
  }

  /// Marks any user playlist containing [songId] as offline once all of its
  /// songs are stored locally.
  void checkPlaylistsContainingSong(String songId) {
    if (songId.isEmpty) return;
    final seenIds = <String>{};
    final sources = <Map>[
      ...userCustomPlaylists.value.whereType<Map>(),
      ...userLikedPlaylists.value.whereType<Map>(),
      for (final folder in userPlaylistFolders.value.whereType<Map>())
        ...(folder['playlists'] as List? ?? const []).whereType<Map>(),
      ...playlists.whereType<Map>(),
    ];
    for (final playlist in sources) {
      final id = playlist['ytid']?.toString();
      if (id == null || activeDownloads.contains(id) || !seenIds.add(id)) {
        continue;
      }
      final list = playlist['list'];
      if (list is! List || list.isEmpty) continue;
      if (list.any((s) => s is Map && s['ytid']?.toString() == songId)) {
        checkAndAutoMarkOffline(playlist);
      }
    }
  }

  /// Marks [playlist] offline when all of its songs are available locally.
  void checkAndAutoMarkOffline(Map playlist) {
    final id = playlist['ytid']?.toString();
    final pList = playlist['list'] as List?;
    if (id == null || pList == null || pList.isEmpty) return;
    if (offlinePlaylists.value.whereType<Map>().any(
      (p) => p['ytid']?.toString() == id,
    )) {
      return;
    }

    final offlineSongIds = userOfflineSongs.value.map((s) => s['ytid']).toSet();
    if (!pList.every((s) => s is Map && offlineSongIds.contains(s['ytid']))) {
      return;
    }

    _unavailablePlaylists.remove(id);
    offlinePlaylists.value = [
      ...offlinePlaylists.value,
      {
        ...playlist,
        'list': pList,
        'downloadedAt': DateTime.now().millisecondsSinceEpoch,
      },
    ];
    unawaited(
      addOrUpdateData<List>(
        'userNoBackup',
        'offlinePlaylists',
        offlinePlaylists.value,
      ),
    );
  }

  Future<void> downloadPlaylist(BuildContext context, Map playlist) async {
    if (DownloadManager.instance.storageBusy) {
      showToast(context, context.l10n!.downloadsFolderBusy);
      return;
    }
    final playlistId = playlist['ytid'] as String? ?? playlist['title'];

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
    final songsList = playlist['list'] as List<dynamic>? ?? [];
    if (songsList.isEmpty) {
      showToast(context, context.l10n!.playlistEmpty);
      return;
    }

    // Set up progress tracking
    final progressNotifier = getProgressNotifier(playlistId)
      ..value = DownloadProgress(total: songsList.length);
    activeDownloads.add(playlistId);
    final run = _playlistRuns[playlistId] = Completer<void>();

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
      run.complete();
    }
  }

  Future<void> _handleDownloadCompletion(
    BuildContext context,
    String playlistId,
    Map playlist,
    ValueNotifier<DownloadProgress> progressNotifier,
  ) async {
    try {
      final songsList = playlist['list'] as List<dynamic>;

      // Only call the playlist downloaded once every song is available.
      if (progressNotifier.value.isComplete) {
        // Create an offline version of the playlist
        final offlinePlaylist = {
          ...playlist,
          'ytid': playlistId,
          'title': playlist['title'],
          'image': playlist['image'],
          'source': playlist['source'],
          'list': songsList,
          'downloadedAt': DateTime.now().millisecondsSinceEpoch,
        };

        // Add to offline playlists
        final updatedPlaylists = List<dynamic>.from(offlinePlaylists.value);

        final existingIndex = updatedPlaylists.indexWhere(
          (p) => p['ytid'] == playlistId,
        );

        if (existingIndex != -1) {
          updatedPlaylists[existingIndex] = offlinePlaylist;
        } else {
          updatedPlaylists.add(offlinePlaylist);
        }

        // Also mark albums/playlists whose songs are now fully offline
        final offlineSongIds = userOfflineSongs.value
            .map((s) => s['ytid'])
            .toSet();

        final seenIds = <String>{};
        final userPlaylistSources =
            <Map>[
              ...userCustomPlaylists.value,
              ...userLikedPlaylists.value,
              for (final folder in userPlaylistFolders.value)
                ...List<Map>.from(folder['playlists'] ?? []),
              ...playlists,
            ].where((p) {
              final id = p['ytid']?.toString();
              return id != null && seenIds.add(id);
            }).toList();
        for (final p in userPlaylistSources) {
          final pList = p['list'] as List?;
          if (pList == null ||
              pList.isEmpty ||
              p['ytid'] == playlistId ||
              updatedPlaylists.any(
                (saved) => saved is Map && saved['ytid'] == p['ytid'],
              )) {
            continue;
          }
          if (pList.every((s) => offlineSongIds.contains(s['ytid']))) {
            _unavailablePlaylists.remove(p['ytid']?.toString());
            updatedPlaylists.add({
              ...p,
              'list': pList,
              'downloadedAt': DateTime.now().millisecondsSinceEpoch,
            });
          }
        }

        _unavailablePlaylists.remove(playlistId);
        offlinePlaylists.value = updatedPlaylists;
        unawaited(
          addOrUpdateData<List>(
            'userNoBackup',
            'offlinePlaylists',
            offlinePlaylists.value,
          ),
        );

        if (context.mounted) {
          showToast(
            context,
            '${context.l10n!.playlistDownloaded}: ${progressNotifier.value.completed}/${songsList.length}',
          );
        }
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error handling download completion',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> cancelDownload(BuildContext context, String playlistId) async {
    final run = _playlistRuns[playlistId];
    if (run == null) return;
    final progressNotifier = getProgressNotifier(playlistId);
    if (progressNotifier.value.isCancelled) return;
    progressNotifier.value.isCancelled = true;
    progressNotifier.notifyListeners();
    showToast(context, context.l10n!.cancellingDownload);
    await run.future;
    if (context.mounted) showToast(context, context.l10n!.downloadCancelled);
  }

  Future<void> removeOfflinePlaylist(String playlistId) async {
    try {
      final normalizedPlaylistId = playlistId.trim();
      if (normalizedPlaylistId.isEmpty) {
        logger.log('Invalid playlistId for removal');
        return;
      }

      // Find the playlist
      final currentPlaylists = offlinePlaylists.value;
      final playlistIndex = currentPlaylists.indexWhere(
        (playlist) =>
            playlist is Map &&
            playlist['ytid']?.toString() == normalizedPlaylistId,
      );

      if (playlistIndex == -1) {
        logger.log('Playlist not found for removal: $normalizedPlaylistId');
        return;
      }

      final playlist = currentPlaylists[playlistIndex] as Map;

      // Get songs that are only in this playlist
      final songsInPlaylist = playlist['list'] as List<dynamic>? ?? [];
      final songIdsUsedElsewhere = _getSongIdsUsedElsewhere(
        normalizedPlaylistId,
      );

      for (final song in songsInPlaylist) {
        try {
          final songId = song['ytid'] as String?;

          if (songId == null || songId.isEmpty) {
            continue;
          }

          // Only remove if not used elsewhere.
          if (!songIdsUsedElsewhere.contains(songId)) {
            await removeSongFromOffline(songId);
          }
        } catch (e, stackTrace) {
          logger.log(
            'Error removing song from offline',
            error: e,
            stackTrace: stackTrace,
          );
        }
      }

      // Remove playlist from offline playlists
      final latestPlaylists = offlinePlaylists.value;
      final updatedPlaylists = List<dynamic>.from(latestPlaylists)
        ..removeWhere(
          (p) => p is Map && p['ytid']?.toString() == normalizedPlaylistId,
        );
      _unavailablePlaylists.remove(normalizedPlaylistId);
      offlinePlaylists.value = updatedPlaylists;
      unawaited(
        addOrUpdateData<List>(
          'userNoBackup',
          'offlinePlaylists',
          offlinePlaylists.value,
        ),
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
    if (success) {
      unawaited(_resyncOfflinePlaylistFlags());
    }
    return success;
  }

  /// Removes stale entries from [offlinePlaylists].
  Future<void> _resyncOfflinePlaylistFlags() async {
    final current = offlinePlaylists.value;
    final stillFullyOffline = <dynamic>[];
    var changed = false;

    for (final playlist in current) {
      if (playlist is! Map) {
        stillFullyOffline.add(playlist);
        continue;
      }

      final songs = playlist['list'] as List<dynamic>? ?? [];
      if (isPlaylistFullyOffline(songs)) {
        stillFullyOffline.add(playlist);
      } else {
        changed = true;
        logger.log(
          'Dropping stale offline flag for playlist '
          '${playlist['ytid']}: no longer fully offline',
        );
      }
    }

    if (!changed) return;

    offlinePlaylists.value = stillFullyOffline;
    unawaited(
      addOrUpdateData<List>(
        'userNoBackup',
        'offlinePlaylists',
        offlinePlaylists.value,
      ),
    );
  }

  // Returns song IDs that are still required by other offline playlists.
  Set<String> _getSongIdsUsedElsewhere(String excludedPlaylistId) {
    return {
      for (final playlist in offlinePlaylists.value)
        if (playlist is Map &&
            playlist['ytid']?.toString() != excludedPlaylistId)
          for (final song in playlist['list'] as List<dynamic>? ?? [])
            if (song is Map && song['ytid'] is String) song['ytid'] as String,
    };
  }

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

    // Wait for transfers to release their files before clearing the library.
    await DownloadManager.instance.stopAll();

    await Future.wait([for (final run in _playlistRuns.values) run.future]);

    try {
      await FilePaths.deleteDownloadedFiles(userOfflineSongs.value);

      await FilePaths.ensureDirectoriesExist();

      userOfflineSongs.value = [];

      _unavailablePlaylists.clear();
      offlinePlaylists.value = [];
      DownloadManager.instance.clearHistory();

      for (final notifier in downloadProgressNotifiers.values) {
        notifier.dispose();
      }
      downloadProgressNotifiers.clear();
      activeDownloads.clear();

      unawaited(addOrUpdateData<List>('userNoBackup', 'offlineSongs', []));
      unawaited(addOrUpdateData<List>('userNoBackup', 'offlinePlaylists', []));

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

  /// A registered song whose file is gone is not downloaded.
  Future<bool> _hasAudioFile(dynamic ytid) {
    final path = getOfflineSongByYtid(ytid)['audioPath'];
    return File(
      path is String && path.isNotEmpty
          ? path
          : FilePaths.getAudioPath(ytid.toString()),
    ).exists();
  }

  Future<void> _downloadSong(
    dynamic song,
    ValueNotifier<DownloadProgress> progressNotifier,
  ) async {
    final progress = progressNotifier.value;
    try {
      if (song == null ||
          song['ytid'] == null ||
          song['ytid'].toString().isEmpty) {
        logger.log('Invalid song data in playlist download');
        progress.failed++;
      } else if (isSongAlreadyOffline(song['ytid']) &&
          await _hasAudioFile(song['ytid'])) {
        // Update the song in the playlist with the correct offline properties
        final offlineSong = getOfflineSongByYtid(song['ytid']);
        if (offlineSong.isNotEmpty) {
          song['audioPath'] = offlineSong['audioPath'];
          song['artworkPath'] = offlineSong['artworkPath'];
        }
        progress.completed++;
      } else if (await makeSongOffline(
        song,
        cancelled: () => progress.isCancelled,
      )) {
        progress.completed++;
      } else {
        progress.failed++;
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
