import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/utilities/flutter_toast.dart' show ToastInset;
import 'package:musify/widgets/overflow_menu_button.dart';

/// The song menu over the floating dock: it opens on the root navigator, so
/// nothing in the route knows the dock is there unless the button stops the
/// menu above it. 390 wide, like the phone in the report; the dock (mini
/// player + navigation) stands 128 tall with a 12 margin, so its top is at
/// 844 - 140 = 704.
void main() {
  const dockTop = 704.0;

  Future<void> show(
    WidgetTester tester, {
    required double buttonTop,
    required int items,
    void Function(String)? onSelected,
  }) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    ToastInset.bottom = 140;
    addTearDown(() => ToastInset.bottom = 0);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: Scaffold(
          body: Stack(
            children: [
              const Positioned(
                left: 12,
                right: 12,
                bottom: 12,
                height: 128,
                child: ColoredBox(key: Key('dock'), color: Color(0xFF333333)),
              ),
              Positioned(
                top: buttonTop,
                right: 12,
                child: OverflowMenuButton<String>(
                  onSelected: onSelected ?? (_) {},
                  itemBuilder: (_) => [
                    for (var i = 0; i < items; i++)
                      PopupMenuItem(value: 'item$i', child: Text('Item $i')),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.tap(find.byType(OverflowMenuButton<String>));
    await tester.pumpAndSettle();
  }

  // The last item's bottom plus the menu's own 8 of padding under it.
  double menuBottom(WidgetTester tester, int items) =>
      tester
          .getRect(
            find.ancestor(
              of: find.text('Item ${items - 1}'),
              matching: find.byType(PopupMenuItem<String>),
            ),
          )
          .bottom +
      8;

  testWidgets('a long song menu stops above the dock', (tester) async {
    await show(tester, buttonTop: 430, items: 10);

    expect(find.text('Item 9'), findsOneWidget);
    expect(menuBottom(tester, 10), lessThanOrEqualTo(dockTop - 12));
  });

  testWidgets('a short menu still opens at its button', (tester) async {
    await show(tester, buttonTop: 200, items: 3);

    // At the button, not pushed up by the dock it never reaches.
    expect(tester.getRect(find.text('Item 0')).top, closeTo(200 + 8, 24));
    expect(menuBottom(tester, 3), lessThan(dockTop));
  });

  testWidgets('a menu taller than the space above the dock scrolls there', (
    tester,
  ) async {
    await show(tester, buttonTop: 430, items: 20);

    // Capped to the space above the dock instead of running over it; the
    // rest scrolls inside the menu.
    final first = tester.getRect(
      find.ancestor(
        of: find.text('Item 0'),
        matching: find.byType(PopupMenuItem<String>),
      ),
    );
    expect(first.top, greaterThanOrEqualTo(8));
    expect(find.byType(Scrollable), findsWidgets);
    // The menu's scrolling surface, plus its padding, stops above the dock
    // even though the items inside run past it.
    expect(
      tester.getRect(find.byType(Scrollable).last).bottom + 8,
      lessThanOrEqualTo(dockTop - 12),
    );
  });

  testWidgets('choosing an item still reports it', (tester) async {
    String? chosen;
    await show(
      tester,
      buttonTop: 430,
      items: 10,
      onSelected: (value) => chosen = value,
    );

    await tester.tap(find.text('Item 9'));
    await tester.pumpAndSettle();

    expect(chosen, 'item9');
    expect(find.text('Item 9'), findsNothing);
  });
}
