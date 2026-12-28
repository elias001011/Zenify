import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:musify/constants/clients.dart' show StreamManifestWithHeaders;
import 'package:musify/main.dart' show audioHandler;
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/common_services.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

import 'support/app_harness.dart';

/// A player that plays nothing and loads everything at once.
class _Platform extends JustAudioPlatform {
  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async =>
      _Player(request.id);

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

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    _events.add(
      PlaybackEventMessage(
        processingState: ProcessingStateMessage.ready,
        updateTime: DateTime.now(),
        updatePosition: Duration.zero,
        bufferedPosition: Duration.zero,
        duration: const Duration(minutes: 1),
        icyMetadata: null,
        currentIndex: 0,
        androidAudioSessionId: null,
      ),
    );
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

StreamManifestWithHeaders _manifest(String songId) => (
  manifest: StreamManifest([
    AudioOnlyStreamInfo.fromJson({
      'videoId': {'value': songId},
      'tag': 160000,
      'url': 'https://example.com/$songId',
      'container': {'name': 'mp4'},
      'size': {'totalBytes': 1000},
      'bitrate': {'bitsPerSecond': 160000},
      'audioCodec': 'mp4a.40.2',
      'qualityLabel': '',
      'fragments': <dynamic>[],
      'codec': 'audio/mp4; codecs="mp4a.40.2"',
      'audioTrack': null,
    }),
  ]),
  headers: {'user-agent': 'Test/1.0'},
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useAppSettings(inMemory: true);

  late MusifyAudioHandler handler;
  late JustAudioPlatform previousPlatform;
  late List<String> manifestCalls;
  late Map<String, List<Completer<StreamManifestWithHeaders?>>>
  pendingManifests;
  final realManifestOf = manifestOf;

  Future<void> settle() => pumpEventQueue(times: 100);

  void completeManifest(String songId) {
    final pending = pendingManifests[songId]!;
    pending.removeAt(0).complete(_manifest(songId));
  }

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    previousPlatform = JustAudioPlatform.instance;
    JustAudioPlatform.instance = _Platform();
    songFadeSeconds.value = 0;
    repeatNotifier.value = AudioServiceRepeatMode.none;
    shuffleNotifier.value = false;
    offlineMode.value = false;
    playNextSongAutomatically.value = false;
    wrappedEnabled.value = false;
    sponsorBlockSupport.value = false;
    preloadNextSongs.value = true;
    await Hive.box('userNoBackup').clear();
    manifestCalls = [];
    pendingManifests = {};
    manifestOf = (songId) {
      manifestCalls.add(songId);
      final completer = Completer<StreamManifestWithHeaders?>();
      (pendingManifests[songId] ??= []).add(completer);
      return completer.future;
    };
    audioHandler = handler = MusifyAudioHandler();
    await handler.audioPlayer.setSpeed(0.001);
    await handler.addPlaylistToQueue([
      for (final id in ['cur', 'bbb', 'ccc', 'ddd'])
        {'ytid': id, 'title': 'Song $id', 'artist': 'Artist', 'duration': 60},
    ]);
    handler.browserQueue.first['audioPath'] = 'pubspec.yaml';
    // A stream cached by an earlier test would be reused without asking
    // for a manifest, hiding the preloads these tests count.
    for (final id in ['bbb', 'ccc', 'ddd']) {
      await invalidateSongStreamCache(id);
    }
  });

  tearDown(() async {
    manifestOf = realManifestOf;
    preloadNextSongs.value = true;
    await handler.stop();
    await handler.audioPlayer.dispose();
    JustAudioPlatform.instance = previousPlatform;
  });

  test(
    'a preload waiting for a slot does not survive the queue reset',
    () async {
      // Two preloads run, the third waits for a slot.
      await handler.skipToSong(0);
      await settle();
      expect(manifestCalls, ['bbb', 'ccc']);

      // Stopping resets the preload state. The waiting preload must not
      // start fetching a song from the queue that was left behind.
      await handler.stop();
      await Future<void>.delayed(const Duration(milliseconds: 350));
      await settle();
      expect(manifestCalls, ['bbb', 'ccc']);

      // The two that were already running land late: they must not mark
      // their songs preloaded in the reset state.
      completeManifest('bbb');
      completeManifest('ccc');
      await settle();
      for (final id in ['bbb', 'ccc', 'ddd']) {
        await invalidateSongStreamCache(id);
      }
      manifestCalls.clear();

      // Playing the queue again preloads the next songs from scratch.
      await handler.skipToSong(0);
      await settle();
      expect(manifestCalls, ['bbb', 'ccc']);
      completeManifest('bbb');
      completeManifest('ccc');
      await Future<void>.delayed(const Duration(milliseconds: 250));
      await settle();
      expect(manifestCalls, ['bbb', 'ccc', 'ddd']);
      completeManifest('ddd');
      await settle();
    },
  );

  test('a preload scheduled before Stop does not fetch after it', () async {
    // Starting the song schedules a preload two seconds out. Let the
    // immediate preloads land and drop their stream cache, so a second
    // round would have to ask for the manifests again.
    await handler.skipToSong(0);
    await settle();
    expect(manifestCalls, ['bbb', 'ccc']);
    completeManifest('bbb');
    completeManifest('ccc');
    await Future<void>.delayed(const Duration(milliseconds: 250));
    await settle();
    expect(manifestCalls, ['bbb', 'ccc', 'ddd']);
    completeManifest('ddd');
    await settle();
    for (final id in ['bbb', 'ccc', 'ddd']) {
      await invalidateSongStreamCache(id);
    }
    manifestCalls.clear();

    await handler.stop();
    await Future<void>.delayed(const Duration(milliseconds: 2300));
    await settle();
    expect(manifestCalls, isEmpty);

    for (final pending in pendingManifests.values) {
      while (pending.isNotEmpty) {
        pending.removeAt(0).complete(null);
      }
    }
    await settle();
  });

  test('preloading off starts no lookup at all', () async {
    preloadNextSongs.value = false;
    await handler.skipToSong(0);
    await settle();
    // Past the delayed second round too: still nothing.
    await Future<void>.delayed(const Duration(milliseconds: 2300));
    await settle();
    expect(manifestCalls, isEmpty);
  });

  test('turning preloading off stops the preload waiting for a slot', () async {
    await handler.skipToSong(0);
    await settle();
    expect(manifestCalls, ['bbb', 'ccc']);

    // The third song waits for a slot; turning preloading off before one
    // frees means it never starts.
    preloadNextSongs.value = false;
    completeManifest('bbb');
    completeManifest('ccc');
    await Future<void>.delayed(const Duration(milliseconds: 350));
    await settle();
    expect(manifestCalls, ['bbb', 'ccc']);
  });
}
