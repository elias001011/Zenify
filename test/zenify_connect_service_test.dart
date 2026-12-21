import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:http/http.dart' as http;
import 'package:musify/services/zenify_connect_service.dart';

class _Receiver implements ZenifyConnectReceiver, ZenifyConnectVolumeReceiver {
  List<Map<String, dynamic>> queue = [];
  int index = -1;
  Duration position = Duration.zero;
  bool playing = false;
  double volume = 0.8;
  bool? lastUpdating;
  int controls = 0;
  Future<void> Function()? beforePlay;
  Future<void> Function()? beforeControl;

  @override
  Future<ZenifyConnectState> play({
    required List<Map<String, dynamic>> queue,
    required int index,
    required Duration position,
    required bool playing,
    required bool updating,
    required bool Function() stillValid,
  }) async {
    await beforePlay?.call();
    if (!stillValid()) throw StateError('Playback authorization was revoked');
    this.queue = queue;
    this.index = index;
    this.position = position;
    this.playing = playing;
    lastUpdating = updating;
    return state();
  }

  @override
  Future<ZenifyConnectState> control(
    ZenifyConnectCommand command, {
    Duration? position,
    required bool Function() stillValid,
  }) async {
    controls++;
    await beforeControl?.call();
    if (!stillValid()) throw StateError('Playback authorization was revoked');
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
    if (!stillValid()) throw StateError('Playback authorization was revoked');
    this.volume = volume;
    return state();
  }

  @override
  ZenifyConnectState state() => ZenifyConnectState(
    index: index,
    position: position,
    duration: Duration(seconds: queue.isEmpty ? 0 : queue[index]['duration']),
    playing: playing,
    volume: volume,
    ytid: queue.isEmpty ? null : queue[index]['ytid'] as String,
  );
}

const _queue = [
  {
    'ytid': 'video000001',
    'title': 'One',
    'artist': 'Artist',
    'duration': 120,
    'artUri': 'file:///home/private',
    'path': '/private/on/controller',
    'highResImage': 'https://example.org/unused',
    'image': 'https://example.org/not-a-cover-host.jpg',
  },
  {
    'ytid': 'video000002',
    'title': 'Two',
    'artist': 'Artist',
    'duration': 180,
    'image': 'https://lh3.googleusercontent.com/cover=w544',
  },
];

Future<ZenifyConnectPeer> _discover(ZenifyConnectService sender) async {
  if (sender.peers.value.isNotEmpty) return sender.peers.value.single;
  final result = Completer<ZenifyConnectPeer>();
  void onPeers() {
    if (sender.peers.value.isNotEmpty && !result.isCompleted) {
      result.complete(sender.peers.value.single);
    }
  }

  sender.peers.addListener(onPeers);
  try {
    return await result.future.timeout(const Duration(seconds: 6));
  } finally {
    sender.peers.removeListener(onPeers);
  }
}

Future<void> _disable(ZenifyConnectService service) =>
    service.configure(discover: false, receive: false, name: 'Test');

/// The link each sender holds open, mirroring how the cast session keeps
/// one link for the whole outgoing session.
class _HeldLink {
  ZenifyConnectLink? link;
  String? peerId;
  bool loaded = false;
}

final _heldLinks = Expando<_HeldLink>();

Future<ZenifyConnectLink> _link(
  ZenifyConnectService sender,
  ZenifyConnectPeer peer,
) async {
  final held = _heldLinks[sender] ??= _HeldLink();
  final existing = held.link;
  if (existing != null && !existing.isClosed && held.peerId == peer.id) {
    return existing;
  }
  final link = await sender.connectLink(peer);
  held
    ..link = link
    ..peerId = peer.id
    ..loaded = false;
  return link;
}

Future<ZenifyConnectState> _request(
  ZenifyConnectService sender,
  ZenifyConnectPeer peer,
  Map<String, dynamic> payload, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final link = await _link(sender, peer);
  final reply = await link.request(payload, timeout: timeout);
  return ZenifyConnectState.fromMap(reply['state'] as Map<String, dynamic>);
}

Future<ZenifyConnectState> _play(
  ZenifyConnectService sender,
  ZenifyConnectPeer peer,
) async {
  final held = _heldLinks[sender] ??= _HeldLink();
  await _link(sender, peer);
  Future<ZenifyConnectState> send() => _request(sender, peer, {
    'type': 'play',
    'queue': _queue,
    'index': 0,
    'position': const Duration(seconds: 21).inMilliseconds,
    'playing': true,
    'updating': held.loaded,
  }, timeout: const Duration(seconds: 30));
  try {
    final state = await send();
    held.loaded = true;
    return state;
  } on ZenifyConnectException catch (error) {
    // A receiver that released the session closes the link; like the cast
    // session, reconnect once and let the receiver answer the update.
    if (!held.loaded || error.code != 'disconnected') rethrow;
    await _closeLink(sender, peer);
    await _link(sender, peer);
    held.loaded = true;
    return send();
  }
}

Future<void> _closeLink(
  ZenifyConnectService sender,
  ZenifyConnectPeer peer,
) async {
  final held = _heldLinks[sender];
  final link = held?.link;
  held
    ?..link = null
    ..peerId = null
    ..loaded = false;
  await link?.close();
  sender.releaseOutgoingSession(peer);
}

Future<ZenifyConnectState> _control(
  ZenifyConnectService sender,
  ZenifyConnectPeer peer,
  ZenifyConnectCommand command,
) async {
  final wire = switch (command) {
    ZenifyConnectCommand.togglePlay => 'togglePlay',
    ZenifyConnectCommand.play => 'play',
    ZenifyConnectCommand.pause => 'pause',
    ZenifyConnectCommand.seek => 'seek',
    ZenifyConnectCommand.skipNext => 'next',
    ZenifyConnectCommand.skipPrevious => 'previous',
    ZenifyConnectCommand.stop => 'stop',
  };
  final state = await _request(sender, peer, {
    'type': 'control',
    'command': wire,
  });
  if (command == ZenifyConnectCommand.stop) {
    await _closeLink(sender, peer);
    // The receiver releases the session just after replying to Stop.
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  return state;
}

Future<ZenifyConnectState> _state(
  ZenifyConnectService sender,
  ZenifyConnectPeer peer,
) => _request(sender, peer, {'type': 'state'});

void main() {
  late Directory temp;
  late Box<dynamic> senderStorage;
  late Box<dynamic> receiverStorage;
  late Box<dynamic> otherStorage;
  late int udpPort;
  late ZenifyConnectService sender;
  late ZenifyConnectService receiver;
  late _Receiver playback;

  ZenifyConnectService device(Box<dynamic> storage) =>
      ZenifyConnectService.testing(
        storage: () => storage,
        discoveryPort: udpPort,
      );

  Future<void> startReceiver({
    Future<bool> Function(ZenifyConnectPairingRequest)? approve,
  }) => receiver.configure(
    discover: false,
    receive: true,
    name: 'Android',
    receiver: playback,
    approvePairing: approve ?? (_) async => true,
  );

  Future<ZenifyConnectPeer> startSender(
    ZenifyConnectService device, {
    Future<bool> Function(ZenifyConnectPairingRequest)? approve,
  }) async {
    await device.configure(
      discover: true,
      receive: false,
      name: 'Controller',
      approveOutgoing: approve ?? (_) async => true,
    );
    return _discover(device);
  }

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('zenify-connect-test');
    Hive.init(temp.path);
    senderStorage = await Hive.openBox('controller');
    receiverStorage = await Hive.openBox('receiver');
    otherStorage = await Hive.openBox('other');
    final available = await RawDatagramSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    udpPort = available.port;
    available.close();
    sender = device(senderStorage);
    receiver = device(receiverStorage);
    playback = _Receiver();
  });

  tearDown(() async {
    await _disable(sender);
    await _disable(receiver);
    await Hive.close();
    await temp.delete(recursive: true);
  });

  test('explicit pairing uses the same code, protects commands, and retains the relationship', () async {
    final approval = Completer<bool>();
    final senderApproval = Completer<bool>();
    final incoming = Completer<ZenifyConnectPairingRequest>();
    await startReceiver(
      approve: (request) {
        incoming.complete(request);
        return approval.future;
      },
    );
    final peer = await startSender(
      sender,
      approve: (_) => senderApproval.future,
    );
    expect(peer.name, startsWith('Android ('));
    expect(peer.paired, isFalse);
    final pairing = sender.pair(peer);
    final request = await incoming.future.timeout(const Duration(seconds: 5));
    expect(request.deviceName, 'Controller');
    expect(request.code, matches(RegExp(r'^\d{6}$')));
    expect(sender.outgoingPairing.value?.code, request.code);
    expect(sender.pairedDevices.value, isEmpty);
    expect(receiver.pairedDevices.value, isEmpty);

    approval.complete(true);
    await request.ended;
    expect(sender.pairedDevices.value, isEmpty);
    expect(receiver.pairedDevices.value, isEmpty);
    senderApproval.complete(true);
    await pairing;
    expect(sender.outgoingPairing.value, isNull);
    expect(sender.pairedDevices.value.single.outgoing, isTrue);
    expect(receiver.pairedDevices.value.single.incoming, isTrue);

    final result = await _play(sender, peer);
    expect(result.ytid, 'video000001');
    expect(result.position, const Duration(seconds: 21));
    expect(sender.hasOutgoingSession, isTrue);
    expect(receiver.hasIncomingSession, isTrue);
    expect(receiver.incomingController.value, 'Controller');
    expect(playback.lastUpdating, isFalse);
    expect((await _play(sender, peer)).index, 0);
    expect(playback.lastUpdating, isTrue);
    expect(
      playback.queue.first.keys,
      unorderedEquals(['ytid', 'title', 'artist', 'album', 'duration']),
    );
    expect(
      playback.queue.last['image'],
      'https://lh3.googleusercontent.com/cover=w544',
    );
    expect(
      (await _control(sender, peer, ZenifyConnectCommand.togglePlay)).playing,
      isFalse,
    );
    expect(
      (await _control(sender, peer, ZenifyConnectCommand.skipNext)).ytid,
      'video000002',
    );
    expect((await _state(sender, peer)).index, 1);
    final stateUrl = Uri.http('${peer.host}:${peer.port}', '/remote/state');
    final wrongMethod = await http.post(stateUrl, body: '{}');
    expect(wrongMethod.statusCode, HttpStatus.methodNotAllowed);
    expect(wrongMethod.headers[HttpHeaders.allowHeader], 'GET');
    expect(wrongMethod.headers[HttpHeaders.cacheControlHeader], 'no-store');
    final noAuthorization = await http.get(stateUrl);
    expect(noAuthorization.statusCode, HttpStatus.badRequest);
    expect(noAuthorization.headers[HttpHeaders.cacheControlHeader], 'no-store');
    expect(
      (await _control(sender, peer, ZenifyConnectCommand.stop)).playing,
      isFalse,
    );
    expect(sender.hasOutgoingSession, isFalse);
    expect(receiver.hasIncomingSession, isFalse);
    expect(receiver.incomingController.value, isNull);

    await _disable(sender);
    await _disable(receiver);
    sender = device(senderStorage);
    receiver = device(receiverStorage);
    await sender.loadPairings();
    await receiver.loadPairings();
    expect(sender.pairedDevices.value.single.outgoing, isTrue);
    expect(receiver.pairedDevices.value.single.incoming, isTrue);
    expect(receiver.receiverPort, isNull);
    await startReceiver(approve: (_) => throw StateError('Already paired'));
    final restarted = await startSender(sender);
    expect(restarted.id, peer.id);
    expect(restarted.epoch, isNot(peer.epoch));
    expect(restarted.paired, isTrue);
    expect((await _play(sender, restarted)).ytid, 'video000001');
    expect(receiver.incomingController.value, 'Controller');
    await receiver.stopReceiverSession();
    expect(receiver.hasIncomingSession, isFalse);
    expect(receiver.incomingController.value, isNull);
    await expectLater(
      _state(sender, restarted),
      throwsA(isA<ZenifyConnectException>()),
    );
    await receiver.forgetPairing(receiver.pairedDevices.value.single.id);
    expect(receiver.hasIncomingSession, isFalse);
    await expectLater(
      _state(sender, restarted),
      throwsA(isA<ZenifyConnectException>()),
    );
  });

  test(
    'disabling the receiver cancels its consent dialog and leaves no saved key',
    () async {
      final opened = Completer<ZenifyConnectPairingRequest>();
      await startReceiver(
        approve: (request) {
          opened.complete(request);
          return Completer<bool>().future;
        },
      );
      final peer = await startSender(sender);
      final failed = expectLater(sender.pair(peer), throwsA(isA<Exception>()));
      final request = await opened.future.timeout(const Duration(seconds: 5));
      await _disable(receiver);
      await request.ended;
      await failed;
      expect(receiver.receiverPort, isNull);
      expect(sender.pairedDevices.value, isEmpty);
      expect(receiver.pairedDevices.value, isEmpty);
    },
  );

  test('closing the link stops a handoff during media loading', () async {
    await startReceiver();
    final peer = await startSender(sender);
    await sender.pair(peer);

    final entered = Completer<void>();
    final allowPlayback = Completer<void>();
    playback.beforePlay = () {
      entered.complete();
      return allowPlayback.future;
    };
    final failed = expectLater(_play(sender, peer), throwsA(isA<Exception>()));
    await entered.future.timeout(const Duration(seconds: 5));
    expect(receiver.hasIncomingSession, isTrue);
    await _closeLink(sender, peer);
    expect(sender.hasOutgoingSession, isFalse);
    // Let the receiver see the dropped link before the load finishes.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    allowPlayback.complete();
    await failed;
    expect(receiver.hasIncomingSession, isFalse);
    expect(playback.queue, isEmpty);
    expect(playback.playing, isFalse);
  });

  test(
    'disabling the sender and closing the link revokes a pending handoff',
    () async {
      await startReceiver();
      final peer = await startSender(sender);
      await sender.pair(peer);
      final entered = Completer<void>();
      final allowPlayback = Completer<void>();
      playback.beforePlay = () {
        entered.complete();
        return allowPlayback.future;
      };
      final failed = expectLater(
        _play(sender, peer),
        throwsA(isA<Exception>()),
      );
      await entered.future.timeout(const Duration(seconds: 5));
      await _disable(sender);
      await _closeLink(sender, peer);
      expect(sender.peers.value, isEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      allowPlayback.complete();
      await failed;
      expect(receiver.hasIncomingSession, isFalse);
      expect(playback.queue, isEmpty);
    },
  );

  test(
    'an update cannot claim a receiver after local playback took over',
    () async {
      await startReceiver();
      final peer = await startSender(sender);
      await sender.pair(peer);
      await _play(sender, peer);
      receiver.releaseReceiverSession();
      await expectLater(
        _play(sender, peer),
        throwsA(
          isA<ZenifyConnectException>().having(
            (error) => error.code,
            'code',
            'not_controlling',
          ),
        ),
      );
      expect(receiver.hasIncomingSession, isFalse);
      expect(playback.lastUpdating, isFalse);
    },
  );

  test('forgetting on the sender can be recovered by fresh consent', () async {
    var approvals = 0;
    Future<bool> approve(ZenifyConnectPairingRequest _) async {
      approvals++;
      return true;
    }

    await startReceiver(approve: approve);
    final peer = await startSender(sender);
    await sender.pair(peer);
    await sender.forgetPeer(peer);
    expect(sender.pairedDevices.value, isEmpty);
    expect(receiver.pairedDevices.value.single.incoming, isTrue);

    // A receiver restart clears its per-address pairing cooldown.
    await _disable(receiver);
    await startReceiver(approve: approve);
    await _disable(sender);
    final refreshedPeer = await startSender(sender);
    await sender.pair(refreshedPeer);
    expect(sender.pairedDevices.value.single.outgoing, isTrue);
    expect(receiver.pairedDevices.value.single.incoming, isTrue);
    expect(approvals, 2);
    expect((await _play(sender, refreshedPeer)).ytid, 'video000001');
  });

  test(
    'sender cancellation closes both dialogs before committing a key',
    () async {
      final opened = Completer<ZenifyConnectPairingRequest>();
      await startReceiver(
        approve: (request) {
          opened.complete(request);
          return Completer<bool>().future;
        },
      );
      final peer = await startSender(
        sender,
        approve: (_) => Completer<bool>().future,
      );
      final failed = expectLater(sender.pair(peer), throwsA(isA<Exception>()));
      final request = await opened.future.timeout(const Duration(seconds: 5));
      await sender.cancelPairing(peer);
      await request.ended.timeout(const Duration(seconds: 5));
      await failed;
      expect(sender.pairedDevices.value, isEmpty);
      expect(receiver.pairedDevices.value, isEmpty);
    },
  );

  test('rejects an authorized request replay and rejects a non-owner after pairing', () async {
    await startReceiver();
    final peer = await startSender(sender);
    await sender.pair(peer);
    await _play(sender, peer);

    final senderId = senderStorage.get('zenifyConnectV1Identity') as String;
    final records = senderStorage.get('zenifyConnectV1Pairings') as Map;
    final key = (records[peer.id] as Map)['outgoing'] as String;
    const path = '/remote/control';
    final uri = Uri.http('${peer.host}:${peer.port}', path);
    final issued = DateTime.now().millisecondsSinceEpoch;
    final box = await AesGcm.with256bits().encrypt(
      utf8.encode(
        jsonEncode({
          'id': 'abcde12345abcde1234567',
          'issued': issued,
          'payload': {'command': 'togglePlay'},
        }),
      ),
      secretKey: SecretKey(base64Url.decode(key)),
      aad: utf8.encode(
        'zenify-connect-v1|$path|$senderId|${peer.id}|${peer.epoch}|request',
      ),
    );
    final body = jsonEncode({
      'sender': senderId,
      'receiver': peer.id,
      'epoch': peer.epoch,
      'payload': {
        'nonce': base64UrlEncode(box.nonce),
        'cipher': base64UrlEncode(box.cipherText),
        'mac': base64UrlEncode(box.mac.bytes),
      },
    });
    expect((await http.post(uri, body: body)).statusCode, 200);
    expect(playback.controls, 1);
    expect((await http.post(uri, body: body)).statusCode, 400);
    expect(playback.controls, 1);

    // Use a second process identity, but the same loopback address in this harness.
    await Future<void>.delayed(const Duration(seconds: 3));
    final other = device(otherStorage);
    addTearDown(() => _disable(other));
    final otherPeer = await startSender(other);
    await other.pair(otherPeer);
    await expectLater(
      _play(other, otherPeer),
      throwsA(
        isA<ZenifyConnectException>().having((e) => e.code, 'code', 'busy'),
      ),
    );
    expect(playback.index, 0);
    expect(playback.controls, 1);
  });

  test('remote volume updates receiver volume and state', () async {
    await startReceiver();
    final peer = await startSender(sender);
    await sender.pair(peer);
    final initial = await _play(sender, peer);
    expect(initial.volume, closeTo(0.8, 0.001));

    final updated = await _request(sender, peer, {
      'type': 'setVolume',
      'volume': 0.35,
    });
    expect(playback.volume, closeTo(0.35, 0.001));
    expect(updated.volume, closeTo(0.35, 0.001));
  });

  test(
    'one-way paired devices can swap in both directions with discoverOnDemand',
    () async {
      final probe2 = await RawDatagramSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final senderUdpPort = probe2.port;
      probe2.close();

      final phone = ZenifyConnectService.testing(
        storage: () => senderStorage,
        discoveryPort: udpPort,
        receiveDiscoveryPort: senderUdpPort,
      );
      final desktop = ZenifyConnectService.testing(
        storage: () => receiverStorage,
        discoveryPort: senderUdpPort,
        receiveDiscoveryPort: udpPort,
      );
      addTearDown(() async {
        await _disable(phone);
        await _disable(desktop);
      });

      final phonePlayback = _Receiver();
      final swappedTo = Completer<ZenifyConnectPeer>();
      var takeovers = 0;

      await desktop.configure(
        discover: true,
        receive: true,
        discoverOnDemand: true,
        name: 'Desktop',
        receiver: playback,
        approvePairing: (_) async => true,
        approveOutgoing: (_) async => true,
        onSwapRequested: (peer) async {
          if (!swappedTo.isCompleted) swappedTo.complete(peer);
        },
        onTakeoverFromPeer: () async {
          takeovers++;
        },
      );
      await phone.configure(
        discover: true,
        receive: true,
        discoverOnDemand: true,
        name: 'Phone',
        receiver: phonePlayback,
        approvePairing: (_) async => true,
        approveOutgoing: (_) async => true,
        onTakeoverFromPeer: () async {
          takeovers++;
        },
      );

      final closePhoneDiscovery = phone.openDiscoveryView();
      final peer = await _discover(phone);
      await phone.pair(peer);
      await _play(phone, peer);
      closePhoneDiscovery();

      // Controller -> Receiver swap (unpaired in reverse direction, desktop
      // has no open discovery view).
      await phone.swapOverLink(peer, await _link(phone, peer));
      _heldLinks[phone]
        ?..link = null
        ..peerId = null
        ..loaded = false;
      final reversePeer = await swappedTo.future.timeout(
        const Duration(seconds: 5),
      );
      final closeDesktopDiscovery = desktop.openDiscoveryView();
      await desktop.pair(reversePeer);
      final reverseState = await _play(desktop, reversePeer);
      closeDesktopDiscovery();
      expect(reverseState.playing, isTrue);
      expect(desktop.hasOutgoingSession, isTrue);
      expect(phone.hasIncomingSession, isTrue);

      // Receiver -> Controller takeover directly via /remote/play while the
      // current controller still holds outgoing ownership.
      phone.releaseReceiverSession();
      final closePhoneAgain = phone.openDiscoveryView();
      final desktopPeer = await _discover(phone);
      final backState = await _play(phone, desktopPeer);
      closePhoneAgain();
      expect(backState.playing, isTrue);
      expect(phone.hasOutgoingSession, isTrue);
      expect(desktop.hasIncomingSession, isTrue);
      expect(takeovers, greaterThanOrEqualTo(1));
    },
  );
}
