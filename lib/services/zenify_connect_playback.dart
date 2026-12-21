import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:just_audio/just_audio.dart' show ProcessingState;
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/cast_manager.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/services/zenify_connect_cast_session.dart';
import 'package:musify/services/zenify_connect_service.dart';

/// Translates authenticated Connect requests into local player operations and
/// pushes live local changes (play/pause, seek, volume, track or queue changes)
/// back to the connected peer over the WebSocket link.
class ZenifyConnectPlayback
    implements
        ZenifyConnectOptionsReceiver,
        ZenifyConnectSleepReceiver,
        ZenifyConnectQueueReceiver,
        ZenifyConnectVolumeReceiver {
  ZenifyConnectPlayback(this._handler, {ZenifyConnectService? service})
    : _service = service ?? ZenifyConnectService.instance {
    _handler.zenifyConnectOwnsQueue = _ownsQueue;
    _service.incomingController.addListener(_onIncomingSessionChanged);
    _service.incomingLinkActive.addListener(_onIncomingLinkChanged);
    _onIncomingSessionChanged();
  }

  final MusifyAudioHandler _handler;
  final ZenifyConnectService _service;
  static final _videoId = RegExp(r'^[a-zA-Z0-9_-]{11}$');
  List<MediaItem>? _acceptedQueue;
  List<String> _windowEntryIds = const [];
  int _queueVersion = 0;
  bool _queueDirty = false;
  int _applyingRemoteDepth = 0;
  List<StreamSubscription<dynamic>> _subscriptions = [];
  Timer? _driftTimer;
  Timer? _pushDebounce;
  bool _pendingQueuePush = false;

  bool get canReceive =>
      remoteControlEnabled.value &&
      !offlineMode.value &&
      !CastManager.hasOutgoingConnection;

  void dispose() {
    _service.incomingController.removeListener(_onIncomingSessionChanged);
    _service.incomingLinkActive.removeListener(_onIncomingLinkChanged);
    _detachListeners();
  }

  void _onIncomingSessionChanged() {
    if (_service.incomingController.value != null) {
      _attachListeners();
    } else {
      _queueDirty = false;
      _windowEntryIds = const [];
      _detachListeners();
    }
  }

  void _onIncomingLinkChanged() {
    _syncDriftTimer();
  }

  void _attachListeners() {
    if (_subscriptions.isNotEmpty) return;
    _subscriptions = [
      _handler.playbackState.skip(1).listen((_) => _schedulePush()),
      _handler.mediaItem.skip(1).listen((_) => _onLocalQueueOrItemChanged()),
      _handler.queue.skip(1).listen((_) => _onLocalQueueOrItemChanged()),
      _handler.audioPlayer.durationStream
          .skip(1)
          .listen((_) => _schedulePush()),
      _handler.audioPlayer.speedStream.skip(1).listen((_) => _schedulePush()),
      _handler.volumeStream.skip(1).listen((_) => _schedulePush()),
    ];
    _syncDriftTimer();
  }

  void _detachListeners() {
    _pushDebounce?.cancel();
    _pushDebounce = null;
    _pendingQueuePush = false;
    _driftTimer?.cancel();
    _driftTimer = null;
    for (final sub in _subscriptions) {
      unawaited(sub.cancel());
    }
    _subscriptions = [];
  }

  void _syncDriftTimer() {
    final shouldRun =
        _service.hasLiveIncomingLink &&
        _handler.playbackState.value.playing &&
        !_handler.zenifyConnectQueueEnded;
    if (shouldRun) {
      _driftTimer ??= Timer.periodic(
        const Duration(seconds: 15),
        (_) => _pushNow(includeQueue: false),
      );
    } else {
      _driftTimer?.cancel();
      _driftTimer = null;
    }
  }

  void _onLocalQueueOrItemChanged() {
    if (_applyingRemoteDepth > 0 || !_service.hasIncomingSession) return;
    final current = _handler.mediaItem.value;
    if (current != null && !ZenifyConnectCastSession.supports(current)) {
      // Live radio and local files cannot be mirrored over Connect.
      _acceptedQueue = null;
      _windowEntryIds = const [];
      _queueDirty = false;
      _service.releaseReceiverSession(endedReason: 'stopped');
      return;
    }
    final queueChanged = !_matchesQueue();
    if (!_service.hasLiveIncomingLink) {
      if (queueChanged) _queueDirty = true;
      return;
    }
    if (queueChanged && current != null) {
      _acceptedQueue = _handler.queue.value;
      _queueVersion++;
      _queueDirty = false;
      _schedulePush(includeQueue: true);
    } else {
      _schedulePush();
    }
  }

  void _schedulePush({bool includeQueue = false}) {
    if (_applyingRemoteDepth > 0 || !_service.hasLiveIncomingLink) return;
    _syncDriftTimer();
    _pendingQueuePush |= includeQueue;
    _pushDebounce?.cancel();
    _pushDebounce = Timer(const Duration(milliseconds: 60), () {
      final sendQueue = _pendingQueuePush;
      _pendingQueuePush = false;
      _pushNow(includeQueue: sendQueue);
    });
  }

  void _pushNow({required bool includeQueue}) {
    _syncDriftTimer();
    if (!_service.hasLiveIncomingLink) return;
    try {
      _service.pushReceiverState(_snapshot(includeQueue: includeQueue));
    } on Object {
      // Ignore transient snapshot errors while a local track is swapping.
    }
  }

  Future<T> _runRemote<T>(Future<T> Function() action) async {
    _applyingRemoteDepth++;
    try {
      return await action();
    } finally {
      // BehaviorSubject notifications are delivered asynchronously in a
      // microtask; release the guard after those echoes fire.
      scheduleMicrotask(() {
        _applyingRemoteDepth--;
        _syncDriftTimer();
      });
    }
  }

  T _runRemoteSync<T>(T Function() action) {
    _applyingRemoteDepth++;
    try {
      return action();
    } finally {
      scheduleMicrotask(() {
        _applyingRemoteDepth--;
        _syncDriftTimer();
      });
    }
  }

  void _checkAvailable([bool Function()? stillValid]) {
    if (!canReceive || (stillValid != null && !stillValid())) {
      throw StateError('Local playback is unavailable');
    }
  }

  bool _ownsQueue() =>
      _service.hasIncomingSession &&
      (_service.hasLiveIncomingLink || _matchesQueue());

  bool _matchesQueue() {
    final accepted = _acceptedQueue;
    final current = _handler.queue.value;
    if (accepted == null || accepted.length != current.length) return false;
    if (!identical(accepted, current)) {
      for (var i = 0; i < accepted.length; i++) {
        if (accepted[i].id != current[i].id) return false;
      }
      _acceptedQueue = current;
    }
    return _handler.mediaItem.value?.id ==
        current.elementAtOrNull(_handler.currentQueueIndex)?.id;
  }

  /// Validates queue ownership. Returns `true` if a live WebSocket receiver
  /// absorbed a local queue change that must be pushed to the controller.
  bool _checkQueue() {
    if (_matchesQueue()) {
      final dirty = _queueDirty;
      _queueDirty = false;
      return dirty;
    }
    // On a live bidirectional WebSocket session, local track/queue changes on
    // the receiver stay synchronized instead of disconnecting Connect.
    final item = _handler.mediaItem.value;
    if (_service.hasLiveIncomingLink &&
        item != null &&
        ZenifyConnectCastSession.supports(item)) {
      _acceptedQueue = _handler.queue.value;
      _queueVersion++;
      _queueDirty = false;
      return true;
    }
    _acceptedQueue = null;
    _windowEntryIds = const [];
    _queueDirty = false;
    _service.releaseReceiverSession(endedReason: 'stopped');
    throw StateError('The receiver queue changed locally');
  }

  Map<String, dynamic> _track(Map<String, dynamic> input) {
    final id = input['ytid'];
    if (id is! String || !_videoId.hasMatch(id)) {
      throw const FormatException('A Connect track needs a YouTube video ID');
    }
    final duration = input['duration'];
    final album = _label(input['album'], '');
    return {
      'id': id,
      'ytid': id,
      'title': _label(input['title'], id),
      'artist': _label(input['artist'], ''),
      if (album.isNotEmpty) 'album': album,
      // The cover the controller shows; an older controller sends none, and
      // mqdefault exists for every video and has no letterbox bars.
      'highResImage':
          input['image'] as String? ??
          'https://i.ytimg.com/vi/$id/mqdefault.jpg',
      if (duration is int && duration > 0) 'duration': duration,
    };
  }

  String _label(Object? value, String fallback) {
    if (value is! String || value.trim().isEmpty) return fallback;
    final label = value.trim();
    return label.length > 200 ? label.substring(0, 200) : label;
  }

  void _syncAcceptedWindow() {
    final current = _handler.queue.value;
    _acceptedQueue = current;
    _windowEntryIds = [for (final item in current) item.id];
  }

  @override
  Future<ZenifyConnectState> play({
    required List<Map<String, dynamic>> queue,
    required int index,
    required Duration position,
    required bool playing,
    required bool updating,
    required bool Function() stillValid,
    ZenifyConnectPlaybackOptions? options,
  }) => _runRemote(() async {
    _checkAvailable(stillValid);
    if (updating) _checkQueue();
    final loaded = await _handler.loadZenifyConnectQueue(
      queue.map(_track).toList(),
      index: index,
      position: position,
      playing: playing && options == null,
      stillValid: stillValid,
    );
    if (!loaded) throw StateError('The receiver could not load this queue');
    _checkAvailable(stillValid);
    if (!updating) _handler.zenifyConnectSleepAtTrackEnd = false;
    _syncAcceptedWindow();
    _queueDirty = false;
    if (options != null) {
      await setPlaybackOptions(options, stillValid: stillValid);
      _checkAvailable(stillValid);
      _checkQueue();
      if (playing) await _handler.play();
    }
    return state();
  });

  @override
  Future<ZenifyConnectState> control(
    ZenifyConnectCommand command, {
    Duration? position,
    required bool Function() stillValid,
  }) => _runRemote(() async {
    _checkAvailable(stillValid);
    final queueChanged = _checkQueue();
    switch (command) {
      case ZenifyConnectCommand.togglePlay:
        if (_handler.playbackState.value.playing) {
          await _handler.pause();
        } else {
          await _play();
        }
      case ZenifyConnectCommand.play:
        await _play();
      case ZenifyConnectCommand.pause:
        await _handler.pause();
      case ZenifyConnectCommand.skipNext:
        if (!await _handler.stepZenifyConnectQueue(1, stillValid: stillValid)) {
          throw StateError('The receiver could not load the next track');
        }
      case ZenifyConnectCommand.skipPrevious:
        if (!await _handler.stepZenifyConnectQueue(
          -1,
          stillValid: stillValid,
        )) {
          throw StateError('The receiver could not load the previous track');
        }
      case ZenifyConnectCommand.seek:
        if (position == null) throw const FormatException('Missing position');
        // Connect times are whole-song time; SponsorBlock clips here
        // have positions of their own.
        await _handler.seekWholeSong(position);
      case ZenifyConnectCommand.stop:
        await _handler.stop();
        _acceptedQueue = null;
        _windowEntryIds = const [];
        _queueDirty = false;
        return _snapshot();
    }
    return _snapshot(includeQueue: queueChanged);
  });

  @override
  Future<ZenifyConnectState> setPlaybackOptions(
    ZenifyConnectPlaybackOptions options, {
    required bool Function() stillValid,
  }) => _runRemote(() async {
    _checkAvailable(stillValid);
    final queueChanged = _checkQueue();
    await _handler.setZenifyConnectPlaybackOptions(
      speed: options.speed,
      repeat: options.repeat,
    );
    _checkAvailable(stillValid);
    return _snapshot(includeQueue: queueChanged);
  });

  @override
  void releasePlaybackOptions() =>
      _handler.releaseZenifyConnectPlaybackOptions();

  @override
  ZenifyConnectState setSleepAtTrackEnd(
    bool enabled, {
    required bool Function() stillValid,
  }) => _runRemoteSync(() {
    _checkAvailable(stillValid);
    final queueChanged = _checkQueue();
    _handler.zenifyConnectSleepAtTrackEnd = enabled;
    return _snapshot(includeQueue: queueChanged);
  });

  @override
  ZenifyConnectState syncQueue({
    required List<Map<String, dynamic>> queue,
    required int index,
    required int previousIndex,
    required bool Function() stillValid,
  }) => _runRemoteSync(() {
    _checkAvailable(stillValid);
    _checkQueue();
    if (!_handler.syncZenifyConnectQueue(
      queue.map(_track).toList(),
      index: index,
      previousIndex: previousIndex,
    )) {
      throw const ZenifyConnectException('queue_moved');
    }
    _syncAcceptedWindow();
    _queueDirty = false;
    return _snapshot();
  });

  @override
  Future<ZenifyConnectState> setVolume(
    double volume, {
    required bool Function() stillValid,
  }) => _runRemote(() async {
    _checkAvailable(stillValid);
    final queueChanged = _checkQueue();
    await _handler.setLocalVolume(volume);
    _checkAvailable(stillValid);
    return _snapshot(includeQueue: queueChanged);
  });

  @override
  ZenifyConnectState state() {
    _checkAvailable();
    final queueChanged = _checkQueue();
    return _snapshot(includeQueue: queueChanged);
  }

  Future<void> _play() async {
    if (_handler.audioPlayer.processingState == ProcessingState.completed) {
      await _handler.seekWholeSong(Duration.zero);
    }
    await _handler.play();
  }

  ZenifyConnectState _snapshot({bool includeQueue = false}) {
    final item = _handler.mediaItem.value;
    List<Map<String, dynamic>>? encodedQueue;
    var index = _handler.currentQueueIndex;
    var shouldIncludeQueue = includeQueue;

    if (!shouldIncludeQueue && item != null && _windowEntryIds.isNotEmpty) {
      final mapped = _windowEntryIds.indexOf(item.id);
      if (mapped >= 0 && mapped < ZenifyConnectService.maxQueueItems) {
        index = mapped;
      } else if (_service.hasLiveIncomingLink &&
          ZenifyConnectCastSession.supports(item)) {
        // Track moved outside the last mirrored window: push a fresh window.
        shouldIncludeQueue = true;
        _queueVersion++;
      } else if (index >= ZenifyConnectService.maxQueueItems) {
        index = -1;
      }
    } else if (!shouldIncludeQueue &&
        index >= ZenifyConnectService.maxQueueItems) {
      if (_service.hasLiveIncomingLink &&
          item != null &&
          ZenifyConnectCastSession.supports(item)) {
        shouldIncludeQueue = true;
        _queueVersion++;
      } else {
        index = -1;
      }
    }

    if (shouldIncludeQueue &&
        item != null &&
        ZenifyConnectCastSession.supports(item)) {
      final (tracks, relativeIndex) = ZenifyConnectCastSession.queueWindowItems(
        _handler.queue.value,
        item,
      );
      _windowEntryIds = [for (final track in tracks) track.id];
      encodedQueue = ZenifyConnectCastSession.encodeQueueItems(tracks);
      index = relativeIndex;
    }

    final sourceSynced = _handler.isCurrentSourceSynced;
    // Whole-song time, matching what the controller sends: the player
    // reports positions inside a SponsorBlock clip alone.
    final position = sourceSynced ? _handler.wholeSongPosition : Duration.zero;
    final duration = sourceSynced
        ? _handler.wholeSongDuration
        : (item?.duration ?? Duration.zero);

    return ZenifyConnectState(
      index: index,
      position: position,
      duration: duration,
      playing:
          !_handler.zenifyConnectQueueEnded &&
          _handler.playbackState.value.playing,
      completedTracks: _handler.zenifyConnectCompletedTracks,
      queueEnded: _handler.zenifyConnectQueueEnded,
      speed: _handler.audioPlayer.speed,
      volume: _handler.localVolume,
      ytid: item?.extras?['ytid']?.toString(),
      queue: encodedQueue,
      queueVersion: shouldIncludeQueue ? _queueVersion : null,
    );
  }
}
