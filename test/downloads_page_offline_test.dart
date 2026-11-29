import 'package:flutter_test/flutter_test.dart';
import 'package:musify/screens/downloads_page.dart';
import 'package:musify/services/download_manager.dart';
import 'package:musify/services/settings_manager.dart' show offlineMode;

import 'support/app_harness.dart';

void main() {
  useAppSettings(inMemory: true);

  setUp(() {
    DownloadManager.instance
      ..persist = false
      ..reset();
  });

  testWidgets('offline, failed downloads cannot be retried', (tester) async {
    addTearDown(() => offlineMode.value = false);
    final manager = DownloadManager.instance;
    manager.failed(manager.started({'ytid': 'a', 'title': 'A'}), 'network');

    await tester.pumpWidget(localizedApp(const DownloadsPage()));
    await tester.pump();
    expect(find.text('Retry all'), findsOneWidget);

    offlineMode.value = true;
    await tester.pump();
    expect(find.text('Retry all'), findsNothing);
    // The manager's idle timer.
    await tester.pump(const Duration(seconds: 4));
  });
}
