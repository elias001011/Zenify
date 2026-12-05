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
}
