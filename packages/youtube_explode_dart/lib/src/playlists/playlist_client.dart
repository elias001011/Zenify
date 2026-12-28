import '../channels/channel_id.dart';
import '../common/common.dart';
import '../exceptions/exceptions.dart';
import '../extensions/helpers_extension.dart';
import '../reverse_engineering/pages/playlist_page.dart';
import '../reverse_engineering/youtube_http_client.dart';
import '../videos/video.dart';
import '../videos/video_id.dart';
import 'playlist.dart';
import 'playlist_id.dart';

/// Queries related to YouTube playlists.
class PlaylistClient {
  final YoutubeHttpClient _httpClient;

  /// Initializes an instance of [PlaylistClient]
  PlaylistClient(this._httpClient);

  /// Gets the metadata associated with the specified playlist.
  Future<Playlist> get(dynamic id) async {
    id = PlaylistId.fromString(id);

    final response = await PlaylistPage.get(
      _httpClient,
      (id as PlaylistId).value,
    );
    return Playlist(
      id,
      response.title ?? '',
      response.author ?? '',
      response.description ?? '',
      ThumbnailSet(_firstReadableVideoId(response) ?? id.value),
      Engagement(response.viewCount ?? 0, null, null),
      response.videoCount,
    );
  }

  /// Enumerates videos included in the specified playlist.
  ///
  /// Malformed rows are skipped, not fatal. A continuation failure
  /// throws instead of ending the stream as if the playlist were
  /// complete, so callers never cache a partial list over a good one;
  /// a caller that wants the partial list can keep what arrived before
  /// the error. A first page whose list could not be read at all (no
  /// recognized item container on either client) throws the same way;
  /// only a recognized container holding zero items ends the stream
  /// empty. Invalid container values throw after the readable rows,
  /// so a partial list is never cached whole.
  Stream<Video> getVideos(dynamic id) async* {
    id = PlaylistId.fromString(id);
    // Every id a page showed, readable or not: this is what tells the
    // pagination whether a page added anything. Only ids actually
    // emitted are kept apart, so a malformed row cannot hide a readable
    // row for the same video later in the playlist.
    final encounteredVideoIds = <String>{};
    final emittedVideoIds = <String>{};
    PlaylistPage? page;
    try {
      page = await PlaylistPage.getViaMusicClient(_httpClient, id.value);
    } catch (_) {}
    // Uploads, mixes and similar playlists are not served by the music
    // client. A music page with no readable rows but a continuation is
    // still paginated: the readable rows may sit on a later page.
    if (page == null || (page.videos.isEmpty && !page.hasContinuation)) {
      final musicPage = page;
      try {
        page = await PlaylistPage.get(_httpClient, id.value);
      } catch (_) {
        // The web first page could not be read at all. A recognized
        // empty music list still stands; anything else is a failure,
        // not an empty playlist.
        if (musicPage == null || !musicPage.hasEmptyItemList) rethrow;
        page = musicPage;
      }
      if (page.videosUnavailable &&
          musicPage != null &&
          musicPage.hasEmptyItemList &&
          page.exists &&
          (page.videoCount ?? 0) == 0) {
        // The web fallback could not read the list, but the music
        // page already showed a recognized empty one and the web page
        // does not contradict it (not gone, no positive count): the
        // playlist really is empty, and the fallback failing must not
        // turn that into an error.
        page = musicPage;
      }
      if (musicPage != null &&
          musicPage.hasInvalidItemValues &&
          page.videos.isEmpty &&
          !page.hasContinuation) {
        page = musicPage;
      }
    }
    if (page.videosUnavailable) {
      // Not an empty playlist: the request failed, or it is gone.
      // Throwing keeps callers from caching the emptiness over the
      // songs they already have.
      throw FatalFailureException(
        'Could not read the videos of playlist ${id.value}.',
        0,
      );
    }

    var pagesWithoutNewVideos = 0;
    var hasInvalidItemValues = false;
    while (page != null) {
      hasInvalidItemValues |= page.hasInvalidItemValues;
      final before = encounteredVideoIds.length;
      for (final video in page.videos) {
        // Track every ID we've seen, even filtered ones, so the loop
        // terminates.
        if (video.id.isEmpty) continue;
        encounteredVideoIds.add(video.id);
        if (emittedVideoIds.contains(video.id)) continue;
        if (video.channelId.isEmpty) continue;

        // One row with an unusable id or channel is skipped; the rest
        // of the playlist still reads.
        Video? readable;
        try {
          readable = Video(
            VideoId(video.id),
            video.title,
            video.author,
            ChannelId(video.channelId),
            video.uploadDateRaw.toDateTime(),
            video.uploadDateRaw,
            null,
            video.description,
            video.duration,
            ThumbnailSet(video.id),
            null,
            Engagement(video.viewCount, null, null),
            false,
          );
        } catch (_) {
          readable = null;
        }
        if (readable != null) {
          emittedVideoIds.add(video.id);
          yield readable;
        }
      }

      if (!page.hasContinuation) break;
      // A page that added nothing readable (malformed rows, duplicates)
      // is not the end while a continuation exists, but pages that keep
      // adding nothing must not paginate forever either. Throwing keeps
      // the partial list from being cached as the whole playlist.
      if (encounteredVideoIds.length == before) {
        pagesWithoutNewVideos++;
        if (pagesWithoutNewVideos > 3) {
          throw TransientFailureException(
            'Playlist pages stopped adding videos.',
          );
        }
      } else {
        pagesWithoutNewVideos = 0;
      }
      page = await page.nextPage(_httpClient);
    }
    if (encounteredVideoIds.isNotEmpty && emittedVideoIds.isEmpty) {
      // Rows arrived but none could be read: not a confirmed empty
      // playlist, so callers retry instead of caching the emptiness.
      throw TransientFailureException(
        'No readable videos in playlist ${id.value}.',
      );
    }
    if (hasInvalidItemValues) {
      throw TransientFailureException(
        'Playlist item list contained unreadable values.',
      );
    }
  }

  // A mistyped id field can throw on read; skip those rows.
  String? _firstReadableVideoId(PlaylistPage page) {
    for (final video in page.videos) {
      try {
        if (video.id.isNotEmpty) return video.id;
      } catch (_) {}
    }
    return null;
  }
}
