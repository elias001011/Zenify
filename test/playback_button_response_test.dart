import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/main.dart' show audioHandler;
import 'package:musify/services/audio_service.dart';
import 'package:musify/widgets/playback_icon_button.dart';

import 'support/app_harness.dart';

class _Handler extends BaseAudioHandler implements MusifyAudioHandler {
  final pauseAcknowledged = Completer<void>();
  int pauses = 0;
  @override
  Future<void> skipToNext({bool playWhenReady = true}) async {}
  @override
  Future<void> skipToPrevious({bool playWhenReady = true}) async {}
  @override
  Future<void> pause() {
    pauses++;
    playbackState.add(
      PlaybackState(processingState: AudioProcessingState.ready),
    );
    return pauseAcknowledged.future;
  }

  @override
  Future<void> play() async {
    playbackState.add(
      PlaybackState(playing: true, processingState: AudioProcessingState.ready),
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets('pause dispatches on tap and the icon cross-fades', (
    tester,
  ) async {
    final handler = _Handler();
    audioHandler = handler;
    handler.playbackState.add(
      PlaybackState(playing: true, processingState: AudioProcessingState.ready),
    );
    await tester.pumpWidget(
      localizedApp(
        const Scaffold(
          body: Center(
            child: PlaybackIconButton(
              iconSize: 36,
              iconColor: Colors.white,
              backgroundColor: Colors.transparent,
              buttonSize: 52,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byTooltip('Pause'));
    expect(handler.pauses, 1);
    expect(handler.pauseAcknowledged.isCompleted, isFalse);
    await tester.pump();
    expect(find.byTooltip('Play'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 130));
    final play = find.byIcon(FluentIcons.play_24_filled);
    expect(play, findsOneWidget);
    // Not shifted: the glyph already centres its triangle, as in Musify.
    expect(tester.getCenter(play), tester.getCenter(find.byType(IconButton)));
    await tester.tap(find.byTooltip('Play'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 130));
    expect(find.byTooltip('Pause'), findsOneWidget);
    expect(find.byIcon(FluentIcons.pause_24_filled), findsOneWidget);
    handler.pauseAcknowledged.complete();
    await tester.pumpWidget(const SizedBox());
  });
}
