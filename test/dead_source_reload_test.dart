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
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/settings_manager.dart';

import 'support/app_harness.dart';

/// A player that plays nothing: the test says where the song is and when its
/// source dies.
class _Platform extends JustAudioPlatform {
  _Player? current;
  bool failLoads = false;
  int failNextLoads = 0;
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

  void emit(
    Duration position,
    ProcessingStateMessage state, {
    int? error,
    int index = 0,
  }) => _events.add(
    PlaybackEventMessage(
      processingState: state,
      updateTime: DateTime.now(),
      updatePosition: position,
      bufferedPosition: position,
      duration: const Duration(minutes: 1),
      icyMetadata: null,
      currentIndex: index,
      androidAudioSessionId: null,
      errorCode: error,
      errorMessage: error == null ? null : 'Source error',
    ),
  );

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    platform.loads.add(request);
    final position = request.initialPosition ?? Duration.zero;
    if (platform.failLoads || platform.failNextLoads > 0) {
      if (platform.failNextLoads > 0) platform.failNextLoads--;
      emit(position, ProcessingStateMessage.loading);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      emit(position, ProcessingStateMessage.idle, error: 0);
      throw PlatformException(code: '0', message: 'Source error');
    }
    emit(position, ProcessingStateMessage.ready);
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

const _spot = Duration(seconds: 30);

final _songs = [
  for (final id in ['aaa', 'bbb', 'ccc'])
    {'ytid': id, 'title': 'Song $id', 'artist': 'Artist', 'duration': 60},
];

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

  setUp(() async {
    // The desktop player: the phone's would reach for audio session plugins.
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    previousPlatform = JustAudioPlatform.instance;
    JustAudioPlatform.instance = platform = _Platform();
    songFadeSeconds.value = 0;
    repeatNotifier.value = AudioServiceRepeatMode.none;
    shuffleNotifier.value = false;
    offlineMode.value = false;
    playNextSongAutomatically.value = false;
    wrappedEnabled.value = false;
    sponsorBlockSupport.value = false;
    for (final id in ['aaa', 'bbb', 'ccc', 'xxx']) {
      await _cacheUrl(id);
    }
    // A new handler restores the queue the last one saved.
    await Hive.box('userNoBackup').clear();
    audioHandler = handler = MusifyAudioHandler();
    // The player's own clock runs on real time: at a thousandth of the speed
    // the positions the test sends decide the song's.
    await handler.audioPlayer.setSpeed(0.001);
    await handler.addPlaylistToQueue(_songs);
    // A file that exists: a fresh URL cannot be looked up in a test.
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

  /// The stream is refused mid-song, as an expired URL is: the player goes
  /// idle and still says it is playing. As on Android, the error comes with
  /// the position of the last play, not with where the song died.
  Future<void> dieAt(Duration spot, {int index = 0}) async {
    platform.current!.emit(spot, ProcessingStateMessage.ready, index: index);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    platform.current!.emit(
      Duration.zero,
      ProcessingStateMessage.idle,
      error: 0,
      index: index,
    );
    await settle();
    expect(handler.audioPlayer.playing, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 3500));
    await settle();
  }

  Future<void> die() => dieAt(_spot);

  test('a refused stream is loaded again at the same spot', () async {
    final loads = platform.loads.length;
    final states = <AudioProcessingState>[];
    final subscription = handler.playbackState.listen(
      (state) => states.add(state.processingState),
    );
    await die();
    await subscription.cancel();
    // Idle would close the media session and the notification.
    expect(states, isNot(contains(AudioProcessingState.idle)));
    expect(platform.loads, hasLength(loads + 1));
    expect(platform.loads.last.initialPosition!.inSeconds, _spot.inSeconds);
    expect(handler.currentQueueIndex, 0);
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('a downloaded song whose reload fails retries the file', () async {
    // The queue song plays from its downloaded file (see setUp). The
    // watchdog reload is refused once, as a source error is: the retry
    // must load the file again, not go looking for a stream URL.
    final loads = platform.loads.length;
    platform.failNextLoads = 1;
    await die();
    expect(platform.loads, hasLength(loads + 2));
    String uriOf(AudioSourceMessage source) => switch (source) {
      UriAudioSourceMessage(:final uri) => uri,
      ConcatenatingAudioSourceMessage(:final children) => uriOf(children.first),
      ClippingAudioSourceMessage(:final child) => uriOf(child),
      _ => '',
    };
    expect(
      uriOf(platform.loads.last.audioSourceMessage),
      endsWith('pubspec.yaml'),
    );
    expect(platform.loads.last.initialPosition!.inSeconds, _spot.inSeconds);
    expect(handler.currentQueueIndex, 0);
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('a reload that fails stays on the song and its spot', () async {
    platform.failLoads = true;
    await die();
    // Past the delay after which a failed song is skipped.
    await Future<void>.delayed(const Duration(seconds: 3));
    expect(handler.currentQueueIndex, 0);
    expect(handler.audioPlayer.playing, isFalse);

    platform.failLoads = false;
    await handler.play();
    await settle();
    expect(handler.currentQueueIndex, 0);
    expect(platform.loads.last.initialPosition!.inSeconds, _spot.inSeconds);
  });

  test('a song that dies again at the same spot is skipped', () async {
    await die();
    final loads = platform.loads.length;
    await die();
    await Future<void>.delayed(const Duration(seconds: 3));
    await settle();
    expect(handler.currentQueueIndex, 1);
    expect(platform.loads, hasLength(loads + 1));
  });

  test('a song outside the queue does not bring the queue back', () async {
    await handler.playSong({
      'ytid': 'xxx',
      'title': 'Shared',
      'artist': 'Artist',
      'duration': 60,
    });
    await settle();
    final loads = platform.loads.length;
    await die();
    expect(platform.loads, hasLength(loads));
    expect(handler.mediaItem.value?.extras?['ytid'], 'xxx');
  });

  test(
    'the same song outside the queue does not bring the queue back',
    () async {
      // A shared link for the song the queue is already on: same ytid,
      // but not the queue entry.
      await handler.playSong({
        'ytid': 'aaa',
        'title': 'Shared',
        'artist': 'Artist',
        'duration': 60,
      });
      await settle();
      final loads = platform.loads.length;
      await die();
      expect(platform.loads, hasLength(loads));
      expect(handler.mediaItem.value?.extras?['ytid'], 'aaa');
      expect(handler.currentQueueIndex, 0);
    },
  );

  test('a song outside the queue carrying a queue entry id inherited from '
      'its map does not bring the queue back', () async {
    // The map arrives with the current entry's identity in it, as a
    // song copied out of the queue would: played on its own, it must
    // not inherit that identity.
    await handler.playSong({
      'ytid': 'aaa',
      'title': 'Shared',
      'artist': 'Artist',
      'duration': 60,
      'queueEntryId': handler.currentSong!['queueEntryId'],
    });
    await settle();
    final loads = platform.loads.length;
    await die();
    expect(platform.loads, hasLength(loads));
    expect(handler.mediaItem.value?.extras?['ytid'], 'aaa');
    expect(handler.currentQueueIndex, 0);
  });

  test(
    'the same song twice in the queue reloads the entry that died',
    () async {
      // Downloaded, so the reload needs no fresh URL lookup.
      userOfflineSongs.value = [
        {
          'ytid': 'aaa',
          'title': 'Song aaa',
          'artist': 'Artist',
          'audioPath': 'pubspec.yaml',
        },
      ];
      addTearDown(() => userOfflineSongs.value = []);
      await handler.addPlaylistToQueue(
        [_songs[0], _songs[1], _songs[0]],
        replace: true,
        startIndex: 2,
      );
      await settle();
      expect(handler.currentQueueIndex, 2);
      expect(handler.currentSong?['ytid'], 'aaa');
      // Two entries, one song: the identities differ, and the reload
      // must land on the second entry, not the first with that ytid.
      expect(
        handler.browserQueue[2]['queueEntryId'],
        isNot(handler.browserQueue[0]['queueEntryId']),
      );
      final loads = platform.loads.length;
      await die();
      expect(platform.loads, hasLength(loads + 1));
      expect(platform.loads.last.initialPosition!.inSeconds, _spot.inSeconds);
      expect(handler.currentQueueIndex, 2);
      expect(
        handler.mediaItem.value?.id,
        handler.browserQueue[2]['queueEntryId'],
      );
    },
  );

  test('dying right after seeking back, or after a SponsorBlock segment '
      'change, reloads the same entry at the new spot', () async {
    // Seek back first: the reload keeps the seek target, not where
    // the song was before the seek.
    platform.current!.emit(
      const Duration(seconds: 45),
      ProcessingStateMessage.ready,
    );
    await settle();
    await handler.seek(const Duration(seconds: 10));
    await settle();
    var loads = platform.loads.length;
    await dieAt(const Duration(seconds: 10));
    expect(platform.loads, hasLength(loads + 1));
    expect(platform.loads.last.initialPosition!.inSeconds, 10);
    expect(handler.currentQueueIndex, 0);

    // Then with a SponsorBlock cut (0:10-0:20): dying in the second
    // clip reloads that clip at its own spot, not the first clip or
    // the whole-song time inside it.
    sponsorBlockSupport.value = true;
    userOfflineSongs.value = [
      {
        'ytid': 'aaa',
        'title': 'Song aaa',
        'artist': 'Artist',
        'audioPath': 'pubspec.yaml',
        'sponsorSegments': [
          {'start': 10, 'end': 20},
        ],
      },
    ];
    addTearDown(() => userOfflineSongs.value = []);
    await handler.skipToSong(0);
    await settle();
    loads = platform.loads.length;
    await dieAt(const Duration(seconds: 5), index: 1);
    expect(platform.loads, hasLength(loads + 1));
    expect(platform.loads.last.initialIndex, 1);
    expect(platform.loads.last.initialPosition!.inSeconds, 5);
    expect(handler.currentQueueIndex, 0);
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('paused while dead, nothing is loaded', () async {
    platform.current!.emit(_spot, ProcessingStateMessage.idle, error: 0);
    await settle();
    final loads = platform.loads.length;
    await handler.pause();
    await Future<void>.delayed(const Duration(milliseconds: 3500));
    expect(platform.loads, hasLength(loads));
  });
}
