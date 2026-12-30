import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/localization/app_localizations.dart';
import 'package:musify/screens/settings_page.dart';
import 'package:musify/services/offline_downloads_service.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/widgets/custom_bar.dart';

import 'support/app_harness.dart';

const _checked = 'checked0001';
const _good = 'goodvideo01';
const _bad = 'badvideo001';
const _other = 'othervideo1';

Map<String, dynamic> _song(String ytid, {bool checked = false}) => {
  'ytid': ytid,
  'title': 'Song $ytid',
  if (checked) 'sponsorSegments': <Map<String, int>>[],
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useAppSettings(inMemory: true);

  final l10n = lookupAppLocalizations(const Locale('en'));

  setUp(() async {
    sponsorBlockSupport.value = true;
    offlineMode.value = false;
    userOfflineSongs.value = [];
    sponsorBlockPreparation.value = const SponsorBlockPreparationState();
    // Stored segments live in their own box now, so clearing the
    // downloads alone would leave earlier tests' songs checked.
    await Hive.box('sponsorBlockSegments').clear();
  });

  tearDown(() {
    cancelSponsorBlockPreparation();
    userOfflineSongs.value = [];
    sponsorBlockSupport.value = false;
    offlineMode.value = false;
    sponsorBlockPreparation.value = const SponsorBlockPreparationState();
  });

  Future<void> waitFor(bool Function() condition) async {
    for (var i = 0; i < 100 && !condition(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(condition(), isTrue);
  }

  test(
    'checks only unchecked downloads with a YouTube id, retries failures',
    () async {
      userOfflineSongs.value = [
        _song(_checked, checked: true),
        _song(_good),
        _song(_bad),
        _song('local:file1'),
        _song('short'),
        _song(_good),
      ];
      final asked = <String>[];
      var badFails = true;
      Future<void> prepare() => http.runWithClient(
        startSponsorBlockPreparation,
        () => MockClient((request) async {
          final id = request.url.queryParameters['videoID']!;
          asked.add(id);
          if (id == _bad && badFails) return http.Response('Error', 500);
          return http.Response('Not Found', 404);
        }),
      );

      expect(sponsorBlockUncheckedDownloads, 2);
      await prepare();

      // The checked song, the local file and the invalid id are never
      // asked; the failing song gets its two attempts.
      expect(asked, [_good, _bad, _bad]);
      var state = sponsorBlockPreparation.value;
      expect((state.checked, state.total, state.failed), (2, 3, 1));
      expect(state.running, isFalse);
      expect(getCachedSponsorBlockSegments(_good), isEmpty);
      expect(getCachedSponsorBlockSegments(_bad), isNull);

      // Retrying asks only the song that failed.
      badFails = false;
      asked.clear();
      await prepare();
      expect(asked, [_bad]);
      state = sponsorBlockPreparation.value;
      expect((state.checked, state.total, state.failed), (3, 3, 0));
    },
  );

  test('cancelling stops between songs and keeps the progress', () async {
    userOfflineSongs.value = [_song(_good), _song(_bad), _song(_other)];
    final asked = <String>[];
    final running = http.runWithClient(
      startSponsorBlockPreparation,
      () => MockClient((request) async {
        asked.add(request.url.queryParameters['videoID']!);
        return http.Response('Not Found', 404);
      }),
    );

    await waitFor(() => sponsorBlockPreparation.value.checked == 1);
    expect(sponsorBlockPreparation.value.running, isTrue);
    cancelSponsorBlockPreparation();
    await running;

    expect(asked, [_good]);
    final state = sponsorBlockPreparation.value;
    expect((state.checked, state.total, state.running), (1, 3, false));
    expect(getCachedSponsorBlockSegments(_good), isEmpty);
  });

  test('turning SponsorBlock off stops and keeps stored segments', () async {
    userOfflineSongs.value = [
      _song(_checked, checked: true),
      _song(_good),
      _song(_other),
    ];
    final asked = <String>[];
    final running = http.runWithClient(
      startSponsorBlockPreparation,
      () => MockClient((request) async {
        asked.add(request.url.queryParameters['videoID']!);
        return http.Response('Not Found', 404);
      }),
    );

    await waitFor(() => sponsorBlockPreparation.value.checked == 2);
    sponsorBlockSupport.value = false;
    await running;

    expect(asked, [_good]);
    expect(sponsorBlockPreparation.value.running, isFalse);
    expect(getCachedSponsorBlockSegments(_checked), isEmpty);
    expect(getCachedSponsorBlockSegments(_good), isEmpty);
    expect(getCachedSponsorBlockSegments(_other), isNull);
  });

  test('going offline stops the preparation', () async {
    userOfflineSongs.value = [_song(_good), _song(_other)];
    final asked = <String>[];
    final running = http.runWithClient(
      startSponsorBlockPreparation,
      () => MockClient((request) async {
        asked.add(request.url.queryParameters['videoID']!);
        return http.Response('Not Found', 404);
      }),
    );

    await waitFor(() => sponsorBlockPreparation.value.checked == 1);
    offlineMode.value = true;
    await running;

    expect(asked, [_good]);
    expect(sponsorBlockPreparation.value.running, isFalse);
    expect(getCachedSponsorBlockSegments(_other), isNull);
  });

  group('settings', () {
    Future<void> mount(WidgetTester tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(localizedApp(const SettingsPage()));
      await tester.pump();
      await tester.ensureVisible(find.text('SponsorBlock'));
      await tester.pumpAndSettle();
    }

    Finder sponsorSwitch() => find.descendant(
      of: find.byWidgetPredicate(
        (w) => w is CustomBar && w.tileName == 'SponsorBlock',
      ),
      matching: find.byType(Switch),
    );

    testWidgets('enabling offers preparation only with unchecked downloads', (
      tester,
    ) async {
      sponsorBlockSupport.value = false;
      userOfflineSongs.value = [
        _song(_checked, checked: true),
        _song(_good),
        _song(_other),
      ];
      await mount(tester);
      expect(find.text(l10n.sponsorBlockPreparation), findsNothing);

      await tester.tap(sponsorSwitch());
      await tester.pumpAndSettle();

      expect(find.text(l10n.sponsorBlockPrepareDialogTitle), findsOneWidget);
      expect(
        find.text(l10n.sponsorBlockPrepareDialogMessage(2)),
        findsOneWidget,
      );
      await tester.tap(find.text(l10n.cancel));
      await tester.pumpAndSettle();

      expect(find.text(l10n.sponsorBlockPreparation), findsOneWidget);
      expect(
        find.text(l10n.sponsorBlockPreparationProgress(1, 3)),
        findsOneWidget,
      );
      expect(find.text(l10n.sponsorBlockCheckRemaining), findsOneWidget);

      // Leaving the screen and coming back keeps the progress.
      await tester.pumpWidget(localizedApp(const SizedBox()));
      await mount(tester);
      expect(
        find.text(l10n.sponsorBlockPreparationProgress(1, 3)),
        findsOneWidget,
      );
      expect(find.text(l10n.sponsorBlockCheckRemaining), findsOneWidget);
    });

    testWidgets('enabling with everything checked offers nothing', (
      tester,
    ) async {
      sponsorBlockSupport.value = false;
      userOfflineSongs.value = [_song(_checked, checked: true)];
      await mount(tester);

      await tester.tap(sponsorSwitch());
      await tester.pumpAndSettle();

      expect(find.text(l10n.sponsorBlockPrepareDialogTitle), findsNothing);
      expect(
        find.text(l10n.sponsorBlockPreparationProgress(1, 1)),
        findsOneWidget,
      );
      expect(find.text(l10n.sponsorBlockCheckRemaining), findsNothing);
    });
  });
}
