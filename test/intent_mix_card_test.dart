import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/constants/app_constants.dart';
import 'package:musify/services/moods/search_intent.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/widgets/intent_mix_card.dart';

import 'support/app_harness.dart';

void main() {
  useAppSettings(inMemory: true);

  testWidgets('the mix cover follows the list artwork rule', (tester) async {
    moodsEnabled.value = true;
    offlineMode.value = false;
    addTearDown(() => moodsEnabled.value = false);
    await tester.pumpWidget(
      localizedApp(
        const Scaffold(
          body: IntentMixCard(
            mix: SearchMix(
              kind: SearchMixKind.query,
              title: 'night drive',
              // 1x1 transparent PNG.
              artwork:
                  'data:image/png;base64,'
                  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8Xw8AAwMCAO+ip1sAAAAASUVORK5CYII=',
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final clip = tester.widget<ClipRRect>(
      find.descendant(
        of: find.byType(IntentMixCard),
        matching: find.byType(ClipRRect),
      ),
    );
    expect(clip.borderRadius, BorderRadius.circular(commonBarArtworkRadius));
    expect(
      tester.getSize(find.byType(ClipRRect)),
      const Size(commonBarArtworkSize, commonBarArtworkSize),
    );
  });
}
