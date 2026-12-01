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

const _accents = {
  'á': 'a', 'à': 'a', 'â': 'a', 'ã': 'a', 'ä': 'a', //
  'é': 'e', 'è': 'e', 'ê': 'e', 'ë': 'e', //
  'í': 'i', 'ì': 'i', 'î': 'i', 'ï': 'i', //
  'ó': 'o', 'ò': 'o', 'ô': 'o', 'õ': 'o', 'ö': 'o', //
  'ú': 'u', 'ù': 'u', 'û': 'u', 'ü': 'u', //
  'ç': 'c', 'ñ': 'n',
};

/// Lowercase words without accents: "Verão!" is `verao`.
List<String> _tokens(String text) {
  final folded = StringBuffer();
  for (final rune in text.toLowerCase().runes) {
    final char = String.fromCharCode(rune);
    folded.write(_accents[char] ?? char);
  }
  return folded
      .toString()
      .split(RegExp('[^a-z0-9]+'))
      .where((token) => token.isNotEmpty)
      .toList();
}

/// Words that ask for music without saying which: they are not what is wanted.
const _fillers = {
  // English
  'music', 'song', 'songs', 'playlist', 'playlists', 'mix', 'for', 'the', 'a',
  'an', 'to', 'of', 'some', 'my', 'vibe', 'vibes', 'hits', 'best', 'top',
  'play', 'listen', 'day', 'time', 'and', 'in', 'on',
  // Portuguese
  'musica', 'musicas', 'de', 'da', 'do', 'das', 'dos', 'para', 'pra', 'pro',
  'o', 'as', 'os', 'um', 'uma', 'minha', 'meu', 'melhores', 'tocar', 'ouvir',
  'quero', 'dia', 'dias', 'e', 'no', 'na', 'em',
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
  (
    ['summer', 'verao', 'verano', 'ete'],
    [Mood.feelGood, Mood.party],
  ),
  (
    ['beach', 'praia', 'playa', 'pool', 'piscina'],
    [Mood.chill, Mood.feelGood],
  ),
  (
    ['winter', 'inverno', 'invierno', 'cold', 'frio'],
    [Mood.chill, Mood.romance],
  ),
  (
    ['autumn', 'outono', 'otono', 'fall'],
    [Mood.chill, Mood.sad],
  ),
  (
    ['spring', 'primavera'],
    [Mood.feelGood, Mood.chill],
  ),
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
  (
    ['afternoon', 'tarde'],
    [Mood.chill, Mood.feelGood],
  ),
  (
    ['night', 'noite', 'noche', 'evening', 'anoitecer'],
    [Mood.chill, Mood.romance],
  ),
  (
    ['late night', 'madrugada', 'midnight', 'meia noite'],
    [Mood.sleep, Mood.chill],
  ),
  (
    ['sunday', 'domingo'],
    [Mood.chill, Mood.feelGood],
  ),
  (
    ['weekend', 'fim de semana', 'fds', 'fin de semana', 'sextou', 'friday'],
    [Mood.party, Mood.feelGood],
  ),
  // Doing something.
  (
    [
      'study', 'studying', 'estudar', 'estudo', 'estudiar', 'homework',
      'prova', 'exam',
    ],
    [Mood.focus],
  ),
  (
    [
      'work', 'working', 'trabalho', 'trabalhar', 'trabajo', 'trabajar',
      'office', 'escritorio',
    ],
    [Mood.focus, Mood.chill],
  ),
  (
    [
      'focus', 'foco', 'concentration', 'concentracao', 'concentracion',
      'reading', 'read', 'leitura', 'ler', 'lectura',
    ],
    [Mood.focus, Mood.chill],
  ),
  (
    [
      'workout', 'treino', 'treinar', 'academia', 'gym', 'exercise',
      'exercicio', 'ejercicio', 'entrenamiento', 'entrenar', 'musculacao',
    ],
    [Mood.workout, Mood.energize],
  ),
  (
    ['run', 'running', 'corrida', 'correr', 'caminhada', 'walk', 'walking'],
    [Mood.workout, Mood.energize],
  ),
  (
    [
      'road trip', 'roadtrip', 'trip', 'viagem', 'viaje', 'estrada', 'carretera',
      'driving', 'drive', 'dirigir', 'conducir', 'carro', 'coche', 'commute',
      'transito', 'trajeto',
    ],
    [Mood.commute, Mood.feelGood],
  ),
  (
    [
      'cooking', 'cozinhar', 'cozinha', 'cocinar', 'cocina', 'cleaning',
      'faxina', 'limpeza', 'limpiar', 'limpieza', 'arrumar',
    ],
    [Mood.feelGood, Mood.energize],
  ),
  (
    ['gaming', 'gamer', 'games', 'jogar', 'jogos', 'jugar', 'juegos'],
    [Mood.focus, Mood.energize],
  ),
  // Feelings.
  (
    [
      'party', 'festa', 'fiesta', 'balada', 'churrasco', 'club', 'clube',
      'dance', 'danca', 'baile', 'bailar', 'dancar',
    ],
    [Mood.party, Mood.energize],
  ),
  (
    [
      'romantic', 'romantico', 'romance', 'love', 'amor', 'date', 'encontro',
      'namoro', 'cita', 'apaixonado', 'enamorado', 'dinner', 'jantar', 'cena',
    ],
    [Mood.romance],
  ),
  (
    [
      'sad', 'triste', 'tristeza', 'tristes', 'cry', 'crying', 'chorar',
      'llorar', 'saudade', 'heartbreak', 'sofrencia', 'sofrer', 'lonely',
      'sozinho', 'melancholy', 'melancolia', 'melancolico',
    ],
    [Mood.sad],
  ),
  (
    [
      'happy', 'feliz', 'alegre', 'animado', 'animada', 'good vibes',
      'bom humor', 'buen humor', 'feelgood', 'feel good', 'alegria',
    ],
    [Mood.feelGood],
  ),
  (
    [
      'chill', 'relax', 'relaxing', 'relaxar', 'relaxante', 'relajar',
      'relajante', 'calm', 'calma', 'calmo', 'tranquilo', 'tranquila', 'zen',
      'descansar', 'descansar', 'peaceful', 'paz', 'lofi', 'lo fi',
    ],
    [Mood.chill],
  ),
  (
    [
      'sleep', 'sleeping', 'dormir', 'sono', 'sueno', 'soneca', 'nap',
      'bedtime', 'insonia', 'insomnia',
    ],
    [Mood.sleep],
  ),
  (
    [
      'energy', 'energia', 'energetic', 'energetico', 'pump', 'pumped',
      'motivation', 'motivacao', 'motivacion', 'motivacional', 'motivational',
      'animar', 'power', 'forca', 'fuerza',
    ],
    [Mood.energize, Mood.workout],
  ),
  (
    [
      'nostalgia', 'nostalgic', 'nostalgico', 'memories', 'lembrancas',
      'recuerdos', 'throwback', 'saudosismo',
    ],
    [Mood.chill, Mood.sad],
  ),
];
