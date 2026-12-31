import 'dart:async';
import 'dart:io';

import 'package:audio_service_platform_interface/audio_service_platform_interface.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify/services/desktop_media_artwork.dart';
import 'package:musify/services/notification_audio_handler.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'native metadata writes wait for the previous write even on error',
    () async {
      final platform = AndroidNotificationAudioPlatform();
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final firstSent = Completer<void>();
      final releaseFirst = Completer<void>();
      final sent = <String?>[];
      messenger.setMockMethodCallHandler(platform.handlerChannel, (call) async {
        expect(call.method, 'setMediaItem');
        final metadata = (call.arguments as Map)['mediaItem'] as Map;
        sent.add(metadata['artUri'] as String?);
        if (sent.length == 1) {
          firstSent.complete();
          await releaseFirst.future;
          throw PlatformException(code: 'TEST');
        }
        return null;
      });
      addTearDown(() {
        if (!releaseFirst.isCompleted) releaseFirst.complete();
        messenger.setMockMethodCallHandler(platform.handlerChannel, null);
      });

      final initial = platform.setMediaItem(
        const SetMediaItemRequest(
          mediaItem: MediaItemMessage(id: 'track', title: 'Track'),
        ),
      );
      final failure = expectLater(initial, throwsA(isA<PlatformException>()));
      final thumbnail = Uri.file('/tmp/thumbnail.png');
      final next = platform.setMediaItem(
        SetMediaItemRequest(
          mediaItem: MediaItemMessage(
            id: 'track',
            title: 'Track',
            artUri: thumbnail,
          ),
        ),
      );
      await firstSent.future;
      await Future<void>.delayed(Duration.zero);
      expect(sent, [null]);

      releaseFirst.complete();
      await failure;
      await next;
      expect(sent, [null, thumbnail.toString()]);
    },
  );

  test(
    'DesktopMediaArtwork reports errors via onError while returning null',
    () async {
      final directory = await Directory.systemTemp.createTemp('zenify_artwork');
      addTearDown(() => directory.delete(recursive: true));
      Object? reportedError;
      final cache = DesktopMediaArtwork(
        cacheDirectory: () async => directory,
        read: (_) async => throw const HttpException('500'),
        onError: (error, _) => reportedError = error,
      );

      final result = await cache.resolve(
        Uri.https('example.com', '/broken.png'),
      );
      expect(result, isNull);
      expect(reportedError, isA<HttpException>());
    },
  );
}
