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
  bool holdNextPause = false;
  Completer<void>? heldPause;
  Completer<void>? heldLoad;
  final heldLoads = <Completer<void>>[];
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

  /// The playing song reaches its end, as the player reports it.
  void complete() => _emit(ProcessingStateMessage.completed);

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    platform.loads.add(request);
    if (platform.holdNextLoad) {
      platform.holdNextLoad = false;
      _emit(ProcessingStateMessage.loading);
      final held = Completer<void>();
      platform.heldLoad = held;
      platform.heldLoads.add(held);
      await held.future;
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
    if (platform.holdNextPause) {
      platform.holdNextPause = false;
      final held = Completer<void>();
      platform.heldPause = held;
      await held.future;
    }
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
    {
      'ytid': id,
      'title': 'Song $id',
      'artist': 'Artist',
      'duration': 60,
      'audioPath': 'pubspec.yaml',
    },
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

  List<Object?> queueIds() =>
      handler.browserQueue.map((song) => song['ytid']).toList();

  /// The song whose audio the player actually holds, whatever the
  /// title on screen says.
  Object? playerSourceId() =>
      (handler.audioPlayer.sequenceState.currentSource?.tag as MediaItem?)
          ?.extras?['ytid'];

  Future<void> addFourthSong() async {
    await handler.addToQueue({
      'ytid': 'ddd',
      'title': 'Song ddd',
      'artist': 'Artist',
      'duration': 60,
      'audioPath': 'pubspec.yaml',
    });
    await settle();
    expect(queueIds(), ['aaa', 'bbb', 'ccc', 'ddd']);
    expect(handler.currentSong?['ytid'], 'aaa');
  }

  void releaseHeldLoads() {
    for (final held in platform.heldLoads) {
      if (!held.isCompleted) held.complete();
    }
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
    await handler.skipToSong(0);
    await settle();
    expect(handler.audioPlayer.playing, isTrue);
    expect(queueIds(), ['aaa', 'bbb', 'ccc']);
  });

  tearDown(() async {
    releaseHeldLoads();
    await handler.stop();
    await handler.audioPlayer.dispose();
    JustAudioPlatform.instance = previousPlatform;
  });

  test('clearing the queue keeps the load of the song it keeps', () async {
    platform.holdNextLoad = true;
    final skipping = handler.skipToSong(1);
    await settle();
    expect(handler.currentSong?['ytid'], 'bbb');

    handler.clearQueue();
    expect(queueIds(), ['bbb']);
    expect(handler.currentQueueIndex, 0);

    // The kept song is the one loading: asking for it again is the
    // duplicate the guard exists for, not a second load.
    final loads = platform.loads.length;
    final again = handler.skipToSong(0);
    await settle();
    expect(platform.loads, hasLength(loads));

    platform.heldLoad!.complete();
    await skipping;
    await again;
    await settle();
    expect(handler.currentQueueIndex, 0);
    expect(handler.currentSong?['ytid'], 'bbb');
    expect(handler.mediaItem.value?.extras?['ytid'], 'bbb');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('a kept song whose load fails is retried by Play, not the song '
      'before it', () async {
    // The load and its plain retry; the next retry looks for another
    // copy of the file, finds none and loads nothing.
    platform
      ..failNextLoads = 2
      ..holdNextLoad = true;
    final skipping = handler.skipToSong(1);
    await settle();
    handler.clearQueue();
    platform.heldLoad!.complete();
    await skipping;
    await settle();
    expect(queueIds(), ['bbb']);
    expect(handler.currentQueueIndex, 0);
    expect(handler.audioPlayer.playing, isFalse);

    // Nothing follows the only song left: no advance to a removed one.
    final loads = platform.loads.length;
    await pastErrorDelay();
    expect(platform.loads, hasLength(loads));
    expect(handler.currentQueueIndex, 0);

    // Play loads the kept song again instead of resuming 'aaa', which
    // is no longer in the queue.
    await handler.play();
    await settle();
    expect(platform.loads, hasLength(loads + 1));
    expect(handler.currentSong?['ytid'], 'bbb');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('shuffling during a load does not block the song that lands on '
      'the loading index', () async {
    platform.holdNextLoad = true;
    final skipping = handler.skipToSong(1);
    await settle();
    expect(handler.currentSong?['ytid'], 'bbb');

    await handler.setShuffleMode(AudioServiceShuffleMode.all);
    // The loading song goes first; another song takes its old index.
    expect(queueIds().first, 'bbb');
    expect(handler.currentQueueIndex, 0);
    final tapped = queueIds()[1];

    final loads = platform.loads.length;
    final tapping = handler.skipToSong(1);
    await settle();
    expect(platform.loads, hasLength(loads + 1));

    platform.heldLoad!.complete();
    await skipping;
    await tapping;
    await settle();
    expect(handler.currentQueueIndex, 1);
    expect(handler.currentSong?['ytid'], tapped);
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('restoring the order during a load does not block the song that '
      'lands on the loading index', () async {
    await handler.skipToSong(2);
    await settle();
    await handler.setShuffleMode(AudioServiceShuffleMode.all);
    // 'ccc' first, then the other two in some order: the song loading
    // from the last place restores to one of the first two.
    expect(queueIds().first, 'ccc');
    final loading = queueIds()[2];

    platform.holdNextLoad = true;
    final skipping = handler.skipToSong(2);
    await settle();
    expect(handler.currentSong?['ytid'], loading);

    await handler.setShuffleMode(AudioServiceShuffleMode.none);
    expect(queueIds(), ['aaa', 'bbb', 'ccc']);
    expect(handler.currentSong?['ytid'], loading);
    expect(handler.currentQueueIndex, isNot(2));

    final loads = platform.loads.length;
    final tapping = handler.skipToSong(2);
    await settle();
    expect(platform.loads, hasLength(loads + 1));

    platform.heldLoad!.complete();
    await skipping;
    await tapping;
    await settle();
    expect(handler.currentQueueIndex, 2);
    expect(handler.currentSong?['ytid'], 'ccc');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('a load that fails after a shuffle advances from the new '
      'place', () async {
    platform
      ..failNextLoads = 3
      ..holdNextLoad = true;
    final skipping = handler.skipToSong(1);
    await settle();
    await handler.setShuffleMode(AudioServiceShuffleMode.all);
    expect(queueIds().first, 'bbb');
    final next = queueIds()[1];

    platform.heldLoad!.complete();
    await skipping;
    await settle();
    expect(handler.currentQueueIndex, 0);
    expect(handler.audioPlayer.playing, isFalse);

    await pastErrorDelay();
    expect(handler.currentQueueIndex, 1);
    expect(handler.currentSong?['ytid'], next);
    expect(handler.audioPlayer.playing, isTrue);
  });

  test(
    'shuffling in the error delay still advances to the next song',
    () async {
      platform.failNextLoads = 3;
      await handler.skipToSong(1);
      await settle();
      expect(handler.currentQueueIndex, 1);
      expect(handler.audioPlayer.playing, isFalse);

      await handler.setShuffleMode(AudioServiceShuffleMode.all);
      expect(queueIds().first, 'bbb');
      final next = queueIds()[1];

      await pastErrorDelay();
      expect(handler.currentQueueIndex, 1);
      expect(handler.currentSong?['ytid'], next);
      expect(handler.audioPlayer.playing, isTrue);
    },
  );

  test('clearing the queue in the error delay does not replay the '
      'failed song under repeat all', () async {
    repeatNotifier.value = AudioServiceRepeatMode.all;
    platform.failNextLoads = 3;
    await handler.skipToSong(1);
    await settle();
    expect(handler.currentQueueIndex, 1);

    handler.clearQueue();
    expect(queueIds(), ['bbb']);

    final loads = platform.loads.length;
    await pastErrorDelay();
    expect(platform.loads, hasLength(loads));
    expect(handler.currentQueueIndex, 0);
    expect(handler.audioPlayer.playing, isFalse);
  });

  test('a lone song under repeat all still retries itself after a '
      'failure', () async {
    handler.clearQueue();
    expect(queueIds(), ['aaa']);
    repeatNotifier.value = AudioServiceRepeatMode.all;
    platform.failNextLoads = 3;
    final loads = platform.loads.length;
    await handler.skipToSong(0);
    await settle();
    expect(handler.audioPlayer.playing, isFalse);

    await pastErrorDelay();
    expect(platform.loads, hasLength(loads + 4));
    expect(handler.currentQueueIndex, 0);
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('clearing the queue during a load does not replay the failed '
      'song under repeat all', () async {
    repeatNotifier.value = AudioServiceRepeatMode.all;
    platform
      ..failNextLoads = 2
      ..holdNextLoad = true;
    final skipping = handler.skipToSong(1);
    await settle();
    expect(handler.currentSong?['ytid'], 'bbb');

    handler.clearQueue();
    expect(queueIds(), ['bbb']);

    platform.heldLoad!.complete();
    await skipping;
    await settle();
    expect(handler.currentQueueIndex, 0);
    expect(handler.audioPlayer.playing, isFalse);

    final loads = platform.loads.length;
    await pastErrorDelay();
    expect(platform.loads, hasLength(loads));
    expect(handler.currentQueueIndex, 0);
    expect(handler.audioPlayer.playing, isFalse);
  });

  test('removing the other songs during a load does not replay the '
      'failed song under repeat all', () async {
    repeatNotifier.value = AudioServiceRepeatMode.all;
    platform
      ..failNextLoads = 2
      ..holdNextLoad = true;
    final skipping = handler.skipToSong(1);
    await settle();
    expect(handler.currentSong?['ytid'], 'bbb');

    await handler.removeFromQueue(0);
    await handler.removeFromQueue(1);
    expect(queueIds(), ['bbb']);
    expect(handler.currentQueueIndex, 0);

    platform.heldLoad!.complete();
    await skipping;
    await settle();
    expect(handler.audioPlayer.playing, isFalse);

    final loads = platform.loads.length;
    await pastErrorDelay();
    expect(platform.loads, hasLength(loads));
    expect(handler.currentQueueIndex, 0);
    expect(handler.audioPlayer.playing, isFalse);
  });

  test('clearing the queue during a load does not replay the failed '
      'song under repeat one', () async {
    repeatNotifier.value = AudioServiceRepeatMode.one;
    platform
      ..failNextLoads = 2
      ..holdNextLoad = true;
    final skipping = handler.skipToSong(1);
    await settle();

    handler.clearQueue();
    expect(queueIds(), ['bbb']);

    platform.heldLoad!.complete();
    await skipping;
    await settle();
    expect(handler.audioPlayer.playing, isFalse);

    final loads = platform.loads.length;
    await pastErrorDelay();
    expect(platform.loads, hasLength(loads));
    expect(handler.currentQueueIndex, 0);
    expect(handler.audioPlayer.playing, isFalse);
  });

  test('a lone song under repeat all stops retrying at the error '
      'cap', () async {
    handler.clearQueue();
    expect(queueIds(), ['aaa']);
    repeatNotifier.value = AudioServiceRepeatMode.all;
    platform.failNextLoads = 20;
    final loads = platform.loads.length;

    await handler.skipToSong(0);
    await settle();
    expect(handler.audioPlayer.playing, isFalse);

    // Two refused loads per attempt; the third failure stops instead
    // of scheduling another retry.
    await pastErrorDelay();
    await pastErrorDelay();
    expect(platform.loads, hasLength(loads + 6));
    expect(handler.audioPlayer.playing, isFalse);

    await pastErrorDelay();
    expect(platform.loads, hasLength(loads + 6));
    expect(queueIds(), ['aaa']);
    expect(handler.currentQueueIndex, 0);
    expect(handler.audioPlayer.playing, isFalse);
  });

  test(
    'removing the loading song plays the one that takes its place',
    () async {
      platform.holdNextLoad = true;
      final skipping = handler.skipToSong(1);
      await settle();

      await handler.removeFromQueue(1);
      await settle();
      expect(queueIds(), ['aaa', 'ccc']);
      expect(handler.currentQueueIndex, 1);
      expect(handler.currentSong?['ytid'], 'ccc');
      expect(handler.audioPlayer.playing, isTrue);

      platform.heldLoad!.complete();
      await skipping;
      await settle();
      expect(handler.currentSong?['ytid'], 'ccc');
      expect(handler.audioPlayer.playing, isTrue);
    },
  );

  test('removing a song before the loading one keeps its load', () async {
    platform.holdNextLoad = true;
    final skipping = handler.skipToSong(2);
    await settle();
    expect(handler.currentSong?['ytid'], 'ccc');

    await handler.removeFromQueue(0);
    expect(queueIds(), ['bbb', 'ccc']);
    expect(handler.currentQueueIndex, 1);

    platform.heldLoad!.complete();
    await skipping;
    await settle();
    expect(handler.currentQueueIndex, 1);
    expect(handler.currentSong?['ytid'], 'ccc');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('a second manual choice replaces the first while the automatic '
      'next song is still loading', () async {
    await addFourthSong();

    // 'aaa' ends and the automatic advance to 'bbb' loads slowly.
    platform.holdNextLoad = true;
    platform.current!.complete();
    await settle();
    expect(handler.currentSong?['ytid'], 'bbb');
    final loads = platform.loads.length;

    // The user picks 'ccc' instead, and that load is slow too.
    platform.holdNextLoad = true;
    final choosingC = handler.skipToSong(2);
    await settle();
    expect(handler.currentSong?['ytid'], 'ccc');
    expect(platform.loads, hasLength(loads + 1));

    // Picking 'ddd' while both loads are still out is the latest
    // choice, not a duplicate of the automatic advance.
    final choosingD = handler.skipToSong(3);
    await settle();
    expect(platform.loads, hasLength(loads + 2));
    expect(handler.currentQueueIndex, 3);
    expect(handler.currentSong?['ytid'], 'ddd');
    expect(handler.audioPlayer.playing, isTrue);

    // The stale 'bbb' and 'ccc' loads landing late do not take the
    // queue back from 'ddd'.
    releaseHeldLoads();
    await choosingC;
    await choosingD;
    await settle();
    expect(handler.currentQueueIndex, 3);
    expect(handler.currentSong?['ytid'], 'ddd');
    expect(handler.mediaItem.value?.extras?['ytid'], 'ddd');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('Previous replaces a manual choice made while the automatic '
      'next song is still loading', () async {
    await addFourthSong();

    platform.holdNextLoad = true;
    platform.current!.complete();
    await settle();
    expect(handler.currentSong?['ytid'], 'bbb');

    platform.holdNextLoad = true;
    final choosingC = handler.skipToNext();
    await settle();
    expect(handler.currentSong?['ytid'], 'ccc');

    final goingBack = handler.skipToPrevious();
    await settle();
    expect(handler.currentQueueIndex, 1);
    expect(handler.currentSong?['ytid'], 'bbb');
    expect(handler.audioPlayer.playing, isTrue);

    releaseHeldLoads();
    await choosingC;
    await goingBack;
    await settle();
    expect(handler.currentQueueIndex, 1);
    expect(handler.currentSong?['ytid'], 'bbb');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('a repeated completion while the automatic next song loads '
      'does not advance again', () async {
    await addFourthSong();

    platform.holdNextLoad = true;
    platform.current!.complete();
    await settle();
    expect(handler.currentSong?['ytid'], 'bbb');
    final loads = platform.loads.length;

    // The same end reported again is the duplicate the completion
    // guard exists for: no second automatic load, no skip to 'ccc'.
    platform.current!.complete();
    await settle();
    expect(platform.loads, hasLength(loads));
    expect(handler.currentQueueIndex, 1);
    expect(handler.currentSong?['ytid'], 'bbb');

    releaseHeldLoads();
    await settle();
    expect(handler.currentQueueIndex, 1);
    expect(handler.currentSong?['ytid'], 'bbb');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('Next again while the last song loads stops on that song, and '
      'Play loads it instead of the previous one', () async {
    await handler.skipToSong(1);
    await settle();
    expect(handler.audioPlayer.playing, isTrue);
    expect(playerSourceId(), 'bbb');

    // The last song is chosen and titled, but its load is still out:
    // the player still holds 'bbb'. Online this window is the stream
    // fetch; here the pause before the swap is held open instead.
    platform.holdNextPause = true;
    final first = handler.skipToNext();
    await settle();
    expect(handler.currentQueueIndex, 2);
    expect(handler.currentSong?['ytid'], 'ccc');
    expect(handler.mediaItem.value?.extras?['ytid'], 'ccc');
    expect(playerSourceId(), 'bbb');

    // A second Next in that window has nowhere to go and stops the
    // player, which still holds 'bbb': the stop must not leave that
    // song playable under the 'ccc' title.
    final second = handler.skipToNext();
    await settle();
    platform.heldPause!.complete();
    await first;
    await second;
    await settle();
    expect(handler.currentQueueIndex, 2);
    expect(handler.currentSong?['ytid'], 'ccc');
    expect(handler.mediaItem.value?.extras?['ytid'], 'ccc');
    expect(handler.audioPlayer.playing, isFalse);

    await handler.play();
    await settle();
    expect(handler.currentQueueIndex, 2);
    expect(handler.mediaItem.value?.extras?['ytid'], 'ccc');
    expect(playerSourceId(), 'ccc');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('Play after Stop during the last song load plays that song, '
      'not the previous one it replaced on screen', () async {
    await handler.skipToSong(1);
    await settle();
    expect(playerSourceId(), 'bbb');

    platform.holdNextPause = true;
    final skipping = handler.skipToNext();
    await settle();
    expect(handler.currentSong?['ytid'], 'ccc');
    expect(playerSourceId(), 'bbb');

    await handler.stop();
    platform.heldPause!.complete();
    await skipping;
    await settle();
    expect(handler.audioPlayer.playing, isFalse);
    expect(handler.mediaItem.value?.extras?['ytid'], 'ccc');

    await handler.play();
    await settle();
    expect(handler.currentQueueIndex, 2);
    expect(handler.currentSong?['ytid'], 'ccc');
    expect(playerSourceId(), 'ccc');
    expect(handler.audioPlayer.playing, isTrue);
  });
}
