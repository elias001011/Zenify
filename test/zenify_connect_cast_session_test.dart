import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:dart_cast/dart_cast.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify/services/zenify_connect_cast_session.dart';
import 'package:musify/services/zenify_connect_service.dart';
import 'package:musify/utilities/mediaitem.dart';

import 'support/app_harness.dart';

class _Transport implements ZenifyConnectService {
  List<Map<String, dynamic>> tracks = [];
  bool handoffPaused = false;
  int cancelled = 0;
  int swaps = 0;
  bool failSwap = false;
  double? initialVolume;
  final volumes = <double>[];
  Completer<ZenifyConnectState>? pendingHandoff;
  final handoffStarted = Completer<void>();
  final commands = <ZenifyConnectCommand>[];
  ZenifyConnectState snapshot = const ZenifyConnectState(
    index: 0,
    position: Duration.zero,
    duration: Duration(minutes: 1),
    playing: false,
  );

  @override
  Future<ZenifyConnectState> play(
    ZenifyConnectPeer requested, {
    required List<Map<String, dynamic>> queue,
    required int index,
    required Duration position,
    required bool playing,
    ZenifyConnectPlaybackOptions? options,
  }) async {
    tracks = queue;
    handoffPaused = !playing;
    if (!handoffStarted.isCompleted) handoffStarted.complete();
    final pending = pendingHandoff;
    if (pending != null) return pending.future;
    return snapshot = ZenifyConnectState(
      index: index,
      position: position,
      duration: const Duration(minutes: 1),
      playing: playing,
      ytid: queue[index]['ytid'] as String,
      volume: initialVolume,
    );
  }

  @override
  Future<ZenifyConnectState> state(ZenifyConnectPeer requested) async =>
      snapshot;

  @override
  Future<ZenifyConnectState> control(
    ZenifyConnectPeer requested,
    ZenifyConnectCommand command, {
    Duration? position,
  }) async {
    commands.add(command);
    return snapshot = ZenifyConnectState(
      index: snapshot.index,
      position: position ?? snapshot.position,
      duration: snapshot.duration,
      playing: command == ZenifyConnectCommand.play,
      ytid: snapshot.ytid,
    );
  }

  @override
  Future<ZenifyConnectState> setVolume(
    ZenifyConnectPeer requested,
    double volume,
  ) async {
    volumes.add(volume);
    return snapshot = ZenifyConnectState(
      index: snapshot.index,
      position: snapshot.position,
      duration: snapshot.duration,
      playing: snapshot.playing,
      ytid: snapshot.ytid,
      volume: volume,
    );
  }

  @override
  Future<void> swap(ZenifyConnectPeer requested) async {
    swaps++;
    if (failSwap) throw const ZenifyConnectException('invalid_command');
  }

  @override
  Future<void> cancelHandoff(ZenifyConnectPeer peer) async {
    cancelled++;
    pendingHandoff?.complete(snapshot);
  }

  @override
  void releaseOutgoingSession(ZenifyConnectPeer peer) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  useAppSettings(inMemory: true);
  const peer = ZenifyConnectPeer(
    id: 'peer',
    name: 'Desktop',
    host: '127.0.0.1',
    port: 18444,
    paired: true,
  );
  const first = MediaItem(
    id: 'entry-1',
    title: 'First',
    extras: {'ytid': 'abcdefghijk'},
  );
  const local = MediaItem(
    id: 'entry-2',
    title: 'Local',
    extras: {'ytid': 'local:/private/file.ogg'},
  );
  const duplicate = MediaItem(
    id: 'entry-3',
    title: 'Duplicate',
    extras: {'ytid': 'abcdefghijk'},
  );

  testWidgets('preserves selected duplicate, seek, and remote track changes', (
    tester,
  ) async {
    final transport = _Transport();
    final mirroredEntries = <String>[];
    final session = ZenifyConnectCastSession(
      peer,
      transport,
      onEntryChanged: (_, id) => mirroredEntries.add(id),
    );
    addTearDown(session.dispose);
    await session.connect();
    await session.loadQueue(
      [first, local, duplicate],
      duplicate,
      from: const Duration(seconds: 17),
      playing: false,
    );
    expect(transport.tracks.map((track) => track['title']), [
      'First',
      'Duplicate',
    ]);
    expect(mirroredEntries, ['entry-3']);
    expect(transport.handoffPaused, isTrue);
    expect(session.state, SessionState.paused);
    expect(session.position, const Duration(seconds: 17));
    await session.play();
    await session.seek(const Duration(seconds: 20));
    expect(session.position, const Duration(seconds: 20));
    transport.snapshot = const ZenifyConnectState(
      index: 0,
      position: Duration(seconds: 1),
      duration: Duration(minutes: 1),
      playing: true,
      ytid: 'abcdefghijk',
    );
    await tester.pump(const Duration(seconds: 1));
    expect(mirroredEntries, ['entry-3', 'entry-1']);
    await session.disconnect();
    expect(transport.commands, [
      ZenifyConnectCommand.play,
      ZenifyConnectCommand.seek,
      ZenifyConnectCommand.stop,
    ]);
  });

  testWidgets('state for another ytid does not move position or duration', (
    tester,
  ) async {
    final transport = _Transport();
    final session = ZenifyConnectCastSession(
      peer,
      transport,
      onEntryChanged: (_, _) {},
    );
    addTearDown(session.dispose);
    await session.connect();
    await session.loadQueue(
      [first],
      first,
      from: const Duration(seconds: 17),
      playing: false,
    );
    expect(session.duration, const Duration(minutes: 1));
    transport.snapshot = const ZenifyConnectState(
      index: 0,
      position: Duration(seconds: 50),
      duration: Duration(minutes: 9),
      playing: true,
      ytid: 'zyxwvutsrqp',
    );
    await tester.pump(const Duration(seconds: 1));
    expect(session.duration, const Duration(minutes: 1));
    expect(session.position, const Duration(seconds: 17));
    await session.disconnect();
  });

  testWidgets('a queue version refused while loading is applied later', (
    tester,
  ) async {
    final transport = _Transport();
    var syncCalls = 0;
    final session = ZenifyConnectCastSession(
      peer,
      transport,
      onEntryChanged: (_, _) {},
      onQueueSynced: (_, _, _, _) => ++syncCalls == 1 ? const [] : [first],
    );
    addTearDown(session.dispose);
    await session.connect();
    await session.loadQueue([first], first, from: Duration.zero, playing: true);
    transport.snapshot = const ZenifyConnectState(
      index: 0,
      position: Duration.zero,
      duration: Duration(minutes: 1),
      playing: true,
      ytid: 'abcdefghijk',
      queue: [
        {'ytid': 'abcdefghijk', 'title': 'First'},
      ],
      queueVersion: 7,
    );
    await tester.pump(const Duration(seconds: 1));
    expect(syncCalls, 1);
    await tester.pump(const Duration(seconds: 1));
    expect(syncCalls, 2);
    await session.disconnect();
  });

  test('a song of the listening recap goes to the other device', () async {
    // As the recap stores it: empty strings for what it never saw.
    final recapSong = {
      'id': 'entry-9',
      'ytid': 'abcdefghijk',
      'title': 'Recap song',
      'artist': 'Recap artist',
      'image': '',
      'lowResImage': '',
      'highResImage': '',
      'artworkPath': '',
      'artWorkPath': '',
      'seconds': 600,
      'playCount': 4,
      'lastPlayed': '2026-12-01T10:00:00.000',
      'duration': 215,
    };
    final item = mapToMediaItem(recapSong);
    expect(ZenifyConnectCastSession.supports(item), isTrue);

    final transport = _Transport();
    final session = ZenifyConnectCastSession(
      peer,
      transport,
      onEntryChanged: (_, _) {},
    );
    addTearDown(session.dispose);
    await session.connect();
    await session.loadQueue([item], item, from: Duration.zero, playing: true);
    expect(transport.tracks.single, {
      'ytid': 'abcdefghijk',
      'title': 'Recap song',
      'artist': 'Recap artist',
      'album': null,
      'duration': 215,
    });
  });

  test('disconnect cancels a handoff before its response arrives', () async {
    final transport = _Transport()
      ..pendingHandoff = Completer<ZenifyConnectState>();
    final entries = <String>[];
    final session = ZenifyConnectCastSession(
      peer,
      transport,
      onEntryChanged: (_, id) => entries.add(id),
    );
    addTearDown(session.dispose);
    await session.connect();
    final handoff = session.loadQueue(
      [first],
      first,
      from: Duration.zero,
      playing: true,
    );
    await transport.handoffStarted.future;
    await session.disconnect();
    await handoff;
    expect(transport.cancelled, 1);
    expect(session.state, SessionState.disconnected);
    expect(entries, isEmpty);
  });

  test(
    'sends https highResImage instead of local file artUri, controls volume, and swaps without stop',
    () async {
      final transport = _Transport()..initialVolume = 0.8;
      final reportedVolumes = <double>[];
      final offlineSong = MediaItem(
        id: 'entry-offline',
        title: 'Offline Song',
        artist: 'Artist',
        artUri: Uri.file('/data/user/0/zenify/artwork.jpg'),
        extras: const {
          'ytid': 'abcdefghijk',
          'highResImage': 'https://lh3.googleusercontent.com/clean-cover',
        },
      );
      final session = ZenifyConnectCastSession(
        peer,
        transport,
        onEntryChanged: (_, _) {},
        onVolumeChanged: (_, vol) => reportedVolumes.add(vol),
      );
      addTearDown(session.dispose);
      await session.connect();
      await session.loadQueue(
        [offlineSong],
        offlineSong,
        from: Duration.zero,
        playing: true,
      );
      expect(
        transport.tracks.single['image'],
        'https://lh3.googleusercontent.com/clean-cover',
      );
      expect(session.remoteVolume, 0.8);
      await session.setVolume(0.6);
      expect(transport.volumes, [0.6]);
      expect(session.remoteVolume, 0.6);
      expect(reportedVolumes, [0.8, 0.6]);

      await session.swap();
      expect(transport.swaps, 1);
      expect(transport.commands, isNot(contains(ZenifyConnectCommand.stop)));
      expect(session.state, SessionState.disconnected);
    },
  );

  test(
    'legacy receiver without volume ignores setVolume and failed swap keeps session alive',
    () async {
      final transport = _Transport()..failSwap = true;
      final reportedVolumes = <double>[];
      final session = ZenifyConnectCastSession(
        peer,
        transport,
        onEntryChanged: (_, _) {},
        onVolumeChanged: (_, vol) => reportedVolumes.add(vol),
      );
      addTearDown(session.dispose);
      await session.connect();
      await session.loadQueue([first], first, from: Duration.zero, playing: true);
      expect(session.remoteVolume, isNull);
      await session.setVolume(0.4);
      expect(transport.volumes, isEmpty);
      expect(session.remoteVolume, isNull);
      expect(reportedVolumes, isEmpty);

      await expectLater(session.swap(), throwsA(isA<ZenifyConnectException>()));
      expect(session.state, SessionState.playing);
      await session.disconnect();
    },
  );
}
