import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/utilities/playlist_dialogs.dart';
import 'package:musify/widgets/playlist_bar.dart';

import 'support/app_harness.dart';

Widget _app() => localizedApp(
  Scaffold(
    body: PlaylistBar(
      'Road trip',
      playlistId: 'p1',
      playlistData: const {
        'ytid': 'p1',
        'title': 'Road trip',
        'source': 'user-created',
        'list': [],
      },
    ),
  ),
);

Future<void> _openMoveDialog(WidgetTester tester) async {
  // The test font is wider than a real one and overflows the popup menu.
  tester.platformDispatcher.textScaleFactorTestValue = 0.7;
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  await tester.pumpWidget(_app());
  await tester.tap(find.byIcon(FluentIcons.more_vertical_24_regular));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Move to folder'));
  await tester.pumpAndSettle();
}

void main() {
  useAppSettings(inMemory: true);

  setUp(() {
    userPlaylistFolders.value = [];
    userCustomPlaylists.value = [
      {
        'ytid': 'p1',
        'title': 'Road trip',
        'source': 'user-created',
        'list': [],
      },
    ];
  });

  testWidgets('with no folders, one can be created from the list', (
    tester,
  ) async {
    await _openMoveDialog(tester);
    expect(find.text('No folders created yet'), findsOneWidget);
    expect(find.text('Create folder'), findsOneWidget);

    await tester.tap(find.text('Create folder'));
    await tester.pumpAndSettle();
    // The folder list gives way to the create dialog, as the playlist list
    // gives way to the create playlist dialog.
    expect(find.text('No folders created yet'), findsNothing);
    expect(find.byType(TextField), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'Trips');
    await tester.tap(find.text('Create'));
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsNothing);
    expect(userPlaylistFolders.value.map((folder) => folder['name']), [
      'Trips',
    ]);
    // The playlist went into the folder just created.
    final folder = userPlaylistFolders.value.single;
    expect((folder['playlists'] as List).map((playlist) => playlist['ytid']), [
      'p1',
    ]);
    expect(userCustomPlaylists.value, isEmpty);
  });

  testWidgets('a duplicate name warns, keeps the dialog and the move', (
    tester,
  ) async {
    userPlaylistFolders.value = [
      {'id': 'f1', 'name': 'Trips', 'playlists': []},
    ];
    await _openMoveDialog(tester);
    await tester.tap(find.text('Create folder'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), 'trips');
    await tester.tap(find.text('Create'));
    await tester.pumpAndSettle();

    // Still open, saying why, and nothing moved or was created.
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('A folder with this name already exists'), findsOneWidget);
    expect(userPlaylistFolders.value.map((folder) => folder['name']), [
      'Trips',
    ]);
    expect(userCustomPlaylists.value.single['ytid'], 'p1');

    // Fixing the name in the same dialog still moves the playlist.
    await tester.enterText(find.byType(TextField), 'Roads');
    await tester.tap(find.text('Create'));
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsNothing);
    final roads = userPlaylistFolders.value.firstWhere(
      (folder) => folder['name'] == 'Roads',
    );
    expect((roads['playlists'] as List).map((playlist) => playlist['ytid']), [
      'p1',
    ]);
    expect(userCustomPlaylists.value, isEmpty);
  });

  testWidgets('creating from the library, a duplicate name keeps the dialog', (
    tester,
  ) async {
    // Phone width: the error under the field must fit without overflow.
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    userPlaylistFolders.value = [
      {'id': 'f1', 'name': 'Trips', 'playlists': []},
    ];
    await tester.pumpWidget(
      localizedApp(
        Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showCreateFolderDialog(context),
              child: const Text('New folder'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('New folder'));
    await tester.pumpAndSettle();

    // An empty name warns in place too, instead of closing.
    await tester.tap(find.text('Create'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('Please enter a folder name'), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'Trips');
    await tester.tap(find.text('Create'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('A folder with this name already exists'), findsOneWidget);
    expect(userPlaylistFolders.value, hasLength(1));

    await tester.enterText(find.byType(TextField), 'Roads');
    await tester.tap(find.text('Create'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(userPlaylistFolders.value.map((folder) => folder['name']), [
      'Trips',
      'Roads',
    ]);
  });

  testWidgets('the create button sits beside the existing folders', (
    tester,
  ) async {
    userPlaylistFolders.value = [
      {'id': 'f1', 'name': 'Trips', 'playlists': []},
    ];
    await _openMoveDialog(tester);
    expect(find.text('Trips'), findsOneWidget);
    expect(find.text('Create folder'), findsOneWidget);
    expect(find.text('Cancel'), findsOneWidget);
  });
}
