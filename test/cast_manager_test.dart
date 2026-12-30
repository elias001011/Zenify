import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:dart_cast/dart_cast.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:musify/constants/clients.dart' show StreamManifestWithHeaders;
import 'package:musify/main.dart' show audioHandler;
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/cast_manager.dart';
import 'package:musify/services/common_services.dart'
    show manifestOf, muxedManifestOf;
import 'package:musify/services/offline_downloads_service.dart';
import 'package:musify/services/settings_manager.dart'
    show offlineMode, remoteControlEnabled, sponsorBlockSupport;
import 'package:musify/services/zenify_connect_service.dart'
    show ZenifyConnectPeer;

import 'package:youtube_explode_dart/youtube_explode_dart.dart';

import 'support/app_harness.dart';

class _CastTestBinding extends AutomatedTestWidgetsFlutterBinding {
  @override
  bool get overrideHttpClient => false;
}

class _TrackingAudioHandler extends MusifyAudioHandler {
  int nextRequests = 0;
  int playRequests = 0;
  bool continuePlayback = false;
  final seeks = <Duration>[];

  @override
  Future<void> seek(Duration position) async {
    seeks.add(position);
    await super.seek(position);
  }

  @override
  Future<void> seekWholeSong(Duration position) async {
    seeks.add(position);
    await super.seekWholeSong(position);
  }

  @override
  Future<void> skipToNext({bool playWhenReady = true}) async {
    nextRequests++;
  }

  @override
  bool get shouldContinuePlayback => continuePlayback;

  @override
  Future<void> play() async {
    playRequests++;
    if (!continuePlayback) await super.play();
  }
}

/// Local loads succeed except for the song titled "Second", whose local
/// stream fails while the receiver plays it fine.
class _LocalFailingHandler extends _TrackingAudioHandler {
  @override
  Future<bool> playSong(
    Map song, {
    String? mediaId,
    int? transitionId,
    bool playWhenReady = true,
    bool recoveringStalledEntry = false,
  }) async => song['title'] != 'Second';
}

/// A DLNA receiver that answers every action, reports itself playing at
/// 0:05 of 0:30, and lets a test intercept actions before the reply.
/// [onAction] returns true when it already answered the request.
class _DlnaFake {
  _DlnaFake._(this.server);

  final HttpServer server;
  final requests = <String>[];
  final bodies = <String>[];
  Future<bool> Function(String action, HttpRequest request)? onAction;

  CastDevice get device => CastDevice(
    id: 'dlna-fake',
    name: 'DLNA receiver',
    protocol: CastProtocol.dlna,
    address: server.address,
    port: server.port,
    metadata: {
      'avTransportControlUrl':
          'http://${server.address.address}:${server.port}/control',
    },
  );

  int get loads => requests.where((r) => r == 'SetAVTransportURI').length;

  static Future<_DlnaFake> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final fake = _DlnaFake._(server);
    server.listen((request) async {
      final action =
          request.headers
              .value('soapaction')
              ?.split('#')
              .last
              .replaceAll('"', '') ??
          '';
      fake.requests.add(action);
      fake.bodies.add(await utf8.decoder.bind(request).join());
      if (await fake.onAction?.call(action, request) ?? false) return;
      request.response.headers.contentType = ContentType('text', 'xml');
      final reply = switch (action) {
        'GetPositionInfo' =>
          '<TrackDuration>00:00:30</TrackDuration><RelTime>00:00:05</RelTime>',
        'GetTransportInfo' =>
          '<CurrentTransportState>PLAYING</CurrentTransportState>',
        _ => '',
      };
      request.response.write('<Envelope><Body>$reply</Body></Envelope>');
      await request.response.close();
    });
    return fake;
  }

  Future<void> close() => server.close(force: true);
}

/// A manifest with one stream, so a DLNA load resolves without the
/// network: a downloaded song is no longer handed to a TV as a file.
StreamManifestWithHeaders _manifest(String songId, {required bool muxed}) => (
  manifest: StreamManifest([
    if (muxed)
      MuxedStreamInfo.fromJson({
        'videoId': {'value': 'dQw4w9WgXcQ'},
        'tag': 18,
        'url': 'https://rr1---sn.googlevideo.com/videoplayback?itag=18&mime=video%2Fmp4',
        'container': {'name': 'mp4'},
        'size': {'totalBytes': 1000},
        'bitrate': {'bitsPerSecond': 444000},
        'audioCodec': 'mp4a.40.2',
        'videoCodec': 'avc1.42001e',
        'qualityLabel': '360p',
        'videoQuality': 'medium360',
        'videoResolution': {'width': 640, 'height': 360},
        'framerate': {'framesPerSecond': 30},
        'codec': 'video/mp4; codecs="avc1.42001e, mp4a.40.2"',
      })
    else
      AudioOnlyStreamInfo.fromJson({
        'videoId': {'value': 'dQw4w9WgXcQ'},
        'tag': 140,
        'url':
            'https://rr1---sn.googlevideo.com/videoplayback?mime=audio%2Fmp4',
        'container': {'name': 'mp4'},
        'size': {'totalBytes': 100},
        'bitrate': {'bitsPerSecond': 128000},
        'audioCodec': 'mp4a.40.2',
        'qualityLabel': 'AUDIO_QUALITY_MEDIUM',
        'fragments': <dynamic>[],
        'codec': 'audio/mp4; codecs="mp4a.40.2"',
        'audioTrack': null,
      }),
  ]),
  headers: {'user-agent': 'test-agent'},
);

/// A downloaded track the receiver can be handed without the network.
Future<File> _downloadedTrack(Directory directory, String trackId) async {
  final track = await File('${directory.path}/audio.m4a')
      .writeAsString('track');
  userOfflineSongs.value = [
    {'ytid': trackId, 'audioPath': track.path},
  ];
  return track;
}

void main() {
  _CastTestBinding();
  useAppSettings(inMemory: true);
  manifestOf = (songId) async => _manifest(songId, muxed: false);
  muxedManifestOf = (songId) async => _manifest(songId, muxed: true);

  group('CastManager.headersForStreamUrl', () {
    test('returns playback headers for googlevideo.com stream URLs', () {
      final headers = CastManager.headersForStreamUrl(
        'https://rr1---sn-abc.googlevideo.com/videoplayback?id=1',
        {'user-agent': 'MintingClient/1.0'},
      );
      expect(headers, {'user-agent': 'MintingClient/1.0'});
    });

    test('returns null for non-YouTube URLs', () {
      for (final host in ['example.com', 'notgooglevideo.com']) {
        expect(
          CastManager.headersForStreamUrl('https://$host/audio.mp4', {
            'user-agent': 'MintingClient/1.0',
          }),
          isNull,
        );
      }
    });
  });

  group('ConnectSongStart', () {
    test('a Connect load mid-song measures played time from zero', () {
      // Connect takes over two minutes into the song: the receiver's
      // first report is where it took over, not where playing started,
      // so previous must restart the song instead of stepping back.
      final start = ConnectSongStart()
        ..loaded(
          'song',
          start: const Duration(minutes: 2),
          firstReport: const Duration(minutes: 2),
        );
      expect(start.baselineFor('song'), Duration.zero);
    });

    test('a Connect load from the start keeps the first report', () {
      // SponsorBlock cut the first ten seconds on the receiver, so its
      // first report is already past the cut: that is where playing
      // started, and previous steps back just after it.
      final start = ConnectSongStart()
        ..loaded(
          'song',
          start: Duration.zero,
          firstReport: const Duration(seconds: 10),
        );
      expect(start.baselineFor('song'), const Duration(seconds: 10));
      expect(start.baselineFor('other'), isNull);
    });

    test('a zero report does not settle where playing started', () {
      // The receiver advances itself to a song with a cut at its start.
      // While it loads, it reports zero; once playing, it reports past
      // the cut. The zero is not where playing started, or the first
      // previous would restart a song that has only just begun.
      final start = ConnectSongStart()
        ..loaded(
          'before',
          start: Duration.zero,
          firstReport: const Duration(seconds: 3),
        )
        ..report('song', Duration.zero);
      expect(start.baselineFor('song'), isNull);
      start.report('song', const Duration(seconds: 10));
      expect(start.baselineFor('song'), const Duration(seconds: 10));
    });
  });

  group('CastManager.receiverGone', () {
    test('a DLNA command timeout counts as the receiver being gone', () {
      expect(
        CastManager.isReceiverGoneError(
          ProtocolException(
            'DLNA SOAP Pause timed out after 10s',
            CastProtocol.dlna,
          ),
        ),
        isTrue,
      );
      // A renderer refusing a command is still there.
      expect(
        CastManager.isReceiverGoneError(
          ProtocolException(
            'DLNA SOAP Pause error: HTTP 500 — UPnPError 701',
            CastProtocol.dlna,
          ),
        ),
        isFalse,
      );
      expect(
        CastManager.isReceiverGoneError(const SocketException('gone')),
        isTrue,
      );
      expect(CastManager.isReceiverGoneError(StateError('nope')), isFalse);
    });

    test('silence is measured from the last answered poll', () {
      final now = DateTime(2026, 12, 21, 12);
      expect(
        CastManager.receiverSilenceExceeded(
          lastPollAt: now.subtract(const Duration(seconds: 2)),
          now: now,
        ),
        isFalse,
      );
      expect(
        CastManager.receiverSilenceExceeded(
          lastPollAt: now.subtract(const Duration(seconds: 6)),
          now: now,
        ),
        isTrue,
      );
      expect(
        CastManager.receiverSilenceExceeded(lastPollAt: null, now: now),
        isTrue,
      );
    });
  });

  test('system Stop cancels a pending Chromecast handshake', () async {
    offlineMode.value = false;
    final handler = audioHandler = MusifyAudioHandler();
    final cast = CastManager.instance;
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    final sockets = <Socket>[];
    final listener = server.listen((socket) {
      sockets.add(socket);
      if (!accepted.isCompleted) accepted.complete(socket);
    });
    addTearDown(() async {
      await cast.disconnect();
      for (final socket in sockets) {
        socket.destroy();
      }
      await listener.cancel();
      await server.close();
      await handler.audioPlayer.dispose();
    });

    final attempt = cast.connect(
      CastDevice(
        id: 'pending',
        name: 'Pending Chromecast',
        protocol: CastProtocol.chromecast,
        address: server.address,
        port: server.port,
      ),
    );
    await accepted.future.timeout(const Duration(seconds: 3));
    expect(cast.connecting.value?.id, 'pending');
    await handler.stop();
    expect(cast.connecting.value, isNull);
    expect(
      await attempt.timeout(const Duration(seconds: 1)),
      CastConnectResult.cancelled,
    );
    expect(CastManager.hasActiveSession, isFalse);
  });

  test('system Stop prevents a pending DLNA load from playing', () async {
    offlineMode.value = false;
    final handler = audioHandler = MusifyAudioHandler();
    final cast = CastManager.instance;
    final directory = await Directory.systemTemp.createTemp('zenify_cast_stop');
    final track = await File('${directory.path}/audio.m4a')
        .writeAsString('track');
    const trackId = 'dQw4w9WgXcQ';
    handler.mediaItem.add(
      const MediaItem(id: 'entry', title: 'Track', extras: {'ytid': trackId}),
    );
    userOfflineSongs.value = [
      {'ytid': trackId, 'audioPath': track.path},
    ];
    final uriReceived = Completer<void>();
    final releaseUri = Completer<void>();
    final stopReceived = Completer<void>();
    final releaseStop = Completer<void>();
    final playReceived = Completer<void>();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final action = request.headers
          .value('soapaction')
          ?.split('#')
          .last
          .replaceAll('"', '');
      await request.drain<void>();
      switch (action) {
        case 'SetAVTransportURI':
          uriReceived.complete();
          await releaseUri.future;
        case 'Play':
          playReceived.complete();
        case 'Stop':
          stopReceived.complete();
          await releaseStop.future;
      }
      request.response.headers.contentType = ContentType('text', 'xml');
      request.response.write('<Envelope><Body></Body></Envelope>');
      await request.response.close();
    });
    addTearDown(() async {
      if (!releaseUri.isCompleted) releaseUri.complete();
      if (!releaseStop.isCompleted) releaseStop.complete();
      await cast.disconnect();
      await server.close(force: true);
      await handler.audioPlayer.dispose();
      userOfflineSongs.value = [];
      await directory.delete(recursive: true);
    });

    final connecting = cast.connect(
      CastDevice(
        id: 'dlna',
        name: 'DLNA receiver',
        protocol: CastProtocol.dlna,
        address: server.address,
        port: server.port,
        metadata: {
          'avTransportControlUrl':
              'http://${server.address.address}:${server.port}/control',
        },
      ),
    );
    const timeout = Duration(seconds: 3);
    await uriReceived.future.timeout(timeout);
    final stopping = handler.stop();
    expect(CastManager.hasActiveSession, isFalse);
    expect(await connecting.timeout(timeout), CastConnectResult.cancelled);

    // An older sender sends Stop before SetAVTransportURI resolves, then
    // sends Play while Stop is still awaiting a reply.
    await stopReceived.future.timeout(
      const Duration(milliseconds: 100),
      onTimeout: () {},
    );
    releaseUri.complete();
    await stopReceived.future.timeout(timeout);
    await playReceived.future.timeout(
      const Duration(milliseconds: 100),
      onTimeout: () {},
    );
    releaseStop.complete();
    await stopping.timeout(timeout);
    expect(playReceived.isCompleted, isFalse);
  });

  test('system transport commands drive the active DLNA receiver', () async {
    offlineMode.value = false;
    final handler = _TrackingAudioHandler();
    audioHandler = handler;
    final cast = CastManager.instance;
    final directory = await Directory.systemTemp.createTemp('zenify_cast');
    final track = await File('${directory.path}/audio.m4a')
        .writeAsString('track');
    const trackId = 'dQw4w9WgXcQ';
    handler.mediaItem.add(
      const MediaItem(
        id: 'entry-1',
        title: 'Track',
        duration: Duration(seconds: 30),
        extras: {'ytid': trackId},
      ),
    );
    userOfflineSongs.value = [
      {'ytid': trackId, 'audioPath': track.path},
    ];
    final requests = <String>[];
    final loads = <String>[];
    final initialLoad = Completer<void>();
    final releaseInitial = Completer<void>();
    final initialPause = Completer<void>();
    final releaseInitialPause = Completer<void>();
    final intermediateLoad = Completer<void>();
    final releaseIntermediate = Completer<void>();
    final latestLoad = Completer<void>();
    var stoppedOnReceiver = false;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final action = request.headers
          .value('soapaction')
          ?.split('#')
          .last
          .replaceAll('"', '');
      if (action != null) requests.add(action);
      final body = await utf8.decoder.bind(request).join();
      if (action == 'SetAVTransportURI') {
        loads.add(body);
        if (loads.length == 1) {
          initialLoad.complete();
          await releaseInitial.future;
        }
        if (loads.length == 2) {
          intermediateLoad.complete();
          await releaseIntermediate.future;
        }
        if (loads.length == 3) latestLoad.complete();
      }
      if (action == 'Pause' && !initialPause.isCompleted) {
        initialPause.complete();
        await releaseInitialPause.future;
      }
      request.response.headers.contentType = ContentType('text', 'xml');
      final reply = switch (action) {
        'GetPositionInfo' =>
          '<TrackDuration>00:00:30</TrackDuration><RelTime>00:00:05</RelTime>',
        'GetTransportInfo' =>
          '<CurrentTransportState>${stoppedOnReceiver ? 'STOPPED' : 'PLAYING'}</CurrentTransportState>',
        _ => '',
      };
      request.response.write('<Envelope><Body>$reply</Body></Envelope>');
      await request.response.close();
    });
    addTearDown(() async {
      if (!releaseInitial.isCompleted) releaseInitial.complete();
      if (!releaseInitialPause.isCompleted) releaseInitialPause.complete();
      if (!releaseIntermediate.isCompleted) releaseIntermediate.complete();
      await cast.disconnect();
      await server.close(force: true);
      await handler.audioPlayer.dispose();
      userOfflineSongs.value = [];
      await directory.delete(recursive: true);
    });

    final device = CastDevice(
      id: 'dlna',
      name: 'DLNA receiver',
      protocol: CastProtocol.dlna,
      address: server.address,
      port: server.port,
      metadata: {
        'avTransportControlUrl':
            'http://${server.address.address}:${server.port}/control',
      },
    );
    Future<void> waitUntilPlaying() => handler.playbackState
        .firstWhere((state) => state.playing)
        .timeout(const Duration(seconds: 3));
    final connecting = cast.connect(device);
    await initialLoad.future.timeout(const Duration(seconds: 3));
    await handler.pause();
    releaseInitial.complete();
    await initialPause.future.timeout(const Duration(seconds: 3));
    // A Play arriving before the receiver has acknowledged Pause must win.
    await handler.play();
    releaseInitialPause.complete();
    expect(await connecting, CastConnectResult.connected);
    await waitUntilPlaying();
    expect(handler.audioPlayer.playing, isFalse);

    await handler.pause();
    await Future<void>.delayed(Duration.zero);
    expect(handler.playbackState.value.playing, isFalse);
    await handler.seek(const Duration(seconds: 5));
    await handler.play();
    await waitUntilPlaying();

    // The same video can appear more than once in the queue. It must load
    // again when the entry changes, and just the latest pending entry wins.
    final original = handler.mediaItem.value!;
    handler.mediaItem.add(original.copyWith(id: 'entry-2', title: 'Second'));
    await intermediateLoad.future.timeout(const Duration(seconds: 3));
    handler.mediaItem.add(original.copyWith(id: 'entry-3', title: 'Skipped'));
    handler.mediaItem.add(original.copyWith(id: 'entry-4', title: 'Latest'));
    await Future<void>.delayed(Duration.zero);
    releaseIntermediate.complete();
    await latestLoad.future.timeout(const Duration(seconds: 3));
    await waitUntilPlaying();

    // Stopping on the TV remote in the middle of a track must not be
    // treated as a natural end and advance Zenify's queue.
    stoppedOnReceiver = true;
    final stopped = Completer<void>();
    void observeStop() {
      if (cast.state.value == SessionState.idle) stopped.complete();
    }

    cast.state.addListener(observeStop);
    try {
      await stopped.future.timeout(const Duration(seconds: 3));
      expect(handler.nextRequests, 0);
      expect(CastManager.activeTrackEnded, isFalse);
    } finally {
      cast.state.removeListener(observeStop);
    }
    await handler.stop();

    expect(requests.where((request) => !request.startsWith('Get')), [
      'SetAVTransportURI',
      'Play',
      'Pause',
      'Play',
      'Pause',
      'Seek',
      'Play',
      'SetAVTransportURI',
      'Play',
      'SetAVTransportURI',
      'Play',
      'Stop',
    ]);
    expect(loads[1], contains('Second'));
    expect(loads[2], contains('Latest'));
    expect(CastManager.hasActiveSession, isFalse);
  });

  test('a failed cast load resumes local playback', () async {
    offlineMode.value = false;
    final handler = _TrackingAudioHandler()..continuePlayback = true;
    audioHandler = handler;
    final cast = CastManager.instance;
    final directory = await Directory.systemTemp.createTemp('zenify_cast_fail');
    final track = await File('${directory.path}/audio.m4a')
        .writeAsString('track');
    const trackId = 'dQw4w9WgXcQ';
    handler.mediaItem.add(
      const MediaItem(id: 'entry', title: 'Track', extras: {'ytid': trackId}),
    );
    userOfflineSongs.value = [
      {'ytid': trackId, 'audioPath': track.path},
    ];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      await request.drain<void>();
      request.response.statusCode = HttpStatus.internalServerError;
      await request.response.close();
    });
    addTearDown(() async {
      await cast.disconnect();
      await server.close(force: true);
      await handler.audioPlayer.dispose();
      userOfflineSongs.value = [];
      await directory.delete(recursive: true);
    });

    final result = await cast.connect(
      CastDevice(
        id: 'dlna-fail',
        name: 'DLNA receiver',
        protocol: CastProtocol.dlna,
        address: server.address,
        port: server.port,
        metadata: {
          'avTransportControlUrl':
              'http://${server.address.address}:${server.port}/control',
        },
      ),
    );
    expect(result, CastConnectResult.failed);
    expect(CastManager.hasActiveSession, isFalse);
    expect(handler.playRequests, 1);
  });

  test('pausing during a failing or cancelled connect stays paused', () async {
    offlineMode.value = false;
    final handler = _TrackingAudioHandler()..continuePlayback = true;
    audioHandler = handler;
    final cast = CastManager.instance;
    final directory = await Directory.systemTemp.createTemp('zenify_cast_r1');
    final track = await File('${directory.path}/audio.m4a')
        .writeAsString('track');
    const trackId = 'dQw4w9WgXcQ';
    handler.mediaItem.add(
      const MediaItem(id: 'entry', title: 'Track', extras: {'ytid': trackId}),
    );
    userOfflineSongs.value = [
      {'ytid': trackId, 'audioPath': track.path},
    ];
    var loads = 0;
    var releaseLoad = Completer<void>();
    var loadReceived = Completer<void>();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final action = request.headers
          .value('soapaction')
          ?.split('#')
          .last
          .replaceAll('"', '');
      await request.drain<void>();
      if (action == 'SetAVTransportURI') {
        loads++;
        if (!loadReceived.isCompleted) loadReceived.complete();
        await releaseLoad.future;
        request.response.statusCode = HttpStatus.internalServerError;
      }
      await request.response.close();
    });
    addTearDown(() async {
      if (!releaseLoad.isCompleted) releaseLoad.complete();
      await cast.disconnect();
      await server.close(force: true);
      await handler.audioPlayer.dispose();
      userOfflineSongs.value = [];
      await directory.delete(recursive: true);
    });
    final device = CastDevice(
      id: 'dlna-r1',
      name: 'DLNA receiver',
      protocol: CastProtocol.dlna,
      address: server.address,
      port: server.port,
      metadata: {
        'avTransportControlUrl':
            'http://${server.address.address}:${server.port}/control',
      },
    );
    const timeout = Duration(seconds: 3);

    // Pause while the receiver is still loading, then the load fails:
    // local playback must not resume against the pause.
    final failing = cast.connect(device);
    await loadReceived.future.timeout(timeout);
    await handler.pause();
    releaseLoad.complete();
    expect(await failing.timeout(timeout), CastConnectResult.failed);
    expect(handler.playRequests, 0);

    // Same pause, but the attempt is cancelled instead of failing.
    releaseLoad = Completer<void>();
    loadReceived = Completer<void>();
    final cancelling = cast.connect(device);
    await loadReceived.future.timeout(timeout);
    await handler.pause();
    cast.cancelConnect();
    releaseLoad.complete();
    expect(await cancelling.timeout(timeout), CastConnectResult.cancelled);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(loads, 2);
    expect(handler.playRequests, 0);
  });

  test('a slow receiver timing out on track switch resumes local playback', () async {
    offlineMode.value = false;
    final handler = _TrackingAudioHandler()..continuePlayback = true;
    audioHandler = handler;
    final cast = CastManager.instance;
    CastManager.loadMediaTimeoutOverride = const Duration(milliseconds: 300);
    final directory = await Directory.systemTemp.createTemp('zenify_cast_r6');
    final track = await File('${directory.path}/audio.m4a')
        .writeAsString('track');
    const trackId = 'dQw4w9WgXcQ';
    handler.mediaItem.add(
      const MediaItem(
        id: 'entry-1',
        title: 'Track',
        duration: Duration(seconds: 30),
        extras: {'ytid': trackId},
      ),
    );
    userOfflineSongs.value = [
      {'ytid': trackId, 'audioPath': track.path},
    ];
    var loads = 0;
    final heldLoads = <Completer<void>>[];
    final loadReceived = <Completer<void>>[
      Completer<void>(),
      Completer<void>(),
    ];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final action = request.headers
          .value('soapaction')
          ?.split('#')
          .last
          .replaceAll('"', '');
      await request.drain<void>();
      if (action == 'SetAVTransportURI') {
        loads++;
        if (loads == 2 || loads == 4) {
          final held = Completer<void>();
          heldLoads.add(held);
          loadReceived[loads ~/ 2 - 1].complete();
          await held.future;
        }
      }
      request.response.headers.contentType = ContentType('text', 'xml');
      final reply = switch (action) {
        'GetPositionInfo' =>
          '<TrackDuration>00:00:30</TrackDuration><RelTime>00:00:05</RelTime>',
        'GetTransportInfo' =>
          '<CurrentTransportState>PLAYING</CurrentTransportState>',
        _ => '',
      };
      request.response.write('<Envelope><Body>$reply</Body></Envelope>');
      await request.response.close();
    });
    addTearDown(() async {
      CastManager.loadMediaTimeoutOverride = null;
      for (final held in heldLoads) {
        if (!held.isCompleted) held.complete();
      }
      await cast.disconnect();
      await server.close(force: true);
      await handler.audioPlayer.dispose();
      userOfflineSongs.value = [];
      await directory.delete(recursive: true);
    });
    final device = CastDevice(
      id: 'dlna-r6',
      name: 'DLNA receiver',
      protocol: CastProtocol.dlna,
      address: server.address,
      port: server.port,
      metadata: {
        'avTransportControlUrl':
            'http://${server.address.address}:${server.port}/control',
      },
    );
    const timeout = Duration(seconds: 3);
    Future<void> waitUntilPlaying() => handler.playbackState
        .firstWhere((state) => state.playing)
        .timeout(timeout);

    expect(await cast.connect(device), CastConnectResult.connected);
    await waitUntilPlaying();
    // Skip to the next song; the receiver takes longer than the load
    // timeout to answer, so local playback must take over.
    handler.mediaItem.add(
      const MediaItem(
        id: 'entry-2',
        title: 'Next',
        duration: Duration(seconds: 30),
        extras: {'ytid': trackId},
      ),
    );
    await loadReceived[0].future.timeout(timeout);
    await Future<void>.delayed(const Duration(milliseconds: 900));
    expect(CastManager.hasActiveSession, isFalse);
    expect(handler.playRequests, 1);
    heldLoads[0].complete();

    // Same slow switch, but the user pauses while it loads: the timeout
    // must not undo that pause.
    expect(await cast.connect(device), CastConnectResult.connected);
    await waitUntilPlaying();
    handler.mediaItem.add(
      const MediaItem(
        id: 'entry-3',
        title: 'Third',
        duration: Duration(seconds: 30),
        extras: {'ytid': trackId},
      ),
    );
    await loadReceived[1].future.timeout(timeout);
    await handler.pause();
    await Future<void>.delayed(const Duration(milliseconds: 900));
    expect(CastManager.hasActiveSession, isFalse);
    expect(handler.playRequests, 1);
    heldLoads[1].complete();
  });

  test('a DLNA receiver that vanishes is released on pause', () async {
    offlineMode.value = false;
    final handler = _TrackingAudioHandler()..continuePlayback = true;
    audioHandler = handler;
    final cast = CastManager.instance;
    final directory = await Directory.systemTemp.createTemp('zenify_cast_a1');
    const trackId = 'dQw4w9WgXcQ';
    await _downloadedTrack(directory, trackId);
    handler.mediaItem.add(
      const MediaItem(
        id: 'entry',
        title: 'Track',
        duration: Duration(seconds: 30),
        extras: {'ytid': trackId},
      ),
    );
    final fake = await _DlnaFake.start();
    addTearDown(() async {
      await cast.disconnect();
      await fake.close();
      await handler.audioPlayer.dispose();
      userOfflineSongs.value = [];
      await directory.delete(recursive: true);
    });

    expect(await cast.connect(fake.device), CastConnectResult.connected);
    await handler.playbackState
        .firstWhere((state) => state.playing)
        .timeout(const Duration(seconds: 3));
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while (cast.position.value != const Duration(seconds: 5) &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(cast.position.value, const Duration(seconds: 5));
    // The TV is switched off: nothing answers on that address any more.
    await fake.close();
    await handler.pause().timeout(const Duration(seconds: 3));
    // A command failing right after a poll answered could be a Wi-Fi
    // blip, so the session is only handed back once the polls have been
    // silent for a while.
    final releaseDeadline = DateTime.now().add(const Duration(seconds: 9));
    while (CastManager.activeDevice.value != null &&
        DateTime.now().isBefore(releaseDeadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(CastManager.activeDevice.value, isNull);
    expect(handler.playbackState.value.playing, isFalse);
    // Local playback stays paused where the TV left the song.
    expect(handler.seeks, contains(const Duration(seconds: 5)));
    expect(handler.playRequests, 0);
  });

  test(
    'a DLNA command failing while polls still answer keeps the session',
    () async {
      offlineMode.value = false;
      final handler = _TrackingAudioHandler()..continuePlayback = true;
      audioHandler = handler;
      final cast = CastManager.instance;
      final directory = await Directory.systemTemp.createTemp(
        'zenify_cast_blip',
      );
      const trackId = 'dQw4w9WgXcQ';
      await _downloadedTrack(directory, trackId);
      handler.mediaItem.add(
        const MediaItem(
          id: 'entry',
          title: 'Track',
          duration: Duration(seconds: 30),
          extras: {'ytid': trackId},
        ),
      );
      final fake = await _DlnaFake.start();
      var dropPauses = true;
      fake.onAction = (action, request) async {
        if (action != 'Pause' || !dropPauses) return false;
        // The connection dies mid-command, twice (dart_cast retries once),
        // while the position polls keep being answered.
        (await request.response.detachSocket()).destroy();
        return true;
      };
      addTearDown(() async {
        await cast.disconnect();
        await fake.close();
        await handler.audioPlayer.dispose();
        userOfflineSongs.value = [];
        await directory.delete(recursive: true);
      });

      expect(await cast.connect(fake.device), CastConnectResult.connected);
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (cast.position.value != const Duration(seconds: 5) &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(cast.position.value, const Duration(seconds: 5));

      await handler.pause().timeout(const Duration(seconds: 3));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      // The receiver is still answering polls: a blip must not hand the
      // song back to this device.
      expect(CastManager.hasActiveSession, isTrue);

      dropPauses = false;
      await handler.pause().timeout(const Duration(seconds: 3));
      expect(fake.requests, contains('Pause'));
      expect(CastManager.hasActiveSession, isTrue);
    },
  );

  test(
    'a DLNA command failing before the first poll keeps the session',
    () async {
      // The receiver just answered the load, so it is there: a Wi-Fi
      // failure on the first command after it, before any position poll
      // has answered, is a blip until the polls stay silent, not a
      // vanished TV to hand the song back from at once.
      offlineMode.value = false;
      final handler = _TrackingAudioHandler()..continuePlayback = true;
      audioHandler = handler;
      final cast = CastManager.instance;
      final directory = await Directory.systemTemp.createTemp('zenify_cast_c2');
      const trackId = 'dQw4w9WgXcQ';
      await _downloadedTrack(directory, trackId);
      handler.mediaItem.add(
        const MediaItem(
          id: 'entry',
          title: 'Track',
          duration: Duration(seconds: 30),
          extras: {'ytid': trackId},
        ),
      );
      final fake = await _DlnaFake.start();
      addTearDown(() async {
        await cast.disconnect();
        await fake.close();
        await handler.audioPlayer.dispose();
        userOfflineSongs.value = [];
        await directory.delete(recursive: true);
      });

      expect(await cast.connect(fake.device), CastConnectResult.connected);
      // The Wi-Fi drops right after the load, before the first poll.
      await fake.close();
      await handler.pause().timeout(const Duration(seconds: 3));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(CastManager.hasActiveSession, isTrue);
    },
  );

  test('casting a restored SponsorBlock song starts the receiver at the '
      'whole-song position', () async {
    // The queue was saved at 2:30 of a song whose 1:00-1:30 segment
    // SponsorBlock cuts. Before Play the bar shows 1:00 into the second
    // clip; the receiver gets the whole song, so it must start at 2:30,
    // not at 1:00 inside the cut segment.
    offlineMode.value = false;
    sponsorBlockSupport.value = true;
    final directory = await Directory.systemTemp.createTemp('zenify_cast_c1');
    final track = await File('${directory.path}/audio.m4a')
        .writeAsString('track');
    userOfflineSongs.value = [
      {
        'ytid': 'bbb',
        'title': 'Song bbb',
        'artist': 'Artist',
        'audioPath': track.path,
        'sponsorSegments': [
          {'start': 60, 'end': 90},
        ],
      },
    ];
    final box = Hive.box('userNoBackup');
    await box.clear();
    await box.put('playbackQueue', {
      'version': 1,
      'songs': [
        {
          'ytid': 'bbb',
          'queueEntryId': 'entry-bbb',
          'title': 'Song bbb',
          'artist': 'Artist',
          'duration': 300,
        },
      ],
      'index': 0,
      'keepGoing': false,
    });
    await box.put('playbackQueuePosition', {
      'entry': 'entry-bbb',
      'ms': 150000,
    });
    final handler = audioHandler = MusifyAudioHandler();
    final cast = CastManager.instance;
    final fake = await _DlnaFake.start();
    addTearDown(() async {
      sponsorBlockSupport.value = false;
      await cast.disconnect();
      await fake.close();
      await handler.audioPlayer.dispose();
      userOfflineSongs.value = [];
      await box.clear();
      await directory.delete(recursive: true);
    });

    expect(handler.currentPositionData.position, const Duration(seconds: 60));
    expect(await cast.connect(fake.device), CastConnectResult.connected);
    // The start position reaches a DLNA receiver as a deferred Seek
    // once it reports PLAYING.
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!fake.requests.contains('Seek') &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    final seek = fake.bodies[fake.requests.indexOf('Seek')];
    expect(seek, contains('<Target>00:02:30</Target>'));
  });

  test('stopping a slow receiver restores the local position first', () async {
    offlineMode.value = false;
    final handler = _TrackingAudioHandler()..continuePlayback = true;
    audioHandler = handler;
    final cast = CastManager.instance;
    final directory = await Directory.systemTemp.createTemp('zenify_cast_a1b');
    const trackId = 'dQw4w9WgXcQ';
    await _downloadedTrack(directory, trackId);
    handler.mediaItem.add(
      const MediaItem(
        id: 'entry',
        title: 'Track',
        duration: Duration(seconds: 30),
        extras: {'ytid': trackId},
      ),
    );
    final fake = await _DlnaFake.start();
    final stopReceived = Completer<void>();
    final releaseStop = Completer<void>();
    fake.onAction = (action, request) async {
      if (action != 'Stop') return false;
      if (!stopReceived.isCompleted) stopReceived.complete();
      await releaseStop.future;
      return false;
    };
    addTearDown(() async {
      if (!releaseStop.isCompleted) releaseStop.complete();
      await cast.disconnect();
      await fake.close();
      await handler.audioPlayer.dispose();
      userOfflineSongs.value = [];
      await directory.delete(recursive: true);
    });

    expect(await cast.connect(fake.device), CastConnectResult.connected);
    // Wait for a poll to report the receiver at 0:05.
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while (cast.position.value != const Duration(seconds: 5) &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(cast.position.value, const Duration(seconds: 5));

    final stopping = cast.disconnect();
    await stopReceived.future.timeout(const Duration(seconds: 3));
    // The receiver is still answering Stop, but the local position must
    // already be where the TV left it.
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(handler.seeks, contains(const Duration(seconds: 5)));
    releaseStop.complete();
    await stopping.timeout(const Duration(seconds: 3));
    expect(CastManager.hasActiveSession, isFalse);
  });

  test(
    'pausing during a track switch whose cast URL fails stays paused',
    () async {
      offlineMode.value = false;
      final handler = _TrackingAudioHandler()..continuePlayback = true;
      audioHandler = handler;
      final cast = CastManager.instance;
      final directory = await Directory.systemTemp.createTemp('zenify_cast_a2');
      const trackId = 'dQw4w9WgXcQ';
      await _downloadedTrack(directory, trackId);
      MediaItem entry(String id, String ytid) => MediaItem(
        id: id,
        title: 'Track $id',
        duration: const Duration(seconds: 30),
        extras: {'ytid': ytid},
      );
      handler.mediaItem.add(entry('entry-1', trackId));
      final fake = await _DlnaFake.start();
      final secondLoad = Completer<void>();
      final releaseSecondLoad = Completer<void>();
      fake.onAction = (action, request) async {
        if (action == 'SetAVTransportURI' && fake.loads == 2) {
          secondLoad.complete();
          await releaseSecondLoad.future;
        }
        return false;
      };
      addTearDown(() async {
        if (!releaseSecondLoad.isCompleted) releaseSecondLoad.complete();
        await cast.disconnect();
        await fake.close();
        await handler.audioPlayer.dispose();
        userOfflineSongs.value = [];
        await directory.delete(recursive: true);
      });

      expect(await cast.connect(fake.device), CastConnectResult.connected);
      await handler.playbackState
          .firstWhere((state) => state.playing)
          .timeout(const Duration(seconds: 3));
      // Skip twice: the second switch waits behind the held load, and its
      // own media cannot be resolved (a local file that is not there), so
      // the cast fails before loadMedia is ever reached.
      handler.mediaItem.add(entry('entry-2', trackId));
      await secondLoad.future.timeout(const Duration(seconds: 3));
      handler.mediaItem.add(entry('entry-3', 'local:missing'));
      await Future<void>.delayed(Duration.zero);
      await handler.pause();
      releaseSecondLoad.complete();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(CastManager.hasActiveSession, isFalse);
      expect(handler.playRequests, 0);
    },
  );

  test('a failed local load does not skip the song on the receiver', () async {
    offlineMode.value = false;
    final handler = _LocalFailingHandler()..continuePlayback = true;
    audioHandler = handler;
    final cast = CastManager.instance;
    final directory = await Directory.systemTemp.createTemp('zenify_cast_a4');
    const trackId = 'dQw4w9WgXcQ';
    await _downloadedTrack(directory, trackId);
    Map song(String title) => {
      'ytid': trackId,
      'title': title,
      'artist': 'Artist',
      'duration': 30,
    };
    await handler.addPlaylistToQueue(
      [song('First'), song('Second'), song('Third')],
      replace: true,
      startIndex: 0,
      shuffle: false,
    );
    final fake = await _DlnaFake.start();
    addTearDown(() async {
      await cast.disconnect();
      await fake.close();
      await handler.audioPlayer.dispose();
      userOfflineSongs.value = [];
      await directory.delete(recursive: true);
    });

    expect(await cast.connect(fake.device), CastConnectResult.connected);
    await handler.playbackState
        .firstWhere((state) => state.playing)
        .timeout(const Duration(seconds: 3));
    await handler.skipToSong(1);
    // The receiver loads "Second" while the local load of it fails. The
    // error retry would skip to "Third" two seconds later.
    await Future<void>.delayed(const Duration(milliseconds: 2600));
    expect(handler.currentQueueIndex, 1);
    expect(fake.loads, 2);
    expect(CastManager.hasActiveSession, isTrue);

    // The receiver was at 0:05 (its position reports say so). Letting the
    // session go leaves the song there, not back at 0:00, even though the
    // local load of it never succeeded.
    await cast.disconnect();
    expect(handler.currentPositionData.position, const Duration(seconds: 5));
    // And it is saved against this entry, so Play reloads it from there
    // instead of starting the song over.
    final saved = Hive.box('userNoBackup').get('playbackQueuePosition');
    expect(saved['entry'], handler.currentSong?['queueEntryId']);
    expect(saved['ms'], 5000);
  });

  test('a local load failing during a track switch saves no position from '
      'the song before it', () async {
    // "First" is at 0:05 on the receiver when the switch to "Second"
    // starts. The local load of "Second" fails at once, while the
    // receiver is still loading it, so the position at hand is still
    // "First"'s. Saving it against "Second" would resume that song
    // from where the one before it left off.
    offlineMode.value = false;
    final handler = _LocalFailingHandler()..continuePlayback = true;
    audioHandler = handler;
    final cast = CastManager.instance;
    final directory = await Directory.systemTemp.createTemp('zenify_cast_c3');
    const trackId = 'dQw4w9WgXcQ';
    await _downloadedTrack(directory, trackId);
    Map song(String title) => {
      'ytid': trackId,
      'title': title,
      'artist': 'Artist',
      'duration': 30,
    };
    await handler.addPlaylistToQueue(
      [song('First'), song('Second')],
      replace: true,
      startIndex: 0,
      shuffle: false,
    );
    final fake = await _DlnaFake.start();
    fake.onAction = (action, request) async {
      // Once "Second" is loading, no poll answers: the receiver's
      // position stays at the 0:00 it was handed, so only a stale
      // saved spot could put the song anywhere else.
      if (action != 'GetPositionInfo' || fake.loads < 2) return false;
      (await request.response.detachSocket()).destroy();
      return true;
    };
    addTearDown(() async {
      await cast.disconnect();
      await fake.close();
      await handler.audioPlayer.dispose();
      userOfflineSongs.value = [];
      await directory.delete(recursive: true);
    });

    expect(await cast.connect(fake.device), CastConnectResult.connected);
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while (cast.position.value != const Duration(seconds: 5) &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(cast.position.value, const Duration(seconds: 5));

    await handler.skipToSong(1);
    final loadDeadline = DateTime.now().add(const Duration(seconds: 3));
    while (fake.loads < 2 && DateTime.now().isBefore(loadDeadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(fake.loads, 2);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(CastManager.hasActiveSession, isTrue);

    await cast.disconnect();
    expect(handler.currentPositionData.position, Duration.zero);
  });

  test('previous right after next steps back while the receiver still '
      'reports the song before', () async {
    // "First" is at 0:05 on the TV when Next moves to "Second", whose
    // load the receiver has not answered yet: the position at hand is
    // still "First"'s. Previous then must step back to "First", not
    // restart "Second" for being five seconds in and race the load
    // that is still in flight.
    offlineMode.value = false;
    final handler = _LocalFailingHandler()..continuePlayback = true;
    audioHandler = handler;
    final cast = CastManager.instance;
    final directory = await Directory.systemTemp.createTemp('zenify_cast_k1');
    const trackId = 'dQw4w9WgXcQ';
    await _downloadedTrack(directory, trackId);
    Map song(String title) => {
      'ytid': trackId,
      'title': title,
      'artist': 'Artist',
      'duration': 30,
    };
    await handler.addPlaylistToQueue(
      [song('First'), song('Second')],
      replace: true,
      startIndex: 0,
      shuffle: false,
    );
    final fake = await _DlnaFake.start();
    final releaseSecondLoad = Completer<void>();
    fake.onAction = (action, request) async {
      if (action == 'SetAVTransportURI' && fake.loads == 2) {
        await releaseSecondLoad.future;
      }
      return false;
    };
    addTearDown(() async {
      if (!releaseSecondLoad.isCompleted) releaseSecondLoad.complete();
      await cast.disconnect();
      await fake.close();
      await handler.audioPlayer.dispose();
      userOfflineSongs.value = [];
      await directory.delete(recursive: true);
    });

    expect(await cast.connect(fake.device), CastConnectResult.connected);
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while (cast.position.value != const Duration(seconds: 5) &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(cast.position.value, const Duration(seconds: 5));

    await handler.skipToSong(1);
    final loadDeadline = DateTime.now().add(const Duration(seconds: 3));
    while (fake.loads < 2 && DateTime.now().isBefore(loadDeadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(fake.loads, 2);
    expect(handler.currentQueueIndex, 1);
    // The receiver has not taken "Second" yet; its position is the
    // one "First" left it at.
    cast.position.value = const Duration(seconds: 5);

    unawaited(handler.skipToPrevious());
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(handler.currentQueueIndex, 0);

    releaseSecondLoad.complete();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(CastManager.hasActiveSession, isTrue);
    expect(handler.currentQueueIndex, 0);
  });

  test('live media is refused before connecting to a receiver', () async {
    offlineMode.value = false;
    final handler = audioHandler = MusifyAudioHandler();
    final cast = CastManager.instance;
    handler.mediaItem.add(
      const MediaItem(
        id: 'live',
        title: 'Live',
        extras: {'ytid': 'dQw4w9WgXcQ', 'isLive': true},
      ),
    );
    var requests = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      requests++;
      await request.drain<void>();
      await request.response.close();
    });
    addTearDown(() async {
      await cast.disconnect();
      await server.close(force: true);
      await handler.audioPlayer.dispose();
    });

    final result = await cast.connect(
      CastDevice(
        id: 'dlna-live',
        name: 'DLNA receiver',
        protocol: CastProtocol.dlna,
        address: server.address,
        port: server.port,
        metadata: {
          'avTransportControlUrl':
              'http://${server.address.address}:${server.port}/control',
        },
      ),
    );
    expect(result, CastConnectResult.failed);
    expect(requests, 0);
    expect(CastManager.hasActiveSession, isFalse);
  });

  test('swapping from the receiver needs a controller that came in over '
      'the WebSocket link', () async {
    // An older controller entered over plain HTTP: it has no link to
    // connect back to, so swapping would only release its session and
    // fail. Nothing may be released or even contacted.
    offlineMode.value = false;
    remoteControlEnabled.value = true;
    addTearDown(() => remoteControlEnabled.value = false);
    final handler = audioHandler = MusifyAudioHandler();
    addTearDown(handler.audioPlayer.dispose);
    handler.mediaItem.add(
      const MediaItem(
        id: 'entry',
        title: 'Track',
        extras: {'ytid': 'dQw4w9WgXcQ'},
      ),
    );
    var requests = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      requests++;
      await request.drain<void>();
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
    });

    final connecting = <Object?>[];
    void recordConnecting() =>
        connecting.add(CastManager.instance.connecting.value?.id);
    CastManager.instance.connecting.addListener(recordConnecting);
    addTearDown(
      () => CastManager.instance.connecting.removeListener(recordConnecting),
    );

    final result = await CastManager.instance.swapFromReceiver(
      ZenifyConnectPeer(
        id: 'BBBBBBBBBBBBBBBBBBBBBB',
        name: 'Old phone',
        host: '127.0.0.1',
        port: server.port,
        paired: true,
        epoch: 'AAAAAAAAAAAAAAAAAAAAAA',
      ),
    );

    expect(result, CastConnectResult.failed);
    expect(requests, 0);
    // It never even started connecting back.
    expect(connecting.whereType<String>(), isEmpty);
  });

  test('unknown receiver duration clears the previous total', () async {
    final handler = audioHandler = MusifyAudioHandler();
    addTearDown(handler.audioPlayer.dispose);
    handler.mediaItem.add(
      const MediaItem(
        id: 'entry',
        title: 'Track',
        duration: Duration(minutes: 3),
        extras: {'ytid': 'abc'},
      ),
    );
    handler.updateCastMediaDuration(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(handler.mediaItem.value?.duration, isNull);
  });

  group('CastManager.isNaturalTrackEnd', () {
    test('known playback progress distinguishes stopping from completion', () {
      const duration = Duration(seconds: 30);
      bool endedAt(int seconds) => CastManager.isNaturalTrackEnd(
        before: SessionState.playing,
        next: SessionState.idle,
        loadingMedia: false,
        switchingItem: false,
        duration: duration,
        lastProgress: Duration(seconds: seconds),
      );
      expect(endedAt(5), isFalse);
      expect(endedAt(29), isTrue);
    });

    test('detects playing or buffering -> idle when not switching tracks', () {
      expect(
        CastManager.isNaturalTrackEnd(
          before: SessionState.playing,
          next: SessionState.idle,
          loadingMedia: false,
          switchingItem: false,
        ),
        isTrue,
      );
      expect(
        CastManager.isNaturalTrackEnd(
          before: SessionState.buffering,
          next: SessionState.idle,
          loadingMedia: false,
          switchingItem: false,
        ),
        isTrue,
      );
    });

    test('ignores idle transitions during media load or track switch', () {
      expect(
        CastManager.isNaturalTrackEnd(
          before: SessionState.playing,
          next: SessionState.idle,
          loadingMedia: true,
          switchingItem: false,
        ),
        isFalse,
      );
      expect(
        CastManager.isNaturalTrackEnd(
          before: SessionState.playing,
          next: SessionState.idle,
          loadingMedia: false,
          switchingItem: true,
        ),
        isFalse,
      );
      expect(
        CastManager.isNaturalTrackEnd(
          before: SessionState.paused,
          next: SessionState.idle,
          loadingMedia: false,
          switchingItem: false,
        ),
        isFalse,
      );
    });
  });

  group('CastManager.mediaTypeFor', () {
    test('detects HLS, WebM/MKV, MPEG-TS and defaults to MP4', () {
      expect(
        CastManager.mediaTypeFor('https://example.com/live/master.m3u8'),
        CastMediaType.hls,
      );
      expect(CastManager.mediaTypeFor('/music/track.webm'), CastMediaType.mkv);
      expect(
        CastManager.mediaTypeFor(
          'https://rr1---sn.googlevideo.com/videoplayback?mime=audio%2Fwebm',
        ),
        CastMediaType.mkv,
      );
      expect(
        CastManager.mediaTypeFor('/music/stream.ts'),
        CastMediaType.mpegTs,
      );
      expect(CastManager.mediaTypeFor('/music/track.m4a'), CastMediaType.mp4);
    });
  });

  test('a receiver repeating the duration republishes nothing', () async {
    final handler = audioHandler = MusifyAudioHandler();
    addTearDown(handler.audioPlayer.dispose);
    handler.mediaItem.add(
      const MediaItem(id: 'entry', title: 'Track', extras: {'ytid': 'abc'}),
    );
    handler.updateCastMediaDuration(const Duration(minutes: 3));
    await Future<void>.delayed(Duration.zero);
    var states = 0;
    final watch = handler.playbackState.skip(1).listen((_) => states++);
    addTearDown(watch.cancel);
    handler
      ..updateCastMediaDuration(const Duration(minutes: 3))
      ..updateCastMediaDuration(const Duration(minutes: 3));
    await Future<void>.delayed(Duration.zero);
    expect(states, 0);
    expect(handler.mediaItem.value?.duration, const Duration(minutes: 3));
  });
}
