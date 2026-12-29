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

import 'package:app_links/app_links.dart';
import 'package:audio_service/audio_service.dart';
import 'package:audio_service_platform_interface/audio_service_platform_interface.dart';
import 'package:dynamic_color/dynamic_color.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/constants/app_constants.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/localization/app_localizations.dart';
import 'package:musify/screens/local_sync_page.dart';
import 'package:musify/services/audio_levels.dart';
import 'package:musify/services/audio_service.dart';
import 'package:musify/services/cast_manager.dart';
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/desktop_window_service.dart';
import 'package:musify/services/download_manager.dart';
import 'package:musify/services/download_notifications.dart';
import 'package:musify/services/downloads_location_service.dart';
import 'package:musify/services/install_config_service.dart';
import 'package:musify/services/io_service.dart';
import 'package:musify/services/keyboard_shortcuts_manager.dart';
import 'package:musify/services/linux_media_controls.dart';
import 'package:musify/services/listening_stats_service.dart';
import 'package:musify/services/local_files_service.dart';
import 'package:musify/services/local_sync_service.dart';
import 'package:musify/services/logger_service.dart';
import 'package:musify/services/media_artwork.dart';
import 'package:musify/services/notification_audio_handler.dart';
import 'package:musify/services/playlist_download_service.dart';
import 'package:musify/services/playlist_sharing.dart';
import 'package:musify/services/playlists_manager.dart';
import 'package:musify/services/router_service.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/services/unavailable_songs.dart';
import 'package:musify/services/update_manager.dart';
import 'package:musify/services/windows_media_controls.dart';
import 'package:musify/services/zenify_connect_playback.dart';
import 'package:musify/services/zenify_connect_service.dart';
import 'package:musify/theme/app_themes.dart';
import 'package:musify/utilities/cover_image.dart';
import 'package:musify/utilities/flutter_toast.dart';
import 'package:musify/utilities/language_utils.dart';
import 'package:musify/utilities/platform_utils.dart';
import 'package:musify/utilities/playlist_utils.dart';
import 'package:musify/utilities/shared_playlist_dialog.dart';
import 'package:musify/utilities/sharing_intent.dart';
import 'package:musify/utilities/startup_support.dart';
import 'package:musify/widgets/dialog_parts.dart';
import 'package:musify/widgets/music_list_surface.dart';
import 'package:musify/widgets/spotify_import_intro.dart';
import 'package:path_provider/path_provider.dart';
import 'package:receive_sharing_intent/receive_sharing_intent.dart';

late MusifyAudioHandler audioHandler;

/// Set once [audioHandler] exists: the window can be closed before that, and
/// there is then no volume to flush.
var audioHandlerReady = false;
LinuxMediaControls? linuxMediaControls;
WindowsMediaControls? windowsMediaControls;
StreamSubscription<String?>? sharingIntentSubscription;
StreamSubscription<Uri?>? appLinksSubscription;

final logger = Logger();
final appLinks = AppLinks();

bool isFdroidBuild = false;
bool isUpdateChecked = false;

class Musify extends StatefulWidget {
  const Musify({super.key});

  static Future<Future<void> Function()?> pauseConnectForStorage(
    BuildContext context,
  ) async {
    final state = context.findAncestorStateOfType<_MusifyState>();
    if (state == null) return null;
    state._connectStoragePaused = true;
    try {
      await state._configureConnect();
    } catch (_) {
      state._connectStoragePaused = false;
      rethrow;
    }
    return () async {
      if (!state.mounted) return;
      state._connectStoragePaused = false;
      await state._configureConnect();
    };
  }

  static Future<void> updateAppState(
    BuildContext context, {
    ThemeMode? newThemeMode,
    Locale? newLocale,
    Color? newAccentColor,
    bool? useSystemColor,
  }) async {
    context.findAncestorStateOfType<_MusifyState>()!.changeSettings(
      newThemeMode: newThemeMode,
      newLocale: newLocale,
      newAccentColor: newAccentColor,
      systemColorStatus: useSystemColor,
    );
  }

  @override
  _MusifyState createState() => _MusifyState();
}

class _MusifyState extends State<Musify> with WidgetsBindingObserver {
  ZenifyConnectPlayback? _connectPlayback;
  bool _connectStoragePaused = false;

  void _onConnectSettingChanged() => unawaited(_configureConnect());

  Future<void> _configureConnect({bool shuttingDown = false}) async {
    final enabled =
        !shuttingDown &&
        !_connectStoragePaused &&
        remoteControlEnabled.value &&
        !offlineMode.value &&
        (isAndroidPlatform || isDesktopPlatform);
    if (!enabled && _connectPlayback == null) return;
    try {
      final playback = _connectPlayback ??= ZenifyConnectPlayback(audioHandler);
      await ZenifyConnectService.instance.configure(
        discover: enabled,
        receive: enabled,
        discoverOnDemand: true,
        name: isAndroidPlatform ? 'Android' : Platform.localHostname,
        receiver: enabled ? playback : null,
        canReceive: enabled ? () => playback.canReceive : null,
        approvePairing: enabled
            ? (request) => _approveConnectPairing(request, incoming: true)
            : null,
        approveOutgoing: enabled
            ? (request) => _approveConnectPairing(request, incoming: false)
            : null,
        onSwapRequested: enabled ? _takeOverFrom : null,
        onTakeoverFromPeer: enabled
            ? () =>
                  CastManager.activeSession?.releaseForSwap() ?? Future.value()
            : null,
      );
    } catch (error, stackTrace) {
      logger.log(
        'Zenify Connect configuration failed',
        error: error,
        stackTrace: stackTrace,
      );
      if (_connectStoragePaused && !shuttingDown) rethrow;
    }
  }

  Future<void> _takeOverFrom(ZenifyConnectPeer peer) async {
    final result = await CastManager.instance.connectZenify(peer);
    final context = NavigationManager.parentNavigatorKey.currentContext;
    if (context == null || !context.mounted) return;
    if (result == CastConnectResult.failed) {
      showToast(context, context.l10n!.castFailed);
    } else if (result == CastConnectResult.peerTooOld) {
      showToast(context, context.l10n!.castPeerTooOld);
    }
  }

  Future<bool> _approveConnectPairing(
    ZenifyConnectPairingRequest request, {
    required bool incoming,
  }) async {
    final navigator = NavigationManager.parentNavigatorKey.currentState;
    if (!mounted ||
        !remoteControlEnabled.value ||
        offlineMode.value ||
        navigator == null ||
        _connectStoragePaused) {
      return false;
    }
    // The device that asked consents by choosing the other one, and shows the
    // code in its cast list; only the device asked has to answer.
    if (!incoming) return true;

    // An unfocused desktop window is inactive but visible: the dialog
    // still shows where the person goes to confirm the code.
    if (!zenifyConnectAppInView(WidgetsBinding.instance.lifecycleState)) {
      return false;
    }

    final route = DialogRoute<bool>(
      context: navigator.context,
      builder: (context) {
        final l10n = context.l10n!;
        return AlertDialog(
          title: Text(l10n.zenifyConnectPair),
          content: Text(
            l10n.zenifyConnectPairMessage(request.deviceName, request.code),
          ),
          actions: [
            DialogSecondary(
              onPressed: () => Navigator.of(context).pop(false),
              label: l10n.no,
            ),
            DialogConfirm(
              onPressed: () => Navigator.of(context).pop(true),
              label: l10n.yes,
            ),
          ],
        );
      },
    );
    var answered = false;
    final result = navigator.push(route).whenComplete(() => answered = true);
    unawaited(
      request.ended.then((_) {
        if (!answered && navigator.mounted && route.isActive) {
          navigator.removeRoute(route, false);
        }
      }),
    );
    return await result == true;
  }

  void changeSettings({
    ThemeMode? newThemeMode,
    Locale? newLocale,
    Color? newAccentColor,
    bool? systemColorStatus,
  }) {
    setState(() {
      if (newThemeMode != null) {
        themeMode = newThemeMode;
        brightness = getBrightnessFromThemeMode(newThemeMode);
      }
      if (newLocale != null) {
        languageSetting = newLocale;
      }
      if (newAccentColor != null) {
        if (systemColorStatus != null &&
            useSystemColor.value != systemColorStatus) {
          useSystemColor.value = systemColorStatus;
          addOrUpdateData<bool>(
            'settings',
            'useSystemColor',
            systemColorStatus,
          );
        }
        primaryColorSetting = newAccentColor;
      }
    });
  }

  /// Tells once what failed in a run of downloads, however many playlists
  /// it had.
  void _onDownloadsEnded() {
    final batch = DownloadManager.instance.batch.value;
    final context = NavigationManager().context;
    if (batch == null || !context.mounted) return;
    final l10n = context.l10n!;
    showToast(
      context,
      batch.unavailable > 0
          ? l10n.downloadFailuresUnavailable(batch.failed, batch.unavailable)
          : l10n.downloadFailuresCount(batch.failed),
    );
  }

  @override
  void initState() {
    super.initState();

    WidgetsBinding.instance.addObserver(this);
    DownloadManager.instance.batch.addListener(_onDownloadsEnded);
    DownloadNotifications.instance.attach(
      openDownloads: () =>
          NavigationManager.router.go(NavigationManager.downloadsPath),
    );

    if (isMobilePlatform) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    }

    final platformDispatcher = PlatformDispatcher.instance;

    // This callback is called every time the brightness changes.
    platformDispatcher.onPlatformBrightnessChanged = () {
      if (themeMode == ThemeMode.system) {
        setState(() {
          brightness = platformDispatcher.platformBrightness;
        });
      }
    };

    offlineMode.addListener(_onOfflineModeChanged);
    remoteControlEnabled.addListener(_onConnectSettingChanged);
    _onConnectSettingChanged();
    LocalSyncService.instance.incomingPairingRequest.addListener(
      showIncomingPairingDialog,
    );

    if (isMobilePlatform) {
      sharingIntentSubscription = ReceiveSharingIntent.getTextStream().listen(
        (String? value) async {
          await consumeYoutubeSharedTextIntent(
            value,
            audioHandler: audioHandler,
            onError: (error, stackTrace) {
              logger.log(
                'Error while playing shared song:',
                error: error,
                stackTrace: stackTrace,
              );
            },
          );
        },
        onError: (err) {
          logger.log('getTextStream error:', error: err);
        },
      );
    }

    try {
      LicenseRegistry.addLicense(() async* {
        final license = await rootBundle.loadString(
          'assets/licenses/paytone.txt',
        );
        yield LicenseEntryWithLineBreaks(['paytoneOne'], license);
      });
    } catch (e, stackTrace) {
      logger.log(
        'License Registration Error',
        error: e,
        stackTrace: stackTrace,
      );
    }

    if (!offlineMode.value) unawaited(fetchAnnouncement());
    // Once the app has settled: covers picked by older versions are large.
    unawaited(
      Future<void>.delayed(const Duration(seconds: 20), shrinkStoredCovers),
    );

    if (!isFdroidBuild &&
        shouldWeCheckUpdates.value &&
        !isUpdateChecked &&
        kReleaseMode) {
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (!offlineMode.value) {
          checkAppUpdates();
        }
        isUpdateChecked = true;
      });
    }

    _scheduleSpotifyImportIntro();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    ZenifyConnectService.instance.setAppForeground(
      zenifyConnectAppInView(state),
    );
    if (state == AppLifecycleState.resumed) {
      unawaited(LocalSyncService.instance.syncOnResume());
      _onConnectSettingChanged();
    }
    super.didChangeAppLifecycleState(state);
    // Persist listening stats when the app leaves the foreground. This is the
    // reliable moment to snapshot and flush: unlike widget dispose, these
    // callbacks are delivered before the OS suspends or terminates the process.
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      listeningStatsService.recordListeningSessionProgress(
        wasPlaying:
            audioHandler.audioPlayer.playing ||
            (CastManager.activeSession?.isPlaying ?? false),
      );
      unawaited(listeningStatsService.flush());
      unawaited(audioHandler.persistPlaybackState());
      unawaited(audioHandler.flushVolume());
      // These two write after a short delay, which the OS may not allow.
      unavailableSongs.flush();
      DownloadManager.instance.flush();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    DownloadManager.instance.batch.removeListener(_onDownloadsEnded);
    offlineMode.removeListener(_onOfflineModeChanged);
    remoteControlEnabled.removeListener(_onConnectSettingChanged);
    PlatformDispatcher.instance.onPlatformBrightnessChanged = null;

    LocalSyncService.instance.incomingPairingRequest.removeListener(
      showIncomingPairingDialog,
    );
    _connectPlayback?.dispose();
    unawaited(LocalSyncService.instance.dispose());
    unawaited(linuxMediaControls?.dispose());
    unawaited(windowsMediaControls?.dispose());
    if (_connectPlayback == null) {
      unawaited(Hive.close());
    } else {
      unawaited(_configureConnect(shuttingDown: true).whenComplete(Hive.close));
    }
    unawaited(sharingIntentSubscription?.cancel());
    unawaited(appLinksSubscription?.cancel());
    super.dispose();
  }

  void _onOfflineModeChanged() {
    // Force rebuild when offline mode changes
    setState(() {});
    _scheduleSpotifyImportIntro();
    _onConnectSettingChanged();
  }

  void _scheduleSpotifyImportIntro() {
    if (offlineMode.value || spotifyImportIntroSeen) return;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (!mounted || offlineMode.value) return;
      unawaited(showSpotifyImportIntro(NavigationManager().context));
    });
  }

  @override
  Widget build(BuildContext context) {
    final isDark = brightness == Brightness.dark;
    final iconBrightness = isDark ? Brightness.light : Brightness.dark;

    return DynamicColorBuilder(
      builder: (lightColorScheme, darkColorScheme) {
        final selectedScheme = isDark ? darkColorScheme : lightColorScheme;

        final colorScheme = ColorScheme.fromSeed(
          seedColor: useSystemColor.value && selectedScheme != null
              ? selectedScheme.primary
              : primaryColorSetting,
          brightness: brightness,
        );

        return AnnotatedRegion<SystemUiOverlayStyle>(
          value: SystemUiOverlayStyle(
            statusBarColor: Colors.transparent,
            systemNavigationBarColor: Colors.transparent,
            systemNavigationBarContrastEnforced: true,
            statusBarBrightness: iconBrightness,
            statusBarIconBrightness: iconBrightness,
            systemNavigationBarIconBrightness: iconBrightness,
          ),
          child: MaterialApp.router(
            title: appName,
            themeMode: themeMode,
            darkTheme: getAppTheme(colorScheme),
            theme: getAppTheme(colorScheme),
            localizationsDelegates: [
              AppLocalizations.delegate,
              ...GlobalMaterialLocalizations.delegates,
            ],
            supportedLocales: appSupportedLocales,
            locale: languageSetting,
            routerConfig: NavigationManager.router,
            builder: (context, child) {
              // Inside the theme and the desktop zoom, so toasts measure the
              // same window as the pages they float over.
              final app = ScaffoldMessenger(
                key: toastMessengerKey,
                child: MusicSurfaceTheme(child: child!),
              );
              return isDesktopPlatform
                  ? DesktopTitleBarTheme(
                      child: DesktopInterfaceScale(
                        child: GlobalShortcuts(child: app),
                      ),
                    )
                  : app;
            },
          ),
        );
      },
    );
  }
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final startupError = await initialisation();
  if (startupError != null) {
    runApp(StartupErrorApp(message: startupError));
    return;
  }

  if (isDesktopPlatform) {
    await DesktopWindow.configureMinimumSize();
    await DesktopWindow.configureClientTitleBar(customTitleBar.value);
  }

  if (isDesktopPlatform && startMaximized.value) {
    await DesktopWindow.maximize();
  }

  runApp(const Musify());
}

Future<String?> initialisation() async {
  String? startupError;
  var importedLibrary = false;
  // Folders chosen in the Windows installer, if any.
  final installConfig = isDesktopPlatform
      ? await InstallConfig.load()
      : const InstallConfig();

  try {
    final resolvedDirectory = await _resolveApplicationDirPath();
    applicationDirPath = resolvedDirectory.path;

    if (isDesktopPlatform) {
      // Older desktop builds stored the Hive boxes in the documents
      // directory. Copy them before Hive opens any box in the new location.
      if (resolvedDirectory.isFallback) {
        logger.log(
          'Skipping desktop data migration: application support directory '
          'could not be resolved',
        );
      } else {
        final defaultSupportPath = applicationDirPath;
        applicationDirPath = await installConfig.resolveDataDir(
          defaultSupportPath,
          log: logger.log,
        );
        // Settle an interrupted restore in the data folder before the
        // migration copies anything into it, so copied boxes never land
        // beside a restore journal and its copies. The copy itself
        // refuses a source library whose restore is still journalled.
        Hive.init(applicationDirPath);
        await recoverInterruptedRestore(applicationDirPath);
        importedLibrary = await _copyLegacyDesktopDataIfNeeded(
          applicationDirPath,
          defaultSupportPath,
        );
      }
      Hive.init(applicationDirPath);
    } else {
      await Hive.initFlutter();
    }

    // Settle a backup restore interrupted before it committed, before
    // Hive opens any box. If that cannot be done safely this throws and
    // the startup error screen shows instead: the files stay untouched
    // for the next launch rather than a fresh empty box being opened and
    // written beside the copies.
    await recoverInterruptedRestore(
      isDesktopPlatform
          ? applicationDirPath
          : (await getApplicationDocumentsDirectory()).path,
    );

    await Future.wait([
      Hive.openBox('settings'),
      Hive.openBox('user'),
      Hive.openBox('userNoBackup'),
      Hive.openBox('sponsorBlockSegments'),
      Hive.openBox('cache'),
    ]);
    if (importedLibrary) await forgetImportedSyncIdentity();
    // Copies older builds left pointing at the picker's cache.
    unawaited(
      keepLocalFileCopies()
          .then((_) => loadLocalFileArtwork())
          .then((_) => removeLocalFileLeftovers()),
    );

    // Nothing else removes cache entries nobody asks for again.
    unawaited(cleanupOldCacheEntries());

    unawaited(() async {
      try {
        await LocalSyncService.instance.initialise();
      } catch (e, stackTrace) {
        logger.log(
          'Local sync could not start',
          error: e,
          stackTrace: stackTrace,
        );
      }
    }());

    if (isMobilePlatform) {
      if (isAndroidPlatform) {
        AudioServicePlatform.instance = AndroidNotificationAudioPlatform();
      }
      late final MusifyAudioHandler handler;
      await AudioService.init(
        builder: () {
          handler = MusifyAudioHandler();
          return handler;
        },
        config: const AudioServiceConfig(
          androidNotificationChannelId: 'io.github.elias001011.zenify',
          androidNotificationChannelName: appName,
          androidNotificationIcon: 'drawable/ic_launcher_foreground',
          androidShowNotificationBadge: true,
          androidStopForegroundOnPause: false,
          artDownscaleWidth: 512,
          artDownscaleHeight: 512,
          // Handed to Android Auto on the browsable root. Without the search
          // flag the car never offers a search box, and without the content
          // style keys it falls back to an undifferentiated list of everything.
          androidBrowsableRootExtras: {
            AndroidContentStyle.supportedKey: true,
            AndroidContentStyle.browsableHintKey:
                AndroidContentStyle.gridItemHintValue,
            AndroidContentStyle.playableHintKey:
                AndroidContentStyle.listItemHintValue,
            'android.media.browse.SEARCH_SUPPORTED': true,
          },
        ),
      );
      audioHandler = handler;
      audioHandlerReady = true;
      NavigationManager.instance;
    } else {
      // Init router before the audio engine so a playback failure cannot
      // leave the widget tree without a router.
      NavigationManager.instance;
      try {
        // Use the desktop audio backend without mobile service plugins.
        AudioLevels.configureDesktop();
        JustAudioMediaKit.title = appName;
        JustAudioMediaKit.ensureInitialized();
        audioHandler = MusifyAudioHandler();
        audioHandlerReady = true;
      } catch (e, stackTrace) {
        logger.log(
          'Desktop audio initialization failed',
          error: e,
          stackTrace: stackTrace,
        );
        startupError = desktopAudioErrorMessage(e);
      }
    }

    if (audioHandlerReady) {
      audioHandler.onLocalFileUnavailable = () {
        final context = NavigationManager.parentNavigatorKey.currentContext;
        final l10n = context?.l10n;
        if (context == null || l10n == null) return;
        showToast(context, l10n.localFileUnavailable);
      };
    }

    // Desktop media controls need a working audio handler. If desktop audio
    // initialization failed, startupError is shown instead and the handler
    // must not be touched.
    if (startupError == null &&
        !kIsWeb &&
        defaultTargetPlatform == TargetPlatform.windows) {
      final artwork = MediaArtworkCache(allowNetwork: () => !offlineMode.value);
      final controls = WindowsMediaControls(
        canGoNext: () => audioHandler.canSkipToNext,
        canGoPrevious: () => audioHandler.canSkipToPrevious,
        navigationChanges: Listenable.merge([
          repeatNotifier,
          playNextSongAutomatically,
          offlineMode,
        ]),
        resolveArtwork: artwork.resolve,
        onError: (error, stackTrace) => logger.log(
          'Windows media controls error',
          error: error,
          stackTrace: stackTrace,
        ),
      );
      try {
        await controls.start(audioHandler);
        windowsMediaControls = controls;
      } catch (error, stackTrace) {
        logger.log(
          'Could not initialize Windows media controls',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }

    if (startupError == null &&
        !kIsWeb &&
        defaultTargetPlatform == TargetPlatform.linux) {
      final artwork = MediaArtworkCache(allowNetwork: () => !offlineMode.value);
      final controls = LinuxMediaControls(
        handler: audioHandler,
        skipToNext: () => audioHandler.skipToNext(
          playWhenReady: audioHandler.shouldContinuePlayback,
        ),
        skipToPrevious: () => audioHandler.skipToPrevious(
          playWhenReady: audioHandler.shouldContinuePlayback,
        ),
        resolveArtwork: artwork.resolve,
        volume: () => audioHandler.volume,
        volumeStream: audioHandler.volumeStream,
        setVolume: audioHandler.setVolume,
        canGoNext: () => audioHandler.canSkipToNext,
        navigationChanges: Listenable.merge([
          repeatNotifier,
          playNextSongAutomatically,
          offlineMode,
        ]),
        canGoPrevious: () => audioHandler.canSkipToPrevious,
        raise: DesktopWindow.raise,
        position: () => audioHandler.systemPosition,
        onError: (error, stackTrace) => logger.log(
          'Linux media controls error',
          error: error,
          stackTrace: stackTrace,
        ),
      );
      try {
        await controls.start();
        linuxMediaControls = controls;
      } catch (error, stackTrace) {
        logger.log(
          'Could not initialize Linux media controls',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }

    try {
      // Listen to incoming links while app is running
      appLinksSubscription = appLinks.uriLinkStream.listen(
        handleIncomingLink,
        onError: (err) {
          logger.log('URI link error:', error: err);
        },
      );
    } on PlatformException {
      logger.log('Failed to get initial uri');
    }
  } catch (e, stackTrace) {
    logger.log('Initialization Error', error: e, stackTrace: stackTrace);
    startupError ??= '$appName could not complete initialization.\n\n$e';
  }

  try {
    await installConfig.applyDownloadsDir(log: logger.log);
    await DownloadsLocation.initialise();
    await FilePaths.ensureDirectoriesExist();
    // The first frame does not wait for one file check per offline song.
    unawaited(
      offlinePlaylistService.validateStoredPlaylists().catchError((
        Object error,
        StackTrace stackTrace,
      ) {
        logger.log(
          'Could not check offline playlists',
          error: error,
          stackTrace: stackTrace,
        );
      }),
    );
  } catch (e, stackTrace) {
    logger.log(
      'Failed to create application directories',
      error: e,
      stackTrace: stackTrace,
    );
  }

  return startupError;
}

Future<({String path, bool isFallback})> _resolveApplicationDirPath() async {
  try {
    if (isDesktopPlatform) {
      return (
        path: (await getApplicationSupportDirectory()).path,
        isFallback: false,
      );
    }
    return (
      path: (await getApplicationDocumentsDirectory()).path,
      isFallback: false,
    );
  } catch (e, stackTrace) {
    logger.log(
      'Failed to resolve application directory',
      error: e,
      stackTrace: stackTrace,
    );
    try {
      return (path: (await getTemporaryDirectory()).path, isFallback: true);
    } catch (_) {
      return (path: '.', isFallback: true);
    }
  }
}

/// Whether the library was copied from Musify; returns true when it was.
Future<bool> _copyLegacyDesktopDataIfNeeded(
  String targetPath,
  String defaultSupportPath,
) async {
  final documents = await getApplicationDocumentsDirectory();
  final report = await migrateLegacyDesktopData(
    target: Directory(targetPath),
    sources: [
      // Musify 10.7 keeps its boxes here; older ones left them in documents.
      Directory('${documents.path}/Musify'),
      ...legacyMusifyDirectories(
        defaultSupportPath,
        windows: Platform.isWindows,
      ),
      documents,
    ],
    log: logger.log,
  );
  if (report.failed.isNotEmpty) {
    throw StateError(
      'Could not safely import the Musify library. Close Musify and restart Zenify.',
    );
  }
  if (report.hasWork)
    logger.log('Desktop data migration: ${report.describe()}');
  return report.copied.isNotEmpty;
}

void handleIncomingLink(Uri? uri) async {
  if (uri == null || uri.scheme != 'musify' || uri.host != 'playlist') return;

  if (uri.pathSegments.length < 2 || uri.pathSegments[0] != 'custom') return;

  // The songs of a shared playlist are fetched one by one.
  if (offlineMode.value) {
    _showPlaylistError();
    return;
  }

  try {
    final parsed = PlaylistSharingService.parseCompactPlaylist(
      uri.pathSegments[1],
    );
    if (parsed == null) {
      _showPlaylistError();
      return;
    }

    // No request is made until the user agrees.
    final accepted = await confirmSharedPlaylistImport(
      NavigationManager().context,
      title: parsed['title'] as String,
      songCount: (parsed['list'] as List).length,
    );
    if (!accepted) return;
    if (offlineMode.value) {
      _showPlaylistError();
      return;
    }

    final playlist = await PlaylistSharingService.expandCompactPlaylist(parsed);
    if (offlineMode.value || (playlist['list'] as List).isEmpty) {
      _showPlaylistError();
      return;
    }

    // The shared link carries no id; give it one so it can be removed later.
    playlist['ytid'] = PlaylistUtils.generateCustomPlaylistId();

    // Check for duplicate by title and song ytids
    final incomingYtids = (playlist['list'] as List<dynamic>)
        .map((s) => s['ytid'].toString())
        .toList();

    final isDuplicate = PlaylistUtils.playlistExists(
      playlist,
      incomingYtids,
      userCustomPlaylists.value,
    );

    if (isDuplicate) {
      showToast(
        NavigationManager().context,
        NavigationManager().context.l10n!.playlistAlreadyExists,
      );
    } else {
      userCustomPlaylists.value = [...userCustomPlaylists.value, playlist];
      unawaited(
        addOrUpdateData<List>(
          'user',
          'customPlaylists',
          userCustomPlaylists.value,
        ),
      );
      showToast(
        NavigationManager().context,
        '${NavigationManager().context.l10n!.addedSuccess}!',
      );
    }
  } catch (e) {
    _showPlaylistError();
  }
}

void _showPlaylistError() {
  showToast(
    NavigationManager().context,
    NavigationManager().context.l10n!.failedToLoadPlaylist,
  );
}
