import 'dart:io';
import 'dart:ui' as ui;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/main.dart' show audioHandler;
import 'package:musify/screens/now_playing_page.dart';
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/widgets/artwork_glow.dart';

import 'support/app_harness.dart';

class _Handler extends MusifyAudioHandler {
  @override
  Stream<List<Map>> get queueAsMapStream => Stream.value([
    {'ytid': 'a', 'title': 'Song', 'artist': 'Artist'},
  ]);
}

void main() {
  late Directory dir;
  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('zenify_player_glow');
    Hive.init(dir.path);
    for (final box in ['settings', 'user', 'userNoBackup', 'cache']) {
      await Hive.openBox(box, bytes: Uint8List(0));
    }
  });
  tearDownAll(() async {
    await Hive.close();
    await dir.delete(recursive: true);
  });

  testWidgets('the player glow waits for the page to arrive', (tester) async {
    audioHandler = _Handler();
    showPlayerVisualizer.value = false;
    audioHandler.mediaItem.add(
      const MediaItem(
        id: 'a',
        title: 'Song',
        duration: Duration(minutes: 3),
        extras: {'ytid': 'a'},
      ),
    );
    await tester.pumpWidget(localizedApp(const Scaffold()));
    tester
        .state<NavigatorState>(find.byType(Navigator))
        .push(buildNowPlayingRoute());

    bool waiting() => tester
        .widget<PageGlow>(find.byType(PageGlow, skipOffstage: false))
        .waiting;

    // First frames: the route's own animation still claims to be complete.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(waiting(), isTrue);
    await tester.pump(const Duration(milliseconds: 100));
    expect(waiting(), isTrue);

    // Arrived.
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(waiting(), isFalse);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 30));
  });

  testWidgets(
    'enhanced glow only ticks when it can show motion',
    (tester) async {
      final wasDynamic = dynamicBackground.value;
      final wasEnhanced = dynamicBackgroundV2.value;
      addTearDown(() {
        dynamicBackground.value = wasDynamic;
        dynamicBackgroundV2.value = wasEnhanced;
      });
      dynamicBackground.value = true;
      dynamicBackgroundV2.value = true;

      Widget glow({
        required bool waiting,
        bool reduceMotion = false,
        bool allowEnhanced = true,
        bool tickerEnabled = true,
      }) => MaterialApp(
        home: TickerMode(
          enabled: tickerEnabled,
          child: MediaQuery(
            data: MediaQueryData(disableAnimations: reduceMotion),
            child: Scaffold(
              body: PageGlow(
                source: null,
                waiting: waiting,
                allowEnhanced: allowEnhanced,
                cacheKey: 'motion-test-${defaultTargetPlatform.name}',
              ),
            ),
          ),
        ),
      );

      // The drift is a timer: moving means the painter keeps being asked to
      // repaint once the arrival has settled.
      Future<bool> moving() async {
        await tester.pump(const Duration(seconds: 3));
        final paints = find.descendant(
          of: find.byType(PageGlow),
          matching: find.byType(CustomPaint),
        );
        if (paints.evaluate().isEmpty) return false;
        final painter = tester.widget<CustomPaint>(paints.first).painter!;
        var repaints = 0;
        void count() => repaints++;
        painter.addListener(count);
        await tester.pump(const Duration(milliseconds: 200));
        painter.removeListener(count);
        return repaints > 0;
      }

      await tester.pumpWidget(glow(waiting: true));
      expect(await moving(), isFalse);

      await tester.pumpWidget(glow(waiting: false));
      expect(await moving(), isTrue);
      await tester.pump(const Duration(seconds: 2));
      expect(await moving(), isTrue);

      await tester.pumpWidget(glow(waiting: false, reduceMotion: true));
      expect(await moving(), isFalse);

      await tester.pumpWidget(glow(waiting: false, allowEnhanced: false));
      expect(await moving(), isFalse);

      await tester.pumpWidget(glow(waiting: false, tickerEnabled: false));
      expect(await moving(), isFalse);

      await tester.pumpWidget(glow(waiting: false));
      expect(await moving(), isTrue);
      dynamicBackground.value = false;
      await tester.pump();
      expect(await moving(), isFalse);
      await tester.pumpWidget(const SizedBox());
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
      TargetPlatform.linux,
    }),
  );

  testWidgets(
    'the enhanced gradient moves on mobile',
    (tester) async {
      final wasDynamic = dynamicBackground.value;
      final wasEnhanced = dynamicBackgroundV2.value;
      addTearDown(() {
        dynamicBackground.value = wasDynamic;
        dynamicBackgroundV2.value = wasEnhanced;
      });
      dynamicBackground.value = true;
      dynamicBackgroundV2.value = false;
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(body: PageGlow(source: null, allowEnhanced: true)),
        ),
      );
      await tester.pumpAndSettle();

      Future<Uint8List> paintGlow() async {
        final painter = tester
            .widget<CustomPaint>(
              find.descendant(
                of: find.byType(PageGlow),
                matching: find.byType(CustomPaint),
              ),
            )
            .painter!;
        final recorder = ui.PictureRecorder();
        painter.paint(Canvas(recorder), const Size(48, 96));
        final picture = recorder.endRecording();
        return (await tester.runAsync(() async {
          final image = await picture.toImage(48, 96);
          picture.dispose();
          final bytes = await image.toByteData();
          image.dispose();
          return bytes!.buffer.asUint8List();
        }))!;
      }

      final classic = await paintGlow();
      dynamicBackgroundV2.value = true;
      await tester.pump();
      final enhanced = await paintGlow();
      expect(enhanced, isNot(orderedEquals(classic)));
      await tester.pump(const Duration(seconds: 5));
      expect(await paintGlow(), isNot(orderedEquals(enhanced)));
      await tester.pumpWidget(const SizedBox());
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
  );
}
