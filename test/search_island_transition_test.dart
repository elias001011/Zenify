import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/localization/app_localizations.dart';
import 'package:musify/screens/search_page.dart';
import 'package:musify/services/router_service.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/widgets/floating_island.dart';
import 'package:musify/widgets/floating_surface.dart';

import 'support/app_harness.dart';

/// The search page is born from the island: tapping the search button
/// grows the island into the page, Back shrinks it back.
void main() {
  useAppSettings(inMemory: true);

  testWidgets('the search button grows the island into the search page', (
    tester,
  ) async {
    offlineMode.value = false;
    searchHistoryNotifier.value = ['Blue hour'];
    final router = GoRouter(
      initialLocation: '/home',
      routes: [
        StatefulShellRoute.indexedStack(
          pageBuilder: (context, state, shell) =>
              NavigationManager.getPage(child: shell, state: state),
          branches: [
            StatefulShellBranch(
              routes: [
                GoRoute(
                  path: '/home',
                  pageBuilder: (context, state) => NavigationManager.getPage(
                    state: state,
                    child: const IslandScaffold(
                      title: 'Home',
                      body: Text('Home page'),
                    ),
                  ),
                ),
              ],
            ),
            StatefulShellBranch(
              routes: [
                GoRoute(
                  path: '/search',
                  pageBuilder: (context, state) =>
                      NavigationManager.getSearchPage(
                        state: state,
                        child: SearchPage(
                          autofocus: state.uri.queryParameters['focus'] == '1',
                        ),
                      ),
                ),
              ],
            ),
          ],
        ),
      ],
    );
    NavigationManager.router = router;
    await tester.pumpWidget(
      MaterialApp.router(
        routerConfig: router,
        localizationsDelegates: const [
          AppLocalizations.delegate,
          ...GlobalMaterialLocalizations.delegates,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
      ),
    );
    await tester.pumpAndSettle();

    final island = find.descendant(
      of: find.byType(SearchPage),
      matching: find.byType(FloatingSurface),
    );
    await tester.tap(find.byTooltip('Search'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    final growing = tester.getSize(island).width;
    expect(growing, greaterThan(184));
    expect(growing, lessThan(480));

    await tester.pumpAndSettle();
    expect(tester.getSize(island).width, 480);
    // The page never opens empty: the history is there, field focused.
    expect(find.text('Blue hour'), findsOneWidget);
    expect(
      tester.widget<TextField>(find.byType(TextField)).focusNode!.hasFocus,
      isTrue,
    );

    // Back shrinks the island back into the page below.
    await tester.tap(find.byTooltip('Back'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.getSize(island).width, lessThan(480));
    await tester.pumpAndSettle();
    expect(find.byType(SearchPage), findsNothing);
    expect(find.text('Home page'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    router.dispose();
  });
}
