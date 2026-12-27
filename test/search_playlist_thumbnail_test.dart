import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:musify/services/playlists_manager.dart';

import 'support/app_harness.dart';

Map<String, dynamic> _playlist(
  String id,
  String title, {
  bool withThumbnail = true,
}) => {
  'playlistRenderer': {
    'playlistId': id,
    'title': {'simpleText': title},
    'videoCountText': {
      'runs': [
        {'text': '12'},
      ],
    },
    if (withThumbnail)
      'thumbnails': [
        {
          'thumbnails': [
            {
              'url': 'https://i.ytimg.com/vi/aaaaaaaaaaa/default.jpg',
              'height': 90,
              'width': 120,
            },
          ],
        },
      ],
  },
};

http.Client _youtube() => MockClient((request) async {
  final data = {
    'estimatedResults': '2',
    'contents': {
      'twoColumnSearchResultsRenderer': {
        'primaryContents': {
          'sectionListRenderer': {
            'contents': [
              {
                'itemSectionRenderer': {
                  'contents': [
                    _playlist(
                      'PLzzqxcoverless',
                      'zzqx coverless',
                      withThumbnail: false,
                    ),
                    _playlist('PLzzqxcovered', 'zzqx covered'),
                  ],
                },
              },
            ],
          },
        },
      },
    },
  };
  return http.Response(
    '<script id="yt-initial-data">${jsonEncode(data)}</script>',
    200,
    request: request,
  );
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useAppSettings(inMemory: true);

  test('a searched playlist without thumbnails does not take the '
      'whole section down', () async {
    final local = {'ytid': 'local-zzqx', 'title': 'Local', 'list': []};
    playlists.add(local);
    addTearDown(() {
      playlists.remove(local);
      onlinePlaylists.value = [];
    });
    onlinePlaylists.value = [];

    final results = await http.runWithClient(
      () => getPlaylists(query: 'zzqx'),
      _youtube,
    );

    final byId = {for (final p in results) p['ytid']: p};
    expect(byId.keys, containsAll(['PLzzqxcoverless', 'PLzzqxcovered']));
    expect(byId['PLzzqxcoverless']?['image'], isNull);
    expect(
      byId['PLzzqxcovered']?['image'],
      'https://i.ytimg.com/vi/aaaaaaaaaaa/default.jpg',
    );
  }, timeout: const Timeout(Duration(seconds: 30)));
}
