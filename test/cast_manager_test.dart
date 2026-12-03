import 'package:dart_cast/dart_cast.dart' show CastMediaType, SessionState;
import 'package:flutter_test/flutter_test.dart';
import 'package:musify/services/cast_manager.dart';

void main() {
  group('CastManager.headersForStreamUrl', () {
    test('returns playback headers for googlevideo.com stream URLs', () {
      final headers = CastManager.headersForStreamUrl(
        'https://rr1---sn-abc.googlevideo.com/videoplayback?id=1',
        'dQw4w9WgXcQ',
      );
      expect(headers, isNotNull);
      expect(headers!.containsKey('user-agent'), isTrue);
    });

    test('returns null for non-YouTube URLs', () {
      expect(
        CastManager.headersForStreamUrl(
          'https://example.com/audio.mp4',
          'dQw4w9WgXcQ',
        ),
        isNull,
      );
    });
  });

  group('CastManager.shouldToggleCastOnLocalPlay', () {
    test('allows toggling only for the song already loaded on the device', () {
      expect(
        CastManager.shouldToggleCastOnLocalPlay(
          isCasting: true,
          loadingMedia: false,
          switchingItem: false,
          castId: 'songA',
          currentItemId: 'songA',
          suppressedForHandoff: false,
        ),
        isTrue,
      );
    });

    test('does not pause cast while handing off or loading another track', () {
      expect(
        CastManager.shouldToggleCastOnLocalPlay(
          isCasting: true,
          loadingMedia: true,
          switchingItem: false,
          castId: 'songB',
          currentItemId: 'songB',
          suppressedForHandoff: false,
        ),
        isFalse,
      );
      expect(
        CastManager.shouldToggleCastOnLocalPlay(
          isCasting: true,
          loadingMedia: false,
          switchingItem: true,
          castId: 'songA',
          currentItemId: 'songA',
          suppressedForHandoff: false,
        ),
        isFalse,
      );
      expect(
        CastManager.shouldToggleCastOnLocalPlay(
          isCasting: true,
          loadingMedia: false,
          switchingItem: false,
          castId: 'songB',
          currentItemId: 'songB',
          suppressedForHandoff: true,
        ),
        isFalse,
      );
      expect(
        CastManager.shouldToggleCastOnLocalPlay(
          isCasting: true,
          loadingMedia: false,
          switchingItem: false,
          castId: 'songA',
          currentItemId: 'songB',
          suppressedForHandoff: false,
        ),
        isFalse,
      );
    });
  });

  group('CastManager.isNaturalTrackEnd', () {
    test('detects playing or buffering -> idle when not switching tracks', () {
      expect(
        CastManager.isNaturalTrackEnd(
          before: SessionState.playing,
          next: SessionState.idle,
          loadingMedia: false,
          switchingItem: false,
        ),
        isTrue,
      );
      expect(
        CastManager.isNaturalTrackEnd(
          before: SessionState.buffering,
          next: SessionState.idle,
          loadingMedia: false,
          switchingItem: false,
        ),
        isTrue,
      );
    });

    test('ignores idle transitions during media load or track switch', () {
      expect(
        CastManager.isNaturalTrackEnd(
          before: SessionState.playing,
          next: SessionState.idle,
          loadingMedia: true,
          switchingItem: false,
        ),
        isFalse,
      );
      expect(
        CastManager.isNaturalTrackEnd(
          before: SessionState.playing,
          next: SessionState.idle,
          loadingMedia: false,
          switchingItem: true,
        ),
        isFalse,
      );
      expect(
        CastManager.isNaturalTrackEnd(
          before: SessionState.paused,
          next: SessionState.idle,
          loadingMedia: false,
          switchingItem: false,
        ),
        isFalse,
      );
    });
  });

  group('CastManager.mediaTypeFor', () {
    test('detects HLS, WebM/MKV, MPEG-TS and defaults to MP4', () {
      expect(
        CastManager.mediaTypeFor('https://example.com/live/master.m3u8'),
        CastMediaType.hls,
      );
      expect(
        CastManager.mediaTypeFor('/music/track.webm'),
        CastMediaType.mkv,
      );
      expect(
        CastManager.mediaTypeFor(
          'https://rr1---sn.googlevideo.com/videoplayback?mime=audio%2Fwebm',
        ),
        CastMediaType.mkv,
      );
      expect(
        CastManager.mediaTypeFor('/music/stream.ts'),
        CastMediaType.mpegTs,
      );
      expect(
        CastManager.mediaTypeFor('/music/track.m4a'),
        CastMediaType.mp4,
      );
    });
  });
}
