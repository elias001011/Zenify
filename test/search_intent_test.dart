import 'package:flutter_test/flutter_test.dart';
import 'package:musify/services/moods/moods_service.dart' show Mood;
import 'package:musify/services/moods/search_intent.dart';

List<Mood>? moodsOf(String query) => resolveSearchIntent(query)?.moods;

void main() {
  group('a search that names what to listen to', () {
    test('resolves a season in each language, with or without accents', () {
      const expected = [Mood.feelGood, Mood.party];
      expect(moodsOf('summer'), expected);
      expect(moodsOf('verão'), expected);
      expect(moodsOf('VERAO'), expected);
      expect(moodsOf('verano'), expected);
    });

    test('ignores the words that only ask for music', () {
      expect(moodsOf('música para treinar'), [Mood.workout, Mood.energize]);
      expect(moodsOf('summer vibes'), [Mood.feelGood, Mood.party]);
      expect(moodsOf('best songs for studying'), [Mood.focus]);
      expect(moodsOf('playlist de chuva'), [Mood.chill, Mood.sad]);
    });

    test('takes the longest phrase first', () {
      expect(moodsOf('late night'), [Mood.sleep, Mood.chill]);
      expect(moodsOf('night'), [Mood.chill, Mood.romance]);
      expect(moodsOf('road trip'), [Mood.commute, Mood.feelGood]);
    });

    test('blends the moods of several words, without repeating one', () {
      final moods = moodsOf('chuva e domingo');
      expect(moods, [Mood.chill, Mood.sad, Mood.feelGood]);
      expect(moods!.toSet(), hasLength(moods.length));
    });

    test('keeps the query as the label', () {
      expect(resolveSearchIntent('  Verão ')!.label, 'Verão');
    });

    test('never takes more than three moods', () {
      final intent = resolveSearchIntent('summer rain morning sad party');
      expect(intent!.moods.length, SearchIntent.maxMoods);
    });
  });

  group('a search that names anything else', () {
    test('is left alone', () {
      expect(resolveSearchIntent('radiohead'), isNull);
      expect(resolveSearchIntent('sad boys'), isNull);
      expect(resolveSearchIntent('summer of 69'), isNull);
      expect(resolveSearchIntent('Dua Lipa levitating'), isNull);
    });

    test('is left alone when it is empty, only filler, or too long', () {
      expect(resolveSearchIntent(''), isNull);
      expect(resolveSearchIntent('   '), isNull);
      expect(resolveSearchIntent('música'), isNull);
      expect(resolveSearchIntent('the best music'), isNull);
      expect(resolveSearchIntent('verão ${'a' * 80}'), isNull);
    });

    test('is left alone for a link', () {
      expect(
        resolveSearchIntent('https://youtu.be/dQw4w9WgXcQ'),
        isNull,
      );
    });
  });
}
