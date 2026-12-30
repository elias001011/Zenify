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
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:http/http.dart' as http;
import 'package:intl/intl.dart';
import 'package:musify/localization/app_localizations.dart';
import 'package:musify/main.dart' show audioHandler, logger;
import 'package:musify/services/artist_service.dart' show getArtistProfile;
import 'package:musify/services/common_services.dart';
import 'package:musify/services/listening_stats_service.dart';
import 'package:musify/services/moods/mix_engine.dart';
import 'package:musify/services/moods/moods_worker.dart';
import 'package:musify/services/moods/taste.dart';
import 'package:musify/services/offline_downloads_service.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/utilities/formatter.dart';
import 'package:musify/utilities/listening_stats_utils.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart'
    show YoutubeHttpClient;
import 'package:youtube_music_explode_dart/youtube_music_explode_dart.dart';

/// The buttons of the Moods row: the Mix, then YouTube Music's moods and
/// moments, by their English title there.
enum Mood {
  mix(null),
  feelGood('Feel good'),
  chill('Chill'),
  energize('Energize'),
  focus('Focus'),
  party('Party'),
  romance('Romance'),
  sad('Sad'),
  workout('Workout'),
  commute('Commute'),
  sleep('Sleep');

  const Mood(this.youtubeTitle);
  final String? youtubeTitle;
}

/// A YouTube Music genre the user listens to, with the artists that say so.
typedef DetectedGenre = ({
  String title,
  String label,
  double score,
  List<String> artists,
});

/// Builds the Moods' queues and Zenify's own playlists from the user's taste
/// (see [Taste]) and YouTube Music: the radio of the user's songs, the
/// playlists it curates for each mood and genre, and its charts.
///
/// What comes from the network is cached in the `cache` box, which backups
/// leave out; saved playlists live in the library.
class MoodsService {
  MoodsService({
    @visibleForTesting this._genreReader,
    @visibleForTesting this._catalogReader,
    @visibleForTesting this._chartReader,
  }) {
    offlineMode.addListener(_onAvailabilityChanged);
    moodsEnabled.addListener(_onAvailabilityChanged);
  }

  /// Stands in for the weekly genre reading in tests, which would
  /// otherwise ask YouTube Music about a hundred requests.
  final Future<({List<Map> genres, List<String> failed})> Function()?
  _genreReader;

  /// Stands in for the moods catalog reading in tests.
  final Future<List<MusicMood>> Function()? _catalogReader;

  /// Stands in for the chart reading in tests.
  final Future<List<Map>> Function(String chart)? _chartReader;

  final _worker = MoodsWorker();
  int _generation = 0;

  bool get _online => !offlineMode.value;
  bool get _enabled => _online && moodsEnabled.value;

  void _onAvailabilityChanged() {
    if (!_enabled) _cancelPending();
  }

  void _cancelPending() {
    _generation++;
    _worker.cancel();
    _radios.clear();
    _catalog = null;
    _readingGenres = null;
    _tasteMemo = null;
  }

  /// Releases listeners on a short-lived service (the app shares one).
  void dispose() {
    offlineMode.removeListener(_onAvailabilityChanged);
    moodsEnabled.removeListener(_onAvailabilityChanged);
    _cancelPending();
  }

  /// How long a reading as a whole may take. Each request also has its
  /// own deadline (see [_musicTask]) and a timed-out one is not
  /// retried, but a reading is several requests in batches, so on a
  /// stuck network the batches still add up: the reading needs a
  /// deadline of its own. The weekly genre reading is the exception,
  /// at about a hundred requests behind a stale cache; its requests
  /// keep their own deadlines either way.
  @visibleForTesting
  static Duration? readingTimeout({bool weeklyGenres = false}) =>
      weeklyGenres ? null : const Duration(seconds: 90);

  /// A weekly genre reading, with the genres whose playlists could not
  /// be read ([failed]) filled in from the cache. One timed-out genre
  /// must not vanish for the week the reading is cached for. What was
  /// read is always kept: throwing the reading away over one genre
  /// with nothing cached to fill it in would redo the hundred requests
  /// at every opening and keep the genres that were read out of the
  /// playlists. Instead, a reading still missing a genre (`complete`
  /// is false) only stands for a day, so the gap is asked for again
  /// tomorrow rather than lasting the week. A genre YouTube no longer
  /// lists is not in [failed], so it stays out.
  @visibleForTesting
  static ({List<Map> genres, bool complete}) mergeGenreReading({
    required List<Map> fresh,
    required List<String> failed,
    required List<Map> cached,
  }) {
    final titles = {for (final genre in fresh) genre['title']?.toString()};
    final recovered = [
      for (final genre in cached)
        if (failed.contains(genre['title']?.toString()) &&
            !titles.contains(genre['title']?.toString()))
          genre,
    ];
    final recoveredTitles = {
      for (final genre in recovered) genre['title']?.toString(),
    };
    return (
      genres: [...fresh, ...recovered],
      complete: failed.every(recoveredTitles.contains),
    );
  }

  Future<T> _run<T>(_Task<T> task, {bool weeklyGenres = false}) {
    if (!_online) return Future.error(const MoodsCancelled());
    return _worker.run(
      _musicTask(task),
      timeout: readingTimeout(weeklyGenres: weeklyGenres),
    );
  }

  // Invalidates playlists produced with the former manual tuning.
  static const _playlistAlgorithmVersion = 'automatic-v1';
  Box get _cache => Hive.box('cache');

  /// The device's region, for regional moods, genres and charts.
  String? get country {
    final parts = Platform.localeName.split(RegExp('[_.-]'));
    return parts.length > 1 && parts[1].length == 2
        ? parts[1].toUpperCase()
        : null;
  }

  AppLocalizations get _l10n => lookupAppLocalizations(languageSetting);

  final _radios = <String, Future<List<Map>>>{};

  /// The user's taste right now, from the library.
  Taste taste() {
    // Making the day's playlists asks for it a dozen times in a row.
    final now = DateTime.now();
    final memo = _tasteMemo;
    if (memo != null &&
        memo.library == _libraryIdentity &&
        now.difference(memo.at) < const Duration(seconds: 30)) {
      return memo.taste;
    }
    final taste = _readTaste();
    _tasteMemo = (taste: taste, at: now, library: _libraryIdentity);
    return taste;
  }

  ({Taste taste, DateTime at, Object library})? _tasteMemo;

  // Notifier lists are replaced when the library is edited or restored.
  // Comparing their identities keeps the memo cheap without delaying edits.
  Object get _libraryIdentity => (
    userCustomPlaylists.value,
    userPlaylistFolders.value,
    userOfflineSongs.value,
    userRecentlyPlayed.value,
    userLikedSongsList.value,
    userLikedPlaylists.value,
  );

  Taste _readTaste() {
    final kept = <Map>[
      for (final playlist in [
        ...userCustomPlaylists.value,
        for (final folder in userPlaylistFolders.value)
          ...(folder['playlists'] as List? ?? const []).whereType<Map>(),
      ])
        ...(playlist['list'] as List? ?? const []).whereType<Map>(),
      ...userOfflineSongs.value.whereType<Map>(),
    ];
    return Taste.of(
      recap: _recapMonths(),
      recentlyPlayed: userRecentlyPlayed.value,
      liked: userLikedSongsList.value,
      kept: kept,
      likedArtists: [
        for (final artist in getLikedArtistItems())
          artist['title']?.toString() ?? '',
      ],
      notSongs: _notSongs,
    );
  }

  /// Library songs YouTube Music says are no songs: uploads by users, such
  /// as rain for sleeping or an hour-long mix. Learnt from the radios, which
  /// start with the song they come from, and kept in the cache.
  late final Set<String> _notSongs = {
    for (final id in _cache.get(_notSongsKey) as List? ?? const [])
      id.toString(),
  };
  static const _notSongsKey = 'moods:notSongs';

  bool _isSong(Object? song) =>
      song is Map && !_notSongs.contains(song['ytid']?.toString());

  /// The songs of each recap month, the current one first.
  List<Map> _recapMonths() {
    final keys = listeningStatsService.availableMonthKeys.toList()
      ..sort((a, b) => b.compareTo(a));
    return [
      for (final key in keys)
        if (listeningStatsService.monthStats(key)?['songs'] case final Map s) s,
    ];
  }

  /// What YouTube Music plays after [id], songs only. Nothing when YouTube
  /// Music says [id] itself is no song: its radio would be more of it.
  Future<List<Map>> radio(String id) {
    if (!_online) return Future.value(const []);
    final generation = _generation;
    if (_radios.length > 200) _radios.clear();
    final region = country;
    return _radios[id] ??= _run(_radioTask(id, region))
        .then((radio) {
          if (generation != _generation || !_online) return <Map>[];
          if (radio.seedIsSong) {
            // An empty radio is not kept for the session: it is what a
            // failed request used to look like, and asking again may
            // well answer.
            if (radio.songs.isEmpty) _radios.remove(id);
            return radio.songs;
          }
          if (_notSongs.add(id)) {
            unawaited(_cache.put(_notSongsKey, _notSongs.toList()));
          }
          return <Map>[];
        })
        .catchError((Object error) {
          if (error is MoodsCancelled) return <Map>[];
          _radios.remove(id);
          logger.log('Moods radio failed for $id', error: error);
          return <Map>[];
        });
  }

  static const _mixDiscoveryKey = 'moodsMixDiscovery';
  static const _mixStyleKey = 'moodsMixStyle';

  Discovery get mixDiscovery {
    if (!Hive.isBoxOpen('settings')) return Discovery.balanced;
    final stored = Hive.box('settings').get(_mixDiscoveryKey)?.toString();
    return switch (stored) {
      'familiar' => Discovery.familiar,
      'fresh' => Discovery.fresh,
      _ => Discovery.balanced,
    };
  }

  String? get mixStyle {
    if (!Hive.isBoxOpen('settings')) return null;
    final stored = Hive.box('settings').get(_mixStyleKey)?.toString().trim();
    return stored == null || stored.isEmpty ? null : stored;
  }

  static const _defaultTuning = 'balanced|';

  /// What a made playlist was shaped by, so a change of the user's discovery
  /// or style choice makes the cached ones again.
  String get _tuning => '${mixDiscovery.name}|${mixStyle ?? ''}';

  /// Bumped when the saved Mix configuration actually changes, so the Home
  /// remakes its Zenify playlists with the new tuning instead of keeping
  /// the covers made with the old one until the next slot or restart.
  final mixConfigChanges = ValueNotifier<int>(0);

  Future<void> setMixConfig({
    required Discovery discovery,
    String? style,
  }) async {
    if (!Hive.isBoxOpen('settings')) return;
    final before = _tuning;
    await Hive.box(
      'settings',
    ).putAll({_mixDiscoveryKey: discovery.name, _mixStyleKey: style?.trim()});
    if (_tuning != before) mixConfigChanges.value++;
  }

  /// The artists of the style the user picked for the Mix (Indie, say), which
  /// every mood leans towards without being limited to it; null when none.
  /// The cached genres lean even once stale: re-reading them is about a
  /// hundred requests, so it runs in the background instead of holding the
  /// mood the user just tapped. With nothing cached yet there is no lean
  /// until that first reading lands.
  Set<String>? _styleArtists() {
    final style = mixStyle;
    if (style == null || style.isEmpty || !_enabled) return null;
    if (!_genresFresh) {
      unawaited(detectedGenres().catchError((Object _) => <DetectedGenre>[]));
    }
    final cached = _cache.get(_genresKey);
    if (cached is! Map) return null;
    for (final genre in _detectedFrom(_maps(cached['genres']))) {
      if (genre.title == style || genre.label == style) {
        return genre.artists.toSet();
      }
    }
    return null;
  }

  /// The Mix: the user's recent taste, with discovery.
  Future<List<Map>> mix({
    Discovery? discovery,
    int length = 40,
    Random? random,
  }) async {
    if (!_enabled) return const [];
    final generation = _generation;
    final shuffle = random ?? Random();
    final taste = this.taste();
    final styleArtists = _styleArtists();
    if (generation != _generation || !_enabled) return const [];
    var seeds = _pickSeeds(taste, shuffle, preferredArtists: styleArtists);
    if (seeds.isEmpty) {
      // A new install: start from what is popular here, and learn.
      final top = await _chartSongs();
      seeds = {for (final song in top.take(6)) song['ytid'].toString(): 0.5};
    }
    if (generation != _generation || !_enabled) return const [];
    final radios = await _radiosOf(seeds.keys);
    if (generation != _generation || !_enabled) return const [];
    return assembleQueue(
      taste: taste,
      scored: scoreRadios(taste: taste, radios: radios, seedWeights: seeds),
      discovery: discovery ?? mixDiscovery,
      length: length,
      random: shuffle,
    );
  }

  /// A mood's queue: songs of YouTube Music's playlists for it, ordered by
  /// the user's taste (see [_fromPool]).
  Future<List<Map>> mood(Mood mood, {int length = 40, Random? random}) async {
    if (!_enabled) return const [];
    final generation = _generation;
    if (mood == Mood.mix) return mix(length: length, random: random);
    final pool = await _moodPool(mood);
    if (pool.isEmpty || generation != _generation || !_enabled) return const [];
    return _fromPool(pool, length: length, random: random ?? Random());
  }

  /// A queue for what a search asked for ("summer", "studying"): the pools of
  /// [moods] together, ordered as a single mood's is. Earlier moods carry more
  /// weight, and a song listed across several of the moods ranks higher.
  Future<List<Map>> blend(
    List<Mood> moods, {
    int length = 40,
    Random? random,
  }) async {
    if (!_enabled) return const [];
    final generation = _generation;
    final wanted = <Mood>{
      for (final mood in moods)
        if (mood != Mood.mix) mood,
    }.toList();
    if (wanted.isEmpty) return mix(length: length, random: random);
    final pools = await Future.wait([
      for (final mood in wanted) _moodPool(mood),
    ]);
    if (generation != _generation || !_enabled) return const [];
    const moodWeights = <double>[1, 0.75, 0.55];
    final merged = <String, Map>{};
    for (var i = 0; i < pools.length; i++) {
      final weight = i < moodWeights.length ? moodWeights[i] : 0.5;
      final seenInMood = <String>{};
      for (final song in pools[i]) {
        final id = song['ytid']?.toString() ?? '';
        if (id.isEmpty) continue;
        final seen = merged[id];
        final weightedCount = (song['n'] as num? ?? 1).toDouble() * weight;
        final isNewMood = seenInMood.add(id);
        merged[id] = seen == null
            ? {...song, 'n': weightedCount, 'moodHits': 1}
            : {
                ...seen,
                'n': (seen['n'] as num? ?? 0).toDouble() + weightedCount,
                'moodHits':
                    (seen['moodHits'] as num? ?? 1).toInt() +
                    (isNewMood ? 1 : 0),
              };
      }
    }
    if (merged.isEmpty) return const [];
    return _fromPool(
      merged.values.toList(),
      length: length,
      random: random ?? Random(),
    );
  }

  /// Starts the [blend] of [moods] playing, titled [title].
  Future<bool> playBlend(
    List<Mood> moods, {
    required String title,
    int? playbackRequest,
  }) async {
    if (!_enabled) return false;
    final request = playbackRequest ?? audioHandler.beginPlaybackRequest();
    final songs = await blend(moods);
    if (!_enabled || songs.isEmpty) return false;
    return audioHandler.playRequestedPlaylist(request, {
      'title': title,
      'list': songs,
    });
  }

  /// Starts a mix around [artist] using its YouTube Music top songs (falling
  /// back to [fallbackSongs]), shaped by the user's taste.
  Future<bool> playArtistMix(
    Map artist, {
    List<Map> fallbackSongs = const [],
    required String title,
    int? playbackRequest,
  }) async {
    if (!_enabled) return false;
    final request = playbackRequest ?? audioHandler.beginPlaybackRequest();
    final generation = _generation;
    final seeds = <Map>[];
    final seen = <String>{};

    void addSeed(Map song) {
      final id = song['ytid']?.toString() ?? '';
      if (id.isNotEmpty && seen.add(id)) seeds.add(song);
    }

    final artistId = artist['ytid']?.toString().trim() ?? '';
    if (artistId.startsWith('UC')) {
      try {
        final profile = await getArtistProfile(artistId);
        if (!_enabled || generation != _generation) return false;
        final topSongs = profile?['topSongs'];
        if (topSongs is List) {
          for (final entry in topSongs.whereType<Map>()) {
            if (entry['song'] case final Map song) addSeed(song);
          }
        }
      } catch (e, stackTrace) {
        logger.log(
          'Artist mix profile lookup failed for $artistId',
          error: e,
          stackTrace: stackTrace,
        );
      }
    }
    for (final song in fallbackSongs) {
      addSeed(song);
    }
    if (seeds.isEmpty || !_enabled || generation != _generation) return false;
    return playRadio(seeds, title: title, playbackRequest: request);
  }

  /// Starts a dynamic mix for any free-form search query: pools tracks from
  /// matching YouTube Music [playlistIds] and local Zenify playlists
  /// ([extraPlaylistSongs]) ranked by the user's taste, falling back to a
  /// radio seeded from [fallbackSongs] when playlists yield too few official
  /// music tracks.
  Future<bool> playQueryMix({
    required List<String> playlistIds,
    List<List<Map>> extraPlaylistSongs = const [],
    List<Map> fallbackSongs = const [],
    required String title,
    int? playbackRequest,
  }) async {
    if (!_enabled) return false;
    final request = playbackRequest ?? audioHandler.beginPlaybackRequest();
    final generation = _generation;
    final ids = playlistIds.where((id) => id.isNotEmpty).take(5).toList();
    if (ids.isNotEmpty || extraPlaylistSongs.isNotEmpty) {
      final onlineLists = ids.isEmpty
          ? const <List<Map>>[]
          : await _run(_playlistsListsTask(ids, country))
                .catchError((Object error, StackTrace stackTrace) {
                  if (error is! MoodsCancelled) {
                    logger.log(
                      'Query mix playlists failed for $title',
                      error: error,
                      stackTrace: stackTrace,
                    );
                  }
                  return const <List<Map>>[];
                });
      if (!_enabled || generation != _generation) return false;
      final pool = _aggregatePlaylistLists([
        ...onlineLists,
        ...extraPlaylistSongs,
      ]);
      if (pool.length >= 8 || (pool.isNotEmpty && fallbackSongs.isEmpty)) {
        final songs = await _fromPool(pool, length: 40, random: Random());
        if (!_enabled || generation != _generation) return false;
        if (songs.isNotEmpty) {
          return audioHandler.playRequestedPlaylist(request, {
            'title': title,
            'list': songs,
          });
        }
      }
    }
    if (fallbackSongs.isEmpty || !_enabled || generation != _generation) {
      return false;
    }
    return playRadio(fallbackSongs, title: title, playbackRequest: request);
  }

  /// Only songs of [pool] make it, so the vibe holds: a song listed by more
  /// of the mood's playlists is more central to it, an artist the user
  /// listens to ranks higher, and so does a song YouTube Music plays after
  /// the user's own songs of the mood.
  Future<List<Map>> _fromPool(
    List<Map> pool, {
    required int length,
    required Random random,
    Discovery? discovery,
  }) async {
    if (!_enabled) return const [];
    final generation = _generation;
    final taste = this.taste();
    final styleArtists = _styleArtists();
    if (generation != _generation || !_enabled) return const [];
    final ids = {for (final song in pool) song['ytid'].toString()};
    final artists = {for (final song in pool) artistKey(song['artist'])};

    final seeds = <String, double>{
      for (final seed
          in taste.seeds
              .where(
                (s) =>
                    ids.contains(s.song['ytid']?.toString()) ||
                    artists.contains(artistKey(s.song['artist'])),
              )
              .take(6))
        seed.song['ytid'].toString(): seed.weight,
    };
    final radios = await _radiosOf(seeds.keys);
    if (generation != _generation || !_enabled) return const [];
    final similar = scoreRadios(
      taste: taste,
      radios: radios,
      seedWeights: seeds,
      accept: (song) => ids.contains(song['ytid']?.toString()),
    );
    final scored = <String, ({Map song, double score})>{
      for (final song in pool)
        song['ytid'].toString(): (
          song: song,
          score:
              0.25 * min((song['n'] as num? ?? 1).toDouble(), 4) +
              0.2 * max(0, (song['moodHits'] as num? ?? 1).toInt() - 1) +
              taste.affinity(song) +
              0.5 * (similar[song['ytid'].toString()]?.score ?? 0) +
              // A lean towards the chosen style, not a filter.
              (styleArtists?.contains(artistKey(song['artist'])) == true
                  ? 0.4
                  : 0),
        ),
    };
    return assembleQueue(
      taste: taste,
      scored: scored,
      discovery: discovery ?? mixDiscovery,
      length: length,
      perArtist: 2,
      random: random,
    );
  }

  /// Starts [mood] playing. The queue keeps going on its own after it.
  Future<bool> play(Mood mood, {int? playbackRequest}) async {
    if (!_enabled) return false;
    final request = playbackRequest ?? audioHandler.beginPlaybackRequest();
    final songs = await this.mood(mood);
    if (!_enabled || songs.isEmpty) return false;
    return audioHandler.playRequestedPlaylist(request, {
      'title': moodLabel(_l10n, mood),
      'list': songs,
    });
  }

  /// Starts a radio from [seeds], as YouTube Music would after them but
  /// shaped like the Mix: the user's discovery, artists spaced out, a queue
  /// that never runs out. An artist's radio passes its top songs, in order,
  /// and lets [perArtist] be higher so the artist comes up more.
  ///
  /// YouTube Music has no radio for what isn't music (rain, a talk): then
  /// the first seed plays and the automatic picker follows it, as it
  /// follows anything.
  Future<bool> playRadio(
    List<Map> seeds, {
    required String title,
    int? playbackRequest,
    int perArtist = 3,
  }) async {
    if (!_online || seeds.isEmpty) return false;
    final request = playbackRequest ?? audioHandler.beginPlaybackRequest();
    final generation = _generation;
    final songs = seeds.where(_isSong).take(4).toList();
    final weights = {
      for (final (i, song) in songs.indexed)
        song['ytid'].toString(): 1.0 - i * 0.15,
    };
    final taste = this.taste();
    final radios = await _radiosOf(weights.keys);
    if (!_online || generation != _generation) return false;
    final queue = assembleQueue(
      taste: taste,
      scored: scoreRadios(taste: taste, radios: radios, seedWeights: weights),
      length: 50,
      perArtist: perArtist,
    );
    if (!_online || generation != _generation) return false;
    return audioHandler.playRequestedPlaylist(request, {
      'title': title,
      'list': queue.isEmpty ? [seeds.first] : queue,
    });
  }

  /// Up to 8 of the strongest seeds, at most 2 per artist, plus 3 from
  /// further down for variety.
  Map<String, double> _pickSeeds(
    Taste taste,
    Random random, {
    Set<String>? preferredArtists,
  }) {
    final candidates = preferredArtists == null || preferredArtists.isEmpty
        ? taste.seeds
        : [
            ...taste.seeds.where(
              (s) => preferredArtists.contains(artistKey(s.song['artist'])),
            ),
            ...taste.seeds.where(
              (s) => !preferredArtists.contains(artistKey(s.song['artist'])),
            ),
          ];
    final picked = <String, double>{};
    final perArtist = <String, int>{};
    final rest = <({Map song, double weight})>[];
    for (final seed in candidates.take(40)) {
      final key = artistKey(seed.song['artist']);
      if (picked.length < 8 && (perArtist[key] ?? 0) < 2) {
        perArtist[key] = (perArtist[key] ?? 0) + 1;
        picked[seed.song['ytid'].toString()] = seed.weight;
      } else {
        rest.add(seed);
      }
    }
    rest.shuffle(random);
    for (final seed in rest.take(3)) {
      picked[seed.song['ytid'].toString()] = seed.weight;
    }
    return picked;
  }

  Future<Map<String, List<Map>>> _radiosOf(Iterable<String> ids) async {
    final list = ids.toList();
    final generation = _generation;
    final radios = await _inBatches(
      list,
      (id) => generation == _generation && _online
          ? radio(id)
          : Future.value(<Map>[]),
    );
    return {
      for (var i = 0; i < list.length; i++)
        if (radios[i].isNotEmpty) list[i]: radios[i],
    };
  }

  // ---------------------------------------------------------------------
  // YouTube Music catalog: moods, genres and charts.

  /// YouTube Music's moods and genres. Their params expire, so they are read
  /// again at most once a session.
  Future<List<MusicMood>>? _catalog;
  Future<List<MusicMood>> _moods() {
    // Only a missing catalog starts a reading: one created next to a
    // catalog already in hand would re-read it for nobody, and its
    // error would have no owner.
    final cached = _catalog;
    if (cached != null) return cached;
    final generation = _generation;
    final region = country;
    final reader = _catalogReader;
    final reading = reader != null ? reader() : _run(_moodsTask(region));
    return _catalog = reading
        .then((moods) {
          // The catalog is never really empty: an empty answer is a
          // request that failed without saying so, and keeping it
          // would hold every mood empty for the rest of the session.
          if (moods.isEmpty) {
            throw StateError('YouTube Music returned no moods');
          }
          return moods;
        })
        .catchError((Object error) {
          if (generation == _generation) _catalog = null;
          throw error;
        });
  }

  static const _poolDays = 3;

  /// The songs of YouTube Music's playlists for [mood], each with how many
  /// of those playlists list it (`n`). Cached for a few days.
  Future<List<Map>> _moodPool(Mood mood) =>
      _cachedPool('moods:pool:${mood.name}', mood.youtubeTitle!, genre: false);

  Future<List<Map>> _cachedPool(
    String key,
    String title, {
    required bool genre,
    int playlists = 10,
  }) async {
    final generation = _generation;
    final cached = _cache.get(key);
    // A fresh pool with no songs is an error an older build cached as
    // an answer: it reads as absent, so the pool is asked for again
    // instead of the mood standing empty until it expires.
    if (cached is Map &&
        _fresh(cached, const Duration(days: _poolDays)) &&
        _maps(cached['songs']).isNotEmpty) {
      return _maps(cached['songs']);
    }
    try {
      final moods = await _moods();
      final entry = moods.firstWhere(
        (m) => m.isGenre == genre && m.title == title,
      );
      final params = entry.params;
      final region = country;
      if (generation != _generation || !_enabled) return const [];
      final (:songs, :complete) = await _run(
        _poolTask(params, region, playlists),
      );
      final pool = songs;
      if (generation != _generation || !_enabled) return const [];
      // A pool missing some playlists would stay for days: ask again soon.
      if (pool.isNotEmpty && complete) {
        await _cache.put(key, {
          'at': DateTime.now().toIso8601String(),
          'songs': pool,
        });
      }
      // Nothing read is not a mood with no songs: the stale pool, when
      // there is one, still plays.
      if (pool.isEmpty && cached is Map) return _maps(cached['songs']);
      return pool;
    } catch (e, stackTrace) {
      if (e is MoodsCancelled || generation != _generation) return const [];
      logger.log('Moods pool failed: $title', error: e, stackTrace: stackTrace);
      return cached is Map ? _maps(cached['songs']) : const [];
    }
  }

  /// The genres the user listens to, strongest first. Each genre's artists
  /// come from three of its YouTube Music playlists, read once a week.
  Future<List<DetectedGenre>> detectedGenres() async {
    if (!_enabled) return const [];
    return _detectedFrom(await _genreArtists());
  }

  /// The genres of [genres] the user actually listens to, strongest first.
  List<DetectedGenre> _detectedFrom(List<Map> genres) {
    final taste = this.taste();
    final detected = <DetectedGenre>[];
    for (final genre in genres) {
      final artists = genre['artists'];
      final matched =
          (artists is List ? artists : const [])
              .map((e) => e.toString())
              .where(taste.artists.containsKey)
              .toList()
            ..sort((a, b) => taste.artists[b]!.compareTo(taste.artists[a]!));
      final score = matched.fold<double>(
        0,
        (sum, a) => sum + taste.artists[a]!,
      );
      if (matched.length >= 2 && score >= 0.5) {
        detected.add((
          title: genre['title']?.toString() ?? '',
          label: genre['label']?.toString() ?? '',
          score: score,
          artists: matched,
        ));
      }
    }
    return detected..sort((a, b) => b.score.compareTo(a.score));
  }

  static const _genresKey = 'moods:genres';

  /// Entries of the genres page that gather any style.
  static const _notGenres = {
    'Decades',
    'Family',
    'Seasonal',
    'Soundtracks & musicals',
  };

  /// A reading in progress, shared by whoever asks meanwhile: each one is
  /// about a hundred requests.
  Future<List<Map>>? _readingGenres;

  Future<List<Map>> _genreArtists() {
    final cached = _cache.get(_genresKey);
    if (!_enabled)
      return Future.value(cached is Map ? _maps(cached['genres']) : const []);
    final generation = _generation;
    if (_genresFresh) {
      return Future.value(_maps((cached as Map)['genres']));
    }
    final reading = _readingGenres ??= _readGenres(cached).whenComplete(() {
      if (generation == _generation) _readingGenres = null;
    });
    // A stale cache still names the genres: opening a saved genre
    // playlist must not wait for the weekly re-reading (about a hundred
    // requests), which runs in the background instead. Only a cache in
    // another language, or none at all, is waited for.
    if (cached is Map &&
        cached['language'] == languageSetting.languageCode &&
        _maps(cached['genres']).isNotEmpty) {
      unawaited(reading.catchError((Object _) => const <Map>[]));
      return Future.value(_maps(cached['genres']));
    }
    return reading;
  }

  Future<List<Map>> _readGenres(Object? cached) async {
    final generation = _generation;
    try {
      final region = country;
      final language = languageSetting.languageCode;
      // About a hundred requests, each on its own deadline, and no
      // deadline on the reading as a whole (see [readingTimeout]).
      final reader = _genreReader;
      final reading = reader != null
          ? await reader()
          : await _run(_genresTask(region, language), weeklyGenres: true);
      if (generation != _generation || !_enabled) return const [];
      final merged = mergeGenreReading(
        fresh: reading.genres,
        failed: reading.failed,
        cached: cached is Map && cached['language'] == language
            ? _maps(cached['genres'])
            : const [],
      );
      if (merged.genres.isNotEmpty) {
        await _cache.put(_genresKey, {
          'at': DateTime.now().toIso8601String(),
          'language': language,
          'complete': merged.complete,
          'genres': merged.genres,
        });
        return merged.genres;
      }
      // A reading that found nothing does not replace the cached one.
      return cached is Map ? _maps(cached['genres']) : const [];
    } catch (e, stackTrace) {
      if (e is MoodsCancelled || generation != _generation) return const [];
      logger.log('Moods genres failed', error: e, stackTrace: stackTrace);
      return cached is Map ? _maps(cached['genres']) : const [];
    }
  }

  Future<List<Map>> _chartSongs([String chart = 'ZZ']) async {
    final key = 'moods:chart:$chart';
    final generation = _generation;
    final cached = _cache.get(key);
    // As with the pools: a fresh chart with no songs is a cached
    // error, not a chart, and is read again instead of served.
    if (cached is Map &&
        _fresh(cached, const Duration(hours: 12)) &&
        _maps(cached['songs']).isNotEmpty) {
      return _maps(cached['songs']);
    }
    try {
      if (!_enabled) return cached is Map ? _maps(cached['songs']) : const [];
      final reader = _chartReader;
      final songs = reader != null
          ? await reader(chart)
          : await _run(_chartTask(chart));
      if (generation != _generation || !_enabled) return const [];
      if (songs.isNotEmpty) {
        await _cache.put(key, {
          'at': DateTime.now().toIso8601String(),
          'songs': songs,
        });
        return songs;
      }
      return cached is Map ? _maps(cached['songs']) : const [];
    } catch (e, stackTrace) {
      if (e is MoodsCancelled || generation != _generation) return const [];
      logger.log('Moods chart failed', error: e, stackTrace: stackTrace);
      return cached is Map ? _maps(cached['songs']) : const [];
    }
  }

  // ---------------------------------------------------------------------
  // Zenify's own playlists.

  static const _playlistPrefix = 'zenify:';

  static bool isZenifyPlaylist(Object? id) =>
      id?.toString().startsWith(_playlistPrefix) ?? false;

  /// The automatic playlists that always exist, in Home order; the genre
  /// ones sit after the most played when they are known.
  List<String> _corePlaylistIds({List<String> genreIds = const []}) => [
    '${_playlistPrefix}daily',
    '${_playlistPrefix}moment',
    '${_playlistPrefix}new',
    '${_playlistPrefix}discoveries',
    '${_playlistPrefix}most-played',
    ...genreIds,
    for (final month in _addictionMonths())
      '${_playlistPrefix}addictions:$month',
    '${_playlistPrefix}top:ZZ',
    if (country case final c? when c != 'ZZ') '${_playlistPrefix}top:$c',
  ];

  /// The playlists Zenify makes for the user right now, each refreshed on
  /// its own schedule. One that can't be refreshed keeps its last songs; one
  /// that was never made is left out. Each one comes as soon as it is
  /// ready: the first ones of a day take a few seconds each.
  Stream<List<Map>> playlists() async* {
    if (!_enabled) return;
    final generation = _generation;
    bool active() => _enabled && generation == _generation;
    final ids = _corePlaylistIds(
      genreIds: [
        for (final genre in (await _detectedGenresIfReady()).take(2))
          '${_playlistPrefix}genre:${genre.title}',
      ],
    );
    if (!active()) return;
    // What is current shows at once; the rest is made once the app has
    // opened, so the first playlists of a day don't compete with it.
    final made = <String, Map>{};
    final stale = <String>[];
    for (final id in ids) {
      final current = _currentPlaylist(id);
      current == null ? stale.add(id) : made[id] = current;
    }
    List<Map> inOrder() => [for (final id in ids) ?made[id]];
    if (made.isNotEmpty) yield inOrder();
    if (stale.isNotEmpty) {
      await Future<void>.delayed(const Duration(seconds: 4));
      for (final id in stale) {
        if (!active()) return;
        final playlist = await this.playlist(id);
        if (!active()) return;
        if (playlist == null) continue;
        made[id] = playlist;
        yield inOrder();
      }
    }
    // Last, and in the background: genres are read again once a week.
    if (active() && !_genresFresh) {
      unawaited(detectedGenres().catchError((Object _) => <DetectedGenre>[]));
    }
  }

  bool get _genresFresh {
    final cached = _cache.get(_genresKey);
    // A complete reading stands for the week; one still missing a
    // genre only for a day, so the gap is retried tomorrow. Entries
    // kept before incomplete readings were cached have no flag and
    // are complete ones.
    // A fresh reading with no genres at all is a cached error, not a
    // reading: it never stands, however young it is.
    return cached is Map &&
        cached['language'] == languageSetting.languageCode &&
        _maps(cached['genres']).isNotEmpty &&
        _fresh(cached, Duration(days: cached['complete'] == false ? 1 : 7));
  }

  /// The detected genres when they are already known, without reading them.
  Future<List<DetectedGenre>> _detectedGenresIfReady() async =>
      _genresFresh ? detectedGenres() : const [];

  /// Zenify automatic playlists searchable by title in the user's current
  /// language: always includes the core automatic playlists (reusing cached
  /// songs/covers when present, or generating on open) plus any cached genre
  /// and addiction playlists.
  List<Map> cachedPlaylists({bool Function(String)? matchesTitle}) {
    if (!_enabled) return const [];
    final coreIds = _corePlaylistIds().toSet();
    final hasCache = Hive.isBoxOpen('cache');
    final result = <Map>[];

    void add(String id, {required bool core}) {
      final title = _titleOf(id);
      if (matchesTitle?.call(title) == false) return;
      final cached = hasCache ? _cachedAutomaticPlaylist(id) : null;
      if (cached != null) {
        final playlist = _playlistMap(cached);
        if ((playlist['list'] as List).isNotEmpty) {
          result.add({...playlist, 'title': title});
          return;
        }
      }
      if (core) {
        result.add({
          'ytid': id,
          'title': title,
          'source': 'zenify',
          'list': [],
        });
      }
    }

    for (final id in coreIds) {
      add(id, core: true);
    }
    if (hasCache) {
      const prefix = 'moods:playlist:$_playlistPrefix';
      for (final key in _cache.keys.whereType<String>()) {
        if (!key.startsWith(prefix)) continue;
        final id = key.substring('moods:playlist:'.length);
        if (!coreIds.contains(id)) add(id, core: false);
      }
    }
    return result;
  }

  /// What the library shows for a saved playlist without waiting: its last
  /// songs, or just its title when this device never made it (after a
  /// restore or a sync). Opening it makes it.
  Map cachedPlaylist(String id) {
    final cached = _cachedAutomaticPlaylist(id);
    if (cached != null) return _playlistMap(cached);
    return {'ytid': id, 'title': _titleOf(id), 'source': 'zenify', 'list': []};
  }

  String _titleOf(String id) {
    final l10n = _l10n;
    final kind = id.substring(_playlistPrefix.length);
    if (kind.startsWith('genre:')) return kind.substring('genre:'.length);
    if (kind.startsWith('top:')) {
      return kind == 'top:ZZ' ? l10n.zenifyTopGlobal : l10n.zenifyTopCountry;
    }
    if (kind.startsWith('addictions:')) {
      final date = DateTime.tryParse('${kind.substring(11)}-01');
      return date == null
          ? l10n.zenifyMostPlayed
          : l10n.zenifyAddictions(
              DateFormat.MMMM(languageSetting.toString()).format(date),
            );
    }
    return switch (kind) {
      'daily' => l10n.zenifyDaily,
      'moment' => momentTitle(l10n, DateTime.now()),
      'new' => l10n.zenifyNewForYou,
      'discoveries' => l10n.zenifyDiscoveries,
      _ => l10n.zenifyMostPlayed,
    };
  }

  Map? _cachedAutomaticPlaylist(String id) {
    final cached = _cache.get('moods:playlist:$id');
    return cached is Map && cached['algorithm'] == _playlistAlgorithmVersion
        ? cached
        : null;
  }

  /// A Zenify playlist from its cache while it is current, else null.
  Map? _currentPlaylist(String id) {
    final cached = _cachedAutomaticPlaylist(id);
    if (cached != null &&
        cached['language'] == languageSetting.languageCode &&
        (cached['tuning'] ?? _defaultTuning) == _tuning &&
        (DateTime.tryParse('${cached['until']}')?.isAfter(DateTime.now()) ??
            false)) {
      return _playlistMap(cached);
    }
    return null;
  }

  /// One Zenify playlist by id, from its cache while it is current.
  Future<Map?> playlist(String id) async {
    if (!isZenifyPlaylist(id)) return null;
    final generation = _generation;
    if (_currentPlaylist(id) case final current?) return current;
    final cacheKey = 'moods:playlist:$id';
    final cached = _cachedAutomaticPlaylist(id);
    if (!_enabled) return cached == null ? null : _playlistMap(cached);
    final language = languageSetting.languageCode;
    // Read before making it, like the language: a tuning change while
    // it is being made must not save the old tuning's playlist as the
    // new one's, or it would be kept instead of remade.
    final tuning = _tuning;
    final now = DateTime.now();
    try {
      final made = await _make(id.substring(_playlistPrefix.length), now);
      if (!_enabled || generation != _generation) return null;
      if (made == null || (made['list'] as List).length < 8) {
        return cached == null ? null : _playlistMap(cached);
      }
      final stored = {
        ...made,
        'ytid': id,
        'language': language,
        'algorithm': _playlistAlgorithmVersion,
        'tuning': tuning,
      };
      await _cache.put(cacheKey, stored);
      return _playlistMap(stored);
    } catch (e, stackTrace) {
      if (e is MoodsCancelled || generation != _generation) return null;
      logger.log(
        'Zenify playlist $id failed',
        error: e,
        stackTrace: stackTrace,
      );
      return cached == null ? null : _playlistMap(cached);
    }
  }

  Map _playlistMap(Map stored) {
    final songs = _maps(stored['list']);
    // Recap songs may carry an empty artwork.
    final covers = {
      for (final song in songs.take(12))
        if (song['image'] case final String image when image.isNotEmpty) image,
    }.take(4).toList();
    return {
      ...stored,
      'list': songs,
      'source': 'zenify',
      'image': covers.firstOrNull,
      'covers': covers,
    };
  }

  Future<Map?> _make(String kind, DateTime now) async {
    final l10n = _l10n;
    final tomorrow = DateTime(now.year, now.month, now.day + 1);
    final daySeed = now.year * 10000 + now.month * 100 + now.day;
    Map made(
      String title,
      String description,
      List<Map> list,
      DateTime until,
    ) => {
      'title': title,
      'description': description,
      'list': list,
      'until': until.toIso8601String(),
    };

    switch (kind) {
      case 'daily':
        return made(
          l10n.zenifyDaily,
          l10n.zenifyChangesDaily,
          await mix(length: 50, random: Random(daySeed)),
          tomorrow,
        );
      case 'moment':
        final slot = now.hour ~/ 4;
        final start = DateTime(now.year, now.month, now.day, slot * 4);
        final mood = momentMood(slot, now.weekday);
        return made(
          momentTitle(l10n, now),
          l10n.zenifyChangesEvery4Hours,
          await this.mood(mood, random: Random(daySeed * 10 + slot)),
          start.add(const Duration(hours: 4)),
        );
      case 'new':
        return made(
          l10n.zenifyNewForYou,
          l10n.zenifyNewForYouDescription,
          await mix(discovery: Discovery.onlyNew, random: Random(daySeed + 1)),
          tomorrow,
        );
      case 'discoveries':
        return made(
          l10n.zenifyDiscoveries,
          l10n.zenifyDiscoveriesDescription,
          _discoveries(),
          tomorrow,
        );
      case 'most-played':
        return made(
          l10n.zenifyMostPlayed,
          l10n.zenifyMostPlayedDescription,
          _mostPlayed(),
          tomorrow,
        );
    }
    if (kind.startsWith('genre:')) {
      final title = kind.substring('genre:'.length);
      final genres = await _genreArtists();
      final genre = genres.firstWhere(
        (g) => g['title'] == title,
        orElse: () => {'title': title, 'label': title},
      );
      final pool = await _cachedPool(
        'moods:genre:$title',
        title,
        genre: true,
        playlists: 8,
      );
      return made(
        genre['label'].toString(),
        l10n.zenifyChangesDaily,
        await _fromPool(pool, length: 40, random: Random(daySeed + 2)),
        tomorrow,
      );
    }
    if (kind.startsWith('addictions:')) {
      final month = kind.substring('addictions:'.length);
      final songs = listeningStatsService.monthTopSongs(month, limit: 30);
      final date = DateTime.tryParse('$month-01');
      if (date == null) return null;
      return made(
        l10n.zenifyAddictions(
          DateFormat.MMMM(languageSetting.toString()).format(date),
        ),
        l10n.zenifyAddictionsDescription,
        songs.where(_isSong).toList(),
        now.add(const Duration(days: 30)),
      );
    }
    if (kind.startsWith('top:')) {
      final chart = kind.substring('top:'.length);
      final songs = await _chartSongs(chart);
      return made(
        chart == 'ZZ' ? l10n.zenifyTopGlobal : l10n.zenifyTopCountry,
        l10n.zenifyTopDescription,
        songs,
        now.add(const Duration(hours: 12)),
      );
    }
    return null;
  }

  /// Late night winds down, mornings wake up, Friday and Saturday nights
  /// party.
  @visibleForTesting
  static Mood momentMood(int slot, int weekday) {
    final nightOut = weekday == DateTime.friday || weekday == DateTime.saturday;
    return switch (slot) {
      0 => Mood.sleep,
      1 => Mood.chill,
      2 => Mood.energize,
      3 => weekday <= DateTime.friday ? Mood.focus : Mood.feelGood,
      4 => nightOut ? Mood.feelGood : Mood.commute,
      _ => nightOut ? Mood.party : Mood.chill,
    };
  }

  /// Songs first heard in the last two weeks: played lately and in no
  /// earlier recap month.
  List<Map> _discoveries() {
    final months = _recapMonths();
    final older = <String>{
      for (final month in months.skip(1))
        for (final id in month.keys) id.toString(),
    };
    final cutoff = DateTime.now().subtract(const Duration(days: 14));
    final current = months.isEmpty ? const <Map>[] : months.first.values;
    final fromRecap = [
      for (final entry in current.whereType<Map>())
        if (!older.contains(entry['ytid']?.toString()) &&
            (DateTime.tryParse('${entry['lastPlayed']}')?.isAfter(cutoff) ??
                false))
          entry,
    ]..sort((a, b) => '${b['lastPlayed']}'.compareTo('${a['lastPlayed']}'));
    final ids = <String>{};
    return [
      for (final song in [
        ...fromRecap,
        ...userRecentlyPlayed.value.whereType<Map>(),
      ])
        if (!older.contains(song['ytid']?.toString()) &&
            _isSong(song) &&
            ids.add(song['ytid'].toString()))
          song,
    ].take(50).toList();
  }

  /// The most played songs of the last month or so.
  List<Map> _mostPlayed() {
    final months = _recapMonths().take(2).toList();
    final seconds = <String, double>{};
    final songs = <String, Map>{};
    for (var i = 0; i < months.length; i++) {
      for (final entry in months[i].values.whereType<Map>()) {
        final id = entry['ytid']?.toString() ?? '';
        if (id.isEmpty || !_isSong(entry)) continue;
        seconds[id] =
            (seconds[id] ?? 0) + (entry['seconds'] as num? ?? 0) / (i + 1);
        songs[id] = entry;
      }
    }
    final ranked = seconds.keys.toList()
      ..sort((a, b) => seconds[b]!.compareTo(seconds[a]!));
    return [for (final id in ranked.take(50)) songs[id]!];
  }

  /// Up to three previous recap months with enough songs to be a playlist.
  List<String> _addictionMonths() {
    final keys = listeningStatsService.availableMonthKeys.toList()
      ..sort((a, b) => b.compareTo(a));
    final now = DateTime.now();
    final current = listeningStatsMonthKey(now);
    return keys
        .where(
          (k) =>
              k != current &&
              listeningStatsService.monthTopSongs(k, limit: 30).length >= 10,
        )
        .take(3)
        .toList();
  }

  /// Drops what the Moods would play from the cache, e.g. when they are
  /// turned off.
  Future<void> clearCache() async {
    _cancelPending();
    _notSongs.clear();
    final keys = _cache.keys.where((k) => k.toString().startsWith('moods:'));
    await _cache.deleteAll(keys.toList());
  }

  // ---------------------------------------------------------------------

  static bool _fresh(Map cached, Duration validity) {
    final at = DateTime.tryParse('${cached['at']}');
    return at != null && DateTime.now().difference(at) < validity;
  }

  static List<Map> _maps(Object? raw) =>
      raw is List ? raw.whereType<Map>().toList() : const [];

  /// Runs [task] on [items] a few at a time, keeping their order.
  static Future<List<R>> _inBatches<T, R>(
    List<T> items,
    Future<R> Function(T item) task, {
    int batch = 4,
  }) async {
    final results = <R>[];
    for (var i = 0; i < items.length; i += batch) {
      results.addAll(await Future.wait(items.skip(i).take(batch).map(task)));
    }
    return results;
  }
}

typedef _Task<T> = Future<T> Function(MusicClient music);

/// How long one catalog request may take, headers and body together.
const _requestDeadline = Duration(seconds: 15);

/// A top-level factory keeps the worker closure free of service state.
Future<T> Function() _musicTask<T>(_Task<T> task) => () async {
  final client = YoutubeHttpClient(
    MoodsRequestDeadlineClient(http.Client(), _requestDeadline),
  );
  try {
    return await task(MusicClient(client));
  } finally {
    client.close();
  }
};

/// Gives each request its own deadline, on top of the reading's: a
/// request that never answers fails on its own, and the rest of the
/// reading keeps what it already got.
@visibleForTesting
class MoodsRequestDeadlineClient extends http.BaseClient {
  MoodsRequestDeadlineClient(this._inner, this._deadline);

  final http.Client _inner;
  final Duration _deadline;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final stopwatch = Stopwatch()..start();
    final response = await _inner.send(request).timeout(_deadline);
    final remaining = _deadline - stopwatch.elapsed;
    if (remaining <= Duration.zero) {
      unawaited(response.stream.drain<void>().catchError((Object _) {}));
      throw TimeoutException('Moods request timed out', _deadline);
    }
    return http.StreamedResponse(
      _withDeadline(response.stream, remaining),
      response.statusCode,
      contentLength: response.contentLength,
      request: response.request,
      headers: response.headers,
      isRedirect: response.isRedirect,
      persistentConnection: response.persistentConnection,
      reasonPhrase: response.reasonPhrase,
    );
  }

  Stream<List<int>> _withDeadline(
    Stream<List<int>> source,
    Duration remaining,
  ) {
    late final StreamController<List<int>> controller;
    StreamSubscription<List<int>>? subscription;
    Timer? timer;
    controller = StreamController<List<int>>(
      onListen: () {
        timer = Timer(remaining, () {
          controller.addError(
            TimeoutException('Moods request timed out', _deadline),
          );
          unawaited(subscription?.cancel());
          unawaited(controller.close());
        });
        subscription = source.listen(
          controller.add,
          onError: (Object error, StackTrace stackTrace) {
            timer?.cancel();
            controller.addError(error, stackTrace);
            unawaited(controller.close());
          },
          onDone: () {
            timer?.cancel();
            unawaited(controller.close());
          },
        );
      },
      onPause: () => subscription?.pause(),
      onResume: () => subscription?.resume(),
      onCancel: () async {
        timer?.cancel();
        await subscription?.cancel();
      },
    );
    return controller.stream;
  }

  @override
  void close() => _inner.close();
}

/// A track's radio, and whether YouTube Music lists the track itself as
/// music: when it doesn't, its radio would be more of it.
_Task<({bool seedIsSong, List<Map> songs})> _radioTask(
  String id,
  String? country,
) => (music) async {
  final tracks = await music.getRadio(id, country: country);
  final seed = tracks.firstOrNull;
  return (
    seedIsSong: seed == null || seed.video.id.value != id || _counts(seed),
    songs: _songsOf(tracks),
  );
};

_Task<List<MusicMood>> _moodsTask(String? country) =>
    (music) => music.getMoods(country: country);

_Task<({List<Map> songs, bool complete})> _poolTask(
  String params,
  String? country,
  int count,
) =>
    (music) => _fetchPool(music, params, country, count);

_Task<List<List<Map>>> _playlistsListsTask(List<String> ids, String? country) =>
    (music) => _fetchPlaylistsLists(music, ids, country);

_Task<({List<Map> genres, List<String> failed})> _genresTask(
  String? country,
  String language,
) =>
    (music) => _fetchGenres(music, country, language);

_Task<List<Map>> _chartTask(String chart) =>
    (music) => _fetchChart(music, chart);

/// The songs of [count] of the playlists YouTube Music curates for a mood
/// or genre ([params]), each with how many of them list it (`n`). One
/// playlist from each shelf in turn: shelves split a mood by style (chill
/// pop, muted jazz…), so the pool covers them all. `complete` is false when
/// some playlist could not be read.
Future<({List<Map> songs, bool complete})> _fetchPool(
  MusicClient music,
  String params,
  String? country,
  int count,
) async {
  final shelves = await music.getMoodPlaylists(params, country: country);
  if (shelves.isEmpty) {
    // A mood always has curated playlists: none listed is a failed
    // reading, and the caller falls back to its stale pool.
    throw StateError('YouTube Music returned no mood playlists');
  }
  final byShelf = <String?, List<MusicPlaylistSummary>>{};
  for (final playlist in shelves) {
    (byShelf[playlist.shelf] ??= []).add(playlist);
  }
  final chosen = <MusicPlaylistSummary>[];
  for (var round = 0; chosen.length < count; round++) {
    final before = chosen.length;
    for (final group in byShelf.values) {
      if (round < group.length && chosen.length < count) {
        chosen.add(group[round]);
      }
    }
    if (chosen.length == before) break;
  }
  var complete = true;
  final lists = await MoodsService._inBatches(chosen, (p) async {
    try {
      return _songsOf(await music.getPlaylistTracks(p.id, country: country));
    } catch (_) {
      complete = false;
      return <Map>[];
    }
  });
  return (songs: _aggregatePlaylistLists(lists), complete: complete);
}

/// Fetches official music tracks for each explicit YouTube playlist id in
/// [ids], keeping one list per playlist for deduplicated pooling.
Future<List<List<Map>>> _fetchPlaylistsLists(
  MusicClient music,
  List<String> ids,
  String? country,
) => MoodsService._inBatches(
  ids,
  (id) => music
      .getPlaylistTracks(id, country: country)
      .then(_songsOf)
      .catchError((Object _) => <Map>[]),
);

List<Map> _aggregatePlaylistLists(List<List<Map>> lists) {
  final songs = <String, Map>{};
  for (final list in lists) {
    final seenInPlaylist = <String>{};
    for (final song in list) {
      final id = song['ytid']?.toString() ?? '';
      if (id.isEmpty || !seenInPlaylist.add(id)) continue;
      final existing = songs[id];
      songs[id] = existing == null
          ? {...song, 'n': 1}
          : {...existing, 'n': (existing['n'] as int) + 1};
    }
  }
  return songs.values.toList();
}

/// Each genre (gathering entries left out) with its name in [language] and
/// the artists of three of its playlists. `failed` names the genres whose
/// playlists could not be read, so the caller can keep their cached
/// entries instead of dropping them for a week.
Future<({List<Map> genres, List<String> failed})> _fetchGenres(
  MusicClient music,
  String? country,
  String language,
) async {
  final genres = (await music.getMoods(country: country))
      .where((m) => m.isGenre && !MoodsService._notGenres.contains(m.title))
      .toList();
  if (genres.isEmpty) {
    throw StateError('YouTube Music returned no genres');
  }
  // The localized names are decoration: losing them keeps the English
  // titles instead of losing the whole reading.
  final labels = await music
      .getMoods(country: country, language: language)
      .then((moods) => {for (final m in moods) m.params: m.title})
      .catchError((Object _) => <String, String>{});
  final failed = <String>[];
  final artists = await MoodsService._inBatches(genres, (genre) async {
    try {
      final playlists = await music.getMoodPlaylists(
        genre.params,
        country: country,
      );
      if (playlists.isEmpty) {
        throw StateError('No playlists for genre ${genre.title}');
      }
      final keys = <String>{};
      for (final playlist in playlists.take(3)) {
        for (final track in await music.getPlaylistTracks(playlist.id)) {
          keys.add(artistKey(track.video.author));
        }
      }
      return keys..remove('');
    } catch (_) {
      failed.add(genre.title);
      return <String>{};
    }
  }, batch: 3);
  return (
    genres: [
      for (var i = 0; i < genres.length; i++)
        if (artists[i].isNotEmpty)
          {
            'title': genres[i].title,
            'label': labels[genres[i].params] ?? genres[i].title,
            'artists': artists[i].toList(),
          },
    ],
    failed: failed,
  );
}

/// The songs of the top 100 chart of [chart] (`ZZ` for global).
Future<List<Map>> _fetchChart(MusicClient music, String chart) async {
  final charts = await music.getCharts(country: chart);
  if (charts.isEmpty) {
    throw StateError('YouTube Music returned no charts');
  }
  final top = charts.firstWhere(
    (p) => p.title.toLowerCase().startsWith('top 100'),
    orElse: () => charts.first,
  );
  return _songsOf(await music.getPlaylistTracks(top.id));
}

/// Whether YouTube Music lists [track] as music: a release's audio or an
/// official video. That is the whole quality filter of the Moods.
bool _counts(MusicTrack track) =>
    track.type == MusicVideoType.song ||
    track.type == MusicVideoType.officialVideo;

/// YouTube Music tracks as song maps, only those it lists as music.
List<Map> _songsOf(List<MusicTrack> tracks) => [
  for (final track in tracks)
    if (_counts(track)) trackToSong(track),
];

/// A YouTube Music track as the song map the rest of the app plays.
Map<String, dynamic> trackToSong(MusicTrack track) {
  final video = track.video;
  final art = track.type == MusicVideoType.song ? track.thumbnailUrl : null;
  String? sized(int px) =>
      art?.replaceFirst(RegExp(r'=w\d+-h\d+'), '=w$px-h$px');
  final title = formatSongTitle(video.title);
  return {
    'ytid': video.id.value,
    'title': title.isEmpty ? video.title : title,
    'artist': video.author,
    if (track.artistId case final String id) ...{
      'artistId': id,
      if (track.type == MusicVideoType.song) 'creditedArtistId': id,
    },
    'image': sized(544) ?? video.thumbnails.standardResUrl,
    'lowResImage': sized(226) ?? video.thumbnails.lowResUrl,
    'highResImage': sized(1080) ?? video.thumbnails.maxResUrl,
    'duration': video.duration?.inSeconds,
    'isLive': false,
  };
}

String moodLabel(AppLocalizations l10n, Mood mood) => switch (mood) {
  Mood.mix => l10n.moodMix,
  Mood.feelGood => l10n.moodFeelGood,
  Mood.chill => l10n.moodChill,
  Mood.energize => l10n.moodEnergize,
  Mood.focus => l10n.moodFocus,
  Mood.party => l10n.moodParty,
  Mood.romance => l10n.moodRomance,
  Mood.sad => l10n.moodSad,
  Mood.workout => l10n.moodWorkout,
  Mood.commute => l10n.moodCommute,
  Mood.sleep => l10n.moodSleep,
};

/// "Sunday night", "Madrugada de domingo": the part of the day and the day.
String momentTitle(AppLocalizations l10n, DateTime now) {
  final part = switch (now.hour ~/ 4) {
    0 => l10n.momentLateNight,
    1 => l10n.momentDawn,
    2 => l10n.momentMorning,
    3 => l10n.momentAfternoon,
    4 => l10n.momentEvening,
    _ => l10n.momentNight,
  };
  final day = DateFormat.EEEE(languageSetting.toString()).format(now);
  return l10n.zenifyMoment(day, part);
}

final moodsService = MoodsService();
