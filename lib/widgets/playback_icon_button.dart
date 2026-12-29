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

/// Cross-fades a play, pause or replay icon as the state it shows changes,
/// scaling it up from 0.94 as it comes in. `stateKey` names that state; the
/// icon swaps when it changes. A touch quicker than [Motion.short], which
/// the 0.4.5 cross-fade used: the tap should feel answered at once.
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
          : const Duration(milliseconds: 120),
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

/// The play/pause icon: the Fluent filled glyphs (the 24 set, or
/// the heavier 16 set with [compact], as the mini player uses). The play
/// glyph's painted bounds sit right of centre
/// while the pause bars' are centred, so the triangle alone is shifted
/// left by that measured amount (0.059 of the box in the 24 set, 0.094 in
/// the 16) and both states centre in the button, gaps and all.
class PlayPauseIcon extends StatelessWidget {
  const PlayPauseIcon({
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
  Widget build(BuildContext context) {
    final icon = Icon(
      playing
          ? (compact
                ? FluentIcons.pause_16_filled
                : FluentIcons.pause_24_filled)
          : (compact ? FluentIcons.play_16_filled : FluentIcons.play_24_filled),
      color: color,
      size: size,
    );
    if (playing) return icon;
    return Transform.translate(
      offset: Offset(-size * (compact ? 0.094 : 0.059), 0),
      child: icon,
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
        } else if (processingState == AudioProcessingState.completed) {
          iconWidget = Icon(
            FluentIcons.arrow_counterclockwise_24_regular,
            color: iconColor,
            size: iconSize,
          );
          onPressed = () => audioHandler.playAgain();
          semanticLabel = context.l10n!.replay;
        } else {
          iconWidget = PlayPauseIcon(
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
            icon: PlaybackIconSwitcher(
              stateKey: (processingState, isPlaying),
              child: iconWidget,
            ),
          ),
        );
      },
    );
  }
}
