import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/localization/app_localizations.dart';
import 'package:musify/main.dart' show audioHandler;
import 'package:musify/screens/bottom_navigation_page.dart';
import 'package:musify/screens/playlist_folder_page.dart';
import 'package:musify/screens/replace_review_page.dart';
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/services/song_replacement.dart';
import 'package:musify/widgets/mini_player.dart';
import 'package:musify/widgets/song_bar.dart';

import 'support/app_harness.dart';

/// What opens over a page must not end up under or over the floating dock,
/// tested in the real shell with a song in the mini player.
void main() {
  useAppSettings(inMemory: true);

  setUpAll(() => audioHandler = MusifyAudioHandler());

  Future<void> show(
    WidgetTester tester,
    Size size,
    Widget page, {
    double textScale = 0.5,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(top: 24, bottom: 20);
    tester.view.viewPadding = const FakeViewPadding(top: 24, bottom: 20);
    // The test font is as wide as it is tall: at half size the labels fit.
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.platformDispatcher.clearAllTestValues);
    addTearDown(tester.view.reset);
    addTearDown(() => audioHandler.mediaItem.add(null));
    audioHandler.mediaItem.add(
      const MediaItem(
        id: 'song',
        title: 'A Song',
        artist: 'An Artist',
        duration: Duration(minutes: 3),
        extras: {'ytid': 'song'},
      ),
    );
    await tester.pumpWidget(
      MaterialApp.router(
        locale: const Locale('en'),
        localizationsDelegates: const [
          AppLocalizations.delegate,
          ...GlobalMaterialLocalizations.delegates,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        routerConfig: GoRouter(
          routes: [
            StatefulShellRoute.indexedStack(
              builder: (_, _, shell) => BottomNavigationPage(child: shell),
              branches: [
                StatefulShellBranch(
                  routes: [GoRoute(path: '/', builder: (_, _) => page)],
                ),
              ],
            ),
          ],
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
  }

  testWidgets('the search by hand opens over the dock, not under it', (
    tester,
  ) async {
    await show(
      tester,
      const Size(390, 844),
      ReplaceReviewPage(
        plan: const ReplacementPlan(
          songs: [
            {'ytid': 'a', 'title': 'Track a', 'artist': 'Artist'},
          ],
          found: {},
          playlistIds: {'p'},
        ),
        search: (_) async => [],
      ),
    );
    expect(find.byTooltip('Library').hitTestable(), findsOneWidget);

    await tester.tap(find.text('Search manually'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    expect(find.byType(BottomSheet), findsOneWidget);
    expect(find.byTooltip('Library').hitTestable(), findsNothing);
  });

  testWidgets('the song menu clears the mini player on a phone on its side', (
    tester,
  ) async {
    await show(
      tester,
      const Size(740, 360),
      Scaffold(
        body: ListView(
          children: [
            for (var i = 0; i < 4; i++)
              SongBar(
                {'ytid': 'id$i', 'title': 'Song $i', 'artist': 'Artist'},
                true,
                onRemove: () {},
                playlistId: 'p',
              ),
          ],
        ),
      ),
    );
    await tester.tap(find.byTooltip('Show menu').first);
    await tester.pumpAndSettle();

    final menu = find
        .ancestor(
          of: find.byWidgetPredicate((w) => w is PopupMenuItem).first,
          matching: find.byType(SingleChildScrollView),
        )
        .first;
    expect(
      tester.getRect(menu).bottom,
      lessThanOrEqualTo(tester.getRect(find.byType(MiniPlayer)).top),
    );
  });

  testWidgets('a folder name on two lines does not cover the first playlist', (
    tester,
  ) async {
    final folders = userPlaylistFolders.value;
    addTearDown(() => userPlaylistFolders.value = folders);
    userPlaylistFolders.value = [
      {
        'id': 'f',
        'name': 'A folder with a long name',
        'playlists': [
          {'ytid': 'p', 'title': 'Inside', 'source': 'user-created'},
        ],
      },
    ];
    await show(
      tester,
      const Size(390, 844),
      const PlaylistFolderPage(
        folderId: 'f',
        folderName: 'A folder with a long name',
      ),
      textScale: 1.3,
    );
    expect(tester.takeException(), isNull);
  });

  test('a local file that is gone is announced once', () async {
    final handler = audioHandler;
    var announced = 0;
    handler.onLocalFileUnavailable = () => announced++;
    addTearDown(() => handler.onLocalFileUnavailable = null);

    expect(
      await handler.playSong({
        'ytid': 'local:gone',
        'title': 'Gone',
        'artist': 'Artist',
      }),
      isFalse,
    );
    expect(announced, 1);
  });

  test('a local file that is gone is announced in offline mode', () async {
    final handler = audioHandler;
    var announced = 0;
    handler.onLocalFileUnavailable = () => announced++;
    final wasOffline = offlineMode.value;
    offlineMode.value = true;
    addTearDown(() {
      handler.onLocalFileUnavailable = null;
      offlineMode.value = wasOffline;
    });

    expect(
      await handler.playSong({
        'ytid': 'local:gone',
        'title': 'Gone',
        'artist': 'Artist',
      }),
      isFalse,
    );
    expect(announced, 1);
  });
}
