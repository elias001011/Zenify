import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:audio_service/audio_service.dart';
import 'package:audio_service_platform_interface/audio_service_platform_interface.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify/services/media_artwork.dart';
import 'package:musify/services/notification_audio_handler.dart';

Future<List<int>> _imageBytes(int width, int height) async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawColor(const ui.Color(0xff4499ee), ui.BlendMode.src);
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  final png = (await image.toByteData(format: ui.ImageByteFormat.png))!;
  image.dispose();
  picture.dispose();
  return png.buffer.asUint8List();
}

Future<(int, int)> _dimensions(Uri imageFile) async {
  final buffer = await ui.ImmutableBuffer.fromUint8List(
    await File.fromUri(imageFile).readAsBytes(),
  );
  final descriptor = await ui.ImageDescriptor.encoded(buffer);
  final dimensions = (descriptor.width, descriptor.height);
  descriptor.dispose();
  buffer.dispose();
  return dimensions;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'Android receives bounded covers for network and local artwork',
    () async {
      final directory = await Directory.systemTemp.createTemp('zenify_artwork');
      addTearDown(() => directory.delete(recursive: true));
      final local = File('${directory.path}/portrait.png');
      await local.writeAsBytes(await _imageBytes(720, 1280));
      final network = Uri.https('example.com', '/landscape.png');
      final landscape = Completer<List<int>>();
      final cache = MediaArtworkCache(
        cacheDirectory: () async => directory,
        read: (uri) => uri == network ? landscape.future : local.readAsBytes(),
        cropToSquare: false,
      );
      final player = BaseAudioHandler();
      final handler = NotificationAudioHandler(
        player,
        resolveArtwork: cache.resolve,
      );
      final items = StreamIterator(handler.mediaItem);
      addTearDown(items.cancel);

      player.mediaItem.add(
        MediaItem(id: 'network', title: 'Online', artUri: network),
      );
      expect(await items.moveNext(), isTrue);
      expect(items.current?.title, 'Online');
      expect(items.current?.artUri, isNull);
      landscape.complete(await _imageBytes(1280, 720));
      expect(await items.moveNext(), isTrue);
      expect(await _dimensions(items.current!.artUri!), (512, 288));
      expect(player.mediaItem.value?.artUri, network);

      player.mediaItem.add(
        MediaItem(id: 'local', title: 'Offline', artUri: local.uri),
      );
      expect(await items.moveNext(), isTrue);
      expect(items.current?.title, 'Offline');
      expect(items.current?.artUri, isNull);
      expect(await items.moveNext(), isTrue);
      expect(await _dimensions(items.current!.artUri!), (288, 512));
      expect(player.mediaItem.value?.artUri, local.uri);
    },
  );

  test('late artwork cannot replace the cover of a newer track', () async {
    final oldSource = Uri.https('example.com', '/old.png');
    final newSource = Uri.https('example.com', '/new.png');
    final oldCover = Completer<Uri?>();
    final newCover = Uri.file('/tmp/new.png');
    final player = BaseAudioHandler();
    final handler = NotificationAudioHandler(
      player,
      resolveArtwork: (uri) async =>
          uri == oldSource ? oldCover.future : newCover,
    );
    final received = <MediaItem?>[];
    final subscription = handler.mediaItem.listen(received.add);
    addTearDown(subscription.cancel);
    final oldItem = handler.mediaItem.firstWhere((item) => item?.id == 'old');
    player.mediaItem.add(MediaItem(id: 'old', title: 'Old', artUri: oldSource));
    expect((await oldItem)?.artUri, isNull);

    final newItem = handler.mediaItem.firstWhere(
      (item) => item?.artUri == newCover,
    );
    player.mediaItem.add(MediaItem(id: 'new', title: 'New', artUri: newSource));
    expect((await newItem)?.id, 'new');
    final before = received.length;
    oldCover.complete(Uri.file('/tmp/old.png'));
    final updated = handler.mediaItem.firstWhere(
      (item) => item?.duration != null,
    );
    player.mediaItem.add(
      player.mediaItem.value!.copyWith(duration: const Duration(seconds: 90)),
    );
    expect((await updated)?.artUri, newCover);
    expect(received.skip(before).map((item) => item?.artUri), [newCover]);
  });

  test(
    'a new local cover at the same path invalidates the thumbnail',
    () async {
      final directory = await Directory.systemTemp.createTemp('zenify_artwork');
      addTearDown(() => directory.delete(recursive: true));
      final source = File('${directory.path}/cover.png');
      await source.writeAsBytes(await _imageBytes(720, 1280));

      final firstCache = MediaArtworkCache(
        cacheDirectory: () async => directory,
        cropToSquare: false,
      );
      final first = (await firstCache.resolve(source.uri))!;
      expect(await _dimensions(first), (288, 512));

      await source.writeAsBytes(await _imageBytes(200, 100));
      final nextCache = MediaArtworkCache(
        cacheDirectory: () async => directory,
        cropToSquare: false,
      );
      final second = (await nextCache.resolve(source.uri))!;
      expect(second, isNot(first));
      expect(await _dimensions(second), (200, 100));
    },
  );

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
    'failed artwork skips redundant null publish and retries on next metadata update',
    () async {
      final source = Uri.https('example.com', '/flaky.png');
      final resolved = Uri.file('/tmp/flaky.png');
      var attempts = 0;
      final player = BaseAudioHandler();
      final handler = NotificationAudioHandler(
        player,
        resolveArtwork: (uri) async {
          attempts++;
          return attempts == 1 ? null : resolved;
        },
      );
      final received = <MediaItem?>[];
      final subscription = handler.mediaItem.listen(received.add);
      addTearDown(subscription.cancel);

      player.mediaItem.add(
        MediaItem(id: 'flaky', title: 'Flaky', artUri: source),
      );
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(attempts, 1);
      expect(
        received
            .where((item) => item?.id == 'flaky')
            .map((item) => item?.artUri),
        [null],
      );

      final retried = handler.mediaItem.firstWhere(
        (item) => item?.artUri == resolved,
      );
      player.mediaItem.add(
        player.mediaItem.value!.copyWith(duration: const Duration(seconds: 60)),
      );
      expect((await retried)?.artUri, resolved);
      expect(attempts, 2);
    },
  );

  test('MediaArtworkCache reports errors via onError while returning null', () async {
    final directory = await Directory.systemTemp.createTemp('zenify_artwork');
    addTearDown(() => directory.delete(recursive: true));
    Object? reportedError;
    final cache = MediaArtworkCache(
      cacheDirectory: () async => directory,
      read: (_) async => throw const HttpException('500'),
      cropToSquare: false,
      onError: (error, _) => reportedError = error,
    );

    final result = await cache.resolve(Uri.https('example.com', '/broken.png'));
    expect(result, isNull);
    expect(reportedError, isA<HttpException>());
  });
}
