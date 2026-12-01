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
import 'package:musify/utilities/flutter_toast.dart';
import 'package:musify/widgets/music_list_surface.dart';
import 'package:musify/widgets/moods_row.dart' show moodIcon;

/// What a search that names a season, a moment or an activity offers above
/// its results: a queue for it, one tap away. It is made from the moods'
/// playlists and the user's taste, like the Moods on Home.
class IntentMixCard extends StatefulWidget {
  const IntentMixCard({super.key, required this.intent});

  final SearchIntent intent;

  @override
  State<IntentMixCard> createState() => _IntentMixCardState();
}

class _IntentMixCardState extends State<IntentMixCard> {
  bool _starting = false;

  String get _title {
    final label = widget.intent.label;
    return label.isEmpty
        ? label
        : '${label[0].toUpperCase()}${label.substring(1)}';
  }

  Future<void> _start() async {
    if (_starting || offlineMode.value || !moodsEnabled.value) return;
    setState(() => _starting = true);
    final request = audioHandler.beginPlaybackRequest();
    final started = await moodsService
        .playBlend(
          widget.intent.moods,
          title: _title,
          playbackRequest: request,
        )
        .catchError((_) => false);
    if (!mounted) return;
    setState(() => _starting = false);
    if (!started &&
        audioHandler.isCurrentPlaybackRequest(request) &&
        !offlineMode.value &&
        moodsEnabled.value) {
      showToast(context, context.l10n!.moodUnavailable);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n!;
    final scheme = Theme.of(context).colorScheme;
    final moods = widget.intent.moods
        .map((mood) => moodLabel(l10n, mood))
        .join(' · ');
    return ListenableBuilder(
      listenable: Listenable.merge([offlineMode, moodsEnabled]),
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
                    SizedBox.square(
                      dimension: commonBarArtworkSize,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: scheme.primary,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Icon(
                          moodIcon(widget.intent.moods.first),
                          color: scheme.onPrimary,
                          size: 26,
                        ),
                      ),
                    ),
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
                            l10n.intentMixDescription(moods),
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
                    _starting
                        ? SizedBox.square(
                            dimension: 24,
                            child: CircularProgressIndicator(
                              strokeWidth: 2.5,
                              color: scheme.primary,
                            ),
                          )
                        : Icon(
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
