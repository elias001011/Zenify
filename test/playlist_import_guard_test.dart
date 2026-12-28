import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:musify/services/playlist_url_import_service.dart';
import 'package:musify/services/proxy_manager.dart' show ytClient;

import 'support/app_harness.dart';

Map<String, dynamic> _musicRow(String id, String title) => {
  'musicResponsiveListItemRenderer': {
    'playlistItemData': {'videoId': id},
    'flexColumns': [
      {
        'musicResponsiveListItemFlexColumnRenderer': {
          'text': {
            'runs': [
              {'text': title},
            ],
          },
        },
      },
      {
        'musicResponsiveListItemFlexColumnRenderer': {
          'text': {
            'runs': [
              {'text': 'Artist'},
            ],
          },
        },
      },
    ],
  },
};

Map<String, dynamic> _continuationItem(String token) => {
  'continuationItemRenderer': {
    'continuationEndpoint': {
      'continuationCommand': {'token': token},
    },
  },
};

Map<String, dynamic> _musicFirstPage(List<Object?> items) => {
  'contents': {
    'twoColumnBrowseResultsRenderer': {
      'secondaryContents': {
        'sectionListRenderer': {
          'contents': [
            {
              'musicPlaylistShelfRenderer': {'contents': items},
            },
          ],
        },
      },
    },
  },
};

Map<String, dynamic> _continuationPage(List<Object?> items) => {
  'onResponseReceivedActions': [
    {
      'appendContinuationItemsAction': {'continuationItems': items},
    },
  ],
};

http.Response _json(http.Request request, Object body, [int status = 200]) =>
    http.Response(jsonEncode(body), status, request: request);

/// Serves the playlist metadata page for the import's title lookup.
http.Response _metadata(http.Request request) => http.Response(
  '<script id="yt-initial-data">${jsonEncode({
    'metadata': {
      'playlistMetadataRenderer': {'title': 'Guard Playlist'},
    },
  })}</script>',
  200,
  request: request,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useAppSettings(inMemory: true);

  // ytClient is a process-wide singleton whose HTTP client is bound to
  // the zone of its first use, so every test shares one MockClient and
  // routes by playlist id / continuation token.
  var browseCalls = 0;
  final client = MockClient((request) async {
    if (request.method == 'GET') {
      final id = request.url.queryParameters['list'] ?? '';
      if (id.startsWith('PLfail')) {
        return http.Response('', 403, request: request);
      }
      return _metadata(request);
    }
    browseCalls++;
    final body = jsonDecode(request.body) as Map<String, dynamic>;
    final browseId = body['browseId']?.toString() ?? '';
    return switch (body['continuation']) {
      'token-page1' => _json(
        request,
        _continuationPage([
          {'musicResponsiveListItemRenderer': 'broken'},
          'junk',
          _continuationItem('token-page2'),
        ]),
      ),
      'token-page2' => _json(
        request,
        _continuationPage([_musicRow('bbbbbbbbbbb', 'Last Page')]),
      ),
      'token-loop' => _json(
        request,
        _continuationPage([
          _musicRow('aaaaaaaaaaa', 'Only Page'),
          _continuationItem('token-loop'),
        ]),
      ),
      'token-partial' => _json(request, {
        'error': {'code': 403, 'message': 'forbidden'},
      }, 403),
      // A 200 whose body carries no item container at all.
      'token-structure' => _json(request, {
        'responseContext': <String, dynamic>{},
      }),
      // A 200 whose recognized container is simply empty.
      'token-emptycont' => _json(request, _continuationPage([])),
      // A 200 whose container holds only values that are not items.
      'token-junkcont' => _json(request, _continuationPage(['junk', 42, null])),
      _ when browseId.contains('PLmalformed') => _json(
        request,
        _musicFirstPage([
          _musicRow('aaaaaaaaaaa', 'Good One'),
          'junk',
          {
            'musicResponsiveListItemRenderer': {
              'flexColumns': 'broken',
              'playlistItemData': {'videoId': 42},
            },
          },
          {'musicResponsiveListItemRenderer': 'broken'},
          {
            'lockupViewModel': {
              'contentType': 'LOCKUP_CONTENT_TYPE_VIDEO',
              'contentId': 42,
            },
          },
          _musicRow('bbbbbbbbbbb', 'Good Two'),
        ]),
      ),
      _ when browseId.contains('PLpages') => _json(
        request,
        _musicFirstPage([
          _musicRow('aaaaaaaaaaa', 'First Page'),
          _continuationItem('token-page1'),
        ]),
      ),
      _ when browseId.contains('PLloop') => _json(
        request,
        _musicFirstPage([
          _musicRow('aaaaaaaaaaa', 'Only Page'),
          _continuationItem('token-loop'),
        ]),
      ),
      _ when browseId.contains('PLpartial') => _json(
        request,
        _musicFirstPage([
          _musicRow('aaaaaaaaaaa', 'Kept Song'),
          _continuationItem('token-partial'),
        ]),
      ),
      _ when browseId.contains('PLstructure') => _json(
        request,
        _musicFirstPage([
          _musicRow('aaaaaaaaaaa', 'Kept Song'),
          _continuationItem('token-structure'),
        ]),
      ),
      _ when browseId.contains('PLemptycont') => _json(
        request,
        _musicFirstPage([
          _musicRow('aaaaaaaaaaa', 'Kept Song'),
          _continuationItem('token-emptycont'),
        ]),
      ),
      _ when browseId.contains('PLjunkcont') => _json(
        request,
        _musicFirstPage([
          _musicRow('aaaaaaaaaaa', 'Kept Song'),
          _continuationItem('token-junkcont'),
        ]),
      ),
      // No item container on the music first page nor on the web
      // browse fallback: the list could not be read at all.
      _ when browseId.contains('PLfirststructure') => _json(
        request,
        <String, dynamic>{},
      ),
      // A recognized empty container on the music first page; the web
      // browse fallback (the plain id) falls through to the 403 below.
      _ when browseId.contains('VLPLfirstempty') => _json(
        request,
        _musicFirstPage([]),
      ),
      _ => _json(request, {
        'error': {'code': 403, 'message': 'forbidden'},
      }, 403),
    };
  });

  Future<List<String>> titlesOf(String playlistId) =>
      http.runWithClient(() async {
        final videos = await ytClient.playlists
            .getVideos(playlistId)
            .toList()
            .timeout(const Duration(seconds: 10));
        return videos.map((v) => v.title).toList();
      }, () => client);

  group('playlist item guard', () {
    // Upstream #1120: invalid container values make the load partial.
    // The readable rows still arrive first; the stream then throws so
    // no caller caches the list as the whole playlist.
    test(
      'malformed items are skipped, the rest kept, then it throws',
      () async {
        final titles = <String>[];
        await expectLater(
          http.runWithClient(
            () => ytClient.playlists
                .getVideos('PLmalformedGuardGuard1')
                .forEach((v) => titles.add(v.title)),
            () => client,
          ),
          throwsA(anything),
        );
        expect(titles, ['Good One', 'Good Two']);
      },
    );

    test('a page of only malformed items does not end the playlist', () async {
      browseCalls = 0;
      final titles = <String>[];
      await expectLater(
        http.runWithClient(
          () => ytClient.playlists
              .getVideos('PLpagesGuardGuardGuard1')
              .forEach((v) => titles.add(v.title)),
          () => client,
        ),
        throwsA(anything),
      );
      expect(titles, ['First Page', 'Last Page']);
      expect(browseCalls, 3);
    });

    test('a repeated continuation token fails instead of looping', () async {
      // Throwing (not ending cleanly) is what keeps a partial list from
      // being cached as the whole playlist; the import below is the
      // caller that turns a mid-stream failure into a partial import.
      browseCalls = 0;
      await expectLater(titlesOf('PLloopGuardGuardGuard12'), throwsA(anything));
      expect(browseCalls, lessThanOrEqualTo(3));
    });
  });

  group('partial playlist import', () {
    test('a failing continuation keeps what already arrived', () async {
      final imported = await http.runWithClient(
        () => importPlaylistFromUrl(
          'https://www.youtube.com/playlist?list=PLpartialGuardGuard12',
        ),
        () => client,
      );

      expect(imported.rows, hasLength(1));
      expect(imported.rows.single.title, 'Kept Song');
      expect(imported.truncated, isTrue);
    });

    test(
      'a continuation page without an item container truncates the import',
      () async {
        final imported = await http.runWithClient(
          () => importPlaylistFromUrl(
            'https://www.youtube.com/playlist?list=PLstructureGuardGuard1',
          ),
          () => client,
        );

        expect(imported.rows, hasLength(1));
        expect(imported.rows.single.title, 'Kept Song');
        expect(imported.truncated, isTrue);
      },
    );

    test(
      'a continuation page of only invalid values truncates the import',
      () async {
        final imported = await http.runWithClient(
          () => importPlaylistFromUrl(
            'https://www.youtube.com/playlist?list=PLjunkcontGuardGuard1',
          ),
          () => client,
        );

        expect(imported.rows, hasLength(1));
        expect(imported.truncated, isTrue);
      },
    );

    test('a recognized empty continuation page completes the import', () async {
      final imported = await http.runWithClient(
        () => importPlaylistFromUrl(
          'https://www.youtube.com/playlist?list=PLemptycontGuardGuard1',
        ),
        () => client,
      );

      expect(imported.rows, hasLength(1));
      expect(imported.rows.single.title, 'Kept Song');
      expect(imported.truncated, isFalse);
    });

    test('a first page without an item container fails the import, '
        'not as an empty playlist', () async {
      await expectLater(
        http.runWithClient(
          () => importPlaylistFromUrl(
            'https://www.youtube.com/playlist?list=PLfirststructureGuard1',
          ),
          () => client,
        ),
        throwsA(
          isA<PlaylistUrlImportException>().having(
            (e) => e.code,
            'code',
            PlaylistUrlImportErrorCode.networkFailed,
          ),
        ),
      );
    });

    test('a recognized empty first page imports as an empty playlist '
        'even when the web browse fallback fails', () async {
      await expectLater(
        http.runWithClient(
          () => importPlaylistFromUrl(
            'https://www.youtube.com/playlist?list=PLfirstemptyGuardGuard1',
          ),
          () => client,
        ),
        throwsA(
          isA<PlaylistUrlImportException>().having(
            (e) => e.code,
            'code',
            PlaylistUrlImportErrorCode.emptyPlaylist,
          ),
        ),
      );
    });

    test('a first page failure still fails the import', () async {
      await expectLater(
        http.runWithClient(
          () => importPlaylistFromUrl(
            'https://www.youtube.com/playlist?list=PLfailGuardGuardGuard1',
          ),
          () => client,
        ),
        throwsA(isA<PlaylistUrlImportException>()),
      );
    });
  });
}
