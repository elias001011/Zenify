import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' show AppLifecycleState;

import 'package:audio_service/audio_service.dart';
import 'package:crypto/crypto.dart' show sha1;
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:musify/services/lan_multicast_lock.dart';
import 'package:musify/utilities/platform_utils.dart';

part 'zenify_connect_link.dart';
part 'zenify_connect_protocol.dart';

/// Whether the app window can be seen. Desktop embedders report
/// [AppLifecycleState.inactive] for a visible window without focus, so
/// only paused/hidden/detached mean out of view.
bool zenifyConnectAppInView(AppLifecycleState? state) =>
    state != AppLifecycleState.paused &&
    state != AppLifecycleState.hidden &&
    state != AppLifecycleState.detached;

class ZenifyConnectPeer {
  const ZenifyConnectPeer({
    required this.id,
    required this.name,
    required this.host,
    required this.port,
    this.paired = false,
    this.epoch = '',
  });

  final String id;
  final String name;
  final String host;
  final int port;
  final bool paired;

  /// Changes whenever the receiver restarts, invalidating earlier commands.
  final String epoch;
}

class ZenifyConnectPairing {
  const ZenifyConnectPairing({
    required this.id,
    required this.name,
    required this.incoming,
    required this.outgoing,
  });

  final String id;
  final String name;
  final bool incoming;
  final bool outgoing;
}

class ZenifyConnectPairingRequest {
  const ZenifyConnectPairingRequest({
    required this.deviceName,
    required this.code,
    required this.ended,
  });

  final String deviceName;
  final String code;
  final Future<void> ended;
}

enum ZenifyConnectCommand {
  togglePlay('togglePlay'),
  play('play'),
  pause('pause'),
  seek('seek'),
  skipNext('next'),
  skipPrevious('previous'),
  stop('stop');

  const ZenifyConnectCommand(this._wireName);
  final String _wireName;
}

class ZenifyConnectState {
  const ZenifyConnectState({
    required this.index,
    required this.position,
    required this.duration,
    required this.playing,
    this.ytid,
    this.completedTracks,
    this.queueEnded = false,
    this.speed,
    this.volume,
    this.queue,
    this.queueVersion,
  });

  final int index;
  final Duration position;
  final Duration duration;
  final bool playing;
  final String? ytid;
  final int? completedTracks;
  final bool queueEnded;
  final double? speed;
  final double? volume;
  final List<Map<String, dynamic>>? queue;
  final int? queueVersion;

  Map<String, dynamic> _toMap() => {
    'index': index,
    'position': position.inMilliseconds,
    'duration': duration.inMilliseconds,
    'playing': playing,
    'ytid': ytid,
    if (completedTracks != null) 'completedTracks': completedTracks,
    if (queueEnded) 'queueEnded': true,
    if (speed != null) 'speed': speed,
    if (volume != null) 'volume': volume,
    if (queue != null) 'queue': queue,
    if (queueVersion != null) 'queueVersion': queueVersion,
  };

  static ZenifyConnectState fromMap(Map<String, dynamic> value) {
    final index = value['index'];
    final id = value['ytid'];
    final playing = value['playing'];
    final completed = value['completedTracks'];
    final rawQueue = value['queue'];
    final queueVersion = value['queueVersion'];
    if (index is! int ||
        index < -1 ||
        index >= ZenifyConnectService.maxQueueItems ||
        playing is! bool ||
        (completed != null && (completed is! int || completed < 0)) ||
        (queueVersion != null && (queueVersion is! int || queueVersion < 0)) ||
        (id != null && (id is! String || !_youtubeIdPattern.hasMatch(id)))) {
      throw const FormatException('Invalid Zenify Connect playback state');
    }
    return ZenifyConnectState(
      index: index,
      position: Duration(milliseconds: _milliseconds(value['position'])),
      duration: Duration(milliseconds: _milliseconds(value['duration'])),
      playing: playing,
      ytid: id as String?,
      completedTracks: completed as int?,
      queueEnded: value['queueEnded'] == true,
      speed: _playbackSpeed(value['speed']),
      volume: _volumeLevel(value['volume']),
      queue: rawQueue == null ? null : _queue(rawQueue),
      queueVersion: queueVersion as int?,
    );
  }
}

abstract interface class ZenifyConnectReceiver {
  Future<ZenifyConnectState> play({
    required List<Map<String, dynamic>> queue,
    required int index,
    required Duration position,
    required bool playing,
    required bool updating,
    required bool Function() stillValid,
  });

  Future<ZenifyConnectState> control(
    ZenifyConnectCommand command, {
    Duration? position,
    required bool Function() stillValid,
  });

  FutureOr<ZenifyConnectState> state();
}

typedef ZenifyConnectPlaybackOptions = ({
  double? speed,
  AudioServiceRepeatMode? repeat,
});

double? _playbackSpeed(Object? value) =>
    value is num && value.isFinite && value >= 0.25 && value <= 3
    ? value.toDouble()
    : null;

double? _volumeLevel(Object? value) =>
    value is num && value.isFinite && value >= 0 && value <= 1
    ? value.toDouble()
    : null;

Map<String, dynamic> _encodePlaybackOptions(
  ZenifyConnectPlaybackOptions options,
) => {
  if (options.speed case final speed?) 'speed': speed,
  if (options.repeat case final repeat?) 'repeat': repeat.name,
};

ZenifyConnectPlaybackOptions? _decodePlaybackOptions(Object? value) {
  if (value == null) return null;
  final options = _jsonObject(value);
  final speed = _playbackSpeed(options['speed']);
  final repeat = AudioServiceRepeatMode.values
      .where((mode) => mode.name == options['repeat'])
      .firstOrNull;
  if ((options.containsKey('speed') && speed == null) ||
      (options.containsKey('repeat') && repeat == null) ||
      (speed == null && repeat == null)) {
    throw const ZenifyConnectException('invalid_playback_options');
  }
  return (speed: speed, repeat: repeat);
}

abstract interface class ZenifyConnectOptionsReceiver
    implements ZenifyConnectReceiver {
  @override
  Future<ZenifyConnectState> play({
    required List<Map<String, dynamic>> queue,
    required int index,
    required Duration position,
    required bool playing,
    required bool updating,
    required bool Function() stillValid,
    ZenifyConnectPlaybackOptions? options,
  });

  Future<ZenifyConnectState> setPlaybackOptions(
    ZenifyConnectPlaybackOptions options, {
    required bool Function() stillValid,
  });

  void releasePlaybackOptions();
}

abstract interface class ZenifyConnectSleepReceiver {
  ZenifyConnectState setSleepAtTrackEnd(
    bool enabled, {
    required bool Function() stillValid,
  });
}

abstract interface class ZenifyConnectQueueReceiver {
  ZenifyConnectState syncQueue({
    required List<Map<String, dynamic>> queue,
    required int index,
    required int previousIndex,
    required bool Function() stillValid,
  });
}

abstract interface class ZenifyConnectVolumeReceiver {
  Future<ZenifyConnectState> setVolume(
    double volume, {
    required bool Function() stillValid,
  });
}

class ZenifyConnectException implements Exception {
  const ZenifyConnectException(this.code);
  final String code;

  @override
  String toString() => 'Zenify Connect: $code';
}

typedef _ApprovePairing = Future<bool> Function(
  ZenifyConnectPairingRequest request,
);

class _PairingKeys {
  const _PairingKeys({required this.name, this.incoming, this.outgoing});

  final String name;
  final String? incoming;
  final String? outgoing;

  Map<String, String> _toMap() => {
    'name': name,
    if (incoming != null) 'incoming': incoming!,
    if (outgoing != null) 'outgoing': outgoing!,
  };
}

class _PairingChallenge {
  const _PairingChallenge({
    required this.deviceId,
    required this.name,
    required this.host,
    required this.key,
    required this.code,
    required this.context,
    required this.expires,
    this.previousKey,
  });

  final String deviceId;
  final String name;
  final String host;
  final String key;
  final String code;
  final String context;
  final DateTime expires;
  final String? previousKey;

  _PairingChallenge _withExpiry(DateTime expires) => _PairingChallenge(
    deviceId: deviceId,
    name: name,
    host: host,
    key: key,
    code: code,
    context: context,
    expires: expires,
    previousKey: previousKey,
  );
}

typedef _OutgoingProof = ({
  ZenifyConnectPeer peer,
  String challenge,
  String key,
  String context,
});

class ZenifyConnectService {
  ZenifyConnectService._({
    required this._storage,
    this._discoveryPort = discoveryPortNumber,
    int? receiveDiscoveryPort,
    this._testAddress,
  }) : _receiveDiscoveryPort = receiveDiscoveryPort ?? _discoveryPort;

  @visibleForTesting
  factory ZenifyConnectService.testing({
    required Box<dynamic> Function() storage,
    required int discoveryPort,
    int? receiveDiscoveryPort,
  }) => ZenifyConnectService._(
    storage: storage,
    discoveryPort: discoveryPort,
    receiveDiscoveryPort: receiveDiscoveryPort,
    testAddress: InternetAddress.loopbackIPv4,
  );

  static final instance = ZenifyConnectService._(
    storage: () => Hive.box('userNoBackup'),
  );

  static const discoveryPortNumber = 53532;
  static const maxQueueItems = 500;
  static const _identityKey = 'zenifyConnectV1Identity';
  static const _pairingsKey = 'zenifyConnectV1Pairings';
  static final _mobileInterface = RegExp(
    // Same list as Local Sync: CLAT interfaces carry a v4- prefix.
    '^(v4-)?(rmnet|ccmni|pdp|ppp|wwan|tun|tap)',
    caseSensitive: false,
  );

  final Box<dynamic> Function() _storage;
  final int _discoveryPort;
  final int _receiveDiscoveryPort;
  final InternetAddress? _testAddress;
  final _peers = ValueNotifier<List<ZenifyConnectPeer>>([]);
  final _pairedDevices = ValueNotifier<List<ZenifyConnectPairing>>([]);
  final _outgoingPairing = ValueNotifier<ZenifyConnectPairingRequest?>(null);
  final _incomingController = ValueNotifier<String?>(null);
  final _incomingLinkActive = ValueNotifier<bool>(false);
  final _discovered = <String, ({ZenifyConnectPeer peer, DateTime expires})>{};
  final _keys = <String, _PairingKeys>{};
  final _challenges = <String, _PairingChallenge>{};
  final _approvedChallenges = <String, _PairingChallenge>{};
  final _seenNonces = <String, Map<String, int>>{};
  final _cancelledHandoffs = <String, Map<String, int>>{};
  final _revoked = <String>{};
  final _lastPairStart = <String, DateTime>{};
  final _inFlightByHost = <String, int>{};
  final _addressProbes = <String, DateTime>{};

  ValueListenable<List<ZenifyConnectPeer>> get peers => _peers;
  ValueListenable<List<ZenifyConnectPairing>> get pairedDevices =>
      _pairedDevices;
  ValueListenable<ZenifyConnectPairingRequest?> get outgoingPairing =>
      _outgoingPairing;

  /// The name of the device that is playing on this one, null when none is.
  ValueListenable<String?> get incomingController => _incomingController;

  /// The discovered or handshake-advertised peer currently controlling this
  /// receiver, if reachable.
  ZenifyConnectPeer? get incomingControllerPeer {
    final owner = _incomingOwner;
    if (owner == null) return null;
    final entry = _discovered[owner];
    final peer = (entry != null && entry.expires.isAfter(DateTime.now()))
        ? entry.peer
        : (_incomingPeer?.id == owner ? _incomingPeer : null);
    if (peer == null) return null;
    return ZenifyConnectPeer(
      id: peer.id,
      name: peer.name,
      host: peer.host,
      port: peer.port,
      epoch: peer.epoch,
      paired: _keys[peer.id]?.outgoing != null,
    );
  }

  /// Whether the active receiver session has an open bidirectional WebSocket
  /// link capable of receiving receiver-initiated track/queue updates.
  bool get hasLiveIncomingLink =>
      _incomingOwner != null &&
      _incomingLink != null &&
      !_incomingLink!.isClosed &&
      _incomingLinkOwner == _incomingOwner;

  /// Notifies listeners whenever the incoming WebSocket link opens or closes.
  ValueListenable<bool> get incomingLinkActive => _incomingLinkActive;

  bool get isSupportedPlatform =>
      _testAddress != null || isAndroidPlatform || isDesktopPlatform;
  bool get hasIncomingSession => _incomingOwner != null;
  bool get hasOutgoingSession => _outgoingOwner != null;

  String? _localId;
  bool _loadedStorage = false;
  String _name = 'Zenify';
  String? _epoch;
  String? _scanNonce;
  bool _discover = false;
  bool _discoverOnDemand = false;
  int _discoveryViews = 0;
  bool _receive = false;
  bool _configured = false;
  int _generation = 0;
  int _inFlightRequests = 0;
  String? _incomingOwner;
  String? _incomingHandoff;
  int _incomingGeneration = 0;
  String? _outgoingOwner;
  ZenifyConnectPeer? _pinnedOutgoingPeer;
  ({ZenifyConnectPeer peer, String requestId})? _outgoingHandoff;
  int _outgoingGeneration = 0;
  ZenifyConnectLink? _incomingLink;
  String? _incomingLinkOwner;
  ZenifyConnectPeer? _incomingPeer;
  bool _appForeground = true;
  Future<void> _multicastWork = Future.value();
  String? _incomingApprovalId;
  String? _incomingChallengeId;
  _PairingChallenge? _incomingChallenge;
  Timer? _incomingLease;
  Completer<void>? _incomingApproval;
  Completer<void>? _outgoingApproval;
  String? _outgoingApprovalId;
  _OutgoingProof? _outgoingProof;
  _ApprovePairing? _approvePairing;
  _ApprovePairing? _approveOutgoing;
  bool Function()? _canReceive;
  Future<void> Function(ZenifyConnectPeer peer)? _onSwapRequested;
  Future<void> Function()? _onTakeoverFromPeer;
  ZenifyConnectReceiver? _receiver;
  Future<void> _lifecycle = Future.value();
  Future<void> _storageOperations = Future.value();
  Future<void> _receiverOperations = Future.value();
  HttpServer? _server;
  HttpClient? _client;
  RawDatagramSocket? _receiverSocket;
  RawDatagramSocket? _senderSocket;
  LanMulticastLock? _multicast;
  Timer? _discoveryTimer;

  @visibleForTesting
  int? get receiverPort => _server?.port;

  @visibleForTesting
  String? get receiverEpoch => _epoch;

  /// Seeds a discovery result without UDP, for tests in environments
  /// where datagram sends are not permitted.
  @visibleForTesting
  void debugSeedDiscoveredPeer(ZenifyConnectPeer peer) {
    _discovered[peer.id] = (
      peer: peer,
      expires: DateTime.now().add(_peerLifetime),
    );
    _publishPeers();
  }

  /// Configure once after Hive opens and whenever the feature or Offline Mode
  /// changes. Await disabling both sides before closing the Hive boxes.
  Future<void> configure({
    required bool discover,
    required bool receive,
    required String name,
    bool discoverOnDemand = false,
    ZenifyConnectReceiver? receiver,
    _ApprovePairing? approvePairing,
    _ApprovePairing? approveOutgoing,
    bool Function()? canReceive,
    Future<void> Function(ZenifyConnectPeer peer)? onSwapRequested,
    Future<void> Function()? onTakeoverFromPeer,
  }) {
    _name = _deviceName(name);
    _receiver = receiver;
    _approvePairing = approvePairing;
    _approveOutgoing = approveOutgoing;
    _canReceive = canReceive;
    _onSwapRequested = onSwapRequested;
    _onTakeoverFromPeer = onTakeoverFromPeer;
    final wantDiscover = discover && isSupportedPlatform;
    final wantReceive = receive && isSupportedPlatform && receiver != null;
    _discoverOnDemand = discoverOnDemand;
    if (_configured && _discover == wantDiscover && _receive == wantReceive) {
      _syncDiscoveryPolling();
      return _lifecycle;
    }

    _configured = true;
    _discover = wantDiscover;
    _receive = wantReceive;
    final generation = ++_generation;
    final closing = _stopNetwork();
    final result = _lifecycle.then((_) async {
      await closing;
      if (generation != _generation || !isSupportedPlatform) return;
      await _loadStorage(createIdentity: _discover || _receive);
      if (generation != _generation || (!_discover && !_receive)) return;
      try {
        await _startNetwork(generation);
      } on Object {
        await _stopNetwork();
        if (generation == _generation) _configured = false;
        rethrow;
      }
    });
    _lifecycle = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<void> _loadStorage({required bool createIdentity}) async {
    if (!_loadedStorage) {
      final box = _storage();
      final id = box.get(_identityKey);
      if (_isId(id)) _localId = id as String;
      final saved = box.get(_pairingsKey);
      if (saved is Map) {
        for (final entry in saved.entries.take(_maxPairings)) {
          final record = entry.value;
          if (!_isId(entry.key) || record is! Map) continue;
          final incoming = _storedKey(record['incoming']);
          final outgoing = _storedKey(record['outgoing']);
          if (incoming == null && outgoing == null) continue;
          _keys[entry.key as String] = _PairingKeys(
            name: _deviceName(record['name']),
            incoming: incoming,
            outgoing: outgoing,
          );
        }
      }
      _loadedStorage = true;
      _publishKeys();
    }
    if (createIdentity && _localId == null) {
      final id = _newId();
      await _storage().put(_identityKey, id);
      _localId = id;
    }
  }

  String? _storedKey(Object? value) {
    try {
      _binary(value, maxLength: 32, exactLength: 32);
      return value as String;
    } on FormatException {
      return null;
    }
  }

  Future<void> _startNetwork(int generation) async {
    final address = _testAddress ?? InternetAddress.anyIPv4;

    if (_receive && generation == _generation) {
      final server = await HttpServer.bind(address, 0);
      if (generation != _generation) {
        await server.close(force: true);
        return;
      }
      server.idleTimeout = _ioTimeout;
      _server = server;
      _epoch = _newId();
      server.listen((request) => unawaited(_handle(request, generation)));
      final socket = await RawDatagramSocket.bind(
        address,
        _receiveDiscoveryPort,
      );
      if (generation != _generation) {
        socket.close();
        return;
      }
      _receiverSocket = socket;
      socket.listen(_answerDiscovery, onError: (_) {});
    }

    if (_discover && generation == _generation) {
      final socket = await RawDatagramSocket.bind(address, 0);
      if (generation != _generation) {
        socket.close();
        return;
      }
      _senderSocket = socket..broadcastEnabled = true;
      _client = HttpClient()
        ..connectionTimeout = _ioTimeout
        ..idleTimeout = _ioTimeout
        ..findProxy = (_) => 'DIRECT';
      socket.listen(_receiveDiscovery, onError: (_) {});
      _syncDiscoveryPolling();
    }
    _syncMulticastLock();
  }

  /// Tracks app foreground/background state so Android releases the Wi-Fi
  /// multicast lock and pauses UDP discovery while backgrounded.
  void setAppForeground(bool foreground) {
    if (_appForeground == foreground) return;
    _appForeground = foreground;
    _syncDiscoveryPolling();
  }

  void _syncMulticastLock() {
    if (!isAndroidPlatform || _testAddress != null) return;
    final generation = _generation;
    final wantLock =
        (_receive && _appForeground) || (_discover && _wantsDiscovery);
    _multicastWork = _multicastWork.then((_) async {
      final shouldHold =
          generation == _generation &&
          wantLock &&
          ((_receive && _appForeground) || (_discover && _wantsDiscovery));
      if (shouldHold == (_multicast != null)) return;
      try {
        if (shouldHold) {
          final lock = await LanMulticastLock.acquire();
          if (generation != _generation ||
              !((_receive && _appForeground) ||
                  (_discover && _wantsDiscovery))) {
            await lock.release();
          } else {
            _multicast = lock;
          }
        } else {
          final lock = _multicast;
          _multicast = null;
          await lock?.release();
        }
      } on Object {
        // Some devices let broadcasts through without this Android lock.
      }
    });
  }

  /// Keeps the device list fresh until the returned callback is called.
  VoidCallback openDiscoveryView() {
    _discoveryViews++;
    _syncDiscoveryPolling();
    var closed = false;
    return () {
      if (closed) return;
      closed = true;
      _discoveryViews--;
      _syncDiscoveryPolling();
    };
  }

  // Only poll UDP discovery while foregrounded and the picker is open or a
  // pairing is in flight; active sessions use the pinned peer over WebSocket.
  bool get _wantsDiscovery =>
      _appForeground &&
      (!_discoverOnDemand || _discoveryViews > 0 || _outgoingApproval != null);

  void _syncDiscoveryPolling() {
    final socket = _senderSocket;
    if (socket == null || !_wantsDiscovery) {
      _stopDiscoveryPolling();
      _syncMulticastLock();
      return;
    }
    _syncMulticastLock();
    if (_discoveryTimer != null) return;
    _discoveryTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      if (_wantsDiscovery) {
        unawaited(_broadcast(socket));
      } else {
        _stopDiscoveryPolling();
      }
    });
    unawaited(_broadcast(socket));
  }

  void _stopDiscoveryPolling() {
    _scanNonce = null;
    _discoveryTimer?.cancel();
    _discoveryTimer = null;
    _discovered.clear();
    if (_peers.value.isNotEmpty) _peers.value = [];
  }

  Future<void> _stopNetwork() async {
    final server = _server;
    final client = _client;
    final proof = _outgoingProof;
    final handoff = _outgoingHandoff;
    _server = null;
    _epoch = null;
    _receiverSocket?.close();
    _receiverSocket = null;
    _senderSocket?.close();
    _senderSocket = null;
    _client = null;
    _outgoingProof = null;
    _challenges.clear();
    _approvedChallenges.clear();
    _lastPairStart.clear();
    _seenNonces.clear();
    _cancelledHandoffs.clear();
    _stopDiscoveryPolling();
    _end(_incomingApproval);
    _end(_outgoingApproval);
    releaseReceiverSession(endedReason: 'stopped');
    _outgoingOwner = null;
    _pinnedOutgoingPeer = null;
    _outgoingHandoff = null;
    _outgoingGeneration++;
    await _multicastWork;
    final multicast = _multicast;
    _multicast = null;
    final closingServer = server?.close(force: true);
    if (client != null) {
      try {
        await Future.wait([
          if (proof != null) _postPairProof(proof, 'cancel', client: client),
          if (handoff != null) _notifyHandoffCancelled(handoff, client: client),
        ]).timeout(const Duration(seconds: 3));
      } on Object {
        // No network request may keep Zenify online after it is disabled.
      } finally {
        client.close(force: true);
      }
    }
    await closingServer;
    try {
      await multicast?.release();
    } on Object {
      // A detached engine has already lost its native multicast lock.
    }
    await _receiverOperations;
    await _storageOperations;
  }

  void _end(Completer<void>? signal) {
    if (signal != null && !signal.isCompleted) signal.complete();
  }

  bool _isLan(InternetAddress address) =>
      _isLanAddress(address, allowLoopback: _testAddress != null);

  Future<void> _broadcast(RawDatagramSocket socket) async {
    final timer = _discoveryTimer;
    _discovered.removeWhere(
      (_, device) => !device.expires.isAfter(DateTime.now()),
    );
    _publishPeers();
    final destinations = <String>{};
    if (_testAddress case final address?) {
      destinations.add(address.address);
    } else {
      try {
        final interfaces = await NetworkInterface.list(
          type: InternetAddressType.IPv4,
        );
        for (final interface in interfaces) {
          if (_mobileInterface.hasMatch(interface.name)) {
            continue;
          }
          for (final address in interface.addresses.where(_isLan)) {
            final bytes = address.rawAddress;
            destinations.add('${bytes[0]}.${bytes[1]}.${bytes[2]}.255');
          }
        }
      } on SocketException {
        return;
      }
      if (destinations.isNotEmpty) destinations.add('255.255.255.255');
    }
    if (!identical(socket, _senderSocket) ||
        !identical(timer, _discoveryTimer) ||
        !_wantsDiscovery) {
      return;
    }
    final nonce = _scanNonce = _newId();
    final query = utf8.encode('$_protocol;find;$nonce');
    for (final host in destinations) {
      try {
        socket.send(query, InternetAddress(host), _discoveryPort);
      } on SocketException {
        // Interfaces may disappear between listing and broadcast.
      }
    }
  }

  void _answerDiscovery(RawSocketEvent event) {
    if (event != RawSocketEvent.read) return;
    final socket = _receiverSocket;
    final datagram = socket?.receive();
    final server = _server;
    final epoch = _epoch;
    if (socket == null ||
        server == null ||
        epoch == null ||
        datagram == null ||
        datagram.data.length > _maxDiscoveryBytes ||
        !_isLan(datagram.address)) {
      return;
    }
    try {
      final fields = utf8.decode(datagram.data).split(';');
      if (fields.length != 3 ||
          fields[0] != _protocol ||
          fields[1] != 'find' ||
          !_isId(fields[2])) {
        return;
      }
      final reply = utf8.encode(
        jsonEncode({
          'protocol': _protocol,
          'nonce': fields[2],
          'id': _localId,
          'name': _advertisedName,
          'port': server.port,
          'epoch': epoch,
        }),
      );
      socket.send(reply, datagram.address, datagram.port);
    } on FormatException {
      return;
    } on SocketException {
      return;
    }
  }

  void _receiveDiscovery(RawSocketEvent event) {
    if (event != RawSocketEvent.read) return;
    final datagram = _senderSocket?.receive();
    if (datagram == null ||
        datagram.port != _discoveryPort ||
        datagram.data.length > _maxDiscoveryBytes ||
        !_isLan(datagram.address)) {
      return;
    }
    try {
      final found = _jsonObject(jsonDecode(utf8.decode(datagram.data)));
      final id = found['id'];
      final port = found['port'];
      final epoch = found['epoch'];
      if (found['protocol'] != _protocol ||
          _scanNonce == null ||
          found['nonce'] != _scanNonce ||
          !_isId(id) ||
          id == _localId ||
          !_isId(epoch) ||
          port is! int ||
          port < 1024 ||
          port > 65535) {
        return;
      }
      final stringId = id as String;
      final existing = _discovered[stringId];
      if (existing == null && _discovered.length >= 48) {
        if (_keys[stringId]?.outgoing == null) return;
        final unpaired = _discovered.keys
            .where((id) => _keys[id]?.outgoing == null)
            .firstOrNull;
        if (unpaired == null) return;
        _discovered.remove(unpaired);
      }
      if (existing != null && existing.peer.host != datagram.address.address) {
        // Keep the first address, unless the newcomer proves the pairing:
        // only the real receiver answers the signed state probe.
        if (_keys[stringId]?.outgoing != null) {
          _probePeerAddress(
            ZenifyConnectPeer(
              id: stringId,
              name: _deviceName(found['name']),
              host: datagram.address.address,
              port: port,
              epoch: epoch as String,
            ),
          );
        }
        return;
      }
      _discovered[stringId] = (
        peer: ZenifyConnectPeer(
          id: stringId,
          name: _deviceName(found['name']),
          host: datagram.address.address,
          port: port,
          epoch: epoch as String,
        ),
        expires: DateTime.now().add(_peerLifetime),
      );
      _publishPeers();
    } on FormatException {
      return;
    }
  }

  void _probePeerAddress(ZenifyConnectPeer candidate) {
    final now = DateTime.now();
    final last = _addressProbes[candidate.id];
    if (last != null && now.difference(last) < const Duration(seconds: 30)) {
      return;
    }
    _addressProbes[candidate.id] = now;
    unawaited(() async {
      try {
        await _sendSigned(
          candidate,
          '/remote/state',
          const {'probe': true},
          requireOwner: false,
        );
      } on Object {
        return;
      }
      final existing = _discovered[candidate.id];
      if (existing == null || existing.peer.host == candidate.host) return;
      _discovered[candidate.id] = (
        peer: candidate,
        expires: DateTime.now().add(_peerLifetime),
      );
      _publishPeers();
    }());
  }

  void _publishPeers() {
    final peers = [
      for (final (:peer, expires: _) in _discovered.values)
        ZenifyConnectPeer(
          id: peer.id,
          name: peer.name,
          host: peer.host,
          port: peer.port,
          epoch: peer.epoch,
          paired: _keys[peer.id]?.outgoing != null,
        ),
    ];
    final previous = _peers.value;
    if (peers.length == previous.length &&
        peers.indexed.every((entry) {
          final (index, peer) = entry;
          final old = previous[index];
          return peer.id == old.id &&
              peer.name == old.name &&
              peer.host == old.host &&
              peer.port == old.port &&
              peer.epoch == old.epoch &&
              peer.paired == old.paired;
        })) {
      return;
    }
    _peers.value = List.unmodifiable(peers);
  }

  void _publishKeys() {
    _pairedDevices.value = List.unmodifiable(
      _keys.entries.map(
        (entry) => ZenifyConnectPairing(
          id: entry.key,
          name: entry.value.name,
          incoming: entry.value.incoming != null,
          outgoing: entry.value.outgoing != null,
        ),
      ),
    );
    _publishPeers();
  }

  Future<void> _savePairing(
    String id,
    _PairingKeys? Function(_PairingKeys?) update, {
    int? generation,
    bool Function()? stillValid,
  }) {
    final result = _storageOperations.then((_) async {
      if ((generation != null && generation != _generation) ||
          stillValid?.call() == false) {
        throw const ZenifyConnectException('disabled');
      }
      if (!_loadedStorage) await _loadStorage(createIdentity: false);
      final next = Map.of(_keys);
      final updated = update(next[id]);
      if (updated == null) {
        next.remove(id);
      } else {
        if (!next.containsKey(id) && next.length >= _maxPairings) {
          throw const ZenifyConnectException('pairing_limit');
        }
        next[id] = updated;
      }
      await _storage().put(
        _pairingsKey,
        next.map((key, value) => MapEntry(key, value._toMap())),
      );
      if ((generation != null && generation != _generation) ||
          stillValid?.call() == false) {
        await _storage().put(
          _pairingsKey,
          _keys.map((key, value) => MapEntry(key, value._toMap())),
        );
        throw const ZenifyConnectException('disabled');
      }
      _keys
        ..clear()
        ..addAll(next);
      _publishKeys();
    });
    _storageOperations = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<void> forgetPeer(ZenifyConnectPeer peer) => forgetPairing(peer.id);

  Future<void> forgetPairing(String id) async {
    _revoked.add(id);
    try {
      if (_incomingOwner == id) releaseReceiverSession(endedReason: 'stopped');
      if (_outgoingOwner == id) {
        _outgoingOwner = null;
        _pinnedOutgoingPeer = null;
        _outgoingHandoff = null;
        _outgoingGeneration++;
      }
      _challenges.removeWhere((_, challenge) => challenge.deviceId == id);
      _approvedChallenges.removeWhere(
        (_, challenge) => challenge.deviceId == id,
      );
      _seenNonces.remove(id);
      _cancelledHandoffs.remove(id);
      if (_incomingApprovalId == id) _end(_incomingApproval);
      if (_outgoingApprovalId == id) _end(_outgoingApproval);
      await _savePairing(id, (_) => null);
    } finally {
      _revoked.remove(id);
    }
  }

  ZenifyConnectPeer _currentPeer(ZenifyConnectPeer requested) {
    if (!_discover || _client == null) {
      throw const ZenifyConnectException('disabled');
    }
    final discovered = _discovered[requested.id];
    if (discovered != null && discovered.expires.isAfter(DateTime.now())) {
      return discovered.peer;
    }
    final pinned = _pinnedOutgoingPeer;
    if (pinned != null &&
        pinned.id == requested.id &&
        _outgoingOwner == requested.id) {
      return pinned;
    }
    throw const ZenifyConnectException('peer_unavailable');
  }

  String _pairContext({
    required String client,
    required String receiver,
    required String epoch,
    required String challenge,
    required String clientKey,
    required String receiverKey,
  }) =>
      '$_protocol|pair|$client|$receiver|$epoch|$challenge|$clientKey|$receiverKey';

  Future<void> pair(ZenifyConnectPeer requested, {bool replace = false}) async {
    final peer = _currentPeer(requested);
    if (!replace && _keys[peer.id]?.outgoing != null) return;
    if (hasIncomingSession ||
        _outgoingApproval != null ||
        _incomingApproval != null) {
      throw const ZenifyConnectException('busy');
    }
    final approver = _approveOutgoing;
    if (approver == null)
      throw const ZenifyConnectException('confirmation_required');
    final generation = _generation;
    final ended = _outgoingApproval = Completer<void>();
    _outgoingApprovalId = peer.id;
    _syncDiscoveryPolling();
    try {
      final client = _localId!;
      final local = await _exchange.newKeyPair();
      final clientKey = base64UrlEncode((await local.extractPublicKey()).bytes);
      Future<Map<String, dynamic>> begin({required bool replace}) =>
          _request(peer, '/remote/pair', {
            'step': 'begin',
            'sender': client,
            'name': _advertisedName,
            'receiver': peer.id,
            'epoch': peer.epoch,
            'publicKey': clientKey,
            'replace': replace,
          });
      Map<String, dynamic> challenge;
      try {
        challenge = await begin(replace: replace);
      } on ZenifyConnectException catch (error) {
        if (error.code != 'already_paired' || replace || ended.isCompleted)
          rethrow;
        // The local side forgot this earlier pairing. Both people still
        // consent to the new key before the receiver replaces its old key.
        challenge = await begin(replace: true);
      }
      final nonce = challenge['challenge'];
      final receiverKey = challenge['publicKey'];
      if (!_isId(nonce) || receiverKey is! String) {
        throw const ZenifyConnectException('invalid_reply');
      }
      final context = _pairContext(
        client: client,
        receiver: peer.id,
        epoch: peer.epoch,
        challenge: nonce as String,
        clientKey: clientKey,
        receiverKey: receiverKey,
      );
      final derived = await _pairingKey(local, receiverKey, context);
      if (ended.isCompleted ||
          generation != _generation ||
          hasIncomingSession) {
        throw const ZenifyConnectException('pairing_cancelled');
      }
      final proof = _outgoingProof = (
        peer: peer,
        challenge: nonce,
        key: derived.key,
        context: context,
      );
      final request = ZenifyConnectPairingRequest(
        deviceName: peer.name,
        code: derived.code,
        ended: ended.future,
      );
      _outgoingPairing.value = request;
      final timeout = Timer(_approvalTimeout, () => _end(ended));
      try {
        final acceptedHere =
            Future.any([
              Future<bool>.sync(() => approver(request)),
              ended.future.then((_) => false),
            ]).then<void>((accepted) {
              if (!accepted || ended.isCompleted) {
                throw const ZenifyConnectException('pairing_declined');
              }
            });
        final acceptedThere = _postPairProof(
          proof,
          'confirm',
          timeout: _approvalTimeout + _ioTimeout,
        ).then<void>((reply) => _checkPairProof(proof, reply, 'accepted'));
        await Future.wait([acceptedHere, acceptedThere], eagerError: true);
      } finally {
        timeout.cancel();
      }
      if (ended.isCompleted ||
          generation != _generation ||
          hasIncomingSession) {
        throw const ZenifyConnectException('pairing_cancelled');
      }
      final confirmed = await _postPairProof(proof, 'finalize');
      await _checkPairProof(proof, confirmed, 'approved');
      if (ended.isCompleted ||
          generation != _generation ||
          hasIncomingSession) {
        throw const ZenifyConnectException('pairing_cancelled');
      }
      await _savePairing(
        peer.id,
        (previous) => _PairingKeys(
          name: peer.name,
          incoming: previous?.incoming,
          outgoing: derived.key,
        ),
        generation: generation,
        stillValid: () => !ended.isCompleted,
      );
    } on Object {
      await cancelPairing(peer);
      rethrow;
    } finally {
      _end(ended);
      if (identical(_outgoingApproval, ended)) {
        _outgoingApproval = null;
        _outgoingApprovalId = null;
        _outgoingProof = null;
        _outgoingPairing.value = null;
        _syncDiscoveryPolling();
      }
    }
  }

  Future<Map<String, dynamic>> _postPairProof(
    _OutgoingProof proof,
    String step, {
    Duration timeout = _ioTimeout,
    HttpClient? client,
  }) async => _request(
    proof.peer,
    '/remote/pair',
    {
      'step': step,
      'challenge': proof.challenge,
      'proof': await _seal(proof.key, {
        'challenge': proof.challenge,
      }, '${proof.context}|$step'),
    },
    timeout: timeout,
    client: client,
  );

  Future<void> _checkPairProof(
    _OutgoingProof proof,
    Map<String, dynamic> reply,
    String stage,
  ) async {
    final ack = await _open(
      proof.key,
      reply['proof'],
      '${proof.context}|$stage',
    );
    if (ack['challenge'] != proof.challenge) {
      throw const ZenifyConnectException('invalid_reply');
    }
  }

  Future<void> cancelPairing(ZenifyConnectPeer peer) async {
    if (_outgoingApprovalId != peer.id) return;
    _end(_outgoingApproval);
    final proof = _outgoingProof;
    _outgoingProof = null;
    if (proof != null) {
      try {
        await _postPairProof(proof, 'cancel');
      } on Object {
        // The remote challenge expires even if it cannot receive this notice.
      }
    }
  }

  bool get _receivingAllowed =>
      _receive &&
      !hasOutgoingSession &&
      _outgoingApproval == null &&
      (_canReceive?.call() ?? true);

  Future<Map<String, dynamic>> _receivePair(
    Map<String, dynamic> message,
    String host,
    int generation,
  ) async {
    final now = DateTime.now();
    _challenges.removeWhere((_, value) => !value.expires.isAfter(now));
    _approvedChallenges.removeWhere((_, value) => !value.expires.isAfter(now));
    final step = message['step'];
    if (step == 'begin' &&
        _receive &&
        _appForeground &&
        _outgoingApproval == null &&
        _approvePairing != null &&
        message['sender'] is String &&
        _outgoingOwner == message['sender'] &&
        _keys[message['sender']]?.outgoing != null &&
        message['receiver'] == _localId &&
        message['epoch'] == _epoch &&
        message['publicKey'] is String &&
        (_discovered[message['sender']]?.peer.host == host ||
            (_pinnedOutgoingPeer?.id == message['sender'] &&
                _pinnedOutgoingPeer?.host == host))) {
      await _onTakeoverFromPeer?.call();
      if (_outgoingOwner == message['sender']) {
        _outgoingOwner = null;
        _pinnedOutgoingPeer = null;
        _outgoingHandoff = null;
        _outgoingGeneration++;
        _syncDiscoveryPolling();
      }
    }
    if (step != 'cancel' && (!_receivingAllowed || _approvePairing == null)) {
      throw const ZenifyConnectException('busy');
    }

    switch (step) {
      case 'begin':
        final deviceId = message['sender'];
        final clientKey = message['publicKey'];
        if (!_isId(deviceId) ||
            deviceId == _localId ||
            clientKey is! String ||
            message['receiver'] != _localId ||
            message['epoch'] != _epoch) {
          throw const ZenifyConnectException('invalid_pairing');
        }
        final id = deviceId as String;
        final previousKey = _keys[id]?.incoming;
        if (previousKey != null && message['replace'] != true) {
          throw const ZenifyConnectException('already_paired');
        }
        _lastPairStart.removeWhere((_, limit) => !limit.isAfter(now));
        // Out of view the approval dialog cannot be answered; refuse as
        // busy before creating a challenge, so the automatic refusal is
        // not recorded as a decline with its cooldown.
        if (!_appForeground ||
            _incomingApproval != null ||
            _incomingOwner == id ||
            _revoked.contains(id) ||
            _challenges.length >= 8 ||
            _approvedChallenges.length >= 8 ||
            _lastPairStart.length >= 24 ||
            _lastPairStart.containsKey(host)) {
          throw const ZenifyConnectException('busy');
        }
        _lastPairStart[host] = now.add(const Duration(seconds: 3));
        final local = await _exchange.newKeyPair();
        final receiverKey = base64UrlEncode(
          (await local.extractPublicKey()).bytes,
        );
        final nonce = _newId();
        final context = _pairContext(
          client: id,
          receiver: _localId!,
          epoch: _epoch ?? '',
          challenge: nonce,
          clientKey: clientKey,
          receiverKey: receiverKey,
        );
        final derived = await _pairingKey(local, clientKey, context);
        if (generation != _generation || !_receivingAllowed) {
          throw const ZenifyConnectException('disabled');
        }
        _challenges[nonce] = _PairingChallenge(
          deviceId: id,
          name: _deviceName(message['name']),
          host: host,
          key: derived.key,
          code: derived.code,
          context: context,
          expires: now.add(_peerLifetime),
          previousKey: previousKey,
        );
        return {'challenge': nonce, 'publicKey': receiverKey};
      case 'confirm':
        final nonce = message['challenge'];
        final challenge = _challenges[nonce];
        if (nonce is! String || challenge == null || challenge.host != host) {
          throw const ZenifyConnectException('invalid_pairing');
        }
        await _verifyPairProof(challenge, nonce, message['proof'], 'confirm');
        if (generation != _generation ||
            !_receivingAllowed ||
            !_appForeground ||
            _incomingApproval != null ||
            !identical(_challenges.remove(nonce), challenge)) {
          throw const ZenifyConnectException('busy');
        }
        final approver = _approvePairing;
        if (approver == null) throw const ZenifyConnectException('disabled');
        final ended = _incomingApproval = Completer<void>();
        _incomingApprovalId = challenge.deviceId;
        _incomingChallengeId = nonce;
        _incomingChallenge = challenge;
        final timeout = Timer(_approvalTimeout, () => _end(ended));
        try {
          var declined = false;
          final approved = await Future.any([
            approver(
              ZenifyConnectPairingRequest(
                deviceName: challenge.name,
                code: challenge.code,
                ended: ended.future,
              ),
            ).then((value) {
              // The dialog also answers false when the attempt ends
              // under it; that is not a decline.
              if (!value && !ended.isCompleted) declined = true;
              return value;
            }),
            ended.future.then((_) => false),
          ]);
          if (!approved ||
              ended.isCompleted ||
              generation != _generation ||
              !_receivingAllowed) {
            // Only a real decline cools the host down; the sender
            // cancelling its own attempt must not block its retry.
            if (declined) {
              _lastPairStart[host] = DateTime.now().add(
                const Duration(seconds: 15),
              );
            }
            throw const ZenifyConnectException('pairing_declined');
          }
          _approvedChallenges[nonce] = challenge._withExpiry(
            DateTime.now().add(_approvalTimeout + _ioTimeout),
          );
          return await _pairProof(challenge, nonce, 'accepted');
        } finally {
          timeout.cancel();
          _end(ended);
          if (identical(_incomingApproval, ended)) {
            _incomingApproval = null;
            _incomingApprovalId = null;
            _incomingChallengeId = null;
            _incomingChallenge = null;
          }
        }
      case 'finalize':
        final nonce = message['challenge'];
        final challenge = _approvedChallenges[nonce];
        if (nonce is! String || challenge == null || challenge.host != host) {
          throw const ZenifyConnectException('invalid_pairing');
        }
        await _verifyPairProof(challenge, nonce, message['proof'], 'finalize');
        if (generation != _generation ||
            !_receivingAllowed ||
            _revoked.contains(challenge.deviceId) ||
            _incomingOwner == challenge.deviceId) {
          throw const ZenifyConnectException('pairing_declined');
        }
        await _savePairing(
          challenge.deviceId,
          (previous) {
            if (previous?.incoming != challenge.previousKey &&
                previous?.incoming != challenge.key) {
              throw const ZenifyConnectException('already_paired');
            }
            return _PairingKeys(
              name: challenge.name,
              incoming: challenge.key,
              outgoing: previous?.outgoing,
            );
          },
          generation: generation,
          stillValid: () => identical(_approvedChallenges[nonce], challenge),
        );
        return _pairProof(challenge, nonce, 'approved');
      case 'cancel':
        final nonce = message['challenge'];
        final challenge =
            _challenges[nonce] ??
            _approvedChallenges[nonce] ??
            (_incomingChallengeId == nonce ? _incomingChallenge : null);
        if (nonce is! String || challenge == null || challenge.host != host) {
          throw const ZenifyConnectException('invalid_pairing');
        }
        await _verifyPairProof(challenge, nonce, message['proof'], 'cancel');
        _challenges.remove(nonce);
        _approvedChallenges.remove(nonce);
        if (_incomingChallengeId == nonce) _end(_incomingApproval);
        if (_keys[challenge.deviceId]?.incoming == challenge.key &&
            _incomingOwner != challenge.deviceId) {
          await _savePairing(challenge.deviceId, (previous) {
            if (previous?.incoming != challenge.key) return previous;
            final outgoing = previous?.outgoing;
            if (challenge.previousKey == null && outgoing == null) return null;
            return _PairingKeys(
              name: previous!.name,
              incoming: challenge.previousKey,
              outgoing: outgoing,
            );
          }, generation: generation);
        }
        return const {};
      default:
        throw const ZenifyConnectException('invalid_pairing');
    }
  }

  Future<void> _verifyPairProof(
    _PairingChallenge challenge,
    String nonce,
    Object? proof,
    String step,
  ) async {
    final clear = await _open(
      challenge.key,
      proof,
      '${challenge.context}|$step',
    );
    if (clear['challenge'] != nonce) {
      throw const ZenifyConnectException('invalid_pairing');
    }
  }

  Future<Map<String, dynamic>> _pairProof(
    _PairingChallenge challenge,
    String nonce,
    String step,
  ) async => {
    'proof': await _seal(challenge.key, {
      'challenge': nonce,
    }, '${challenge.context}|$step'),
  };

  /// May be called from Settings without enabling either direction.
  Future<void> loadPairings() => _loadStorage(createIdentity: false);

  String get _advertisedName {
    final id = _localId;
    return _name == 'Android' && id != null
        ? 'Android (${id.substring(0, 4)})'
        : _name;
  }

  void releaseOutgoingSession(ZenifyConnectPeer peer) {
    if (_outgoingOwner != peer.id) return;
    _outgoingOwner = null;
    _pinnedOutgoingPeer = null;
    _outgoingHandoff = null;
    _outgoingGeneration++;
    _syncDiscoveryPolling();
  }

  ZenifyConnectOptionsReceiver? _ownedOptionsReceiver;

  /// Pushes a live playback or queue update from this receiver to its active
  /// controller over the persistent WebSocket link (no-op when disconnected).
  void pushReceiverState(ZenifyConnectState state) {
    final link = _incomingLink;
    if (link == null ||
        link.isClosed ||
        _incomingOwner == null ||
        _incomingOwner != _incomingLinkOwner) {
      return;
    }
    unawaited(
      link
          .send({'type': 'state', 'state': state._toMap()})
          .catchError((Object _, StackTrace _) {}),
    );
  }

  void releaseReceiverSession({String? endedReason}) {
    _incomingLease?.cancel();
    _incomingLease = null;
    _incomingOwner = null;
    _incomingController.value = null;
    _incomingHandoff = null;
    _incomingGeneration++;
    final link = _incomingLink;
    _incomingLink = null;
    _incomingLinkOwner = null;
    _incomingPeer = null;
    _incomingLinkActive.value = false;
    if (link != null && !link.isClosed) {
      if (endedReason != null) {
        unawaited(
          link
              .send({'type': 'ended', 'reason': endedReason})
              .catchError((Object _, StackTrace _) {})
              .whenComplete(link.close),
        );
      } else {
        unawaited(link.close());
      }
    }
    final receiver = _ownedOptionsReceiver;
    _ownedOptionsReceiver = null;
    receiver?.releasePlaybackOptions();
  }

  /// Ends what another device plays on this one, as its own Stop does: the
  /// playback stops here and the device loses the control.
  Future<void> stopReceiverSession() async {
    if (_incomingOwner == null) return;
    final receiver = _receiver;
    releaseReceiverSession(endedReason: 'stopped');
    try {
      await receiver?.control(
        ZenifyConnectCommand.stop,
        stillValid: () => true,
      );
    } on Object {
      // Local playback may already be gone; the control is released anyway.
    }
  }

  /// Runs a brief discovery burst to pick up a restarted peer's updated port
  /// and epoch if the pinned endpoint stopped answering.
  Future<ZenifyConnectPeer?> refreshPeerOnce(ZenifyConnectPeer requested) async {
    if (!_discover || _senderSocket == null || !_appForeground) return null;
    final close = openDiscoveryView();
    ZenifyConnectPeer? refreshed;
    try {
      final deadline = DateTime.now().add(const Duration(milliseconds: 1500));
      while (DateTime.now().isBefore(deadline)) {
        final found = _discovered[requested.id];
        if (found != null &&
            found.expires.isAfter(DateTime.now()) &&
            (found.peer.port != requested.port ||
                found.peer.epoch != requested.epoch ||
                found.peer.host != requested.host)) {
          refreshed = found.peer;
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
      if (refreshed == null) {
        final found = _discovered[requested.id];
        if (found != null && found.expires.isAfter(DateTime.now())) {
          refreshed = found.peer;
        }
      }
    } finally {
      close();
    }
    // Closing the discovery view clears _discovered, and connectLink
    // prefers the pinned peer over the requested one: without updating
    // the pin, reconnects keep going to the dead endpoint.
    if (refreshed != null && _outgoingOwner == requested.id) {
      _pinnedOutgoingPeer = refreshed;
    }
    return refreshed;
  }

  static const _wsMagicGuid = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';

  /// Opens an authenticated, encrypted bidirectional WebSocket link to [requested].
  /// Performs a manual HTTP upgrade so non-101 JSON errors (e.g. `unknown_route`
  /// on v0.4.0 receivers, `not_paired`, `busy`, `not_controlling`) are surfaced
  /// as exact [ZenifyConnectException] codes instead of opaque [WebSocketException].
  Future<ZenifyConnectLink> connectLink(
    ZenifyConnectPeer requested, {
    bool resume = false,
  }) async {
    if (!_discover || _client == null) {
      throw const ZenifyConnectException('disabled');
    }
    final discovered = _discovered[requested.id];
    final peer =
        (discovered != null && discovered.expires.isAfter(DateTime.now()))
        ? discovered.peer
        : (_pinnedOutgoingPeer?.id == requested.id
              ? _pinnedOutgoingPeer!
              : requested);
    final address = InternetAddress.tryParse(peer.host);
    if (address == null ||
        !_isLan(address) ||
        peer.port < 1024 ||
        peer.port > 65535) {
      throw const ZenifyConnectException('invalid_peer');
    }
    final key = _keys[peer.id]?.outgoing;
    final clientId = _localId;
    if (key == null || clientId == null || _revoked.contains(peer.id)) {
      throw const ZenifyConnectException('not_paired');
    }
    if (hasIncomingSession ||
        _incomingApproval != null ||
        _outgoingApproval != null ||
        (_outgoingOwner != null && _outgoingOwner != peer.id)) {
      throw const ZenifyConnectException('busy');
    }
    final generation = _generation;
    const path = '/remote/ws';
    final nonce = _newId();
    final context = _requestContext(path, clientId, peer.id, peer.epoch);
    final envelope = {
      'sender': clientId,
      'receiver': peer.id,
      'epoch': peer.epoch,
      'payload': await _seal(key, {
        'id': nonce,
        'issued': DateTime.now().millisecondsSinceEpoch,
        'payload': {
          if (resume) 'resume': true,
          if (_server?.port case final port?) 'port': port,
          if (_epoch case final epoch?) 'epoch': epoch,
        },
      }, '$context|request'),
    };
    if (generation != _generation ||
        _keys[peer.id]?.outgoing != key ||
        _revoked.contains(peer.id)) {
      throw const ZenifyConnectException('disabled');
    }
    final client = _client;
    if (client == null) throw const ZenifyConnectException('disabled');
    final bytes = utf8.encode(jsonEncode(envelope));
    final wsKey = base64Encode(
      List<int>.generate(16, (_) => _random.nextInt(256)),
    );
    final expectedAccept = base64Encode(
      sha1.convert(utf8.encode('$wsKey$_wsMagicGuid')).bytes,
    );
    final uri = Uri(
      scheme: 'http',
      host: peer.host,
      port: peer.port,
      path: path,
    );
    final request = await client.getUrl(uri).timeout(_ioTimeout);
    request
      ..followRedirects = false
      ..headers.set(HttpHeaders.connectionHeader, 'Upgrade')
      ..headers.set(HttpHeaders.upgradeHeader, 'websocket')
      ..headers.set('Sec-WebSocket-Key', wsKey)
      ..headers.set('Sec-WebSocket-Version', '13')
      ..headers.set(
        HttpHeaders.authorizationHeader,
        '$_stateAuthScheme${base64UrlEncode(bytes)}',
      );
    final HttpClientResponse response;
    try {
      response = await request.close().timeout(_ioTimeout);
    } on TimeoutException {
      request.abort();
      throw const ZenifyConnectException('timeout');
    }
    if (response.statusCode != HttpStatus.switchingProtocols) {
      String? code;
      try {
        final reply = await _readObject(response);
        final err = reply['error'];
        if (err is String && err.length <= 40) code = err;
      } on Object {
        // Older or non-JSON error response.
      }
      if (code != null) throw ZenifyConnectException(code);
      if (response.statusCode == HttpStatus.notFound) {
        throw const ZenifyConnectException('unknown_route');
      }
      throw const ZenifyConnectException('request_failed');
    }
    final accept = response.headers.value('sec-websocket-accept');
    if (accept != expectedAccept) {
      final raw = await response.detachSocket();
      raw.destroy();
      throw const ZenifyConnectException('invalid_reply');
    }
    final socket = await response.detachSocket();
    final ws = WebSocket.fromUpgradedSocket(socket, serverSide: false);
    if (generation != _generation ||
        _keys[peer.id]?.outgoing != key ||
        _revoked.contains(peer.id)) {
      await ws.close();
      throw const ZenifyConnectException('disabled');
    }
    _outgoingOwner = peer.id;
    _pinnedOutgoingPeer = peer;
    _outgoingGeneration++;
    _syncDiscoveryPolling();
    return ZenifyConnectLink._(
      socket: ws,
      key: key,
      sessionId: nonce,
      isClient: true,
    );
  }

  /// Sends a swap request over an active [link], including this device's
  /// receiver port/epoch so the peer can connect back immediately.
  Future<void> swapOverLink(
    ZenifyConnectPeer peer,
    ZenifyConnectLink link,
  ) async {
    await link.request({
      'type': 'swap',
      if (_server?.port case final port?) 'port': port,
      if (_epoch case final epoch?) 'epoch': epoch,
    });
    releaseOutgoingSession(peer);
  }

  Future<ZenifyConnectState> play(
    ZenifyConnectPeer requested, {
    required List<Map<String, dynamic>> queue,
    required int index,
    required Duration position,
    required bool playing,
    ZenifyConnectPlaybackOptions? options,
  }) async {
    final peer = _currentPeer(requested);
    final tracks = _queue(queue);
    if (index < 0 || index >= tracks.length) {
      throw const ZenifyConnectException('invalid_queue');
    }
    if (hasIncomingSession ||
        _incomingApproval != null ||
        _outgoingApproval != null ||
        (_outgoingOwner != null && _outgoingOwner != peer.id)) {
      throw const ZenifyConnectException('busy');
    }
    final updating = _outgoingOwner == peer.id;
    _outgoingOwner = peer.id;
    _pinnedOutgoingPeer = peer;
    _syncDiscoveryPolling();
    final commandGeneration = ++_outgoingGeneration;
    final requestId = _newId();
    _outgoingHandoff = (peer: peer, requestId: requestId);
    try {
      return await _sendCommand(peer, '/remote/play', {
        'queue': tracks,
        'index': index,
        'position': _milliseconds(position.inMilliseconds),
        'playing': playing,
        'updating': updating,
        if (options != null) 'options': _encodePlaybackOptions(options),
      }, id: requestId);
    } on Object {
      if (commandGeneration == _outgoingGeneration) await cancelHandoff(peer);
      rethrow;
    }
  }

  Future<void> cancelHandoff(ZenifyConnectPeer peer) async {
    final handoff = _outgoingHandoff;
    if (handoff == null || handoff.peer.id != peer.id) return;
    releaseOutgoingSession(peer);
    try {
      await _notifyHandoffCancelled(handoff);
    } on Object {
      // The receiver's independent deadline still bounds a disconnected load.
    }
  }

  Future<Map<String, dynamic>> _notifyHandoffCancelled(
    ({ZenifyConnectPeer peer, String requestId}) handoff, {
    HttpClient? client,
  }) => _sendSigned(
    handoff.peer,
    '/remote/control',
    {'command': 'cancelHandoff', 'handoff': handoff.requestId},
    requireOwner: false,
    client: client,
  );

  Future<ZenifyConnectState> control(
    ZenifyConnectPeer requested,
    ZenifyConnectCommand command, {
    Duration? position,
  }) async {
    final peer = _ownedPeer(requested);
    try {
      return await _sendCommand(peer, '/remote/control', {
        'command': command._wireName,
        if (position != null)
          'position': _milliseconds(position.inMilliseconds),
      });
    } finally {
      if (command == ZenifyConnectCommand.stop) releaseOutgoingSession(peer);
    }
  }

  Future<ZenifyConnectState> setPlaybackOptions(
    ZenifyConnectPeer requested,
    ZenifyConnectPlaybackOptions options,
  ) => _sendCommand(_ownedPeer(requested), '/remote/control', {
    'command': 'playbackOptions',
    'options': _encodePlaybackOptions(options),
  });

  Future<ZenifyConnectState> setSleepAtTrackEnd(
    ZenifyConnectPeer requested,
    bool enabled,
  ) => _sendCommand(_ownedPeer(requested), '/remote/control', {
    'command': 'sleepAtTrackEnd',
    'enabled': enabled,
  });

  Future<ZenifyConnectState> setVolume(
    ZenifyConnectPeer requested,
    double volume,
  ) {
    final clamped = _volumeLevel(volume);
    if (clamped == null) {
      throw const FormatException('Invalid Zenify Connect volume');
    }
    return _sendCommand(_ownedPeer(requested), '/remote/control', {
      'command': 'setVolume',
      'volume': clamped,
    });
  }

  /// Asks the active receiver to take over as controller and cast back to this
  /// device. Leaves outgoing ownership intact on error so the caller can keep
  /// the current session alive.
  Future<void> swap(ZenifyConnectPeer requested) async {
    final peer = _ownedPeer(requested);
    await _sendSigned(peer, '/remote/control', {
      'command': 'swap',
      if (_server?.port case final port?) 'port': port,
      if (_epoch case final epoch?) 'epoch': epoch,
    }, requireOwner: false);
    releaseOutgoingSession(peer);
  }

  Future<ZenifyConnectState> syncQueue(
    ZenifyConnectPeer requested, {
    required List<Map<String, dynamic>> queue,
    required int index,
    required int previousIndex,
  }) => _sendCommand(_ownedPeer(requested), '/remote/control', {
    'command': 'syncQueue',
    'queue': _queue(queue),
    'index': index,
    'previousIndex': previousIndex,
  });

  Future<ZenifyConnectState> state(ZenifyConnectPeer requested) =>
      _sendCommand(_ownedPeer(requested), '/remote/state', const {});

  ZenifyConnectPeer _ownedPeer(ZenifyConnectPeer peer) {
    if (_outgoingOwner != peer.id) {
      throw const ZenifyConnectException('not_controlling');
    }
    return _currentPeer(peer);
  }

  String _requestContext(
    String path,
    String sender,
    String receiver,
    String epoch,
  ) => '$_protocol|$path|$sender|$receiver|$epoch';

  Future<ZenifyConnectState> _sendCommand(
    ZenifyConnectPeer peer,
    String path,
    Map<String, dynamic> payload, {
    String? id,
  }) async {
    final clear = await _sendSigned(peer, path, payload, id: id);
    return ZenifyConnectState.fromMap(_jsonObject(clear['state']));
  }

  Future<Map<String, dynamic>> _sendSigned(
    ZenifyConnectPeer peer,
    String path,
    Map<String, dynamic> payload, {
    String? id,
    bool requireOwner = true,
    HttpClient? client,
  }) async {
    final key = _keys[peer.id]?.outgoing;
    if (key == null) throw const ZenifyConnectException('not_paired');
    final generation = _generation;
    final ownerGeneration = _outgoingGeneration;
    final nonce = id ?? _newId();
    final sender = _localId!;
    final context = _requestContext(path, sender, peer.id, peer.epoch);
    final payloadBox = await _seal(key, {
      'id': nonce,
      'issued': DateTime.now().millisecondsSinceEpoch,
      'payload': payload,
    }, '$context|request');
    if (generation != _generation ||
        (requireOwner && ownerGeneration != _outgoingGeneration)) {
      throw const ZenifyConnectException('disabled');
    }
    final reply = await _request(
      peer,
      path,
      {
        'sender': sender,
        'receiver': peer.id,
        'epoch': peer.epoch,
        'payload': payloadBox,
      },
      timeout: switch (path) {
        '/remote/play' => _handoffTimeout,
        '/remote/control' when requireOwner => const Duration(seconds: 15),
        _ => _ioTimeout,
      },
      client: client,
    );
    final clear = await _open(key, reply['payload'], '$context|response');
    if (clear['id'] != nonce)
      throw const ZenifyConnectException('invalid_reply');
    if (generation != _generation ||
        (requireOwner && ownerGeneration != _outgoingGeneration)) {
      throw const ZenifyConnectException('disabled');
    }
    return clear;
  }

  Future<Map<String, dynamic>> _request(
    ZenifyConnectPeer peer,
    String path,
    Map<String, dynamic> payload, {
    Duration timeout = _ioTimeout,
    HttpClient? client,
  }) async {
    client ??= _client;
    final address = InternetAddress.tryParse(peer.host);
    if (client == null ||
        address == null ||
        !_isLan(address) ||
        peer.port < 1024 ||
        peer.port > 65535) {
      throw const ZenifyConnectException('peer_unavailable');
    }
    final readState = path == '/remote/state';
    final bytes = utf8.encode(jsonEncode(payload));
    if (bytes.length >
        (readState ? _maxStateEnvelopeBytes : _maxMessageBytes)) {
      throw const ZenifyConnectException('message_too_large');
    }
    final request = await client
        .openUrl(
          readState ? 'GET' : 'POST',
          Uri(
            scheme: 'http',
            host: address.address,
            port: peer.port,
            path: path,
          ),
        )
        .timeout(_ioTimeout);
    request.followRedirects = false;
    if (readState) {
      request.headers
        ..set(HttpHeaders.cacheControlHeader, 'no-store')
        ..set(
          HttpHeaders.authorizationHeader,
          '$_stateAuthScheme${base64UrlEncode(bytes)}',
        );
    } else {
      request.headers.contentType = ContentType.json;
      request.add(bytes);
    }
    try {
      final response = await request.close().timeout(timeout);
      final reply = await _readObject(response);
      if (response.statusCode != HttpStatus.ok) {
        final error = reply['error'];
        throw ZenifyConnectException(
          error is String && error.length <= 40 ? error : 'request_failed',
        );
      }
      return reply;
    } on TimeoutException {
      request.abort();
      throw const ZenifyConnectException('timeout');
    }
  }

  bool _acquireRequestSlot(String host) {
    if (_inFlightRequests >= 8 || (_inFlightByHost[host] ?? 0) >= 2) {
      return false;
    }
    _inFlightRequests++;
    _inFlightByHost[host] = (_inFlightByHost[host] ?? 0) + 1;
    return true;
  }

  void _releaseRequestSlot(String host) {
    _inFlightRequests--;
    final remaining = (_inFlightByHost[host] ?? 1) - 1;
    if (remaining <= 0) {
      _inFlightByHost.remove(host);
    } else {
      _inFlightByHost[host] = remaining;
    }
  }

  Future<void> _handle(HttpRequest request, int generation) async {
    final response = request.response;
    final path = request.uri.path;
    final readState = path == '/remote/state';
    final address = request.connectionInfo?.remoteAddress;
    Map<String, dynamic> body;
    try {
      if (address == null ||
          !_isLan(address) ||
          generation != _generation ||
          !_receive) {
        throw const ZenifyConnectException('disabled');
      }
      if (path == '/remote/ws') {
        if (request.method != 'GET') {
          response.headers.set(HttpHeaders.allowHeader, 'GET');
          throw const ZenifyConnectException('wrong_method');
        }
        if (!_acquireRequestSlot(address.address)) {
          throw const ZenifyConnectException('busy');
        }
        try {
          await _handleWebSocket(request, address, generation);
        } finally {
          _releaseRequestSlot(address.address);
        }
        return;
      }
      if (!const {
        '/remote/pair',
        '/remote/play',
        '/remote/control',
        '/remote/state',
      }.contains(path)) {
        throw const ZenifyConnectException('unknown_route');
      }
      final method = readState ? 'GET' : 'POST';
      if (request.method != method) {
        response.headers.set(HttpHeaders.allowHeader, method);
        throw const ZenifyConnectException('wrong_method');
      }
      if (request.contentLength > _maxMessageBytes) {
        throw const ZenifyConnectException('message_too_large');
      }
      if (!_acquireRequestSlot(address.address)) {
        throw const ZenifyConnectException('busy');
      }
      try {
        final data = readState
            ? _stateEnvelope(request.headers)
            : await _readObject(request);
        if (generation != _generation)
          throw const ZenifyConnectException('disabled');
        body = path == '/remote/pair'
            ? await _receivePair(data, address.address, generation)
            : await _receiveCommand(path, data, address.address, generation);
      } finally {
        _releaseRequestSlot(address.address);
      }
    } on ZenifyConnectException catch (error) {
      response.statusCode = switch (error.code) {
        'unknown_route' => HttpStatus.notFound,
        'wrong_method' => HttpStatus.methodNotAllowed,
        'message_too_large' => HttpStatus.requestEntityTooLarge,
        'busy' || 'already_paired' || 'not_controlling' => HttpStatus.conflict,
        'disabled' ||
        'not_paired' ||
        'pairing_declined' => HttpStatus.forbidden,
        _ => HttpStatus.badRequest,
      };
      body = {'error': error.code};
    } on TimeoutException {
      response.statusCode = HttpStatus.requestTimeout;
      body = {'error': 'timeout'};
    } on SecretBoxAuthenticationError {
      response.statusCode = HttpStatus.forbidden;
      body = {'error': 'not_authenticated'};
    } on FormatException {
      response.statusCode = HttpStatus.badRequest;
      body = {'error': 'invalid_request'};
    } on Object {
      response.statusCode = HttpStatus.internalServerError;
      body = {'error': 'request_failed'};
    }
    try {
      response.persistentConnection = false;
      if (readState)
        response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      response.headers.contentType = ContentType.json;
      response.write(jsonEncode(body));
      await response.close();
    } on Object {
      // A transport shutdown can close the connection while a request is queued.
    }
  }

  Map<String, dynamic> _stateEnvelope(HttpHeaders headers) {
    final fields = headers[HttpHeaders.authorizationHeader];
    if (fields == null ||
        fields.length != 1 ||
        !fields.single.startsWith(_stateAuthScheme)) {
      throw const FormatException('Invalid Zenify Connect authorization');
    }
    final bytes = _binary(
      fields.single.substring(_stateAuthScheme.length),
      maxLength: _maxStateEnvelopeBytes,
    );
    return _jsonObject(jsonDecode(utf8.decode(bytes)));
  }

  Future<Map<String, dynamic>> _receiveCommand(
    String path,
    Map<String, dynamic> envelope,
    String remoteHost,
    int generation,
  ) async {
    final sender = envelope['sender'];
    final epoch = _epoch;
    if (!_isId(sender) ||
        epoch == null ||
        envelope['epoch'] != epoch ||
        envelope['receiver'] != _localId) {
      throw const ZenifyConnectException('invalid_request');
    }
    final id = sender as String;
    final key = _keys[id]?.incoming;
    if (key == null || _revoked.contains(id)) {
      throw const ZenifyConnectException('not_paired');
    }
    final context = _requestContext(path, id, _localId!, epoch);
    final message = await _open(key, envelope['payload'], '$context|request');
    final nonce = message['id'];
    final issued = message['issued'];
    if (!_isId(nonce) || issued is! int) {
      throw const ZenifyConnectException('invalid_request');
    }
    if (generation != _generation ||
        _keys[id]?.incoming != key ||
        _revoked.contains(id)) {
      throw const ZenifyConnectException('disabled');
    }

    // Reject replays before doing any playback work. The receiver's random
    // epoch also invalidates requests captured before a network restart.
    final expiryMs = _replayLifetime.inMilliseconds;
    final now = DateTime.now().millisecondsSinceEpoch;
    final seen = _seenNonces.putIfAbsent(id, () => {})
      ..removeWhere((_, recorded) => now - recorded > expiryMs);
    if ((now - issued).abs() > expiryMs ||
        seen.containsKey(nonce) ||
        seen.length >= _maxNoncesPerPeer) {
      throw const ZenifyConnectException('invalid_nonce');
    }
    seen[nonce as String] = issued;

    final payload = _jsonObject(message['payload']);
    final Map<String, dynamic> result;
    if (path == '/remote/control' && payload['command'] == 'cancelHandoff') {
      final handoff = payload['handoff'];
      if (!_isId(handoff))
        throw const ZenifyConnectException('invalid_request');
      _cancelIncomingHandoff(id, handoff as String, generation);
      result = {};
    } else if (path == '/remote/control' && payload['command'] == 'swap') {
      if (_incomingOwner != id || !_receivingAllowed) {
        throw const ZenifyConnectException('not_controlling');
      }
      final target = _resolveSwapPeer(id, remoteHost, payload);
      final onSwap = _onSwapRequested;
      if (target == null || onSwap == null) {
        throw const ZenifyConnectException('peer_unavailable');
      }
      _discovered[id] = (
        peer: target,
        expires: DateTime.now().add(_peerLifetime),
      );
      _publishPeers();
      releaseReceiverSession();
      unawaited(
        Future<void>.delayed(
          const Duration(milliseconds: 50),
          () => onSwap(target),
        ),
      );
      result = {};
    } else {
      final state = await _applyCommand(
        id,
        key,
        path,
        payload,
        generation,
        nonce,
      );
      result = {'state': state._toMap()};
    }
    return {
      'payload': await _seal(key, {
        'id': nonce,
        ...result,
      }, '$context|response'),
    };
  }

  ZenifyConnectPeer? _resolveSwapPeer(
    String id,
    String remoteHost,
    Map<String, dynamic> payload,
  ) {
    final port = payload['port'];
    final epoch = payload['epoch'];
    if (port is int && port >= 1024 && port <= 65535) {
      final existing = _discovered[id]?.peer;
      return ZenifyConnectPeer(
        id: id,
        name: _keys[id]?.name ?? existing?.name ?? 'Zenify',
        host: remoteHost,
        port: port,
        epoch: _isId(epoch) ? epoch as String : (existing?.epoch ?? ''),
        paired: _keys[id]?.outgoing != null,
      );
    }
    final existing = _discovered[id];
    if (existing != null && existing.expires.isAfter(DateTime.now())) {
      final peer = existing.peer;
      return ZenifyConnectPeer(
        id: peer.id,
        name: peer.name,
        host: peer.host,
        port: peer.port,
        epoch: peer.epoch,
        paired: _keys[id]?.outgoing != null,
      );
    }
    return null;
  }

  void _cancelIncomingHandoff(String sender, String handoff, int generation) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final canceled = _cancelledHandoffs.putIfAbsent(sender, () => {})
      ..removeWhere(
        (_, timestamp) => now - timestamp > _replayLifetime.inMilliseconds,
      );
    if (canceled.length < _maxNoncesPerPeer) canceled[handoff] = now;
    if (_incomingOwner != sender || _incomingHandoff != handoff) return;

    // Invalidate the handoff before queuing a stop. If the track just loaded,
    // this also stops that playback before the next remote can take over.
    releaseReceiverSession();
    final revokedGeneration = _incomingGeneration;
    bool stillValid() =>
        generation == _generation &&
        revokedGeneration == _incomingGeneration &&
        !hasIncomingSession &&
        _receivingAllowed;
    final result = _receiverOperations.then((_) async {
      if (!stillValid()) return;
      await _receiver?.control(
        ZenifyConnectCommand.stop,
        stillValid: stillValid,
      );
    });
    _receiverOperations = result.then<void>((_) {}, onError: (Object _) {});
  }

  Future<ZenifyConnectState> _applyCommand(
    String sender,
    String key,
    String path,
    Map<String, dynamic> payload,
    int generation,
    String nonce, {
    bool releaseOnStop = true,
    ZenifyConnectLink? sourceLink,
  }) {
    final ownerGeneration = _incomingGeneration;
    final handoffClock = path == '/remote/play' ? (Stopwatch()..start()) : null;
    bool cancelled() =>
        _cancelledHandoffs[sender]?.containsKey(nonce) == true ||
        (sourceLink != null && sourceLink.isClosed && path == '/remote/play') ||
        (handoffClock?.elapsed ?? Duration.zero) >= _receiverHandoffTimeout;
    bool stillValid() =>
        generation == _generation &&
        ownerGeneration == _incomingGeneration &&
        _incomingOwner == sender &&
        _keys[sender]?.incoming == key &&
        !_revoked.contains(sender) &&
        _receivingAllowed &&
        !cancelled();

    final result = _receiverOperations.then((_) async {
      final receiver = _receiver;
      if (path == '/remote/play' && _outgoingOwner == sender) {
        await _onTakeoverFromPeer?.call();
        if (_outgoingOwner == sender) {
          _outgoingOwner = null;
          _pinnedOutgoingPeer = null;
          _outgoingHandoff = null;
          _outgoingGeneration++;
          _syncDiscoveryPolling();
        }
      }
      if (!_receivingAllowed ||
          receiver == null ||
          generation != _generation ||
          _keys[sender]?.incoming != key ||
          _revoked.contains(sender)) {
        throw const ZenifyConnectException('disabled');
      }
      if (path == '/remote/play') {
        if (ownerGeneration != _incomingGeneration || cancelled()) {
          throw const ZenifyConnectException('not_controlling');
        }
        if (_incomingOwner != null && _incomingOwner != sender) {
          throw const ZenifyConnectException('busy');
        }
        final queue = _queue(payload['queue']);
        final index = payload['index'];
        final playing = payload['playing'];
        final updating = payload['updating'];
        final position = Duration(
          milliseconds: _milliseconds(payload['position']),
        );
        if (index is! int ||
            index < 0 ||
            index >= queue.length ||
            playing is! bool ||
            updating is! bool) {
          throw const ZenifyConnectException('invalid_queue');
        }
        if (updating && _incomingOwner != sender) {
          throw const ZenifyConnectException('not_controlling');
        }
        final wasInactive = _incomingOwner == null;
        _incomingOwner = sender;
        _incomingController.value = _keys[sender]?.name ?? 'Zenify';
        _incomingHandoff = nonce;
        _incomingLease?.cancel();
        try {
          final ZenifyConnectState state;
          if (receiver is ZenifyConnectOptionsReceiver) {
            _ownedOptionsReceiver = receiver;
            state = await receiver.play(
              queue: queue,
              index: index,
              position: position,
              playing: playing,
              updating: updating,
              stillValid: stillValid,
              options: _decodePlaybackOptions(payload['options']),
            ).timeout(_receiverHandoffTimeout, onTimeout: _handoffTimedOut);
          } else {
            state = await receiver.play(
              queue: queue,
              index: index,
              position: position,
              playing: playing,
              updating: updating,
              stillValid: stillValid,
            ).timeout(_receiverHandoffTimeout, onTimeout: _handoffTimedOut);
          }
          if (!stillValid())
            throw const ZenifyConnectException('not_controlling');
          _refreshLease();
          return state;
        } on Object {
          if (_incomingOwner == sender &&
              _incomingGeneration == ownerGeneration) {
            if (wasInactive) {
              releaseReceiverSession();
            } else {
              _refreshLease();
            }
          }
          rethrow;
        }
      }

      if (path == '/remote/state' &&
          payload['probe'] == true &&
          _incomingOwner != sender) {
        // Signed address probe from a paired sender: prove identity only.
        return const ZenifyConnectState(
          index: -1,
          position: Duration.zero,
          duration: Duration.zero,
          playing: false,
        );
      }
      if (!stillValid()) throw const ZenifyConnectException('not_controlling');
      _refreshLease();
      if (path == '/remote/state') return receiver.state();
      if (payload['command'] == 'playbackOptions' &&
          receiver is ZenifyConnectOptionsReceiver) {
        final options = _decodePlaybackOptions(payload['options']);
        if (options == null) {
          throw const ZenifyConnectException('invalid_playback_options');
        }
        final state = await receiver.setPlaybackOptions(
          options,
          stillValid: stillValid,
        );
        if (!stillValid()) {
          throw const ZenifyConnectException('not_controlling');
        }
        return state;
      }
      if (payload['command'] == 'setVolume' &&
          receiver is ZenifyConnectVolumeReceiver) {
        final volume = _volumeLevel(payload['volume']);
        if (volume == null) {
          throw const ZenifyConnectException('invalid_volume');
        }
        final state = await (receiver as ZenifyConnectVolumeReceiver).setVolume(
          volume,
          stillValid: stillValid,
        );
        if (!stillValid()) {
          throw const ZenifyConnectException('not_controlling');
        }
        return state;
      }
      final enabled = payload['enabled'];
      if (payload['command'] == 'sleepAtTrackEnd' &&
          receiver is ZenifyConnectSleepReceiver &&
          enabled is bool) {
        return (receiver as ZenifyConnectSleepReceiver).setSleepAtTrackEnd(
          enabled,
          stillValid: stillValid,
        );
      }
      if (payload['command'] == 'syncQueue' &&
          receiver is ZenifyConnectQueueReceiver) {
        final queue = _queue(payload['queue']);
        final index = payload['index'];
        final previousIndex = payload['previousIndex'];
        if (index is! int ||
            index < 0 ||
            index >= queue.length ||
            previousIndex is! int ||
            previousIndex < 0) {
          throw const ZenifyConnectException('invalid_queue');
        }
        return (receiver as ZenifyConnectQueueReceiver).syncQueue(
          queue: queue,
          index: index,
          previousIndex: previousIndex,
          stillValid: stillValid,
        );
      }
      final command = ZenifyConnectCommand.values
          .where((command) => command._wireName == payload['command'])
          .firstOrNull;
      if (command == null)
        throw const ZenifyConnectException('invalid_command');
      final position = command == ZenifyConnectCommand.seek
          ? Duration(milliseconds: _milliseconds(payload['position']))
          : null;
      final state = await receiver.control(
        command,
        position: position,
        stillValid: stillValid,
      );
      if (!stillValid()) throw const ZenifyConnectException('not_controlling');
      if (command == ZenifyConnectCommand.stop && releaseOnStop) {
        releaseReceiverSession();
      }
      return state;
    });
    _receiverOperations = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  static const _disconnectedLease = Duration(minutes: 2);

  void _refreshLease() {
    _incomingLease?.cancel();
    // While a live WebSocket link is open, the session stays alive without
    // polling; a dropped link gets a generous grace window for mobile Doze.
    if (_incomingLink != null &&
        !_incomingLink!.isClosed &&
        _incomingLinkOwner == _incomingOwner) {
      _incomingLease = null;
      return;
    }
    _incomingLease = Timer(const Duration(seconds: 20), releaseReceiverSession);
  }

  Future<void> _handleWebSocket(
    HttpRequest request,
    InternetAddress address,
    int generation,
  ) async {
    final envelope = _stateEnvelope(request.headers);
    final sender = envelope['sender'];
    final epoch = _epoch;
    if (!_isId(sender) ||
        epoch == null ||
        envelope['epoch'] != epoch ||
        envelope['receiver'] != _localId) {
      throw const ZenifyConnectException('invalid_request');
    }
    final id = sender as String;
    final key = _keys[id]?.incoming;
    if (key == null || _revoked.contains(id)) {
      throw const ZenifyConnectException('not_paired');
    }
    final context = _requestContext('/remote/ws', id, _localId!, epoch);
    final message = await _open(key, envelope['payload'], '$context|request');
    final nonce = message['id'];
    final issued = message['issued'];
    if (!_isId(nonce) || issued is! int) {
      throw const ZenifyConnectException('invalid_request');
    }
    if (generation != _generation ||
        _keys[id]?.incoming != key ||
        _revoked.contains(id)) {
      throw const ZenifyConnectException('disabled');
    }
    final expiryMs = _replayLifetime.inMilliseconds;
    final now = DateTime.now().millisecondsSinceEpoch;
    final seen = _seenNonces.putIfAbsent(id, () => {})
      ..removeWhere((_, recorded) => now - recorded > expiryMs);
    if ((now - issued).abs() > expiryMs ||
        seen.containsKey(nonce) ||
        seen.length >= _maxNoncesPerPeer) {
      throw const ZenifyConnectException('invalid_nonce');
    }
    seen[nonce as String] = issued;

    if (_outgoingOwner == id) {
      await _onTakeoverFromPeer?.call();
      if (_outgoingOwner == id) {
        _outgoingOwner = null;
        _pinnedOutgoingPeer = null;
        _outgoingHandoff = null;
        _outgoingGeneration++;
        _syncDiscoveryPolling();
      }
    }
    if (!_receivingAllowed) {
      throw const ZenifyConnectException('disabled');
    }
    if (_incomingOwner != null && _incomingOwner != id) {
      throw const ZenifyConnectException('busy');
    }

    // Record the peer's advertised receiver endpoint if provided, so swap
    // works even without UDP discovery running.
    final handshakePayload = message['payload'];
    final isResume =
        handshakePayload is Map<String, dynamic> &&
        handshakePayload['resume'] == true;
    if (isResume && _incomingOwner != id) {
      throw const ZenifyConnectException('not_controlling');
    }
    if (handshakePayload is Map<String, dynamic>) {
      final peer = _resolveSwapPeer(id, address.address, handshakePayload);
      if (peer != null) {
        _incomingPeer = peer;
        _discovered[id] = (
          peer: peer,
          expires: DateTime.now().add(_peerLifetime),
        );
      }
    }

    final ws = await WebSocketTransformer.upgrade(request);
    if (generation != _generation ||
        _keys[id]?.incoming != key ||
        _revoked.contains(id) ||
        !_receivingAllowed ||
        (_incomingOwner != null && _incomingOwner != id) ||
        (isResume && _incomingOwner != id)) {
      await ws.close();
      return;
    }

    final previous = _incomingLink;
    late final ZenifyConnectLink link;
    link = ZenifyConnectLink._(
      socket: ws,
      key: key,
      sessionId: nonce,
      isClient: false,
      onMessage: (msg) => unawaited(
        _handleLinkMessage(link, id, key, address.address, msg, generation),
      ),
      onClosed: () {
        if (!identical(_incomingLink, link)) return;
        _incomingLink = null;
        _incomingLinkOwner = null;
        _incomingLinkActive.value = false;
        if (_incomingOwner == id) {
          _incomingLease?.cancel();
          _incomingLease = Timer(_disconnectedLease, releaseReceiverSession);
        }
      },
    );
    _incomingLink = link;
    _incomingLinkOwner = id;
    _incomingLinkActive.value = true;
    if (previous != null && !previous.isClosed) {
      unawaited(previous.close());
    }
    _incomingLease?.cancel();
    _incomingLease = null;

    // On reconnect to an existing session, immediately push fresh receiver state.
    if (_incomingOwner == id && _receiver != null) {
      try {
        final current = await _receiver!.state();
        if (identical(_incomingLink, link) && !link.isClosed) {
          unawaited(
            link
                .send({'type': 'state', 'state': current._toMap()})
                .catchError((Object _, StackTrace _) {}),
          );
        }
      } on Object {
        // Receiver may have cleared its queue while disconnected.
      }
    }
  }

  Future<void> _handleLinkMessage(
    ZenifyConnectLink link,
    String sender,
    String key,
    String remoteHost,
    Map<String, dynamic> msg,
    int generation,
  ) async {
    final reqId = msg['reqId'];
    final type = msg['type'];
    Future<void> replyOk([ZenifyConnectState? state]) {
      if (reqId is! String || link.isClosed) return Future.value();
      return link.send({
        'type': 'reply',
        'reqId': reqId,
        'ok': true,
        if (state != null) 'state': state._toMap(),
      });
    }

    Future<void> replyError(String code) {
      if (reqId is! String || link.isClosed) return Future.value();
      return link.send({
        'type': 'reply',
        'reqId': reqId,
        'ok': false,
        'error': code,
      });
    }

    try {
      if (type == 'ping') {
        await replyOk();
        return;
      }
      if (type == 'swap') {
        if (_incomingOwner != sender || !_receivingAllowed) {
          throw const ZenifyConnectException('not_controlling');
        }
        final target = _resolveSwapPeer(sender, remoteHost, msg);
        final onSwap = _onSwapRequested;
        if (target == null || onSwap == null) {
          throw const ZenifyConnectException('peer_unavailable');
        }
        _discovered[sender] = (
          peer: target,
          expires: DateTime.now().add(_peerLifetime),
        );
        _publishPeers();
        await replyOk();
        releaseReceiverSession();
        unawaited(
          Future<void>.delayed(
            const Duration(milliseconds: 50),
            () => onSwap(target),
          ),
        );
        return;
      }
      final String path;
      final Map<String, dynamic> payload;
      switch (type) {
        case 'play':
          path = '/remote/play';
          payload = msg;
        case 'state':
          path = '/remote/state';
          payload = const {};
        case 'control':
        case 'playbackOptions':
        case 'sleepAtTrackEnd':
        case 'syncQueue':
        case 'setVolume':
          path = '/remote/control';
          payload = type == 'control' ? msg : {...msg, 'command': type};
        default:
          throw const ZenifyConnectException('invalid_command');
      }
      final isStop = type == 'control' && msg['command'] == 'stop';
      final state = await _applyCommand(
        sender,
        key,
        path,
        payload,
        generation,
        _newId(),
        releaseOnStop: !isStop,
        sourceLink: link,
      );
      await replyOk(state);
      if (isStop) releaseReceiverSession();
    } on ZenifyConnectException catch (error) {
      await replyError(error.code);
    } on FormatException {
      await replyError('invalid_request');
    } on Object {
      await replyError('request_failed');
    }
  }
}
