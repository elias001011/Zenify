import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/main.dart' show audioHandler;
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/download_manager.dart';
import 'package:musify/services/offline_downloads_service.dart';
import 'package:musify/services/settings_manager.dart' show offlineMode;
import 'package:musify/widgets/download_progress_icon.dart';
import 'package:musify/widgets/now_playing/player_actions.dart';
import 'package:rxdart/rxdart.dart';

import 'support/app_harness.dart';

class _Handler extends MusifyAudioHandler {
  @override
  Stream<List<Map>> get queueAsMapStream => BehaviorSubject.seeded(const []);
}

void main() {
  useAppSettings();

  setUp(() {
    audioHandler = _Handler();
    DownloadManager.instance
      ..persist = false
      ..reset();
  });

  Widget actions(String id) => localizedApp(
    Scaffold(
      body: PlayerActions(
        metadata: MediaItem(id: id, title: id, extras: {'ytid': id}),
        onPanel: (_) {},
      ),
    ),
  );

  Finder button() => find.ancestor(
    of: find.byTooltip('Make available offline'),
    matching: find.byType(IconButton),
  );

  testWidgets('the button shows the download of its own song, and only that', (
    tester,
  ) async {
    final manager = DownloadManager.instance;
    await tester.pumpWidget(actions('a'));
    await tester.pump();
    expect(find.byType(DownloadProgressIcon), findsNothing);
    expect(tester.widget<IconButton>(button()).onPressed, isNotNull);

    // Another song downloading changes nothing here.
    final other = manager.started({'ytid': 'b', 'title': 'B'});
    await tester.pump();
    expect(find.byType(DownloadProgressIcon), findsNothing);

    final entry = manager.queued({'ytid': 'a', 'title': 'A'});
    await tester.pump();
    expect(find.byType(DownloadProgressIcon), findsOneWidget);
    // Meanwhile it cancels the download.
    expect(find.byTooltip('Cancel download'), findsOneWidget);

    // The song changes under the same bar, and back: the button follows the
    // manager, not what it showed before.
    await tester.pumpWidget(actions('c'));
    await tester.pump();
    expect(find.byType(DownloadProgressIcon), findsNothing);
    await tester.pumpWidget(actions('a'));
    await tester.pump();
    expect(find.byType(DownloadProgressIcon), findsOneWidget);

    // It fails: the button is back to what it was, not stuck as downloaded.
    manager.failed(entry, 'network');
    await tester.pump();
    expect(find.byType(DownloadProgressIcon), findsNothing);
    expect(tester.widget<IconButton>(button()).onPressed, isNotNull);
    manager.finished(other);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('the tooltip says what the button does now', (tester) async {
    await tester.pumpWidget(actions('a'));
    await tester.pump();
    expect(find.byTooltip('Make available offline'), findsOneWidget);
    expect(find.byTooltip('Remove from offline'), findsNothing);

    userOfflineSongs.value = [
      {'ytid': 'a', 'title': 'A'},
    ];
    await tester.pumpWidget(actions('b'));
    await tester.pumpWidget(actions('a'));
    await tester.pump();
    expect(find.byTooltip('Remove from offline'), findsOneWidget);
    expect(find.byTooltip('Make available offline'), findsNothing);

    userOfflineSongs.value = [];
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('offline, a song that is not downloaded has no button', (
    tester,
  ) async {
    addTearDown(() => offlineMode.value = false);
    await tester.pumpWidget(actions('a'));
    await tester.pump();
    expect(find.byTooltip('Make available offline'), findsOneWidget);

    offlineMode.value = true;
    await tester.pump();
    expect(find.byTooltip('Make available offline'), findsNothing);
    expect(find.byTooltip('Remove from offline'), findsNothing);
  });

  testWidgets('pressed while its song downloads, it cancels the download', (
    tester,
  ) async {
    final manager = DownloadManager.instance;
    final gate = Completer<void>();
    var saved = false;
    final result = manager.download({'ytid': 'a', 'title': 'A'}, (
      song,
      onProgress,
    ) async {
      await gate.future;
      onProgress(0.5);
      saved = true;
    });
    await tester.pumpWidget(actions('a'));
    await tester.pump();

    await tester.tap(find.byTooltip('Cancel download'));
    gate.complete();
    expect(await tester.runAsync(() => result), isFalse);
    await tester.pump();
    expect(saved, isFalse);
    expect(find.byType(DownloadProgressIcon), findsNothing);
    expect(find.byTooltip('Make available offline'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });
}
