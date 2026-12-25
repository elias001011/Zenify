import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/constants/artist_constants.dart';
import 'package:musify/services/artist_service.dart';
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/router_service.dart';
import 'package:musify/utilities/formatter.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

import 'support/app_harness.dart';

const _placeholder = placeholderChannelId;

Video _video(String channelId) => Video(
  VideoId('dQw4w9WgXcQ'),
  'Some Artist - Some Song',
  'Some Artist',
  ChannelId(channelId),
  null,
  null,
  null,
  '',
  const Duration(minutes: 3),
  const ThumbnailSet('dQw4w9WgXcQ'),
  null,
  const Engagement(0, null, null),
  false,
);

void main() {
  useAppSettings();

  test('the placeholder is the all-zero channel id search results carry', () {
    expect(placeholderChannelId, 'UC0000000000000000000000');
    expect(isPlaceholderChannelId(' UC0000000000000000000000 '), isTrue);
    expect(isPlaceholderChannelId('UC1234567890123456789012'), isFalse);
  });

  test('returnSongLayout drops the placeholder channel id', () {
    final layout = returnSongLayout(0, _video(_placeholder));
    expect(layout.containsKey('artistId'), isFalse);
  });

  test('returnSongLayout keeps a real channel id', () {
    final layout = returnSongLayout(0, _video('UC1234567890123456789012'));
    expect(layout['artistId'], 'UC1234567890123456789012');
  });

  test('a saved placeholder still finds the cached artist by name', () async {
    await cacheArtistProfile({
      'ytid': 'UC1234567890123456789012',
      'title': 'Cached Artist',
      'image': 'https://example.com/artist.jpg',
      'topSongs': <Map>[],
    });
    await addOrUpdateData<String>(
      'cache',
      'artist_source_v2_cached%20artist_source-song',
      'UC1234567890123456789012',
    );
    final profile = await getArtistProfile(
      _placeholder,
      preferredName: 'Cached Artist',
      sourceSongId: 'source-song',
    );
    expect(profile?['ytid'], 'UC1234567890123456789012');
    expect(
      getCachedArtistImageSync(
        name: 'Cached Artist',
        artistId: _placeholder,
        sourceSongId: 'source-song',
      ),
      'https://example.com/artist.jpg',
    );
  });

  testWidgets('artistDestination opens a placeholder song by name', (
    tester,
  ) async {
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (ctx) {
            context = ctx;
            return const SizedBox();
          },
        ),
      ),
    );
    final destination = NavigationManager.artistDestination(
      context,
      name: 'Cached Artist',
      artistId: _placeholder,
      sourceSongId: 'source-song',
    );
    expect(destination?.path, endsWith('/artist/Cached%20Artist'));
    expect(destination?.extra['ytid'], 'Cached Artist');
  });
}
