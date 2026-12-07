import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:musify/services/playlist_url_import_service.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';
import 'package:youtube_music_explode_dart/youtube_music_explode_dart.dart';

const _youtubeMusicAlbumId = 'MPREb_BD3OlD4SgEI';
const _youtubeMusicAlbumUrl =
    'https://music.youtube.com/browse/$_youtubeMusicAlbumId';

Video _albumTrack(String id, String title) => Video(
  VideoId(id),
  title,
  'Album Artist',
  ChannelId('UCxxxxxxxxxxxxxxxxxxxxxx'),
  null,
  null,
  null,
  '',
  const Duration(minutes: 3),
  ThumbnailSet(id),
  null,
  const Engagement(0, null, null),
  false,
);

void main() {
  test('detectImportPlatform recognizes all supported hosts', () {
    expect(
      detectImportPlatform(
        Uri.parse('https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M'),
      ),
      PlaylistImportPlatform.spotify,
    );
    expect(
      detectImportPlatform(
        Uri.parse('https://music.youtube.com/playlist?list=PL123456'),
      ),
      PlaylistImportPlatform.youtube,
    );
    expect(
      detectImportPlatform(
        Uri.parse('https://www.deezer.com/br/playlist/123456789'),
      ),
      PlaylistImportPlatform.deezer,
    );
    expect(
      detectImportPlatform(
        Uri.parse('https://music.apple.com/us/playlist/favorites/pl.u-123456'),
      ),
      PlaylistImportPlatform.appleMusic,
    );
    expect(
      detectImportPlatform(
        Uri.parse('https://soundcloud.com/user/sets/chill-mix'),
      ),
      PlaylistImportPlatform.soundCloud,
    );
    expect(
      detectImportPlatform(Uri.parse('https://example.com/playlist/1')),
      isNull,
    );
  });

  test('rejects invalid and unsupported URLs', () async {
    await expectLater(
      importPlaylistFromUrl('not a url'),
      throwsA(
        isA<PlaylistUrlImportException>().having(
          (e) => e.code,
          'code',
          PlaylistUrlImportErrorCode.invalidUrl,
        ),
      ),
    );
    await expectLater(
      importPlaylistFromUrl('https://example.com/playlist/123'),
      throwsA(
        isA<PlaylistUrlImportException>().having(
          (e) => e.code,
          'code',
          PlaylistUrlImportErrorCode.unsupportedPlatform,
        ),
      ),
    );
  });

  test('imports Spotify playlist from embed __NEXT_DATA__', () async {
    final payload = {
      'props': {
        'pageProps': {
          'state': {
            'data': {
              'entity': {
                'name': 'Late Night Drive',
                'coverArt': {
                  'sources': [
                    {'url': 'https://i.scdn.co/image/cover123'},
                  ],
                },
                'trackList': [
                  {'title': 'Let It Happen', 'subtitle': 'Tame\u00a0Impala'},
                  {'title': 'Fireside', 'subtitle': 'Arctic Monkeys'},
                ],
              },
            },
          },
        },
      },
    };
    final client = MockClient((request) async {
      expect(
        request.url.toString(),
        'https://open.spotify.com/embed/playlist/abc123XYZ',
      );
      return http.Response(
        '<html><script id="__NEXT_DATA__" type="application/json">'
        '${jsonEncode(payload)}</script></html>',
        200,
      );
    });

    final result = await importPlaylistFromUrl(
      'https://open.spotify.com/intl-pt/playlist/abc123XYZ?si=foo',
      client: client,
    );
    expect(result.platform, PlaylistImportPlatform.spotify);
    expect(result.title, 'Late Night Drive');
    expect(result.artwork, 'https://i.scdn.co/image/cover123');
    expect(result.rows.length, 2);
    expect(result.rows[0].title, 'Let It Happen');
    expect(result.rows[0].artist, 'Tame Impala');
    expect(result.rows[1].title, 'Fireside');
    expect(result.rows[1].artist, 'Arctic Monkeys');
  });

  test('Spotify flags the app cap and the public embed cap', () async {
    for (final count in [99, 100, 500, 501]) {
      final entity = {
        'name': 'Long playlist',
        'trackList': [
          for (var index = 0; index < count; index++)
            {'title': 'Track $index', 'subtitle': 'Artist'},
        ],
      };
      final payload = {
        'props': {
          'pageProps': {
            'state': {
              'data': {'entity': entity},
            },
          },
        },
      };
      final client = MockClient(
        (_) async => http.Response(
          '<script id="__NEXT_DATA__">${jsonEncode(payload)}</script>',
          200,
        ),
      );
      final imported = await importPlaylistFromUrl(
        'https://open.spotify.com/playlist/abc123',
        client: client,
      );
      expect(imported.rows.length, count.clamp(0, 500));
      expect(imported.truncated, count == 100 || count > 500);
    }
  });

  test('Spotify album reads its cover from visual identity', () async {
    final entity = {
      'name': 'The Album',
      'trackList': [
        {'title': 'First', 'subtitle': 'Artist'},
      ],
      'visualIdentity': {
        'image': [
          {'url': 'https://example.org/64.jpg', 'maxWidth': 64},
          {'url': 'https://example.org/640.jpg', 'maxWidth': 640},
        ],
      },
    };
    final client = MockClient((request) async {
      expect(request.url.path, '/embed/album/abc');
      final payload = {
        'props': {
          'pageProps': {
            'state': {
              'data': {'entity': entity},
            },
          },
        },
      };
      return http.Response(
        '<script id="__NEXT_DATA__">${jsonEncode(payload)}</script>',
        200,
      );
    });
    final result = await importPlaylistFromUrl(
      'https://open.spotify.com/album/abc',
      client: client,
    );
    expect(result.artwork, 'https://example.org/640.jpg');
    expect(result.rows.single.title, 'First');
  });

  test('imports Deezer playlist with pagination', () async {
    final client = MockClient((request) async {
      if (request.url.toString() == 'https://api.deezer.com/playlist/999') {
        return http.Response(
          jsonEncode({
            'title': 'Deezer Mix',
            'picture_big': 'https://cdn-images.dzcdn.net/cover.jpg',
            'tracks': {
              'data': [
                {
                  'title': 'Song One',
                  'artist': {'name': 'Artist A'},
                },
              ],
              'next': 'https://api.deezer.com/playlist/999/tracks?index=1',
            },
          }),
          200,
        );
      }
      if (request.url.toString() ==
          'https://api.deezer.com/playlist/999/tracks?index=1') {
        return http.Response(
          jsonEncode({
            'data': [
              {
                'title': 'Song Two',
                'artist': {'name': 'Artist B'},
              },
            ],
          }),
          200,
        );
      }
      return http.Response('Not found', 404);
    });

    final result = await importPlaylistFromUrl(
      'https://www.deezer.com/br/playlist/999',
      client: client,
    );
    expect(result.platform, PlaylistImportPlatform.deezer);
    expect(result.title, 'Deezer Mix');
    expect(result.rows.map((r) => '${r.title} - ${r.artist}').toList(), [
      'Song One - Artist A',
      'Song Two - Artist B',
    ]);
  });

  test('imports Apple Music playlist from JSON-LD', () async {
    final ld = {
      '@context': 'https://schema.org',
      '@type': 'MusicPlaylist',
      'name': 'Apple Chill',
      'image': 'https://is1-ssl.mzstatic.com/cover.jpg',
      'track': [
        {
          '@type': 'MusicRecording',
          'name': 'Nangs',
          'byArtist': {'name': 'Tame Impala'},
        },
        {
          '@type': 'MusicRecording',
          'name': 'Mad Sounds',
          'byArtist': [
            {'name': 'Arctic Monkeys'},
          ],
        },
      ],
    };
    final client = MockClient((_) async {
      return http.Response(
        '<html><head><script type="application/ld+json">'
        '${jsonEncode(ld)}</script></head></html>',
        200,
      );
    });

    final result = await importPlaylistFromUrl(
      'https://music.apple.com/br/playlist/apple-chill/pl.u-1234',
      client: client,
    );
    expect(result.platform, PlaylistImportPlatform.appleMusic);
    expect(result.title, 'Apple Chill');
    expect(result.rows.map((r) => '${r.title} - ${r.artist}').toList(), [
      'Nangs - Tame Impala',
      'Mad Sounds - Arctic Monkeys',
    ]);
  });

  test('uses the Apple album tracks field and preserves UTF-8', () async {
    final metadata = {
      '@type': 'MusicAlbum',
      'name': 'Canções d’água',
      'image': 'https://is1-ssl.mzstatic.com/album.jpg',
      'byArtist': [
        {'name': 'João'},
      ],
      'tracks': [
        {'name': 'Manhã'},
        {
          'name': 'Lua',
          'byArtist': {'name': 'Inês'},
        },
      ],
    };
    final client = MockClient(
      (_) async => http.Response.bytes(
        utf8.encode(
          "<script id='album' type='application/ld+json'>"
          '${jsonEncode(metadata)}</script>',
        ),
        200,
        headers: const {'content-type': 'text/html'},
      ),
    );
    final result = await importPlaylistFromUrl(
      'https://music.apple.com/br/album/cancoes/1234',
      client: client,
    );
    expect(result.title, 'Canções d’água');
    expect(result.artwork, 'https://is1-ssl.mzstatic.com/album.jpg');
    expect(result.truncated, isFalse);
    expect(result.rows.map((row) => (row.title, row.artist)), [
      ('Manhã', 'João'),
      ('Lua', 'Inês'),
    ]);
  });

  test('enriches Apple playlist credits by song ID in source order', () async {
    final metadata = {
      '@type': 'MusicPlaylist',
      'name': 'Same titles',
      'numTracks': 3,
      'track': [
        {'name': 'Hello', 'url': 'https://music.apple.com/us/song/hello/1'},
        {
          'name': 'Hello',
          'url': 'https://music.apple.com/us/album/hello/3?i=2',
        },
      ],
    };
    Map<String, dynamic> item(String id, String artist) => {
      'artistName': artist,
      'contentDescriptor': {
        'kind': 'song',
        'identifiers': {'storeAdamID': id},
      },
    };
    final serverData = {
      'data': [
        {
          'data': {
            'sections': [
              {
                'items': [item('2', 'Salomé'), item('1', 'Ana')],
              },
            ],
          },
        },
      ],
    };
    final client = MockClient(
      (_) async => http.Response.bytes(
        utf8.encode(
          '<meta content="https://is1-ssl.mzstatic.com/c.jpg?a=1&amp;b=2"'
          ' property="og:image">'
          '<script type="application/ld+json">${jsonEncode(metadata)}</script>'
          '<script type="application/json" id="serialized-server-data">'
          '${jsonEncode(serverData)}</script>',
        ),
        200,
        headers: const {'content-type': 'text/html'},
      ),
    );
    final result = await importPlaylistFromUrl(
      'https://music.apple.com/us/playlist/same-titles/pl.u-1234',
      client: client,
    );
    expect(result.artwork, 'https://is1-ssl.mzstatic.com/c.jpg?a=1&b=2');
    expect(result.rows.map((row) => row.artist), ['Ana', 'Salomé']);
    expect(result.truncated, isTrue);
  });

  test('a short link stays within its playlist provider', () async {
    final requests = <Uri>[];
    final client = MockClient((request) async {
      requests.add(request.url);
      return http.Response(
        '',
        302,
        headers: const {'location': 'https://example.com/playlist/example'},
      );
    });
    await expectLater(
      importPlaylistFromUrl('https://spotify.link/abc', client: client),
      throwsA(
        isA<PlaylistUrlImportException>().having(
          (error) => error.code,
          'code',
          PlaylistUrlImportErrorCode.invalidUrl,
        ),
      ),
    );
    expect(requests, [Uri.parse('https://spotify.link/abc')]);
  });

  test('imports SoundCloud set from hydration JSON', () async {
    final hydration = [
      {
        'hydratable': 'playlist',
        'data': {
          'title': 'SC Vibes',
          'artwork_url': 'https://i1.sndcdn.com/artworks-1.jpg',
          'tracks': [
            {
              'title': 'Track Alpha',
              'user': {'username': 'DJ One'},
            },
            {
              'title': 'Track Beta',
              'publisher_metadata': {'artist': 'Producer Two'},
              'user': {'username': 'Uploader'},
            },
          ],
        },
      },
    ];
    final client = MockClient((_) async {
      return http.Response(
        '<html><script>window.__sc_hydration = ${jsonEncode(hydration)};</script></html>',
        200,
      );
    });

    final result = await importPlaylistFromUrl(
      'https://soundcloud.com/dj/sets/sc-vibes',
      client: client,
    );
    expect(result.platform, PlaylistImportPlatform.soundCloud);
    expect(result.title, 'SC Vibes');
    expect(result.rows.map((r) => '${r.title} - ${r.artist}').toList(), [
      'Track Alpha - DJ One',
      'Track Beta - Producer Two',
    ]);
  });

  test('delegates YouTube playlist URL by list id', () async {
    String? receivedListId;
    final result = await importPlaylistFromUrl(
      'https://music.youtube.com/playlist?list=PL_TEST_123',
      fetchYoutube: (listId) async {
        receivedListId = listId;
        return const ImportedUrlPlaylist(
          platform: PlaylistImportPlatform.youtube,
          title: 'YT Mix',
          rows: [
            (index: 0, title: 'Song', artist: 'Artist', ytid: 'dQw4w9WgXcQ'),
          ],
        );
      },
    );
    expect(receivedListId, 'PL_TEST_123');
    expect(result.title, 'YT Mix');
    expect(result.rows.single.ytid, 'dQw4w9WgXcQ');
  });

  test('imports a YouTube Music album from its browse URL', () async {
    const artwork = 'https://example.org/album.jpg';
    final result = await importPlaylistFromUrl(
      '$_youtubeMusicAlbumUrl?si=shared',
      fetchYoutube: (_) => throw StateError('Expected an album lookup'),
      fetchYoutubeAlbum: (id) async {
        expect(id, _youtubeMusicAlbumId);
        return MusicReleasePage(
          id: id,
          title: 'Album',
          thumbnailUrl: artwork,
          tracks: [
            _albumTrack('video000002', 'Opening Track'),
            _albumTrack('video000001', 'Closing Track'),
          ],
        );
      },
    );

    expect(result.platform, PlaylistImportPlatform.youtube);
    expect(result.title, 'Album');
    expect(result.artwork, artwork);
    expect(result.rows.map((row) => row.ytid), ['video000002', 'video000001']);
    expect(result.rows.map((row) => row.artist), [
      'Album Artist',
      'Album Artist',
    ]);
    expect(result.songsById['video000001']?['title'], 'Closing Track');
    expect(result.truncated, isFalse);
  });

  test('YouTube Music album import reports the track cap as partial', () async {
    final result = await importPlaylistFromUrl(
      _youtubeMusicAlbumUrl,
      fetchYoutubeAlbum: (id) async => MusicReleasePage(
        id: id,
        title: 'Long album',
        tracks: [
          for (var index = 0; index <= 500; index++)
            _albumTrack(
              'video${index.toString().padLeft(6, '0')}',
              'Track $index',
            ),
        ],
      ),
    );
    expect(result.rows, hasLength(500));
    expect(result.songsById, hasLength(500));
    expect(result.truncated, isTrue);
  });

  test('YouTube Music album import stops waiting on cancellation', () async {
    final cancelled = Completer<void>();
    final loading = Completer<MusicReleasePage>();
    final request = importPlaylistFromUrl(
      _youtubeMusicAlbumUrl,
      fetchYoutubeAlbum: (_) => loading.future,
      abortTrigger: cancelled.future,
    );
    final cancelledImport = expectLater(
      request,
      throwsA(
        isA<PlaylistUrlImportException>().having(
          (error) => error.code,
          'code',
          PlaylistUrlImportErrorCode.networkFailed,
        ),
      ),
    );
    cancelled.complete();
    await cancelledImport;
    loading.complete(
      const MusicReleasePage(id: _youtubeMusicAlbumId, title: 'Album'),
    );
  });

  test('resolves the Spotify sharing redirect chain', () async {
    final payload = {
      'props': {
        'pageProps': {
          'state': {
            'data': {
              'entity': {
                'name': 'Short Link Mix',
                'trackList': [
                  {'title': 'Track 1', 'subtitle': 'Artist 1'},
                ],
              },
            },
          },
        },
      },
    };
    final client = MockClient((request) async {
      if (request.url.toString() == 'https://spotify.link/abc') {
        expect(request.followRedirects, isFalse);
        return http.Response(
          '',
          307,
          headers: const {'location': 'https://spotify.app.link/abc'},
        );
      }
      if (request.url.toString() == 'https://spotify.app.link/abc') {
        return http.Response(
          '',
          307,
          headers: const {
            'location': 'https://open.spotify.com/playlist/xyz987',
          },
        );
      }
      if (request.url.toString() ==
          'https://open.spotify.com/embed/playlist/xyz987') {
        return http.Response(
          '<html><script id="__NEXT_DATA__" type="application/json">'
          '${jsonEncode(payload)}</script></html>',
          200,
        );
      }
      return http.Response('Not found', 404);
    });

    final result = await importPlaylistFromUrl(
      'https://spotify.link/abc',
      client: client,
    );
    expect(result.title, 'Short Link Mix');
    expect(result.rows.single.title, 'Track 1');
  });

  test(
    'Deezer pagination failure throws networkFailed instead of partial success',
    () async {
      final client = MockClient((request) async {
        if (request.url.toString() == 'https://api.deezer.com/playlist/503') {
          return http.Response(
            jsonEncode({
              'title': 'Partial',
              'tracks': {
                'data': [
                  {
                    'title': 'Song 1',
                    'artist': {'name': 'Artist 1'},
                  },
                ],
                'next': 'https://api.deezer.com/playlist/503/tracks?index=1',
              },
            }),
            200,
          );
        }
        return http.Response('Service Unavailable', 503);
      });

      await expectLater(
        importPlaylistFromUrl(
          'https://www.deezer.com/playlist/503',
          client: client,
        ),
        throwsA(
          isA<PlaylistUrlImportException>().having(
            (e) => e.code,
            'code',
            PlaylistUrlImportErrorCode.networkFailed,
          ),
        ),
      );
    },
  );

  test(
    'resolves Deezer sharing destination without the landing page',
    () async {
      final shortUrl = Uri.https('link.deezer.com', '/s/abc');
      final target = Uri.https('www.deezer.com', '/br/playlist/999');
      final wrapper = Uri.https('link.deezer.com', '/', {'dest': '$target'});
      final client = MockClient((request) async {
        if (request.url == shortUrl) {
          return http.Response('', 301, headers: {'location': '$wrapper'});
        }
        expect(request.url, Uri.https('api.deezer.com', '/playlist/999'));
        return http.Response(
          jsonEncode({
            'title': 'Short Link',
            'nb_tracks': 1,
            'tracks': {
              'data': [
                {
                  'title': 'First',
                  'artist': {'name': 'Artist'},
                },
              ],
            },
          }),
          200,
        );
      });
      final result = await importPlaylistFromUrl('$shortUrl', client: client);
      expect(result.title, 'Short Link');
      expect(result.rows.single.artist, 'Artist');
    },
  );

  test('hydrates SoundCloud stub track IDs beyond the first 5 tracks', () async {
    final hydration = [
      {
        'hydratable': 'playlist',
        'data': {
          'title': 'Big SC Set',
          'tracks': [
            {
              'id': 1,
              'title': 'Full Track 1',
              'user': {'username': 'Artist 1'},
            },
            {'id': 2},
            {'id': 3},
          ],
        },
      },
    ];
    final client = MockClient((request) async {
      final url = request.url.toString();
      if (url == 'https://on.soundcloud.com/big-set') {
        return http.Response(
          '',
          302,
          headers: const {'location': 'https://soundcloud.com/dj/sets/big-set'},
        );
      }
      if (url == 'https://soundcloud.com/dj/sets/big-set') {
        return http.Response(
          '<html><script src="https://a-v2.sndcdn.com/assets/app-123.js"></script>'
          '<script>window.__sc_hydration = ${jsonEncode(hydration)};</script></html>',
          200,
        );
      }
      if (url == 'https://a-v2.sndcdn.com/assets/app-123.js') {
        return http.Response(
          'var cfg={client_id:"ABCDEFGHIJKLMNOPQRSTUV123456"};',
          200,
        );
      }
      if (request.url.host == 'api-v2.soundcloud.com' &&
          request.url.path == '/tracks') {
        expect(request.url.queryParameters['ids'], '2,3');
        expect(
          request.url.queryParameters['client_id'],
          'ABCDEFGHIJKLMNOPQRSTUV123456',
        );
        return http.Response(
          jsonEncode([
            {
              'id': 3,
              'title': 'Hydrated Track 3',
              'user': {'username': 'Artist 3'},
            },
            {
              'id': 2,
              'title': 'Hydrated Track 2',
              'user': {'username': 'Artist 2'},
            },
          ]),
          200,
        );
      }
      return http.Response('Not found', 404);
    });

    final result = await importPlaylistFromUrl(
      'https://on.soundcloud.com/big-set',
      client: client,
    );
    expect(result.rows.map((r) => '${r.title} - ${r.artist}').toList(), [
      'Full Track 1 - Artist 1',
      'Hydrated Track 2 - Artist 2',
      'Hydrated Track 3 - Artist 3',
    ]);
  });

  test('SoundCloud returns the known tracks for partial confirmation', () async {
    final hydration = [
      {
        'hydratable': 'playlist',
        'data': {
          'title': 'Some tracks',
          'track_count': 2,
          'tracks': [
            {'id': 1, 'title': 'Known'},
            {'id': 2},
          ],
        },
      },
    ];
    final client = MockClient(
      (_) async => http.Response(
        '<script>window.__sc_hydration = ${jsonEncode(hydration)};</script>',
        200,
      ),
    );
    final result = await importPlaylistFromUrl(
      'https://soundcloud.com/artist/sets/partial',
      client: client,
    );
    expect(result.rows.single.title, 'Known');
    expect(result.truncated, isTrue);
  });

  test('SoundCloud hydration tolerates ]; inside track titles', () async {
    final hydration = [
      {
        'hydratable': 'playlist',
        'data': {
          'title': 'Weird [title]; playlist',
          'track_count': 1,
          'tracks': [
            {
              'id': 1,
              'title': 'Track [remix]; edit',
              'user': {'username': 'DJ'},
            },
          ],
        },
      },
    ];
    final client = MockClient(
      (_) async => http.Response(
        '<script>window.__sc_hydration = ${jsonEncode(hydration)};</script>',
        200,
      ),
    );
    final result = await importPlaylistFromUrl(
      'https://soundcloud.com/artist/sets/brackets',
      client: client,
    );
    expect(result.title, 'Weird [title]; playlist');
    expect(result.rows.single.title, 'Track [remix]; edit');
  });
}
