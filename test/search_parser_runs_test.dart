import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:youtube_explode_dart/src/reverse_engineering/pages/search_page.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

Map<String, dynamic> _video({
  required String id,
  required Map<String, dynamic> viewCountText,
}) => {
  'videoRenderer': {
    'videoId': id,
    'title': {
      'runs': [
        {'text': 'Song $id'},
      ],
    },
    'ownerText': {
      'runs': [
        {
          'text': 'Artist',
          'navigationEndpoint': {
            'browseEndpoint': {'browseId': 'UC1234567890123456789012'},
          },
        },
      ],
    },
    'lengthText': {'simpleText': '3:00'},
    'viewCountText': viewCountText,
    'thumbnail': {'thumbnails': <dynamic>[]},
  },
};

String _page(List<dynamic> items) {
  final data = {
    'estimatedResults': '3',
    'contents': {
      'twoColumnSearchResultsRenderer': {
        'primaryContents': {
          'sectionListRenderer': {
            'contents': [
              {
                'itemSectionRenderer': {'contents': items},
              },
            ],
          },
        },
      },
    },
  };
  return '<html><body><script id="yt-initial-data">'
      '${jsonEncode(data)}</script></body></html>';
}

void main() {
  test('view count only in runs does not break the whole search', () {
    final page = SearchPage.parse(
      _page([
        _video(
          id: 'aaaaaaaaaaa',
          viewCountText: {
            'runs': [
              {'text': '1,234 views'},
            ],
          },
        ),
        // Malformed items: no fields the parser requires, and not a map.
        {'videoRenderer': <String, dynamic>{}},
        'not a map',
        _video(
          id: 'bbbbbbbbbbb',
          viewCountText: {
            'runs': [
              {'text': '56'},
              {'text': 'watching'},
            ],
          },
        ),
        {
          'channelRenderer': {
            'channelId': 'UC1234567890123456789012',
            'title': {'simpleText': 'Artist'},
            'videoCountText': {
              'runs': [
                {'text': '42 videos'},
              ],
            },
            'thumbnail': {'thumbnails': <dynamic>[]},
          },
        },
      ]),
      // Reference case reported by Elias on 2026-12-26: this search failed
      // in Zenify while the same query worked in his installed Musify.
      'chuva para dormir',
    );

    final results = page.searchContent;
    expect(results, hasLength(3));
    final first = results[0] as SearchVideo;
    expect(first.viewCount, 1234);
    expect(first.isLive, isFalse);
    final live = results[1] as SearchVideo;
    expect(live.viewCount, 56);
    expect(live.isLive, isTrue);
    final channel = results[2] as SearchChannel;
    expect(channel.videoCount, 42);
  });
}
