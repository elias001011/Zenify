import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/main.dart' show audioHandler;
import 'package:musify/screens/library_page.dart';
import 'package:musify/services/common_services.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/widgets/spinner.dart';

import 'support/app_harness.dart';
import 'support/wave_test_handler.dart';

void main() {
  useAppSettings();
  testWidgets(
    'a failed added playlist does not refetch on every Library rebuild',
    (tester) async {
      audioHandler = WaveTestHandler();
      offlineMode.value = false;
      userPlaylists.value = ['PLdeletedOrPrivate'];
      addTearDown(() {
        userPlaylists.value = [];
        userLikedSongsList.value = [];
      });
      await tester.pumpWidget(localizedApp(const LibraryPage()));
      // The fetch fails in tests (no network), leaving the failed entry.
      for (var i = 0; i < 50; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        if (find.text('Failed playlist').evaluate().isNotEmpty) break;
      }
      expect(find.text('Failed playlist'), findsOneWidget);

      // An unrelated change rebuilds the Library; the section must keep
      // showing the failed entry instead of spinning and refetching.
      userLikedSongsList.value = [
        {'ytid': 'local:1', 'title': 'Song'},
      ];
      await tester.pump();
      expect(find.text('Failed playlist'), findsOneWidget);
      expect(find.byType(Spinner), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
