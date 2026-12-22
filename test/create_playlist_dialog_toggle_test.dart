import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/utilities/playlist_dialogs.dart';

import 'support/app_harness.dart';

void main() {
  useAppSettings();

  testWidgets('mode toggle fades without darkening through black', (
    tester,
  ) async {
    await tester.pumpWidget(
      localizedApp(
        Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: FilledButton(
                onPressed: () => showCreatePlaylistDialog(context),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    // Every frame, each half of the toggle must be the selected color at
    // some alpha, never a darkened blend toward transparent black.
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    List<Color> toggleColors() => tester
        .widgetList<AnimatedContainer>(find.byType(AnimatedContainer))
        .map((c) => (c.decoration! as BoxDecoration).color!)
        .toList();

    final settled = toggleColors();
    final selectedColor = settled.firstWhere((c) => c.a == 1);

    await tester.tap(find.text('Custom'));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      for (final color in toggleColors()) {
        expect(
          color.withValues(alpha: 1),
          selectedColor,
          reason: 'toggle darkened mid-fade at frame $i: $color',
        );
      }
    }
    await tester.pumpAndSettle();
  });
}
