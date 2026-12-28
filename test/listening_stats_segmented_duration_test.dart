import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:musify/services/listening_stats_service.dart';
import 'package:musify/services/settings_manager.dart';

void main() {
  late Directory dir;
  late DateTime now;
  late ListeningStatsService stats;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('zenify_stats_segmented');
    Hive.init(dir.path);
    await Hive.openBox('settings');
    await Hive.openBox('user');
    wrappedEnabled.value = true;
    now = DateTime(2026, 10, 29, 12);
    stats = ListeningStatsService(now: () => now);
  });
  tearDown(() async {
    await stats.flush();
    await Hive.close();
    await dir.delete(recursive: true);
  });

  int playCount() =>
      stats.monthStats('2026-10')?['songs']?['track']?['playCount'] as int? ??
      0;
  void advance(int seconds) => now = now.add(Duration(seconds: seconds));

  test('a segmented source qualifies on the whole known track length, '
      'not on the first clip', () {
    // A four-minute song whose first SponsorBlock clip runs 20 seconds:
    // the player reports the clip, the song map knows the whole track.
    final song = {'ytid': 'track', 'title': 'Track', 'duration': 240};
    stats.startListeningSession(
      song,
      duration: const Duration(seconds: 20),
      segmented: true,
    );

    advance(11);
    stats.recordListeningSessionProgress(wasPlaying: true);
    expect(playCount(), 0);

    advance(19);
    stats.recordListeningSessionProgress(wasPlaying: true);
    expect(playCount(), 1);
  });

  test('a later clip report does not shrink a segmented session', () {
    // The listed length is the first clip's end, but the clips already
    // prove the song runs at least three minutes.
    final song = {'ytid': 'track', 'title': 'Track', 'duration': 20};
    stats
      ..startListeningSession(
        song,
        duration: const Duration(minutes: 3),
        segmented: true,
      )
      ..updateListeningSessionDuration('track', const Duration(seconds: 20));

    advance(11);
    stats.recordListeningSessionProgress(wasPlaying: true);
    expect(playCount(), 0);
  });

  test('an unsegmented short source still qualifies at half its length', () {
    final song = {'ytid': 'track', 'title': 'Track', 'duration': 240};
    stats.startListeningSession(song, duration: const Duration(seconds: 20));

    advance(11);
    stats.recordListeningSessionProgress(wasPlaying: true);
    expect(playCount(), 1);
  });
}
