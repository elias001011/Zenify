import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_media_kit/mediakit_player.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:media_kit/media_kit.dart';

import '../support/audio_fixture.dart';
import '../support/native_guard.dart';

void main() {
  final library = Platform.environment['MUSIFY_TEST_LIBMPV'];
  test(
    'a tail clip starting at the listed length completes and advances',
    () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final previousMode = NativePlayer.test;
      NativePlayer.test = true;
      addTearDown(() => NativePlayer.test = previousMode);
      MediaKit.ensureInitialized(libmpv: library);
      // Four seconds of silence: the listed length is 4 and an outro
      // cut stored ending at 5 (ceiled) makes the builder start the
      // tail clip at 4, the real end of the song. That clip must
      // complete so the queue advances, not error like a clip
      // starting past the song. Starting just before the end, the
      // sub-second remainder case, must complete too.
      final dir = await Directory.systemTemp.createTemp('sponsor-tail');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/song.wav');
      await file.writeAsBytes(silentWav(size: 16000 * 4));

      for (final tailStartMs in [3600, 4000]) {
        final player = MediaKitPlayer('sponsor-tail-$tailStartMs');
        await player.ready();
        await player.setVolume(SetVolumeRequest(volume: 0));
        final events = <PlaybackEventMessage>[];
        final subscription = player.playbackEventMessageStream.listen(
          events.add,
        );
        final uri = ProgressiveAudioSourceMessage(
          id: 'song$tailStartMs',
          uri: file.uri.toString(),
        );
        final source = ConcatenatingAudioSourceMessage(
          id: '',
          useLazyPreparation: true,
          shuffleOrder: [0, 1],
          children: [
            ClippingAudioSourceMessage(
              id: 'main$tailStartMs',
              child: uri,
              start: Duration.zero,
              end: const Duration(seconds: 1),
            ),
            ClippingAudioSourceMessage(
              id: 'tail$tailStartMs',
              child: uri,
              start: Duration(milliseconds: tailStartMs),
            ),
          ],
        );
        await player
            .load(LoadRequest(audioSourceMessage: source))
            .timeout(const Duration(seconds: 15));
        final completed = player.playbackEventMessageStream.firstWhere(
          (event) => event.processingState == ProcessingStateMessage.completed,
        );
        await player.play(PlayRequest());
        await completed.timeout(const Duration(seconds: 10));
        expect(
          events.where((event) => event.errorCode != null),
          isEmpty,
          reason: 'tail starting at ${tailStartMs}ms',
        );
        expect(
          events.map((event) => event.currentIndex),
          contains(1),
          reason: 'tail starting at ${tailStartMs}ms',
        );
        await player.pause(PauseRequest());
        await bounded('player.release', player.release);
        await subscription.cancel();
      }
    },
    skip: library == null
        ? 'Set MUSIFY_TEST_LIBMPV to run the native backend regression'
        : false,
    timeout: const Timeout(Duration(seconds: 90)),
  );
}
