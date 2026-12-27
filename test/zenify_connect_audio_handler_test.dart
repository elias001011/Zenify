import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/common_services.dart' show userOfflineSongs;
import 'package:musify/services/queue_persistence_service.dart';
import 'package:musify/services/settings_manager.dart'
    show offlineMode, remoteControlEnabled;
import 'package:musify/services/zenify_connect_playback.dart';
import 'package:musify/services/zenify_connect_service.dart'
    show ZenifyConnectCommand;

import 'support/app_harness.dart';

class _AudioHandler extends MusifyAudioHandler {
  final sourceRequested = Completer<void>();
  final source = Completer<AudioSource?>();
  final sourcesByYtid = <String, AudioSource>{};

  @override
  Future<AudioSource?> buildAudioSource(
    Map song,
    String songUrl,
    bool isOffline, {
    Map<String, String>? headers,
  }) {
    if (!sourceRequested.isCompleted) sourceRequested.complete();
    final ready = sourcesByYtid[song['ytid']];
    if (ready != null) {
      // Tag the entry identity as the real buildAudioSource does.
      return Future.value(_retag(ready, song['queueEntryId']?.toString()));
    }
    return source.future;
  }

  AudioSource _retag(AudioSource source, String? entryId) {
    if (entryId == null || entryId.isEmpty) return source;
    Object? retag(Object? tag) => tag is MediaItem
        ? tag.copyWith(extras: {...?tag.extras, 'queueEntryId': entryId})
        : tag;
    if (source is ClippingAudioSource) {
      return ClippingAudioSource(
        child: _retag(source.child, entryId) as UriAudioSource,
        start: source.start,
        end: source.end,
        tag: retag(source.tag),
      );
    }
    if (source is UriAudioSource) {
      return AudioSource.uri(
        source.uri,
        headers: source.headers,
        tag: retag(source.tag),
      );
    }
    return source;
  }
}

class _LoadGatePlatform extends JustAudioPlatform {
  final candidateLoading = Completer<void>();
  final releaseCandidate = Completer<void>();
  final positions = <Duration?>[];
  final loads = <LoadRequest>[];
  final seeks = <SeekRequest>[];

  /// What the player reports for the loaded source: a SponsorBlock
  /// clip's own length, not the whole song's.
  Duration duration = const Duration(seconds: 60);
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
    platform.loads.add(request);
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
        duration: platform.duration,
        icyMetadata: null,
        currentIndex: request.initialIndex ?? 0,
        androidAudioSessionId: null,
      ),
    );
    return LoadResponse(duration: platform.duration);
  }

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    platform.seeks.add(request);
    _events.add(
      PlaybackEventMessage(
        processingState: ProcessingStateMessage.ready,
        updateTime: DateTime.now(),
        updatePosition: request.position ?? Duration.zero,
        bufferedPosition: Duration.zero,
        duration: platform.duration,
        icyMetadata: null,
        currentIndex: request.index ?? 0,
        androidAudioSessionId: null,
      ),
    );
    return SeekResponse();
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

  test(
    'Connect times stay whole-song when SponsorBlock cuts the receiver',
    () async {
      offlineMode.value = false;
      final wasEnabled = remoteControlEnabled.value;
      remoteControlEnabled.value = true;
      final previousPlatform = JustAudioPlatform.instance;
      final platform = JustAudioPlatform.instance = _LoadGatePlatform()
        // The clip runs 0:10-3:00 of a 3:00 song, so the player
        // reports a 2:50 length and positions inside the clip alone.
        ..duration = const Duration(seconds: 170);
      final handler = _AudioHandler();
      final directory = await Directory.systemTemp.createTemp('zenify_connect');
      final track = await File('${directory.path}/candidate.m4a').create();
      const candidate = 'ZYXWVUTSRQP';
      userOfflineSongs.value = [
        {'ytid': candidate, 'audioPath': track.path},
      ];
      final playback = ZenifyConnectPlayback(handler);
      addTearDown(() async {
        playback.dispose();
        remoteControlEnabled.value = wasEnabled;
        userOfflineSongs.value = [];
        await handler.audioPlayer.dispose();
        JustAudioPlatform.instance = previousPlatform;
        await directory.delete(recursive: true);
      });
      const item = MediaItem(
        id: 'receiver-entry',
        title: 'On another device',
        duration: Duration(seconds: 180),
        extras: {'ytid': candidate},
      );
      handler.sourcesByYtid[candidate] = ClippingAudioSource(
        child: AudioSource.file(track.path, tag: item),
        start: const Duration(seconds: 10),
        tag: item,
      );

      // The controller hands the song over at 1:00 of the whole song:
      // the receiver must start 0:50 into its clip, not 1:00 into it
      // (which would be 1:10 of the song).
      final loaded = await playback.play(
        queue: [
          {'ytid': candidate, 'title': 'On another device', 'duration': 180},
        ],
        index: 0,
        position: const Duration(seconds: 60),
        playing: false,
        updating: false,
        stillValid: () => true,
      );
      expect(platform.loads.last.initialPosition, const Duration(seconds: 50));
      expect(loaded.position, const Duration(seconds: 60));
      expect(loaded.duration, const Duration(seconds: 180));
      expect(handler.mediaItem.value?.duration, const Duration(seconds: 180));

      // A seek from the controller is whole-song time too: 0:30 of the
      // song is 0:20 into the clip.
      final sought = await playback.control(
        ZenifyConnectCommand.seek,
        position: const Duration(seconds: 30),
        stillValid: () => true,
      );
      expect(platform.seeks.last.position, const Duration(seconds: 20));
      expect(sought.position, const Duration(seconds: 30));
      expect(sought.duration, const Duration(seconds: 180));

      // The position saved when the controller lets go of a directly
      // played song is whole-song time as well.
      handler.mediaItem.add(
        const MediaItem(id: 'direct-entry', title: 'Direct'),
      );
      await handler.saveZenifyConnectPosition(
        'direct-entry',
        const Duration(seconds: 90),
      );
      expect(platform.seeks.last.position, const Duration(seconds: 80));
    },
  );

  test('a failed Connect load restores the clip that was playing', () async {
    offlineMode.value = false;
    final previousPlatform = JustAudioPlatform.instance;
    final platform = JustAudioPlatform.instance = _LoadGatePlatform()
      ..duration = const Duration(seconds: 210);
    final handler = _AudioHandler();
    final directory = await Directory.systemTemp.createTemp('zenify_connect');
    final track = await File('${directory.path}/candidate.m4a').create();
    const current = 'abcdefghijk';
    const candidate = 'ZYXWVUTSRQP';
    userOfflineSongs.value = [
      {'ytid': current, 'audioPath': track.path},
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
    const item = MediaItem(
      id: 'current-entry',
      title: 'Current',
      duration: Duration(seconds: 300),
      extras: {'ytid': current},
    );
    final child = AudioSource.file(track.path, tag: item);
    // SponsorBlock cut 1:00-1:30: playing at 2:30 is 1:00 into the
    // second clip.
    // ignore: deprecated_member_use
    handler.sourcesByYtid[current] = ConcatenatingAudioSource(
      children: [
        ClippingAudioSource(
          child: child,
          start: Duration.zero,
          end: const Duration(seconds: 60),
          tag: item,
        ),
        ClippingAudioSource(
          child: child,
          start: const Duration(seconds: 90),
          tag: item,
        ),
      ],
    );
    handler.sourcesByYtid[candidate] = AudioSource.file(track.path);
    await handler.loadZenifyConnectQueue(
      [
        {'ytid': current, 'title': 'Current', 'duration': 300},
      ],
      index: 0,
      position: const Duration(seconds: 150),
      playing: false,
      stillValid: () => true,
    );

    var valid = true;
    final result = handler.loadZenifyConnectQueue(
      [
        {'ytid': candidate, 'title': 'On another device'},
      ],
      index: 0,
      position: Duration.zero,
      playing: false,
      stillValid: () => valid,
    );
    await platform.candidateLoading.future.timeout(const Duration(seconds: 3));
    valid = false;
    platform.releaseCandidate.complete();

    expect(await result, isFalse);
    // Restoring the previous source at 1:00 without its clip index
    // would land at 1:00 of the first clip instead of 2:30.
    expect(platform.loads.last.initialIndex, 1);
    expect(platform.loads.last.initialPosition, const Duration(seconds: 60));
  });
}
