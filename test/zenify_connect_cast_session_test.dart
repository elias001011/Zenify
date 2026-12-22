import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:dart_cast/dart_cast.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify/services/zenify_connect_cast_session.dart';
import 'package:musify/services/zenify_connect_service.dart';
import 'package:musify/utilities/mediaitem.dart';

import 'support/app_harness.dart';

/// In-memory stand-in for the receiver end of the WebSocket link.
class _FakeLink implements ZenifyConnectLink {
  _FakeLink(this._transport);

  final _Transport _transport;
  final _states = StreamController<ZenifyConnectState>.broadcast();
  final _ended = StreamController<String>.broadcast();
  bool _closed = false;
  int closes = 0;

  @override
  bool get isClosed => _closed;

  @override
  bool get endedByPeer => false;

  @override
  String? get endReason => null;

  @override
  Stream<ZenifyConnectState> get states => _states.stream;

  @override
  Stream<String> get ended => _ended.stream;

  void push(ZenifyConnectState state) => _states.add(state);

  @override
  Future<Map<String, dynamic>> request(
    Map<String, dynamic> payload, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    if (_closed) throw const ZenifyConnectException('disconnected');
    return {'state': _stateMap(await _transport.handle(payload))};
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    closes++;
    _transport.linkClosed();
    await _ended.close();
    await _states.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Map<String, dynamic> _stateMap(ZenifyConnectState state) => {
  'index': state.index,
  'position': state.position.inMilliseconds,
  'duration': state.duration.inMilliseconds,
  'playing': state.playing,
  'ytid': state.ytid,
  if (state.volume != null) 'volume': state.volume,
  if (state.queue != null) 'queue': state.queue,
  if (state.queueVersion != null) 'queueVersion': state.queueVersion,
};

class _Transport implements ZenifyConnectService {
  List<Map<String, dynamic>> tracks = [];
  bool handoffPaused = false;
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
  late var link = _FakeLink(this);
  final connectResumes = <bool>[];
  final connectStopOnly = <bool>[];
  bool failConnect = false;

  void pushState(ZenifyConnectState state) {
    snapshot = state;
    link.push(state);
  }

  void linkClosed() {
    final pending = pendingHandoff;
    if (pending != null && !pending.isCompleted) {
      pending.completeError(const ZenifyConnectException('disconnected'));
    }
  }

  Future<ZenifyConnectState> handle(Map<String, dynamic> payload) async {
    switch (payload['type']) {
      case 'play':
        final queue = (payload['queue'] as List)
            .cast<Map<String, dynamic>>();
        final index = payload['index'] as int;
        tracks = queue;
        handoffPaused = payload['playing'] != true;
        if (!handoffStarted.isCompleted) handoffStarted.complete();
        final pending = pendingHandoff;
        if (pending != null) return pending.future;
        return snapshot = ZenifyConnectState(
          index: index,
          position: Duration(milliseconds: payload['position'] as int),
          duration: const Duration(minutes: 1),
          playing: payload['playing'] == true,
          ytid: queue[index]['ytid'] as String,
          volume: initialVolume,
        );
      case 'control':
        final command = switch (payload['command']) {
          'togglePlay' => ZenifyConnectCommand.togglePlay,
          'play' => ZenifyConnectCommand.play,
          'pause' => ZenifyConnectCommand.pause,
          'seek' => ZenifyConnectCommand.seek,
          'next' => ZenifyConnectCommand.skipNext,
          'previous' => ZenifyConnectCommand.skipPrevious,
          _ => ZenifyConnectCommand.stop,
        };
        commands.add(command);
        return snapshot = ZenifyConnectState(
          index: snapshot.index,
          position: payload['position'] is int
              ? Duration(milliseconds: payload['position'] as int)
              : snapshot.position,
          duration: snapshot.duration,
          playing: command == ZenifyConnectCommand.play,
          ytid: snapshot.ytid,
          volume: snapshot.volume,
        );
      case 'setVolume':
        final volume = (payload['volume'] as num).toDouble();
        volumes.add(volume);
        return snapshot = ZenifyConnectState(
          index: snapshot.index,
          position: snapshot.position,
          duration: snapshot.duration,
          playing: snapshot.playing,
          ytid: snapshot.ytid,
          volume: volume,
        );
      default:
        return snapshot;
    }
  }

  @override
  Future<ZenifyConnectLink> connectLink(
    ZenifyConnectPeer requested, {
    bool resume = false,
    bool stopOnly = false,
    bool Function()? stillWanted,
  }) async {
    connectResumes.add(resume);
    connectStopOnly.add(stopOnly);
    if (failConnect) throw const ZenifyConnectException('timeout');
    if (link.isClosed) link = _FakeLink(this);
    return link;
  }

  @override
  Future<void> swapOverLink(
    ZenifyConnectPeer peer,
    ZenifyConnectLink link,
  ) async {
    swaps++;
    if (failSwap) throw const ZenifyConnectException('invalid_command');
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
    transport.pushState(
      const ZenifyConnectState(
        index: 0,
        position: Duration(seconds: 1),
        duration: Duration(minutes: 1),
        playing: true,
        ytid: 'abcdefghijk',
      ),
    );
    await tester.pump();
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
    transport.pushState(
      const ZenifyConnectState(
        index: 0,
        position: Duration(seconds: 50),
        duration: Duration(minutes: 9),
        playing: true,
        ytid: 'zyxwvutsrqp',
      ),
    );
    await tester.pump();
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
    const pushed = ZenifyConnectState(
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
    transport.pushState(pushed);
    await tester.pump();
    expect(syncCalls, 1);
    transport.pushState(pushed);
    await tester.pump();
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
    final failed = expectLater(
      handoff,
      throwsA(isA<ZenifyConnectException>()),
    );
    await session.disconnect();
    await failed;
    expect(transport.link.closes, 1);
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

  test('disconnect with a dropped link reconnects to stop the receiver',
      () async {
    final transport = _Transport();
    final session = ZenifyConnectCastSession(
      peer,
      transport,
      onEntryChanged: (_, _) {},
    );
    addTearDown(session.dispose);
    await session.connect();
    await session.loadQueue([first], first,
        from: Duration.zero, playing: true);
    // The link drops (Wi-Fi blip) while the other device keeps playing.
    await transport.link.close();
    await Future<void>.delayed(Duration.zero);

    await session.disconnect();

    expect(transport.connectResumes, [false, true]);
    // The reconnect that only stops the receiver claims no owner.
    expect(transport.connectStopOnly, [false, true]);
    expect(transport.commands, contains(ZenifyConnectCommand.stop));
    expect(transport.link.isClosed, isTrue);
    expect(session.state, SessionState.disconnected);
  });

  test('disconnect still finishes when the resume link cannot open', () async {
    final transport = _Transport();
    final session = ZenifyConnectCastSession(
      peer,
      transport,
      onEntryChanged: (_, _) {},
    );
    addTearDown(session.dispose);
    await session.connect();
    await session.loadQueue([first], first,
        from: Duration.zero, playing: true);
    await transport.link.close();
    await Future<void>.delayed(Duration.zero);
    transport.failConnect = true;

    await session.disconnect().timeout(const Duration(seconds: 6));

    expect(session.state, SessionState.disconnected);
  });

  test(
    'receiver without volume ignores setVolume and failed swap keeps session alive',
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
