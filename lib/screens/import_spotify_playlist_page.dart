import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/main.dart' show logger;
import 'package:musify/screens/replace_review_page.dart';
import 'package:musify/services/artist_service.dart' show ytMusicClient;
import 'package:musify/services/common_services.dart' show getSongDetails;
import 'package:musify/services/playlist_url_import_service.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/services/settings_manager.dart' show offlineMode;
import 'package:musify/services/song_replacement.dart';
import 'package:musify/utilities/flutter_toast.dart';
import 'package:musify/utilities/formatter.dart';
import 'package:musify/utilities/playlist_csv_import.dart';
import 'package:musify/utilities/url_launcher.dart';
import 'package:musify/widgets/floating_island.dart';
import 'package:musify/widgets/mini_player_bottom_space.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

class ImportSpotifyPlaylistPage extends StatefulWidget {
  const ImportSpotifyPlaylistPage({
    super.key,
    this.loadUrl = importPlaylistFromUrl,
  });

  @visibleForTesting
  final Future<ImportedUrlPlaylist> Function(
    String url, {
    http.Client? client,
    Future<void>? abortTrigger,
  })
  loadUrl;

  @override
  State<ImportSpotifyPlaylistPage> createState() =>
      _ImportSpotifyPlaylistPageState();
}

enum _ImportMode { csv, url }

typedef _ImportInput = ({
  String name,
  String? artwork,
  List<PlaylistCsvRow> rows,
  Map<String, Map<String, dynamic>> songsById,
});

class _ImportSpotifyPlaylistPageState extends State<ImportSpotifyPlaylistPage> {
  // Shared across page instances so navigating away and reopening the page
  // can't spawn a second import running concurrently with the first.
  static bool _importRunning = false;

  // Limit concurrency and leave a short pause between batches.
  static const _batchSize = 12;
  static const _batchPause = Duration(milliseconds: 150);

  _ImportMode _mode = _ImportMode.csv;
  final _urlController = TextEditingController();
  final _csvController = TextEditingController();
  final _playlistNameController = TextEditingController();
  bool _isImporting = false;
  Completer<void>? _importCancelled;
  http.Client? _urlClient;
  String? _fileName;
  int _processedCount = 0;
  int _totalCount = 0;

  bool get _canImport =>
      mounted && !offlineMode.value && _importCancelled?.isCompleted == false;

  void _cancelImport() {
    final cancellation = _importCancelled;
    if (cancellation != null && !cancellation.isCompleted) {
      cancellation.complete();
    }
    _closeUrlClient();
  }

  void _closeUrlClient() {
    final client = _urlClient;
    _urlClient = null;
    client?.close();
  }

  void _onOfflineChanged() {
    if (offlineMode.value) _cancelImport();
  }

  @override
  void dispose() {
    offlineMode.removeListener(_onOfflineChanged);
    _cancelImport();
    _urlController.dispose();
    _csvController.dispose();
    _playlistNameController.dispose();
    super.dispose();
  }

  Future<void> _chooseFile() async {
    try {
      final result = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['csv'],
      );
      if (result.isEmpty || !mounted || _isImporting) return;
      final file = result.single;
      final path = file.path;
      if (path == null) return;
      final text = await File(path).readAsString();
      if (!mounted || _isImporting) return;
      _csvController.text = text;
      setState(() => _fileName = file.name);
    } catch (error, stackTrace) {
      logger.log(
        'Could not open playlist CSV',
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) showToast(context, context.l10n!.error);
    }
  }

  Future<_ImportInput?> _loadInput() async {
    final name = _playlistNameController.text.trim();
    final l10n = context.l10n!;
    if (_mode == _ImportMode.csv) {
      if (name.isEmpty) {
        showToast(context, l10n.enterPlaylistName);
        return null;
      }
      final parsed = playlistCsvRows(parseCsv(_csvController.text));
      final message = switch (parsed.problem) {
        PlaylistCsvProblem.empty => l10n.spotifyPlaylistEmpty,
        PlaylistCsvProblem.invalid => l10n.spotifyPlaylistInvalid,
        null => null,
      };
      if (message != null) {
        showToast(context, message);
        return null;
      }
      return (
        name: name,
        artwork: null,
        rows: parsed.rows,
        songsById: const <String, Map<String, dynamic>>{},
      );
    }

    final url = _urlController.text.trim();
    if (url.isEmpty) {
      showToast(context, l10n.importUrlInvalid);
      return null;
    }
    final client = _urlClient = http.Client();
    final ImportedUrlPlaylist imported;
    try {
      imported = await widget.loadUrl(
        url,
        client: client,
        abortTrigger: _importCancelled!.future,
      );
    } finally {
      _closeUrlClient();
    }
    if (!_canImport) return null;
    if (imported.truncated && !await _confirmPartialImport()) return null;
    if (!_canImport) return null;

    return (
      name: name.isNotEmpty
          ? name
          : imported.title.isNotEmpty
          ? imported.title
          : l10n.playlist,
      artwork: imported.artwork,
      rows: imported.rows,
      songsById: imported.songsById,
    );
  }

  Future<bool> _confirmPartialImport() async {
    final l10n = context.l10n!;
    return await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: Text(l10n.importUrlPartialTitle),
            content: Text(l10n.importUrlPartialMessage),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: Text(l10n.cancel),
              ),
              FilledButton(
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: Text(l10n.importPlaylist),
              ),
            ],
          ),
        ) ==
        true;
  }

  Future<void> _importPlaylist() async {
    if (_isImporting || offlineMode.value) return;
    if (_importRunning) {
      showToast(context, context.l10n!.spotifyPlaylistAlreadyImporting);
      return;
    }

    _importRunning = true;
    _importCancelled = Completer<void>();
    offlineMode.addListener(_onOfflineChanged);
    setState(() {
      _isImporting = true;
      _processedCount = 0;
      _totalCount = 0;
    });
    try {
      final input = await _loadInput();
      if (input == null || !_canImport) return;
      setState(() => _totalCount = input.rows.length);
      await _resolveAndSave(input);
    } on PlaylistUrlImportException catch (error, stackTrace) {
      if (!_canImport) return;
      final l10n = context.l10n!;
      final message = switch (error.code) {
        PlaylistUrlImportErrorCode.invalidUrl => l10n.importUrlInvalid,
        PlaylistUrlImportErrorCode.unsupportedPlatform =>
          l10n.importUrlUnsupported,
        PlaylistUrlImportErrorCode.privateOrUnavailable =>
          l10n.importUrlUnavailable,
        PlaylistUrlImportErrorCode.emptyPlaylist => l10n.spotifyPlaylistEmpty,
        PlaylistUrlImportErrorCode.networkFailed => l10n.error,
      };
      if (error.code == PlaylistUrlImportErrorCode.networkFailed) {
        logger.log(
          'Could not fetch playlist',
          error: error,
          stackTrace: stackTrace,
        );
      }
      showToast(context, message);
    } catch (error, stackTrace) {
      if (!_canImport) return;
      logger.log(
        'Could not import playlist',
        error: error,
        stackTrace: stackTrace,
      );
      showToast(context, context.l10n!.error);
    } finally {
      offlineMode.removeListener(_onOfflineChanged);
      _cancelImport();
      _importCancelled = null;
      _importRunning = false;
      if (mounted) setState(() => _isImporting = false);
    }
  }

  Future<void> _resolveAndSave(_ImportInput input) async {
    void advance(int count) {
      if (_canImport) setState(() => _processedCount += count);
    }

    final firstPass = await _searchBatch(
      input.rows,
      songsById: input.songsById,
      onProgress: advance,
    );
    if (!_canImport) return;
    final foundByIndex = firstPass.found;
    var missing = firstPass.missing;
    final rateLimited = firstPass.rateLimited;
    var notSearched = <String>{};
    final fallbackRows = missing.where((row) => row.artist.isNotEmpty).toList();
    if (!rateLimited && fallbackRows.isNotEmpty) {
      setState(() => _totalCount += fallbackRows.length);
      final fallback = await searchOnYoutube(
        [for (final row in fallbackRows) _asSong(row)],
        held: {for (final song in foundByIndex.values) song['ytid'].toString()},
        onSearched: () => advance(1),
        shouldContinue: () => _canImport,
      );
      if (!_canImport) return;
      notSearched = fallback.notSearched;
      for (final row in missing) {
        if (fallback.found['file:${row.index}'] case final song?) {
          foundByIndex[row.index] = song;
        }
      }
      missing = [
        for (final row in missing)
          if (!foundByIndex.containsKey(row.index)) row,
      ];
    }

    final seen = <String>{};
    final foundSongs = [
      for (final row in input.rows)
        if (foundByIndex[row.index] case final song?
            when seen.add(song['ytid'].toString()))
          song,
    ];
    final playlistId = foundSongs.isEmpty
        ? null
        : await createCustomPlaylist(
            input.name,
            input.artwork,
            songs: foundSongs,
          );
    if (!_canImport) return;

    var imported = foundSongs.length;
    if (missing.isNotEmpty && !rateLimited) {
      final picked = await Navigator.of(context).push<Map<String, Map>>(
        MaterialPageRoute(
          builder: (_) => ReplaceReviewPage(
            kind: ReviewKind.missing,
            search: (query) => _canImport
                ? searchReplacementCandidates(query)
                : Future.value(const []),
            plan: ReplacementPlan(
              songs: [for (final row in missing) _asSong(row)],
              found: const {},
              playlistIds: {if (playlistId != null) playlistId},
              held: seen,
              notSearched: notSearched,
            ),
          ),
        ),
      );
      if (!_canImport) return;
      if (picked != null && picked.isNotEmpty) {
        final reviewed = <int, Map>{
          for (final row in missing)
            if (picked['file:${row.index}'] case final song?) row.index: song,
        };
        if (playlistId != null) {
          imported += await insertReviewedPlaylistSongs(
            playlistId,
            foundByIndex,
            reviewed,
          );
        } else if (reviewed.isNotEmpty) {
          final reviewedSongs = [
            for (final song in reviewed.values)
              if (seen.add(song['ytid'].toString())) song,
          ];
          await createCustomPlaylist(
            input.name,
            input.artwork,
            songs: reviewedSongs,
          );
          imported += reviewedSongs.length;
        }
        missing = [
          for (final row in missing)
            if (!reviewed.containsKey(row.index)) row,
        ];
      }
    }

    if (!_canImport) return;
    final l10n = context.l10n!;
    final count = l10n.spotifyPlaylistImportResult(imported, input.rows.length);
    final result = rateLimited
        ? '${l10n.spotifyPlaylistImportFailed}\n$count'
        : count;
    if (missing.isEmpty) {
      showToast(context, result);
      return;
    }
    final missingText = missing
        .map((row) => '${row.title} - ${row.artist}')
        .join('\n');
    showToastWithButton(
      context,
      '$result\n${l10n.spotifyPlaylistMissingSongs}',
      l10n.copy,
      () => Clipboard.setData(ClipboardData(text: missingText)),
      duration: const Duration(seconds: 8),
      icon: FluentIcons.warning_24_regular,
    );
  }

  /// A row of the file as a song, the way the search and the review take it.
  Map<String, dynamic> _asSong(PlaylistCsvRow row) => {
    'ytid': 'file:${row.index}',
    'title': row.title,
    'artist': row.artist,
  };

  /// Resolves [rows] in batches and stops when rate limiting is detected.
  /// Results are keyed by the rows' original positions for retry merging.
  Future<
    ({Map<int, Map> found, List<PlaylistCsvRow> missing, bool rateLimited})
  >
  _searchBatch(
    List<PlaylistCsvRow> rows, {
    required Map<String, Map<String, dynamic>> songsById,
    required void Function(int processedCount) onProgress,
  }) async {
    final found = <int, Map>{};
    final unresolved = <PlaylistCsvRow>[];
    for (final row in rows) {
      if (songsById[row.ytid] case final song?) {
        found[row.index] = song;
      } else {
        unresolved.add(row);
      }
    }
    if (found.isNotEmpty) onProgress(found.length);
    final missing = <PlaylistCsvRow>[];
    for (var i = 0; i < unresolved.length && _canImport; i += _batchSize) {
      final batch = unresolved.skip(i).take(_batchSize);
      final batchResults = await Future.wait(
        batch.map((row) async {
          final (match, wasRateLimited) = await resolveImportRow(
            row,
            byId: _songById,
            search: _findSongWithRetry,
          );
          return (row, match, wasRateLimited);
        }),
      );
      var batchRateLimited = false;
      for (final (row, match, wasRateLimited) in batchResults) {
        if (wasRateLimited) batchRateLimited = true;
        if (match == null) {
          missing.add(row);
        } else {
          found[row.index] = match;
        }
      }
      onProgress(batchResults.length);
      if (batchRateLimited) {
        missing.addAll(unresolved.skip(i + _batchSize));
        return (found: found, missing: missing, rateLimited: true);
      }
      if (_canImport && i + _batchSize < unresolved.length) {
        await Future.delayed(_batchPause);
      }
    }
    return (found: found, missing: missing, rateLimited: false);
  }

  /// The song with YouTube id [ytid]. A rate limit gets the same single
  /// retry as a search; the second one is left to the caller.
  Future<Map?> _songById(String ytid) async {
    if (!_canImport) return null;
    try {
      return await getSongDetails(0, ytid);
    } on RequestLimitExceededException {
      await Future.delayed(const Duration(seconds: 2));
      if (!_canImport) return null;
      return getSongDetails(0, ytid);
    }
  }

  /// Returns a match for [row], or `null` for manual review.
  /// The second value is `true` when YouTube is actively rate-limiting this
  /// device, so the caller can stop the whole import instead of retrying
  /// every remaining song for minutes on end.
  Future<(Map<String, dynamic>?, bool)> _findSongWithRetry(
    PlaylistCsvRow row,
  ) async {
    // A common song title without a credit is too ambiguous to add silently.
    if (row.artist.isEmpty) return (null, false);
    final query = '${row.title} ${row.artist}';
    const maxAttempts = 2;
    for (var attempt = 0; attempt < maxAttempts && _canImport; attempt++) {
      try {
        final video = await ytMusicClient.music.searchSong(
          query,
          expectedArtist: row.artist,
          expectedTitle: row.title,
        );
        if (video == null) return (null, false);
        return (returnSongLayout(0, video), false);
      } on RequestLimitExceededException {
        // A single short retry for a transient hiccup; a second hit means
        // it's a genuine, sustained block.
        if (attempt == maxAttempts - 1) return (null, true);
        await Future.delayed(const Duration(seconds: 2));
      } catch (e, stackTrace) {
        if (attempt == maxAttempts - 1) {
          logger.log(
            'Error searching playlist import match for "$query"',
            error: e,
            stackTrace: stackTrace,
          );
          return (null, false);
        }
        await Future.delayed(Duration(milliseconds: 500 * (attempt + 1)));
      }
    }
    return (null, false);
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return IslandScaffold(
      title: context.l10n!.importSpotifyPlaylistTitle,
      body: SingleChildScrollView(
        padding: readableInset(
          context,
          const EdgeInsets.fromLTRB(16, 16, 16, 32),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SegmentedButton<_ImportMode>(
              segments: [
                ButtonSegment(
                  value: _ImportMode.csv,
                  icon: const Icon(FluentIcons.document_table_24_regular),
                  label: Text(context.l10n!.importModeCsv),
                ),
                ButtonSegment(
                  value: _ImportMode.url,
                  icon: const Icon(FluentIcons.link_24_regular),
                  label: Text(context.l10n!.importModeUrl),
                ),
              ],
              selected: {_mode},
              onSelectionChanged: _isImporting
                  ? null
                  : (selected) => setState(() => _mode = selected.first),
            ),
            const SizedBox(height: 16),
            if (_mode == _ImportMode.url) ...[
              Text(context.l10n!.importUrlInstructions),
              const SizedBox(height: 16),
              TextField(
                controller: _urlController,
                enabled: !_isImporting,
                keyboardType: TextInputType.url,
                decoration: InputDecoration(
                  labelText: '${context.l10n!.importUrlLabel} *',
                  hintText: context.l10n!.importUrlHint,
                  filled: true,
                  fillColor: colorScheme.surfaceContainerHigh,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _playlistNameController,
                enabled: !_isImporting,
                decoration: InputDecoration(
                  labelText: context.l10n!.playlistName,
                  hintText: context.l10n!.importUrlNameOptionalHint,
                  filled: true,
                  fillColor: colorScheme.surfaceContainerHigh,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ] else ...[
              Text(context.l10n!.importSpotifyPlaylistInstructions),
              const SizedBox(height: 16),
              OutlinedButton.icon(
                onPressed: () => launchURL(
                  Uri.parse(
                    'https://www.chosic.com/spotify-playlist-exporter/',
                  ),
                ),
                icon: const Icon(FluentIcons.open_24_regular),
                label: Text(context.l10n!.openChosicExporter),
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: _isImporting ? null : _chooseFile,
                icon: const Icon(FluentIcons.document_add_24_regular),
                label: Text(_fileName ?? context.l10n!.chooseCsvFile),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _playlistNameController,
                enabled: !_isImporting,
                decoration: InputDecoration(
                  labelText: '${context.l10n!.playlistName} *',
                  hintText: context.l10n!.spotifyPlaylistNameHint,
                  filled: true,
                  fillColor: colorScheme.surfaceContainerHigh,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _csvController,
                enabled: !_isImporting,
                minLines: 10,
                maxLines: 18,
                decoration: InputDecoration(
                  labelText: context.l10n!.pasteCsv,
                  hintText: context.l10n!.spotifyCsvHint,
                  alignLabelWithHint: true,
                  filled: true,
                  fillColor: colorScheme.surfaceContainerHigh,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ],
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: _isImporting ? null : _importPlaylist,
              icon: _isImporting
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(FluentIcons.arrow_upload_24_regular),
              label: Text(
                _isImporting
                    ? context.l10n!.spotifyPlaylistImporting
                    : context.l10n!.importPlaylist,
              ),
            ),
            if (_isImporting && _totalCount > 0) ...[
              const SizedBox(height: 12),
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(
                  value: _processedCount / _totalCount,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                context.l10n!.spotifyPlaylistProgress(
                  _processedCount,
                  _totalCount,
                ),
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
            const MiniPlayerBottomSpace(),
          ],
        ),
      ),
    );
  }
}
