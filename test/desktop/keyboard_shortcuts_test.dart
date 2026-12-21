import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:just_audio/just_audio.dart' show AudioPlayer;
import 'package:material_ui/material_ui.dart';
import 'package:musify/localization/app_localizations.dart';
import 'package:musify/main.dart' show audioHandler;
import 'package:musify/screens/search_page.dart'
    show SearchPage, searchHistoryNotifier;
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/keyboard_shortcuts_manager.dart';
import 'package:musify/services/router_service.dart';
import 'package:musify/services/settings_manager.dart'
    show offlineMode, repeatNotifier;
import 'package:musify/widgets/floating_island.dart' show IslandScaffold;

import '../support/app_harness.dart';

/// The local player, stopped while a Cast/Connect session plays elsewhere.
class _Player implements AudioPlayer {
  @override
  bool get playing => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Handler extends BaseAudioHandler implements MusifyAudioHandler {
  final calls = <String>[];
  final _player = _Player();
  bool next = false;

  @override
  bool get hasNext => next;

  @override
  Future<void> skipOrRepeat() async => calls.add('skipOrRepeat');

  @override
  AudioPlayer get audioPlayer => _player;

  @override
  Future<void> play() async => calls.add('play');

  @override
  Future<void> pause() async => calls.add('pause');

  @override
  Future<void> skipToNext({bool playWhenReady = true}) async =>
      calls.add('skipToNext');

  @override
  Future<void> skipToPrevious({bool playWhenReady = true}) async =>
      calls.add('skipToPrevious');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  useAppSettings();

  tearDown(KeyboardShortcutsManager.resetToDefaults);

  test('space follows the shown state, not the stopped local player', () {
    final handler = _Handler();
    audioHandler = handler;
    // During Cast/Connect the receiver plays and the local player is
    // stopped; the shown state is the receiver's.
    handler.playbackState.add(
      PlaybackState(playing: true, processingState: AudioProcessingState.ready),
    );
    KeyboardShortcutsManager.invoke(ShortcutAction.playPause);
    expect(handler.calls, ['pause']);

    handler.playbackState.add(
      PlaybackState(processingState: AudioProcessingState.ready),
    );
    KeyboardShortcutsManager.invoke(ShortcutAction.playPause);
    expect(handler.calls, ['pause', 'play']);
  });

  testWidgets('next track follows the Next button rule', (tester) async {
    final handler = _Handler();
    audioHandler = handler;
    addTearDown(() => repeatNotifier.value = AudioServiceRepeatMode.none);
    handler.mediaItem.add(
      const MediaItem(id: 'a', title: 'Song', extras: {'ytid': 'a'}),
    );

    // Last song, no repeat: the button is disabled, so the shortcut does
    // nothing instead of stopping playback.
    repeatNotifier.value = AudioServiceRepeatMode.none;
    KeyboardShortcutsManager.invoke(ShortcutAction.nextTrack);
    await tester.pump();
    expect(handler.calls, isEmpty);

    // Repeat one on the last song restarts it, as the button does.
    repeatNotifier.value = AudioServiceRepeatMode.one;
    KeyboardShortcutsManager.invoke(ShortcutAction.nextTrack);
    await tester.pump();
    expect(handler.calls, ['skipOrRepeat']);

    // A song after this one goes to it, repeat or not.
    repeatNotifier.value = AudioServiceRepeatMode.none;
    handler.next = true;
    KeyboardShortcutsManager.invoke(ShortcutAction.nextTrack);
    await tester.pump();
    expect(handler.calls, ['skipOrRepeat', 'skipOrRepeat']);

    // A live stream has no repeat to restart with.
    handler.next = false;
    repeatNotifier.value = AudioServiceRepeatMode.one;
    handler.mediaItem.add(
      const MediaItem(
        id: 'live',
        title: 'Live',
        extras: {'ytid': 'live', 'isLive': true},
      ),
    );
    KeyboardShortcutsManager.invoke(ShortcutAction.nextTrack);
    await tester.pump();
    expect(handler.calls, ['skipOrRepeat', 'skipOrRepeat']);
  });

  test('labels modifiers before the key', () {
    const activator = SingleActivator(
      LogicalKeyboardKey.arrowRight,
      control: true,
      shift: true,
    );
    expect(KeyboardShortcutsManager.keyLabels(activator), [
      'Ctrl',
      'Shift',
      '→',
    ]);
    expect(KeyboardShortcutsManager.describe(activator), 'Ctrl + Shift + →');
  });

  test('a new binding is stored and survives a reload', () async {
    const activator = SingleActivator(LogicalKeyboardKey.keyK, control: true);
    await KeyboardShortcutsManager.setBinding(
      ShortcutAction.playPause,
      activator,
    );

    KeyboardShortcutsManager.reload();

    final reloaded =
        KeyboardShortcutsManager.bindings.value[ShortcutAction.playPause]!;
    expect(reloaded.trigger, LogicalKeyboardKey.keyK);
    expect(reloaded.control, isTrue);
  });

  test('finds the action already using a combination', () {
    final nextTrack =
        KeyboardShortcutsManager.defaults[ShortcutAction.nextTrack]!;

    expect(
      KeyboardShortcutsManager.conflictingAction(nextTrack),
      ShortcutAction.nextTrack,
    );
    expect(
      KeyboardShortcutsManager.conflictingAction(
        nextTrack,
        ignore: ShortcutAction.nextTrack,
      ),
      isNull,
    );
  });

  test('reset restores every default', () async {
    await KeyboardShortcutsManager.setBinding(
      ShortcutAction.goHome,
      const SingleActivator(LogicalKeyboardKey.keyH, alt: true),
    );
    await KeyboardShortcutsManager.resetToDefaults();

    expect(
      KeyboardShortcutsManager.bindings.value[ShortcutAction.goHome]!.trigger,
      LogicalKeyboardKey.digit1,
    );
    expect(Hive.box('settings').get('keyboardShortcuts'), isNull);
  });
  testWidgets(
    'search shortcuts stack search on the current tab, with Back and focus',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      offlineMode.value = false;
      searchHistoryNotifier.value = [];
      final router = GoRouter(
        initialLocation: '/library',
        routes: [
          StatefulShellRoute.indexedStack(
            pageBuilder: (context, state, shell) =>
                NavigationManager.getPage(child: shell, state: state),
            branches: [
              StatefulShellBranch(
                routes: [
                  GoRoute(
                    path: '/library',
                    pageBuilder: (context, state) => NavigationManager.getPage(
                      state: state,
                      child: const IslandScaffold(
                        title: 'Library',
                        body: Text('Library page'),
                      ),
                    ),
                  ),
                ],
              ),
              StatefulShellBranch(
                routes: [
                  GoRoute(
                    path: '/search',
                    pageBuilder: (context, state) => NavigationManager.getPage(
                      state: state,
                      child: SearchPage(
                        initialQuery: state.uri.queryParameters['q'],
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
      addTearDown(router.dispose);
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
      expect(find.text('Library page'), findsOneWidget);

      bool searchFocused() =>
          tester.widget<TextField>(find.byType(TextField)).focusNode!.hasFocus;

      for (final action in [
        ShortcutAction.focusSearch,
        ShortcutAction.goSearch,
      ]) {
        KeyboardShortcutsManager.invoke(action);
        await tester.pumpAndSettle();
        // Stacked on the library tab: Back leaves, and the field has focus.
        expect(find.byTooltip('Back'), findsOneWidget);
        expect(router.canPop(), isTrue);
        expect(searchFocused(), isTrue);

        // Again while search is on top: refocus only, no second search.
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pump();
        expect(searchFocused(), isFalse);
        KeyboardShortcutsManager.invoke(action);
        await tester.pumpAndSettle();
        expect(find.byTooltip('Back'), findsOneWidget);
        expect(searchFocused(), isTrue);

        await tester.tap(find.byTooltip('Back'));
        await tester.pumpAndSettle();
        expect(find.text('Library page'), findsOneWidget);
      }
    },
  );
}
