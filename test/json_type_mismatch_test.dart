import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:youtube_explode_dart/src/extensions/helpers_extension.dart';
import 'package:youtube_explode_dart/src/reverse_engineering/clients/comments_client.dart';
import 'package:youtube_explode_dart/src/reverse_engineering/clients/related_videos_client.dart';
import 'package:youtube_explode_dart/src/reverse_engineering/pages/channel_about_page.dart';
import 'package:youtube_explode_dart/src/reverse_engineering/pages/channel_page.dart';
import 'package:youtube_explode_dart/src/reverse_engineering/pages/channel_upload_page.dart';
import 'package:youtube_explode_dart/src/reverse_engineering/pages/search_page.dart';
import 'package:youtube_explode_dart/src/reverse_engineering/player/player_response.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart'
    hide CommentsClient;

String _htmlPage(Map<String, dynamic> data) =>
    '<html><body><script id="yt-initial-data">'
    '${jsonEncode(data)}</script></body></html>';

Map<String, dynamic> _searchPage(List<dynamic> items, Object? estimated) => {
  'estimatedResults': estimated,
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

void main() {
  test('getT and getJson return null on a type mismatch', () {
    final map = <String, dynamic>{
      'count': 42,
      'ratio': 1.5,
      'title': 'Song',
      'nested': {'value': 7},
      'list': [1, 2],
      'notList': 'nope',
      'notMap': 3,
    };

    expect(map.getT<String>('count'), isNull);
    expect(map.getT<int>('ratio'), isNull);
    expect(map.getT<String>('title'), 'Song');
    expect(map.getJson<String>('nested/value'), isNull);
    expect(map.getJson<int>('nested/value'), 7);
    expect(map.getJson<List<dynamic>>('notList'), isNull);
    expect(map.getJson<Map<String, dynamic>>('notMap'), isNull);
    expect(map.getJson<String>('title/deeper'), isNull);
    expect(map.get('notMap'), isNull);
    expect(map.getList('notList'), isNull);
  });

  test('getList drops entries that are not maps', () {
    final map = <String, dynamic>{
      'items': [
        {'a': 1},
        'junk',
        42,
        {'b': 2},
      ],
    };

    expect(map.getList('items'), [
      {'a': 1},
      {'b': 2},
    ]);
  });

  test('a search video without owner metadata is kept', () {
    final page = SearchPage.parse(
      _htmlPage(
        _searchPage([
          {
            'videoRenderer': {
              'videoId': 'aaaaaaaaaaa',
              'title': {
                'runs': [
                  {'text': 'Song'},
                ],
              },
              // Owner text in a shape the parser does not expect.
              'ownerText': {'simpleText': 42},
              'lengthText': {'simpleText': '3:00'},
              'thumbnail': {
                'thumbnails': [
                  {'url': 42, 'height': 90, 'width': 120},
                  {
                    'url': 'https://i.ytimg.com/vi/aaaaaaaaaaa/default.jpg',
                    'height': 90,
                    'width': 120,
                  },
                ],
              },
            },
          },
          {
            'lockupViewModel': {
              'contentType': 'LOCKUP_CONTENT_TYPE_PLAYLIST',
              'contentId': 'PL1234567890',
              'metadata': {
                'lockupMetadataViewModel': {
                  'title': {'content': 'A playlist'},
                },
              },
              // No thumbnails and no video-count badge.
            },
          },
        ], 123),
      ),
      'song',
    );

    expect(page.estimatedResults, 123);
    expect(page.searchContent, hasLength(2));
    final video = page.searchContent[0] as SearchVideo;
    expect(video.title, 'Song');
    expect(video.author, isEmpty);
    expect(video.channelId, 'UC0000000000000000000000');
    expect(video.thumbnails, hasLength(1));
    final playlist = page.searchContent[1] as SearchPlaylist;
    expect(playlist.title, 'A playlist');
    expect(playlist.videoCount, 0);
    expect(playlist.thumbnails, isEmpty);
  });

  test('a non-numeric estimated result count reads as zero', () {
    final page = SearchPage.parse(
      _htmlPage(_searchPage(const [], 'many')),
      'song',
    );

    expect(page.estimatedResults, 0);
    expect(page.searchContent, isEmpty);
  });

  test('search sections that are not maps read as missing', () {
    Map<String, dynamic> pageWith(List<dynamic> sections) => {
      'contents': {
        'twoColumnSearchResultsRenderer': {
          'primaryContents': {
            'sectionListRenderer': {'contents': sections},
          },
        },
      },
    };

    final junkFirst = SearchPage.parse(
      _htmlPage(pageWith(['junk', 42])),
      'song',
    );
    expect(junkFirst.searchContent, isEmpty);
    // ignore: invalid_use_of_internal_member
    expect(junkFirst.initialData.continuationToken, isNull);

    final junkCommand = SearchPage.parse(
      _htmlPage({
        'onResponseReceivedCommands': ['junk'],
      }),
      'song',
    );
    expect(junkCommand.searchContent, isEmpty);
    // ignore: invalid_use_of_internal_member
    expect(junkCommand.initialData.continuationToken, isNull);

    final junkItems = SearchPage.parse(
      _htmlPage({
        'onResponseReceivedCommands': [
          {
            'appendContinuationItemsAction': {
              'continuationItems': ['junk', 42],
            },
          },
        ],
      }),
      'song',
    );
    expect(junkItems.searchContent, isEmpty);
    // ignore: invalid_use_of_internal_member
    expect(junkItems.initialData.continuationToken, isNull);
  });

  test('channel about metadata of the wrong type does not break the page', () {
    final page = ChannelAboutPage.parse(
      _htmlPage({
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
                                'channelAboutFullMetadataRenderer': {
                                  'title': {'simpleText': 42},
                                  'avatar': {'thumbnails': 'nope'},
                                  'links': [
                                    {
                                      'channelExternalLinkViewModel': {
                                        'title': {'content': 'Site'},
                                        'link': {'content': 42},
                                      },
                                    },
                                    {
                                      'channelExternalLinkViewModel': {
                                        'title': {'content': 'Blog'},
                                        'link': {'content': 'example.com'},
                                      },
                                    },
                                  ],
                                },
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
      }),
    );

    expect(page.title, isEmpty);
    expect(page.avatar, isEmpty);
    expect(page.channelLinks, hasLength(1));
    expect(page.channelLinks.single.title, 'Blog');
  });

  test('a channel link icon that is not a map reads as no icon', () {
    final page = ChannelAboutPage.parse(
      _htmlPage({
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
                                'channelAboutFullMetadataRenderer': {
                                  'primaryLinks': [
                                    {
                                      'title': {'simpleText': 'Site'},
                                      'navigationEndpoint': {
                                        'urlEndpoint': {
                                          'url': 'https://example.com',
                                        },
                                      },
                                      'icon': {
                                        'thumbnails': ['junk'],
                                      },
                                    },
                                  ],
                                },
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
      }),
    );

    expect(page.channelLinks, hasLength(1));
    expect(page.channelLinks.single.title, 'Site');
    // ignore: deprecated_member_use
    expect(page.channelLinks.single.icon.toString(), isEmpty);
  });

  test('a channel page with no banner thumbnails has no banner', () {
    final page = ChannelPage.parse(
      _htmlPage({
        'header': {
          'c4TabbedHeaderRenderer': {
            'banner': {'thumbnails': <dynamic>[]},
          },
        },
      }),
    );

    expect(page.channelBannerUrl, isEmpty);
  });

  test('channel uploads skip a malformed item and keep the rest', () {
    Map<String, dynamic> upload(Object? videoId, Object? title) => {
      'richItemRenderer': {
        'content': {
          'videoRenderer': {
            'videoId': videoId,
            'title': {'simpleText': title},
            'thumbnail': {'thumbnails': <dynamic>[]},
          },
        },
      },
    };
    final page = ChannelUploadPage.parse(
      _htmlPage({
        'contents': {
          'twoColumnBrowseResultsRenderer': {
            'tabs': [
              {
                'tabRenderer': {
                  'selected': true,
                  'content': {
                    'richGridRenderer': {
                      'contents': [
                        upload(42, 'Broken'),
                        upload('bbbbbbbbbbb', 42),
                        'junk',
                      ],
                    },
                  },
                },
              },
            ],
          },
        },
      }),
      'UC1234567890123456789012',
      VideoType.normal,
    );

    expect(page.uploads, hasLength(1));
    expect(page.uploads.single.videoId.value, 'bbbbbbbbbbb');
    expect(page.uploads.single.videoTitle, isEmpty);
  });

  test('comments with mismatched optional fields are kept, broken ones '
      'skipped', () {
    Map<String, dynamic> comment(Map<String, dynamic> renderer) => {
      'commentThreadRenderer': {
        'comment': {'commentRenderer': renderer},
      },
    };
    final client = CommentsClient({
      'onResponseReceivedEndpoints': [
        {
          'reloadContinuationItemsCommand': {
            'continuationItems': [
              comment({
                'authorText': {'simpleText': 42},
                'authorThumbnail': {'thumbnails': <dynamic>[]},
                'authorEndpoint': {
                  'browseEndpoint': {'browseId': 'UC1234567890123456789012'},
                },
                'contentText': {
                  'runs': [
                    {'text': 'Nice'},
                  ],
                },
                'publishedTimeText': {
                  'runs': [
                    {'text': 42},
                  ],
                },
              }),
              {'commentThreadRenderer': 'junk'},
              comment({
                'authorText': {'simpleText': 'Ana'},
                'contentText': {
                  'runs': [
                    {'text': 'Second'},
                  ],
                },
              }),
            ],
          },
        },
      ],
    });

    final comments = client.comments!;
    expect(comments, hasLength(2));
    expect(comments[0].author, isEmpty);
    expect(comments[0].channelThumbnail, isEmpty);
    expect(comments[0].publishTime, isEmpty);
    expect(comments[0].text, 'Nice');
    expect(comments[1].author, 'Ana');
    expect(client.getCommentsCount(), 0);
  });

  test('a comments answer of the wrong shape reads as no comments', () {
    final client = CommentsClient({'onResponseReceivedEndpoints': 'junk'});

    expect(client.comments, isNull);
    expect(client.getCommentsCount(), 0);
  });

  test('player metadata sent as numbers is read as numbers', () {
    final response = PlayerResponse({
      'videoDetails': {
        'title': 'Song',
        'lengthSeconds': 187,
        'viewCount': 1234,
        'keywords': ['music', 42, 'live'],
      },
      'streamingData': {
        'formats': [
          'junk',
          {'itag': 18, 'url': 'https://example.com/video'},
        ],
        'adaptiveFormats': 'junk',
      },
    });

    expect(response.videoDuration, const Duration(seconds: 187));
    expect(response.videoViewCount, 1234);
    expect(response.videoKeywords, ['music', 'live']);
    expect(response.muxedStreams, hasLength(1));
    expect(response.adaptiveStreams, isEmpty);
  });

  test('related videos skip a malformed item and keep the rest', () {
    Map<String, dynamic> lockup(Object? videoId, String title) => {
      'lockupViewModel': {
        'rendererContext': {
          'commandContext': {
            'onTap': {
              'innertubeCommand': {
                'watchEndpoint': {'videoId': videoId},
              },
            },
          },
        },
        'metadata': {
          'lockupMetadataViewModel': {
            'title': {'content': title},
            'image': {
              'decoratedAvatarViewModel': {
                'rendererContext': {
                  'commandContext': {
                    'onTap': {
                      'innertubeCommand': {
                        'browseEndpoint': {
                          'browseId': 'UC1234567890123456789012',
                        },
                      },
                    },
                  },
                },
              },
            },
          },
        },
      },
    };
    final client = RelatedVideosClient([
      lockup(42, 'Broken'),
      lockup('ccccccccccc', 'Good'),
    ]);

    final videos = client.relatedVideos().toList();
    expect(videos, hasLength(1));
    expect(videos.single.title, 'Good');
  });
}
