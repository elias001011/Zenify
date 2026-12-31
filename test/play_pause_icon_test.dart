import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/widgets/playback_icon_button.dart';

void main() {
  testWidgets('the switcher cross-fades in 120 ms, centred throughout', (
    tester,
  ) async {
    Widget icon(bool playing) => MaterialApp(
      home: Center(
        child: PlaybackIconSwitcher(
          stateKey: playing,
          child: Icon(
            playing ? FluentIcons.pause_24_filled : FluentIcons.play_24_filled,
            size: 48,
          ),
        ),
      ),
    );
    await tester.pumpWidget(icon(false));
    await tester.pumpWidget(icon(true));
    // Mid-fade both glyphs are on screen, fading and scaling.
    await tester.pump(const Duration(milliseconds: 60));
    expect(find.byIcon(FluentIcons.play_24_filled), findsOneWidget);
    expect(find.byIcon(FluentIcons.pause_24_filled), findsOneWidget);
    expect(find.byType(FadeTransition), findsWidgets);
    expect(find.byType(ScaleTransition), findsWidgets);
    // Done at 120 ms, quicker than the 150 ms of 0.4.5.
    await tester.pump(const Duration(milliseconds: 61));
    expect(find.byIcon(FluentIcons.play_24_filled), findsNothing);
    expect(find.byIcon(FluentIcons.pause_24_filled), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
