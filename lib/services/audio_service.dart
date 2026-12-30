/*
 *     Copyright (C) 2026 Valeri Gokadze
 *
 *     Musify is free software: you can redistribute it and/or modify
 *     it under the terms of the GNU General Public License as published by
 *     the Free Software Foundation, either version 3 of the License, or
 *     (at your option) any later version.
 *
 *     Musify is distributed in the hope that it will be useful,
 *     but WITHOUT ANY WARRANTY; without even the implied warranty of
 *     MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 *     GNU General Public License for more details.
 *
 *     You should have received a copy of the GNU General Public License
 *     along with this program.  If not, see <https://www.gnu.org/licenses/>.
 *
 *
 *     For more information about Musify, including how to contribute,
 *     please visit: https://github.com/gokadzev/Musify
 */

import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:hive_ce/hive_ce.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'package:musify/constants/app_constants.dart';
import 'package:musify/main.dart';
import 'package:musify/models/position_data.dart';
import 'package:musify/models/radio_model.dart';
import 'package:musify/services/audio_service_android_auto.dart';
import 'package:musify/services/buffering_stall_watchdog.dart';
import 'package:musify/services/cast_manager.dart';
import 'package:musify/services/common_services.dart';
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/desktop_equalizer.dart';
import 'package:musify/services/listening_stats_service.dart';
import 'package:musify/services/local_files_service.dart';
import 'package:musify/services/music_radio.dart';
import 'package:musify/services/playback_buffer.dart';
import 'package:musify/services/queue_persistence_service.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/services/sleep_timer.dart';
import 'package:musify/services/song_fade.dart';
import 'package:musify/services/zenify_connect_cast_session.dart';
import 'package:musify/utilities/app_utils.dart'
    show playedIntoSong, previousButtonEnabled, skipBackRestartsSong;
import 'package:musify/utilities/map_utils.dart';
import 'package:musify/utilities/media_duration.dart';
import 'package:musify/utilities/mediaitem.dart';
import 'package:musify/utilities/platform_utils.dart';
import 'package:musify/utilities/queue_entry_utils.dart';
import 'package:musify/utilities/repeat_mode_utils.dart';
import 'package:rxdart/rxdart.dart';

/// The likeable song on display, which is not always the queue's current
/// song (a radio station plays outside the queue). A live stream and a
/// local file cannot be liked, as in the app.
String? likeableYtidOf(MediaItem? item) {
  if (item == null || item.extras?['isLive'] == true) return null;
  final ytid = item.extras?['ytid']?.toString();
  return ytid == null || ytid.isEmpty || isLocalSongId(ytid) ? null : ytid;
}

class MusifyAudioHandler extends BaseAudioHandler implements AndroidAutoHost {
  MusifyAudioHandler() {
    final androidEqualizer = Platform.isAndroid ? AndroidEqualizer() : null;
    _androidEqualizer = androidEqualizer;
    audioPlayer = AudioPlayer(
      handleInterruptions: isMobilePlatform,
      handleAudioSessionActivation: isMobilePlatform,
      audioPipeline: androidEqualizer == null
          ? null
          : AudioPipeline(androidAudioEffects: [androidEqualizer]),
      audioLoadConfiguration: playbackLoadConfigurationFor(
        wholeSong: bufferWholeSong.value,
      ),
    );
    if (volume < 1) unawaited(audioPlayer.setVolume(volume));

    _androidAutoBrowser = AndroidAutoBrowser(this);
    _setupEventSubscriptions();
    if (isAndroidPlatform) {
      // Controllers outside the app (Android Auto, car head units, watches)
      // only learn the modes from the playback state, whichever way they
      // change. The desktop controls do not read like, shuffle or repeat.
      shuffleNotifier.addListener(_publishPlaybackModes);
      repeatNotifier.addListener(_publishPlaybackModes);
      userLikedSongsList.addListener(_publishPlaybackModes);
      _androidAutoBrowser.setupMediaBrowserSubscriptions();
    }
    _updatePlaybackState();

    if (isAndroidPlatform) {
      audioPlayer.setAndroidAudioAttributes(
        const AndroidAudioAttributes(
          contentType: AndroidAudioContentType.music,
          usage: AndroidAudioUsage.media,
        ),
      );
    }

    _initialize();
  }

  // Player and service collaborators.
  late final AndroidEqualizer? _androidEqualizer;
  late final AudioPlayer audioPlayer;
  late final AndroidAutoBrowser _androidAutoBrowser;
  bool _equalizerInitialized = false;
  Future<bool>? _equalizerInitFuture;
  DateTime _equalizerRetryNotBefore = DateTime.fromMillisecondsSinceEpoch(0);

  // Queue contents and active positions.
  final List<Map> _queueList = [];
  final List<Map> _originalQueueList = [];
  final Map<String, Map> _originalQueueEntriesById = {};
  final List<Map> _historyList = [];
  final BehaviorSubject<List<Map>> _queueMapStream =
      BehaviorSubject<List<Map>>.seeded([]);
  final QueueEntryIdManager _queueEntryIds = QueueEntryIdManager();
  int _currentQueueIndex = 0;
  int _currentLoadingIndex = -1;
  int _currentLoadingTransitionId = -1;

  /// Whether the queue held another entry when the current load started,
  /// tied to that load: clearing the queue or removing the others while
  /// it loads must not make the song look like one that was alone all
  /// along, which repeat all would retry after a failure.
  ({int transitionId, String entryId, bool hadAnotherEntry})?
  _loadingQueueShape;
  Completer<void>? _stagedConnectSource;
  bool Function()? zenifyConnectOwnsQueue;
  int zenifyConnectCompletedTracks = 0;
  bool zenifyConnectSleepAtTrackEnd = false;
  double? _speedBeforeConnect;
  AudioServiceRepeatMode? _connectRepeatMode;
  String? _lastMirroredHistoryEntryId;
  bool _castStatsPlaying = false;
  Future<void> _speedChange = Future.value();

  AudioServiceRepeatMode get _playbackRepeatMode {
    if (_connectRepeatMode case final repeat? when _receivingConnectQueue) {
      return repeat;
    }
    return repeatNotifier.value;
  }

  bool get _receivingConnectQueue => zenifyConnectOwnsQueue?.call() ?? false;

  bool get zenifyConnectQueueEnded =>
      _receivingConnectQueue &&
      !hasNext &&
      _playbackRepeatMode == AudioServiceRepeatMode.none &&
      audioPlayer.processingState == ProcessingState.completed;
  double _volumeBeforeMute = 1;
  double? _volumeBeforeLowering;
  DateTime? _lastVolumeLowering;
  double? _volumeGestureStart;
  double _remoteVolumeBeforeMute = 1;
  static const _remoteVolumeSteps = 20;

  // Volume. The user's choice is kept here (the sleep timer's fade moves it
  // too); the player gets it times the fade between songs.
  final BehaviorSubject<double> _volumeSubject = BehaviorSubject.seeded(
    _savedVolume(),
  );
  late final BehaviorSubject<double> _effectiveVolumeSubject =
      BehaviorSubject.seeded(_volumeSubject.value);
  Timer? _volumeSaveTimer;
  double? _pendingVolume;
  Future<void>? _volumeWrite;
  late final _songFade = SongFade(
    read: _songFadeState,
    write: () => _applyVolume().catchError((Object e, StackTrace stackTrace) {
      logger.log('Error fading the volume', error: e, stackTrace: stackTrace);
    }),
  );
  int _fadeInTransitionId = -1;
  bool _advancingByItself = false;

  // Playback transition and state-update coordination.
  bool _isUpdatingState = false;
  bool _pendingPlaybackStateUpdate = false;
  bool _pendingForcedPlaybackStateUpdate = false;
  int _songTransitionCounter = 0;
  int _playbackRequest = 0;

  /// The request the loading song belongs to: a newer one (a shared
  /// song, a Mood or a radio still reading from the network) holds
  /// its start. It finishes loading paused, and Play can still start
  /// it if the newer choice never lands.
  int _loadingPlaybackRequest = 0;

  /// The user's latest play or pause choice for the queue. It outlives a
  /// load: a song that fails to load stops the player, so the player's own
  /// playing flag no longer says whether the advance after the error may
  /// start the next song or must land on it paused.
  bool _queuePlayWhenReady = true;

  /// A failed song's advance to the next one is waiting out its delay:
  /// play and pause in that interval still decide how it lands.
  bool _errorAdvancePending = false;

  /// A song ended and its automatic advance has not landed yet. The
  /// advance may start one load; a manual choice replaces it instead
  /// of queueing behind it, and the generation keeps the replaced
  /// advance from clearing a later song's end when its load lands.
  bool _completionEventPending = false;
  bool _completionHandlerLoadStarted = false;
  int _completionEventGeneration = 0;
  // The entry that ended, so replay can still find it after the advance
  // has moved the current index to the next song.
  String? _completionEndedEntryId;
  // A manual replay whose song's end event may still be queued: that
  // event must not advance past the replay when it is delivered. It
  // only stands for the turn in which such an event would arrive.
  bool _replayReplacedCompletion = false;
  int _replaySuppressionGeneration = 0;
  String? _lastError;
  void Function()? onLocalFileUnavailable;
  int _consecutiveErrors = 0;

  /// A song of the queue failed to load. The player still holds the one
  /// before it, which the user already left: Play loads the failed song
  /// again instead of resuming that one.
  bool _reloadOnPlay = false;

  /// A source can die while the player still reports playing: silent in
  /// buffering, or idle after an error (an expired stream URL after a long
  /// pause), which nothing else handles. The watchdog rides the player-state
  /// listener below: no new listener, one one-shot timer only while stuck.
  late final _stallWatchdog = BufferingStallWatchdog(
    read: () => (
      position: audioPlayer.position,
      bufferedPosition: audioPlayer.bufferedPosition,
    ),
    onStall: _handleBufferingStall,
  );

  /// The entry last reloaded for a stall, where and when: dying again right
  /// there is a playback error, not another reload.
  ({String entryId, Duration position, DateTime at})? _stallReload;

  /// Where the player last was before going idle: on Android the error event
  /// carries the position of the last play or seek, not where the song died.
  Duration _livePosition = Duration.zero;

  // The stations of the list the playing radio station was chosen from, in
  // order: previous and next switch among them. Empty when it was played alone.
  List<RadioStation> _radioStations = const [];
  bool _radioSwitching = false;

  // Timers and sleep-timer state.
  late final _sleepTimer = SleepTimer(
    readVolume: () => localVolume,
    writeVolume: _setUserVolume,
    onExpired: () async {
      final command = _sleepTimerCommand;
      sleepTimerExpired = true;
      sleepTimerEndOfSong = false;
      await stop();
      if (command == _sleepTimerCommand) sleepTimerNotifier.value = null;
    },
    onError: (error, stack) {
      logger.log('Sleep timer fade failed', error: error, stackTrace: stack);
      sleepTimerNotifier.value = null;
    },
  );
  int _sleepTimerCommand = 0;
  Timer? _debounceTimer;
  bool sleepTimerExpired = false;
  bool sleepTimerEndOfSong = false;

  final _queueMemory = QueuePersistenceService();
  Duration? _resumePosition;
  String? _resumeEntryId;
  final _resumeSeeks = PublishSubject<void>();

  /// [position] as a time in the whole song. SponsorBlock cuts a song into
  /// clips and the player reports positions inside the current clip alone,
  /// so a saved position needs the clip's start added back.
  Duration _wholeSongPosition(Duration position) {
    final source = audioPlayer.sequenceState.currentSource;
    return source is ClippingAudioSource
        ? (source.start ?? Duration.zero) + position
        : position;
  }

  /// Where a whole-song position starts in [source]: the clip that holds
  /// it and the position inside that clip. A position inside a cut
  /// segment starts the next clip; a source without clips keeps the
  /// position as it is.
  ({int? index, Duration? position}) _resumeSeek(AudioSource source) =>
      _seekInSequence(source.sequence, _resumePosition);

  ({int? index, Duration? position}) _seekInSequence(
    List<IndexedAudioSource> sequence,
    Duration? resume,
  ) {
    if (resume == null) return (index: null, position: null);
    if (sequence.isEmpty ||
        (sequence.length == 1 && sequence.first is! ClippingAudioSource)) {
      return (index: null, position: resume);
    }
    for (var i = 0; i < sequence.length; i++) {
      final clip = sequence[i];
      if (clip is! ClippingAudioSource) {
        return (index: null, position: resume);
      }
      final start = clip.start ?? Duration.zero;
      if (clip.end == null || resume < clip.end!) {
        return (
          index: i,
          position: resume > start ? resume - start : Duration.zero,
        );
      }
    }
    final start = (sequence.last as ClippingAudioSource).start ?? Duration.zero;
    return (
      index: sequence.length - 1,
      position: resume > start ? resume - start : Duration.zero,
    );
  }

  /// The SponsorBlock clip a saved position will land in, when the segments
  /// are already known on this device (a downloaded song stores them).
  /// Play reports positions inside the clip alone, so before it the bar
  /// shows the same scale instead of jumping when the song loads. A saved
  /// position inside a cut segment lands at the next clip's start.
  ({Duration start, Duration? end})? get _resumeClip {
    final resume = _resumePosition;
    final song = currentSong;
    if (resume == null ||
        song == null ||
        !sponsorBlockSupport.value ||
        (_resumeEntryId != null && _resumeEntryId != song['queueEntryId'])) {
      return null;
    }
    final ytid = song['ytid']?.toString();
    if (ytid == null || ytid.isEmpty || isLocalSongId(ytid)) return null;
    final segments = getCachedSponsorBlockSegments(ytid);
    if (segments == null || segments.isEmpty) return null;
    final sorted = [...segments]
      ..sort((a, b) => (a['start'] ?? 0).compareTo(b['start'] ?? 0));
    var lastEnd = 0;
    for (final segment in sorted) {
      final start = segment['start'] ?? 0;
      final end = segment['end'] ?? 0;
      if (start > lastEnd) {
        final clip = (
          start: Duration(seconds: lastEnd),
          end: Duration(seconds: start),
        );
        if (resume < clip.end) return clip;
      }
      if (end > lastEnd) lastEnd = end;
    }
    return (start: Duration(seconds: lastEnd), end: null);
  }

  /// A saved position as the bar shows it: inside its clip when the clips
  /// are known, in the whole song otherwise.
  Duration get _displayedResumePosition {
    final resume = _resumePosition!;
    final clip = _resumeClip;
    if (clip == null) return resume;
    final relative = resume - clip.start;
    return relative.isNegative ? Duration.zero : relative;
  }

  /// The total the bar shows beside [_displayedResumePosition]: the clip's
  /// own length while a saved position waits in a known clip.
  Duration _displayedDuration(Duration? player) {
    final clip = _resumePosition == null ? null : _resumeClip;
    if (clip != null) {
      final end =
          clip.end ??
          mediaItem.valueOrNull?.duration ??
          readMediaDuration(currentSong?['duration']);
      if (end != null && end > clip.start) return end - clip.start;
    }
    return _knownDuration(player);
  }

  Future<void> persistPlaybackState() async {
    if (_currentLoadingIndex < 0 &&
        audioPlayer.processingState != ProcessingState.idle &&
        _playerSourceMatchesCurrentSong() &&
        currentSong != null) {
      _queueMemory.savePosition(
        _queueEntryIds.ensureId(currentSong!),
        _wholeSongPosition(audioPlayer.position),
      );
    }
    await _queueMemory.flush();
  }

  void _restoreQueue() {
    if (_queueList.isNotEmpty) return;
    final saved = _queueMemory.read();
    if (saved == null) return;
    _queueList.addAll(saved.songs);
    _originalQueueList.addAll(saved.original);
    _currentQueueIndex = saved.index;
    _queueKeepsGoing = saved.keepGoing;
    _hydrateQueueEntryIds();
    _resumePosition = saved.position;
    _resumeEntryId = _queueEntryIds.ensureId(currentSong!);
    _rebuildOriginalQueueEntryIndex();
    _queueMemory.restored(
      _queueList,
      _originalQueueList,
      keepGoing: _queueKeepsGoing,
    );
    _updateQueueMediaItems();
    _updatePlaybackState(force: true);
  }

  // Background stream preload state. The generation is bumped whenever
  // the state is reset, so a preload from before the reset neither
  // starts nor touches the counter and marks of the new state.
  int _preloadGeneration = 0;
  int _activePreloadCount = 0;
  final Set<String> _preloadingYtIds = <String>{};
  final Set<String> _preloadedYtIds = <String>{};

  // Playback, history, and timing limits.
  static const int _maxConsecutiveErrors = 3;
  static const int _maxHistorySize = 50;
  static const int _queueLookahead = 3;
  static const int _maxConcurrentPreloads = 2;
  static const Duration _errorRetryDelay = Duration(seconds: 2);
  static const Duration _songTransitionTimeout = Duration(seconds: 30);
  static const Duration _debounceInterval = Duration(milliseconds: 150);
  static const Duration _positionDataThreshold = Duration(milliseconds: 250);
  static const Duration _playbackStateHeartbeat = Duration(seconds: 1);

  // Derived player streams.
  late final Stream<PositionData> _positionDataStream =
      Rx.merge([
        Rx.combineLatest3<Duration, Duration, Duration?, PositionData>(
          audioPlayer.positionStream,
          audioPlayer.bufferedPositionStream,
          audioPlayer.durationStream,
          (position, bufferedPosition, duration) =>
              _castPositionData ??
              PositionData(
                // A song that failed to load waits for Play at its saved
                // spot or its start: the player still reports where the
                // song before it stopped, which is not this song's place.
                _resumePosition != null
                    ? _displayedResumePosition
                    : _reloadOnPlay
                    ? Duration.zero
                    : position,
                _reloadOnPlay ? wholeSongPosition : bufferedPosition,
                _reloadOnPlay
                    ? mediaItem.valueOrNull?.duration ?? Duration.zero
                    : _displayedDuration(duration),
                wholeSongPosition: _reloadOnPlay || _resumePosition != null
                    ? wholeSongPosition
                    : _wholeSongPosition(position),
                wholeSongDuration: wholeSongDuration,
              ),
        ),
        // A seek in a restored song that has not loaded moves no player stream.
        _resumeSeeks.map((_) => currentPositionData),
      ]).distinct((prev, curr) {
        return (prev.position - curr.position).abs() < _positionDataThreshold &&
            prev.duration == curr.duration &&
            (prev.bufferedPosition - curr.bufferedPosition).abs() <
                _positionDataThreshold;
      }).asBroadcastStream();

  Stream<PositionData> get positionDataStream => _positionDataStream;

  Stream<double> get volumeStream => _effectiveVolumeSubject.stream;
  double get volume => _effectiveVolumeSubject.value;
  double get localVolume => _volumeSubject.value;

  void _syncEffectiveVolume() {
    final cast = CastManager.activeSession;
    final next = cast != null && cast.isZenifyConnect
        ? (cast.remoteVolume.value ?? _volumeSubject.value)
        : _volumeSubject.value;
    if (!_effectiveVolumeSubject.isClosed &&
        _effectiveVolumeSubject.value != next) {
      _effectiveVolumeSubject.add(next);
    }
    _syncAndroidPlaybackInfo();
  }

  void _syncAndroidPlaybackInfo() {
    if (!isAndroidPlatform || androidPlaybackInfo.isClosed) return;
    final cast = CastManager.activeSession;
    final remote = cast != null && cast.isZenifyConnect
        ? cast.remoteVolume.value
        : null;
    final next = remote != null
        ? RemoteAndroidPlaybackInfo(
            volumeControlType: AndroidVolumeControlType.absolute,
            maxVolume: _remoteVolumeSteps,
            volume: (remote * _remoteVolumeSteps).round().clamp(
              0,
              _remoteVolumeSteps,
            ),
          )
        : LocalAndroidPlaybackInfo();
    if (androidPlaybackInfo.valueOrNull != next) {
      androidPlaybackInfo.add(next);
    }
  }

  Future<void> _setUserVolume(double value) {
    _volumeSubject.add(value.clamp(0.0, 1.0));
    _syncEffectiveVolume();
    return _applyVolume();
  }

  Future<void> _applyVolume() =>
      audioPlayer.setVolume(localVolume * _songFade.gain);

  /// Keeps the fade in step with the player. While a song loads the player
  /// still holds the one before it: the fade waits for the new one.
  void _updateSongFade() {
    // Fade off and already at full volume: nothing to keep in step. A gain
    // below 1 still updates, so switching the fade off restores it.
    if (songFadeSeconds.value == 0 && _songFade.gain == 1) {
      _songFade.cancel();
      return;
    }
    if (_currentLoadingIndex < 0) {
      unawaited(_songFade.update());
    } else {
      _songFade.cancel();
    }
  }

  /// Whether the song playing will be followed by another one by itself.
  bool get _advancesByItself =>
      !_playsRadio &&
      !sleepTimerEndOfSong &&
      switch (_playbackRepeatMode) {
        AudioServiceRepeatMode.one => false,
        AudioServiceRepeatMode.all => _queueList.isNotEmpty,
        _ => hasNext,
      };

  SongFadeState _songFadeState() => (
    position: audioPlayer.position,
    duration: audioPlayer.duration,
    // SponsorBlock may cut a song into clips, each with positions of its own.
    seconds: audioPlayer.sequence.length > 1 ? 0 : songFadeSeconds.value,
    fadeOut: _advancesByItself,
    playing:
        audioPlayer.playing &&
        audioPlayer.processingState == ProcessingState.ready,
  );

  /// Where the song is: the saved spot until a restored song has loaded, the
  /// player's position otherwise.
  Duration get _position =>
      CastManager.activeSession?.position.value ??
      (_resumePosition != null
          ? _displayedResumePosition
          : _reloadOnPlay
          ? Duration.zero
          : audioPlayer.position);

  PositionData? get _castPositionData {
    final cast = CastManager.activeSession;
    if (cast == null) return null;
    return PositionData(
      cast.position.value,
      cast.position.value,
      _knownDuration(cast.duration.value),
    );
  }

  /// Where the current song is in whole-song time, for handing it to a
  /// receiver, which gets the whole song. The bar shows a SponsorBlock
  /// clip's own scale instead: a song saved at 2:30 past a 1:00-1:30 cut
  /// shows 1:00 there, and the player reports the same while it plays
  /// the second clip.
  Duration get wholeSongPosition =>
      _resumePosition ??
      (_reloadOnPlay
          ? Duration.zero
          : _wholeSongPosition(audioPlayer.position));

  /// The whole song's length, for a receiver reporting back to its
  /// controller: the player only knows the current SponsorBlock clip's
  /// own length, so the known track length wins, and a clip that runs
  /// to the end of the song proves at least its own end.
  Duration get wholeSongDuration {
    // A restored song has not loaded: the player still holds whatever
    // played before it, so only the track's own length counts.
    if (_resumePosition != null) {
      return mediaItem.valueOrNull?.duration ??
          readMediaDuration(currentSong?['duration']) ??
          Duration.zero;
    }
    final source = audioPlayer.sequenceState.currentSource;
    if (source is! ClippingAudioSource) {
      return _knownDuration(audioPlayer.duration);
    }
    var whole =
        mediaItem.valueOrNull?.duration ??
        readMediaDuration(currentSong?['duration']) ??
        Duration.zero;
    final player = audioPlayer.duration;
    final clipEnd =
        source.end ??
        (player == null ? null : (source.start ?? Duration.zero) + player);
    if (clipEnd != null && clipEnd > whole) whole = clipEnd;
    return whole;
  }

  /// Where the song is in whole-song time, the receiver's included: the
  /// scale the system controls publish against the whole duration the
  /// media item carries, and the one their seeks come back in. The bar
  /// keeps the clip's own scale instead.
  Duration get systemPosition =>
      CastManager.activeSession?.position.value ?? wholeSongPosition;

  /// Where playing the current song starts in whole-song time: the
  /// first SponsorBlock clip's start, past a cut at the beginning.
  /// A restored song has not loaded, so its clips come from the
  /// segments stored with it, as [_resumeClip] reads them.
  Duration get _firstClipStart {
    if (_resumePosition == null) {
      final first = audioPlayer.sequence.firstOrNull;
      return first is ClippingAudioSource
          ? first.start ?? Duration.zero
          : Duration.zero;
    }
    final song = currentSong;
    if (song == null ||
        !sponsorBlockSupport.value ||
        (_resumeEntryId != null && _resumeEntryId != song['queueEntryId'])) {
      return Duration.zero;
    }
    final ytid = song['ytid']?.toString();
    if (ytid == null || ytid.isEmpty || isLocalSongId(ytid)) {
      return Duration.zero;
    }
    final segments = getCachedSponsorBlockSegments(ytid);
    if (segments == null || segments.isEmpty) return Duration.zero;
    final sorted = [...segments]
      ..sort((a, b) => (a['start'] ?? 0).compareTo(b['start'] ?? 0));
    var start = 0;
    for (final segment in sorted) {
      if ((segment['start'] ?? 0) > start) break;
      final end = segment['end'] ?? 0;
      if (end > start) start = end;
    }
    return Duration(seconds: start);
  }

  /// How much of the current song has actually played, for the
  /// previous button: whole-song time minus where playing starts, so
  /// a SponsorBlock cut at the beginning does not make the song look
  /// seconds in the moment it starts. A Connect receiver cuts on its
  /// own side, so there playing starts at the first position it
  /// reported after the load; a cast receiver plays the whole song,
  /// cut included, so its position is already how much has played.
  Duration get _playedIntoCurrentSong {
    final cast = CastManager.activeSession;
    if (cast != null) {
      if (!cast.isZenifyConnect) {
        // Right after Next the receiver still reports the song before
        // this one; its position is not how far this song has played,
        // and restarting on it races the load still in flight.
        final song = currentSong;
        return song != null && cast.isPositionFor(_queueEntryIds.ensureId(song))
            ? cast.position.value
            : Duration.zero;
      }
      final start = cast.connectSongStart;
      return start == null
          ? Duration.zero
          : playedIntoSong(position: cast.position.value, start: start);
    }
    return playedIntoSong(position: systemPosition, start: _firstClipStart);
  }

  /// Current snapshot, for listeners that subscribe while paused and would
  /// otherwise see nothing until the next position event.
  PositionData get currentPositionData =>
      _castPositionData ??
      PositionData(
        _position,
        _reloadOnPlay ? wholeSongPosition : audioPlayer.bufferedPosition,
        _reloadOnPlay
            ? mediaItem.valueOrNull?.duration ?? Duration.zero
            : _displayedDuration(audioPlayer.duration),
        wholeSongPosition: wholeSongPosition,
        wholeSongDuration: wholeSongDuration,
      );

  // libmpv reports zero while a song opens, which put a restored position past the end.
  Duration _knownDuration(Duration? player) =>
      player != null && player > Duration.zero
      ? player
      : mediaItem.valueOrNull?.duration ?? Duration.zero;

  Stream<List<Map>> get queueAsMapStream => _queueMapStream.stream;
  int get currentQueueIndex => _currentQueueIndex;
  bool get _hasCurrentQueueIndex =>
      _currentQueueIndex >= 0 && _currentQueueIndex < _queueList.length;

  Map? get currentSong =>
      _hasCurrentQueueIndex ? _queueList[_currentQueueIndex] : null;

  /// Reflects receiver-initiated track changes without opening a local source.
  void showZenifyConnectEntry(String id) {
    final index = _queueList.indexWhere((song) => song['queueEntryId'] == id);
    if (index < 0 || index == _currentQueueIndex) return;
    _currentQueueIndex = index;
    mediaItem.add(_getMediaItemForQueue(_queueList[index]));
    _queueMemory.saveQueue(
      _queueList,
      _originalQueueList,
      index,
      keepGoing: _queueKeepsGoing,
    );
    syncCastListeningStats(
      playing: CastManager.activeSession?.isPlaying ?? false,
      trackChanged: true,
    );
    _updatePlaybackState(force: true);
  }

  /// Whether the local player currently holds the source for [currentSong]
  /// (and is not mid-transition loading another track).
  bool get isCurrentSourceSynced =>
      _currentLoadingIndex < 0 && _playerSourceMatchesCurrentSong();

  /// Replaces the mirrored queue when the active Connect receiver switches to
  /// a different song or playlist locally, keeping both devices synchronized
  /// without loading local audio.
  List<MediaItem> syncMirrorFromZenifyConnect(
    List<Map<String, dynamic>> tracks, {
    required int index,
    required Duration duration,
  }) {
    if (tracks.isEmpty || index < 0 || index >= tracks.length) {
      return queue.value;
    }
    final nextQueue = <Map>[
      for (var i = 0; i < tracks.length; i++)
        _queueEntryIds.createSong({
          'id': tracks[i]['ytid'],
          'ytid': tracks[i]['ytid'],
          'title': (tracks[i]['title']?.toString().trim().isNotEmpty ?? false)
              ? tracks[i]['title'].toString().trim()
              : tracks[i]['ytid'],
          'artist': tracks[i]['artist'] ?? '',
          if (tracks[i]['album']?.toString().trim().isNotEmpty ?? false)
            'album': tracks[i]['album'].toString().trim(),
          'highResImage':
              tracks[i]['image'] as String? ??
              'https://i.ytimg.com/vi/${tracks[i]['ytid']}/mqdefault.jpg',
          if (i == index && duration > Duration.zero)
            'duration': duration.inSeconds
          else if (tracks[i]['duration'] is int &&
              (tracks[i]['duration'] as int) > 0)
            'duration': tracks[i]['duration'],
        }),
    ];
    _queueList
      ..clear()
      ..addAll(nextQueue);
    _originalQueueList.clear();
    _originalQueueEntriesById.clear();
    _currentQueueIndex = index;
    _resumeEntryId = null;
    _resumePosition = null;
    _resetPreloadingState();
    _updateQueueMediaItems();
    if (duration > Duration.zero) {
      final current = mediaItem.valueOrNull;
      if (current != null && !durationEquals(current.duration, duration)) {
        mediaItem.add(current.copyWith(duration: duration));
      }
    }
    _queueMemory.saveQueue(
      _queueList,
      _originalQueueList,
      index,
      keepGoing: _queueKeepsGoing,
    );
    syncCastListeningStats(
      playing: CastManager.activeSession?.isPlaying ?? false,
      trackChanged: true,
    );
    _updatePlaybackState(force: true);
    return queue.value;
  }

  /// Updates the published media item's duration from an active Cast/Connect
  /// receiver so Android notifications and desktop media controls show the real
  /// track length instead of 00:00.
  void updateCastMediaDuration(Duration duration) {
    if (duration <= Duration.zero) {
      // Unknown length: do not keep showing the previous track's total.
      final current = mediaItem.valueOrNull;
      if (current?.duration != null) {
        // ignore: avoid_redundant_argument_values
        mediaItem.add(current!.copyWith(duration: null));
        _updatePlaybackState(force: true);
      }
      return;
    }
    final song = currentSong;
    if (song != null) song['duration'] = duration.inSeconds;
    final current = mediaItem.valueOrNull;
    // Receivers repeat the duration on every status: republish only a new one.
    if (current == null ||
        (current.duration != null &&
            durationEquals(current.duration, duration))) {
      return;
    }
    mediaItem.add(current.copyWith(duration: duration));
    final ytid = current.extras?['ytid']?.toString();
    if (ytid != null && ytid.isNotEmpty) {
      listeningStatsService.updateListeningSessionDuration(ytid, duration);
    }
    _updatePlaybackState(force: true);
  }

  Map? get _mirroredCastSong {
    if (_playsRadio) return null;
    final song = currentSong;
    if (song == null || song['isLive'] == true || isLocalSongId(song['ytid'])) {
      return null;
    }
    return song;
  }

  /// Keeps listening stats (Recap) and Recently Played history accurate on the
  /// mirrored controller device while playback runs on a Connect receiver.
  void syncCastListeningStats({
    required bool playing,
    bool trackChanged = false,
    bool ended = false,
  }) {
    if (ended) {
      if (_castStatsPlaying || _lastMirroredHistoryEntryId != null) {
        listeningStatsService.finishListeningSession(
          countCurrentTick: true,
          wasPlaying: _castStatsPlaying,
        );
        unawaited(listeningStatsService.flush());
      }
      _castStatsPlaying = false;
      _lastMirroredHistoryEntryId = null;
      return;
    }
    final song = _mirroredCastSong;
    if (song == null) {
      if (trackChanged || !playing) {
        listeningStatsService.pauseListeningSession();
        if (trackChanged) {
          listeningStatsService.finishListeningSession(wasPlaying: false);
        }
        _castStatsPlaying = false;
      }
      return;
    }
    final entryId =
        song['queueEntryId']?.toString() ?? song['ytid']?.toString();
    if (playing && entryId != null && _lastMirroredHistoryEntryId != entryId) {
      final alreadyTopRecent =
          _lastMirroredHistoryEntryId == null &&
          userRecentlyPlayed.value.isNotEmpty &&
          userRecentlyPlayed.value.first['ytid'] == song['ytid'];
      _lastMirroredHistoryEntryId = entryId;
      if (!alreadyTopRecent) {
        unawaited(updateRecentlyPlayed(song['ytid'], songFallback: song));
      }
    }
    if (trackChanged) {
      listeningStatsService
        ..finishListeningSession(
          countCurrentTick: true,
          wasPlaying: _castStatsPlaying,
        )
        ..startListeningSession(
          song,
          duration: mediaItem.valueOrNull?.duration,
          isPlaying: playing,
        );
      _castStatsPlaying = playing;
      return;
    }
    if (playing == _castStatsPlaying) return;
    if (playing) {
      listeningStatsService
        ..startListeningSessionIfNeeded(currentSong: song, isPlaying: true)
        ..resumeListeningSession(currentSong: song);
    } else {
      listeningStatsService.pauseListeningSession();
      unawaited(listeningStatsService.flush());
    }
    _castStatsPlaying = playing;
  }

  /// The local player remains paused on disconnect; Play reloads this entry
  /// at the last receiver position even if another source remains attached.
  Future<void> saveZenifyConnectPosition(
    String entryId,
    Duration position,
  ) async {
    if (currentSong?['queueEntryId'] != entryId) {
      // A directly played song has no queue entry to reload. The
      // receiver's position is whole-song time, like the saved one
      // below, so it lands in the SponsorBlock clip that holds it.
      if (mediaItem.value?.id == entryId) await seekWholeSong(position);
      return;
    }
    _resumeEntryId = entryId;
    _resumePosition = position;
    _queueMemory.savePosition(entryId, position);
    _resumeSeeks.add(null);
  }

  /// A radio station plays, not a song of the queue (which a station leaves
  /// untouched, so it may still hold the songs that played before it). A live
  /// video in the queue is a queue song: its id is the queue's current one.
  bool get _playsRadio {
    final item = mediaItem.valueOrNull;
    return item?.extras?['isLive'] == true &&
        item?.extras?['ytid']?.toString() != currentSong?['ytid']?.toString();
  }

  /// Whether previous and next have another station to switch to.
  bool get _canSkipRadio => _playsRadio && _radioStations.length > 1;

  bool get hasNext => _playsRadio
      ? _canSkipRadio
      : _hasCurrentQueueIndex && _currentQueueIndex < _queueList.length - 1;

  bool get shouldContinuePlayback =>
      CastManager.activeSession?.isPlaying ??
      (_currentLoadingIndex >= 0 || _errorAdvancePending
          ? _queuePlayWhenReady
          : audioPlayer.playing);

  /// A song is being loaded to play as soon as it is ready: what the controls
  /// show meanwhile is playing, not a pause between two songs.
  bool get _playsWhenLoaded => _currentLoadingIndex >= 0 && _queuePlayWhenReady;

  /// Whether the picker adds a song when the queue runs out: when the user
  /// chose it, and always for a queue the Moods started.
  bool get _continuesQueue =>
      !_receivingConnectQueue &&
      (playNextSongAutomatically.value || _queueKeepsGoing);
  bool _queueKeepsGoing = false;

  /// With the queue repeating, previous on the first song wraps to the
  /// last one, as next on the last wraps to the first.
  bool get _wrapsToLastSong =>
      _playbackRepeatMode == AudioServiceRepeatMode.all &&
      _queueList.length > 1;

  bool get hasPrevious => _playsRadio
      ? _canSkipRadio
      : _currentQueueIndex > 0 || _historyList.isNotEmpty || _wrapsToLastSong;

  /// Previous also restarts the first song, so the system controls enable
  /// it wherever the app button does.
  bool get canSkipToPrevious => previousButtonEnabled(
    playsRadio: _playsRadio,
    canSkipRadio: _canSkipRadio,
    hasPrevious: hasPrevious,
    hasCurrentSong: currentSong != null,
    isLive: mediaItem.valueOrNull?.extras?['isLive'] == true,
  );

  bool get canSkipToNext => _playsRadio
      ? _canSkipRadio
      : _hasCurrentQueueIndex &&
            (hasNext ||
                _playbackRepeatMode == AudioServiceRepeatMode.all ||
                (_continuesQueue &&
                    audioPlayer.playing &&
                    !offlineMode.value &&
                    _playbackRepeatMode == AudioServiceRepeatMode.none &&
                    _currentLoadingIndex == -1));

  static const _likeAction = 'toggleLike';
  static const _shuffleAction = 'toggleShuffle';
  static const _repeatAction = 'cycleRepeat';

  AudioServiceShuffleMode get _shuffleMode => shuffleNotifier.value
      ? AudioServiceShuffleMode.all
      : AudioServiceShuffleMode.none;

  void _publishPlaybackModes() {
    final state = playbackState.valueOrNull;
    if (state == null) {
      _updatePlaybackState(force: true);
      return;
    }
    // Only the modes and their buttons change; position and queue stay.
    // copyWith restarts updateTime but keeps the old updatePosition, so
    // hand it the position extrapolated to now or the seek bar falls
    // back to where the last player event left it.
    playbackState.add(
      state.copyWith(
        updatePosition: state.position,
        controls: _controls(state.playing),
        repeatMode: repeatNotifier.value,
        shuffleMode: _shuffleMode,
      ),
    );
  }

  List<MediaControl> _controls(bool playing) {
    final hasMultipleTracks = _playsRadio
        ? _canSkipRadio
        : _queueList.length > 1;

    return [
      if (hasMultipleTracks)
        MediaControl.skipToPrevious
      else
        MediaControl.rewind,
      if (playing) MediaControl.pause else MediaControl.play,
      if (hasMultipleTracks)
        MediaControl.skipToNext
      else
        MediaControl.fastForward,
      ..._customControls(),
      // Last, so the notification's free slots go to like and shuffle as in
      // other music players. Android Auto still offers it.
      MediaControl.stop,
    ];
  }

  /// Like, shuffle and repeat, for controllers that only offer the session's
  /// custom actions: Android Auto, and the free slots of the media
  /// notification. Each icon shows the current state. A radio station has
  /// no queue to shuffle or repeat and cannot be liked.
  List<MediaControl> _customControls() {
    if (_playsRadio) return const [];
    final l10n = serviceLocalizations;
    final ytid = _likeableYtid;
    final repeatMode = repeatNotifier.value;
    return [
      if (ytid != null && isSongAlreadyLiked(ytid))
        MediaControl.custom(
          androidIcon: 'drawable/media_action_liked',
          label: l10n.removeFromLikedSongs,
          name: _likeAction,
        )
      else if (ytid != null)
        MediaControl.custom(
          androidIcon: 'drawable/media_action_like',
          label: l10n.addToLikedSongs,
          name: _likeAction,
        ),
      MediaControl.custom(
        androidIcon: shuffleNotifier.value
            ? 'drawable/media_action_shuffle_on'
            : 'drawable/media_action_shuffle',
        label: l10n.shuffle,
        name: _shuffleAction,
      ),
      MediaControl.custom(
        androidIcon: switch (repeatMode) {
          AudioServiceRepeatMode.one => 'drawable/media_action_repeat_one',
          AudioServiceRepeatMode.none => 'drawable/media_action_repeat',
          _ => 'drawable/media_action_repeat_on',
        },
        label: l10n.repeat,
        name: _repeatAction,
      ),
    ];
  }

  String? get _likeableYtid => likeableYtidOf(mediaItem.valueOrNull);

  Future<void> _toggleCurrentSongLike() async {
    final ytid = _likeableYtid;
    if (ytid == null) return;
    final song = currentSong;
    await updateSongLikeStatus(
      ytid,
      !isSongAlreadyLiked(ytid),
      songData: song != null && song['ytid']?.toString() == ytid
          ? song
          : mediaItemToMap(mediaItem.value!),
    );
  }

  /// Same order as the repeat button of the now playing screen.
  Future<void> _cycleRepeatMode() => setRepeatMode(
    nextRepeatMode(repeatNotifier.value, queueLength: _queueList.length),
  );

  final _processingStateMap = {
    ProcessingState.idle: AudioProcessingState.idle,
    ProcessingState.loading: AudioProcessingState.loading,
    ProcessingState.buffering: AudioProcessingState.buffering,
    ProcessingState.ready: AudioProcessingState.ready,
    ProcessingState.completed: AudioProcessingState.completed,
  };

  void _logStreamError(String message, Object error, StackTrace stackTrace) {
    logger.log(message, error: error, stackTrace: stackTrace);
  }

  void _setupEventSubscriptions() {
    audioPlayer.positionStream.listen(
      (position) {
        if (audioPlayer.processingState != ProcessingState.idle)
          _livePosition = position;
        _updateSongFade();
      },
      onError: (Object error, StackTrace stack) =>
          _logStreamError('Song fade position failed', error, stack),
    );
    audioPlayer.positionStream
        .where(
          (_) =>
              _currentLoadingIndex < 0 &&
              audioPlayer.playing &&
              _playerSourceMatchesCurrentSong(),
        )
        .throttleTime(const Duration(seconds: 30))
        .listen(
          (position) {
            final song = currentSong;
            if (song != null)
              _queueMemory.savePosition(
                _queueEntryIds.ensureId(song),
                _wholeSongPosition(position),
              );
          },
          onError: (Object error, StackTrace stack) =>
              _logStreamError('Position checkpoint failed', error, stack),
        );
    audioPlayer.playbackEventStream
        .throttleTime(const Duration(milliseconds: 100))
        .listen(
          (event) {
            _updatePlaybackState();
          },
          onError: (error, stackTrace) {
            _logStreamError('Playback event stream error', error, stackTrace);
          },
        );

    audioPlayer.processingStateStream.distinct().listen(
      _handleProcessingStateChange,
      onError: (error, stackTrace) {
        _logStreamError('Processing state stream error', error, stackTrace);
      },
    );

    audioPlayer.durationStream.listen(
      (duration) {
        if (_currentQueueIndex >= 0 &&
            _currentQueueIndex < _queueList.length &&
            duration != null &&
            _playerSourceMatchesCurrentSong()) {
          _updateCurrentMediaItemWithDuration(
            duration,
            preserveLongerKnown: _currentPlayerSourceIsClipped(),
          );
        }
      },
      onError: (error, stackTrace) {
        _logStreamError('Duration stream error', error, stackTrace);
      },
    );

    audioPlayer.playerStateStream.distinct().listen(
      (state) {
        // Transport changes are infrequent and must reach every control
        // immediately; only queue/sequence bookkeeping is debounced.
        _updatePlaybackState();
        _updateSongFade();
        _stallWatchdog.observe(
          playing: state.playing,
          buffering: state.processingState == ProcessingState.buffering,
          failed: state.processingState == ProcessingState.idle,
        );
        listeningStatsService.handlePlayerStateForListeningStats(
          state,
          currentSong: _songForStats,
        );
        if (state.processingState == ProcessingState.idle &&
            !state.playing &&
            _lastError != null) {
          Future.microtask(_handlePlaybackError);
        }
      },
      onError: (error, stackTrace) {
        _logStreamError('Player state stream error', error, stackTrace);
      },
    );

    Rx.combineLatest2(
          audioPlayer.currentIndexStream.distinct(),
          audioPlayer.sequenceStateStream.distinct(),
          (index, sequence) => {'index': index, 'sequence': sequence},
        )
        .throttleTime(const Duration(milliseconds: 100))
        .listen(
          (_) => _debouncedStateUpdate(),
          onError: (error, stackTrace) {
            _logStreamError('Current index stream error', error, stackTrace);
          },
        );
  }

  void _debouncedStateUpdate() {
    _debounceTimer?.cancel();
    _debounceTimer = Timer(_debounceInterval, () {
      if (!_isUpdatingState) {
        _updatePlaybackState();
      }
    });
  }

  void _hydrateQueueEntryIds() {
    _queueEntryIds
      ..ensureIds(_queueList)
      ..ensureIds(_originalQueueList);
  }

  void _rebuildOriginalQueueEntryIndex() {
    _originalQueueEntriesById
      ..clear()
      ..addEntries(
        _originalQueueList.map(
          (song) => MapEntry(_queueEntryIds.ensureId(song), song),
        ),
      );
  }

  MediaItem _getMediaItemForQueue(Map song) {
    return mapToMediaItem(song).copyWith(id: _queueEntryIds.ensureId(song));
  }

  List<MediaItem> _buildQueueMediaItems() =>
      _queueList.map(_getMediaItemForQueue).toList(growable: false);

  bool _playerSourceMatchesCurrentSong() {
    if (!_hasCurrentQueueIndex) return false;

    final sourceTag = audioPlayer.sequenceState.currentSource?.tag;
    if (sourceTag is! MediaItem) return false;

    // Entry identity, not the song: the same song played outside the
    // queue (a shared link) is not this entry, however equal the ytid.
    final sourceEntryId = sourceTag.extras?['queueEntryId']?.toString();
    return sourceEntryId != null &&
        sourceEntryId.isNotEmpty &&
        sourceEntryId ==
            _queueEntryIds.ensureId(_queueList[_currentQueueIndex]);
  }

  /// The queue song, while it is what the player holds. When something else
  /// plays (a radio station), the recap has no queue song to credit.
  Map? get _songForStats {
    final tag = audioPlayer.sequenceState.currentSource?.tag;
    if (tag is MediaItem && tag.extras?['isRadio'] == true) return null;
    return _playerSourceMatchesCurrentSong() ? currentSong : null;
  }

  /// The song the player holds, queue or not (a shared link), for
  /// starting a stats session: after a reset, the playing shared song
  /// counts again instead of waiting for the next track. A radio
  /// station is no song.
  Map? get _playingSongForStats {
    final tag = audioPlayer.sequenceState.currentSource?.tag;
    if (tag is! MediaItem || tag.extras?['isRadio'] == true) {
      return null;
    }
    return _playerSourceMatchesCurrentSong()
        ? currentSong
        : mediaItemToMap(tag);
  }

  bool _currentPlayerSourceIsClipped() {
    // A clipped SponsorBlock child can report only its own duration. Keeping
    // the longer track metadata deliberately favors a stable full-track total
    // over briefly publishing a segment length in the system notification.
    return audioPlayer.sequenceState.currentSource is ClippingAudioSource;
  }

  /// The length a listening session qualifies against: the player's own
  /// for a whole source, and for a SponsorBlock-clipped one the whole
  /// track length the clips and metadata prove, never the current clip's.
  Duration? _listeningSessionDuration(Map song) {
    final source = audioPlayer.sequenceState.currentSource;
    if (source is! ClippingAudioSource) return audioPlayer.duration;

    var whole = readMediaDuration(song['duration']);
    final item = mediaItem.valueOrNull;
    if (item?.extras?['ytid']?.toString() == song['ytid']?.toString()) {
      whole = preferStableMediaDuration(
        whole,
        item?.duration,
        preserveLongerKnown: true,
      );
    }
    for (final clip in audioPlayer.sequence) {
      if (clip is! ClippingAudioSource) continue;
      // A clip proves the song runs at least to its end, and the tail
      // clip at least to where it starts.
      whole = preferStableMediaDuration(
        whole,
        clip.end ?? clip.start,
        preserveLongerKnown: true,
      );
    }
    final playerDuration = audioPlayer.duration;
    if (source.end == null && playerDuration != null) {
      // The tail clip's own length plus where it starts is the whole song.
      whole = preferStableMediaDuration(
        whole,
        (source.start ?? Duration.zero) + playerDuration,
        preserveLongerKnown: true,
      );
    }
    return whole;
  }

  bool _isCurrentMediaItemMatchingSong(
    MediaItem? currentItem,
    MediaItem currentQueueMediaItem,
    String? currentSongYtid,
  ) {
    if (currentItem == null) return false;

    if (currentItem.id == currentQueueMediaItem.id) {
      return true;
    }

    return currentSongYtid != null &&
        currentSongYtid.isNotEmpty &&
        currentItem.extras?['ytid']?.toString() == currentSongYtid;
  }

  void _updateCurrentMediaItemWithDuration(
    Duration duration, {
    bool preserveLongerKnown = false,
  }) {
    try {
      final queueIndex = _currentQueueIndex;
      if (queueIndex < 0 || queueIndex >= _queueList.length) return;

      final currentSong = _queueList[queueIndex];
      final currentMediaItem = _getMediaItemForQueue(currentSong);
      final currentSongYtid = currentSong['ytid']?.toString();
      final currentItem = mediaItem.valueOrNull;
      final isMatchingCurrentItem = _isCurrentMediaItemMatchingSong(
        currentItem,
        currentMediaItem,
        currentSongYtid,
      );

      final existingQueue = queue.valueOrNull;
      final queueItem =
          existingQueue != null && queueIndex < existingQueue.length
          ? existingQueue[queueIndex]
          : null;
      final storedDuration = readMediaDuration(currentSong['duration']);
      var stableDuration = storedDuration;
      if (isMatchingCurrentItem) {
        stableDuration = preferStableMediaDuration(
          stableDuration,
          currentItem?.duration,
          preserveLongerKnown: true,
        );
      }
      stableDuration = preferStableMediaDuration(
        stableDuration,
        queueItem?.duration,
        preserveLongerKnown: true,
      );
      // The player reports the current SponsorBlock clip's length: a
      // clip that runs to the end of the song proves the whole length
      // from its start, an earlier clip only its own end.
      var reported = duration;
      final source = audioPlayer.sequenceState.currentSource;
      if (source is ClippingAudioSource) {
        final clipEnd =
            source.end ?? (source.start ?? Duration.zero) + duration;
        if (clipEnd > reported) reported = clipEnd;
      }
      stableDuration = preferStableMediaDuration(
        stableDuration,
        reported,
        preserveLongerKnown: preserveLongerKnown,
      );
      if (stableDuration == null) return;

      final durationSeconds = stableDuration.inSeconds;
      var queueMapChanged = false;
      if (!durationEquals(storedDuration, stableDuration)) {
        currentSong['duration'] = durationSeconds;
        queueMapChanged = true;
      }
      final queueEntryId = _queueEntryIds.ensureId(currentSong);
      final originalSong = _originalQueueEntriesById[queueEntryId];
      if (originalSong != null &&
          !durationEquals(
            readMediaDuration(originalSong['duration']),
            stableDuration,
          )) {
        originalSong['duration'] = durationSeconds;
      }

      var mediaItemChanged = false;
      if (currentItem != null &&
          isMatchingCurrentItem &&
          !durationEquals(currentItem.duration, stableDuration)) {
        mediaItem.add(currentItem.copyWith(duration: stableDuration));
        mediaItemChanged = true;
      } else if (!isMatchingCurrentItem) {
        mediaItem.add(currentMediaItem.copyWith(duration: stableDuration));
        mediaItemChanged = true;
      }

      listeningStatsService.updateListeningSessionDuration(
        currentSongYtid,
        stableDuration,
      );

      var publishedQueueChanged = false;
      if (existingQueue != null && queueItem != null) {
        if (!durationEquals(queueItem.duration, stableDuration)) {
          final updatedQueue = List<MediaItem>.from(existingQueue);
          updatedQueue[queueIndex] = queueItem.copyWith(
            duration: stableDuration,
          );
          queue.add(updatedQueue);
          publishedQueueChanged = true;
        }
      } else {
        final rebuiltQueue = _buildQueueMediaItems();
        if (queueIndex < rebuiltQueue.length) {
          rebuiltQueue[queueIndex] = rebuiltQueue[queueIndex].copyWith(
            duration: stableDuration,
          );
        }
        queue.add(rebuiltQueue);
        publishedQueueChanged = true;
      }

      if (queueMapChanged) {
        _queueMapStream.add(List.unmodifiable(_queueList));
        _queueMemory.saveQueue(
          _queueList,
          _originalQueueList,
          _currentQueueIndex,
          keepGoing: _queueKeepsGoing,
        );
      }
      if (mediaItemChanged || publishedQueueChanged) {
        _updatePlaybackState(force: true);
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error updating media item with duration',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  void resetListeningStatsSession({
    bool countCurrentTick = false,
    bool flushStats = true,
  }) {
    listeningStatsService.finishListeningSession(
      countCurrentTick: countCurrentTick,
      flushStats: flushStats,
    );
  }

  void startListeningStatsSessionIfNeeded() {
    listeningStatsService.startListeningSessionIfNeeded(
      currentSong: _playingSongForStats,
      isPlaying:
          audioPlayer.playing &&
          audioPlayer.processingState == ProcessingState.ready,
    );
  }

  Future<void> _initialize() async {
    try {
      try {
        _restoreQueue();
      } catch (e, stackTrace) {
        // A damaged saved queue must not keep the player from starting.
        logger.log(
          'Could not restore the queue',
          error: e,
          stackTrace: stackTrace,
        );
      }
      if (isMobilePlatform) {
        final session = await AudioSession.instance;
        await session.configure(const AudioSessionConfiguration.music());
      }

      // Always set loop mode to off - we handle all repeating through _handleSongCompletion
      // This ensures ProcessingState.completed is always fired for song transitions
      await audioPlayer.setLoopMode(LoopMode.off);

      // The queue is shuffled by hand; the player's own shuffle would
      // shuffle the SponsorBlock clips of a single song instead.
      await audioPlayer.setShuffleModeEnabled(false);

      // Initialize equalizer once at startup
      unawaited(_ensureEqualizerConfigured());
    } catch (e, stackTrace) {
      logger.log(
        'Error initializing audio session',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  List<double> _desktopEqualizerGains() {
    final saved = equalizerBandGains.value;
    return List<double>.generate(
      desktopEqualizerFrequencies.length,
      (i) => i < saved.length
          ? saved[i].clamp(desktopEqualizerMinDb, desktopEqualizerMaxDb)
          : 0.0,
    );
  }

  Future<void> _applyDesktopEqualizer({
    required bool enabled,
    required List<double> gains,
  }) async {
    final filter = buildDesktopEqualizerFilter(enabled: enabled, gains: gains);
    await JustAudioMediaKit.setNamedAudioFilter(
      desktopEqualizerFilterLabel,
      filter,
    );
  }

  Future<bool> _ensureEqualizerConfigured({bool force = false}) async {
    if (_androidEqualizer == null) {
      if (isDesktopPlatform && !_equalizerInitialized) {
        _equalizerInitialized = true;
        // Zero DSP overhead when off: only attach the mpv filter if enabled.
        if (equalizerEnabled.value) {
          await _applyDesktopEqualizer(
            enabled: true,
            gains: _desktopEqualizerGains(),
          );
        }
      }
      return isDesktopPlatform;
    }
    if (_equalizerInitialized) return true;

    final now = DateTime.now();
    if (!force && now.isBefore(_equalizerRetryNotBefore)) {
      return false;
    }

    if (!force && audioPlayer.audioSource == null) {
      return false;
    }

    final inFlight = _equalizerInitFuture;
    if (inFlight != null) {
      return inFlight;
    }

    _equalizerInitFuture = _configureEqualizer();
    try {
      return await _equalizerInitFuture!;
    } finally {
      _equalizerInitFuture = null;
    }
  }

  Future<bool> _configureEqualizer() async {
    final equalizer = _androidEqualizer;
    if (equalizer == null) return false;

    try {
      final params = await equalizer.parameters.timeout(
        const Duration(seconds: 3),
      );

      final savedGains = equalizerBandGains.value;
      if (savedGains.isNotEmpty) {
        for (var i = 0; i < params.bands.length && i < savedGains.length; i++) {
          final clamped = savedGains[i].clamp(
            params.minDecibels,
            params.maxDecibels,
          );
          await params.bands[i].setGain(clamped);
        }
      }

      await equalizer.setEnabled(equalizerEnabled.value);
      _equalizerInitialized = true;
      _equalizerRetryNotBefore = DateTime.fromMillisecondsSinceEpoch(0);
      return true;
    } catch (e, stackTrace) {
      _equalizerRetryNotBefore = DateTime.now().add(
        const Duration(seconds: 10),
      );
      logger.log(
        'Equalizer initialization deferred',
        error: e,
        stackTrace: stackTrace,
      );
      return false;
    }
  }

  Future<EqualizerParametersInfo?> getEqualizerParameters() async {
    final equalizer = _androidEqualizer;
    if (equalizer == null) {
      if (!isDesktopPlatform) return null;
      await _ensureEqualizerConfigured();
      final gains = _desktopEqualizerGains();
      return EqualizerParametersInfo(
        minDecibels: desktopEqualizerMinDb,
        maxDecibels: desktopEqualizerMaxDb,
        bands: [
          for (var i = 0; i < desktopEqualizerFrequencies.length; i++)
            EqualizerBandInfo(
              centerFrequency: desktopEqualizerFrequencies[i],
              gain: gains[i],
            ),
        ],
      );
    }

    final initialized = await _ensureEqualizerConfigured();
    if (!initialized) return null;
    try {
      final params = await equalizer.parameters.timeout(
        const Duration(seconds: 2),
      );
      return EqualizerParametersInfo(
        minDecibels: params.minDecibels,
        maxDecibels: params.maxDecibels,
        bands: [
          for (final band in params.bands)
            EqualizerBandInfo(
              centerFrequency: band.centerFrequency,
              gain: band.gain,
            ),
        ],
      );
    } catch (e, stackTrace) {
      logger.log(
        'Failed to get equalizer parameters',
        error: e,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  Future<void> setEqualizerEnabled(bool enabled) async {
    final equalizer = _androidEqualizer;
    if (equalizer == null) {
      if (!isDesktopPlatform) return;
      try {
        final gains = _desktopEqualizerGains();
        equalizerEnabled.value = enabled;
        unawaited(
          addOrUpdateData<bool>('settings', 'equalizerEnabled', enabled),
        );
        await _applyDesktopEqualizer(enabled: enabled, gains: gains);
      } catch (e, stackTrace) {
        logger.log(
          'Failed to set desktop equalizer enabled state',
          error: e,
          stackTrace: stackTrace,
        );
      }
      return;
    }

    final initialized = await _ensureEqualizerConfigured(force: true);
    if (!initialized) return;
    try {
      await equalizer.setEnabled(enabled);
      equalizerEnabled.value = enabled;
      unawaited(addOrUpdateData<bool>('settings', 'equalizerEnabled', enabled));
    } catch (e, stackTrace) {
      logger.log(
        'Failed to set equalizer enabled state',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> setEqualizerBandGain(int index, double gain) async {
    final equalizer = _androidEqualizer;
    if (equalizer == null) {
      if (!isDesktopPlatform) return;
      if (index < 0 || index >= desktopEqualizerFrequencies.length) return;
      try {
        final gains = _desktopEqualizerGains();
        gains[index] = gain.clamp(desktopEqualizerMinDb, desktopEqualizerMaxDb);
        equalizerBandGains.value = gains;
        unawaited(
          addOrUpdateData<List<double>>(
            'settings',
            'equalizerBandGains',
            gains,
          ),
        );
        if (equalizerEnabled.value) {
          await _applyDesktopEqualizer(enabled: true, gains: gains);
        }
      } catch (e, stackTrace) {
        logger.log(
          'Failed to set desktop equalizer band gain',
          error: e,
          stackTrace: stackTrace,
        );
      }
      return;
    }

    final initialized = await _ensureEqualizerConfigured(force: true);
    if (!initialized) return;

    try {
      final params = await equalizer.parameters;
      if (index < 0 || index >= params.bands.length) {
        return;
      }

      final clamped = gain.clamp(params.minDecibels, params.maxDecibels);
      await params.bands[index].setGain(clamped);

      final gains = params.bands.map((band) => band.gain).toList();
      equalizerBandGains.value = gains;
      unawaited(
        addOrUpdateData<List<double>>('settings', 'equalizerBandGains', gains),
      );
    } catch (e, stackTrace) {
      logger.log(
        'Failed to set equalizer band gain',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  /// Applies all equalizer band gains in a single persistence + DSP update
  /// (avoids rebuilding the mpv filter chain 10 times when selecting a preset).
  Future<void> setEqualizerBandGains(List<double> newGains) async {
    final equalizer = _androidEqualizer;
    if (equalizer == null) {
      if (!isDesktopPlatform) return;
      try {
        final gains = List<double>.generate(
          desktopEqualizerFrequencies.length,
          (i) => i < newGains.length
              ? newGains[i].clamp(desktopEqualizerMinDb, desktopEqualizerMaxDb)
              : 0.0,
        );
        equalizerBandGains.value = gains;
        unawaited(
          addOrUpdateData<List<double>>(
            'settings',
            'equalizerBandGains',
            gains,
          ),
        );
        if (equalizerEnabled.value) {
          await _applyDesktopEqualizer(enabled: true, gains: gains);
        }
      } catch (e, stackTrace) {
        logger.log(
          'Failed to set desktop equalizer band gains',
          error: e,
          stackTrace: stackTrace,
        );
      }
      return;
    }

    final initialized = await _ensureEqualizerConfigured(force: true);
    if (!initialized) return;
    try {
      final params = await equalizer.parameters;
      for (var i = 0; i < params.bands.length && i < newGains.length; i++) {
        await params.bands[i].setGain(
          newGains[i].clamp(params.minDecibels, params.maxDecibels),
        );
      }
      final gains = params.bands.map((band) => band.gain).toList();
      equalizerBandGains.value = gains;
      unawaited(
        addOrUpdateData<List<double>>('settings', 'equalizerBandGains', gains),
      );
    } catch (e, stackTrace) {
      logger.log(
        'Failed to set equalizer band gains',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> resetEqualizerBands() async {
    final equalizer = _androidEqualizer;
    if (equalizer == null) {
      if (!isDesktopPlatform) return;
      try {
        final gains = List<double>.filled(
          desktopEqualizerFrequencies.length,
          0,
        );
        equalizerBandGains.value = gains;
        unawaited(
          addOrUpdateData<List<double>>(
            'settings',
            'equalizerBandGains',
            gains,
          ),
        );
        // Flat bands remove the mpv filter completely so no DSP runs.
        await _applyDesktopEqualizer(enabled: false, gains: gains);
      } catch (e, stackTrace) {
        logger.log(
          'Failed to reset desktop equalizer bands',
          error: e,
          stackTrace: stackTrace,
        );
      }
      return;
    }

    final initialized = await _ensureEqualizerConfigured(force: true);
    if (!initialized) return;

    try {
      final params = await equalizer.parameters;
      for (final band in params.bands) {
        await band.setGain(0);
      }
      final gains = List<double>.filled(params.bands.length, 0);
      equalizerBandGains.value = gains;
      unawaited(
        addOrUpdateData<List<double>>('settings', 'equalizerBandGains', gains),
      );
    } catch (e, stackTrace) {
      logger.log(
        'Failed to reset equalizer bands',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  bool _hasSignificantPositionChange(
    Duration currentPosition,
    Duration lastUpdatePosition,
    DateTime lastUpdateTime,
    DateTime now,
    double speed,
  ) {
    final expectedPosition =
        lastUpdatePosition + (now.difference(lastUpdateTime)) * speed;
    return (currentPosition - expectedPosition).abs() >
        const Duration(milliseconds: 500);
  }

  /// Whether [song] is known to play from the device itself: a local
  /// file, or a download the app has registered. Its switch waits on no
  /// network, so publishing it as loading only flashes the spinner the
  /// controls show once loading lasts; it is published ready, at its
  /// own start, with the load's play/pause intention.
  bool _playsFromDevice(Map? song) {
    final ytid = song?['ytid']?.toString();
    if (ytid == null || ytid.isEmpty) return false;
    // Registered is not enough: a download whose file is gone falls
    // back to the network, and that load is a real one to show.
    try {
      if (isLocalSongId(ytid)) {
        final path = localFileCopyPath(ytid) ?? song?['audioPath']?.toString();
        return path != null && path.isNotEmpty && File(path).existsSync();
      }
      return isSongAlreadyOffline(ytid) &&
          downloadedAudioPaths(ytid).any((path) => File(path).existsSync());
    } catch (_) {
      return false;
    }
  }

  Map? get _loadingSong =>
      _currentLoadingIndex >= 0 && _currentLoadingIndex < _queueList.length
      ? _queueList[_currentLoadingIndex]
      : null;

  void _updatePlaybackState({bool force = false}) {
    if (_isUpdatingState) {
      _pendingPlaybackStateUpdate = true;
      _pendingForcedPlaybackStateUpdate |= force;
      return;
    }

    _isUpdatingState = true;

    try {
      final now = DateTime.now();
      final cast = CastManager.activeSession;
      // A queue song is loading while the player still holds the one
      // before it, paused where it stopped (or completed at its end,
      // when the same entry is loading again): that pause must not
      // overwrite the loading state already published for the new
      // song, and Play or Pause in the interval must not republish
      // the old song's place under the new title. Until the load
      // lands or fails, what is published is the load's own: its
      // play/pause intention and the spot it will start from. A
      // receiver reports its own state instead, and a radio station
      // is not a queue load.
      final loadingQueueSong =
          _currentLoadingIndex >= 0 && cast == null && !_playsRadio;
      final loadingPosition =
          _loadingEntryId != null && _loadingEntryId == _resumeEntryId
          ? _resumePosition ?? Duration.zero
          : Duration.zero;
      // Whole-song time, matching the duration the media item publishes:
      // a clip position against it put the notification half a cut
      // behind the song.
      final currentPosition = loadingQueueSong
          ? loadingPosition
          : systemPosition;
      final playerProcessingState = audioPlayer.processingState;
      // A song that failed to load is stopped in the player and waits for
      // Play to try it again. Publishing that as idle closes the media
      // session and leaves the notification frozen on whatever it last
      // showed (playing, at the end of the song before it) while the app
      // shows the failed song paused at its start: it is paused, ready
      // for Play, at the spot Play will start from. While its load is
      // still ending, the loading state above stands; the terminal
      // state is published as soon as the load clears.
      final failedWaitingForPlay =
          !loadingQueueSong && _reloadOnPlay && cast == null && !_playsRadio;
      final isPlaying =
          cast?.isPlaying ??
          (loadingQueueSong
              ? _queuePlayWhenReady
              : !failedWaitingForPlay &&
                    (audioPlayer.playing || _playsWhenLoaded) &&
                    playerProcessingState != ProcessingState.completed);
      final currentState = playbackState.valueOrNull;
      // Idle closes the media session and the notification, and only a pause
      // and a play bring them back: a song about to be reloaded is loading.
      final reloading =
          isPlaying &&
          playerProcessingState == ProcessingState.idle &&
          !_playsRadio &&
          _playerSourceMatchesCurrentSong();
      final newProcessingState =
          cast?.processingState ??
          (loadingQueueSong && _playsFromDevice(_loadingSong)
              ? AudioProcessingState.ready
              : loadingQueueSong || reloading
              ? AudioProcessingState.loading
              : failedWaitingForPlay &&
                    playerProcessingState == ProcessingState.idle
              ? AudioProcessingState.ready
              : _processingStateMap[playerProcessingState]) ??
          AudioProcessingState.idle;
      final bufferedPosition =
          cast?.position.value ??
          (loadingQueueSong
              ? Duration.zero
              : failedWaitingForPlay
              ? currentPosition
              : _resumePosition ??
                    _wholeSongPosition(audioPlayer.bufferedPosition));
      final speed = cast?.playbackSpeed ?? audioPlayer.speed;

      final shouldEmitProgressTick =
          currentState != null &&
          isPlaying &&
          now.difference(currentState.updateTime) >= _playbackStateHeartbeat;
      final hasBufferedPositionChange =
          currentState == null ||
          (bufferedPosition - currentState.bufferedPosition).abs() >=
              const Duration(seconds: 1);

      final shouldUpdate =
          currentState == null ||
          currentState.playing != isPlaying ||
          currentState.processingState != newProcessingState ||
          currentState.queueIndex != _currentQueueIndex ||
          currentState.speed != speed ||
          shouldEmitProgressTick ||
          hasBufferedPositionChange ||
          (_hasSignificantPositionChange(
            currentPosition,
            currentState.updatePosition,
            currentState.updateTime,
            now,
            currentState.speed,
          ));

      if (force || shouldUpdate) {
        playbackState.add(
          PlaybackState(
            controls: _controls(isPlaying),
            systemActions: const {
              MediaAction.seek,
              MediaAction.seekForward,
              MediaAction.seekBackward,
            },
            androidCompactActionIndices: const [0, 1, 2],
            repeatMode: repeatNotifier.value,
            shuffleMode: _shuffleMode,
            processingState: newProcessingState,
            playing: isPlaying,
            updatePosition: currentPosition,
            bufferedPosition: bufferedPosition,
            speed: speed,
            queueIndex:
                _currentQueueIndex >= 0 &&
                    _currentQueueIndex < _queueList.length
                ? _currentQueueIndex
                : null,
            updateTime: now,
          ),
        );
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error updating playback state',
        error: e,
        stackTrace: stackTrace,
      );
    } finally {
      _isUpdatingState = false;
      if (_pendingPlaybackStateUpdate) {
        final forcePendingUpdate = _pendingForcedPlaybackStateUpdate;
        _pendingPlaybackStateUpdate = false;
        _pendingForcedPlaybackStateUpdate = false;
        _updatePlaybackState(force: forcePendingUpdate);
      }
    }
  }

  /// Publishes receiver state through the same streams as local playback.
  void notifyCastPlaybackChanged({bool positionOnly = false}) {
    _resumeSeeks.add(null);
    _updatePlaybackState(force: !positionOnly);
    if (!positionOnly) {
      _syncEffectiveVolume();
      final cast = CastManager.activeSession;
      if (cast != null && cast.isZenifyConnect) {
        syncCastListeningStats(playing: cast.isPlaying);
      } else if (_castStatsPlaying || _lastMirroredHistoryEntryId != null) {
        syncCastListeningStats(playing: false, ended: true);
      }
    }
  }

  /// Publishes receiver volume changes to the desktop bar and Android system
  /// volume controls.
  void notifyCastVolumeChanged() => _syncEffectiveVolume();

  /// The ended song's advance is done, landed or replaced: the next
  /// song's end is a new one, not a duplicate of this one.
  void _retireCompletionAdvance() {
    _completionEventPending = false;
    _completionHandlerLoadStarted = false;
    _completionEndedEntryId = null;
  }

  @visibleForTesting
  void handleProcessingStateChangeForTesting(ProcessingState state) =>
      _handleProcessingStateChange(state);

  @visibleForTesting
  bool get completionAdvancePendingForTesting => _completionEventPending;

  @visibleForTesting
  int get completionAdvanceGenerationForTesting => _completionEventGeneration;

  void _armReplayCompletionSuppression() {
    _replayReplacedCompletion = true;
    final generation = ++_replaySuppressionGeneration;
    Future.delayed(Duration.zero, () {
      if (generation == _replaySuppressionGeneration) {
        _replayReplacedCompletion = false;
      }
    });
  }

  void _clearReplayCompletionSuppression() {
    _replayReplacedCompletion = false;
    _replaySuppressionGeneration++;
  }

  void _handleProcessingStateChange(ProcessingState state) {
    try {
      if (state == ProcessingState.completed) {
        if (_replayReplacedCompletion) {
          _clearReplayCompletionSuppression();
          return;
        }
        if (CastManager.hasActiveSession) return;
        // A load already in flight is a choice that replaced this end.
        if (_currentLoadingIndex >= 0) return;
        if (sleepTimerEndOfSong) {
          sleepTimerExpired = true;
          sleepTimerEndOfSong = false;
          stop();
          sleepTimerNotifier.value = null;
          return;
        }

        listeningStatsService.finishListeningSession(
          countCurrentTick: true,
          wasPlaying: true,
        );

        if (!sleepTimerExpired && !_completionEventPending) {
          _completionEventPending = true;
          _completionHandlerLoadStarted = false;
          final sourceTag = audioPlayer.sequenceState.currentSource?.tag;
          String? sourceEntryId;
          if (sourceTag is MediaItem) {
            sourceEntryId = sourceTag.extras?['queueEntryId']?.toString();
          }
          _completionEndedEntryId =
              sourceEntryId ??
              (currentSong == null
                  ? null
                  : _queueEntryIds.ensureId(currentSong!));
          final generation = ++_completionEventGeneration;

          Future.microtask(() async {
            try {
              if (!sleepTimerExpired &&
                  generation == _completionEventGeneration &&
                  _completionEventPending) {
                if (_receivingConnectQueue) {
                  zenifyConnectCompletedTracks++;
                  if (zenifyConnectSleepAtTrackEnd) {
                    zenifyConnectSleepAtTrackEnd = false;
                    await pause();
                    return;
                  }
                }
                await _handleSongCompletion();
              }
            } finally {
              // Only this end's handler clears its flags: a manual
              // choice may have replaced it, and a later song may
              // have ended while its load was still out.
              if (generation == _completionEventGeneration) {
                _retireCompletionAdvance();
              }
            }
          });
        }
      } else if (state == ProcessingState.ready) {
        _clearReplayCompletionSuppression();
        _retireCompletionAdvance();

        // Clear the expired flag so future song completions are not
        // blocked after a sleep timer fired in a previous session.
        // Do NOT touch sleepTimerEndOfSong here — 'ready' fires not
        // only for new songs but also on buffering recovery within the
        // same song, which would cancel an active "end of song" timer.
        sleepTimerExpired = false;
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error handling processing state change',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  bool _canRetryPlayback(int index) =>
      (index >= 0 && index + 1 < _queueList.length) ||
      (_playbackRepeatMode == AudioServiceRepeatMode.all &&
          _queueList.isNotEmpty) ||
      _continuesQueue;

  /// Playing, but the source is dead: it hung in buffering or failed.
  /// Reload the entry with a fresh stream URL, keeping the spot; dying again
  /// there goes through the playback-error path. A song played outside the
  /// queue has no entry to reload.
  void _handleBufferingStall() {
    if (_playsRadio ||
        CastManager.hasActiveSession ||
        _currentLoadingIndex >= 0 ||
        !_playerSourceMatchesCurrentSong() ||
        !audioPlayer.playing ||
        (audioPlayer.processingState != ProcessingState.buffering &&
            audioPlayer.processingState != ProcessingState.idle))
      return;
    final song = _queueList[_currentQueueIndex];
    final entryId = _queueEntryIds.ensureId(song);
    final reported = audioPlayer.position;
    final position = _wholeSongPosition(
      audioPlayer.processingState == ProcessingState.idle &&
              _livePosition > reported
          ? _livePosition
          : reported,
    );
    // Whatever comes next, Play goes back to the spot.
    _resumeEntryId = entryId;
    _resumePosition = position;
    final last = _stallReload;
    if (last != null &&
        last.entryId == entryId &&
        DateTime.now().difference(last.at) < const Duration(minutes: 1) &&
        (position - last.position).abs() < const Duration(seconds: 5)) {
      _stallReload = null;
      logger.log('Song stalled again at the same spot: ${song['ytid']}');
      _lastError = 'Song stalled';
      _handlePlaybackError(failedIndex: _currentQueueIndex);
      _abandonFailedLoad();
      return;
    }
    _stallReload = (entryId: entryId, position: position, at: DateTime.now());
    logger.log('Song stalled, reloading: ${song['ytid']}');
    final transition = _songTransitionCounter;
    unawaited(() async {
      final songId = song['ytid']?.toString();
      if (songId != null && songId.isNotEmpty && !isLocalSongId(songId))
        await invalidateSongStreamCache(songId);
      // Paused or skipped meanwhile: Play loads it again from its spot.
      if (transition != _songTransitionCounter || !audioPlayer.playing) return;
      await _playFromQueue(
        _currentQueueIndex,
        stayOnFailure: true,
        recoveringStalledEntry: true,
        automaticAdvance: true,
      );
    }());
  }

  /// [failedIndex] is the queue entry that failed to load, when the caller
  /// already moved the index back to the song that was playing: the retry
  /// then goes on from the failed entry instead of loading it again.
  void _handlePlaybackError({int? failedIndex}) {
    if (_playsRadio) {
      // A station has no queue to carry on in: the user picks another one,
      // and the songs that played before it must not start by themselves.
      logger.log('Radio station failed to play', error: _lastError);
      _lastError = null;
      return;
    }
    final cast = CastManager.activeSession;
    if (cast != null && !cast.isZenifyConnect) {
      // The receiver is the one playing; the local load is only a shadow
      // of it. Its failure must not skip a song the TV is playing fine,
      // nor count towards stopping. If the receiver fails too, the cast
      // session is released and local playback takes over from there.
      logger.log('Local load failed while casting', error: _lastError);
      _lastError = null;
      // Play after the session lets go must reload this entry at the
      // receiver's position: point the saved spot at it, or the release
      // seeks a player that never loaded the song and Play starts over.
      final index = failedIndex ?? _currentQueueIndex;
      if (index >= 0 && index < _queueList.length) {
        final entryId = _queueEntryIds.ensureId(_queueList[index]);
        if (_resumeEntryId != entryId) {
          _resumeEntryId = entryId;
          // During a track switch the receiver's position is still the
          // previous song's; the new one starts from the beginning there.
          _resumePosition = cast.isPositionFor(entryId)
              ? cast.position.value
              : Duration.zero;
        }
      }
      return;
    }
    _consecutiveErrors++;
    logger.log(
      'Playback error occurred. Consecutive errors: $_consecutiveErrors',
      error: _lastError,
    );

    if (_consecutiveErrors >= _maxConsecutiveErrors) {
      logger.log('Max consecutive errors reached. Stopping playback.');
      unawaited(_stop());
      return;
    }

    if (_canRetryPlayback(failedIndex ?? _currentQueueIndex)) {
      final transition = _songTransitionCounter;
      final retryIndex = failedIndex ?? _currentQueueIndex;
      // The queue may be shuffled, restored or cleared in the delay: the
      // advance follows the entries, not the places they were in.
      final entry = retryIndex >= 0 && retryIndex < _queueList.length
          ? _queueEntryIds.ensureId(_queueList[retryIndex])
          : null;
      final currentEntry = currentSong == null
          ? null
          : _queueEntryIds.ensureId(currentSong!);
      // Another entry now, or one when this load started: the queue may
      // have been cleared down to the failed song while it loaded, and
      // that is not a song that was alone from the start.
      final loadShape = _loadingQueueShape;
      final hadAnotherEntry =
          _queueList.length > 1 ||
          (loadShape != null &&
              loadShape.transitionId == _currentLoadingTransitionId &&
              loadShape.entryId == entry &&
              loadShape.hadAnotherEntry);
      _errorAdvancePending = true;
      Future.delayed(_errorRetryDelay, () {
        // A newer transition owns the pending flag now: a manual skip or
        // an explicit play already replaced this advance.
        if (_songTransitionCounter != transition) return;
        _errorAdvancePending = false;
        final index = _queueIndexOfEntry(entry);
        // Cleared down to the failed song alone, there is nowhere to
        // advance to: repeat all would only replay the song that failed.
        // A queue that was already that song alone keeps its retry.
        if (!_playsRadio &&
            index != -1 &&
            (!hadAnotherEntry || _queueList.length > 1) &&
            _queueIndexOfEntry(currentEntry) == _currentQueueIndex &&
            _canRetryPlayback(index)) {
          // Read the choice at landing time, not at failure time: a pause
          // during the load or in this delay (on the receiver too) lands
          // on the next song paused instead of starting it.
          final cast = CastManager.activeSession;
          _skipToNextFrom(
            index,
            playWhenReady: _queuePlayWhenReady && !(cast?.isPaused ?? false),
            automaticAdvance: true,
          );
        }
      });
    } else {
      _lastError = null;
    }
  }

  Future<void> _handleSongCompletion() async {
    // A station whose stream ends is not a song of the queue: nothing follows.
    if (_playsRadio) return;
    try {
      if (_hasCurrentQueueIndex && _playerSourceMatchesCurrentSong()) {
        _addToHistory(_queueList[_currentQueueIndex]);
      }

      // Determine what to play next based on queue position and repeat mode
      // A pause that landed before this advance was processed still wins.
      if (_playbackRepeatMode == AudioServiceRepeatMode.one) {
        await _repeatCurrentSong(
          playWhenReady: _queuePlayWhenReady,
          completionAdvance: true,
        );
      } else {
        // For all other cases (next song, repeat all, auto-play), skipToNext handles it.
        // It starts its transition before it first waits: that one is the
        // song's own advance, and fades in.
        _advancingByItself = true;
        final next = skipToNext(playWhenReady: _queuePlayWhenReady);
        _advancingByItself = false;
        await next;
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error handling song completion',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  /// Queues one similar song when the current song is the last of the queue.
  Future<void> _backgroundAddSongsToQueue() async {
    // Repeat modes keep the queue cycling, so extending it would corrupt it.
    if (!_continuesQueue ||
        offlineMode.value ||
        hasNext ||
        _playbackRepeatMode != AudioServiceRepeatMode.none) {
      return;
    }

    final transition = _songTransitionCounter;
    final base = mediaItem.valueOrNull;
    final baseYtid = base?.extras?['ytid']?.toString();
    if (baseYtid == null || baseYtid.isEmpty || isLocalSongId(baseYtid)) {
      return;
    }

    try {
      final knownYtids = <String>{};
      for (final song in _queueList) {
        if (song['ytid'] != null) knownYtids.add(song['ytid'].toString());
      }
      for (final song in _historyList) {
        if (song['ytid'] != null) knownYtids.add(song['ytid'].toString());
      }

      final recommended =
          await pickNextSong(baseYtid, excludedYtIds: knownYtids).timeout(
            const Duration(seconds: 10),
            onTimeout: () {
              logger.log('Background song fetch timed out');
              return null;
            },
          );

      // The user may have skipped, paused or extended the queue meanwhile.
      final isStillRelevant =
          transition == _songTransitionCounter &&
          mediaItem.valueOrNull?.id == base?.id &&
          !_playsRadio &&
          (audioPlayer.playing || CastManager.hasActiveSession) &&
          _continuesQueue &&
          !offlineMode.value &&
          _playbackRepeatMode == AudioServiceRepeatMode.none &&
          !hasNext;
      if (recommended == null || !isStillRelevant) return;

      await _insertRecommendedSong(recommended);
    } catch (e, stackTrace) {
      logger.log(
        'Error in background song addition',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  void _addToHistory(Map song) {
    try {
      final historySong = cloneMap(song);
      _historyList.insert(0, historySong);

      // Clear manually added/auto-picked flags since song has been played
      song['isManuallyAdded'] = false;
      song['isAutoPicked'] = false;

      if (_historyList.length > _maxHistorySize) {
        _historyList.removeRange(_maxHistorySize, _historyList.length);
      }
    } catch (e, stackTrace) {
      logger.log('Error adding to history', error: e, stackTrace: stackTrace);
    }
  }

  Future<void> addToQueue(Map song, {bool playNext = false}) async {
    try {
      if (song['ytid'] == null || song['ytid'].toString().isEmpty) {
        logger.log('Invalid song data for queue');
        return;
      }

      final insertIndex = playNext
          ? (_currentQueueIndex + 1).clamp(0, _queueList.length)
          : _queueList.length;

      final isFirstSong = _insertSongToQueueInternal(
        song,
        insertIndex,
        flagName: 'isManuallyAdded',
      );

      if (isFirstSong) {
        // Starting playback is a manual choice: it supersedes a pending
        // shared song instead of being replaced by it.
        beginPlaybackRequest();
        await _playFromQueue(0);
      }
    } catch (e, stackTrace) {
      logger.log('Error adding to queue', error: e, stackTrace: stackTrace);
    }
  }

  Future<void> _insertRecommendedSong(Map song) async {
    try {
      if (song['ytid'] == null || song['ytid'].toString().isEmpty) {
        logger.log('Invalid recommended song data for queue');
        return;
      }

      final insertIndex = _queueList.length;

      // Check BEFORE insertion: is the current song the last in queue?
      final isCurrentSongAtEnd =
          _queueList.isNotEmpty && _currentQueueIndex == _queueList.length - 1;

      final isFirstSong = _insertSongToQueueInternal(
        song,
        insertIndex,
        flagName: 'isAutoPicked',
      );

      final trackEnded = CastManager.hasActiveSession
          ? CastManager.activeTrackEnded
          : audioPlayer.processingState == ProcessingState.completed;
      final shouldPlayInsertedSong =
          _continuesQueue &&
          !sleepTimerExpired &&
          _currentLoadingIndex == -1 &&
          trackEnded &&
          isCurrentSongAtEnd;

      if (shouldPlayInsertedSong) {
        await _playFromQueue(
          insertIndex,
          playWhenReady:
              !CastManager.hasActiveSession ||
              CastManager.activeSession?.isZenifyConnect == true,
          automaticAdvance: true,
        );
      } else if (isFirstSong) {
        await _playFromQueue(
          0,
          playWhenReady: !CastManager.hasActiveSession,
          automaticAdvance: true,
        );
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error inserting recommended song',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  bool _insertSongToQueueInternal(
    Map song,
    int insertIndex, {
    required String flagName,
  }) {
    final queueSong = _queueEntryIds.createSong(song);
    queueSong[flagName] = true;
    _queueList.insert(insertIndex, queueSong);

    final isFirstSong = _currentQueueIndex < 0;
    if (isFirstSong) {
      _currentQueueIndex = 0;
    }

    _updateQueueMediaItems();
    _cleanupOldPreloadedSongs();

    return !audioPlayer.playing && _queueList.length == 1;
  }

  void _cleanupOldPreloadedSongs() {
    Future.microtask(() async {
      try {
        final queueYtIds = _queueList
            .map((song) => song['ytid']?.toString())
            .where((ytid) => ytid != null)
            .toSet();

        _preloadedYtIds.removeWhere((ytid) => !queueYtIds.contains(ytid));
        _preloadingYtIds.removeWhere((ytid) => !queueYtIds.contains(ytid));
      } catch (e, stackTrace) {
        logger.log(
          'Error cleaning up preloaded songs',
          error: e,
          stackTrace: stackTrace,
        );
      }
    });
  }

  /// Reserves the user's next playback choice before a radio or Mood reads
  /// from the network. Automatic queue advances leave this token alone.
  int beginPlaybackRequest() => ++_playbackRequest;

  bool isCurrentPlaybackRequest(int request) => request == _playbackRequest;

  /// Ends a reservation whose lookup failed, if it is still the current
  /// choice: a newer choice owns the player and is left alone. The song
  /// the reservation was holding is released under the latest play or
  /// pause choice: still loading, it lands playing; already landed, it
  /// starts now. A song still playing, an advance that has not landed
  /// yet and a failed song waiting for its own advance need nothing:
  /// adopting the token is enough for what follows to play.
  Future<void> cancelPlaybackRequest(int request) async {
    if (!isCurrentPlaybackRequest(request)) return;
    final held = _loadingPlaybackRequest != _playbackRequest;
    _loadingPlaybackRequest = _playbackRequest;
    if (!held || !_queuePlayWhenReady) return;
    if (_currentLoadingIndex >= 0 || _errorAdvancePending || _reloadOnPlay) {
      return;
    }
    if (CastManager.activeSession case final cast?) {
      if (!cast.isPaused) await play();
      return;
    }
    if (audioPlayer.playing) return;
    // A completed song whose advance has not run yet is not held: the
    // advance reads the adopted token and lands playing. Repeat one
    // already ran its advance and sits paused at the start instead.
    if (audioPlayer.processingState == ProcessingState.completed &&
        _playbackRepeatMode != AudioServiceRepeatMode.one) {
      return;
    }
    // The player must hold the song on screen: after a failed load it
    // still holds the one before it, which must not start again.
    final sourceTag = audioPlayer.sequenceState.currentSource?.tag;
    if (sourceTag is! MediaItem ||
        sourceTag.extras?['ytid']?.toString() !=
            mediaItem.valueOrNull?.extras?['ytid']?.toString()) {
      return;
    }
    await play();
  }

  /// Opens the receiver's candidate while leaving the old queue intact.
  /// Commit only after the source has loaded and the remote session still owns
  /// the request. Using an initial position avoids an audible start at zero.
  Future<bool> loadZenifyConnectQueue(
    List<Map<String, dynamic>> tracks, {
    required int index,
    required Duration position,
    required bool playing,
    required bool Function() stillValid,
  }) => _loadZenifyConnectEntry(
    tracks.map(_queueEntryIds.createSong).toList(),
    index: index,
    position: position,
    playing: playing,
    stillValid: stillValid,
    replaceQueue: true,
  );

  /// Refreshes a handed-off queue without reopening the current audio source.
  bool syncZenifyConnectQueue(
    List<Map<String, dynamic>> tracks, {
    required int index,
    required int previousIndex,
  }) {
    if (!_hasCurrentQueueIndex ||
        _currentQueueIndex != previousIndex ||
        _currentLoadingIndex >= 0 ||
        _completionEventPending) {
      return false;
    }
    final current = _queueList[previousIndex];
    if (current['ytid'] != tracks[index]['ytid']) return false;
    final updated = <Map>[
      for (final track in tracks) _queueEntryIds.createSong(track),
    ];
    updated[index] = current;
    _queueList
      ..clear()
      ..addAll(updated);
    _currentQueueIndex = index;
    _resetPreloadingState();
    _updateQueueMediaItems();
    _updatePlaybackState(force: true);
    return true;
  }

  /// Applies receiver-side Next/Previous under the same authorization as
  /// the initial handoff, without recreating the queue's entry identities.
  Future<bool> stepZenifyConnectQueue(
    int step, {
    required bool Function() stillValid,
  }) async {
    if (!_hasCurrentQueueIndex || !stillValid()) return false;
    var next = _currentQueueIndex + step;
    if (next < 0 || next >= _queueList.length) {
      if (_playbackRepeatMode != AudioServiceRepeatMode.all) return true;
      next %= _queueList.length;
    }
    return _loadZenifyConnectEntry(
      List.of(_queueList),
      index: next,
      position: Duration.zero,
      playing: true,
      stillValid: stillValid,
      replaceQueue: false,
    );
  }

  Future<bool> _loadZenifyConnectEntry(
    List<Map> tracks, {
    required int index,
    required Duration position,
    required bool playing,
    required bool Function() stillValid,
    required bool replaceQueue,
  }) async {
    if (index < 0 ||
        index >= tracks.length ||
        offlineMode.value ||
        CastManager.hasOutgoingConnection ||
        !stillValid()) {
      return false;
    }
    final request = beginPlaybackRequest();
    final transition = _startDirectTransition();
    _queuePlayWhenReady = playing;
    bool ownsTransition() => !_isStaleTransition(transition);
    bool ownsRequest() => isCurrentPlaybackRequest(request) && ownsTransition();
    bool canLoad() =>
        ownsRequest() &&
        !offlineMode.value &&
        !CastManager.hasOutgoingConnection &&
        (replaceQueue ||
            (index < _queueList.length &&
                identical(_queueList[index], tracks[index]))) &&
        stillValid();

    final entry = cloneMap(tracks[index]);
    AudioSource? previousSource;
    var previousPosition = Duration.zero;
    int? previousIndex;
    var wasPlaying = false;
    Completer<void>? stagedSource;
    var committed = false;
    try {
      final playback = await _resolvePlaybackSource(entry);
      if (playback == null || !canLoad()) return false;
      final source = await buildAudioSource(
        entry,
        playback.songUrl,
        playback.isOffline,
        headers: playback.headers,
      );
      if (source == null || !canLoad()) return false;

      previousSource = audioPlayer.audioSource;
      previousPosition = audioPlayer.position;
      previousIndex = audioPlayer.currentIndex;
      wasPlaying = audioPlayer.playing;
      stagedSource = _stagedConnectSource = Completer<void>();
      if (wasPlaying) {
        listeningStatsService.recordListeningSessionProgress(wasPlaying: true);
        await audioPlayer.pause();
        if (!canLoad()) return false;
      }
      // The controller sends whole-song time; SponsorBlock may have
      // cut this song into clips here, so the load lands in the clip
      // that holds that time, at the position inside it.
      final start = _seekInSequence(source.sequence, position);
      final loadedDuration = await audioPlayer
          .setAudioSource(
            source,
            initialIndex: start.index,
            initialPosition: start.position,
          )
          .timeout(_songTransitionTimeout);
      if (!canLoad()) return false;

      if (replaceQueue) {
        _queueList
          ..clear()
          ..addAll(tracks);
        _originalQueueList.clear();
        _originalQueueEntriesById.clear();
        _queueKeepsGoing = false;
        _resetPreloadingState();
      }
      _queueList[index] = entry;
      _currentQueueIndex = index;
      _resumeEntryId = null;
      _resumePosition = null;
      _lastError = null;
      _consecutiveErrors = 0;
      // A clipped source reports its clip's length, not the song's:
      // keep the whole-song length the controller sent, and let a
      // clip that runs to the end prove it when none was sent.
      final startClip = source.sequence.elementAtOrNull(start.index ?? 0);
      final reported = startClip is ClippingAudioSource
          ? (startClip.end ??
                (loadedDuration == null
                    ? null
                    : (startClip.start ?? Duration.zero) + loadedDuration))
          : loadedDuration;
      final wholeDuration = preferStableMediaDuration(
        readMediaDuration(entry['duration']),
        reported,
        preserveLongerKnown: startClip is ClippingAudioSource,
      );
      if (wholeDuration != null) entry['duration'] = wholeDuration.inSeconds;
      _updateQueueMediaItems();
      committed = true;
      listeningStatsService
        ..finishListeningSession()
        ..startListeningSession(
          entry,
          duration: wholeDuration,
          isPlaying: false,
        );
      if (playing) {
        unawaited(updateRecentlyPlayed(entry['ytid'], songFallback: entry));
      }
      if (playing &&
          ownsRequest() &&
          !offlineMode.value &&
          !CastManager.hasOutgoingConnection &&
          stillValid()) {
        unawaited(_startConnectPlayback());
      }
      _updatePlaybackState(force: true);
      return true;
    } catch (error, stackTrace) {
      if (ownsRequest()) {
        logger.log(
          'Could not load a Zenify Connect track',
          error: error,
          stackTrace: stackTrace,
        );
      }
      return false;
    } finally {
      if (!committed && stagedSource != null && ownsTransition()) {
        try {
          if (!identical(previousSource, audioPlayer.audioSource)) {
            if (previousSource == null) {
              await audioPlayer.clearAudioSources();
            } else {
              await audioPlayer
                  .setAudioSource(
                    previousSource,
                    initialIndex: previousIndex,
                    initialPosition: previousPosition,
                  )
                  .timeout(_songTransitionTimeout);
            }
          }
          if (wasPlaying &&
              ownsRequest() &&
              !offlineMode.value &&
              previousSource != null) {
            unawaited(_startConnectPlayback());
          }
        } catch (error, stackTrace) {
          logger.log(
            'Could not restore playback after Zenify Connect',
            error: error,
            stackTrace: stackTrace,
          );
        }
      }
      if (identical(_stagedConnectSource, stagedSource)) {
        _stagedConnectSource = null;
      }
      stagedSource?.complete();
    }
  }

  Future<void> _startConnectPlayback() async {
    try {
      await audioPlayer.play();
    } catch (error, stackTrace) {
      logger.log(
        'Could not start Zenify Connect playback',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<bool> playRequestedPlaylist(int request, Map playlist) async {
    final songs = playlist['list'];
    if (songs is! List || songs.isEmpty || !isCurrentPlaybackRequest(request)) {
      return false;
    }
    await _addPlaylistToQueue(
      List<Map>.from(songs),
      playbackRequest: request,
      replace: true,
      startIndex: 0,
      shuffle: false,
      keepGoing: true,
    );
    return isCurrentPlaybackRequest(request);
  }

  Future<void> addPlaylistToQueue(
    List<Map> songs, {
    bool replace = false,
    int? startIndex,
    bool? shuffle,
    bool keepGoing = false,
  }) => _addPlaylistToQueue(
    songs,
    playbackRequest: replace || startIndex != null
        ? beginPlaybackRequest()
        : null,
    replace: replace,
    startIndex: startIndex,
    shuffle: shuffle,
    keepGoing: keepGoing,
  );

  Future<void> _addPlaylistToQueue(
    List<Map> songs, {
    required int? playbackRequest,
    required bool replace,
    int? startIndex,
    bool? shuffle,
    required bool keepGoing,
  }) async {
    try {
      final shuffleAfterReplace = shuffle ?? shuffleNotifier.value;
      if (playbackRequest != null && !isCurrentPlaybackRequest(playbackRequest))
        return;

      final manuallyAddedSongs = replace ? _getUnplayedManualSongs() : <Map>[];
      if (replace) {
        _queueKeepsGoing = keepGoing;
        _queueList.clear();
        _originalQueueList.clear();
        _originalQueueEntriesById.clear();
        _currentQueueIndex = 0;
        _currentLoadingIndex = -1;
        _currentLoadingTransitionId = -1;
        _resetPreloadingState();
        if (shuffleNotifier.value != shuffleAfterReplace) {
          shuffleNotifier.value = shuffleAfterReplace;
          unawaited(
            Hive.box('settings').put('shuffleEnabled', shuffleAfterReplace),
          );
        }
      }

      int? targetQueueIndex;
      Map? startSong;
      final newSongs = <Map>[];
      final appendedStartQueueIndex = !replace && startIndex != null
          ? appendedQueueIndexForSourceIndex(
              songs,
              startIndex,
              _queueList.length,
            )
          : null;

      for (var i = 0; i < songs.length; i++) {
        final song = songs[i];
        if (song['ytid'] != null && song['ytid'].toString().isNotEmpty) {
          final queueSong = _queueEntryIds.createSong(song);
          if (replace) {
            newSongs.add(queueSong);
            if (startIndex == i) startSong = queueSong;
          } else {
            _queueList.add(queueSong);
          }
        }
      }

      if (replace) {
        if (shuffleAfterReplace && newSongs.isNotEmpty) {
          _originalQueueList.addAll(cloneMaps(newSongs));
          _rebuildOriginalQueueEntryIndex();
          newSongs
            ..remove(startSong)
            ..shuffle();
          _queueList
            ..addAll(startSong != null ? [startSong] : <Map>[])
            ..addAll(newSongs);
          targetQueueIndex = 0;
        } else {
          _queueList.addAll(newSongs);
          if (startSong != null) {
            targetQueueIndex = _queueList.indexOf(startSong);
          }
        }
      }

      if (replace && manuallyAddedSongs.isNotEmpty) {
        // Always insert after the starting song index
        final insertIndex = (targetQueueIndex ?? 0) + 1;
        final safeInsertIndex = insertIndex > _queueList.length
            ? _queueList.length
            : insertIndex;
        _queueList.insertAll(safeInsertIndex, manuallyAddedSongs);
      }

      _hydrateQueueEntryIds();
      _updateQueueMediaItems();

      if (targetQueueIndex != null) {
        await _playFromQueue(targetQueueIndex);
      } else if (appendedStartQueueIndex != null) {
        await _playFromQueue(appendedStartQueueIndex);
      } else if (replace && _queueList.isNotEmpty) {
        await _playFromQueue(0);
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error adding playlist to queue',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  /// Removes the entry the user swiped, wherever it is by now: the queue may
  /// have changed since the list on screen was drawn.
  Future<void> removeFromQueueById(String queueEntryId) async {
    final index = _queueList.indexWhere(
      (song) => _queueEntryIds.ensureId(song) == queueEntryId,
    );
    if (index != -1) await removeFromQueue(index);
  }

  Future<void> removeFromQueue(int index) async {
    try {
      if (index < 0 || index >= _queueList.length) return;

      final removedSong = _queueList[index];
      final removedQueueEntryId = _queueEntryIds.ensureId(removedSong);
      _queueList.removeAt(index);

      if (shuffleNotifier.value && _originalQueueList.isNotEmpty) {
        _originalQueueList.removeWhere(
          (s) => _queueEntryIds.ensureId(s) == removedQueueEntryId,
        );
        _rebuildOriginalQueueEntryIndex();
      }

      // Read before the loading index is cleared: it is what tells a song that
      // is loading to play from a paused one.
      final keepPlaying = shouldContinuePlayback;
      if (index == _currentLoadingIndex) {
        _currentLoadingIndex = -1;
        _currentLoadingTransitionId = -1;
      } else if (index < _currentLoadingIndex) {
        _currentLoadingIndex--;
      }

      if (index < _currentQueueIndex) {
        _currentQueueIndex--;
      } else if (index == _currentQueueIndex) {
        if (_queueList.isEmpty) {
          await stop();
        } else {
          if (_currentQueueIndex >= _queueList.length) {
            _currentQueueIndex = _queueList.length - 1;
          }
          // Removing the current song starts another: a manual choice.
          beginPlaybackRequest();
          await _playFromQueue(_currentQueueIndex, playWhenReady: keepPlaying);
        }
      }

      _hydrateQueueEntryIds();
      _updateQueueMediaItems();
    } catch (e, stackTrace) {
      logger.log('Error removing from queue', error: e, stackTrace: stackTrace);
    }
  }

  int _queueIndexOfEntry(String? entryId) => entryId == null
      ? -1
      : _queueList.indexWhere(
          (song) => _queueEntryIds.ensureId(song) == entryId,
        );

  String? get _loadingEntryId =>
      _currentLoadingIndex >= 0 && _currentLoadingIndex < _queueList.length
      ? _queueEntryIds.ensureId(_queueList[_currentLoadingIndex])
      : null;

  /// Points the loading index at the entry it was loading after the queue
  /// was rebuilt around it: the entry may have moved, and the song that
  /// took its old place is not the one loading. An entry that left the
  /// queue takes its load with it, as removing it does.
  void _followLoadingEntry(String? entryId) {
    if (entryId == null) return;
    final index = _queueIndexOfEntry(entryId);
    if (index == -1) {
      _currentLoadingIndex = -1;
      _currentLoadingTransitionId = -1;
    } else {
      _currentLoadingIndex = index;
    }
  }

  /// Where a failed entry is now, for the advance that follows it.
  int _failedIndexOf(String entryId) {
    final index = _queueIndexOfEntry(entryId);
    return index == -1 ? _currentQueueIndex : index;
  }

  void _moveQueueEntry(int oldIndex, int newIndex) {
    final song = _queueList.removeAt(oldIndex);
    _queueList.insert(newIndex, song);
    _currentQueueIndex = indexAfterQueueReorder(
      _currentQueueIndex,
      oldIndex,
      newIndex,
    );
    _currentLoadingIndex = indexAfterQueueReorder(
      _currentLoadingIndex,
      oldIndex,
      newIndex,
    );
    _updateQueueMediaItems();
  }

  Future<void> reorderQueue(int oldIndex, int newIndex) async {
    try {
      _queueEntryIds.ensureIds(_queueList);

      if (oldIndex < 0 ||
          oldIndex >= _queueList.length ||
          newIndex < 0 ||
          newIndex > _queueList.length - 1) {
        return;
      }

      _moveQueueEntry(oldIndex, newIndex);
    } catch (e, stackTrace) {
      logger.log('Error reordering queue', error: e, stackTrace: stackTrace);
    }
  }

  Future<void> reorderQueueById(String queueEntryId, int targetIndex) async {
    try {
      _queueEntryIds.ensureIds(_queueList);

      final oldIndex = _queueList.indexWhere(
        (s) => _queueEntryIds.ensureId(s) == queueEntryId,
      );
      if (oldIndex == -1) return;

      final newIndex = targetIndex.clamp(0, _queueList.length - 1);
      _moveQueueEntry(oldIndex, newIndex);
    } catch (e, stackTrace) {
      logger.log(
        'Error reordering queue by id',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  void clearQueue() {
    try {
      final currentSong = _hasCurrentQueueIndex
          ? cloneMap(_queueList[_currentQueueIndex])
          : null;
      final loadingEntryId = _loadingEntryId;

      _queueList.clear();
      _originalQueueList.clear();
      _originalQueueEntriesById.clear();

      if (currentSong != null) {
        _queueList.add(currentSong);
        _originalQueueList.add(cloneMap(currentSong));
        _rebuildOriginalQueueEntryIndex();
      }

      _currentQueueIndex = currentSong != null ? 0 : -1;
      // The kept song keeps its load: clearing around it must not leave
      // the player with the song before it, paused, for Play to resume.
      // Any other load was for a song that just left, or for one outside
      // the queue, and is given up as before.
      if (loadingEntryId != null) {
        _followLoadingEntry(loadingEntryId);
      } else {
        _currentLoadingIndex = -1;
        _currentLoadingTransitionId = -1;
      }
      _resetPreloadingState();
      _hydrateQueueEntryIds();
      _updateQueueMediaItems();
      _updatePlaybackState();
    } catch (e, stackTrace) {
      logger.log('Error clearing queue', error: e, stackTrace: stackTrace);
    }
  }

  void _updateQueueMediaItems() {
    try {
      _queueEntryIds.ensureIds(_queueList);

      final mediaItems = _buildQueueMediaItems();
      // A rebuild that shows the same queue is not published again: every
      // listener downstream (notification, Android Auto, the UI) would
      // redo its work for nothing.
      if (!mediaItemListsEqual(queue.valueOrNull, mediaItems)) {
        queue.add(mediaItems);
      }

      _queueMapStream.add(List.unmodifiable(_queueList));
      _queueMemory.saveQueue(
        _queueList,
        _originalQueueList,
        _currentQueueIndex,
        keepGoing: _queueKeepsGoing,
      );

      if (_currentQueueIndex >= 0 && _currentQueueIndex < mediaItems.length) {
        final currentMediaItem = mediaItems[_currentQueueIndex];
        if (!mediaItemsEqual(mediaItem.valueOrNull, currentMediaItem)) {
          mediaItem.add(currentMediaItem);
        }
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error updating queue media items',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  void _emitOptimisticLoadingState({
    Map? song,
    int? queueIndex,
    bool includeMediaItem = false,
    String? mediaId,
  }) {
    try {
      if (includeMediaItem && song != null) {
        var immediateMediaItem = mapToMediaItem(song);
        if (mediaId != null) {
          immediateMediaItem = immediateMediaItem.copyWith(id: mediaId);
        }
        Future.microtask(() {
          mediaItem.add(immediateMediaItem);
        });
      }

      // The controls and the position are the load's own: a load that
      // lands paused shows Play, not Pause, and a song loading from its
      // saved spot does not flash the start (or the end of the song
      // before it) in the notification while it loads.
      final entryId = mediaId ?? song?['queueEntryId']?.toString();
      final target =
          song ??
          (queueIndex != null &&
                  queueIndex >= 0 &&
                  queueIndex < _queueList.length
              ? _queueList[queueIndex]
              : _loadingSong);
      playbackState.add(
        PlaybackState(
          controls: _controls(_queuePlayWhenReady),
          systemActions: const {
            MediaAction.seek,
            MediaAction.seekForward,
            MediaAction.seekBackward,
          },
          androidCompactActionIndices: const [0, 1, 2],
          repeatMode: repeatNotifier.value,
          shuffleMode: _shuffleMode,
          // A song known to play from the device is not loading in any
          // sense the listener can act on: ready, at its own start. A
          // receiver loading it remotely is a real load, and shows.
          processingState:
              _playsFromDevice(target) && CastManager.activeSession == null
              ? AudioProcessingState.ready
              : AudioProcessingState.loading,
          playing: _queuePlayWhenReady,
          updatePosition: entryId != null && entryId == _resumeEntryId
              ? _resumePosition ?? Duration.zero
              : Duration.zero,
          speed: audioPlayer.speed,
          queueIndex:
              queueIndex ?? (_hasCurrentQueueIndex ? _currentQueueIndex : null),
          updateTime: DateTime.now(),
        ),
      );
    } catch (e, stackTrace) {
      logger.log(
        'Error emitting optimistic loading state',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  /// [stayOnFailure] stops at a song that fails to load instead of going on
  /// to the next: it was playing until the network went away.
  /// [completionAdvance] marks the ended song's own advance: it may
  /// start one load, and only while nothing has replaced it. Any
  /// other load replaces that advance instead of queueing behind it,
  /// however slow the advance's load is.
  /// [recoveringStalledEntry] is the watchdog reloading the entry that
  /// died at its spot: the same listen, so its stats session carries over
  /// instead of the reload counting as a new play.
  Future<void> _playFromQueue(
    int index, {
    bool playWhenReady = true,
    bool stayOnFailure = false,
    bool completionAdvance = false,
    bool recoveringStalledEntry = false,
    bool automaticAdvance = false,
  }) async {
    if (index < 0 || index >= _queueList.length) {
      logger.log('Invalid queue index: $index');
      return;
    }

    if (completionAdvance) {
      if (!_completionEventPending || _completionHandlerLoadStarted) {
        return;
      }
      _completionHandlerLoadStarted = true;
    }

    // Asking again for the song already loading starts no second load,
    // but it is still a choice: after a pause during the load, tapping
    // that song in the queue lands it playing instead of paused.
    if (_currentLoadingIndex == index) {
      if (!completionAdvance) {
        _retireCompletionAdvance();
        _queuePlayWhenReady = playWhenReady;
        if (CastManager.activeSession case final cast?) {
          unawaited(cast.setPlaying(playWhenReady));
        } else if (playWhenReady && _playerSourceMatchesCurrentSong()) {
          // The source already swapped in: the landing check has passed.
          unawaited(
            audioPlayer.play().catchError((Object e, StackTrace stackTrace) {
              logger.log(
                'Error starting playback',
                error: e,
                stackTrace: stackTrace,
              );
            }),
          );
        }
        _updatePlaybackState();
      }
      return;
    }

    if (!completionAdvance && _completionEventPending) {
      _retireCompletionAdvance();
    }

    // Start new transition
    _reloadOnPlay = false;
    _errorAdvancePending = false;
    _clearReplayCompletionSuppression();
    _songTransitionCounter++;
    final currentTransitionId = _songTransitionCounter;
    _fadeInTransitionId = _advancingByItself ? currentTransitionId : -1;
    _currentLoadingIndex = index;
    _currentLoadingTransitionId = currentTransitionId;
    // An automatic advance is not a new choice: it keeps the token of
    // the load before it, so a choice reserved while the ended song
    // still played holds this advance paused instead of being adopted
    // by it. Manual choices copy the current token as before.
    if (!completionAdvance && !automaticAdvance && !recoveringStalledEntry) {
      _loadingPlaybackRequest = _playbackRequest;
    }
    _queuePlayWhenReady = playWhenReady;
    // The queue may be shuffled, restored or cleared while this loads:
    // where the entry ends up is read back by identity, not remembered
    // as the place it started in.
    final entryId = _queueEntryIds.ensureId(_queueList[index]);
    _loadingQueueShape = (
      transitionId: currentTransitionId,
      entryId: entryId,
      hadAnotherEntry: _queueList.length > 1,
    );

    try {
      final previousQueueIndex = _currentQueueIndex;
      final previousEntryId =
          previousQueueIndex >= 0 && previousQueueIndex < _queueList.length
          ? _queueEntryIds.ensureId(_queueList[previousQueueIndex])
          : null;
      final previousMediaItem = mediaItem.valueOrNull;
      _currentQueueIndex = index;

      final currentSong = _queueList[_currentQueueIndex];
      final currentMediaItem = _getMediaItemForQueue(currentSong);
      final uniqueId = currentMediaItem.id;

      mediaItem.add(currentMediaItem);
      if (_isStaleTransition(currentTransitionId)) return;

      _emitOptimisticLoadingState(
        queueIndex: _currentQueueIndex,
        mediaId: uniqueId,
      );

      final session = CastManager.activeSession;
      final connected = session != null && session.isZenifyConnect;
      final remote =
          connected && ZenifyConnectCastSession.supports(currentMediaItem);
      if (connected && !remote) {
        await session.disconnect();
        if (_isStaleTransition(currentTransitionId)) return;
      }
      final success = remote
          ? await session.castCurrent(
              from: Duration.zero,
              playWhenReady:
                  playWhenReady && _loadingPlaybackRequest == _playbackRequest,
            )
          : await playSong(
              currentSong,
              mediaId: uniqueId,
              transitionId: currentTransitionId,
              playWhenReady: playWhenReady,
              recoveringStalledEntry: recoveringStalledEntry,
            );

      // Only process result if this is still the current transition
      if (currentTransitionId == _currentLoadingTransitionId) {
        if (success) {
          _consecutiveErrors = 0;
          _queueMemory.saveQueue(
            _queueList,
            _originalQueueList,
            _currentQueueIndex,
            keepGoing: _queueKeepsGoing,
          );
          if (remote) {
            syncCastListeningStats(
              playing: session.isPlaying,
              trackChanged: true,
            );
          } else {
            _preloadUpcomingSongs();
            // Trigger background song addition if auto-play is enabled
            if (_continuesQueue) {
              unawaited(_backgroundAddSongsToQueue());
            }
          }
        } else if (remote) {
          // Back to the song that was playing, wherever it is by now; if
          // it left the queue meanwhile, stay on this one.
          final restoredIndex = _queueIndexOfEntry(previousEntryId);
          if (restoredIndex != -1) {
            _currentQueueIndex = restoredIndex;
            if (previousMediaItem != null) {
              mediaItem.add(previousMediaItem);
            }
          }
          _updatePlaybackState();
        } else {
          if (!stayOnFailure) {
            _handlePlaybackError(failedIndex: _failedIndexOf(entryId));
          }
          _abandonFailedLoad();
        }
      }
    } catch (e, stackTrace) {
      logger.log('Error playing from queue', error: e, stackTrace: stackTrace);
      if (currentTransitionId == _currentLoadingTransitionId) {
        if (!stayOnFailure) {
          _handlePlaybackError(failedIndex: _failedIndexOf(entryId));
        }
        _abandonFailedLoad();
      }
    } finally {
      // Only reset if this is still the transition that started it
      if (currentTransitionId == _currentLoadingTransitionId) {
        _currentLoadingIndex = -1;
        _currentLoadingTransitionId = -1;
        _loadingQueueShape = null;
        // A song that failed to load plays nothing: the controls follow.
        _updatePlaybackState();
        _updateSongFade();
      }
    }
  }

  /// The song at the current index failed to load. The player is left with
  /// the song before it, paused, so stop it: the player then shows the failed
  /// song stopped, and Play tries that one again. Without this the screen
  /// went back and forth between songs and Play resumed the earlier one.
  void _abandonFailedLoad() {
    _reloadOnPlay = true;
    // Read by _handlePlaybackError above; left set, the stop below would
    // report the same failure a second time.
    _lastError = null;
    unawaited(
      audioPlayer.stop().catchError((Object error, StackTrace stackTrace) {
        logger.log(
          'Error stopping after a failed load',
          error: error,
          stackTrace: stackTrace,
        );
      }),
    );
    _updatePlaybackState();
    // The bar follows the same spot: stopping the player moves no
    // position stream of its own on every platform.
    _resumeSeeks.add(null);
  }

  void _preloadUpcomingSongs() {
    // Off means off, and offline mode has nothing to preload with; either
    // way no lookup is started.
    if (!preloadNextSongs.value ||
        offlineMode.value ||
        _currentQueueIndex < 0) {
      return;
    }

    final generation = _preloadGeneration;
    Future.microtask(() async {
      if (generation != _preloadGeneration) return;
      try {
        final songsToPreload = <Map>[];

        for (var i = 1; i <= _queueLookahead; i++) {
          final nextIndex = _currentQueueIndex + i;
          if (nextIndex < _queueList.length) {
            final nextSong = _queueList[nextIndex];
            final ytid = nextSong['ytid'];

            if (ytid != null &&
                !isLocalSongId(ytid) &&
                !isSongAlreadyOffline(ytid) &&
                !_preloadedYtIds.contains(ytid) &&
                !_preloadingYtIds.contains(ytid)) {
              songsToPreload.add(nextSong);
            }
          }
        }

        await _preloadSongsSequentially(songsToPreload, generation);
      } catch (e, stackTrace) {
        logger.log(
          'Error in _preloadUpcomingSongs',
          error: e,
          stackTrace: stackTrace,
        );
      }
    });
  }

  Future<void> _preloadSongsSequentially(
    List<Map> songsToPreload,
    int generation,
  ) async {
    for (final song in songsToPreload) {
      while (_activePreloadCount >= _maxConcurrentPreloads) {
        await Future.delayed(const Duration(milliseconds: 100));
        // The queue these songs came from was left behind while this
        // waited for a slot: do not fetch them into the new state.
        if (generation != _preloadGeneration) return;
      }
      if (generation != _preloadGeneration) return;
      // Turned off while this waited for a slot: start nothing more.
      if (!preloadNextSongs.value) return;

      final ytid = song['ytid'];
      if (ytid == null || _preloadingYtIds.contains(ytid)) {
        continue;
      }

      unawaited(_preloadSingleSongControlled(song, generation));
    }
  }

  Future<void> _preloadSingleSongControlled(
    Map nextSong,
    int generation,
  ) async {
    final ytid = nextSong['ytid'];
    // A local file is never looked up as a stream.
    if (ytid == null || isLocalSongId(ytid)) return;

    _preloadingYtIds.add(ytid);
    _activePreloadCount++;
    String? preloadUrl;

    try {
      // Don't attempt to fetch remote streams while offline mode is
      // enabled, or once preloading has been turned off.
      if (offlineMode.value || !preloadNextSongs.value) {
        if (offlineMode.value) {
          logger.log('Offline mode enabled; skipping preload for $ytid');
        }
        preloadUrl = null;
      } else {
        // Stream resolution handles caching, freshness checks, and validation.
        final stream = await fetchSongStream(ytid, nextSong['isLive'] ?? false)
            .timeout(
              const Duration(seconds: 8),
              onTimeout: () {
                logger.log('Preload timeout for song $ytid');
                return null;
              },
            );
        preloadUrl = stream?.url;
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error preloading song $ytid',
        error: e,
        stackTrace: stackTrace,
      );
    } finally {
      // Reset while this ran: the counter and marks now belong to the
      // new queue, and this landing must not decrement or mark in it.
      if (generation == _preloadGeneration) {
        _preloadingYtIds.remove(ytid);
        if (_activePreloadCount > 0) {
          _activePreloadCount--;
        }
        if (preloadUrl != null && preloadUrl.isNotEmpty) {
          _preloadedYtIds.add(ytid);
        }
      }
    }
  }

  Map? _firstPlayableSong(Iterable songs) {
    for (final song in songs.whereType<Map>()) {
      if (songYtid(song) != null) return song;
    }
    return null;
  }

  Map? _findResumableSongByYtid(String? ytid) {
    if (ytid == null || ytid.isEmpty) return null;

    final activeSong = currentSong;
    if (activeSong?['ytid']?.toString() == ytid) return activeSong;

    for (final source in [
      _queueList,
      userRecentlyPlayed.value,
      userOfflineSongs.value,
      userLikedSongsList.value,
    ]) {
      final song = findSongByYtid(source, ytid);
      if (song != null) return song;
    }

    return null;
  }

  @override
  Map? latestResumableSong() {
    final activeSong = currentSong;
    if (activeSong != null && songYtid(activeSong) != null) return activeSong;

    final activeMediaItem = mediaItem.valueOrNull;
    final activeYtid = activeMediaItem?.extras?['ytid']?.toString();
    final activeMediaSong = _findResumableSongByYtid(activeYtid);
    if (activeMediaSong != null) return activeMediaSong;
    if (activeYtid != null &&
        activeYtid.isNotEmpty &&
        activeMediaItem != null) {
      return mediaItemToMap(activeMediaItem);
    }

    return _firstPlayableSong(userRecentlyPlayed.value) ??
        _firstPlayableSong(userOfflineSongs.value) ??
        _firstPlayableSong(userLikedSongsList.value);
  }

  @override
  Map<String, dynamic>? normaliseResumableSong(Map song) {
    final ytid = songYtid(song);
    if (ytid == null) return null;

    final normalised = cloneMap(song);
    normalised['id'] = ytid;
    normalised['ytid'] = ytid;
    normalised['highResImage'] ??=
        normalised['image'] ?? normalised['lowResImage'] ?? '';
    normalised['lowResImage'] ??= normalised['highResImage'];
    normalised['isLive'] ??= false;
    return normalised;
  }

  @override
  Future<void> playResumableSong(Map song) async {
    final normalisedSong = normaliseResumableSong(song);
    if (normalisedSong == null) return;

    await playPlaylistSong(
      playlist: {
        'title': appName,
        'source': 'system-recent',
        'list': [normalisedSong],
      },
      songIndex: 0,
    );
  }

  // Android Auto / MediaBrowserService callbacks

  @override
  List<Map> get browserQueue => _queueList;

  @override
  Stream<List<MediaItem>> get browserQueueStream => queue;

  @override
  String ensureBrowserQueueEntryId(Map song) => _queueEntryIds.ensureId(song);

  @override
  void logBrowserError(
    String message, {
    Object? error,
    StackTrace? stackTrace,
  }) {
    logger.log(message, error: error, stackTrace: stackTrace);
  }

  @override
  Future<void> resumeAudio() => play();

  @override
  Future<void> playBrowserPlaylist(List<Map> songs, {required int songIndex}) =>
      addPlaylistToQueue(songs, replace: true, startIndex: songIndex);

  @override
  void publishPreparedBrowserItem(MediaItem item) {
    mediaItem.add(item);
    queue.add([item]);
    playbackState.add(
      PlaybackState(
        controls: _controls(false),
        systemActions: const {
          MediaAction.seek,
          MediaAction.seekForward,
          MediaAction.seekBackward,
        },
        androidCompactActionIndices: const [0, 1, 2],
        repeatMode: repeatNotifier.value,
        shuffleMode: _shuffleMode,
        processingState: AudioProcessingState.ready,
        queueIndex: 0,
        updateTime: DateTime.now(),
      ),
    );
  }

  @override
  Future<List<MediaItem>> getChildren(
    String parentMediaId, [
    Map<String, dynamic>? options,
  ]) => _androidAutoBrowser.children(parentMediaId);

  @override
  ValueStream<Map<String, dynamic>> subscribeToChildren(String parentMediaId) =>
      _androidAutoBrowser.subscribeToChildren(parentMediaId);

  @override
  Future<List<MediaItem>> search(
    String query, [
    Map<String, dynamic>? extras,
  ]) => _androidAutoBrowser.search(query);

  @override
  Future<void> playFromSearch(String query, [Map<String, dynamic>? extras]) =>
      _androidAutoBrowser.playFromSearch(query);

  @override
  Future<MediaItem?> getMediaItem(String mediaId) =>
      _androidAutoBrowser.mediaItemForId(mediaId);

  @override
  Future<void> prepareFromMediaId(
    String mediaId, [
    Map<String, dynamic>? extras,
  ]) => _androidAutoBrowser.prepareFromId(mediaId);

  @override
  Future<void> playFromMediaId(
    String mediaId, [
    Map<String, dynamic>? extras,
  ]) async {
    await _androidAutoBrowser.playFromMediaId(mediaId);
  }

  // Audio service lifecycle

  @override
  Future<void> onTaskRemoved() async {
    try {
      await stop();
      if (isMobilePlatform) {
        final session = await AudioSession.instance;
        await session.setActive(false);
      }
    } catch (e, stackTrace) {
      logger.log('Error in onTaskRemoved', error: e, stackTrace: stackTrace);
    }
    await super.onTaskRemoved();
  }

  @override
  Future<void> play() async {
    _queuePlayWhenReady = true;
    final request = beginPlaybackRequest();
    if (CastManager.activeSession case final cast?) {
      await cast.setPlaying(true);
      return;
    }
    if (CastManager.pendingConnectCleanup case final cleanup?) {
      await cleanup;
      if (!isCurrentPlaybackRequest(request) || CastManager.hasActiveSession) {
        return;
      }
    }
    if (_stagedConnectSource case final staged?) {
      await staged.future;
      if (!isCurrentPlaybackRequest(request)) return;
    }
    // Play is a newer choice than a reserved one: the song already
    // loading starts under it instead of being held for the reserve.
    _loadingPlaybackRequest = request;
    if (_currentLoadingIndex >= 0) {
      _queuePlayWhenReady = true;
      _updatePlaybackState();
      return;
    }
    try {
      if (_reloadOnPlay ||
          _resumeEntryId != null ||
          audioPlayer.audioSource == null) {
        _reloadOnPlay = false;
        if (_hasCurrentQueueIndex) {
          await _playFromQueue(_currentQueueIndex);
          return;
        }
        final recentSong = latestResumableSong();
        if (recentSong != null) {
          await playResumableSong(recentSong);
          return;
        }
      }
      if (audioPlayer.processingState == ProcessingState.completed) {
        // Play at the end of the song (the notification's and the mini
        // player's Play, where the full player offers replay instead):
        // the player still says it is playing and play() alone starts
        // nothing, so the song goes back to its start first, as replay
        // does, and only then plays. A pause meanwhile wins.
        await _repeatCurrentSong();
        if (!isCurrentPlaybackRequest(request) || !_queuePlayWhenReady) {
          return;
        }
      }
      // Do NOT await play(): its future only completes when playback pauses/
      // stops/finishes (just_audio semantics), which would defer the resume
      // below until the song ended - losing the whole session.
      unawaited(
        audioPlayer.play().catchError((Object e, StackTrace stackTrace) {
          logger.log(
            'Error starting playback',
            error: e,
            stackTrace: stackTrace,
          );
          _lastError = e.toString();
        }),
      );
      if (audioPlayer.processingState == ProcessingState.ready) {
        listeningStatsService.resumeListeningSession(
          currentSong: _songForStats,
        );
      }
    } catch (e, stackTrace) {
      logger.log('Error in play()', error: e, stackTrace: stackTrace);
      _lastError = e.toString();
    }
  }

  Future<void> toggleMute() {
    final cast = CastManager.activeSession;
    if (cast != null && cast.supportsRemoteVolume) {
      final current = cast.remoteVolume.value ?? volume;
      if (current > 0) {
        _remoteVolumeBeforeMute = current;
        return setVolume(0);
      }
      return setVolume(_remoteVolumeBeforeMute);
    }
    if (volume > 0) {
      final current = volume;
      // After setVolume, so its lowering tracking cannot overwrite it.
      return setVolume(0).then((_) => _volumeBeforeMute = current);
    }
    return setVolume(_volumeBeforeMute);
  }

  @override
  Future<void> androidSetRemoteVolume(int volumeIndex) async {
    final cast = CastManager.activeSession;
    if (cast == null || !cast.supportsRemoteVolume) return;
    final target = (volumeIndex / _remoteVolumeSteps).clamp(0.0, 1.0);
    await cast.setVolume(target);
  }

  @override
  Future<void> androidAdjustRemoteVolume(
    AndroidVolumeDirection direction,
  ) async {
    final cast = CastManager.activeSession;
    if (cast == null || !cast.supportsRemoteVolume) return;
    final current = cast.remoteVolume.value ?? 1.0;
    final double delta;
    if (direction == AndroidVolumeDirection.raise) {
      delta = 1 / _remoteVolumeSteps;
    } else if (direction == AndroidVolumeDirection.lower) {
      delta = -1 / _remoteVolumeSteps;
    } else {
      return;
    }
    await cast.setVolume((current + delta).clamp(0.0, 1.0));
  }

  @override
  Future<void> pause() async {
    // Recorded before the receiver is asked, and even with nothing
    // loading: after a load error the player is already stopped, and
    // this choice is what the pending advance reads when it lands.
    _queuePlayWhenReady = false;
    beginPlaybackRequest();
    CastManager.noteConnectPause();
    if (CastManager.activeSession case final cast?) {
      await cast.setPlaying(false);
      return;
    }
    await _pauseLocalPlayback();
  }

  /// Mutes the local player for a handoff without issuing a remote Pause or
  /// invalidating the playback request that selected the cast track.
  Future<void> pauseForCasting() async {
    if (audioPlayer.playing || _playsWhenLoaded) await _pauseLocalPlayback();
  }

  Future<void> _pauseLocalPlayback() async {
    // The play/pause choice is pause()'s to record: the cast handoff
    // pauses the local player without the user pausing anything.
    if (_currentLoadingIndex >= 0) _updatePlaybackState();
    try {
      final wasPlaying = audioPlayer.playing;
      await audioPlayer.pause();
      listeningStatsService.recordListeningSessionProgress(
        wasPlaying: wasPlaying,
      );
      unawaited(listeningStatsService.flush());
      await persistPlaybackState();
    } catch (e, stackTrace) {
      logger.log('Error in pause()', error: e, stackTrace: stackTrace);
    }
  }

  /// A slider drag starts: unmuting after dragging to zero returns to
  /// where this drag started, however soon after the previous one.
  void beginVolumeGesture() {
    _volumeGestureStart = volume;
    _volumeBeforeLowering = volume;
    _lastVolumeLowering = null;
  }

  void endVolumeGesture() {
    _volumeGestureStart = null;
    _lastVolumeLowering = null;
  }

  Future<void> setVolume(double value) async {
    final cast = CastManager.activeSession;
    if (cast != null && cast.supportsRemoteVolume) {
      await cast.setVolume(value);
      return;
    }
    final next = value.clamp(0.0, 1.0);
    if (next < volume) {
      // A run of lowering (drag, wheel, keys) unmutes to where it
      // started; a drag's start is exact, the rest group by time.
      final now = DateTime.now();
      final last = _lastVolumeLowering;
      if (_volumeGestureStart != null) {
        _volumeBeforeLowering = _volumeGestureStart;
      } else if (last == null ||
          now.difference(last) > const Duration(milliseconds: 500)) {
        _volumeBeforeLowering = volume;
      }
      _lastVolumeLowering = now;
      // A drag that started at zero has nowhere to return to: keep the
      // volume unmuting already returns to instead of replacing it.
      if (next == 0 && (_volumeBeforeLowering ?? 0) > 0) {
        _volumeBeforeMute = _volumeBeforeLowering!;
      }
    } else if (next > volume && _volumeGestureStart == null) {
      // Raising ends the run: lowering again is a new choice.
      _lastVolumeLowering = null;
      _volumeBeforeLowering = null;
    }
    await setLocalVolume(next);
  }

  Future<void> setLocalVolume(double value) async {
    try {
      final applying = _setUserVolume(value);
      _saveVolume();
      await applying;
    } catch (e, stackTrace) {
      logger.log('Error in setVolume()', error: e, stackTrace: stackTrace);
    }
  }

  static double _savedVolume() {
    final saved = Hive.isBoxOpen('settings')
        ? Hive.box('settings').get('volume')
        : null;
    return saved is double && saved > 0 && saved <= 1 ? saved : 1;
  }

  // Once a drag settles; a mute is not kept, so the app never opens silent.
  void _saveVolume() {
    final chosen = localVolume;
    if (chosen <= 0 || !Hive.isBoxOpen('settings')) return;
    _pendingVolume = chosen;
    _volumeSaveTimer?.cancel();
    _volumeSaveTimer = Timer(const Duration(milliseconds: 500), flushVolume);
  }

  Future<void> flushVolume() {
    _volumeSaveTimer?.cancel();
    _volumeSaveTimer = null;
    final chosen = _pendingVolume;
    _pendingVolume = null;
    if (chosen == null || !Hive.isBoxOpen('settings')) {
      return _volumeWrite ?? Future.value();
    }
    return _volumeWrite = _writeVolume(chosen);
  }

  Future<void> _writeVolume(double chosen) async {
    try {
      await Hive.box('settings').put('volume', chosen);
    } catch (error, stackTrace) {
      logger.log(
        'Could not remember playback volume',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  @override
  Future<void> stop() async {
    final request = beginPlaybackRequest();
    if (CastManager.stopIfPresent() case final stopCast?) {
      await stopCast;
      if (request != _playbackRequest) return;
    }
    if (_stagedConnectSource case final staged?) {
      await staged.future;
      if (!isCurrentPlaybackRequest(request)) return;
    }
    await _stop();
  }

  Future<void> _stop() async {
    _queuePlayWhenReady = false;
    _errorAdvancePending = false;
    _clearReplayCompletionSuppression();
    final transition = ++_songTransitionCounter;
    _debounceTimer?.cancel();
    _retireCompletionAdvance();
    _completionEventGeneration++;
    // Stopped while a queue song was loading (Next again on the last one,
    // or the notification's Stop): the player still holds the song before
    // it, so Play has to load the one on screen instead of resuming that.
    if (_currentLoadingIndex >= 0 &&
        !_playsRadio &&
        !CastManager.hasActiveSession) {
      _reloadOnPlay = true;
    }
    _currentLoadingIndex = -1;
    _currentLoadingTransitionId = -1;
    _lastError = null;
    _consecutiveErrors = 0;
    try {
      listeningStatsService.finishListeningSession(
        countCurrentTick: true,
        wasPlaying: audioPlayer.playing,
      );
      await persistPlaybackState();
      if (transition != _songTransitionCounter) return;
      await audioPlayer.stop();
      if (transition != _songTransitionCounter) return;
      _resetPreloadingState();
    } catch (e, stackTrace) {
      logger.log('Error in stop()', error: e, stackTrace: stackTrace);
    }
    if (transition == _songTransitionCounter) {
      // super.stop() only flips the last published state to idle, keeping
      // its playing flag and controls: publish the stopped player first,
      // so what closes the session is paused, with a Play control.
      _updatePlaybackState(force: true);
      await super.stop();
    }
  }

  /// Returns unplayed manually added songs after the current queue index.
  List<Map> _getUnplayedManualSongs() {
    return _queueList
        .skip(_currentQueueIndex >= 0 ? _currentQueueIndex + 1 : 0)
        .where(
          (song) =>
              song['isManuallyAdded'] == true && song['isAutoPicked'] != true,
        )
        .toList();
  }

  void _resetPreloadingState() {
    _preloadGeneration++;
    _activePreloadCount = 0;
    _preloadingYtIds.clear();
    _preloadedYtIds.clear();
  }

  Future<void> _setPlayerSpeed(double speed) {
    final result = _speedChange.then((_) async {
      if (audioPlayer.speed != speed) await audioPlayer.setSpeed(speed);
    });
    _speedChange = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  @override
  Future<void> setSpeed(double speed) async {
    if (_speedBeforeConnect != null && _receivingConnectQueue) {
      _speedBeforeConnect = speed;
      return;
    }
    _speedBeforeConnect = null;
    await _setPlayerSpeed(speed);
    await CastManager.activeSession?.setConnectPlaybackOptions(speed: speed);
    _updatePlaybackState();
  }

  Future<void> setZenifyConnectPlaybackOptions({
    double? speed,
    AudioServiceRepeatMode? repeat,
  }) async {
    if (repeat != null) _connectRepeatMode = repeat;
    if (speed != null) {
      _speedBeforeConnect ??= audioPlayer.speed;
      await _setPlayerSpeed(speed);
    }
    _updatePlaybackState();
    _updateSongFade();
  }

  void releaseZenifyConnectPlaybackOptions() {
    final speed = _speedBeforeConnect;
    final hadOverride = speed != null || _connectRepeatMode != null;
    _connectRepeatMode = null;
    _speedBeforeConnect = null;
    if (!hadOverride) return;
    if (speed != null) {
      unawaited(
        _setPlayerSpeed(speed)
            .then((_) => _updatePlaybackState())
            .catchError((Object error, StackTrace stackTrace) {
              logger.log(
                'Could not restore the playback speed after Zenify Connect',
                error: error,
                stackTrace: stackTrace,
              );
            }),
      );
    } else {
      _updatePlaybackState();
    }
    _updateSongFade();
  }

  /// Seeks to [position] in the whole song. This is the entry the system
  /// controls call (notification, lock screen, Android Auto, MPRIS), and
  /// the scale they were shown, so a SponsorBlock cut must not shift it.
  @override
  Future<void> seek(Duration position) => _seek(position, wholeSong: true);

  /// Seeks to [position] in the whole song, for the cast release handing
  /// back the receiver's time even while the bar shows a clip's scale.
  Future<void> seekWholeSong(Duration position) =>
      _seek(position, wholeSong: true);

  /// Seeks to [position] as the bar shows it, inside the current
  /// SponsorBlock clip.
  Future<void> seekDisplayed(Duration position) =>
      _seek(position, wholeSong: false);

  Future<void> _seek(Duration position, {required bool wholeSong}) async {
    if (CastManager.activeSession case final cast?) {
      await cast.seek(position);
      return;
    }
    try {
      listeningStatsService.recordListeningSessionProgress(
        wasPlaying: audioPlayer.playing,
      );
      if (_resumeEntryId != null) {
        var whole = position;
        final clip = wholeSong ? null : _resumeClip;
        if (clip != null) {
          whole = clip.start + position;
          if (clip.end != null && whole > clip.end!) whole = clip.end!;
        }
        _resumePosition = whole < Duration.zero ? Duration.zero : whole;
        _queueMemory.savePosition(_resumeEntryId!, _resumePosition!);
        _resumeSeeks.add(null);
        _updatePlaybackState(force: true);
      } else if (wholeSong && audioPlayer.sequence.isNotEmpty) {
        // The player seeks inside a SponsorBlock clip, so a whole-song
        // time lands in the clip that holds it, not that far into the
        // clip that happens to be current. Inside that clip the seek
        // names no index: on the desktop an index jumps mpv to that
        // playlist entry and reloads it, even the one playing.
        final target = _seekInSequence(audioPlayer.sequence, position);
        await audioPlayer.seek(
          target.position ?? position,
          index: target.index == audioPlayer.currentIndex ? null : target.index,
        );
        await persistPlaybackState();
      } else {
        await audioPlayer.seek(position);
        await persistPlaybackState();
      }
      unawaited(listeningStatsService.flush());
    } catch (e, stackTrace) {
      logger.log('Error in seek()', error: e, stackTrace: stackTrace);
    }
  }

  @override
  Future<void> fastForward() {
    if (_playsRadio) return Future.value();
    final target = systemPosition + const Duration(seconds: 15);
    final trackDuration =
        CastManager.activeSession?.duration.value ?? wholeSongDuration;
    final clamped = (trackDuration > Duration.zero && target > trackDuration)
        ? trackDuration
        : target;
    return seek(clamped);
  }

  @override
  Future<void> rewind() {
    if (_playsRadio) return Future.value();
    final target = systemPosition - const Duration(seconds: 15);
    final clamped = target < Duration.zero ? Duration.zero : target;
    return seek(clamped);
  }

  Future<bool> _fileExists(String? path) async {
    if (path == null || path.isEmpty) return false;
    try {
      return await File(path).exists();
    } on FileSystemException {
      return false;
    }
  }

  Future<bool> _resolveOfflineAndSetPaths(Map songData) async {
    try {
      final ytid = songData['ytid']?.toString();
      if (ytid != null && ytid.isNotEmpty && !isLocalSongId(ytid)) {
        // The download itself, wherever its file sits now: a saved path
        // from before the downloads folder moved must not send a
        // downloaded song to the network.
        for (final audioPath in downloadedAudioPaths(ytid)) {
          if (await _fileExists(audioPath)) {
            songData['audioPath'] = audioPath;
            final artworkPath = getOfflineSongByYtid(ytid)['artworkPath'];
            if (artworkPath != null) songData['artworkPath'] = artworkPath;
            return true;
          }
        }
      }
    } catch (e, st) {
      logger.log(
        'Error while checking offline songs',
        error: e,
        stackTrace: st,
      );
    }

    // Fallback: prefer an existing local `audioPath` on the passed song
    // object if the file exists.
    try {
      final path = _playablePath(songData);
      if (await _fileExists(path)) {
        songData['audioPath'] = path;
        return true;
      }
    } catch (_) {}

    return false;
  }

  /// Check if the given transitionId is stale (outdated by a newer request).
  bool _isStaleTransition(int? transitionId) {
    return transitionId != null && transitionId != _currentLoadingTransitionId;
  }

  int _startDirectTransition() {
    _reloadOnPlay = false;
    _errorAdvancePending = false;
    _clearReplayCompletionSuppression();
    _currentLoadingIndex = -1;
    _loadingPlaybackRequest = _playbackRequest;
    return _currentLoadingTransitionId = ++_songTransitionCounter;
  }

  Future<bool> playSong(
    Map song, {
    String? mediaId,
    int? transitionId,
    bool playWhenReady = true,
    bool recoveringStalledEntry = false,
  }) async {
    if (transitionId == null) {
      final request = beginPlaybackRequest();
      if (CastManager.activeSession case final cast?
          when cast.isZenifyConnect) {
        await _addPlaylistToQueue(
          [song],
          playbackRequest: request,
          replace: true,
          startIndex: 0,
          shuffle: false,
          keepGoing: false,
        );
        return isCurrentPlaybackRequest(request) &&
            currentSong?['ytid'] == song['ytid'];
      }
      transitionId = _startDirectTransition();
      _queuePlayWhenReady = playWhenReady;
    }
    if (CastManager.pendingConnectCleanup case final cleanup?) await cleanup;
    if (_isStaleTransition(transitionId)) return false;
    try {
      final songData = cloneMap(song);
      // Only a queue load carries the entry identity; a song played on
      // its own must not inherit one from the map it arrived in.
      if (mediaId != null && mediaId.isNotEmpty) {
        songData['queueEntryId'] = mediaId;
      } else {
        songData.remove('queueEntryId');
      }
      if (_resumeEntryId != songData['queueEntryId']) {
        _resumeEntryId = null;
        _resumePosition = null;
      }

      if (songData['ytid'] == null || songData['ytid'].toString().isEmpty) {
        logger.log('Invalid song data: missing ytid');
        return false;
      }

      _lastError = null;
      if (audioPlayer.playing) {
        listeningStatsService.recordListeningSessionProgress(
          wasPlaying: audioPlayer.playing,
        );
        await audioPlayer.pause();
        if (_isStaleTransition(transitionId)) return false;
      }

      final playback = await _resolvePlaybackSource(songData);

      // Abort if a newer song was requested while we were fetching the stream URL.
      // This is the primary guard against the race condition where a slow streaming
      // load overrides a song the user already switched to.
      if (_isStaleTransition(transitionId)) {
        logger.log(
          'Song load superseded by newer request, aborting: ${songData['ytid']}',
        );
        return false;
      }

      if (playback == null) {
        _lastError = 'Failed to get song URL';
        return false;
      }

      _emitOptimisticLoadingState(
        song: songData,
        includeMediaItem: true,
        mediaId: mediaId,
      );

      final audioSource = await buildAudioSource(
        songData,
        playback.songUrl,
        playback.isOffline,
        headers: playback.headers,
      );

      // Check again after building the audio source (SponsorBlock fetch can also be slow).
      if (_isStaleTransition(transitionId)) {
        logger.log(
          'Song load superseded after building audio source, aborting: ${songData['ytid']}',
        );
        return false;
      }

      if (audioSource == null) {
        logger.log('Failed to build audio source for ${songData['ytid']}');
        _lastError = 'Failed to build audio source';
        return false;
      }

      return await _setAudioSourceAndPlay(
        songData,
        audioSource,
        playback.songUrl,
        playback.isOffline,
        mediaId: mediaId,
        transitionId: transitionId,
        recoveringStalledEntry: recoveringStalledEntry,
      );
    } catch (e, stackTrace) {
      if (_isStaleTransition(transitionId)) return false;
      logger.log('Error playing song', error: e, stackTrace: stackTrace);
      _lastError = e.toString();
      return false;
    }
  }

  Future<_PlaybackSource?> _resolvePlaybackSource(Map songData) async {
    final isOffline = await _resolveOfflineAndSetPaths(songData);
    if (!isOffline && offlineMode.value) {
      logger.log(
        'Offline mode enabled and no local file found for ${songData['ytid']}',
      );
      return null;
    }
    // A local file that is missing has no online copy to play from, and its
    // id is never sent to a stream lookup.
    if (!isOffline && isLocalSongId(songData['ytid'])) {
      onLocalFileUnavailable?.call();
      return null;
    }

    final stream = await _getPlaybackUrl(songData, isOffline);

    if (stream == null || stream.url.isEmpty) {
      if (!isOffline) {
        logger.log('Failed to get song URL for ${songData['ytid']}');
        return null;
      }

      // If offline mode is enabled, do NOT fall back to online streams.
      // This prevents network requests while the user explicitly requested
      // offline-only operation.
      try {
        if (offlineMode.value) {
          logger.log(
            'Offline mode enabled and offline file missing for ${songData['ytid']}. Not falling back to online.',
          );
          return null;
        }
      } catch (_) {
        // If offlineMode isn't accessible, fail rather than fallback to online
        logger.log('Could not check offline mode, failing playback');
        return null;
      }

      // A local file has no online copy, and its id is never sent out.
      if (isLocalSongId(songData['ytid'])) {
        onLocalFileUnavailable?.call();
        return null;
      }
      logger.log(
        'Offline file missing for ${songData['ytid']}, switching to online',
      );

      final onlineStream = await fetchSongStream(
        songData['ytid'],
        songData['isLive'] ?? false,
      );

      if (onlineStream == null || onlineStream.url.isEmpty) {
        logger.log('Failed to get song URL for ${songData['ytid']}');
        return null;
      }

      return _PlaybackSource(
        songUrl: onlineStream.url,
        isOffline: false,
        headers: onlineStream.headers,
      );
    }

    return _PlaybackSource(
      songUrl: stream.url,
      isOffline: isOffline,
      headers: stream.headers,
    );
  }

  Future<ResolvedSongStream?> _getPlaybackUrl(Map song, bool isOffline) async {
    if (isOffline) {
      final url = await _getOfflineSongUrl(song);
      return url == null ? null : (url: url, headers: null);
    }

    return fetchSongStream(song['ytid'], song['isLive'] ?? false);
  }

  /// The file a song plays from: a local file's current copy, which survives
  /// a moved copy, or the path its entry saved.
  String? _playablePath(Map song) {
    final id = song['ytid']?.toString() ?? '';
    if (isLocalSongId(id)) {
      final current = localFileCopyPath(id);
      if (current != null) return current;
    }
    return song['audioPath']?.toString();
  }

  Future<String?> _getOfflineSongUrl(Map song, {String? excludePath}) async {
    final ytid = song['ytid']?.toString() ?? '';
    final candidates = <String?>[
      _playablePath(song),
      if (!isLocalSongId(ytid)) ...downloadedAudioPaths(ytid),
    ];
    for (final audioPath in candidates) {
      if (audioPath != excludePath && await _fileExists(audioPath)) {
        song['audioPath'] = audioPath;
        return audioPath;
      }
    }
    logger.log('Offline audio file not found: ${song['ytid']}');
    return null;
  }

  Future<bool> _setAudioSourceAndPlay(
    Map song,
    AudioSource audioSource,
    String songUrl,
    bool isOffline, {
    String? mediaId,
    bool allowOnlineRetry = true,
    int offlineFileRetries = 0,
    int? transitionId,
    bool recoveringStalledEntry = false,
  }) async {
    try {
      // Final staleness check before we touch the audio player.
      // If another song was requested between the URL fetch and here, abort.
      if (_isStaleTransition(transitionId)) {
        return false;
      }

      // Snapshot the pre-swap playing state now: by the time we're committed
      // to this transition (below), audioPlayer.playing reflects the new
      // source, not whatever session we're about to finish.
      final wasPlayingBeforeSwap = audioPlayer.playing;

      final resumeSeek = _resumeEntryId == song['queueEntryId']
          ? _resumeSeek(audioSource)
          : (index: null, position: null);
      final loadedDuration = await audioPlayer
          .setAudioSource(
            audioSource,
            initialIndex: resumeSeek.index,
            initialPosition: resumeSeek.position,
          )
          .timeout(_songTransitionTimeout);

      // A newer load owns the shared player. Let it continue when this
      // older load finishes or reports an interruption.
      if (_isStaleTransition(transitionId)) return false;

      _resumeEntryId = null;
      _resumePosition = null;
      final resolvedDuration = loadedDuration ?? audioPlayer.duration;
      if (resolvedDuration != null && _playerSourceMatchesCurrentSong()) {
        _updateCurrentMediaItemWithDuration(
          resolvedDuration,
          preserveLongerKnown: _currentPlayerSourceIsClipped(),
        );
      }

      // Finish the old session and start the new one as one atomic pair, only
      // after every abort path above is cleared. Finishing before the staleness
      // re-check let a stale transition kill a newer transition's session.
      // Do this before awaiting play() so Wrapped starts counting from the
      // first moments of the new track, not after the async handoff. A
      // stalled entry the watchdog reloaded at its spot is the exception:
      // the same listen continues, heard time and counted play included.
      final continuedStalledSession =
          recoveringStalledEntry &&
          listeningStatsService.continueListeningSessionAfterStallRecovery(
            song,
          );
      if (!continuedStalledSession) {
        listeningStatsService
          ..finishListeningSession(
            countCurrentTick: true,
            wasPlaying: wasPlayingBeforeSwap,
          )
          ..startListeningSession(
            song,
            duration: _listeningSessionDuration(song),
            segmented: _currentPlayerSourceIsClipped(),
            isPlaying:
                audioPlayer.playing &&
                audioPlayer.processingState == ProcessingState.ready,
          );
      }
      // A song that fades in starts silent: set before it plays, not after.
      _songFade.fadeIn = transitionId == _fadeInTransitionId;
      await _songFade.update();
      if (_isStaleTransition(transitionId)) return false;
      // The load recorded its intention in _queuePlayWhenReady when it
      // started, queue and direct alike, and play()/pause() have kept
      // it current since: the last choice is the one that lands. A
      // choice reserved since the load started holds its start.
      final startPlayback =
          _queuePlayWhenReady && _loadingPlaybackRequest == _playbackRequest;
      if (startPlayback && !CastManager.hasActiveSession) {
        unawaited(
          audioPlayer.play().catchError((Object e, StackTrace stackTrace) {
            logger.log(
              'Error starting playback',
              error: e,
              stackTrace: stackTrace,
            );
            if (transitionId == _songTransitionCounter)
              _lastError = e.toString();
          }),
        );
      } else if (!startPlayback && audioPlayer.playing) {
        // Suppressing play() alone does not hold a source whose
        // playing flag crossed the swap: pause it for real.
        unawaited(
          audioPlayer.pause().catchError((Object e, StackTrace stackTrace) {
            logger.log(
              'Error holding playback',
              error: e,
              stackTrace: stackTrace,
            );
          }),
        );
      }
      unawaited(updateRecentlyPlayed(song['ytid'], songFallback: song));

      _updatePlaybackState();

      // Captured now: a Stop or queue reset before it fires cancels it.
      final preloadGeneration = _preloadGeneration;
      Future.delayed(const Duration(seconds: 2), () {
        if (preloadGeneration == _preloadGeneration) {
          _preloadUpcomingSongs();
        }
      });

      return true;
    } catch (e, stackTrace) {
      if (_isStaleTransition(transitionId)) return false;
      logger.log(
        'Error setting audio source',
        error: e,
        stackTrace: stackTrace,
      );

      if (isOffline) {
        // The file is on the device: load it again plainly before any
        // thought of the network. The first load may have died on its
        // SponsorBlock clips, and with no network a stream lookup only
        // leaves a downloaded song loading.
        if (offlineFileRetries < 2) {
          return _retryOfflineFile(
            song,
            songUrl,
            mediaId: mediaId,
            allowOnlineRetry: allowOnlineRetry,
            retries: offlineFileRetries + 1,
            // Plainly first; refused again, the other copy of the file
            // on the device, when there is one.
            excludePath: offlineFileRetries == 1 ? songUrl : null,
            transitionId: transitionId,
            recoveringStalledEntry: recoveringStalledEntry,
          );
        }
        // Even the plain file was refused: it is damaged, so the stream
        // is the way left, unless offline mode forbids it or the song is
        // a local file with no stream to fetch.
        if (allowOnlineRetry &&
            !offlineMode.value &&
            !isLocalSongId(song['ytid'])) {
          return _retryPlayWithFreshUrl(
            song,
            mediaId: mediaId,
            transitionId: transitionId,
            preferDownloaded: false,
            recoveringStalledEntry: recoveringStalledEntry,
          );
        }
        _lastError = e.toString();
        return false;
      }

      if (allowOnlineRetry) {
        if (offlineMode.value) {
          _lastError = e.toString();
          return false;
        }
        return _retryPlayWithFreshUrl(
          song,
          mediaId: mediaId,
          transitionId: transitionId,
          invalidateCache: true,
          recoveringStalledEntry: recoveringStalledEntry,
        );
      }

      _lastError = e.toString();
      return false;
    }
  }

  Future<bool> _retryPlayWithFreshUrl(
    Map song, {
    String? mediaId,
    int? transitionId,
    bool invalidateCache = false,
    bool preferDownloaded = true,
    bool recoveringStalledEntry = false,
  }) async {
    if (_isStaleTransition(transitionId)) return false;
    final songId = song['ytid']?.toString();
    if (songId == null || songId.isEmpty) return false;
    // A local file has no stream to fetch, and its id is never sent out.
    if (isLocalSongId(songId)) return false;

    // Before the file too: refused even plainly, the stream lookup after
    // it must not hand back the dead URL this retry came to replace.
    if (invalidateCache) await invalidateSongStreamCache(songId);
    if (_isStaleTransition(transitionId)) return false;

    // A downloaded song plays from its file, whatever path got here: a
    // stream lookup needs the network the file does not.
    if (preferDownloaded &&
        song['isLive'] != true &&
        await _resolveOfflineAndSetPaths(song)) {
      if (_isStaleTransition(transitionId)) return false;
      final fileUrl = await _getOfflineSongUrl(song);
      if (fileUrl != null) {
        final fileSource = await buildAudioSource(song, fileUrl, true);
        if (fileSource != null) {
          // The file first; refused even plainly, it is damaged and a
          // fresh stream URL is still worth fetching.
          return _setAudioSourceAndPlay(
            song,
            fileSource,
            fileUrl,
            true,
            mediaId: mediaId,
            transitionId: transitionId,
            recoveringStalledEntry: recoveringStalledEntry,
          );
        }
      }
    }

    if (_isStaleTransition(transitionId)) return false;
    final stream = await fetchSongStream(songId, song['isLive'] ?? false);
    if (_isStaleTransition(transitionId)) return false;
    if (stream == null || stream.url.isEmpty) return false;

    final freshSource = await buildAudioSource(
      song,
      stream.url,
      false,
      headers: stream.headers,
    );
    if (freshSource == null) return false;

    return _setAudioSourceAndPlay(
      song,
      freshSource,
      stream.url,
      false,
      mediaId: mediaId,
      allowOnlineRetry: false,
      transitionId: transitionId,
      recoveringStalledEntry: recoveringStalledEntry,
    );
  }

  /// Loads a downloaded song's file again, without SponsorBlock clips:
  /// the plain file is the simplest source there is, and the one that
  /// needs no network.
  Future<bool> _retryOfflineFile(
    Map song,
    String songUrl, {
    String? mediaId,
    bool allowOnlineRetry = true,
    int retries = 1,
    String? excludePath,
    int? transitionId,
    bool recoveringStalledEntry = false,
  }) async {
    if (_isStaleTransition(transitionId)) return false;
    final fileUrl =
        await _getOfflineSongUrl(song, excludePath: excludePath) ??
        (excludePath == null && await _fileExists(songUrl) ? songUrl : null);
    if (_isStaleTransition(transitionId)) return false;
    if (fileUrl == null) {
      // The file went away under the load: the stream is the way left.
      if (allowOnlineRetry &&
          !offlineMode.value &&
          !isLocalSongId(song['ytid'])) {
        return _retryPlayWithFreshUrl(
          song,
          mediaId: mediaId,
          transitionId: transitionId,
          preferDownloaded: false,
          recoveringStalledEntry: recoveringStalledEntry,
        );
      }
      return false;
    }
    return _setAudioSourceAndPlay(
      song,
      AudioSource.file(fileUrl, tag: _sourceTag(song)),
      fileUrl,
      true,
      mediaId: mediaId,
      allowOnlineRetry: allowOnlineRetry,
      offlineFileRetries: retries,
      transitionId: transitionId,
      recoveringStalledEntry: recoveringStalledEntry,
    );
  }

  Future<void> playNext(Map song) async {
    await addToQueue(song, playNext: true);
  }

  /// Plays [playlist] from [songIndex]. With [keepGoing] the queue never
  /// runs out: the picker keeps adding songs, as the Moods want.
  Future<void> playPlaylistSong({
    Map<dynamic, dynamic>? playlist,
    required int songIndex,
    bool? shuffle,
    bool keepGoing = false,
  }) async {
    try {
      if (playlist != null && playlist['list'] != null) {
        await addPlaylistToQueue(
          List<Map>.from(playlist['list']),
          replace: true,
          startIndex: songIndex,
          shuffle: shuffle,
          keepGoing: keepGoing,
        );
      }
    } catch (e, stackTrace) {
      logger.log('Error playing playlist', error: e, stackTrace: stackTrace);
    }
  }

  /// Play a radio stream directly without queue management. [stations] is the
  /// list it was chosen from, in order: previous and next then switch station
  /// within it, wrapping around. Without it (or when it does not hold this
  /// station) there is nothing to skip to.
  Future<bool> playRadioStream({
    required String id,
    required String name,
    required String streamUrl,
    required String image,
    String? genre,
    List<RadioStation>? stations,
  }) async {
    if (offlineMode.value) return false;
    final request = beginPlaybackRequest();
    final transition = _startDirectTransition();
    _queuePlayWhenReady = true;
    try {
      if (CastManager.activeSession case final cast?
          when cast.isZenifyConnect) {
        await cast.disconnect();
      } else if (CastManager.pendingConnectCleanup case final cleanup?) {
        await cleanup;
      }
      if (!isCurrentPlaybackRequest(request) ||
          _isStaleTransition(transition)) {
        return true;
      }
      _radioStations = stations != null && stations.any((s) => s.id == id)
          ? List.of(stations)
          : const [];
      // Create a song-like map for the radio stream
      final radioSong = {
        'id': id,
        'ytid': id, // Use radio ID as ytid for compatibility
        'title': name,
        'artist': genre ?? 'Radio Station',
        'album': 'Live Stream',
        'highResImage': image,
        'lowResImage': image,
        'duration': null, // Radio streams are live
        'isLive': true,
        'isRadio': true,
      };

      _lastError = null;
      // A queue restored at start waits to resume; the station replaces it, so
      // Play after a pause must not bring that song back.
      _resumeEntryId = null;
      _resumePosition = null;
      final wasPlayingBeforeSwap = audioPlayer.playing;
      if (audioPlayer.playing) {
        listeningStatsService.recordListeningSessionProgress(
          wasPlaying: audioPlayer.playing,
        );
        await audioPlayer.pause();
        if (_isStaleTransition(transition)) return true;
      }
      // Update media item and queue for mini player visibility
      final mediaItem = mapToMediaItem(radioSong);
      this.mediaItem.add(mediaItem);
      queue.add([mediaItem]);
      // So the notification's buttons are the new list's from the start.
      _updatePlaybackState(force: true);

      // Build audio source from stream URL
      final audioSource = await buildAudioSource(
        radioSong,
        streamUrl,
        false, // Radio streams are always online
      );

      if (_isStaleTransition(transition)) return true;
      if (offlineMode.value) return false;
      if (audioSource == null) {
        logger.log('Failed to build audio source for radio stream: $id');
        _lastError = 'Failed to load radio stream';
        return false;
      }

      // Play the radio stream
      await audioPlayer
          .setAudioSource(audioSource)
          .timeout(_songTransitionTimeout);
      if (_isStaleTransition(transition)) return true;

      listeningStatsService.finishListeningSession(
        countCurrentTick: true,
        wasPlaying: wasPlayingBeforeSwap,
      );

      // play() only completes when playback pauses: the station is on the air
      // once it is called, so neither the caller nor a skip waits for that.
      // A choice reserved since the station started loading holds it.
      if (_loadingPlaybackRequest != _playbackRequest && audioPlayer.playing) {
        unawaited(
          audioPlayer.pause().catchError((Object e, StackTrace stackTrace) {
            logger.log(
              'Error holding radio playback',
              error: e,
              stackTrace: stackTrace,
            );
          }),
        );
      }
      if (_loadingPlaybackRequest == _playbackRequest)
        unawaited(
          audioPlayer.play().catchError((Object e, StackTrace stackTrace) {
            logger.log(
              'Error starting radio playback',
              error: e,
              stackTrace: stackTrace,
            );
            if (transition == _songTransitionCounter) _lastError = e.toString();
          }),
        );

      _updatePlaybackState();
      return true;
    } catch (e, stackTrace) {
      if (_isStaleTransition(transition)) return true;
      logger.log(
        'Error playing radio stream',
        error: e,
        stackTrace: stackTrace,
      );
      _lastError = e.toString();
      return false;
    }
  }

  /// The tag a source of [song] carries, with the queue entry identity
  /// when the load came from the queue.
  MediaItem _sourceTag(Map song) {
    final entryId = song['queueEntryId']?.toString();
    final baseTag = mapToMediaItem(song);
    return entryId == null || entryId.isEmpty
        ? baseTag
        : baseTag.copyWith(
            extras: {...?baseTag.extras, 'queueEntryId': entryId},
          );
  }

  Future<AudioSource?> buildAudioSource(
    Map song,
    String songUrl,
    bool isOffline, {
    Map<String, String>? headers,
  }) async {
    try {
      final tag = _sourceTag(song);

      if (isOffline) {
        final fileSource = AudioSource.file(songUrl, tag: tag);

        if (sponsorBlockSupport.value && !isLocalSongId(song['ytid'])) {
          return _applyOfflineSponsorBlock(
                fileSource,
                song['ytid'],
                songDuration: readMediaDuration(song['duration']),
              ) ??
              fileSource;
        }

        return fileSource;
      }

      final uri = Uri.parse(songUrl);
      final needsClientHeaders =
          song['isLive'] != true && uri.host.endsWith('googlevideo.com');
      final audioSource = AudioSource.uri(
        uri,
        headers: needsClientHeaders ? headers : null,
        tag: tag,
      );

      // A live stream has no segments, and a radio id is no YouTube id.
      if (!sponsorBlockSupport.value || song['isLive'] == true) {
        return audioSource;
      }

      final spbAudioSource = await checkIfSponsorBlockIsAvailable(
        audioSource,
        song['ytid'],
        songDuration: readMediaDuration(song['duration']),
      );
      return spbAudioSource ?? audioSource;
    } catch (e, stackTrace) {
      logger.log(
        'Error building audio source',
        error: e,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  AudioSource? _applyOfflineSponsorBlock(
    UriAudioSource audioSource,
    String songId, {
    Duration? songDuration,
  }) {
    final segments = getCachedSponsorBlockSegments(songId);
    if (segments != null) {
      return segments.isEmpty
          ? null
          : buildSkippedAudioSource(
              audioSource,
              segments,
              songDuration: songDuration,
            );
    }
    // Nothing stored yet, e.g. a song downloaded before this existed: look it
    // up now so the next playback of it skips offline too.
    if (!offlineMode.value) unawaited(cacheSponsorBlockSegments(songId));
    return null;
  }

  Future<AudioSource?> checkIfSponsorBlockIsAvailable(
    UriAudioSource audioSource,
    String songId, {
    Duration? songDuration,
  }) async {
    try {
      final segments = await getSkipSegments(songId);
      if (segments.isEmpty) return null;
      return buildSkippedAudioSource(
        audioSource,
        segments,
        songDuration: songDuration,
      );
    } catch (e, stackTrace) {
      logger.log(
        'Error checking sponsor block',
        error: e,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  @visibleForTesting
  static AudioSource? buildSkippedAudioSource(
    UriAudioSource source,
    List<Map<String, int>> segments, {
    Duration? songDuration,
  }) {
    final sortedSegments = [
      for (final segment in segments)
        if ((segment['end'] ?? 0) > (segment['start'] ?? 0))
          <String, int>{
            'start': segment['start'] ?? 0,
            'end': segment['end'] ?? 0,
          },
    ]..sort((a, b) => a['start']!.compareTo(b['start']!));
    final children = <AudioSource>[];
    // A song listed without a length can carry the end of its first clip
    // as its duration, and a stored length can simply be wrong and short:
    // neither must drop what comes after a middle cut.
    final listedSeconds = songDuration?.inSeconds;
    // A cut starting where the listed length ends is either the last
    // second or two of the song or, when that length is the end of the
    // first clip, one in the middle. Nothing tells them apart, so it
    // plays instead of being skipped: the rest of the song is never lost.
    final cuts = [
      for (final segment in sortedSegments)
        if (listedSeconds == null ||
            (segment['start'] ?? 0) < listedSeconds ||
            (segment['end'] ?? 0) > listedSeconds + 2)
          segment,
    ];
    if (cuts.isEmpty) return null;
    var lastEnd = 0;
    for (final segment in cuts) {
      final start = segment['start'] ?? 0;
      final end = segment['end'] ?? 0;
      if (start > lastEnd) {
        children.add(
          ClippingAudioSource(
            child: source,
            start: Duration(seconds: lastEnd),
            end: Duration(seconds: start),
            tag: source.tag,
          ),
        );
      }
      if (end > lastEnd) lastEnd = end;
    }
    // A last cut ending at or within two seconds past the listed
    // length is either an outro reaching the end (stored ends are
    // ceiled, the length truncated) or a middle cut on a song whose
    // listed length is wrong and short. The numbers cannot tell them
    // apart, so the tail is never dropped: it starts at the listed
    // length instead of the cut end, or a second earlier when the cut
    // ends exactly there, since a listed length rounded up can sit
    // past the real end. A middle cut then plays at most its last
    // two seconds before the rest of the song, and an outro starts
    // at or just before the real end, plays the remainder and
    // completes, where a clip starting at the ceiled cut end, past
    // the song, only errors. Every other tail runs from the cut end
    // to the real end of the song.
    final tailStart =
        listedSeconds != null &&
            lastEnd >= listedSeconds &&
            lastEnd - listedSeconds <= 2
        ? (lastEnd == listedSeconds ? listedSeconds - 1 : listedSeconds)
        : lastEnd;
    children.add(
      ClippingAudioSource(
        child: source,
        start: Duration(seconds: tailStart),
        tag: source.tag,
      ),
    );
    if (children.length == 1) return children.first;
    // ignore: deprecated_member_use
    return ConcatenatingAudioSource(children: children);
  }

  Future<void> skipToSong(int newIndex) async {
    try {
      if (newIndex < 0 || newIndex >= _queueList.length) {
        logger.log('Invalid song index: $newIndex');
        return;
      }
      beginPlaybackRequest();
      _loadingPlaybackRequest = _playbackRequest;
      await _playFromQueue(newIndex);
    } catch (e, stackTrace) {
      logger.log('Error skipping to song', error: e, stackTrace: stackTrace);
    }
  }

  @override
  Future<void> skipToQueueItem(int index) => skipToSong(index);

  @override
  Future<void> skipToNext({bool playWhenReady = true}) {
    if (!_advancingByItself) {
      beginPlaybackRequest();
      _loadingPlaybackRequest = _playbackRequest;
    }
    return _playsRadio
        ? _skipRadio(1)
        : _skipToNextFrom(
            _currentQueueIndex,
            playWhenReady: playWhenReady,
            // The ended song's own advance is the one call made
            // while _advancingByItself stands; every other Next is
            // a manual choice that replaces it.
            completionAdvance: _advancingByItself,
          );
  }

  /// Switches to the station [step] places on in the list the playing one was
  /// chosen from, wrapping around at both ends. A tap while the previous
  /// switch is still loading is ignored, so two never load at once.
  Future<void> _skipRadio(int step) async {
    if (!_canSkipRadio || _radioSwitching) return;
    _radioSwitching = true;
    try {
      final stations = _radioStations;
      final current = stations.indexWhere(
        (station) => station.id == mediaItem.valueOrNull?.id,
      );
      if (current < 0) return;
      final target = stations[(current + step) % stations.length];
      await playRadioStream(
        id: target.id,
        name: target.name,
        streamUrl: target.streamUrl,
        image: target.image,
        genre: target.genre,
        stations: stations,
      );
    } catch (e, stackTrace) {
      logger.log(
        'Error skipping to another radio station',
        error: e,
        stackTrace: stackTrace,
      );
    } finally {
      _radioSwitching = false;
    }
  }

  Future<void> _skipToNextFrom(
    int index, {
    bool playWhenReady = true,
    bool completionAdvance = false,
    bool automaticAdvance = false,
  }) async {
    if (completionAdvance) {
      // A manual choice already replaced this advance: its
      // end-of-queue branches must not stop or extend the queue
      // under the song the user picked instead.
      if (!_completionEventPending || _completionHandlerLoadStarted) {
        return;
      }
    } else if (_completionEventPending) {
      _retireCompletionAdvance();
    }
    try {
      if (index < _queueList.length - 1) {
        await _playFromQueue(
          index + 1,
          playWhenReady: playWhenReady,
          completionAdvance: completionAdvance,
          automaticAdvance: automaticAdvance,
        );
      } else if (_playbackRepeatMode == AudioServiceRepeatMode.all &&
          _queueList.isNotEmpty) {
        await _playFromQueue(
          0,
          playWhenReady: playWhenReady,
          completionAdvance: completionAdvance,
          automaticAdvance: automaticAdvance,
        );
      } else if (_receivingConnectQueue) {
        if (audioPlayer.processingState == ProcessingState.completed) {
          await pause();
        }
      } else if (_continuesQueue && _currentLoadingIndex == -1) {
        // At end of queue with auto-play enabled - trigger background fetch.
        // Offline (or with nothing picked) that fetch adds nothing, and
        // the song stays completed: publish that end state either way,
        // so the notification does not keep extrapolating a playing
        // song the app already shows finished.
        unawaited(_backgroundAddSongsToQueue());
        _updatePlaybackState(force: true);
      } else {
        // A load still resolving is a choice Next replaces, even while
        // the ended song still reports completed.
        if ((audioPlayer.processingState != ProcessingState.completed ||
                _currentLoadingIndex >= 0) &&
            !CastManager.hasActiveSession) {
          await _stop();
        } else {
          _updatePlaybackState(force: true);
        }
      }

      _cleanupOldPreloadedSongs();
    } catch (e, stackTrace) {
      logger.log(
        'Error skipping to next song',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  @override
  Future<void> skipToPrevious({bool playWhenReady = true}) async {
    // Nowhere to go and nothing to restart is not a choice: a pending
    // shared song stands. With a song loaded and no previous, Previous
    // restarts it below, and that choice does replace the reserve.
    if (!_playsRadio &&
        _currentQueueIndex <= 0 &&
        !_wrapsToLastSong &&
        _historyList.isEmpty &&
        !(_currentLoadingIndex < 0 &&
            currentSong != null &&
            mediaItem.valueOrNull?.extras?['isLive'] != true)) {
      return;
    }
    beginPlaybackRequest();
    _loadingPlaybackRequest = _playbackRequest;
    if (_playsRadio) return _skipRadio(-1);
    // Back a few seconds into a song means "play this again", not "play
    // the one before". A live stream has no start to go back to. While the
    // next song loads (or after one failed to), the position still belongs
    // to the song before it: restarting then would restart that one out of
    // sight and let the loading song play anyway, so the press steps back.
    final positionIsCurrent =
        _currentLoadingIndex < 0 &&
        (_resumeEntryId != null ||
            CastManager.hasActiveSession ||
            _playerSourceMatchesCurrentSong());
    if (_currentLoadingIndex < 0 &&
        currentSong != null &&
        mediaItem.valueOrNull?.extras?['isLive'] != true &&
        skipBackRestartsSong(
          // How much has played, not whole-song time: just past a
          // SponsorBlock cut the clip is seconds in while the song is
          // minutes in, and previous still means "play this again"
          // there; past a cut at the very start, only the seconds
          // heard count, so previous still steps back.
          position: positionIsCurrent ? _playedIntoCurrentSong : Duration.zero,
          hasPrevious: hasPrevious,
        )) {
      await playAgain(playWhenReady: playWhenReady);
      return;
    }
    try {
      if (_currentQueueIndex > 0) {
        await _playFromQueue(
          _currentQueueIndex - 1,
          playWhenReady: playWhenReady,
        );
      } else if (_wrapsToLastSong) {
        // Wrap before the history: the last song is already in the
        // queue, and taking it from the history pastes a copy of it
        // at the front on every press.
        await _playFromQueue(
          _queueList.length - 1,
          playWhenReady: playWhenReady,
        );
      } else if (_historyList.isNotEmpty) {
        final lastSong = _queueEntryIds.createSong(_historyList.removeAt(0));
        _queueList.insert(0, lastSong);
        _currentQueueIndex = 0;
        _currentLoadingIndex = -1;
        _currentLoadingTransitionId = -1;
        _updateQueueMediaItems();
        await _playFromQueue(0, playWhenReady: playWhenReady);
      }

      _cleanupOldPreloadedSongs();
    } catch (e, stackTrace) {
      logger.log(
        'Error skipping to previous song',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  /// What Next does in the players: with repeat one the song plays again, as
  /// when it ends; otherwise the next one starts. A radio has no repeat.
  Future<void> skipOrRepeat() {
    if (_playsRadio || _playbackRepeatMode != AudioServiceRepeatMode.one) {
      return skipToNext();
    }
    // The song just picked is still loading: repeating it is letting it
    // land, not going back to the one still in the player.
    if (_currentLoadingIndex >= 0 && !CastManager.hasActiveSession) {
      return play();
    }
    return playAgain();
  }

  Future<void> playAgain({bool playWhenReady = true}) {
    beginPlaybackRequest();
    _loadingPlaybackRequest = _playbackRequest;
    _queuePlayWhenReady = playWhenReady;
    if (CastManager.activeSession case final cast?) {
      return cast.castCurrent(
        from: Duration.zero,
        playWhenReady: playWhenReady,
      );
    }
    return _repeatCurrentSong(playWhenReady: playWhenReady);
  }

  Future<void> _repeatCurrentSong({
    bool playWhenReady = true,
    bool completionAdvance = false,
  }) async {
    if (completionAdvance &&
        (!_completionEventPending || _completionHandlerLoadStarted)) {
      return;
    }
    if (!completionAdvance && !_playsRadio) {
      if (_currentLoadingIndex >= 0 && !_advancingByItself) {
        // Replay while another song loads is for the song still in
        // the player: it replaces the pending load instead of
        // adopting it and landing on the loading song.
        final sourceTag = audioPlayer.sequenceState.currentSource?.tag;
        final sourceIndex = sourceTag is MediaItem
            ? _queueIndexOfEntry(sourceTag.extras?['queueEntryId']?.toString())
            : -1;
        if (sourceIndex != -1 && sourceIndex != _currentLoadingIndex) {
          _resumeEntryId = null;
          _resumePosition = null;
          await _playFromQueue(sourceIndex, playWhenReady: playWhenReady);
          return;
        }
      }
      if (_completionEventPending && _currentLoadingIndex >= 0) {
        final endedIndex = _queueIndexOfEntry(_completionEndedEntryId);
        if (endedIndex != -1 && endedIndex != _currentLoadingIndex) {
          // Replaying the ended song replaces its automatic advance,
          // however slow the next song's load is: loading the ended
          // song again is the manual choice that owns the player now.
          _resumeEntryId = null;
          _resumePosition = null;
          await _playFromQueue(endedIndex, playWhenReady: playWhenReady);
          return;
        }
      }
      if (_currentLoadingIndex >= 0) {
        // Replay of the song on screen while it loads: it lands as
        // chosen here, and seeking would restart the hidden song
        // before it instead. Once its source has swapped in, the
        // seek below restarts it for real.
        _retireCompletionAdvance();
        _armReplayCompletionSuppression();
        _queuePlayWhenReady = playWhenReady;
        _resumeEntryId = null;
        _resumePosition = null;
        if (!_playerSourceMatchesCurrentSong()) {
          _updatePlaybackState();
          return;
        }
      } else {
        if (_completionEventPending) {
          // The advance has not started, or already failed: either
          // way this replay is the latest choice and replaces it.
          _retireCompletionAdvance();
          _completionEventGeneration++;
        }
        _armReplayCompletionSuppression();
        _queuePlayWhenReady = playWhenReady;
      }
    }
    if (_reloadOnPlay ||
        _resumeEntryId != null ||
        audioPlayer.audioSource == null) {
      _reloadOnPlay = false;
      _resumeEntryId = null;
      _resumePosition = null;
      if (_hasCurrentQueueIndex) {
        await _playFromQueue(
          _currentQueueIndex,
          playWhenReady: playWhenReady,
          completionAdvance: completionAdvance,
          automaticAdvance: completionAdvance,
        );
      }
      return;
    }
    if (completionAdvance) _completionHandlerLoadStarted = true;
    final transition = _songTransitionCounter;
    try {
      listeningStatsService.finishListeningSession(
        countCurrentTick: true,
        wasPlaying: audioPlayer.playing,
      );
      // No index while the first clip plays: on the desktop naming it
      // reloads the entry in mpv and the bar flashes the old position.
      await audioPlayer.seek(
        Duration.zero,
        index: audioPlayer.currentIndex == 0 ? null : 0,
      );
      if (transition != _songTransitionCounter) return;
      // The latest play/pause choice wins over the state the seek
      // found: a replay after a pause plays, a pause during the
      // seek stays paused.
      if (_queuePlayWhenReady &&
          _loadingPlaybackRequest == _playbackRequest &&
          !CastManager.hasActiveSession) {
        unawaited(
          audioPlayer.play().catchError((Object e, StackTrace stackTrace) {
            logger.log(
              'Error starting playback',
              error: e,
              stackTrace: stackTrace,
            );
          }),
        );
      } else if (!_queuePlayWhenReady ||
          _loadingPlaybackRequest != _playbackRequest) {
        unawaited(
          audioPlayer.pause().catchError((Object e, StackTrace stackTrace) {
            logger.log(
              'Error pausing playback',
              error: e,
              stackTrace: stackTrace,
            );
          }),
        );
      }
      _updatePlaybackState();
      final song = _playingSongForStats;
      if (song != null) {
        listeningStatsService.startListeningSession(
          song,
          duration: _listeningSessionDuration(song),
          segmented: _currentPlayerSourceIsClipped(),
          isPlaying:
              audioPlayer.playing &&
              audioPlayer.processingState == ProcessingState.ready,
        );
        unawaited(updateRecentlyPlayed(song['ytid'], songFallback: song));
      }
    } catch (e, stackTrace) {
      logger.log('Error playing again', error: e, stackTrace: stackTrace);
    }
  }

  void _enableShuffle(
    List<Map> unplayedManualSongs,
    Set<String> manualSongIds,
  ) {
    _originalQueueList
      ..clear()
      ..addAll(cloneMaps(_queueList));
    _rebuildOriginalQueueEntryIndex();

    _shuffleQueueList(unplayedManualSongs, manualSongIds);
  }

  /// Shuffles the whole queue, keeping the current song first and any
  /// unplayed manually added songs right after it.
  void _shuffleQueueList(
    List<Map> unplayedManualSongs,
    Set<String> manualSongIds,
  ) {
    final currentSong = _queueList[_currentQueueIndex];
    final loadingEntryId = _loadingEntryId;
    final shuffledQueue = shuffleQueueOrder(
      songs: _queueList,
      currentSong: currentSong,
      unplayedManualSongs: unplayedManualSongs,
      manualSongIds: manualSongIds,
      queueEntryIds: _queueEntryIds,
    );
    _queueList
      ..clear()
      ..addAll(shuffledQueue.songs);
    _currentQueueIndex = shuffledQueue.currentIndex;
    _followLoadingEntry(loadingEntryId);
    _updateQueueMediaItems();
  }

  void _disableShuffle(
    List<Map> unplayedManualSongs,
    Set<String> manualSongIds,
  ) {
    if (_originalQueueList.isEmpty ||
        _currentQueueIndex < 0 ||
        _currentQueueIndex >= _queueList.length)
      return;

    final currentSong = _queueList[_currentQueueIndex];
    final loadingEntryId = _loadingEntryId;
    final restoredQueue = restoreQueueOrder(
      originalSongs: _originalQueueList,
      currentSongs: _queueList,
      currentSong: currentSong,
      unplayedManualSongs: unplayedManualSongs,
      manualSongIds: manualSongIds,
      queueEntryIds: _queueEntryIds,
    );
    _queueList
      ..clear()
      ..addAll(restoredQueue.songs);
    _currentQueueIndex = restoredQueue.currentIndex;
    _followLoadingEntry(loadingEntryId);

    _originalQueueList.clear();
    _originalQueueEntriesById.clear();
    _updateQueueMediaItems();
  }

  /// Reshuffles the queue on every call. Leaves the saved original order
  /// untouched so turning shuffle mode off still restores it.
  Future<void> shuffleQueue() async {
    try {
      if (_queueList.length < 2 ||
          _currentQueueIndex < 0 ||
          _currentQueueIndex >= _queueList.length) {
        return;
      }

      _hydrateQueueEntryIds();
      final unplayedManualSongs = _getUnplayedManualSongs();
      final manualSongIds = unplayedManualSongs
          .map(_queueEntryIds.ensureId)
          .toSet();
      _shuffleQueueList(unplayedManualSongs, manualSongIds);

      _cleanupOldPreloadedSongs();
      _preloadUpcomingSongs();
      _updatePlaybackState(force: true);
    } catch (e, stackTrace) {
      logger.log('Error shuffling queue', error: e, stackTrace: stackTrace);
    }
  }

  @override
  Future<void> setShuffleMode(AudioServiceShuffleMode shuffleMode) async {
    try {
      final shuffleEnabled = shuffleMode != AudioServiceShuffleMode.none;
      final wasShuffled = shuffleNotifier.value;

      shuffleNotifier.value = shuffleEnabled;
      unawaited(Hive.box('settings').put('shuffleEnabled', shuffleEnabled));
      // Never the player's shuffle: it would shuffle one song's clips.
      await audioPlayer.setShuffleModeEnabled(false);

      if (_queueList.isEmpty) return;

      // Can't shuffle if current queue index is invalid
      if (!_hasCurrentQueueIndex) return;

      if (shuffleEnabled != wasShuffled) {
        _hydrateQueueEntryIds();
        final (unplayedManualSongs, manualSongIds) = _getManualSongData();

        if (shuffleEnabled) {
          _enableShuffle(unplayedManualSongs, manualSongIds);
        } else {
          _disableShuffle(unplayedManualSongs, manualSongIds);
        }
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error setting shuffle mode',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  (List<Map>, Set<String>) _getManualSongData() {
    final unplayedManualSongs = _getUnplayedManualSongs();
    final manualSongIds = unplayedManualSongs
        .map(_queueEntryIds.ensureId)
        .toSet();
    return (unplayedManualSongs, manualSongIds);
  }

  @override
  Future<void> setRepeatMode(AudioServiceRepeatMode repeatMode) async {
    try {
      repeatNotifier.value = repeatMode;
      unawaited(Hive.box('settings').put('repeatMode', repeatMode.index));

      // Always set loop mode to off - we handle all repeating through _handleSongCompletion
      // This ensures ProcessingState.completed is always fired for proper song transitions
      await audioPlayer.setLoopMode(LoopMode.off);
      await CastManager.activeSession?.setConnectPlaybackOptions(
        repeat: repeatMode,
      );
    } catch (e, stackTrace) {
      logger.log('Error setting repeat mode', error: e, stackTrace: stackTrace);
    }
  }

  Future<void> setSleepTimer(Duration duration) async {
    final command = ++_sleepTimerCommand;
    await _sleepTimer.start(duration);
    if (command != _sleepTimerCommand) return;
    sleepTimerExpired = false;
    sleepTimerEndOfSong = false;
    sleepTimerNotifier.value = duration;
    await CastManager.activeSession?.setConnectSleepAtTrackEnd(false);
  }

  Future<void> cancelSleepTimer() async {
    final command = ++_sleepTimerCommand;
    await _sleepTimer.cancel();
    if (command != _sleepTimerCommand) return;
    sleepTimerExpired = false;
    sleepTimerEndOfSong = false;
    sleepTimerNotifier.value = null;
    await CastManager.activeSession?.setConnectSleepAtTrackEnd(false);
  }

  Future<void> setSleepTimerEndOfSong() async {
    final command = ++_sleepTimerCommand;
    await _sleepTimer.cancel();
    if (command != _sleepTimerCommand) return;
    sleepTimerExpired = false;
    sleepTimerEndOfSong = true;
    sleepTimerNotifier.value = const Duration(milliseconds: -1);
    await CastManager.activeSession?.setConnectSleepAtTrackEnd(true);
  }

  @override
  Future<void> customAction(String name, [Map<String, dynamic>? extras]) async {
    try {
      switch (name) {
        case _likeAction:
          await _toggleCurrentSongLike();
          break;
        case _shuffleAction:
          if (!_playsRadio) {
            await setShuffleMode(
              shuffleNotifier.value
                  ? AudioServiceShuffleMode.none
                  : AudioServiceShuffleMode.all,
            );
          }
          break;
        case _repeatAction:
          if (!_playsRadio) await _cycleRepeatMode();
          break;
        case 'clearQueue':
          clearQueue();
          break;
        case 'addToQueue':
          if (extras?['song'] != null) {
            await addToQueue(
              extras!['song'] as Map,
              playNext: extras['playNext'] ?? false,
            );
          }
          break;
        case 'removeFromQueue':
          if (extras?['index'] != null) {
            await removeFromQueue(extras!['index'] as int);
          }
          break;
        case 'reorderQueue':
          if (extras?['oldIndex'] != null && extras?['newIndex'] != null) {
            await reorderQueue(
              extras!['oldIndex'] as int,
              extras['newIndex'] as int,
            );
          }
          break;
        default:
          await super.customAction(name, extras);
      }
    } catch (e, stackTrace) {
      logger.log(
        'Error in customAction: $name',
        error: e,
        stackTrace: stackTrace,
      );
    }
  }
}

class _PlaybackSource {
  const _PlaybackSource({
    required this.songUrl,
    required this.isOffline,
    this.headers,
  });

  final String songUrl;
  final bool isOffline;
  final Map<String, String>? headers;
}
