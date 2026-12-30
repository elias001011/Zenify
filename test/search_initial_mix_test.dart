import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/screens/search_page.dart';
import 'package:musify/services/common_services.dart';
import 'package:musify/services/offline_downloads_service.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/widgets/floating_surface.dart';

import 'support/app_harness.dart';

/// The first card of a search is worked out from the library alone, before
/// the online results land: "Cold Play" with Coldplay in the library is the
/// artist at once, never the winter mood a word of it names.
void main() {
  useAppSettings(inMemory: true);

  setUp(() {
    offlineMode.value = false;
    moodsEnabled.value = true;
    userLikedSongsList.value = [];
    userOfflineSongs.value = [];
    searchHistoryNotifier.value = [];
  });
  tearDown(() {
    moodsEnabled.value = false;
    userLikedPlaylists.value = [];
  });

  final field = find.descendant(
    of: find.byType(FloatingSurface),
    matching: find.byType(TextField),
  );

  testWidgets('a library artist spelled with a space wins at once', (
    tester,
  ) async {
    userLikedPlaylists.value = [
      {'ytid': 'UCColdplay', 'title': 'Coldplay', 'isArtist': true},
    ];
    await tester.pumpWidget(localizedApp(const SearchPage()));
    await tester.pumpAndSettle();
    await tester.enterText(field, 'Cold Play');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pump();

    expect(find.text('Coldplay mix'), findsOneWidget);
    expect(find.text('Cold Play mix'), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 20));
  });

  testWidgets('without the artist, the mood waits for the online results', (
    tester,
  ) async {
    userLikedPlaylists.value = [];
    await tester.pumpWidget(localizedApp(const SearchPage()));
    await tester.pumpAndSettle();
    await tester.enterText(field, 'Cold Play');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pump();

    // No card yet: the online artist search may still name Coldplay.
    expect(find.text('Cold Play mix'), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 20));
  });
}
