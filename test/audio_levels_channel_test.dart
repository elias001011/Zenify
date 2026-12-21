import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify/main.dart' show audioHandler;
import 'package:musify/services/audio_levels.dart';
import 'package:musify/services/settings_manager.dart';

import 'support/audio_levels_harness.dart';

void main() {
  final h = AudioLevelsHarness()..install();
  test('the simple reading never asks for access or reads audio', () async {
    waveReading.value = WaveReading.simple;
    h.permission = true;
    expect(await AudioLevels.available, isFalse);
    expect(h.listens, 0);
  });

  test('the precise reading reads only once access is granted', () async {
    final reading = AudioLevels.listen().listen((_) {});
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(h.listens, 0);
    await reading.cancel();
    expect(await AudioLevels.requestAccess(), isTrue);
    expect(await AudioLevels.available, isTrue);
  });

  test(
    'native reader serializes release and is shared across listeners',
    () async {
      h.permission = true;
      final first = AudioLevels.listen().listen((_) {});
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(h.listens, 1);
      final shared = AudioLevels.listen().listen((_) {});
      await shared.cancel();
      expect(h.cancels, 0);
      h.releasing = Completer<void>();
      await first.cancel();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(h.cancels, 1);
      final second = AudioLevels.listen().listen((_) {});
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(h.listens, 1);
      h.releasing!.complete();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(h.listens, 2);
      // A stalled Visualizer can keep the same audio session. Recover it
      // without having to close either player UI or change that session.
      audioHandler.playbackState.add(PlaybackState(playing: true));
      await Future<void>.delayed(const Duration(milliseconds: 2400));
      expect(h.cancels, 2);
      expect(h.listens, 3);
      await second.cancel();
      await Future<void>.delayed(const Duration(milliseconds: 30));
    },
  );

  test('a Visualizer error does not kill the precise reading', () async {
    h.permission = true;
    final levels = <AudioLevel>[];
    final reading = AudioLevels.listen().listen(levels.add);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(h.listens, 1);
    const codec = StandardMethodCodec();
    await h.binding.defaultBinaryMessenger.handlePlatformMessage(
      'zenify/audio_levels/frames',
      codec.encodeErrorEnvelope(code: 'visualizer', message: 'failed'),
      (_) {},
    );
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(h.listens, 2);
    await h.binding.defaultBinaryMessenger.handlePlatformMessage(
      'zenify/audio_levels/frames',
      codec.encodeSuccessEnvelope([0.5, 0.4, 0.3, 0.2, 0.1, 0.05]),
      (_) {},
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(levels, isNotEmpty);
    await reading.cancel();
  });

  test('a broken Visualizer stops being recreated after five errors',
      () async {
    h.permission = true;
    final reading = AudioLevels.listen().listen((_) {});
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(h.listens, 1);
    const codec = StandardMethodCodec();
    for (var error = 1; error <= 5; error++) {
      await h.binding.defaultBinaryMessenger.handlePlatformMessage(
        'zenify/audio_levels/frames',
        codec.encodeErrorEnvelope(code: 'visualizer', message: 'failed'),
        (_) {},
      );
      await Future<void>.delayed(const Duration(milliseconds: 400));
      // Each error recreates the capture, until the fifth gives up.
      expect(h.listens, error < 5 ? error + 1 : 5);
    }
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(h.listens, 5);
    await reading.cancel();
  });
}
