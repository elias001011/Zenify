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

  test('a seek to another clip uses that clip start, not the current one', () {
    // SponsorBlock clips starting at 0:00 and 1:30. jump() only tells mpv
    // to move; the playlist index in the player state catches up through
    // an event, so reading the current clip right after it can still
    // give the clip being left. Repeating the song from the second clip
    // would seek mpv to 1:30 instead of 0:00.
    const starts = [Duration.zero, Duration(seconds: 90)];
    expect(
      MediaKitPlayer.seekClipStart(starts, 0, const Duration(seconds: 90)),
      Duration.zero,
    );
    expect(
      MediaKitPlayer.seekClipStart(starts, 1, Duration.zero),
      const Duration(seconds: 90),
    );
    // A seek inside the current clip keeps its start.
    expect(
      MediaKitPlayer.seekClipStart(starts, null, const Duration(seconds: 90)),
      const Duration(seconds: 90),
    );
    expect(MediaKitPlayer.seekClipStart(starts, 2, Duration.zero), isNull);
  });
}
