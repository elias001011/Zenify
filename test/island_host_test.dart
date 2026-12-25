import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/localization/app_localizations.dart';
import 'package:musify/main.dart' show audioHandler;
import 'package:musify/screens/bottom_navigation_page.dart';
import 'package:musify/screens/search_page.dart';
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/router_service.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/widgets/floating_island.dart';
import 'package:musify/widgets/floating_surface.dart';
import 'package:musify/widgets/overflow_menu_button.dart';

import 'support/app_harness.dart';

/// The one island over the pages of the shell, with the app's own shell,
/// transitions and search page.
void main() {
  useAppSettings(inMemory: true);

  final header = GlobalKey();
  late final GoRouter router;
  var filter = '';
  var underIslandTaps = 0;

  setUp(() {
    filter = '';
    underIslandTaps = 0;
    offlineMode.value = false;
    searchHistoryNotifier.value = ['Blue hour'];
  });

  GoRoute page(
    String path,
    Widget child, {
    List<RouteBase> routes = const [],
  }) => GoRoute(
    path: path,
    routes: routes,
    pageBuilder: (context, state) =>
        NavigationManager.getPage(state: state, child: child),
  );

  Widget songs() => IslandScaffold(
    title: 'Liked songs',
    headerTitleKey: header,
    onFilter: (query) => filter = query,
    body: ListView(
      padding: const EdgeInsets.only(top: 100),
      children: [
        Text('Header', key: header),
        for (var i = 0; i < 40; i++) SizedBox(height: 40, child: Text('$i')),
      ],
    ),
  );

  GoRouter buildRouter() => GoRouter(
    initialLocation: '/home',
    routes: [
      StatefulShellRoute.indexedStack(
        pageBuilder: (context, state, shell) => NavigationManager.getPage(
          state: state,
          child: BottomNavigationPage(child: shell),
        ),
        branches: [
          StatefulShellBranch(
            routes: [
              page(
                '/home',
                const IslandScaffold(title: 'Zenify', body: Text('Home')),
                routes: [
                  page(
                    'recap',
                    const IslandScaffold(
                      title: 'Time machine and more',
                      body: Text('Recap'),
                    ),
                  ),
                ],
              ),
            ],
          ),
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/search',
                pageBuilder: (context, state) =>
                    NavigationManager.getSearchPage(
                      state: state,
                      child: SearchPage(
                        initialQuery: state.uri.queryParameters['q'],
                        autofocus: state.uri.queryParameters['focus'] == '1',
                      ),
                    ),
              ),
            ],
          ),
          StatefulShellBranch(
            routes: [
              page(
                '/library',
                IslandScaffold(
                  title: 'Library',
                  globalSearch: false,
                  body: Center(
                    child: OverflowMenuButton<int>(
                      onSelected: (_) {},
                      itemBuilder: (_) => const [
                        PopupMenuItem(value: 1, child: Text('Item')),
                      ],
                    ),
                  ),
                ),
                routes: [page('songs', songs())],
              ),
            ],
          ),
          StatefulShellBranch(
            routes: [
              page(
                '/settings',
                const IslandScaffold(title: 'Settings', body: Text('Set')),
                routes: [
                  page(
                    'license',
                    IslandHidden(
                      // Under where the island floats, so a tap there can
                      // tell whether a fading island still takes it.
                      child: Align(
                        alignment: Alignment.topLeft,
                        child: SizedBox(
                          width: 360,
                          height: 56,
                          child: TextButton(
                            onPressed: () => underIslandTaps++,
                            child: const Text('Licenses'),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
          StatefulShellBranch(
            routes: [
              page(
                '/downloads',
                const IslandScaffold(title: 'Downloads', body: Text('Down')),
              ),
            ],
          ),
        ],
      ),
    ],
  );

  setUpAll(() async {
    // Title widths come out wrong without the island's font.
    final font = FontLoader('paytoneOne')
      ..addFont(rootBundle.load('assets/fonts/paytone/PaytoneOne-Regular.ttf'));
    await font.load();
    audioHandler = MusifyAudioHandler();
    router = NavigationManager.router = buildRouter();
  });

  Future<void> pumpApp(
    WidgetTester tester, {
    Size size = const Size(384, 832),
    TextDirection textDirection = TextDirection.ltr,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    router.go('/home');
    await tester.pumpWidget(
      MaterialApp.router(
        routerConfig: router,
        locale: const Locale('en'),
        localizationsDelegates: const [
          AppLocalizations.delegate,
          ...GlobalMaterialLocalizations.delegates,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (context, child) =>
            Directionality(textDirection: textDirection, child: child!),
      ),
    );
    await tester.pumpAndSettle();
  }

  // The shell's island: the first page island would be a second one.
  final island = find.byWidgetPredicate(
    (widget) =>
        widget is FloatingSurface &&
        widget.borderRadius == const BorderRadius.all(Radius.circular(22)),
  );
  Rect rect(WidgetTester tester) => tester.getRect(island);
  Finder title(String text) =>
      find.descendant(of: island, matching: find.text(text));

  /// Pumps the island's resize, checking that there is only one island, that
  /// it does not leave its place and that it never turns back.
  Future<void> resizes(WidgetTester tester, {required bool grows}) async {
    var last = rect(tester);
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      expect(island, findsOneWidget);
      final now = rect(tester);
      expect(now.topLeft, last.topLeft);
      expect(now.height, 44);
      expect(
        now.width,
        grows
            ? greaterThanOrEqualTo(last.width)
            : lessThanOrEqualTo(last.width),
      );
      last = now;
    }
  }

  testWidgets('one island stretches from page to page, and rests', (
    tester,
  ) async {
    await pumpApp(tester);
    final home = rect(tester);
    expect(title('Zenify'), findsOneWidget);
    expect(find.byTooltip('Back'), findsNothing);
    final page = tester.getTopLeft(find.text('Home'));

    router.go('/home/recap');
    await tester.pump();
    expect(rect(tester), home, reason: 'no jump on the first frame');
    await resizes(tester, grows: true);
    await tester.pumpAndSettle();
    final recap = rect(tester);
    expect(recap.width, greaterThan(home.width + 50));
    expect(title('Zenify'), findsNothing);
    expect(title('Time machine and more'), findsOneWidget);
    expect(tester.getTopLeft(find.text('Recap')), page);
    expect(tester.binding.hasScheduledFrame, isFalse);

    // The search button stays inside the moving edge.
    await tester.tap(find.byTooltip('Back'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 60));
    expect(rect(tester).width, inExclusiveRange(home.width, recap.width));
    expect(
      rect(tester).right - tester.getRect(find.byTooltip('Search')).right,
      6,
    );
    await tester.pumpAndSettle();
    expect(rect(tester), home);
    expect(title('Zenify'), findsOneWidget);
    expect(find.byTooltip('Back'), findsNothing);
  });

  testWidgets(
    'search grows from the island and shrinks into it, keyboard after',
    (tester) async {
      await pumpApp(tester);
      final home = rect(tester);
      await tester.tap(find.byTooltip('Search'));
      await tester.pump();
      expect(rect(tester), home);
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 100));
      expect(rect(tester).width, inExclusiveRange(home.width, 360));
      final phone = defaultTargetPlatform == TargetPlatform.android;
      expect(tester.testTextInput.isVisible, !phone);
      await resizes(tester, grows: true);
      await tester.pumpAndSettle();
      expect(rect(tester).width, 360);
      expect(tester.testTextInput.isVisible, isTrue);
      expect(find.text('Blue hour'), findsOneWidget);

      await tester.tap(find.byTooltip('Back'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      expect(tester.testTextInput.isVisible, isFalse);
      await resizes(tester, grows: false);
      await tester.pumpAndSettle();
      expect(rect(tester), home);
      expect(find.byType(SearchPage), findsNothing);
      expect(find.byType(TextField), findsNothing);
      expect(tester.takeException(), isNull);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.linux,
    }),
  );

  testWidgets('a title fades into an empty island, never over another text', (
    tester,
  ) async {
    // No Opacity over the title is full strength, with no tween running.
    double opacity(String text) {
      final fade = find.ancestor(
        of: title(text),
        matching: find.byType(Opacity),
      );
      return fade.evaluate().isEmpty
          ? 1
          : tester.widget<Opacity>(fade.first).opacity;
    }

    Finder tweens() => find.descendant(
      of: island,
      matching: find.byType(TweenAnimationBuilder<double>),
    );
    // The page fills the island one frame after it is built.
    Future<void> open(String path) async {
      router.go(path);
      await tester.pump();
      await tester.pump();
    }

    await pumpApp(tester);
    await open('/library');
    expect(opacity('Library'), 1, reason: 'title to title');
    expect(tweens(), findsNothing, reason: 'a suppressed fade does not run');
    await open('/home/recap');
    expect(opacity('Time machine and more'), 1, reason: 'title to title');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Back'));
    await tester.pump();
    await tester.pump();
    expect(opacity('Zenify'), 1, reason: 'back to a title');
    await tester.pumpAndSettle();
    await open('/search');
    await tester.pumpAndSettle();
    await open('/home');
    expect(opacity('Zenify'), 1, reason: 'the search field is text too');
    expect(tweens(), findsNothing, reason: 'nor after the search field');

    // Liked songs shows no title until its header scrolls away.
    await open('/library/songs');
    await tester.pumpAndSettle();
    expect(title('Liked songs'), findsNothing);
    await open('/library');
    expect(opacity('Library'), 0, reason: 'nothing to title');
    await tester.pump(const Duration(milliseconds: 60));
    expect(opacity('Library'), inExclusiveRange(0, 1));
    await tester.pumpAndSettle();
    expect(opacity('Library'), 1);
    await open('/library/songs');
    await tester.pumpAndSettle();
    await tester.drag(find.byType(ListView), const Offset(0, -200));
    for (var i = 0; i < 20 && title('Liked songs').evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    expect(opacity('Liked songs'), lessThan(1), reason: 'scrolled in');
    await tester.pumpAndSettle();
    expect(opacity('Liked songs'), 1);
  });

  testWidgets('each tab keeps its page in the island', (tester) async {
    await pumpApp(tester);
    router.go('/home/recap');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Library'));
    await tester.pumpAndSettle();
    expect(title('Library'), findsOneWidget);
    expect(find.byTooltip('Back'), findsNothing);
    expect(find.byTooltip('Search'), findsNothing);
    router.go('/library/songs');
    await tester.pumpAndSettle();
    expect(find.byTooltip('Back'), findsOneWidget);

    await tester.tap(find.byTooltip('Home'));
    await tester.pumpAndSettle();
    expect(title('Time machine and more'), findsOneWidget);
    // The open tab again: back to its first page.
    await tester.tap(find.byTooltip('Home'));
    await tester.pumpAndSettle();
    expect(title('Zenify'), findsOneWidget);
    expect(find.byTooltip('Back'), findsNothing);

    // Back in the other tab, its Back leaves its own page.
    await tester.tap(find.byTooltip('Library'));
    await tester.pumpAndSettle();
    expect(find.text('Header'), findsOneWidget);
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    expect(find.text('Header'), findsNothing);
    expect(title('Library'), findsOneWidget);
  });

  testWidgets('an open filter survives the search page and other tabs', (
    tester,
  ) async {
    globalSearchOnEnter.value = true;
    await pumpApp(tester);
    await tester.tap(find.byTooltip('Library'));
    await tester.pumpAndSettle();
    router.go('/library/songs');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Search'));
    await tester.pumpAndSettle();
    expect(tester.testTextInput.isVisible, isTrue);
    await tester.enterText(find.byType(TextField), 'sea');
    expect(filter, 'sea');

    // Field to field: the island keeps its shape.
    final field = rect(tester);
    await tester.testTextInput.receiveAction(TextInputAction.search);
    for (var i = 0; i < 16; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      expect(rect(tester), field);
    }
    await tester.pumpAndSettle();
    expect(find.byType(SearchPage), findsOneWidget);
    expect(find.widgetWithText(TextField, 'sea'), findsOneWidget);
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    expect(find.byType(SearchPage), findsNothing);
    expect(find.widgetWithText(TextField, 'sea'), findsOneWidget);
    expect(filter, 'sea');
    expect(tester.testTextInput.isVisible, isFalse);

    await tester.tap(find.byTooltip('Home'));
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    await tester.tap(find.byTooltip('Library'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextField, 'sea'), findsOneWidget);

    // Back closes the filter first, then leaves the page.
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(filter, '');
    expect(find.byType(TextField), findsNothing);
    expect(find.text('Header'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Header'), findsNothing);
    expect(title('Library'), findsOneWidget);
  });

  testWidgets('the title follows the scroll, and is back with its page', (
    tester,
  ) async {
    await pumpApp(tester);
    await tester.tap(find.byTooltip('Library'));
    await tester.pumpAndSettle();
    router.go('/library/songs');
    await tester.pumpAndSettle();
    final compact = rect(tester).width;
    expect(title('Liked songs'), findsNothing);

    await tester.drag(find.byType(ListView), const Offset(0, -200));
    await tester.pump();
    await resizes(tester, grows: true);
    await tester.pumpAndSettle();
    expect(title('Liked songs'), findsOneWidget);
    final wide = rect(tester).width;
    expect(wide, greaterThan(compact + 50));

    await tester.tap(find.byTooltip('Home'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Library'));
    await tester.pumpAndSettle();
    expect(title('Liked songs'), findsOneWidget);
    expect(rect(tester).width, wide);

    await tester.drag(find.byType(ListView), const Offset(0, 300));
    await tester.pumpAndSettle();
    expect(rect(tester).width, compact);
  });

  Future<void> backGesture(WidgetTester tester, String call, [double? at]) =>
      tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'flutter/backgesture',
        const StandardMethodCodec().encodeMethodCall(
          MethodCall(
            call,
            at == null
                ? null
                : {
                    'touchOffset': [5.0, 300.0],
                    'progress': at,
                    'swipeEdge': 0,
                  },
          ),
        ),
        (_) {},
      );

  testWidgets('the island waits for the back gesture to be decided', (
    tester,
  ) async {
    await pumpApp(tester);
    Navigator.of(tester.element(find.text('Home'))).push(
      MaterialPageRoute<void>(
        builder: (_) =>
            const IslandScaffold(title: 'Review', body: Text('Pushed')),
      ),
    );
    await tester.pumpAndSettle();
    final review = rect(tester);

    for (final end in ['cancelBackGesture', 'commitBackGesture']) {
      await backGesture(tester, 'startBackGesture', 0);
      await tester.pump();
      for (final at in [0.2, 0.5, 0.8]) {
        await backGesture(tester, 'updateBackGestureProgress', at);
        await tester.pump(const Duration(milliseconds: 16));
        expect(rect(tester), review);
        expect(title('Review'), findsOneWidget);
      }
      await backGesture(tester, end);
      await tester.pumpAndSettle();
      final cancelled = end == 'cancelBackGesture';
      expect(find.text('Pushed'), cancelled ? findsOneWidget : findsNothing);
      expect(title(cancelled ? 'Review' : 'Zenify'), findsOneWidget);
    }
    expect(find.byTooltip('Back'), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('offline takes the search button away and brings it back', (
    tester,
  ) async {
    await pumpApp(tester);
    final online = rect(tester).width;
    offlineMode.value = true;
    await tester.pump();
    await resizes(tester, grows: false);
    await tester.pumpAndSettle();
    expect(find.byTooltip('Search'), findsNothing);
    expect(rect(tester).width, online - 48);
    // A page filter works offline.
    router.go('/library/songs');
    await tester.pumpAndSettle();
    expect(find.byTooltip('Search'), findsOneWidget);
    router.go('/home');
    await tester.pumpAndSettle();
    offlineMode.value = false;
    await tester.pumpAndSettle();
    expect(rect(tester).width, online);
  });

  testWidgets('pages with no island, and pages outside the tabs', (
    tester,
  ) async {
    await pumpApp(tester);
    await tester.tap(find.byTooltip('Settings'));
    await tester.pumpAndSettle();
    router.go('/settings/license');
    await tester.pumpAndSettle();
    expect(island, findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pump();
    await tester.pump();
    // The island was empty, so its title fades in like any other.
    final fade = find.ancestor(
      of: title('Settings'),
      matching: find.byType(Opacity),
    );
    expect(fade, findsOneWidget, reason: 'back from an empty island');
    expect(tester.widget<Opacity>(fade).opacity, lessThan(1));
    await tester.pump(const Duration(milliseconds: 60));
    expect(tester.widget<Opacity>(fade).opacity, inExclusiveRange(0, 1));
    await tester.pumpAndSettle();
    expect(title('Settings'), findsOneWidget);
    expect(fade, findsNothing, reason: 'faded in, and the tween is done');

    // Outside the tabs, over them: its own island.
    Navigator.of(tester.element(find.text('Set')), rootNavigator: true).push(
      MaterialPageRoute<void>(
        builder: (_) => const IslandScaffold(title: 'Out', body: Text('Over')),
      ),
    );
    await tester.pumpAndSettle();
    expect(island, findsOneWidget);
    expect(title('Out'), findsOneWidget);
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    expect(find.text('Over'), findsNothing);
    expect(title('Settings'), findsOneWidget);
  });

  testWidgets('the island fades out and in for a page with none', (
    tester,
  ) async {
    // The opacity of each island copy, outgoing ones first.
    List<double> opacities() => [
      for (final element in island.evaluate())
        () {
          var opacity = 1.0;
          element.visitAncestorElements((ancestor) {
            if (ancestor.widget case final FadeTransition fade) {
              opacity = fade.opacity.value;
              return false;
            }
            return true;
          });
          return opacity;
        }(),
    ];
    Finder titleFade() =>
        find.ancestor(of: title('Settings'), matching: find.byType(Opacity));
    // The page fills the island one frame after it is built.
    Future<void> open(String path) async {
      router.go(path);
      await tester.pump();
      await tester.pump();
    }

    await pumpApp(tester);
    await open('/settings');
    await tester.pumpAndSettle();
    final search = tester.getCenter(find.byTooltip('Search'));

    // Out: still there while it fades, gone once the fade is done, and
    // the fading copy takes no tap meant for the page under it.
    await open('/settings/license');
    expect(island, findsOneWidget, reason: 'fading out, not popped out');
    await tester.pump(const Duration(milliseconds: 50));
    final fading = opacities().single;
    expect(fading, inExclusiveRange(0, 1));
    await tester.tapAt(search);
    await tester.pump();
    expect(underIslandTaps, 1, reason: 'the tap reaches the page');
    expect(find.byType(SearchPage), findsNothing);
    await tester.pump(const Duration(milliseconds: 60));
    expect(opacities().single, lessThan(fading));
    await tester.pump(const Duration(milliseconds: 100));
    expect(island, findsNothing, reason: 'gone at the end of the fade');
    await tester.pumpAndSettle();

    // Back in from empty: the island fades in, and so does its title,
    // as it does into any empty island.
    await tester.binding.handlePopRoute();
    await tester.pump();
    await tester.pump();
    expect(island, findsOneWidget);
    await tester.pump(const Duration(milliseconds: 60));
    expect(opacities().single, inExclusiveRange(0, 1));
    expect(titleFade(), findsOneWidget, reason: 'empty to title fades');
    await tester.pumpAndSettle();
    expect(opacities().single, 1);
    expect(titleFade(), findsNothing);

    // Back during the fade out: the two copies crossfade and the title
    // is there at once, its text never having left the island.
    await open('/settings/license');
    await tester.pump(const Duration(milliseconds: 50));
    expect(opacities().single, inExclusiveRange(0, 1));
    await tester.binding.handlePopRoute();
    await tester.pump();
    await tester.pump();
    expect(island, findsNWidgets(2), reason: 'outgoing and incoming');
    expect(titleFade(), findsNothing, reason: 'no title fade to blink');
    await tester.pump(const Duration(milliseconds: 50));
    expect(tester.takeException(), isNull);
    await tester.pumpAndSettle();
    expect(island, findsOneWidget);
    expect(title('Settings'), findsOneWidget);
    expect(opacities().single, 1);

    // In and out faster than the fade, over and over: no copy is left
    // behind, and no text claim either, so the title still fades into
    // the island once it has emptied for good.
    for (var i = 0; i < 4; i++) {
      await open('/settings/license');
      await tester.pump(const Duration(milliseconds: 30));
      await open('/settings');
      await tester.pump(const Duration(milliseconds: 30));
      expect(tester.takeException(), isNull);
    }
    await tester.pumpAndSettle();
    expect(island, findsOneWidget);
    expect(title('Settings'), findsOneWidget);
    await open('/settings/license');
    await tester.pumpAndSettle();
    expect(island, findsNothing);
    await open('/settings');
    expect(titleFade(), findsOneWidget, reason: 'no claim left behind');
    await tester.pumpAndSettle();
    expect(title('Settings'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the island fades beside the rail too', (tester) async {
    await pumpApp(tester, size: const Size(1280, 800));
    router.go('/settings');
    await tester.pumpAndSettle();
    expect(rect(tester).left, greaterThan(84));
    router.go('/settings/license');
    await tester.pump();
    await tester.pump();
    expect(island, findsOneWidget, reason: 'fading out on desktop');
    await tester.pump(const Duration(milliseconds: 50));
    final fade = find.ancestor(
      of: island,
      matching: find.byType(FadeTransition),
    );
    expect(
      tester.widget<FadeTransition>(fade.first).opacity.value,
      inExclusiveRange(0, 1),
    );
    await tester.pumpAndSettle();
    expect(island, findsNothing);
    router.go('/settings');
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(island, findsOneWidget, reason: 'fading in on desktop');
    await tester.pumpAndSettle();
    expect(title('Settings'), findsOneWidget);
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('a fading island with a field in it breaks nothing', (
    tester,
  ) async {
    await pumpApp(tester);
    // The search page goes, its controller and focus with it, while its
    // field is still fading out in the island.
    await tester.tap(find.byTooltip('Search'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'sea');
    router.go('/settings/license');
    await tester.pump();
    await tester.pump();
    expect(island, findsOneWidget, reason: 'the field fades out');
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pumpAndSettle();
    expect(island, findsNothing);
    expect(find.byType(TextField), findsNothing);
    expect(tester.testTextInput.isVisible, isFalse);
    expect(tester.takeException(), isNull);

    // A page filter left for a page with no island keeps its text for
    // the way back, claim and all.
    router.go('/library/songs');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Search'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'sea');
    router.go('/settings/license');
    await tester.pump();
    await tester.pump();
    expect(island, findsOneWidget, reason: 'the filter fades out');
    await tester.pumpAndSettle();
    expect(island, findsNothing);
    expect(tester.takeException(), isNull);
    router.go('/library/songs');
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextField, 'sea'), findsOneWidget);
    expect(filter, 'sea');
    expect(tester.takeException(), isNull);
  });

  testWidgets('a menu opens over the island; one left open keeps its page', (
    tester,
  ) async {
    await pumpApp(tester);
    await tester.tap(find.byTooltip('Library'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(OverflowMenuButton<int>));
    await tester.pumpAndSettle();
    expect(find.text('Item'), findsOneWidget);
    // The dock is under it too: a tap there only closes the menu.
    await tester.tap(find.byTooltip('Home'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(find.text('Item'), findsNothing);
    expect(title('Library'), findsOneWidget);
    // So does the system Back.
    await tester.tap(find.byType(OverflowMenuButton<int>));
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Item'), findsNothing);
    expect(title('Library'), findsOneWidget);

    // A route of the tab itself, with no page: the island stays its page's.
    showDialog<void>(
      context: tester.element(find.byType(OverflowMenuButton<int>)),
      useRootNavigator: false,
      builder: (_) => const Text('Dialog'),
    );
    await tester.pumpAndSettle();
    expect(title('Library'), findsOneWidget);
    await tester.tap(find.byTooltip('Home'));
    await tester.pumpAndSettle();
    expect(title('Zenify'), findsOneWidget);
    await tester.tap(find.byTooltip('Library'));
    await tester.pumpAndSettle();
    expect(find.text('Dialog'), findsOneWidget);
    expect(title('Library'), findsOneWidget);
  });

  testWidgets('leaving at any moment breaks nothing', (tester) async {
    await pumpApp(tester);
    // The search page torn down with its field focused and still growing.
    for (final wait in [0, 40, 400]) {
      await tester.tap(find.byTooltip('Search'));
      await tester.pump();
      await tester.pump(Duration(milliseconds: wait));
      router.go('/settings');
      await tester.pumpAndSettle();
      expect(title('Settings'), findsOneWidget);
      expect(tester.testTextInput.isVisible, isFalse);
      router.go('/home');
      await tester.pumpAndSettle();
      expect(title('Zenify'), findsOneWidget);
    }
    // In and out before the island settles.
    for (var i = 0; i < 4; i++) {
      router.go('/home/recap');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      router.go('/home');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
    }
    await tester.pumpAndSettle();
    expect(title('Zenify'), findsOneWidget);
    expect(island, findsOneWidget);
    // The filter opened and closed twice in a row.
    router.go('/library/songs');
    await tester.pumpAndSettle();
    for (var i = 0; i < 2; i++) {
      await tester.tap(find.byTooltip('Search'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      await tester.tap(find.byTooltip('Back').last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
    }
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    expect(find.text('Header'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('beside the rail, across window sizes and effects', (
    tester,
  ) async {
    await pumpApp(tester, size: const Size(1280, 800));
    final wide = rect(tester);
    expect(wide.left, greaterThan(84));
    router.go('/library/songs');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Search'));
    await tester.pumpAndSettle();
    expect(rect(tester).width, 480);
    await tester.enterText(find.byType(TextField), 'sea');

    // The rail becomes the dock: same page, same filter.
    tester.view.physicalSize = const Size(420, 800);
    await tester.pumpAndSettle();
    expect(rect(tester), const Rect.fromLTWH(12, 12, 396, 44));
    expect(find.widgetWithText(TextField, 'sea'), findsOneWidget);
    for (final effect in FloatingEffect.values) {
      floatingEffect.value = effect;
      await tester.pumpAndSettle();
      expect(rect(tester), const Rect.fromLTWH(12, 12, 396, 44));
      expect(find.widgetWithText(TextField, 'sea'), findsOneWidget);
      expect(
        find.descendant(of: island, matching: find.byType(BackdropFilter)),
        effect == FloatingEffect.blurred ? findsOneWidget : findsNothing,
      );
    }
    floatingEffect.value = FloatingEffect.solid;
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('right to left, and with reduced motion', (tester) async {
    await pumpApp(tester, textDirection: TextDirection.rtl);
    expect(rect(tester).left, 12);
    expect(
      tester.getRect(find.byTooltip('Search')).left - rect(tester).left,
      6,
    );
    router.go('/home/recap');
    await tester.pumpAndSettle();
    expect(
      rect(tester).right - tester.getRect(find.byTooltip('Back')).right,
      4,
    );

    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tester.tap(find.byTooltip('Back'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 16));
    final settled = rect(tester);
    await tester.pumpAndSettle();
    expect(rect(tester), settled);
    expect(title('Zenify'), findsOneWidget);
  });

  testWidgets('right to left, a crossfading island keeps its left edge', (
    tester,
  ) async {
    await pumpApp(tester, textDirection: TextDirection.rtl);
    // A wide filter island, fading out for a page with none.
    router.go('/library/songs');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Search'));
    await tester.pumpAndSettle();
    expect(rect(tester).left, 12);
    final wide = rect(tester).width;
    router.go('/settings/license');
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    // Back mid-fade: the narrower Settings island crossfades with the
    // wide copy on its way out, both anchored where the island sits.
    await tester.binding.handlePopRoute();
    await tester.pump();
    await tester.pump();
    expect(island, findsNWidgets(2), reason: 'outgoing and incoming');
    final copies = [
      for (final element in island.evaluate())
        tester.getRect(find.byWidget(element.widget)),
    ];
    expect(
      copies.map((copy) => copy.width).reduce((a, b) => a > b ? a : b),
      wide,
      reason: 'the wide copy is still there',
    );
    expect(
      copies.map((copy) => copy.width).reduce((a, b) => a < b ? a : b),
      lessThan(wide - 50),
      reason: 'and the incoming one is much narrower',
    );
    for (final copy in copies) {
      expect(copy.left, 12, reason: 'no copy shifted during the fade');
      expect(copy.top, 12);
    }
    await tester.pump(const Duration(milliseconds: 50));
    for (final element in island.evaluate()) {
      expect(tester.getRect(find.byWidget(element.widget)).left, 12);
    }
    await tester.pumpAndSettle();
    expect(island, findsOneWidget);
    expect(title('Settings'), findsOneWidget);
    expect(rect(tester).left, 12);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the player over the pages leaves the island alone', (
    tester,
  ) async {
    audioHandler.mediaItem.add(const MediaItem(id: 'a', title: 'Song'));
    addTearDown(() => audioHandler.mediaItem.add(null));
    await pumpApp(tester);
    final home = rect(tester);
    Navigator.of(
      tester.element(find.text('Home')),
      rootNavigator: true,
    ).push(MaterialPageRoute<void>(builder: (_) => const Text('Player')));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(rect(tester), home);
    expect(title('Zenify'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(rect(tester), home);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 30));
  });
}
