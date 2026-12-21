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

import 'package:musify/services/moods/moods_service.dart' show Mood;
import 'package:musify/services/moods/taste.dart' show artistKey, foldAccents;

/// What a search says it wants to listen to, when it is no song, artist or
/// album: "verão", "música para treinar", "rainy day". It names the moods
/// whose playlists make the queue, so no mood is added: a season, a place or
/// an activity is a blend of the ones Zenify already has.
class SearchIntent {
  const SearchIntent({required this.label, required this.moods});

  /// The query as the user wrote it, to title the queue.
  final String label;

  /// One to [maxMoods] moods, the strongest first.
  final List<Mood> moods;

  static const maxMoods = 3;

  @override
  String toString() => 'SearchIntent($label, ${moods.map((m) => m.name)})';
}

/// What a dynamic search mix is built from.
enum SearchMixKind { mood, artist, song, query }

/// A personalized mix offered at the top of search results: from curated
/// moods, a matched artist, a matched song, or YouTube Music playlists and
/// tracks returned for any free-form query ("chuva noturna", "rock anos 80").
class SearchMix {
  const SearchMix({
    required this.kind,
    required this.title,
    this.subtitle,
    this.artwork,
    this.moods = const [],
    this.artist,
    this.songs = const [],
    this.playlistIds = const [],
    this.extraPlaylistSongs = const [],
    this.extraPlaylistIds = const [],
  });

  final SearchMixKind kind;

  /// Display title of the mix (the query, artist name or song title).
  final String title;

  /// Extra context for the card, e.g. the song's artist.
  final String? subtitle;

  /// Cover or avatar URL when the mix comes from an artist, song or playlist.
  final String? artwork;

  /// Curated moods when [kind] is [SearchMixKind.mood].
  final List<Mood> moods;

  /// Matched artist map when [kind] is [SearchMixKind.artist].
  final Map? artist;

  /// Seed songs when [kind] is [SearchMixKind.song], or fallbacks for
  /// [SearchMixKind.artist] and [SearchMixKind.query].
  final List<Map> songs;

  /// Online YouTube playlist ids when [kind] is [SearchMixKind.query].
  final List<String> playlistIds;

  /// Track lists from matching Zenify automatic playlists when [kind] is
  /// [SearchMixKind.query].
  final List<List<Map>> extraPlaylistSongs;

  /// Ids of matching Zenify automatic playlists included in
  /// [extraPlaylistSongs], for stable widget keys.
  final List<String> extraPlaylistIds;

  /// Stable widget key for this mix.
  String get cacheKey => switch (kind) {
    SearchMixKind.mood => 'mood:$title',
    SearchMixKind.artist =>
      'artist:${artist?['ytid'] ?? artist?['title'] ?? title}',
    SearchMixKind.song => 'song:${songs.firstOrNull?['ytid'] ?? title}',
    SearchMixKind.query =>
      'query:$title:${playlistIds.join(',')}:${extraPlaylistIds.join(',')}',
  };
}

/// Resolves the best mix to offer for [query] given the results already found
/// by the search page. Set [allowQueryMix] to true once online playlists have
/// arrived so a free-form query ("chuva noturna") waits for its playlists
/// instead of flashing prematurely. Set [awaitingResults] for the first
/// calculation, before the online results land: a phrase with a word that
/// only fills ("Cold Play") holds its mood back, since that word may be half
/// of an artist the online search is about to name, and a mood phrase said
/// outright ("Good Morning") holds back too, since it may be the exact
/// title of the song the online search is about to name.
SearchMix? resolveSearchMix({
  required String query,
  String? videoId,
  List<Map> artists = const [],
  List<Map> songs = const [],
  List<Map> playlists = const [],
  bool allowQueryMix = true,
  bool awaitingResults = false,
}) {
  final label = query.trim();
  if (label.isEmpty) return null;

  final onlineSongs = [
    for (final song in songs)
      if (_isOnlineSong(song)) song,
  ];

  if (videoId != null) {
    final track = onlineSongs.firstOrNull;
    if (track == null) return null;
    final title = _cleanText(track['title']) ?? label;
    final artist = _cleanText(track['artist']);
    return SearchMix(
      kind: SearchMixKind.song,
      title: title,
      subtitle: artist,
      artwork: _artworkOf(track),
      songs: [track],
    );
  }

  final queryTokens = _tokens(label);
  // A phrase that is exactly an artist or a song ("Cold Play" for Coldplay) is
  // that, not the mood a word of it names. One word keeps its mood.
  final intent =
      queryTokens.length >= 2 && _namesArtistOrSong(queryTokens, artists, songs)
      ? null
      : resolveSearchIntent(label);
  if (intent != null) {
    // A phrase with a filler word may still spell an artist the online
    // search is about to name ("Cold Play"), so its mood waits. Naming
    // a mood phrase outright ("bom dia", "late night") waits too: it
    // may be the exact title of a song the online search is about to
    // name, and the mood card would only flash before swapping for
    // the song's. Asking for a collection ("música para dormir") or
    // composing a mood from separate words ("chuva domingo") is no
    // title: those show at once, and an artist or song the library
    // knows already settled it above.
    if (awaitingResults &&
        queryTokens.length >= 2 &&
        !queryTokens.any(_collectionWords.contains) &&
        (!_fullyLexicon(queryTokens) ||
            _lexicon.containsKey(queryTokens.join(' ')))) {
      return null;
    }
    return SearchMix(
      kind: SearchMixKind.mood,
      title: intent.label,
      moods: intent.moods,
    );
  }

  if (queryTokens.isEmpty) return null;

  // Artist match: "Muse", "Daft Punk", "mix the beatles", "músicas radiohead".
  final strippedQuery = _stripFillers(queryTokens);
  for (final artist in artists) {
    final name = _cleanText(artist['title']);
    if (name == null) continue;
    final artistTokens = _tokens(name);
    if (artistTokens.isEmpty) continue;
    final strippedArtist = _stripFillers(artistTokens);
    final matchesName =
        _sameTokenBag(queryTokens, artistTokens) ||
        artistTokens.join() == queryTokens.join() ||
        _sameTokenBag(strippedQuery, artistTokens) ||
        _sameTokenBag(strippedQuery, strippedArtist);
    if (!matchesName) continue;
    final key = artistKey(name);
    final byArtist = [
      for (final song in onlineSongs)
        if (artistKey(song['artist']) == key) song,
    ];
    return SearchMix(
      kind: SearchMixKind.artist,
      title: name,
      artwork: _artworkOf(artist) ?? _artworkOf(byArtist.firstOrNull),
      artist: artist,
      songs: (byArtist.isNotEmpty ? byArtist : onlineSongs).take(4).toList(),
    );
  }

  // Song match: "Bohemian Rhapsody", "Starlight Muse". Requires strong title
  // coverage so 1-word genre searches ("rock", "jazz", "piano") are not
  // hijacked by a song title containing that word.
  final asksForCollection = queryTokens.any(_collectionWords.contains);
  if (!asksForCollection && onlineSongs.isNotEmpty) {
    // The search lists library matches first. Check for an exact title (with
    // or without the artist) before letting the first result match loosely.
    final top =
        onlineSongs
            .where((song) => _matchesExactSong(song, queryTokens))
            .firstOrNull ??
        onlineSongs.first;
    final songTitle = _cleanText(top['title']);
    final songArtist = _cleanText(top['artist']);
    if (songTitle != null) {
      final titleTokens = _tokens(songTitle).toSet();
      final combinedTokens = {
        ...titleTokens,
        if (songArtist != null) ..._tokens(songArtist),
      };
      final matchedTitleCount = queryTokens
          .where(titleTokens.contains)
          .toSet()
          .length;
      final allAccountedFor = queryTokens.every(combinedTokens.contains);
      final coversTitle =
          titleTokens.isNotEmpty &&
          (matchedTitleCount == titleTokens.length ||
              (queryTokens.length >= 2 &&
                  matchedTitleCount * 2 >= titleTokens.length));
      if (matchedTitleCount > 0 && allAccountedFor && coversTitle) {
        return SearchMix(
          kind: SearchMixKind.song,
          title: songTitle,
          subtitle: songArtist,
          artwork: _artworkOf(top),
          songs: [top],
        );
      }
    }
  }

  // Dynamic query mix: any free-form theme, mood, era or genre ("chuva
  // noturna", "rock anos 80", "lofi japonês") built from YouTube Music
  // playlists, matching Zenify automatic playlists, and matching songs.
  if (!allowQueryMix) return null;
  final playlistIds = <String>[];
  final extraPlaylistSongs = <List<Map>>[];
  final extraPlaylistIds = <String>[];
  String? playlistArt;
  for (final playlist in playlists) {
    if (playlistIds.length < 5) {
      final id = _onlinePlaylistId(playlist);
      if (id != null && !playlistIds.contains(id)) {
        playlistIds.add(id);
        playlistArt ??= _artworkOf(playlist);
        continue;
      }
    }
    if (extraPlaylistSongs.length < 3) {
      final zenify = _zenifyPlaylist(playlist);
      if (zenify != null && !extraPlaylistIds.contains(zenify.id)) {
        extraPlaylistIds.add(zenify.id);
        extraPlaylistSongs.add(zenify.songs);
        playlistArt ??= _artworkOf(playlist) ?? _artworkOf(zenify.songs.first);
      }
    }
    if (playlistIds.length >= 5 && extraPlaylistSongs.length >= 3) break;
  }
  if (playlistIds.isEmpty &&
      extraPlaylistSongs.isEmpty &&
      onlineSongs.isEmpty) {
    return null;
  }
  final fallbackSongs = onlineSongs.isNotEmpty
      ? onlineSongs.take(4).toList()
      : extraPlaylistSongs.expand((list) => list).take(4).toList();
  return SearchMix(
    kind: SearchMixKind.query,
    title: label,
    artwork: playlistArt ?? _artworkOf(fallbackSongs.firstOrNull),
    playlistIds: playlistIds,
    extraPlaylistSongs: extraPlaylistSongs,
    extraPlaylistIds: extraPlaylistIds,
    songs: fallbackSongs,
  );
}

({String id, List<Map> songs})? _zenifyPlaylist(Map playlist) {
  final id = playlist['ytid']?.toString().trim() ?? '';
  final source = playlist['source']?.toString();
  if (source != 'zenify' && !id.startsWith('zenify:')) return null;
  final rawList = playlist['list'];
  if (rawList is! List || rawList.isEmpty) return null;
  final tracks = [
    for (final song in rawList.whereType<Map>())
      if (_isOnlineSong(song)) song,
  ];
  if (tracks.isEmpty) return null;
  return (
    id: id.isEmpty ? '${playlist['title'] ?? 'zenify'}' : id,
    songs: tracks,
  );
}

bool _isOnlineSong(Map song) {
  final id = song['ytid']?.toString() ?? '';
  return id.isNotEmpty && !id.startsWith('local:') && song['isLive'] != true;
}

String? _onlinePlaylistId(Map playlist) {
  final id = playlist['ytid']?.toString().trim() ?? '';
  if (id.isEmpty) return null;
  final source = playlist['source']?.toString();
  if (source == 'user-created' || source == 'zenify') return null;
  if (source == 'youtube' ||
      source == 'user-youtube' ||
      id.startsWith('PL') ||
      id.startsWith('RD') ||
      id.startsWith('OLAK') ||
      id.startsWith('VL')) {
    return id;
  }
  return null;
}

String? _cleanText(Object? value) {
  final text = value?.toString().trim();
  return text == null || text.isEmpty ? null : text;
}

String? _artworkOf(Map? item) {
  if (item == null) return null;
  for (final key in const ['image', 'lowResImage', 'highResImage']) {
    final url = item[key]?.toString().trim();
    if (url != null && url.isNotEmpty) return url;
  }
  return null;
}

List<String> _stripFillers(List<String> tokens) {
  final kept = [
    for (final token in tokens)
      if (!_fillers.contains(token)) token,
  ];
  return kept.isNotEmpty ? kept : tokens;
}

/// Whether every word is part of a mood phrase, with no filler between
/// them: "bom dia" and "chuva domingo" are, "cold play" is not.
bool _fullyLexicon(List<String> tokens) {
  var index = 0;
  while (index < tokens.length) {
    var consumed = 0;
    for (var size = _maxPhrase; size >= 1; size--) {
      if (index + size > tokens.length) continue;
      if (_lexicon.containsKey(tokens.sublist(index, index + size).join(' '))) {
        consumed = size;
        break;
      }
    }
    if (consumed == 0) return false;
    index += consumed;
  }
  return true;
}

bool _namesArtistOrSong(
  List<String> queryTokens,
  List<Map> artists,
  List<Map> songs,
) {
  final compact = queryTokens.join();
  for (final artist in artists) {
    final tokens = _tokens(_cleanText(artist['title']) ?? '');
    if (tokens.isEmpty) continue;
    if (_sameTokenBag(queryTokens, tokens) || tokens.join() == compact) {
      return true;
    }
  }
  // "Música para dormir" asks for a collection, even when some upload is
  // titled exactly that; the song match below keeps the same rule.
  if (queryTokens.any(_collectionWords.contains)) return false;
  return songs.any((song) => _matchesExactSong(song, queryTokens));
}

bool _matchesExactSong(Map song, List<String> queryTokens) {
  final titleTokens = _tokens(_cleanText(song['title']) ?? '');
  if (titleTokens.isEmpty || titleTokens.length > queryTokens.length) {
    return false;
  }
  if (titleTokens.length == queryTokens.length) {
    return _sameTokenBag(queryTokens, titleTokens);
  }
  return _sameTokenBag(queryTokens, [
    ...titleTokens,
    ..._tokens(_cleanText(song['artist']) ?? ''),
  ]);
}

bool _sameTokenBag(List<String> a, List<String> b) {
  if (a.length != b.length || a.isEmpty) return false;
  final counts = <String, int>{};
  for (final token in a) {
    counts[token] = (counts[token] ?? 0) + 1;
  }
  for (final token in b) {
    final remaining = counts[token];
    if (remaining == null || remaining == 0) return false;
    counts[token] = remaining - 1;
  }
  return true;
}

const _collectionWords = {
  'music',
  'song',
  'songs',
  'playlist',
  'playlists',
  'mix',
  'vibe',
  'vibes',
  'hits',
  'best',
  'top',
  'for',
  'musica',
  'musicas',
  'melhores',
  'para',
  'pra',
  'pro',
  'cancion',
  'canciones',
  'mejores',
};

/// The intent of [query], or null when any word of it is not one the lexicon
/// knows: then it is an artist, a song or anything else, and the search is
/// left alone. Done on the device, with no network, in a few microseconds.
SearchIntent? resolveSearchIntent(String query) {
  final label = query.trim();
  if (label.isEmpty || label.length > 60) return null;
  final tokens = _tokens(label);
  if (tokens.isEmpty || tokens.length > _maxTokens) return null;

  final moods = <Mood>[];
  var matched = false;
  var index = 0;
  while (index < tokens.length) {
    // The longest phrase first: "late night" before "night".
    var consumed = 0;
    for (var size = _maxPhrase; size >= 1; size--) {
      if (index + size > tokens.length) continue;
      final phrase = tokens.sublist(index, index + size).join(' ');
      final found = _lexicon[phrase];
      if (found != null) {
        for (final mood in found) {
          if (!moods.contains(mood)) moods.add(mood);
        }
        matched = true;
        consumed = size;
        break;
      }
    }
    if (consumed == 0) {
      if (!_fillers.contains(tokens[index])) return null;
      consumed = 1;
    }
    index += consumed;
  }
  if (!matched || moods.isEmpty) return null;
  return SearchIntent(
    label: label,
    moods: moods.take(SearchIntent.maxMoods).toList(),
  );
}

const _maxTokens = 6;
const _maxPhrase = 3;

/// Lowercase words without Latin accents, preserving all Unicode scripts.
List<String> _tokens(String text) =>
    foldAccents(text)
        .split(RegExp(r'[^\p{L}\p{N}]+', unicode: true))
        .where((token) => token.isNotEmpty)
        .toList();

/// Words that ask for music without saying which: they are not what is wanted.
const _fillers = {
  // English
  'music', 'song', 'songs', 'playlist', 'playlists', 'mix', 'for', 'the', 'a',
  'an', 'to', 'of', 'some', 'my', 'vibe', 'vibes', 'hits', 'best', 'top',
  'play', 'listen', 'day', 'time', 'and', 'in', 'on', 'with', 'before',
  // Portuguese
  'musica', 'musicas', 'de', 'da', 'do', 'das', 'dos', 'para', 'pra', 'pro',
  'o', 'as', 'os', 'um', 'uma', 'minha', 'meu', 'melhores', 'tocar', 'ouvir',
  'escutar', 'quero', 'dia', 'dias', 'e', 'no', 'na', 'em', 'com', 'antes',
  'boa', 'bom',
  // Spanish
  'canciones', 'cancion', 'el', 'la', 'los', 'las', 'del', 'un', 'mejores',
  'escuchar', 'y', 'con',
};

/// Words and phrases, without accents, and the moods that make them. Each
/// entry is a way to say it in English, Portuguese or Spanish; the first mood
/// is the one that fits best.
final Map<String, List<Mood>> _lexicon = {
  for (final entry in _entries)
    for (final phrase in entry.$1) phrase: entry.$2,
};

const List<(List<String>, List<Mood>)> _entries = [
  // Seasons and weather.
  (['summer', 'verao', 'verano', 'ete'], [Mood.feelGood, Mood.party]),
  (['beach', 'praia', 'playa', 'pool', 'piscina'], [Mood.chill, Mood.feelGood]),
  (
    ['winter', 'inverno', 'invierno', 'cold', 'frio'],
    [Mood.chill, Mood.romance],
  ),
  (['autumn', 'outono', 'otono', 'fall'], [Mood.chill, Mood.sad]),
  (['spring', 'primavera'], [Mood.feelGood, Mood.chill]),
  (
    ['rain', 'rainy', 'chuva', 'chuvoso', 'lluvia', 'lluvioso'],
    [Mood.chill, Mood.sad],
  ),
  (
    ['sun', 'sunny', 'sol', 'sunshine', 'ensolarado', 'soleado'],
    [Mood.feelGood],
  ),
  // Moments of the day and the week.
  (
    ['morning', 'manha', 'manana', 'good morning', 'bom dia', 'buenos dias'],
    [Mood.feelGood, Mood.energize],
  ),
  (['afternoon', 'tarde'], [Mood.chill, Mood.feelGood]),
  (
    ['night', 'noite', 'noche', 'evening', 'anoitecer'],
    [Mood.chill, Mood.romance],
  ),
  (
    ['late night', 'madrugada', 'midnight', 'meia noite'],
    [Mood.sleep, Mood.chill],
  ),
  (['sunday', 'domingo'], [Mood.chill, Mood.feelGood]),
  (
    ['weekend', 'fim de semana', 'fds', 'fin de semana', 'sextou', 'friday'],
    [Mood.party, Mood.feelGood],
  ),
  // Doing something.
  (
    [
      'study',
      'studying',
      'estudar',
      'estudando',
      'estudo',
      'estudiar',
      'homework',
      'prova',
      'exam',
    ],
    [Mood.focus],
  ),
  (
    [
      'work',
      'working',
      'trabalho',
      'trabalhar',
      'trabalhando',
      'trabajo',
      'trabajar',
      'office',
      'escritorio',
    ],
    [Mood.focus, Mood.chill],
  ),
  (
    [
      'focus',
      'foco',
      'concentration',
      'concentracao',
      'concentracion',
      'reading',
      'read',
      'leitura',
      'ler',
      'lendo',
      'lectura',
    ],
    [Mood.focus, Mood.chill],
  ),
  (
    [
      'workout',
      'treino',
      'treinar',
      'treinando',
      'academia',
      'gym',
      'malhar',
      'malhando',
      'exercise',
      'exercicio',
      'ejercicio',
      'entrenamiento',
      'entrenar',
      'musculacao',
    ],
    [Mood.workout, Mood.energize],
  ),
  (
    [
      'run',
      'running',
      'corrida',
      'correr',
      'correndo',
      'caminhada',
      'walk',
      'walking',
      'caminhando',
    ],
    [Mood.workout, Mood.energize],
  ),
  (
    [
      'road trip',
      'roadtrip',
      'trip',
      'viagem',
      'viajar',
      'viajando',
      'viaje',
      'estrada',
      'carretera',
      'driving',
      'drive',
      'dirigir',
      'dirigindo',
      'conducir',
      'carro',
      'coche',
      'commute',
      'transito',
      'trajeto',
    ],
    [Mood.commute, Mood.feelGood],
  ),
  (
    [
      'cooking',
      'cozinhar',
      'cozinhando',
      'cozinha',
      'cocinar',
      'cocina',
      'cleaning',
      'faxina',
      'limpeza',
      'limpiar',
      'limpieza',
      'arrumar',
    ],
    [Mood.feelGood, Mood.energize],
  ),
  (
    [
      'gaming',
      'gamer',
      'games',
      'jogar',
      'jogando',
      'jogos',
      'jugar',
      'juegos',
    ],
    [Mood.focus, Mood.energize],
  ),
  // Feelings.
  (
    [
      'party',
      'festa',
      'fiesta',
      'balada',
      'churrasco',
      'club',
      'clube',
      'dance',
      'danca',
      'baile',
      'bailar',
      'dancar',
      'dancando',
    ],
    [Mood.party, Mood.energize],
  ),
  (
    [
      'romantic',
      'romantico',
      'romance',
      'love',
      'amor',
      'date',
      'encontro',
      'namoro',
      'cita',
      'apaixonado',
      'enamorado',
      'dinner',
      'jantar',
      'cena',
    ],
    [Mood.romance],
  ),
  (
    [
      'sad',
      'triste',
      'tristeza',
      'tristes',
      'cry',
      'crying',
      'chorar',
      'llorar',
      'saudade',
      'heartbreak',
      'sofrencia',
      'sofrer',
      'lonely',
      'sozinho',
      'melancholy',
      'melancolia',
      'melancolico',
    ],
    [Mood.sad],
  ),
  (
    [
      'happy',
      'feliz',
      'alegre',
      'animado',
      'animada',
      'good vibes',
      'bom humor',
      'buen humor',
      'feelgood',
      'feel good',
      'alegria',
    ],
    [Mood.feelGood],
  ),
  (
    [
      'chill',
      'relax',
      'relaxing',
      'relaxar',
      'relaxando',
      'relaxante',
      'relajar',
      'relajante',
      'calm',
      'calma',
      'calmo',
      'tranquilo',
      'tranquila',
      'zen',
      'descansar',
      'descansando',
      'peaceful',
      'paz',
      'lofi',
      'lo fi',
    ],
    [Mood.chill],
  ),
  (
    [
      'sleep',
      'sleeping',
      'dormir',
      'dormindo',
      'sono',
      'sueno',
      'soneca',
      'nap',
      'bedtime',
      'insonia',
      'insomnia',
    ],
    [Mood.sleep],
  ),
  (
    [
      'energy',
      'energia',
      'energetic',
      'energetico',
      'pump',
      'pumped',
      'motivation',
      'motivacao',
      'motivacion',
      'motivacional',
      'motivational',
      'animar',
      'power',
      'forca',
      'fuerza',
    ],
    [Mood.energize, Mood.workout],
  ),
  (
    [
      'nostalgia',
      'nostalgic',
      'nostalgico',
      'memories',
      'lembrancas',
      'recuerdos',
      'throwback',
      'saudosismo',
    ],
    [Mood.chill, Mood.sad],
  ),
];
