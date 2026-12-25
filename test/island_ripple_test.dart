import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/widgets/floating_island.dart';
import 'package:musify/widgets/floating_surface.dart';

import 'support/app_harness.dart';

void main() {
  useAppSettings();

  testWidgets('the touch ripple stays inside the island', (tester) async {
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final screen = GlobalKey();
    final controller = TextEditingController();
    final focusNode = FocusNode();
    addTearDown(controller.dispose);
    addTearDown(focusNode.dispose);
    await tester.pumpWidget(
      RepaintBoundary(
        key: screen,
        child: localizedApp(
          Theme(
            // The phone's stock splash, the one that leaks.
            data: ThemeData(splashFactory: InkSparkle.splashFactory),
            child: IslandScaffold(
              title: 'Search',
              pageSearch: IslandPageSearch(
                controller: controller,
                focusNode: focusNode,
                onSubmitted: (_) {},
              ),
              body: const ColoredBox(
                color: Color(0xFFFF0000),
                child: SizedBox.expand(),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 1));

    final island = tester.getRect(find.byType(FloatingSurface).first);
    final search = tester.getCenter(find.byTooltip('Search'));

    // A round button within the island, not stretched to its edges.
    final button = tester.getRect(
      find
          .descendant(
            of: find.ancestor(
              of: find.byTooltip('Search'),
              matching: find.byType(IconButton),
            ),
            matching: find.byType(Material),
          )
          .first,
    );
    expect(button.width, button.height);
    expect(button.top, greaterThan(island.top));
    expect(button.bottom, lessThan(island.bottom));

    Future<Color Function(double, double)> capture() async {
      final pixels = await tester.runAsync(() async {
        final boundary = screen.currentContext!.findRenderObject()!;
        final image = await (boundary as RenderRepaintBoundary).toImage();
        return image.toByteData();
      });
      return (x, y) {
        final offset = (y.toInt() * 800 + x.toInt()) * 4;
        return Color.fromARGB(
          255,
          pixels!.getUint8(offset),
          pixels.getUint8(offset + 1),
          pixels.getUint8(offset + 2),
        );
      };
    }

    final before = await capture();
    await tester.tapAt(search);
    for (var i = 0; i < 7; i++) {
      await tester.pump(const Duration(milliseconds: 30));
    }
    final during = await capture();

    // Above and below the island nothing changes: the ripple does not leak
    // past the island's shape. (The island's own shadow is there either way.)
    expect(
      during(search.dx, island.top - 2),
      before(search.dx, island.top - 2),
    );
    expect(
      during(search.dx, island.bottom + 2),
      before(search.dx, island.bottom + 2),
    );
    // Inside, the press still shows.
    expect(
      during(search.dx + 14, search.dy),
      isNot(before(search.dx + 14, search.dy)),
    );

    await tester.pump(const Duration(seconds: 1));
    await tester.pumpWidget(const SizedBox());
  });
}
