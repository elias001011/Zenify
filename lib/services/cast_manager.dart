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
/// One song at a time follows the player. The cast dialog and system media
/// controls can drive the remote player.
class CastManager {
  CastManager._() {
    offlineMode.addListener(_onOfflineModeChanged);
  }

  void _onOfflineModeChanged() {
    if (!offlineMode.value) return;
    unawaited(stopScan());
    if (connecting.value != null || isCasting) {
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

  static CastManager? get activeSession => hasActiveSession ? _instance : null;

  /// Stop also cancels a device that has yet to finish connecting.
  static Future<void>? stopIfPresent() => _instance?._stopFromSystem();

  /// Whether the active receiver reached the end of the current track.
  static bool get activeTrackEnded =>
      hasActiveSession && _instance?._endedNaturally == true;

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
  bool get isPlaying =>
      state.value == SessionState.playing ||
      state.value == SessionState.buffering;
  AudioProcessingState get processingState => switch (state.value) {
    SessionState.buffering => AudioProcessingState.buffering,
    SessionState.connecting ||
    SessionState.connected ||
    SessionState.loading => AudioProcessingState.loading,
    _ when _loadingMedia => AudioProcessingState.loading,
    _ => AudioProcessingState.ready,
  };

  CastService? _discovery;

  CastService _ensureDiscovery() => _discovery ??= CastService(
    discoveryProviders: [
      ChromecastDiscoveryProvider(),
      DlnaDiscoveryProvider(),
    ],
  );

  Future<void> _disposeDiscovery() async {
    final discovery = _discovery;
    _discovery = null;
    try {
      await discovery?.dispose();
    } catch (error, stackTrace) {
      logger.log(
        'Could not dispose cast discovery',
        error: error,
        stackTrace: stackTrace,
      );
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
    if (host != 'googlevideo.com' && !host.endsWith('.googlevideo.com')) {
      return null;
    }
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

  /// Whether a cast state transition represents natural track completion.
  /// The receiver can report idle after a manual stop. Its last progress
  /// report can precede a true completion by a few seconds of polling.
  @visibleForTesting
  static bool isNaturalTrackEnd({
    required SessionState? before,
    required SessionState next,
    required bool loadingMedia,
    required bool switchingItem,
    Duration? lastProgress,
    Duration duration = Duration.zero,
  }) =>
      !loadingMedia &&
      !switchingItem &&
      next == SessionState.idle &&
      (before == SessionState.playing || before == SessionState.buffering) &&
      (lastProgress == null ||
          duration <= Duration.zero ||
          duration - lastProgress <= const Duration(seconds: 3));

  FlutterMulticastLock? _multicastLock;
  bool _holdsMulticastLock = false;
  Future<void> _multicastWork = Future.value();

  CastSession? _session;
  // Cancelled in [stopScan], through a local that is cleared first.
  // ignore: cancel_subscriptions
  StreamSubscription<List<CastDevice>>? _scanSubscription;
  List<StreamSubscription<dynamic>> _sessionSubscriptions = [];
  SessionState? _previousState;
  String? _requestedItemId;
  String? _loadedItemId;
  Duration? _lastProgress;
  bool _endedNaturally = false;
  bool _loadingMedia = false;
  bool _switchingItem = false;
  bool? _playWhenLoaded;
  Completer<void>? _cancelConnection;
  Future<void>? _sessionCleanup;
  Future<void>? _loadMediaTail;
  Future<bool>? _latestCast;
  int _generation = 0;
  int _scanGeneration = 0;
  int _loadGeneration = 0;
  int _switchGeneration = 0;

  static const _connectTimeout = Duration(seconds: 15);
  static const _loadMediaTimeout = Duration(seconds: 15);

  /// Looks for devices for ten seconds. Scanning again replaces the list.
  Future<void> scan() async {
    final stopped = stopScan();
    final scanGen = _scanGeneration;
    await stopped;
    if (scanGen != _scanGeneration || offlineMode.value) return;
    devices.value = const [];
    scanning.value = true;
    await _syncMulticastLock();
    if (scanGen != _scanGeneration || offlineMode.value) return;
    try {
      _scanSubscription = _ensureDiscovery().startDiscovery().listen(
        (found) {
          if (scanGen != _scanGeneration) return;
          devices.value = List.unmodifiable(found);
        },
        onDone: () {
          if (scanGen != _scanGeneration) return;
          unawaited(stopScan());
        },
        onError: (Object error, StackTrace stackTrace) {
          if (scanGen != _scanGeneration) return;
          logger.log(
            'Looking for cast devices failed',
            error: error,
            stackTrace: stackTrace,
          );
          unawaited(stopScan());
        },
      );
    } catch (e, stackTrace) {
      logger.log(
        'Looking for cast devices failed',
        error: e,
        stackTrace: stackTrace,
      );
      await stopScan();
    }
  }

  Future<void> stopScan() async {
    _scanGeneration++;
    final subscription = _scanSubscription;
    _scanSubscription = null;
    scanning.value = false;
    await Future.wait([
      if (subscription != null) subscription.cancel(),
      _disposeDiscovery(),
      _syncMulticastLock(),
    ]);
  }

  Future<void> _syncMulticastLock() {
    if (!isAndroidPlatform) return Future.value();
    return _multicastWork = _multicastWork.then((_) async {
      final shouldHold = scanning.value;
      if (shouldHold == _holdsMulticastLock) return;
      try {
        if (shouldHold) {
          _multicastLock ??= FlutterMulticastLock();
          await _multicastLock!.acquireMulticastLock();
        } else {
          await _multicastLock!.releaseMulticastLock();
        }
        _holdsMulticastLock = shouldHold;
      } catch (error, stackTrace) {
        logger.log(
          'Could not update cast multicast lock',
          error: error,
          stackTrace: stackTrace,
        );
      }
    });
  }

  /// Connects to [device] and hands it the song that is playing.
  Future<CastConnectResult> connect(CastDevice device) async {
    if (offlineMode.value || connecting.value != null) {
      return CastConnectResult.cancelled;
    }
    final generation = ++_generation;
    final cancelled = _cancelConnection = Completer<void>();
    connecting.value = device;
    CastSession? pendingSession;
    Future<void>? handshake;
    try {
      await stopScan();
      if (generation != _generation || offlineMode.value) {
        return CastConnectResult.cancelled;
      }
      await _release(resume: true, stopPlayback: true);
      if (generation != _generation || offlineMode.value) {
        return CastConnectResult.cancelled;
      }
      final session = pendingSession = _sessionFor(device);
      handshake = session.connect();
      final connected = await Future.any([
        handshake.then((_) => true),
        cancelled.future.then((_) => false),
      ]).timeout(_connectTimeout);
      if (!connected || generation != _generation || offlineMode.value) {
        return CastConnectResult.cancelled;
      }
      pendingSession = null;
      final start = audioHandler.currentPositionData.position;
      _session = session;
      active.value = device;
      state.value = session.state;
      _previousState = state.value;
      _listen(session);
      audioHandler.notifyCastPlaybackChanged();
      final sent = await Future.any([
        _waitForHandoff(session, castCurrent(from: start)),
        cancelled.future.then((_) => false),
      ]);
      if (generation != _generation || offlineMode.value) {
        if (identical(_session, session)) {
          await _release(resume: false);
        }
        return CastConnectResult.cancelled;
      }
      if (sent && identical(_session, session)) {
        return CastConnectResult.connected;
      }
      await _release(resume: false);
      return CastConnectResult.failed;
    } catch (e, stackTrace) {
      if (generation != _generation) return CastConnectResult.cancelled;
      logger.log(
        'Connecting to ${device.name} failed',
        error: e,
        stackTrace: stackTrace,
      );
      await _release(resume: false);
      return CastConnectResult.failed;
    } finally {
      if (pendingSession case final session?) {
        // The connection API cannot cancel a TLS handshake. This attempt owns
        // its session until that handshake settles, even if a retry is active.
        unawaited(
          (handshake ?? Future<void>.value())
              .then<void>((_) {}, onError: (Object _, StackTrace _) {})
              .then((_) => _closeSession(session)),
        );
      }
      if (identical(_cancelConnection, cancelled)) {
        _cancelConnection = null;
        connecting.value = null;
      }
    }
  }

  Future<bool> _waitForHandoff(
    CastSession session,
    Future<bool> pending,
  ) async {
    var sent = await pending;
    // A track selected during the initial handoff owns the connection.
    while (identical(_session, session)) {
      final next = _latestCast;
      if (next == null || identical(next, pending)) break;
      pending = next;
      sent = await pending;
    }
    return sent;
  }

  /// Cancels an in-flight [connect] attempt (e.g. when the dialog closes).
  void cancelConnect() {
    if (_cancelConnection == null) return;
    _invalidateConnection();
    unawaited(_release(resume: false, stopPlayback: true));
  }

  void _invalidateConnection() {
    ++_generation;
    _cancelConnection?.complete();
    _cancelConnection = null;
    connecting.value = null;
  }

  /// Sends the song that is playing to the device, from where it is.
  /// Serializes `loadMedia` calls per session so rapid track switches coalesce
  /// to the latest selection instead of being silently ignored by the receiver.
  Future<bool> castCurrent({Duration? from}) {
    final pending = _castCurrent(from: from);
    _latestCast = pending;
    return pending;
  }

  Future<bool> _castCurrent({Duration? from}) async {
    final session = _session;
    if (session == null) return false;
    final item = audioHandler.mediaItem.value;
    final id = item?.extras?['ytid']?.toString() ?? '';
    if (item == null || id.isEmpty || item.extras?['isLive'] == true) {
      return false;
    }
    final loadGen = ++_loadGeneration;
    _requestedItemId = item.id;
    _endedNaturally = false;
    _loadingMedia = true;
    audioHandler.notifyCastPlaybackChanged();
    try {
      // Wait for any in-flight `loadMedia` on the receiver before resolving
      // and sending the latest track.
      while (_loadMediaTail != null) {
        final tail = _loadMediaTail;
        await tail;
        if (!identical(session, _session) || loadGen != _loadGeneration) {
          return false;
        }
      }
      final start = from ?? audioHandler.audioPlayer.position;
      final media = await _mediaFor(item, id, start).timeout(_loadMediaTimeout);
      if (!identical(session, _session) || loadGen != _loadGeneration) {
        return false;
      }
      if (media == null) return false;
      _lastProgress = start > Duration.zero ? start : null;
      position.value = start;
      duration.value = item.duration ?? Duration.zero;
      // Zenify's own output stops, so the song is not heard twice.
      await audioHandler.pauseForCasting();
      if (!identical(session, _session) || loadGen != _loadGeneration) {
        return false;
      }
      final loadCompleter = Completer<void>();
      final loadFuture = loadCompleter.future;
      _loadMediaTail = loadFuture;
      try {
        await session.loadMedia(media).timeout(_loadMediaTimeout);
        if (!identical(session, _session) || loadGen != _loadGeneration) {
          return false;
        }
        _loadedItemId = item.id;
        if (_playWhenLoaded == false) {
          await session.pause().timeout(_loadMediaTimeout);
        }
        return true;
      } on TimeoutException {
        // The receiver may still be handling the timed-out request. Its next
        // load would be ignored by dart_cast until that original load ends.
        if (identical(session, _session)) {
          unawaited(_release(resume: false, stopPlayback: true));
        }
        rethrow;
      } finally {
        if (identical(_loadMediaTail, loadFuture)) _loadMediaTail = null;
        if (!loadCompleter.isCompleted) loadCompleter.complete();
      }
    } catch (e, stackTrace) {
      if (loadGen == _loadGeneration || e is TimeoutException) {
        logger.log('Casting failed', error: e, stackTrace: stackTrace);
      }
      return false;
    } finally {
      if (loadGen == _loadGeneration) {
        _loadingMedia = false;
        _playWhenLoaded = null;
        if (_loadedItemId != item.id) _requestedItemId = null;
        audioHandler.notifyCastPlaybackChanged();
      }
    }
  }

  Future<CastMedia?> _mediaFor(
    MediaItem item,
    String id,
    Duration start,
  ) async {
    if (offlineMode.value) return null;
    final art = item.artUri;
    final image = art?.scheme == 'http' || art?.scheme == 'https'
        ? art.toString()
        : null;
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
    return getOfflineSongByYtid(id)['audioPath']?.toString();
  }

  void _listen(CastSession session) {
    _sessionSubscriptions = [
      session.stateStream.listen(_onState),
      session.positionStream.listen((value) {
        // Receivers may reset their position to zero on stopping or ending.
        if (value > Duration.zero && !_loadingMedia) _lastProgress = value;
        if (position.value == value) return;
        position.value = value;
        audioHandler.notifyCastPlaybackChanged(positionOnly: true);
      }),
      session.durationStream.listen((value) {
        if (duration.value == value || value <= Duration.zero) return;
        duration.value = value;
        audioHandler.notifyCastPlaybackChanged(positionOnly: true);
      }),
      audioHandler.mediaItem.skip(1).listen((_) {
        _onItem(audioHandler.mediaItem.value);
      }),
    ];
  }

  void _onState(SessionState next) {
    final before = _previousState;
    _previousState = next;
    _endedNaturally = isNaturalTrackEnd(
      before: before,
      next: next,
      loadingMedia: _loadingMedia,
      switchingItem: _switchingItem,
      lastProgress: _lastProgress,
      duration: duration.value,
    );
    state.value = next;
    if (next == SessionState.disconnected) {
      // The device left, or somebody else took it.
      unawaited(_release(resume: true));
      return;
    }
    audioHandler.notifyCastPlaybackChanged();
    if (!_endedNaturally) return;
    if (audioHandler.sleepTimerEndOfSong) {
      unawaited(audioHandler.cancelSleepTimer());
      unawaited(disconnect());
      return;
    }
    if (repeatNotifier.value == AudioServiceRepeatMode.one) {
      unawaited(castCurrent(from: Duration.zero));
      return;
    }
    unawaited(audioHandler.skipToNext(playWhenReady: false));
  }

  void _onItem(MediaItem? item) {
    if (!isCasting) return;
    // Radio streams cannot be cast yet: release the cast session so the
    // station plays locally instead of fighting with the TV.
    if (item == null || item.extras?['isLive'] == true) {
      unawaited(_release(resume: false, stopPlayback: true));
      return;
    }
    if (item.id == _requestedItemId) return;
    final switchGen = ++_switchGeneration;
    _switchingItem = true;
    unawaited(
      castCurrent(from: Duration.zero)
          .then((sent) async {
            if (!sent && switchGen == _switchGeneration && isCasting) {
              logger.log('Could not follow the player to a cast device');
              await _release(resume: false, stopPlayback: true);
            }
          })
          .whenComplete(() {
            if (switchGen == _switchGeneration) _switchingItem = false;
          }),
    );
  }

  /// Stops remote playback and releases the cast session in response to an
  /// explicit system/notification Stop, preserving the local track for resume.
  Future<void>? _stopFromSystem() {
    if (connecting.value == null && _session == null) {
      return _sessionCleanup;
    }
    _invalidateConnection();
    return _release(resume: true, stopPlayback: true);
  }

  Future<void> togglePlay() => setPlaying(!isPlaying);

  Future<void> setPlaying(bool playing) async {
    final session = _session;
    if (session == null) return;
    if (_loadingMedia) {
      _playWhenLoaded = playing;
      return;
    }
    if (playing == isPlaying) return;
    try {
      if (playing) {
        if (state.value == SessionState.idle) {
          await castCurrent(from: Duration.zero);
        } else {
          await session.play();
        }
      } else {
        await session.pause();
      }
    } catch (e, stackTrace) {
      logger.log('Cast play/pause failed', error: e, stackTrace: stackTrace);
    }
  }

  Future<void> seek(Duration to) async {
    final session = _session;
    if (session == null || _loadingMedia) return;
    try {
      await session.seek(to);
      if (identical(session, _session) && !_loadingMedia) _lastProgress = to;
    } catch (e, stackTrace) {
      logger.log('Cast seek failed', error: e, stackTrace: stackTrace);
    }
  }

  /// Stops casting. The song stays where the device left it, paused in
  /// Zenify, to go on from there.
  Future<void> disconnect() {
    _invalidateConnection();
    return _release(resume: true, stopPlayback: true);
  }

  Future<void> _release({required bool resume, bool stopPlayback = false}) {
    final session = _session;
    if (session == null) return _sessionCleanup ?? Future.value();
    final generation = _generation;
    final left = position.value;
    final itemId = _loadedItemId;
    final subscriptions = _sessionSubscriptions;
    _session = null;
    _sessionSubscriptions = [];
    _latestCast = null;
    _loadMediaTail = null;
    _requestedItemId = null;
    _loadedItemId = null;
    _lastProgress = null;
    _endedNaturally = false;
    _previousState = null;
    _loadingMedia = false;
    _switchingItem = false;
    _playWhenLoaded = null;
    _loadGeneration++;
    _switchGeneration++;
    final cleanup = _sessionCleanup = () async {
      await Future.wait(
        subscriptions.map((subscription) => subscription.cancel()),
      );
      await _closeSession(session, stopPlayback: stopPlayback);
      if (resume &&
          generation == _generation &&
          itemId != null &&
          audioHandler.mediaItem.value?.id == itemId &&
          left > Duration.zero) {
        await audioHandler.seek(left);
      }
    }();
    active.value = null;
    state.value = null;
    position.value = Duration.zero;
    duration.value = Duration.zero;
    audioHandler.notifyCastPlaybackChanged();
    return cleanup.whenComplete(() {
      if (identical(_sessionCleanup, cleanup)) _sessionCleanup = null;
    });
  }

  Future<void> _closeSession(
    CastSession session, {
    bool stopPlayback = false,
  }) async {
    // DLNA disconnect already sends Stop. Chromecast disconnect closes the
    // sender connection, so it needs a separate Stop on explicit teardown.
    if (stopPlayback && session.device.protocol == CastProtocol.chromecast) {
      try {
        await session.stop();
      } catch (_) {
        // The receiver may not have loaded a track yet.
      }
    }
    try {
      await session.disconnect();
    } catch (error, stackTrace) {
      logger.log(
        'Disconnecting from the cast device failed',
        error: error,
        stackTrace: stackTrace,
      );
    } finally {
      session.dispose();
    }
  }
}
