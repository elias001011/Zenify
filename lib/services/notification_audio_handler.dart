import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:audio_service_platform_interface/audio_service_platform_interface.dart';
import 'package:audio_service_platform_interface/method_channel_audio_service.dart';
import 'package:musify/main.dart' show logger;
import 'package:musify/services/media_artwork.dart';
import 'package:musify/services/settings_manager.dart' show offlineMode;
import 'package:rxdart/rxdart.dart';

/// The Android plugin handles each metadata update on its own executor.
/// Acknowledge one update before sending the next so an earlier update cannot
/// overwrite newer metadata or artwork.
class AndroidNotificationAudioPlatform extends MethodChannelAudioService {
  Future<void> _pendingMetadata = Future.value();

  @override
  Future<void> setMediaItem(SetMediaItemRequest request) {
    final update = _pendingMetadata.then((_) => super.setMediaItem(request));
    _pendingMetadata = update.then<void>((_) {}, onError: (Object _) {});
    return update;
  }
}

/// Gives Android's media session bounded thumbnails while the app's handler
/// keeps the original artwork. Transport commands still go to the app handler.
class NotificationAudioHandler extends CompositeAudioHandler {
  NotificationAudioHandler(super.inner, {MediaArtworkResolver? resolveArtwork})
    : _resolveArtwork =
          resolveArtwork ??
          MediaArtworkCache(
            cropToSquare: false,
            allowNetwork: () => !offlineMode.value,
            read: _readArtwork,
            onError: _logArtworkError,
          ).resolve;

  final MediaArtworkResolver _resolveArtwork;

  static void _logArtworkError(Object error, StackTrace stackTrace) {
    logger.log(
      'Preparing notification artwork failed',
      error: error,
      stackTrace: stackTrace,
    );
  }

  static Future<List<int>> _readArtwork(Uri source) async {
    final file = source.scheme == 'file'
        ? File.fromUri(source)
        : await AudioService.cacheManager.getSingleFile(source.toString());
    return file.readAsBytes();
  }

  @override
  late final ValueStream<MediaItem?> mediaItem = _notificationItems()
      .shareValue();

  Stream<MediaItem?> _notificationItems() => Stream.multi((output) {
    MediaItem? current;
    late final MediaArtworkState artwork;
    void publish() => output.add(current?.copyWith(artUri: artwork.uri));

    artwork = MediaArtworkState(
      resolve: _resolveArtwork,
      onChanged: publish,
      onError: _logArtworkError,
    );
    final items = super.mediaItem.listen(
      (item) {
        current = item;
        artwork.update(item?.artUri);
        publish();
      },
      onError: output.addError,
      onDone: () {
        artwork.dispose();
        output.close();
      },
    );
    output.onCancel = () {
      artwork.dispose();
      return items.cancel();
    };
  });
}
