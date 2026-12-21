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

class PositionData {
  PositionData(
    this.position,
    this.bufferedPosition,
    this.duration, {
    Duration? wholeSongPosition,
    Duration? wholeSongDuration,
  }) : wholeSongPosition = wholeSongPosition ?? position,
       wholeSongDuration = wholeSongDuration ?? duration;

  /// Where the bar shows the song: inside the current SponsorBlock clip
  /// when one is playing, so [position] and [duration] share that scale.
  final Duration position;
  final Duration bufferedPosition;
  final Duration duration;

  /// The same moment in the whole song, the scale synced lyrics and the
  /// system controls use. Without clips the two scales are one.
  final Duration wholeSongPosition;
  final Duration wholeSongDuration;
}
