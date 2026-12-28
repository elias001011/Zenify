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
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/constants/motion.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/main.dart';
import 'package:rxdart/rxdart.dart';

/// Whether [state] is loading a song or buffering it.
bool isPlaybackLoading(PlaybackState state) =>
    state.processingState == AudioProcessingState.loading ||
    state.processingState == AudioProcessingState.buffering;

/// How long playback must stay loading before the controls show it.
const _loadingShownAfter = Duration(milliseconds: 500);

/// The playback state as the controls show it. Every skip goes through
/// loading for a moment, even to an offline or already prepared song, and the
/// optimistic state is not playing yet: shown as it comes, that is a spinner
/// and a play icon flickering for nothing. Loading is passed on only once it
/// lasts; until then the controls keep what they were showing.
Stream<PlaybackState> settledPlaybackState() => audioHandler.playbackState
    .distinct(
      (previous, current) =>
          previous.playing == current.playing &&
          previous.processingState == current.processingState &&
          previous.queueIndex == current.queueIndex,
    )
    .debounce(
      (state) => isPlaybackLoading(state)
          ? Rx.timer<void>(null, _loadingShownAfter)
          : Stream<void>.value(null),
    );

/// How long the play triangle takes to become the pause bars, and back:
/// the pace a page comes in at, so the button settles with the rest.
const _morphDuration = Duration(milliseconds: 170);

/// The play/pause icon, drawn as one shape becoming the other instead of
/// two glyphs cross-fading through each other. The proportions are the
/// Fluent filled glyphs' own (the 24 set, or the heavier 16 set with
/// [compact], as the mini player uses), so it keeps the weight of the
/// skip icons beside it at every size it is drawn.
class PlayPauseMorphIcon extends StatefulWidget {
  const PlayPauseMorphIcon({
    super.key,
    required this.playing,
    required this.size,
    required this.color,
    this.compact = false,
  });

  /// True shows the pause bars, false the play triangle.
  final bool playing;
  final double size;
  final Color color;
  final bool compact;

  @override
  State<PlayPauseMorphIcon> createState() => _PlayPauseMorphIconState();
}

class _PlayPauseMorphIconState extends State<PlayPauseMorphIcon>
    with SingleTickerProviderStateMixin {
  // Born in the state it shows: only a change morphs. The painter listens
  // to the clock itself, so the morph adds no listener of its own; it
  // takes the place of the switcher clock the cross-fade ran on.
  late final _morph = AnimationController(
    vsync: this,
    duration: _morphDuration,
    value: widget.playing ? 1 : 0,
  );

  @override
  void didUpdateWidget(PlayPauseMorphIcon oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.playing == oldWidget.playing) return;
    final target = widget.playing ? 1.0 : 0.0;
    if (MediaQuery.disableAnimationsOf(context)) {
      _morph.value = target;
    } else {
      _morph.animateTo(target, curve: Motion.curve);
    }
  }

  @override
  void dispose() {
    _morph.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => CustomPaint(
    size: Size.square(widget.size),
    painter: _PlayPausePainter(
      progress: _morph,
      color: widget.color,
      compact: widget.compact,
    ),
  );
}

/// The two halves of the shape. The triangle is split where the left bar
/// ends: the left half straightens into that bar, the right half (a
/// triangle of its own, its tip doubled) opens into the other bar.
class _PlayPausePainter extends CustomPainter {
  _PlayPausePainter({
    required this.progress,
    required this.color,
    required this.compact,
  }) : super(repaint: progress);

  /// 0 is the play triangle, 1 the pause bars.
  final Animation<double> progress;
  final Color color;
  final bool compact;

  // Corners of each half at both ends, as fractions of the icon box,
  // measured from the Fluent glyphs: play_24/pause_24 filled, and with
  // [compact] play_16/pause_16 filled. The triangle alone is shifted left
  // of its glyph (0.059 of the box in the 24 set, 0.094 in the 16): the
  // glyph's painted bounds sit right of centre while the bars' and the
  // skip glyphs' are centred, so as measured the triangle hung right of
  // its button, with a wider gap on its left, and drifted left as it
  // morphed. Shifted, its painted bounds centre in the box like the
  // bars', gaps and all, at both ends of the morph.
  static const _left24 = [
    [
      Offset(0.149, 0.125),
      Offset(0.399, 0.258),
      Offset(0.399, 0.742),
      Offset(0.149, 0.875),
    ],
    [
      Offset(0.166, 0.125),
      Offset(0.458, 0.125),
      Offset(0.458, 0.875),
      Offset(0.166, 0.875),
    ],
  ];
  static const _right24 = [
    [
      Offset(0.399, 0.258),
      Offset(0.851, 0.5),
      Offset(0.851, 0.5),
      Offset(0.399, 0.742),
    ],
    [
      Offset(0.542, 0.125),
      Offset(0.834, 0.125),
      Offset(0.834, 0.875),
      Offset(0.542, 0.875),
    ],
  ];
  static const _left16 = [
    [
      Offset(0.156, 0.125),
      Offset(0.344, 0.227),
      Offset(0.344, 0.773),
      Offset(0.156, 0.875),
    ],
    [
      Offset(0.124, 0.125),
      Offset(0.438, 0.125),
      Offset(0.438, 0.875),
      Offset(0.124, 0.875),
    ],
  ];
  static const _right16 = [
    [
      Offset(0.344, 0.227),
      Offset(0.844, 0.5),
      Offset(0.844, 0.5),
      Offset(0.344, 0.773),
    ],
    [
      Offset(0.562, 0.125),
      Offset(0.876, 0.125),
      Offset(0.876, 0.875),
      Offset(0.562, 0.875),
    ],
  ];

  List<Offset> _half(List<List<Offset>> ends, Size size, double t) => [
    for (var i = 0; i < 4; i++)
      Offset.lerp(ends[0][i], ends[1][i], t)!.scale(size.width, size.height),
  ];

  /// A polygon with each corner rounded by its own radius, as the glyphs
  /// are. The corners where the halves meet in the triangle get none at
  /// that end: rounding them cuts a notch into each slanted edge, and the
  /// play end stops looking like the glyph. Their radius grows with the
  /// morph, so the bars still land fully rounded.
  Path _rounded(List<Offset> points, List<double> radii) {
    final path = Path();
    for (var i = 0; i < points.length; i++) {
      final previous = points[(i - 1) % points.length];
      final corner = points[i];
      final next = points[(i + 1) % points.length];
      Offset trimmed(Offset towards) {
        final edge = towards - corner;
        final length = edge.distance;
        if (length == 0) return corner;
        final radius = radii[i];
        final trim = radius < length / 2 ? radius : length / 2;
        return corner + edge / length * trim;
      }

      final start = trimmed(previous);
      if (i == 0) {
        path.moveTo(start.dx, start.dy);
      } else {
        path.lineTo(start.dx, start.dy);
      }
      final end = trimmed(next);
      path.quadraticBezierTo(corner.dx, corner.dy, end.dx, end.dy);
    }
    return path..close();
  }

  @override
  void paint(Canvas canvas, Size size) {
    final t = progress.value;
    final paint = Paint()..color = color;
    // The bars' corner radius in each glyph set, and the triangle's.
    final radius = size.width * (compact ? 0.10 + 0.01 * t : 0.06 + 0.014 * t);
    final right = _half(compact ? _right16 : _right24, size, t);
    // Under the left half by a hair while they still touch, so the seam
    // between the halves does not show through the antialiasing.
    final overlap = (1 - t) * (size.width * 0.02).clamp(0.0, 1.0);
    right[0] = right[0].translate(-overlap, 0);
    right[3] = right[3].translate(-overlap, 0);
    final seam = radius * t;
    canvas
      ..drawPath(_rounded(right, [seam, radius, radius, seam]), paint)
      ..drawPath(
        _rounded(_half(compact ? _left16 : _left24, size, t), [
          radius,
          seam,
          seam,
          radius,
        ]),
        paint,
      );
  }

  @override
  bool shouldRepaint(_PlayPausePainter oldPainter) =>
      color != oldPainter.color ||
      compact != oldPainter.compact ||
      progress != oldPainter.progress;
}

/// Cross-fades a loading or replay icon as the state it shows changes.
/// `stateKey` names that state; the icon swaps when it changes. Play and
/// pause share one key, so the morph above is never swapped out.
class PlaybackIconSwitcher extends StatelessWidget {
  const PlaybackIconSwitcher({
    super.key,
    required this.stateKey,
    required this.child,
  });

  final Object stateKey;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return AnimatedSwitcher(
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : Motion.short,
      switchInCurve: Motion.curve,
      switchOutCurve: Motion.curve,
      transitionBuilder: (child, animation) => FadeTransition(
        opacity: animation,
        child: ScaleTransition(
          scale: Tween<double>(begin: 0.94, end: 1).animate(animation),
          child: child,
        ),
      ),
      child: KeyedSubtree(key: ValueKey(stateKey), child: child),
    );
  }
}

class PlaybackIconButton extends StatefulWidget {
  const PlaybackIconButton({
    super.key,
    required this.iconSize,
    required this.iconColor,
    required this.backgroundColor,
    required this.buttonSize,
  });

  final double iconSize;
  final Color iconColor;
  final Color backgroundColor;
  final double buttonSize;

  @override
  State<PlaybackIconButton> createState() => _PlaybackIconButtonState();
}

class _PlaybackIconButtonState extends State<PlaybackIconButton> {
  /// Subscribed once for the button's life: a rebuild of the parent (the queue
  /// or repeat mode changing) must not restart the delay of the spinner.
  late final _state = settledPlaybackState();

  @override
  Widget build(BuildContext context) {
    final iconSize = widget.iconSize;
    final iconColor = widget.iconColor;
    final backgroundColor = widget.backgroundColor;
    final buttonSize = widget.buttonSize;
    return StreamBuilder<PlaybackState>(
      initialData: audioHandler.playbackState.value,
      stream: _state,
      builder: (context, snapshot) {
        final playbackState = snapshot.data;
        final processingState = playbackState?.processingState;
        final isPlaying = playbackState?.playing ?? false;

        Widget iconWidget;
        VoidCallback? onPressed;
        String? semanticLabel;
        // Play and pause are one state to the switcher: the morph between
        // them is the icon's own, not a swap.
        Object stateKey = 'play-pause';

        if (playbackState != null && isPlaybackLoading(playbackState)) {
          iconWidget = SizedBox(
            width: iconSize,
            height: iconSize,
            child: CircularProgressIndicator(
              strokeWidth: 2.5,
              valueColor: AlwaysStoppedAnimation<Color>(iconColor),
            ),
          );
          onPressed = null;
          semanticLabel = context.l10n!.loading;
          stateKey = 'loading';
        } else if (processingState == AudioProcessingState.completed) {
          iconWidget = Icon(
            FluentIcons.arrow_counterclockwise_24_regular,
            color: iconColor,
            size: iconSize,
          );
          onPressed = () => audioHandler.playAgain();
          semanticLabel = context.l10n!.replay;
          stateKey = 'replay';
        } else {
          iconWidget = PlayPauseMorphIcon(
            playing: isPlaying,
            size: iconSize,
            color: iconColor,
          );
          onPressed = isPlaying ? audioHandler.pause : audioHandler.play;
          semanticLabel = isPlaying ? context.l10n!.pause : context.l10n!.play;
        }

        // Desktop's plain transport uses the same centred IconButton layout
        // as its neighbours, with an explicit box and no oversized inner padding.
        return SizedBox.square(
          dimension: buttonSize,
          child: IconButton(
            tooltip: semanticLabel,
            onPressed: onPressed,
            iconSize: iconSize,
            padding: EdgeInsets.zero,
            style: IconButton.styleFrom(
              minimumSize: Size.square(buttonSize),
              fixedSize: Size.square(buttonSize),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              backgroundColor: backgroundColor,
              side: BorderSide.none,
              shape: const CircleBorder(),
            ),
            icon: PlaybackIconSwitcher(stateKey: stateKey, child: iconWidget),
          ),
        );
      },
    );
  }
}
