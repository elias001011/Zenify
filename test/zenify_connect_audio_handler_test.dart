import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/common_services.dart' show userOfflineSongs;
import 'package:musify/services/queue_persistence_service.dart';
import 'package:musify/services/settings_manager.dart' show offlineMode;

import 'support/app_harness.dart';

class _AudioHandler extends MusifyAudioHandler {
  final sourceRequested = Completer<void>();
  final source = Completer<AudioSource?>();

  @override
  Future<AudioSource?> buildAudioSource(
    Map song,
    String songUrl,
    bool isOffline,
  ) {
    sourceRequested.complete();
    return source.future;
  }
}

class _LoadGatePlatform extends JustAudioPlatform {
  final candidateLoading = Completer<void>();
  final releaseCandidate = Completer<void>();
  final positions = <Duration?>[];
  var playCalls = 0;

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async =>
      _LoadGatePlayer(this, request.id);

  @override
  Future<DisposePlayerResponse> disposePlayer(
    DisposePlayerRequest request,
  ) async => DisposePlayerResponse();
}

class _LoadGatePlayer extends AudioPlayerPlatform {
  _LoadGatePlayer(this.platform, super.id);

  final _LoadGatePlatform platform;
  final _events = StreamController<PlaybackEventMessage>.broadcast();

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    platform.positions.add(request.initialPosition);
    if (platform.positions.length == 2) {
      platform.candidateLoading.complete();
      await platform.releaseCandidate.future;
    }
    _events.add(
      PlaybackEventMessage(
        processingState: ProcessingStateMessage.ready,
        updateTime: DateTime.now(),
        updatePosition: request.initialPosition ?? Duration.zero,
        bufferedPosition: Duration.zero,
        duration: const Duration(seconds: 60),
        icyMetadata: null,
        currentIndex: 0,
        androidAudioSessionId: null,
      ),
    );
    return LoadResponse(duration: const Duration(seconds: 60));
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async {
    platform.playCalls++;
    return PlayResponse();
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) async => PauseResponse();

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
    unawaited(_events.close());
    return DisposeResponse();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useAppSettings(inMemory: true);

  setUp(() async {
    await Hive.box('userNoBackup').deleteAll([
      QueuePersistenceService.queueKey,
      QueuePersistenceService.positionKey,
    ]);
  });

  test('an expired handoff leaves the current queue intact', () async {
    offlineMode.value = false;
    final handler = _AudioHandler();
    final directory = await Directory.systemTemp.createTemp('zenify_connect');
    final track = await File('${directory.path}/candidate.m4a').create();
    const localId = 'abcdefghijk';
    const candidate = 'ZYXWVUTSRQP';
    userOfflineSongs.value = [
      {'ytid': candidate, 'audioPath': track.path},
    ];
    addTearDown(() async {
      userOfflineSongs.value = [];
      await handler.persistPlaybackState();
      await handler.audioPlayer.dispose();
      await directory.delete(recursive: true);
    });
    await handler.addPlaylistToQueue([
      {'ytid': localId, 'title': 'Your queue'},
    ]);
    final original = handler.queue.value.single.id;

    var valid = true;
    final result = handler.loadZenifyConnectQueue(
      [
        {'ytid': candidate, 'title': 'On another device'},
      ],
      index: 0,
      position: const Duration(seconds: 10),
      playing: true,
      stillValid: () => valid,
    );
    await handler.sourceRequested.future.timeout(const Duration(seconds: 3));
    expect(handler.queue.value.single.id, original);
    valid = false;
    handler.source.complete(AudioSource.file(track.path));

    expect(await result, isFalse);
    expect(handler.queue.value.single.id, original);
    expect(handler.mediaItem.value?.id, original);
    expect(handler.audioPlayer.audioSource, isNull);
    expect(handler.audioPlayer.playing, isFalse);
  });

  test(
    'local Pause restores the prior source during an inbound load',
    () async {
      offlineMode.value = false;
      final previousPlatform = JustAudioPlatform.instance;
      final platform = JustAudioPlatform.instance = _LoadGatePlatform();
      final handler = _AudioHandler();
      final directory = await Directory.systemTemp.createTemp('zenify_connect');
      final track = await File('${directory.path}/candidate.m4a').create();
      const candidate = 'ZYXWVUTSRQP';
      userOfflineSongs.value = [
        {'ytid': candidate, 'audioPath': track.path},
      ];
      addTearDown(() async {
        if (!platform.releaseCandidate.isCompleted) {
          platform.releaseCandidate.complete();
        }
        userOfflineSongs.value = [];
        await handler.audioPlayer.dispose();
        JustAudioPlatform.instance = previousPlatform;
        await directory.delete(recursive: true);
      });
      await handler.addPlaylistToQueue([
        {'ytid': 'abcdefghijk', 'title': 'Your queue'},
      ]);
      final original = handler.queue.value.single.id;
      final previous = AudioSource.file('${directory.path}/previous.m4a');
      const previousPosition = Duration(seconds: 17);
      await handler.audioPlayer.setAudioSource(
        previous,
        initialPosition: previousPosition,
      );

      final result = handler.loadZenifyConnectQueue(
        [
          {'ytid': candidate, 'title': 'On another device'},
        ],
        index: 0,
        position: const Duration(seconds: 5),
        playing: true,
        stillValid: () => true,
      );
      handler.source.complete(AudioSource.file(track.path));
      await platform.candidateLoading.future.timeout(
        const Duration(seconds: 3),
      );
      await handler.pause();
      platform.releaseCandidate.complete();

      expect(await result, isFalse);
      expect(handler.queue.value.single.id, original);
      expect(handler.audioPlayer.audioSource, same(previous));
      expect(platform.positions.last, previousPosition);
      expect(platform.playCalls, 0);
    },
  );
}
