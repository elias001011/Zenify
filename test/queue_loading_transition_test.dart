import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:just_audio/just_audio.dart' show AudioSource;
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:musify/main.dart' show audioHandler;
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/utilities/sharing_intent.dart';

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

/// Holds a song in the resolving phase, before its source is built:
/// online this is the stream fetch.
class _DelayedHandler extends MusifyAudioHandler {
  Completer<void>? buildHeld;

  @override
  Future<AudioSource?> buildAudioSource(
    Map song,
    String songUrl,
    bool isOffline, {
    Map<String, String>? headers,
  }) async {
    if (buildHeld != null) await buildHeld!.future;
    return super.buildAudioSource(song, songUrl, isOffline, headers: headers);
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

  test(
    'end-of-song sleep timer does not kill a manual choice loading',
    () async {
      handler.sleepTimerEndOfSong = true;
      platform.holdNextLoad = true;
      final skipping = handler.skipToSong(1);
      await settle();
      platform.current!.complete();
      await settle();
      expect(handler.sleepTimerEndOfSong, isTrue);
      platform.heldLoad!.complete();
      await skipping;
      await settle();
      expect(handler.currentSong?['ytid'], 'bbb');
      expect(handler.audioPlayer.playing, isTrue);
    },
  );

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

  test('replaying the ended song while the automatic next song loads '
      'replaces the advance', () async {
    platform.holdNextLoad = true;
    platform.current!.complete();
    await settle();
    expect(handler.currentSong?['ytid'], 'bbb');

    final replaying = handler.playAgain();
    await settle();
    expect(handler.currentQueueIndex, 0);
    expect(handler.currentSong?['ytid'], 'aaa');
    expect(handler.mediaItem.value?.extras?['ytid'], 'aaa');

    releaseHeldLoads();
    await replaying;
    await settle();
    expect(handler.currentQueueIndex, 0);
    expect(handler.currentSong?['ytid'], 'aaa');
    expect(playerSourceId(), 'aaa');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('pausing during the automatic advance and then replaying the '
      'ended song plays it again', () async {
    platform.holdNextLoad = true;
    platform.current!.complete();
    await settle();
    expect(handler.currentSong?['ytid'], 'bbb');

    await handler.pause();
    final replaying = handler.playAgain();
    await settle();
    releaseHeldLoads();
    await replaying;
    await settle();
    expect(handler.currentQueueIndex, 0);
    expect(handler.currentSong?['ytid'], 'aaa');
    expect(playerSourceId(), 'aaa');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('pausing during a load and then tapping the loading song in '
      'the queue lands playing', () async {
    platform.holdNextLoad = true;
    final skipping = handler.skipToSong(1);
    await settle();
    expect(handler.currentSong?['ytid'], 'bbb');

    await handler.pause();
    await settle();
    expect(handler.playbackState.value.playing, isFalse);

    final tapping = handler.skipToSong(1);
    await settle();
    expect(handler.playbackState.value.playing, isTrue);

    releaseHeldLoads();
    await skipping;
    await tapping;
    await settle();
    expect(handler.currentQueueIndex, 1);
    expect(handler.currentSong?['ytid'], 'bbb');
    expect(playerSourceId(), 'bbb');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('pausing during the automatic advance and then tapping the '
      'loading song lands playing, not replaying the ended one', () async {
    platform.holdNextLoad = true;
    platform.current!.complete();
    await settle();
    expect(handler.currentSong?['ytid'], 'bbb');

    await handler.pause();
    final tapping = handler.skipToSong(1);
    await settle();
    expect(handler.playbackState.value.playing, isTrue);

    releaseHeldLoads();
    await tapping;
    await settle();
    expect(handler.currentQueueIndex, 1);
    expect(handler.currentSong?['ytid'], 'bbb');
    expect(playerSourceId(), 'bbb');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('pausing during the automatic advance and then pressing Play '
      'lands on the next song playing', () async {
    platform.holdNextLoad = true;
    platform.current!.complete();
    await settle();
    expect(handler.currentSong?['ytid'], 'bbb');

    await handler.pause();
    await handler.play();
    await settle();
    expect(handler.currentSong?['ytid'], 'bbb');
    expect(handler.playbackState.value.playing, isTrue);

    releaseHeldLoads();
    await settle();
    expect(handler.currentQueueIndex, 1);
    expect(handler.currentSong?['ytid'], 'bbb');
    expect(playerSourceId(), 'bbb');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('replaying the ended song and then pausing during its reload '
      'lands on it paused', () async {
    platform.holdNextLoad = true;
    platform.current!.complete();
    await settle();
    expect(handler.currentSong?['ytid'], 'bbb');

    platform.holdNextLoad = true;
    final replaying = handler.playAgain();
    await settle();
    expect(handler.currentSong?['ytid'], 'aaa');

    await handler.pause();
    releaseHeldLoads();
    await replaying;
    await settle();
    expect(handler.currentQueueIndex, 0);
    expect(handler.currentSong?['ytid'], 'aaa');
    expect(playerSourceId(), 'aaa');
    expect(handler.audioPlayer.playing, isFalse);
  });

  test('replaying the ended song and then tapping another song '
      'replaces the replay', () async {
    platform.holdNextLoad = true;
    platform.current!.complete();
    await settle();

    platform.holdNextLoad = true;
    final replaying = handler.playAgain();
    await settle();
    expect(handler.currentSong?['ytid'], 'aaa');

    final choosing = handler.skipToSong(2);
    await settle();
    releaseHeldLoads();
    await replaying;
    await choosing;
    await settle();
    expect(handler.currentQueueIndex, 2);
    expect(handler.currentSong?['ytid'], 'ccc');
    expect(playerSourceId(), 'ccc');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('pausing during a load, tapping the loading song and pausing '
      'again lands paused', () async {
    platform.holdNextLoad = true;
    final skipping = handler.skipToSong(1);
    await settle();

    await handler.pause();
    final tapping = handler.skipToSong(1);
    await settle();
    expect(handler.playbackState.value.playing, isTrue);

    await handler.pause();
    releaseHeldLoads();
    await skipping;
    await tapping;
    await settle();
    expect(handler.currentSong?['ytid'], 'bbb');
    expect(playerSourceId(), 'bbb');
    expect(handler.audioPlayer.playing, isFalse);
  });

  test('replaying while a chosen song loads adopts that song without '
      'a second load', () async {
    platform.holdNextLoad = true;
    final skipping = handler.skipToSong(1);
    await settle();
    await handler.pause();
    final loads = platform.loads.length;

    await handler.playAgain();
    await settle();
    expect(platform.loads, hasLength(loads));
    expect(handler.currentSong?['ytid'], 'bbb');
    expect(handler.playbackState.value.playing, isTrue);

    releaseHeldLoads();
    await skipping;
    await settle();
    expect(handler.currentSong?['ytid'], 'bbb');
    expect(playerSourceId(), 'bbb');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('a completion delivered while a chosen song loads does not '
      'advance past that choice', () async {
    platform.holdNextLoad = true;
    final skipping = handler.skipToSong(1);
    await settle();
    expect(handler.currentSong?['ytid'], 'bbb');
    final loads = platform.loads.length;

    platform.current!.complete();
    await settle();
    expect(platform.loads, hasLength(loads));
    expect(handler.currentSong?['ytid'], 'bbb');

    releaseHeldLoads();
    await skipping;
    await settle();
    expect(handler.currentQueueIndex, 1);
    expect(handler.currentSong?['ytid'], 'bbb');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('pausing before the automatic advance is processed lands on '
      'the next song paused', () async {
    platform.current!.complete();
    await handler.pause();
    await settle();
    expect(handler.currentQueueIndex, 1);
    expect(handler.currentSong?['ytid'], 'bbb');
    expect(playerSourceId(), 'bbb');
    expect(handler.audioPlayer.playing, isFalse);

    await handler.play();
    await settle();
    expect(handler.currentSong?['ytid'], 'bbb');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('replaying before the automatic advance is processed stays on '
      'the ended song', () async {
    final loads = platform.loads.length;
    platform.current!.complete();
    await handler.playAgain();
    await settle();
    expect(platform.loads, hasLength(loads));
    expect(handler.currentQueueIndex, 0);
    expect(handler.currentSong?['ytid'], 'aaa');
    expect(playerSourceId(), 'aaa');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('replaying the last song while repeat all loads the first '
      'replaces the wrap', () async {
    await handler.skipToSong(2);
    await settle();
    repeatNotifier.value = AudioServiceRepeatMode.all;

    platform.holdNextLoad = true;
    platform.current!.complete();
    await settle();
    expect(handler.currentSong?['ytid'], 'aaa');

    final replaying = handler.playAgain();
    await settle();
    releaseHeldLoads();
    await replaying;
    await settle();
    expect(handler.currentQueueIndex, 2);
    expect(handler.currentSong?['ytid'], 'ccc');
    expect(playerSourceId(), 'ccc');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('replaying finds the ended entry, not another copy of the '
      'same song', () async {
    await addFourthSong();
    await handler.addToQueue({
      'ytid': 'aaa',
      'title': 'Song aaa again',
      'artist': 'Artist',
      'duration': 60,
      'audioPath': 'pubspec.yaml',
    });
    await settle();
    await handler.skipToSong(4);
    await settle();
    expect(handler.currentQueueIndex, 4);
    repeatNotifier.value = AudioServiceRepeatMode.all;

    platform.holdNextLoad = true;
    platform.current!.complete();
    await settle();
    expect(handler.currentQueueIndex, 0);

    final replaying = handler.playAgain();
    await settle();
    releaseHeldLoads();
    await replaying;
    await settle();
    expect(handler.currentQueueIndex, 4);
    expect(handler.currentSong?['ytid'], 'aaa');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('replaying after the ended song was removed adopts the '
      'loading song', () async {
    platform.holdNextLoad = true;
    platform.current!.complete();
    await settle();
    expect(handler.currentSong?['ytid'], 'bbb');

    await handler.removeFromQueue(0);
    await settle();
    expect(queueIds(), ['bbb', 'ccc']);
    expect(handler.currentSong?['ytid'], 'bbb');

    await handler.pause();
    await handler.playAgain();
    await settle();
    releaseHeldLoads();
    await settle();
    expect(handler.currentQueueIndex, 0);
    expect(handler.currentSong?['ytid'], 'bbb');
    expect(playerSourceId(), 'bbb');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('replaying after clearing the queue during the advance adopts '
      'the kept song', () async {
    platform.holdNextLoad = true;
    platform.current!.complete();
    await settle();
    expect(handler.currentSong?['ytid'], 'bbb');

    handler.clearQueue();
    expect(queueIds(), ['bbb']);

    await handler.pause();
    await handler.playAgain();
    await settle();
    releaseHeldLoads();
    await settle();
    expect(handler.currentQueueIndex, 0);
    expect(handler.currentSong?['ytid'], 'bbb');
    expect(playerSourceId(), 'bbb');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('replaying after shuffling during the advance still finds the '
      'ended song', () async {
    platform.holdNextLoad = true;
    platform.current!.complete();
    await settle();
    expect(handler.currentSong?['ytid'], 'bbb');

    await handler.setShuffleMode(AudioServiceShuffleMode.all);
    expect(queueIds().first, 'bbb');

    final replaying = handler.playAgain();
    await settle();
    releaseHeldLoads();
    await replaying;
    await settle();
    expect(handler.currentSong?['ytid'], 'aaa');
    expect(handler.currentQueueIndex, queueIds().indexOf('aaa'));
    expect(playerSourceId(), 'aaa');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('the replaced advance failing late does not skip past the '
      'replayed song', () async {
    platform.holdNextLoad = true;
    platform.current!.complete();
    await settle();

    final replaying = handler.playAgain();
    await settle();
    await replaying;
    await settle();
    expect(handler.currentSong?['ytid'], 'aaa');
    expect(handler.audioPlayer.playing, isTrue);

    platform.failNextLoads = 1;
    releaseHeldLoads();
    await settle();
    expect(handler.currentQueueIndex, 0);
    expect(handler.currentSong?['ytid'], 'aaa');
    expect(playerSourceId(), 'aaa');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('a replay reload that fails waits paused and Play retries the '
      'ended song', () async {
    platform.holdNextLoad = true;
    platform.current!.complete();
    await settle();
    expect(handler.currentSong?['ytid'], 'bbb');

    // The replay load and its plain retry; the held advance load is
    // already out and must not consume either refusal.
    platform.failNextLoads = 2;
    final replaying = handler.playAgain();
    await settle();
    await replaying;
    await settle();
    expect(handler.currentQueueIndex, 0);
    expect(handler.currentSong?['ytid'], 'aaa');
    expect(handler.audioPlayer.playing, isFalse);

    releaseHeldLoads();
    await settle();
    expect(handler.currentSong?['ytid'], 'aaa');
    expect(handler.audioPlayer.playing, isFalse);

    await handler.play();
    await settle();
    expect(handler.currentQueueIndex, 0);
    expect(handler.currentSong?['ytid'], 'aaa');
    expect(playerSourceId(), 'aaa');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('pausing during the advance, tapping the loading song and '
      'then replaying lands on it playing', () async {
    platform.holdNextLoad = true;
    platform.current!.complete();
    await settle();

    await handler.pause();
    final tapping = handler.skipToSong(1);
    await settle();
    await handler.playAgain();
    await settle();
    releaseHeldLoads();
    await tapping;
    await settle();
    expect(handler.currentQueueIndex, 1);
    expect(handler.currentSong?['ytid'], 'bbb');
    expect(playerSourceId(), 'bbb');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('replaying twice during the automatic advance still lands on '
      'the ended song', () async {
    platform.holdNextLoad = true;
    platform.current!.complete();
    await settle();

    platform.holdNextLoad = true;
    final first = handler.playAgain();
    await settle();
    expect(handler.currentSong?['ytid'], 'aaa');
    await handler.pause();
    await handler.playAgain();
    await settle();
    expect(handler.playbackState.value.playing, isTrue);

    releaseHeldLoads();
    await first;
    await settle();
    expect(handler.currentQueueIndex, 0);
    expect(handler.currentSong?['ytid'], 'aaa');
    expect(playerSourceId(), 'aaa');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('replaying the last song after it ends seeks it without a '
      'load', () async {
    await handler.skipToSong(2);
    await settle();
    platform.current!.complete();
    await settle();
    expect(handler.currentSong?['ytid'], 'ccc');
    final loads = platform.loads.length;

    await handler.pause();
    await handler.playAgain();
    await settle();
    expect(platform.loads, hasLength(loads));
    expect(handler.currentQueueIndex, 2);
    expect(handler.currentSong?['ytid'], 'ccc');
    expect(playerSourceId(), 'ccc');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('repeat one replays the ended song without a load', () async {
    repeatNotifier.value = AudioServiceRepeatMode.one;
    final loads = platform.loads.length;
    platform.current!.complete();
    await settle();
    expect(platform.loads, hasLength(loads));
    expect(handler.currentQueueIndex, 0);
    expect(handler.currentSong?['ytid'], 'aaa');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('pausing before a repeat-one advance is processed lands '
      'paused at the start', () async {
    repeatNotifier.value = AudioServiceRepeatMode.one;
    platform.current!.complete();
    await handler.pause();
    await settle();
    expect(handler.currentQueueIndex, 0);
    expect(handler.currentSong?['ytid'], 'aaa');
    expect(handler.audioPlayer.playing, isFalse);

    await handler.play();
    await settle();
    expect(handler.currentSong?['ytid'], 'aaa');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('pausing during the advance and tapping the ended song in '
      'the queue lands on it playing', () async {
    platform.holdNextLoad = true;
    platform.current!.complete();
    await settle();
    expect(handler.currentSong?['ytid'], 'bbb');

    await handler.pause();
    final tapping = handler.skipToSong(0);
    await settle();
    releaseHeldLoads();
    await tapping;
    await settle();
    expect(handler.currentQueueIndex, 0);
    expect(handler.currentSong?['ytid'], 'aaa');
    expect(playerSourceId(), 'aaa');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('tapping the loading song twice after a pause lands playing', () async {
    platform.holdNextLoad = true;
    final skipping = handler.skipToSong(1);
    await settle();
    await handler.pause();

    final first = handler.skipToSong(1);
    final second = handler.skipToSong(1);
    await settle();
    expect(handler.playbackState.value.playing, isTrue);

    releaseHeldLoads();
    await skipping;
    await first;
    await second;
    await settle();
    expect(handler.currentSong?['ytid'], 'bbb');
    expect(handler.audioPlayer.playing, isTrue);
  });

  // A shared song (or a Mood or radio) reserves its choice before the
  // network lookup: beginPlaybackRequest is that reservation.
  test('a song already loading does not start while a newer choice is '
      'reserved, and the reserved song then plays', () async {
    platform.holdNextLoad = true;
    final skipping = handler.skipToSong(1);
    await settle();
    final request = handler.beginPlaybackRequest();
    releaseHeldLoads();
    await skipping;
    await settle();
    expect(playerSourceId(), 'bbb');
    expect(handler.audioPlayer.playing, isFalse);
    expect(handler.isCurrentPlaybackRequest(request), isTrue);

    await handler.playSong({
      'ytid': 'shared',
      'title': 'Shared',
      'artist': 'Artist',
      'duration': 60,
      'audioPath': 'pubspec.yaml',
    });
    await settle();
    expect(playerSourceId(), 'shared');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test(
    're-picking the loading song cancels the reserve and it starts',
    () async {
      platform.holdNextLoad = true;
      final skipping = handler.skipToSong(1);
      await settle();
      final request = handler.beginPlaybackRequest();
      final repick = handler.skipToSong(1);
      releaseHeldLoads();
      await Future.wait([skipping, repick]);
      await settle();
      expect(handler.isCurrentPlaybackRequest(request), isFalse);
      expect(playerSourceId(), 'bbb');
      expect(handler.audioPlayer.playing, isTrue);
    },
  );

  test('Play while a song loads under a reserve starts that song and '
      'cancels the reserve', () async {
    platform.holdNextLoad = true;
    final skipping = handler.skipToSong(1);
    await settle();
    final request = handler.beginPlaybackRequest();
    await handler.play();
    releaseHeldLoads();
    await skipping;
    await settle();
    expect(handler.isCurrentPlaybackRequest(request), isFalse);
    expect(playerSourceId(), 'bbb');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('pause while a song loads under a reserve holds it paused, and '
      'Play then starts it', () async {
    platform.holdNextLoad = true;
    final skipping = handler.skipToSong(1);
    await settle();
    final request = handler.beginPlaybackRequest();
    await handler.pause();
    releaseHeldLoads();
    await skipping;
    await settle();
    expect(handler.isCurrentPlaybackRequest(request), isFalse);
    expect(playerSourceId(), 'bbb');
    expect(handler.audioPlayer.playing, isFalse);

    await handler.play();
    await settle();
    expect(handler.audioPlayer.playing, isTrue);
    expect(playerSourceId(), 'bbb');
  });

  test('adding a song to an empty queue starts it and cancels a '
      'pending reserve', () async {
    final empty = MusifyAudioHandler();
    await settle();
    final request = empty.beginPlaybackRequest();
    await empty.addToQueue({
      'ytid': 'added',
      'title': 'Added',
      'artist': 'Artist',
      'duration': 60,
      'audioPath': 'pubspec.yaml',
    });
    await settle();
    expect(empty.isCurrentPlaybackRequest(request), isFalse);
    expect(empty.audioPlayer.playing, isTrue);
    await empty.stop();
    await empty.audioPlayer.dispose();
  });

  test('appending to a non-empty queue keeps a pending reserve', () async {
    final request = handler.beginPlaybackRequest();
    await addFourthSong();
    expect(handler.isCurrentPlaybackRequest(request), isTrue);
    expect(handler.audioPlayer.playing, isTrue);
    expect(playerSourceId(), 'aaa');
  });

  test(
    'a direct song already loading does not start under a reserve',
    () async {
      platform.holdNextLoad = true;
      final direct = handler.playSong({
        'ytid': 'direct',
        'title': 'Direct',
        'artist': 'Artist',
        'duration': 60,
        'audioPath': 'pubspec.yaml',
      });
      await settle();
      final request = handler.beginPlaybackRequest();
      releaseHeldLoads();
      await direct;
      await settle();
      expect(playerSourceId(), 'direct');
      expect(handler.audioPlayer.playing, isFalse);
      expect(handler.isCurrentPlaybackRequest(request), isTrue);
    },
  );

  test(
    'the automatic completion advance is held by a pending reserve',
    () async {
      final request = handler.beginPlaybackRequest();
      platform.current!.complete();
      await settle();
      expect(handler.isCurrentPlaybackRequest(request), isTrue);
      expect(playerSourceId(), 'bbb');
      expect(handler.audioPlayer.playing, isFalse);

      // If the reserved choice never lands, Play starts the held song.
      await handler.play();
      await settle();
      expect(handler.audioPlayer.playing, isTrue);
      expect(playerSourceId(), 'bbb');
    },
  );

  test('repeat one completion is held by a pending reserve', () async {
    repeatNotifier.value = AudioServiceRepeatMode.one;
    final request = handler.beginPlaybackRequest();
    platform.current!.complete();
    await settle();
    expect(handler.isCurrentPlaybackRequest(request), isTrue);
    expect(playerSourceId(), 'aaa');
    expect(handler.audioPlayer.playing, isFalse);
  });

  test('removing the current song starts the next and cancels a '
      'pending reserve', () async {
    final request = handler.beginPlaybackRequest();
    await handler.removeFromQueue(0);
    await settle();
    expect(handler.isCurrentPlaybackRequest(request), isFalse);
    expect(playerSourceId(), 'bbb');
    expect(handler.audioPlayer.playing, isTrue);
  });

  // A shared song reserves its choice before the lookup. If the lookup
  // fails, the reservation ends with it: the queue must not stay held
  // for a song that will never land.
  Future<({Completer<Map<String, dynamic>> lookup, Future<void> sharing})>
  shareSongWithHeldLookup() async {
    offlineMode.value = false;
    preloadNextSongs.value = false;
    final lookup = Completer<Map<String, dynamic>>();
    final sharing = handleYoutubeSharedTextIntent(
      'https://youtu.be/sharedsong1',
      audioHandler: handler,
      onError: (error, stackTrace) {},
      fetchSong: (index, songId) => lookup.future,
    );
    await settle();
    return (lookup: lookup, sharing: sharing);
  }

  test('a failed shared lookup starts the advance it was holding', () async {
    final (:lookup, :sharing) = await shareSongWithHeldLookup();
    platform.current!.complete();
    await settle();
    expect(playerSourceId(), 'bbb');
    expect(handler.audioPlayer.playing, isFalse);

    lookup.completeError(StateError('lookup failed'));
    await sharing;
    await settle();
    expect(playerSourceId(), 'bbb');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('a shared lookup failing before the song ends lets the advance '
      'play', () async {
    final (:lookup, :sharing) = await shareSongWithHeldLookup();
    lookup.completeError(StateError('lookup failed'));
    await sharing;
    await settle();
    expect(playerSourceId(), 'aaa');
    expect(handler.audioPlayer.playing, isTrue);

    platform.current!.complete();
    await settle();
    expect(playerSourceId(), 'bbb');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('a shared lookup failing while the advance loads lets it land '
      'playing', () async {
    final (:lookup, :sharing) = await shareSongWithHeldLookup();
    platform.holdNextLoad = true;
    platform.current!.complete();
    await settle();

    lookup.completeError(StateError('lookup failed'));
    await sharing;
    releaseHeldLoads();
    await settle();
    expect(playerSourceId(), 'bbb');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('a pause after the held advance wins over a failed shared '
      'lookup', () async {
    final (:lookup, :sharing) = await shareSongWithHeldLookup();
    platform.current!.complete();
    await settle();
    expect(playerSourceId(), 'bbb');
    expect(handler.audioPlayer.playing, isFalse);

    await handler.pause();
    lookup.completeError(StateError('lookup failed'));
    await sharing;
    await settle();
    expect(playerSourceId(), 'bbb');
    expect(handler.audioPlayer.playing, isFalse);
  });

  test('a failed shared lookup does not disturb a newer manual '
      'choice', () async {
    final (:lookup, :sharing) = await shareSongWithHeldLookup();
    await handler.skipToSong(1);
    await settle();
    expect(playerSourceId(), 'bbb');
    expect(handler.audioPlayer.playing, isTrue);
    final loads = platform.loads.length;

    lookup.completeError(StateError('lookup failed'));
    await sharing;
    await settle();
    expect(playerSourceId(), 'bbb');
    expect(handler.audioPlayer.playing, isTrue);
    expect(platform.loads, hasLength(loads));
  });

  test('a failed shared lookup starts a held repeat-one song', () async {
    repeatNotifier.value = AudioServiceRepeatMode.one;
    final (:lookup, :sharing) = await shareSongWithHeldLookup();
    platform.current!.complete();
    await settle();
    expect(playerSourceId(), 'aaa');
    expect(handler.audioPlayer.playing, isFalse);

    lookup.completeError(StateError('lookup failed'));
    await sharing;
    await settle();
    expect(playerSourceId(), 'aaa');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('manual Next while the advance to the last song is still '
      'resolving stops it', () async {
    await handler.skipToSong(1);
    await settle();
    expect(playerSourceId(), 'bbb');

    // 'bbb' ends and the advance to 'ccc' starts resolving: the last
    // song is titled and loading, but the player still reports the
    // ended song as completed.
    platform.holdNextPause = true;
    platform.current!.complete();
    await settle();
    expect(handler.currentQueueIndex, 2);
    expect(handler.currentSong?['ytid'], 'ccc');
    expect(handler.audioPlayer.processingState.name, 'completed');

    // Next has nowhere to go past the last song, so it stops the
    // resolving advance instead of being ignored.
    final next = handler.skipToNext();
    await settle();
    platform.heldPause!.complete();
    await next;
    await settle();
    expect(handler.currentQueueIndex, 2);
    expect(handler.currentSong?['ytid'], 'ccc');
    expect(handler.audioPlayer.playing, isFalse);
    expect(playerSourceId(), isNot('ccc'));
  });

  test('Previous with nowhere to go keeps a pending reserve, and '
      'restarting the first song replaces it', () async {
    // A fresh queue of one song, still loading its first play:
    // Previous can neither step back nor restart it, so it is not
    // a choice.
    final previousHandler = handler;
    final delayed = _DelayedHandler();
    audioHandler = handler = delayed;
    await handler.audioPlayer.setSpeed(0.001);
    await handler.addPlaylistToQueue([_songs.first]);
    delayed.buildHeld = Completer<void>();
    final loading = handler.skipToSong(0);
    await settle();
    final request = handler.beginPlaybackRequest();
    await handler.skipToPrevious();
    await settle();
    expect(handler.isCurrentPlaybackRequest(request), isTrue);

    delayed.buildHeld!.complete();
    delayed.buildHeld = null;
    releaseHeldLoads();
    await loading;
    await settle();
    // The reserve holds the loaded song; ending it lets it play.
    expect(handler.audioPlayer.playing, isFalse);
    await handler.cancelPlaybackRequest(request);
    await settle();
    expect(handler.audioPlayer.playing, isTrue);
    await previousHandler.stop();
    await previousHandler.audioPlayer.dispose();

    // Loaded, Previous on the first song restarts it: that choice
    // does replace the reserve.
    final secondRequest = handler.beginPlaybackRequest();
    await handler.skipToPrevious();
    await settle();
    expect(handler.isCurrentPlaybackRequest(secondRequest), isFalse);
    expect(handler.currentSong?['ytid'], 'aaa');
    expect(handler.audioPlayer.playing, isTrue);
  });

  test('Next with repeat one keeps the song just picked while it still '
      'loads', () async {
    final previousHandler = handler;
    final delayed = _DelayedHandler();
    audioHandler = handler = delayed;
    await handler.audioPlayer.setSpeed(0.001);
    await handler.addPlaylistToQueue(_songs, startIndex: 0);
    await settle();
    repeatNotifier.value = AudioServiceRepeatMode.one;

    delayed.buildHeld = Completer<void>();
    final picking = handler.skipToSong(2);
    await settle();
    final next = handler.skipOrRepeat();
    delayed.buildHeld!.complete();
    delayed.buildHeld = null;
    await Future.wait([picking, next]);
    await settle();
    expect(handler.currentSong?['ytid'], 'ccc');
    expect(playerSourceId(), 'ccc');
    expect(handler.audioPlayer.playing, isTrue);

    await previousHandler.stop();
    await previousHandler.audioPlayer.dispose();
  });
}
