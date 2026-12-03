import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'package:just_audio_media_kit/mediakit_player.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:media_kit/media_kit.dart';
import 'package:musify/services/desktop_equalizer.dart';

void main() {
  test('returns null when disabled so no mpv DSP filter runs', () {
    expect(
      buildDesktopEqualizerFilter(
        enabled: false,
        gains: const [6, 4, 2, 0, 0, 0, 0, 0, 0, 0],
      ),
      isNull,
    );
  });

  test('returns null when enabled but all bands are flat', () {
    expect(
      buildDesktopEqualizerFilter(
        enabled: true,
        gains: const [0, 0.02, -0.04, 0, 0, 0, 0, 0, 0, 0],
      ),
      isNull,
    );
  });

  test('builds lavfi filter only for non-zero bands and clamps to range', () {
    final filter = buildDesktopEqualizerFilter(
      enabled: true,
      gains: const [15, 0, -3.5, 0, 0, 0, 0, 0, 0, 4.25],
    );
    expect(
      filter,
      'lavfi=[equalizer=f=32:width_type=o:w=1:g=12.0,'
      'equalizer=f=125:width_type=o:w=1:g=-3.5,'
      'equalizer=f=16000:width_type=o:w=1:g=4.3]',
    );
  });

  final libmpv = Platform.environment['MUSIFY_TEST_LIBMPV'];
  test(
    'native equalizer keeps the last change and removes the filter on disable',
    () async {
      NativePlayer.test = true;
      JustAudioMediaKit.ensureInitialized(libmpv: libmpv);
      final platform = JustAudioPlatform.instance;
      const playerId = 'desktop-equalizer-test';
      const label = desktopEqualizerFilterLabel;
      final player =
          await platform.init(InitRequest(id: playerId)) as MediaKitPlayer;
      addTearDown(() async {
        await JustAudioMediaKit.setNamedAudioFilter(label, null);
        await platform.disposePlayer(DisposePlayerRequest(id: playerId));
      });

      String? filter(double gain) =>
          buildDesktopEqualizerFilter(enabled: true, gains: [gain]);

      await JustAudioMediaKit.setNamedAudioFilter(label, filter(3));
      expect(await player.getMpvProperty('af'), contains('g=3.0'));
      await JustAudioMediaKit.setNamedAudioFilter(label, filter(6));
      final revised = await player.getMpvProperty('af');
      expect(revised, contains('g=6.0'));
      expect(label.allMatches(revised), hasLength(1));

      await Future.wait([
        JustAudioMediaKit.setNamedAudioFilter(label, filter(9)),
        JustAudioMediaKit.setNamedAudioFilter(label, null),
      ]);
      expect(await player.getMpvProperty('af'), isNot(contains(label)));
    },
    skip: libmpv == null
        ? 'Set MUSIFY_TEST_LIBMPV to test native filters'
        : false,
  );
}
