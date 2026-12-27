import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:musify/services/audio_service.dart';

void main() {
  final source = AudioSource.file('/tmp/glory-box.m4a');

  List<ClippingAudioSource> clipsOf(AudioSource? built) =>
      built!.sequence.cast<ClippingAudioSource>();

  test('outro cut to the end leaves no clip starting past the song', () {
    // Glory Box: 5:08 offline, SponsorBlock removes the last 8 seconds.
    // Segment ends are stored ceiled to whole seconds, so the outro can
    // end at 309 on a 308 second song.
    final built = MusifyAudioHandler.buildSkippedAudioSource(source, [
      {'start': 300, 'end': 309},
    ], songDuration: const Duration(seconds: 308));

    final clips = clipsOf(built);
    expect(clips, hasLength(1));
    expect(clips.single.start, Duration.zero);
    expect(clips.single.end, const Duration(seconds: 300));
  });

  test('middle and intro cuts keep the tail clip', () {
    final built = MusifyAudioHandler.buildSkippedAudioSource(source, [
      {'start': 0, 'end': 10},
      {'start': 100, 'end': 120},
    ], songDuration: const Duration(seconds: 308));

    final clips = clipsOf(built);
    expect(clips.map((clip) => clip.start), [
      const Duration(seconds: 10),
      const Duration(seconds: 120),
    ]);
    expect(clips.last.end, isNull);
  });

  test('unknown duration keeps the previous behaviour', () {
    final built = MusifyAudioHandler.buildSkippedAudioSource(source, [
      {'start': 300, 'end': 309},
    ]);

    expect(clipsOf(built).last.start, const Duration(seconds: 309));
  });
}
