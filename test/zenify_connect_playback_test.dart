import 'package:audio_service/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/services/zenify_connect_playback.dart';
import 'package:musify/services/zenify_connect_service.dart';

import 'support/app_harness.dart';

class _ReceiverHandler extends MusifyAudioHandler {
  List<Map<String, dynamic>> received = [];
  int pauses = 0;

  @override
  Future<bool> loadZenifyConnectQueue(
    List<Map<String, dynamic>> tracks, {
    required int index,
    required Duration position,
    required bool playing,
    required bool Function() stillValid,
  }) async {
    if (!stillValid()) return false;
    received = tracks;
    final items = [
      for (final (index, track) in tracks.indexed)
        MediaItem(
          id: 'receiver-entry-$index',
          title: track['title'] as String,
          extras: {'ytid': track['ytid']},
        ),
    ];
    queue.add(items);
    mediaItem.add(items[index]);
    return true;
  }

  @override
  Future<void> pause() async => pauses++;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useAppSettings(inMemory: true);

  test(
    'the Connect receiver ignores remote paths and rejects local takeover',
    () async {
      final wasEnabled = remoteControlEnabled.value;
      final wasOffline = offlineMode.value;
      addTearDown(() {
        remoteControlEnabled.value = wasEnabled;
        offlineMode.value = wasOffline;
      });
      remoteControlEnabled.value = true;
      offlineMode.value = false;
      final handler = _ReceiverHandler();
      addTearDown(handler.audioPlayer.dispose);
      final playback = ZenifyConnectPlayback(handler);
      await playback.play(
        queue: [
          {
            'ytid': 'abcdefghijk',
            'title': 'Song',
            'audioPath': '/remote-supplied-path',
            'highResImage': 'http://private-host/artwork',
          },
        ],
        index: 0,
        position: Duration.zero,
        playing: true,
        updating: false,
        stillValid: () => true,
      );
      expect(handler.received.single['audioPath'], isNull);
      expect(
        handler.received.single['highResImage'],
        'https://i.ytimg.com/vi/abcdefghijk/maxresdefault.jpg',
      );
      final afterVolume = await playback.setVolume(
        0.45,
        stillValid: () => true,
      );
      expect(handler.localVolume, closeTo(0.45, 0.001));
      expect(afterVolume.volume, closeTo(0.45, 0.001));
      await playback.control(
        ZenifyConnectCommand.pause,
        stillValid: () => true,
      );
      expect(handler.pauses, 1);
      handler.queue.add([
        const MediaItem(id: 'new-local-entry', title: 'Local'),
      ]);
      await expectLater(
        playback.play(
          queue: [
            {'ytid': 'lmnopqrstuv', 'title': 'Other shared song'},
          ],
          index: 0,
          position: Duration.zero,
          playing: true,
          updating: true,
          stillValid: () => true,
        ),
        throwsStateError,
      );
      await expectLater(
        playback.control(ZenifyConnectCommand.pause, stillValid: () => true),
        throwsStateError,
      );
      expect(handler.pauses, 1);
      expect(handler.queue.value.single.id, 'new-local-entry');
    },
  );
}
