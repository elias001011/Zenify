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
    // end at 309 on a 308 second song. The tail clip starts at the
    // listed length instead of the cut end: at or just before the real
    // end it plays the sub-second remainder and the queue advances,
    // where a clip starting at 309 only errored.
    final built = MusifyAudioHandler.buildSkippedAudioSource(source, [
      {'start': 300, 'end': 309},
    ], songDuration: const Duration(seconds: 308));

    final clips = clipsOf(built);
    expect(clips, hasLength(2));
    expect(clips.first.start, Duration.zero);
    expect(clips.first.end, const Duration(seconds: 300));
    expect(clips.last.start, const Duration(seconds: 308));
    expect(clips.last.end, isNull);
  });

  test('a middle cut ending at or just past the listed length keeps '
      'the rest of the song', () {
    // The same numbers are a middle cut when the listed length is
    // wrong and short (90-102 on a song listed as 100 but really
    // 180): nothing tells it apart from an outro, so the tail must
    // never be dropped. It starts at the listed length, playing at
    // most the last two seconds of the cut before the rest.
    for (final end in [100, 101, 102]) {
      final built = MusifyAudioHandler.buildSkippedAudioSource(source, [
        {'start': 90, 'end': end},
      ], songDuration: const Duration(seconds: 100));

      final clips = clipsOf(built);
      expect(clips, hasLength(2), reason: 'end $end');
      expect(clips.first.end, const Duration(seconds: 90));
      // Ending exactly at the listed length starts a second earlier:
      // a length rounded up can sit past the real end.
      expect(
        clips.last.start,
        Duration(seconds: end == 100 ? 99 : 100),
        reason: 'end $end',
      );
      expect(clips.last.end, isNull);
    }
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

  test('a cut covering the whole listed song keeps only the tail', () {
    // Either the whole song is cut or the listed length is wrong and
    // short: starting the tail at the listed length is right for
    // both, and never starts past the song.
    final built = MusifyAudioHandler.buildSkippedAudioSource(source, [
      {'start': 0, 'end': 309},
    ], songDuration: const Duration(seconds: 308));

    final clip = clipsOf(built).single;
    expect(clip.start, const Duration(seconds: 308));
    expect(clip.end, isNull);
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

  test('outro ending at the duration starts its tail a second early', () {
    // 308 can be the real length rounded up from 307.2: a tail
    // starting at 308 would start past the song and only error.

    final built = MusifyAudioHandler.buildSkippedAudioSource(source, [
      {'start': 300, 'end': 308},
    ], songDuration: const Duration(seconds: 308));

    final clips = clipsOf(built);
    expect(clips, hasLength(2));
    expect(clips.first.end, const Duration(seconds: 300));
    expect(clips.last.start, const Duration(seconds: 307));
    expect(clips.last.end, isNull);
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
    expect(clips, hasLength(2));
    expect(clips.first.end, const Duration(seconds: 300));
    expect(clips.last.start, const Duration(seconds: 308));
    expect(clips.last.end, isNull);
  });

  test('simulation: the tail after the last cut is never omitted', () {
    // Every combination of listed length, real length around and far
    // past it, and one or two cuts ending before, at and past the
    // listed length. Whatever the numbers mean, music after the last
    // cut must be covered by a clip, kept gaps must stay covered, and
    // in the ambiguous zone (last cut ending within two seconds past
    // a listed length that does not overstate the song) no clip may
    // start past the real end.
    var cases = 0;
    for (final listed in [60, 100, 308]) {
      for (final realDelta in [
        -0.9,
        -0.4,
        0.0,
        0.4,
        0.9,
        1.5,
        3.0,
        10.0,
        80.0,
      ]) {
        final real = listed + realDelta;
        for (var endDelta = -6; endDelta <= 6; endDelta++) {
          for (final cutLength in [1, 8, 30]) {
            final end = listed + endDelta;
            final start = end - cutLength;
            if (start < 0) continue;
            for (final variant in [0, 1, 2]) {
              final segments = <Map<String, int>>[
                if (variant == 1) {'start': 0, 'end': 5},
                {'start': start, 'end': end},
                if (variant == 2) {'start': end + 20, 'end': end + 25},
              ];
              final lastCutEnd = variant == 2 ? end + 25 : end;
              final built = MusifyAudioHandler.buildSkippedAudioSource(source, [
                for (final segment in segments) {...segment},
              ], songDuration: Duration(seconds: listed));
              cases++;
              final reason = 'listed $listed real $real segments $segments';
              if (built == null) {
                // No clipping: the whole song plays, tail included.
                continue;
              }
              final clips = clipsOf(built);
              // Clips stay in order and never overlap.
              for (var i = 1; i < clips.length; i++) {
                expect(
                  (clips[i].start ?? Duration.zero) >=
                      (clips[i - 1].end ?? clips[i].start ?? Duration.zero),
                  isTrue,
                  reason: reason,
                );
              }
              // The last clip runs to the real end of the song.
              expect(clips.last.end, isNull, reason: reason);
              if (real > lastCutEnd) {
                expect(
                  (clips.last.start ?? Duration.zero).inSeconds <= lastCutEnd,
                  isTrue,
                  reason: 'tail omitted: $reason',
                );
              }
              // Every kept second of the song is covered by a clip.
              for (var second = 0; second < real; second++) {
                final inCut = segments.any(
                  (segment) =>
                      second >= segment['start']! && second < segment['end']!,
                );
                if (inCut) continue;
                final covered = clips.any(
                  (clip) =>
                      second >= (clip.start ?? Duration.zero).inSeconds &&
                      (clip.end == null || second < clip.end!.inSeconds),
                );
                expect(covered, isTrue, reason: 'second $second: $reason');
              }
              // Ambiguous zone with a listed length that does not
              // overstate the song: nothing starts past the real end.
              if (listed <= real &&
                  lastCutEnd - listed >= 0 &&
                  lastCutEnd - listed <= 2) {
                for (final clip in clips) {
                  expect(
                    (clip.start ?? Duration.zero).inSeconds <= real,
                    isTrue,
                    reason: 'clip past the end: $reason',
                  );
                }
              }
            }
          }
        }
      }
    }
    expect(cases, greaterThan(3000));
  });
}
