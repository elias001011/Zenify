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
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/utilities/app_utils.dart';
import 'package:musify/utilities/flutter_toast.dart';
import 'package:musify/utilities/playlist_utils.dart';
import 'package:musify/widgets/artwork_glow.dart';
import 'package:musify/widgets/confirmation_dialog.dart';
import 'package:musify/widgets/dialog_item.dart';
import 'package:musify/widgets/dialog_parts.dart';
import 'package:musify/widgets/empty_state.dart';
import 'package:musify/widgets/floating_island.dart';
import 'package:musify/widgets/mini_player_bottom_space.dart';
import 'package:musify/widgets/music_list_surface.dart';
import 'package:musify/widgets/playlist_bar.dart';
import 'package:musify/widgets/popup_menu_item.dart';

class PlaylistFolderPage extends StatefulWidget {
  const PlaylistFolderPage({
    super.key,
    required this.folderId,
    required this.folderName,
  });

  final String folderId;
  final String folderName;

  @override
  State<PlaylistFolderPage> createState() => _PlaylistFolderPageState();
}

class _PlaylistFolderPageState extends State<PlaylistFolderPage> {
  final _headerTitleKey = GlobalKey();
  late String _folderName;

  @override
  void initState() {
    super.initState();
    _folderName = widget.folderName;
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<List>(
      valueListenable: userPlaylistFolders,
      builder: (context, _, __) {
        final isOffline = offlineMode.value;
        final playlists = isOffline
            ? getPlaylistsInFolder(widget.folderId)
                  .where(PlaylistUtils.isPlaylistOffline)
                  .toList()
            : getPlaylistsInFolder(widget.folderId);
        return IslandScaffold(
          title: _folderName,
          headerTitleKey: _headerTitleKey,
          background: const PageGlow(source: null),
          actions: [
            PopupMenuButton<String>(
              // Over the island and the dock, which float above the pages.
              useRootNavigator: true,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
              color: Theme.of(context).colorScheme.surface,
              itemBuilder: (context) => [
                buildPopupMenuItem<String>(
                  value: 'add',
                  icon: FluentIcons.add_24_regular,
                  label: context.l10n!.addPlaylist,
                  colorScheme: Theme.of(context).colorScheme,
                  iconSize: 18,
                  spacing: 10,
                ),
                buildPopupMenuItem<String>(
                  value: 'rename',
                  icon: FluentIcons.edit_24_regular,
                  label: context.l10n!.editFolder,
                  colorScheme: Theme.of(context).colorScheme,
                  iconSize: 18,
                  spacing: 10,
                ),
                buildPopupMenuItem<String>(
                  value: 'delete',
                  icon: FluentIcons.delete_24_regular,
                  label: context.l10n!.deleteFolder,
                  colorScheme: Theme.of(context).colorScheme,
                  iconColor: Theme.of(context).colorScheme.error,
                  labelStyle: TextStyle(
                    color: Theme.of(context).colorScheme.error,
                  ),
                  iconSize: 18,
                  spacing: 10,
                ),
              ],
              onSelected: (value) {
                if (value == 'add') {
                  _showAddPlaylistDialog();
                } else if (value == 'rename') {
                  _showRenameFolderDialog();
                } else if (value == 'delete') {
                  _showDeleteFolderDialog();
                }
              },
            ),
          ],
          body: CustomScrollView(
            slivers: [
              const SliverIslandTopSpace(),
              SliverToBoxAdapter(
                child: ConstrainedBox(
                  // A name on two lines, or larger text, needs more.
                  constraints: const BoxConstraints(minHeight: _headerHeight),
                  child: _buildHeader(context, playlists.length),
                ),
              ),
              if (playlists.isEmpty)
                SliverFillRemaining(child: _buildEmptyState())
              else
                SliverPadding(
                  padding: commonListViewBottomPadding,
                  sliver: MusicSliverSurface(
                    sliver: SliverList.builder(
                      itemCount: playlists.length,
                      itemBuilder: (context, index) {
                        final playlist = playlists[index];
                        final borderRadius = getItemBorderRadius(
                          index,
                          playlists.length,
                        );
                        return PlaylistBar(
                          key: listItemKey('folder_playlist', index, playlist),
                          playlist['title'],
                          playlistId: playlist['ytid'],
                          playlistArtwork: playlist['image'],
                          playlistData: playlist,
                          onDelete: () => _showRemovePlaylistDialog(playlist),
                          borderRadius: borderRadius,
                        );
                      },
                    ),
                  ),
                ),
              const SliverMiniPlayerBottomSpace(),
            ],
          ),
        );
      },
    );
  }

  static const _headerHeight = 264.0;

  Widget _buildHeader(BuildContext context, int playlistCount) {
    final colorScheme = Theme.of(context).colorScheme;
    final theme = Theme.of(context);
    return Container(
      alignment: Alignment.center,
      padding: const EdgeInsets.fromLTRB(24, 8, 24, 8),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          ClipPath(
            clipper: const ShapeBorderClipper(
              shape: StarBorder(
                points: 8,
                pointRounding: 0.8,
                valleyRounding: 0.2,
                innerRadiusRatio: 0.6,
              ),
            ),
            child: Container(
              width: 130,
              height: 130,
              color: colorScheme.surfaceContainerHighest,
              child: Icon(
                FluentIcons.folder_24_filled,
                size: 64,
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          const SizedBox(height: 16),
          Text(
            _folderName,
            key: _headerTitleKey,
            textAlign: TextAlign.center,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.headlineSmall?.copyWith(
              fontWeight: FontWeight.w700,
              color: colorScheme.onSurface,
              letterSpacing: 0,
            ),
          ),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
            decoration: BoxDecoration(
              color: colorScheme.secondaryContainer,
              borderRadius: BorderRadius.circular(20),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  FluentIcons.text_bullet_list_24_filled,
                  size: 14,
                  color: colorScheme.onSecondaryContainer,
                ),
                const SizedBox(width: 6),
                Text(
                  playlistCount == 1
                      ? '1 ${context.l10n!.playlist.toLowerCase()}'
                      : '$playlistCount ${context.l10n!.playlists.toLowerCase()}',
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: colorScheme.onSecondaryContainer,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.2,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyState() {
    return EmptyState(
      icon: FluentIcons.folder_24_regular,
      message: context.l10n!.emptyFolderMsg,
      messageColor: Theme.of(context).colorScheme.onSurface.withAlpha(180),
    );
  }

  Future<void> _showAddPlaylistDialog() async {
    final customCandidates = getPlaylistsNotInFolders();
    final youtubeCandidates = await getUserPlaylistsNotInFolders();
    final candidates = [...customCandidates, ...youtubeCandidates];

    if (!mounted) return;

    if (candidates.isEmpty) {
      showToast(context, context.l10n!.noPlaylistsAdded);
      return;
    }

    await showDialog(
      context: context,
      builder: (context) {
        final colorScheme = Theme.of(context).colorScheme;
        return AlertDialog(
          icon: const DialogIconHeader(
            icon: FluentIcons.text_bullet_list_add_24_filled,
            secondary: true,
          ),
          title: Text(
            context.l10n!.addPlaylist,
            style: TextStyle(
              color: colorScheme.onSurface,
              fontWeight: FontWeight.w600,
            ),
          ),
          content: SizedBox(
            width: double.maxFinite,
            child: ListView.builder(
              shrinkWrap: true,
              itemCount: candidates.length,
              itemBuilder: (context, index) {
                final playlist = candidates[index];
                return Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  child: DialogItem(
                    icon: FluentIcons.text_bullet_list_24_filled,
                    iconColor: colorScheme.tertiary,
                    iconBgColor: colorScheme.tertiaryContainer,
                    label: playlist['title'] ?? '',
                    onTap: () {
                      Navigator.pop(context);
                      movePlaylistToFolder(playlist, widget.folderId, context);
                    },
                  ),
                );
              },
            ),
          ),
          actions: [const DialogCancel()],
        );
      },
    );
  }

  void _showRemovePlaylistDialog(Map playlist) {
    showDialog(
      context: context,
      builder: (context) => ConfirmationDialog(
        submitMessage: context.l10n!.remove,
        confirmationMessage: context.l10n!.removeFromFolder,
        onCancel: () => Navigator.of(context).pop(),
        onSubmit: () {
          Navigator.of(context).pop();
          movePlaylistToFolder(playlist, null, context);
        },
      ),
    );
  }

  void _showRenameFolderDialog() {
    showNameDialog(
      context,
      icon: FluentIcons.folder_24_regular,
      title: context.l10n!.editFolder,
      label: context.l10n!.folderName,
      initialName: _folderName,
      confirmLabel: context.l10n!.update,
      onSubmit: (dialogContext, name) {
        if (!mounted) return;
        final result = renamePlaylistFolder(
          widget.folderId,
          name,
          dialogContext,
        );
        showToast(dialogContext, result);
        final stored = userPlaylistFolders.value
            .where((folder) => folder['id'] == widget.folderId)
            .firstOrNull?['name'];
        if (stored != null) setState(() => _folderName = stored.toString());
      },
    );
  }

  void _showDeleteFolderDialog() {
    showDialog(
      context: context,
      // The page's own context pops the page: the dialog sits on the root
      // navigator, where a second pop would close the whole app shell.
      builder: (dialogContext) => ConfirmationDialog(
        submitMessage: context.l10n!.delete,
        confirmationMessage: context.l10n!.deleteFolderQuestion,
        onCancel: () => Navigator.of(dialogContext).pop(),
        onSubmit: () {
          Navigator.of(dialogContext).pop();
          deletePlaylistFolder(widget.folderId, context);
          Navigator.of(context).pop(); // Go back to library
        },
      ),
    );
  }
}
