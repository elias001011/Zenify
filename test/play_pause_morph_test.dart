import 'dart:typed_data';

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/widgets/playback_icon_button.dart';

/// The icon alone on transparency, so its painted coverage can be counted.
Widget _icon({
  required bool playing,
  double size = 48,
  bool compact = false,
  bool reducedMotion = false,
}) => MaterialApp(
  home: MediaQuery(
    data: MediaQueryData(disableAnimations: reducedMotion),
    child: Center(
      child: RepaintBoundary(
        key: const ValueKey('morph'),
        child: PlayPauseMorphIcon(
          playing: playing,
          size: size,
          color: Colors.red,
          compact: compact,
        ),
      ),
    ),
  ),
);

/// How much of the icon box is painted, the painted bounds as fractions of
/// the box, and whether the point at the given fractions of the box is.
Future<({double coverage, Rect bounds, bool Function(double, double) painted})>
_paint(WidgetTester tester) async {
  late ByteData bytes;
  late int width;
  await tester.runAsync(() async {
    final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.byKey(const ValueKey('morph')),
    );
    final image = await boundary.toImage();
    width = image.width;
    bytes = (await image.toByteData())!;
    image.dispose();
  });
  bool painted(double x, double y) {
    final px = (x * width).floor().clamp(0, width - 1);
    final py = (y * width).floor().clamp(0, width - 1);
    return bytes.getUint8((py * width + px) * 4 + 3) > 128;
  }

  var count = 0;
  var minX = width, minY = width, maxX = -1, maxY = -1;
  for (var y = 0; y < width; y++) {
    for (var x = 0; x < width; x++) {
      if (bytes.getUint8((y * width + x) * 4 + 3) <= 128) continue;
      count++;
      if (x < minX) minX = x;
      if (y < minY) minY = y;
      if (x > maxX) maxX = x;
      if (y > maxY) maxY = y;
    }
  }
  return (
    coverage: count / (width * width),
    bounds: Rect.fromLTRB(
      minX / width,
      minY / width,
      (maxX + 1) / width,
      (maxY + 1) / width,
    ),
    painted: painted,
  );
}

void main() {
  testWidgets('the ends are the Fluent triangle and bars', (tester) async {
    await tester.pumpWidget(_icon(playing: false));
    final play = await _paint(tester);
    // The triangle: solid through the middle, empty at the corners and
    // past its tip.
    expect(play.painted(0.3, 0.5), isTrue);
    expect(play.painted(0.82, 0.5), isTrue);
    expect(play.painted(0.3, 0.16), isFalse);
    expect(play.painted(0.87, 0.5), isFalse);
    expect(play.painted(0.18, 0.5), isTrue);
    expect(play.painted(0.14, 0.5), isFalse);
    // The slanted edges run straight through where the two halves meet:
    // no notch or shoulder at the seam.
    expect(play.painted(0.38, 0.26), isTrue);
    expect(play.painted(0.41, 0.285), isTrue);
    expect(play.painted(0.38, 0.74), isTrue);
    expect(play.painted(0.41, 0.715), isTrue);

    await tester.pumpWidget(_icon(playing: true));
    await tester.pump(const Duration(milliseconds: 200));
    final pause = await _paint(tester);
    // The bars: solid where they stand, empty in the gap and where the
    // tip was.
    expect(pause.painted(0.3, 0.5), isTrue);
    expect(pause.painted(0.3, 0.16), isTrue);
    expect(pause.painted(0.5, 0.5), isFalse);
    expect(pause.painted(0.85, 0.5), isFalse);
    expect(pause.painted(0.18, 0.5), isTrue);
    // The bars carry more ink than the triangle, as the glyphs do.
    expect(pause.coverage, greaterThan(play.coverage));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the compact ends keep the heavier 16 proportions', (
    tester,
  ) async {
    await tester.pumpWidget(_icon(playing: false, size: 22, compact: true));
    final play = await _paint(tester);
    expect(play.painted(0.3, 0.5), isTrue);
    expect(play.painted(0.18, 0.5), isTrue);
    expect(play.painted(0.1, 0.5), isFalse);
    expect(play.painted(0.75, 0.5), isTrue);
    expect(play.painted(0.87, 0.5), isFalse);

    await tester.pumpWidget(_icon(playing: true, size: 22, compact: true));
    await tester.pump(const Duration(milliseconds: 200));
    final pause = await _paint(tester);
    // The 16 bars stand wider apart than the 24 ones.
    expect(pause.painted(0.18, 0.5), isTrue);
    expect(pause.painted(0.82, 0.5), isTrue);
    expect(pause.painted(0.5, 0.5), isFalse);
    expect(pause.coverage, greaterThan(play.coverage));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('both ends sit centred in the box, like the skip icons', (
    tester,
  ) async {
    // The Fluent play glyph's own bounds sit right of centre (its left edge
    // leaves a wider gap than its tip), while the pause bars and the skip
    // glyphs beside it are centred: shown as measured, the triangle hangs
    // right of the button and drifts left as it morphs. Both ends, in both
    // glyph sets, must paint centred, with the same centre.
    for (final (size, compact, tolerance) in [
      (48.0, false, 0.015),
      (22.0, true, 0.025),
    ]) {
      await tester.pumpWidget(
        _icon(playing: false, size: size, compact: compact),
      );
      final play = await _paint(tester);
      await tester.pumpWidget(
        _icon(playing: true, size: size, compact: compact),
      );
      await tester.pump(const Duration(milliseconds: 200));
      final pause = await _paint(tester);
      for (final (name, end) in [('play', play), ('pause', pause)]) {
        expect(
          end.bounds.center.dx,
          closeTo(0.5, tolerance),
          reason:
              '$name (compact: $compact) bounds ${end.bounds} '
              'centre ${end.bounds.center.dx}',
        );
        expect(end.bounds.center.dy, closeTo(0.5, tolerance));
      }
      expect(
        play.bounds.center.dx,
        closeTo(pause.bounds.center.dx, tolerance),
        reason: 'the morph must not drift sideways (compact: $compact)',
      );
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('midway is one shape between the ends, done at 170', (
    tester,
  ) async {
    await tester.pumpWidget(_icon(playing: false));
    final play = await _paint(tester);

    await tester.pumpWidget(_icon(playing: true));
    // One icon the whole way: no second glyph ghosting through it.
    expect(find.byType(PlayPauseMorphIcon), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(PlayPauseMorphIcon),
        matching: find.byType(Icon),
      ),
      findsNothing,
    );
    await tester.pump(const Duration(milliseconds: 60));
    final midway = await _paint(tester);
    expect(midway.coverage, greaterThan(play.coverage));

    await tester.pump(const Duration(milliseconds: 60));
    final late = await _paint(tester);
    expect(late.coverage, greaterThan(midway.coverage));

    // Settled by 170, and the way back takes the same.
    await tester.pump(const Duration(milliseconds: 60));
    final pause = await _paint(tester);
    expect(late.coverage, lessThan(pause.coverage));
    await tester.pumpWidget(_icon(playing: false));
    await tester.pump(const Duration(milliseconds: 180));
    final back = await _paint(tester);
    expect(back.coverage, closeTo(play.coverage, 0.01));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('reduced motion lands on the end at once', (tester) async {
    await tester.pumpWidget(_icon(playing: false, reducedMotion: true));
    final play = await _paint(tester);
    await tester.pumpWidget(_icon(playing: true, reducedMotion: true));
    await tester.pump();
    final pause = await _paint(tester);
    expect(pause.painted(0.5, 0.5), isFalse);
    expect(pause.coverage, greaterThan(play.coverage));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the sizes it is used at, and the touch area around it', (
    tester,
  ) async {
    var taps = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              // The mini player's, the dock's and the phone player's.
              const PlayPauseMorphIcon(
                playing: false,
                size: 22,
                color: Colors.red,
                compact: true,
              ),
              const PlayPauseMorphIcon(
                playing: true,
                size: 30,
                color: Colors.red,
              ),
              SizedBox.square(
                dimension: 52,
                child: IconButton(
                  padding: EdgeInsets.zero,
                  iconSize: 48,
                  onPressed: () => taps++,
                  icon: const PlayPauseMorphIcon(
                    playing: false,
                    size: 48,
                    color: Colors.red,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    final sizes = [
      for (final icon in find.byType(PlayPauseMorphIcon).evaluate())
        tester.getSize(find.byWidget(icon.widget)),
    ];
    expect(sizes, [const Size(22, 22), const Size(30, 30), const Size(48, 48)]);
    // The button keeps its whole box, edge included.
    final button = tester.getRect(find.byType(IconButton));
    expect(button.size, const Size(52, 52));
    await tester.tapAt(button.topLeft + const Offset(2, 2));
    expect(taps, 1);
    await tester.pumpWidget(const SizedBox());
  });
}
