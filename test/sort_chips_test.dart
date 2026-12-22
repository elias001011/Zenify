import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/widgets/sort_chips.dart';

enum _Filter { all, songs }

const _unselected = Color(0xFF262626);
const _selected = Color(0xFF4A4458);

Widget _app(_Filter current, ValueChanged<_Filter> onSelected) {
  return MaterialApp(
    theme: ThemeData(
      colorScheme: const ColorScheme.dark(
        surfaceContainerHigh: _unselected,
        secondaryContainer: _selected,
        onSecondaryContainer: Color(0xFFE8DEF8),
        onSurfaceVariant: Color(0xFFCAC4D0),
      ),
    ),
    home: Scaffold(
      body: SortChips<_Filter>(
        currentSortType: current,
        sortTypes: _Filter.values,
        sortTypeToString: (f) => f.name,
        onSelected: onSelected,
      ),
    ),
  );
}

/// The color the chip body is painted with right now, null when the chip
/// paints nothing and the page behind it shows through.
Color? _chipColor(WidgetTester tester, String label) {
  final ink = tester.widget<Ink>(
    find.descendant(
      of: find.widgetWithText(FilterChip, label),
      matching: find.byType(Ink),
    ),
  );
  return (ink.decoration! as ShapeDecoration).color;
}

void main() {
  testWidgets('deselecting a chip never paints it transparent', (tester) async {
    var current = _Filter.all;
    await tester.pumpWidget(
      StatefulBuilder(
        builder: (context, setState) =>
            _app(current, (f) => setState(() => current = f)),
      ),
    );
    expect(_chipColor(tester, 'all'), _selected);
    expect(_chipColor(tester, 'songs'), _unselected);

    await tester.tap(find.text('songs'));
    // Sample through the whole selection transition: the chip losing the
    // selection used to fade in from transparent, flashing the dark page
    // behind it.
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      expect(
        _chipColor(tester, 'all')?.a,
        1.0,
        reason: 'deselected chip went transparent at frame $i',
      );
      expect(
        _chipColor(tester, 'songs')?.a,
        1.0,
        reason: 'selected chip went transparent at frame $i',
      );
    }
    await tester.pumpAndSettle();
    expect(_chipColor(tester, 'all'), _unselected);
    expect(_chipColor(tester, 'songs'), _selected);
  });
}
