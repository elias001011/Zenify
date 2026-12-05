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
import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/utilities/artwork_provider.dart';

/// The most vivid colour of an artwork, for the dynamic background; a grey
/// one for artwork without colour.
///
/// Artworks are read at 24×24, so this costs next to nothing, and every
/// result (including "no colour") is cached for the session.
class ArtworkColors {
  ArtworkColors._();

  static const _sampleSize = 24;
  static const _maxEntries = 400;
  static const _hues = 12;

  /// Mean vividness per pixel under which an artwork counts as grey.
  static const _greyBelow = 0.01;

  /// What a read that failed (no network, a missing file) answers: not kept,
  /// so the next ask tries again.
  static const _failed = Color(0x01000000);

  static final _cache = <String, Color?>{};
  static final _pending = <String, Future<Color?>>{};

  static bool isCached(String source) => _cache.containsKey(source);

  static Color? cached(String source) => _cache[source];

  /// [source] is a network URL or a local file path.
  static Future<Color?> of(String source) {
    if (_cache.containsKey(source)) return Future.value(_cache[source]);
    return _pending[source] ??= _extract(source).then((color) {
      _pending.remove(source);
      if (color == _failed) return null;
      if (_cache.length >= _maxEntries) _cache.remove(_cache.keys.first);
      return _cache[source] = color;
    });
  }

  static Future<Color?> _extract(String source) async {
    try {
      final provider = source.startsWith('http')
          ? CachedNetworkImageProvider(source) as ImageProvider
          : source.startsWith('data:')
          ? ArtworkProvider.unwrap(ArtworkProvider.get(source))
          : FileImage(File(source));
      final sample = ResizeImage(
        provider,
        width: _sampleSize,
        height: _sampleSize,
      );
      final image = await _load(sample);
      // The tiny sample would only crowd real artworks out of the cache.
      unawaited(sample.evict());
      try {
        final data = await image.toByteData();
        return data == null ? null : vividColor(data.buffer.asUint8List());
      } finally {
        image.dispose();
      }
    } catch (_) {
      return _failed;
    }
  }

  static Future<ui.Image> _load(ImageProvider provider) {
    final completer = Completer<ui.Image>();
    final stream = provider.resolve(ImageConfiguration.empty);
    late final ImageStreamListener listener;
    listener = ImageStreamListener(
      (info, _) {
        stream.removeListener(listener);
        completer.complete(info.image.clone());
        info.dispose();
      },
      onError: (error, stackTrace) {
        stream.removeListener(listener);
        completer.completeError(error, stackTrace);
      },
    );
    stream.addListener(listener);
    return completer.future;
  }

  /// The colour of the strongest hue of the RGBA [pixels], weighted by how
  /// vivid each one is, then lifted so it reads as a glow on black or white.
  /// Averaging every hue would turn a cover of opposite colours into grey.
  @visibleForTesting
  static Color? vividColor(List<int> pixels) {
    // Twelve hues of 30°: weight and colour sum of each.
    final weights = List<double>.filled(_hues, 0);
    final sums = List.generate(_hues, (_) => List<double>.filled(3, 0));
    var vivid = 0.0, light = 0.0;
    var seen = 0;
    for (var i = 0; i + 3 < pixels.length; i += 4) {
      if (pixels[i + 3] < 128) continue;
      final red = pixels[i], green = pixels[i + 1], blue = pixels[i + 2];
      light += (red * 0.2126 + green * 0.7152 + blue * 0.0722) / 255;
      seen++;
      final high = max(red, max(green, blue));
      final delta = high - min(red, min(green, blue));
      if (delta == 0) continue;
      // saturation² × value, without constructing an HSV object per pixel.
      final weight = delta * delta / (high * 255);
      vivid += weight;
      final sextant = high == red
          ? (green - blue) / delta
          : high == green
          ? (blue - red) / delta + 2
          : (red - green) / delta + 4;
      final hue = ((sextant * 2).floor() % _hues + _hues) % _hues;
      weights[hue] += weight;
      sums[hue][0] += red * weight;
      sums[hue][1] += green * weight;
      sums[hue][2] += blue * weight;
    }
    if (seen == 0) return null;
    // Next to no colour: grey, as light as the artwork is, not in the app's
    // colour; a dark one still gets enough to read as a glow.
    if (vivid / seen < _greyBelow) {
      return HSVColor.fromAHSV(
        1,
        0,
        0,
        (light / seen).clamp(0.5, 0.85),
      ).toColor();
    }
    // The strongest hue with its neighbours, so one shade split across two
    // of the twelve still counts whole.
    var best = 0, bestWeight = -1.0;
    for (var hue = 0; hue < _hues; hue++) {
      final weight =
          weights[hue] +
          weights[(hue + 1) % _hues] +
          weights[(hue + _hues - 1) % _hues];
      if (weight > bestWeight) {
        best = hue;
        bestWeight = weight;
      }
    }
    var r = 0.0, g = 0.0, b = 0.0;
    for (final hue in [best - 1, best, best + 1]) {
      final sum = sums[(hue + _hues) % _hues];
      r += sum[0];
      g += sum[1];
      b += sum[2];
    }
    final average = HSVColor.fromColor(
      Color.fromARGB(
        255,
        (r / bestWeight).round(),
        (g / bestWeight).round(),
        (b / bestWeight).round(),
      ),
    );
    return average
        .withSaturation(average.saturation.clamp(0.45, 0.9))
        .withValue(average.value.clamp(0.6, 0.95))
        .toColor();
  }
}
