import 'dart:io' show File;
import 'dart:ui' show Locale;

import 'package:audio_service/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musify/services/audio_service_android_auto.dart';
import 'package:musify/services/common_services.dart'
    show userLikedSongsList, userRecentlyPlayed;
import 'package:musify/services/offline_downloads_service.dart';
import 'package:musify/services/settings_manager.dart'
    show languageSetting, offlineMode;

import 'support/app_harness.dart';

void main() {
  late _FakeAndroidAutoHost host;
  late AndroidAutoBrowser browser;

  useAppSettings(boxes: ['user', 'userNoBackup', 'settings']);

  setUp(() {
    host = _FakeAndroidAutoHost();
    browser = AndroidAutoBrowser(host);
    userLikedSongsList.value = [];
    userOfflineSongs.value = [];
    userRecentlyPlayed.value = [];
    offlineMode.value = false;
  });

  test('browsable root exposes the expected categories', () async {
    final children = await browser.children(AudioService.browsableRootId);

    expect(children.map((item) => item.id), [
      'current_queue',
      'liked_songs',
      'playlists',
      'offline_songs',
      'recently_played',
    ]);
    expect(children.every((item) => item.playable == false), isTrue);
  });

  test('browse tree follows the app language', () async {
    final previous = languageSetting;
    final previousLiked = userLikedSongsList.value;
    languageSetting = const Locale('pt');
    userLikedSongsList.value = [];
    addTearDown(() {
      languageSetting = previous;
      userLikedSongsList.value = previousLiked;
    });

    final children = await browser.children(AudioService.browsableRootId);
    expect(children.map((item) => item.title), [
      'Fila',
      'Músicas curtidas',
      'Playlists',
      'Músicas offline',
      'Recentes',
    ]);
    final liked = await browser.children('liked_songs');
    expect(liked.map((item) => item.title), ['Nada por aqui ainda']);
  });

  test('downloaded cover goes through the artwork provider in the car', () {
    expect(
      carArtUri(
        Uri.parse('file:///data/app_flutter/artworks/video-1.jpg'),
        packageName: 'io.github.elias001011.zenify',
      ).toString(),
      'content://io.github.elias001011.zenify.artwork/video-1.jpg',
    );
    // Web covers and other local files pass through untouched.
    final web = Uri.parse('https://example.com/song.jpg');
    expect(carArtUri(web, packageName: 'pkg'), web);
    final other = Uri.parse('file:///data/app_flutter/tracks/video-1.m4a');
    expect(carArtUri(other, packageName: 'pkg'), other);
    expect(carArtUri(null, packageName: 'pkg'), isNull);
  });

  test('artwork provider serves the folder the app writes covers to', () {
    // path_provider's documents folder on Android already is app_flutter
    // (getDir("flutter", 0)), so the provider must not add it again.
    final kotlin = File(
      'android/app/src/main/kotlin/io/github/elias001011/zenify/'
      'ArtworkProvider.kt',
    ).readAsStringSync();
    expect(kotlin, contains('File(context.getDir("flutter", 0), "artworks/'));
    expect(kotlin, isNot(contains('app_flutter/artworks')));
  });

  test('queue item media IDs resolve back to their song', () async {
    host.queue.add(_song());

    final queueItems = await browser.children('current_queue');
    expect(queueItems, hasLength(1));
    expect(queueItems.single.id, 'song:current_queue:entry-1');
    expect(queueItems.single.playable, isTrue);

    final resolved = await browser.mediaItemForId(queueItems.single.id);
    expect(resolved?.id, 'song:current_queue:entry-1');
    expect(resolved?.title, 'Song');
  });

  test('prepareFromId publishes the resolved item through the host', () async {
    host.queue.add(_song());

    await browser.prepareFromId('song:current_queue:entry-1');

    expect(host.preparedItem?.id, 'song:current_queue:entry-1');
    expect(host.preparedItem?.title, 'Song');
  });

  test(
    'duplicate playlist songs have distinct IDs and play by occurrence',
    () async {
      userLikedSongsList.value = [
        _song(),
        {..._song(), 'title': 'Second occurrence'},
      ];

      final children = await browser.children('liked_songs');
      expect(children, hasLength(2));
      expect(children[0].id, isNot(children[1].id));

      final resolved = await browser.mediaItemForId(children[1].id);
      expect(resolved?.title, 'Second occurrence');
      expect(resolved?.id, children[1].id);
      expect(await browser.playFromMediaId(children[1].id), isTrue);
      expect(host.playedSongIndex, 1);
    },
  );
}

Map<String, dynamic> _song() => {
  'ytid': 'video-1',
  'id': 'video-1',
  'title': 'Song',
  'artist': 'Artist',
  'highResImage': 'https://example.com/song.jpg',
  'lowResImage': 'https://example.com/song-small.jpg',
  'isLive': false,
};

class _FakeAndroidAutoHost implements AndroidAutoHost {
  final List<Map> queue = [];
  MediaItem? preparedItem;
  int? playedSongIndex;

  @override
  List<Map> get browserQueue => queue;

  @override
  Stream<List<MediaItem>> get browserQueueStream => const Stream.empty();

  @override
  Map? latestResumableSong() => queue.isEmpty ? null : queue.first;

  @override
  Map<String, dynamic>? normaliseResumableSong(Map song) {
    final ytid = song['ytid']?.toString();
    if (ytid == null || ytid.isEmpty) return null;
    return {
      ...Map<String, dynamic>.from(song),
      'id': ytid,
      'ytid': ytid,
      'highResImage': song['highResImage'] ?? song['lowResImage'] ?? '',
      'lowResImage': song['lowResImage'] ?? song['highResImage'] ?? '',
      'isLive': song['isLive'] ?? false,
    };
  }

  @override
  Future<void> playResumableSong(Map song) =>
      playBrowserPlaylist([song], songIndex: 0);

  @override
  String ensureBrowserQueueEntryId(Map song) => 'entry-1';

  @override
  void logBrowserError(
    String message, {
    Object? error,
    StackTrace? stackTrace,
  }) {}

  @override
  Future<void> resumeAudio() async {}

  @override
  Future<void> skipToQueueItem(int index) async {}

  @override
  Future<void> playBrowserPlaylist(
    List<Map> songs, {
    required int songIndex,
  }) async {
    playedSongIndex = songIndex;
  }

  @override
  void publishPreparedBrowserItem(MediaItem item) {
    preparedItem = item;
  }
}
