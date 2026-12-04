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
import 'package:material_ui/material_ui.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/main.dart' show audioHandler;
import 'package:musify/services/common_services.dart';
import 'package:musify/services/local_files_service.dart';
import 'package:musify/services/lyrics/lyrics_models.dart';
import 'package:musify/services/lyrics/lyrics_translator.dart';
import 'package:musify/services/screen_awake.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/utilities/async_loader.dart';
import 'package:musify/utilities/flutter_toast.dart';
import 'package:musify/widgets/now_playing/synced_lyrics_view.dart';

/// The current song's lyrics, synced when available. Fetched lazily per
/// song.
class LyricsPanel extends StatefulWidget {
  const LyricsPanel({super.key, required this.metadata});
  final MediaItem metadata;

  @override
  State<LyricsPanel> createState() => _LyricsPanelState();
}

typedef _TranslationTarget = ({String cacheKey, String language});

class _LyricsPanelState extends State<LyricsPanel> {
  (String, String?, String, String?, Duration?, String?, bool, bool)?
  _resolvedKey;
  late Future<Lyrics?> _lyricsFuture;
  late final VoidCallback _releaseScreen;
  final _shownTranslations = <_TranslationTarget, List<String?>>{};
  final _pendingTranslations = <_TranslationTarget>{};
  Lyrics? _preparedLyrics;
  List<String> _plainLines = const [];
  List<String> _syncedLines = const [];
  String _plainKey = '';
  String _syncedKey = '';
  int _translationGen = 0;

  @override
  void initState() {
    super.initState();
    _releaseScreen = ScreenAwake.acquire(
      audioHandler.playbackState.map((state) => state.playing),
    );
    _resolveIfNeeded();
    offlineMode.addListener(_onOfflineChanged);
  }

  void _onOfflineChanged() {
    setState(_resolveIfNeeded);
  }

  @override
  void dispose() {
    offlineMode.removeListener(_onOfflineChanged);
    _releaseScreen();
    super.dispose();
  }

  @override
  void didUpdateWidget(LyricsPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    _resolveIfNeeded();
  }

  void _resolveIfNeeded() {
    final metadata = widget.metadata;
    final recordingId = metadata.extras?['ytid']?.toString();
    final isLive = metadata.extras?['isLive'] == true;
    final key = (
      metadata.id,
      metadata.artist,
      metadata.title,
      metadata.album,
      metadata.duration,
      recordingId,
      isLive,
      offlineMode.value,
    );
    if (key == _resolvedKey) return;
    _resolvedKey = key;
    _translationGen++;
    _shownTranslations.clear();
    _pendingTranslations.clear();
    _preparedLyrics = null;
    // A local file's title is its file name: it is never sent online.
    if (isLocalSongId(recordingId) || isLive) {
      _lyricsFuture = Future.value();
      return;
    }
    _lyricsFuture = getSongLyricsResult(
      widget.metadata.artist,
      widget.metadata.title,
      recordingId: recordingId,
      duration: widget.metadata.duration,
      album: widget.metadata.album,
    );
  }

  void _prepareTranslationLines(Lyrics lyrics) {
    if (identical(_preparedLyrics, lyrics)) return;
    _preparedLyrics = lyrics;
    _plainLines = formatPlainLyrics(
      lyrics,
      includeAttribution: false,
    ).split('\n');
    _syncedLines = [
      for (final line in lyrics.synced ?? const <LyricLine>[]) line.text,
    ];
    final prefix = '${widget.metadata.id}:${lyrics.source}';
    _plainKey = '$prefix:plain:${Object.hashAll(_plainLines)}';
    _syncedKey = '$prefix:synced:${Object.hashAll(_syncedLines)}';
  }

  Future<void> _toggleTranslation(
    _TranslationTarget target,
    List<String> lines,
  ) async {
    if (offlineMode.value) return;
    if (_shownTranslations.containsKey(target)) {
      setState(() => _shownTranslations.remove(target));
      return;
    }
    final cached = LyricsTranslator.cached(target.cacheKey, target.language);
    if (cached != null) {
      setState(() => _shownTranslations[target] = cached);
      return;
    }

    final generation = _translationGen;
    setState(() => _pendingTranslations.add(target));
    final translated = await LyricsTranslator.translate(
      lines,
      targetLanguage: target.language,
      cacheKey: target.cacheKey,
      shouldContinue: () =>
          mounted && generation == _translationGen && !offlineMode.value,
    );
    if (!mounted || generation != _translationGen) return;
    setState(() {
      _pendingTranslations.remove(target);
      if (translated != null) _shownTranslations[target] = translated;
    });
    if (translated == null) {
      showToast(context, context.l10n!.lyricsTranslateFailed);
    }
  }

  Widget? _buildTranslateButton(
    BuildContext context,
    _TranslationTarget target,
    List<String> lines,
  ) {
    if (offlineMode.value) return null;
    final scheme = Theme.of(context).colorScheme;
    final isShown = _shownTranslations.containsKey(target);
    final isPending = _pendingTranslations.contains(target);
    final color = isShown
        ? scheme.primary
        : scheme.onSurface.withValues(alpha: 0.6);
    return IconButton(
      iconSize: 18,
      visualDensity: VisualDensity.compact,
      tooltip: context.l10n!.translateLyrics,
      color: color,
      icon: isPending
          ? SizedBox.square(
              dimension: 14,
              child: CircularProgressIndicator(strokeWidth: 2, color: color),
            )
          : Icon(
              isShown
                  ? FluentIcons.translate_24_filled
                  : FluentIcons.translate_24_regular,
            ),
      onPressed: isPending
          ? null
          : () => unawaited(_toggleTranslation(target, lines)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    Widget unavailable() => Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(
            FluentIcons.text_quote_24_regular,
            size: 48,
            color: colorScheme.onSurfaceVariant.withValues(alpha: 0.5),
          ),
          const SizedBox(height: 16),
          Text(
            context.l10n!.lyricsNotAvailable,
            style: TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w500,
              color: colorScheme.onSurface,
            ),
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );

    return AsyncLoader<Lyrics?>(
      future: _lyricsFuture,
      emptyWidget: unavailable(),
      errorBuilder: (ctx, error, stack) => unavailable(),
      builder: (context, lyrics) {
        if (lyrics == null || lyrics.isEmpty) return unavailable();

        // Re-evaluated when the setting changes, so toggling it takes effect
        // without reloading the lyrics.
        return ValueListenableBuilder<bool>(
          valueListenable: syncedLyricsEnabled,
          builder: (context, syncedEnabled, _) {
            _prepareTranslationLines(lyrics);
            final isSyncedMode = lyrics.isSynced && syncedEnabled;
            final language =
                WidgetsBinding.instance.platformDispatcher.locale.languageCode;
            final target = (
              cacheKey: isSyncedMode ? _syncedKey : _plainKey,
              language: language.isNotEmpty
                  ? language
                  : Localizations.localeOf(context).languageCode,
            );
            final activeTranslations = _shownTranslations[target];
            final translateButton = _buildTranslateButton(
              context,
              target,
              isSyncedMode ? _syncedLines : _plainLines,
            );

            if (isSyncedMode) {
              return SyncedLyricsView(
                lyrics: lyrics,
                translations: activeTranslations,
                trailingControl: translateButton,
              );
            }

            return Column(
              children: [
                Expanded(
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final spacious = constraints.maxWidth >= 500;
                      final fontSize = spacious ? 32.0 : 18.0;
                      final align = spacious
                          ? TextAlign.start
                          : TextAlign.center;
                      final lyricStyle = TextStyle(
                        fontSize: fontSize,
                        fontWeight: FontWeight.w500,
                        color: colorScheme.onSurface,
                        height: 1.5,
                      );
                      final translationStyle = TextStyle(
                        fontSize: (fontSize * 0.6).clamp(13.0, 20.0),
                        fontWeight: FontWeight.w400,
                        color: colorScheme.onSurface.withValues(alpha: 0.65),
                        height: 1.35,
                      );
                      return ListView.builder(
                        padding: const EdgeInsets.all(24),
                        physics: const BouncingScrollPhysics(),
                        itemCount: _plainLines.length + 1,
                        itemBuilder: (context, i) {
                          if (i == _plainLines.length) {
                            return Padding(
                              padding: const EdgeInsets.only(top: 16),
                              child: Text(
                                '© ${lyrics.source}',
                                style: lyricStyle,
                                textAlign: align,
                              ),
                            );
                          }
                          final line = Text(
                            _plainLines[i],
                            style: lyricStyle,
                            textAlign: align,
                          );
                          final translation = activeTranslations?[i];
                          if (translation == null) return line;
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              line,
                              Padding(
                                padding: const EdgeInsets.only(bottom: 8),
                                child: Text(
                                  translation,
                                  style: translationStyle,
                                  textAlign: align,
                                ),
                              ),
                            ],
                          );
                        },
                      );
                    },
                  ),
                ),
                if (translateButton != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [translateButton],
                    ),
                  ),
              ],
            );
          },
        );
      },
    );
  }
}
