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

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/main.dart' show audioHandler;
import 'package:musify/services/moods/mix_engine.dart' show Discovery;
import 'package:musify/services/moods/moods_service.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/utilities/flutter_toast.dart';
import 'package:musify/widgets/dialog_parts.dart';
import 'package:musify/widgets/section_header.dart';

/// Each mood's icon and its colour, from the app's own palette so they read
/// in light and dark.
IconData moodIcon(Mood mood) => switch (mood) {
  Mood.mix => FluentIcons.sparkle_24_filled,
  Mood.feelGood => FluentIcons.emoji_laugh_24_regular,
  Mood.chill => FluentIcons.leaf_two_24_regular,
  Mood.energize => FluentIcons.flash_24_regular,
  Mood.focus => FluentIcons.target_24_regular,
  Mood.party => FluentIcons.balloon_24_regular,
  Mood.romance => FluentIcons.heart_pulse_24_regular,
  Mood.sad => FluentIcons.emoji_sad_24_regular,
  Mood.workout => FluentIcons.run_24_regular,
  Mood.commute => FluentIcons.vehicle_car_24_regular,
  Mood.sleep => FluentIcons.weather_moon_24_regular,
};

Color _moodHue(Mood mood) => switch (mood) {
  Mood.mix => const Color(0xFF8E7CFF),
  Mood.feelGood => const Color(0xFFFFB020),
  Mood.chill => const Color(0xFF3CC8A0),
  Mood.energize => const Color(0xFFFF6B3D),
  Mood.focus => const Color(0xFF4C9BFF),
  Mood.party => const Color(0xFFE85CD0),
  Mood.romance => const Color(0xFFFF5C7A),
  Mood.sad => const Color(0xFF6F8CB8),
  Mood.workout => const Color(0xFFFF8A00),
  Mood.commute => const Color(0xFF29B6F6),
  Mood.sleep => const Color(0xFF7E6BD6),
};

/// The Moods on Home: round buttons, not playlists. A tap starts a queue
/// made for the user right away, and it never runs out.
class MoodsRow extends StatefulWidget {
  const MoodsRow({super.key});

  @override
  State<MoodsRow> createState() => _MoodsRowState();
}

class _MoodsRowState extends State<MoodsRow> {
  Mood? _starting;
  late final _availability = Listenable.merge([offlineMode, moodsEnabled]);

  Future<void> _start(Mood mood) async {
    if (_starting != null || offlineMode.value || !moodsEnabled.value) return;
    setState(() => _starting = mood);
    final request = audioHandler.beginPlaybackRequest();
    final started = await moodsService
        .play(mood, playbackRequest: request)
        .catchError((_) => false);
    // A Mood that never lands ends its reservation, or the queue it
    // was holding stays paused for a song that will not come.
    if (!started) await audioHandler.cancelPlaybackRequest(request);
    if (!mounted) return;
    setState(() => _starting = null);
    if (!started &&
        audioHandler.isCurrentPlaybackRequest(request) &&
        !offlineMode.value &&
        moodsEnabled.value) {
      showToast(context, context.l10n!.moodUnavailable);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _availability,
    builder: (context, _) => offlineMode.value || !moodsEnabled.value
        ? const SizedBox.shrink()
        : _buildRow(context),
  );

  Future<void> _openConfigure() async {
    await showDialog<void>(
      context: context,
      builder: (_) => const _ConfigureMixDialog(),
    );
  }

  Widget _buildRow(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SectionHeader(
          title: context.l10n!.moods,
          icon: FluentIcons.emoji_sparkle_24_filled,
        ),
        SizedBox(
          height: 104,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            itemCount: Mood.values.length + 1,
            separatorBuilder: (_, _) => const SizedBox(width: 10),
            itemBuilder: (context, index) {
              if (index == 1) {
                return _ConfigureMoodButton(onTap: _openConfigure);
              }
              final mood = Mood.values[index == 0 ? 0 : index - 1];
              return _MoodButton(
                mood: mood,
                busy: _starting == mood,
                onTap: () => _start(mood),
              );
            },
          ),
        ),
      ],
    );
  }
}

class _ConfigureMoodButton extends StatelessWidget {
  const _ConfigureMoodButton({required this.onTap});

  final VoidCallback onTap;

  static const _size = 68.0;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final label = context.l10n!.moodConfigure;

    return Semantics(
      button: true,
      label: label,
      child: InkWell(
        mouseCursor: WidgetStateMouseCursor.clickable,
        onTap: onTap,
        borderRadius: BorderRadius.circular(16),
        child: SizedBox(
          width: 76,
          child: Column(
            children: [
              const SizedBox(height: 4),
              DecoratedBox(
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: scheme.surfaceContainerHigh,
                ),
                child: SizedBox.square(
                  dimension: _size,
                  child: Center(
                    child: Icon(
                      FluentIcons.options_24_regular,
                      color: scheme.onSurfaceVariant,
                      size: 26,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelMedium,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ConfigureMixDialog extends StatefulWidget {
  const _ConfigureMixDialog();

  @override
  State<_ConfigureMixDialog> createState() => _ConfigureMixDialogState();
}

class _ConfigureMixDialogState extends State<_ConfigureMixDialog> {
  late Discovery _discovery = moodsService.mixDiscovery;
  late String? _style = moodsService.mixStyle;
  List<DetectedGenre> _genres = const [];
  bool _saving = false;
  bool _loadingGenres = true;

  // Long labels in some languages shrink instead of wrapping mid-word.
  static Widget _segmentLabel(String text) => FittedBox(
    fit: BoxFit.scaleDown,
    child: Text(text, maxLines: 1, softWrap: false),
  );

  @override
  void initState() {
    super.initState();
    unawaited(_loadGenres());
  }

  Future<void> _loadGenres() async {
    try {
      final genres = await moodsService.detectedGenres();
      if (!mounted) return;
      setState(() {
        _genres = genres.take(10).toList();
        _loadingGenres = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loadingGenres = false);
    }
  }

  /// Keeps the choice; it shapes every mood and automatic playlist, not only
  /// the Mix.
  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      await moodsService.setMixConfig(discovery: _discovery, style: _style);
      if (mounted && ModalRoute.of(context)?.isCurrent == true) {
        Navigator.of(context).pop();
      }
    } catch (_) {
      if (!mounted) return;
      setState(() => _saving = false);
      showToast(context, context.l10n!.error);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n!;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return AlertDialog(
      title: Text(l10n.moodConfigureTitle),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                l10n.moodConfigureSubtitle,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 20),
              Text(
                l10n.moodStyle,
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  ChoiceChip(
                    label: Text(l10n.moodStyleAuto),
                    selected: _style == null,
                    onSelected: _saving
                        ? null
                        : (_) => setState(() => _style = null),
                  ),
                  for (final genre in _genres)
                    ChoiceChip(
                      label: Text(genre.label),
                      selected: _style == genre.title,
                      onSelected: _saving
                          ? null
                          : (_) => setState(() => _style = genre.title),
                    ),
                ],
              ),
              if (!_loadingGenres && _genres.isEmpty) ...[
                const SizedBox(height: 8),
                Text(
                  l10n.moodStyleHint,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
              const SizedBox(height: 20),
              Text(
                l10n.moodDiscovery,
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 10),
              SizedBox(
                width: double.infinity,
                child: SegmentedButton<Discovery>(
                  showSelectedIcon: false,
                  style: const ButtonStyle(
                    padding: WidgetStatePropertyAll(
                      EdgeInsets.symmetric(horizontal: 8),
                    ),
                  ),
                  segments: [
                    ButtonSegment(
                      value: Discovery.familiar,
                      label: _segmentLabel(l10n.moodDiscoveryFamiliar),
                    ),
                    ButtonSegment(
                      value: Discovery.balanced,
                      label: _segmentLabel(l10n.moodDiscoveryBalanced),
                    ),
                    ButtonSegment(
                      value: Discovery.fresh,
                      label: _segmentLabel(l10n.moodDiscoveryFresh),
                    ),
                  ],
                  selected: {_discovery},
                  onSelectionChanged: _saving
                      ? null
                      : (selected) =>
                            setState(() => _discovery = selected.first),
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        DialogCancel(enabled: !_saving),
        DialogConfirm(onPressed: _saving ? null : _save, label: l10n.save),
      ],
    );
  }
}

class _MoodButton extends StatelessWidget {
  const _MoodButton({
    required this.mood,
    required this.busy,
    required this.onTap,
  });

  final Mood mood;
  final bool busy;
  final VoidCallback onTap;

  static const _size = 68.0;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final hue = _moodHue(mood);
    final label = moodLabel(context.l10n!, mood);
    final isMix = mood == Mood.mix;

    final circle = DecoratedBox(
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: isMix
            ? LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [scheme.primary, hue, scheme.tertiary],
              )
            : null,
        color: isMix ? null : scheme.surfaceContainerHigh,
      ),
      child: SizedBox.square(
        dimension: _size,
        child: Center(
          child: isMix
              ? Text(
                  label,
                  style: theme.textTheme.titleMedium?.copyWith(
                    color: Colors.white,
                    fontWeight: FontWeight.w800,
                  ),
                )
              : Icon(moodIcon(mood), color: hue, size: 28),
        ),
      ),
    );

    return Semantics(
      button: true,
      label: label,
      child: InkWell(
        mouseCursor: WidgetStateMouseCursor.clickable,
        onTap: busy ? null : onTap,
        borderRadius: BorderRadius.circular(16),
        child: SizedBox(
          width: 76,
          child: Column(
            children: [
              const SizedBox(height: 4),
              Stack(
                alignment: Alignment.center,
                children: [
                  circle,
                  if (busy)
                    SizedBox.square(
                      dimension: _size + 6,
                      child: CircularProgressIndicator(
                        strokeWidth: 2.5,
                        color: hue,
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              if (!isMix)
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelMedium,
                ),
            ],
          ),
        ),
      ),
    );
  }
}
