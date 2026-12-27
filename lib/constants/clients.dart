import 'package:youtube_explode_dart/youtube_explode_dart.dart';

/// Clients tried in order - the next one is used only if the previous fails.
const fallbackClients = [
  YoutubeApiClient.visionOs,
  YoutubeApiClient.iosProducer,
];

typedef StreamManifestWithHeaders = ({
  StreamManifest manifest,
  Map<String, String> headers,
});

Future<StreamManifestWithHeaders> getManifestWithFallback(
  YoutubeExplode yt,
  String songId, {
  required Duration timeout,
}) async {
  Object? lastError;
  StackTrace? lastStack;

  for (final client in fallbackClients) {
    try {
      final manifest = await yt.videos.streams
          .getManifest(songId, ytClients: [client])
          .timeout(timeout);
      if (manifest.audioOnly.isEmpty) {
        throw VideoUnavailableException('No audio streams for "$songId"');
      }
      final userAgent = client.payload['context']?['client']?['userAgent'];
      return (
        manifest: manifest,
        headers: {
          if (userAgent is String) 'user-agent': userAgent,
          for (final entry in client.headers.entries)
            entry.key: '${entry.value}',
        },
      );
    } catch (e, s) {
      lastError = e;
      lastStack = s;
    }
  }

  Error.throwWithStackTrace(lastError!, lastStack!);
}

/// Whether YouTube refused this device rather than the video: a video closed
/// to the country, or the check that asks to prove it is no bot. Another
/// address may get through; the song is not gone. The age gate also asks to
/// sign in, but it is closed to everyone, so it is not a block.
bool isDeviceBlock(VideoUnplayableException error) {
  final text = error.message.toLowerCase();
  return text.contains('country') || text.contains('not a bot');
}
