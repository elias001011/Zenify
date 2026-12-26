import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/theme/app_themes.dart';
import 'package:musify/widgets/confirmation_dialog.dart';
import 'package:musify/widgets/dialog_parts.dart';
import 'package:musify/widgets/picker.dart';
import 'package:musify/widgets/rename_song_dialog.dart';

import 'support/app_harness.dart';

void main() {
  late BuildContext page;

  Future<void> mount(WidgetTester tester) async {
    await tester.pumpWidget(
      localizedApp(
        Builder(
          builder: (context) {
            page = context;
            return const Scaffold();
          },
        ),
      ),
    );
  }

  group('DialogCancel', () {
    testWidgets('closes the dialog and returns null', (tester) async {
      await mount(tester);
      var closed = false;
      String? result = 'still open';
      unawaited(
        showDialog<String>(
          context: page,
          builder: (_) => const AlertDialog(actions: [DialogCancel()]),
        ).then((value) {
          closed = true;
          result = value;
        }),
      );
      await tester.pumpAndSettle();
      expect(find.text('Cancel'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(closed, isTrue);
      expect(result, isNull);
      expect(find.byType(AlertDialog), findsNothing);
    });

    testWidgets('is the outlined button', (tester) async {
      await mount(tester);
      unawaited(
        showDialog<void>(
          context: page,
          builder: (_) => const AlertDialog(actions: [DialogCancel()]),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.widgetWithText(TextButton, 'Cancel'), findsNothing);
      expect(find.widgetWithText(OutlinedButton, 'Cancel'), findsOneWidget);
    });

    testWidgets('runs its own callback instead of closing', (tester) async {
      await mount(tester);
      var pressed = 0;
      unawaited(
        showDialog<void>(
          context: page,
          builder: (_) =>
              AlertDialog(actions: [DialogCancel(onPressed: () => pressed++)]),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(pressed, 1);
      expect(find.byType(AlertDialog), findsOneWidget);
    });
  });

  group('dialog buttons', () {
    RoundedRectangleBorder shapeOf(ButtonStyle? style) =>
        style!.shape!.resolve({})! as RoundedRectangleBorder;

    testWidgets('both are squared at radius 12, the secondary outlined', (
      tester,
    ) async {
      await mount(tester);
      final scheme = Theme.of(page).colorScheme;
      await tester.pumpWidget(
        localizedApp(
          Scaffold(
            body: Row(
              children: [
                DialogCancel(onPressed: () {}),
                DialogSecondary(label: 'No', onPressed: () {}),
                DialogConfirm(label: 'Yes', onPressed: () {}),
              ],
            ),
          ),
        ),
      );
      final outlined = tester
          .widgetList<OutlinedButton>(find.byType(OutlinedButton))
          .toList();
      expect(outlined, hasLength(2));
      for (final button in outlined) {
        expect(shapeOf(button.style).borderRadius, BorderRadius.circular(12));
        expect(button.style!.side!.resolve({})!.color, scheme.outline);
        expect(button.onPressed, isNotNull);
      }
      final filled = tester.widget<FilledButton>(find.byType(FilledButton));
      expect(shapeOf(filled.style).borderRadius, BorderRadius.circular(12));
      // No decorative icon beside the label.
      expect(find.byType(Icon), findsNothing);
    });

    testWidgets('a 360 wide phone leaves them 264 for one row', (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: getAppTheme(ColorScheme.fromSeed(seedColor: Colors.blue)),
          home: const AlertDialog(
            // "Cancelar" and "Criar pasta" take 248 with their gap.
            actions: [SizedBox(width: 120), SizedBox(width: 136)],
          ),
        ),
      );
      final boxes = find.descendant(
        of: find.byType(OverflowBar),
        matching: find.byType(SizedBox),
      );
      expect(
        tester.getTopLeft(boxes.at(0)).dy,
        tester.getTopLeft(boxes.at(1)).dy,
      );
      expect(
        tester.getTopLeft(boxes.at(1)).dx,
        greaterThan(tester.getTopRight(boxes.at(0)).dx),
      );
    });

    testWidgets('short labels share the 112 minimum, a long one grows', (
      tester,
    ) async {
      await mount(tester);
      await tester.pumpWidget(
        localizedApp(
          Scaffold(
            body: Row(
              children: [
                DialogSecondary(label: 'No', onPressed: () {}),
                DialogConfirm(label: 'Yes', onPressed: () {}),
                DialogCancel(onPressed: () {}),
              ],
            ),
          ),
        ),
      );
      // The test font is wider than the real one, so Cancel already passes
      // the minimum here; its style is what pins the shared floor.
      expect(
        tester.getSize(find.widgetWithText(OutlinedButton, 'No')).width,
        112,
      );
      expect(
        tester.getSize(find.widgetWithText(FilledButton, 'Yes')).width,
        112,
      );
      for (final button in tester.widgetList<OutlinedButton>(
        find.byType(OutlinedButton),
      )) {
        expect(button.style!.minimumSize!.resolve({}), const Size(112, 40));
      }
      expect(
        tester
            .widget<FilledButton>(find.byType(FilledButton))
            .style!
            .minimumSize!
            .resolve({}),
        const Size(112, 40),
      );

      // A long label keeps its natural width instead of matching its pair.
      await tester.pumpWidget(
        localizedApp(
          Scaffold(
            body: Row(
              children: [
                DialogSecondary(label: 'No', onPressed: () {}),
                DialogConfirm(label: 'Create the folder now', onPressed: () {}),
              ],
            ),
          ),
        ),
      );
      final short = tester.getSize(find.byType(OutlinedButton)).width;
      final long = tester.getSize(find.byType(FilledButton)).width;
      expect(short, 112);
      expect(long, greaterThan(short));
    });

    testWidgets('a long translation wraps on a 360 phone, also in RTL', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      for (final direction in TextDirection.values) {
        await tester.pumpWidget(
          localizedApp(
            Directionality(
              textDirection: direction,
              child: AlertDialog(
                actions: [
                  DialogSecondary(label: 'Abbrechen', onPressed: () {}),
                  DialogConfirm(
                    label: 'Wiedergabeliste erstellen',
                    onPressed: () {},
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: '$direction');
        final secondary = tester.getRect(find.byType(OutlinedButton));
        final confirm = tester.getRect(find.byType(FilledButton));
        // Neither is squeezed under the minimum nor past the dialog, and
        // the pair stacks instead of overflowing the row.
        expect(secondary.width, greaterThanOrEqualTo(112));
        expect(confirm.width, greaterThanOrEqualTo(112));
        expect(secondary.right, lessThanOrEqualTo(360));
        expect(confirm.right, lessThanOrEqualTo(360));
        expect(confirm.top, greaterThan(secondary.top), reason: '$direction');
      }
    });

    testWidgets('the picker leaves breathing room above its Cancel', (
      tester,
    ) async {
      await mount(tester);
      unawaited(
        showPicker<void>(
          page,
          title: 'Language',
          content: const SizedBox(
            key: ValueKey('picker-content'),
            height: 100,
            child: Text('content'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final gap =
          tester.getTopLeft(find.byType(OutlinedButton)).dy -
          tester.getBottomLeft(find.byKey(const ValueKey('picker-content'))).dy;
      expect(gap, inInclusiveRange(12, 16));
      expect(
        tester.getSize(find.byType(OutlinedButton)).width,
        greaterThanOrEqualTo(112),
      );
    });

    testWidgets('confirmation and rename share the same minimum', (
      tester,
    ) async {
      await mount(tester);
      final scheme = Theme.of(page).colorScheme;
      await tester.pumpWidget(
        localizedApp(
          ConfirmationDialog(
            submitMessage: 'OK',
            onCancel: () {},
            onSubmit: () {},
            isDangerous: true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.getSize(find.byType(FilledButton)).width, 112);
      final dangerous = tester.widget<FilledButton>(find.byType(FilledButton));
      expect(dangerous.style!.backgroundColor!.resolve({}), scheme.error);
      expect(dangerous.style!.minimumSize!.resolve({}), const Size(112, 40));

      await tester.pumpWidget(
        localizedApp(
          RenameSongDialog(
            currentTitle: 'Song',
            currentArtist: 'Artist',
            onRename: (_, _) {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<FilledButton>(find.byType(FilledButton))
            .style!
            .minimumSize!
            .resolve({}),
        const Size(112, 40),
      );
    });

    testWidgets('a null callback, or enabled false, disables them', (
      tester,
    ) async {
      await mount(tester);
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Row(
              children: [
                DialogSecondary(label: 'No'),
                DialogConfirm(label: 'Yes'),
              ],
            ),
          ),
        ),
      );
      expect(
        tester.widget<OutlinedButton>(find.byType(OutlinedButton)).onPressed,
        isNull,
      );
      expect(
        tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNull,
      );

      await tester.pumpWidget(
        localizedApp(const Scaffold(body: DialogCancel(enabled: false))),
      );
      expect(
        tester.widget<OutlinedButton>(find.byType(OutlinedButton)).onPressed,
        isNull,
      );
    });
  });

  group('DialogIconHeader', () {
    testWidgets('is a 56 circle in the primary or the secondary colours', (
      tester,
    ) async {
      await mount(tester);
      final scheme = Theme.of(page).colorScheme;
      for (final secondary in [false, true]) {
        await tester.pumpWidget(
          localizedApp(
            Scaffold(
              body: DialogIconHeader(icon: Icons.add, secondary: secondary),
            ),
          ),
        );
        final circle = tester.widget<Container>(find.byType(Container));
        final decoration = circle.decoration! as BoxDecoration;
        expect(decoration.shape, BoxShape.circle);
        expect(
          decoration.color,
          secondary ? scheme.secondaryContainer : scheme.primaryContainer,
        );
        expect(tester.getSize(find.byType(Container)), const Size(56, 56));
        final icon = tester.widget<Icon>(find.byType(Icon));
        expect(icon.color, secondary ? scheme.secondary : scheme.primary);
        expect(icon.size, secondary ? 28 : 32);
      }
    });
  });

  group('showNameDialog', () {
    final submitted = <String>[];

    Future<void> open(WidgetTester tester, {String initialName = ''}) async {
      await mount(tester);
      submitted.clear();
      unawaited(
        showNameDialog(
          page,
          icon: Icons.folder,
          title: 'Edit folder',
          label: 'Folder name',
          initialName: initialName,
          confirmLabel: 'Update',
          onSubmit: (dialogContext, name) {
            expect(dialogContext.mounted, isTrue);
            submitted.add(name);
          },
        ),
      );
      await tester.pumpAndSettle();
      // The confirm label stands alone: no decorative icon inflating it.
      expect(
        find.descendant(
          of: find.byType(FilledButton),
          matching: find.byType(Icon),
        ),
        findsNothing,
      );
    }

    testWidgets('starts with the name, and confirming hands it over trimmed', (
      tester,
    ) async {
      await open(tester, initialName: 'Rock');
      expect(find.text('Edit folder'), findsOneWidget);
      expect(find.text('Rock'), findsOneWidget);
      await tester.enterText(find.byType(TextFormField), '  Jazz and blues  ');
      await tester.tap(find.text('Update'));
      await tester.pumpAndSettle();
      expect(submitted, ['Jazz and blues']);
      expect(find.byType(AlertDialog), findsNothing);
    });

    testWidgets('confirming without a change hands over the starting name', (
      tester,
    ) async {
      await open(tester, initialName: 'Rock');
      await tester.tap(find.text('Update'));
      await tester.pumpAndSettle();
      expect(submitted, ['Rock']);
    });

    testWidgets('an empty name still closes it, and is refused by the caller', (
      tester,
    ) async {
      await open(tester, initialName: 'Rock');
      await tester.enterText(find.byType(TextFormField), '   ');
      await tester.tap(find.text('Update'));
      await tester.pumpAndSettle();
      expect(submitted, ['']);
      expect(find.byType(AlertDialog), findsNothing);
      // What the folder dialogs do with it: the manager refuses and says so.
      expect(
        renamePlaylistFolder('folder', submitted.single, page),
        page.l10n!.enterFolderName,
      );
    });

    testWidgets('Cancel closes it without handing anything over', (
      tester,
    ) async {
      await open(tester, initialName: 'Rock');
      await tester.enterText(find.byType(TextFormField), 'Other');
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(submitted, isEmpty);
      expect(find.byType(AlertDialog), findsNothing);
    });
  });
}
