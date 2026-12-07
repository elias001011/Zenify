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
    this.onTrackCompleted,
    this.onVolumeChanged,
    this._speed = 1,
    this._repeat = AudioServiceRepeatMode.none,
  }) : super(deviceFor(peer));

  final ZenifyConnectPeer peer;
  final void Function(ZenifyConnectCastSession, String) onEntryChanged;
  final void Function(ZenifyConnectCastSession, {required bool queueEnded})?
  onTrackCompleted;
  final void Function(ZenifyConnectCastSession, double)? onVolumeChanged;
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
  List<MediaItem> _sourceQueue = const [];
  String? _lastEntryId;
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

  (List<MediaItem>, int) _queueWindow(
    List<MediaItem> source,
    MediaItem current,
  ) {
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
    return (tracks, index - offset);
  }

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

  List<Map<String, dynamic>> _encodeQueue(List<MediaItem> tracks) => [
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

  Future<void> loadQueue(
    List<MediaItem> source,
    MediaItem current, {
    required Duration from,
    required bool playing,
  }) {
    final (tracks, index) = _queueWindow(source, current);
    return _run(() async {
      stateMachine.transitionTo(SessionState.loading);
      final queue = _encodeQueue(tracks);
      Future<ZenifyConnectState> send() => _service.play(
        peer,
        queue: queue,
        index: index,
        position: from,
        playing: playing,
        options: (speed: _speed, repeat: _repeat),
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
      _sourceQueue = source;
      if (!_closed) {
        _apply(reply);
        _polling ??= Timer.periodic(
          const Duration(seconds: 1),
          (_) => unawaited(_poll()),
        );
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
      final (tracks, index) = _queueWindow(source, current);
      if (_sameEntries(_queue, tracks)) {
        _sourceQueue = source;
        return;
      }
      final previousIndex = _queue.indexWhere((item) => item.id == current.id);
      if (previousIndex < 0) return;
      try {
        final reply = await _service.syncQueue(
          peer,
          queue: _encodeQueue(tracks),
          index: index,
          previousIndex: previousIndex,
        );
        if (!_closed) {
          _queue = tracks;
          _sourceQueue = source;
          _apply(reply);
        }
      } on ZenifyConnectException catch (error) {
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

  void _apply(ZenifyConnectState reply) {
    final previousCompleted = _completedTracks;
    final reachedEnd = reply.queueEnded && !queueEnded;
    _completedTracks = reply.completedTracks;
    queueEnded = reply.queueEnded;
    _receiverSpeed = reply.speed;
    if (reply.volume case final vol?) {
      if (_receiverVolume != vol) {
        _receiverVolume = vol;
        onVolumeChanged?.call(this, vol);
      }
    }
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
    if (reachedEnd ||
        (previousCompleted != null &&
            reply.completedTracks != previousCompleted)) {
      onTrackCompleted?.call(this, queueEnded: reachedEnd);
    }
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

  Future<void> setPlaybackOptions({
    double? speed,
    AudioServiceRepeatMode? repeat,
  }) {
    if (speed != null) _speed = speed;
    if (repeat != null) _repeat = repeat;
    return _run(() async {
      // Older v1 receivers omit speed from their state.
      if (_receiverSpeed == null) return;
      final reply = await _service.setPlaybackOptions(peer, (
        speed: speed,
        repeat: repeat,
      ));
      if (!_closed) _apply(reply);
    });
  }

  Future<void> setSleepAtTrackEnd(bool enabled) {
    if (_completedTracks == null) return Future.value();
    return _run(() async {
      final reply = await _service.setSleepAtTrackEnd(peer, enabled);
      if (!_closed) _apply(reply);
    });
  }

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

  /// Asks the receiver to take over as controller and cast back here.
  /// Keeps this session alive if the receiver rejects the swap (e.g. older
  /// receiver or transient error).
  Future<void> swap() async {
    _polling?.cancel();
    _polling = null;
    try {
      await _commandTail;
      await _service.swap(peer);
      _closed = true;
      _service.releaseOutgoingSession(peer);
      stateMachine.transitionTo(SessionState.disconnected);
    } catch (_) {
      if (!_closed && _hasLoaded) {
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
    _polling?.cancel();
    _service.releaseOutgoingSession(peer);
    stateMachine.transitionTo(SessionState.disconnected);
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
          final reply = await _service.setVolume(peer, target);
          if (!_closed && _pendingVolume == null) _apply(reply);
        }
      } finally {
        _volumeSendScheduled = false;
      }
    });
  }

  @override
  Future<void> setSubtitle(CastSubtitle? subtitle) async =>
      throw UnsupportedError('Zenify Connect does not control subtitles');
}
