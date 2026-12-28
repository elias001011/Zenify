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

  test('outro ending exactly at the duration leaves no tail clip', () {
    final built = MusifyAudioHandler.buildSkippedAudioSource(source, [
      {'start': 300, 'end': 308},
    ], songDuration: const Duration(seconds: 308));

    expect(clipsOf(built), hasLength(1));
  });

  test('a later segment well past the listed length is kept', () {
    // A segment starting past the listed length proves that length is
    // not the song's own, so the music around it is not dropped either.
    final built = MusifyAudioHandler.buildSkippedAudioSource(source, [
      {'start': 290, 'end': 309},
      {'start': 311, 'end': 312},
    ], songDuration: const Duration(seconds: 308));

    final clips = clipsOf(built);
    expect(clips.map((clip) => clip.start), [
      Duration.zero,
      const Duration(seconds: 309),
      const Duration(seconds: 312),
    ]);
    expect(clips[1].end, const Duration(seconds: 311));
    expect(clips.last.end, isNull);
  });

  test('a cut covering the whole song falls back to no clipping', () {
    final built = MusifyAudioHandler.buildSkippedAudioSource(source, [
      {'start': 0, 'end': 309},
    ], songDuration: const Duration(seconds: 308));

    expect(built, isNull);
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

  test('a middle cut past a wrong short duration keeps the rest', () {
    // The stored duration can be wrong and short (e.g. a top song that
    // arrived without one and picked up a bad value): a cut running well
    // past it is a middle cut, not the outro, so the song must not end
    // at that cut when playback comes back to it.
    final built = MusifyAudioHandler.buildSkippedAudioSource(source, [
      {'start': 80, 'end': 130},
    ], songDuration: const Duration(seconds: 100));

    final clips = clipsOf(built);
    expect(clips.map((clip) => clip.start), [
      Duration.zero,
      const Duration(seconds: 130),
    ]);
    expect(clips.first.end, const Duration(seconds: 80));
    expect(clips.last.end, isNull);
  });

  test('later real segments past a wrong short duration are kept', () {
    final built = MusifyAudioHandler.buildSkippedAudioSource(source, [
      {'start': 100, 'end': 121},
      {'start': 200, 'end': 220},
    ], songDuration: const Duration(seconds: 120));

    final clips = clipsOf(built);
    expect(clips.map((clip) => clip.start), [
      Duration.zero,
      const Duration(seconds: 121),
      const Duration(seconds: 220),
    ]);
    expect(clips[1].end, const Duration(seconds: 200));
    expect(clips.last.end, isNull);
  });

  test('outro ending just before the duration keeps its tail', () {
    // Stored ends are ceiled and the length is truncated, so a cut
    // reaching the end never ends before the listed length: ending
    // earlier means there is song after it, however close.
    for (final (end, listed) in [(307, 308), (198, 200), (98, 100)]) {
      final built = MusifyAudioHandler.buildSkippedAudioSource(source, [
        {'start': end - 7, 'end': end},
      ], songDuration: Duration(seconds: listed));

      final clips = clipsOf(built);
      expect(clips, hasLength(2), reason: 'end $end listed $listed');
      expect(clips.last.start, Duration(seconds: end));
      expect(clips.last.end, isNull);
    }
  });

  test('outro ending at the duration leaves no tail clip', () {
    final built = MusifyAudioHandler.buildSkippedAudioSource(source, [
      {'start': 300, 'end': 308},
    ], songDuration: const Duration(seconds: 308));

    final clips = clipsOf(built);
    expect(clips, hasLength(1));
    expect(clips.single.end, const Duration(seconds: 300));
  });

  test('unknown duration keeps the previous behaviour', () {
    final built = MusifyAudioHandler.buildSkippedAudioSource(source, [
      {'start': 300, 'end': 309},
    ]);

    expect(clipsOf(built).last.start, const Duration(seconds: 309));
  });

  test(
    'the end of the first clip kept as the length does not cut the rest',
    () {
      // Songs from an artist page come without a length: while the first
      // clip plays its end (100) is all there is, and it is saved with the
      // queue. Loading the song again must still play what follows the cut.
      final built = MusifyAudioHandler.buildSkippedAudioSource(source, [
        {'start': 100, 'end': 120},
        {'start': 200, 'end': 210},
      ], songDuration: const Duration(seconds: 100));

      final clips = clipsOf(built);
      expect(clips.map((clip) => clip.start), [
        Duration.zero,
        const Duration(seconds: 120),
        const Duration(seconds: 210),
      ]);
      expect(clips.last.end, isNull);
    },
  );

  test('a short cut right at the listed length never drops the rest', () {
    // 100 can be the end of the first clip kept as the length, or the real
    // one of a song whose last second is cut: the song plays whole.
    for (final end in [101, 102]) {
      final built = MusifyAudioHandler.buildSkippedAudioSource(source, [
        {'start': 100, 'end': end},
      ], songDuration: const Duration(seconds: 100));

      expect(built, isNull);
    }
  });

  test('a cut before one at the listed length is still skipped', () {
    final built = MusifyAudioHandler.buildSkippedAudioSource(source, [
      {'start': 0, 'end': 10},
      {'start': 308, 'end': 309},
    ], songDuration: const Duration(seconds: 308));

    final clip = clipsOf(built).single;
    expect(clip.start, const Duration(seconds: 10));
    expect(clip.end, isNull);
  });

  test('a cut ending just before an ambiguous one keeps the gap', () {
    // Dropping the ambiguous cut must not make the listed length trusted
    // again through the earlier cut: the kept gap and the rest play.
    final built = MusifyAudioHandler.buildSkippedAudioSource(source, [
      {'start': 90, 'end': 98},
      {'start': 100, 'end': 101},
    ], songDuration: const Duration(seconds: 100));

    final clips = clipsOf(built);
    expect(clips.map((clip) => clip.start), [
      Duration.zero,
      const Duration(seconds: 98),
    ]);
    expect(clips.last.end, isNull);
  });

  test('an intro cut before an ambiguous one is still skipped', () {
    final built = MusifyAudioHandler.buildSkippedAudioSource(source, [
      {'start': 0, 'end': 98},
      {'start': 100, 'end': 102},
    ], songDuration: const Duration(seconds: 100));

    final clip = clipsOf(built).single;
    expect(clip.start, const Duration(seconds: 98));
    expect(clip.end, isNull);
  });

  test('an ambiguous cut overlapping the outro adds no tail past the end', () {
    final built = MusifyAudioHandler.buildSkippedAudioSource(source, [
      {'start': 300, 'end': 309},
      {'start': 308, 'end': 309},
    ], songDuration: const Duration(seconds: 308));

    final clips = clipsOf(built);
    expect(clips, hasLength(1));
    expect(clips.single.end, const Duration(seconds: 300));
  });
}
