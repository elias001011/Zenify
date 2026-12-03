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
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/services/router_service.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/utilities/listening_stats_utils.dart';
import 'package:musify/utilities/mediaitem.dart';
import 'package:musify/widgets/listening_recap_card.dart';
import 'package:musify/widgets/music_list_surface.dart';
import 'package:musify/widgets/recap_artist_avatar.dart';
import 'package:musify/widgets/song_artwork.dart';

/// The most listened artists of a period, ranked.
class TopArtistsCard extends StatelessWidget {
  const TopArtistsCard({required this.artists, this.periodLabel, super.key});

  final List<ListeningArtist> artists;

  /// Names the period on the card, for sharing it as an image.
  final String? periodLabel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.all(4),
      child: MusicListSurface(
        borderRadius: BorderRadius.circular(16),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (periodLabel case final label?) ...[
                RecapBrandHeader(periodLabel: label),
                const SizedBox(height: 12),
              ],
              Text(
                context.l10n!.topArtists,
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w800,
                ),
              ),
              for (var i = 0; i < artists.length; i++)
                TopArtistTile(artists[i], rank: i + 1),
            ],
          ),
        ),
      ),
    );
  }
}

/// One listened artist: round artwork from their top song, name and time.
class TopArtistTile extends StatelessWidget {
  const TopArtistTile(this.artist, {this.rank, this.onTap, super.key});

  final ListeningArtist artist;
  final int? rank;

  /// Opens the credited profile or searches for an older unverified credit.
  final VoidCallback? onTap;

  void _openArtist(BuildContext context) {
    final destination = NavigationManager.artistDestination(
      context,
      name: artist.name,
      artistId: artist.id ?? '',
      sourceSongId: artist.topSong['ytid']?.toString() ?? '',
    );
    if (destination != null) {
      context.push(destination.path, extra: destination.extra);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: offlineMode,
      builder: (context, isOffline, _) => ArtistTile(
        rank: rank,
        // Artist pages need YouTube.
        onTap: onTap ?? (isOffline ? null : () => _openArtist(context)),
        artwork: RecapArtistAvatar(
          artist: artist,
          size: ArtistTile.artworkSize,
          isOffline: isOffline,
        ),
        name: artist.name,
        subtitle: context.l10n!.artistListeningSummary(
          artist.seconds ~/ 60,
          artist.songCount,
        ),
      ),
    );
  }
}

/// An artist's round picture: the cover of [song], one of theirs, drawn as the
/// app draws any song's, so it is the same wherever artists are listed. A
/// circle with a person without a song.
class ArtistAvatar extends StatelessWidget {
  const ArtistAvatar(this.song, {super.key});

  final Map? song;

  @override
  Widget build(BuildContext context) {
    const size = ArtistTile.artworkSize;
    final song = this.song;
    if (song != null) {
      return SongArtworkWidget(
        size: size,
        borderRadius: size / 2,
        metadata: mapToMediaItem(song),
        errorWidgetIconSize: size * 0.5,
      );
    }
    final colors = Theme.of(context).colorScheme;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: colors.surfaceContainerHighest,
      ),
      child: Icon(
        FluentIcons.person_24_regular,
        size: size * 0.5,
        color: colors.onSurfaceVariant,
      ),
    );
  }
}

/// A row for an artist: [artwork], name and an optional line under it, with
/// the rank before and a [trailing] widget after. Shared by the recap and the
/// Moods tuning, so artists look the same wherever they are listed.
class ArtistTile extends StatelessWidget {
  const ArtistTile({
    required this.artwork,
    required this.name,
    this.subtitle,
    this.rank,
    this.trailing,
    this.onTap,
    this.struck = false,
    super.key,
  });

  final Widget artwork;
  final String name;
  final String? subtitle;
  final int? rank;
  final Widget? trailing;
  final VoidCallback? onTap;

  /// Muted and struck through, for an artist that is left out.
  final bool struck;

  /// The size [artwork] is drawn at.
  static const double artworkSize = 52;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final rank = this.rank;
    final subtitle = this.subtitle;

    return InkWell(
      mouseCursor: WidgetStateMouseCursor.clickable,
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Row(
          children: [
            if (rank != null) ...[
              SizedBox(
                width: 28,
                child: Text(
                  '$rank',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: colorScheme.primary,
                    fontSize: 14,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              const SizedBox(width: 10),
            ],
            artwork,
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: struck
                          ? colorScheme.onSurfaceVariant
                          : colorScheme.onSurface,
                      decoration: struck ? TextDecoration.lineThrough : null,
                    ),
                  ),
                  if (subtitle != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            ?trailing,
          ],
        ),
      ),
    );
  }
}
