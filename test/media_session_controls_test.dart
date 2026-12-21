import 'package:audio_service/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify/services/audio_service.dart' show likeableYtidOf;

void main() {
  group('likeableYtidOf', () {
    MediaItem item(Map<String, dynamic> extras) =>
        MediaItem(id: 'x', title: 'Song', extras: extras);

    test('a regular song can be liked from the media session', () {
      expect(likeableYtidOf(item({'ytid': 'video-1'})), 'video-1');
    });

    test('a local file offers no like, as in the app', () {
      expect(likeableYtidOf(item({'ytid': 'local:/music/song.mp3'})), isNull);
    });

    test('live, empty and missing songs offer no like', () {
      expect(likeableYtidOf(item({'ytid': 'v', 'isLive': true})), isNull);
      expect(likeableYtidOf(item({'ytid': ''})), isNull);
      expect(likeableYtidOf(item({})), isNull);
      expect(likeableYtidOf(null), isNull);
    });
  });
}
