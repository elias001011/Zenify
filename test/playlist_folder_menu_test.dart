import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/localization/app_localizations.dart';
import 'package:musify/screens/playlist_folder_page.dart';
import 'package:musify/services/playlists_manager.dart';

import 'support/app_harness.dart';

void main() {
  useAppSettings(inMemory: true);

  testWidgets('the folder menu opens on the root navigator, over the island', (
    tester,
  ) async {
    userPlaylistFolders.value = [
      {'id': 'f1', 'name': 'Trips', 'playlists': <Map>[]},
    ];
    // As in the app: the page lives in a tab's navigator, the island and
    // the dock float over it in the root, so the menu belongs to the root.
    final root = GlobalKey<NavigatorState>();
    final tabs = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: root,
        locale: const Locale('en'),
        localizationsDelegates: const [
          AppLocalizations.delegate,
          ...GlobalMaterialLocalizations.delegates,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: Navigator(
          key: tabs,
          onGenerateRoute: (_) => MaterialPageRoute<void>(
            builder: (_) =>
                const PlaylistFolderPage(folderId: 'f1', folderName: 'Trips'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    expect(find.text('Add playlist'), findsOneWidget);
    final menu = tester.element(find.text('Add playlist'));
    expect(Navigator.of(menu), root.currentState);
    expect(Navigator.of(menu), isNot(tabs.currentState));

    // A tap outside only closes it; the page stays.
    await tester.tapAt(const Offset(20, 500));
    await tester.pumpAndSettle();
    expect(find.text('Add playlist'), findsNothing);
    expect(find.byType(PlaylistFolderPage), findsOneWidget);

    // Selecting still works from the root: Rename opens its dialog, and
    // Cancel closes that without touching the folder.
    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit folder'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(PlaylistFolderPage), findsOneWidget);
    expect(userPlaylistFolders.value.single['name'], 'Trips');
  });
}
