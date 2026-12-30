import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/localization/app_localizations.dart';
import 'package:musify/main.dart' show audioHandler;
import 'package:musify/screens/now_playing_page.dart';
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/keyboard_shortcuts_manager.dart';
import 'package:musify/services/offline_downloads_service.dart';
import 'package:musify/services/router_service.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/widgets/now_playing/lyrics_panel.dart';
import 'package:musify/widgets/now_playing/now_playing_artwork.dart';
import 'package:musify/widgets/now_playing/now_playing_controls.dart';
import 'package:musify/widgets/position_slider.dart';
import 'package:musify/widgets/queue_list_view.dart';
import 'package:rxdart/rxdart.dart';

import 'support/app_harness.dart';

class _Handler extends MusifyAudioHandler {
  _Handler() {
    queue.add([
      for (var i = 0; i < 6; i++)
        MediaItem(id: 'song$i', title: 'Track $i', extras: {'ytid': 'song$i'}),
    ]);
  }

  final songs = BehaviorSubject<List<Map>>.seeded([
    for (var i = 0; i < 6; i++)
      {
        'ytid': 'song$i',
        'queueEntryId': 'entry$i',
        'title': 'Track $i',
        'artist': 'Artist $i',
      },
  ]);
  int selected = 0;
  int? removed;
  String? reordered;
  int? reorderedTo;

  @override
  Stream<List<Map>> get queueAsMapStream => songs.stream;
  @override
  int get currentQueueIndex => selected;
  @override
  Future<void> skipToSong(int index) async {
    selected = index;
    mediaItem.add(
      MediaItem(
        id: 'song$index',
        title: 'Track $index',
        extras: {'ytid': 'song$index'},
      ),
    );
  }

  @override
  Future<void> removeFromQueue(int index) async {
    removed = index;
    songs.add([...songs.value]..removeAt(index));
  }

  @override
  Future<void> removeFromQueueById(String entry) async {
    final index = songs.value.indexWhere(
      (song) => song['queueEntryId'] == entry,
    );
    if (index != -1) await removeFromQueue(index);
  }

  @override
  Future<void> reorderQueueById(String entry, int index) async {
    reordered = entry;
    reorderedTo = index;
    final next = [...songs.value];
    final previous = next.indexWhere((song) => song['queueEntryId'] == entry);
    next.insert(index, next.removeAt(previous));
    songs.add(next);
  }

  @override
  void clearQueue() => songs.add([songs.value[selected]]);
}

void main() {
  useAppSettings();

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
  });

  for (final size in [const Size(420, 860), const Size(1280, 800)]) {
    testWidgets(
      'quality badge sits under the progress bar and stays through the panels ($size)',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        audioHandler = _Handler();
        showAudioQualityBadge.value = true;
        showPlayerVisualizer.value = false;
        userOfflineSongs.value = [
          {'ytid': 'badge', 'audioBitrateKbps': 192, 'audioCodec': 'opus'},
          {'ytid': 'other', 'audioBitrateKbps': 128, 'audioCodec': 'mp4a.40.2'},
        ];
        addTearDown(() {
          showAudioQualityBadge.value = false;
          userOfflineSongs.value = [];
        });
        audioHandler.mediaItem.add(
          const MediaItem(
            id: 'badge',
            title: 'Song',
            extras: {'ytid': 'badge'},
          ),
        );
        await tester.pumpWidget(localizedApp(const NowPlayingPage()));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 600));
        const badgeText = '192 kbps • Opus';
        final badge = find.text(badgeText);
        expect(badge, findsOneWidget);
        // About the stream, not the artwork: never part of the cover.
        expect(
          find.descendant(of: find.byType(NowPlayingArtwork), matching: badge),
          findsNothing,
        );
        void expectUnderTheBar() {
          expect(
            tester.getCenter(badge).dy,
            greaterThan(tester.getRect(find.byType(Slider)).bottom),
          );
        }

        // Centred between the times.
        expectUnderTheBar();
        expect(
          tester.getCenter(badge).dx,
          closeTo(tester.getRect(find.byType(Slider)).center.dx, 2),
        );

        // Opening and closing a panel moves the cover, never the badge's
        // presence.
        for (final panel in ['Lyrics', 'Queue']) {
          await tester.tap(find.byTooltip(panel));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          expect(badge, findsOneWidget);
          await tester.pump(const Duration(milliseconds: 600));
          expect(badge, findsOneWidget);
          expectUnderTheBar();
          await tester.tap(find.byTooltip(panel));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 600));
          expect(badge, findsOneWidget);
        }

        // A new song brings its own quality, even without a position tick.
        audioHandler.mediaItem.add(
          const MediaItem(
            id: 'other',
            title: 'Other',
            extras: {'ytid': 'other'},
          ),
        );
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('128 kbps • AAC'), findsOneWidget);
        expect(badge, findsNothing);

        showAudioQualityBadge.value = false;
        await tester.pump();
        expect(find.text('128 kbps • AAC'), findsNothing);
        showAudioQualityBadge.value = true;
        await tester.pump();
        await tester.pump();
        expect(find.text('128 kbps • AAC'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 30));
      },
    );
  }

  for (final size in [const Size(420, 860), const Size(1280, 800)]) {
    testWidgets(
      'open lyrics stay, with their button, on a song without ($size)',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        audioHandler = _Handler();
        audioHandler.mediaItem.add(
          const MediaItem(id: 'a', title: 'Online', extras: {'ytid': 'a'}),
        );
        await tester.pumpWidget(localizedApp(const NowPlayingPage()));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 600));
        await tester.tap(find.byTooltip('Lyrics'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 600));

        audioHandler.mediaItem.add(
          const MediaItem(
            id: 'local:b',
            title: 'Local',
            extras: {'ytid': 'local:b'},
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 600));

        expect(find.byType(LyricsPanel), findsOneWidget);
        expect(find.text('Lyrics not available'), findsOneWidget);
        // The way to close it is still there, and it works.
        await tester.tap(find.byTooltip('Lyrics'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 600));
        expect(find.byType(LyricsPanel), findsNothing);
        expect(find.byTooltip('Lyrics'), findsNothing);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 30));
      },
    );
  }

  testWidgets('open queue stays closable when switching to a radio station', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    audioHandler = _Handler();
    audioHandler.mediaItem.add(
      const MediaItem(id: 'a', title: 'Online', extras: {'ytid': 'a'}),
    );
    await tester.pumpWidget(localizedApp(const NowPlayingPage()));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.tap(find.byTooltip('Queue'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(QueueWidget), findsOneWidget);

    audioHandler.mediaItem.add(
      const MediaItem(
        id: 'radio-1',
        title: 'Radio',
        extras: {'ytid': 'radio-1', 'isLive': true},
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));

    expect(find.byType(QueueWidget), findsOneWidget);
    await tester.tap(find.byTooltip('Queue'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(QueueWidget), findsNothing);
    expect(find.byTooltip('Queue'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 30));
  });

  testWidgets(
    'short desktop windows keep full-size action targets across resizes',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      audioHandler = _Handler();
      audioHandler.mediaItem.add(
        const MediaItem(
          id: 'test',
          title: 'A fairly long song title for the desktop player',
          artist: 'Artist',
          extras: {'ytid': 'test'},
        ),
      );
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      for (final size in [
        const Size(900, 560),
        const Size(1280, 800),
        const Size(900, 560),
      ]) {
        tester.view.physicalSize = size;
        await tester.pumpWidget(localizedApp(const NowPlayingPage()));
        await tester.pump();
        if (find.byType(QueueWidget).evaluate().isEmpty) {
          await tester.tap(find.byTooltip('Queue'));
        }
        for (var frame = 0; frame < 20; frame++) {
          await tester.pump(const Duration(milliseconds: 20));
          expect(tester.takeException(), isNull);
        }
        for (final action in [
          'Lyrics',
          'Queue',
          'Volume',
          'Sleep timer',
          'Make available offline',
          'Add to playlist',
        ]) {
          final target = find.byTooltip(action).hitTestable();
          expect(target, findsOneWidget, reason: action);
          final rect = tester.getRect(target);
          expect(rect.width, greaterThanOrEqualTo(44), reason: action);
          expect(rect.height, greaterThanOrEqualTo(44), reason: action);
        }
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 30));
      debugDefaultTargetPlatformOverride = null;
    },
  );

  testWidgets('on a phone, lyrics and queue share the artwork area', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(420, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    audioHandler = _Handler();
    audioHandler.mediaItem.add(
      const MediaItem(id: 'test', title: 'Song', extras: {'ytid': 'test'}),
    );

    await tester.pumpWidget(localizedApp(const NowPlayingPage()));
    await tester.pump(const Duration(milliseconds: 300));

    await tester.tap(find.byTooltip('Lyrics'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(LyricsPanel), findsOneWidget);
    expect(find.byType(BottomSheet), findsNothing);
    expect(tester.takeException(), isNull);

    await tester.tap(find.byTooltip('Lyrics'));
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 250));
    }
    expect(find.byType(LyricsPanel), findsNothing);

    await tester.tap(find.byTooltip('Queue'));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(QueueWidget), findsOneWidget);
    expect(find.byType(BottomSheet), findsNothing);
    expect(find.byType(PlayerTransport), findsOneWidget);
    expect(
      tester.getTopLeft(find.byType(QueueWidget)).dy,
      greaterThan(tester.getTopLeft(find.byType(NowPlayingArtwork)).dy),
    );
    expect(tester.takeException(), isNull);

    // Lets the lyrics lookup time out before the test ends.
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 30));
  });

  testWidgets(
    'on a phone, the song sits on playback and a panel opens above them',
    (tester) async {
      tester.view.physicalSize = const Size(420, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      audioHandler = _Handler();
      audioHandler.mediaItem.add(
        const MediaItem(
          id: 'test',
          title: 'Song',
          artist: 'Artist',
          extras: {'ytid': 'test'},
        ),
      );
      await tester.pumpWidget(localizedApp(const NowPlayingPage()));
      await tester.pump(const Duration(milliseconds: 300));

      // The song is glued to the bar, lined up with it, and the artwork takes
      // the whole width.
      final song = tester.getRect(find.byType(NowPlayingTitle));
      final resting = tester.getRect(find.byType(PlayerTransport));
      expect(resting.top - song.bottom, lessThan(48));
      expect(song.left, closeTo(resting.left, 1));
      expect(
        tester.getRect(find.byType(NowPlayingArtwork)).width,
        closeTo(resting.width, 1),
      );

      await tester.tap(find.byTooltip('Lyrics'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump(const Duration(milliseconds: 600));
      // Playback stays where the thumb is; only the artwork and the song move.
      final withPanel = tester.getRect(find.byType(PlayerTransport));
      expect(withPanel.top, closeTo(resting.top, 1));
      expect(withPanel.bottom, lessThan(900));
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 30));
    },
  );

  for (final size in const [Size(360, 740), Size(390, 844), Size(412, 915)]) {
    testWidgets(
      'the phone player fits ${size.width.toInt()}x${size.height.toInt()}, '
      'with big buttons lined up with the bar',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        audioHandler = _Handler();
        audioHandler.mediaItem.add(
          const MediaItem(
            id: 'test',
            title: 'Song',
            artist: 'Artist',
            extras: {'ytid': 'test'},
          ),
        );
        await tester.pumpWidget(localizedApp(const NowPlayingPage()));
        await tester.pump(const Duration(milliseconds: 300));

        final play = tester.getSize(
          find.byWidgetPredicate(
            (widget) => widget is IconButton && widget.tooltip == 'Play',
          ),
        );
        expect(play.width, greaterThanOrEqualTo(56));
        final bar = tester.getRect(find.byType(PositionSlider));
        expect(tester.getRect(find.byType(NowPlayingTitle)).left, bar.left);
        expect(tester.getRect(find.byType(NowPlayingArtwork)).left, bar.left);
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 30));
      },
    );
  }

  for (final size in const [Size(420, 860), Size(1280, 800)]) {
    testWidgets(
      'a radio station shows no name or artist in the player ($size)',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        audioHandler = _Handler();
        final page = localizedApp(const NowPlayingPage());

        audioHandler.mediaItem.add(
          const MediaItem(
            id: 'radio',
            title: 'Radio Example',
            artist: 'Somewhere',
            extras: {'ytid': 'radio', 'isLive': true},
          ),
        );
        await tester.pumpWidget(page);
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(NowPlayingArtwork), findsOneWidget);
        expect(find.byType(NowPlayingTitle), findsNothing);
        expect(find.text('Radio Example'), findsNothing);
        // Only its buttons, no progress bar, shuffle or repeat.
        expect(find.byType(PositionSlider), findsNothing);
        expect(tester.takeException(), isNull);

        audioHandler.mediaItem.add(
          const MediaItem(
            id: 'song',
            title: 'A Song',
            artist: 'An Artist',
            extras: {'ytid': 'song'},
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(NowPlayingTitle), findsOneWidget);
        expect(find.text('A Song'), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 30));
      },
    );
  }

  testWidgets('lyrics stay open, beside playback, when the phone turns', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(420, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    audioHandler = _Handler();
    audioHandler.mediaItem.add(
      const MediaItem(id: 'test', title: 'Song', extras: {'ytid': 'test'}),
    );
    await tester.pumpWidget(localizedApp(const NowPlayingPage()));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byTooltip('Lyrics'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(LyricsPanel), findsOneWidget);

    tester.view.physicalSize = const Size(860, 420);
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 250));
    }
    expect(find.byType(LyricsPanel), findsOneWidget);
    expect(find.byType(NowPlayingArtwork), findsNothing);
    expect(find.byType(BottomSheet), findsNothing);
    expect(tester.takeException(), isNull);

    tester.view.physicalSize = const Size(420, 860);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(LyricsPanel), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 30));
  });
  Future<void> mountQueue(
    WidgetTester tester, {
    Size size = const Size(390, 844),
    double scale = 1,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    audioHandler = _Handler();
    await audioHandler.skipToSong(0);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: const [
          AppLocalizations.delegate,
          ...GlobalMaterialLocalizations.delegates,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: const NowPlayingPage(),
      ),
    );
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    await tester.tap(find.byTooltip('Queue'));
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
  }

  testWidgets('queue selection, drag, swipe and clear stay inside the player', (
    tester,
  ) async {
    await mountQueue(tester);
    final handler = audioHandler as _Handler;
    await tester.tap(find.text('Track 1'));
    await tester.pump();
    expect(handler.selected, 1);
    expect(find.byType(QueueWidget), findsOneWidget);
    expect(
      tester.widget<QueueTile>(find.byType(QueueTile).at(1)).isCurrentSong,
      isTrue,
    );

    // Flutter reports the final insertion index through onReorderItem.
    tester
        .widget<ReorderableListView>(find.byType(ReorderableListView))
        .onReorderItem!(1, 2);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(handler.reordered, 'entry1');
    expect(handler.reorderedTo, 2);
    expect(find.byType(QueueWidget), findsOneWidget);

    await tester.drag(find.byType(QueueTile).first, const Offset(-500, 0));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(handler.removed, 0);

    await tester.tap(find.byTooltip('Clear'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.widgetWithText(OutlinedButton, 'Cancel'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(handler.songs.value, hasLength(5));
    await tester.tap(find.byTooltip('Clear'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.widgetWithText(FilledButton, 'Clear'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(handler.songs.value, hasLength(1));
    expect(find.byType(QueueWidget), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('queue survives rotation and closes with the artwork or back', (
    tester,
  ) async {
    await mountQueue(tester);
    tester.view.physicalSize = const Size(844, 390);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(QueueWidget), findsOneWidget);
    expect(find.byType(BottomSheet), findsNothing);
    expect(tester.takeException(), isNull);
    tester.view.physicalSize = const Size(390, 844);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(QueueWidget), findsOneWidget);
    await tester.tapAt(tester.getRect(find.byType(NowPlayingArtwork)).center);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(QueueWidget), findsNothing);
    await tester.pump();
    await tester.tap(find.byTooltip('Queue'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump(const Duration(milliseconds: 600));
    await tester.binding.handlePopRoute();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(QueueWidget), findsNothing);
    expect(find.byType(NowPlayingPage), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  group('Back and Esc close an open panel before the player', () {
    final navigator = NavigationManager.parentNavigatorKey;

    // The player pushed over a page, with the queue open.
    Future<void> mountOverHome(WidgetTester tester, Size size) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      audioHandler = _Handler();
      await audioHandler.skipToSong(0);
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navigator,
          localizationsDelegates: const [
            AppLocalizations.delegate,
            ...GlobalMaterialLocalizations.delegates,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Text('Home page'),
        ),
      );
      unawaited(navigator.currentState!.push(buildNowPlayingRoute()));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      await tester.tap(find.byTooltip('Queue'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.byType(QueueWidget), findsOneWidget);
    }

    // The second long pump lets a popped player finish sliding out.
    Future<void> settle(WidgetTester tester) async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump(const Duration(milliseconds: 600));
    }

    for (final size in [const Size(390, 844), const Size(1280, 800)]) {
      testWidgets('system Back ($size)', (tester) async {
        await mountOverHome(tester, size);
        await tester.binding.handlePopRoute();
        await settle(tester);
        expect(find.byType(QueueWidget), findsNothing);
        expect(find.byType(NowPlayingPage), findsOneWidget);
        await tester.binding.handlePopRoute();
        await settle(tester);
        expect(find.byType(NowPlayingPage), findsNothing);
        expect(find.text('Home page'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      });

      testWidgets('Esc ($size)', (tester) async {
        await mountOverHome(tester, size);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await settle(tester);
        expect(find.byType(QueueWidget), findsNothing);
        expect(find.byType(NowPlayingPage), findsOneWidget);
        // With no panel open, Esc leaves the player alone.
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await settle(tester);
        expect(find.byType(NowPlayingPage), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      });

      testWidgets('the go back shortcut ($size)', (tester) async {
        await mountOverHome(tester, size);
        KeyboardShortcutsManager.invoke(ShortcutAction.goBack);
        await settle(tester);
        expect(find.byType(QueueWidget), findsNothing);
        expect(find.byType(NowPlayingPage), findsOneWidget);
        KeyboardShortcutsManager.invoke(ShortcutAction.goBack);
        await settle(tester);
        expect(find.byType(NowPlayingPage), findsNothing);
        expect(find.text('Home page'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      });
    }
  });

  testWidgets(
    'queue fits a small phone with large text and rapid panel switches',
    (tester) async {
      await mountQueue(tester, size: const Size(320, 640), scale: 1.3);
      expect(find.byType(QueueWidget), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.byTooltip('Lyrics'));
      await tester.pump(const Duration(milliseconds: 80));
      await tester.tap(find.byTooltip('Queue'));
      await tester.pump(const Duration(milliseconds: 80));
      await tester.tap(find.byTooltip('Queue'));
      await tester.pump(const Duration(milliseconds: 80));
      await tester.tap(find.byTooltip('Queue'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      expect(find.byType(QueueWidget), findsOneWidget);
      expect(find.byType(LyricsPanel), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 30));
    },
  );
  testWidgets('Android keeps the screen awake only while lyrics are visible', (
    tester,
  ) async {
    const channel = MethodChannel('zenify/display');
    final changes = <bool>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      changes.add(call.arguments as bool);
      return null;
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    await mountQueue(tester);
    audioHandler.playbackState.add(
      audioHandler.playbackState.value.copyWith(playing: true),
    );
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await tester.tap(find.byTooltip('Lyrics'));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(changes, [true]);
    await tester.tap(find.byTooltip('Queue'));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(changes, [true, false]);
    tester.view.physicalSize = const Size(844, 390);
    await tester.pump();
    await tester.tap(find.byTooltip('Lyrics'));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(LyricsPanel), findsOneWidget);
    expect(changes.last, isTrue);
    await tester.tap(find.byTooltip('Lyrics'));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(changes.last, isFalse);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 30));
    debugDefaultTargetPlatformOverride = null;
  });
}
