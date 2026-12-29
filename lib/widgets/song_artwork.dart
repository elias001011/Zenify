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

import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/utilities/mediaitem.dart';
import 'package:musify/widgets/no_artwork_cube.dart';
import 'package:musify/widgets/spinner.dart';

/// Whether [url] is a YouTube thumbnail with the 16:9 picture letterboxed
/// inside a 4:3 frame (the small sizes; mqdefault and maxresdefault are
/// the picture itself).
bool isLetterboxedThumbnail(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || !uri.host.endsWith('ytimg.com')) return false;
  final name = uri.pathSegments.lastOrNull;
  return name == 'default.jpg' ||
      name == 'hqdefault.jpg' ||
      name == 'sddefault.jpg';
}

/// Frames a cover the way the downloaded file frames: a letterboxed
/// thumbnail is zoomed past its bars, so the picture fills the square
/// exactly as the wide downloaded cover does and downloading a song does
/// not change the framing in front of the user.
class FramedCover extends StatelessWidget {
  const FramedCover({
    super.key,
    required this.letterboxed,
    required this.child,
  });

  final bool letterboxed;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!letterboxed) return child;
    return ClipRect(
      child: Transform.scale(scale: 4 / 3, child: child),
    );
  }
}

class SongArtworkWidget extends StatelessWidget {
  const SongArtworkWidget({
    super.key,
    required this.size,
    required this.metadata,
    this.borderRadius = 10.0,
    this.errorWidgetIconSize = 20.0,
  });
  final double size;
  final MediaItem metadata;
  final double borderRadius;
  final double errorWidgetIconSize;

  @override
  Widget build(BuildContext context) {
    final source = mediaItemArtworkSource(metadata);
    if (source == null) {
      return NullArtworkWidget(iconSize: errorWidgetIconSize, size: size);
    }
    return metadata.artUri!.scheme == 'file'
        ? SizedBox(
            width: size,
            height: size,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(borderRadius),
              child: Image.file(
                File(source),
                // Height, not width: a 16:9 thumbnail is cropped to a square.
                cacheHeight: (size * MediaQuery.devicePixelRatioOf(context))
                    .round(),
                fit: BoxFit.cover,
                errorBuilder: (_, _, _) => NullArtworkWidget(
                  iconSize: errorWidgetIconSize,
                  size: size,
                ),
              ),
            ),
          )
        : CachedNetworkImage(
            width: size,
            height: size,
            imageUrl: source,
            imageBuilder: (context, imageProvider) => ClipRRect(
              borderRadius: BorderRadius.circular(borderRadius),
              child: Image(image: imageProvider, fit: BoxFit.cover),
            ),
            placeholder: (context, url) => const Spinner(),
            errorWidget: (context, url, error) =>
                NullArtworkWidget(iconSize: errorWidgetIconSize, size: size),
          );
  }
}
