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

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/services/moods/moods_preferences.dart';

/// Saves one of Zenify's own playlists to the library. It keeps changing
/// there: the library holds the playlist, not a copy of its songs.
class ZenifyPlaylistSaveButton extends StatelessWidget {
  const ZenifyPlaylistSaveButton({super.key, required this.id});

  final String id;

  @override
  Widget build(BuildContext context) {
    if (id.isEmpty) return const SizedBox.shrink();
    return ValueListenableBuilder<List<String>>(
      valueListenable: savedZenifyPlaylists,
      builder: (context, saved, _) {
        final isSaved = saved.contains(id);
        void toggle() => unawaited(setZenifyPlaylistSaved(id, !isSaved));
        final icon = Icon(
          isSaved
              ? FluentIcons.bookmark_24_filled
              : FluentIcons.bookmark_24_regular,
        );
        return isSaved
            ? IconButton.filled(
                icon: icon,
                iconSize: 24,
                onPressed: toggle,
                tooltip: context.l10n!.removeFromLibrary,
              )
            : IconButton.filledTonal(
                icon: icon,
                iconSize: 24,
                onPressed: toggle,
                tooltip: context.l10n!.saveToLibrary,
              );
      },
    );
  }
}
