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
import 'package:musify/main.dart' show audioHandler, logger;
import 'package:musify/services/common_services.dart';
import 'package:musify/services/local_files_service.dart';
import 'package:musify/utilities/platform_utils.dart';

/// Whether this platform can find and cast to devices on the network.
bool get supportsCasting => isAndroidPlatform || isDesktopPlatform;

/// Sends the song that is playing to a Chromecast or DLNA device (a TV, a
/// speaker) on the same network, and drives it from here. The audio is not
/// changed: Zenify keeps playing as it always did, and only stops its own
/// output while a device has the song. Nothing starts until the user opens
/// the cast dialog, so an app that never casts never touches the network.
///
/// Lite on purpose: one song at a time follows the player, and the device is
/// driven from the cast dialog. The player's own bar does not follow the
/// device yet.
class CastManager {
  CastManager._();

  static final CastManager instance = CastManager._();

  /// Devices found by the last [scan].
  final ValueNotifier<List<CastDevice>> devices = ValueNotifier(const []);
  final ValueNotifier<bool> scanning = ValueNotifier(false);

  /// The device being connected to, before it answers.
  final ValueNotifier<CastDevice?> connecting = ValueNotifier(null);

  /// The device that has the song, or null.
  final ValueNotifier<CastDevice?> active = ValueNotifier(null);

  /// What the device is doing; null with no device.
  final ValueNotifier<SessionState?> state = ValueNotifier(null);
  final ValueNotifier<Duration> position = ValueNotifier(Duration.zero);
  final ValueNotifier<Duration> duration = ValueNotifier(Duration.zero);

  bool get isCasting => active.value != null;

  /// Created on first use, so the discovery sockets are never opened by an app
  /// that does not cast.
  late final CastService _service = CastService(
    discoveryProviders: [
      ChromecastDiscoveryProvider(),
      DlnaDiscoveryProvider(),
    ],
    sessionFactory: _sessionFor,
  );

  static CastSession _sessionFor(CastDevice device) {
    return switch (device.protocol) {
      CastProtocol.chromecast => ChromecastSession(device: device),
      CastProtocol.dlna => DlnaSession.fromDevice(device),
      _ => throw UnsupportedError('${device.protocol} is not supported'),
    };
  }

  CastSession? _session;
  // Cancelled in [stopScan], through a local that is cleared first.
  // ignore: cancel_subscriptions
  StreamSubscription<List<CastDevice>>? _scanSubscription;
  StreamSubscription<SessionState>? _stateSubscription;
  StreamSubscription<Duration>? _positionSubscription;
  StreamSubscription<Duration>? _durationSubscription;
  StreamSubscription<MediaItem?>? _itemSubscription;
  StreamSubscription<bool>? _playingSubscription;
  SessionState? _previousState;
  String? _castId;
  int _generation = 0;

  /// Looks for devices for ten seconds. Scanning again replaces the list.
  Future<void> scan() async {
    await stopScan();
    devices.value = const [];
    scanning.value = true;
    try {
      _scanSubscription = _service.startDiscovery().listen(
            (found) => devices.value = List.unmodifiable(found),
            onDone: () => scanning.value = false,
            onError: (Object error, StackTrace stackTrace) {
              logger.log(
                'Looking for cast devices failed',
                error: error,
                stackTrace: stackTrace,
              );
              scanning.value = false;
            },
          );
    } catch (e, stackTrace) {
      logger.log(
        'Looking for cast devices failed',
        error: e,
        stackTrace: stackTrace,
      );
      scanning.value = false;
    }
  }

  Future<void> stopScan() async {
    final subscription = _scanSubscription;
    _scanSubscription = null;
    await subscription?.cancel();
    // The service exists once a scan has started.
    if (scanning.value) _service.stopDiscovery();
    scanning.value = false;
  }

  /// Connects to [device] and hands it the song that is playing. Returns
  /// whether it plays there.
  Future<bool> connect(CastDevice device) async {
    if (connecting.value != null) return false;
    final generation = ++_generation;
    connecting.value = device;
    try {
      await stopScan();
      await _release(resume: false);
      final session = await _service.connect(device);
      if (generation != _generation) {
        unawaited(session.disconnect());
        return false;
      }
      _session = session;
      active.value = device;
      state.value = session.state;
      _previousState = state.value;
      _listen(session);
      if (await castCurrent()) return true;
      await disconnect();
      return false;
    } catch (e, stackTrace) {
      logger.log(
        'Connecting to ${device.name} failed',
        error: e,
        stackTrace: stackTrace,
      );
      await _release(resume: false);
      return false;
    } finally {
      if (generation == _generation) connecting.value = null;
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
    final start = from ?? audioHandler.audioPlayer.position;
    final media = await _mediaFor(item, id, start);
    if (media == null || !identical(session, _session)) return false;
    try {
      _castId = id;
      // Zenify's own output stops, so the song is not heard twice.
      await audioHandler.pause();
      await session.loadMedia(media);
      return true;
    } catch (e, stackTrace) {
      logger.log('Casting $id failed', error: e, stackTrace: stackTrace);
      return false;
    }
  }

  Future<CastMedia?> _mediaFor(
    MediaItem item,
    String id,
    Duration start,
  ) async {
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
        type: CastMediaType.mp4,
        title: title,
        imageUrl: image,
        startPosition: start,
        duration: item.duration,
      );
    }
    if (isLocalSongId(id)) return null;
    final url = await fetchSongStreamUrl(id, false);
    if (url == null || url.isEmpty) return null;
    return CastMedia(
      url: url,
      type: CastMediaType.mp4,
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
    // A song that ended on its own: playing, then idle. Loading a song also
    // passes through idle, which is not an end.
    if (next == SessionState.idle &&
        (before == SessionState.playing || before == SessionState.buffering)) {
      unawaited(audioHandler.skipToNext(playWhenReady: false));
    }
  }

  void _onItem(MediaItem? item) {
    if (!isCasting || item == null) return;
    final id = item.extras?['ytid']?.toString();
    if (id == null || id == _castId) return;
    unawaited(
      castCurrent(from: Duration.zero).then((sent) {
        if (!sent) logger.log('Could not follow the player to a cast device');
      }),
    );
  }

  void _onLocalPlaying(bool playing) {
    if (!playing || !isCasting) return;
    // Local playback stays silent: put it back and drive the device.
    unawaited(audioHandler.pause());
    unawaited(togglePlay());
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

  Future<void> _release({required bool resume}) async {
    final session = _session;
    final left = position.value;
    _session = null;
    _castId = null;
    _previousState = null;
    await _stateSubscription?.cancel();
    await _positionSubscription?.cancel();
    await _durationSubscription?.cancel();
    await _itemSubscription?.cancel();
    await _playingSubscription?.cancel();
    _stateSubscription = null;
    _positionSubscription = null;
    _durationSubscription = null;
    _itemSubscription = null;
    _playingSubscription = null;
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
    if (resume && wasCasting && left > Duration.zero) {
      try {
        await audioHandler.seek(left);
      } catch (_) {
        // The song stays where it was.
      }
    }
  }
}
