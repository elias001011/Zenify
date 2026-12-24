import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/localization/app_localizations.dart';
import 'package:musify/main.dart' show audioHandler;
import 'package:musify/screens/bottom_navigation_page.dart';
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/settings_manager.dart';

import 'support/app_harness.dart';

/// The fade under the narrow dock of a wide window, over a page of one colour.
void main() {
  useAppSettings(inMemory: true);

  final screen = GlobalKey();

  setUpAll(() => audioHandler = MusifyAudioHandler());

  Future<Color Function(double x, double y)> show(
    WidgetTester tester, {
    bool compact = true,
  }) async {
    tester.view.physicalSize = const Size(1000, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    addTearDown(() => compactDesktopPlayer.value = false);
    addTearDown(() => audioHandler.mediaItem.add(null));
    compactDesktopPlayer.value = compact;
    if (!compact) {
      // The desktop fade only stands behind the wide mini player.
      audioHandler.mediaItem.add(
        const MediaItem(
          id: 'song',
          title: 'A Song',
          artist: 'An Artist',
          duration: Duration(minutes: 3),
          extras: {'ytid': 'song'},
        ),
      );
    }
    await tester.pumpWidget(
      RepaintBoundary(
        key: screen,
        child: MaterialApp.router(
          theme: ThemeData.dark(),
          locale: const Locale('en'),
          localizationsDelegates: const [
            AppLocalizations.delegate,
            ...GlobalMaterialLocalizations.delegates,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          routerConfig: GoRouter(
            routes: [
              StatefulShellRoute.indexedStack(
                builder: (_, _, shell) => BottomNavigationPage(child: shell),
                branches: [
                  StatefulShellBranch(
                    routes: [
                      GoRoute(
                        path: '/',
                        builder: (_, _) => const ColoredBox(
                          color: Color(0xFFFF0000),
                          child: SizedBox.expand(),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
    final pixels = await tester.runAsync(() async {
      final boundary = screen.currentContext!.findRenderObject()!;
      final image = await (boundary as RenderRepaintBoundary).toImage();
      return image.toByteData();
    });
    return (x, y) {
      final offset = (y.toInt() * 1000 + x.toInt()) * 4;
      return Color.fromARGB(
        255,
        pixels!.getUint8(offset),
        pixels.getUint8(offset + 1),
        pixels.getUint8(offset + 2),
      );
    };
  }

  testWidgets('beside a narrow dock the fade goes on, with no hard edge', (
    tester,
  ) async {
    final pixel = await show(tester);
    for (final y in [620.0, 660.0, 695.0]) {
      expect(pixel(990, y).r, closeTo(pixel(436, y).r, 0.02), reason: 'at $y');
    }
    expect(pixel(990, 695).r, lessThan(0.3));
  });

  testWidgets('beside the rail the fade goes on, with no hard edge', (
    tester,
  ) async {
    final pixel = await show(tester, compact: false);
    // The rail ends at x=84 (12 margin + 72 wide) and the mini player
    // starts at x=96, so x=90 is fade alone. Left of the rail (x=6) and
    // below it (x=40, past its bottom at y=688) the same fade must show:
    // ended at the rail, it would cut the page in a hard line at x=84.
    for (final y in [620.0, 660.0, 695.0]) {
      expect(pixel(6, y).r, closeTo(pixel(90, y).r, 0.02), reason: 'at $y');
    }
    expect(pixel(40, 695).r, closeTo(pixel(90, 695).r, 0.02));
    expect(pixel(6, 695).r, lessThan(0.3));
  });
}
