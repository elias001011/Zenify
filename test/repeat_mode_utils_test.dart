import 'package:audio_service/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify/utilities/repeat_mode_utils.dart';

void main() {
  group('nextRepeatMode', () {
    test('cycles off, queue, song, off with more than one song queued', () {
      expect(
        nextRepeatMode(AudioServiceRepeatMode.none, queueLength: 3),
        AudioServiceRepeatMode.all,
      );
      expect(
        nextRepeatMode(AudioServiceRepeatMode.all, queueLength: 3),
        AudioServiceRepeatMode.one,
      );
      expect(
        nextRepeatMode(AudioServiceRepeatMode.one, queueLength: 3),
        AudioServiceRepeatMode.none,
      );
    });

    test('a single queued song skips straight to repeating it', () {
      expect(
        nextRepeatMode(AudioServiceRepeatMode.none, queueLength: 1),
        AudioServiceRepeatMode.one,
      );
      expect(
        nextRepeatMode(AudioServiceRepeatMode.none, queueLength: 0),
        AudioServiceRepeatMode.one,
      );
    });
    test('group repeat advances to repeating the current song', () {
      expect(
        nextRepeatMode(AudioServiceRepeatMode.group, queueLength: 3),
        AudioServiceRepeatMode.one,
      );
    });
  });
}
