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

import 'package:audio_service/audio_service.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/screens/user_songs_page.dart';
import 'package:musify/services/keyboard_shortcuts_manager.dart';
import 'package:musify/services/local_files_service.dart';
import 'package:musify/services/song_fade.dart';
import 'package:musify/utilities/language_utils.dart';
import 'package:musify/utilities/platform_utils.dart';

// Preferences

final shouldWeCheckUpdates = ValueNotifier<bool>(
  Hive.box('settings').get('shouldWeCheckUpdates', defaultValue: true),
);

final playNextSongAutomatically = ValueNotifier<bool>(
  Hive.box('settings').get('playNextSongAutomatically', defaultValue: true),
);

final useSystemColor = ValueNotifier<bool>(
  Hive.box('settings').get('useSystemColor', defaultValue: true),
);

/// Album colours glowing softly in the page background.
final dynamicBackground = ValueNotifier<bool>(
  Hive.box('settings').get('dynamicBackground', defaultValue: false),
);

/// Richer, slowly drifting multi-blob ambient glow (v2).
final dynamicBackgroundV2 = ValueNotifier<bool>(
  Hive.box('settings').get('dynamicBackgroundV2', defaultValue: false),
);

/// Whether the player's cover shows the waves; included in settings backups.
final showPlayerVisualizer = ValueNotifier<bool>(
  Hive.box('settings').get('showPlayerVisualizer', defaultValue: false),
);

Future<void> setPlayerVisualizer(bool value) async {
  final previous = showPlayerVisualizer.value;
  showPlayerVisualizer.value = value;
  try {
    await Hive.box('settings').put('showPlayerVisualizer', value);
  } catch (_) {
    if (showPlayerVisualizer.value == value)
      showPlayerVisualizer.value = previous;
    rethrow;
  }
}

/// The Moods row and Zenify's own playlists. Off, none of them
/// shows and nothing is fetched for them.
final moodsEnabled = ValueNotifier<bool>(
  Hive.box('settings').get('moodsEnabled', defaultValue: false),
);

/// How the waves move: on their own (simple), or following the audio's
/// frequencies (precise), which on Android needs the audio recording
/// permission. Belongs to the device, like the permission.
enum WaveReading { simple, precise }

WaveReading _readWaveReading() {
  final stored = Hive.box('settings').get('waveReading');
  for (final reading in WaveReading.values) {
    if (reading.name == stored) return reading;
  }
  return isDesktopPlatform ? WaveReading.precise : WaveReading.simple;
}

final waveReading = ValueNotifier<WaveReading>(_readWaveReading());

/// Musify stored this as 'usePureBlackColor', and only once the user chose,
/// so a choice from a restored or copied Musify library still counts.
bool _readPureBlack(Box settings) =>
    settings.get('pureBlackTheme') ?? settings.get('usePureBlackColor') ?? true;

final usePureBlackColor = ValueNotifier<bool>(
  _readPureBlack(Hive.box('settings')),
);

enum FloatingEffect { solid, translucent, blurred }

FloatingEffect _readFloatingEffect() {
  final stored = Hive.box('settings').get('floatingEffect');
  for (final effect in FloatingEffect.values) {
    if (effect.name == stored) return effect;
  }
  // Blur and translucency cost GPU time on every scrolled frame: opt-in.
  return FloatingEffect.solid;
}

/// How the floating island, dock and rail let the content behind show.
final floatingEffect = ValueNotifier<FloatingEffect>(_readFloatingEffect());

/// Saves the choice under both keys, so a backup opened in Musify keeps it.
Future<void> setPureBlack(bool value) async {
  usePureBlackColor.value = value;
  final settings = Hive.box('settings');
  await settings.put('pureBlackTheme', value);
  await settings.put('usePureBlackColor', value);
}

bool get isPureBlackTheme => usePureBlackColor.value;

final offlineMode = ValueNotifier<bool>(
  Hive.box('settings').get('offlineMode', defaultValue: false),
);

/// Enter may leave a page filter for global search while online.
final globalSearchOnEnter = ValueNotifier<bool>(
  Hive.box('settings').get('globalSearchOnEnter', defaultValue: true),
);

final wrappedEnabled = ValueNotifier<bool>(
  Hive.box('settings').get('wrappedEnabled', defaultValue: true),
);

final sponsorBlockSupport = ValueNotifier<bool>(
  Hive.box('settings').get('sponsorBlockSupport', defaultValue: false),
);

final externalRecommendations = ValueNotifier<bool>(
  Hive.box('settings').get('externalRecommendations', defaultValue: false),
);

final useProxy = ValueNotifier<bool>(
  Hive.box('settings').get('useProxy', defaultValue: false),
);

final audioQualitySetting = ValueNotifier<String>(
  Hive.box('settings').get('audioQuality', defaultValue: 'high'),
);

final showAudioQualityBadge = ValueNotifier<bool>(
  Hive.box('settings').get('showAudioQualityBadge', defaultValue: false),
);

/// Seconds a song fades out and the next one fades in, from the choices of
/// [songFadeChoices]; 0 is off. Zenify only: a library without it has no fade.
int _readSongFadeSeconds(Box settings) {
  final stored = settings.get('songFadeSeconds');
  return stored is int && songFadeChoices.contains(stored) ? stored : 0;
}

final songFadeSeconds = ValueNotifier<int>(
  _readSongFadeSeconds(Hive.box('settings')),
);

/// Android only: load a song far ahead (up to ten minutes) so a slow
/// connection does not cut it off, at the cost of more data when songs are
/// skipped. Off by default, as in Musify; the player reads it when it starts.
final bufferWholeSong = ValueNotifier<bool>(
  Hive.box('settings').get('bufferWholeSong', defaultValue: false) == true,
);

/// Resolve the next songs' streams ahead of time, so skipping to them
/// starts at once, at the cost of the lookups for songs never reached.
/// On unless turned off; off, no preload is started.
final preloadNextSongs = ValueNotifier<bool>(
  Hive.box('settings').get('preloadNextSongs', defaultValue: true) == true,
);

/// Off until turned on, except where local files already exist: they were
/// always shown before the switch, and an update must not hide them.
bool _readShowLocalFiles(Box settings) =>
    settings.get('showLocalFiles', defaultValue: localFiles.value.isNotEmpty);

/// Shows the audio files kept on this device in the library.
final showLocalFiles = ValueNotifier<bool>(
  _readShowLocalFiles(Hive.box('settings')),
);

const double minInterfaceScale = 0.8;
const double maxInterfaceScale = 1.6;

double _readInterfaceScale() {
  final raw = Hive.box('settings').get('interfaceScale', defaultValue: 1.0);
  final value = raw is num ? raw.toDouble() : 1.0;
  return value.clamp(minInterfaceScale, maxInterfaceScale);
}

// Desktop only.
final interfaceScale = ValueNotifier<double>(_readInterfaceScale());

final startMaximized = ValueNotifier<bool>(
  Hive.box('settings').get('startMaximized', defaultValue: false),
);

/// Desktop only: `compact` puts the phone dock (player + navigation) in the
/// bottom-left corner instead of the side rail.
final compactDesktopPlayer = ValueNotifier<bool>(
  Hive.box('settings').get('compactDesktopPlayer', defaultValue: false),
);

final customTitleBar = ValueNotifier<bool>(
  Hive.box('settings').get('customTitleBar', defaultValue: true),
);

final syncedLyricsEnabled = ValueNotifier<bool>(
  Hive.box('settings').get('syncedLyricsEnabled', defaultValue: true),
);

List<double> _readEqualizerGains() {
  final raw = Hive.box('settings')
      .get('equalizerBandGains', defaultValue: const <dynamic>[]);

  if (raw is List) {
    return raw.map((value) => value is num ? value.toDouble() : 0.0).toList();
  }

  return <double>[];
}

final equalizerEnabled = ValueNotifier<bool>(
  Hive.box('settings').get('equalizerEnabled', defaultValue: false),
);

final equalizerBandGains = ValueNotifier<List<double>>(_readEqualizerGains());

Locale languageSetting = getLocaleFromLanguageCode(
  Hive.box('settings').get('languageCode', defaultValue: 'en') as String,
);

int themeModeSetting =
    Hive.box('settings').get('themeIndex', defaultValue: 0) as int;

String offlineSortSetting = Hive.box('settings')
    .get('offlineSortType', defaultValue: OfflineSortType.default_.name);

Color primaryColorSetting = Color(
  Hive.box('settings').get('accentColor', defaultValue: 0xff91cef4),
);

final shuffleNotifier = ValueNotifier<bool>(
  Hive.box('settings').get('shuffleEnabled', defaultValue: false),
);

final repeatNotifier = ValueNotifier<AudioServiceRepeatMode>(
  AudioServiceRepeatMode.values[Hive.box('settings')
      .get('repeatMode', defaultValue: 0)],
);

final localSyncEnabled = ValueNotifier<bool>(
  Hive.box('settings').get('localSyncEnabled', defaultValue: false),
);

final remoteControlEnabled = ValueNotifier<bool>(
  Hive.box('settings').get('remoteControlEnabled', defaultValue: false),
);

final localSyncAutomatic = ValueNotifier<bool>(
  Hive.box('settings').get('localSyncAutomatic', defaultValue: false),
);

final localSyncLastSyncedAt = ValueNotifier<DateTime?>(
  _readDateTimeSetting('localSyncLastSyncedAt'),
);

// Non-storage notifiers

var sleepTimerNotifier = ValueNotifier<Duration?>(null);

// Server-Notifiers

final announcementURL = ValueNotifier<String?>(null);

DateTime? _readDateTimeSetting(String key) =>
    DateTime.tryParse(Hive.box('settings').get(key)?.toString() ?? '');

void reloadSettingsFromStorage() {
  final settings = Hive.box('settings');

  shouldWeCheckUpdates.value = settings.get(
    'shouldWeCheckUpdates',
    defaultValue: true,
  );
  playNextSongAutomatically.value = settings.get(
    'playNextSongAutomatically',
    defaultValue: true,
  );
  useSystemColor.value = settings.get('useSystemColor', defaultValue: true);
  floatingEffect.value = _readFloatingEffect();
  moodsEnabled.value = settings.get('moodsEnabled', defaultValue: false);
  showPlayerVisualizer.value = settings.get(
    'showPlayerVisualizer',
    defaultValue: false,
  );
  dynamicBackground.value = settings.get(
    'dynamicBackground',
    defaultValue: false,
  );
  dynamicBackgroundV2.value = settings.get(
    'dynamicBackgroundV2',
    defaultValue: false,
  );
  usePureBlackColor.value = _readPureBlack(settings);
  offlineMode.value = settings.get('offlineMode', defaultValue: false);
  globalSearchOnEnter.value = settings.get(
    'globalSearchOnEnter',
    defaultValue: true,
  );
  wrappedEnabled.value = settings.get('wrappedEnabled', defaultValue: true);
  sponsorBlockSupport.value = settings.get(
    'sponsorBlockSupport',
    defaultValue: false,
  );
  externalRecommendations.value = settings.get(
    'externalRecommendations',
    defaultValue: false,
  );
  useProxy.value = settings.get('useProxy', defaultValue: false);
  audioQualitySetting.value = settings.get(
    'audioQuality',
    defaultValue: 'high',
  );
  showAudioQualityBadge.value = settings.get(
    'showAudioQualityBadge',
    defaultValue: false,
  );
  songFadeSeconds.value = _readSongFadeSeconds(settings);
  bufferWholeSong.value =
      settings.get('bufferWholeSong', defaultValue: false) == true;
  preloadNextSongs.value =
      settings.get('preloadNextSongs', defaultValue: true) == true;
  showLocalFiles.value = _readShowLocalFiles(settings);
  interfaceScale.value = _readInterfaceScale();
  startMaximized.value = settings.get('startMaximized', defaultValue: false);
  customTitleBar.value = settings.get('customTitleBar', defaultValue: true);
  compactDesktopPlayer.value = settings.get(
    'compactDesktopPlayer',
    defaultValue: false,
  );
  if (isDesktopPlatform) KeyboardShortcutsManager.reload();
  syncedLyricsEnabled.value = settings.get(
    'syncedLyricsEnabled',
    defaultValue: true,
  );
  equalizerEnabled.value = settings.get(
    'equalizerEnabled',
    defaultValue: false,
  );
  equalizerBandGains.value = _readEqualizerGains();

  final restoredThemeIndex = settings.get('themeIndex', defaultValue: 0);
  if (restoredThemeIndex is int) themeModeSetting = restoredThemeIndex;

  final restoredLanguageCode = settings.get('languageCode', defaultValue: 'en');
  if (restoredLanguageCode is String) {
    languageSetting = getLocaleFromLanguageCode(restoredLanguageCode);
  }

  final restoredOfflineSort = settings.get(
    'offlineSortType',
    defaultValue: OfflineSortType.default_.name,
  );
  if (restoredOfflineSort is String) {
    offlineSortSetting = restoredOfflineSort;
  }

  final restoredAccentColor = settings.get(
    'accentColor',
    defaultValue: 0xff91cef4,
  );
  if (restoredAccentColor is int) {
    primaryColorSetting = Color(restoredAccentColor);
  }

  shuffleNotifier.value = settings.get('shuffleEnabled', defaultValue: false);
  final restoredRepeatIndex = settings.get('repeatMode', defaultValue: 0);
  if (restoredRepeatIndex is int &&
      restoredRepeatIndex >= 0 &&
      restoredRepeatIndex < AudioServiceRepeatMode.values.length) {
    repeatNotifier.value = AudioServiceRepeatMode.values[restoredRepeatIndex];
  }

  localSyncEnabled.value = settings.get(
    'localSyncEnabled',
    defaultValue: false,
  );
  remoteControlEnabled.value =
      settings.get('remoteControlEnabled', defaultValue: false) == true;
  localSyncAutomatic.value = settings.get(
    'localSyncAutomatic',
    defaultValue: false,
  );

  localSyncLastSyncedAt.value = _readDateTimeSetting('localSyncLastSyncedAt');
}
