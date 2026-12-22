import 'package:flutter_test/flutter_test.dart';
import 'package:musify/utilities/wrapped_utils.dart';

Map<String, dynamic> song(
  String id,
  String artist, {
  required int plays,
  int seconds = 180,
  String? creditedArtistId,
}) => {
  'ytid': id,
  'title': 'Song $id',
  'artist': artist,
  'playCount': plays,
  'seconds': seconds,
  if (creditedArtistId != null) 'creditedArtistId': creditedArtistId,
};

Map<String, dynamic> month(
  int totalSeconds,
  List<Map<String, dynamic>> songs,
) => {
  'totalSeconds': totalSeconds,
  'songs': {for (final s in songs) s['ytid']: s},
};

void main() {
  test('builds the yearly Wrapped from Time Machine months', () {
    final summary = buildWrappedSummary({
      '2026-01': month(3000, [
        song('a', 'Alpha', plays: 4),
        song('b', 'Beta', plays: 5, seconds: 900),
      ]),
      '2026-02': month(6000, [
        song('a', 'alpha', plays: 3),
        song('c', 'Beta', plays: 1, seconds: 100),
      ]),
    }, 2026);

    expect(summary.totalSeconds, 9000);
    expect(summary.totalMinutes, 150);
    expect(summary.topMonth, 2);
    expect(summary.topSongs.map((s) => s.song['ytid']), ['a', 'b', 'c']);
    expect(summary.topSongs.first.plays, 7);
    // Artist names are merged case-insensitively; Alpha has 7 plays to 6.
    expect(summary.topArtists.map((a) => a.name), ['Alpha', 'Beta']);
    expect(summary.topSongByMonth[1]!.song['ytid'], 'b');
    expect(summary.topSongByMonth[2]!.song['ytid'], 'a');
    expect(summary.topSongMonthCount, 1);
    expect(summary.repeatLevel, WrappedRepeatLevel.clearFavorite);
    expect(summary.isEmpty, isFalse);
  });

  test('artist order follows the annual recap when given', () {
    // Alpha wins on plays alone; the recap ranks Beta first, and the
    // Wrapped must not contradict it. Plays shown stay the Wrapped's.
    final summary = buildWrappedSummary(
      {
        '2026-12': month(10800, [
          song('a', 'Alpha', plays: 40, seconds: 7200),
          song('b', 'Beta', plays: 20, seconds: 3600),
          song('c', 'Gamma', plays: 30, seconds: 900),
        ]),
      },
      2026,
      artistOrder: [(name: 'beta', id: null), (name: 'Alpha', id: null)],
    );

    expect(summary.topArtists.map((a) => a.name), ['Beta', 'Alpha', 'Gamma']);
    expect(summary.topArtists.map((a) => a.plays), [20, 40, 30]);
  });

  test('artist order reaches artists below the monthly top songs', () {
    // Beta is the annual recap's number one across many songs, but none
    // of them makes the month's top 30; the Wrapped must still find her
    // instead of crowning Alpha.
    final summary = buildWrappedSummary(
      {
        '2026-12': month(20000, [
          for (var i = 0; i < 31; i++) song('a$i', 'Alpha', plays: 3),
          for (var i = 0; i < 5; i++) song('b$i', 'Beta', plays: 2),
        ]),
      },
      2026,
      artistOrder: [(name: 'Beta', id: null), (name: 'Alpha', id: null)],
    );

    expect(summary.topArtists.map((a) => a.name), ['Beta', 'Alpha']);
    expect(summary.topArtists.map((a) => a.plays), [10, 93]);
  });

  test('a collaboration counts toward the credited artist, once', () {
    // The recap groups by credited artist and calls her Anitta; the
    // Wrapped must not list Anitta at 2 plays beside the collaboration
    // at 50 as if they were two artists.
    final summary = buildWrappedSummary(
      {
        '2026-12': month(20000, [
          song('a', 'Anitta', plays: 2, creditedArtistId: 'anitta'),
          song(
            'b',
            'Anitta & Pedro Sampaio',
            plays: 50,
            creditedArtistId: 'anitta',
          ),
          song('c', 'Beta', plays: 30, creditedArtistId: 'beta'),
        ]),
      },
      2026,
      artistOrder: [(name: 'Anitta', id: 'anitta'), (name: 'Beta', id: 'beta')],
    );

    expect(summary.topArtists.map((a) => a.name), ['Anitta', 'Beta']);
    expect(summary.topArtists.map((a) => a.plays), [52, 30]);
  });

  test('an artist credited in only one month is listed once', () {
    // The same song was heard before credited ids were stored and after:
    // the annual recap merges the song first, so the Wrapped must not
    // list Anitta twice with her plays split between the two months.
    final summary = buildWrappedSummary({
      '2026-01': month(20000, [song('a', 'Anitta', plays: 30)]),
      '2026-02': month(20000, [
        song('a', 'Anitta', plays: 30, creditedArtistId: 'anitta'),
        song('b', 'Beta', plays: 40, creditedArtistId: 'beta'),
      ]),
    }, 2026);

    expect(summary.topArtists.map((a) => a.name), ['Anitta', 'Beta']);
    expect(summary.topArtists.map((a) => a.plays), [60, 40]);
  });

  test('a song without a credited id joins the credited group of its name', () {
    // Two different songs by the same artist: one heard from search or a
    // playlist, stored without a credited id, the other from Moods or
    // her page, stored with one. They are one Anitta, not two.
    final summary = buildWrappedSummary({
      '2026-12': month(20000, [
        song('a', 'Anitta', plays: 30),
        song('b', 'Anitta', plays: 25, creditedArtistId: 'anitta'),
        song('c', 'Beta', plays: 40, creditedArtistId: 'beta'),
      ]),
    }, 2026);

    expect(summary.topArtists.map((a) => a.name), ['Anitta', 'Beta']);
    expect(summary.topArtists.map((a) => a.plays), [55, 40]);
  });

  test(
    'a name two credited artists share keeps its uncredited songs apart',
    () {
      // Which of the two same-named credited artists an uncredited song
      // belongs to cannot be told, so it stays its own group.
      final summary = buildWrappedSummary({
        '2026-12': month(20000, [
          song('a', 'Same name', plays: 30, creditedArtistId: 'first'),
          song('b', 'Same name', plays: 20, creditedArtistId: 'second'),
          song('c', 'Same name', plays: 10),
        ]),
      }, 2026);

      expect(summary.topArtists.map((a) => a.plays), [30, 20, 10]);
    },
  );

  test('a group of collaborations keeps the most played credit line', () {
    final summary = buildWrappedSummary({
      '2026-12': month(20000, [
        song(
          'a',
          'João Gomes & Zé Vaqueiro',
          plays: 50,
          creditedArtistId: 'joao',
        ),
        song('b', 'Zé & Li', plays: 2, creditedArtistId: 'joao'),
      ]),
    }, 2026);

    expect(summary.topArtists.single.name, 'João Gomes & Zé Vaqueiro');
    expect(summary.topArtists.single.plays, 52);
  });

  test('a repeated name in the recap order keeps its first rank', () {
    final summary = buildWrappedSummary(
      {
        '2026-12': month(20000, [
          song('a', 'Alpha', plays: 10),
          song('b', 'Beta', plays: 40),
        ]),
      },
      2026,
      artistOrder: [
        (name: 'Alpha', id: null),
        (name: 'Beta', id: null),
        (name: 'Alpha', id: null),
      ],
    );

    expect(summary.topArtists.map((a) => a.name), ['Alpha', 'Beta']);
  });

  test('two credited artists sharing a name keep the recap order', () {
    // The recap lists the first Same name, then Beta, then the second
    // Same name, although the second has the most plays here. The
    // Wrapped top must follow the recap entry each group is, not
    // pull both Same names ahead of Beta for sharing a name.
    final summary = buildWrappedSummary(
      {
        '2026-12': month(20000, [
          song('a', 'Same name', plays: 20, creditedArtistId: 'first'),
          song('b', 'Beta', plays: 25, creditedArtistId: 'beta'),
          song('c', 'Same name', plays: 30, creditedArtistId: 'second'),
        ]),
      },
      2026,
      artistOrder: [
        (name: 'Same name', id: 'first'),
        (name: 'Beta', id: 'beta'),
        (name: 'Same name', id: 'second'),
      ],
    );

    expect(summary.topArtists.map((a) => a.name), [
      'Same name',
      'Beta',
      'Same name',
    ]);
    expect(summary.topArtists.map((a) => a.plays), [20, 25, 30]);
  });

  test('is empty without ranked songs', () {
    final summary = buildWrappedSummary({'2026-03': month(30, [])}, 2026);
    expect(summary.isEmpty, isTrue);
    expect(summary.topSongByMonth, isEmpty);
    expect(summary.topSongMonthCount, 0);
  });

  test('counts months where the yearly top song was also number one', () {
    final summary = buildWrappedSummary({
      '2026-01': month(3000, [song('a', 'Alpha', plays: 4)]),
      '2026-02': month(3000, [song('a', 'Alpha', plays: 3)]),
      '2026-03': month(3000, [song('b', 'Beta', plays: 1)]),
    }, 2026);

    expect(summary.topSongs.first.song['ytid'], 'a');
    expect(summary.topSongMonthCount, 2);
  });

  test('classifies repeat level from the top two retained tracks', () {
    final takeover = buildWrappedSummary({
      '2026-01': month(3000, [
        song('a', 'Alpha', plays: 10),
        song('b', 'Beta', plays: 4),
      ]),
    }, 2026);
    final neckAndNeck = buildWrappedSummary({
      '2026-01': month(3000, [
        song('a', 'Alpha', plays: 4),
        song('b', 'Beta', plays: 4),
      ]),
    }, 2026);
    final soloFavorite = buildWrappedSummary({
      '2026-01': month(3000, [song('a', 'Alpha', plays: 4)]),
    }, 2026);

    expect(takeover.repeatLevel, WrappedRepeatLevel.takeover);
    expect(neckAndNeck.repeatLevel, WrappedRepeatLevel.neckAndNeck);
    expect(soloFavorite.repeatLevel, WrappedRepeatLevel.soloFavorite);
  });

  test('ignores malformed and different-year month entries', () {
    final summary = buildWrappedSummary({
      '2025-12': month(9000, [song('old', 'Old Artist', plays: 10)]),
      '2026-13': month(8000, [song('bad', 'Bad Artist', plays: 9)]),
      '2026-01': month(300, [song('valid', 'Valid Artist', plays: 1)]),
    }, 2026);

    expect(summary.totalSeconds, 300);
    expect(summary.topMonth, 1);
    expect(summary.topSongs.single.song['ytid'], 'valid');
  });
}
