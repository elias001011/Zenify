import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:dart_cast/dart_cast.dart';
import 'package:musify/services/zenify_connect_service.dart';

/// Adapts Zenify's queue-based handoff to the common cast transport controls.
class ZenifyConnectCastSession extends CastSession {
  ZenifyConnectCastSession(
    this.peer,
    this._service, {
    required this.onEntryChanged,
  }) : super(deviceFor(peer));

  final ZenifyConnectPeer peer;
  final void Function(ZenifyConnectCastSession, String) onEntryChanged;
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

  Timer? _polling;
  bool _closed = false;
  bool _hasLoaded = false;
  bool _handoffInFlight = false;
  bool _pairing = false;
  bool _pollInFlight = false;
  int _pendingCommands = 0;
  int _revision = 0;
  int _failedPolls = 0;
  List<MediaItem> _queue = [];
  String? _lastEntryId;
  Future<void> _commandTail = Future.value();

  @override
  Future<void> connect() async {
    stateMachine.transitionTo(SessionState.connecting);
    if (!peer.paired) await _pair();
    if (!_closed) stateMachine.transitionTo(SessionState.connected);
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
    final playable = source.where(supports).toList();
    var index = playable.indexWhere((item) => item.id == current.id);
    if (index < 0) {
      if (!supports(current))
        throw StateError('This track cannot be handed off');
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
    return _run(() async {
      stateMachine.transitionTo(SessionState.loading);
      final queue = [
        for (final item in tracks)
          <String, dynamic>{
            'ytid': item.extras!['ytid'].toString(),
            'title': item.title,
            'artist': item.artist,
            'album': item.album,
            if (item.duration case final length?) 'duration': length.inSeconds,
          },
      ];
      Future<ZenifyConnectState> send() => _service.play(
        peer,
        queue: queue,
        index: index - offset,
        position: from,
        playing: playing,
      );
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
        if (!_closed) await _service.cancelHandoff(peer);
        rethrow;
      } finally {
        _handoffInFlight = false;
      }
      _hasLoaded = true;
      _queue = tracks;
      if (!_closed) {
        _apply(reply);
        _polling ??= Timer.periodic(
          const Duration(seconds: 1),
          (_) => unawaited(_poll()),
        );
      }
    });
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

  void _apply(ZenifyConnectState reply) {
    final index = reply.index;
    if (index >= 0 && index < _queue.length) {
      final entry = _queue[index];
      if (entry.id != _lastEntryId && entry.extras?['ytid'] == reply.ytid) {
        _lastEntryId = entry.id;
        onEntryChanged(this, entry.id);
      }
    }
    if (position != reply.position) updatePosition(reply.position);
    if (duration != reply.duration) updateDuration(reply.duration);
    final next = reply.playing ? SessionState.playing : SessionState.paused;
    // The receiver can switch playing/paused while keeping the queue.
    if (stateMachine.canTransitionTo(next)) stateMachine.transitionTo(next);
  }

  Future<void> _control(ZenifyConnectCommand command, {Duration? position}) =>
      _run(() async {
        final reply = await _service.control(peer, command, position: position);
        if (!_closed) _apply(reply);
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

  @override
  Future<void> disconnect() async {
    _closed = true;
    _polling?.cancel();
    try {
      if (_pairing || _handoffInFlight) {
        await Future.wait([
          if (_pairing) _service.cancelPairing(peer),
          if (_handoffInFlight) _service.cancelHandoff(peer),
        ]);
      } else if (_hasLoaded) {
        await _commandTail;
        await _service.control(peer, ZenifyConnectCommand.stop);
      }
    } finally {
      _service.releaseOutgoingSession(peer);
      stateMachine.transitionTo(SessionState.disconnected);
    }
  }

  @override
  Future<void> loadMedia(CastMedia media) async =>
      throw UnsupportedError('Zenify Connect expects a queue');

  @override
  Future<void> setVolume(double volume) async =>
      throw UnsupportedError('Zenify Connect does not control device volume');

  @override
  Future<void> setSubtitle(CastSubtitle? subtitle) async =>
      throw UnsupportedError('Zenify Connect does not control subtitles');
}
