import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:musify/services/listening_stats_service.dart';
import 'package:musify/services/settings_manager.dart';

void main() {
  late Directory dir;
  late DateTime now;
  late ListeningStatsService stats;
  final song = {'ytid': 'track', 'title': 'Track', 'duration': 7200};

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('zenify_stats_boundary');
    Hive.init(dir.path);
    await Hive.openBox('settings');
    await Hive.openBox('user');
    wrappedEnabled.value = true;
    now = DateTime(2026, 12, 31, 23);
    stats = ListeningStatsService(now: () => now);
  });
  tearDown(() async {
    await stats.flush();
    await Hive.close();
    await dir.delete(recursive: true);
  });

  int totalSeconds(String month) =>
      stats.monthStats(month)?['totalSeconds'] as int? ?? 0;
  int songSeconds(String month) =>
      stats.monthStats(month)?['songs']?['track']?['seconds'] as int? ?? 0;
  int playCount(String month) =>
      stats.monthStats(month)?['songs']?['track']?['playCount'] as int? ?? 0;
  void advance(Duration duration) => now = now.add(duration);

  test('an interval across the year turn splits its minutes between months '
      'and counts the play once, where it qualified', () {
    stats.startListeningSession(song);
    advance(const Duration(hours: 2));
    stats.recordListeningSessionProgress(wasPlaying: true);

    expect(totalSeconds('2026-12'), 3600);
    expect(totalSeconds('2027-01'), 3600);
    expect(songSeconds('2026-12'), 3600);
    expect(songSeconds('2027-01'), 3600);
    expect(playCount('2026-12'), 1);
    expect(playCount('2027-01'), 0);
  });

  test('an already qualified session splits the crossing interval', () {
    now = DateTime(2026, 12, 31, 23, 50);
    stats.startListeningSession(song);
    advance(const Duration(minutes: 1));
    stats.recordListeningSessionProgress(wasPlaying: true);
    expect(playCount('2026-12'), 1);

    advance(const Duration(minutes: 39));
    stats.recordListeningSessionProgress(wasPlaying: true);

    expect(totalSeconds('2026-12'), 600);
    expect(totalSeconds('2027-01'), 1800);
    expect(songSeconds('2026-12'), 600);
    expect(songSeconds('2027-01'), 1800);
    expect(playCount('2026-12'), 1);
    expect(playCount('2027-01'), 0);
  });

  test('listening heard before qualifying keeps its month when the play '
      'qualifies after the turn', () {
    final short = {'ytid': 'track', 'title': 'Track', 'duration': 240};
    now = DateTime(2026, 12, 31, 23, 59, 50);
    stats.startListeningSession(short);
    advance(const Duration(seconds: 20));
    stats.recordListeningSessionProgress(wasPlaying: true);

    expect(totalSeconds('2026-12'), 10);
    expect(totalSeconds('2027-01'), 10);
    expect(playCount('2026-12'), 0);
    expect(playCount('2027-01'), 0);

    advance(const Duration(seconds: 20));
    stats.recordListeningSessionProgress(wasPlaying: true);

    expect(songSeconds('2026-12'), 10);
    expect(songSeconds('2027-01'), 30);
    expect(playCount('2026-12'), 0);
    expect(playCount('2027-01'), 1);
  });

  test('qualifying exactly at the turn counts the play in the new month', () {
    final short = {'ytid': 'track', 'title': 'Track', 'duration': 240};
    now = DateTime(2026, 12, 31, 23, 59, 30);
    stats.startListeningSession(short);
    advance(const Duration(seconds: 60));
    stats.recordListeningSessionProgress(wasPlaying: true);

    expect(songSeconds('2026-12'), 30);
    expect(songSeconds('2027-01'), 30);
    expect(playCount('2026-12'), 0);
    expect(playCount('2027-01'), 1);
  });

  test('an interval spanning whole months splits at every boundary', () {
    now = DateTime(2026, 11, 30, 23);
    stats.startListeningSession(song);
    advance(const Duration(days: 31, hours: 2));
    stats.recordListeningSessionProgress(wasPlaying: true);

    expect(totalSeconds('2026-11'), 3600);
    expect(totalSeconds('2026-12'), 31 * 24 * 3600);
    expect(totalSeconds('2027-01'), 3600);
    expect(songSeconds('2026-11'), 3600);
    expect(songSeconds('2026-12'), 31 * 24 * 3600);
    expect(songSeconds('2027-01'), 3600);
    expect(playCount('2026-11'), 1);
    expect(playCount('2026-12'), 0);
    expect(playCount('2027-01'), 0);
  });

  test('crediting an earlier month after the turn does not lose the '
      'current month', () {
    now = DateTime(2027, 1, 1, 1);
    stats
      ..recordListeningTime(const Duration(minutes: 1))
      ..recordListeningTime(
        const Duration(minutes: 1),
        listenedAt: DateTime(2026, 12, 31, 23, 30),
      );

    expect(totalSeconds('2027-01'), 60);
    expect(totalSeconds('2026-12'), 60);
  });
}
