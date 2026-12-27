import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:musify/main.dart' show audioHandler;
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/common_services.dart' show userOfflineSongs;
import 'package:musify/services/settings_manager.dart';

import 'support/app_harness.dart';

/// A player that plays nothing: the test ends songs, refuses loads, holds
/// a load open and reads back what the handler asked for and published.
/// What the handler publishes is what the notification shows; the app
/// reads the same state, so the two only diverge when a terminal state
/// is published wrong (or not at all).
class _Platform extends JustAudioPlatform {
  _Player? current;
  final log = <String>[];
  int failNextLoads = 0;
  bool holdNextLoad = false;
  Completer<void>? heldLoad;
  static const length = Duration(seconds: 309);

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async =>
      current = _Player(this, request.id);

  @override
  Future<DisposePlayerResponse> disposePlayer(
    DisposePlayerRequest request,
  ) async => DisposePlayerResponse();

  void emit(Duration position, ProcessingStateMessage state) =>
      current!.emit(position, state);
}

class _Player extends AudioPlayerPlatform {
  _Player(this.platform, super.id);

  final _Platform platform;
  final _events = StreamController<PlaybackEventMessage>.broadcast();
  Completer<void>? _playing;
  Duration _lastPosition = Duration.zero;
  ProcessingStateMessage _lastState = ProcessingStateMessage.idle;

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;

  void emit(Duration position, ProcessingStateMessage state) {
    _lastPosition = position;
    _lastState = state;
    _events.add(
      PlaybackEventMessage(
        processingState: state,
        updateTime: DateTime.now(),
        updatePosition: position,
        bufferedPosition: _Platform.length,
        duration: _Platform.length,
        icyMetadata: null,
        currentIndex: 0,
        androidAudioSessionId: null,
      ),
    );
  }

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    platform.log.add('load');
    if (platform.holdNextLoad) {
      platform.holdNextLoad = false;
      emit(Duration.zero, ProcessingStateMessage.loading);
      await (platform.heldLoad = Completer<void>()).future;
    }
    if (platform.failNextLoads > 0) {
      platform.failNextLoads--;
      emit(Duration.zero, ProcessingStateMessage.idle);
      throw PlatformException(code: '0', message: 'Source error');
    }
    emit(
      request.initialPosition ?? Duration.zero,
      ProcessingStateMessage.ready,
    );
    return LoadResponse(duration: _Platform.length);
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async {
    platform.log.add('play');
    _playing = Completer<void>();
    await _playing!.future;
    return PlayResponse();
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    platform.log.add('pause');
    // As the real player does: pausing reports the song it still holds,
    // at the place it stopped, before the next song's source is resolved.
    emit(_lastPosition, _lastState);
    if (_playing case final pending? when !pending.isCompleted) {
      pending.complete();
    }
    return PauseResponse();
  }

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    platform.log.add('seek:${request.position?.inSeconds}');
    emit(request.position ?? Duration.zero, ProcessingStateMessage.ready);
    return SeekResponse();
  }

  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest request) async =>
      SetVolumeResponse();

  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest request) async =>
      SetSpeedResponse();

  @override
  Future<SetLoopModeResponse> setLoopMode(SetLoopModeRequest request) async =>
      SetLoopModeResponse();

  @override
  Future<SetShuffleModeResponse> setShuffleMode(
    SetShuffleModeRequest request,
  ) async => SetShuffleModeResponse();

  @override
  Future<DisposeResponse> dispose(DisposeRequest request) async {
    if (_playing case final pending? when !pending.isCompleted) {
      pending.complete();
    }
    return DisposeResponse();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useAppSettings(inMemory: true);

  late _Platform platform;
  late MusifyAudioHandler handler;
  late JustAudioPlatform previousPlatform;

  Future<void> settle() => pumpEventQueue(times: 100);

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    previousPlatform = JustAudioPlatform.instance;
    JustAudioPlatform.instance = platform = _Platform();
    songFadeSeconds.value = 0;
    repeatNotifier.value = AudioServiceRepeatMode.none;
    shuffleNotifier.value = false;
    // Offline, as in the report: a downloaded song plays from its file
    // and a song without one cannot load at all.
    offlineMode.value = true;
    playNextSongAutomatically.value = true;
    wrappedEnabled.value = false;
    sponsorBlockSupport.value = false;
    await Hive.box('userNoBackup').clear();
    audioHandler = handler = MusifyAudioHandler();
    await handler.audioPlayer.setSpeed(0.001);
  });

  tearDown(() async {
    if (platform.heldLoad case final held? when !held.isCompleted) {
      held.complete();
    }
    await handler.stop();
    await handler.audioPlayer.dispose();
    JustAudioPlatform.instance = previousPlatform;
  });

  Future<void> start(List<Map> songs) async {
    await handler.addPlaylistToQueue(songs);
    for (final song in handler.browserQueue) {
      song['audioPath'] = 'pubspec.yaml';
    }
    await handler.skipToSong(0);
    await settle();
    expect(handler.audioPlayer.playing, isTrue);
  }

  Map song(String id, String title, int duration) => {
    'ytid': id,
    'title': title,
    'artist': 'Artist',
    'duration': duration,
  };

  test('Play at the end of the queue plays the song again', () async {
    await start([song('aaa', 'Glory Box', 309)]);
    platform.emit(_Platform.length, ProcessingStateMessage.completed);
    await settle();

    // The end of the queue, offline: finished, paused, at the end, with
    // a Play control, in the app and the notification alike.
    var state = handler.playbackState.value;
    expect(state.playing, isFalse);
    expect(state.processingState, AudioProcessingState.completed);
    expect(state.updatePosition, _Platform.length);
    expect(state.controls, contains(MediaControl.play));

    // The player still says it is playing, so play() alone started
    // nothing: the notification's Play was dead at the end of a song.
    // Going back to the start is what revives it (the player's playing
    // flag never dropped, so no new platform play request follows).
    platform.log.clear();
    await handler.play();
    await settle();
    expect(platform.log, contains('seek:0'));
    state = handler.playbackState.value;
    expect(state.playing, isTrue);
    expect(state.processingState, AudioProcessingState.ready);
    expect(state.updatePosition, lessThan(const Duration(seconds: 1)));
    expect(state.controls, contains(MediaControl.pause));
  });

  test(
    'a refused reload of the same song stays paused in the session',
    () async {
      repeatNotifier.value = AudioServiceRepeatMode.all;
      await start([song('aaa', 'Glory Box', 309)]);
      platform
        ..failNextLoads = 99
        ..emit(_Platform.length, ProcessingStateMessage.completed);
      await settle();

      // The app shows the song paused at its start, waiting for Play.
      // Publishing that as idle closed the media session and left the
      // notification frozen playing at 5:09/5:09.
      final state = handler.playbackState.value;
      expect(handler.mediaItem.value?.title, 'Glory Box');
      expect(state.playing, isFalse);
      expect(state.processingState, AudioProcessingState.ready);
      expect(state.updatePosition, Duration.zero);
      expect(state.controls, contains(MediaControl.play));
      expect(handler.currentPositionData.position, Duration.zero);
      expect(handler.currentPositionData.duration, _Platform.length);
    },
  );

  test(
    'a next song that cannot load offline publishes its own start',
    () async {
      await start([song('aaa', 'Glory Box', 309), song('bbb', 'Next', 200)]);
      handler.browserQueue[1].remove('audioPath');
      platform.emit(_Platform.length, ProcessingStateMessage.completed);
      await settle();

      // Not idle (which closes the session) and not the previous song's
      // end position against this song's duration.
      final state = handler.playbackState.value;
      expect(handler.mediaItem.value?.title, 'Next');
      expect(state.playing, isFalse);
      expect(state.processingState, AudioProcessingState.ready);
      expect(state.updatePosition, Duration.zero);
      expect(state.controls, contains(MediaControl.play));
      expect(handler.currentPositionData.position, Duration.zero);
      expect(
        handler.currentPositionData.duration,
        const Duration(seconds: 200),
      );
    },
  );

  test('a load that lands paused shows Play while it loads', () async {
    await start([song('aaa', 'Glory Box', 309), song('bbb', 'Next', 200)]);
    platform.holdNextLoad = true;
    final skipping = handler.skipToNext(playWhenReady: false);
    await settle();

    final state = handler.playbackState.value;
    expect(state.processingState, AudioProcessingState.loading);
    expect(state.playing, isFalse);
    expect(state.controls, contains(MediaControl.play));
    expect(state.controls, isNot(contains(MediaControl.pause)));
    expect(state.updatePosition, Duration.zero);

    platform.heldLoad!.complete();
    await skipping;
    await settle();
    expect(handler.audioPlayer.playing, isFalse);
    expect(handler.playbackState.value.playing, isFalse);
  });

  test('Next past the end while the last song loads keeps that song', () async {
    // Two quick taps on Next near the end: the second finds nothing after
    // the song the first is still loading, and stops the player, which
    // holds the song before it.
    await start([song('aaa', 'Glory Box', 309), song('bbb', 'Next', 200)]);
    unawaited(handler.skipToNext());
    await handler.skipToNext();
    await settle();
    expect(handler.mediaItem.value?.title, 'Next');
    expect(handler.audioPlayer.playing, isFalse);

    await handler.play();
    await settle();
    final playing =
        handler.audioPlayer.sequenceState.currentSource?.tag as MediaItem?;
    expect(handler.audioPlayer.playing, isTrue);
    expect(handler.mediaItem.value?.title, 'Next');
    expect(playing?.title, 'Next');
  });

  test('a downloaded next song does not publish a loading state', () async {
    // The next song is a known download: it plays from its file, with
    // no network to wait for, so the switch must not flash the loading
    // spinner the controls show once loading lasts.
    userOfflineSongs.value = [
      {'ytid': 'bbb', 'audioPath': 'pubspec.yaml'},
    ];
    addTearDown(() => userOfflineSongs.value = []);
    await start([song('aaa', 'Glory Box', 309), song('bbb', 'Next', 200)]);
    platform.emit(const Duration(seconds: 120), ProcessingStateMessage.ready);
    await settle();

    final published = <({String? title, PlaybackState state})>[];
    final subscription = handler.playbackState.listen(
      (state) =>
          published.add((title: handler.mediaItem.value?.title, state: state)),
    );
    addTearDown(subscription.cancel);
    await settle();
    published.clear();

    platform.holdNextLoad = true;
    final skipping = handler.skipToNext();
    await settle();

    // Held mid-load, the published state is the new song's own: its
    // start, playing, and no loading.
    var state = handler.playbackState.value;
    expect(handler.mediaItem.value?.title, 'Next');
    expect(state.processingState, AudioProcessingState.ready);
    expect(state.playing, isTrue);
    expect(state.updatePosition, Duration.zero);
    expect(state.controls, contains(MediaControl.pause));

    platform.heldLoad!.complete();
    await skipping;
    await settle();

    for (final entry in published.where((e) => e.title == 'Next')) {
      expect(entry.state.processingState, isNot(AudioProcessingState.loading));
      expect(entry.state.updatePosition, lessThan(const Duration(seconds: 1)));
    }
    state = handler.playbackState.value;
    expect(state.processingState, AudioProcessingState.ready);
    expect(state.playing, isTrue);
  });

  test(
    'the pause of the song before does not overwrite the loading state',
    () async {
      await start([song('aaa', 'Glory Box', 309), song('bbb', 'Next', 200)]);
      platform.emit(const Duration(seconds: 120), ProcessingStateMessage.ready);
      await settle();

      final published = <({String? title, PlaybackState state})>[];
      final subscription = handler.playbackState.listen(
        (state) => published.add((
          title: handler.mediaItem.value?.title,
          state: state,
        )),
      );
      addTearDown(subscription.cancel);
      await settle();
      published.clear();

      // The next song is announced and loading, but its source is not
      // resolved yet: the player still holds the song before it, paused
      // at 2:00. Play in that interval keeps the loading state, with
      // the new song's own start, instead of republishing the old one.
      final skipping = handler.skipToNext();
      final playing = handler.play();
      var state = handler.playbackState.value;
      expect(handler.mediaItem.value?.title, 'Next');
      expect(state.processingState, AudioProcessingState.loading);
      expect(state.playing, isTrue);
      expect(state.updatePosition, Duration.zero);
      expect(state.controls, contains(MediaControl.pause));

      await skipping;
      await playing;
      await settle();

      // Nothing published for the new song ever carried the old place.
      for (final entry in published.where((e) => e.title == 'Next')) {
        expect(
          entry.state.updatePosition,
          lessThan(const Duration(seconds: 1)),
          reason:
              '${entry.state.processingState} at '
              '${entry.state.updatePosition}',
        );
      }
      state = handler.playbackState.value;
      expect(state.processingState, AudioProcessingState.ready);
      expect(state.playing, isTrue);
      expect(state.updatePosition, lessThan(const Duration(seconds: 1)));

      // Stopping still closes the session: no loading state is left.
      await handler.stop();
      await settle();
      state = handler.playbackState.value;
      expect(state.processingState, AudioProcessingState.idle);
      expect(state.playing, isFalse);
      expect(state.controls, contains(MediaControl.play));
    },
  );

  test(
    'a paused load is not overwritten by the pause of the song before',
    () async {
      await start([song('aaa', 'Glory Box', 309), song('bbb', 'Next', 200)]);
      platform.emit(const Duration(seconds: 120), ProcessingStateMessage.ready);
      await settle();

      final published = <({String? title, PlaybackState state})>[];
      final subscription = handler.playbackState.listen(
        (state) => published.add((
          title: handler.mediaItem.value?.title,
          state: state,
        )),
      );
      addTearDown(subscription.cancel);
      await settle();
      published.clear();

      final skipping = handler.skipToNext(playWhenReady: false);
      var state = handler.playbackState.value;
      expect(state.processingState, AudioProcessingState.loading);
      expect(state.playing, isFalse);
      expect(state.updatePosition, Duration.zero);
      expect(state.controls, contains(MediaControl.play));

      await skipping;
      await settle();

      for (final entry in published.where((e) => e.title == 'Next')) {
        expect(
          entry.state.updatePosition,
          lessThan(const Duration(seconds: 1)),
          reason:
              '${entry.state.processingState} at '
              '${entry.state.updatePosition}',
        );
        if (entry.state.processingState == AudioProcessingState.loading) {
          expect(entry.state.playing, isFalse);
          expect(entry.state.controls, contains(MediaControl.play));
        }
      }
      state = handler.playbackState.value;
      expect(state.processingState, AudioProcessingState.ready);
      expect(state.playing, isFalse);
      expect(state.updatePosition, lessThan(const Duration(seconds: 1)));
    },
  );

  test(
    'reloading the song that just ended does not republish its end',
    () async {
      repeatNotifier.value = AudioServiceRepeatMode.all;
      await start([song('aaa', 'Glory Box', 309)]);

      final published = <PlaybackState>[];
      final subscription = handler.playbackState.listen(published.add);
      addTearDown(subscription.cancel);
      await settle();
      published.clear();

      // The song ends and repeat loads it again. The player still holds
      // the same entry, completed at its end, while the source resolves:
      // after the loading state, that end must not come back.
      platform.emit(_Platform.length, ProcessingStateMessage.completed);
      await settle();

      final loadingAt = published.indexWhere(
        (state) => state.processingState == AudioProcessingState.loading,
      );
      expect(loadingAt, isNonNegative);
      for (final state in published.skip(loadingAt)) {
        expect(state.processingState, isNot(AudioProcessingState.completed));
        expect(
          state.updatePosition,
          lessThan(const Duration(seconds: 1)),
          reason: '${state.processingState} at ${state.updatePosition}',
        );
      }
      final state = handler.playbackState.value;
      expect(state.processingState, AudioProcessingState.ready);
      expect(state.playing, isTrue);
      expect(state.updatePosition, lessThan(const Duration(seconds: 1)));
    },
  );
}
