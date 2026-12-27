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

import 'package:audio_service/audio_service.dart';
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/constants/motion.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/utilities/platform_utils.dart';
import 'package:musify/widgets/flip_card.dart';
import 'package:musify/widgets/now_playing/wave_visualizer.dart';
import 'package:musify/widgets/song_artwork.dart';

/// The player's artwork. Tapping it flips it round, as in the original
/// Musify, to sound waves on the page itself, and back. Each platform keeps
/// the motion that suits its pointer: on phones the cover slides the way a
/// song goes; on desktop it tilts gently after the mouse, the side under it
/// sinking in.
class NowPlayingArtwork extends StatefulWidget {
  const NowPlayingArtwork({
    super.key,
    required this.metadata,
    required this.size,
    this.slideOnSkip = true,
  });

  final MediaItem metadata;
  final double size;

  /// Whether the cover slides when the song changes (phones only). Off while
  /// it is the small cover in the header over the lyrics or the queue, where a
  /// slide across the screen would look like it came from nowhere.
  final bool slideOnSkip;

  @override
  State<NowPlayingArtwork> createState() => _NowPlayingArtworkState();
}

class _NowPlayingArtworkState extends State<NowPlayingArtwork> {
  static const _radius = 24.0;

  /// -1 to 1 on each axis from the centre, while the mouse is over it.
  final _tilt = ValueNotifier<Offset>(Offset.zero);

  void _onHover(PointerHoverEvent event) {
    final half = widget.size / 2;
    _tilt.value = Offset(
      ((event.localPosition.dx - half) / half).clamp(-1, 1),
      ((event.localPosition.dy - half) / half).clamp(-1, 1),
    );
  }

  @override
  void dispose() {
    _tilt.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = widget.size;

    final artwork = DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(_radius),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.35),
            blurRadius: 40,
            offset: const Offset(0, 16),
          ),
        ],
      ),
      child: SongArtworkWidget(
        metadata: widget.metadata,
        size: size,
        errorWidgetIconSize: size / 6,
        borderRadius: _radius,
      ),
    );
    final front = _SkipSlide(
      trackId: widget.metadata.id,
      enabled: widget.slideOnSkip && isMobilePlatform,
      child: artwork,
    );

    final content = ValueListenableBuilder<bool>(
      valueListenable: showPlayerVisualizer,
      builder: (context, visualizer, _) => GestureDetector(
        onTap: () => setPlayerVisualizer(!visualizer),
        child: FlipCard(
          flipped: visualizer,
          frontWidget: front,
          backWidget: SizedBox.square(
            dimension: size,
            // The card builds only the side in view, so the waves listen
            // to playback only while they show.
            child: Center(child: WaveVisualizer(size: size * 0.8)),
          ),
        ),
      ),
    );

    return isDesktopPlatform ? _tilted(content) : content;
  }

  Widget _tilted(Widget content) {
    return MouseRegion(
      onHover: _onHover,
      onExit: (_) => _tilt.value = Offset.zero,
      child: ValueListenableBuilder<Offset>(
        valueListenable: _tilt,
        // Tilting moves the artwork without repainting it.
        child: RepaintBoundary(child: content),
        builder: (context, target, child) => TweenAnimationBuilder<Offset>(
          tween: Tween(end: target),
          duration: Motion.long,
          curve: Motion.curve,
          builder: (context, tilt, child) => Transform(
            alignment: Alignment.center,
            transform: Matrix4.identity()
              ..setEntry(3, 2, 0.0012)
              // Signs make the side under the mouse recede.
              ..rotateX(tilt.dy * 0.07)
              ..rotateY(-tilt.dx * 0.07),
            child: child,
          ),
          child: child,
        ),
      ),
    );
  }
}

/// Which way the next song change goes: 1 forward, -1 back. The skip buttons
/// set it just before they skip, and the cover takes it on the change.
int skipDirection = 1;

/// Runs [skip] so the cover moves [direction] when the song changes. A
/// successful skip drops the direction once that change is drawn; a failed one
/// drops it at once, so it cannot reach a later change.
Future<void> skipWithDirection(
  int direction,
  Future<void> Function() skip,
) async {
  skipDirection = direction;
  try {
    await skip();
  } catch (_) {
    skipDirection = 1;
    rethrow;
  }
  WidgetsBinding.instance.addPostFrameCallback((_) => skipDirection = 1);
}

/// Slides the cover the way the song goes, as Spotify does: the new cover
/// comes in from the side of the skip and the old one leaves to the other.
class _SkipSlide extends StatefulWidget {
  const _SkipSlide({
    required this.trackId,
    required this.enabled,
    required this.child,
  });

  final String trackId;
  final bool enabled;
  final Widget child;

  @override
  State<_SkipSlide> createState() => _SkipSlideState();
}

class _SkipSlideState extends State<_SkipSlide> {
  var _motion = _CoverMotion(1);

  @override
  void didUpdateWidget(_SkipSlide oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.trackId != oldWidget.trackId) {
      final direction = skipDirection;
      skipDirection = 1;
      // An interrupted entrance retreats from its current position.
      if (_motion.animation?.isCompleted ?? false) {
        _motion.direction = -direction;
      }
      _motion = _CoverMotion(direction);
    }
  }

  Widget _transition(Widget child, Animation<double> animation) {
    final motion = (child as _SlidingCover).motion..animation = animation;
    // A panel opening mid-slide ends it: the leaving cover goes now, not
    // when the switcher's clock runs out under the new one.
    if (!widget.enabled && !identical(motion, _motion)) {
      return const SizedBox.shrink();
    }
    return AnimatedBuilder(
      animation: animation,
      child: child,
      builder: (context, child) {
        final step = widget.enabled ? MediaQuery.sizeOf(context).width : 0.0;
        return Transform.translate(
          offset: Offset((1 - animation.value) * motion.direction * step, 0),
          child: child,
        );
      },
    );
  }

  Widget _stillTransition(Widget child, Animation<double> animation) =>
      _transition(child, animation);

  @override
  Widget build(BuildContext context) {
    // Keep the cover and its shadow on their own layer while sliding.
    final cover = RepaintBoundary(
      key: ValueKey(widget.trackId),
      child: widget.child,
    );
    // Always the switcher, even without the slide: dropping it when a
    // panel opens remounted the cover, and it loaded again mid-animation.
    return AnimatedSwitcher(
      duration: widget.enabled ? Motion.medium : Duration.zero,
      // Decelerating, as the rest of the app moves: the cover arrives
      // fast and settles, instead of sliding at one speed to a stop.
      switchInCurve: Motion.curve,
      switchOutCurve: Motion.curve,
      // A new builder when the slide toggles, so the switcher rebuilds its
      // entries; the wrapper shape is the same, or the cover remounts.
      transitionBuilder: widget.enabled ? _transition : _stillTransition,
      child: _SlidingCover(_motion, cover),
    );
  }
}

// Each appearance gets its own motion, including a repeated track.
class _CoverMotion {
  _CoverMotion(this.direction);

  int direction;
  Animation<double>? animation;
}

class _SlidingCover extends KeyedSubtree {
  _SlidingCover(this.motion, Widget child)
    : super(key: ObjectKey(motion), child: child);

  final _CoverMotion motion;
}
