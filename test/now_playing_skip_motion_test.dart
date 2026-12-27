import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/main.dart' show audioHandler;
import 'package:musify/screens/now_playing_page.dart';
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/widgets/now_playing/now_playing_artwork.dart';

import 'support/app_harness.dart';

MediaItem _song(String id) => MediaItem(
  id: id,
  title: 'Song $id',
  artist: 'Artist $id',
  duration: const Duration(minutes: 3),
  extras: {'ytid': 'ytid_$id'},
);

class _Handler extends MusifyAudioHandler {
  _Handler() {
    queue.add([_song('a'), _song('b')]);
  }
  @override
  Stream<List<Map>> get queueAsMapStream => Stream.value([
    {'ytid': 'ytid_a', 'title': 'Song a', 'artist': 'Artist a'},
    {'ytid': 'ytid_b', 'title': 'Song b', 'artist': 'Artist b'},
  ]);
  @override
  bool get hasNext => true;
  @override
  bool get hasPrevious => true;

  @override
  Future<void> skipToNext({bool playWhenReady = true}) async {
    mediaItem.add(_song('b'));
  }

  @override
  Future<void> skipToPrevious({bool playWhenReady = true}) async {
    mediaItem.add(_song('a'));
  }
}

Widget _app(Widget child) => localizedApp(child);

void main() {
  late Directory dir;
  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('zenify_skip_motion');
    Hive.init(dir.path);
    for (final box in ['settings', 'user', 'userNoBackup', 'cache']) {
      await Hive.openBox(box, bytes: Uint8List(0));
    }
  });
  tearDownAll(() async {
    await Hive.close();
    await dir.delete(recursive: true);
  });

  Future<void> pumpPlayer(WidgetTester tester) async {
    audioHandler = _Handler();
    showPlayerVisualizer.value = false;
    audioHandler.mediaItem.add(_song('a'));
    await tester.pumpWidget(_app(const NowPlayingPage()));
    await tester.pump(const Duration(milliseconds: 1600));
  }

  Future<void> disposePlayer(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 30));
    debugDefaultTargetPlatformOverride = null;
  }

  Finder artwork() => find.byType(NowPlayingArtwork);

  /// The horizontal offsets, in pixels, of the covers that are moving.
  List<double> coverShifts(WidgetTester tester) => [
    for (final t in tester.widgetList<Transform>(
      find.descendant(of: artwork(), matching: find.byType(Transform)),
    ))
      t.transform.getTranslation().x,
  ].where((dx) => dx != 0).toList();

  testWidgets('a phone slides the cover forward on next and back on previous', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await pumpPlayer(tester);

    await tester.tap(find.byIcon(FluentIcons.next_24_filled));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    final forward = coverShifts(tester);
    expect(forward.any((dx) => dx > 0), isTrue);
    expect(forward.any((dx) => dx < 0), isTrue);

    await tester.pump(const Duration(milliseconds: 500));
    expect(
      coverShifts(tester).every((dx) => dx == 0 || dx.abs() < 1e-9),
      isTrue,
    );

    await tester.tap(find.byIcon(FluentIcons.previous_24_filled));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    final back = coverShifts(tester);
    expect(back.any((dx) => dx < 0), isTrue);
    expect(back.any((dx) => dx > 0), isTrue);

    await disposePlayer(tester);
  });

  testWidgets('the cover slide decelerates into place', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await pumpPlayer(tester);

    double shiftOf(String id) {
      final transform = tester.widget<Transform>(
        find
            .ancestor(
              of: find.byKey(ValueKey(id)),
              matching: find.byType(Transform),
            )
            .first,
      );
      return transform.transform.getTranslation().x;
    }

    await tester.tap(find.byIcon(FluentIcons.next_24_filled));
    await tester.pump();
    // A quarter into the 300 ms slide the entering cover, a screen width
    // out at the start, is already more than halfway in; linear motion
    // would still be three quarters out.
    await tester.pump(const Duration(milliseconds: 75));
    final width = tester.view.physicalSize.width;
    expect(shiftOf('b'), greaterThan(0));
    expect(shiftOf('b'), lessThan(width * 0.55));
    await tester.pump(const Duration(milliseconds: 75));
    expect(shiftOf('b'), lessThan(width * 0.25));

    await disposePlayer(tester);
  });

  testWidgets(
    'skipping back before a forward skip finishes keeps the first cover leaving left',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      await pumpPlayer(tester);

      // Track 'a' starts leaving to the left (dx < 0) as 'b' enters from the right.
      await tester.tap(find.byIcon(FluentIcons.next_24_filled));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      double shiftOf(String id) {
        final key = find.byKey(ValueKey(id));
        final transform = tester.widget<Transform>(
          find.ancestor(of: key, matching: find.byType(Transform)).first,
        );
        return transform.transform.getTranslation().x;
      }

      expect(shiftOf('a'), lessThan(0));

      // Before the 300 ms slide ends, skip back to a third track 'c'.
      skipDirection = -1;
      audioHandler.mediaItem.add(_song('c'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Track 'a' was already leaving to the left and must not jump to the right.
      expect(shiftOf('a'), lessThan(0));

      await disposePlayer(tester);
    },
  );

  testWidgets('repeat wraps while both previous covers keep moving smoothly', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await pumpPlayer(tester);
    final first = tester.element(find.byKey(const ValueKey('a')));

    double shiftOf(Element cover) {
      late Transform slide;
      cover.visitAncestorElements((ancestor) {
        if (ancestor.widget case final Transform transform) {
          slide = transform;
          return false;
        }
        return true;
      });
      return slide.transform.getTranslation().x;
    }

    await tester.tap(find.byIcon(FluentIcons.next_24_filled));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    final second = tester.element(find.byKey(const ValueKey('b')));
    final firstOffset = shiftOf(first);
    final secondOffset = shiftOf(second);
    expect(firstOffset, lessThan(0));
    expect(secondOffset, greaterThan(0));

    // Another forward skip wraps the two-track queue to A again.
    skipDirection = 1;
    audioHandler.mediaItem.add(_song('a'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(shiftOf(first), lessThan(firstOffset));
    expect(shiftOf(second), greaterThan(secondOffset));
    expect(find.byKey(const ValueKey('a')), findsNWidgets(2));
    await disposePlayer(tester);
  });

  testWidgets('opening lyrics keeps the same cover, never reloading it', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    tester.view.physicalSize = const Size(420, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await pumpPlayer(tester);
    // No artwork: the default Zenify cover Elias saw loading mid-animation.
    final cover = tester.element(find.byKey(const ValueKey('a')));

    await tester.tap(find.byTooltip('Lyrics'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.element(find.byKey(const ValueKey('a'))), same(cover));

    await tester.pump(const Duration(milliseconds: 700));
    await tester.tap(find.byTooltip('Lyrics'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.element(find.byKey(const ValueKey('a'))), same(cover));

    await disposePlayer(tester);
  });

  testWidgets('opening lyrics mid-slide drops the leaving cover at once', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    tester.view.physicalSize = const Size(420, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await pumpPlayer(tester);

    await tester.tap(find.byIcon(FluentIcons.next_24_filled));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byKey(const ValueKey('a')), findsOneWidget);

    await tester.tap(find.byTooltip('Lyrics'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.byKey(const ValueKey('a')), findsNothing);
    expect(find.byKey(const ValueKey('b')), findsOneWidget);

    await disposePlayer(tester);
  });

  for (final panel in ['Lyrics', 'Queue']) {
    testWidgets('a phone keeps the small cover still on a skip ($panel open)', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      tester.view.physicalSize = const Size(420, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await pumpPlayer(tester);
      await tester.tap(find.byTooltip(panel));
      await tester.pump(const Duration(milliseconds: 700));

      await tester.tap(find.byIcon(FluentIcons.next_24_filled));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      expect(audioHandler.mediaItem.value?.extras?['ytid'], 'ytid_b');
      expect(coverShifts(tester), isEmpty);

      // Closed again, the cover slides as before.
      await tester.tap(find.byTooltip(panel));
      await tester.pump(const Duration(milliseconds: 700));
      await tester.tap(find.byIcon(FluentIcons.previous_24_filled));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      expect(coverShifts(tester), isNotEmpty);

      await disposePlayer(tester);
    });
  }

  testWidgets('desktop changes the cover without sliding it', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    await pumpPlayer(tester);

    await tester.tap(find.byIcon(FluentIcons.next_24_filled));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    expect(audioHandler.mediaItem.value?.extras?['ytid'], 'ytid_b');
    expect(coverShifts(tester), isEmpty);

    await disposePlayer(tester);
  });

  testWidgets('the cover tilts after the mouse on desktop only', (
    tester,
  ) async {
    Finder tilt() =>
        find.descendant(of: artwork(), matching: find.byType(MouseRegion));
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    await pumpPlayer(tester);
    final onDesktop = tilt().evaluate().length;
    await disposePlayer(tester);

    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await pumpPlayer(tester);
    expect(tilt().evaluate().length, lessThan(onDesktop));
    await disposePlayer(tester);
  });

  testWidgets('the skip icon leans the way it skips', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await pumpPlayer(tester);

    double leanOf(IconData icon) {
      final transforms = tester.widgetList<Transform>(
        find.ancestor(of: find.byIcon(icon), matching: find.byType(Transform)),
      );
      return transforms
          .map((t) => t.transform.getTranslation().x)
          .reduce((a, b) => a.abs() > b.abs() ? a : b);
    }

    await tester.tap(find.byIcon(FluentIcons.next_24_filled));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(leanOf(FluentIcons.next_24_filled), greaterThan(0));

    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byIcon(FluentIcons.previous_24_filled));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(leanOf(FluentIcons.previous_24_filled), lessThan(0));

    await disposePlayer(tester);
  });
}
