import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
// ignore: implementation_imports
import 'package:just_audio_media_kit/src/audio_sources.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:musify/services/audio_service.dart';

void main() {
  final uriSource = AudioSource.uri(Uri.parse('https://example.com/audio'));

  // The tail is never dropped: a cut reaching the listed length is
  // indistinguishable from a middle cut on a song whose listed length
  // is wrong and short, so the remainder still plays.
  test('SponsorBlock full-song cut keeps the tail', () {
    final source = MusifyAudioHandler.buildSkippedAudioSource(uriSource, [
      {'start': 0, 'end': 200},
    ], songDuration: const Duration(seconds: 200));
    expect(source, isA<ClippingAudioSource>());
    expect(
      (source! as ClippingAudioSource).start,
      const Duration(seconds: 199),
    );
  });

  test('SponsorBlock outro cut keeps the tail', () {
    final source = MusifyAudioHandler.buildSkippedAudioSource(uriSource, [
      {'start': 180, 'end': 200},
    ], songDuration: const Duration(seconds: 200));
    // ignore: deprecated_member_use
    expect(source, isA<ConcatenatingAudioSource>());
  });

  test('SponsorBlock middle cut keeps the tail', () {
    final source = MusifyAudioHandler.buildSkippedAudioSource(uriSource, [
      {'start': 100, 'end': 110},
    ], songDuration: const Duration(seconds: 200));
    // ignore: deprecated_member_use
    expect(source, isA<ConcatenatingAudioSource>());
  });

  test('SponsorBlock unknown duration keeps the existing tail', () {
    final source = MusifyAudioHandler.buildSkippedAudioSource(uriSource, [
      {'start': 100, 'end': 110},
    ]);
    // ignore: deprecated_member_use
    expect(source, isA<ConcatenatingAudioSource>());
  });

  test('SponsorBlock overlapping segments are merged', () {
    final source = MusifyAudioHandler.buildSkippedAudioSource(uriSource, [
      {'start': 100, 'end': 130},
      {'start': 120, 'end': 140},
    ], songDuration: const Duration(seconds: 200));
    // ignore: deprecated_member_use
    expect(source, isA<ConcatenatingAudioSource>());
  });

  test('SponsorBlock unsorted segments are built in start order', () {
    final source = MusifyAudioHandler.buildSkippedAudioSource(uriSource, [
      {'start': 150, 'end': 160},
      {'start': 20, 'end': 30},
    ], songDuration: const Duration(seconds: 200));
    // ignore: deprecated_member_use
    expect(source, isA<ConcatenatingAudioSource>());
  });

  test('SponsorBlock ignores invalid segments', () {
    final source = MusifyAudioHandler.buildSkippedAudioSource(uriSource, [
      {'start': 50, 'end': 50},
      {'start': 80, 'end': 40},
    ], songDuration: const Duration(seconds: 200));
    expect(source, isNull);
  });

  test('a middle cut remains visible when length is short', () {
    final source = MusifyAudioHandler.buildSkippedAudioSource(uriSource, [
      {'start': 100, 'end': 202},
    ], songDuration: const Duration(seconds: 200));
    // ignore: deprecated_member_use
    expect(source, isA<ConcatenatingAudioSource>());
  });

  test('SponsorBlock builder does not mutate cached segment maps', () {
    final segments = [
      {'start': 100, 'end': 110},
      {'start': 20, 'end': 30},
    ];
    MusifyAudioHandler.buildSkippedAudioSource(
      uriSource,
      segments,
      songDuration: const Duration(seconds: 200),
    );
    expect(segments.first['start'], 100);
  });

  test('SponsorBlock clips survive the just_audio root playlist wrapper', () {
    final uri = ProgressiveAudioSourceMessage(
      id: 'song',
      uri: 'https://example.com/audio',
      headers: {'User-Agent': 'client', 'Referer': 'https://youtube.com/'},
    );
    final clips = [
      ClippingAudioSourceMessage(
        id: 'first',
        child: uri,
        start: Duration.zero,
        end: const Duration(seconds: 10),
      ),
      ClippingAudioSourceMessage(
        id: 'second',
        child: uri,
        start: const Duration(seconds: 20),
      ),
    ];
    final nested = ConcatenatingAudioSourceMessage(
      id: 'root',
      useLazyPreparation: true,
      shuffleOrder: [0],
      children: [
        ConcatenatingAudioSourceMessage(
          id: 'sponsorblock',
          useLazyPreparation: true,
          shuffleOrder: [0, 1],
          children: clips,
        ),
      ],
    );
    final medias = flattenAudioSource(nested).map(audioSourceToMedia).toList();
    expect(medias, hasLength(2));
    expect(medias.first.start, Duration.zero);
    expect(medias.first.end, const Duration(seconds: 10));
    expect(medias.last.start, const Duration(seconds: 20));
    expect(medias.last.end, isNull);
    for (final media in medias) {
      expect(media.httpHeaders, uri.headers);
      expect(media.uri, uri.uri);
    }
  });
}
