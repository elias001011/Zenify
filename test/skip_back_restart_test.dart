import 'package:flutter_test/flutter_test.dart';
import 'package:musify/utilities/app_utils.dart';

/// gokadzev/Musify#957: the previous button always stepped back a song, so
/// replaying the one playing meant going back and then forward again, which
/// counts songs as played that nobody asked to hear.
void main() {
  group('skipBackRestartsSong', () {
    test('a press right at the start steps back a song', () {
      expect(
        skipBackRestartsSong(position: Duration.zero, hasPrevious: true),
        isFalse,
      );
      expect(
        skipBackRestartsSong(
          position: const Duration(seconds: 4, milliseconds: 999),
          hasPrevious: true,
        ),
        isFalse,
      );
    });

    test('once into the song, back restarts it', () {
      expect(
        skipBackRestartsSong(
          position: skipBackRestartThreshold,
          hasPrevious: true,
        ),
        isTrue,
      );
      expect(
        skipBackRestartsSong(
          position: const Duration(minutes: 2),
          hasPrevious: true,
        ),
        isTrue,
      );
    });

    test('the first song of a queue restarts whenever back is pressed', () {
      expect(
        skipBackRestartsSong(position: Duration.zero, hasPrevious: false),
        isTrue,
      );
    });

    test('the threshold is adjustable', () {
      expect(
        skipBackRestartsSong(
          position: const Duration(seconds: 3),
          hasPrevious: true,
          threshold: const Duration(seconds: 2),
        ),
        isTrue,
      );
    });
  });

  group('playedIntoSong', () {
    test('a cut at the start does not count as played', () {
      // SponsorBlock cut 0:00-0:10: one second heard is 0:11 in
      // whole-song time, and previous still steps back there.
      expect(
        playedIntoSong(
          position: const Duration(seconds: 11),
          start: const Duration(seconds: 10),
        ),
        const Duration(seconds: 1),
      );
      expect(
        skipBackRestartsSong(
          position: playedIntoSong(
            position: const Duration(seconds: 11),
            start: const Duration(seconds: 10),
          ),
          hasPrevious: true,
        ),
        isFalse,
      );
      // Six seconds heard past the same cut restarts.
      expect(
        skipBackRestartsSong(
          position: playedIntoSong(
            position: const Duration(seconds: 16),
            start: const Duration(seconds: 10),
          ),
          hasPrevious: true,
        ),
        isTrue,
      );
    });

    test('no cut and before the start stay put', () {
      expect(
        playedIntoSong(
          position: const Duration(seconds: 3),
          start: Duration.zero,
        ),
        const Duration(seconds: 3),
      );
      expect(
        playedIntoSong(
          position: const Duration(seconds: 5),
          start: const Duration(seconds: 10),
        ),
        Duration.zero,
      );
    });
  });

  group('previousButtonEnabled', () {
    test('the first song can restart from the system controls too', () {
      expect(
        previousButtonEnabled(
          playsRadio: false,
          canSkipRadio: false,
          hasPrevious: false,
          hasCurrentSong: true,
          isLive: false,
        ),
        isTrue,
      );
    });

    test('live and nothing playing stay disabled', () {
      expect(
        previousButtonEnabled(
          playsRadio: false,
          canSkipRadio: false,
          hasPrevious: false,
          hasCurrentSong: true,
          isLive: true,
        ),
        isFalse,
      );
      expect(
        previousButtonEnabled(
          playsRadio: false,
          canSkipRadio: false,
          hasPrevious: false,
          hasCurrentSong: false,
          isLive: false,
        ),
        isFalse,
      );
    });

    test('radio follows station skipping, previous always works', () {
      expect(
        previousButtonEnabled(
          playsRadio: true,
          canSkipRadio: false,
          hasPrevious: true,
          hasCurrentSong: true,
          isLive: true,
        ),
        isFalse,
      );
      expect(
        previousButtonEnabled(
          playsRadio: false,
          canSkipRadio: false,
          hasPrevious: true,
          hasCurrentSong: false,
          isLive: false,
        ),
        isTrue,
      );
    });
  });
}
