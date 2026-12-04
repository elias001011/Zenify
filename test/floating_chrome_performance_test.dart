import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/screens/search_page.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/widgets/floating_surface.dart';

import 'support/app_harness.dart';

void main() {
  useAppSettings(inMemory: true);

  setUp(() {
    final previousEffect = floatingEffect.value;
    final wasOffline = offlineMode.value;
    addTearDown(() {
      floatingEffect.value = previousEffect;
      offlineMode.value = wasOffline;
    });
    floatingEffect.value = FloatingEffect.blurred;
    offlineMode.value = false;
  });

  testWidgets(
    'floating blur has one clip and uses a smaller Android radius',
    (tester) async {
      final surface = find.byType(FloatingSurface);
      await tester.pumpWidget(
        localizedApp(
          const Scaffold(
            body: FloatingSurface(child: SizedBox.square(dimension: 80)),
          ),
        ),
      );
      final filter = find.descendant(
        of: surface,
        matching: find.byType(BackdropFilter),
      );
      final clip = find.descendant(
        of: surface,
        matching: find.byType(ClipRRect),
      );
      final material = find.descendant(
        of: surface,
        matching: find.byType(Material),
      );

      final sigma = defaultTargetPlatform == TargetPlatform.android
          ? 7.0
          : 12.0;
      expect(
        tester.widget<BackdropFilter>(filter).filter,
        ui.ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
      );
      expect(clip, findsOneWidget);
      expect(tester.widget<Material>(material).clipBehavior, Clip.none);

      for (final effect in [FloatingEffect.solid, FloatingEffect.translucent]) {
        floatingEffect.value = effect;
        await tester.pumpAndSettle();
        expect(filter, findsNothing);
        expect(clip, findsNothing);
        expect(tester.widget<Material>(material).clipBehavior, Clip.antiAlias);
      }
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.linux,
    }),
  );

  testWidgets(
    'search has one floating backdrop and keeps its history above the keyboard',
    (tester) async {
      final previousHistory = searchHistoryNotifier.value;
      addTearDown(() => searchHistoryNotifier.value = previousHistory);
      searchHistoryNotifier.value = ['Night drive', 'Night moves'];
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(420, 600);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetViewInsets);
      await tester.pumpWidget(localizedApp(const SearchPage(autofocus: true)));
      await tester.pumpAndSettle();

      expect(find.byType(BackdropFilter), findsOneWidget);
      expect(find.text('Night drive'), findsOneWidget);

      const keyboardHeight = 490.0;
      tester.view.viewInsets = const FakeViewPadding(bottom: keyboardHeight);
      await tester.pumpAndSettle();
      final history = find.ancestor(
        of: find.text('Night drive'),
        matching: find.byType(SingleChildScrollView),
      );
      expect(history, findsOneWidget);
      expect(
        tester.getBottomLeft(history).dy,
        lessThanOrEqualTo(600 - keyboardHeight),
      );

      floatingEffect.value = FloatingEffect.translucent;
      await tester.pumpAndSettle();
      expect(find.byType(BackdropFilter), findsNothing);
      expect(find.byType(TextField), findsOneWidget);
    },
  );
}
