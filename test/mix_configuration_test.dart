import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/services/moods/mix_engine.dart';
import 'package:musify/services/moods/moods_service.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/widgets/moods_row.dart';

import 'support/app_harness.dart';

void main() {
  useAppSettings(inMemory: true);

  testWidgets('the discovery choice is kept on Save and dropped on Cancel', (
    tester,
  ) async {
    offlineMode.value = false;
    moodsEnabled.value = true;
    await moodsService.setMixConfig(discovery: Discovery.balanced);
    await tester.pumpWidget(localizedApp(const Scaffold(body: MoodsRow())));
    await tester.tap(find.text('Tune'));
    await tester.pumpAndSettle();

    // Cancel keeps the old choice.
    await tester.tap(find.text('Fresh'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(moodsService.mixDiscovery, Discovery.balanced);

    await tester.tap(find.text('Tune'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Fresh'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(moodsService.mixDiscovery, Discovery.fresh);

    await tester.tap(find.text('Tune'));
    await tester.pumpAndSettle();
    final segments = tester.widget<SegmentedButton<Discovery>>(
      find.byType(SegmentedButton<Discovery>),
    );
    expect(segments.selected, {Discovery.fresh});
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await moodsService.setMixConfig(discovery: Discovery.balanced);
    // The dialog's genre reading has no network here; let its deadline
    // pass instead of leaving the worker's timer pending.
    await tester.pump(const Duration(minutes: 3));
  });
}
