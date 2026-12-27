import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:musify/constants/clients.dart' show StreamManifestWithHeaders;
import 'package:musify/services/common_services.dart';
import 'package:musify/services/data_manager.dart' show deleteData;
import 'package:musify/services/settings_manager.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

import 'support/app_harness.dart';

/// A manifest with a high and a low stream, told apart by [mark] in the URL.
StreamManifestWithHeaders _manifest(String songId, String mark) => (
  manifest: StreamManifest([
    for (final (bitrate, name) in [(160000, 'high'), (48000, 'low')])
      AudioOnlyStreamInfo.fromJson({
        'videoId': {'value': songId},
        'tag': bitrate,
        'url': 'https://example.com/$mark-$name',
        'container': {'name': 'mp4'},
        'size': {'totalBytes': 1000},
        'bitrate': {'bitsPerSecond': bitrate},
        'audioCodec': 'mp4a.40.2',
        'qualityLabel': '',
        'fragments': <dynamic>[],
        'codec': 'audio/mp4; codecs="mp4a.40.2"',
        'audioTrack': null,
      }),
  ]),
  headers: {'user-agent': 'Test/1.0'},
);

/// Manifests handed out one completer at a time, counting the asks.
class _ManifestStub {
  var calls = 0;
  final pending = <Completer<StreamManifestWithHeaders?>>[];

  Future<StreamManifestWithHeaders?> call(String songId) {
    calls++;
    final completer = Completer<StreamManifestWithHeaders?>();
    pending.add(completer);
    return completer.future;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useAppSettings();

  final realManifestOf = manifestOf;
  late _ManifestStub stub;
  late String quality;

  setUp(() {
    stub = _ManifestStub();
    manifestOf = stub.call;
    quality = audioQualitySetting.value;
    audioQualitySetting.value = 'high';
  });

  tearDown(() {
    manifestOf = realManifestOf;
    audioQualitySetting.value = quality;
  });

  test('a preload and the play that follows it resolve once', () async {
    const songId = 'dedupSong01';

    // The preload of the next song, then Next pressed before it lands.
    final preload = fetchSongStreamUrl(songId, false);
    final play = fetchSongStreamUrl(songId, false);
    await pumpEventQueue();

    expect(stub.calls, 1);
    stub.pending.single.complete(_manifest(songId, 'shared'));
    expect(await preload, 'https://example.com/shared-high');
    expect(await play, 'https://example.com/shared-high');

    // Settled, the next ask is served without resolving again.
    await pumpEventQueue();
    expect(await fetchSongStreamUrl(songId, false), isNotNull);
    expect(stub.calls, 1);
  });

  test('a failed resolution is shared, then the next ask retries', () async {
    const songId = 'dedupFail01';

    final preload = fetchSongStreamUrl(songId, false);
    final play = fetchSongStreamUrl(songId, false);
    await pumpEventQueue();
    expect(stub.calls, 1);

    stub.pending.single.completeError(StateError('no manifest'));
    expect(await preload, isNull);
    expect(await play, isNull);
    // The failure is not cached as a result.
    expect(Hive.box('cache').containsKey('song_${songId}_high_url'), isFalse);

    final retry = fetchSongStreamUrl(songId, false);
    await pumpEventQueue();
    expect(stub.calls, 2);
    stub.pending.last.complete(_manifest(songId, 'retry'));
    expect(await retry, 'https://example.com/retry-high');
  });

  test('invalidating a dead stream starts a new resolution', () async {
    const songId = 'dedupInval1';

    final preload = fetchSongStreamUrl(songId, false);
    await pumpEventQueue();
    expect(stub.calls, 1);

    // The stream that was playing died: the retry must not join the
    // resolution that was already in flight.
    await invalidateSongStreamCache(songId);
    final retry = fetchSongStreamUrl(songId, false);
    await pumpEventQueue();
    expect(stub.calls, 2);

    stub.pending.last.complete(_manifest(songId, 'fresh'));
    expect(await retry, 'https://example.com/fresh-high');

    // The older resolution landing late must not put its URL back in
    // either cache over the fresh one, and its caller gets nothing:
    // the generation it resolved in was invalidated.
    stub.pending.first.complete(_manifest(songId, 'stale'));
    expect(await preload, isNull);
    await pumpEventQueue();
    // Without the stored URL, the selected stream is what answers.
    await deleteData('cache', 'song_${songId}_high_url');
    expect(
      await fetchSongStreamUrl(songId, false),
      'https://example.com/fresh-high',
    );
    expect(stub.calls, 2);
  });

  test('a quality change does not join the other quality', () async {
    const songId = 'dedupQual01';

    final preload = fetchSongStreamUrl(songId, false);
    await pumpEventQueue();
    audioQualitySetting.value = 'low';
    final play = fetchSongStreamUrl(songId, false);
    await pumpEventQueue();
    expect(stub.calls, 2);

    for (final completer in stub.pending) {
      completer.complete(_manifest(songId, 'both'));
    }
    expect(await preload, 'https://example.com/both-high');
    expect(await play, 'https://example.com/both-low');
  });

  test('a preload timeout does not poison the shared resolution', () async {
    const songId = 'dedupTimo01';

    // The preload gives up after its wait, like the audio service does.
    final preload = fetchSongStreamUrl(
      songId,
      false,
    ).timeout(const Duration(milliseconds: 10), onTimeout: () => null);
    await pumpEventQueue();
    expect(await preload, isNull);

    // Playing the song still joins the resolution the preload started.
    final play = fetchSongStreamUrl(songId, false);
    await pumpEventQueue();
    expect(stub.calls, 1);

    stub.pending.single.complete(_manifest(songId, 'patient'));
    expect(await play, 'https://example.com/patient-high');
  });
}
