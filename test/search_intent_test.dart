import 'package:flutter_test/flutter_test.dart';
import 'package:musify/services/moods/moods_service.dart' show Mood;
import 'package:musify/services/moods/search_intent.dart';

List<Mood>? moodsOf(String query) => resolveSearchIntent(query)?.moods;

void main() {
  group('a search that names what to listen to', () {
    test('resolves a season in each language, with or without accents', () {
      const expected = [Mood.feelGood, Mood.party];
      expect(moodsOf('summer'), expected);
      expect(moodsOf('verão'), expected);
      expect(moodsOf('VERAO'), expected);
      expect(moodsOf('verano'), expected);
    });

    test('ignores the words that only ask for music', () {
      expect(moodsOf('música para treinar'), [Mood.workout, Mood.energize]);
      expect(moodsOf('música para escutar treinando'), [
        Mood.workout,
        Mood.energize,
      ]);
      expect(moodsOf('boa noite'), [Mood.chill, Mood.romance]);
      expect(moodsOf('dirigindo'), [Mood.commute, Mood.feelGood]);
      expect(moodsOf('summer vibes'), [Mood.feelGood, Mood.party]);
      expect(moodsOf('best songs for studying'), [Mood.focus]);
      expect(moodsOf('playlist de chuva'), [Mood.chill, Mood.sad]);
    });

    test('takes the longest phrase first', () {
      expect(moodsOf('late night'), [Mood.sleep, Mood.chill]);
      expect(moodsOf('night'), [Mood.chill, Mood.romance]);
      expect(moodsOf('road trip'), [Mood.commute, Mood.feelGood]);
    });

    test('blends the moods of several words, without repeating one', () {
      final moods = moodsOf('chuva e domingo');
      expect(moods, [Mood.chill, Mood.sad, Mood.feelGood]);
      expect(moods!.toSet(), hasLength(moods.length));
    });

    test('keeps the query as the label', () {
      expect(resolveSearchIntent('  Verão ')!.label, 'Verão');
    });

    test('never takes more than three moods', () {
      final intent = resolveSearchIntent('summer rain morning sad party');
      expect(intent!.moods.length, SearchIntent.maxMoods);
    });
  });

  group('a search that names anything else', () {
    test('is left alone', () {
      expect(resolveSearchIntent('radiohead'), isNull);
      expect(resolveSearchIntent('sad boys'), isNull);
      expect(resolveSearchIntent('summer of 69'), isNull);
      expect(resolveSearchIntent('Dua Lipa levitating'), isNull);
    });

    test('is left alone when it is empty, only filler, or too long', () {
      expect(resolveSearchIntent(''), isNull);
      expect(resolveSearchIntent('   '), isNull);
      expect(resolveSearchIntent('música'), isNull);
      expect(resolveSearchIntent('the best music'), isNull);
      expect(resolveSearchIntent('verão ${'a' * 80}'), isNull);
    });

    test('is left alone for a link', () {
      expect(
        resolveSearchIntent('https://youtu.be/dQw4w9WgXcQ'),
        isNull,
      );
    });
  });

  group('dynamic search mix resolution', () {
    test('builds an artist mix when the query names a matched artist', () {
      final mix = resolveSearchMix(
        query: 'Muse',
        artists: [
          {'ytid': 'UC123', 'title': 'Muse', 'image': 'https://img/muse.jpg'},
        ],
        songs: [
          {'ytid': 'song1', 'title': 'Starlight', 'artist': 'Muse'},
          {'ytid': 'song2', 'title': 'Other', 'artist': 'Someone Else'},
        ],
        allowQueryMix: false,
      );
      expect(mix, isNotNull);
      expect(mix!.kind, SearchMixKind.artist);
      expect(mix.title, 'Muse');
      expect(mix.artwork, 'https://img/muse.jpg');
      expect(mix.songs, hasLength(1));
      expect(mix.songs.first['ytid'], 'song1');
    });

    test('a phrase that spells an artist is the artist, not a mood', () {
      final artists = [
        {'ytid': 'UC1', 'title': 'Coldplay'},
      ];
      final mix = resolveSearchMix(
        query: 'Cold Play',
        artists: artists,
        allowQueryMix: false,
      );
      expect(mix!.kind, SearchMixKind.artist);
      expect(mix.title, 'Coldplay');
      // Without such an artist, the words still name a mood.
      expect(
        resolveSearchMix(query: 'Cold Play', allowQueryMix: false)!.kind,
        SearchMixKind.mood,
      );
    });

    test('before the online results, a filler word holds the mood back', () {
      // "Cold Play" may still turn out to be Coldplay online.
      expect(
        resolveSearchMix(
          query: 'Cold Play',
          allowQueryMix: false,
          awaitingResults: true,
        ),
        isNull,
      );
      // The library already naming the artist settles it at once.
      final fromLibrary = resolveSearchMix(
        query: 'Cold Play',
        artists: [
          {'ytid': 'UC1', 'title': 'Coldplay'},
        ],
        allowQueryMix: false,
        awaitingResults: true,
      );
      expect(fromLibrary!.kind, SearchMixKind.artist);
      // One word keeps its mood at once.
      expect(
        resolveSearchMix(
          query: 'cold',
          allowQueryMix: false,
          awaitingResults: true,
        )!.kind,
        SearchMixKind.mood,
      );
    });

    test('before the online results, a mood phrase that may be a song waits',
        () {
      // "Good Morning" and friends name a mood outright, but they are
      // also exact song titles: showing the mood card at once only to
      // swap it for the song card when the results land is the flash
      // to avoid. A mood composed of separate words is no safer:
      // "Sunday Morning", "Night Drive" and "Summer Rain" are titles
      // too, so every phrase of two or more words waits, "chuva
      // domingo" included.
      for (final query in [
        'Good Morning',
        'Bom Dia',
        'Late Night',
        'Feel Good',
        'Sunday Morning',
        'Night Drive',
        'Summer Rain',
        'chuva domingo',
      ]) {
        expect(
          resolveSearchMix(
            query: query,
            allowQueryMix: false,
            awaitingResults: true,
          ),
          isNull,
          reason: query,
        );
        // With no such song online, the mood is what shows then.
        expect(
          resolveSearchMix(query: query, allowQueryMix: false)!.kind,
          SearchMixKind.mood,
          reason: query,
        );
      }
      // What the library already knows still settles it at once.
      expect(
        resolveSearchMix(
          query: 'Good Morning',
          songs: [
            {'ytid': 'y', 'title': 'Good Morning', 'artist': 'Kanye West'},
          ],
          allowQueryMix: false,
          awaitingResults: true,
        )!.kind,
        SearchMixKind.song,
      );
      // And with no such song online, the mood is what shows then.
      expect(
        resolveSearchMix(query: 'Good Morning', allowQueryMix: false)!.kind,
        SearchMixKind.mood,
      );
    });

    test('before the online results, a collection mood shows at once', () {
      // Asking for a collection is not half an artist's name: the card
      // must not wait seconds for the online search (or its failure).
      for (final query in ['música para dormir']) {
        expect(
          resolveSearchMix(
            query: query,
            allowQueryMix: false,
            awaitingResults: true,
          )!.kind,
          SearchMixKind.mood,
          reason: query,
        );
      }
      // An artist the library already knows still wins from the start.
      final fromLibrary = resolveSearchMix(
        query: 'bom dia',
        artists: [
          {'ytid': 'UC1', 'title': 'Bom Dia'},
        ],
        allowQueryMix: false,
        awaitingResults: true,
      );
      expect(fromLibrary!.kind, SearchMixKind.artist);
      // And a phrase that may still spell an artist online still waits.
      expect(
        resolveSearchMix(
          query: 'Cold Play',
          allowQueryMix: false,
          awaitingResults: true,
        ),
        isNull,
      );
    });

    test('matches an artist even with music filler words and articles', () {
      final mix = resolveSearchMix(
        query: 'mix muse',
        artists: [
          {'ytid': 'UC123', 'title': 'Muse'},
        ],
        allowQueryMix: false,
      );
      expect(mix, isNotNull);
      expect(mix!.kind, SearchMixKind.artist);
      expect(mix.title, 'Muse');

      final beatles = resolveSearchMix(
        query: 'mix the beatles',
        artists: [
          {'ytid': 'UCbeatles', 'title': 'The Beatles'},
        ],
        allowQueryMix: false,
      );
      expect(beatles, isNotNull);
      expect(beatles!.kind, SearchMixKind.artist);
      expect(beatles.title, 'The Beatles');
    });

    test('builds a song mix when the query names a song or link', () {
      final fromTitle = resolveSearchMix(
        query: 'Starlight Muse',
        artists: [
          {'ytid': 'UC123', 'title': 'Muse'},
        ],
        songs: [
          {
            'ytid': 'song1',
            'title': 'Starlight',
            'artist': 'Muse',
            'image': 'https://img/starlight.jpg',
          },
        ],
        allowQueryMix: false,
      );
      expect(fromTitle, isNotNull);
      expect(fromTitle!.kind, SearchMixKind.song);
      expect(fromTitle.title, 'Starlight');
      expect(fromTitle.subtitle, 'Muse');
      expect(fromTitle.songs.single['ytid'], 'song1');

      final fromLink = resolveSearchMix(
        query: 'https://youtu.be/dQw4w9WgXcQ',
        videoId: 'dQw4w9WgXcQ',
        songs: [
          {
            'ytid': 'dQw4w9WgXcQ',
            'title': 'Never Gonna Give You Up',
            'artist': 'Rick Astley',
          },
        ],
        allowQueryMix: false,
      );
      expect(fromLink, isNotNull);
      expect(fromLink!.kind, SearchMixKind.song);
      expect(fromLink.title, 'Never Gonna Give You Up');
    });

    for (final query in ['Starlight', 'Starlight Muse']) {
      test('prefers the exact song over a library match for "$query"', () {
        final mix = resolveSearchMix(
          query: query,
          songs: [
            {
              'ytid': 'acoustic',
              'title': 'Starlight Acoustic',
              'artist': 'Muse',
            },
            {'ytid': 'original', 'title': 'Starlight', 'artist': 'Muse'},
          ],
          allowQueryMix: false,
        );

        expect(mix?.kind, SearchMixKind.song);
        expect(mix?.songs.single['ytid'], 'original');
      });
    }

    test('an exact video title does not take a collection search away', () {
      // A user upload titled exactly what was asked for is still a request
      // for a collection, so the mood stands.
      final mix = resolveSearchMix(
        query: 'musica para dormir',
        songs: [
          {'ytid': 'x', 'title': 'Música para Dormir', 'artist': 'Relax'},
        ],
        allowQueryMix: false,
      );
      expect(mix!.kind, SearchMixKind.mood);
      expect(mix.moods, [Mood.sleep]);

      // Without a collection word, the exact title is the song.
      final song = resolveSearchMix(
        query: 'good morning',
        songs: [
          {'ytid': 'y', 'title': 'Good Morning', 'artist': 'Kanye West'},
        ],
        allowQueryMix: false,
      );
      expect(song!.kind, SearchMixKind.song);
      expect(song.title, 'Good Morning');
    });

    test('builds a dynamic query mix for free-form vibes like chuva noturna', () {
      // Waits for playlists while allowQueryMix is false.
      expect(
        resolveSearchMix(
          query: 'chuva noturna',
          songs: [
            {'ytid': 's1', 'title': 'Nocturne', 'artist': 'Artist'},
          ],
          allowQueryMix: false,
        ),
        isNull,
      );

      final mix = resolveSearchMix(
        query: 'chuva noturna',
        songs: [
          {'ytid': 'local:abc', 'title': 'Local Rain', 'artist': 'Me'},
          {'ytid': 's1', 'title': 'Nocturne', 'artist': 'Artist'},
        ],
        playlists: [
          {'ytid': 'custom_1', 'title': 'Mine', 'source': 'user-created'},
          {
            'ytid': 'PLrain1',
            'title': 'Chuva Noturna',
            'source': 'youtube',
            'image': 'https://img/rain.jpg',
          },
          {'ytid': 'PLrain2', 'title': 'Noite Chuvosa', 'source': 'youtube'},
        ],
      );
      expect(mix, isNotNull);
      expect(mix!.kind, SearchMixKind.query);
      expect(mix.title, 'chuva noturna');
      expect(mix.artwork, 'https://img/rain.jpg');
      expect(mix.playlistIds, ['PLrain1', 'PLrain2']);
      expect(mix.songs.map((s) => s['ytid']), ['s1']);
    });

    test('returns null when nothing online matched a free-form query', () {
      expect(resolveSearchMix(query: 'zzzzzznonexistent'), isNull);
    });

    test('does not hijack 1-word genre searches into a song radio', () {
      final mix = resolveSearchMix(
        query: 'rock',
        songs: [
          {'ytid': 's1', 'title': 'We Will Rock You', 'artist': 'Queen'},
        ],
        playlists: [
          {'ytid': 'PLrock1', 'title': 'Classic Rock', 'source': 'youtube'},
        ],
      );
      expect(mix, isNotNull);
      expect(mix!.kind, SearchMixKind.query);
      expect(mix.playlistIds, ['PLrock1']);
    });

    test('supports non-Latin queries for artists, songs and free-form mixes', () {
      final jp = resolveSearchMix(
        query: '米津玄師',
        artists: [
          {'ytid': 'UCjp1', 'title': '米津玄師'},
        ],
        allowQueryMix: false,
      );
      expect(jp, isNotNull);
      expect(jp!.kind, SearchMixKind.artist);
      expect(jp.title, '米津玄師');
    });

    test('includes matching Zenify automatic playlists in query mixes', () {
      final mix = resolveSearchMix(
        query: 'Mix diário',
        playlists: [
          {
            'ytid': 'zenify:daily',
            'title': 'Mix diário',
            'source': 'zenify',
            'image': 'https://img/daily.jpg',
            'list': [
              {'ytid': 's1', 'title': 'Song 1', 'artist': 'Artist 1'},
              {'ytid': 'local:1', 'title': 'Local', 'artist': 'Artist 2'},
              {'ytid': 's2', 'title': 'Song 2', 'artist': 'Artist 2'},
            ],
          },
          {'ytid': 'PLyt1', 'title': 'Daily Mix', 'source': 'youtube'},
        ],
      );
      expect(mix, isNotNull);
      expect(mix!.kind, SearchMixKind.query);
      expect(mix.playlistIds, ['PLyt1']);
      expect(mix.extraPlaylistIds, ['zenify:daily']);
      expect(mix.extraPlaylistSongs, hasLength(1));
      expect(
        mix.extraPlaylistSongs.first.map((s) => s['ytid']),
        ['s1', 's2'],
      );
      expect(mix.artwork, 'https://img/daily.jpg');
      expect(mix.songs.map((s) => s['ytid']), ['s1', 's2']);
    });

    test('matches an online artist even after 3+ library artists', () {
      final mix = resolveSearchMix(
        query: 'Muse',
        artists: [
          {'ytid': 'UC1', 'title': 'Muse Tribute 1'},
          {'ytid': 'UC2', 'title': 'Muse Tribute 2'},
          {'ytid': 'UC3', 'title': 'Muse Tribute 3'},
          {'ytid': 'UC4', 'title': 'Muse'},
        ],
        allowQueryMix: false,
      );
      expect(mix, isNotNull);
      expect(mix!.kind, SearchMixKind.artist);
      expect(mix.title, 'Muse');
    });
  });
}
