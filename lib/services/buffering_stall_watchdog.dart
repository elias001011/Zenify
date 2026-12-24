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
 *     For more information about Musify, including how to contribute,
 *     please visit: https://github.com/gokadzev/Musify
 */

import 'dart:async';

typedef BufferingSnapshot = ({Duration position, Duration bufferedPosition});

/// Catches a source that died while buffering, or that failed: the player
/// still says it is playing, the position never moves, and nothing else fires.
///
/// Fed from the player-state listener the audio handler already has, so it
/// adds no listener of its own. While playing and stuck it arms one
/// one-shot timer; any other state cancels it. When the timer ends, a
/// position or buffered position that moved meanwhile means the network
/// is merely slow or the user seeked, so it arms one more window instead
/// of firing. Only a full window with no movement at all is a stall. Fifteen
/// seconds is far past a hiccup and past the rebuffer margins the player
/// itself waits for, yet short enough that a dead song does not sit silent for
/// long. A failed source has nothing to wait for: [failedWindow] only tells it
/// from a player that is starting up.
class BufferingStallWatchdog {
  BufferingStallWatchdog({
    required this._read,
    required this._onStall,
    this.window = const Duration(seconds: 15),
    this.failedWindow = const Duration(seconds: 3),
  });

  final BufferingSnapshot Function() _read;
  final void Function() _onStall;
  final Duration window;
  final Duration failedWindow;

  bool _failed = false;
  Timer? _timer;
  BufferingSnapshot? _snapshot;

  void observe({
    required bool playing,
    required bool buffering,
    bool failed = false,
  }) {
    final stuck = playing && (buffering || failed);
    if (!stuck || failed != _failed) {
      _timer?.cancel();
      _timer = null;
      _snapshot = null;
    }
    _failed = failed;
    if (!stuck || _timer != null) return;
    _snapshot = _read();
    _timer = Timer(failed ? failedWindow : window, _check);
  }

  void _check() {
    _timer = null;
    final before = _snapshot;
    _snapshot = null;
    if (before == null) return;
    final now = _read();
    if (now.position != before.position ||
        (!_failed && now.bufferedPosition != before.bufferedPosition)) {
      observe(playing: true, buffering: true, failed: _failed);
      return;
    }
    _onStall();
  }
}
