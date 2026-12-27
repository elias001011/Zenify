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

  /// Every seek and shuffle-mode change the handler asked for, in order.
  final seeks = <SeekRequest>[];
  final shuffleModes = <ShuffleModeMessage>[];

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
  int _currentIndex = 0;

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;

  void emit(
    Duration position,
    ProcessingStateMessage state, {
    int currentIndex = 0,
  }) {
    _currentIndex = currentIndex;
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
    platform.seeks.add(request);
    // A seek without an index stays in the entry playing.
    emit(
      request.position ?? Duration.zero,
      ProcessingStateMessage.ready,
      currentIndex: request.index ?? _currentIndex,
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
  ) async {
    platform.shuffleModes.add(request.shuffleMode);
    return SetShuffleModeResponse();
  }

  @override
  Future<DisposeResponse> dispose(DisposeRequest request) async {
    _playing?.complete();
    return DisposeResponse();
  }
}

Duration _s(num seconds) => Duration(microseconds: (seconds * 1e6).round());

/// The player's clock creeps even at a thousandth of the speed.
Matcher closeToDuration(Duration expected) => predicate<Duration>(
  (actual) => (actual - expected).abs() < const Duration(seconds: 1),
  'within a second of $expected',
);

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
      await addOrUpdateData<Map>(
        'cache',
        'song_${song['ytid']}_${audioQualitySetting.value}_url',
        {
          'url': 'http://127.0.0.1/${song['ytid']}.mp3',
          'headers': <String, String>{},
        },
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

  test('restarting the playing song seeks without naming its index', () async {
    // On the desktop an index in the seek jumps mpv to that playlist
    // entry and reloads it, even the one playing, and the bar flashes
    // the old position while it does. Restarting the first clip names
    // no index, like a seek inside the playing clip.
    await startSong(1);
    await at(30);
    platform.seeks.clear();

    await handler.skipToPrevious();
    await settle();

    expect(handler.currentQueueIndex, 1);
    expect(platform.seeks, hasLength(1));
    expect(platform.seeks.single.position, Duration.zero);
    expect(platform.seeks.single.index, isNull);
  });

  group('previous on the first song of a repeating queue', () {
    test('wraps to the last song, as next wraps to the first', () async {
      repeatNotifier.value = AudioServiceRepeatMode.all;
      await startSong(0);
      await at(1);

      await handler.skipToPrevious();
      await settle();

      expect(handler.currentQueueIndex, 2);
      expect(handler.currentSong?['ytid'], 'ccc');
    });

    test('past the restart threshold it still restarts', () async {
      repeatNotifier.value = AudioServiceRepeatMode.all;
      await startSong(0);
      await at(30);

      await handler.skipToPrevious();
      await settle();

      expect(handler.currentQueueIndex, 0);
      expect(handler.currentSong?['ytid'], 'aaa');
    });

    test('without repeat it restarts, there is nowhere to wrap to', () async {
      await startSong(0);
      await at(1);

      await handler.skipToPrevious();
      await settle();

      expect(handler.currentQueueIndex, 0);
      expect(handler.currentSong?['ytid'], 'aaa');
    });

    test(
      'wrapping wins over the history, so the queue does not grow',
      () async {
        repeatNotifier.value = AudioServiceRepeatMode.all;
        await startSong(0);
        await at(60);
        platform.emit(_s(60), state: ProcessingStateMessage.completed);
        await settle();
        await startSong(0);
        await at(1);

        await handler.skipToPrevious();
        await settle();

        // The last song is already in the queue; taking it from the
        // history would paste a copy at the front on every press.
        expect(handler.queue.value, hasLength(3));
        expect(handler.currentQueueIndex, 2);
        expect(handler.currentSong?['ytid'], 'ccc');
      },
    );
  });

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
      final item = MediaItem(
        id: 'entry-aaa',
        title: 'Song aaa',
        extras: {'ytid': 'aaa', 'queueEntryId': handler.queue.value[0].id},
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

    test('a whole-song seek lands in the clip that holds it', () async {
      // The cast release hands back the receiver's whole-song time. With
      // 1:00-1:30 cut, 2:50 is 1:20 into the second clip; seeking the
      // player to a raw 2:50 would resume at 4:20 of the song.
      platform.songLength = const Duration(seconds: 300);
      final item = MediaItem(
        id: 'entry-aaa',
        title: 'Song aaa',
        extras: {'ytid': 'aaa', 'queueEntryId': handler.queue.value[0].id},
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

      await handler.seekWholeSong(const Duration(seconds: 170));
      await settle();

      // Inside the clip already playing, the seek names no index: on
      // the desktop an index makes mpv jump to that playlist entry
      // and reload it, even when it is the one playing.
      expect(platform.seeks.last.index, isNull);
      expect(platform.seeks.last.position, const Duration(seconds: 80));

      // A time in another clip still names that clip.
      await handler.seekWholeSong(const Duration(seconds: 30));
      await settle();
      expect(platform.seeks.last.index, 0);
      expect(platform.seeks.last.position, const Duration(seconds: 30));
    });

    test(
      'system controls see and seek whole-song time, the bar clip time',
      () async {
        // Second song in the queue, so previous has somewhere to step
        // back to. SponsorBlock cut 1:00-1:30 out of its 5:00: at 2:30
        // of the song the player reports 1:00, inside the second clip.
        await startSong(1);
        platform.songLength = const Duration(seconds: 300);
        final item = MediaItem(
          id: 'entry-bbb',
          title: 'Song bbb',
          extras: {'ytid': 'bbb', 'queueEntryId': handler.queue.value[1].id},
        );
        final child = AudioSource.uri(
          Uri.parse('http://127.0.0.1/bbb.mp3'),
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

        // The bar keeps the clip's scale; the notification, lock screen
        // and MPRIS get the whole song's, against its whole duration.
        expect(handler.currentPositionData.position, closeToDuration(_s(60)));
        // Synced lyrics read the same snapshot in whole-song time.
        expect(
          handler.currentPositionData.wholeSongPosition,
          closeToDuration(_s(150)),
        );
        expect(
          handler.playbackState.value.updatePosition,
          closeToDuration(_s(150)),
        );

        // Dragging the system seek bar to 4:00 lands at 4:00 of the
        // song (2:30 into the second clip), not 5:30. It is inside
        // the clip already playing, so the seek names no index and
        // the desktop player does not reload the entry.
        await handler.seek(const Duration(seconds: 240));
        await settle();
        expect(platform.seeks.last.index, isNull);
        expect(platform.seeks.last.position, const Duration(seconds: 150));

        // Just past the cut the clip is only 0:02 in, but the song is
        // 1:32 in: previous restarts it instead of stepping back.
        platform.emit(const Duration(seconds: 2), currentIndex: 1);
        await settle();
        platform.seeks.clear();
        await handler.skipToPrevious();
        await settle();
        expect(handler.currentQueueIndex, 1);
        expect(platform.seeks.last.index, 0);
        expect(platform.seeks.last.position, Duration.zero);
      },
    );

    test('previous steps back just after a cut at the song start', () async {
      // SponsorBlock cut 0:00-0:10 out of the second song: one second
      // heard is 0:11 in whole-song time, but only just into the song,
      // so previous steps back instead of restarting it forever.
      Future<void> playCutSongAt(Duration clipPosition) async {
        await startSong(1);
        platform.songLength = const Duration(seconds: 300);
        final item = MediaItem(
          id: 'entry-bbb',
          title: 'Song bbb',
          extras: {'ytid': 'bbb', 'queueEntryId': handler.queue.value[1].id},
        );
        final child = AudioSource.uri(
          Uri.parse('http://127.0.0.1/bbb.mp3'),
          tag: item,
        );
        await handler.audioPlayer.setAudioSources([
          ClippingAudioSource(
            child: child,
            start: const Duration(seconds: 10),
            end: const Duration(seconds: 60),
            tag: item,
          ),
          ClippingAudioSource(
            child: child,
            start: const Duration(seconds: 90),
            tag: item,
          ),
        ], initialPosition: clipPosition);
        platform.emit(clipPosition);
        await settle();
      }

      await playCutSongAt(const Duration(seconds: 1));
      await handler.skipToPrevious();
      await settle();
      expect(handler.currentQueueIndex, 0);
      expect(handler.currentSong?['ytid'], 'aaa');

      // Six seconds heard past the same cut is into the song:
      // previous restarts it.
      await playCutSongAt(const Duration(seconds: 6));
      platform.seeks.clear();
      await handler.skipToPrevious();
      await settle();
      expect(handler.currentQueueIndex, 1);
      // Already in the first clip, so the restart names no index: on
      // the desktop naming it would reload the entry in mpv.
      expect(platform.seeks.last.index, isNull);
      expect(platform.seeks.last.position, Duration.zero);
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

      // Before Play the bar already shows where Play lands: 1:00 into the
      // second clip (which runs 1:30-5:00, so 3:30 long), not 2:30 of 5:00.
      expect(handler.currentPositionData.position, const Duration(seconds: 60));
      expect(
        handler.currentPositionData.duration,
        const Duration(seconds: 210),
      );

      // Dragging the bar before Play seeks inside that clip: 0:30 on the
      // bar is 2:00 into the whole song, which is what gets saved.
      await handler.seekDisplayed(const Duration(seconds: 30));
      await settle();
      expect(handler.currentPositionData.position, const Duration(seconds: 30));
      final saved = Hive.box('userNoBackup').get('playbackQueuePosition');
      expect(saved['ms'], 120000);

      platform.songLength = const Duration(seconds: 300);
      platform.loads.clear();
      await handler.play();
      await settle();

      // The bar's 0:30 is 0:30 into the second clip, not into the first.
      expect(platform.loads.last.initialIndex, 1);
      expect(platform.loads.last.initialPosition, const Duration(seconds: 30));
    });
  });

  group('shuffle and repeating a clipped song', () {
    test(
      'shuffle is the queue order alone, never the player shuffle mode',
      () async {
        await startSong(0);
        platform.shuffleModes.clear();

        await handler.setShuffleMode(AudioServiceShuffleMode.all);
        await settle();

        // The queue itself is shuffled by hand, current song first...
        expect(
          handler.queue.value.map((item) => item.extras?['ytid']).toSet(),
          {'aaa', 'bbb', 'ccc'},
        );
        expect(handler.currentSong?['ytid'], 'aaa');
        expect(shuffleNotifier.value, isTrue);
        // ...and the player's own shuffle stays off: with SponsorBlock it
        // shuffled the clips of one song, so resuming in a later clip
        // played the beginning again after the end.
        expect(platform.shuffleModes, isNot(contains(ShuffleModeMessage.all)));
        expect(handler.audioPlayer.shuffleModeEnabled, isFalse);

        await handler.setShuffleMode(AudioServiceShuffleMode.none);
        await settle();
        expect(handler.currentSong?['ytid'], 'aaa');
      },
    );

    test('playing a clipped song again starts at its first clip', () async {
      await startSong(0);
      // The player is in the second SponsorBlock clip of the song.
      final item = MediaItem(
        id: 'entry-aaa',
        title: 'Song aaa',
        extras: {'ytid': 'aaa', 'queueEntryId': handler.queue.value[0].id},
      );
      final child = AudioSource.uri(
        Uri.parse('http://127.0.0.1/aaa.mp3'),
        tag: item,
      );
      await handler.audioPlayer.setAudioSources(
        [
          ClippingAudioSource(
            child: child,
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
        initialPosition: const Duration(seconds: 30),
      );
      platform.emit(_s(30), currentIndex: 1);
      await settle();
      expect(handler.audioPlayer.currentIndex, 1);
      platform.seeks.clear();

      await handler.playAgain();
      await settle();

      // A seek without an index stays in the current clip.
      expect(platform.seeks.last.position, Duration.zero);
      expect(platform.seeks.last.index, 0);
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
