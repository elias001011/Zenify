import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:dart_cast/dart_cast.dart';
import 'package:flutter/widgets.dart'
    show AppLifecycleState, WidgetsBinding, WidgetsBindingObserver;
import 'package:musify/services/zenify_connect_service.dart';

/// Adapts Zenify Connect's synchronized session to the common cast transport
/// controls. Uses an encrypted bidirectional WebSocket link (zero 1s HTTP
/// polling, resilient across mobile backgrounding/Doze, and live bidirectional
/// queue/track updates), with automatic fallback to HTTP v1 for older peers.
class ZenifyConnectCastSession extends CastSession with WidgetsBindingObserver {
  ZenifyConnectCastSession(
    this.peer,
    this._service, {
    required this.onEntryChanged,
    this.onTrackCompleted,
    this.onVolumeChanged,
    this.onQueueSynced,
    this.onSwappedAway,
    this._speed = 1,
    this._repeat = AudioServiceRepeatMode.none,
  }) : super(deviceFor(peer));

  ZenifyConnectPeer peer;
  final void Function(ZenifyConnectCastSession, String) onEntryChanged;
  final void Function(ZenifyConnectCastSession, {required bool queueEnded})?
  onTrackCompleted;
  final void Function(ZenifyConnectCastSession, double)? onVolumeChanged;
  final List<MediaItem> Function(
    ZenifyConnectCastSession,
    List<Map<String, dynamic>> tracks,
    int index,
    Duration duration,
  )?
  onQueueSynced;
  final void Function(ZenifyConnectCastSession)? onSwappedAway;
  final ZenifyConnectService _service;

  static final _youtubeId = RegExp(r'^[A-Za-z0-9_-]{11}$');

  static bool supports(MediaItem item) =>
      item.extras?['isLive'] != true &&
      _youtubeId.hasMatch(item.extras?['ytid']?.toString() ?? '');

  static String deviceId(ZenifyConnectPeer peer) => 'zenify-connect:${peer.id}';

  static CastDevice deviceFor(ZenifyConnectPeer peer) => CastDevice(
    id: deviceId(peer),
    name: peer.name,
    // CastDevice has no extensible protocol value. This adapter alone owns
    // this descriptor; it is never passed to the AirPlay implementation.
    protocol: CastProtocol.airplay,
    address: InternetAddress(peer.host),
    port: peer.port,
  );

  static String? _remoteCover(MediaItem item) {
    for (final candidate in [
      item.extras?['highResImage'],
      item.artUri?.toString(),
      item.extras?['lowResImage'],
    ]) {
      if (candidate is String && candidate.startsWith('https://')) {
        return candidate;
      }
    }
    return null;
  }

  /// Selects a bounded window of playable tracks around [current].
  static (List<MediaItem>, int) queueWindowItems(
    List<MediaItem> source,
    MediaItem current,
  ) {
    final playable = source.where(supports).toList();
    var index = playable.indexWhere((item) => item.id == current.id);
    if (index < 0) {
      if (!supports(current)) {
        throw StateError('This track cannot be handed off');
      }
      playable
        ..clear()
        ..add(current);
      index = 0;
    }
    final offset = math.min(
      math.max(index - 25, 0),
      math.max(playable.length - ZenifyConnectService.maxQueueItems, 0),
    );
    final tracks = playable
        .skip(offset)
        .take(ZenifyConnectService.maxQueueItems)
        .toList(growable: false);
    return (tracks, index - offset);
  }

  /// Encodes [tracks] for wire transport, preferring clean HTTPS artwork.
  static List<Map<String, dynamic>> encodeQueueItems(List<MediaItem> tracks) =>
      [
        for (final item in tracks)
          {
            'ytid': item.extras!['ytid'].toString(),
            'title': item.title,
            'artist': item.artist,
            'album': item.album,
            if (_remoteCover(item) case final cover?) 'image': cover,
            if (item.duration case final length?) 'duration': length.inSeconds,
          },
      ];

  ZenifyConnectLink? _link;
  Future<ZenifyConnectLink>? _connectingLink;
  StreamSubscription<ZenifyConnectState>? _linkStatesSub;
  StreamSubscription<String>? _linkEndedSub;
  bool _useWebSocket = false;
  bool _observingLifecycle = false;
  bool _appForeground = true;
  Timer? _reconnectTimer;
  DateTime? _disconnectedSince;
  int _reconnectAttempt = 0;

  Timer? _polling;
  Timer? _positionTicker;
  DateTime _positionAnchorTime = DateTime.now();
  Duration _positionAnchor = Duration.zero;
  bool _closed = false;
  bool _hasLoaded = false;
  bool _handoffInFlight = false;
  bool _pairing = false;
  bool _pollInFlight = false;
  int _pendingCommands = 0;
  int _revision = 0;
  int _failedPolls = 0;
  List<MediaItem> _queue = [];
  List<MediaItem> _sourceQueue = const [];
  String? _lastEntryId;
  int? _lastQueueVersion;
  int? _completedTracks;
  bool queueEnded = false;
  double _speed;
  AudioServiceRepeatMode _repeat;
  double? _receiverSpeed;
  double? _receiverVolume;
  double? _pendingVolume;
  bool _volumeSendScheduled = false;

  double get playbackSpeed => _receiverSpeed ?? 1.0;
  double? get remoteVolume => _receiverVolume;
  bool get usesWebSocket => _useWebSocket;

  Future<void> _commandTail = Future.value();

  @override
  Future<void> connect() async {
    stateMachine.transitionTo(SessionState.connecting);
    if (!peer.paired) await _pair();
    if (_closed) return;
    await _tryOpenWebSocket(allowReplacePair: true);
    if (_closed) return;
    _attachLifecycleObserver();
    stateMachine.transitionTo(SessionState.connected);
  }

  void _attachLifecycleObserver() {
    if (_observingLifecycle) return;
    try {
      WidgetsBinding.instance.addObserver(this);
      _observingLifecycle = true;
    } on Object {
      // Pure unit tests may run without a Flutter binding.
    }
  }

  void _detachLifecycleObserver() {
    if (!_observingLifecycle) return;
    _observingLifecycle = false;
    try {
      WidgetsBinding.instance.removeObserver(this);
    } on Object {
      // Ignore if binding is already torn down.
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_closed) return;
    _appForeground = zenifyConnectAppInView(state);
    _syncPositionTicker();
    if (!_useWebSocket) return;
    if (_appForeground) {
      if (_link == null || _link!.isClosed) {
        // Give Wi-Fi a short fresh grace window after waking from Doze.
        _reconnectAttempt = 0;
        if (_disconnectedSince != null &&
            DateTime.now().difference(_disconnectedSince!) >=
                const Duration(seconds: 75)) {
          _disconnectedSince = DateTime.now().subtract(
            const Duration(seconds: 75),
          );
        }
        _reconnectTimer?.cancel();
        _reconnectTimer = null;
        unawaited(_attemptReconnect());
      } else {
        // Re-sync position/track immediately upon returning from background.
        unawaited(_syncStateOverLink());
      }
    }
  }

  Future<void> _tryOpenWebSocket({required bool allowReplacePair}) async {
    try {
      final link = await _openLink(allowReplacePair: allowReplacePair);
      if (_closed) {
        // The handshake claimed the outgoing owner after disconnect()
        // already released it; release again or it stays stuck.
        _service.releaseOutgoingSession(peer);
        unawaited(link.close());
        return;
      }
      _useWebSocket = true;
      _attachLink(link);
    } on ZenifyConnectException catch (error) {
      if (error.code == 'unknown_route') {
        // Older v0.4.0 receiver without /remote/ws: fall back to HTTP v1.
        _useWebSocket = false;
        return;
      }
      rethrow;
    } on NoSuchMethodError {
      // Fake test transport without connectLink: use HTTP v1 path.
      _useWebSocket = false;
    }
  }

  Future<ZenifyConnectLink> _openLink({required bool allowReplacePair}) async {
    try {
      return await _service.connectLink(peer);
    } on ZenifyConnectException catch (error) {
      if (!allowReplacePair || error.code != 'not_paired' || _closed) rethrow;
      await _pair(replace: true);
      if (_closed) throw const ZenifyConnectException('disabled');
      return _service.connectLink(peer);
    }
  }

  void _endSession() {
    if (_closed) return;
    _closed = true;
    _stopTimers();
    _detachLifecycleObserver();
    _detachLink(closeSocket: true);
    _service.releaseOutgoingSession(peer);
    stateMachine.transitionTo(SessionState.disconnected);
  }

  // A swapping receiver plays here next: ending as usual would resume locally.
  void _peerEnded(String? reason) {
    final swapped = onSwappedAway;
    if (reason == 'swap' && swapped != null) {
      _detachLink(closeSocket: true);
      swapped(this);
    } else {
      _endSession();
    }
  }

  void _attachLink(ZenifyConnectLink link) {
    _detachLink(closeSocket: true);
    _link = link;
    _disconnectedSince = null;
    _reconnectAttempt = 0;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;

    _linkStatesSub = link.states.listen((state) {
      if (_closed || !identical(_link, link)) return;
      // Ignore unsolicited pushes while a command/handoff is in flight; its
      // own reply carries the authoritative post-command state.
      if (_pendingCommands > 0 || _handoffInFlight) return;
      _apply(state);
    });
    _linkEndedSub = link.ended.listen(
      (reason) {
        if (!_closed && identical(_link, link)) _peerEnded(reason);
      },
      onDone: () {
        if (_closed || !identical(_link, link)) return;
        final ended = link.endedByPeer;
        _detachLink(closeSocket: false);
        if (ended) {
          _peerEnded(link.endReason);
        } else {
          // Unexpected socket drop (e.g. mobile Doze / Wi-Fi blip): keep the
          // session alive and reconnect automatically.
          _scheduleReconnect();
        }
      },
    );
  }

  void _detachLink({required bool closeSocket}) {
    final link = _link;
    _link = null;
    unawaited(_linkStatesSub?.cancel());
    _linkStatesSub = null;
    unawaited(_linkEndedSub?.cancel());
    _linkEndedSub = null;
    if (closeSocket && link != null && !link.isClosed) {
      unawaited(link.close());
    }
  }

  void _scheduleReconnect() {
    if (_closed || !_useWebSocket) return;
    _disconnectedSince ??= DateTime.now();
    if (DateTime.now().difference(_disconnectedSince!) >=
        const Duration(seconds: 90)) {
      _endSession();
      return;
    }
    const delays = [1, 2, 4, 8, 15];
    final seconds = delays[math.min(_reconnectAttempt, delays.length - 1)];
    _reconnectAttempt++;
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(
      Duration(seconds: seconds),
      () => unawaited(_attemptReconnect()),
    );
  }

  bool _isTerminalError(ZenifyConnectException error) =>
      error.code == 'disabled' ||
      error.code == 'not_paired' ||
      error.code == 'busy' ||
      error.code == 'not_controlling';

  Future<ZenifyConnectLink> _connectOrJoinLink() {
    final existing = _link;
    if (existing != null && !existing.isClosed) return Future.value(existing);
    final inFlight = _connectingLink;
    if (inFlight != null) return inFlight;

    final future = () async {
      try {
        final link = await _service.connectLink(peer, resume: _hasLoaded);
        if (_closed) {
          _service.releaseOutgoingSession(peer);
          unawaited(link.close());
          throw const ZenifyConnectException('disabled');
        }
        _attachLink(link);
        return link;
      } on Object {
        // After repeated failures, probe discovery once in case the receiver
        // restarted on a new port/epoch.
        if (!_closed && _reconnectAttempt >= 2) {
          final refreshed = await _service.refreshPeerOnce(peer);
          if (refreshed != null &&
              (refreshed.port != peer.port ||
                  refreshed.epoch != peer.epoch ||
                  refreshed.host != peer.host)) {
            peer = refreshed;
          }
        }
        rethrow;
      }
    }();
    _connectingLink = future;
    // ignore(): the caller owns the error; the whenComplete copy of it
    // must not surface as an unhandled async error.
    future
        .whenComplete(() {
          if (identical(_connectingLink, future)) _connectingLink = null;
        })
        .ignore();
    return future;
  }

  Future<void> _attemptReconnect() async {
    if (_closed || !_useWebSocket) return;
    if (_link != null && !_link!.isClosed) return;
    try {
      await _connectOrJoinLink();
    } on ZenifyConnectException catch (error) {
      if (_isTerminalError(error)) {
        _endSession();
        return;
      }
      _scheduleReconnect();
    } on Object {
      _scheduleReconnect();
    }
  }

  Future<void> _syncStateOverLink() async {
    final link = _link;
    if (_closed || link == null || link.isClosed || _pendingCommands > 0) {
      return;
    }
    try {
      final reply = await link.request({'type': 'state'});
      if (!_closed && reply['state'] is Map<String, dynamic>) {
        _apply(_stateFromReply(reply));
      }
    } on ZenifyConnectException catch (error) {
      if (_isTerminalError(error)) {
        _endSession();
      } else if (error.code == 'timeout') {
        // Close dead half-open socket immediately to trigger reconnect.
        unawaited(link.close());
      }
    } on Object {
      unawaited(link.close());
    }
  }

  Future<ZenifyConnectLink> _ensureLink() => _connectOrJoinLink();

  ZenifyConnectState _stateFromReply(Map<String, dynamic> reply) {
    final state = reply['state'];
    if (state is! Map<String, dynamic>) {
      throw const FormatException('Missing Zenify Connect state in reply');
    }
    return ZenifyConnectState.fromMap(state);
  }

  Future<void> _pair({bool replace = false}) async {
    _pairing = true;
    try {
      await _service.pair(peer, replace: replace);
    } finally {
      _pairing = false;
    }
  }

  Future<void> loadQueue(
    List<MediaItem> source,
    MediaItem current, {
    required Duration from,
    required bool playing,
  }) {
    final (tracks, index) = queueWindowItems(source, current);
    return _run(() async {
      stateMachine.transitionTo(SessionState.loading);
      updateDuration(Duration.zero);
      final queue = encodeQueueItems(tracks);
      final updating = _hasLoaded;
      Future<ZenifyConnectState> send() async {
        if (_useWebSocket) {
          final link = await _ensureLink();
          final reply = await link.request({
            'type': 'play',
            'queue': queue,
            'index': index,
            'position': from.inMilliseconds,
            'playing': playing,
            'updating': updating,
            'options': {'speed': _speed, 'repeat': _repeat.name},
          }, timeout: const Duration(seconds: 30));
          return _stateFromReply(reply);
        }
        return _service.play(
          peer,
          queue: queue,
          index: index,
          position: from,
          playing: playing,
          options: (speed: _speed, repeat: _repeat),
        );
      }

      _handoffInFlight = true;
      late final ZenifyConnectState reply;
      try {
        try {
          reply = await send();
        } on ZenifyConnectException catch (error) {
          if (error.code != 'not_paired' || _closed) rethrow;
          await _pair(replace: true);
          if (_closed) return;
          reply = await send();
        }
      } catch (_) {
        // A timed-out reply does not tell us whether the receiver got the
        // request. Revoke the handoff so it cannot start playback later.
        if (!_closed) {
          if (_useWebSocket) {
            _detachLink(closeSocket: true);
          } else {
            await _service.cancelHandoff(peer);
          }
        }
        rethrow;
      } finally {
        _handoffInFlight = false;
      }
      _hasLoaded = true;
      _queue = tracks;
      _sourceQueue = source;
      if (!_closed) {
        _apply(reply, forceDurationEmit: true);
        if (!_useWebSocket) {
          _polling ??= Timer.periodic(
            const Duration(seconds: 1),
            (_) => unawaited(_poll()),
          );
        }
      }
    });
  }

  Future<void> syncQueue(List<MediaItem> source, MediaItem current) async {
    if (_completedTracks == null ||
        !supports(current) ||
        _sameEntries(_sourceQueue, source)) {
      return;
    }
    await _run(() async {
      if (current.id != _lastEntryId || _sameEntries(_sourceQueue, source)) {
        return;
      }
      final (tracks, index) = queueWindowItems(source, current);
      if (_sameEntries(_queue, tracks)) {
        _sourceQueue = source;
        return;
      }
      final previousIndex = _queue.indexWhere((item) => item.id == current.id);
      if (previousIndex < 0) return;
      try {
        final ZenifyConnectState reply;
        if (_useWebSocket) {
          final link = await _ensureLink();
          final raw = await link.request({
            'type': 'syncQueue',
            'queue': encodeQueueItems(tracks),
            'index': index,
            'previousIndex': previousIndex,
          });
          reply = _stateFromReply(raw);
        } else {
          reply = await _service.syncQueue(
            peer,
            queue: encodeQueueItems(tracks),
            index: index,
            previousIndex: previousIndex,
          );
        }
        if (!_closed) {
          _queue = tracks;
          _sourceQueue = source;
          _apply(reply);
        }
      } on ZenifyConnectException catch (error) {
        if (error.code == 'not_controlling') {
          _endSession();
          return;
        }
        if (error.code != 'queue_moved') rethrow;
      }
    });
  }

  bool _sameEntries(List<MediaItem> first, List<MediaItem> second) {
    if (identical(first, second)) return true;
    if (first.length != second.length) return false;
    for (var i = 0; i < first.length; i++) {
      if (first[i].id != second[i].id) return false;
    }
    return true;
  }

  Future<void> _run(Future<void> Function() operation) {
    _pendingCommands++;
    _revision++;
    final result = _commandTail
        .then((_) async {
          if (!_closed) await operation();
        })
        .whenComplete(() => _pendingCommands--);
    _commandTail = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  Future<void> _poll() async {
    if (_closed || _pollInFlight || _pendingCommands > 0) return;
    _pollInFlight = true;
    final revision = _revision;
    try {
      final reply = await _service.state(peer);
      if (!_closed && revision == _revision) {
        _failedPolls = 0;
        _apply(reply);
      }
    } catch (_) {
      if (!_closed && revision == _revision && ++_failedPolls >= 2) {
        _polling?.cancel();
        stateMachine.transitionTo(SessionState.disconnected);
      }
    } finally {
      _pollInFlight = false;
    }
  }

  void _syncPositionTicker() {
    if (!_useWebSocket ||
        _closed ||
        !_appForeground ||
        state != SessionState.playing) {
      _positionTicker?.cancel();
      _positionTicker = null;
      return;
    }
    _positionTicker ??= Timer.periodic(const Duration(seconds: 1), (_) {
      if (_closed || !_appForeground || state != SessionState.playing) {
        _positionTicker?.cancel();
        _positionTicker = null;
        return;
      }
      final elapsed = DateTime.now().difference(_positionAnchorTime);
      final scaled = Duration(
        milliseconds: (elapsed.inMilliseconds * playbackSpeed).round(),
      );
      var estimated = _positionAnchor + scaled;
      if (duration > Duration.zero && estimated > duration) {
        estimated = duration;
      }
      if (estimated != position) updatePosition(estimated);
    });
  }

  void _stopTimers() {
    _polling?.cancel();
    _polling = null;
    _positionTicker?.cancel();
    _positionTicker = null;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
  }

  void _apply(ZenifyConnectState reply, {bool forceDurationEmit = false}) {
    final previousCompleted = _completedTracks;
    final reachedEnd = reply.queueEnded && !queueEnded;
    _completedTracks = reply.completedTracks;
    queueEnded = reply.queueEnded;
    _receiverSpeed = reply.speed;
    if (reply.volume case final vol?
        when !_volumeSendScheduled && _pendingVolume == null) {
      if (_receiverVolume != vol) {
        _receiverVolume = vol;
        onVolumeChanged?.call(this, vol);
      }
    }

    // Transition playback state BEFORE firing track/queue callbacks so
    // stats and history hooks observe the new playing state.
    final next = reply.playing ? SessionState.playing : SessionState.paused;
    if (stateMachine.canTransitionTo(next)) stateMachine.transitionTo(next);

    var trackChanged = false;
    // Bidirectional queue/track sync initiated by the receiver.
    if (reply.queue case final remoteQueue?
        when reply.queueVersion == null ||
            reply.queueVersion != _lastQueueVersion) {
      if (onQueueSynced case final sync?
          when reply.index >= 0 && reply.index < remoteQueue.length) {
        final mirrored = sync(this, remoteQueue, reply.index, reply.duration);
        if (mirrored.isNotEmpty) {
          // Only consume the version once the mirror actually applied it;
          // a refusal while loading must be retried on the next state.
          _lastQueueVersion = reply.queueVersion;
          _queue = mirrored;
          _sourceQueue = mirrored;
          _lastEntryId = mirrored.elementAtOrNull(reply.index)?.id;
          trackChanged = true;
        }
      } else {
        _lastQueueVersion = reply.queueVersion;
      }
    } else {
      final index = reply.index;
      if (index >= 0 && index < _queue.length) {
        final entry = _queue[index];
        if (entry.id != _lastEntryId && entry.extras?['ytid'] == reply.ytid) {
          _lastEntryId = entry.id;
          onEntryChanged(this, entry.id);
          trackChanged = true;
        }
      }
    }

    // A state naming another track must not stamp its length or position
    // onto the mirrored one.
    String? expectedYtid;
    if (reply.queue case final remoteQueue?) {
      if (reply.index >= 0 && reply.index < remoteQueue.length) {
        expectedYtid = remoteQueue[reply.index]['ytid']?.toString();
      }
    } else if (reply.index >= 0 && reply.index < _queue.length) {
      expectedYtid = _queue[reply.index].extras?['ytid']?.toString();
    }
    final ytidMatches =
        reply.ytid == null ||
        reply.ytid!.isEmpty ||
        expectedYtid == null ||
        expectedYtid == reply.ytid;
    if (ytidMatches) {
      _positionAnchor = reply.position;
      _positionAnchorTime = DateTime.now();
      if (forceDurationEmit || trackChanged || duration != reply.duration) {
        updateDuration(reply.duration);
      }
      if (position != reply.position) updatePosition(reply.position);
    }
    _syncPositionTicker();
    if (reachedEnd ||
        (previousCompleted != null &&
            reply.completedTracks != previousCompleted)) {
      onTrackCompleted?.call(this, queueEnded: reachedEnd);
    }
  }

  Future<void> _control(ZenifyConnectCommand command, {Duration? position}) =>
      _run(() async {
        try {
          final ZenifyConnectState reply;
          if (_useWebSocket) {
            final link = await _ensureLink();
            final wire = switch (command) {
              ZenifyConnectCommand.togglePlay => 'togglePlay',
              ZenifyConnectCommand.play => 'play',
              ZenifyConnectCommand.pause => 'pause',
              ZenifyConnectCommand.seek => 'seek',
              ZenifyConnectCommand.skipNext => 'next',
              ZenifyConnectCommand.skipPrevious => 'previous',
              ZenifyConnectCommand.stop => 'stop',
            };
            final raw = await link.request({
              'type': 'control',
              'command': wire,
              if (position != null) 'position': position.inMilliseconds,
            }, timeout: const Duration(seconds: 15));
            reply = _stateFromReply(raw);
          } else {
            reply = await _service.control(peer, command, position: position);
          }
          if (!_closed) _apply(reply);
        } on ZenifyConnectException catch (error) {
          if (error.code == 'not_controlling') {
            _endSession();
            return;
          }
          rethrow;
        }
      });

  @override
  Future<void> play() => _control(ZenifyConnectCommand.play);

  @override
  Future<void> pause() => _control(ZenifyConnectCommand.pause);

  @override
  Future<void> stop() => _control(ZenifyConnectCommand.stop);

  @override
  Future<void> seek(Duration position) =>
      _control(ZenifyConnectCommand.seek, position: position);

  Future<void> setPlaybackOptions({
    double? speed,
    AudioServiceRepeatMode? repeat,
  }) {
    if (speed != null) _speed = speed;
    if (repeat != null) _repeat = repeat;
    return _run(() async {
      // Older v1 receivers omit speed from their state.
      if (_receiverSpeed == null) return;
      final ZenifyConnectState reply;
      if (_useWebSocket) {
        final link = await _ensureLink();
        final raw = await link.request({
          'type': 'playbackOptions',
          'options': {
            if (speed != null) 'speed': speed,
            if (repeat != null) 'repeat': repeat.name,
          },
        });
        reply = _stateFromReply(raw);
      } else {
        reply = await _service.setPlaybackOptions(peer, (
          speed: speed,
          repeat: repeat,
        ));
      }
      if (!_closed) _apply(reply);
    });
  }

  Future<void> setSleepAtTrackEnd(bool enabled) {
    if (_completedTracks == null) return Future.value();
    return _run(() async {
      final ZenifyConnectState reply;
      if (_useWebSocket) {
        final link = await _ensureLink();
        final raw = await link.request({
          'type': 'sleepAtTrackEnd',
          'enabled': enabled,
        });
        reply = _stateFromReply(raw);
      } else {
        reply = await _service.setSleepAtTrackEnd(peer, enabled);
      }
      if (!_closed) _apply(reply);
    });
  }

  @override
  Future<void> disconnect() async {
    _closed = true;
    _stopTimers();
    _detachLifecycleObserver();
    try {
      if (_pairing || _handoffInFlight) {
        await Future.wait([
          if (_pairing) _service.cancelPairing(peer),
          if (_handoffInFlight && !_useWebSocket) _service.cancelHandoff(peer),
        ]);
      } else if (_hasLoaded) {
        await _commandTail;
        if (_useWebSocket && _link != null && !_link!.isClosed) {
          await _link!.request({'type': 'control', 'command': 'stop'});
        } else {
          await _service.control(peer, ZenifyConnectCommand.stop);
        }
      }
    } finally {
      _detachLink(closeSocket: true);
      _service.releaseOutgoingSession(peer);
      stateMachine.transitionTo(SessionState.disconnected);
    }
  }

  /// Asks the receiver to take over as controller and cast back here.
  /// Keeps this session alive if the receiver rejects the swap (e.g. older
  /// receiver or transient error).
  Future<void> swap() async {
    _polling?.cancel();
    _polling = null;
    try {
      await _commandTail;
      if (_closed) return;
      if (_useWebSocket && _link != null && !_link!.isClosed) {
        await _service.swapOverLink(peer, _link!);
      } else {
        await _service.swap(peer);
      }
      _closed = true;
      _stopTimers();
      _detachLifecycleObserver();
      _detachLink(closeSocket: true);
      _service.releaseOutgoingSession(peer);
      stateMachine.transitionTo(SessionState.disconnected);
    } catch (_) {
      if (!_closed && _hasLoaded && !_useWebSocket) {
        _polling ??= Timer.periodic(
          const Duration(seconds: 1),
          (_) => unawaited(_poll()),
        );
      }
      rethrow;
    }
  }

  /// Releases this session locally without sending Stop to the receiver.
  void detachWithoutStop() {
    _closed = true;
    _stopTimers();
    _detachLifecycleObserver();
    _detachLink(closeSocket: true);
    _service.releaseOutgoingSession(peer);
    stateMachine.transitionTo(SessionState.disconnected);
  }

  @override
  void dispose() {
    _closed = true;
    _stopTimers();
    _detachLifecycleObserver();
    _detachLink(closeSocket: true);
    super.dispose();
  }

  @override
  Future<void> loadMedia(CastMedia media) async =>
      throw UnsupportedError('Zenify Connect expects a queue');

  @override
  Future<void> setVolume(double volume) {
    // Older receivers omit volume from their state and reject setVolume.
    if (_receiverVolume == null) return Future.value();
    final clamped = volume.clamp(0.0, 1.0);
    _receiverVolume = clamped;
    _pendingVolume = clamped;
    onVolumeChanged?.call(this, clamped);
    if (_volumeSendScheduled) return _commandTail;
    _volumeSendScheduled = true;
    return _run(() async {
      try {
        while (!_closed) {
          final target = _pendingVolume;
          _pendingVolume = null;
          if (target == null) break;
          final ZenifyConnectState reply;
          if (_useWebSocket) {
            final link = await _ensureLink();
            final raw = await link.request({
              'type': 'setVolume',
              'volume': target,
            });
            reply = _stateFromReply(raw);
          } else {
            reply = await _service.setVolume(peer, target);
          }
          if (!_closed && _pendingVolume == null) _apply(reply);
        }
      } on ZenifyConnectException catch (error) {
        if (error.code == 'not_controlling') {
          _endSession();
          return;
        }
        rethrow;
      } finally {
        _volumeSendScheduled = false;
      }
    });
  }

  @override
  Future<void> setSubtitle(CastSubtitle? subtitle) async =>
      throw UnsupportedError('Zenify Connect does not control subtitles');
}
