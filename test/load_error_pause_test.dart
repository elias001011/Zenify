import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:musify/main.dart' show audioHandler;
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/settings_manager.dart';

import 'support/app_harness.dart';

/// A player that plays nothing: the test holds a load open, refuses loads
/// and reads back what the handler asked for.
class _Platform extends JustAudioPlatform {
  _Player? current;
  int failNextLoads = 0;
  bool holdNextLoad = false;
  Completer<void>? heldLoad;
  final loads = <LoadRequest>[];

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async =>
      current = _Player(this, request.id);

  @override
  Future<DisposePlayerResponse> disposePlayer(
    DisposePlayerRequest request,
  ) async => DisposePlayerResponse();
}

class _Player extends AudioPlayerPlatform {
  _Player(this.platform, super.id);

  final _Platform platform;
  final _events = StreamController<PlaybackEventMessage>.broadcast();
  Completer<void>? _playing;

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;

  void _emit(ProcessingStateMessage state, {int? error}) => _events.add(
    PlaybackEventMessage(
      processingState: state,
      updateTime: DateTime.now(),
      updatePosition: Duration.zero,
      bufferedPosition: Duration.zero,
      duration: const Duration(minutes: 1),
      icyMetadata: null,
      currentIndex: 0,
      androidAudioSessionId: null,
      errorCode: error,
      errorMessage: error == null ? null : 'Source error',
    ),
  );

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    platform.loads.add(request);
    if (platform.holdNextLoad) {
      platform.holdNextLoad = false;
      _emit(ProcessingStateMessage.loading);
      await (platform.heldLoad = Completer<void>()).future;
    }
    if (platform.failNextLoads > 0) {
      platform.failNextLoads--;
      _emit(ProcessingStateMessage.idle, error: 0);
      throw PlatformException(code: '0', message: 'Source error');
    }
    _emit(ProcessingStateMessage.ready);
    return LoadResponse(duration: const Duration(minutes: 1));
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async {
    _playing = Completer<void>();
    await _playing!.future;
    return PlayResponse();
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    _playing?.complete();
    return PauseResponse();
  }

  @override
  Future<SeekResponse> seek(SeekRequest request) async => SeekResponse();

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
    _playing?.complete();
    return DisposeResponse();
  }
}

final _songs = [
  for (final id in ['aaa', 'bbb', 'ccc'])
    {'ytid': id, 'title': 'Song $id', 'artist': 'Artist', 'duration': 60},
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useAppSettings(inMemory: true);

  late _Platform platform;
  late MusifyAudioHandler handler;
  late JustAudioPlatform previousPlatform;

  Future<void> settle() => pumpEventQueue(times: 100);

  /// Past the delay after which a song that failed to load is skipped.
  Future<void> pastErrorDelay() async {
    await Future<void>.delayed(const Duration(milliseconds: 2600));
    await settle();
  }

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    previousPlatform = JustAudioPlatform.instance;
    JustAudioPlatform.instance = platform = _Platform();
    songFadeSeconds.value = 0;
    repeatNotifier.value = AudioServiceRepeatMode.none;
    shuffleNotifier.value = false;
    // Offline, a refused file is retried plainly and then given up on: no
    // stream lookup stands between the failure and the error advance.
    offlineMode.value = true;
    playNextSongAutomatically.value = false;
    wrappedEnabled.value = false;
    sponsorBlockSupport.value = false;
    await Hive.box('userNoBackup').clear();
    audioHandler = handler = MusifyAudioHandler();
    await handler.audioPlayer.setSpeed(0.001);
    await handler.addPlaylistToQueue(_songs);
    for (final song in handler.browserQueue) {
      song['audioPath'] = 'pubspec.yaml';
    }
    await handler.skipToSong(0);
    await settle();
    expect(handler.audioPlayer.playing, isTrue);
  });

  tearDown(() async {
    if (platform.heldLoad case final held? when !held.isCompleted) {
      held.complete();
    }
    await handler.stop();
    await handler.audioPlayer.dispose();
    JustAudioPlatform.instance = previousPlatform;
  });

  /// The second song is refused on every attempt (the load and its two
  /// plain retries), leaving the advance to the third one pending.
  Future<void> failSecondSong() async {
    platform.failNextLoads = 3;
    await handler.skipToSong(1);
    await settle();
    expect(handler.currentQueueIndex, 1);
    expect(handler.audioPlayer.playing, isFalse);
  }

  test('a load error still skips to the next song playing', () async {
    await failSecondSong();
    await pastErrorDelay();
    expect(handler.currentQueueIndex, 2);
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('pausing while a song loads keeps the error advance paused', () async {
    platform
      ..failNextLoads = 3
      ..holdNextLoad = true;
    final skipping = handler.skipToSong(1);
    await settle();
    await handler.pause();
    platform.heldLoad!.complete();
    await skipping;
    await settle();
    expect(handler.currentQueueIndex, 1);
    expect(handler.audioPlayer.playing, isFalse);

    await pastErrorDelay();
    expect(handler.currentQueueIndex, 2);
    expect(handler.audioPlayer.playing, isFalse);
    expect(handler.shouldContinuePlayback, isFalse);

    // Play then plays the song the advance landed on.
    await handler.play();
    await settle();
    expect(handler.currentQueueIndex, 2);
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('pausing while a song played directly loads lands it paused', () async {
    platform.holdNextLoad = true;
    final playing = handler.playSong({
      'ytid': 'ddd',
      'title': 'Song ddd',
      'artist': 'Artist',
      'duration': 60,
      'audioPath': 'pubspec.yaml',
    });
    await settle();
    await handler.pause();
    platform.heldLoad!.complete();
    expect(await playing, isTrue);
    await settle();
    expect(handler.audioPlayer.playing, isFalse);
    expect(handler.shouldContinuePlayback, isFalse);

    // The last choice wins the other way too: Play plays it.
    await handler.play();
    await settle();
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('pausing after the failure keeps the error advance paused', () async {
    await failSecondSong();
    await handler.pause();
    expect(handler.shouldContinuePlayback, isFalse);
    await pastErrorDelay();
    expect(handler.currentQueueIndex, 2);
    expect(handler.audioPlayer.playing, isFalse);
  });

  test('playing after a pause in the delay retries the failed song', () async {
    await failSecondSong();
    await handler.pause();
    await handler.play();
    await settle();
    expect(handler.currentQueueIndex, 1);
    expect(handler.audioPlayer.playing, isTrue);

    // The pending advance must not fire over the explicit play.
    await pastErrorDelay();
    expect(handler.currentQueueIndex, 1);
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('a manual skip in the delay is not repeated by the advance', () async {
    await failSecondSong();
    await handler.pause();
    await handler.skipToNext();
    await settle();
    expect(handler.currentQueueIndex, 2);
    expect(handler.audioPlayer.playing, isTrue);
    final loads = platform.loads.length;

    await pastErrorDelay();
    expect(handler.currentQueueIndex, 2);
    expect(handler.audioPlayer.playing, isTrue);
    expect(platform.loads, hasLength(loads));
  });
}
