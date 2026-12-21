import 'package:audio_service/audio_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:just_audio/just_audio.dart' show AudioPlayer;
import 'package:material_ui/material_ui.dart';
import 'package:musify/main.dart' show audioHandler;
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/keyboard_shortcuts_manager.dart';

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
  useAppSettings(boxes: ['settings']);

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
}
