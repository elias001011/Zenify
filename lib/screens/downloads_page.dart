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

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/constants/app_constants.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/localization/app_localizations.dart';
import 'package:musify/main.dart';
import 'package:musify/services/download_manager.dart';
import 'package:musify/services/offline_downloads_service.dart';
import 'package:musify/services/playlist_download_service.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/services/song_replacement.dart';
import 'package:musify/services/unavailable_songs.dart';
import 'package:musify/utilities/app_utils.dart';
import 'package:musify/utilities/flutter_toast.dart';
import 'package:musify/widgets/artwork_glow.dart';
import 'package:musify/widgets/download_progress_icon.dart';
import 'package:musify/widgets/floating_island.dart';
import 'package:musify/widgets/mini_player_bottom_space.dart';
import 'package:musify/widgets/music_list_surface.dart';
import 'package:musify/widgets/replace_unavailable_button.dart';
import 'package:musify/widgets/section_header.dart';
import 'package:musify/widgets/song_bar.dart';

/// The download manager: what is downloading, what failed and what finished.
class DownloadsPage extends StatefulWidget {
  const DownloadsPage({super.key});

  @override
  State<DownloadsPage> createState() => _DownloadsPageState();
}

class _DownloadsPageState extends State<DownloadsPage> {
  /// What the island's search shortcut filters the history by, lowercase.
  String _query = '';

  bool _matches(DownloadEntry entry) =>
      _query.isEmpty ||
      '${entry.song['title']} ${entry.song['artist']}'.toLowerCase().contains(
        _query,
      );

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n!;
    final manager = DownloadManager.instance;

    return ListenableBuilder(
      listenable: Listenable.merge([manager.entries, unavailableSongs.ids]),
      builder: (context, _) {
        final entries = manager.entries.value;
        // Running first, then the queue in the order it will run.
        final downloading = <DownloadEntry>[];
        final waiting = <DownloadEntry>[];
        final failed = <DownloadEntry>[];
        final unavailable = <DownloadEntry>[];
        final done = <DownloadEntry>[];
        for (final entry in entries) {
          if (!_matches(entry)) continue;
          switch (entry.status) {
            case DownloadStatus.downloading:
              downloading.add(entry);
            case DownloadStatus.queued:
              waiting.insert(0, entry);
            case DownloadStatus.failed:
              // Songs YouTube says are unavailable are not worth another
              // try as they are: they have their own place and way out. One
              // that has played since is only a failure of the past.
              (entry.failure == DownloadFailure.unavailable &&
                          unavailableSongs.contains(entry.ytid)
                      ? unavailable
                      : failed)
                  .add(entry);
            case DownloadStatus.done:
              done.add(entry);
          }
        }

        final nothingMatches =
            entries.isNotEmpty &&
            [
              downloading,
              waiting,
              failed,
              unavailable,
              done,
            ].every((list) => list.isEmpty);

        return IslandScaffold(
          background: const PageGlow(source: null, cacheKey: 'downloads_page'),
          title: l10n.downloads,
          onFilter: (value) =>
              setState(() => _query = value.trim().toLowerCase()),
          actions: [
            if (failed.isNotEmpty || unavailable.isNotEmpty || done.isNotEmpty)
              IconButton(
                icon: const Icon(FluentIcons.delete_24_regular),
                tooltip: l10n.downloadsClearHistory,
                onPressed: manager.clearHistory,
              ),
          ],
          body: entries.isEmpty
              ? _buildEmpty(context)
              : nothingMatches
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(32),
                    child: Text(
                      l10n.noLibraryMatches,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                )
              : Builder(
                  builder: (context) {
                    return CustomScrollView(
                      slivers: [
                        const SliverIslandTopSpace(),
                        SliverPadding(
                          padding: commonSingleChildScrollViewPadding,
                          sliver: SliverMainAxisGroup(
                            slivers: [
                              ..._section(
                                l10n.downloadsActive,
                                FluentIcons.arrow_download_24_filled,
                                [...downloading, ...waiting],
                              ),
                              ..._section(
                                l10n.downloadsFailed,
                                FluentIcons.error_circle_24_filled,
                                failed,
                                action: ListenableBuilder(
                                  listenable: Listenable.merge([
                                    _retryingAll,
                                    offlineMode,
                                  ]),
                                  // Offline nothing downloads, so no retry.
                                  builder: (context, _) => offlineMode.value
                                      ? const SizedBox.shrink()
                                      : TextButton(
                                          onPressed: _retryingAll.value
                                              ? null
                                              : () =>
                                                    _retryAll(context, failed),
                                          child: Text(l10n.downloadsRetryAll),
                                        ),
                                ),
                              ),
                              ..._section(
                                l10n.downloadsUnavailable,
                                FluentIcons.cloud_off_24_filled,
                                unavailable,
                                // One swap covers every playlist, as soon as
                                // there is a song to swap.
                                action: ListenableBuilder(
                                  listenable: offlineMode,
                                  builder: (context, _) {
                                    final songs = canOfferReplacement
                                        ? _inPlaylists(unavailable)
                                        : const <Map>[];
                                    return songs.isEmpty
                                        ? const SizedBox.shrink()
                                        : ReplaceUnavailableButton(
                                            songs: songs,
                                            filled: false,
                                          );
                                  },
                                ),
                              ),
                              ..._section(
                                l10n.downloadsDone,
                                FluentIcons.checkmark_circle_24_filled,
                                done,
                              ),
                            ],
                          ),
                        ),
                        const SliverToBoxAdapter(child: SizedBox(height: 20)),
                        const SliverMiniPlayerBottomSpace(),
                      ],
                    );
                  },
                ),
        );
      },
    );
  }

  /// The songs of [entries] that a playlist of yours holds: the ones a swap
  /// can change.
  static List<Map> _inPlaylists(List<DownloadEntry> entries) {
    if (entries.isEmpty) return const [];
    final held = songIdsOf(getUserCustomPlaylists());
    return [
      for (final entry in entries)
        if (held.contains(entry.ytid)) entry.song,
    ];
  }

  /// Built lazily, like playlist songs, with the app's own song rows.
  List<Widget> _section(
    String title,
    IconData icon,
    List<DownloadEntry> entries, {
    Widget? action,
  }) {
    if (entries.isEmpty) return const [];
    return [
      SliverToBoxAdapter(
        child: SectionHeader(title: title, icon: icon, actionButton: action),
      ),
      MusicSliverSurface(
        sliver: SliverList.builder(
          itemCount: entries.length,
          itemBuilder: (context, index) {
            final entry = entries[index];
            return RepaintBoundary(
              key: ValueKey(entry),
              child: SongBar(
                entry.song,
                true,
                borderRadius: getItemBorderRadius(index, entries.length),
                onPlay: () => audioHandler.playPlaylistSong(
                  playlist: {
                    'title': title,
                    'list': [for (final entry in entries) entry.song],
                  },
                  songIndex: index,
                ),
                trailing: _DownloadStatus(entry),
              ),
            );
          },
        ),
      ),
    ];
  }

  Widget _buildEmpty(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              FluentIcons.arrow_download_24_regular,
              size: 48,
              color: colorScheme.primary,
            ),
            const SizedBox(height: 12),
            Text(
              context.l10n!.downloadsEmpty,
              textAlign: TextAlign.center,
              style: TextStyle(color: colorScheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}

final _retryingAll = ValueNotifier(false);

/// A failed download again. Landing may complete a playlist it belongs
/// to: a playlist download marks itself offline, a retry has to ask.
Future<void> _retry(DownloadEntry entry) async {
  if (await makeSongOffline(entry.song, fromPlaylist: entry.fromPlaylist)) {
    offlinePlaylistService.checkPlaylistsContainingSong(entry.ytid);
  }
}

/// Failed downloads again; the manager decides how many run at once.
Future<void> _retryAll(BuildContext context, List<DownloadEntry> failed) async {
  if (_retryingAll.value) return;
  final l10n = context.l10n!;
  _retryingAll.value = true;
  showToast(context, l10n.downloadsRetrying(failed.length));
  try {
    await DownloadManager.instance.inRun(
      () => Future.wait([
        for (final entry in failed)
          // A song retried on its own meanwhile has a new entry.
          if (DownloadManager.instance.entries.value.contains(entry))
            _retry(entry),
      ]),
    );
  } finally {
    _retryingAll.value = false;
  }
}

/// A download's state beside its song: progress, a retry button that tells
/// why it failed, or a check with the time it finished.
class _DownloadStatus extends StatelessWidget {
  const _DownloadStatus(this.entry);

  final DownloadEntry entry;

  static String _failureText(AppLocalizations l10n, DownloadFailure? failure) =>
      switch (failure) {
        DownloadFailure.unavailable => l10n.downloadFailedUnavailable,
        DownloadFailure.network => l10n.downloadFailedNetwork,
        _ => l10n.downloadFailedOther,
      };

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n!;
    final colorScheme = Theme.of(context).colorScheme;

    return switch (entry.status) {
      DownloadStatus.queued || DownloadStatus.downloading => Padding(
        padding: const EdgeInsets.all(10),
        child: DownloadProgressIcon(entry),
      ),
      DownloadStatus.failed => ValueListenableBuilder<bool>(
        valueListenable: offlineMode,
        builder: (context, offline, _) => IconButton(
          icon: Icon(
            FluentIcons.arrow_clockwise_24_regular,
            color: colorScheme.error,
          ),
          tooltip:
              '${_failureText(l10n, entry.failure)}\n${l10n.downloadsRetry}',
          onPressed: offline ? null : () => _retry(entry),
        ),
      ),
      DownloadStatus.done => Tooltip(
        message: _finishedAt(context),
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Icon(
            FluentIcons.checkmark_circle_24_regular,
            color: colorScheme.primary,
          ),
        ),
      ),
    };
  }

  String _finishedAt(BuildContext context) {
    final material = MaterialLocalizations.of(context);
    return '${material.formatShortDate(entry.time)} '
        '${material.formatTimeOfDay(TimeOfDay.fromDateTime(entry.time))}';
  }
}
