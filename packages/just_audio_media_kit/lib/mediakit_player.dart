library just_audio_media_kit;

import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:logging/logging.dart';
import 'package:media_kit/media_kit.dart';

import 'src/set_property.dart';
import 'src/audio_sources.dart';

/// An [AudioPlayerPlatform] which wraps `package:media_kit`'s [Player]
class MediaKitPlayer extends AudioPlayerPlatform {
  static const kErrorCode = 1;

  /// Where mpv must go for [position] inside a clip starting at
  /// [clipStart]: positions the app sees are relative to the clip, mpv's
  /// are relative to the whole file.
  @visibleForTesting
  static Duration nativePosition(Duration position, Duration? clipStart) =>
      clipStart == null ? position : position + clipStart;

  /// The clip start a seek must add: the target clip's when the seek
  /// names one, the current clip's otherwise. [Player.jump] only tells
  /// mpv to move, and the playlist index in the player state catches up
  /// through an event, so the current clip right after a jump can still
  /// be the one being left.
  @visibleForTesting
  static Duration? seekClipStart(
    List<Duration?> clipStarts,
    int? index,
    Duration? currentClipStart,
  ) =>
      index == null ? currentClipStart : clipStarts.elementAtOrNull(index);

  /// `package:media_kit`'s [Player]
  late final Player _player;

  /// The subscriptions that have to be disposed
  late final List<StreamSubscription> _streamSubscriptions;

  final _readyCompleter = Completer<void>();

  Future<void>? _preparation;
  Future<void> _namedFilterUpdates = Future.value();
  final _appliedNamedFilters = <String, String>{};

  /// Completes once the engine and its initial filters are ready.
  Future<void> ready() => _preparation ??= _prepare();

  Future<void> _prepare() async {
    await _readyCompleter.future;
    await setProperty(
      _player,
      'cache-on-disk',
      JustAudioMediaKit.diskCache ? 'yes' : 'no',
    );
    await setProperty(
      _player,
      'cache-pause-wait',
      '${JustAudioMediaKit.rebufferWait.inMilliseconds / 1000}',
    );
    for (final label in JustAudioMediaKit.namedAudioFilters.keys) {
      await syncNamedAudioFilter(label);
    }
  }

  /// Applies the latest setting after earlier mpv commands have completed.
  Future<void> syncNamedAudioFilter(String label) =>
      _namedFilterUpdates = _namedFilterUpdates.then((_) async {
        await _readyCompleter.future;
        final filter = JustAudioMediaKit.namedAudioFilter(label);
        if (filter == _appliedNamedFilters[label]) return;
        try {
          if (filter == null) {
            await command(_player, ['af', 'remove', '@$label']);
            _appliedNamedFilters.remove(label);
          } else {
            // An existing filter with the same label is replaced by mpv.
            await command(_player, ['af', 'add', '@$label:$filter']);
            _appliedNamedFilters[label] = filter;
          }
        } catch (error) {
          _logger.warning('Named audio filter "$label" unavailable', error);
        }
      });

  static final _logger = Logger('MediaKitPlayer');

  final _eventController = StreamController<PlaybackEventMessage>.broadcast();
  final _dataController = StreamController<PlayerDataMessage>.broadcast();

  ProcessingStateMessage _processingState = ProcessingStateMessage.idle;
  Duration _bufferedPosition = Duration.zero;
  Duration _position = Duration.zero;
  Duration? _duration;
  bool _playing = false;
  bool _mediaOpened = false;
  int? _errorCode;
  String? _errorMessage;
  Completer<Duration?>? _loadCompleter;
  String? _loadingUri;

  /// The index that's currently playing
  int _currentIndex = 0;

  /// [LoadRequest.initialPosition] or [seek] request before [Player.play] was called and/or finished loading.
  Duration? _setPosition;

  /// Bumped by every load and seek, so a seek still waiting for its
  /// entry to load knows when a newer command has taken the player.
  int _seekGeneration = 0;

  Media? get _currentMedia {
    var medias = _player.state.playlist.medias;
    if (medias.isEmpty) return null;
    return medias[_player.state.playlist.index];
  }

  /// The newest player, so the app can read and set mpv properties that
  /// just_audio has no API for (audio filters for a visualizer).
  static MediaKitPlayer? latest;

  /// Sets an mpv property on this player.
  Future<void> setMpvProperty(String key, String value) =>
      setProperty(_player, key, value);

  /// Reads an mpv property of this player as a string ('' when unset).
  Future<String> getMpvProperty(String key) => getProperty(_player, key);

  MediaKitPlayer(super.id) {
    latest = this;
    _player = Player(
      configuration: PlayerConfiguration(
        pitch: JustAudioMediaKit.pitch,
        protocolWhitelist: JustAudioMediaKit.protocolWhitelist,
        title: JustAudioMediaKit.title,
        bufferSize: JustAudioMediaKit.bufferSize,
        logLevel: JustAudioMediaKit.mpvLogLevel,
        ready: () => _readyCompleter.complete(),
      ),
    );

    if (JustAudioMediaKit.prefetchPlaylist) {
      setProperty(_player, 'prefetch-playlist', 'yes');
    }

    _streamSubscriptions = [
      _player.stream.duration.listen((duration) {
        if (_currentMedia?.extras?['overrideDuration'] != null) return;

        if (_setPosition != null && duration.inSeconds > 0) {
          unawaited(_player.seek(_setPosition!));
          _setPosition = null;
        }
        _updateDuration(duration);
        // Same missed-buffering race as in load(): duration arriving
        // after open() with buffering already over settles the load.
        if (_mediaOpened &&
            !_player.state.buffering &&
            duration > Duration.zero &&
            _processingState == ProcessingStateMessage.loading) {
          _processingState = ProcessingStateMessage.ready;
          if (_loadCompleter?.isCompleted != true) {
            _loadCompleter?.complete(duration);
          }
        }
        _updatePlaybackEvent();
      }),
      _player.stream.position.listen((position) {
        _position = position;
        final start = _currentMedia?.start;
        if (start != null) _position -= start;
        if (_position < Duration.zero) _position = Duration.zero;
        _updatePlaybackEvent();
      }),
      _player.stream.buffering.listen((isBuffering) {
        final start = _currentMedia?.start;
        if (!isBuffering && start != null && _bufferedPosition <= start) {
          // Not ready yet, will be triggered by _player.stream.buffer
          return;
        }
        if (_processingState == ProcessingStateMessage.loading) {
          if (!isBuffering && _mediaOpened) {
            _processingState = ProcessingStateMessage.ready;
            if (_loadCompleter?.isCompleted != true) {
              _loadCompleter?.complete(_duration);
            }
          }
        } else if (_processingState != ProcessingStateMessage.completed ||
            isBuffering) {
          _processingState = isBuffering
              ? ProcessingStateMessage.buffering
              : ProcessingStateMessage.ready;
          if (_duration == null) {
            _updateDuration(_player.state.duration);
          }
        }
        _errorCode = null;
        _errorMessage = null;
        _updatePlaybackEvent();
      }),
      _player.stream.buffer.listen((buffer) {
        _bufferedPosition = buffer;
        // Detect ready for clipping audio source
        final start = _currentMedia?.start;
        if (!_player.state.buffering &&
            _mediaOpened &&
            start != null &&
            _bufferedPosition > start) {
          _processingState = ProcessingStateMessage.ready;
          if (_loadCompleter?.isCompleted != true) {
            _loadCompleter?.complete(_duration);
          }
        }
        _updatePlaybackEvent();
      }),
      _player.stream.volume.listen((volume) {
        _dataController.add(PlayerDataMessage(volume: volume / 100.0));
      }),
      _player.stream.completed.listen((completed) {
        if (completed &&
            // is at the end of the [Playlist]
            _currentIndex == _player.state.playlist.medias.length - 1 &&
            // is not looping (technically this shouldn't be fired if the player is looping)
            _player.state.playlistMode == PlaylistMode.none) {
          _bufferedPosition = _position = Duration.zero;
          _processingState = ProcessingStateMessage.completed;
        } else if (!completed &&
            _mediaOpened &&
            _processingState == ProcessingStateMessage.completed) {
          // Seeking back into the open track leaves EOF without reloading it.
          _processingState = ProcessingStateMessage.ready;
        }
        _errorCode = null;
        _errorMessage = null;

        _updatePlaybackEvent();
      }),
      _player.stream.error.listen((error) {
        final errorUri = RegExp(r'Failed to open (.*)\.').firstMatch(error)?[1];
        final uri = _loadingUri ?? _currentMedia?.uri;
        if (errorUri == null || _mediaPath(errorUri) == _mediaPath(uri)) {
          _processingState = ProcessingStateMessage.idle;
          _errorCode = kErrorCode;
          _errorMessage = error;
          final loading = _loadCompleter;
          if (loading != null && !loading.isCompleted) {
            loading.completeError(
              PlatformException(code: '$kErrorCode', message: error),
            );
          }
          _updatePlaybackEvent();
        }
        _logger.severe('ERROR OCCURRED: $error');
      }),
      _player.stream.playlist.listen((playlist) {
        if (_currentIndex != playlist.index) {
          _bufferedPosition = _position = Duration.zero;
          _currentIndex = playlist.index;
        }
        _duration = _currentMedia?.extras?['overrideDuration'];
        _updatePlaybackEvent();
      }),
      _player.stream.playlistMode.listen((playlistMode) {
        _dataController.add(
          PlayerDataMessage(loopMode: _playlistModeToLoopMode(playlistMode)),
        );
      }),
      _player.stream.pitch.listen((pitch) {
        _dataController.add(PlayerDataMessage(pitch: pitch));
      }),
      _player.stream.rate.listen((rate) {
        _dataController.add(PlayerDataMessage(speed: rate));
      }),
      _player.stream.log.listen((event) {
        // ignore: avoid_print
        print("MPV: [${event.level}] ${event.prefix}: ${event.text}");
      }),
    ];
  }

  static String? _mediaPath(String? source) {
    final uri = source == null ? null : Uri.tryParse(source);
    return uri != null && uri.isScheme('file') ? uri.toFilePath() : source;
  }

  void _updateDuration(Duration duration) {
    final start = _currentMedia?.start;
    final end = _currentMedia?.end;
    if (end != null) duration = end;
    if (start != null) duration -= start;
    _duration = duration;
  }

  PlaylistMode _loopModeToPlaylistMode(LoopModeMessage loopMode) {
    return switch (loopMode) {
      LoopModeMessage.off => PlaylistMode.none,
      LoopModeMessage.one => PlaylistMode.single,
      LoopModeMessage.all => PlaylistMode.loop,
    };
  }

  LoopModeMessage _playlistModeToLoopMode(PlaylistMode playlistMode) {
    return switch (playlistMode) {
      PlaylistMode.none => LoopModeMessage.off,
      PlaylistMode.single => LoopModeMessage.one,
      PlaylistMode.loop => LoopModeMessage.all,
    };
  }

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream =>
      _eventController.stream;

  @override
  Stream<PlayerDataMessage> get playerDataMessageStream =>
      _dataController.stream;

  /// Updates the playback event
  void _updatePlaybackEvent() {
    _eventController.add(
      PlaybackEventMessage(
        processingState: _processingState,
        updateTime: DateTime.now(),
        updatePosition: _position,
        bufferedPosition: _bufferedPosition,
        duration: _duration,
        icyMetadata: null,
        currentIndex: _currentIndex,
        androidAudioSessionId: null,
        errorCode: _errorCode,
        errorMessage: _errorMessage,
      ),
    );
  }

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    _logger.finest('load(${request.toMap()})');
    final index = request.initialIndex ?? 0;
    final playable = Playlist(
      flattenAudioSource(request.audioSourceMessage)
          .map(audioSourceToMedia)
          .toList(),
      index: index,
    );
    _interruptLoad();
    _mediaOpened = false;
    _setPosition = null;
    _seekGeneration++;
    final loading = _loadCompleter = Completer<Duration?>();
    _loadingUri = playable.medias.elementAtOrNull(index)?.uri;
    _currentIndex = index;
    _bufferedPosition = Duration.zero;
    _position = Duration.zero;
    _duration = null;
    _processingState = ProcessingStateMessage.loading;
    _errorCode = null;
    _errorMessage = null;
    _updatePlaybackEvent();

    try {
      final opening = _player.open(playable, play: _playing).then((_) {
        if (!identical(_loadCompleter, loading) || loading.isCompleted) return;
        _mediaOpened = true;
        if (request.initialPosition != null) {
          _position = request.initialPosition!;
          // _setPosition is handed to mpv as-is, so it needs the clip
          // start the app-relative position leaves out, like seek does.
          _setPosition = nativePosition(
            _position,
            playable.medias.elementAtOrNull(index)?.start,
          );
        }
        // A short local file can finish buffering before open() returns;
        // that event was ignored above, so settle the load here instead
        // of waiting for a buffering change that may never come again.
        if (!_player.state.buffering &&
            _player.state.duration > Duration.zero) {
          _processingState = ProcessingStateMessage.ready;
          loading.complete(_duration ?? _player.state.duration);
        }
        _updatePlaybackEvent();
      });
      // A native error or interruption can arrive before open() returns.
      await Future.any<void>([opening, loading.future.then<void>((_) {})]);
      return LoadResponse(duration: await loading.future);
    } finally {
      if (identical(_loadCompleter, loading)) {
        _loadCompleter = null;
        _loadingUri = null;
      }
    }
  }

  void _interruptLoad() {
    final pending = _loadCompleter;
    _loadCompleter = null;
    _loadingUri = null;
    if (pending != null && !pending.isCompleted) {
      pending.completeError(
        PlatformException(code: 'abort', message: 'Loading interrupted'),
      );
    }
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async {
    _playing = true;
    if (_mediaOpened) {
      await _player.play();
    }
    return PlayResponse();
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    _playing = false;
    if (_mediaOpened) {
      await _player.pause();
    }
    return PauseResponse();
  }

  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest request) {
    return _player
        .setVolume(request.volume * 100.0)
        .then((value) => SetVolumeResponse());
  }

  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest request) {
    return _player.setRate(request.speed).then((_) => SetSpeedResponse());
  }

  @override
  Future<SetPitchResponse> setPitch(SetPitchRequest request) =>
      _player.setPitch(request.pitch).then((_) => SetPitchResponse());

  @override
  Future<SetLoopModeResponse> setLoopMode(SetLoopModeRequest request) async {
    await _player.setPlaylistMode(_loopModeToPlaylistMode(request.loopMode));
    return SetLoopModeResponse();
  }

  @override
  Future<SetShuffleModeResponse> setShuffleMode(
    SetShuffleModeRequest request,
  ) async {
    bool shuffling = request.shuffleMode != ShuffleModeMessage.none;
    await _player.setShuffle(shuffling);

    _dataController.add(
      PlayerDataMessage(
        shuffleMode:
            shuffling ? ShuffleModeMessage.all : ShuffleModeMessage.none,
      ),
    );
    return SetShuffleModeResponse();
  }

  /// Waits until mpv can seek the entry a jump landed on. The jump only
  /// sets `playlist-pos`; the entry then loads, and a seek issued while
  /// it does is rejected by mpv and lost, leaving playback at the
  /// clip's start. `seekable` is unavailable for exactly that window.
  /// Returns false when a newer load or seek took the player, or the
  /// entry is still loading after the wait.
  Future<bool> _waitUntilSeekable(int? index, int generation) async {
    if (!_mediaOpened || _player.platform is! NativePlayer) return true;
    final deadline = DateTime.now().add(const Duration(seconds: 15));
    while (true) {
      if (generation != _seekGeneration) return false;
      final seekable = await getProperty(_player, 'seekable');
      final atIndex = index == null ||
          await getProperty(_player, 'playlist-pos') == '$index';
      // 'no' is a loaded entry that cannot seek (a live stream): let
      // the seek go and be ignored, as before, instead of waiting.
      if (atIndex && (seekable == 'yes' || seekable == 'no')) return true;
      if (DateTime.now().isAfter(deadline)) return false;
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    _logger.finest('seek(${request.toMap()})');
    final generation = ++_seekGeneration;
    if (request.index != null) {
      await _player.jump(request.index!);
      if (!_playing) await _player.pause();
    }

    final position = request.position;
    if (position != null) {
      _position = position;

      final target = nativePosition(
        position,
        seekClipStart(
          [for (final media in _player.state.playlist.medias) media.start],
          request.index,
          _currentMedia?.start,
        ),
      );
      if (!await _waitUntilSeekable(request.index, generation)) {
        if (generation != _seekGeneration) return SeekResponse();
        // Still loading: hand the target to the duration listener,
        // which seeks once the entry reports one.
        _setPosition = target;
      } else if (_player.state.duration.inSeconds > 0) {
        await _player.seek(target);
      } else {
        _setPosition = target;
      }
    } else {
      _position = Duration.zero;
    }

    // reset position on seek
    _updatePlaybackEvent();
    return SeekResponse();
  }

  @override
  Future<ConcatenatingInsertAllResponse> concatenatingInsertAll(
    ConcatenatingInsertAllRequest request,
  ) async {
    // _logger.fine('concatenatingInsertAll(${request.toMap()})');
    for (final source in request.children.expand(flattenAudioSource)) {
      await _player.add(audioSourceToMedia(source));

      final length = _player.state.playlist.medias.length;

      if (length == 0 || length == 1) continue;

      if (request.index < (length - 1) && request.index >= 0) {
        await _player.move(length, request.index);
      }
    }

    return ConcatenatingInsertAllResponse();
  }

  @override
  Future<ConcatenatingRemoveRangeResponse> concatenatingRemoveRange(
    ConcatenatingRemoveRangeRequest request,
  ) async {
    for (var i = request.startIndex; i < request.endIndex; i++) {
      await _player.remove(request.startIndex);
    }

    return ConcatenatingRemoveRangeResponse();
  }

  @override
  Future<ConcatenatingMoveResponse> concatenatingMove(
    ConcatenatingMoveRequest request,
  ) {
    return _player
        .move(
          request.currentIndex,
          // not sure why, but apparently there's an underlying difference between just_audio's move implementation
          // and media_kit, so let's fix it
          request.currentIndex > request.newIndex
              ? request.newIndex
              : request.newIndex + 1,
        )
        .then((_) => ConcatenatingMoveResponse());
  }

  /// Release the resources used by this player.
  Future<void> release() async {
    if (identical(latest, this)) latest = null;
    _logger.info('releasing player resources');
    _interruptLoad();
    _mediaOpened = false;
    _seekGeneration++;
    await _player.dispose();
    // cancel all stream subscriptions
    for (final StreamSubscription subscription in _streamSubscriptions) {
      unawaited(subscription.cancel());
    }
    _streamSubscriptions.clear();
  }
}
