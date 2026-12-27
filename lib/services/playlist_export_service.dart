import 'dart:io';

import 'package:musify/services/common_services.dart';
import 'package:musify/services/moods/moods_preferences.dart';
import 'package:musify/services/moods/moods_service.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/utilities/media_duration.dart';

/// Where a playlist the user can export comes from.
enum ExportSource { likedSongs, custom, youtube, saved, zenify }

/// One thing in the library that holds songs and can become a CSV file.
typedef ExportEntry = ({
  String id,
  String title,
  ExportSource source,
  String? artwork,
});

const likedSongsExportId = 'liked-songs';

const _csvHeader = [
  'Song',
  'Artist',
  'Duration (ms)',
  'YouTube ID',
  'YouTube URL',
];

/// Everything in the library that holds songs, artists left out. The playlists
/// added from YouTube are looked up online for their names.
Future<List<ExportEntry>> exportableLibrary({
  required String likedSongsTitle,
}) async {
  final entries = <ExportEntry>[];
  final seen = <String>{};
  void add(Object? id, Object? title, ExportSource source, [Object? image]) {
    final key = id?.toString() ?? '';
    if (key.isEmpty || !seen.add(key)) return;
    entries.add((
      id: key,
      title: title?.toString() ?? key,
      source: source,
      artwork: image?.toString(),
    ));
  }

  if (userLikedSongsList.value.isNotEmpty) {
    add(likedSongsExportId, likedSongsTitle, ExportSource.likedSongs);
  }
  for (final playlist in getUserCustomPlaylists()) {
    add(
      playlist['ytid'],
      playlist['title'],
      ExportSource.custom,
      playlist['image'],
    );
  }
  for (final playlist in getLikedPlaylistItems()) {
    add(
      playlist['ytid'],
      playlist['title'],
      ExportSource.saved,
      playlist['image'],
    );
  }
  // Off, the Moods do not show anywhere, export included: their cache is
  // cleared then, so listing them would only count as failures.
  if (moodsEnabled.value) {
    for (final id in savedZenifyPlaylists.value) {
      final saved = moodsService.cachedPlaylist(id);
      add(id, saved['title'], ExportSource.zenify, saved['image']);
    }
  }
  for (final playlist in await getUserPlaylists()) {
    add(
      (playlist as Map)['ytid'],
      playlist['title'],
      ExportSource.youtube,
      playlist['image'],
    );
  }
  return entries;
}

/// The songs of [entry], or null when they could not be loaded.
Future<List<Map>?> exportSongs(ExportEntry entry) async {
  try {
    final List? songs;
    switch (entry.source) {
      case ExportSource.likedSongs:
        songs = userLikedSongsList.value;
      case ExportSource.zenify:
        final cached = moodsService.cachedPlaylist(entry.id)['list'] as List;
        songs = cached.isNotEmpty
            ? cached
            : (await moodsService.playlist(entry.id))?['list'] as List?;
      default:
        final playlist = await getPlaylistInfoForWidget(entry.id);
        // A partial list would export truncated and still report success.
        songs = playlist?['playlistSongsIncomplete'] == true
            ? null
            : playlist?['list'] as List?;
    }
    return songs?.whereType<Map>().toList();
  } catch (_) {
    return null;
  }
}

/// Makes spreadsheets read the accents right.
final _byteOrderMark = String.fromCharCode(0xFEFF);

/// The CSV for [songs]. It has Song and Artist columns, like the files the
/// Spotify import reads, so what is exported here can be imported again.
String playlistCsv(Iterable<Map> songs) {
  final rows = [
    _csvHeader,
    for (final song in songs)
      if ((song['title']?.toString() ?? '').trim().isNotEmpty)
        [
          _csvField(song['title'].toString(), text: true),
          _csvField(song['artist']?.toString() ?? '', text: true),
          readMediaDuration(song['duration'])?.inMilliseconds.toString() ?? '',
          _csvField(song['ytid']?.toString() ?? '', text: true),
          if (song['ytid'] case final String id when id.isNotEmpty)
            _csvField('https://music.youtube.com/watch?v=$id')
          else
            '',
        ],
  ];
  return '$_byteOrderMark${rows.map((row) => row.join(',')).join('\r\n')}\r\n';
}

/// Quotes what needs it. A [text] that starts like a formula (a title comes
/// from whoever uploaded the video) gets a leading quote, so a spreadsheet
/// shows it instead of running it.
String _csvField(String value, {bool text = false}) {
  final safe =
      text && RegExp(r'^(?:[\s\x00-\x1f]*[=+\-@]|[\t\r\n])').hasMatch(value)
      ? "'$value"
      : value;
  return safe.contains(RegExp(r'[",\r\n]'))
      ? '"${safe.replaceAll('"', '""')}"'
      : safe;
}

final _windowsDeviceName = RegExp(
  r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])$',
  caseSensitive: false,
);

/// A file name for [title] that is safe on every system, not in [taken] and
/// not already in the folder ([exists]).
String csvFileName(
  String title,
  Set<String> taken, {
  bool Function(String name)? exists,
}) {
  final clean = title
      .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_')
      .trim()
      .replaceFirst(RegExp(r'[. ]+$'), '');
  var base = String.fromCharCodes(
    (clean.isEmpty ? 'playlist' : clean).runes.take(80),
  );
  // Windows reads "Aux. Mix" as the device AUX: only what is before the dot counts.
  if (_windowsDeviceName.hasMatch(base.split('.').first.trimRight())) {
    base = '_$base';
  }
  var name = '$base.csv';
  for (
    var copy = 2;
    !taken.add(name.toLowerCase()) || (exists?.call(name) ?? false);
    copy++
  ) {
    name = '$base ($copy).csv';
  }
  return name;
}

/// Writes one CSV per entry into [directory], never over a file that is
/// already there, and returns the paths written with how many entries could
/// not be loaded or written.
Future<({List<String> files, int failed})> writePlaylistCsvs(
  Iterable<ExportEntry> entries,
  Directory directory,
) async {
  await directory.create(recursive: true);
  final staging = await directory.createTemp('.zenify-export-');
  final partial = File('${staging.path}/playlist.part');
  final taken = <String>{};
  final files = <String>[];
  var failed = 0;
  try {
    for (final entry in entries) {
      try {
        final songs = await exportSongs(entry);
        if (songs == null || songs.isEmpty) {
          failed++;
          continue;
        }
        await partial.writeAsString(playlistCsv(songs));
        files.add(_publishCsv(partial, directory, entry.title, taken));
      } catch (_) {
        failed++;
      }
    }
  } finally {
    await staging.delete(recursive: true);
  }
  return (files: files, failed: failed);
}

String _publishCsv(
  File partial,
  Directory directory,
  String title,
  Set<String> taken,
) {
  bool occupied(String name) =>
      FileSystemEntity.typeSync(
        '${directory.path}/$name',
        followLinks: false,
      ) !=
      FileSystemEntityType.notFound;

  while (true) {
    final name = csvFileName(title, taken, exists: occupied);
    final output = File('${directory.path}/$name');
    // Claim the name before rename, which can replace an existing file.
    try {
      output.createSync(exclusive: true);
    } on FileSystemException {
      if (occupied(name)) continue;
      rethrow;
    }
    try {
      return partial.renameSync(output.path).path;
    } catch (_) {
      output.deleteSync();
      rethrow;
    }
  }
}
