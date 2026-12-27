import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

Map<String, dynamic> _row(String id, {String? channelId}) => {
  'playlistVideoRenderer': {
    'videoId': id,
    'title': {
      'runs': [
        {'text': 'Song $id'},
      ],
    },
    if (channelId != null)
      'ownerText': {
        'runs': [
          {
            'text': 'Artist',
            'navigationEndpoint': {
              'browseEndpoint': {'browseId': channelId},
            },
          },
        ],
      },
  },
};

String _webPage(List<Object?> rows) =>
    '<script id="yt-initial-data">${jsonEncode({
      'contents': {
        'twoColumnBrowseResultsRenderer': {
          'tabs': [
            {
              'tabRenderer': {
                'content': {
                  'sectionListRenderer': {
                    'contents': [
                      {
                        'itemSectionRenderer': {
                          'contents': [
                            {
                              'playlistVideoListRenderer': {'contents': rows},
                            },
                          ],
                        },
                      },
                    ],
                  },
                },
              },
            },
          ],
        },
      },
    })}</script>';

void main() {
  test(
    'a malformed row does not hide a readable row for the same video',
    () async {
      // The music client answers an empty shelf, so the web page is read.
      // Its first row for the video has no channel, the second is whole;
      // another video first appears with an unusable channel id.
      final yt = YoutubeExplode(
        httpClient: YoutubeHttpClient(
          MockClient((request) async {
            if (request.method == 'POST') {
              return http.Response(
                jsonEncode({
                  'contents': {
                    'twoColumnBrowseResultsRenderer': {
                      'secondaryContents': {
                        'sectionListRenderer': {
                          'contents': [
                            {
                              'musicPlaylistShelfRenderer': {
                                'contents': <Object?>[],
                              },
                            },
                          ],
                        },
                      },
                    },
                  },
                }),
                200,
                request: request,
              );
            }
            return http.Response(
              _webPage([
                _row('aaaaaaaaaaa'),
                _row('bbbbbbbbbbb', channelId: 'not-a-channel'),
                _row('aaaaaaaaaaa', channelId: 'UC0000000000000000000000'),
                _row('bbbbbbbbbbb', channelId: 'UC0000000000000000000000'),
                _row('aaaaaaaaaaa', channelId: 'UC0000000000000000000000'),
              ]),
              200,
              request: request,
            );
          }),
        ),
      );
      addTearDown(yt.close);

      final videos = await yt.playlists
          .getVideos('PLmalformedrowtest')
          .toList();
      expect(videos.map((v) => v.id.value), ['aaaaaaaaaaa', 'bbbbbbbbbbb']);
    },
  );
}
