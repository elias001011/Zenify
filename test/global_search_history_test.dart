import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/localization/app_localizations.dart';
import 'package:musify/screens/search_page.dart';
import 'package:musify/services/library_search.dart';
import 'package:musify/services/moods/moods_service.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/services/router_service.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/widgets/custom_bar.dart';
import 'package:musify/widgets/floating_island.dart';
import 'package:musify/widgets/music_list_surface.dart';

import 'support/app_harness.dart';

void main() {
  useAppSettings(inMemory: true);
  setUp(() {
    offlineMode.value = false;
    moodsEnabled.value = true;
    searchHistoryNotifier.value = ['Night drive', 'Jazz piano'];
  });

  test('recent searches use the same accent matching as the library', () {
    expect(matchingRecentSearches(['João Gilberto', 'Jazz'], 'JOAO'), [
      'João Gilberto',
    ]);
  });

  testWidgets('the island shows the history itself and sends the search on', (
    tester,
  ) async {
    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (context, state) =>
              const IslandScaffold(title: 'Home', body: SizedBox()),
        ),
        GoRoute(
          path: NavigationManager.searchPath,
          builder: (context, state) => SearchPage(
            initialQuery: state.uri.queryParameters['q'],
            autofocus: state.uri.queryParameters['focus'] == '1',
          ),
        ),
      ],
    );
    NavigationManager.router = router;
    addTearDown(router.dispose);
    await tester.pumpWidget(
      MaterialApp.router(
        routerConfig: router,
        locale: const Locale('en'),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
      ),
    );

    await tester.tap(find.byTooltip('Search'));
    await tester.pumpAndSettle();
    // No page of its own: the history opens under the island's field.
    expect(find.byType(SearchPage), findsNothing);
    final field = find.byType(TextField);
    expect(field, findsOneWidget);
    expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
    expect(find.text('Night drive'), findsOneWidget);
    expect(find.text('Jazz piano'), findsOneWidget);

    await tester.enterText(field, 'jazz');
    await tester.pump();
    expect(find.text('Night drive'), findsNothing);
    expect(find.text('Jazz piano'), findsOneWidget);

    // Back closes the field and the history with it.
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    expect(find.text('Jazz piano'), findsNothing);

    // A recent search sends the search to its page.
    await tester.tap(find.byTooltip('Search'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Night drive'));
    await tester.pumpAndSettle();
    expect(find.byType(SearchPage), findsOneWidget);
    expect(find.widgetWithText(TextField, 'Night drive'), findsOneWidget);

    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    expect(find.byType(SearchPage), findsNothing);
    expect(find.text('Home'), findsOneWidget);
    expect(find.text('Night drive'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 16));
  });

  testWidgets('the island with a local filter keeps global history hidden', (
    tester,
  ) async {
    final changes = <String>[];
    globalSearchOnEnter.value = true;
    await tester.pumpWidget(
      localizedApp(
        IslandScaffold(
          title: 'Playlist',
          body: const SizedBox(),
          onFilter: changes.add,
        ),
      ),
    );
    await tester.tap(find.byTooltip('Search'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'piano');
    await tester.pump();
    expect(changes, ['piano']);
    expect(find.text('Jazz piano'), findsNothing);
  });

  test(
    'Moods and the localized playlist title both find the automatic playlist',
    () {
      userLikedPlaylists.value = [
        {
          'ytid': 'zenify:daily',
          'title': 'Old display name',
          'source': 'zenify',
        },
      ];
      final daily = moodsService.cachedPlaylists().first;
      final title = daily['title'] as String;
      for (final query in [title, 'Zenify', 'moods']) {
        final results = searchLibrary(query).playlists;
        expect(
          results
              .where((entry) => entry['ytid'] == daily['ytid'])
              .single['title'],
          title,
        );
      }
      expect(searchLibrary('moods', offlineOnly: true).playlists, isEmpty);
    },
  );

  testWidgets('turning off Moods removes automatic search suggestions only', (
    tester,
  ) async {
    final saved = userLikedPlaylists.value;
    addTearDown(() {
      userLikedPlaylists.value = saved;
      moodsEnabled.value = true;
    });
    userLikedPlaylists.value = [
      {
        'ytid': 'zenify:daily',
        'title': 'Zenify saved playlist',
        'source': 'zenify',
      },
    ];
    final automaticTitle =
        moodsService.cachedPlaylists().first['title'] as String;
    await tester.pumpWidget(
      localizedApp(const SearchPage(initialQuery: 'Zenify')),
    );
    await tester.pumpAndSettle();
    expect(find.text(automaticTitle), findsOneWidget);

    moodsEnabled.value = false;
    await tester.pumpAndSettle();
    expect(find.text(automaticTitle), findsNothing);
    expect(find.text('Zenify saved playlist'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 16));
  });

  testWidgets('an empty history shows nothing under the search field', (
    tester,
  ) async {
    searchHistoryNotifier.value = [];
    await tester.pumpWidget(localizedApp(const SearchPage()));
    await tester.pumpAndSettle();
    expect(find.byType(CustomBar), findsNothing);
    expect(find.byType(MusicListSurface), findsNothing);

    searchHistoryNotifier.value = ['Night drive'];
    await tester.pumpAndSettle();
    expect(find.text('Night drive'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 16));
  });
}
