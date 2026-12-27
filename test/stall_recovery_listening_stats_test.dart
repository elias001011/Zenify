import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:musify/main.dart' show audioHandler;
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/listening_stats_service.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/utilities/listening_stats_utils.dart';

import 'support/app_harness.dart';

/// A player that plays nothing: the test says when the source dies. The
/// song is eight seconds long, so a play qualifies at four seconds heard
/// (half a short song): the 45s/20s cases around the 30s threshold of a
/// longer song, scaled down to what a test can wait out.
class _Platform extends JustAudioPlatform {
  _Player? current;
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

  void emit(Duration position, ProcessingStateMessage state, {int? error}) =>
      _events.add(
        PlaybackEventMessage(
          processingState: state,
          updateTime: DateTime.now(),
          updatePosition: position,
          bufferedPosition: position,
          duration: const Duration(seconds: 8),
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
    emit(
      request.initialPosition ?? Duration.zero,
      ProcessingStateMessage.ready,
    );
    return LoadResponse(duration: const Duration(seconds: 8));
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

Map<String, dynamic> _song(String id) => {
  'ytid': id,
  'title': 'Song $id',
  'artist': 'Artist',
  'duration': 8,
};

Future<void> _cacheUrl(String id) => addOrUpdateData<Map>(
  'cache',
  'song_${id}_${audioQualitySetting.value}_url',
  {'url': 'http://127.0.0.1/$id.mp3', 'headers': <String, String>{}},
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useAppSettings(inMemory: true);

  late _Platform platform;
  late MusifyAudioHandler handler;
  late JustAudioPlatform previousPlatform;

  Future<void> settle() => pumpEventQueue(times: 100);

  int playCount(String id) {
    final month = listeningStatsService.monthStats(
      listeningStatsMonthKey(DateTime.now()),
    );
    final songs = month?['songs'] as Map?;
    return (songs?[id] as Map?)?['playCount'] as int? ?? 0;
  }

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    previousPlatform = JustAudioPlatform.instance;
    JustAudioPlatform.instance = platform = _Platform();
    songFadeSeconds.value = 0;
    repeatNotifier.value = AudioServiceRepeatMode.none;
    shuffleNotifier.value = false;
    offlineMode.value = false;
    playNextSongAutomatically.value = false;
    // The recap is on: with it off, none of this counting happens.
    wrappedEnabled.value = true;
    sponsorBlockSupport.value = false;
    for (final id in ['aaa', 'bbb']) {
      await _cacheUrl(id);
    }
    await Hive.box('userNoBackup').clear();
    await listeningStatsService.clearStats();
    audioHandler = handler = MusifyAudioHandler();
    await handler.audioPlayer.setSpeed(0.001);
    await handler.addPlaylistToQueue([_song('aaa'), _song('bbb')]);
    handler.browserQueue[0]['audioPath'] = 'pubspec.yaml';
    await handler.skipToSong(0);
    await settle();
    expect(handler.audioPlayer.playing, isTrue);
  });

  tearDown(() async {
    await handler.stop();
    await handler.audioPlayer.dispose();
    JustAudioPlatform.instance = previousPlatform;
  });

  /// The stream is refused mid-song and the watchdog reloads the same
  /// queue entry at the same spot.
  Future<void> dieAndRecover() async {
    final loads = platform.loads.length;
    platform.current!.emit(
      const Duration(seconds: 3),
      ProcessingStateMessage.ready,
    );
    await Future<void>.delayed(const Duration(milliseconds: 500));
    platform.current!.emit(
      Duration.zero,
      ProcessingStateMessage.idle,
      error: 0,
    );
    await settle();
    await Future<void>.delayed(const Duration(milliseconds: 3500));
    await settle();
    expect(platform.loads, hasLength(loads + 1));
    expect(handler.currentQueueIndex, 0);
    expect(handler.audioPlayer.playing, isTrue);
  }

  Future<void> hear(int milliseconds) =>
      Future<void>.delayed(Duration(milliseconds: milliseconds));

  test('a stall recovery keeps the heard time towards one play', () async {
    // Neither stretch alone reaches the four seconds that qualify a
    // play; together, in one uninterrupted listen, they pass it.
    await hear(2500);
    await dieAndRecover();
    await hear(2500);
    await handler.pause();
    await settle();
    expect(playCount('aaa'), 1);
  }, timeout: const Timeout(Duration(seconds: 60)));

  test(
    'a stall recovery after qualifying does not count a second play',
    () async {
      await hear(5000);
      await dieAndRecover();
      await hear(5000);
      await handler.pause();
      await settle();
      expect(playCount('aaa'), 1);
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  test('playing the song again starts a new count', () async {
    await hear(2500);
    await handler.playAgain();
    await settle();
    await hear(2500);
    await handler.pause();
    await settle();
    expect(playCount('aaa'), 0);
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('a real change of entry starts a new count', () async {
    handler.browserQueue[1]['audioPath'] = 'pubspec.yaml';
    await hear(2500);
    await handler.skipToSong(1);
    await settle();
    expect(handler.audioPlayer.playing, isTrue);
    await hear(2500);
    await handler.pause();
    await settle();
    expect(playCount('bbb'), 0);

    await handler.addPlaylistToQueue(
      [_song('aaa'), _song('aaa')],
      replace: true,
      startIndex: 0,
    );
    await settle();
    expect(handler.audioPlayer.playing, isTrue);
    handler.browserQueue[1]['audioPath'] = 'pubspec.yaml';
    // The same song as a second entry: neither stretch qualifies alone.
    await hear(2500);
    await handler.skipToSong(1);
    await settle();
    expect(handler.audioPlayer.playing, isTrue);
    await hear(2500);
    await handler.pause();
    await settle();
    expect(playCount('aaa'), 0);
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('the same song outside the queue starts a new count', () async {
    await hear(2500);
    await handler.playSong(_song('aaa'));
    await settle();
    expect(handler.audioPlayer.playing, isTrue);
    await hear(2500);
    await handler.pause();
    await settle();
    expect(playCount('aaa'), 0);
  }, timeout: const Timeout(Duration(seconds: 60)));
}
