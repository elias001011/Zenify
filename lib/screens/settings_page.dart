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

import 'package:audio_service/audio_service.dart';
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/constants/app_constants.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/main.dart';
import 'package:musify/screens/local_sync_page.dart';
import 'package:musify/screens/search_page.dart';
import 'package:musify/services/common_services.dart';
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/listening_stats_service.dart';
import 'package:musify/services/local_sync_service.dart';
import 'package:musify/services/moods/moods_preferences.dart';
import 'package:musify/services/moods/moods_service.dart';
import 'package:musify/services/offline_downloads_service.dart';
import 'package:musify/services/playlist_download_service.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/services/router_service.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/services/song_fade.dart';
import 'package:musify/services/update_manager.dart';
import 'package:musify/theme/app_colors.dart';
import 'package:musify/theme/app_themes.dart';
import 'package:musify/utilities/bug_report.dart';
import 'package:musify/utilities/flutter_toast.dart';
import 'package:musify/utilities/language_utils.dart';
import 'package:musify/utilities/platform_utils.dart';
import 'package:musify/utilities/url_launcher.dart';
import 'package:musify/widgets/bottom_sheet_bar.dart';
import 'package:musify/widgets/choice_bar.dart';
import 'package:musify/widgets/confirmation_dialog.dart';
import 'package:musify/widgets/custom_bar.dart';
import 'package:musify/widgets/desktop_settings_section.dart';
import 'package:musify/widgets/dialog_parts.dart';
import 'package:musify/widgets/floating_island.dart';
import 'package:musify/widgets/mini_player_bottom_space.dart';
import 'package:musify/widgets/music_list_surface.dart';
import 'package:musify/widgets/picker.dart';
import 'package:musify/widgets/section_header.dart';
import 'package:musify/widgets/wave_reading_bar.dart';
import 'package:musify/widgets/zenify_connect_settings.dart';

class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final content = Column(
      children: <Widget>[
        _buildPreferencesSection(context),
        _buildAppearanceSection(context),
        _buildPlaybackSection(context),
        ValueListenableBuilder<bool>(
          valueListenable: offlineMode,
          builder: (context, offline, _) => Column(
            children: [
              _buildFeaturesSection(context, offline: offline),
              if (!offline) _buildToolsSection(context),
            ],
          ),
        ),
        const LocalSyncSettingsSection(),
        if (isDesktopPlatform) const DesktopSettingsSection(),
        _buildOthersSection(context),
        const SizedBox(height: 20),
        const MiniPlayerBottomSpace(),
      ],
    );

    return IslandScaffold(
      title: context.l10n!.settings,
      body: SingleChildScrollView(
        padding: readableInset(context, commonSingleChildScrollViewPadding),
        child: content,
      ),
    );
  }

  Widget _buildPreferencesSection(BuildContext context) {
    return Column(
      children: [
        SectionHeader(
          title: context.l10n!.preferences,
          icon: FluentIcons.options_24_filled,
        ),
        CustomBar(
          context.l10n!.language,
          FluentIcons.translate_24_regular,
          borderRadius: commonCustomBarRadiusFirst,
          onTap: () => _showLanguagePicker(context),
        ),
        ValueListenableBuilder<bool>(
          valueListenable: globalSearchOnEnter,
          builder: (context, enabled, _) => CustomBar(
            context.l10n!.globalSearchOnEnter,
            FluentIcons.search_24_regular,
            description: context.l10n!.globalSearchOnEnterDescription,
            borderRadius: isFdroidBuild
                ? commonCustomBarRadiusLast
                : BorderRadius.zero,
            trailing: Switch(
              value: enabled,
              onChanged: (value) {
                globalSearchOnEnter.value = value;
                addOrUpdateData<bool>('settings', 'globalSearchOnEnter', value);
                showToast(context, context.l10n!.settingChangedMsg);
              },
            ),
          ),
        ),
        if (!isFdroidBuild)
          ValueListenableBuilder<bool>(
            valueListenable: shouldWeCheckUpdates,
            builder: (context, value, _) => CustomBar(
              context.l10n!.automaticUpdateChecks,
              FluentIcons.arrow_sync_24_regular,
              description: context.l10n!.automaticUpdateChecksDescription,
              borderRadius: commonCustomBarRadiusLast,
              trailing: Switch(
                value: value,
                onChanged: (value) =>
                    _toggleAutomaticUpdateChecks(context, value),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildAppearanceSection(BuildContext context) {
    final primaryColor = Theme.of(context).colorScheme.primary;
    return Column(
      children: [
        SectionHeader(
          title: context.l10n!.settingsAppearance,
          icon: FluentIcons.color_24_regular,
        ),
        CustomBar(
          context.l10n!.accentColor,
          FluentIcons.color_24_regular,
          borderRadius: commonCustomBarRadiusFirst,
          // The colour in use, which dynamic colour makes differ from the
          // chosen one.
          trailing: Container(
            width: 26,
            height: 26,
            decoration: BoxDecoration(
              color: primaryColor,
              shape: BoxShape.circle,
              border: Border.all(
                color: Theme.of(context).colorScheme.outlineVariant,
              ),
            ),
          ),
          onTap: () => _showAccentColorPicker(context),
        ),
        CustomBar(
          context.l10n!.themeMode,
          FluentIcons.weather_sunny_28_regular,
          onTap: () => _showThemeModePicker(context),
        ),
        if (Theme.of(context).brightness == Brightness.dark)
          CustomBar(
            context.l10n!.pureBlackTheme,
            FluentIcons.color_background_24_regular,
            description: context.l10n!.pureBlackThemeDescription,
            trailing: Switch(
              value: usePureBlackColor.value,
              onChanged: (value) => _togglePureBlack(context, value),
            ),
          ),
        CustomBar(
          context.l10n!.dynamicColor,
          FluentIcons.toggle_left_24_regular,
          description: context.l10n!.dynamicColorDescription,
          trailing: Switch(
            value: useSystemColor.value,
            onChanged: (value) => _toggleSystemColor(context, value),
          ),
        ),
        ChoiceBar<FloatingEffect>(
          title: context.l10n!.floatingEffect,
          icon: FluentIcons.layer_24_regular,
          setting: floatingEffect,
          choices: [
            (
              value: FloatingEffect.solid,
              label: context.l10n!.floatingEffectSolid,
              icon: FluentIcons.square_24_filled,
            ),
            (
              value: FloatingEffect.translucent,
              label: context.l10n!.floatingEffectTranslucent,
              icon: FluentIcons.square_multiple_24_regular,
            ),
            (
              value: FloatingEffect.blurred,
              label: context.l10n!.floatingEffectBlurred,
              icon: FluentIcons.blur_24_regular,
            ),
          ],
          onChosen: (effect) => addOrUpdateData<String>(
            'settings',
            'floatingEffect',
            effect.name,
          ),
        ),
        CustomBar(
          context.l10n!.dynamicBackground,
          FluentIcons.color_24_regular,
          description: context.l10n!.dynamicBackgroundDescription,
          trailing: ValueListenableBuilder<bool>(
            valueListenable: dynamicBackground,
            builder: (context, enabled, _) => Switch(
              value: enabled,
              onChanged: (value) => _toggleDynamicBackground(context, value),
            ),
          ),
        ),
        ListenableBuilder(
          listenable: Listenable.merge([
            dynamicBackground,
            dynamicBackgroundV2,
          ]),
          builder: (context, _) => CustomBar(
            context.l10n!.dynamicBackgroundV2,
            FluentIcons.sparkle_24_regular,
            description: context.l10n!.dynamicBackgroundV2Description,
            trailing: Switch(
              value: dynamicBackgroundV2.value,
              onChanged: dynamicBackground.value
                  ? (value) {
                      addOrUpdateData<bool>(
                        'settings',
                        'dynamicBackgroundV2',
                        value,
                      );
                      dynamicBackgroundV2.value = value;
                    }
                  : null,
            ),
          ),
        ),
        ValueListenableBuilder<bool>(
          valueListenable: showAudioQualityBadge,
          builder: (_, value, __) {
            return CustomBar(
              context.l10n!.audioQualityBadge,
              FluentIcons.badge_24_regular,
              description: context.l10n!.audioQualityBadgeDescription,
              borderRadius: commonCustomBarRadiusLast,
              trailing: Switch(
                value: value,
                onChanged: (value) => _toggleAudioQualityBadge(context, value),
              ),
            );
          },
        ),
      ],
    );
  }

  Widget _buildPlaybackSection(BuildContext context) {
    return Column(
      children: [
        SectionHeader(
          title: context.l10n!.playback,
          icon: FluentIcons.music_note_1_24_regular,
        ),
        CustomBar(
          context.l10n!.audioQuality,
          FluentIcons.music_note_1_24_regular,
          borderRadius: commonCustomBarRadiusFirst,
          onTap: () => _showAudioQualityPicker(context),
        ),
        if (isAndroidPlatform || isDesktopPlatform)
          CustomBar(
            context.l10n!.equalizer,
            FluentIcons.data_histogram_24_regular,
            onTap: () => context.push('/settings/equalizer'),
          ),
        ValueListenableBuilder<int>(
          valueListenable: songFadeSeconds,
          builder: (context, seconds, _) => CustomBar(
            context.l10n!.songFade,
            FluentIcons.arrow_swap_24_regular,
            description: context.l10n!.songFadeDescription,
            trailing: Text(
              _songFadeLabel(context, seconds),
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            onTap: () => _showSongFadePicker(context),
          ),
        ),
        if (isAndroidPlatform)
          ValueListenableBuilder<bool>(
            valueListenable: bufferWholeSong,
            builder: (context, value, _) => CustomBar(
              context.l10n!.bufferWholeSong,
              FluentIcons.arrow_download_24_regular,
              description: context.l10n!.bufferWholeSongDescription,
              trailing: Switch(
                value: value,
                onChanged: (value) {
                  addOrUpdateData<bool>('settings', 'bufferWholeSong', value);
                  bufferWholeSong.value = value;
                  showToast(context, context.l10n!.settingChangedMsg);
                },
              ),
            ),
          ),
        ValueListenableBuilder<bool>(
          valueListenable: preloadNextSongs,
          builder: (context, value, _) => CustomBar(
            context.l10n!.preloadNextSongs,
            FluentIcons.flash_24_regular,
            description: context.l10n!.preloadNextSongsDescription,
            trailing: Switch(
              value: value,
              onChanged: (value) {
                addOrUpdateData<bool>('settings', 'preloadNextSongs', value);
                preloadNextSongs.value = value;
                showToast(context, context.l10n!.settingChangedMsg);
              },
            ),
          ),
        ),
        const WaveReadingBar(),
        ValueListenableBuilder<bool>(
          valueListenable: syncedLyricsEnabled,
          builder: (_, value, __) {
            return CustomBar(
              context.l10n!.syncedLyrics,
              FluentIcons.text_quote_24_regular,
              description: context.l10n!.syncedLyricsDescription,
              borderRadius: commonCustomBarRadiusLast,
              trailing: Switch(
                value: value,
                onChanged: (value) => _toggleSyncedLyrics(context, value),
              ),
            );
          },
        ),
      ],
    );
  }

  Widget _buildFeaturesSection(BuildContext context, {required bool offline}) {
    return Column(
      children: [
        SectionHeader(
          title: context.l10n!.settingsFeatures,
          icon: FluentIcons.sparkle_24_regular,
        ),
        ValueListenableBuilder<bool>(
          valueListenable: showLocalFiles,
          builder: (_, value, __) {
            return CustomBar(
              context.l10n!.localFilesToggle,
              FluentIcons.music_note_2_24_regular,
              description: context.l10n!.localFilesToggleDescription,
              borderRadius: commonCustomBarRadiusFirst,
              trailing: Switch(
                value: value,
                onChanged: (value) => _toggleLocalFiles(context, value),
              ),
            );
          },
        ),
        ValueListenableBuilder<bool>(
          valueListenable: wrappedEnabled,
          builder: (_, value, __) {
            return CustomBar(
              context.l10n!.listeningStats,
              FluentIcons.clock_24_regular,
              description: context.l10n!.listeningStatsDescription,
              trailing: Switch(
                value: value,
                onChanged: (value) => _toggleWrapped(context, value),
              ),
            );
          },
        ),
        ValueListenableBuilder<bool>(
          valueListenable: useProxy,
          builder: (_, value, __) {
            return CustomBar(
              context.l10n!.useProxy,
              FluentIcons.shield_24_regular,
              description: context.l10n!.useProxyDescription,
              trailing: Switch(
                value: value,
                onChanged: (value) {
                  useProxy.value = value;
                  addOrUpdateData<bool>('settings', 'useProxy', value);
                  showToast(context, context.l10n!.settingChangedMsg);
                },
              ),
            );
          },
        ),
        if (isAndroidPlatform || isDesktopPlatform)
          const ZenifyConnectSettings(),
        CustomBar(
          context.l10n!.offlineMode,
          FluentIcons.cloud_off_24_regular,
          description: context.l10n!.offlineModeDescription,
          borderRadius: offline ? commonCustomBarRadiusLast : BorderRadius.zero,
          trailing: Switch(
            value: offline,
            onChanged: (value) => _toggleOfflineMode(context, value),
          ),
        ),
        if (!offline) ...[
          ValueListenableBuilder<bool>(
            valueListenable: sponsorBlockSupport,
            builder: (_, value, __) {
              return Column(
                children: [
                  CustomBar(
                    'SponsorBlock',
                    FluentIcons.cut_24_regular,
                    description: context.l10n!.sponsorBlockDescription,
                    trailing: Switch(
                      value: value,
                      onChanged: (value) => _toggleSponsorBlock(context, value),
                    ),
                  ),
                  if (value) _buildSponsorBlockPreparation(context),
                ],
              );
            },
          ),
          ValueListenableBuilder<bool>(
            valueListenable: playNextSongAutomatically,
            builder: (_, value, __) {
              return CustomBar(
                context.l10n!.automaticSongPicker,
                FluentIcons.music_note_2_play_20_regular,
                description: context.l10n!.automaticSongPickerDescription,
                trailing: Switch(
                  value: value,
                  onChanged: (value) {
                    _toggleAutoPlayNext(context, value);
                    showToast(context, context.l10n!.settingChangedMsg);
                  },
                ),
              );
            },
          ),
          ValueListenableBuilder<bool>(
            valueListenable: moodsEnabled,
            builder: (_, value, __) {
              return CustomBar(
                context.l10n!.moodsSetting,
                FluentIcons.wand_24_regular,
                description: context.l10n!.moodsSettingDescription,
                trailing: Switch(
                  value: value,
                  onChanged: (value) {
                    moodsEnabled.value = value;
                    addOrUpdateData<bool>('settings', 'moodsEnabled', value);
                    // Off, nothing of theirs stays behind but the user's own
                    // choices, kept in case they come back.
                    if (!value) moodsService.clearCache();
                    showToast(context, context.l10n!.settingChangedMsg);
                  },
                ),
              );
            },
          ),
          ValueListenableBuilder<bool>(
            valueListenable: externalRecommendations,
            builder: (_, value, __) {
              return CustomBar(
                context.l10n!.externalRecommendations,
                FluentIcons.channel_share_24_regular,
                description: context.l10n!.externalRecommendationsDescription,
                borderRadius: commonCustomBarRadiusLast,
                trailing: Switch(
                  value: value,
                  onChanged: (value) =>
                      _toggleExternalRecommendations(context, value),
                ),
              );
            },
          ),
        ],
      ],
    );
  }

  /// Progress of checking the downloaded songs, under the SponsorBlock
  /// switch. The state lives outside this screen, so leaving and coming
  /// back shows the run as it stands.
  Widget _buildSponsorBlockPreparation(BuildContext context) {
    final l10n = context.l10n!;
    return ValueListenableBuilder<SponsorBlockPreparationState>(
      valueListenable: sponsorBlockPreparation,
      builder: (context, state, _) => ValueListenableBuilder<List>(
        valueListenable: userOfflineSongs,
        builder: (context, _, _) {
          final counts = sponsorBlockDownloadCounts;
          final remaining = counts.total - counts.checked;
          final colorScheme = Theme.of(context).colorScheme;
          return MusicListSurface(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(78, 2, 12, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l10n.sponsorBlockPreparation,
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      fontSize: 15,
                      color: colorScheme.onSurface,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    [
                      l10n.sponsorBlockPreparationProgress(
                        counts.checked,
                        counts.total,
                      ),
                      if (state.failed > 0 && !state.running && remaining > 0)
                        l10n.sponsorBlockPreparationFailed(state.failed),
                    ].join(' · '),
                    style: Theme.of(context).textTheme.bodySmall
                        ?.copyWith(color: colorScheme.onSurfaceVariant),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: LinearProgressIndicator(
                          value: counts.total == 0
                              ? 0
                              : counts.checked / counts.total,
                        ),
                      ),
                      const SizedBox(width: 12),
                      if (state.running)
                        TextButton(
                          onPressed: cancelSponsorBlockPreparation,
                          child: Text(l10n.cancel),
                        )
                      else if (remaining > 0)
                        TextButton(
                          onPressed: () =>
                              unawaited(startSponsorBlockPreparation()),
                          child: Text(l10n.sponsorBlockCheckRemaining),
                        )
                      else
                        Icon(
                          FluentIcons.checkmark_circle_24_regular,
                          color: colorScheme.primary,
                        ),
                    ],
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildToolsSection(BuildContext context) {
    return Column(
      children: [
        SectionHeader(
          title: context.l10n!.tools,
          icon: FluentIcons.toolbox_24_filled,
        ),
        CustomBar(
          context.l10n!.clearCache,
          FluentIcons.broom_24_regular,
          borderRadius: commonCustomBarRadiusFirst,
          onTap: () async {
            // Stop background readers before deleting their persistent cache.
            await moodsService.clearCache();
            final cleared = await clearCache();
            showToast(
              context,
              cleared ? '${context.l10n!.cacheMsg}!' : context.l10n!.error,
            );
          },
        ),
        CustomBar(
          context.l10n!.clearSearchHistory,
          FluentIcons.history_24_regular,
          onTap: () => _showConfirmationDialog(
            context: context,
            confirmationMessage: context.l10n!.clearSearchHistoryQuestion,
            onSubmit: () {
              searchHistoryNotifier.value = [];
              addOrUpdateData('user', 'searchHistory', <dynamic>[]);
              showToast(context, '${context.l10n!.searchHistoryMsg}!');
            },
          ),
        ),
        CustomBar(
          context.l10n!.clearRecentlyPlayed,
          FluentIcons.receipt_play_24_regular,
          onTap: () => _showConfirmationDialog(
            context: context,
            confirmationMessage: context.l10n!.clearRecentlyPlayedQuestion,
            onSubmit: () {
              userRecentlyPlayed.value = [];
              addOrUpdateData('user', 'recentlyPlayedSongs', <dynamic>[]);
              showToast(context, '${context.l10n!.recentlyPlayedMsg}!');
            },
          ),
        ),
        CustomBar(
          context.l10n!.clearListeningStats,
          FluentIcons.clock_24_regular,
          onTap: () => _showConfirmationDialog(
            context: context,
            confirmationMessage: context.l10n!.clearListeningStatsQuestion,
            submitMessage: context.l10n!.delete,
            isDangerous: true,
            onSubmit: () async {
              audioHandler.resetListeningStatsSession(flushStats: false);
              await listeningStatsService.clearStats();
              audioHandler.startListeningStatsSessionIfNeeded();
              if (context.mounted) {
                showToast(context, '${context.l10n!.listeningStatsCleared}!');
              }
            },
          ),
        ),
        CustomBar(
          context.l10n!.deleteDownloads,
          FluentIcons.delete_24_regular,
          onTap: () => _showConfirmationDialog(
            context: context,
            confirmationMessage: context.l10n!.deleteDownloadsQuestion,
            submitMessage: context.l10n!.delete,
            isDangerous: true,
            onSubmit: () async {
              try {
                await offlinePlaylistService.deleteAllDownloads();
                if (context.mounted) {
                  showToast(context, context.l10n!.downloadsDeleted);
                }
              } catch (e) {
                if (context.mounted) {
                  showToast(context, context.l10n!.error);
                }
              }
            },
          ),
        ),
        CustomBar(
          context.l10n!.importPlaylist,
          FluentIcons.arrow_upload_24_regular,
          onTap: () => context.push('/settings/import-spotify-playlist'),
        ),
        CustomBar(
          context.l10n!.exportPlaylistsCsv,
          FluentIcons.arrow_download_24_regular,
          onTap: () => context.push('/settings/export-playlists'),
        ),
        CustomBar(
          context.l10n!.backupUserData,
          FluentIcons.cloud_sync_24_regular,
          onTap: () => _backupUserData(context),
        ),
        CustomBar(
          context.l10n!.restoreUserData,
          FluentIcons.cloud_add_24_regular,
          borderRadius: isFdroidBuild
              ? commonCustomBarRadiusLast
              : BorderRadius.zero,
          onTap: () async {
            final mode = await _chooseRestoreMode(context);
            if (mode == null || !context.mounted) return;
            var storageChanged = false;
            Future<void> Function()? resumeConnect;
            try {
              // Readers must not access Hive while restore closes its boxes.
              await moodsService.clearCache();
              await LocalSyncService.instance.pauseForStorageRestore();
              if (!context.mounted) return;
              resumeConnect = await Musify.pauseConnectForStorage(context);
              if (!context.mounted) return;
              final result = await restoreData(
                context,
                mode: mode,
                onStorageChanged: (changed) => storageChanged = changed,
              );
              if (result.success) {
                // Generated playlists belonged to the previous library.
                await moodsService.clearCache();
                reloadSongLibraryStateFromStorage();
                reloadPlaylistLibraryStateFromStorage();
                reloadMoodsFromStorage();
                if (mode == BackupRestoreMode.replace) {
                  reloadSettingsFromStorage();
                  reloadSearchHistoryFromStorage();
                  listeningStatsService.reload();
                  await audioHandler.setShuffleMode(
                    shuffleNotifier.value
                        ? AudioServiceShuffleMode.all
                        : AudioServiceShuffleMode.none,
                  );
                  await audioHandler.setRepeatMode(repeatNotifier.value);
                  themeMode = getThemeMode(themeModeSetting);
                  brightness = getBrightnessFromThemeMode(themeMode);
                  if (context.mounted) {
                    await Musify.updateAppState(
                      context,
                      newThemeMode: themeMode,
                      newLocale: languageSetting,
                      newAccentColor: primaryColorSetting,
                      useSystemColor: useSystemColor.value,
                    );
                    NavigationManager.refreshRouter();
                  }
                }
              }
              if (context.mounted) {
                showToast(
                  context,
                  result.message,
                  icon: result.success
                      ? null
                      : FluentIcons.error_circle_24_regular,
                );
              }
            } catch (e, str) {
              logger.log('Error restoring data', error: e, stackTrace: str);
              if (context.mounted) {
                showToast(
                  context,
                  context.l10n!.error,
                  icon: FluentIcons.error_circle_24_regular,
                );
              }
            } finally {
              try {
                await LocalSyncService.instance.resumeAfterStorageRestore(
                  storageChanged: storageChanged,
                );
              } finally {
                await resumeConnect?.call();
              }
            }
          },
        ),
        if (!isFdroidBuild)
          CustomBar(
            context.l10n!.downloadAppUpdate,
            FluentIcons.arrow_download_24_regular,
            borderRadius: commonCustomBarRadiusLast,
            onTap: () => checkAppUpdates(manual: true),
          ),
      ],
    );
  }

  Widget _buildOthersSection(BuildContext context) {
    return Column(
      children: [
        SectionHeader(
          title: context.l10n!.others,
          icon: FluentIcons.more_circle_24_filled,
        ),
        CustomBar(
          context.l10n!.licenses,
          FluentIcons.document_24_regular,
          borderRadius: commonCustomBarRadiusFirst,
          onTap: () => NavigationManager.router.go('/settings/license'),
        ),
        CustomBar(
          context.l10n!.translate,
          FluentIcons.translate_24_regular,
          description: context.l10n!.translateDescription,
          onTap: () => launchURL(
            Uri.parse(
              'https://github.com/elias001011/Zenify/blob/master/CONTRIBUTING.md',
            ),
          ),
        ),
        CustomBar(
          context.l10n!.reportBug,
          FluentIcons.bug_24_regular,
          description: context.l10n!.reportBugDescription,
          onTap: () => launchURL(feedbackUri()),
        ),
        ValueListenableBuilder<int>(
          valueListenable: logger.logCount,
          builder: (context, logCount, _) => CustomBar(
            '${context.l10n!.copyLogs} ($logCount)',
            FluentIcons.error_circle_24_regular,
            onTap: () async =>
                showToast(context, await logger.copyLogs(context)),
          ),
        ),
        CustomBar(
          context.l10n!.about,
          FluentIcons.book_information_24_regular,
          borderRadius: commonCustomBarRadiusLast,
          onTap: () => NavigationManager.router.go('/settings/about'),
        ),
      ],
    );
  }

  void _showAccentColorPicker(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    showPicker(
      context,
      title: context.l10n!.accentColor,
      content: GridView.builder(
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 5,
          mainAxisSpacing: 12,
          crossAxisSpacing: 12,
        ),
        shrinkWrap: true,
        itemCount: availableColors.length,
        itemBuilder: (context, index) {
          final color = availableColors[index];
          final isSelected = color == primaryColorSetting;

          return Material(
            color: color,
            shape: CircleBorder(
              side: isSelected
                  ? BorderSide(color: colorScheme.onSurface, width: 3)
                  : BorderSide.none,
            ),
            child: InkWell(
              mouseCursor: WidgetStateMouseCursor.clickable,
              customBorder: const CircleBorder(),
              onTap: () => _selectAccentColor(context, color),
              child: isSelected
                  ? Center(
                      child: Icon(
                        FluentIcons.checkmark_20_filled,
                        color: color.computeLuminance() > 0.5
                            ? Colors.black
                            : Colors.white,
                        size: 24,
                      ),
                    )
                  : null,
            ),
          );
        },
      ),
    );
  }

  void _selectAccentColor(BuildContext context, Color color) {
    addOrUpdateData<int>('settings', 'accentColor', color.toARGB32());
    Musify.updateAppState(
      context,
      newAccentColor: color,
      useSystemColor: false,
    );
    showToast(context, context.l10n!.accentChangeMsg);
    Navigator.of(context, rootNavigator: true).pop();
  }

  void _showThemeModePicker(BuildContext context) {
    final availableModes = [ThemeMode.system, ThemeMode.light, ThemeMode.dark];
    final modeIcons = [
      if (isDesktopPlatform)
        FluentIcons.desktop_24_regular
      else
        FluentIcons.phone_24_regular,
      FluentIcons.weather_sunny_24_regular,
      FluentIcons.weather_moon_24_regular,
    ];
    final modeNames = [
      context.l10n!.themeModeSystem,
      context.l10n!.themeModeLight,
      context.l10n!.themeModeDark,
    ];

    showPicker(
      context,
      title: context.l10n!.themeMode,
      content: ListView(
        shrinkWrap: true,
        children: [
          for (var index = 0; index < availableModes.length; index++)
            BottomSheetBar(
              modeNames[index],
              () {
                addOrUpdateData<int>(
                  'settings',
                  'themeIndex',
                  availableModes[index].index,
                );
                Musify.updateAppState(
                  context,
                  newThemeMode: availableModes[index],
                );
                Navigator.of(context, rootNavigator: true).pop();
              },
              themeMode == availableModes[index],
              icon: modeIcons[index],
            ),
        ],
      ),
    );
  }

  void _showLanguagePicker(BuildContext context) {
    final availableLanguages = appLanguages.toList();
    final activeLanguageCode = Localizations.localeOf(context).languageCode;
    final activeScriptCode = Localizations.localeOf(context).scriptCode;
    final activeLanguageFullCode = activeScriptCode != null
        ? '$activeLanguageCode-$activeScriptCode'
        : activeLanguageCode;

    showPicker(
      context,
      title: context.l10n!.language,
      height: 460,
      content: ListView.builder(
        padding: commonListViewBottomPadding,
        itemCount: availableLanguages.length,
        itemBuilder: (context, index) {
          final language = availableLanguages[index];
          final newLocale = getLocaleFromLanguageCode(language);
          final newLocaleFullCode = newLocale.scriptCode != null
              ? '${newLocale.languageCode}-${newLocale.scriptCode}'
              : newLocale.languageCode;

          return BottomSheetBar(getLanguageDisplayName(context, language), () {
            addOrUpdateData<String>(
              'settings',
              'languageCode',
              newLocaleFullCode,
            );
            Musify.updateAppState(context, newLocale: newLocale);
            showToast(context, context.l10n!.languageMsg);
            Navigator.of(context, rootNavigator: true).pop();
          }, activeLanguageFullCode == newLocaleFullCode);
        },
      ),
    );
  }

  void _showAudioQualityPicker(BuildContext context) {
    final availableQualities = ['low', 'medium', 'high'];
    final qualityNames = [
      context.l10n!.audioQualityLow,
      context.l10n!.audioQualityMedium,
      context.l10n!.audioQualityHigh,
    ];
    const qualityIcons = [
      FluentIcons.speaker_1_24_regular,
      FluentIcons.speaker_2_24_regular,
      FluentIcons.speaker_2_24_filled,
    ];

    showPicker(
      context,
      title: context.l10n!.audioQuality,
      content: ListView(
        shrinkWrap: true,
        children: [
          for (var index = 0; index < availableQualities.length; index++)
            BottomSheetBar(
              qualityNames[index],
              () {
                addOrUpdateData<String>(
                  'settings',
                  'audioQuality',
                  availableQualities[index],
                );
                audioQualitySetting.value = availableQualities[index];
                showToast(context, context.l10n!.audioQualityMsg);
                Navigator.of(context, rootNavigator: true).pop();
              },
              audioQualitySetting.value == availableQualities[index],
              icon: qualityIcons[index],
            ),
        ],
      ),
    );
  }

  String _songFadeLabel(BuildContext context, int seconds) => seconds == 0
      ? context.l10n!.songFadeOff
      : context.l10n!.songFadeSeconds(seconds);

  void _showSongFadePicker(BuildContext context) {
    showPicker(
      context,
      title: context.l10n!.songFade,
      content: ListView(
        shrinkWrap: true,
        children: [
          for (final seconds in songFadeChoices)
            BottomSheetBar(_songFadeLabel(context, seconds), () {
              songFadeSeconds.value = seconds;
              addOrUpdateData<int>('settings', 'songFadeSeconds', seconds);
              showToast(context, context.l10n!.settingChangedMsg);
              Navigator.of(context, rootNavigator: true).pop();
            }, songFadeSeconds.value == seconds),
        ],
      ),
    );
  }

  Future<BackupRestoreMode?> _chooseRestoreMode(BuildContext context) =>
      showDialog<BackupRestoreMode>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(dialogContext.l10n!.backupRestoreChoice),
          content: Text(dialogContext.l10n!.backupRestoreChoiceDescription),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(dialogContext.l10n!.cancel),
            ),
            TextButton(
              onPressed: () =>
                  Navigator.pop(dialogContext, BackupRestoreMode.replace),
              child: Text(dialogContext.l10n!.backupRestoreReplace),
            ),
            FilledButton(
              onPressed: () =>
                  Navigator.pop(dialogContext, BackupRestoreMode.merge),
              child: Text(dialogContext.l10n!.backupRestoreMerge),
            ),
          ],
        ),
      );

  void _toggleSystemColor(BuildContext context, bool value) {
    addOrUpdateData<bool>('settings', 'useSystemColor', value);
    useSystemColor.value = value;
    Musify.updateAppState(
      context,
      newAccentColor: primaryColorSetting,
      useSystemColor: value,
    );
    showToast(context, context.l10n!.settingChangedMsg);
  }

  void _toggleDynamicBackground(BuildContext context, bool value) {
    addOrUpdateData<bool>('settings', 'dynamicBackground', value);
    dynamicBackground.value = value;
    showToast(context, context.l10n!.settingChangedMsg);
  }

  void _togglePureBlack(BuildContext context, bool value) {
    unawaited(setPureBlack(value));
    Musify.updateAppState(context);
    showToast(context, context.l10n!.settingChangedMsg);
  }

  void _toggleAudioQualityBadge(BuildContext context, bool value) {
    addOrUpdateData<bool>('settings', 'showAudioQualityBadge', value);
    showAudioQualityBadge.value = value;
    showToast(context, context.l10n!.settingChangedMsg);
  }

  void _toggleLocalFiles(BuildContext context, bool value) {
    addOrUpdateData<bool>('settings', 'showLocalFiles', value);
    showLocalFiles.value = value;
    showToast(context, context.l10n!.settingChangedMsg);
  }

  void _toggleSyncedLyrics(BuildContext context, bool value) {
    addOrUpdateData<bool>('settings', 'syncedLyricsEnabled', value);
    syncedLyricsEnabled.value = value;
    showToast(context, context.l10n!.settingChangedMsg);
  }

  Future<void> _toggleWrapped(BuildContext context, bool value) async {
    if (!value) {
      audioHandler.resetListeningStatsSession(
        countCurrentTick: true,
        flushStats: false,
      );
      await listeningStatsService.flush();
    }

    await addOrUpdateData<bool>('settings', 'wrappedEnabled', value);
    wrappedEnabled.value = value;
    listeningStatsService.reload();
    if (value) {
      audioHandler.startListeningStatsSessionIfNeeded();
    }
    if (context.mounted) {
      showToast(context, context.l10n!.settingChangedMsg);
    }
  }

  void _toggleOfflineMode(BuildContext context, bool value) {
    addOrUpdateData<bool>('settings', 'offlineMode', value);
    offlineMode.value = value;
    // Offline stops the preparation where it is; what was checked stays.
    if (value) cancelSponsorBlockPreparation();

    // Trigger router refresh and notify about the change
    NavigationManager.refreshRouter();

    showToast(context, context.l10n!.settingChangedMsg);
  }

  void _toggleSponsorBlock(BuildContext context, bool value) {
    addOrUpdateData<bool>('settings', 'sponsorBlockSupport', value);
    sponsorBlockSupport.value = value;
    if (!value) {
      // Off stops the preparation; the segments already stored stay.
      cancelSponsorBlockPreparation();
    }
    showToast(context, context.l10n!.settingChangedMsg);
    if (value) _offerSponsorBlockPreparation(context);
  }

  /// Turning SponsorBlock on with downloaded songs it has not been asked
  /// about offers to check them now, so their segments are there offline.
  void _offerSponsorBlockPreparation(BuildContext context) {
    final unchecked = sponsorBlockUncheckedDownloads;
    if (unchecked == 0) return;
    final l10n = context.l10n!;
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        icon: Icon(
          FluentIcons.cut_24_regular,
          color: Theme.of(dialogContext).colorScheme.primary,
          size: 32,
        ),
        title: Text(
          l10n.sponsorBlockPrepareDialogTitle,
          style: TextStyle(
            color: Theme.of(dialogContext).colorScheme.onSurface,
            fontWeight: FontWeight.w600,
          ),
        ),
        content: Text(
          l10n.sponsorBlockPrepareDialogMessage(unchecked),
          style: TextStyle(
            color: Theme.of(dialogContext).colorScheme.onSurfaceVariant,
          ),
          textAlign: TextAlign.center,
        ),
        actionsAlignment: MainAxisAlignment.center,
        actions: [
          const DialogCancel(),
          DialogConfirm(
            label: l10n.sponsorBlockPrepareNow,
            onPressed: () {
              Navigator.of(dialogContext).pop();
              unawaited(startSponsorBlockPreparation());
            },
          ),
        ],
      ),
    );
  }

  void _toggleAutoPlayNext(BuildContext context, bool value) {
    addOrUpdateData<bool>('settings', 'playNextSongAutomatically', value);
    playNextSongAutomatically.value = value;
    showToast(context, context.l10n!.settingChangedMsg);
  }

  void _toggleAutomaticUpdateChecks(BuildContext context, bool value) {
    addOrUpdateData<bool>('settings', 'shouldWeCheckUpdates', value);
    shouldWeCheckUpdates.value = value;
    showToast(context, context.l10n!.settingChangedMsg);
  }

  void _toggleExternalRecommendations(BuildContext context, bool value) {
    addOrUpdateData<bool>('settings', 'externalRecommendations', value);
    externalRecommendations.value = value;
    showToast(context, context.l10n!.settingChangedMsg);
  }

  void _showConfirmationDialog({
    required BuildContext context,
    required String confirmationMessage,
    required VoidCallback onSubmit,
    String? submitMessage,
    bool isDangerous = false,
  }) {
    showDialog(
      context: context,
      builder: (BuildContext context) {
        return ConfirmationDialog(
          submitMessage: submitMessage ?? context.l10n!.clear,
          confirmationMessage: confirmationMessage,
          isDangerous: isDangerous,
          onCancel: () => Navigator.of(context).pop(),
          onSubmit: () {
            Navigator.of(context).pop();
            onSubmit();
          },
        );
      },
    );
  }

  Future<void> _backupUserData(BuildContext context) async {
    try {
      final result = await backupData(context);
      if (context.mounted) {
        showToast(
          context,
          result.message,
          icon: result.success ? null : FluentIcons.error_circle_24_regular,
        );
      }
    } catch (e, stackTrace) {
      logger.log('Error backing up data', error: e, stackTrace: stackTrace);
      if (context.mounted) {
        showToast(
          context,
          context.l10n!.error,
          icon: FluentIcons.error_circle_24_regular,
        );
      }
    }
  }
}
