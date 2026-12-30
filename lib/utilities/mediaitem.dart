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

import 'package:audio_service/audio_service.dart';
import 'package:musify/services/local_files_service.dart';
import 'package:musify/services/offline_downloads_service.dart';
import 'package:musify/utilities/media_duration.dart';

Map mediaItemToMap(MediaItem mediaItem) {
  final extras = mediaItem.extras;
  return {
    'id': mediaItem.id,
    'ytid': extras?['ytid'],
    'album': mediaItem.album.toString(),
    'artist': mediaItem.artist.toString(),
    'title': mediaItem.title,
    'artistId': extras?['artistId'],
    if (extras?['creditedArtistId'] case final String id)
      'creditedArtistId': id,
    'videoAuthor': extras?['videoAuthor'],
    'highResImage': extras?['highResImage'] ?? mediaItem.artUri?.toString(),
    'lowResImage': extras?['lowResImage'],
    'isLive': extras?['isLive'] ?? false,
    if (mediaItem.duration case final duration?) 'duration': duration.inSeconds,
  };
}

MediaItem mapToMediaItem(Map song) {
  final ytid = song['ytid']?.toString();
  final local = isLocalSongId(ytid);

  final highRes = song['highResImage']?.toString();
  // The downloaded cover comes from the index [offlineArtworkPath] keeps:
  // rebuilding a queue asks once per song, and scanning every download
  // (copying the entry found) made that quadratic in queue x downloads.
  final artworkPath = local
      ? localFileArtworkPath(song)
      : offlineArtworkPath(ytid);
  final artUri = artworkPath != null
      ? Uri.file(artworkPath)
      : local || highRes == null || highRes.isEmpty
      ? null
      : Uri.tryParse(highRes);

  return MediaItem(
    id: (song['id'] ?? song['ytid'] ?? '').toString(),
    artist: song['artist'].toString().trim(),
    title: song['title'].toString(),
    artUri: artUri,
    duration: readMediaDuration(song['duration']),
    extras: {
      'lowResImage': song['lowResImage'],
      'ytid': song['ytid'],
      'artistId': song['artistId'],
      if (song['creditedArtistId'] case final String id) 'creditedArtistId': id,
      'videoAuthor': song['videoAuthor'],
      'isLive': song['isLive'],
      if (song['isRadio'] == true) 'isRadio': true,
      'highResImage': song['highResImage'],
      'artWorkPath': artworkPath ?? (local ? null : highRes) ?? '',
    },
  );
}

/// Whether two media items show the same thing. [MediaItem] equality is
/// the id alone, so a rebuilt queue would look unchanged even with a new
/// title, cover or duration; publishing compares the content instead, and
/// a queue that did not change is not emitted again.
bool mediaItemsEqual(MediaItem? a, MediaItem? b) {
  if (identical(a, b)) return true;
  if (a == null || b == null) return false;
  return a.id == b.id &&
      a.title == b.title &&
      a.artist == b.artist &&
      a.album == b.album &&
      a.genre == b.genre &&
      a.artUri == b.artUri &&
      a.duration == b.duration &&
      a.playable == b.playable &&
      a.displayTitle == b.displayTitle &&
      a.displaySubtitle == b.displaySubtitle &&
      a.displayDescription == b.displayDescription &&
      a.rating == b.rating &&
      a.isLive == b.isLive &&
      _extrasEqual(a.extras, b.extras);
}

bool _extrasEqual(Map<String, dynamic>? a, Map<String, dynamic>? b) {
  if (identical(a, b)) return true;
  if (a == null || b == null || a.length != b.length) return false;
  for (final entry in a.entries) {
    if (!b.containsKey(entry.key) || b[entry.key] != entry.value) {
      return false;
    }
  }
  return true;
}

/// Whether two queues show the same items in the same order.
bool mediaItemListsEqual(List<MediaItem>? a, List<MediaItem> b) {
  if (a == null || a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (!mediaItemsEqual(a[i], b[i])) return false;
  }
  return true;
}

/// Supplies a native path for local files and the URL for online artwork.
String? mediaItemArtworkSource(MediaItem item) {
  final uri = item.artUri;
  if (uri == null || uri.toString().isEmpty) return null;
  if (uri.scheme == 'file') {
    final path = item.extras?['artWorkPath'];
    if (path is String && path.isNotEmpty) return path;
    return uri.toFilePath(windows: Platform.isWindows);
  }
  return uri.toString();
}

/// Compares two Duration objects with tolerance for minor differences.
///
/// This prevents unnecessary updates when duration values have minor variations
/// (e.g., due to buffering or precision differences).
bool durationEquals(Duration? prev, Duration? curr) {
  if (prev == curr) return true;
  if (prev == null || curr == null) return prev == curr;

  // Consider durations equal if they differ by less than 1 second
  return (prev - curr).abs() < const Duration(seconds: 1);
}
