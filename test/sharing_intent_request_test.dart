import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:musify/services/audio_service.dart';
import 'package:musify/utilities/sharing_intent.dart';

import 'support/app_harness.dart';

class _Handler extends MusifyAudioHandler {
  final played = <Object?>[];

  @override
  Future<bool> playSong(
    Map song, {
    String? mediaId,
    int? transitionId,
    bool playWhenReady = true,
    bool recoveringStalledEntry = false,
  }) async {
    played.add(song['ytid']);
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useAppSettings();
  test('a shared song superseded while loading does not start', () async {
    final handler = _Handler();
    final details = Completer<Map<String, dynamic>>();
    final done = handleYoutubeSharedTextIntent(
      'https://youtu.be/abcdefghijk',
      audioHandler: handler,
      onError: (e, st) => fail('$e'),
      fetchSong: (_, __) => details.future,
    );
    // The user picks something else (or stops) during the lookup.
    handler.beginPlaybackRequest();
    details.complete({'ytid': 'abcdefghijk'});
    await done;
    expect(handler.played, isEmpty);
  });

  test('a shared song still starts when nothing supersedes it', () async {
    final handler = _Handler();
    await handleYoutubeSharedTextIntent(
      'https://youtu.be/abcdefghijk',
      audioHandler: handler,
      onError: (e, st) => fail('$e'),
      fetchSong: (_, __) async => {'ytid': 'abcdefghijk'},
    );
    expect(handler.played, ['abcdefghijk']);
  });
}
