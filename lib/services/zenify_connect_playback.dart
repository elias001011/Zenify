import 'package:audio_service/audio_service.dart';
import 'package:just_audio/just_audio.dart' show ProcessingState;
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/cast_manager.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/services/zenify_connect_service.dart';

/// Translates authenticated Connect requests into local player operations.
class ZenifyConnectPlayback
    implements
        ZenifyConnectOptionsReceiver,
        ZenifyConnectSleepReceiver,
        ZenifyConnectQueueReceiver,
        ZenifyConnectVolumeReceiver {
  ZenifyConnectPlayback(this._handler, {ZenifyConnectService? service})
    : _service = service ?? ZenifyConnectService.instance {
    _handler.zenifyConnectOwnsQueue = _ownsQueue;
  }

  final MusifyAudioHandler _handler;
  final ZenifyConnectService _service;
  static final _videoId = RegExp(r'^[a-zA-Z0-9_-]{11}$');
  List<MediaItem>? _acceptedQueue;

  bool get canReceive =>
      remoteControlEnabled.value &&
      !offlineMode.value &&
      !CastManager.hasOutgoingConnection;

  void _checkAvailable([bool Function()? stillValid]) {
    if (!canReceive || (stillValid != null && !stillValid())) {
      throw StateError('Local playback is unavailable');
    }
  }

  bool _ownsQueue() => _service.hasIncomingSession && _matchesQueue();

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

  void _checkQueue() {
    if (_matchesQueue()) return;
    _acceptedQueue = null;
    _service.releaseReceiverSession();
    throw StateError('The receiver queue changed locally');
  }

  Map<String, dynamic> _track(Map<String, dynamic> input) {
    final id = input['ytid'];
    if (id is! String || !_videoId.hasMatch(id)) {
      throw const FormatException('A Connect track needs a YouTube video ID');
    }
    final duration = input['duration'];
    return {
      'id': id,
      'ytid': id,
      'title': _label(input['title'], id),
      'artist': _label(input['artist'], ''),
      // The cover the controller shows; an older controller sends none, and
      // hqdefault has 4:3 letterbox bars while maxresdefault is 16:9 clean.
      'highResImage':
          input['image'] as String? ??
          'https://i.ytimg.com/vi/$id/maxresdefault.jpg',
      if (duration is int && duration > 0) 'duration': duration,
    };
  }

  String _label(Object? value, String fallback) {
    if (value is! String || value.trim().isEmpty) return fallback;
    final label = value.trim();
    return label.length > 200 ? label.substring(0, 200) : label;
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
  }) async {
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
    _acceptedQueue = _handler.queue.value;
    if (options != null) {
      await setPlaybackOptions(options, stillValid: stillValid);
      _checkAvailable(stillValid);
      _checkQueue();
      if (playing) await _handler.play();
    }
    return state();
  }

  @override
  Future<ZenifyConnectState> control(
    ZenifyConnectCommand command, {
    Duration? position,
    required bool Function() stillValid,
  }) async {
    _checkAvailable(stillValid);
    _checkQueue();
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
        await _handler.seek(position);
      case ZenifyConnectCommand.stop:
        await _handler.stop();
        _acceptedQueue = null;
        return _snapshot();
    }
    return state();
  }

  @override
  Future<ZenifyConnectState> setPlaybackOptions(
    ZenifyConnectPlaybackOptions options, {
    required bool Function() stillValid,
  }) async {
    _checkAvailable(stillValid);
    _checkQueue();
    await _handler.setZenifyConnectPlaybackOptions(
      speed: options.speed,
      repeat: options.repeat,
    );
    _checkAvailable(stillValid);
    return state();
  }

  @override
  void releasePlaybackOptions() =>
      _handler.releaseZenifyConnectPlaybackOptions();

  @override
  ZenifyConnectState setSleepAtTrackEnd(
    bool enabled, {
    required bool Function() stillValid,
  }) {
    _checkAvailable(stillValid);
    _checkQueue();
    _handler.zenifyConnectSleepAtTrackEnd = enabled;
    return _snapshot();
  }

  @override
  ZenifyConnectState syncQueue({
    required List<Map<String, dynamic>> queue,
    required int index,
    required int previousIndex,
    required bool Function() stillValid,
  }) {
    _checkAvailable(stillValid);
    _checkQueue();
    if (!_handler.syncZenifyConnectQueue(
      queue.map(_track).toList(),
      index: index,
      previousIndex: previousIndex,
    )) {
      throw const ZenifyConnectException('queue_moved');
    }
    _acceptedQueue = _handler.queue.value;
    return state();
  }

  @override
  Future<ZenifyConnectState> setVolume(
    double volume, {
    required bool Function() stillValid,
  }) async {
    _checkAvailable(stillValid);
    _checkQueue();
    await _handler.setLocalVolume(volume);
    _checkAvailable(stillValid);
    return state();
  }

  @override
  ZenifyConnectState state() {
    _checkAvailable();
    _checkQueue();
    return _snapshot();
  }

  Future<void> _play() async {
    if (_handler.audioPlayer.processingState == ProcessingState.completed) {
      await _handler.seek(Duration.zero);
    }
    await _handler.play();
  }

  ZenifyConnectState _snapshot() {
    final item = _handler.mediaItem.value;
    return ZenifyConnectState(
      index: _handler.currentQueueIndex,
      position: _handler.audioPlayer.position,
      duration:
          _handler.audioPlayer.duration ?? item?.duration ?? Duration.zero,
      playing:
          !_handler.zenifyConnectQueueEnded &&
          _handler.playbackState.value.playing,
      completedTracks: _handler.zenifyConnectCompletedTracks,
      queueEnded: _handler.zenifyConnectQueueEnded,
      speed: _handler.audioPlayer.speed,
      volume: _handler.localVolume,
      ytid: item?.extras?['ytid']?.toString(),
    );
  }
}
