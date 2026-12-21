import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:dart_cast/dart_cast.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify/main.dart' show audioHandler;
import 'package:musify/services/audio_levels.dart';
import 'package:musify/services/cast_manager.dart';
import 'package:musify/widgets/now_playing/wave_visualizer.dart';

import 'support/audio_levels_harness.dart';

void main() {
  final h = AudioLevelsHarness()..install();
  testWidgets(
    'waves release native capture when covered, and a while after a pause',
    (tester) async {
      h.permission = true;
      audioHandler.playbackState.add(
        PlaybackState(
          playing: true,
          processingState: AudioProcessingState.ready,
        ),
      );
      Widget wave(bool enabled) => Directionality(
        textDirection: TextDirection.ltr,
        child: TickerMode(
          enabled: enabled,
          child: const WaveVisualizer(size: 100),
        ),
      );
      Future<void> settleCapture() => tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pumpWidget(wave(true));
      await settleCapture();
      expect(h.listens, 1);
      await tester.pumpWidget(wave(false));
      await settleCapture();
      expect(h.cancels, 1);
      await tester.pumpWidget(wave(true));
      await settleCapture();
      expect(h.listens, 2);
      audioHandler.playbackState.add(
        PlaybackState(processingState: AudioProcessingState.ready),
      );
      await tester.pump();
      await settleCapture();
      // Paused in view: the reader stays a moment, for a quick resume...
      expect(h.cancels, 1);
      await tester.pump(const Duration(seconds: 16));
      await settleCapture();
      // ...and goes with it.
      expect(h.cancels, 2);
      await tester.pumpWidget(const SizedBox());
      debugDefaultTargetPlatformOverride = null;
    },
  );

  testWidgets('precise waves do not read the local player while casting', (
    tester,
  ) async {
    h.permission = true;
    AudioLevels.resetForTesting();
    // Playback state follows the receiver while casting; the local player
    // is paused, so a precise reading would only read silence.
    CastManager.instance.active.value = CastDevice(
      id: 'tv',
      name: 'TV',
      protocol: CastProtocol.dlna,
      address: InternetAddress.loopbackIPv4,
      port: 1234,
    );
    addTearDown(() => CastManager.instance.active.value = null);
    audioHandler.playbackState.add(
      PlaybackState(
        playing: true,
        processingState: AudioProcessingState.ready,
      ),
    );
    Future<void> settleCapture() => tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pumpWidget(
      const Directionality(
        textDirection: TextDirection.ltr,
        child: WaveVisualizer(size: 100),
      ),
    );
    await settleCapture();
    expect(h.listens, 0);

    // Casting ends: the precise reader takes over again.
    CastManager.instance.active.value = null;
    await tester.pump();
    await settleCapture();
    expect(h.listens, 1);

    // Casting again releases the reader at once.
    CastManager.instance.active.value = CastDevice(
      id: 'tv',
      name: 'TV',
      protocol: CastProtocol.dlna,
      address: InternetAddress.loopbackIPv4,
      port: 1234,
    );
    await tester.pump();
    await settleCapture();
    expect(h.cancels, 1);
    await tester.pumpWidget(const SizedBox());
    debugDefaultTargetPlatformOverride = null;
  });
}
