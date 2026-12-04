import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/screens/search_page.dart' show searchHistoryNotifier;
import 'package:musify/services/settings_manager.dart';
import 'package:musify/widgets/floating_island.dart';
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
    'floating search shares its backdrop and stays above the keyboard',
    (tester) async {
      final previousHistory = searchHistoryNotifier.value;
      addTearDown(() => searchHistoryNotifier.value = previousHistory);
      searchHistoryNotifier.value = [
        'Night drive',
        'Night moves',
        'Night lights',
        'Night walk',
        'Night shift',
      ];
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(420, 600);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetViewInsets);
      await tester.pumpWidget(
        localizedApp(const IslandScaffold(title: 'Home', body: SizedBox())),
      );
      await tester.tap(find.byTooltip('Search'));
      await tester.pumpAndSettle();
      final filters = tester
          .renderObjectList<RenderBackdropFilter>(find.byType(BackdropFilter))
          .toList();
      expect(filters, hasLength(2));
      expect(filters.first.backdropKey, isNotNull);
      expect(filters.first.backdropKey, same(filters.last.backdropKey));

      await tester.enterText(find.byType(TextField), 'night');
      await tester.pump();
      final history = find.byType(ListView);
      final builtHistory = tester.widget<ListView>(history);
      tester.widget<TextField>(find.byType(TextField)).controller!.selection =
          const TextSelection.collapsed(offset: 1);
      await tester.pump();
      expect(tester.widget<ListView>(history), same(builtHistory));

      const keyboardHeight = 490.0;
      tester.view.viewInsets = const FakeViewPadding(bottom: keyboardHeight);
      await tester.pumpAndSettle();
      expect(tester.getBottomLeft(history).dy, lessThan(600 - keyboardHeight));

      floatingEffect.value = FloatingEffect.translucent;
      await tester.pumpAndSettle();
      final surfaces = find.byType(FloatingSurface);
      expect(surfaces, findsNWidgets(2));
      double opacity(Finder surface) => tester
          .widget<Material>(
            find.descendant(of: surface, matching: find.byType(Material)).first,
          )
          .color!
          .a;
      final dark =
          Theme.of(tester.element(surfaces.first)).brightness ==
          Brightness.dark;
      expect(opacity(surfaces.first), closeTo(dark ? 0.95 : 0.96, 0.001));
      expect(opacity(surfaces.last), closeTo(dark ? 0.90 : 0.92, 0.001));
    },
  );
}
