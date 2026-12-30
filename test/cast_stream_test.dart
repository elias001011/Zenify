import 'dart:io';

import 'package:dart_cast/dart_cast.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:musify/constants/clients.dart';
import 'package:musify/services/cast_manager.dart';
import 'package:musify/services/common_services.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

const _songId = 'aaaaaaaaaaa';

StreamManifestWithHeaders _audioOnlyManifest() => (
  manifest: StreamManifest([
    AudioOnlyStreamInfo.fromJson({
      'videoId': {'value': _songId},
      'tag': 140,
      'url': 'https://rr1---sn.googlevideo.com/videoplayback?mime=audio%2Fmp4',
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
  headers: {'user-agent': 'visionos-agent'},
);

MuxedStreamInfo _muxed(
  int tag,
  int bitrate,
  String container,
) => MuxedStreamInfo.fromJson({
  'videoId': {'value': _songId},
  'tag': tag,
  'url':
      'https://rr1---sn.googlevideo.com/videoplayback?itag=$tag&mime=video%2F$container',
  'container': {'name': container},
  'size': {'totalBytes': 1000},
  'bitrate': {'bitsPerSecond': bitrate},
  'audioCodec': 'mp4a.40.2',
  'videoCodec': 'avc1.42001e',
  'qualityLabel': '360p',
  'videoQuality': 'medium360',
  'videoResolution': {'width': 640, 'height': 360},
  'framerate': {'framesPerSecond': 30},
  'codec': 'video/$container; codecs="avc1.42001e, mp4a.40.2"',
});

StreamManifestWithHeaders _muxedManifest(List<MuxedStreamInfo> streams) => (
  manifest: StreamManifest(streams),
  headers: {'user-agent': 'android-agent'},
);

void main() {
  late Directory directory;
  final realManifestOf = manifestOf;
  final realMuxedManifestOf = muxedManifestOf;

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('musify_cast_stream');
    Hive.init(directory.path);
    for (final name in ['settings', 'user', 'userNoBackup', 'cache']) {
      await Hive.openBox(name);
    }
  });
  setUp(() {
    offlineMode.value = false;
    audioQualitySetting.value = 'high';
  });
  tearDown(() {
    manifestOf = realManifestOf;
    muxedManifestOf = realMuxedManifestOf;
  });
  tearDownAll(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  // The playback clients (visionOS/iOS producer) only serve adaptive,
  // audio-only streams: a DLNA TV told `video/mp4` cannot recognize the
  // fragmented audio-only MP4 they mint. The muxed lookup is what brings
  // the progressive H.264/AAC stream a TV can play.
  test('DLNA cast prefers the smallest muxed MP4 over audio-only', () async {
    var primaryCalls = 0;
    manifestOf = (_) async {
      primaryCalls++;
      return _audioOnlyManifest();
    };
    muxedManifestOf = (_) async =>
        _muxedManifest([_muxed(22, 900000, 'mp4'), _muxed(18, 444000, 'mp4')]);

    final stream = await fetchCastStream(_songId, preferMuxed: true);

    expect(stream?.url, contains('itag=18'));
    expect(stream?.headers, {'user-agent': 'android-agent'});
    expect(primaryCalls, 0);
  });

  test('DLNA cast falls back to audio MP4 when no muxed stream', () async {
    manifestOf = (_) async => _audioOnlyManifest();
    muxedManifestOf = (_) async => _muxedManifest([_muxed(43, 500000, 'webm')]);

    final stream = await fetchCastStream(_songId, preferMuxed: true);

    expect(stream?.url, contains('mime=audio%2Fmp4'));
    expect(stream?.headers, {'user-agent': 'visionos-agent'});
  });

  test('DLNA cast falls back to audio MP4 when muxed lookup fails', () async {
    manifestOf = (_) async => _audioOnlyManifest();
    muxedManifestOf = (_) => throw StateError('android client refused');

    final stream = await fetchCastStream(_songId, preferMuxed: true);

    expect(stream?.url, contains('mime=audio%2Fmp4'));
  });

  test('Chromecast cast never asks for a muxed stream', () async {
    manifestOf = (_) async => _audioOnlyManifest();
    muxedManifestOf = (_) => throw StateError('must not be called');

    final stream = await fetchCastStream(_songId);

    expect(stream?.url, contains('mime=audio%2Fmp4'));
  });

  group('CastManager.mediaTypeForFile', () {
    Future<File> fileWith(String name, List<int> bytes) async {
      final file = File('${directory.path}/$name');
      await file.writeAsBytes(bytes);
      return file;
    }

    // Downloads are named `.m4a` whatever container was picked, and the
    // high-quality pick is usually WebM/Opus: the extension cannot be
    // trusted to name what the receiver is being handed.
    test('WebM bytes under a .m4a name read as Matroska', () async {
      final file = await fileWith('song.m4a', [
        0x1A,
        0x45,
        0xDF,
        0xA3,
        0x93,
        0x42,
        0x82,
        0x88,
      ]);
      expect(await CastManager.mediaTypeForFile(file.path), CastMediaType.mkv);
      expect(
        await CastManager.mediaTypeForFile(
          file.path,
          protocol: CastProtocol.chromecast,
        ),
        CastMediaType.mp4,
      );
    });

    test('MP4 bytes read as MP4 whatever the name', () async {
      final file = await fileWith('song.opus', [
        0,
        0,
        0,
        0x18,
        0x66,
        0x74,
        0x79,
        0x70,
        0x6D,
        0x70,
        0x34,
        0x32,
      ]);
      expect(await CastManager.mediaTypeForFile(file.path), CastMediaType.mp4);
    });

    test('unknown bytes keep the extension guess', () async {
      final file = await fileWith('song.webm', [1, 2, 3]);
      expect(await CastManager.mediaTypeForFile(file.path), CastMediaType.mkv);
      expect(
        await CastManager.mediaTypeForFile('${directory.path}/missing.m4a'),
        CastMediaType.mp4,
      );
    });
  });

  test('a TV stream is read by exact ranges with its headers, and a refused '
      'one gives no source', () async {
    HttpOverrides.global = null;
    final body = List.generate(500, (i) => i % 251);
    final server = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      final response = request.response;
      if (request.headers.value('user-agent') != 'client') {
        response.statusCode = HttpStatus.forbidden;
      } else {
        final range = RegExp(r'bytes=(\d+)-(\d+)')
            .firstMatch(request.headers.value('range')!)!;
        final start = int.parse(range[1]!);
        final last = int.parse(range[2]!);
        response
          ..statusCode = HttpStatus.partialContent
          ..headers.contentType = ContentType('video', 'mp4')
          ..headers.set('content-range', 'bytes $start-$last/${body.length}')
          ..add(body.sublist(start, last + 1));
      }
      await response.close();
    });
    final url = 'http://127.0.0.1:${server.port}/stream';

    final source = await CastManager.tvSourceFor(url, {'user-agent': 'client'});
    expect(source!.length, 500);
    expect(source.contentType, 'video/mp4');
    final bytes = await (await source.read(100, 160)).expand((c) => c).toList();
    expect(bytes, body.sublist(100, 160));
    expect(await CastManager.tvSourceFor(url, {'user-agent': 'x'}), isNull);
  });
}
