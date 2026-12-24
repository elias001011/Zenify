import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/screens/playlist_folder_page.dart';
import 'package:musify/services/playlists_manager.dart';

import 'support/app_harness.dart';

void main() {
  useAppSettings(inMemory: true);

  testWidgets('deleting the open folder goes back to the page under it', (
    tester,
  ) async {
    userPlaylistFolders.value = [
      {'id': 'f1', 'name': 'Trips', 'playlists': <Map>[]},
    ];
    // As in the app: pages live in the tabs' navigator, dialogs in the root.
    final tabs = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      localizedApp(
        Navigator(
          key: tabs,
          onGenerateRoute: (_) => MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('Library')),
          ),
        ),
      ),
    );
    tabs.currentState!.push(
      MaterialPageRoute<void>(
        builder: (_) =>
            const PlaylistFolderPage(folderId: 'f1', folderName: 'Trips'),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(FluentIcons.delete_24_regular));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();

    expect(userPlaylistFolders.value, isEmpty);
    expect(find.byType(PlaylistFolderPage), findsNothing);
    expect(find.text('Library'), findsOneWidget);
  });
}
