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
import 'package:musify/main.dart' show audioHandler;
import 'package:musify/services/moods/moods_service.dart';
import 'package:musify/services/moods/search_intent.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/utilities/artwork_provider.dart';
import 'package:musify/utilities/flutter_toast.dart';
import 'package:musify/widgets/moods_row.dart' show moodIcon;
import 'package:musify/widgets/music_list_surface.dart';

/// Dynamic mix card offered above search results: one tap starts a queue
/// built from curated moods, a matched artist, a matched song, or YouTube
/// Music playlists and tracks for any free-form query.
class IntentMixCard extends StatefulWidget {
  const IntentMixCard({super.key, required this.mix});

  final SearchMix mix;

  @override
  State<IntentMixCard> createState() => _IntentMixCardState();
}

class _IntentMixCardState extends State<IntentMixCard> {
  bool _starting = false;

  late final _enabled = Listenable.merge([offlineMode, moodsEnabled]);

  String get _title {
    final label = widget.mix.title;
    if (label.isEmpty ||
        widget.mix.kind == SearchMixKind.artist ||
        widget.mix.kind == SearchMixKind.song) {
      return label;
    }
    final chars = label.characters;
    return '${chars.first.toUpperCase()}${chars.skip(1).string}';
  }

  IconData get _fallbackIcon => switch (widget.mix.kind) {
    SearchMixKind.mood =>
      widget.mix.moods.isNotEmpty
          ? moodIcon(widget.mix.moods.first)
          : FluentIcons.sparkle_24_filled,
    SearchMixKind.artist => FluentIcons.person_24_filled,
    SearchMixKind.song => FluentIcons.music_note_2_24_filled,
    SearchMixKind.query => FluentIcons.sparkle_24_filled,
  };

  Future<void> _start() async {
    if (_starting || offlineMode.value || !moodsEnabled.value) return;
    setState(() => _starting = true);
    final request = audioHandler.beginPlaybackRequest();
    final mix = widget.mix;
    final job = switch (mix.kind) {
      SearchMixKind.mood => moodsService.playBlend(
        mix.moods,
        title: _title,
        playbackRequest: request,
      ),
      SearchMixKind.artist => moodsService.playArtistMix(
        mix.artist ?? const <String, dynamic>{},
        fallbackSongs: mix.songs,
        title: _title,
        playbackRequest: request,
      ),
      SearchMixKind.song => moodsService.playRadio(
        mix.songs,
        title: _title,
        playbackRequest: request,
        perArtist: 2,
      ),
      SearchMixKind.query => moodsService.playQueryMix(
        playlistIds: mix.playlistIds,
        extraPlaylistSongs: mix.extraPlaylistSongs,
        fallbackSongs: mix.songs,
        title: _title,
        playbackRequest: request,
      ),
    };
    final started = await job.catchError((_) => false);
    if (!started) await audioHandler.cancelPlaybackRequest(request);
    if (!mounted) return;
    setState(() => _starting = false);
    if (!started &&
        audioHandler.isCurrentPlaybackRequest(request) &&
        !offlineMode.value &&
        moodsEnabled.value) {
      showToast(context, context.l10n!.moodUnavailable);
    }
  }

  String _description(BuildContext context) {
    final l10n = context.l10n!;
    final mix = widget.mix;
    return switch (mix.kind) {
      SearchMixKind.mood => l10n.intentMixDescription(
        mix.moods.map((mood) => moodLabel(l10n, mood)).join(' · '),
      ),
      SearchMixKind.artist => l10n.searchMixArtistDescription,
      SearchMixKind.song =>
        mix.subtitle != null
            ? l10n.searchMixSongDescription(mix.subtitle!)
            : l10n.searchMixQueryDescription,
      SearchMixKind.query => l10n.searchMixQueryDescription,
    };
  }

  Widget _leading(BuildContext context, ColorScheme scheme) {
    Widget iconBox() => SizedBox.square(
      dimension: commonBarArtworkSize,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: scheme.primary,
          borderRadius: BorderRadius.circular(commonBarArtworkRadius),
        ),
        child: Icon(_fallbackIcon, color: scheme.onPrimary, size: 26),
      ),
    );

    final artwork = widget.mix.artwork;
    if (artwork == null || artwork.isEmpty) return iconBox();
    return ClipRRect(
      borderRadius: BorderRadius.circular(commonBarArtworkRadius),
      child: Image(
        image: ArtworkProvider.thumbnail(
          artwork,
          commonBarArtworkSize,
          context,
        ),
        width: commonBarArtworkSize,
        height: commonBarArtworkSize,
        fit: BoxFit.cover,
        errorBuilder: (_, _, _) => iconBox(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n!;
    final scheme = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: _enabled,
      builder: (context, _) {
        if (offlineMode.value || !moodsEnabled.value) {
          return const SizedBox.shrink();
        }
        return Padding(
          padding: commonListViewBottomPadding,
          child: MusicListSurface(
            color: scheme.secondaryContainer,
            borderRadius: commonCustomBarRadius,
            child: InkWell(
              mouseCursor: WidgetStateMouseCursor.clickable,
              onTap: _starting ? null : _start,
              child: Padding(
                padding: commonBarPadding,
                child: Row(
                  children: [
                    _leading(context, scheme),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            l10n.intentMix(_title),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontWeight: FontWeight.w700,
                              fontSize: 15,
                              color: scheme.onSecondaryContainer,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            _description(context),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w500,
                              color: scheme.onSecondaryContainer.withValues(
                                alpha: 0.8,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (_starting)
                      SizedBox.square(
                        dimension: 24,
                        child: CircularProgressIndicator(
                          strokeWidth: 2.5,
                          color: scheme.primary,
                        ),
                      )
                    else
                      Icon(
                        FluentIcons.play_circle_24_filled,
                        color: scheme.primary,
                        size: 32,
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
