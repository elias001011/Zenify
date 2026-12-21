import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'package:just_audio_media_kit/mediakit_player.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:media_kit/media_kit.dart';

import '../support/audio_fixture.dart';
import '../support/native_guard.dart';

void main() {
  final library = Platform.environment['MUSIFY_TEST_LIBMPV'];
  test(
    'native MPV loads nested clips repeatedly with headers and no disk cache errors',
    () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final previousMode = NativePlayer.test;
      NativePlayer.test = true;
      addTearDown(() => NativePlayer.test = previousMode);
      MediaKit.ensureInitialized(libmpv: library);
      final wav = silentWav();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var requests = 0;
      var authorized = 0;
      final serving = server.listen((request) async {
        requests++;
        if (request.headers.value('X-Musify-Test') != 'required') {
          request.response.statusCode = HttpStatus.forbidden;
          await request.response.close();
          return;
        }
        authorized++;
        final range = RegExp(r'bytes=(\d+)-(\d*)')
            .firstMatch(request.headers.value('range') ?? '');
        final start = range == null ? 0 : int.parse(range[1]!);
        final end = range == null || range[2]!.isEmpty
            ? wav.length - 1
            : int.parse(range[2]!).clamp(0, wav.length - 1);
        request.response.headers.contentType = ContentType('audio', 'wav');
        request.response.headers.set('accept-ranges', 'bytes');
        if (range != null) {
          request.response.statusCode = HttpStatus.partialContent;
          request.response.headers.set(
            'content-range',
            'bytes $start-$end/${wav.length}',
          );
        }
        request.response.contentLength = end - start + 1;
        request.response.add(wav.sublist(start, end + 1));
        await request.response.close();
      });
      addTearDown(() async {
        await server.close(force: true);
        await serving.cancel();
      });
      final logs = <String>[];
      await runZoned(
        () async {
          final player = MediaKitPlayer('native-regression');
          addTearDown(() => bounded('player.release', player.release));
          await player.ready();
          await player.setVolume(SetVolumeRequest(volume: 0));
          final events = <PlaybackEventMessage>[];
          final subscription = player.playbackEventMessageStream.listen(
            events.add,
          );
          addTearDown(subscription.cancel);
          for (var attempt = 0; attempt < 4; attempt++) {
            final uri = ProgressiveAudioSourceMessage(
              id: 'song$attempt',
              uri: 'http://127.0.0.1:${server.port}/audio.wav?attempt=$attempt',
              headers: {'X-Musify-Test': 'required'},
            );
            final clips = [
              ClippingAudioSourceMessage(
                id: 'first$attempt',
                child: uri,
                start: Duration.zero,
                end: const Duration(milliseconds: 250),
              ),
              ClippingAudioSourceMessage(
                id: 'last$attempt',
                child: uri,
                start: const Duration(milliseconds: 1500),
                end: const Duration(milliseconds: 1750),
              ),
            ];
            final source = ConcatenatingAudioSourceMessage(
              id: '',
              useLazyPreparation: true,
              shuffleOrder: [0],
              children: [
                ConcatenatingAudioSourceMessage(
                  id: 'sponsorblock$attempt',
                  useLazyPreparation: true,
                  shuffleOrder: [0, 1],
                  children: clips,
                ),
              ],
            );
            await player
                .load(LoadRequest(audioSourceMessage: source))
                .timeout(const Duration(seconds: 15));
            final completed = player.playbackEventMessageStream.firstWhere(
              (event) =>
                  event.processingState == ProcessingStateMessage.completed,
            );
            await player.play(PlayRequest());
            await completed.timeout(const Duration(seconds: 10));
            await player.pause(PauseRequest());
          }
          expect(events.where((event) => event.errorCode != null), isEmpty);
          expect(events.map((event) => event.currentIndex), contains(1));
        },
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) {
            logs.add(line);
          },
        ),
      );
      expect(requests, greaterThanOrEqualTo(8));
      expect(authorized, requests);
      expect(
        logs.where((line) => line.contains('Failed to create file cache')),
        isEmpty,
      );
      expect(JustAudioMediaKit.diskCache, false);
    },
    skip: library == null
        ? 'Set MUSIFY_TEST_LIBMPV to run the native backend regression'
        : false,
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'a seek into another clip lands at its position, not its start',
    () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final previousMode = NativePlayer.test;
      NativePlayer.test = true;
      addTearDown(() => NativePlayer.test = previousMode);
      MediaKit.ensureInitialized(libmpv: library);
      // Half a minute of silence behind a slow server, as a stream
      // would be when the TV hands playback back: jumping to the clip
      // that holds the resume point reloads the entry, and the seek
      // right after the jump must not be dropped by that load.
      final wav = silentWav(size: 16000 * 30);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final serving = server.listen((request) async {
        await Future<void>.delayed(const Duration(milliseconds: 250));
        final range = RegExp(r'bytes=(\d+)-(\d*)')
            .firstMatch(request.headers.value('range') ?? '');
        final start = range == null ? 0 : int.parse(range[1]!);
        final end = range == null || range[2]!.isEmpty
            ? wav.length - 1
            : int.parse(range[2]!).clamp(0, wav.length - 1);
        request.response.headers.contentType = ContentType('audio', 'wav');
        request.response.headers.set('accept-ranges', 'bytes');
        if (range != null) {
          request.response.statusCode = HttpStatus.partialContent;
          request.response.headers.set(
            'content-range',
            'bytes $start-$end/${wav.length}',
          );
        }
        request.response.contentLength = end - start + 1;
        request.response.add(wav.sublist(start, end + 1));
        await request.response.close();
      });
      addTearDown(() async {
        await server.close(force: true);
        await serving.cancel();
      });
      final player = MediaKitPlayer('native-clip-seek');
      addTearDown(() => bounded('player.release', player.release));
      await player.ready();
      await player.setVolume(SetVolumeRequest(volume: 0));
      final events = <PlaybackEventMessage>[];
      final subscription = player.playbackEventMessageStream.listen(events.add);
      addTearDown(subscription.cancel);
      final uri = ProgressiveAudioSourceMessage(
        id: 'song',
        uri: 'http://127.0.0.1:${server.port}/audio.wav',
      );
      // SponsorBlock cut 0:10-0:15 out.
      final source = ConcatenatingAudioSourceMessage(
        id: '',
        useLazyPreparation: true,
        shuffleOrder: [0, 1],
        children: [
          ClippingAudioSourceMessage(
            id: 'first',
            child: uri,
            start: Duration.zero,
            end: const Duration(seconds: 10),
          ),
          ClippingAudioSourceMessage(
            id: 'last',
            child: uri,
            start: const Duration(seconds: 15),
            end: const Duration(seconds: 29),
          ),
        ],
      );
      await player
          .load(LoadRequest(audioSourceMessage: source))
          .timeout(const Duration(seconds: 15));

      Future<void> seekIntoClip(int index, int seconds) async {
        events.clear();
        await player.seek(
          SeekRequest(
            position: Duration(seconds: seconds),
            index: index,
          ),
        );
        // The load the jump started settles, then a late reset to the
        // clip's start would show. Paused, the position must stay put.
        await Future<void>.delayed(const Duration(seconds: 3));
        final settled = events.lastWhere(
          (event) => event.currentIndex == index,
          orElse: () => throw TestFailure('never reached clip $index'),
        );
        expect(
          (settled.updatePosition - Duration(seconds: seconds)).abs(),
          lessThan(const Duration(seconds: 1)),
          reason:
              'clip $index settled at ${settled.updatePosition}, '
              'not 0:0$seconds',
        );
      }

      await seekIntoClip(1, 5);
      // Same clip again: a whole-song seek names the clip even when
      // playback is already in it.
      await seekIntoClip(1, 7);
      await seekIntoClip(0, 3);
      await seekIntoClip(1, 7);
    },
    skip: library == null
        ? 'Set MUSIFY_TEST_LIBMPV to run the native backend regression'
        : false,
    timeout: const Timeout(Duration(seconds: 90)),
  );

  for (final release in [false, true]) {
    test(
      'a native load aborts when ${release ? 'the player closes' : 'a new track loads'}',
      () async {
        TestWidgetsFlutterBinding.ensureInitialized();
        final previousMode = NativePlayer.test;
        NativePlayer.test = true;
        addTearDown(() => NativePlayer.test = previousMode);
        MediaKit.ensureInitialized(libmpv: library);
        final dir = await Directory.systemTemp.createTemp(
          'zenify_replace_load',
        );
        addTearDown(() => dir.delete(recursive: true));
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final requested = Completer<void>();
        final listener = server.listen((_) {
          // Keep the response open so mpv cannot finish loading this track.
          if (!requested.isCompleted) requested.complete();
        });
        addTearDown(() async {
          await server.close(force: true);
          await listener.cancel();
        });
        final player = MediaKitPlayer('native-load-interruption');
        var released = false;
        addTearDown(() async {
          if (!released) await bounded('player.release', player.release);
        });
        await player.ready();

        Future<LoadResponse> load(String id, String uri) => player.load(
          LoadRequest(
            audioSourceMessage: ProgressiveAudioSourceMessage(id: id, uri: uri),
          ),
        );
        final interrupted = expectLater(
          load('stalled', 'http://127.0.0.1:${server.port}/stalled.wav'),
          throwsA(
            isA<PlatformException>().having(
              (error) => error.code,
              'code',
              'abort',
            ),
          ),
        );
        await requested.future.timeout(const Duration(seconds: 5));
        if (release) {
          await player.release();
          released = true;
        } else {
          final track = await File('${dir.path}/track.wav')
              .writeAsBytes(silentWav());
          final result = await load('ready', track.uri.toString());
          expect(result.duration, greaterThan(Duration.zero));
        }
        await interrupted.timeout(const Duration(seconds: 3));
      },
      skip: library == null
          ? 'Set MUSIFY_TEST_LIBMPV to test the native backend'
          : false,
      timeout: const Timeout(Duration(seconds: 25)),
    );
  }
}
