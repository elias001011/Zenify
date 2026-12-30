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
import 'package:http/http.dart' as http;
import 'package:musify/main.dart' show audioHandler, logger;
import 'package:musify/services/common_services.dart';
import 'package:musify/services/lan_multicast_lock.dart';
import 'package:musify/services/local_files_service.dart';
import 'package:musify/services/offline_downloads_service.dart';
import 'package:musify/services/settings_manager.dart'
    show offlineMode, remoteControlEnabled, repeatNotifier;
import 'package:musify/services/zenify_connect_cast_session.dart';
import 'package:musify/services/zenify_connect_service.dart';
import 'package:musify/utilities/app_utils.dart' show skipBackRestartThreshold;
import 'package:musify/utilities/platform_utils.dart';

/// Whether this platform can find and cast to devices on the network.
bool get supportsCasting => isAndroidPlatform || isDesktopPlatform;

/// Result of trying to connect to a cast device.
enum CastConnectResult {
  connected,
  failed,
  cancelled,

  /// The other device runs a Zenify too old for Zenify Connect.
  peerTooOld,
}

/// A pending DLNA load can send Play after its SetAVTransportURI completes.
/// Keep that command from reaching the receiver after the session is detached.
class _DlnaCastHttpClient extends DlnaHttpClient {
  bool stopping = false;

  @override
  Future<String> sendAction(
    String controlUrl,
    String serviceType,
    String action,
    String body,
  ) async {
    if (stopping && action != 'Stop') {
      throw StateError('The DLNA session is stopping');
    }
    return super.sendAction(controlUrl, serviceType, action, body);
  }
}

/// Where playing the loaded Connect song started, in whole-song time,
/// so how much has played can be measured from there. SponsorBlock cuts
/// on the receiver's side, so a song with a cut at its start first
/// reports past the cut: that report is where playing started. A load
/// that takes over mid-song is the opposite: its first report is where
/// the takeover happened, and playing started long before it.
@visibleForTesting
class ConnectSongStart {
  String? _itemId;
  Duration? _baseline;

  /// The baseline for [itemId], or null while the receiver has not
  /// reported a position for it yet.
  Duration? baselineFor(String? itemId) =>
      itemId != null && itemId == _itemId ? _baseline : null;

  /// The controller loaded [itemId] at [start]; [firstReport] is the
  /// position the load's reply carried.
  void loaded(
    String itemId, {
    required Duration start,
    required Duration firstReport,
  }) {
    _itemId = itemId;
    // Well into the song, previous restarts it: measure from zero, not
    // from the takeover. Near the start, the first report is past any
    // cut at the beginning, which is where playing started.
    // A zero first report is the receiver still loading, not where
    // playing started: stay unsettled until it reports a position.
    _baseline = start >= skipBackRestartThreshold
        ? Duration.zero
        : firstReport > Duration.zero
        ? firstReport
        : null;
  }

  /// A position the receiver reported for [itemId]. A track it moved to
  /// itself starts at its first real report: while it loads it reports
  /// zero, and a song with a cut at its start then jumps past the cut,
  /// which is where playing started.
  void report(String? itemId, Duration value) {
    if (itemId == null || value <= Duration.zero) return;
    if (itemId != _itemId) {
      _itemId = itemId;
      _baseline = value;
    } else {
      _baseline ??= value;
    }
  }

  void clear() {
    _itemId = null;
    _baseline = null;
  }
}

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
    remoteControlEnabled.addListener(_onConnectSettingChanged);
  }

  void _onConnectSettingChanged() {
    if (!remoteControlEnabled.value &&
        (isZenifyConnect ||
            connecting.value?.id.startsWith('zenify-connect:') == true)) {
      unawaited(disconnect());
    }
  }

  void _onOfflineModeChanged() {
    if (!offlineMode.value) return;
    unawaited(stopScan());
    if (connecting.value != null || hasActiveSession) {
      unawaited(disconnect());
    }
  }

  static CastManager? _instance;

  /// The lazily created manager. Callers that only check whether a cast is
  /// active should use [activeDevice] or [hasActiveSession] so unused casting
  /// allocates nothing.
  static CastManager get instance => _instance ??= CastManager._();

  /// The device that has the song, or null. Readable and listenable
  /// without instantiating [CastManager], so unused casting allocates
  /// nothing.
  static final ValueNotifier<CastDevice?> activeDevice = ValueNotifier(null);

  /// Whether a cast session is currently active, without waking the manager.
  static bool get hasActiveSession => activeDevice.value != null;

  static CastManager? get activeSession => hasActiveSession ? _instance : null;

  /// A receiver must not relay playback into another cast session.
  static bool get hasOutgoingConnection =>
      hasActiveSession ||
      _instance?.connecting.value != null ||
      _instance?._sessionCleanup != null;

  static Future<void>? get pendingConnectCleanup => _instance?._connectCleanup;

  bool get isZenifyConnect => _session is ZenifyConnectCastSession;
  bool get supportsRemoteVolume =>
      isZenifyConnect && remoteVolume.value != null;

  double get playbackSpeed {
    final session = _session;
    return session is ZenifyConnectCastSession ? session.playbackSpeed : 1.0;
  }

  /// Stop also cancels a device that has yet to finish connecting.
  static Future<void>? stopIfPresent() => _instance?._stopFromSystem();

  /// A pause during the handshake reaches the local player, not this
  /// manager; a failed attempt must not undo it by resuming playback.
  static void noteConnectPause() {
    final manager = _instance;
    if (manager != null && manager.connecting.value != null) {
      manager._connectResumeLocal = false;
    }
  }

  /// Whether the active receiver reached the end of the current track.
  static bool get activeTrackEnded {
    final manager = activeSession;
    final session = manager?._session;
    return session is ZenifyConnectCastSession
        ? session.queueEnded
        : manager?._endedNaturally == true;
  }

  /// Devices found by the last [scan].
  final ValueNotifier<List<CastDevice>> devices = ValueNotifier(const []);
  final ValueNotifier<bool> scanning = ValueNotifier(false);

  /// The device being connected to, before it answers.
  final ValueNotifier<CastDevice?> connecting = ValueNotifier(null);

  /// What the device is doing; null with no device.
  final ValueNotifier<SessionState?> state = ValueNotifier(null);
  final ValueNotifier<Duration> position = ValueNotifier(Duration.zero);
  final ValueNotifier<Duration> duration = ValueNotifier(Duration.zero);
  final ValueNotifier<double?> remoteVolume = ValueNotifier(null);

  bool get isPlaying =>
      state.value == SessionState.playing ||
      state.value == SessionState.buffering;

  /// The receiver itself reports a pause, whoever asked for it: a load
  /// error's advance must not undo it by starting the next song there.
  bool get isPaused => state.value == SessionState.paused;

  /// Whether [position] belongs to the entry [itemId]. While the next
  /// song loads on the receiver, the position still describes the one
  /// before it.
  bool isPositionFor(String itemId) => _loadedItemId == itemId;

  /// Where playing the loaded Connect song started, or null before the
  /// receiver reports a position for it. See [ConnectSongStart].
  Duration? get connectSongStart => _connectStart.baselineFor(_loadedItemId);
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

  final _dlnaClients = Expando<_DlnaCastHttpClient>();

  CastSession _sessionFor(CastDevice device) {
    switch (device.protocol) {
      case CastProtocol.chromecast:
        return ChromecastSession(device: device);
      case CastProtocol.dlna:
        final client = _DlnaCastHttpClient();
        try {
          final session = DlnaSession.fromDevice(device, httpClient: client);
          _dlnaClients[session] = client;
          return session;
        } catch (_) {
          client.close();
          rethrow;
        }
      default:
        throw UnsupportedError('${device.protocol} is not supported');
    }
  }

  /// HTTP headers to inject through dart_cast's proxy for remote URLs.
  /// YouTube's googlevideo.com URLs require the client User-Agent that minted
  /// them, otherwise receivers often get HTTP 403.
  @visibleForTesting
  static Map<String, String>? headersForStreamUrl(
    String url,
    Map<String, String>? headers,
  ) {
    final host = Uri.tryParse(url)?.host ?? '';
    if (host != 'googlevideo.com' && !host.endsWith('.googlevideo.com')) {
      return null;
    }
    return headers == null || headers.isEmpty ? null : headers;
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

  /// The [CastMediaType] of the file at [path], from its first bytes
  /// where they name the container: a download is saved as `.m4a`
  /// whatever was picked, and the high-quality pick is usually
  /// WebM/Opus, so its name cannot be trusted to say what the receiver
  /// is being handed. Anything unrecognized keeps the extension guess.
  @visibleForTesting
  static Future<CastMediaType> mediaTypeForFile(
    String path, {
    CastProtocol protocol = CastProtocol.dlna,
  }) async {
    // Chromecast refuses what is announced as Matroska, yet plays WebM: it
    // keeps the type the name gives and reads the container itself.
    if (protocol != CastProtocol.dlna) return mediaTypeFor(path);
    try {
      final head = await File(path)
          .openRead(0, 12)
          .fold<List<int>>([], (bytes, chunk) => bytes..addAll(chunk));
      // EBML, the container WebM and Matroska share.
      if (head.length >= 4 &&
          head[0] == 0x1A &&
          head[1] == 0x45 &&
          head[2] == 0xDF &&
          head[3] == 0xA3) {
        return CastMediaType.mkv;
      }
      // An MP4-family box header: size, then `ftyp`.
      if (head.length >= 8 &&
          head[4] == 0x66 &&
          head[5] == 0x74 &&
          head[6] == 0x79 &&
          head[7] == 0x70) {
        return CastMediaType.mp4;
      }
    } on FileSystemException {
      // Not readable: the extension guess is all there is.
    }
    return mediaTypeFor(path);
  }

  /// The MP4 stream at [url] as bytes for dart_cast's file server, the
  /// HTTP/1.0 one its DLNA support relies on: some TVs refuse the HTTP/1.1
  /// relay that remote URLs go through. Null when it is not a sized MP4.
  @visibleForTesting
  static Future<MediaSource?> tvSourceFor(
    String url,
    Map<String, String> headers,
  ) async {
    final client = HttpClient();
    Future<HttpClientResponse> range(int start, int last) async {
      final request = await client.getUrl(Uri.parse(url));
      headers.forEach(request.headers.set);
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$last');
      return request.close();
    }

    try {
      final probe = await range(0, 1);
      await probe.drain<void>();
      final total = int.tryParse(
        probe.headers
                .value(HttpHeaders.contentRangeHeader)
                ?.split('/')
                .lastOrNull ??
            '',
      );
      if (probe.statusCode != HttpStatus.partialContent ||
          total == null ||
          probe.headers.contentType?.subType != 'mp4') {
        return null;
      }
      return MediaSource(
        length: total,
        contentType: 'video/mp4',
        read: (start, end) => range(start, end - 1),
      );
    } on IOException catch (error) {
      logger.log('Could not open the stream for the TV', error: error);
      return null;
    }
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

  /// How long a DLNA receiver's polls may stay silent before a failed
  /// command is taken as the receiver being gone. Polls run every second,
  /// so this is several missed answers, not one Wi-Fi blip.
  static const receiverSilenceLimit = Duration(seconds: 5);

  /// Whether [error] from a cast command means the receiver is
  /// unreachable, as opposed to it refusing the command. A DLNA command
  /// that times out inside dart_cast surfaces as a [ProtocolException],
  /// not a socket or timeout error.
  @visibleForTesting
  static bool isReceiverGoneError(Object error) =>
      error is SocketException ||
      error is TimeoutException ||
      error is http.ClientException ||
      (error is ProtocolException &&
          error.protocol == CastProtocol.dlna &&
          error.message.contains('timed out'));

  /// Whether no DLNA poll has answered within [receiverSilenceLimit].
  /// Never having answered counts: the receiver loaded nothing.
  @visibleForTesting
  static bool receiverSilenceExceeded({
    required DateTime? lastPollAt,
    required DateTime now,
  }) => lastPollAt == null || now.difference(lastPollAt) > receiverSilenceLimit;

  LanMulticastLock? _multicastLease;
  Future<void> _multicastWork = Future.value();

  CastSession? _session;
  ZenifyConnectCastSession? _swappingSession;
  // Cancelled in [stopScan], through a local that is cleared first.
  // ignore: cancel_subscriptions
  StreamSubscription<List<CastDevice>>? _scanSubscription;
  List<StreamSubscription<dynamic>> _sessionSubscriptions = [];
  SessionState? _previousState;
  String? _requestedItemId;
  String? _loadedItemId;
  final _connectStart = ConnectSongStart();
  Duration? _lastProgress;

  /// When the DLNA receiver last answered, a position poll or a load.
  DateTime? _lastDlnaPollAt;
  Timer? _receiverSilenceCheck;
  bool _endedNaturally = false;
  bool _loadingMedia = false;

  /// Where the user dragged the bar while the receiver was still loading; it
  /// goes there once the track is up.
  Duration? _pendingSeek;
  bool _switchingItem = false;
  bool? _playWhenLoaded;

  /// The user paused while the latest load was still resolving. Kept past
  /// the load's own cleanup so a failure before loadMedia does not undo
  /// that pause by resuming locally.
  bool _lastLoadPaused = false;
  Completer<void>? _cancelConnection;
  Future<void>? _sessionCleanup;
  Future<void>? _connectCleanup;
  Future<void>? _loadMediaTail;
  Future<bool>? _latestCast;
  bool _connectResumeLocal = false;
  int _generation = 0;
  int _scanGeneration = 0;
  int _loadGeneration = 0;
  int _switchGeneration = 0;

  static const _connectTimeout = Duration(seconds: 15);

  @visibleForTesting
  static Duration? loadMediaTimeoutOverride;
  static Duration get _loadMediaTimeout =>
      loadMediaTimeoutOverride ?? const Duration(seconds: 15);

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
      if (shouldHold == (_multicastLease != null)) return;
      try {
        if (shouldHold) {
          _multicastLease = await LanMulticastLock.acquire();
        } else {
          final lease = _multicastLease;
          _multicastLease = null;
          await lease?.release();
        }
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
  Future<CastConnectResult> connect(CastDevice device) =>
      _connect(device, () => _sessionFor(device));

  Future<CastConnectResult> connectZenify(ZenifyConnectPeer peer) async {
    if (!remoteControlEnabled.value) return CastConnectResult.cancelled;
    final item = audioHandler.mediaItem.value;
    if (item == null || !ZenifyConnectCastSession.supports(item)) {
      return CastConnectResult.failed;
    }
    // Keep discovery polling active across pairing and handoff even when
    // connectZenify is triggered without the cast dialog (e.g. via swap).
    final closeDiscovery = ZenifyConnectService.instance.openDiscoveryView();
    try {
      return await _connect(
        ZenifyConnectCastSession.deviceFor(peer),
        () => ZenifyConnectCastSession(
          peer,
          ZenifyConnectService.instance,
          onEntryChanged: _onConnectEntry,
          onTrackCompleted: _onConnectTrackCompleted,
          onVolumeChanged: _onConnectVolumeChanged,
          onQueueSynced: _onConnectQueueSynced,
          onSwappedAway: (session) {
            if (identical(_session, session)) unawaited(releaseForSwap());
          },
          speed: audioHandler.audioPlayer.speed,
          repeat: repeatNotifier.value,
        ),
      );
    } finally {
      closeDiscovery();
    }
  }

  Future<CastConnectResult> _connect(
    CastDevice device,
    CastSession Function() createSession,
  ) async {
    if (offlineMode.value ||
        connecting.value != null ||
        ZenifyConnectService.instance.hasIncomingSession) {
      return CastConnectResult.cancelled;
    }
    // Live streams cannot be cast: refuse before touching any session.
    if (audioHandler.mediaItem.value?.extras?['isLive'] == true) {
      return CastConnectResult.failed;
    }
    final generation = ++_generation;
    final cancelled = _cancelConnection = Completer<void>();
    final wasPlayingOnReceiver = hasActiveSession ? isPlaying : null;
    // A local start paused nothing yet, so there is nothing to resume
    // until the handoff itself stops local playback.
    _connectResumeLocal = wasPlayingOnReceiver ?? false;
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
      final session = pendingSession = createSession();
      handshake = session.connect();
      final connected =
          await Future.any([
            handshake.then((_) => true),
            cancelled.future.then((_) => false),
          ]).timeout(
            session is ZenifyConnectCastSession
                ? const Duration(seconds: 60)
                : _connectTimeout,
          );
      if (!connected ||
          generation != _generation ||
          offlineMode.value ||
          ZenifyConnectService.instance.hasIncomingSession) {
        return CastConnectResult.cancelled;
      }
      pendingSession = null;
      final start = audioHandler.wholeSongPosition;
      final playing =
          wasPlayingOnReceiver ?? audioHandler.shouldContinuePlayback;
      _connectResumeLocal = playing;
      _session = session;
      activeDevice.value = device;
      state.value = session.state;
      _previousState = state.value;
      _listen(session);
      audioHandler.notifyCastPlaybackChanged();
      final sent = await Future.any([
        _waitForHandoff(
          session,
          castCurrent(from: start, playWhenReady: playing),
        ),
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
      await _release(resume: true, stopPlayback: true);
      await _resumeLocalAfterFailure();
      return CastConnectResult.failed;
    } catch (e, stackTrace) {
      if (generation != _generation) return CastConnectResult.cancelled;
      logger.log(
        'Connecting to ${device.name} failed',
        error: e,
        stackTrace: stackTrace,
      );
      await _release(resume: true, stopPlayback: true);
      await _resumeLocalAfterFailure();
      return e is ZenifyConnectException && e.code == 'unknown_route'
          ? CastConnectResult.peerTooOld
          : CastConnectResult.failed;
    } finally {
      if (pendingSession case final session?) {
        if (session is ZenifyConnectCastSession) {
          unawaited(_closeSession(session));
        } else {
          // This connection API cannot cancel the TLS handshake.
          unawaited(
            (handshake ?? Future<void>.value())
                .then<void>((_) {}, onError: (Object _, StackTrace _) {})
                .then((_) => _closeSession(session)),
          );
        }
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

  /// A failed or cancelled handoff must not leave silence behind.
  Future<void> _resumeLocalAfterFailure() async {
    if (!_connectResumeLocal || hasActiveSession) return;
    _connectResumeLocal = false;
    await audioHandler.play();
  }

  /// Cancels an in-flight [connect] attempt (e.g. when the dialog closes).
  void cancelConnect() {
    if (_cancelConnection == null) return;
    _invalidateConnection();
    unawaited(
      _release(
        resume: true,
        stopPlayback: true,
      ).then((_) => _resumeLocalAfterFailure()),
    );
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
  Future<bool> castCurrent({
    Duration? from,
    bool? playWhenReady,
    bool resumeLocalOnTimeout = false,
  }) {
    final pending = _castCurrent(
      from: from,
      playWhenReady: playWhenReady,
      resumeLocalOnTimeout: resumeLocalOnTimeout,
    );
    _latestCast = pending;
    return pending;
  }

  Future<bool> _castCurrent({
    Duration? from,
    bool? playWhenReady,
    bool resumeLocalOnTimeout = false,
  }) async {
    _lastLoadPaused = false;
    final session = _session;
    if (session == null) return false;
    final item = audioHandler.mediaItem.value;
    final id = item?.extras?['ytid']?.toString() ?? '';
    if (item == null || id.isEmpty || item.extras?['isLive'] == true) {
      return false;
    }
    final loadGen = ++_loadGeneration;
    _pendingSeek = null;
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
      final start = from ?? audioHandler.wholeSongPosition;
      final connect = session is ZenifyConnectCastSession ? session : null;
      if (connect != null && !ZenifyConnectCastSession.supports(item)) {
        return false;
      }
      final media = connect == null
          ? await _mediaFor(item, id, start).timeout(_loadMediaTimeout)
          : null;
      if (!identical(session, _session) || loadGen != _loadGeneration) {
        return false;
      }
      if (connect == null && media == null) return false;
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
        var playing = true;
        if (connect != null) {
          playing = _playWhenLoaded ?? playWhenReady ?? isPlaying;
          await connect
              .loadQueue(
                audioHandler.queue.value,
                item,
                from: start,
                playing: playing,
              )
              .timeout(const Duration(seconds: 75));
        } else {
          await session.loadMedia(media!).timeout(_loadMediaTimeout);
        }
        if (!identical(session, _session) || loadGen != _loadGeneration) {
          return false;
        }
        // The receiver just answered the load, so it is there even if no
        // position poll has answered yet: a command failing right after
        // this gets the same silence grace as one after a poll.
        if (session is DlnaSession) _lastDlnaPollAt = DateTime.now();
        _loadedItemId = item.id;
        if (connect != null) {
          // The load's reply already carried the receiver's position:
          // the first one it reported for this song.
          _connectStart.loaded(
            item.id,
            start: start,
            firstReport: session.position,
          );
        }
        if (connect != null && audioHandler.sleepTimerEndOfSong) {
          await setConnectSleepAtTrackEnd(true);
        }
        // Loading starts playback. If the user changes their mind while the
        // receiver is answering a command, apply their latest choice too.
        var requested =
            _playWhenLoaded ?? (connect == null ? playWhenReady : null);
        while (requested != null && requested != playing) {
          await (requested ? session.play() : session.pause()).timeout(
            _loadMediaTimeout,
          );
          if (!identical(session, _session) || loadGen != _loadGeneration) {
            return false;
          }
          playing = requested;
          requested = _playWhenLoaded;
        }
        if (_pendingSeek case final target?) {
          _pendingSeek = null;
          // The track is up: a seek that fails must not fail the load.
          var sought = false;
          try {
            await session.seek(target).timeout(_loadMediaTimeout);
            sought = true;
          } catch (e) {
            logger.log('Seek after the load failed', error: e);
          }
          if (!identical(session, _session) || loadGen != _loadGeneration) {
            return false;
          }
          if (sought) _lastProgress = target;
        }
        return true;
      } on TimeoutException {
        // The receiver may still be handling the timed-out request. Its next
        // load would be ignored by dart_cast until that original load ends.
        if (identical(session, _session)) {
          // A pause during the load is the user's latest word; without
          // one, a timed-out track switch resumes locally instead of
          // leaving silence on both devices.
          final resume = resumeLocalOnTimeout && _playWhenLoaded != false;
          unawaited(
            _release(resume: false, stopPlayback: true).then((_) async {
              if (resume && !hasActiveSession) await audioHandler.play();
            }),
          );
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
        _lastLoadPaused = _playWhenLoaded == false;
        _playWhenLoaded = null;
        if (_loadedItemId != item.id) _requestedItemId = null;
        audioHandler.notifyCastPlaybackChanged();
        _scheduleConnectQueueSync();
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

    final preferMuxed = activeDevice.value?.protocol == CastProtocol.dlna;
    // A downloaded song or a local file is served by the device's own
    // proxy — except a download headed for a DLNA TV: it is audio-only,
    // often WebM/Opus bytes under a `.m4a` name, and a TV told
    // `video/mp4` cannot recognize it. The song's muxed stream below is
    // the file the TV can play. A local file has no stream to fall
    // back to, so it is still served as it is.
    final path = await _storedPath(id);
    if (path != null && !(preferMuxed && !isLocalSongId(id))) {
      return CastMedia.file(
        filePath: path,
        type: await mediaTypeForFile(
          path,
          protocol: preferMuxed ? CastProtocol.dlna : CastProtocol.chromecast,
        ),
        title: title,
        imageUrl: image,
        startPosition: start,
        duration: item.duration,
      );
    }
    if (isLocalSongId(id) || offlineMode.value) return null;
    final stream = await fetchCastStream(id, preferMuxed: preferMuxed);
    if (stream == null || stream.url.isEmpty) return null;
    final url = stream.url;
    final headers = headersForStreamUrl(url, stream.headers);
    if (preferMuxed) {
      final source = await tvSourceFor(url, headers ?? const {});
      if (source != null) {
        return CastMedia.source(
          source,
          type: CastMediaType.mp4,
          fileExtension: '.mp4',
          title: title,
          imageUrl: image,
          startPosition: start,
          duration: item.duration,
        );
      }
    }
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
  /// the download, wherever its file sits now.
  Future<String?> _storedPath(String id) async {
    final candidates = isLocalSongId(id)
        ? [localFileCopyPath(id)]
        : downloadedAudioPaths(id);
    for (final path in candidates) {
      if (path == null) continue;
      try {
        if (await File(path).exists()) return path;
      } on FileSystemException {
        // Not there: the next place may hold it.
      }
    }
    return null;
  }

  Timer? _connectQueueSync;

  void _scheduleConnectQueueSync() {
    final session = _session;
    if (session is! ZenifyConnectCastSession) return;
    _connectQueueSync?.cancel();
    _connectQueueSync = Timer(const Duration(milliseconds: 120), () async {
      _connectQueueSync = null;
      if (!identical(_session, session) || _loadingMedia) return;
      final current = audioHandler.mediaItem.value;
      if (current == null) return;
      try {
        await session.syncQueue(audioHandler.queue.value, current);
      } catch (error, stackTrace) {
        logger.log(
          'Cast queue update failed',
          error: error,
          stackTrace: stackTrace,
        );
      }
    });
  }

  void _listen(CastSession session) {
    _lastDlnaPollAt = null;
    _receiverSilenceCheck?.cancel();
    _receiverSilenceCheck = null;
    _sessionSubscriptions = [
      session.stateStream.listen(_onState),
      session.positionStream.listen((value) {
        // A position report is a poll the receiver answered, even while
        // the next track loads and the value itself is ignored.
        if (session is DlnaSession) _lastDlnaPollAt = DateTime.now();
        // The old track still reports while the new one loads.
        if (_loadingMedia && session is! ZenifyConnectCastSession) return;
        // A track the receiver moved to itself: its first reported
        // position is where playing it started.
        if (session is ZenifyConnectCastSession && !_loadingMedia) {
          _connectStart.report(_loadedItemId, value);
        }
        // Receivers may reset their position to zero on stopping or ending.
        if (value > Duration.zero && !_loadingMedia) _lastProgress = value;
        if (position.value == value) return;
        position.value = value;
        audioHandler.notifyCastPlaybackChanged(positionOnly: true);
      }),
      session.durationStream.listen((value) {
        if (_loadingMedia && session is! ZenifyConnectCastSession) return;
        final changed = duration.value != value;
        if (changed) duration.value = value;
        // Zero means unknown: clear the previous track's total.
        audioHandler.updateCastMediaDuration(value);
        if (changed) audioHandler.notifyCastPlaybackChanged(positionOnly: true);
      }),
      audioHandler.mediaItem.skip(1).listen((_) {
        _onItem(audioHandler.mediaItem.value);
      }),
      if (session is ZenifyConnectCastSession)
        audioHandler.queue.skip(1).listen((currentQueue) {
          if (identical(currentQueue, _lastMirroredQueue)) return;
          _scheduleConnectQueueSync();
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
      switchingItem: _switchingItem || isZenifyConnect,
      lastProgress: _lastProgress,
      duration: duration.value,
    );
    state.value = next;
    if (next == SessionState.disconnected) {
      if (identical(_swappingSession, _session)) return;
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
    if (!hasActiveSession) return;
    // Radio streams cannot be cast yet: release the cast session so the
    // station plays locally instead of fighting with the TV.
    if (item == null || item.extras?['isLive'] == true) {
      final wasPlaying = isPlaying;
      unawaited(
        _release(resume: true, stopPlayback: true).then((_) async {
          if (wasPlaying && item != null && !hasActiveSession) {
            await audioHandler.play();
          }
        }),
      );
      return;
    }
    // Queue selection and mirrored receiver updates have their own entry
    // points. Stream echoes must not reload a Zenify receiver's queue.
    if (isZenifyConnect) return;
    if (item.id == _requestedItemId) return;
    final switchGen = ++_switchGeneration;
    _switchingItem = true;
    final wasPlaying = isPlaying;
    unawaited(
      castCurrent(from: Duration.zero, resumeLocalOnTimeout: wasPlaying)
          .then((sent) async {
            if (!sent && switchGen == _switchGeneration && hasActiveSession) {
              logger.log('Could not follow the player to a cast device');
              final wasPlaying = isPlaying;
              final pausedDuringLoad = _lastLoadPaused;
              await _release(resume: true, stopPlayback: true);
              if (wasPlaying && !pausedDuringLoad && !hasActiveSession) {
                await audioHandler.play();
              }
            }
          })
          .whenComplete(() {
            if (switchGen == _switchGeneration) _switchingItem = false;
          }),
    );
  }

  void _onConnectTrackCompleted(
    ZenifyConnectCastSession session, {
    required bool queueEnded,
  }) {
    if (!identical(_session, session) || _loadingMedia) return;
    if (audioHandler.sleepTimerEndOfSong) {
      unawaited(audioHandler.cancelSleepTimer());
      unawaited(disconnect());
      return;
    }
    if (queueEnded) unawaited(audioHandler.skipToNext());
  }

  void _onConnectVolumeChanged(ZenifyConnectCastSession session, double vol) {
    if (!identical(_session, session)) return;
    final clamped = vol.clamp(0.0, 1.0);
    if (remoteVolume.value == clamped) return;
    remoteVolume.value = clamped;
    audioHandler.notifyCastVolumeChanged();
  }

  Future<void> setVolume(double volume) async {
    final session = _session;
    if (session is! ZenifyConnectCastSession || session.remoteVolume == null) {
      return;
    }
    final clamped = volume.clamp(0.0, 1.0);
    remoteVolume.value = clamped;
    audioHandler.notifyCastVolumeChanged();
    try {
      await session.setVolume(clamped);
    } catch (error, stackTrace) {
      logger.log(
        'Cast volume update failed',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// Inverts an active Zenify Connect session so the receiver becomes the
  /// controller and hands playback back to this device. Keeps the session
  /// active if the receiver rejects the swap.
  Future<bool> swapZenifyConnect() async {
    final session = _session;
    if (session is! ZenifyConnectCastSession || _swappingSession != null) {
      return false;
    }
    _swappingSession = session;
    try {
      try {
        await session.swap();
      } catch (error, stackTrace) {
        // If the peer's reverse takeover already detached this session,
        // the swap succeeded despite the aborted reply.
        if (!identical(_session, session)) return true;
        logger.log(
          'Swapping Zenify Connect direction failed',
          error: error,
          stackTrace: stackTrace,
        );
        if (session.state == SessionState.disconnected) {
          unawaited(_release(resume: true));
        }
        return false;
      }
      if (!identical(_session, session)) return true;
      _invalidateConnection();
      final subscriptions = _sessionSubscriptions;
      _session = null;
      _connectQueueSync?.cancel();
      _connectQueueSync = null;
      _sessionSubscriptions = [];
      _latestCast = null;
      _loadMediaTail = null;
      _requestedItemId = null;
      _loadedItemId = null;
      _connectStart.clear();
      _pendingSeek = null;
      _lastProgress = null;
      _endedNaturally = false;
      _previousState = null;
      _loadingMedia = false;
      _switchingItem = false;
      _playWhenLoaded = null;
      _loadGeneration++;
      _switchGeneration++;
      activeDevice.value = null;
      state.value = null;
      position.value = Duration.zero;
      duration.value = Duration.zero;
      remoteVolume.value = null;
      audioHandler
        ..notifyCastPlaybackChanged()
        ..notifyCastVolumeChanged();
      await Future.wait(
        subscriptions.map((subscription) => subscription.cancel()),
      );
      session.dispose();
      return true;
    } finally {
      if (identical(_swappingSession, session)) _swappingSession = null;
    }
  }

  /// Inverts an incoming Zenify Connect session on the receiver side by
  /// releasing receiver ownership (keeping the current queue/position) and
  /// connecting back to the controller peer.
  Future<CastConnectResult> swapFromReceiver(ZenifyConnectPeer peer) {
    if (!remoteControlEnabled.value) {
      return Future.value(CastConnectResult.cancelled);
    }
    final item = audioHandler.mediaItem.value;
    if (item == null || !ZenifyConnectCastSession.supports(item)) {
      return Future.value(CastConnectResult.failed);
    }
    // A controller that entered over plain HTTP (0.4.0) has no link to
    // connect back to: releasing its session would only strand it.
    if (!ZenifyConnectService.instance.hasLiveIncomingLink) {
      return Future.value(CastConnectResult.failed);
    }
    ZenifyConnectService.instance.releaseReceiverSession(endedReason: 'swap');
    return connectZenify(peer);
  }

  /// Detaches the outgoing Connect session without stopping the remote player,
  /// used when that peer is taking over as controller in a swap.
  Future<void> releaseForSwap() async {
    final session = _session;
    if (session is! ZenifyConnectCastSession) return;
    _invalidateConnection();
    final subscriptions = _sessionSubscriptions;
    _session = null;
    _connectQueueSync?.cancel();
    _connectQueueSync = null;
    _sessionSubscriptions = [];
    _latestCast = null;
    _loadMediaTail = null;
    _requestedItemId = null;
    _loadedItemId = null;
    _connectStart.clear();
    _pendingSeek = null;
    _lastProgress = null;
    _endedNaturally = false;
    _previousState = null;
    _loadingMedia = false;
    _switchingItem = false;
    _playWhenLoaded = null;
    _loadGeneration++;
    _switchGeneration++;
    activeDevice.value = null;
    state.value = null;
    position.value = Duration.zero;
    duration.value = Duration.zero;
    remoteVolume.value = null;
    audioHandler
      ..notifyCastPlaybackChanged()
      ..notifyCastVolumeChanged();
    await Future.wait(
      subscriptions.map((subscription) => subscription.cancel()),
    );
    session
      ..detachWithoutStop()
      ..dispose();
  }

  List<MediaItem>? _lastMirroredQueue;

  List<MediaItem> _onConnectQueueSynced(
    ZenifyConnectCastSession session,
    List<Map<String, dynamic>> tracks,
    int index,
    Duration trackDuration,
  ) {
    if (!identical(_session, session) || _loadingMedia) return const [];
    final mirrored = audioHandler.syncMirrorFromZenifyConnect(
      tracks,
      index: index,
      duration: trackDuration,
    );
    _lastMirroredQueue = mirrored;
    final currentId = mirrored.elementAtOrNull(index)?.id;
    if (currentId != null) {
      _requestedItemId = _loadedItemId = currentId;
    }
    return mirrored;
  }

  void _onConnectEntry(ZenifyConnectCastSession session, String id) {
    if (!identical(_session, session) ||
        (_loadingMedia && id != _requestedItemId)) {
      return;
    }
    _requestedItemId = _loadedItemId = id;
    audioHandler.showZenifyConnectEntry(id);
    _scheduleConnectQueueSync();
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
      if (connecting.value != null) _connectResumeLocal = playing;
      return;
    }
    if (playing == isPlaying) return;
    try {
      if (playing) {
        if (state.value == SessionState.idle ||
            (session is ZenifyConnectCastSession && session.queueEnded)) {
          await castCurrent(from: Duration.zero, playWhenReady: true);
        } else {
          await session.play();
        }
      } else {
        await session.pause();
      }
    } catch (e, stackTrace) {
      logger.log('Cast play/pause failed', error: e, stackTrace: stackTrace);
      _releaseIfReceiverGone(session, e);
    }
  }

  /// A DLNA receiver never reports itself disconnected: its polling errors
  /// are swallowed inside dart_cast, so a TV that is switched off or leaves
  /// the Wi-Fi would leave Zenify "playing" to nothing, with every control
  /// failing into the log. A network error on a command is a sign it may
  /// be gone, but one failed command right after a poll answered is just
  /// as likely a Wi-Fi blip: only hand the song back to this device,
  /// paused where it left it, once the polls have also been silent for
  /// [receiverSilenceLimit]. Connect keeps its own reconnection, so it is
  /// left alone.
  void _releaseIfReceiverGone(CastSession session, Object error) {
    if (session is ZenifyConnectCastSession || !identical(session, _session)) {
      return;
    }
    if (!isReceiverGoneError(error)) return;
    if (session is DlnaSession &&
        !receiverSilenceExceeded(
          lastPollAt: _lastDlnaPollAt,
          now: DateTime.now(),
        )) {
      // The receiver answered a poll moments ago. If it really vanished,
      // the polls stay silent and the recheck hands the song back; if
      // they keep answering, it was a blip and nothing happens.
      _receiverSilenceCheck?.cancel();
      final silenceEnds = _lastDlnaPollAt!.add(
        receiverSilenceLimit + const Duration(milliseconds: 250),
      );
      _receiverSilenceCheck = Timer(silenceEnds.difference(DateTime.now()), () {
        _receiverSilenceCheck = null;
        if (!identical(session, _session)) return;
        if (receiverSilenceExceeded(
          lastPollAt: _lastDlnaPollAt,
          now: DateTime.now(),
        )) {
          unawaited(_release(resume: true));
        }
      });
      return;
    }
    unawaited(_release(resume: true));
  }

  Future<void> setConnectPlaybackOptions({
    double? speed,
    AudioServiceRepeatMode? repeat,
  }) async {
    final session = _session;
    if (session is! ZenifyConnectCastSession) return;
    try {
      await session.setPlaybackOptions(speed: speed, repeat: repeat);
      if (identical(session, _session)) {
        audioHandler.notifyCastPlaybackChanged();
      }
    } catch (error, stackTrace) {
      logger.log(
        'Cast playback options update failed',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> setConnectSleepAtTrackEnd(bool enabled) async {
    final session = _session;
    if (session is! ZenifyConnectCastSession) return;
    try {
      await session.setSleepAtTrackEnd(enabled);
    } catch (error, stackTrace) {
      logger.log(
        'Cast sleep timer update failed',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> seek(Duration to) async {
    final session = _session;
    if (session == null) return;
    if (_loadingMedia) {
      _pendingSeek = to;
      position.value = to;
      return;
    }
    try {
      await session.seek(to);
      if (identical(session, _session) && !_loadingMedia) _lastProgress = to;
    } catch (e, stackTrace) {
      logger.log('Cast seek failed', error: e, stackTrace: stackTrace);
      _releaseIfReceiverGone(session, e);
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
    final loading = _loadMediaTail;
    _dlnaClients[session]?.stopping = true;
    _session = null;
    _receiverSilenceCheck?.cancel();
    _receiverSilenceCheck = null;
    _lastDlnaPollAt = null;
    _connectQueueSync?.cancel();
    _connectQueueSync = null;
    _sessionSubscriptions = [];
    _latestCast = null;
    _loadMediaTail = null;
    _requestedItemId = null;
    _loadedItemId = null;
    _connectStart.clear();
    _pendingSeek = null;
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
      bool resumeApplies() =>
          resume &&
          generation == _generation &&
          itemId != null &&
          audioHandler.mediaItem.value?.id == itemId;
      // The local position does not depend on the receiver: restore it
      // before closing, or a receiver that is gone makes the song jump to
      // where it left it only after its Stop times out, seconds after the
      // user may already have pressed play here.
      var restoredLocally = false;
      if (resumeApplies() &&
          session is! ZenifyConnectCastSession &&
          left > Duration.zero) {
        restoredLocally = true;
        await audioHandler.seekWholeSong(left);
      }
      // Wait only for the remainder of the already bounded load before Stop.
      // The UI can detach immediately, but a new receiver must not be affected
      // by the previous load or a Stop still in flight.
      if (stopPlayback &&
          loading != null &&
          session is! ZenifyConnectCastSession) {
        await loading;
      }
      await _closeSession(session, stopPlayback: stopPlayback);
      if (resumeApplies()) {
        if (session is ZenifyConnectCastSession) {
          await audioHandler.saveZenifyConnectPosition(itemId!, left);
        } else if (!restoredLocally && left > Duration.zero) {
          await audioHandler.seekWholeSong(left);
        }
      }
    }();
    if (session is ZenifyConnectCastSession) _connectCleanup = cleanup;
    activeDevice.value = null;
    state.value = null;
    position.value = Duration.zero;
    duration.value = Duration.zero;
    remoteVolume.value = null;
    audioHandler
      ..notifyCastPlaybackChanged()
      ..notifyCastVolumeChanged();
    return cleanup.whenComplete(() {
      if (identical(_sessionCleanup, cleanup)) _sessionCleanup = null;
      if (identical(_connectCleanup, cleanup)) _connectCleanup = null;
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
