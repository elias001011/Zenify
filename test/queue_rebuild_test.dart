import 'package:flutter_test/flutter_test.dart';
import 'package:musify/services/offline_downloads_service.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/utilities/mediaitem.dart';

import 'support/app_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useAppSettings(inMemory: true);

  tearDown(() {
    userOfflineSongs.value = [];
    sponsorBlockSupport.value = false;
    offlineMode.value = false;
  });

  test('rebuilding a large queue keeps every downloaded cover', () {
    const count = 4000;
    String id(int i) => 'song${i.toString().padLeft(7, '0')}';
    userOfflineSongs.value = [
      for (var i = 0; i < count; i++)
        {
          'ytid': id(i),
          'title': 'Downloaded $i',
          'artist': 'Artist $i',
          'artworkPath': '/downloads/${id(i)}.jpg',
        },
    ];
    // Worst case for a linear scan: the queue runs against download order.
    final queue = [
      for (var i = count - 1; i >= 0; i--)
        {
          'ytid': id(i),
          'title': 'Song $i',
          'artist': 'Artist $i',
          'duration': 180 + i,
          'highResImage': 'https://example.com/${id(i)}.jpg',
          'lowResImage': 'https://example.com/${id(i)}-low.jpg',
        },
    ];

    final watch = Stopwatch()..start();
    final items = queue.map(mapToMediaItem).toList();
    watch.stop();

    expect(items, hasLength(count));
    for (var at = 0; at < count; at++) {
      final i = count - 1 - at;
      expect(items[at].id, id(i));
      expect(items[at].title, 'Song $i');
      expect(items[at].artist, 'Artist $i');
      expect(items[at].duration, Duration(seconds: 180 + i));
      expect(items[at].artUri, Uri.file('/downloads/${id(i)}.jpg'));
      expect(items[at].extras?['artWorkPath'], '/downloads/${id(i)}.jpg');
      expect(items[at].extras?['ytid'], id(i));
    }
    // Indexed lookups rebuild this in milliseconds; a scan per song over
    // every download is the quadratic this guards against.
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
  });

  test('a song without a downloaded cover keeps its online cover', () {
    userOfflineSongs.value = [
      {'ytid': 'nocover0001', 'title': 'No cover', 'artworkPath': ''},
      {'ytid': 'nocover0002', 'title': 'No cover either'},
    ];
    for (final ytid in ['nocover0001', 'nocover0002', 'notdownload']) {
      final item = mapToMediaItem({
        'ytid': ytid,
        'title': 'Song',
        'artist': 'Artist',
        'highResImage': 'https://example.com/$ytid.jpg',
      });
      expect(item.artUri, Uri.parse('https://example.com/$ytid.jpg'));
      expect(item.extras?['artWorkPath'], 'https://example.com/$ytid.jpg');
    }
  });

  test('media items compare by content, not only by id', () {
    Map song({String title = 'Song', int duration = 180}) => {
      'ytid': 'abcdefghijk',
      'title': title,
      'artist': 'Artist',
      'duration': duration,
      'highResImage': 'https://example.com/cover.jpg',
    };
    final item = mapToMediaItem(song());
    expect(mediaItemsEqual(item, mapToMediaItem(song())), isTrue);
    expect(
      mediaItemsEqual(item, mapToMediaItem(song(title: 'Other'))),
      isFalse,
    );
    expect(mediaItemsEqual(item, mapToMediaItem(song(duration: 181))), isFalse);
    expect(
      mediaItemsEqual(
        item,
        item.copyWith(artUri: Uri.parse('https://example.com/other.jpg')),
      ),
      isFalse,
    );
    expect(
      mediaItemsEqual(item, item.copyWith(extras: {'ytid': 'other'})),
      isFalse,
    );

    final queue = [item, mapToMediaItem(song(title: 'Second'))];
    expect(mediaItemListsEqual(queue, [...queue]), isTrue);
    expect(mediaItemListsEqual(queue, queue.reversed.toList()), isFalse);
    expect(mediaItemListsEqual(queue, [item]), isFalse);
    expect(mediaItemListsEqual(null, queue), isFalse);
    expect(mediaItemListsEqual(const [], const []), isTrue);
  });
}
