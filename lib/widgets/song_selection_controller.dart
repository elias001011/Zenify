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

import 'package:flutter/foundation.dart';

/// Holds the songs ticked in a list while it is in selection mode.
///
/// Selection mode is local to one screen: a long press enters it, leaving it
/// drops everything that was ticked.
///
/// Ticks are kept in the order they were made, not in the order the list
/// reads. Ticking 3, then 2, 6 and 1 and asking for "add to queue" queues
/// 3, 2, 6, 1: the batch actions replay [selectedSongs] as it stands.
///
/// By default a tick names a song, matched on its id: the liked, offline
/// and recently played lists hold a song once and their actions work by
/// id. With [byOccurrence], for a playlist list that can hold the same
/// song twice as two maps, a tick names the very map in the row ticked,
/// as the batch remove and move already tell the copies apart: ticking
/// one copy does not tick the other, and both can be ticked.
class SongSelectionController extends ChangeNotifier {
  SongSelectionController({this.byOccurrence = false});

  final bool byOccurrence;

  final List<Map> _selectedSongs = [];

  /// The ticked songs' keys, so asking whether a row is ticked costs nothing
  /// on long lists.
  final Set<Object> _selectedKeys = {};
  bool _isActive = false;

  /// Whether the list is showing checkboxes instead of playing on tap.
  bool get isActive => _isActive;

  int get selectedCount => _selectedSongs.length;

  bool get hasSelection => _selectedSongs.isNotEmpty;

  /// The ticked songs, first ticked first.
  List<Map> get selectedSongs => List<Map>.unmodifiable(_selectedSongs);

  bool isSelected(Map song) => _selectedKeys.contains(_keyOf(song));

  /// Enters selection mode on [song], the one that was long pressed.
  void start(Map song) {
    if (_isActive) {
      toggle(song);
      return;
    }
    _isActive = true;
    _selectedSongs
      ..clear()
      ..add(song);
    _selectedKeys
      ..clear()
      ..add(_keyOf(song));
    notifyListeners();
  }

  /// Ticks [song], or unticks it when it was already ticked.
  void toggle(Map song) {
    final key = _keyOf(song);
    if (_selectedKeys.add(key)) {
      _selectedSongs.add(song);
    } else {
      _selectedKeys.remove(key);
      _selectedSongs.removeWhere((selected) => _keyOf(selected) == key);
    }
    notifyListeners();
  }

  /// Ticks every song of [songs] that is not ticked yet, in list order.
  void selectAll(Iterable<Map> songs) {
    var changed = false;
    for (final song in songs) {
      if (_selectedKeys.add(_keyOf(song))) {
        _selectedSongs.add(song);
        changed = true;
      }
    }
    if (changed) notifyListeners();
  }

  /// Drops the ticks whose occurrence is no longer in [songs], for when
  /// the list was reloaded holding fresh maps: those ticks would show
  /// nowhere while still counting, and ticking the song again would
  /// select it twice. Selection mode itself stays on.
  void retainOccurrencesIn(Iterable<Map> songs) {
    if (!byOccurrence || _selectedSongs.isEmpty) return;
    final present = songs.toSet();
    final before = _selectedSongs.length;
    _selectedSongs.removeWhere((song) => !present.contains(song));
    if (_selectedSongs.length == before) return;
    _selectedKeys
      ..clear()
      ..addAll(_selectedSongs.map(_keyOf));
    notifyListeners();
  }

  /// Leaves selection mode and forgets what was ticked.
  void exit() {
    if (!_isActive && _selectedSongs.isEmpty) return;
    _isActive = false;
    _selectedSongs.clear();
    _selectedKeys.clear();
    notifyListeners();
  }

  /// Songs travel as copies between the lists and the queue, so by
  /// default they are matched on their id rather than on the map itself.
  /// By occurrence the map itself is the key: maps compare by identity,
  /// so two copies of a song are two keys. A song with no id has only
  /// its map to be told apart by either way.
  Object _keyOf(Map song) {
    if (byOccurrence) return song;
    final ytid = song['ytid']?.toString() ?? '';
    return ytid.isNotEmpty ? ytid : song;
  }
}
