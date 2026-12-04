import 'package:audio_service/audio_service.dart';
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/cast_manager.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/services/zenify_connect_service.dart';

/// Translates authenticated Connect requests into local player operations.
class ZenifyConnectPlayback implements ZenifyConnectReceiver {
  ZenifyConnectPlayback(this._handler);

  final MusifyAudioHandler _handler;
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

  void _checkQueue() {
    final accepted = _acceptedQueue;
    final current = _handler.queue.value;
    if (identical(accepted, current)) return;
    if (accepted != null && accepted.length == current.length) {
      var i = 0;
      while (i < accepted.length && accepted[i].id == current[i].id) {
        i++;
      }
      if (i == accepted.length) {
        _acceptedQueue = current;
        return;
      }
    }
    _acceptedQueue = null;
    ZenifyConnectService.instance.releaseReceiverSession();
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
      'highResImage': 'https://i.ytimg.com/vi/$id/hqdefault.jpg',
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
  }) async {
    _checkAvailable(stillValid);
    if (updating) _checkQueue();
    final loaded = await _handler.loadZenifyConnectQueue(
      queue.map(_track).toList(),
      index: index,
      position: position,
      playing: playing,
      stillValid: stillValid,
    );
    if (!loaded) throw StateError('The receiver could not load this queue');
    _checkAvailable(stillValid);
    _acceptedQueue = _handler.queue.value;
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
          await _handler.play();
        }
      case ZenifyConnectCommand.play:
        await _handler.play();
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
  ZenifyConnectState state() {
    _checkAvailable();
    _checkQueue();
    return _snapshot();
  }

  ZenifyConnectState _snapshot() {
    final item = _handler.mediaItem.value;
    return ZenifyConnectState(
      index: _handler.currentQueueIndex,
      position: _handler.audioPlayer.position,
      duration:
          _handler.audioPlayer.duration ?? item?.duration ?? Duration.zero,
      playing: _handler.playbackState.value.playing,
      ytid: item?.extras?['ytid']?.toString(),
    );
  }
}
