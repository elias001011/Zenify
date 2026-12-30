import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:musify/services/offline_downloads_service.dart';
import 'package:musify/services/settings_manager.dart';

import 'support/app_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useAppSettings(inMemory: true);

  tearDown(() {
    userOfflineSongs.value = [];
    sponsorBlockSupport.value = false;
    offlineMode.value = false;
  });

  test('SponsorBlock segments are fetched only while it is on', () async {
    const ytid = 'abcdefghijk';
    userOfflineSongs.value = [
      {'ytid': ytid, 'title': 'Downloaded'},
    ];
    offlineMode.value = false;

    var asked = 0;
    Future<void> cache() => http.runWithClient(
      () => cacheSponsorBlockSegments(ytid),
      () => MockClient((request) async {
        asked++;
        expect(request.url.host, 'sponsor.ajay.app');
        return http.Response('Not Found', 404);
      }),
    );

    sponsorBlockSupport.value = false;
    await cache();
    expect(asked, 0, reason: 'off means no network for a download');
    expect(getCachedSponsorBlockSegments(ytid), isNull);

    sponsorBlockSupport.value = true;
    await cache();
    expect(asked, 1, reason: 'on keeps the lookup');
    expect(getCachedSponsorBlockSegments(ytid), isEmpty);
  });
}
