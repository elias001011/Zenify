import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/localization/app_localizations.dart';
import 'package:musify/screens/wrapped_page.dart';
import 'package:musify/services/listening_stats_service.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/theme/app_themes.dart';
import 'package:musify/widgets/listening_recap_card.dart';
import 'package:musify/widgets/music_list_surface.dart';

import 'support/app_harness.dart';

void main() {
  useAppSettings(inMemory: true);

  setUp(() async {
    final now = DateTime.now();
    await Hive.box('user').put('wrappedListeningStats', {
      'schemaVersion': 2,
      'year': now.year,
      'currentMonthKey': '${now.year}-${now.month.toString().padLeft(2, '0')}',
      'currentMonth': {
        'totalSeconds': 180,
        'songs': {
          'song': {
            'ytid': 'song',
            'title': 'Song',
            'artist': 'Artist',
            'seconds': 180,
            'playCount': 1,
          },
        },
      },
      'history': <String, dynamic>{},
    });
    listeningStatsService.reload();
    dynamicBackground.value = true;
    floatingEffect.value = FloatingEffect.translucent;
  });

  tearDown(() {
    dynamicBackground.value = false;
    floatingEffect.value = FloatingEffect.solid;
  });

  for (final size in [const Size(390, 844), const Size(1280, 800)]) {
    testWidgets(
      'recap cards and actions share one inset at ${size.width.toInt()} wide',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('en'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            theme: getAppTheme(
              ColorScheme.fromSeed(
                seedColor: const Color(0xFF7FC4E8),
                brightness: Brightness.dark,
              ),
            ),
            home: Scaffold(
              body: MusicSurfaceTheme(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: Column(
                    children: [
                      ListeningRecapCards(
                        periodLabel: 'December 2026',
                        minutes: 3,
                        songs: const [],
                        onSongTap: (_) {},
                      ),
                      RecapSeeAllButton(onPressed: () {}),
                      const WrappedButton(),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        final card = tester.getRect(find.byType(MusicListSurface).first);
        final seeAll = tester.getRect(find.byType(FilledButton).first);
        expect(seeAll.left, card.left);
        expect(seeAll.right, card.right);

        // The Wrapped button only exists in its season; when it does, it
        // lines up with See all instead of sitting 4px further in.
        if (find.byType(WrappedButton).evaluate().isNotEmpty &&
            find.byType(FilledButton).evaluate().length > 1) {
          final wrapped = tester.getRect(find.byType(FilledButton).last);
          expect(wrapped.left, seeAll.left);
          expect(wrapped.right, seeAll.right);
        }
      },
    );
  }
}
