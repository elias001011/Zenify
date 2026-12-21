import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:musify/services/zenify_connect_cast_session.dart';
import 'package:musify/services/zenify_connect_service.dart';

// Direct-TCP tests for the Connect hardening that does not need UDP
// discovery: pairing cooldown (C1), signed address probe (C2 receiver
// side) and the per-host in-flight limit (C4).

const _receiverId = 'BBBBBBBBBBBBBBBBBBBBBB';
const _senderId = 'CCCCCCCCCCCCCCCCCCCCCC';
final _pairKey = base64UrlEncode(List.filled(32, 7));

class _Receiver implements ZenifyConnectReceiver {
  final commands = <ZenifyConnectCommand>[];
  var plays = 0;

  @override
  Future<ZenifyConnectState> play({
    required List<Map<String, dynamic>> queue,
    required int index,
    required Duration position,
    required bool playing,
    required bool updating,
    required bool Function() stillValid,
  }) async {
    plays++;
    return state();
  }

  @override
  Future<ZenifyConnectState> control(
    ZenifyConnectCommand command, {
    Duration? position,
    required bool Function() stillValid,
  }) async {
    commands.add(command);
    return state();
  }

  @override
  ZenifyConnectState state() => const ZenifyConnectState(
    index: 0,
    position: Duration(seconds: 5),
    duration: Duration(minutes: 3),
    playing: true,
    ytid: 'video000001',
  );
}

Future<Map<String, dynamic>> _seal(
  String key,
  Map<String, dynamic> message,
  String context,
) async {
  final box = await AesGcm.with256bits().encrypt(
    utf8.encode(jsonEncode(message)),
    secretKey: SecretKey(base64Url.decode(base64Url.normalize(key))),
    aad: utf8.encode(context),
  );
  return {
    'nonce': base64UrlEncode(box.nonce),
    'cipher': base64UrlEncode(box.cipherText),
    'mac': base64UrlEncode(box.mac.bytes),
  };
}

Future<Map<String, dynamic>> _open(
  String key,
  Map<String, dynamic> sealed,
  String context,
) async {
  List<int> bytes(String field) =>
      base64Url.decode(base64Url.normalize(sealed[field] as String));
  final clear = await AesGcm.with256bits().decrypt(
    SecretBox(bytes('cipher'), nonce: bytes('nonce'), mac: Mac(bytes('mac'))),
    secretKey: SecretKey(base64Url.decode(base64Url.normalize(key))),
    aad: utf8.encode(context),
  );
  return jsonDecode(utf8.decode(clear)) as Map<String, dynamic>;
}

/// A receiver that only completes the WebSocket upgrade and records the
/// frames it gets; the encrypted payloads are never answered.
class _FakeWsReceiver {
  HttpServer? _server;
  WebSocket? socket;
  int requests = 0;
  final frames = <dynamic>[];
  Future<void> Function(int request)? beforeUpgrade;

  int get port => _server!.port;

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0)
      ..listen((request) async {
      final number = ++requests;
      await beforeUpgrade?.call(number);
      try {
        socket = await WebSocketTransformer.upgrade(request)
          ..listen(frames.add, onError: (_) {}, onDone: () {});
      } on Object {
        // The client may have given up while the upgrade was held.
      }
      });
  }

  Future<void> close() async {
    await socket?.close();
    await _server?.close(force: true);
  }
}

void main() {
  late Directory temp;
  late Box<dynamic> box;
  late ZenifyConnectService service;
  late HttpClient client;

  Future<void> start({
    bool approve = true,
    Future<bool> Function(ZenifyConnectPairingRequest)? approver,
    _Receiver? receiver,
    Future<void> Function(ZenifyConnectPeer)? onSwapRequested,
  }) async {
    await box.put('zenifyConnectV1Identity', _receiverId);
    await box.put('zenifyConnectV1Pairings', {
      _senderId: {'name': 'Sender', 'incoming': _pairKey},
    });
    await service.configure(
      discover: false,
      receive: true,
      name: 'Receiver',
      receiver: receiver ?? _Receiver(),
      approvePairing: approver ?? (_) async => approve,
      onSwapRequested: onSwapRequested,
    );
  }

  /// Configures [service] as a controller paired with [_receiverId], with
  /// discovery on demand so no UDP polling runs.
  Future<ZenifyConnectPeer> startController(int port) async {
    await box.put('zenifyConnectV1Identity', _senderId);
    await box.put('zenifyConnectV1Pairings', {
      _receiverId: {'name': 'Receiver', 'outgoing': _pairKey},
    });
    await service.configure(
      discover: true,
      receive: false,
      discoverOnDemand: true,
      name: 'Controller',
    );
    return ZenifyConnectPeer(
      id: _receiverId,
      name: 'Receiver',
      host: '127.0.0.1',
      port: port,
      paired: true,
      epoch: 'AAAAAAAAAAAAAAAAAAAAAA',
    );
  }

  Uri uri(String path) => Uri(
    scheme: 'http',
    host: '127.0.0.1',
    port: service.receiverPort,
    path: path,
  );

  Future<(int, Map<String, dynamic>)> post(
    String path,
    Map<String, dynamic> body,
  ) async {
    final request = await client.postUrl(uri(path));
    request.headers.contentType = ContentType.json;
    request.write(jsonEncode(body));
    final response = await request.close();
    final text = await utf8.decoder.bind(response).join();
    return (response.statusCode, jsonDecode(text) as Map<String, dynamic>);
  }

  /// One signed HTTP command from the paired sender, as an older
  /// controller still sends them; returns the status and the opened reply.
  Future<(int, Map<String, dynamic>)> signed(
    String path,
    Map<String, dynamic> payload,
    String nonce, {
    String key = '',
    String sender = _senderId,
  }) async {
    final epoch = service.receiverEpoch!;
    final context = 'zenify-connect-v1|$path|$sender|$_receiverId|$epoch';
    final envelope = {
      'sender': sender,
      'receiver': _receiverId,
      'epoch': epoch,
      'payload': await _seal(key.isEmpty ? _pairKey : key, {
        'id': nonce,
        'issued': DateTime.now().millisecondsSinceEpoch,
        'payload': payload,
      }, '$context|request'),
    };
    final (int, Map<String, dynamic>) result;
    if (path == '/remote/state') {
      final request = await client.getUrl(uri(path));
      request.headers.set(
        HttpHeaders.authorizationHeader,
        'ZenifyConnect ${base64UrlEncode(utf8.encode(jsonEncode(envelope)))}',
      );
      final response = await request.close();
      final text = await utf8.decoder.bind(response).join();
      result = (
        response.statusCode,
        jsonDecode(text) as Map<String, dynamic>,
      );
    } else {
      result = await post(path, envelope);
    }
    final (status, reply) = result;
    if (status != HttpStatus.ok) return (status, reply);
    final clear = await _open(
      key.isEmpty ? _pairKey : key,
      reply['payload'] as Map<String, dynamic>,
      '$context|response',
    );
    expect(clear['id'], nonce);
    return (status, clear);
  }

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('zenify-connect-limits');
    Hive.init(temp.path);
    box = await Hive.openBox('receiver');
    service = ZenifyConnectService.testing(
      storage: () => box,
      discoveryPort: 53532,
    );
    client = HttpClient()..findProxy = (_) => 'DIRECT';
  });

  tearDown(() async {
    client.close(force: true);
    await service.configure(discover: false, receive: false, name: 'Test');
    await Hive.close();
    await temp.delete(recursive: true);
  });

  test('C4: third in-flight request from one host is busy', () async {
    await start();
    // Two requests whose bodies never finish hold both per-host slots.
    final held = <HttpClientRequest>[];
    for (var i = 0; i < 2; i++) {
      final request = await client.postUrl(uri('/remote/pair'))
        ..headers.contentType = ContentType.json
        ..contentLength = 100
        ..write('{"step":');
      await request.flush();
      held.add(request);
    }
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final (status, body) = await post('/remote/pair', {'step': 'cancel'});
    expect(status, HttpStatus.conflict);
    expect(body['error'], 'busy');
    for (final request in held) {
      request.abort();
    }
  });

  test(
    'C2: signed state probe from paired non-controller proves identity only',
    () async {
      await start();
      final epoch = service.receiverEpoch!;
      const context = 'zenify-connect-v1|/remote/state|$_senderId|$_receiverId';
      final envelope = {
        'sender': _senderId,
        'receiver': _receiverId,
        'epoch': epoch,
        'payload': await _seal(_pairKey, {
          'id': 'DDDDDDDDDDDDDDDDDDDDDD',
          'issued': DateTime.now().millisecondsSinceEpoch,
          'payload': <String, dynamic>{'probe': true},
        }, '$context|$epoch|request'),
      };
      final request = await client.getUrl(uri('/remote/state'));
      request.headers.set(
        HttpHeaders.authorizationHeader,
        'ZenifyConnect ${base64UrlEncode(utf8.encode(jsonEncode(envelope)))}',
      );
      final response = await request.close();
      final reply = jsonDecode(
        await utf8.decoder.bind(response).join(),
      ) as Map<String, dynamic>;
      expect(response.statusCode, HttpStatus.ok);
      final clear = await _open(
        _pairKey,
        reply['payload'] as Map<String, dynamic>,
        '$context|$epoch|response',
      );
      final state = clear['state'] as Map<String, dynamic>;
      // Empty proof state, not the receiver's real playback state.
      expect(state['index'], -1);
      expect(state['playing'], isFalse);
    },
  );

  test('C1: declined pairing puts the host in cooldown', () async {
    await start(approve: false);
    final epoch = service.receiverEpoch!;
    final exchange = X25519();
    Future<Map<String, dynamic>> begin(String sender) async {
      final local = await exchange.newKeyPair();
      final clientKey = base64UrlEncode((await local.extractPublicKey()).bytes);
      final (status, challenge) = await post('/remote/pair', {
        'step': 'begin',
        'sender': sender,
        'name': 'Attacker',
        'receiver': _receiverId,
        'epoch': epoch,
        'publicKey': clientKey,
        'replace': false,
      });
      expect(status, HttpStatus.ok, reason: '$challenge');
      final nonce = challenge['challenge'] as String;
      final context =
          'zenify-connect-v1|pair|$sender|$_receiverId|$epoch|$nonce'
          '|$clientKey|${challenge['publicKey']}';
      final shared = await exchange.sharedSecretKey(
        keyPair: local,
        remotePublicKey: SimplePublicKey(
          base64Url.decode(
            base64Url.normalize(challenge['publicKey'] as String),
          ),
          type: KeyPairType.x25519,
        ),
      );
      final derived = await Hkdf(hmac: Hmac.sha256(), outputLength: 36)
          .deriveKey(
            secretKey: SecretKey(await shared.extractBytes()),
            info: utf8.encode(context),
          );
      final key = base64UrlEncode(
        Uint8List.fromList(await derived.extractBytes()).sublist(0, 32),
      );
      final (confirmStatus, confirmBody) = await post('/remote/pair', {
        'step': 'confirm',
        'challenge': nonce,
        'proof': await _seal(key, {'challenge': nonce}, '$context|confirm'),
      });
      expect(confirmStatus, HttpStatus.forbidden);
      expect(confirmBody['error'], 'pairing_declined');
      return challenge;
    }

    await begin('EEEEEEEEEEEEEEEEEEEEEE');
    // A fresh identity from the same host cannot reopen the dialog at once.
    final local = await exchange.newKeyPair();
    final (status, body) = await post('/remote/pair', {
      'step': 'begin',
      'sender': 'FFFFFFFFFFFFFFFFFFFFFF',
      'name': 'Attacker',
      'receiver': _receiverId,
      'epoch': epoch,
      'publicKey': base64UrlEncode((await local.extractPublicKey()).bytes),
      'replace': false,
    });
    expect(status, HttpStatus.conflict);
    expect(body['error'], 'busy');
  });

  test('cancelling own pairing does not trigger the decline cooldown',
      () async {
    // The dialog stays open until the attempt ends, then answers false,
    // like the real one closing on cancel.
    await start(
      approver: (request) async {
        await request.ended;
        return false;
      },
    );
    final epoch = service.receiverEpoch!;
    final exchange = X25519();
    const sender = 'EEEEEEEEEEEEEEEEEEEEEE';
    final local = await exchange.newKeyPair();
    final clientKey = base64UrlEncode((await local.extractPublicKey()).bytes);
    final (status, challenge) = await post('/remote/pair', {
      'step': 'begin',
      'sender': sender,
      'name': 'Sender',
      'receiver': _receiverId,
      'epoch': epoch,
      'publicKey': clientKey,
      'replace': false,
    });
    expect(status, HttpStatus.ok, reason: '$challenge');
    final nonce = challenge['challenge'] as String;
    final context =
        'zenify-connect-v1|pair|$sender|$_receiverId|$epoch|$nonce'
        '|$clientKey|${challenge['publicKey']}';
    final shared = await exchange.sharedSecretKey(
      keyPair: local,
      remotePublicKey: SimplePublicKey(
        base64Url.decode(base64Url.normalize(challenge['publicKey'] as String)),
        type: KeyPairType.x25519,
      ),
    );
    final derived = await Hkdf(hmac: Hmac.sha256(), outputLength: 36)
        .deriveKey(
          secretKey: SecretKey(await shared.extractBytes()),
          info: utf8.encode(context),
        );
    final key = base64UrlEncode(
      Uint8List.fromList(await derived.extractBytes()).sublist(0, 32),
    );
    final confirming = post('/remote/pair', {
      'step': 'confirm',
      'challenge': nonce,
      'proof': await _seal(key, {'challenge': nonce}, '$context|confirm'),
    });
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final (cancelStatus, _) = await post('/remote/pair', {
      'step': 'cancel',
      'challenge': nonce,
      'proof': await _seal(key, {'challenge': nonce}, '$context|cancel'),
    });
    expect(cancelStatus, HttpStatus.ok);
    final (confirmStatus, confirmBody) = await confirming;
    expect(confirmStatus, HttpStatus.forbidden);
    expect(confirmBody['error'], 'pairing_declined');

    // Only the 3 s begin throttle applies, not the 15 s decline cooldown:
    // a fresh attempt from the same host goes through right after it.
    await Future<void>.delayed(const Duration(milliseconds: 3200));
    final retry = await exchange.newKeyPair();
    final (retryStatus, retryBody) = await post('/remote/pair', {
      'step': 'begin',
      'sender': 'FFFFFFFFFFFFFFFFFFFFFF',
      'name': 'Sender',
      'receiver': _receiverId,
      'epoch': epoch,
      'publicKey': base64UrlEncode((await retry.extractPublicKey()).bytes),
      'replace': false,
    });
    expect(retryStatus, HttpStatus.ok, reason: '$retryBody');
  });

  test('K1: an unfocused desktop window still counts as in view', () {
    // Linux/Windows report inactive for a visible window without focus;
    // only paused/hidden/detached mean the dialog cannot be seen.
    expect(zenifyConnectAppInView(AppLifecycleState.resumed), isTrue);
    expect(zenifyConnectAppInView(AppLifecycleState.inactive), isTrue);
    expect(zenifyConnectAppInView(null), isTrue);
    expect(zenifyConnectAppInView(AppLifecycleState.paused), isFalse);
    expect(zenifyConnectAppInView(AppLifecycleState.hidden), isFalse);
    expect(zenifyConnectAppInView(AppLifecycleState.detached), isFalse);
  });

  test('K1: pairing while out of view is busy, with no decline cooldown',
      () async {
    var approvals = 0;
    await start(
      approver: (_) async {
        approvals++;
        return true;
      },
    );
    final epoch = service.receiverEpoch!;
    final exchange = X25519();
    Future<(int, Map<String, dynamic>)> begin() async {
      final local = await exchange.newKeyPair();
      return post('/remote/pair', {
        'step': 'begin',
        'sender': 'EEEEEEEEEEEEEEEEEEEEEE',
        'name': 'Sender',
        'receiver': _receiverId,
        'epoch': epoch,
        'publicKey': base64UrlEncode((await local.extractPublicKey()).bytes),
        'replace': false,
      });
    }

    service.setAppForeground(false);
    final (status, body) = await begin();
    expect(status, HttpStatus.conflict, reason: '$body');
    expect(body['error'], 'busy');
    expect(approvals, 0);

    // No challenge and no cooldown were recorded: as soon as the app is
    // back in view the same host can start pairing.
    service.setAppForeground(true);
    final (retryStatus, retryBody) = await begin();
    expect(retryStatus, HttpStatus.ok, reason: '$retryBody');
    expect(retryBody['challenge'], isA<String>());
  });

  test('K2: inactive lifecycle still counts as foreground for the session',
      () async {
    final receiver = _FakeWsReceiver();
    await receiver.start();
    addTearDown(receiver.close);
    final peer = await startController(receiver.port);
    final session = ZenifyConnectCastSession(
      peer,
      service,
      onEntryChanged: (_, _) {},
    );
    addTearDown(session.dispose);
    await session.connect();
    expect(service.hasOutgoingSession, isTrue);

    // A visible but unfocused desktop window reports inactive; the
    // session must stay foreground and re-sync state over the link.
    session.didChangeAppLifecycleState(AppLifecycleState.inactive);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(receiver.frames, isNotEmpty);
    await session.disconnect();
  });

  test('K3: cancelling during the WebSocket handshake frees the owner',
      () async {
    final receiver = _FakeWsReceiver();
    await receiver.start();
    addTearDown(receiver.close);
    final seen = Completer<void>();
    receiver.beforeUpgrade = (_) async {
      if (!seen.isCompleted) seen.complete();
      await Future<void>.delayed(const Duration(milliseconds: 300));
    };
    final peer = await startController(receiver.port);
    final session = ZenifyConnectCastSession(
      peer,
      service,
      onEntryChanged: (_, _) {},
    );
    addTearDown(session.dispose);
    final connecting = session.connect();
    await seen.future;
    await session.disconnect();
    await connecting;
    // The handshake finished after the disconnect and claimed the
    // outgoing owner; it must be released again.
    expect(service.hasOutgoingSession, isFalse);
  });

  test('K3: cancelling during a reconnect handshake frees the owner',
      () async {
    final receiver = _FakeWsReceiver();
    await receiver.start();
    addTearDown(receiver.close);
    final reconnectSeen = Completer<void>();
    receiver.beforeUpgrade = (request) async {
      if (request == 2) {
        if (!reconnectSeen.isCompleted) reconnectSeen.complete();
        await Future<void>.delayed(const Duration(milliseconds: 400));
      }
    };
    final peer = await startController(receiver.port);
    final session = ZenifyConnectCastSession(
      peer,
      service,
      onEntryChanged: (_, _) {},
    );
    addTearDown(session.dispose);
    await session.connect();
    expect(service.hasOutgoingSession, isTrue);
    await receiver.socket!.close();
    await reconnectSeen.future.timeout(const Duration(seconds: 5));
    await session.disconnect();
    await Future<void>.delayed(const Duration(milliseconds: 700));
    expect(service.hasOutgoingSession, isFalse);
  });

  test('K4: refreshPeerOnce retargets the pinned outgoing peer', () async {
    final oldReceiver = _FakeWsReceiver();
    await oldReceiver.start();
    addTearDown(oldReceiver.close);
    final newReceiver = _FakeWsReceiver();
    await newReceiver.start();
    addTearDown(newReceiver.close);
    final peer = await startController(oldReceiver.port);
    final link = await service.connectLink(peer);
    expect(service.hasOutgoingSession, isTrue);
    await link.close();

    // The receiver restarted on a new port with a new epoch; discovery
    // finds it there while the session still pins the dead endpoint.
    await oldReceiver.close();
    final restarted = ZenifyConnectPeer(
      id: peer.id,
      name: peer.name,
      host: peer.host,
      port: newReceiver.port,
      paired: true,
      epoch: 'BBBBBBBBBBBBBBBBBBBBBB',
    );
    service.debugSeedDiscoveredPeer(restarted);
    final refreshed = await service.refreshPeerOnce(peer);
    expect(refreshed?.port, newReceiver.port);

    // The next link must go to the refreshed endpoint, not the pinned
    // dead one (discovery is closed again by now, clearing the found
    // peer, so only the pin can carry it).
    final relinked = await service.connectLink(refreshed!);
    await relinked.close();
    service.releaseOutgoingSession(peer);
  });

  test(
    'pairing over HTTP stores the key the signed state probe then uses',
    () async {
      await start();
      final epoch = service.receiverEpoch!;
      const sender = 'EEEEEEEEEEEEEEEEEEEEEE';
      final exchange = X25519();
      final local = await exchange.newKeyPair();
      final clientKey = base64UrlEncode(
        (await local.extractPublicKey()).bytes,
      );
      final (status, challenge) = await post('/remote/pair', {
        'step': 'begin',
        'sender': sender,
        'name': 'Sender',
        'receiver': _receiverId,
        'epoch': epoch,
        'publicKey': clientKey,
        'replace': false,
      });
      expect(status, HttpStatus.ok, reason: '$challenge');
      final nonce = challenge['challenge'] as String;
      final context =
          'zenify-connect-v1|pair|$sender|$_receiverId|$epoch|$nonce'
          '|$clientKey|${challenge['publicKey']}';
      final shared = await exchange.sharedSecretKey(
        keyPair: local,
        remotePublicKey: SimplePublicKey(
          base64Url.decode(
            base64Url.normalize(challenge['publicKey'] as String),
          ),
          type: KeyPairType.x25519,
        ),
      );
      final derived = await Hkdf(hmac: Hmac.sha256(), outputLength: 36)
          .deriveKey(
            secretKey: SecretKey(await shared.extractBytes()),
            info: utf8.encode(context),
          );
      final key = base64UrlEncode(
        Uint8List.fromList(await derived.extractBytes()).sublist(0, 32),
      );

      final (confirmStatus, confirmBody) = await post('/remote/pair', {
        'step': 'confirm',
        'challenge': nonce,
        'proof': await _seal(key, {'challenge': nonce}, '$context|confirm'),
      });
      expect(confirmStatus, HttpStatus.ok, reason: '$confirmBody');
      final accepted = await _open(
        key,
        confirmBody['proof'] as Map<String, dynamic>,
        '$context|accepted',
      );
      expect(accepted['challenge'], nonce);

      final (finalizeStatus, finalizeBody) = await post('/remote/pair', {
        'step': 'finalize',
        'challenge': nonce,
        'proof': await _seal(key, {'challenge': nonce}, '$context|finalize'),
      });
      expect(finalizeStatus, HttpStatus.ok, reason: '$finalizeBody');
      final approved = await _open(
        key,
        finalizeBody['proof'] as Map<String, dynamic>,
        '$context|approved',
      );
      expect(approved['challenge'], nonce);

      // The stored key now answers the signed address probe.
      final (probeStatus, probe) = await signed(
        '/remote/state',
        {'probe': true},
        'GGGGGGGGGGGGGGGGGGGGGG',
        key: key,
        sender: sender,
      );
      expect(probeStatus, HttpStatus.ok, reason: '$probe');
      expect((probe['state'] as Map)['index'], -1);
    },
  );

  test('HTTP control stop ends the incoming session', () async {
    final receiver = _Receiver();
    await start(receiver: receiver);
    final (playStatus, _) = await signed('/remote/play', {
      'queue': [
        {'ytid': 'video000001', 'title': 'Song', 'artist': 'Artist'},
      ],
      'index': 0,
      'position': 0,
      'playing': true,
      'updating': false,
    }, 'HHHHHHHHHHHHHHHHHHHHHH');
    expect(playStatus, HttpStatus.ok);
    expect(receiver.plays, 1);
    expect(service.hasIncomingSession, isTrue);

    final (status, reply) = await signed('/remote/control', {
      'command': 'stop',
    }, 'IIIIIIIIIIIIIIIIIIIIII');
    expect(status, HttpStatus.ok, reason: '$reply');
    expect(receiver.commands, [ZenifyConnectCommand.stop]);
    expect(service.hasIncomingSession, isFalse);
  });

  test('HTTP control swap hands over to the controller endpoint', () async {
    final receiver = _Receiver();
    final swappedTo = Completer<ZenifyConnectPeer>();
    await start(
      receiver: receiver,
      onSwapRequested: (peer) async {
        if (!swappedTo.isCompleted) swappedTo.complete(peer);
      },
    );
    final (playStatus, _) = await signed('/remote/play', {
      'queue': [
        {'ytid': 'video000001', 'title': 'Song', 'artist': 'Artist'},
      ],
      'index': 0,
      'position': 0,
      'playing': true,
      'updating': false,
    }, 'JJJJJJJJJJJJJJJJJJJJJJ');
    expect(playStatus, HttpStatus.ok);
    expect(service.hasIncomingSession, isTrue);

    final (status, reply) = await signed('/remote/control', {
      'command': 'swap',
      'port': 45678,
      'epoch': 'AAAAAAAAAAAAAAAAAAAAAA',
    }, 'KKKKKKKKKKKKKKKKKKKKKK');
    expect(status, HttpStatus.ok, reason: '$reply');
    final peer = await swappedTo.future.timeout(const Duration(seconds: 5));
    expect(peer.id, _senderId);
    expect(peer.port, 45678);
    expect(service.hasIncomingSession, isFalse);
  });

  test(
    'a receiver too old for the link is refused before pairing',
    () async {
      // A 0.4.0 receiver has no /remote/ws route: it answers the probe
      // 404 unknown_route, where a current one answers 400. Pairing with
      // it first would only fail afterwards, so nothing may pair.
      final requests = <String>[];
      final old = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => old.close(force: true));
      old.listen((request) async {
        requests.add('${request.method} ${request.uri.path}');
        await request.drain<void>();
        request.response.statusCode = HttpStatus.notFound;
        request.response.write(jsonEncode({'error': 'unknown_route'}));
        await request.response.close();
      });
      await box.put('zenifyConnectV1Identity', _senderId);
      await service.configure(
        discover: true,
        receive: false,
        discoverOnDemand: true,
        name: 'Controller',
      );
      final peer = ZenifyConnectPeer(
        id: _receiverId,
        name: 'Old receiver',
        host: '127.0.0.1',
        port: old.port,
        epoch: 'AAAAAAAAAAAAAAAAAAAAAA',
      );
      final session = ZenifyConnectCastSession(
        peer,
        service,
        onEntryChanged: (_, _) {},
      );
      addTearDown(session.dispose);

      await expectLater(
        session.connect(),
        throwsA(
          isA<ZenifyConnectException>().having(
            (error) => error.code,
            'code',
            'unknown_route',
          ),
        ),
      );
      expect(requests, ['GET /remote/ws']);
    },
  );

  test('K5: a sender clock a few minutes off still connects', () async {
    await start();
    final epoch = service.receiverEpoch!;
    const context = 'zenify-connect-v1|/remote/state|$_senderId|$_receiverId';
    Future<(int, Map<String, dynamic>)> probe(
      String nonce,
      Duration issuedOffset,
    ) async {
      final envelope = {
        'sender': _senderId,
        'receiver': _receiverId,
        'epoch': epoch,
        'payload': await _seal(_pairKey, {
          'id': nonce,
          'issued': DateTime.now().add(issuedOffset).millisecondsSinceEpoch,
          'payload': <String, dynamic>{'probe': true},
        }, '$context|$epoch|request'),
      };
      final request = await client.getUrl(uri('/remote/state'));
      request.headers.set(
        HttpHeaders.authorizationHeader,
        'ZenifyConnect ${base64UrlEncode(utf8.encode(jsonEncode(envelope)))}',
      );
      final response = await request.close();
      final reply = jsonDecode(
        await utf8.decoder.bind(response).join(),
      ) as Map<String, dynamic>;
      return (response.statusCode, reply);
    }

    // Three minutes of clock skew used to refuse every connection.
    final (status, _) = await probe(
      'DDDDDDDDDDDDDDDDDDDDDD',
      const Duration(minutes: -3),
    );
    expect(status, HttpStatus.ok);
    final (aheadStatus, _) = await probe(
      'EEEEEEEEEEEEEEEEEEEEEE',
      const Duration(minutes: 3),
    );
    expect(aheadStatus, HttpStatus.ok);

    // The replay window is still bounded.
    final (staleStatus, staleBody) = await probe(
      'FFFFFFFFFFFFFFFFFFFFFF',
      const Duration(minutes: -11),
    );
    expect(staleStatus, HttpStatus.badRequest);
    expect(staleBody['error'], 'invalid_nonce');
  });
}
