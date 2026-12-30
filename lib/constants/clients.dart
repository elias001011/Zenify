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
      return (manifest: manifest, headers: _headersFor(client));
    } catch (e, s) {
      lastError = e;
      lastStack = s;
    }
  }

  Error.throwWithStackTrace(lastError!, lastStack!);
}

/// The headers a stream URL minted by [client] must be fetched with.
Map<String, String> _headersFor(YoutubeApiClient client) {
  final userAgent = client.payload['context']?['client']?['userAgent'];
  return {
    if (userAgent is String) 'user-agent': userAgent,
    for (final entry in client.headers.entries) entry.key: '${entry.value}',
  };
}

/// A manifest asked from the Android client, the one client that still
/// serves progressive muxed streams (itag 18, H.264/AAC in an MP4 a TV
/// recognizes). The playback clients above only serve adaptive streams:
/// their audio-only MP4 is fragmented (`ftyp dash`) with no video track,
/// which a DLNA receiver told `video/mp4` refuses as an unrecognized
/// file. Casting to a TV is the only caller; playback never uses this.
Future<StreamManifestWithHeaders> getMuxedManifest(
  YoutubeExplode yt,
  String songId, {
  required Duration timeout,
}) async {
  const client = YoutubeApiClient.android;
  final manifest = await yt.videos.streams
      .getManifest(songId, ytClients: [client])
      .timeout(timeout);
  return (manifest: manifest, headers: _headersFor(client));
}

/// Whether YouTube refused this device rather than the video: a video closed
/// to the country, or the check that asks to prove it is no bot. Another
/// address may get through; the song is not gone. The age gate also asks to
/// sign in, but it is closed to everyone, so it is not a block.
bool isDeviceBlock(VideoUnplayableException error) {
  final text = error.message.toLowerCase();
  return text.contains('country') || text.contains('not a bot');
}
