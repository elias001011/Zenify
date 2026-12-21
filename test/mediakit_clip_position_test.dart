import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_media_kit/mediakit_player.dart';

void main() {
  test('a clipped track loads and seeks at the clip start plus position', () {
    // SponsorBlock clip starting at 0:30; the queue was saved at 0:10 into
    // the clip, so mpv must be sent to 0:40, not back to 0:10.
    expect(
      MediaKitPlayer.nativePosition(
        const Duration(seconds: 10),
        const Duration(seconds: 30),
      ),
      const Duration(seconds: 40),
    );
    expect(
      MediaKitPlayer.nativePosition(const Duration(seconds: 10), null),
      const Duration(seconds: 10),
    );
    expect(
      MediaKitPlayer.nativePosition(Duration.zero, const Duration(seconds: 30)),
      const Duration(seconds: 30),
    );
  });
}
