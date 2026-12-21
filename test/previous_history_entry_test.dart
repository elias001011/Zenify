import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:just_audio/just_audio.dart'
    show AudioSource, ClippingAudioSource, ProcessingState;
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:musify/main.dart' show audioHandler;
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/common_services.dart' show userOfflineSongs;
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/settings_manager.dart';

import 'support/app_harness.dart';

/// A player platform that plays nothing and keeps a log of what the handler
/// asks of it. The test decides where the song is, with [emit].
class _Platform extends JustAudioPlatform {
  /// Every volume the handler sent to a player and every play request, in
  /// order, across the players it created.
  final log = <Object>[];
  _Player? current;
  Duration songLength = const Duration(seconds: 60);

  /// Holds the next load until [heldLoad] completes, as a slow stream would.
  bool holdNextLoad = false;
  Completer<void>? heldLoad;

  /// Every load the handler asked for, in order.
  final loads = <LoadRequest>[];

  List<double> get volumes => log.whereType<double>().toList();
  double get lastVolume => volumes.last;

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async =>
      current = _Player(this, request.id);

  @override
  Future<DisposePlayerResponse> disposePlayer(
    DisposePlayerRequest request,
  ) async => DisposePlayerResponse();

  /// A position update from the player, as ExoPlayer or libmpv would send.
  void emit(
    Duration position, {
    ProcessingStateMessage state = ProcessingStateMessage.ready,
    int currentIndex = 0,
  }) => current!.emit(position, state, currentIndex: currentIndex);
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
    int currentIndex = 0,
  }) {
    _events.add(
      PlaybackEventMessage(
        processingState: state,
        updateTime: DateTime.now(),
        updatePosition: position,
        bufferedPosition: platform.songLength,
        duration: platform.songLength,
        icyMetadata: null,
        currentIndex: currentIndex,
        androidAudioSessionId: null,
      ),
    );
  }

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    platform.loads.add(request);
    if (platform.holdNextLoad) {
      platform.holdNextLoad = false;
      await (platform.heldLoad = Completer<void>()).future;
    }
    emit(
      request.initialPosition ?? Duration.zero,
      ProcessingStateMessage.ready,
      currentIndex: request.initialIndex ?? 0,
    );
    return LoadResponse(duration: platform.songLength);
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
    _playing?.complete();
    return PauseResponse();
  }

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    emit(
      request.position ?? Duration.zero,
      ProcessingStateMessage.ready,
      currentIndex: request.index ?? 0,
    );
    return SeekResponse();
  }

  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest request) async {
    platform.log.add(request.volume);
    return SetVolumeResponse();
  }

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

Duration _s(num seconds) => Duration(microseconds: (seconds * 1e6).round());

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

  setUp(() async {
    // The desktop player: the phone's would reach for audio session plugins.
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    previousPlatform = JustAudioPlatform.instance;
    platform = _Platform();
    JustAudioPlatform.instance = platform;
    songFadeSeconds.value = 6;
    repeatNotifier.value = AudioServiceRepeatMode.none;
    shuffleNotifier.value = false;
    offlineMode.value = false;
    playNextSongAutomatically.value = false;
    wrappedEnabled.value = false;
    sponsorBlockSupport.value = false;
    for (final song in _songs) {
      await addOrUpdateData<String>(
        'cache',
        'song_${song['ytid']}_${audioQualitySetting.value}_url',
        'http://127.0.0.1/${song['ytid']}.mp3',
      );
    }
    // A new handler restores the queue the last one saved.
    await Hive.box('userNoBackup').clear();
    audioHandler = handler = MusifyAudioHandler();
    // The player's own clock runs on real time. At a thousandth of the speed
    // it hardly moves, so the positions the test sends decide the song's.
    await handler.audioPlayer.setSpeed(0.001);
    await handler.addPlaylistToQueue(_songs);
  });

  tearDown(() async {
    await handler.cancelSleepTimer();
    await handler.stop();
    await handler.audioPlayer.dispose();
    JustAudioPlatform.instance = previousPlatform;
  });

  /// Lets what a platform event or a call set going finish.
  Future<void> settle() => pumpEventQueue(times: 100);

  Future<void> startSong(int index) async {
    await handler.skipToSong(index);
    await settle();
    expect(handler.currentQueueIndex, index);
    expect(handler.audioPlayer.playing, isTrue);
  }

  Future<void> at(num seconds) async {
    platform.emit(_s(seconds));
    await settle();
  }

  /// A new handler over a saved queue, as when the app reopens paused on
  /// the song it stopped at.
  Future<void> restoreQueue({
    int index = 1,
    Duration position = const Duration(seconds: 30),
    int duration = 60,
  }) async {
    await handler.persistPlaybackState();
    await handler.stop();
    await handler.audioPlayer.dispose();
    final box = Hive.box('userNoBackup');
    await box.clear();
    await box.put('playbackQueue', {
      'version': 1,
      'songs': [
        for (final song in _songs)
          {
            'ytid': song['ytid'],
            'queueEntryId': 'entry-${song['ytid']}',
            'title': song['title'],
            'artist': song['artist'],
            'duration': duration,
          },
      ],
      'index': index,
      'keepGoing': false,
    });
    await box.put('playbackQueuePosition', {
      'entry': 'entry-${_songs[index]['ytid']}',
      'ms': position.inMilliseconds,
    });
    audioHandler = handler = MusifyAudioHandler();
    await handler.audioPlayer.setSpeed(0.001);
    await settle();
  }

  test(
    'previous from the history gives the song a new queue entry id',
    () async {
      await startSong(0);
      await at(60);
      platform.emit(_s(60), state: ProcessingStateMessage.completed);
      await settle();
      await handler.skipToPrevious();
      await settle();
      await handler.skipToPrevious();
      await settle();
      final ids = [for (final s in handler.queue.value) s.id];
      expect(
        ids.toSet().length,
        ids.length,
        reason: 'duplicate queue entry ids',
      );
    },
  );

  test(
    'previous while the next song loads goes back to the one playing',
    () async {
      await startSong(0);
      await at(30);

      // Next is tapped by mistake; its load is still in flight, and the
      // player still holds the first song at 0:30.
      platform.holdNextLoad = true;
      final next = handler.skipToNext();
      await settle();
      expect(handler.currentQueueIndex, 1);

      await handler.skipToPrevious();
      await settle();
      platform.heldLoad!.complete();
      await next;
      await settle();

      expect(handler.currentQueueIndex, 0);
      expect(handler.currentSong?['ytid'], 'aaa');
      expect(handler.audioPlayer.playing, isTrue);
    },
  );

  test(
    'previous restarting a restored song keeps it paused when asked',
    () async {
      await restoreQueue();
      expect(handler.currentQueueIndex, 1);
      expect(handler.audioPlayer.playing, isFalse);

      // The Linux media panel passes playWhenReady: false while paused.
      // At 0:30 into the song, previous restarts it instead of stepping
      // back, and the restart must not start playing.
      await handler.skipToPrevious(playWhenReady: false);
      await settle();

      expect(handler.currentQueueIndex, 1);
      expect(handler.audioPlayer.playing, isFalse);
      expect(
        handler.audioPlayer.position,
        lessThan(const Duration(seconds: 1)),
      );
    },
  );

  group('SponsorBlock clips', () {
    test('the saved position is the time in the whole song', () async {
      // SponsorBlock cut 1:00-1:30 out: the second clip starts at 1:30,
      // and the player reports positions inside the clip alone.
      platform.songLength = const Duration(seconds: 300);
      const item = MediaItem(
        id: 'entry-aaa',
        title: 'Song aaa',
        extras: {'ytid': 'aaa'},
      );
      final child = AudioSource.uri(
        Uri.parse('http://127.0.0.1/aaa.mp3'),
        tag: item,
      );
      await handler.audioPlayer.setAudioSources(
        [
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
        initialIndex: 1,
        initialPosition: const Duration(seconds: 60),
      );
      platform.emit(const Duration(seconds: 60), currentIndex: 1);
      await settle();

      await handler.persistPlaybackState();

      // 1:00 into the clip that starts at 1:30 is 2:30 into the song.
      final saved = Hive.box('userNoBackup').get('playbackQueuePosition');
      expect(saved['ms'], inInclusiveRange(149000, 151000));
    });

    test('a restored position lands in its clip', () async {
      final directory = await Directory.systemTemp.createTemp('zenify_p3');
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/bbb.mp3');
      await file.writeAsBytes([0]);
      userOfflineSongs.value = [
        {
          'ytid': 'bbb',
          'title': 'Song bbb',
          'artist': 'Artist',
          'audioPath': file.path,
          'sponsorSegments': [
            {'start': 60, 'end': 90},
          ],
        },
      ];
      addTearDown(() => userOfflineSongs.value = []);
      sponsorBlockSupport.value = true;

      await restoreQueue(position: const Duration(seconds: 150), duration: 300);
      platform.songLength = const Duration(seconds: 300);
      platform.loads.clear();
      await handler.play();
      await settle();

      // 2:30 is 1:00 into the second clip, not 2:30 into the first.
      expect(platform.loads.last.initialIndex, 1);
      expect(platform.loads.last.initialPosition, const Duration(seconds: 60));
    });
  });

  group('a song that fails to load', () {
    // Offline mode with no local copy is a load that cannot succeed.
    Future<void> failToLoad(int index) async {
      offlineMode.value = true;
      await handler.skipToSong(index);
      await settle();
    }

    test('stays shown, stopped, and Play loads it again', () async {
      await startSong(1);
      await failToLoad(2);

      expect(handler.currentQueueIndex, 2);
      expect(handler.mediaItem.value?.extras?['ytid'], 'ccc');
      expect(handler.audioPlayer.playing, isFalse);
      expect(handler.audioPlayer.processingState, ProcessingState.idle);

      offlineMode.value = false;
      await handler.play();
      await settle();
      expect(handler.currentQueueIndex, 2);
      expect(handler.mediaItem.value?.extras?['ytid'], 'ccc');
      expect(handler.audioPlayer.playing, isTrue);
    });

    test('moves on without going back, then stops on the last', () async {
      await startSong(0);
      final shown = <int?>[];
      final listening = handler.playbackState
          .map((state) => state.queueIndex)
          .listen(shown.add);
      addTearDown(listening.cancel);

      await failToLoad(1);
      // The next song is tried after a short wait.
      await Future<void>.delayed(const Duration(milliseconds: 2600));
      await settle();

      expect(handler.currentQueueIndex, 2);
      expect(handler.audioPlayer.playing, isFalse);
      expect(shown.skipWhile((index) => index != 1), isNot(contains(0)));
    });
  });
}
