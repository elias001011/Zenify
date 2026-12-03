import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/screens/import_spotify_playlist_page.dart';
import 'package:musify/services/playlist_url_import_service.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/services/settings_manager.dart';

import 'support/app_harness.dart';

const _source = ImportedUrlPlaylist(
  platform: PlaylistImportPlatform.youtube,
  title: 'Source playlist',
  artwork: 'https://example.org/cover.jpg',
  rows: [
    (index: 0, title: 'B', artist: 'Artist', ytid: 'b'),
    (index: 1, title: 'A', artist: 'Artist', ytid: 'a'),
    (index: 2, title: 'Repeated B', artist: 'Artist', ytid: 'b'),
  ],
  songsById: {
    'a': {'ytid': 'a', 'title': 'A'},
    'b': {'ytid': 'b', 'title': 'B'},
  },
  truncated: true,
);

void main() {
  useAppSettings(inMemory: true);

  setUp(() {
    offlineMode.value = false;
    userCustomPlaylists.value = [];
  });

  Future<void> open(WidgetTester tester, ImportSpotifyPlaylistPage page) async {
    tester.view.physicalSize = const Size(900, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(localizedApp(page));
    await tester.tap(find.text('Link (Beta)'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(
      find.byType(TextField).first,
      'https://example.org/playlist',
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Import playlist'));
    await tester.pump();
  }

  testWidgets('import requires confirmation and saves name, cover and order', (
    tester,
  ) async {
    await open(
      tester,
      ImportSpotifyPlaylistPage(
        loadUrl: (_, {client, abortTrigger}) async => _source,
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    expect(userCustomPlaylists.value, isEmpty);
    final confirm = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.widgetWithText(FilledButton, 'Import playlist'),
    );
    expect(confirm, findsOneWidget);
    await tester.tap(confirm);
    await tester.pump(const Duration(milliseconds: 300));
    final playlist = userCustomPlaylists.value.single;
    expect(playlist['title'], _source.title);
    expect(playlist['image'], _source.artwork);
    expect((playlist['list'] as List).map((song) => song['ytid']), ['b', 'a']);
    expect((Hive.box('user').get('customPlaylists') as List).single, playlist);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'going offline cancels a pending import even after reconnecting',
    (tester) async {
      final response = Completer<ImportedUrlPlaylist>();
      var cancelled = false;
      await open(
        tester,
        ImportSpotifyPlaylistPage(
          loadUrl: (_, {client, abortTrigger}) {
            unawaited(abortTrigger!.then((_) => cancelled = true));
            return response.future;
          },
        ),
      );
      offlineMode.value = true;
      offlineMode.value = false;
      response.complete(_source);
      await tester.pumpAndSettle();
      expect(cancelled, isTrue);
      expect(find.byType(AlertDialog), findsNothing);
      expect(userCustomPlaylists.value, isEmpty);
      expect(
        find.widgetWithText(FilledButton, 'Import playlist'),
        findsOneWidget,
      );
    },
  );
}
