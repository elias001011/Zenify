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

import 'package:file_picker/file_picker.dart';
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/constants/app_constants.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/main.dart';
import 'package:musify/services/local_files_service.dart';
import 'package:musify/utilities/app_utils.dart';
import 'package:musify/utilities/flutter_toast.dart';
import 'package:musify/utilities/mediaitem.dart';
import 'package:musify/widgets/custom_bar.dart';
import 'package:musify/widgets/floating_island.dart';
import 'package:musify/widgets/mini_player_bottom_space.dart';
import 'package:musify/widgets/music_list_surface.dart';
import 'package:musify/widgets/song_artwork.dart';

/// Audio files from this device, played here and nowhere else: they are not
/// downloaded, liked, put in playlists, counted in the recap or synced.
class LocalFilesPage extends StatefulWidget {
  const LocalFilesPage({super.key});

  @override
  State<LocalFilesPage> createState() => _LocalFilesPageState();
}

class _LocalFilesPageState extends State<LocalFilesPage> {
  /// What the island's search shortcut filters the songs by, lowercase.
  String _query = '';
  bool _adding = false;

  bool _matches(Map file) =>
      _query.isEmpty ||
      '${file['title']} ${file['artist']}'.toLowerCase().contains(_query);

  /// Hides the file at once; its copy is deleted when the undo toast goes
  /// away without being used.
  Future<void> _remove(BuildContext context, String id) async {
    final removed = await removeLocalFile(id, keepCopy: true);
    if (removed == null) return;
    if (!context.mounted) {
      unawaited(discardLocalCopy(removed.file));
      return;
    }
    final l10n = context.l10n!;
    showUndoToast(
      context,
      l10n.songRemoved,
      l10n.undo.toUpperCase(),
      onUndo: () async {
        if (!await restoreLocalFile(removed) && context.mounted) {
          showToast(context, l10n.error);
        }
      },
      onExpire: () => unawaited(discardLocalCopy(removed.file)),
    );
  }

  Future<void> _addFiles(BuildContext context) async {
    if (_adding) return;
    setState(() => _adding = true);
    try {
      final picked = await FilePicker.pickFiles(type: FileType.audio);
      final paths = [
        for (final file in picked)
          if (file.path != null) file.path!,
      ];
      if (paths.isEmpty) return;
      final result = await addLocalFiles(paths);
      if (!context.mounted) return;
      showToast(
        context,
        context.l10n!.localFilesImportResult(result.added, result.failed),
      );
    } catch (e, stackTrace) {
      logger.log(
        'Error importing local files',
        error: e,
        stackTrace: stackTrace,
      );
      if (context.mounted) {
        showToast(context, context.l10n!.error);
      }
    } finally {
      if (mounted) setState(() => _adding = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n!;
    final padding = readableInset(context, commonSingleChildScrollViewPadding);
    return IslandScaffold(
      title: l10n.localFiles,
      onFilter: (value) => setState(() => _query = value.trim().toLowerCase()),
      actions: [
        IconButton(
          icon: _adding
              ? const SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(FluentIcons.add_24_regular),
          tooltip: l10n.addLocalFiles,
          onPressed: _adding ? null : () => _addFiles(context),
        ),
      ],
      body: ValueListenableBuilder<List<Map>>(
        valueListenable: localFiles,
        builder: (context, files, _) {
          final shown = [
            for (final file in files)
              if (_matches(file)) file,
          ];
          return CustomScrollView(
            slivers: [
              SliverPadding(
                padding: padding,
                sliver: shown.isEmpty
                    ? SliverToBoxAdapter(
                        child: Padding(
                          padding: const EdgeInsets.all(32),
                          child: Text(
                            files.isEmpty
                                ? l10n.localFilesEmpty
                                : l10n.noLibraryMatches,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              color: Theme.of(context)
                                  .colorScheme
                                  .onSurfaceVariant,
                            ),
                          ),
                        ),
                      )
                    : MusicSliverSurface(
                        sliver: SliverList.builder(
                          itemCount: shown.length,
                          itemBuilder: (context, i) => CustomBar(
                            key: ValueKey(shown[i]['ytid']),
                            shown[i]['title']?.toString() ?? '',
                            FluentIcons.music_note_2_24_regular,
                            leading: localFileArtworkPath(shown[i]) == null
                                ? null
                                : SongArtworkWidget(
                                    size: 52,
                                    metadata: mapToMediaItem(shown[i]),
                                  ),
                            borderRadius: getItemBorderRadius(i, shown.length),
                            // The whole list keeps playing, from the song
                            // picked, whatever the filter hides.
                            onTap: () => audioHandler.playPlaylistSong(
                              playlist: {'list': List<Map>.of(files)},
                              songIndex: files.indexOf(shown[i]),
                            ),
                            trailing: IconButton(
                              icon: const Icon(FluentIcons.delete_24_regular),
                              tooltip: l10n.removeLocalFile,
                              onPressed: () =>
                                  _remove(context, shown[i]['ytid'].toString()),
                            ),
                          ),
                        ),
                      ),
              ),
              const SliverMiniPlayerBottomSpace(),
            ],
          );
        },
      ),
    );
  }
}
