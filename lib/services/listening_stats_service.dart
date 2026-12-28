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

import 'package:hive_ce/hive_ce.dart';
import 'package:just_audio/just_audio.dart';
import 'package:musify/main.dart' show logger;
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/local_files_service.dart';
import 'package:musify/services/local_sync/sync_security.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/utilities/listening_stats_utils.dart';
import 'package:musify/utilities/map_utils.dart';

final listeningStatsService = ListeningStatsService();

class ListeningStatsService {
  ListeningStatsService({DateTime Function()? now})
    : _now = now ?? DateTime.now;

  final DateTime Function() _now;
  static const storageKey = 'wrappedListeningStats';

  Map<String, dynamic>? _stats;
  // Stats are accumulated in memory and only written to Hive at meaningful
  // checkpoints (track change, pause, stop, app backgrounding) via [flush],
  // instead of on a periodic timer. This keeps device I/O off the hot path
  // during continuous playback.
  bool _dirty = false;

  /// Whether listening progress is still waiting to be written.
  bool get hasPendingChanges => _dirty;
  Duration _listeningTimeRemainder = Duration.zero;

  // Playback-session bookkeeping stays here so the audio handler can focus on
  // transport and lifecycle, not on stats-specific state transitions.
  Map<String, dynamic>? _sessionSong;
  String? _sessionSongId;
  // The queue entry the session belongs to, when it came from the queue:
  // the same song as another entry, or played on its own, is another
  // listen, however equal the ytid.
  String? _sessionQueueEntryId;
  Duration? _sessionDuration;
  // The source is cut into SponsorBlock clips: the player reports a clip's
  // length, so the session keeps the whole known track length instead and
  // a later clip report never shrinks it back.
  bool _sessionSegmented = false;
  Duration _sessionListened = Duration.zero;
  // Listening heard before the play qualifies, cut at month boundaries: it
  // is credited to the song only on qualifying, each part to its own month.
  final List<ListeningIntervalSegment> _sessionUncredited = [];
  DateTime? _sessionLastTick;
  bool _sessionQualified = false;
  bool _sessionLastAudioPlayerPlaying = false;

  bool get hasStats {
    final now = _now();
    final stats = _readStats(now);
    final history = stats['history'] as Map<String, dynamic>;
    return hasDisplayableListeningStats(_asMap(stats['currentMonth'])) ||
        history.values.any(
          (month) => hasDisplayableListeningStats(_asMap(month)),
        ) ||
        (isListeningStatsAnnualWindow(now) &&
            hasDisplayableAnnualListeningStats(stats, now));
  }

  bool get isAnnualRecapAvailable {
    final now = _now();
    if (!isListeningStatsAnnualWindow(now)) return false;

    return hasDisplayableAnnualListeningStats(_readStats(now), now);
  }

  int get year => listeningStatsAnnualYear(_now());

  int get yearTotalSeconds {
    final now = _now();
    return annualTotalSecondsFromStats(_readStats(now), now);
  }

  /// The months of the recap year, as used by the annual recap and Wrapped.
  Map<String, dynamic> get yearMonths {
    final now = _now();
    return annualListeningMonthsFromStats(_readStats(now), now);
  }

  List<String> get availableMonthKeys {
    final now = _now();
    return visibleListeningStatsMonthKeys(_readStats(now), now);
  }

  Map<String, dynamic>? monthStats(String monthKey) {
    final stats = _readStats();
    Map<String, dynamic>? month;
    if (monthKey == stats['currentMonthKey']?.toString()) {
      month = _asMap(stats['currentMonth']);
    } else {
      final history = stats['history'] as Map<String, dynamic>;
      month = _asMap(history[monthKey]);
    }

    return month;
  }

  List<Map<String, dynamic>> monthTopSongs(
    String monthKey, {
    int limit = wrappedMonthlyHistorySongsLimit,
  }) {
    final month = monthStats(monthKey);
    return sortedListeningSongs(_asMap(month?['songs']), limit: limit);
  }

  List<Map<String, dynamic>> yearTopSongs({
    int limit = wrappedAnnualSongsLimit,
  }) {
    final now = _now();
    final months = annualListeningMonthsFromStats(_readStats(now), now);
    return annualListeningSongsFromMonths(months, limit: limit);
  }

  /// Worked out from the month's songs on demand; nothing extra is stored.
  List<ListeningArtist> monthTopArtists(String monthKey) => topListeningArtists(
    monthTopSongs(monthKey, limit: wrappedCurrentMonthSongsLimit),
  );

  List<ListeningArtist> yearTopArtists() =>
      topListeningArtists(yearTopSongs(limit: wrappedCurrentMonthSongsLimit));

  void recordListeningTime(Duration listenedDuration, {DateTime? listenedAt}) {
    if (!wrappedEnabled.value) return;
    if (listenedDuration <= Duration.zero) return;

    _listeningTimeRemainder += listenedDuration;
    final wholeSeconds = _listeningTimeRemainder.inSeconds;
    if (wholeSeconds <= 0) return;
    _listeningTimeRemainder -= Duration(seconds: wholeSeconds);

    final now = listenedAt ?? _now();
    _stats = applyListeningTimeDelta(
      _readStats(now),
      listenedDuration: Duration(seconds: wholeSeconds),
      listenedAt: now,
    );
    _markDirty();
  }

  void recordListening(
    Map song,
    Duration listenedDuration, {
    bool incrementPlayCount = false,
    bool countTotalSeconds = true,
    DateTime? listenedAt,
  }) {
    if (!wrappedEnabled.value) return;

    final now = listenedAt ?? _now();
    _stats = applyListeningStatsDelta(
      _readStats(now),
      song: song,
      listenedDuration: listenedDuration,
      listenedAt: now,
      incrementPlayCount: incrementPlayCount,
      countTotalSeconds: countTotalSeconds,
    );
    if (incrementPlayCount || listenedDuration > Duration.zero) {
      _markDirty();
    }
  }

  void updateListeningSessionDuration(
    String? currentSongYtid,
    Duration duration,
  ) {
    if (_sessionSongId != currentSongYtid) return;
    // A segmented session only ever learns a longer whole length as later
    // clips prove more of the song; a clip's own length must not shrink it
    // back and qualify the play on the clip instead of the track.
    if (_sessionSegmented &&
        _sessionDuration != null &&
        duration < _sessionDuration!) {
      return;
    }
    _sessionDuration = duration;
  }

  void startListeningSession(
    Map song, {
    Duration? duration,
    DateTime? startedAt,
    bool isPlaying = true,
    bool segmented = false,
  }) {
    if (!wrappedEnabled.value) return;

    final ytid = song['ytid']?.toString();
    if (ytid == null || ytid.isEmpty || isLocalSongId(ytid)) return;

    _sessionSong = cloneMap(song);
    _sessionSongId = ytid;
    final queueEntryId = song['queueEntryId']?.toString();
    _sessionQueueEntryId = queueEntryId == null || queueEntryId.isEmpty
        ? null
        : queueEntryId;
    final knownDuration = _durationFromSong(song);
    // Segmented, [duration] is what the clips prove of the whole song and
    // the song map may know the whole length: the longer of the two is the
    // track the play qualifies against, never the current clip alone.
    _sessionDuration = segmented
        ? _longerDuration(knownDuration, duration)
        : duration ?? knownDuration;
    _sessionSegmented = segmented;
    _sessionListened = Duration.zero;
    _sessionUncredited.clear();
    _sessionQualified = false;
    _sessionLastTick = startedAt ?? _now();
    _sessionLastAudioPlayerPlaying = isPlaying;
  }

  void resumeListeningSession({Map? currentSong}) {
    if (!wrappedEnabled.value) return;

    final song = currentSong;
    if (song == null) {
      // What plays is not the queue's song (one played outside the queue):
      // its open session goes on, without the time it was paused.
      if (_sessionSong != null) {
        _sessionLastTick = _now();
        _sessionLastAudioPlayerPlaying = true;
      }
      return;
    }

    final ytid = song['ytid']?.toString();
    if (ytid == null || ytid.isEmpty || isLocalSongId(ytid)) return;

    if (_sessionSongId != ytid) {
      finishListeningSession(countCurrentTick: true);
      startListeningSession(song);
      return;
    }

    _sessionLastTick = _now();
    _sessionLastAudioPlayerPlaying = true;
  }

  /// Keeps the open session across the automatic reload of a stalled
  /// queue entry: it is the same listen resuming at the same spot, so the
  /// time already heard and a play already counted carry over instead of
  /// the reload splitting one listen into two. Returns false when the
  /// open session is not that entry (another entry of the same song, a
  /// song played outside the queue, or no session at all), leaving the
  /// caller to finish it and start a new one as usual.
  bool continueListeningSessionAfterStallRecovery(Map song) {
    if (!wrappedEnabled.value) return false;

    final queueEntryId = song['queueEntryId']?.toString();
    if (queueEntryId == null ||
        queueEntryId.isEmpty ||
        queueEntryId != _sessionQueueEntryId ||
        _sessionSongId != song['ytid']?.toString()) {
      return false;
    }

    // Close the current tick without closing the session: the silent
    // stall and reload between the two stretches never count, and the
    // next ready-and-playing state resumes the tick from there.
    pauseListeningSession();
    _sessionLastTick = _now();
    return true;
  }

  void recordListeningSessionProgress({bool? wasPlaying}) {
    final song = _sessionSong;
    if (song == null) return;

    final now = _now();
    final lastTick = _sessionLastTick;
    _sessionLastTick = now;
    if (lastTick == null) return;

    final shouldCount = _sessionLastAudioPlayerPlaying && (wasPlaying ?? true);
    if (!shouldCount) return;

    final listenedDuration = now.difference(lastTick);
    if (listenedDuration <= Duration.zero) return;

    if (!wrappedEnabled.value) {
      return;
    }

    // The interval may cross a month (or year) turn: each part counts in
    // the month it was heard in, for the total and for the song alike.
    final segments = splitListeningInterval(lastTick, now);
    for (final segment in segments) {
      recordListeningTime(
        segment.end.difference(segment.start),
        listenedAt: _segmentCreditTime(segment),
      );
    }

    final listenedBefore = _sessionListened;
    _sessionListened += listenedDuration;

    if (!_sessionQualified) {
      for (final segment in segments) {
        // Back-to-back ticks merge, so the list stays one entry per
        // stretch of playing instead of one per checkpoint.
        if (_sessionUncredited.isNotEmpty &&
            _sessionUncredited.last.end == segment.start &&
            _sessionUncredited.last.start.month == segment.start.month &&
            _sessionUncredited.last.start.year == segment.start.year) {
          final last = _sessionUncredited.removeLast();
          _sessionUncredited.add((start: last.start, end: segment.end));
        } else {
          _sessionUncredited.add(segment);
        }
      }
      final threshold = qualifiedPlaybackThreshold(_sessionDuration);
      if (_sessionListened < threshold) return;

      _sessionQualified = true;
      // The play counts once, in the month the threshold was reached
      // inside this interval; the seconds keep their own months.
      var qualifiedAt = lastTick.add(threshold - listenedBefore);
      // A duration update can lower the threshold below what was already
      // heard; the play then counts where this interval began.
      if (qualifiedAt.isBefore(lastTick)) qualifiedAt = lastTick;
      for (final segment in _sessionUncredited) {
        recordListening(
          song,
          segment.end.difference(segment.start),
          listenedAt: _segmentCreditTime(segment),
          incrementPlayCount: _segmentContains(segment, qualifiedAt),
          countTotalSeconds: false,
        );
      }
      _sessionUncredited.clear();
      return;
    }

    for (final segment in segments) {
      recordListening(
        song,
        segment.end.difference(segment.start),
        listenedAt: _segmentCreditTime(segment),
        countTotalSeconds: false,
      );
    }
  }

  /// A moment inside [segment]'s month to credit it at: its end, unless
  /// that is the first instant of the next month.
  DateTime _segmentCreditTime(ListeningIntervalSegment segment) =>
      segment.end.month == segment.start.month &&
          segment.end.year == segment.start.year
      ? segment.end
      : segment.end.subtract(const Duration(microseconds: 1));

  bool _segmentContains(ListeningIntervalSegment segment, DateTime moment) =>
      (!moment.isBefore(segment.start) && moment.isBefore(segment.end)) ||
      // Reaching the threshold exactly as the interval ends still counts
      // in that last segment's month.
      (moment == segment.end && segment.end == _sessionLastTick);

  Duration? _longerDuration(Duration? a, Duration? b) {
    if (a == null) return b;
    if (b == null) return a;
    return a > b ? a : b;
  }

  void handlePlayerStateForListeningStats(
    PlayerState state, {
    Map? currentSong,
  }) {
    // `playing` is the intent to play; it also stays true during buffering
    // and after completion. Count only a ready output, not these silent gaps.
    final playing =
        state.playing && state.processingState == ProcessingState.ready;
    if (playing == _sessionLastAudioPlayerPlaying) return;

    if (playing) {
      resumeListeningSession(currentSong: currentSong);
    } else {
      recordListeningSessionProgress(
        wasPlaying: _sessionLastAudioPlayerPlaying,
      );
    }

    _sessionLastAudioPlayerPlaying = playing;
  }

  /// Pauses the active listening session, recording elapsed playback time up to
  /// now and marking the session paused so idle time is never counted on sync.
  void pauseListeningSession() {
    if (_sessionLastAudioPlayerPlaying) {
      recordListeningSessionProgress(wasPlaying: true);
    }
    _sessionLastAudioPlayerPlaying = false;
  }

  void finishListeningSession({
    bool countCurrentTick = false,
    bool flushStats = true,
    bool? wasPlaying,
  }) {
    if (_sessionSong == null) return;

    if (countCurrentTick) {
      recordListeningSessionProgress(wasPlaying: wasPlaying);
    }

    _sessionSong = null;
    _sessionSongId = null;
    _sessionQueueEntryId = null;
    _sessionDuration = null;
    _sessionSegmented = false;
    _sessionListened = Duration.zero;
    _sessionUncredited.clear();
    _sessionLastTick = null;
    _sessionQualified = false;
    _sessionLastAudioPlayerPlaying = false;
    if (flushStats) {
      unawaited(
        flush().catchError((error, stackTrace) {
          logger.log(
            'Error flushing listening stats',
            error: error,
            stackTrace: stackTrace,
          );
        }),
      );
    }
  }

  void startListeningSessionIfNeeded({
    Map? currentSong,
    bool isPlaying = false,
  }) {
    if (!wrappedEnabled.value || _sessionSong != null || !isPlaying) {
      return;
    }

    final song = currentSong;
    if (song != null) {
      startListeningSession(song);
    }
  }

  Duration? _durationFromSong(Map song) {
    final duration = song['duration'];
    if (duration is Duration) return duration;
    if (duration is int) return Duration(seconds: duration);
    if (duration is num) return Duration(seconds: duration.toInt());

    final text = duration?.toString();
    if (text == null || text.isEmpty) return null;

    final numericSeconds = int.tryParse(text);
    if (numericSeconds != null) return Duration(seconds: numericSeconds);

    final parts = text.split(':').map(int.tryParse).toList();
    if (parts.any((part) => part == null)) return null;
    if (parts.length == 2) {
      return Duration(minutes: parts[0]!, seconds: parts[1]!);
    }
    if (parts.length == 3) {
      return Duration(hours: parts[0]!, minutes: parts[1]!, seconds: parts[2]!);
    }

    return null;
  }

  void reload() {
    _dirty = false;
    _listeningTimeRemainder = Duration.zero;
    _stats = null;
  }

  Future<void> clearStats() async {
    _dirty = false;
    _listeningTimeRemainder = Duration.zero;
    final now = _now();
    final cleared = createEmptyListeningStats(
      now.year,
      currentMonthKey: listeningStatsMonthKey(now),
    );
    cleared['syncResetId'] = SyncSecurity.randomToken(16);
    _stats = cleared;
    await deleteData('user', storageKey);
    if (Hive.isBoxOpen('userNoBackup')) {
      await deleteData('userNoBackup', _extraKey);
    }
    // Persist the cleared map last so an in-flight checkpoint flush can't
    // resurrect the deleted stats (skipped if a new recording replaced _stats).
    if (identical(_stats, cleared)) {
      await addOrUpdateData('user', storageKey, cleared);
    }
  }

  Future<void> prepareForSync() async {
    final raw = Hive.box('user').get(storageKey);
    if (raw is Map &&
        raw['schemaVersion'] != wrappedListeningStatsSchemaVersion) {
      _readStats();
    }
    recordListeningSessionProgress();
    await flush();
  }

  /// Writes pending stats to disk if anything changed since the last write.
  /// Called at playback checkpoints and when the app is backgrounded/closed.
  Future<void> flush() async {
    await _persist();
  }

  Map<String, dynamic> _readStats([DateTime? now]) {
    var currentDate = now ?? _now();
    final cached = _stats;
    if (cached != null) {
      // Crediting an earlier month after the turn reads as of the current
      // month, never backwards into dropping it.
      currentDate = statsDateNotBeforeCurrentMonth(cached, currentDate);
      final previousMonthKey = cached['currentMonthKey']?.toString();
      _stats = normalizeListeningStats(cached, currentDate);
      if (previousMonthKey != _stats!['currentMonthKey']?.toString()) {
        _markDirty();
      }
      return _stats!;
    }

    final raw = Hive.box('user').get(storageKey);
    if (raw is Map) {
      currentDate = statsDateNotBeforeCurrentMonth(
        Map<String, dynamic>.from(raw),
        currentDate,
      );
    }
    _stats = _withStoredExtra(normalizeListeningStats(raw, currentDate));
    if (_shouldPersistNormalizedStats(raw, _stats!)) {
      _markDirty();
    }
    return _stats!;
  }

  /// The songs of this month beyond what is backed up and synced: kept on
  /// this device alone, so a month longer than that counts every song.
  static const _extraKey = 'wrappedMonthExtra';

  Map<String, dynamic> _withStoredExtra(Map<String, dynamic> stats) {
    if (!Hive.isBoxOpen('userNoBackup')) return stats;
    final stored = Hive.box('userNoBackup').get(_extraKey);
    final songs = stored is Map ? _asMap(stored['songs']) : null;
    if (songs == null || stored['month'] != stats['currentMonthKey']) {
      return stats;
    }
    // Saved beside another month (a restored backup, a synced device): the
    // extra is not that month's.
    final savedTotal = stored['totalSeconds'];
    if (savedTotal != null &&
        savedTotal != monthTotalSeconds(_asMap(stats['currentMonth']))) {
      return stats;
    }
    // The extra only exists beside a full month. A shorter one was cleared on
    // another device, and the leftovers must not come back.
    if (_songCount(stats['currentMonth']) < wrappedCurrentMonthSongsLimit) {
      return stats;
    }
    return withExtraSongs(stats, songs);
  }

  Future<void> _saveExtra(
    Map<String, dynamic> stats,
    Map<String, dynamic> extra,
  ) async {
    final stored = Hive.isBoxOpen('userNoBackup')
        ? Hive.box('userNoBackup').get(_extraKey)
        : null;
    if (extra.isEmpty) {
      if (stored != null) await deleteData('userNoBackup', _extraKey);
      return;
    }
    await addOrUpdateData('userNoBackup', _extraKey, {
      'month': stats['currentMonthKey'],
      'totalSeconds': monthTotalSeconds(_asMap(stats['currentMonth'])),
      'songs': extra,
    });
  }

  void _markDirty() {
    _dirty = true;
  }

  Future<void> _persist() async {
    final stats = _stats;
    if (stats == null || !_dirty) return;
    try {
      final (stats: stored, :extra) = splitCurrentMonthSongs(stats);
      await addOrUpdateData('user', storageKey, stored);
      await _saveExtra(stats, extra);
      // Clear the dirty flag only if no newer recording replaced _stats while
      // this write was in flight, otherwise those changes would be lost.
      if (identical(_stats, stats)) {
        _dirty = false;
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error persisting listening stats',
        error: e,
        stackTrace: stackTrace,
      );
      rethrow;
    }
  }

  Map<String, dynamic>? _asMap(dynamic value) {
    if (value is! Map) return null;
    return Map<String, dynamic>.from(value);
  }

  bool _shouldPersistNormalizedStats(
    dynamic raw,
    Map<String, dynamic> normalized,
  ) {
    if (raw is! Map) return false;

    if (raw['schemaVersion'] != wrappedListeningStatsSchemaVersion) {
      return true;
    }

    if (raw.containsKey('months') ||
        raw.containsKey('yearSongs') ||
        raw.containsKey('yearTotalSeconds')) {
      return true;
    }

    if (raw['currentMonthKey']?.toString() !=
        normalized['currentMonthKey']?.toString()) {
      return true;
    }

    if (_hasUnqualifiedSongs(raw['currentMonth'])) {
      return true;
    }

    if (_songCount(raw['currentMonth']) > wrappedCurrentMonthSongsLimit) {
      return true;
    }

    final rawHistory = _asMap(raw['history']) ?? const <String, dynamic>{};
    final normalizedHistory =
        _asMap(normalized['history']) ?? const <String, dynamic>{};

    if (!_sameKeys(rawHistory, normalizedHistory)) return true;

    if (rawHistory.values.any(_hasUnqualifiedSongs)) return true;

    return rawHistory.values.any(
      (month) => _songCount(month) > wrappedMonthlyHistorySongsLimit,
    );
  }

  bool _sameKeys(Map<String, dynamic> a, Map<String, dynamic> b) {
    if (a.length != b.length) return false;

    for (final key in a.keys) {
      if (!b.containsKey(key)) return false;
    }

    return true;
  }

  int _songCount(dynamic month) {
    final monthMap = _asMap(month);
    final songs = _asMap(monthMap?['songs']);
    return songs?.length ?? 0;
  }

  bool _hasUnqualifiedSongs(dynamic month) {
    final monthMap = _asMap(month);
    final songs = _asMap(monthMap?['songs']);
    if (songs == null) return false;

    return songs.values.any((value) {
      final song = _asMap(value);
      if (song == null) return false;
      final playCount = song['playCount'] is int
          ? song['playCount'] as int
          : int.tryParse(song['playCount']?.toString() ?? '') ?? 0;
      final seconds = song['seconds'] is int
          ? song['seconds'] as int
          : int.tryParse(song['seconds']?.toString() ?? '') ?? 0;
      return playCount <= 0 && seconds <= 0;
    });
  }
}
