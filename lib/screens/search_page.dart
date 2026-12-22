/*
 *     Copyright (C) 2026 Valeri Gokadze
 *
 *     Musify is free software: you can redistribute it and/or modify
 *     it under the terms of the GNU General Public License as published by
 *     the Free Software Foundation, either version 3 of the License, or
 *     (at your option) any later version.
 *
 *     Musify is distributed in the hope that it will be useful,
 *     but WITHOUT ANY WARRANTY; without even the implied warranty of
 *     MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 *     GNU General Public License for more details.
 *
 *     You should have received a copy of the GNU General Public License
 *     along with this program.  If not, see <https://www.gnu.org/licenses/>.
 *
 *
 *     For more information about Musify, including how to contribute,
 *     please visit: https://github.com/gokadzev/Musify
 */

import 'dart:async';

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:go_router/go_router.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/constants/app_constants.dart';
import 'package:musify/database/radio_stations.db.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/main.dart';
import 'package:musify/models/radio_model.dart';
import 'package:musify/services/common_services.dart';
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/library_search.dart';
import 'package:musify/services/moods/moods_service.dart' show MoodsService;
import 'package:musify/services/moods/search_intent.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/services/router_service.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/utilities/app_utils.dart';
import 'package:musify/utilities/flutter_toast.dart';
import 'package:musify/utilities/platform_utils.dart';
import 'package:musify/utilities/youtube_url.dart';
import 'package:musify/widgets/artist_bar.dart';
import 'package:musify/widgets/artwork_glow.dart';
import 'package:musify/widgets/confirmation_dialog.dart';
import 'package:musify/widgets/custom_bar.dart';
import 'package:musify/widgets/floating_island.dart';
import 'package:musify/widgets/intent_mix_card.dart';
import 'package:musify/widgets/mini_player_bottom_space.dart';
import 'package:musify/widgets/music_list_surface.dart';
import 'package:musify/widgets/playlist_bar.dart';
import 'package:musify/widgets/radio_station_card.dart';
import 'package:musify/widgets/section_title.dart';
import 'package:musify/widgets/song_bar.dart';

class SearchPage extends StatefulWidget {
  const SearchPage({super.key, this.initialQuery, this.autofocus = false});

  final String? initialQuery;
  final bool autofocus;

  @override
  _SearchPageState createState() => _SearchPageState();
}

// Global ValueNotifier for search history to make it reactive
final ValueNotifier<List> searchHistoryNotifier = ValueNotifier<List>(
  Hive.box('user').get('searchHistory', defaultValue: []),
);

void reloadSearchHistoryFromStorage() {
  searchHistoryNotifier.value = Hive.box('user')
      .get('searchHistory', defaultValue: []);
}

Iterable<String> matchingRecentSearches(Iterable history, String input) {
  final query = foldLibrarySearchText(input.trim());
  return history.whereType<String>().where(
    (entry) => query.isEmpty || foldLibrarySearchText(entry).contains(query),
  );
}

/// Bumped by the search shortcut while search is on top; the visible page
/// focuses its field. A search opened by the shortcut focuses through the
/// route's `focus` parameter instead.
final searchFocusRequest = ValueNotifier<int>(0);

void requestSearchFocus() => searchFocusRequest.value++;

/// The destination owns its query, including when another search page is cached.
void openSearch([String query = '']) {
  if (offlineMode.value) return;
  final trimmed = query.trim();
  final location = Uri(
    path: NavigationManager.searchPath,
    queryParameters: trimmed.isEmpty ? {'focus': '1'} : {'q': trimmed},
  );
  unawaited(NavigationManager.router.push<void>(location.toString()));
}

const LibraryMatches _noLibraryMatches = (
  artists: [],
  playlists: [],
  songs: [],
);

const _suggestionsDebounce = Duration(milliseconds: 300);
const _maxHistoryItems = 30;

class _SearchPageState extends State<SearchPage> {
  late final TextEditingController _searchBar = TextEditingController(
    text: widget.initialQuery ?? '',
  );
  final FocusNode _inputNode = FocusNode();
  final ValueNotifier<bool> _fetchingSongs = ValueNotifier(false);
  int maxSongsInList = 15;
  List<dynamic> _songsSearchResult = [];
  List<Map<String, dynamic>> _artistsSearchResult = [];
  List<dynamic> _albumsSearchResult = [];
  List<dynamic> _playlistsSearchResult = [];
  List<RadioStation> _radioStationsSearchResult = [];
  LibraryMatches _libraryResult = _noLibraryMatches;

  /// Dynamic mix offered for the current search (moods, artist, song or query).
  SearchMix? _mix;
  bool _hasSubmittedSearch = false;
  bool _editingQuery = false;
  List<String> _suggestionsList = [];
  Timer? _debounce;
  int _latestSuggestionRequest = 0;
  int _latestSearchRequest = 0;

  @override
  void initState() {
    super.initState();
    offlineMode.addListener(_onOfflineChanged);
    moodsEnabled.addListener(_onMoodsChanged);
    // Only the desktop shortcut asks for focus; phones keep no listener.
    if (isDesktopPlatform) {
      searchFocusRequest.addListener(_focusOnRequest);
    }
    _runInitialQuery();
  }

  @override
  void didUpdateWidget(SearchPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialQuery != widget.initialQuery) _runInitialQuery();
  }

  void _runInitialQuery() {
    final query = widget.initialQuery;
    if (query == null || query.trim().isEmpty) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_submitSearch(query));
    });
  }

  void _focusOnRequest() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // Another search page can still be mounted under this one, or in
      // another tab's stack; only the one on top takes the focus.
      if (mounted && ModalRoute.of(context)?.isCurrent == true) {
        _inputNode.requestFocus();
      }
    });
  }

  void _onOfflineChanged() {
    if (!offlineMode.value) return;
    _debounce?.cancel();
    _latestSuggestionRequest++;
    _suggestionsList = [];
    if (_editingQuery) {
      _latestSearchRequest++;
      _fetchingSongs.value = false;
      setState(() {});
      return;
    }
    // Invalidate outstanding online results and show the offline library.
    unawaited(search());
  }

  void _onMoodsChanged() {
    if (!_hasSubmittedSearch || _editingQuery || offlineMode.value) return;
    final query = _searchBar.text.trim();
    final videoId = youtubeVideoIdFromUrl(query);
    final online = _playlistsSearchResult
        .whereType<Map>()
        .where((playlist) => !_inLibrary(playlist))
        .toList();
    setState(() {
      _libraryResult = (
        songs: _libraryResult.songs,
        artists: _libraryResult.artists,
        playlists: videoId == null ? searchLibrary(query).playlists : const [],
      );
      _playlistsSearchResult = videoId == null
          ? libraryFirst(_libraryAlbums(false), online)
          : const [];
      _updateSearchMix(
        query,
        videoId: videoId,
        allowQueryMix: videoId == null && !_fetchingSongs.value,
      );
    });
  }

  void _onQueryChanged(String query) {
    // debounce suggestions to avoid rapid API calls
    _debounce?.cancel();
    final requestId = ++_latestSuggestionRequest;

    if (query.trim().isEmpty) {
      unawaited(search());
      return;
    }
    _latestSearchRequest++;
    _fetchingSongs.value = false;
    setState(() {
      _editingQuery = true;
      _suggestionsList = [];
    });
    // Suggestions come from YouTube.
    if (offlineMode.value) return;

    _debounce = Timer(_suggestionsDebounce, () async {
      try {
        final searchSuggestions = await getSearchSuggestions(query);

        if (!mounted ||
            requestId != _latestSuggestionRequest ||
            _searchBar.text != query) {
          return;
        }

        _suggestionsList = List<String>.from(searchSuggestions);
        if (mounted) setState(() {});
      } catch (e, stackTrace) {
        logger.log(
          'Error while fetching search suggestions',
          error: e,
          stackTrace: stackTrace,
        );
      }
    });
  }

  Future<void> _submitSearch([String? query]) async {
    // Picking a recent search or a suggestion closes the keyboard at
    // once; it must not cover the results while the search runs.
    _inputNode.unfocus();
    if (query != null) {
      _searchBar.text = query;
      _searchBar.selection = TextSelection.fromPosition(
        TextPosition(offset: _searchBar.text.length),
      );
    }

    _latestSuggestionRequest++;
    _debounce?.cancel();
    _suggestionsList = [];
    _editingQuery = false;
    final focusRequest = searchFocusRequest.value;
    final results = search();
    final searchRequest = _latestSearchRequest;
    await results;
    if (mounted &&
        searchRequest == _latestSearchRequest &&
        focusRequest == searchFocusRequest.value) {
      _inputNode.unfocus();
    }
  }

  @override
  void dispose() {
    offlineMode.removeListener(_onOfflineChanged);
    moodsEnabled.removeListener(_onMoodsChanged);
    searchFocusRequest.removeListener(_focusOnRequest);
    _latestSearchRequest++;
    _latestSuggestionRequest++;
    _searchBar.dispose();
    _inputNode.dispose();
    _fetchingSongs.dispose();
    _debounce?.cancel();
    super.dispose();
  }

  Future<void> search() async {
    final query = _searchBar.text.trim();
    final requestId = ++_latestSearchRequest;
    final videoId = youtubeVideoIdFromUrl(query);

    if (query.isEmpty) {
      _songsSearchResult = [];
      _artistsSearchResult = [];
      _albumsSearchResult = [];
      _playlistsSearchResult = [];
      _radioStationsSearchResult = [];
      _libraryResult = _noLibraryMatches;
      _mix = null;
      _hasSubmittedSearch = false;
      _editingQuery = false;
      _suggestionsList = [];
      _fetchingSongs.value = false;
      if (mounted) setState(() {});
      return;
    }
    _hasSubmittedSearch = true;
    _fetchingSongs.value = true;

    final offline = offlineMode.value;
    _libraryResult = videoId == null
        ? searchLibrary(query, offlineOnly: offline)
        : (
            songs: [
              if ((offline
                          ? userOfflineSongs.value.whereType<Map>()
                          : librarySongsById().values)
                      .where((song) => song['ytid'] == videoId)
                      .firstOrNull
                  case final song?)
                song,
            ],
            artists: <Map>[],
            playlists: <Map>[],
          );
    // Curated moods resolve locally, holding back only what the online
    // results may still name; artist, song and free-form query mixes fill
    // in as soon as the search results arrive. The library's own
    // artists and songs count already here, so "Cold Play" with Coldplay
    // liked is the artist, not the winter mood, from the first frame. Every
    // liked artist, not only the matching ones: the library search matches
    // by substring and "cold play" is no substring of "Coldplay".
    _mix = offline || !moodsEnabled.value || videoId != null
        ? null
        : resolveSearchMix(
            query: query,
            artists: getLikedArtistItems(),
            songs: _libraryResult.songs,
            allowQueryMix: false,
            awaitingResults: true,
          );
    // What the library holds shows at once and stays first in each section.
    _songsSearchResult = libraryFirst(_libraryResult.songs, const []);
    _artistsSearchResult = [];
    _albumsSearchResult = libraryFirst(_libraryAlbums(true), const []);
    _playlistsSearchResult = libraryFirst(_libraryAlbums(false), const []);
    _radioStationsSearchResult = offline || videoId != null
        ? []
        : radioStationsDB
              .where(
                (station) =>
                    station.name.toLowerCase().contains(query.toLowerCase()) ||
                    (station.genre?.toLowerCase().contains(
                          query.toLowerCase(),
                        ) ??
                        false),
              )
              .toList();
    if (mounted) setState(() {});

    // Re-searching an old query moves it back to the top.
    final currentHistory = searchHistoryNotifier.value;
    final alreadyFirst =
        currentHistory.isNotEmpty && currentHistory.first == query;
    if (!alreadyFirst || currentHistory.length > _maxHistoryItems) {
      final updatedHistory = List.from(currentHistory)
        ..remove(query)
        ..insert(0, query);
      if (updatedHistory.length > _maxHistoryItems) {
        updatedHistory.removeRange(_maxHistoryItems, updatedHistory.length);
      }
      searchHistoryNotifier.value = updatedHistory;
      unawaited(addOrUpdateData<List>('user', 'searchHistory', updatedHistory));
    }

    // Offline, the library is all there is to search.
    if (offline) {
      _fetchingSongs.value = false;
      if (mounted) setState(() {});
      return;
    }

    // Tells the online search failed (no connection, a timeout), once per
    // search however many of its parts did.
    var warned = false;
    void warnFailed() {
      if (warned) return;
      warned = true;
      showToast(context, context.l10n!.searchFailed);
    }

    try {
      if (videoId != null) {
        final song = await getSongDetails(
          0,
          videoId,
        ).timeout(const Duration(seconds: 15));
        if (!mounted || requestId != _latestSearchRequest) return;
        setState(() {
          _songsSearchResult = libraryFirst(_libraryResult.songs, [
            song,
          ], known: librarySongsById());
          _updateSearchMix(query, videoId: videoId, allowQueryMix: false);
        });
        return;
      }
      final artistsFuture = searchArtists(query);
      // A search that fails keeps the library matches and reports the error.
      var failed = false;
      Future<List> guarded(String what, Future<List> Function() fetch) async {
        try {
          return await fetch().timeout(const Duration(seconds: 15));
        } catch (e, stackTrace) {
          failed = true;
          logger.log(
            'Error while searching online $what',
            error: e,
            stackTrace: stackTrace,
          );
          return const [];
        }
      }

      // Two steps, each at once: songs and artists, the top of the page,
      // then albums and playlists below them, which moves nothing above.
      final top = Future.wait([
        guarded('songs', () => _fetchSongs(query, artistsFuture, requestId)),
        guarded('artists', () => artistsFuture),
      ]);
      final rest = Future.wait([
        guarded('albums', () => getPlaylists(query: query, type: 'album')),
        guarded(
          'playlists',
          () => getPlaylists(query: query, type: 'playlist'),
        ),
      ]);

      final [songs, artists] = await top;
      if (!mounted || requestId != _latestSearchRequest) return;
      if (failed) warnFailed();
      setState(() {
        _songsSearchResult = libraryFirst(
          _libraryResult.songs,
          songs,
          known: librarySongsById(),
        );
        _artistsSearchResult = _newArtists(artists)
            .map(Map<String, dynamic>.from)
            .toList();
        _updateSearchMix(query, allowQueryMix: false);
      });

      final [albums, playlists] = await rest;
      if (!mounted || requestId != _latestSearchRequest) return;
      if (failed) warnFailed();
      setState(() {
        _albumsSearchResult = libraryFirst(_libraryAlbums(true), albums);
        _playlistsSearchResult = libraryFirst(_libraryAlbums(false), playlists);
        _updateSearchMix(query, allowQueryMix: true);
      });
    } catch (e, stackTrace) {
      logger.log(
        'Error while searching online songs',
        error: e,
        stackTrace: stackTrace,
      );
      if (mounted && requestId == _latestSearchRequest) warnFailed();
    } finally {
      if (mounted && requestId == _latestSearchRequest) {
        _fetchingSongs.value = false;
        if (mounted) setState(() {});
      }
    }
  }

  void _updateSearchMix(
    String query, {
    String? videoId,
    required bool allowQueryMix,
  }) {
    if (offlineMode.value || !moodsEnabled.value) {
      _mix = null;
      return;
    }
    _mix = resolveSearchMix(
      query: query,
      videoId: videoId,
      // Liked artists too, for the same substring reason as the first
      // calculation: if the online artist search fails, the card the
      // library already settled must not fall back to a mood.
      artists: [...getLikedArtistItems(), ..._artistsSearchResult],
      songs: _songsSearchResult.whereType<Map>().toList(),
      playlists: _playlistsSearchResult.whereType<Map>().toList(),
      allowQueryMix: allowQueryMix,
    );
  }

  /// The library's matching albums, or its other playlists.
  List<Map> _libraryAlbums(bool albums) => [
    for (final playlist in _libraryResult.playlists)
      if ((playlist['isAlbum'] == true) == albums) playlist,
  ];

  /// Whether [playlist] came from the library, which opens it as it is there.
  bool _inLibrary(Map playlist) =>
      _libraryResult.playlists.any((item) => identical(item, playlist));

  /// Online [artists] the library section does not already show, by id or
  /// name.
  List<Map> _newArtists(List artists) {
    final shown = _libraryResult.artists;
    final ids = {for (final item in shown) item['ytid']?.toString()};
    final names = {
      for (final item in shown) item['title']?.toString().toLowerCase(),
    };
    return [
      for (final item in artists.whereType<Map>())
        if (!ids.contains(item['ytid']?.toString()) &&
            !names.contains(item['title']?.toString().toLowerCase()))
          item,
    ];
  }

  /// Songs for [query]; when it finds none but names an artist, that
  /// artist's songs.
  Future<List> _fetchSongs(
    String query,
    Future<List<Map<String, dynamic>>> artistsFuture,
    int requestId,
  ) async {
    bool stillSearching() =>
        mounted &&
        requestId == _latestSearchRequest &&
        _fetchingSongs.value &&
        !offlineMode.value;

    final songs = await fetchSongsList(query, rethrowErrors: true);
    if (songs.isNotEmpty || !stillSearching()) return songs;
    final artists = await artistsFuture;
    final artistName = artists.firstOrNull?['title']?.toString().trim();
    if (artistName == null || artistName.isEmpty) return const [];

    final fallbackQueries = <String>{
      if (artistName.toLowerCase() != query.trim().toLowerCase()) artistName,
      '$artistName songs',
      '$artistName music',
    };

    for (final fallbackQuery in fallbackQueries) {
      if (!stillSearching()) return const [];
      final songs = await fetchSongsList(fallbackQuery, rethrowErrors: true);
      if (songs.isNotEmpty) return songs;
    }

    return [];
  }

  @override
  Widget build(BuildContext context) {
    return IslandScaffold(
      background: const PageGlow(source: null, cacheKey: 'search_page'),
      title: context.l10n!.search,
      globalSearch: false,
      pageSearch: IslandPageSearch(
        controller: _searchBar,
        focusNode: _inputNode,
        autofocus: widget.autofocus,
        loading: _fetchingSongs,
        onChanged: _onQueryChanged,
        onSubmitted: (_) => unawaited(_submitSearch()),
      ),
      body: SingleChildScrollView(
        // A little air between the island and the first list.
        padding: withIslandInset(
          context,
          commonSingleChildScrollViewPadding.copyWith(top: 8),
        ),
        child: Column(
          children: <Widget>[
            // Only for a finished search: not while suggestions are shown.
            if (_mix case final mix? when !_editingQuery)
              IntentMixCard(key: ValueKey('mix_${mix.cacheKey}'), mix: mix),
            _ListEntranceFade(
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 200),
                child: (_editingQuery || !_hasSubmittedSearch)
                    ? _buildQueryChoices()
                    : _buildSearchResults(context),
              ),
            ),
            const MiniPlayerBottomSpace(),
          ],
        ),
      ),
    );
  }

  Widget _buildQueryChoices() => ValueListenableBuilder<List>(
    key: const ValueKey('history'),
    valueListenable: searchHistoryNotifier,
    builder: (context, history, _) {
      final matches = matchingRecentSearches(history, _searchBar.text);
      final recent = (_editingQuery ? matches.take(5) : matches).toSet();
      final choices = [
        ...recent,
        ..._suggestionsList.where((query) => !recent.contains(query)),
      ];
      if (choices.isEmpty) return const SizedBox.shrink();
      return MusicListSurface(
        groupRows: true,
        child: Column(
          children: [
            for (final (index, query) in choices.indexed)
              CustomBar(
                query,
                recent.contains(query)
                    ? FluentIcons.history_24_regular
                    : FluentIcons.search_24_regular,
                borderRadius: getItemBorderRadius(index, choices.length),
                onTap: () => _submitSearch(query),
                onLongPress: recent.contains(query)
                    ? () => _removeRecentSearch(context, query)
                    : null,
              ),
          ],
        ),
      );
    },
  );

  Future<void> _removeRecentSearch(BuildContext context, String query) async {
    if (await _showConfirmationDialog(context) != true) return;
    final updated = List.of(searchHistoryNotifier.value)..remove(query);
    searchHistoryNotifier.value = updated;
    await addOrUpdateData<List>('user', 'searchHistory', updated);
  }

  List<Widget> _playlistSection({
    required String title,
    required List<Map> playlists,
    required Color color,
    required IconData icon,
  }) => [
    SectionTitle(title, color, icon: icon),
    Padding(
      padding: commonListViewBottomPadding,
      child: MusicListSurface(
        groupRows: true,
        child: Column(
          children: [
            for (final (index, playlist) in playlists.indexed)
              PlaylistBar(
                key: listItemKey('search_playlist', index, playlist),
                playlist['title'],
                playlistId: playlist['ytid'],
                playlistArtwork: playlist['image'],
                playlistData: _inLibrary(playlist) ? playlist : null,
                cubeIcon: FluentIcons.apps_list_24_filled,
                borderRadius: getItemBorderRadius(index, playlists.length),
              ),
          ],
        ),
      ),
    ),
  ];

  Widget _buildSearchResults(BuildContext context) {
    final primaryColor = Theme.of(context).colorScheme.primary;
    final widgets = <Widget>[];

    final automaticPlaylists = _playlistsSearchResult
        .whereType<Map>()
        .where((playlist) => MoodsService.isZenifyPlaylist(playlist['ytid']))
        .toList();
    if (automaticPlaylists.isNotEmpty) {
      widgets.addAll(
        _playlistSection(
          title: context.l10n!.moods,
          playlists: automaticPlaylists,
          color: primaryColor,
          icon: FluentIcons.person_star_24_filled,
        ),
      );
    }

    // Artists section: the library's first.
    final allArtists = [
      ..._libraryResult.artists,
      ..._artistsSearchResult.take(3),
    ];
    if (allArtists.isNotEmpty) {
      final artists = allArtists;
      final libraryCount = _libraryResult.artists.length;
      final rows = <Widget>[];
      for (var index = 0; index < artists.length; index++) {
        final artist = Map<String, dynamic>.from(artists[index]);
        final artistId =
            artist['ytid']?.toString() ?? artist['title']?.toString() ?? '';
        if (artistId.isEmpty) continue;

        final borderRadius = getItemBorderRadius(index, artists.length);
        // Library artists open as in the library, which also works offline.
        if (index < libraryCount) {
          rows.add(
            PlaylistBar(
              key: listItemKey('search_library_artist', index, artist),
              artist['title'],
              playlistId: artist['ytid'],
              playlistArtwork: artist['image'],
              playlistData: artist,
              cubeIcon: FluentIcons.person_24_filled,
              borderRadius: borderRadius,
            ),
          );
          continue;
        }
        rows.add(
          ArtistBar(
            key: listItemKey('search_artist', index, artist),
            artist: artist,
            borderRadius: borderRadius,
            onTap: () {
              context.push(
                '${NavigationManager.searchPath}/artist/${Uri.encodeComponent(artistId)}',
                extra: artist,
              );
            },
          ),
        );
      }
      if (rows.isNotEmpty) {
        widgets
          ..add(
            SectionTitle(
              context.l10n!.artists,
              primaryColor,
              icon: FluentIcons.person_24_filled,
            ),
          )
          ..add(
            MusicListSurface(groupRows: true, child: Column(children: rows)),
          );
      }
    }

    // Songs section
    if (_songsSearchResult.isNotEmpty) {
      widgets.add(
        SectionTitle(
          context.l10n!.songs,
          primaryColor,
          icon: FluentIcons.music_note_1_24_filled,
        ),
      );

      final rows = <Widget>[];
      final songsCount = _songsSearchResult.length;
      for (var index = 0; index < songsCount; index++) {
        final song = _songsSearchResult[index];
        final borderRadius = getItemBorderRadius(index, songsCount);
        rows.add(
          SongBar(
            song,
            true,
            key: listItemKey('search_song', index, song),
            showMusicDuration: true,
            borderRadius: borderRadius,
          ),
        );
      }
      final group = MusicListSurface(
        groupRows: true,
        child: Column(children: rows),
      );
      widgets.add(group);
    }

    // Albums section
    if (_albumsSearchResult.isNotEmpty) {
      widgets.add(
        SectionTitle(
          context.l10n!.albums,
          primaryColor,
          icon: FluentIcons.album_24_filled,
        ),
      );

      final rows = <Widget>[];
      final albumsCount = _albumsSearchResult.length;

      for (var index = 0; index < albumsCount; index++) {
        final playlist = _albumsSearchResult[index];
        final borderRadius = getItemBorderRadius(index, albumsCount);

        rows.add(
          PlaylistBar(
            key: listItemKey('search_album', index, playlist),
            playlist['title'],
            playlistId: playlist['ytid'],
            playlistArtwork: playlist['image'],
            playlistData: _inLibrary(playlist) ? playlist : null,
            cubeIcon: FluentIcons.cd_16_filled,
            isAlbum: true,
            borderRadius: borderRadius,
          ),
        );
      }
      final group = MusicListSurface(
        groupRows: true,
        child: Column(children: rows),
      );
      widgets.add(group);
    }

    final playlists = _playlistsSearchResult
        .whereType<Map>()
        .where((playlist) => !MoodsService.isZenifyPlaylist(playlist['ytid']))
        .toList();
    if (playlists.isNotEmpty) {
      widgets.addAll(
        _playlistSection(
          title: context.l10n!.playlists,
          playlists: playlists,
          color: primaryColor,
          icon: FluentIcons.text_bullet_list_24_filled,
        ),
      );
    }

    // Radio Stations section
    if (_radioStationsSearchResult.isNotEmpty) {
      widgets.add(
        SectionTitle(
          context.l10n!.radioStations,
          primaryColor,
          icon: FluentIcons.speaker_2_24_filled,
        ),
      );

      final stationsCount = _radioStationsSearchResult.length > maxSongsInList
          ? maxSongsInList
          : _radioStationsSearchResult.length;

      // The ones shown: previous and next go through them.
      final shownStations = _radioStationsSearchResult.sublist(
        0,
        stationsCount,
      );

      final rows = <Widget>[];
      for (var index = 0; index < stationsCount; index++) {
        final station = shownStations[index];
        rows.add(
          RadioStationCard(
            key: listItemKey('search_radio_station', index, station),
            station: station,
            borderRadius: getItemBorderRadius(index, stationsCount),
            onPressed: () async {
              final success = await audioHandler.playRadioStream(
                id: station.id,
                name: station.name,
                streamUrl: station.streamUrl,
                image: station.image,
                genre: station.genre,
                stations: shownStations,
              );
              if (!success && context.mounted) {
                showToast(context, context.l10n!.failedPlayingRadio);
              }
            },
          ),
        );
      }
      widgets.add(
        Padding(
          padding: commonListViewBottomPadding,
          child: MusicListSurface(
            groupRows: true,
            child: Column(children: rows),
          ),
        ),
      );
    }

    if (widgets.isEmpty && _mix == null && !_fetchingSongs.value) {
      return Padding(
        key: const ValueKey('noResults'),
        padding: const EdgeInsets.symmetric(vertical: 24),
        child: Text(
          context.l10n!.searchNoResults,
          style: Theme.of(context).textTheme.bodyMedium,
        ),
      );
    }
    return Column(key: const ValueKey('results'), children: widgets);
  }

  Future<bool?> _showConfirmationDialog(BuildContext context) {
    return showDialog<bool>(
      context: context,
      builder: (BuildContext context) {
        return ConfirmationDialog(
          confirmationMessage: context.l10n!.removeSearchQueryQuestion,
          submitMessage: context.l10n!.confirm,
          onCancel: () {
            Navigator.of(context).pop(false);
          },
          onSubmit: () {
            Navigator.of(context).pop(true);
          },
        );
      },
    );
  }
}

/// The history/results list fades in over the last part of the route, as
/// the island finishes growing; on the way out it goes first. A page
/// already at rest (the search tab) shows it at once.
class _ListEntranceFade extends StatelessWidget {
  const _ListEntranceFade({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final animation = ModalRoute.of(context)?.animation;
    if (animation == null) return child;
    return AnimatedBuilder(
      animation: animation,
      builder: (context, child) => Opacity(
        opacity: const Interval(
          0.3,
          1,
          curve: Curves.easeOut,
        ).transform(animation.value.clamp(0.0, 1.0)),
        child: child,
      ),
      child: child,
    );
  }
}
