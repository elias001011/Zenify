import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:musify/services/artist_service.dart';

import 'support/app_harness.dart';

const _labelChannel = 'UC1111111111111111111111';
const _artistChannel = 'UC2222222222222222222222';

/// The label channel's browse is refused, but searching the artist by
/// name finds the artist page, as it did before HTTP errors threw.
http.Client _youtube({required List<String> searches}) =>
    MockClient((request) async {
      if (request.method == 'GET') {
        // The seeded channel lookup finds nothing readable.
        return http.Response('<html></html>', 200, request: request);
      }
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      if (request.url.path.endsWith('/search')) {
        searches.add(body['query']?.toString() ?? '');
        return http.Response(
          jsonEncode({
            'contents': [
              {
                'musicResponsiveListItemRenderer': {
                  'navigationEndpoint': {
                    'browseEndpoint': {
                      'browseId': _artistChannel,
                      'browseEndpointContextSupportedConfigs': {
                        'browseEndpointContextMusicConfig': {
                          'pageType': 'MUSIC_PAGE_TYPE_ARTIST',
                        },
                      },
                    },
                  },
                  'flexColumns': [
                    {
                      'musicResponsiveListItemFlexColumnRenderer': {
                        'text': {
                          'runs': [
                            {'text': 'Some Artist'},
                          ],
                        },
                      },
                    },
                  ],
                },
              },
            ],
          }),
          200,
          request: request,
        );
      }
      if (body['browseId'] == _labelChannel) {
        return http.Response(
          jsonEncode({
            'error': {'code': 403, 'message': 'Forbidden'},
          }),
          403,
          request: request,
        );
      }
      return http.Response(
        jsonEncode({
          'header': {
            'musicImmersiveHeaderRenderer': {
              'title': {
                'runs': [
                  {'text': 'Some Artist'},
                ],
              },
            },
          },
        }),
        200,
        request: request,
      );
    });

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useAppSettings(inMemory: true);

  setUp(() async {
    await Hive.box('cache').clear();
  });

  test('a refused channel browse still tries the artist by name', () async {
    final searches = <String>[];
    final profile = await http.runWithClient(
      () => getArtistProfile(_labelChannel, preferredName: 'Some Artist'),
      () => _youtube(searches: searches),
    );

    expect(searches, contains('Some Artist'));
    expect(profile?['ytid'], _artistChannel);
    expect(profile?['title'], 'Some Artist');
  }, timeout: const Timeout(Duration(seconds: 30)));
}
