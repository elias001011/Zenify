import 'dart:async';
import 'dart:io';

import 'package:dart_cast/dart_cast.dart';
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/localization/app_localizations.dart';
import 'package:musify/services/cast_manager.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/theme/app_themes.dart';
import 'package:musify/utilities/flutter_toast.dart' show toastMessengerKey;
import 'package:musify/widgets/cast_dialog.dart';
import 'package:musify/widgets/dialog_item.dart';
import 'package:musify/widgets/playlist_bar.dart';

import 'support/app_harness.dart';

/// The app at [locale] and [width], with the real theme: its dialog inset is
/// what leaves the button pair its room on a phone.
Future<BuildContext> _mount(
  WidgetTester tester, {
  required Locale locale,
  required double width,
  required Widget home,
}) async {
  tester.view.physicalSize = Size(width, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  // The test font is wider than a real one; at full size even short labels
  // wrap, which says nothing about a long translation on a phone.
  tester.platformDispatcher.textScaleFactorTestValue = 0.5;
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  late BuildContext page;
  await tester.pumpWidget(
    MaterialApp(
      scaffoldMessengerKey: toastMessengerKey,
      theme: getAppTheme(ColorScheme.fromSeed(seedColor: Colors.blue)),
      locale: locale,
      localizationsDelegates: const [
        AppLocalizations.delegate,
        ...GlobalMaterialLocalizations.delegates,
      ],
      supportedLocales: AppLocalizations.supportedLocales,
      home: Builder(
        builder: (context) {
          page = context;
          return home;
        },
      ),
    ),
  );
  await tester.pumpAndSettle();
  return page;
}

/// The two action buttons of the open dialog, in the order they were given.
List<Rect> _pair(WidgetTester tester) => [
  for (final button
      in find
          .descendant(
            of: find.byType(OverflowBar),
            matching: find.byWidgetPredicate(
              (widget) => widget is OutlinedButton || widget is FilledButton,
            ),
          )
          .evaluate())
    tester.getRect(find.byWidget(button.widget)),
];

void _expectPair(
  WidgetTester tester, {
  required bool rtl,
  required double contentBottom,
  bool wrapped = false,
}) {
  final pair = _pair(tester);
  expect(pair, hasLength(2));
  // The same height, 16 of air above them. A long pair on a 360 phone
  // wraps onto a second row instead of squeezing (the cast pair in
  // Portuguese measures 276 against the 264 one row leaves).
  expect(pair[0].height, pair[1].height);
  expect(pair[0].top - contentBottom, 16);
  if (wrapped) {
    expect(pair[1].top, pair[0].bottom);
  } else {
    expect(pair[0].top, pair[1].top);
    // The first button leads: left in LTR, right in RTL, with the 8 gap.
    final leading = rtl ? pair[1] : pair[0];
    final trailing = rtl ? pair[0] : pair[1];
    expect(trailing.left - leading.right, 8);
  }
  expect(tester.takeException(), isNull);
}

void main() {
  useAppSettings(inMemory: true);

  setUp(() {
    userPlaylistFolders.value = [
      {
        'id': 'f1',
        'name': 'Eine sehr lange Ordnerbezeichnung zum Testen',
        'playlists': [],
      },
    ];
    userCustomPlaylists.value = [
      {
        'ytid': 'p1',
        'title': 'Road trip',
        'source': 'user-created',
        'list': [],
      },
    ];
    // An active device opens the cast dialog without a scan.
    CastManager.activeDevice.value = CastDevice(
      id: 'tv',
      name: 'Sala de estar — televisão grande',
      protocol: CastProtocol.dlna,
      address: InternetAddress.loopbackIPv4,
      port: 1234,
    );
  });

  tearDown(() => CastManager.activeDevice.value = null);

  for (final width in [390.0, 360.0]) {
    for (final locale in [const Locale('pt'), const Locale('he')]) {
      testWidgets('cast actions breathe at $width in $locale', (tester) async {
        final page = await _mount(
          tester,
          locale: locale,
          width: width,
          home: const Scaffold(),
        );
        unawaited(showCastDialog(page));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);
        _expectPair(
          tester,
          rtl: locale.languageCode == 'he',
          wrapped: width == 360 && locale.languageCode == 'pt',
          contentBottom: tester
              .getRect(find.byType(SingleChildScrollView))
              .bottom,
        );
        Navigator.of(page).pop();
        await tester.pumpAndSettle();
      });

      testWidgets('move-to-folder actions breathe at $width in $locale', (
        tester,
      ) async {
        await _mount(
          tester,
          locale: locale,
          width: width,
          home: Scaffold(
            body: PlaylistBar(
              'Road trip',
              playlistId: 'p1',
              playlistData: const {
                'ytid': 'p1',
                'title': 'Road trip',
                'source': 'user-created',
                'list': [],
              },
            ),
          ),
        );
        await tester.tap(find.byIcon(FluentIcons.more_vertical_24_regular));
        await tester.pumpAndSettle();
        final move = locale.languageCode == 'he'
            ? 'העבר לתיקייה'
            : 'Mover para a pasta';
        await tester.tap(find.text(move));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);
        _expectPair(
          tester,
          rtl: locale.languageCode == 'he',
          contentBottom: tester.getRect(find.byType(DialogItem).last).bottom,
        );
      });
    }
  }
}
