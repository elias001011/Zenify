import 'dart:convert';
import 'dart:io';

import 'package:html/parser.dart' show parseFragment;
import 'package:http/http.dart' as http;
import 'package:musify/services/artist_service.dart' show ytMusicClient;
import 'package:musify/services/proxy_manager.dart' show ytClient;
import 'package:musify/utilities/formatter.dart' show returnSongLayout;
import 'package:musify/utilities/playlist_csv_import.dart';
import 'package:rxdart/rxdart.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart' show Video;
import 'package:youtube_music_explode_dart/youtube_music_explode_dart.dart'
    show MusicReleasePage;

/// Streaming platforms supported by [importPlaylistFromUrl].
enum PlaylistImportPlatform { youtube, spotify, deezer, appleMusic, soundCloud }

/// Reasons a playlist URL could not be imported.
enum PlaylistUrlImportErrorCode {
  invalidUrl,
  unsupportedPlatform,
  privateOrUnavailable,
  emptyPlaylist,
  networkFailed,
}

class PlaylistUrlImportException implements Exception {
  const PlaylistUrlImportException(this.code, [this.details]);

  final PlaylistUrlImportErrorCode code;
  final String? details;

  @override
  String toString() =>
      'PlaylistUrlImportException($code${details == null ? '' : ': $details'})';
}

/// Public playlist metadata and track list extracted from a share URL.
class ImportedUrlPlaylist {
  const ImportedUrlPlaylist({
    required this.title,
    required this.rows,
    this.artwork,
    this.truncated = false,
    this.songsById = const {},
  });

  final String title;
  final List<PlaylistCsvRow> rows;
  final String? artwork;

  /// Whether some source tracks may be missing from [rows].
  final bool truncated;

  /// Playable metadata already returned by the source, indexed by YouTube ID.
  final Map<String, Map<String, dynamic>> songsById;
}

const _requestTimeout = Duration(seconds: 15);
const _maxTracks = 500;
const _spotifyEmbedTrackCap = 100;
final _spotifyPath = RegExp(
  r'^/(?:intl-[a-z-]+/)?(?:embed/)?(playlist|album)/([A-Za-z0-9]+)/?$',
);
final _deezerPath = RegExp(r'/(playlist|album)/(\d+)(?:/|$)');
final _youtubeMusicAlbumPath = RegExp(r'^/browse/(MPREb_[A-Za-z0-9_-]+)/?$');
const _browserHeaders = <String, String>{
  'User-Agent':
      'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36',
  'Accept-Language': 'en-US,en;q=0.9',
};

/// Identifies which supported platform [uri] belongs to, or null if unknown.
PlaylistImportPlatform? detectImportPlatform(Uri uri) {
  final host = uri.host.toLowerCase();
  if (host == 'youtu.be' ||
      host == 'youtube.com' ||
      host.endsWith('.youtube.com')) {
    return PlaylistImportPlatform.youtube;
  }
  if (host == 'spotify.com' ||
      host.endsWith('.spotify.com') ||
      _isSpotifyShortHost(host)) {
    return PlaylistImportPlatform.spotify;
  }
  if (host == 'deezer.com' ||
      host.endsWith('.deezer.com') ||
      host == 'dzr.page.link') {
    return PlaylistImportPlatform.deezer;
  }
  if (host == 'music.apple.com') {
    return PlaylistImportPlatform.appleMusic;
  }
  if (host == 'soundcloud.com' || host.endsWith('.soundcloud.com')) {
    return PlaylistImportPlatform.soundCloud;
  }
  return null;
}

bool _isSpotifyShortHost(String host) =>
    host == 'spotify.link' || host == 'spoti.fi' || host == 'spotify.app.link';

/// Fetches a public playlist or album from [rawUrl] across supported platforms
/// (YouTube / YouTube Music, Spotify, Deezer, Apple Music, SoundCloud) and
/// returns its tracks as [PlaylistCsvRow]s ready for matching.
Future<ImportedUrlPlaylist> importPlaylistFromUrl(
  String rawUrl, {
  http.Client? client,
  Future<ImportedUrlPlaylist> Function(String listId)? fetchYoutube,
  Future<MusicReleasePage> Function(String albumId)? fetchYoutubeAlbum,
  Future<void>? abortTrigger,
}) async {
  final trimmed = rawUrl.trim();
  final uri = Uri.tryParse(trimmed);
  if (uri == null || !_isProviderUrl(uri)) {
    throw const PlaylistUrlImportException(
      PlaylistUrlImportErrorCode.invalidUrl,
    );
  }

  final platform = detectImportPlatform(uri);
  if (platform == null) {
    throw const PlaylistUrlImportException(
      PlaylistUrlImportErrorCode.unsupportedPlatform,
    );
  }

  final ownClient = client == null;
  final httpClient = client ?? http.Client();
  try {
    final secureUri = uri.replace(scheme: 'https');
    return await switch (platform) {
      PlaylistImportPlatform.youtube => _importYoutube(
        secureUri,
        fetchYoutube: fetchYoutube,
        fetchYoutubeAlbum: fetchYoutubeAlbum,
        abortTrigger: abortTrigger,
      ),
      PlaylistImportPlatform.spotify => _importSpotify(secureUri, httpClient),
      PlaylistImportPlatform.deezer => _importDeezer(secureUri, httpClient),
      PlaylistImportPlatform.appleMusic => _importAppleMusic(
        secureUri,
        httpClient,
      ),
      PlaylistImportPlatform.soundCloud => _importSoundCloud(
        secureUri,
        httpClient,
      ),
    };
  } on PlaylistUrlImportException {
    rethrow;
  } on SocketException catch (e) {
    throw PlaylistUrlImportException(
      PlaylistUrlImportErrorCode.networkFailed,
      e.message,
    );
  } catch (e) {
    throw PlaylistUrlImportException(
      PlaylistUrlImportErrorCode.networkFailed,
      e.toString(),
    );
  } finally {
    if (ownClient) httpClient.close();
  }
}

Future<ImportedUrlPlaylist> _importYoutube(
  Uri uri, {
  Future<ImportedUrlPlaylist> Function(String listId)? fetchYoutube,
  Future<MusicReleasePage> Function(String albumId)? fetchYoutubeAlbum,
  Future<void>? abortTrigger,
}) async {
  final listId = uri.queryParameters['list']?.trim() ?? '';
  if (listId.isEmpty) {
    final albumId = uri.host == 'music.youtube.com'
        ? _youtubeMusicAlbumPath.firstMatch(uri.path)?.group(1)
        : null;
    if (albumId == null) {
      throw const PlaylistUrlImportException(
        PlaylistUrlImportErrorCode.invalidUrl,
      );
    }
    final album = await _awaitYoutubeResponse(
      (fetchYoutubeAlbum ?? ytMusicClient.music.getAlbum)(albumId),
      abortTrigger,
    );
    return _youtubeTracks(
      title: album.title,
      artwork: album.thumbnailUrl,
      videos: album.tracks,
    );
  }
  if (fetchYoutube != null) return fetchYoutube(listId);

  final playlist = await _awaitYoutubeResponse(
    ytClient.playlists.get(listId),
    abortTrigger,
  );
  var timedOut = false;
  var aborted = false;
  final stop = Rx.merge([
    TimerStream(true, _requestTimeout),
    if (abortTrigger != null)
      Stream.fromFuture(
        abortTrigger.then((_) {
          aborted = true;
          return false;
        }),
      ),
  ]).doOnData((expired) => timedOut = expired);
  // Collect as they arrive: a continuation failing halfway must not
  // lose the tracks that already came in. The partial list goes back
  // marked truncated, and the caller asks before using it.
  final videos = <Video>[];
  Object? streamError;
  try {
    await for (final video
        in ytClient.playlists
            .getVideos(listId)
            .takeUntil(stop)
            .take(_maxTracks + 1)) {
      videos.add(video);
    }
  } catch (e) {
    streamError = e;
  }
  if (aborted) throw http.RequestAbortedException();
  if (streamError != null && videos.isEmpty) throw streamError;
  return _youtubeTracks(
    title: playlist.title,
    artwork: playlist.thumbnails.highResUrl,
    videos: videos,
    timedOut: timedOut,
    partial: streamError != null,
    expectedTracks: playlist.videoCount,
  );
}

Future<T> _awaitYoutubeResponse<T>(
  Future<T> response,
  Future<void>? abortTrigger,
) =>
    (abortTrigger == null
            ? response
            : Future.any([
                response,
                abortTrigger.then<Never>(
                  (_) => throw http.RequestAbortedException(),
                ),
              ]))
        .timeout(_requestTimeout);

ImportedUrlPlaylist _youtubeTracks({
  required String title,
  required String? artwork,
  required List<Video> videos,
  bool timedOut = false,
  bool partial = false,
  int? expectedTracks,
}) {
  final songsById = <String, Map<String, dynamic>>{};
  final rows = <PlaylistCsvRow>[];
  for (final (index, video) in videos.take(_maxTracks).indexed) {
    final song = songsById.putIfAbsent(
      video.id.value,
      () => returnSongLayout(index, video),
    );
    rows.add((
      index: index,
      title: song['title'] as String,
      artist: song['artist'] as String,
      ytid: video.id.value,
    ));
  }
  if (rows.isEmpty) {
    throw PlaylistUrlImportException(
      timedOut || partial
          ? PlaylistUrlImportErrorCode.networkFailed
          : PlaylistUrlImportErrorCode.emptyPlaylist,
    );
  }
  return ImportedUrlPlaylist(
    title: title.trim(),
    artwork: artwork,
    rows: rows,
    truncated:
        timedOut ||
        partial ||
        videos.length > _maxTracks ||
        (expectedTracks ?? 0) > rows.length,
    songsById: songsById,
  );
}

bool _isProviderUrl(Uri uri) =>
    (uri.scheme == 'http' || uri.scheme == 'https') &&
    uri.host.isNotEmpty &&
    uri.userInfo.isEmpty &&
    (!uri.hasPort || uri.port == 443);

Future<({Uri url, http.Response? response})> _get(
  Uri uri,
  http.Client client,
  PlaylistImportPlatform platform, {
  bool Function(Uri)? resolved,
}) async {
  var current = uri;
  for (var hop = 0; hop < 8; hop++) {
    if (current.queryParameters['dest'] case final destination?
        when platform == PlaylistImportPlatform.deezer &&
            current.host == 'link.deezer.com') {
      final target = Uri.tryParse(destination);
      if (target != null &&
          (target.host == 'www.deezer.com' || target.host == 'deezer.com') &&
          _deezerPath.hasMatch(target.path)) {
        current = target;
      }
    }
    if (!_isProviderUrl(current) || detectImportPlatform(current) != platform) {
      throw const PlaylistUrlImportException(
        PlaylistUrlImportErrorCode.invalidUrl,
        'The destination is outside the playlist provider',
      );
    }
    current = current.replace(scheme: 'https');
    if (resolved?.call(current) == true) {
      return (url: current, response: null);
    }
    final request = http.Request('GET', current)
      ..followRedirects = false
      ..headers.addAll(_browserHeaders);
    final response = await client
        .send(request)
        .then(http.Response.fromStream)
        .timeout(_requestTimeout);
    final location = response.headers['location']?.trim();
    if (response.statusCode >= 300 &&
        response.statusCode < 400 &&
        location != null &&
        location.isNotEmpty) {
      current = current.resolve(location);
      continue;
    }
    return (url: current, response: response);
  }
  throw const PlaylistUrlImportException(
    PlaylistUrlImportErrorCode.networkFailed,
    'Too many playlist redirects',
  );
}

Future<http.Response> _response(
  Uri uri,
  http.Client client,
  PlaylistImportPlatform platform,
) async => (await _get(uri, client, platform)).response!;

Future<Uri> _resolveShortLink(
  Uri uri,
  http.Client client,
  PlaylistImportPlatform platform,
  bool Function(Uri) resolved,
) async {
  final destination = await _get(uri, client, platform, resolved: resolved);
  if (destination.response case final response?)
    _checkPlaylistResponse(response);
  return destination.url;
}

Future<ImportedUrlPlaylist> _importSpotify(Uri uri, http.Client client) async {
  const platform = PlaylistImportPlatform.spotify;
  var target = uri;
  if (_isSpotifyShortHost(target.host)) {
    target = await _resolveShortLink(
      target,
      client,
      platform,
      (url) =>
          url.host == 'open.spotify.com' && _spotifyPath.hasMatch(url.path),
    );
  }
  final match = _spotifyPath.firstMatch(target.path);
  if (match == null) {
    throw const PlaylistUrlImportException(
      PlaylistUrlImportErrorCode.invalidUrl,
    );
  }
  final kind = match.group(1)!;
  final id = match.group(2)!;
  final embedUri = Uri.https('open.spotify.com', '/embed/$kind/$id');
  final response = await _response(embedUri, client, platform);
  _checkPlaylistResponse(response);

  final scriptMatch = RegExp(
    '<script[^>]*id="__NEXT_DATA__"[^>]*>(.*?)</script>',
    dotAll: true,
  ).firstMatch(_utf8Body(response));
  if (scriptMatch == null) {
    throw const PlaylistUrlImportException(
      PlaylistUrlImportErrorCode.privateOrUnavailable,
    );
  }
  final decoded = jsonDecode(scriptMatch.group(1)!);
  final entity = _nested<Map>(decoded, const [
    'props',
    'pageProps',
    'state',
    'data',
    'entity',
  ]);
  if (entity == null) {
    throw const PlaylistUrlImportException(
      PlaylistUrlImportErrorCode.privateOrUnavailable,
    );
  }

  final title = _cleanString(entity['name'] ?? entity['title']) ?? '';
  final artwork = _spotifyCover(entity);

  final rawTracks = entity['trackList'];
  if (rawTracks is! List || rawTracks.isEmpty) {
    throw const PlaylistUrlImportException(
      PlaylistUrlImportErrorCode.emptyPlaylist,
    );
  }

  final rows = <PlaylistCsvRow>[];
  for (final item in rawTracks.whereType<Map>()) {
    if (item['uri']?.toString().startsWith('spotify:episode:') == true) {
      continue;
    }
    final trackTitle = _cleanString(item['title']);
    if (trackTitle == null) continue;
    final artist = _cleanString(item['subtitle']) ?? '';
    rows.add((
      index: rows.length,
      title: trackTitle,
      artist: artist,
      ytid: null,
    ));
    if (rows.length > _maxTracks) break;
  }
  if (rows.isEmpty) {
    throw const PlaylistUrlImportException(
      PlaylistUrlImportErrorCode.emptyPlaylist,
    );
  }
  return ImportedUrlPlaylist(
    title: title,
    artwork: artwork,
    rows: rows.take(_maxTracks).toList(),
    // The embed caps many larger playlists at 100 and supplies no total.
    truncated:
        rows.length > _maxTracks ||
        rawTracks.length == _spotifyEmbedTrackCap ||
        rows.length < rawTracks.length,
  );
}

String? _spotifyCover(Map entity) {
  String? best;
  var bestWidth = -1;
  final sources = [
    ...?_nested<List>(entity, const ['coverArt', 'sources']),
    ...?_nested<List>(entity, const ['visualIdentity', 'image']),
  ];
  for (final source in sources.whereType<Map>()) {
    final url = _cleanString(source['url']);
    final width = int.tryParse('${source['width'] ?? source['maxWidth']}') ?? 0;
    if (url != null && width > bestWidth) {
      best = url;
      bestWidth = width;
    }
  }
  return best;
}

Future<ImportedUrlPlaylist> _importDeezer(Uri uri, http.Client client) async {
  const platform = PlaylistImportPlatform.deezer;
  var target = uri;
  if (target.host.toLowerCase() == 'dzr.page.link' ||
      target.host.toLowerCase() == 'link.deezer.com') {
    target = await _resolveShortLink(
      target,
      client,
      platform,
      (url) =>
          (url.host == 'www.deezer.com' || url.host == 'deezer.com') &&
          _deezerPath.hasMatch(url.path),
    );
  }
  final match = _deezerPath.firstMatch(target.path);
  if (match == null) {
    throw const PlaylistUrlImportException(
      PlaylistUrlImportErrorCode.invalidUrl,
    );
  }
  final kind = match.group(1)!;
  final id = match.group(2)!;
  final apiUri = Uri.https('api.deezer.com', '/$kind/$id');
  final response = await _response(apiUri, client, platform);
  _checkPlaylistResponse(response);
  final decoded = jsonDecode(_utf8Body(response));
  if (decoded is! Map || decoded['error'] != null) {
    throw const PlaylistUrlImportException(
      PlaylistUrlImportErrorCode.privateOrUnavailable,
    );
  }

  final title = _cleanString(decoded['title']) ?? '';
  final artwork = _cleanString(
    decoded['picture_big'] ??
        decoded['picture_medium'] ??
        decoded['cover_big'] ??
        decoded['cover_medium'],
  );

  final rows = <PlaylistCsvRow>[];
  void collect(Object? tracksNode) {
    if (tracksNode is! List) return;
    for (final item in tracksNode.whereType<Map>()) {
      if (rows.length > _maxTracks) return;
      final trackTitle = _cleanString(item['title']);
      if (trackTitle == null) continue;
      final artistMap = item['artist'];
      final artist = artistMap is Map
          ? (_cleanString(artistMap['name']) ?? '')
          : '';
      rows.add((
        index: rows.length,
        title: trackTitle,
        artist: artist,
        ytid: null,
      ));
    }
  }

  var truncated = false;
  final tracksBlock = decoded['tracks'];
  if (tracksBlock is Map) {
    collect(tracksBlock['data']);
    var nextUrl = _cleanString(tracksBlock['next']);
    var pages = 0;
    while (nextUrl != null && rows.length < _maxTracks && pages < 5) {
      pages++;
      final nextUri = apiUri.resolveUri(Uri.parse(nextUrl));
      if (nextUri.host != 'api.deezer.com') {
        throw const PlaylistUrlImportException(
          PlaylistUrlImportErrorCode.networkFailed,
          'Invalid Deezer pagination URL',
        );
      }
      final pageResponse = await _response(nextUri, client, platform);
      if (pageResponse.statusCode != 200) {
        throw PlaylistUrlImportException(
          PlaylistUrlImportErrorCode.networkFailed,
          'HTTP ${pageResponse.statusCode}',
        );
      }
      final pageData = jsonDecode(_utf8Body(pageResponse));
      if (pageData is! Map ||
          pageData['data'] is! List ||
          pageData['error'] != null) {
        throw const PlaylistUrlImportException(
          PlaylistUrlImportErrorCode.networkFailed,
          'Incomplete Deezer page response',
        );
      }
      collect(pageData['data']);
      nextUrl = _cleanString(pageData['next']);
    }
    if (nextUrl != null) truncated = true;
  }

  if (rows.isEmpty) {
    throw const PlaylistUrlImportException(
      PlaylistUrlImportErrorCode.emptyPlaylist,
    );
  }
  final expectedTracks = int.tryParse('${decoded['nb_tracks']}');
  return ImportedUrlPlaylist(
    title: title,
    artwork: artwork,
    rows: rows.take(_maxTracks).toList(),
    truncated:
        truncated ||
        rows.length > _maxTracks ||
        (expectedTracks != null && rows.length < expectedTracks),
  );
}

Future<ImportedUrlPlaylist> _importAppleMusic(
  Uri uri,
  http.Client client,
) async {
  const platform = PlaylistImportPlatform.appleMusic;
  final kind = RegExp(
    '^/(?:[a-z]{2}/)?(playlist|album)/',
    caseSensitive: false,
  ).firstMatch(uri.path)?.group(1)?.toLowerCase();
  if (kind == null || uri.queryParameters.containsKey('i')) {
    throw const PlaylistUrlImportException(
      PlaylistUrlImportErrorCode.invalidUrl,
    );
  }
  final response = await _response(uri, client, platform);
  _checkPlaylistResponse(response);

  final html = _utf8Body(response);
  final expectedType = kind == 'album' ? 'MusicAlbum' : 'MusicPlaylist';
  late final artistsById = _appleTrackArtists(html);

  final ldMatches = RegExp(
    r"""<script[^>]*type=["']application/ld\+json["'][^>]*>(.*?)</script>""",
    dotAll: true,
    caseSensitive: false,
  ).allMatches(html);
  for (final m in ldMatches) {
    final Object? parsed;
    try {
      parsed = jsonDecode(m.group(1)!);
    } on FormatException {
      continue;
    }
    final candidates = parsed is List ? parsed : [parsed];
    for (final node in candidates.whereType<Map>()) {
      if (node['@type'] != expectedType) continue;
      final tracks = node['track'] ?? node['tracks'];
      if (tracks is! List) continue;
      final albumArtist = _extractLdArtist(node['byArtist']);
      final rows = <PlaylistCsvRow>[];
      for (final track in tracks.whereType<Map>()) {
        if (rows.length == _maxTracks) break;
        final trackTitle = _cleanString(track['name']);
        if (trackTitle == null) continue;
        final trackUrl = Uri.tryParse(track['url']?.toString() ?? '');
        final trackId =
            trackUrl?.queryParameters['i'] ?? trackUrl?.pathSegments.lastOrNull;
        rows.add((
          index: rows.length,
          title: trackTitle,
          artist:
              _extractLdArtist(track['byArtist']) ??
              artistsById[trackId] ??
              albumArtist ??
              '',
          ytid: null,
        ));
      }
      if (rows.isEmpty) continue;
      final expectedTracks = int.tryParse('${node['numTracks']}');
      return ImportedUrlPlaylist(
        title: _cleanString(node['name']) ?? '',
        artwork: _cleanString(node['image']) ?? _appleShareCover(html),
        rows: rows,
        truncated:
            rows.length < tracks.length ||
            (expectedTracks != null && expectedTracks > rows.length),
      );
    }
  }
  throw const PlaylistUrlImportException(
    PlaylistUrlImportErrorCode.emptyPlaylist,
  );
}

/// Apple omits most track credits from the playlist's JSON-LD. The page's
/// track rows hold the credit and share the catalog identifier.
Map<String, String> _appleTrackArtists(String html) {
  final json = RegExp(
    """<script[^>]*id=["']serialized-server-data["'][^>]*>(.*?)</script>""",
    dotAll: true,
    caseSensitive: false,
  ).firstMatch(html)?.group(1);
  if (json == null) return const {};
  final Object? parsed;
  try {
    parsed = jsonDecode(json);
  } on FormatException {
    return const {};
  }
  final pages = _nested<List>(parsed, const ['data']) ?? const [];
  final artists = <String, String>{};
  for (final page in pages) {
    final sections = _nested<List>(page, const ['data', 'sections']) ?? const [];
    for (final section in sections.whereType<Map>()) {
      final items = section['items'];
      if (items is! List) continue;
      for (final item in items.whereType<Map>()) {
        final descriptor = item['contentDescriptor'];
        if (descriptor is! Map || descriptor['kind'] != 'song') continue;
        final identifier = _nested<Map>(descriptor, const ['identifiers']);
        final id = _cleanString(identifier?['storeAdamID']);
        final artist = _cleanString(item['artistName']);
        if (id != null && artist != null) {
          artists.putIfAbsent(id, () => artist);
        }
      }
    }
  }
  return artists;
}

String? _appleShareCover(String html) {
  final tag = RegExp(
    r"""<meta\b[^>]*\bproperty=["']og:image["'][^>]*>""",
    caseSensitive: false,
  ).firstMatch(html)?.group(0);
  if (tag == null) return null;
  return _cleanString(
    parseFragment(tag).querySelector('meta')?.attributes['content'],
  );
}

Future<ImportedUrlPlaylist> _importSoundCloud(
  Uri uri,
  http.Client client,
) async {
  const platform = PlaylistImportPlatform.soundCloud;
  final response = await _response(uri, client, platform);
  _checkPlaylistResponse(response);

  final html = _utf8Body(response);
  final hydrationMatch =
      RegExp(
        r'window\.__sc_hydration\s*=\s*(\[.*?\])\s*;\s*</script>',
        dotAll: true,
        caseSensitive: false,
      ).firstMatch(html) ??
      RegExp(
        r'window\.__sc_hydration\s*=\s*(\[.*?\]);',
        dotAll: true,
      ).firstMatch(html);
  if (hydrationMatch == null) {
    throw const PlaylistUrlImportException(
      PlaylistUrlImportErrorCode.privateOrUnavailable,
    );
  }
  final hydration = jsonDecode(hydrationMatch.group(1)!);
  if (hydration is! List) {
    throw const PlaylistUrlImportException(
      PlaylistUrlImportErrorCode.privateOrUnavailable,
    );
  }

  Map? playlistData;
  for (final entry in hydration.whereType<Map>()) {
    if (entry['hydratable'] == 'playlist' && entry['data'] is Map) {
      playlistData = entry['data'] as Map;
      break;
    }
  }
  if (playlistData == null) {
    throw const PlaylistUrlImportException(
      PlaylistUrlImportErrorCode.invalidUrl,
    );
  }

  final title = _cleanString(playlistData['title']) ?? '';
  final artwork = _cleanString(playlistData['artwork_url']);
  final rawTracks = playlistData['tracks'];
  final rows = <PlaylistCsvRow>[];
  Object? hydrationFailure;
  if (rawTracks is List) {
    final stubIds = {
      for (final item in rawTracks.whereType<Map>())
        if (item['title'] == null && item['id'] != null) item['id'].toString(),
    };
    final hydratedById = <String, Map>{};
    if (stubIds.isNotEmpty) {
      try {
        await _hydrateSoundCloudTracks(html, client, stubIds, hydratedById);
      } catch (error) {
        // Keep the tracks already returned by the page or fetched in earlier
        // batches. The confirmation dialog tells the user about the rest.
        hydrationFailure = error;
      }
    }

    for (final raw in rawTracks.whereType<Map>()) {
      if (rows.length >= _maxTracks) break;
      final item = raw['title'] != null
          ? raw
          : hydratedById[raw['id']?.toString()] ?? raw;
      final trackTitle = _cleanString(item['title']);
      if (trackTitle == null) continue;
      final pub = item['publisher_metadata'];
      final user = item['user'];
      final artist =
          (pub is Map ? _cleanString(pub['artist']) : null) ??
          (user is Map ? _cleanString(user['username']) : null) ??
          '';
      rows.add((
        index: rows.length,
        title: trackTitle,
        artist: artist,
        ytid: null,
      ));
    }
  }

  if (rows.isEmpty) {
    if (hydrationFailure != null) throw hydrationFailure;
    throw const PlaylistUrlImportException(
      PlaylistUrlImportErrorCode.emptyPlaylist,
    );
  }
  final expectedTracks = int.tryParse('${playlistData['track_count']}');
  return ImportedUrlPlaylist(
    title: title,
    artwork: artwork,
    rows: rows,
    truncated:
        (rawTracks is List && rows.length < rawTracks.length) ||
        (expectedTracks != null && rows.length < expectedTracks),
  );
}

Future<void> _hydrateSoundCloudTracks(
  String html,
  http.Client client,
  Set<String> stubIds,
  Map<String, Map> hydratedById,
) async {
  final clientId = await _extractSoundCloudClientId(html, client);
  if (clientId == null) {
    throw const PlaylistUrlImportException(
      PlaylistUrlImportErrorCode.networkFailed,
      'Could not resolve remaining SoundCloud tracks',
    );
  }
  final idsToFetch = stubIds.take(_maxTracks).toList();
  for (var i = 0; i < idsToFetch.length; i += 50) {
    final batch = idsToFetch.skip(i).take(50).join(',');
    final uri = Uri.https('api-v2.soundcloud.com', '/tracks', {
      'ids': batch,
      'client_id': clientId,
    });
    final response = await _response(
      uri,
      client,
      PlaylistImportPlatform.soundCloud,
    );
    if (response.statusCode != 200) {
      throw PlaylistUrlImportException(
        PlaylistUrlImportErrorCode.networkFailed,
        'SoundCloud tracks HTTP ${response.statusCode}',
      );
    }
    final decoded = jsonDecode(_utf8Body(response));
    if (decoded is! List) {
      throw const PlaylistUrlImportException(
        PlaylistUrlImportErrorCode.networkFailed,
        'Invalid SoundCloud tracks response',
      );
    }
    for (final track in decoded.whereType<Map>()) {
      final id = track['id']?.toString();
      if (id != null) hydratedById[id] = track;
    }
  }
}

Future<String?> _extractSoundCloudClientId(
  String html,
  http.Client client,
) async {
  final scriptUrls = [
    for (final m in RegExp(
      r'''https://a-v2\.sndcdn\.com/assets/[^"'<>\s]+\.js''',
    ).allMatches(html))
      m.group(0)!,
  ];
  // Check the last bundles first — the app bundle with client_id is usually at the end.
  for (final url in scriptUrls.reversed.take(6)) {
    final uri = Uri.tryParse(url);
    if (uri == null) continue;
    try {
      final request = http.Request('GET', uri)
        ..followRedirects = false
        ..headers.addAll(_browserHeaders);
      final res = await client
          .send(request)
          .then(http.Response.fromStream)
          .timeout(_requestTimeout);
      if (res.statusCode != 200) continue;
      final match = RegExp(r'client_id\s*[:=]\s*"([A-Za-z0-9]{20,})"')
          .firstMatch(res.body);
      if (match != null) return match.group(1);
    } catch (_) {
      // Try next bundle.
    }
  }
  return null;
}

String? _extractLdArtist(Object? node) {
  if (node is String) return _cleanString(node);
  if (node is Map) return _cleanString(node['name']);
  if (node is List) {
    final names = [
      for (final item in node)
        if (_extractLdArtist(item) case final name?) name,
    ];
    return names.isEmpty ? null : names.join(', ');
  }
  return null;
}

T? _nested<T>(Object? root, List<String> path) {
  var current = root;
  for (final key in path) {
    if (current is! Map) return null;
    current = current[key];
  }
  return current is T ? current : null;
}

String? _cleanString(Object? value) {
  if (value == null) return null;
  final cleaned = value.toString().replaceAll('\u00a0', ' ').trim();
  return cleaned.isEmpty ? null : cleaned;
}

String _utf8Body(http.Response response) {
  try {
    return utf8.decode(response.bodyBytes);
  } on FormatException {
    return response.body;
  }
}

void _checkPlaylistResponse(http.Response response) {
  switch (response.statusCode) {
    case 200:
      return;
    case 403 || 404 || 410:
      throw const PlaylistUrlImportException(
        PlaylistUrlImportErrorCode.privateOrUnavailable,
      );
    default:
      throw PlaylistUrlImportException(
        PlaylistUrlImportErrorCode.networkFailed,
        'HTTP ${response.statusCode}',
      );
  }
}
