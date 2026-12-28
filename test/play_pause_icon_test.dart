import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/widgets/playback_icon_button.dart';

void main() {
  testWidgets('the static glyphs swap with no animation', (tester) async {
    for (final compact in [false, true]) {
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: PlayPauseIcon(
              playing: false,
              size: compact ? 22 : 48,
              color: Colors.red,
              compact: compact,
            ),
          ),
        ),
      );
      expect(
        find.byIcon(
          compact ? FluentIcons.play_16_filled : FluentIcons.play_24_filled,
        ),
        findsOneWidget,
      );
      expect(find.byType(AnimatedSwitcher), findsNothing);
      // The play glyph's painted bounds sit right of centre; the icon is
      // shifted left by the measured amount so it centres in its box.
      final transform = tester.widget<Transform>(find.byType(Transform));
      expect(
        transform.transform.getTranslation().x,
        closeTo(-(compact ? 22 * 0.094 : 48 * 0.059), 0.001),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: PlayPauseIcon(
              playing: true,
              size: compact ? 22 : 48,
              color: Colors.red,
              compact: compact,
            ),
          ),
        ),
      );
      // One pump, no settling: the bars are already there, unshifted.
      expect(
        find.byIcon(
          compact ? FluentIcons.pause_16_filled : FluentIcons.pause_24_filled,
        ),
        findsOneWidget,
      );
      expect(find.byType(Transform), findsNothing);
    }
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
              const PlayPauseIcon(
                playing: false,
                size: 22,
                color: Colors.red,
                compact: true,
              ),
              const PlayPauseIcon(playing: true, size: 30, color: Colors.red),
              SizedBox.square(
                dimension: 52,
                child: IconButton(
                  padding: EdgeInsets.zero,
                  iconSize: 48,
                  onPressed: () => taps++,
                  icon: const PlayPauseIcon(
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
      for (final icon in find.byType(PlayPauseIcon).evaluate())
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
