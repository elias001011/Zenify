import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:just_audio/just_audio.dart';
import 'package:musify/services/listening_stats_service.dart';
import 'package:musify/services/settings_manager.dart';

void main() {
  late Directory dir;
  late DateTime now;
  late ListeningStatsService stats;
  Map<String, dynamic> song({String? queueEntryId}) => {
    'ytid': 'track',
    'title': 'Track',
    'duration': 300,
    if (queueEntryId != null) 'queueEntryId': queueEntryId,
  };

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('zenify_stats_stall');
    Hive.init(dir.path);
    await Hive.openBox('settings');
    await Hive.openBox('user');
    wrappedEnabled.value = true;
    now = DateTime(2026, 12, 27, 12);
    stats = ListeningStatsService(now: () => now);
  });
  tearDown(() async {
    await stats.flush();
    await Hive.close();
    await dir.delete(recursive: true);
  });

  int playCount() =>
      stats.monthStats('2026-12')?['songs']?['track']?['playCount'] as int? ??
      0;
  int seconds() => stats.monthStats('2026-12')?['totalSeconds'] as int? ?? 0;
  void advance(int seconds) => now = now.add(Duration(seconds: seconds));
  void state(bool playing, ProcessingState processing, Map currentSong) =>
      stats.handlePlayerStateForListeningStats(
        PlayerState(playing, processing),
        currentSong: currentSong,
      );

  /// Hears [heard] seconds, stalls, waits out the silent recovery, and
  /// hears [heard] more. A 300s song qualifies a play at 30s heard.
  void hearStallAndHearAgain(int heard) {
    final entry = song(queueEntryId: 'entry-1');
    stats.startListeningSession(entry);
    advance(heard);
    state(true, ProcessingState.buffering, entry);
    advance(600);
    expect(stats.continueListeningSessionAfterStallRecovery(entry), isTrue);
    state(true, ProcessingState.ready, entry);
    advance(heard);
    state(false, ProcessingState.ready, entry);
  }

  test('20s, a stall, and 20s more qualify the one play', () {
    hearStallAndHearAgain(20);
    expect(playCount(), 1);
    expect(seconds(), 40);
  });

  test('45s, a stall, and 45s more still count one play', () {
    hearStallAndHearAgain(45);
    expect(playCount(), 1);
    expect(seconds(), 90);
  });

  test('another entry of the same song does not continue the session', () {
    final first = song(queueEntryId: 'entry-1');
    stats.startListeningSession(first);
    advance(20);
    state(true, ProcessingState.buffering, first);

    expect(
      stats.continueListeningSessionAfterStallRecovery(
        song(queueEntryId: 'entry-2'),
      ),
      isFalse,
    );
    // A song played outside the queue has no entry to continue either.
    expect(stats.continueListeningSessionAfterStallRecovery(song()), isFalse);

    // The caller then finishes the old session and starts the new entry:
    // 20s there does not reach the threshold on its own.
    final second = song(queueEntryId: 'entry-2');
    stats
      ..finishListeningSession()
      ..startListeningSession(second);
    advance(20);
    state(false, ProcessingState.ready, second);
    expect(playCount(), 0);
  });

  test('a session with no queue entry is never continued', () {
    stats.startListeningSession(song());
    advance(20);
    state(true, ProcessingState.buffering, song());

    expect(
      stats.continueListeningSessionAfterStallRecovery(
        song(queueEntryId: 'entry-1'),
      ),
      isFalse,
    );
  });
}
