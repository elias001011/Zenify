import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/screens/time_machine_page.dart';
import 'package:musify/services/listening_stats_service.dart';
import 'package:musify/services/settings_manager.dart';

import 'support/app_harness.dart';

void main() {
  useAppSettings(inMemory: true);

  setUp(() async {
    wrappedEnabled.value = true;
    offlineMode.value = true;
    await Hive.box('user').clear();
  });

  tearDown(() => offlineMode.value = false);

  ListeningStatsService buildStats(DateTime now) =>
      ListeningStatsService(now: () => now)
        ..recordListening(
          {'ytid': 'song_nov', 'title': 'Starlight', 'artist': 'Muse'},
          const Duration(minutes: 15),
          incrementPlayCount: true,
          listenedAt: DateTime(2026, 11, 10),
        )
        ..recordListening(
          {'ytid': 'song_dec', 'title': 'Creep', 'artist': 'Radiohead'},
          const Duration(minutes: 10),
          incrementPlayCount: true,
          listenedAt: DateTime(2026, 12, 2),
        );

  testWidgets('shows the annual top artists card first in December', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(420, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final now = DateTime(2026, 12, 2);
    final stats = buildStats(now);

    await tester.pumpWidget(
      localizedApp(TopArtistsPage(stats: stats, now: now)),
    );
    await tester.pump();

    final annual = find.byKey(const ValueKey('annual-top-artists'));
    final december = find.byKey(const ValueKey('month-top-artists-2026-12'));
    expect(annual, findsOneWidget);
    expect(december, findsOneWidget);
    expect(
      tester.getTopLeft(annual).dy,
      lessThan(tester.getTopLeft(december).dy),
    );
    expect(find.text('Annual recap 2026'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('places the annual top artists card after January in January', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(420, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final now = DateTime(2027, 1, 10);
    final stats = buildStats(now)
      ..recordListening(
        {'ytid': 'song_jan', 'title': 'Instant Crush', 'artist': 'Daft Punk'},
        const Duration(minutes: 8),
        incrementPlayCount: true,
        listenedAt: now,
      );

    await tester.pumpWidget(
      localizedApp(TopArtistsPage(stats: stats, now: now)),
    );
    await tester.pump();

    final january = find.byKey(const ValueKey('month-top-artists-2027-01'));
    final annual = find.byKey(const ValueKey('annual-top-artists'));
    expect(january, findsOneWidget);
    expect(annual, findsOneWidget);
    expect(
      tester.getTopLeft(january).dy,
      lessThan(tester.getTopLeft(annual).dy),
    );
    expect(find.text('Annual recap 2026'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('omits the annual card outside the annual recap window', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(420, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final now = DateTime(2026, 7, 15);
    final stats = ListeningStatsService(now: () => now)
      ..recordListening(
        {'ytid': 'song_jul', 'title': 'Starlight', 'artist': 'Muse'},
        const Duration(minutes: 12),
        incrementPlayCount: true,
        listenedAt: now,
      );

    await tester.pumpWidget(
      localizedApp(TopArtistsPage(stats: stats, now: now)),
    );
    await tester.pump();

    expect(find.byKey(const ValueKey('annual-top-artists')), findsNothing);
    expect(
      find.byKey(const ValueKey('month-top-artists-2026-07')),
      findsOneWidget,
    );

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
