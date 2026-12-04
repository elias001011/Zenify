import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/services/artwork_colors.dart';
import 'package:musify/widgets/artwork_glow.dart';

void main() {
  const red = Color(0xFFFF0000);
  const blue = Color(0xFF0000FF);

  testWidgets('glows start clean and keep their state when reused', (
    tester,
  ) async {
    final colors = GlowColors(const TestVSync());
    addTearDown(colors.dispose);

    colors.update([null], red);
    expect(colors.colorAt(0)!.a, 0);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1300));
    expect(colors.colorAt(0), red);
    colors.update([null], red);
    expect(colors.colorAt(0), red);

    colors.update([null], blue);
    expect(colors.colorAt(0), red);

    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    final midway = colors.colorAt(0)!;
    expect(midway.r, greaterThan(0));
    expect(midway.b, greaterThan(0));

    await tester.pump(const Duration(milliseconds: 700));
    expect(colors.colorAt(0), blue);
  });

  testWidgets('a revisited cached page is immediately static', (tester) async {
    final first = GlowColors(const TestVSync(), cacheKey: 'cached-test-page')
      ..update([null], red);
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(first.reveal, 1);
    first.dispose();
    final revisited = GlowColors(
      const TestVSync(),
      cacheKey: 'cached-test-page',
    )..update([null], red);
    expect(revisited.reveal, 1);
    expect(revisited.colorAt(0), red);
    await tester.pump();
    expect(tester.binding.hasScheduledFrame, isFalse);
    revisited.dispose();
  });

  testWidgets('a cached page keeps its glow while retrying artwork', (
    tester,
  ) async {
    final dir = Directory.systemTemp.createTempSync('zenify_glow_reopen');
    addTearDown(() => dir.deleteSync(recursive: true));
    final art = File('${dir.path}/cover.png');
    const cacheKey = 'cached-page-with-missing-artwork';

    final first = GlowColors(const TestVSync(), cacheKey: cacheKey);
    await tester.runAsync(() async {
      first.update([art.path], red);
      expect(await ArtworkColors.of(art.path), isNull);
      await Future<void>.delayed(const Duration(milliseconds: 150));
    });
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(first.colorAt(0), red);
    first.dispose();

    final revisited = GlowColors(const TestVSync(), cacheKey: cacheKey);
    addTearDown(revisited.dispose);
    final artworkColor = await tester.runAsync(() async {
      final recorder = ui.PictureRecorder();
      Canvas(recorder).drawColor(blue, BlendMode.src);
      final picture = recorder.endRecording();
      final image = await picture.toImage(24, 24);
      picture.dispose();
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      await art.writeAsBytes(png!.buffer.asUint8List());

      revisited.update([art.path], red);
      expect(revisited.reveal, 1);
      expect(revisited.colorAt(0), red);
      final color = await ArtworkColors.of(art.path);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      return color;
    });
    expect(artworkColor, isNotNull);
    expect(revisited.colorAt(0), artworkColor);
    await tester.pump();
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('a glow that goes away fades out', (tester) async {
    final colors = GlowColors(const TestVSync());
    addTearDown(colors.dispose);

    colors.update([null, null], red);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1300));
    colors.update([null], red);
    expect(colors.colorAt(1)!.a, 1);

    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1300));
    expect(colors.colorAt(1), isNull);
    expect(colors.colorAt(0), red);
  });

  testWidgets('a reopened player keeps the previous artwork until the next '
      'palette arrives', (tester) async {
    final dir = Directory.systemTemp.createTempSync('zenify_player_palette');
    addTearDown(() => dir.deleteSync(recursive: true));
    final firstArt = File('${dir.path}/first.png');
    final secondArt = File('${dir.path}/second.png');
    const theme = Color(0xFFAA44BB);
    const cacheKey = 'player-with-remembered-artwork';
    final memory = GlowColorMemory();

    Future<void> writeArtwork(File file, Color color) async {
      final recorder = ui.PictureRecorder();
      Canvas(recorder).drawColor(color, BlendMode.src);
      final picture = recorder.endRecording();
      final image = await picture.toImage(24, 24);
      picture.dispose();
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      await file.writeAsBytes(png!.buffer.asUint8List());
    }

    final firstColor = await tester.runAsync(() async {
      await writeArtwork(firstArt, red);
      await writeArtwork(secondArt, blue);
      return ArtworkColors.of(firstArt.path);
    });
    expect(firstColor, isNotNull);
    final first = GlowColors(
      const TestVSync(),
      cacheKey: cacheKey,
      colorMemory: memory,
    )..update([firstArt.path], theme);
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(first.colorAt(0), firstColor);
    first.dispose();

    final reopened = GlowColors(
      const TestVSync(),
      cacheKey: cacheKey,
      colorMemory: memory,
    );
    addTearDown(reopened.dispose);
    final secondColor = await tester.runAsync(() async {
      expect(ArtworkColors.isCached(secondArt.path), isFalse);
      reopened
        ..held = true
        ..update([secondArt.path], theme);
      expect(reopened.colorAt(0), firstColor);
      reopened.held = false;
      final color = await ArtworkColors.of(secondArt.path);
      await Future<void>.delayed(const Duration(milliseconds: 180));
      return color;
    });
    expect(secondColor, isNotNull);
    expect(reopened.colorAt(0), firstColor);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    final halfway = reopened.colorAt(0);
    expect(halfway, isNot(firstColor));
    expect(halfway, isNot(secondColor));
    await tester.pump(const Duration(milliseconds: 700));
    expect(reopened.colorAt(0), secondColor);

    reopened.update([null], theme);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1300));
    expect(reopened.colorAt(0), theme);
  });

  testWidgets('reduced motion settles an in-progress transition', (
    tester,
  ) async {
    final colors = GlowColors(const TestVSync())..update([null], red);
    addTearDown(colors.dispose);

    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(colors.reveal, inExclusiveRange(0, 1));

    colors.reduceMotion = true;
    expect(colors.reveal, 1);
    expect(colors.colorAt(0), red);
    await tester.pump();
    expect(tester.binding.hasScheduledFrame, isFalse);

    colors.update([null], blue);
    expect(colors.colorAt(0), blue);
  });

  testWidgets('the glow expands once, not again for new colours', (
    tester,
  ) async {
    final colors = GlowColors(const TestVSync());
    addTearDown(colors.dispose);

    expect(colors.reveal, 0);
    colors.update([null], red);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 700));
    expect(colors.reveal, inExclusiveRange(0, 1));
    await tester.pump(const Duration(milliseconds: 800));
    expect(colors.reveal, 1);

    colors.update([null], blue);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(colors.reveal, 1);
    await tester.pump(const Duration(milliseconds: 1300));
  });

  testWidgets('a glow keeps its colour while the next one is read', (
    tester,
  ) async {
    final colors = GlowColors(const TestVSync());
    addTearDown(colors.dispose);

    colors.update([null], red);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1500));
    // A file that doesn't exist: reading it takes a while and finds nothing.
    colors.update(['/nonexistent/artwork.png'], red);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(colors.colorAt(0), red);
    await tester.pump(const Duration(milliseconds: 1500));
  });

  testWidgets(
    'suspending stops active frames and can resume a partial reveal',
    (tester) async {
      final colors = GlowColors(const TestVSync())..update([null], red);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(colors.reveal, inExclusiveRange(0, 1));
      colors.suspend();
      await tester.pump();
      expect(tester.binding.hasScheduledFrame, isFalse);
      final reveal = colors.reveal;
      await tester.pump(const Duration(seconds: 2));
      expect(colors.reveal, reveal);
      colors.update([null], red);
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      expect(colors.reveal, 1);
      expect(colors.colorAt(0), red);
      colors.dispose();
    },
  );

  testWidgets(
    'a failed artwork read retries when the same page updates again',
    (tester) async {
      late Directory dir;
      late File art;
      await tester.runAsync(() async {
        dir = await Directory.systemTemp.createTemp('zenify_glow_retry');
        art = File('${dir.path}/cover.png');
      });
      addTearDown(() => dir.deleteSync(recursive: true));

      final colors = GlowColors(const TestVSync());
      addTearDown(colors.dispose);

      // First update while the file is still missing: falls back to red.
      await tester.runAsync(() async {
        colors.update([art.path], red);
        await Future<void>.delayed(const Duration(milliseconds: 220));
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1500));
      expect(colors.colorAt(0), red);

      // The artwork arrives while the page is still open and updates again.
      await tester.runAsync(() async {
        final recorder = ui.PictureRecorder();
        Canvas(recorder).drawRect(
          const Rect.fromLTWH(0, 0, 24, 24),
          Paint()..color = const Color(0xFF0055FF),
        );
        final img = await recorder.endRecording().toImage(24, 24);
        final png = await img.toByteData(format: ui.ImageByteFormat.png);
        await art.writeAsBytes(png!.buffer.asUint8List());
        colors.update([art.path], red);
        for (var i = 0; i < 5; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          await tester.pump(const Duration(milliseconds: 50));
        }
      });
      await tester.pump(const Duration(milliseconds: 1500));
      expect(colors.colorAt(0), isNot(red));
    },
  );
}
