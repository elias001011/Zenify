import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/localization/app_localizations.dart';
import 'package:musify/services/download_manager.dart';
import 'package:musify/services/io_service.dart';
import 'package:musify/services/keyboard_shortcuts_manager.dart';
import 'package:musify/services/router_service.dart';
import 'package:musify/utilities/flutter_toast.dart';
import 'package:musify/widgets/desktop_settings_section.dart';

import 'support/app_harness.dart';

void main() {
  useAppSettings(inMemory: true);

  late Directory folder;
  setUp(() async {
    folder = await Directory.systemTemp.createTemp('zenify_move_downloads');
    applicationDirPath = '${folder.path}/default';
    downloadsDirPath = '${folder.path}/custom';
    await Hive.box('userNoBackup').put('downloadsDirectory', downloadsDirPath);
  });

  tearDown(() async => folder.delete(recursive: true));

  testWidgets('the move finishes after Alt+Left closes the progress dialog', (
    tester,
  ) async {
    final router = GoRouter(
      navigatorKey: NavigationManager.parentNavigatorKey,
      routes: [
        GoRoute(
          path: '/',
          builder: (_, _) => const Scaffold(
            body: SingleChildScrollView(child: DesktopSettingsSection()),
          ),
        ),
      ],
    );
    NavigationManager.router = router;
    addTearDown(router.dispose);
    await tester.pumpWidget(
      MaterialApp.router(
        routerConfig: router,
        scaffoldMessengerKey: toastMessengerKey,
        locale: const Locale('en'),
        localizationsDelegates: const [
          AppLocalizations.delegate,
          ...GlobalMaterialLocalizations.delegates,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (_, child) => GlobalShortcuts(child: child!),
      ),
    );

    await tester.tap(find.text('Downloads folder'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Use default location'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Confirm'));
    await tester.pump();

    final moving = find.text('Moving your downloads...');
    final manager = DownloadManager.instance;
    expect(moving, findsOneWidget);
    expect(manager.storageBusy, isTrue);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.pump(const Duration(seconds: 1));
    expect(moving, findsNothing);

    // Give the filesystem real time to answer while pumping the test clock.
    for (var i = 0; manager.storageBusy && i < 200; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    expect(manager.storageBusy, isFalse);
    expect(tester.takeException(), isNull);
    expect(downloadsDirPath, applicationDirPath);
    expect(find.byType(DesktopSettingsSection), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
  }, variant: const TargetPlatformVariant({TargetPlatform.linux}));
}
