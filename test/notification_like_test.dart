import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:musify/main.dart' show audioHandler;
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/common_services.dart' show userLikedSongsList;
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/settings_manager.dart';

import 'support/app_harness.dart';

/// A player platform that plays nothing. It sends one event when a song
/// loads and then stays silent, as a player between position updates does.
class _Platform extends JustAudioPlatform {
  _Player? current;

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async =>
      current = _Player(request.id);

  @override
  Future<DisposePlayerResponse> disposePlayer(
    DisposePlayerRequest request,
  ) async => DisposePlayerResponse();
}

class _Player extends AudioPlayerPlatform {
  _Player(super.id);

  final _events = StreamController<PlaybackEventMessage>.broadcast();
  Completer<void>? _playing;

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;

  void _emit(Duration position) {
    _events.add(
      PlaybackEventMessage(
        processingState: ProcessingStateMessage.ready,
        updateTime: DateTime.now(),
        updatePosition: position,
        bufferedPosition: const Duration(seconds: 60),
        duration: const Duration(seconds: 60),
        icyMetadata: null,
        currentIndex: 0,
        androidAudioSessionId: null,
      ),
    );
  }

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    _emit(request.initialPosition ?? Duration.zero);
    return LoadResponse(duration: const Duration(seconds: 60));
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async {
    _playing = Completer<void>();
    await _playing!.future;
    return PlayResponse();
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    if (_playing case final pending? when !pending.isCompleted) {
      pending.complete();
    }
    return PauseResponse();
  }

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    _emit(request.position ?? Duration.zero);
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
  Future<SetAndroidAudioAttributesResponse> setAndroidAudioAttributes(
    SetAndroidAudioAttributesRequest request,
  ) async => SetAndroidAudioAttributesResponse();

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

  late MusifyAudioHandler handler;
  late JustAudioPlatform previousPlatform;

  setUp(() async {
    // The notification like button only exists on Android.
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    previousPlatform = JustAudioPlatform.instance;
    JustAudioPlatform.instance = _Platform();
    repeatNotifier.value = AudioServiceRepeatMode.none;
    shuffleNotifier.value = false;
    offlineMode.value = false;
    playNextSongAutomatically.value = false;
    wrappedEnabled.value = false;
    sponsorBlockSupport.value = false;
    userLikedSongsList.value = [];
    await addOrUpdateData<Map>(
      'cache',
      'song_aaa_${audioQualitySetting.value}_url',
      {'url': 'http://127.0.0.1/aaa.mp3', 'headers': <String, String>{}},
    );
    await Hive.box('userNoBackup').clear();
    audioHandler = handler = MusifyAudioHandler();
    await handler.addPlaylistToQueue([
      {'ytid': 'aaa', 'title': 'Song aaa', 'artist': 'Artist', 'duration': 60},
    ]);
  });

  tearDown(() async {
    await handler.cancelSleepTimer();
    await handler.stop();
    await handler.audioPlayer.dispose();
    JustAudioPlatform.instance = previousPlatform;
  });

  String? likeIcon() {
    for (final control in handler.playbackState.value.controls) {
      if (control.customAction?.name == 'toggleLike') {
        return control.androidIcon;
      }
    }
    return null;
  }

  test('liking from the notification flips the heart at once and keeps '
      'the position where the song is', () async {
    await handler.skipToSong(0);
    await pumpEventQueue(times: 100);
    expect(handler.audioPlayer.playing, isTrue);
    expect(likeIcon(), 'drawable/media_action_like');

    // Two seconds of playing with no player events: the published
    // position is extrapolated from the load event, nothing newer.
    await Future<void>.delayed(const Duration(seconds: 2));
    final before = handler.playbackState.value;
    expect(before.position, greaterThan(const Duration(milliseconds: 1800)));

    await handler.customAction('toggleLike');
    await pumpEventQueue(times: 100);

    // The heart shows the like that was just made, not the previous
    // state, and the seek bar does not fall back to the load position.
    final after = handler.playbackState.value;
    expect(
      after.updatePosition,
      greaterThan(const Duration(milliseconds: 1800)),
    );
    expect(
      after.position,
      greaterThanOrEqualTo(before.position - const Duration(milliseconds: 100)),
    );
    expect(likeIcon(), 'drawable/media_action_liked');

    await handler.customAction('toggleLike');
    await pumpEventQueue(times: 100);
    expect(likeIcon(), 'drawable/media_action_like');
  });
}
