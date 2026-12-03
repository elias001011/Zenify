import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/localization/app_localizations.dart';
import 'package:musify/main.dart' show Musify, audioHandler;
import 'package:musify/screens/import_spotify_playlist_page.dart';
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/router_service.dart';
import 'package:musify/services/settings_manager.dart' show offlineMode;
import 'package:musify/widgets/spotify_import_intro.dart';

import 'support/app_harness.dart';

class _Handler extends BaseAudioHandler implements MusifyAudioHandler {
  @override
  Future<void> skipToNext({bool playWhenReady = true}) async {}

  @override
  Future<void> skipToPrevious({bool playWhenReady = true}) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  useAppSettings(inMemory: true);

  setUpAll(() {
    audioHandler = _Handler();
  });

  Future<void> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(900, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    // Not awaited: under a test clock a write never settles, and the box
    // answers from memory at once.
    unawaited(Hive.box('userNoBackup').delete('spotifyImportIntroSeen'));
    NavigationManager();
    NavigationManager.router.go('/library');
    await tester.pumpWidget(
      MaterialApp.router(
        locale: const Locale('en'),
        localizationsDelegates: const [
          AppLocalizations.delegate,
          ...GlobalMaterialLocalizations.delegates,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        routerConfig: NavigationManager.router,
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    expect(spotifyImportIntroSeen, isFalse);
    unawaited(showSpotifyImportIntro(NavigationManager().context));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Bring your Spotify playlists'), findsOneWidget);
  }

  testWidgets('dismissing ends it for good', (tester) async {
    await open(tester);
    await tester.tap(find.widgetWithText(OutlinedButton, 'Dismiss'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Bring your Spotify playlists'), findsNothing);
    expect(spotifyImportIntroSeen, isTrue);
    expect(find.byType(ImportSpotifyPlaylistPage), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 30));
  });

  testWidgets('importing goes to the import and ends it for good', (
    tester,
  ) async {
    await open(tester);
    await tester.tap(find.widgetWithText(FilledButton, 'Import'));
    await tester.pump(const Duration(milliseconds: 600));
    expect(spotifyImportIntroSeen, isTrue);
    expect(find.byType(ImportSpotifyPlaylistPage), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 30));
  });

  testWidgets('an offline start saves the intro for when the app is online', (
    tester,
  ) async {
    offlineMode.value = true;
    addTearDown(() => offlineMode.value = false);
    unawaited(Hive.box('userNoBackup').delete('spotifyImportIntroSeen'));
    NavigationManager();
    NavigationManager.router.go(NavigationManager.settingsPath);

    await tester.pumpWidget(const Musify());
    await tester.pump(const Duration(milliseconds: 300));
    final intro = find.text('Bring your Spotify playlists');
    expect(intro, findsNothing);
    expect(spotifyImportIntroSeen, isFalse);

    offlineMode.value = false;
    await tester.pumpAndSettle();
    expect(intro, findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Import'));
    await tester.pumpAndSettle();
    expect(find.byType(ImportSpotifyPlaylistPage), findsOneWidget);
    expect(spotifyImportIntroSeen, isTrue);

    await tester.pump(const Duration(seconds: 30));
    await tester.pumpWidget(const SizedBox());
  });
}
