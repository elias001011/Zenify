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
import 'package:musify/models/radio_model.dart';
import 'package:musify/services/common_services.dart';
import 'package:musify/utilities/artwork_provider.dart';
import 'package:musify/widgets/music_list_surface.dart';

class RadioStationCard extends StatefulWidget {
  const RadioStationCard({
    super.key,
    required this.station,
    required this.onPressed,
    this.borderRadius = commonCustomBarRadius,
  });

  final RadioStation station;
  final VoidCallback onPressed;
  final BorderRadius borderRadius;

  @override
  State<RadioStationCard> createState() => _RadioStationCardState();
}

class _RadioStationCardState extends State<RadioStationCard> {
  late final ValueNotifier<bool> _isFavorited = ValueNotifier<bool>(
    isRadioStationLiked(widget.station.id),
  );

  @override
  void initState() {
    super.initState();
    userLikedRadioStations.addListener(_onFavoritesUpdated);
  }

  void _onFavoritesUpdated() {
    final newStatus = isRadioStationLiked(widget.station.id);
    if (_isFavorited.value != newStatus) {
      _isFavorited.value = newStatus;
    }
  }

  @override
  void dispose() {
    userLikedRadioStations.removeListener(_onFavoritesUpdated);
    _isFavorited.dispose();
    super.dispose();
  }

  Future<void> _handleFavoriteTap() async {
    final wasFavorited = _isFavorited.value;
    _isFavorited.value = !wasFavorited;

    try {
      if (wasFavorited) {
        await removeRadioStationFromLiked(widget.station.id);
      } else {
        await addRadioStationToLiked(widget.station.id);
      }
    } catch (e) {
      _isFavorited.value = wasFavorited; // revert on failure
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return MusicListSurface(
      color: colorScheme.surfaceContainerLow,
      borderRadius: widget.borderRadius,
      child: InkWell(
        mouseCursor: WidgetStateMouseCursor.clickable,
        onTap: widget.onPressed,
        child: Padding(
          padding: commonBarPadding,
          child: Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: Image(
                  image: ArtworkProvider.thumbnail(
                    widget.station.image,
                    commonBarArtworkSize,
                    context,
                  ),
                  width: commonBarArtworkSize,
                  height: commonBarArtworkSize,
                  fit: BoxFit.cover,
                  errorBuilder: (context, error, stackTrace) => Container(
                    width: commonBarArtworkSize,
                    height: commonBarArtworkSize,
                    color: colorScheme.secondaryContainer,
                    child: Icon(
                      FluentIcons.sound_source_24_regular,
                      color: colorScheme.onSecondaryContainer,
                      size: 26,
                    ),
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
                      widget.station.name,
                      style: TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: 15,
                        color: colorScheme.onSurface,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 3),
                    Text(
                      widget.station.genre ?? 'Radio Station',
                      style: TextStyle(
                        color: colorScheme.onSurfaceVariant,
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 4),
              ValueListenableBuilder<bool>(
                valueListenable: _isFavorited,
                builder: (context, isFavorited, _) {
                  return IconButton(
                    onPressed: _handleFavoriteTap,
                    mouseCursor: WidgetStateMouseCursor.clickable,
                    icon: Icon(
                      isFavorited
                          ? FluentIcons.heart_24_filled
                          : FluentIcons.heart_24_regular,
                      color: isFavorited
                          ? colorScheme.primary
                          : colorScheme.onSurfaceVariant,
                    ),
                  );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}
