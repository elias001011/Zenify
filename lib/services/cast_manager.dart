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
import 'package:dart_cast/dart_cast.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_multicast_lock/flutter_multicast_lock.dart';
import 'package:musify/constants/clients.dart' show streamPlaybackHeaders;
import 'package:musify/main.dart' show audioHandler, logger;
import 'package:musify/services/common_services.dart';
import 'package:musify/services/local_files_service.dart';
import 'package:musify/services/settings_manager.dart'
    show offlineMode, repeatNotifier;
import 'package:musify/utilities/platform_utils.dart';

/// Whether this platform can find and cast to devices on the network.
bool get supportsCasting => isAndroidPlatform || isDesktopPlatform;

/// Result of trying to connect to a cast device.
enum CastConnectResult { connected, failed, cancelled }

/// Sends the song that is playing to a Chromecast or DLNA device (a TV, a
/// speaker) on the same network, and drives it from here. The audio is not
/// changed: Zenify keeps playing as it always did, and only stops its own
/// output while a device has the song.
///
/// Completely optional: nothing is instantiated, opened or subscribed until
/// the user opens the cast dialog, and discovery/service resources are torn
/// down as soon as scanning and casting end.
///
/// Lite on purpose: one song at a time follows the player, and the device is
/// driven from the cast dialog. The player's own bar does not follow the
/// device yet.
class CastManager {
  CastManager._() {
    offlineMode.addListener(_onOfflineModeChanged);
  }

  void _onOfflineModeChanged() {
    if (!offlineMode.value) return;
    cancelConnect();
    unawaited(stopScan());
    if (isCasting || _session != null) {
      unawaited(disconnect());
    }
  }

  static CastManager? _instance;

  /// The lazily created manager. Callers that only check whether a cast is
  /// active should use [activeDevice] or [hasActiveSession] so unused casting
  /// allocates nothing.
  static CastManager get instance => _instance ??= CastManager._();

  /// Active cast device, readable without instantiating [CastManager].
  static final ValueNotifier<CastDevice?> _activeDevice = ValueNotifier(null);

  /// Listenable active device for UI buttons without waking the manager.
  static ValueListenable<CastDevice?> get activeDevice => _activeDevice;

  /// Whether a cast session is currently active, without waking the manager.
  static bool get hasActiveSession => _activeDevice.value != null;

  /// Whether the active cast session is idle (e.g. finished a track).
  static bool get isActiveSessionIdle =>
      hasActiveSession && _instance?.state.value == SessionState.idle;

  /// Devices found by the last [scan].
  final ValueNotifier<List<CastDevice>> devices = ValueNotifier(const []);
  final ValueNotifier<bool> scanning = ValueNotifier(false);

  /// The device being connected to, before it answers.
  final ValueNotifier<CastDevice?> connecting = ValueNotifier(null);

  /// The device that has the song, or null.
  ValueNotifier<CastDevice?> get active => _activeDevice;

  /// What the device is doing; null with no device.
  final ValueNotifier<SessionState?> state = ValueNotifier(null);
  final ValueNotifier<Duration> position = ValueNotifier(Duration.zero);
  final ValueNotifier<Duration> duration = ValueNotifier(Duration.zero);

  bool get isCasting => active.value != null;

  CastService? _service;

  CastService _ensureService() => _service ??= CastService(
    discoveryProviders: [
      ChromecastDiscoveryProvider(),
      DlnaDiscoveryProvider(),
    ],
    sessionFactory: _sessionFor,
  );

  void _disposeServiceIfIdle() {
    if (scanning.value ||
        _session != null ||
        connecting.value != null ||
        _connectInFlight > 0) {
      return;
    }
    final service = _service;
    _service = null;
    if (service != null) {
      try {
        service.dispose();
      } catch (_) {
        // Already disposed.
      }
    }
  }

  static CastSession _sessionFor(CastDevice device) {
    return switch (device.protocol) {
      CastProtocol.chromecast => ChromecastSession(device: device),
      CastProtocol.dlna => DlnaSession.fromDevice(device),
      _ => throw UnsupportedError('${device.protocol} is not supported'),
    };
  }

  /// HTTP headers to inject through dart_cast's proxy for remote URLs.
  /// YouTube's googlevideo.com URLs require the client User-Agent that minted
  /// them, otherwise receivers often get HTTP 403.
  @visibleForTesting
  static Map<String, String>? headersForStreamUrl(String url, String songId) {
    final host = Uri.tryParse(url)?.host ?? '';
    if (!host.endsWith('googlevideo.com')) return null;
    final headers = streamPlaybackHeaders(songId);
    return headers.isEmpty ? null : headers;
  }

  /// Picks the closest [CastMediaType] supported by `dart_cast` for
  /// [pathOrUrl] (file path or stream URL).
  @visibleForTesting
  static CastMediaType mediaTypeFor(String pathOrUrl) {
    final lower = pathOrUrl.toLowerCase();
    final isHttp = lower.startsWith('http://') || lower.startsWith('https://');
    final uri = isHttp ? Uri.tryParse(pathOrUrl) : null;
    final path = (uri?.path ?? pathOrUrl).toLowerCase();
    final mime = uri?.queryParameters['mime']?.toLowerCase() ?? '';
    if (path.endsWith('.m3u8') || mime.contains('mpegurl')) {
      return CastMediaType.hls;
    }
    if (path.endsWith('.mkv') ||
        path.endsWith('.webm') ||
        mime.contains('webm') ||
        mime.contains('matroska')) {
      return CastMediaType.mkv;
    }
    if (path.endsWith('.ts') || path.endsWith('.m2ts')) {
      return CastMediaType.mpegTs;
    }
    return CastMediaType.mp4;
  }

  /// Whether a local `playing == true` event should toggle the cast device
  /// instead of merely muting local playback during a track handoff.
  @visibleForTesting
  static bool shouldToggleCastOnLocalPlay({
    required bool isCasting,
    required bool loadingMedia,
    required bool switchingItem,
    required String? castId,
    required String? currentItemId,
    required bool suppressedForHandoff,
  }) =>
      isCasting &&
      !loadingMedia &&
      !switchingItem &&
      !suppressedForHandoff &&
      castId != null &&
      castId == currentItemId;

  /// Whether a cast state transition represents natural track completion.
  @visibleForTesting
  static bool isNaturalTrackEnd({
    required SessionState? before,
    required SessionState next,
    required bool loadingMedia,
    required bool switchingItem,
  }) =>
      !loadingMedia &&
      !switchingItem &&
      next == SessionState.idle &&
      (before == SessionState.playing || before == SessionState.buffering);

  FlutterMulticastLock? _multicastLock;
  bool _holdsMulticastLock = false;

  CastSession? _session;
  // Cancelled in [stopScan], through a local that is cleared first.
  // ignore: cancel_subscriptions
  StreamSubscription<List<CastDevice>>? _scanSubscription;
  StreamSubscription<SessionState>? _stateSubscription;
  StreamSubscription<Duration>? _positionSubscription;
  StreamSubscription<Duration>? _durationSubscription;
  StreamSubscription<MediaItem?>? _itemSubscription;
  StreamSubscription<bool>? _playingSubscription;
  StreamSubscription<AudioProcessingState>? _processingSubscription;
  SessionState? _previousState;
  String? _castId;
  String? _suppressNextLocalPlayId;
  DateTime? _suppressNextLocalPlayUntil;
  bool _loadingMedia = false;
  bool _switchingItem = false;
  bool _autoAdvanceInFlight = false;
  int _connectInFlight = 0;
  int _generation = 0;
  int _scanGeneration = 0;
  int _loadGeneration = 0;
  int _switchGeneration = 0;

  static const _handoffSuppressWindow = Duration(seconds: 5);
  static const _connectTimeout = Duration(seconds: 15);
  static const _loadMediaTimeout = Duration(seconds: 15);

  /// Looks for devices for ten seconds. Scanning again replaces the list.
  Future<void> scan() async {
    await stopScan();
    if (offlineMode.value) return;
    final scanGen = ++_scanGeneration;
    devices.value = const [];
    scanning.value = true;
    await _acquireMulticastLock();
    if (scanGen != _scanGeneration || offlineMode.value) {
      if (!scanning.value) {
        await _releaseMulticastLock();
        _disposeServiceIfIdle();
      }
      return;
    }
    try {
      final service = _ensureService();
      _scanSubscription = service.startDiscovery().listen(
        (found) {
          if (scanGen != _scanGeneration) return;
          devices.value = List.unmodifiable(found);
        },
        onDone: () {
          if (scanGen != _scanGeneration) return;
          _scanSubscription = null;
          scanning.value = false;
          unawaited(_finishScanCleanup());
        },
        onError: (Object error, StackTrace stackTrace) {
          if (scanGen != _scanGeneration) return;
          logger.log(
            'Looking for cast devices failed',
            error: error,
            stackTrace: stackTrace,
          );
          _scanSubscription = null;
          _service?.stopDiscovery();
          scanning.value = false;
          unawaited(_finishScanCleanup());
        },
      );
    } catch (e, stackTrace) {
      logger.log(
        'Looking for cast devices failed',
        error: e,
        stackTrace: stackTrace,
      );
      _scanSubscription = null;
      scanning.value = false;
      await _finishScanCleanup();
    }
  }

  Future<void> stopScan() async {
    _scanGeneration++;
    final subscription = _scanSubscription;
    _scanSubscription = null;
    await subscription?.cancel();
    if (scanning.value) _service?.stopDiscovery();
    scanning.value = false;
    await _finishScanCleanup();
  }

  Future<void> _finishScanCleanup() async {
    await _releaseMulticastLock();
    _disposeServiceIfIdle();
  }

  Future<void> _acquireMulticastLock() async {
    if (!isAndroidPlatform || _holdsMulticastLock) return;
    try {
      _multicastLock ??= FlutterMulticastLock();
      await _multicastLock!.acquireMulticastLock();
      _holdsMulticastLock = true;
    } catch (e) {
      logger.log('Could not acquire cast multicast lock: $e');
    }
  }

  Future<void> _releaseMulticastLock() async {
    if (!_holdsMulticastLock) return;
    _holdsMulticastLock = false;
    try {
      await _multicastLock?.releaseMulticastLock();
    } catch (_) {
      // The lock may already have been released.
    }
  }

  /// Connects to [device] and hands it the song that is playing.
  Future<CastConnectResult> connect(CastDevice device) async {
    if (offlineMode.value || connecting.value != null) {
      return CastConnectResult.cancelled;
    }
    final generation = ++_generation;
    _connectInFlight++;
    connecting.value = device;
    try {
      await stopScan();
      if (generation != _generation || offlineMode.value) {
        return CastConnectResult.cancelled;
      }
      await _release(resume: false, disposeIfIdle: false);
      if (generation != _generation || offlineMode.value) {
        return CastConnectResult.cancelled;
      }
      final session = await _ensureService()
          .connect(device)
          .timeout(_connectTimeout);
      if (generation != _generation || offlineMode.value) {
        unawaited(session.disconnect());
        return CastConnectResult.cancelled;
      }
      _session = session;
      active.value = device;
      state.value = session.state;
      _previousState = state.value;
      _listen(session);
      if (await castCurrent()) {
        if (generation == _generation && !offlineMode.value) {
          return CastConnectResult.connected;
        }
        if (identical(_session, session)) {
          await _release(resume: false);
        }
        return CastConnectResult.cancelled;
      }
      if (generation != _generation || offlineMode.value) {
        if (identical(_session, session)) {
          await _release(resume: false);
        }
        return CastConnectResult.cancelled;
      }
      await disconnect();
      return CastConnectResult.failed;
    } catch (e, stackTrace) {
      logger.log(
        'Connecting to ${device.name} failed',
        error: e,
        stackTrace: stackTrace,
      );
      if (generation == _generation) {
        await _release(resume: false);
        return CastConnectResult.failed;
      }
      return CastConnectResult.cancelled;
    } finally {
      _connectInFlight--;
      if (generation == _generation) {
        connecting.value = null;
      }
      _disposeServiceIfIdle();
    }
  }

  /// Cancels an in-flight [connect] attempt (e.g. when the dialog closes).
  void cancelConnect() {
    if (connecting.value == null) return;
    _generation++;
    connecting.value = null;
    if (_session != null) {
      unawaited(_release(resume: false));
    } else {
      _disposeServiceIfIdle();
    }
  }

  /// Sends the song that is playing to the device, from where it is.
  Future<bool> castCurrent({Duration? from}) async {
    final session = _session;
    final item = audioHandler.mediaItem.value;
    if (session == null || item == null) return false;
    final id = item.extras?['ytid']?.toString() ?? '';
    // A radio station is a stream with no end to seek: not sent yet.
    if (id.isEmpty || item.extras?['isLive'] == true) return false;
    final loadGen = ++_loadGeneration;
    _loadingMedia = true;
    try {
      final start = from ?? audioHandler.audioPlayer.position;
      final media = await _mediaFor(item, id, start);
      if (!identical(session, _session) || loadGen != _loadGeneration) {
        return false;
      }
      if (media == null) {
        _castId = null;
        return false;
      }
      position.value = start;
      duration.value = item.duration ?? Duration.zero;
      _castId = id;
      // Zenify's own output stops, so the song is not heard twice.
      await audioHandler.pause();
      if (!identical(session, _session) || loadGen != _loadGeneration) {
        return false;
      }
      await session.loadMedia(media).timeout(_loadMediaTimeout);
      return true;
    } catch (e, stackTrace) {
      if (loadGen == _loadGeneration) _castId = null;
      logger.log('Casting $id failed', error: e, stackTrace: stackTrace);
      return false;
    } finally {
      if (loadGen == _loadGeneration) _loadingMedia = false;
    }
  }

  Future<CastMedia?> _mediaFor(
    MediaItem item,
    String id,
    Duration start,
  ) async {
    if (offlineMode.value) return null;
    final art = item.artUri?.toString();
    final image = art != null && art.startsWith('http') ? art : null;
    final artist = item.artist;
    final title = artist == null || artist.isEmpty
        ? item.title
        : '$artist - ${item.title}';

    // A downloaded song or a local file is served by the device's own proxy.
    final path = _storedPath(id);
    if (path != null && await File(path).exists()) {
      return CastMedia.file(
        filePath: path,
        type: mediaTypeFor(path),
        title: title,
        imageUrl: image,
        startPosition: start,
        duration: item.duration,
      );
    }
    if (isLocalSongId(id) || offlineMode.value) return null;
    final preferMuxed = active.value?.protocol == CastProtocol.dlna;
    final url = await fetchCastStreamUrl(id, preferMuxed: preferMuxed);
    if (url == null || url.isEmpty) return null;
    final headers = headersForStreamUrl(url, id);
    return CastMedia(
      url: url,
      type: mediaTypeFor(url),
      httpHeaders: headers ?? const {},
      title: title,
      imageUrl: image,
      startPosition: start,
      duration: item.duration,
    );
  }

  /// The file a song plays from without the network: a local file's copy, or
  /// the download.
  String? _storedPath(String id) {
    if (isLocalSongId(id)) return localFileCopyPath(id);
    for (final song in userOfflineSongs.value) {
      if (song is Map && song['ytid']?.toString() == id) {
        return song['audioPath']?.toString();
      }
    }
    return null;
  }

  void _listen(CastSession session) {
    _stateSubscription = session.stateStream.listen(_onState);
    _positionSubscription = session.positionStream.listen(
      (value) => position.value = value,
    );
    _durationSubscription = session.durationStream.listen(
      (value) => duration.value = value,
    );
    // A song picked in Zenify while a device plays goes to the device.
    // Both streams replay what they hold now, which is not a change.
    _itemSubscription = audioHandler.mediaItem.skip(1).listen(_onItem);
    // The play button of the player, the notification or a headset: it drives
    // the device, not Zenify's own, silent output.
    _playingSubscription = audioHandler.playbackState
        .map((playback) => playback.playing)
        .distinct()
        .skip(1)
        .listen(_onLocalPlaying);
    // Stopping playback from the notification or headset releases the device.
    _processingSubscription = audioHandler.playbackState
        .map((playback) => playback.processingState)
        .distinct()
        .skip(1)
        .listen(_onLocalProcessingState);
  }

  void _onState(SessionState next) {
    final before = _previousState;
    _previousState = next;
    state.value = next;
    if (next == SessionState.disconnected) {
      // The device left, or somebody else took it.
      unawaited(_release(resume: true));
      return;
    }
    if (!isNaturalTrackEnd(
      before: before,
      next: next,
      loadingMedia: _loadingMedia,
      switchingItem: _switchingItem,
    )) {
      return;
    }
    if (audioHandler.sleepTimerEndOfSong) {
      unawaited(audioHandler.cancelSleepTimer());
      unawaited(disconnect());
      return;
    }
    if (repeatNotifier.value == AudioServiceRepeatMode.one) {
      unawaited(castCurrent(from: Duration.zero));
      return;
    }
    final previousId = _castId;
    _autoAdvanceInFlight = true;
    unawaited(
      audioHandler
          .skipToNext(playWhenReady: false)
          .catchError((Object _) {})
          .whenComplete(() {
            final currentId = audioHandler.mediaItem.value?.extras?['ytid']
                ?.toString();
            if (currentId == previousId) {
              _autoAdvanceInFlight = false;
            }
          }),
    );
  }

  void _onItem(MediaItem? item) {
    if (!isCasting || item == null) return;
    // Radio streams cannot be cast yet: release the cast session so the
    // station plays locally instead of fighting with the TV.
    if (item.extras?['isLive'] == true) {
      unawaited(_release(resume: false));
      return;
    }
    final id = item.extras?['ytid']?.toString();
    if (id == null || id.isEmpty || id == _castId) return;
    final switchGen = ++_switchGeneration;
    _switchingItem = true;
    // Only manual track picks start local playback and need handoff
    // suppression; auto-advance uses `playWhenReady: false`, so suppressing
    // would swallow the user's first manual play/pause tap.
    final wasAutoAdvance = _autoAdvanceInFlight;
    _autoAdvanceInFlight = false;
    if (wasAutoAdvance) {
      _suppressNextLocalPlayId = null;
      _suppressNextLocalPlayUntil = null;
    } else {
      _suppressNextLocalPlayId = id;
      _suppressNextLocalPlayUntil = DateTime.now().add(_handoffSuppressWindow);
    }
    unawaited(audioHandler.pause());
    unawaited(
      castCurrent(from: Duration.zero)
          .then((sent) {
            if (!sent) {
              logger.log('Could not follow the player to a cast device');
            }
          })
          .whenComplete(() {
            if (switchGen == _switchGeneration) _switchingItem = false;
          }),
    );
  }

  void _onLocalPlaying(bool playing) {
    if (!playing || !isCasting) return;
    // Local playback stays silent while casting.
    unawaited(audioHandler.pause());
    final currentId = audioHandler.mediaItem.value?.extras?['ytid']?.toString();
    final until = _suppressNextLocalPlayUntil;
    final suppressed =
        currentId != null &&
        currentId == _suppressNextLocalPlayId &&
        until != null &&
        DateTime.now().isBefore(until);
    if (suppressed) {
      _suppressNextLocalPlayId = null;
      _suppressNextLocalPlayUntil = null;
    }
    if (!shouldToggleCastOnLocalPlay(
      isCasting: isCasting,
      loadingMedia: _loadingMedia,
      switchingItem: _switchingItem,
      castId: _castId,
      currentItemId: currentId,
      suppressedForHandoff: suppressed,
    )) {
      return;
    }
    unawaited(togglePlay());
  }

  void _onLocalProcessingState(AudioProcessingState processing) {
    if (!isCasting || _loadingMedia || _switchingItem) return;
    if (processing == AudioProcessingState.idle &&
        audioHandler.mediaItem.value == null) {
      unawaited(_release(resume: false));
    }
  }

  Future<void> togglePlay() async {
    final session = _session;
    if (session == null) return;
    try {
      if (state.value == SessionState.playing ||
          state.value == SessionState.buffering) {
        await session.pause();
      } else {
        await session.play();
      }
    } catch (e, stackTrace) {
      logger.log('Cast play/pause failed', error: e, stackTrace: stackTrace);
    }
  }

  Future<void> seek(Duration to) async {
    try {
      await _session?.seek(to);
    } catch (e, stackTrace) {
      logger.log('Cast seek failed', error: e, stackTrace: stackTrace);
    }
  }

  /// Stops casting. The song stays where the device left it, paused in
  /// Zenify, to go on from there.
  Future<void> disconnect() async {
    _generation++;
    connecting.value = null;
    await _release(resume: true);
  }

  Future<void> _release({
    required bool resume,
    bool disposeIfIdle = true,
  }) async {
    final session = _session;
    final left = position.value;
    _session = null;
    _castId = null;
    _previousState = null;
    _suppressNextLocalPlayId = null;
    _suppressNextLocalPlayUntil = null;
    _loadingMedia = false;
    _switchingItem = false;
    _autoAdvanceInFlight = false;
    _loadGeneration++;
    _switchGeneration++;
    await _stateSubscription?.cancel();
    await _positionSubscription?.cancel();
    await _durationSubscription?.cancel();
    await _itemSubscription?.cancel();
    await _playingSubscription?.cancel();
    await _processingSubscription?.cancel();
    _stateSubscription = null;
    _positionSubscription = null;
    _durationSubscription = null;
    _itemSubscription = null;
    _playingSubscription = null;
    _processingSubscription = null;
    final wasCasting = active.value != null;
    active.value = null;
    state.value = null;
    position.value = Duration.zero;
    duration.value = Duration.zero;
    if (session != null) {
      try {
        await session.disconnect();
      } catch (e, stackTrace) {
        logger.log(
          'Disconnecting from the cast device failed',
          error: e,
          stackTrace: stackTrace,
        );
      }
    }
    if (disposeIfIdle) _disposeServiceIfIdle();
    final isLive = audioHandler.mediaItem.value?.extras?['isLive'] == true;
    if (resume && wasCasting && !isLive && left > Duration.zero) {
      try {
        await audioHandler.seek(left);
      } catch (_) {
        // The song stays where it was.
      }
    }
  }
}
