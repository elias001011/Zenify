import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:dart_cast/dart_cast.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:musify/services/zenify_connect_cast_session.dart';
import 'package:musify/services/zenify_connect_service.dart';

class _LiveReceiver
    implements ZenifyConnectReceiver, ZenifyConnectVolumeReceiver {
  List<Map<String, dynamic>> queue = [];
  int index = 0;
  Duration position = Duration.zero;
  Duration duration = const Duration(minutes: 3, seconds: 20);
  bool playing = false;
  double volume = 0.75;
  int queueVersion = 0;

  @override
  Future<ZenifyConnectState> play({
    required List<Map<String, dynamic>> queue,
    required int index,
    required Duration position,
    required bool playing,
    required bool updating,
    required bool Function() stillValid,
  }) async {
    if (!stillValid()) throw StateError('Revoked');
    this.queue = queue;
    this.index = index;
    this.position = position;
    this.playing = playing;
    return state();
  }

  @override
  Future<ZenifyConnectState> control(
    ZenifyConnectCommand command, {
    Duration? position,
    required bool Function() stillValid,
  }) async {
    if (!stillValid()) throw StateError('Revoked');
    switch (command) {
      case ZenifyConnectCommand.togglePlay:
        playing = !playing;
      case ZenifyConnectCommand.play:
        playing = true;
      case ZenifyConnectCommand.pause:
      case ZenifyConnectCommand.stop:
        playing = false;
      case ZenifyConnectCommand.seek:
        this.position = position!;
      case ZenifyConnectCommand.skipNext:
        index++;
      case ZenifyConnectCommand.skipPrevious:
        index--;
    }
    return state();
  }

  @override
  Future<ZenifyConnectState> setVolume(
    double volume, {
    required bool Function() stillValid,
  }) async {
    if (!stillValid()) throw StateError('Revoked');
    this.volume = volume;
    return state();
  }

  @override
  ZenifyConnectState state({bool includeQueue = false}) => ZenifyConnectState(
    index: index,
    position: position,
    duration: duration,
    playing: playing,
    volume: volume,
    ytid: queue.isEmpty ? null : queue[index]['ytid'] as String,
    queue: includeQueue ? queue : null,
    queueVersion: includeQueue ? queueVersion : null,
  );
}

Future<ZenifyConnectPeer> _waitPeer(ZenifyConnectService service) async {
  if (service.peers.value.isNotEmpty) return service.peers.value.single;
  final completer = Completer<ZenifyConnectPeer>();
  void listener() {
    if (service.peers.value.isNotEmpty && !completer.isCompleted) {
      completer.complete(service.peers.value.single);
    }
  }

  service.peers.addListener(listener);
  try {
    return await completer.future.timeout(const Duration(seconds: 6));
  } finally {
    service.peers.removeListener(listener);
  }
}

void main() {
  late Directory temp;
  late Box<dynamic> phoneBox;
  late Box<dynamic> desktopBox;
  late ZenifyConnectService phone;
  late ZenifyConnectService desktop;
  late _LiveReceiver desktopReceiver;
  late _LiveReceiver phoneReceiver;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('zenify_connect_e2e_');
    Hive.init(temp.path);
    phoneBox = await Hive.openBox('phone_e2e');
    desktopBox = await Hive.openBox('desktop_e2e');

    final p1 = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    final p2 = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    final desktopUdp = p1.port;
    final phoneUdp = p2.port;
    p1.close();
    p2.close();

    phone = ZenifyConnectService.testing(
      storage: () => phoneBox,
      discoveryPort: desktopUdp,
      receiveDiscoveryPort: phoneUdp,
    );
    desktop = ZenifyConnectService.testing(
      storage: () => desktopBox,
      discoveryPort: phoneUdp,
      receiveDiscoveryPort: desktopUdp,
    );
    desktopReceiver = _LiveReceiver();
    phoneReceiver = _LiveReceiver();
  });

  tearDown(() async {
    await phone.configure(discover: false, receive: false, name: 'Phone');
    await desktop.configure(discover: false, receive: false, name: 'Desktop');
    await Hive.close();
    await temp.delete(recursive: true);
  });

  test(
    'WebSocket E2E: offline cover, remote volume, bidirectional receiver track switch, clean disconnect',
    () async {
      await desktop.configure(
        discover: true,
        receive: true,
        discoverOnDemand: true,
        name: 'Desktop',
        receiver: desktopReceiver,
        approvePairing: (_) async => true,
        approveOutgoing: (_) async => true,
      );
      await phone.configure(
        discover: true,
        receive: true,
        discoverOnDemand: true,
        name: 'Phone',
        receiver: phoneReceiver,
        approvePairing: (_) async => true,
        approveOutgoing: (_) async => true,
      );

      final closeDiscovery = phone.openDiscoveryView();
      final peer = await _waitPeer(phone);

      final syncedQueues = <(List<Map<String, dynamic>>, int, Duration)>[];
      final volumes = <double>[];
      final durations = <Duration>[];
      final queueSyncedCompleter = Completer<void>();

      final session = ZenifyConnectCastSession(
        peer,
        phone,
        onEntryChanged: (_, _) {},
        onVolumeChanged: (_, vol) => volumes.add(vol),
        onQueueSynced: (_, tracks, index, duration) {
          syncedQueues.add((tracks, index, duration));
          if (!queueSyncedCompleter.isCompleted) {
            queueSyncedCompleter.complete();
          }
          return [
            for (var i = 0; i < tracks.length; i++)
              MediaItem(
                id: 'mirrored-$i',
                title: tracks[i]['title'] as String,
                extras: {'ytid': tracks[i]['ytid']},
                duration: i == index ? duration : null,
              ),
          ];
        },
      );
      addTearDown(session.dispose);
      final durSub = session.durationStream.listen(durations.add);
      addTearDown(durSub.cancel);

      await session.connect();
      closeDiscovery();

      // 1. Offline song on phone sends clean https highResImage instead of file://
      final offlineItem = MediaItem(
        id: 'entry-1',
        title: 'D is for Dangerous',
        artist: 'Arctic Monkeys',
        artUri: Uri.file('/data/user/0/zenify/offline.jpg'),
        extras: const {
          'ytid': 'abcdefghijk',
          'highResImage': 'https://lh3.googleusercontent.com/clean-square',
        },
      );
      await session.loadQueue(
        [offlineItem],
        offlineItem,
        from: const Duration(seconds: 12),
        playing: true,
      );
      await Future<void>.delayed(Duration.zero);
      expect(
        desktopReceiver.queue.single['image'],
        'https://lh3.googleusercontent.com/clean-square',
      );
      expect(session.state, SessionState.playing);
      expect(session.duration, const Duration(minutes: 3, seconds: 20));
      expect(durations, contains(const Duration(minutes: 3, seconds: 20)));
      expect(session.remoteVolume, closeTo(0.75, 0.001));

      // 2. Remote volume control over WebSocket
      await session.setVolume(0.4);
      expect(desktopReceiver.volume, closeTo(0.4, 0.001));
      expect(volumes.last, closeTo(0.4, 0.001));

      // 3. Receiver switches to a completely new song/playlist locally ->
      //    pushed bidirectionally over WebSocket WITHOUT disconnecting!
      desktopReceiver
        ..queue = [
          {
            'ytid': 'lmnopqrstuv',
            'title': 'Brianstorm',
            'artist': 'Arctic Monkeys',
            'image': 'https://lh3.googleusercontent.com/brianstorm',
            'duration': 170,
          },
        ]
        ..index = 0
        ..duration = const Duration(seconds: 170)
        ..position = Duration.zero
        ..playing = true
        ..queueVersion = desktopReceiver.queueVersion + 1;
      desktop.pushReceiverState(desktopReceiver.state(includeQueue: true));

      await queueSyncedCompleter.future.timeout(const Duration(seconds: 5));
      expect(syncedQueues.single.$1.single['title'], 'Brianstorm');
      expect(syncedQueues.single.$2, 0);
      expect(syncedQueues.single.$3, const Duration(seconds: 170));
      expect(session.state, SessionState.playing);

      // 4. Clean WebSocket disconnect (stop replies OK before socket closes)
      await session.disconnect();
      expect(session.state, SessionState.disconnected);
      expect(desktop.hasIncomingSession, isFalse);
      expect(phone.hasOutgoingSession, isFalse);
    },
  );

  test(
    'WebSocket E2E: resume reconnect succeeds while active and rejects zombie session after lease expiry',
    () async {
      await desktop.configure(
        discover: true,
        receive: true,
        discoverOnDemand: true,
        name: 'Desktop',
        receiver: desktopReceiver,
        approvePairing: (_) async => true,
        approveOutgoing: (_) async => true,
      );
      await phone.configure(
        discover: true,
        receive: true,
        discoverOnDemand: true,
        name: 'Phone',
        receiver: phoneReceiver,
        approvePairing: (_) async => true,
        approveOutgoing: (_) async => true,
      );

      final closeDiscovery = phone.openDiscoveryView();
      final peer = await _waitPeer(phone);
      await phone.pair(peer);
      closeDiscovery();

      // Open WS link and start playback.
      final link1 = await phone.connectLink(peer);
      await link1.request({
        'type': 'play',
        'queue': [
          {'ytid': 'abcdefghijk', 'title': 'Song 1', 'artist': 'A'},
        ],
        'index': 0,
        'position': 0,
        'playing': true,
        'updating': false,
      });

      // Simulate unexpected socket drop (e.g. Android Doze).
      await link1.close();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(desktop.hasIncomingSession, isTrue);

      // Reconnect with resume: true while receiver still holds the 2-min lease.
      final stateCompleter = Completer<ZenifyConnectState>();
      final link2 = await phone.connectLink(peer, resume: true);
      final sub = link2.states.listen((s) {
        if (!stateCompleter.isCompleted) stateCompleter.complete(s);
      });
      final synced = await stateCompleter.future.timeout(
        const Duration(seconds: 5),
      );
      expect(synced.playing, isTrue);
      expect(synced.ytid, 'abcdefghijk');
      await sub.cancel();
      await link2.close();

      // Now simulate receiver lease expiry / session release -> resume: true
      // must be rejected with `not_controlling` (no zombie session!).
      desktop.releaseReceiverSession();
      await expectLater(
        phone.connectLink(peer, resume: true),
        throwsA(
          isA<ZenifyConnectException>().having(
            (e) => e.code,
            'code',
            'not_controlling',
          ),
        ),
      );
    },
  );

  test('a receiver that swaps does not end the controller as usual', () async {
    await desktop.configure(
      discover: true,
      receive: true,
      discoverOnDemand: true,
      name: 'Desktop',
      receiver: desktopReceiver,
      approvePairing: (_) async => true,
      approveOutgoing: (_) async => true,
    );
    await phone.configure(
      discover: true,
      receive: true,
      discoverOnDemand: true,
      name: 'Phone',
      receiver: phoneReceiver,
      approvePairing: (_) async => true,
      approveOutgoing: (_) async => true,
    );
    final closeDiscovery = phone.openDiscoveryView();
    final peer = await _waitPeer(phone);
    final swapped = Completer<void>();
    final session = ZenifyConnectCastSession(
      peer,
      phone,
      onEntryChanged: (_, _) {},
      onSwappedAway: (_) => swapped.complete(),
    );
    addTearDown(session.dispose);
    await session.connect();
    closeDiscovery();
    const item = MediaItem(
      id: 'entry',
      title: 'Song',
      extras: {'ytid': 'abcdefghijk'},
    );
    await session.loadQueue(
      [item],
      item,
      from: Duration.zero,
      playing: true,
    );

    desktop.releaseReceiverSession(endedReason: 'swap');

    await swapped.future.timeout(const Duration(seconds: 5));
    expect(session.state, isNot(SessionState.disconnected));
  });

  test('a late stop-only link leaves the live session in place', () async {
    // Seeded pairing and a hand-built peer: no UDP discovery needed.
    const phoneId = 'CCCCCCCCCCCCCCCCCCCCCC';
    const desktopId = 'BBBBBBBBBBBBBBBBBBBBBB';
    final pairKey = base64UrlEncode(List.filled(32, 7));
    await phoneBox.put('zenifyConnectV1Identity', phoneId);
    await phoneBox.put('zenifyConnectV1Pairings', {
      desktopId: {'name': 'Desktop', 'outgoing': pairKey},
    });
    await desktopBox.put('zenifyConnectV1Identity', desktopId);
    await desktopBox.put('zenifyConnectV1Pairings', {
      phoneId: {'name': 'Phone', 'incoming': pairKey},
    });
    await desktop.configure(
      discover: false,
      receive: true,
      name: 'Desktop',
      receiver: desktopReceiver,
    );
    await phone.configure(
      discover: true,
      receive: false,
      discoverOnDemand: true,
      name: 'Phone',
    );
    final peer = ZenifyConnectPeer(
      id: desktopId,
      name: 'Desktop',
      host: '127.0.0.1',
      port: desktop.receiverPort!,
      paired: true,
      epoch: desktop.receiverEpoch!,
    );

    // The new session to the same peer is live on both sides.
    final link = await phone.connectLink(peer);
    addTearDown(link.close);
    await link.request({
      'type': 'play',
      'queue': [
        {'ytid': 'abcdefghijk', 'title': 'Song', 'artist': 'A'},
      ],
      'index': 0,
      'position': 0,
      'playing': true,
      'updating': false,
    });
    expect(phone.hasOutgoingSession, isTrue);
    expect(desktop.hasLiveIncomingLink, isTrue);

    // The previous session's stop link only opens now and closes
    // without its Stop: neither side may lose the live session.
    final lateStop = await phone.connectLink(
      peer,
      resume: true,
      stopOnly: true,
    );
    await lateStop.close();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(phone.hasOutgoingSession, isTrue);
    expect(desktop.hasLiveIncomingLink, isTrue);
    final reply = await link.request({'type': 'state'});
    expect(reply['state'], isA<Map<String, dynamic>>());
  });

  test('a reconnect nobody wants anymore claims no owner', () async {
    // Seeded pairing and a hand-built peer: no UDP discovery needed.
    const phoneId = 'CCCCCCCCCCCCCCCCCCCCCC';
    const desktopId = 'BBBBBBBBBBBBBBBBBBBBBB';
    final pairKey = base64UrlEncode(List.filled(32, 7));
    await phoneBox.put('zenifyConnectV1Identity', phoneId);
    await phoneBox.put('zenifyConnectV1Pairings', {
      desktopId: {'name': 'Desktop', 'outgoing': pairKey},
    });
    await desktopBox.put('zenifyConnectV1Identity', desktopId);
    await desktopBox.put('zenifyConnectV1Pairings', {
      phoneId: {'name': 'Phone', 'incoming': pairKey},
    });
    await desktop.configure(
      discover: false,
      receive: true,
      name: 'Desktop',
      receiver: desktopReceiver,
    );
    await phone.configure(
      discover: true,
      receive: false,
      discoverOnDemand: true,
      name: 'Phone',
    );
    final peer = ZenifyConnectPeer(
      id: desktopId,
      name: 'Desktop',
      host: '127.0.0.1',
      port: desktop.receiverPort!,
      paired: true,
      epoch: desktop.receiverEpoch!,
    );

    // The new session to the same peer is live on both sides.
    final link = await phone.connectLink(peer);
    addTearDown(link.close);
    await link.request({
      'type': 'play',
      'queue': [
        {'ytid': 'abcdefghijk', 'title': 'Song', 'artist': 'A'},
      ],
      'index': 0,
      'position': 0,
      'playing': true,
      'updating': false,
    });
    expect(phone.hasOutgoingSession, isTrue);
    expect(desktop.hasLiveIncomingLink, isTrue);

    // The previous session was stopped while its automatic reconnect
    // was still opening on a weak network: the late link must not
    // claim the owner, displace the live link at the receiver, or
    // leave the owner for the stopped session to release.
    await expectLater(
      phone.connectLink(peer, resume: true, stillWanted: () => false),
      throwsA(
        isA<ZenifyConnectException>().having(
          (error) => error.code,
          'code',
          'disabled',
        ),
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(phone.hasOutgoingSession, isTrue);
    expect(desktop.hasLiveIncomingLink, isTrue);
    final reply = await link.request({'type': 'state'});
    expect(reply['state'], isA<Map<String, dynamic>>());
  });
}
