import 'package:flutter_test/flutter_test.dart';
import 'package:musify/utilities/listening_stats_utils.dart';

void main() {
  Map<String, dynamic> song(String id, String artist, int seconds) => {
    'ytid': id,
    'artist': artist,
    'seconds': seconds,
    'playCount': seconds ~/ 60,
  };

  test('ranks artists by time, boosted by how many songs were heard', () {
    final artists = topListeningArtists([
      // One song on repeat: 30 minutes.
      song('a1', 'Repeat', 1800),
      // Four songs, 25 minutes in all.
      song('b1', 'Variety', 400),
      song('b2', 'Variety', 400),
      song('b3', 'Variety', 400),
      song('b4', 'Variety', 300),
      song('c1', 'Rare', 60),
    ]);

    expect(artists.map((a) => a.name), ['Variety', 'Repeat', 'Rare']);
    expect(artists.first.seconds, 1500);
    expect(artists.first.songCount, 4);
    expect(artists.first.topSong['ytid'], anyOf('b1', 'b2', 'b3'));
  });

  test('keeps verified homonyms apart from generic uploader channels', () {
    final artists = topListeningArtists([
      {...song('a', 'Same name', 180), 'creditedArtistId': 'UCfirst'},
      {...song('b', 'Same name', 60), 'creditedArtistId': 'UCfirst'},
      {...song('c', 'Same name', 75), 'creditedArtistId': 'UCsecond'},
      {...song('d', 'Same name', 50), 'artistId': 'UCfirst'},
    ]);

    expect(artists.map((artist) => artist.id), ['UCfirst', 'UCsecond', null]);
    expect(artists.map((artist) => artist.seconds), [240, 75, 50]);
  });

  test('a song without a credited id joins the credited group of its name', () {
    // Two different songs by the same artist: one heard from search or a
    // playlist, stored without a credited id, the other from Moods or
    // her page, stored with one. They are one Anitta, not two.
    final artists = topListeningArtists([
      song('a', 'Anitta', 1800),
      {...song('b', 'Anitta', 1500), 'creditedArtistId': 'UC1'},
      {...song('c', 'Beta', 2400), 'creditedArtistId': 'UC2'},
    ]);

    expect(artists.map((a) => a.name), ['Anitta', 'Beta']);
    expect(artists.first.id, 'UC1');
    expect(artists.first.seconds, 3300);
    expect(artists.first.songCount, 2);
  });

  test('uncredited songs group by name whatever its case', () {
    // No credited id on either song, and the credit lines differ only
    // in case: one Anitta in the recap, not "ANITTA" beside "Anitta".
    final artists = topListeningArtists([
      song('a', 'ANITTA', 1800),
      song('b', 'Anitta', 1500),
      song('c', 'Beta', 2400),
    ]);

    expect(artists.map((a) => a.name), ['ANITTA', 'Beta']);
    expect(artists.first.seconds, 3300);
    expect(artists.first.songCount, 2);
  });

  test('names a credited artist by the shortest credit in the group', () {
    // The most played song is a collaboration whose artist field is the
    // whole credit line; the group is the first credited artist, so the
    // solo credit names it while artwork still comes from the top song.
    final artists = topListeningArtists([
      {...song('a', 'A & B', 600), 'creditedArtistId': 'UC1'},
      {...song('b', 'A', 120), 'creditedArtistId': 'UC1'},
    ]);

    expect(artists.single.name, 'A');
    expect(artists.single.songCount, 2);
    expect(artists.single.topSong['artist'], 'A & B');
  });

  test('a group of collaborations keeps the most heard credit line', () {
    // No solo song: the shortest credit is another collaboration, heard
    // less, and naming the group after it would credit the wrong line.
    final artists = topListeningArtists([
      {
        ...song('a', 'João Gomes & Zé Vaqueiro', 600),
        'creditedArtistId': 'UC1',
      },
      {...song('b', 'Zé & Li', 120), 'creditedArtistId': 'UC1'},
    ]);

    expect(artists.single.name, 'João Gomes & Zé Vaqueiro');
  });

  test('skips songs without an artist or time, and keeps the top five', () {
    final artists = topListeningArtists([
      song('x', '', 500),
      song('y', 'Silent', 0),
      for (var i = 0; i < 8; i++) song('s$i', 'Artist $i', 100 + i),
    ]);

    expect(artists, hasLength(wrappedTopArtistsLimit));
    expect(artists.first.name, 'Artist 7');
    expect(artists.map((a) => a.name), isNot(contains('Silent')));
  });
}
