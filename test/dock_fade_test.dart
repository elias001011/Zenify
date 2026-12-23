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

  Future<Color Function(double x, double y)> show(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1000, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    addTearDown(() => compactDesktopPlayer.value = false);
    compactDesktopPlayer.value = true;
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
}
