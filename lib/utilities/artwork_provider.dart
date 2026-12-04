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

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/widgets.dart';

class ArtworkProvider {
  ArtworkProvider._();

  /// The providers last asked for, oldest first. A provider made from a data
  /// URI keeps its bytes, so the cache stays small.
  static final Map<String, ImageProvider> _cache = {};
  static const _maxCached = 128;

  static ImageProvider get(String artwork) {
    if (artwork.isEmpty) throw ArgumentError('artwork must not be empty');

    final cached = _cache.remove(artwork);
    if (cached != null) return _cache[artwork] = cached;

    late ImageProvider provider;
    try {
      if (artwork.startsWith('http')) {
        provider = CachedNetworkImageProvider(artwork);
      } else if (artwork.startsWith('data:')) {
        provider = ResizeImage(
          MemoryImage(UriData.parse(artwork).contentAsBytes()),
          width: 600,
        );
      } else if (artwork.startsWith('file://') || artwork.startsWith('/')) {
        final path = artwork.replaceFirst('file://', '');
        provider = ResizeImage(FileImage(File(path)), width: 600);
      } else {
        provider = AssetImage(artwork);
      }
    } catch (_) {
      provider = const AssetImage('assets/placeholder.png');
    }

    _cache[artwork] = provider;
    if (_cache.length > _maxCached) _cache.remove(_cache.keys.first);
    return provider;
  }

  /// Strips an outer [ResizeImage] so callers can resize once without tripping
  /// Flutter's nested-ResizeImage assertion.
  static ImageProvider unwrap(ImageProvider provider) =>
      provider is ResizeImage ? provider.imageProvider : provider;

  /// [artwork] decoded at the size it is shown, [size] logical pixels wide,
  /// instead of at full resolution: a list row needs a few dozen pixels, not
  /// the whole cover in memory.
  static ImageProvider thumbnail(
    String artwork,
    double size,
    BuildContext context,
  ) => resized(get(artwork), size, context);

  /// [provider] decoded [size] logical pixels wide; see [thumbnail].
  static ImageProvider resized(
    ImageProvider provider,
    double size,
    BuildContext context,
  ) => ResizeImage.resizeIfNeeded(
    (size * MediaQuery.devicePixelRatioOf(context)).round(),
    null,
    unwrap(provider),
  );
}
