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

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/constants/motion.dart';
import 'package:musify/main.dart';
import 'package:musify/models/position_data.dart';
import 'package:musify/services/lyrics/lyrics_models.dart';
import 'package:musify/widgets/click_detector.dart';
import 'package:musify/widgets/now_playing/lyric_line_fill.dart';

/// Shows time-synced lyrics: the current line is highlighted and kept in view,
/// tapping a line seeks to it, and the timing can be nudged with +/- buttons
/// when a lyrics file is slightly early or late.
class SyncedLyricsView extends StatefulWidget {
  const SyncedLyricsView({
    super.key,
    required this.lyrics,
    this.translations,
    this.trailingControl,
  });

  final Lyrics lyrics;

  /// Optional per-line translations aligned by index with [lyrics].
  final List<String?>? translations;

  /// Optional discrete action aligned next to the timing offset controls.
  final Widget? trailingControl;

  @override
  State<SyncedLyricsView> createState() => _SyncedLyricsViewState();
}

class _SyncedLyricsViewState extends State<SyncedLyricsView> {
  static const Duration _offsetStep = Duration(milliseconds: 500);
  static const Duration _manualScrollPause = Duration(seconds: 4);
  static const Duration _scrollDuration = Duration(milliseconds: 650);

  StreamSubscription<PositionData>? _positionSubscription;
  List<GlobalKey> _lineKeys = const [];
  final _progress = ValueNotifier<double>(0);

  List<ValueNotifier<_Place>> _places = const [];
  var _activeIndex = -1;
  bool? _pendingScrollAnimation;
  // Whole-song time: lyric timestamps are the song's, while the bar
  // shows a SponsorBlock clip's own scale.
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  Duration _offset = Duration.zero;
  Size? _viewportSize;
  DateTime _autoScrollResumesAt = DateTime.fromMillisecondsSinceEpoch(0);

  List<LyricLine> get _lines => widget.lyrics.synced ?? const <LyricLine>[];

  @override
  void initState() {
    super.initState();
    _prepareLines();
    _position = audioHandler.currentPositionData.wholeSongPosition;
    _duration = audioHandler.currentPositionData.wholeSongDuration;
    _setActiveIndex(_computeActiveIndex());
    _updateProgress();
    _positionSubscription = audioHandler.positionDataStream.listen((data) {
      _position = data.wholeSongPosition;
      _duration = data.wholeSongDuration;
      _refreshActiveLine();
      _updateProgress();
    });
    _scheduleScrollToActive(animate: false);
  }

  @override
  void didUpdateWidget(SyncedLyricsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.lyrics, widget.lyrics)) {
      _prepareLines();
      _offset = Duration.zero;
      _setActiveIndex(_computeActiveIndex());
      _updateProgress();
      _scheduleScrollToActive(animate: false);
    } else if (!identical(oldWidget.translations, widget.translations)) {
      // Adding or removing translations changes row heights; re-anchor the
      // active line after layout while respecting manual scroll pause.
      _scheduleScrollToActive(animate: false);
    }
  }

  @override
  void dispose() {
    unawaited(_positionSubscription?.cancel());
    _progress.dispose();
    for (final place in _places) {
      place.dispose();
    }
    super.dispose();
  }

  void _updateProgress() {
    if (_activeIndex < 0 || _activeIndex >= _lines.length) return;
    final start = _lines[_activeIndex].start;
    final end = _activeIndex + 1 < _lines.length
        ? _lines[_activeIndex + 1].start
        : _duration;
    final span = (end - start).inMilliseconds;
    _progress.value = span <= 0
        ? 1
        : ((_position + _offset - start).inMilliseconds / span).clamp(0.0, 1.0);
  }

  void _prepareLines() {
    for (final place in _places) {
      place.dispose();
    }
    _activeIndex = -1;
    _lineKeys = List<GlobalKey>.generate(_lines.length, (_) => GlobalKey());
    _places = List.generate(_lines.length, (_) => ValueNotifier(_Place.after));
  }

  /// Normal forward playback touches two rows. A seek updates only the range
  /// whose position relative to the active row changed.
  void _setActiveIndex(int index) {
    final oldIndex = _activeIndex;
    _activeIndex = index;
    final first = oldIndex < index ? oldIndex : index;
    final last = oldIndex > index ? oldIndex : index;
    for (var i = first < 0 ? 0 : first; i <= last; i++) {
      _places[i].value = i == index
          ? _Place.current
          : i < index
          ? _Place.before
          : _Place.after;
    }
  }

  int _computeActiveIndex() => widget.lyrics.lineIndexAt(_position + _offset);

  void _refreshActiveLine() {
    final index = _computeActiveIndex();
    if (index == _activeIndex || !mounted) return;
    _setActiveIndex(index);
    _scheduleScrollToActive();
  }

  void _scheduleScrollToActive({bool animate = true}) {
    if (_pendingScrollAnimation case final pending?) {
      _pendingScrollAnimation = pending && animate;
      return;
    }
    _pendingScrollAnimation = animate;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final shouldAnimate = _pendingScrollAnimation == true;
      _pendingScrollAnimation = null;
      if (!mounted) return;
      if (DateTime.now().isBefore(_autoScrollResumesAt)) return;
      if (_activeIndex < 0 || _activeIndex >= _lineKeys.length) return;

      final lineContext = _lineKeys[_activeIndex].currentContext;
      if (lineContext == null) return;

      unawaited(
        Scrollable.ensureVisible(
          lineContext,
          alignment: 0.4,
          duration: !shouldAnimate || MediaQuery.disableAnimationsOf(context)
              ? Duration.zero
              : _scrollDuration,
          curve: Curves.easeInOutCubic,
        ),
      );
    });
  }

  void _changeOffset(Duration delta) {
    setState(() {
      _offset = delta == Duration.zero ? Duration.zero : _offset + delta;
      _setActiveIndex(_computeActiveIndex());
    });
    _updateProgress();
    _autoScrollResumesAt = DateTime.fromMillisecondsSinceEpoch(0);
    _scheduleScrollToActive();
  }

  void _seekToLine(LyricLine line) {
    final target = line.start - _offset;
    unawaited(
      audioHandler.seekWholeSong(target.isNegative ? Duration.zero : target),
    );
    _autoScrollResumesAt = DateTime.fromMillisecondsSinceEpoch(0);
  }

  String get _offsetLabel {
    if (_offset == Duration.zero) return '0.0s';
    final seconds = _offset.inMilliseconds / 1000;
    return '${seconds > 0 ? '+' : ''}${seconds.toStringAsFixed(1)}s';
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textColor = colorScheme.onSurface;
    final lines = _lines;

    return Column(
      children: [
        Expanded(
          child: Listener(
            onPointerSignal: (event) {
              if (event is PointerScrollEvent) {
                _autoScrollResumesAt = DateTime.now().add(_manualScrollPause);
              }
            },
            child: NotificationListener<ScrollStartNotification>(
              onNotification: (notification) {
                // Only a finger/mouse drag pauses auto-scroll, not our own
                // ensureVisible animation (which has no drag details).
                if (notification.dragDetails != null) {
                  _autoScrollResumesAt = DateTime.now().add(_manualScrollPause);
                }
                return false;
              },
              child: LayoutBuilder(
                builder: (context, constraints) {
                  // Resizing reflows the lines and changes the edge padding.
                  // A pixel offset alone no longer keeps the current verse in
                  // view, even when playback is paused and emits no new ticks.
                  if (_viewportSize != constraints.biggest) {
                    _viewportSize = constraints.biggest;
                    _scheduleScrollToActive(animate: false);
                  }
                  // Blank space above and below lets the first and last lines
                  // reach the vertical middle of the card.
                  final edgePadding = constraints.maxHeight * 0.4;
                  return SingleChildScrollView(
                    padding: EdgeInsets.fromLTRB(
                      20,
                      edgePadding,
                      20,
                      edgePadding,
                    ),
                    physics: const BouncingScrollPhysics(),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (var i = 0; i < lines.length; i++)
                          _LyricRow(
                            key: _lineKeys[i],
                            line: lines[i],
                            translation:
                                widget.translations != null &&
                                    i < widget.translations!.length
                                ? widget.translations![i]
                                : null,
                            place: _places[i],
                            progress: _progress,
                            color: textColor,
                            fontSize: constraints.maxWidth >= 500 ? 32 : 20,
                            onTap: () => _seekToLine(lines[i]),
                          ),
                        Padding(
                          padding: const EdgeInsets.only(top: 24),
                          child: Text(
                            '© ${widget.lyrics.source}',
                            style: TextStyle(
                              fontSize: 12,
                              color: textColor.withValues(alpha: 0.5),
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ),
        ),
        _buildOffsetControls(textColor),
      ],
    );
  }

  Widget _buildOffsetControls(Color color) {
    final dimmed = color.withValues(alpha: 0.6);
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          IconButton(
            iconSize: 18,
            visualDensity: VisualDensity.compact,
            color: dimmed,
            icon: const Icon(FluentIcons.subtract_24_regular),
            onPressed: () => _changeOffset(-_offsetStep),
          ),
          ClickDetector(
            onTap: () => _changeOffset(Duration.zero),
            child: Text(
              _offsetLabel,
              style: TextStyle(fontSize: 12, color: dimmed),
            ),
          ),
          IconButton(
            iconSize: 18,
            visualDensity: VisualDensity.compact,
            color: dimmed,
            icon: const Icon(FluentIcons.add_24_regular),
            onPressed: () => _changeOffset(_offsetStep),
          ),
          if (widget.trailingControl case final control?) ...[
            const SizedBox(width: 8),
            control,
          ],
        ],
      ),
    );
  }
}

/// Where a row stands in the song, against the line being sung.
enum _Place { before, current, after }

/// A lyric row that rebuilds when its own place changes.
class _LyricRow extends StatelessWidget {
  const _LyricRow({
    required super.key,
    required this.line,
    this.translation,
    required this.place,
    required this.progress,
    required this.color,
    required this.fontSize,
    required this.onTap,
  });

  final LyricLine line;
  final String? translation;
  final ValueListenable<_Place> place;
  final ValueListenable<double> progress;
  final Color color;
  final double fontSize;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<_Place>(
    valueListenable: place,
    builder: (context, place, _) => _buildRow(context, place),
  );

  Widget _buildRow(BuildContext context, _Place place) {
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final current = place == _Place.current;
    final spacious = fontSize >= 28;
    final style = TextStyle(
      fontSize: fontSize,
      height: spacious ? 1.35 : 1.4,
      fontWeight: spacious ? FontWeight.w700 : FontWeight.w800,
      color: color,
    );
    // -1 for the lines already sung, 1 for those to come, 0 for the current
    // one: it rises between its neighbours, so the gap above and below it
    // grows by the same amount.
    final lean = reduceMotion || current
        ? 0.0
        : place == _Place.before
        ? -1.0
        : 1.0;
    Widget fill(double fraction) => LyricLineFill(
      text: line.text.isEmpty ? '♪' : line.text,
      style: style,
      textAlign: spacious ? TextAlign.start : TextAlign.center,
      progress: fraction,
      emphasis: current ? 1 : 0,
      baseOpacity: current
          ? 0.38
          : place == _Place.before
          ? 0.28
          : 0.45,
      duration: reduceMotion ? Duration.zero : Motion.medium,
    );
    return ClickDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: TweenAnimationBuilder<double>(
        tween: Tween(end: lean),
        duration: reduceMotion
            ? Duration.zero
            : const Duration(milliseconds: 500),
        curve: Motion.curve,
        builder: (context, lean, child) => Transform.translate(
          offset: Offset(0, 3 * lean),
          child: Transform.scale(
            scaleX: 1,
            scaleY: 1 - 0.02 * lean.abs(),
            alignment: spacious ? Alignment.centerLeft : Alignment.bottomCenter,
            child: child,
          ),
        ),
        child: Padding(
          padding: EdgeInsets.symmetric(vertical: spacious ? 18 : 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ValueListenableBuilder<double>(
                valueListenable: current
                    ? progress
                    : place == _Place.before
                    ? const AlwaysStoppedAnimation<double>(1)
                    : const AlwaysStoppedAnimation<double>(0),
                builder: (_, fraction, _) => fill(fraction),
              ),
              if (translation case final translated? when translated.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    translated,
                    textAlign: spacious ? TextAlign.start : TextAlign.center,
                    style: TextStyle(
                      fontSize: (fontSize * 0.56).clamp(13.0, 20.0),
                      height: 1.35,
                      fontWeight: FontWeight.w500,
                      color: color.withValues(
                        alpha: current
                            ? 0.78
                            : place == _Place.before
                            ? 0.28
                            : 0.42,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
