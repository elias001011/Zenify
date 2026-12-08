import 'package:audio_service_platform_interface/audio_service_platform_interface.dart';
import 'package:audio_service_platform_interface/method_channel_audio_service.dart';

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
