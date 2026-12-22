import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:dart_cast/dart_cast.dart';
import 'package:flutter/widgets.dart'
    show AppLifecycleState, WidgetsBinding, WidgetsBindingObserver;
import 'package:musify/services/zenify_connect_service.dart';

/// Adapts Zenify Connect's synchronized session to the common cast transport
/// controls over an encrypted bidirectional WebSocket link (resilient across
/// mobile backgrounding/Doze, with live bidirectional queue/track updates).
/// Receivers too old to offer the link (0.4.0 and earlier) cannot be
/// controlled.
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
    this.resumeStopDeadline = const Duration(seconds: 5),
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

  /// How long disconnecting waits for the resume link that stops a
  /// receiver whose link dropped. Shortened only by tests, which cannot
  /// make a loopback handshake outlast the real deadline.
  final Duration resumeStopDeadline;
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
  bool _observingLifecycle = false;
  bool _appForeground = true;
  Timer? _reconnectTimer;
  DateTime? _disconnectedSince;
  int _reconnectAttempt = 0;

  Timer? _positionTicker;
  DateTime _positionAnchorTime = DateTime.now();
  Duration _positionAnchor = Duration.zero;
  bool _closed = false;
  bool _hasLoaded = false;
  bool _handoffInFlight = false;
  bool _pairing = false;
  int _pendingCommands = 0;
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

  Future<void> _commandTail = Future.value();

  @override
  Future<void> connect() async {
    stateMachine.transitionTo(SessionState.connecting);
    if (!peer.paired) {
      // Pairing with a receiver too old for the link would succeed and
      // only fail on the link afterwards; refuse it up front instead.
      if (await _service.peerTooOld(peer)) {
        throw const ZenifyConnectException('unknown_route');
      }
      await _pair();
    }
    if (_closed) return;
    await _openWebSocket(allowReplacePair: true);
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

  Future<void> _openWebSocket({required bool allowReplacePair}) async {
    final ZenifyConnectLink link;
    try {
      link = await _openLink(allowReplacePair: allowReplacePair);
    } on ZenifyConnectException catch (error) {
      // Stopped while the handshake was opening: the link claimed no
      // owner, and a cancelled connect ends quietly, as it did when
      // the handshake finished after the disconnect.
      if (_closed && error.code == 'disabled') return;
      rethrow;
    }
    if (_closed) {
      // The handshake claimed the outgoing owner after disconnect()
      // already released it; release again or it stays stuck.
      _service.releaseOutgoingSession(peer);
      unawaited(link.close());
      return;
    }
    _attachLink(link);
  }

  Future<ZenifyConnectLink> _openLink({required bool allowReplacePair}) async {
    try {
      return await _service.connectLink(peer, stillWanted: () => !_closed);
    } on ZenifyConnectException catch (error) {
      if (!allowReplacePair || error.code != 'not_paired' || _closed) rethrow;
      await _pair(replace: true);
      if (_closed) throw const ZenifyConnectException('disabled');
      return _service.connectLink(peer, stillWanted: () => !_closed);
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
    if (_closed) return;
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
        final link = await _service.connectLink(
          peer,
          resume: _hasLoaded,
          stillWanted: () => !_closed,
        );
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
    future.whenComplete(() {
      if (identical(_connectingLink, future)) _connectingLink = null;
    }).ignore();
    return future;
  }

  Future<void> _attemptReconnect() async {
    if (_closed) return;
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
        if (!_closed) _detachLink(closeSocket: true);
        rethrow;
      } finally {
        _handoffInFlight = false;
      }
      _hasLoaded = true;
      _queue = tracks;
      _sourceQueue = source;
      if (!_closed) _apply(reply, forceDurationEmit: true);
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
        final link = await _ensureLink();
        final raw = await link.request({
          'type': 'syncQueue',
          'queue': encodeQueueItems(tracks),
          'index': index,
          'previousIndex': previousIndex,
        });
        final reply = _stateFromReply(raw);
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

  void _syncPositionTicker() {
    if (_closed || !_appForeground || state != SessionState.playing) {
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
          final reply = _stateFromReply(raw);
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
      // Nothing to update until the receiver has reported its state.
      if (_receiverSpeed == null) return;
      final link = await _ensureLink();
      final raw = await link.request({
        'type': 'playbackOptions',
        'options': {
          if (speed != null) 'speed': speed,
          if (repeat != null) 'repeat': repeat.name,
        },
      });
      if (!_closed) _apply(_stateFromReply(raw));
    });
  }

  Future<void> setSleepAtTrackEnd(bool enabled) {
    if (_completedTracks == null) return Future.value();
    return _run(() async {
      final link = await _ensureLink();
      final raw = await link.request({
        'type': 'sleepAtTrackEnd',
        'enabled': enabled,
      });
      if (!_closed) _apply(_stateFromReply(raw));
    });
  }

  @override
  Future<void> disconnect() async {
    _closed = true;
    _stopTimers();
    _detachLifecycleObserver();
    try {
      if (_pairing) {
        await _service.cancelPairing(peer);
      } else if (_hasLoaded && !_handoffInFlight) {
        await _commandTail;
        final link = _link;
        if (link != null && !link.isClosed) {
          await link.request({'type': 'control', 'command': 'stop'});
        } else {
          // The link dropped but the receiver may still be playing:
          // disconnecting here must not leave it playing to nobody.
          await _stopOverResumeLink();
        }
      }
      // A handoff still in flight is revoked by closing the link below:
      // the receiver treats a dropped link as a cancelled load.
    } finally {
      _detachLink(closeSocket: true);
      _service.releaseOutgoingSession(peer);
      stateMachine.transitionTo(SessionState.disconnected);
    }
  }

  /// Opens a resume link just to tell the receiver to stop, giving the
  /// whole attempt [resumeStopDeadline]. Best effort: an unreachable
  /// receiver, or Connect switched off meanwhile, must not hold
  /// disconnect up.
  Future<void> _stopOverResumeLink() async {
    final deadline = DateTime.now().add(resumeStopDeadline);
    Duration remaining() {
      final left = deadline.difference(DateTime.now());
      return left > Duration.zero ? left : Duration.zero;
    }

    ZenifyConnectLink? link;
    try {
      // A reconnect already in flight would race this link at the
      // receiver; it closes itself once it sees the session closed.
      final reconnecting = _connectingLink;
      if (reconnecting != null) {
        await reconnecting
            .then<void>((_) {}, onError: (Object _) {})
            .timeout(remaining());
      }
      // Stop-only: this link claims no owner, so opening late, after
      // a new session to the same peer started, cannot displace it.
      final opening =
          _service.connectLink(peer, resume: true, stopOnly: true);
      try {
        link = await opening.timeout(remaining());
      } on TimeoutException {
        // A link that opens after the deadline is nobody's: close it
        // without sending the Stop, which would end whatever the
        // receiver plays by then.
        unawaited(
          opening.then<void>((late) => late.close(), onError: (Object _) {}),
        );
        rethrow;
      }
      await link.request({
        'type': 'control',
        'command': 'stop',
      }, timeout: remaining());
    } on Object {
      // Nothing more can be done from here.
    } finally {
      if (link != null) unawaited(link.close());
    }
  }

  /// Asks the receiver to take over as controller and cast back here.
  /// Keeps this session alive if the receiver rejects the swap.
  Future<void> swap() async {
    await _commandTail;
    if (_closed) return;
    final link = await _ensureLink();
    await _service.swapOverLink(peer, link);
    _closed = true;
    _stopTimers();
    _detachLifecycleObserver();
    _detachLink(closeSocket: true);
    _service.releaseOutgoingSession(peer);
    stateMachine.transitionTo(SessionState.disconnected);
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
    // A receiver that reports no volume does not accept setVolume.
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
          final link = await _ensureLink();
          final raw = await link.request({
            'type': 'setVolume',
            'volume': target,
          });
          final reply = _stateFromReply(raw);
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
