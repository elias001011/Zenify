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

import 'dart:math' as math;

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/services.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/constants/motion.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/main.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/utilities/flutter_toast.dart' show ToastInset;
import 'package:musify/widgets/app_logo.dart';
import 'package:musify/widgets/click_detector.dart';
import 'package:musify/widgets/floating_island.dart' show IslandHost;
import 'package:musify/widgets/floating_surface.dart';
import 'package:musify/widgets/mini_player.dart';
import 'package:musify/widgets/overflow_menu_button.dart' show OpenOverflowMenu;

class BottomNavigationPage extends StatefulWidget {
  const BottomNavigationPage({required this.child, super.key});

  final StatefulNavigationShell child;

  @override
  State<BottomNavigationPage> createState() => _BottomNavigationPageState();
}

class _BottomNavigationPageState extends State<BottomNavigationPage> {
  late final _miniPlayerVisibilityStream = audioHandler.mediaItem
      .map((mediaItem) => mediaItem != null)
      .distinct();

  /// Keeps the branch navigators and their state when the layout switches
  /// between the dock and the rail, which moves them in the tree.
  final _contentKey = GlobalKey();

  /// Shared by this screen's blurred surfaces, kept across rebuilds.
  final _backdropKey = BackdropKey();

  @override
  void dispose() {
    ToastInset.bottom = 0;
    ToastInset.dock = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isLargeScreen = MediaQuery.sizeOf(context).width >= 600;
    final items = _navigationItems;
    final selected = items.indexWhere(
      (item) => item.shellIndex == widget.child.currentIndex,
    );

    return PopScope(
      canPop: widget.child.currentIndex == 0,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;

        final currentIndex = widget.child.currentIndex;
        if (currentIndex != 0) {
          widget.child.goBranch(0);
        } else {
          SystemNavigator.pop();
        }
      },
      child: Scaffold(
        body: BackdropGroup(
          backdropKey: _backdropKey,
          // Pages reach under the status bar, so their background does too;
          // each keeps its content and island below it.
          child: SafeArea(
            top: false,
            bottom: false,
            child: StreamBuilder<bool>(
              initialData: audioHandler.mediaItem.value != null,
              stream: _miniPlayerVisibilityStream,
              builder: (context, snapshot) {
                final playing = snapshot.data ?? false;
                return ValueListenableBuilder<bool>(
                  valueListenable: compactDesktopPlayer,
                  builder: (context, compact, _) => isLargeScreen && !compact
                      ? _buildDesktop(context, items, selected, playing)
                      : _buildMobile(
                          context,
                          items,
                          selected,
                          playing,
                          maxDockWidth: isLargeScreen ? 420 : null,
                        ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  static const _margin = FloatingSurface.edgeMargin;
  static const _dockPadding = 6.0;
  static const _dockBarHeight = 44.0;

  static const _railWidth = 72.0;

  /// Pages extend under the floating elements, their backgrounds included;
  /// this is the space they keep free so no content stays hidden behind them.
  Widget _withInsets(
    BuildContext context, {
    required double bottom,
    double left = 0,
  }) {
    final media = MediaQuery.of(context);
    return MediaQuery(
      data: media.copyWith(
        padding: media.padding.copyWith(
          bottom: media.padding.bottom + bottom,
          left: media.padding.left + left,
        ),
      ),
      child: IslandHost(key: _contentKey, child: widget.child),
    );
  }

  Widget _buildMobile(
    BuildContext context,
    List<_NavigationItem> items,
    int selected,
    bool playing, {
    double? maxDockWidth,
  }) {
    final safeBottom = MediaQuery.paddingOf(context).bottom;
    final dockHeight =
        _dockPadding * 2 +
        _dockBarHeight +
        (playing ? MiniPlayer.playerHeight : 0);
    final screenWidth = MediaQuery.sizeOf(context).width;
    // A narrower dock (desktop's compact player) keeps to the left.
    final dockWidth = math.min(
      maxDockWidth ?? double.infinity,
      screenWidth - _margin * 2,
    );

    ToastInset.bottom = safeBottom + _margin + dockHeight;
    // A narrow dock keeps to the left: the toast stands over it.
    ToastInset.dock = maxDockWidth == null
        ? null
        : (left: _margin, width: dockWidth);
    return Stack(
      children: [
        _withInsets(context, bottom: _margin * 2 + dockHeight),
        Positioned(
          // The whole width even with a narrow dock: ended beside it, the
          // fade would cut the content in a hard line there.
          left: 0,
          right: 0,
          bottom: 0,
          height: safeBottom + _margin + dockHeight + _BottomScrim.fade,
          child: const _BottomScrim(),
        ),
        Positioned(
          left: _margin,
          width: dockWidth,
          bottom: safeBottom + _margin,
          child: RepaintBoundary(
            child: FloatingSurface(
              grouped: true,
              strongerTranslucentTint: playing,
              padding: const EdgeInsets.all(_dockPadding),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (playing) const MiniPlayer(),
                  SizedBox(
                    height: _dockBarHeight,
                    child: Row(
                      children: [
                        for (var i = 0; i < items.length; i++)
                          Expanded(
                            child: _NavigationButton(
                              item: items[i],
                              selected: i == selected,
                              onTap: () => _onTabTapped(i, items),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildDesktop(
    BuildContext context,
    List<_NavigationItem> items,
    int selected,
    bool playing,
  ) {
    final colorScheme = Theme.of(context).colorScheme;
    final settingsIndex = items.indexWhere((item) => item.shellIndex == 3);

    Widget railButton(int index) => _NavigationButton(
      vertical: true,
      item: items[index],
      selected: index == selected,
      onTap: () => _onTabTapped(index, items),
    );

    ToastInset.bottom = playing ? _margin + MiniPlayer.playerHeight : 0;
    ToastInset.dock = null;
    // The rail floats over the page like the dock on phones, so the page's
    // background reaches the window's edge behind it.
    return Stack(
      children: [
        _withInsets(
          context,
          bottom: playing ? MiniPlayer.playerHeight + _margin * 2 : 0,
          left: _margin + _railWidth,
        ),
        if (playing)
          const Positioned(
            // The whole width, under the rail like the page background:
            // started beside it, the fade would cut the content in a
            // hard line at the rail's edge.
            left: 0,
            right: 0,
            bottom: 0,
            height: _margin + MiniPlayer.playerHeight + _BottomScrim.fade,
            child: _BottomScrim(),
          ),
        Positioned(
          left: _margin,
          // Below the status bar of a tablet or a phone on its side.
          top: MediaQuery.viewPaddingOf(context).top + _margin,
          bottom: _margin,
          child: RepaintBoundary(
            child: FloatingSurface(
              grouped: true,
              borderRadius: const BorderRadius.all(Radius.circular(24)),
              child: SizedBox(
                width: _railWidth,
                child: Column(
                  children: [
                    const SizedBox(height: 18),
                    AppLogo(size: 34, color: colorScheme.primary),
                    const SizedBox(height: 22),
                    for (var i = 0; i < items.length; i++)
                      if (i != settingsIndex) railButton(i),
                    const Spacer(),
                    if (settingsIndex != -1) railButton(settingsIndex),
                    const SizedBox(height: 12),
                  ],
                ),
              ),
            ),
          ),
        ),
        if (playing)
          const Positioned(
            left: _margin * 2 + _railWidth,
            right: _margin,
            bottom: _margin,
            child: RepaintBoundary(
              child: FloatingSurface(
                grouped: true,
                strongerTranslucentTint: true,
                borderRadius: BorderRadius.all(Radius.circular(24)),
                child: MiniPlayer(wide: true),
              ),
            ),
          ),
      ],
    );
  }

  // Search opens from the island, so it has no tab of its own.
  List<_NavigationItem> get _navigationItems => [
    _NavigationItem(
      icon: FluentIcons.home_24_regular,
      selectedIcon: FluentIcons.home_24_filled,
      label: context.l10n?.home ?? 'Home',
      shellIndex: 0,
    ),
    _NavigationItem(
      icon: FluentIcons.book_24_regular,
      selectedIcon: FluentIcons.book_24_filled,
      label: context.l10n?.library ?? 'Library',
      shellIndex: 2,
    ),
    _NavigationItem(
      icon: FluentIcons.arrow_download_24_regular,
      selectedIcon: FluentIcons.arrow_download_24_filled,
      label: context.l10n?.downloads ?? 'Downloads',
      shellIndex: 4,
    ),
    _NavigationItem(
      icon: FluentIcons.settings_24_regular,
      selectedIcon: FluentIcons.settings_24_filled,
      label: context.l10n?.settings ?? 'Settings',
      shellIndex: 3,
    ),
  ];

  void _onTabTapped(int index, List<_NavigationItem> items) {
    // The dock and the rail float above the tabs, outside an open menu's
    // barrier: the tap only closes the menu.
    if (OpenOverflowMenu.close()) return;
    final shellIndex = items[index].shellIndex;
    // Tapping the open tab again takes it back to its start.
    widget.child.goBranch(
      shellIndex,
      initialLocation: shellIndex == widget.child.currentIndex,
    );
  }
}

/// Static gradient behind the floating dock and mini player, like
/// Spotify and Tidal: content scrolling under them fades into the
/// surface color instead of showing through raw. Derived from the
/// surface, so it darkens in dark themes and fades to white in light
/// ones, with no black band. Paint only: no blur, no listener.
class _BottomScrim extends StatelessWidget {
  const _BottomScrim();

  /// How far above the dock the fade reaches.
  static const fade = 40.0;

  @override
  Widget build(BuildContext context) {
    final surface = Theme.of(context).colorScheme.surface;
    return IgnorePointer(
      child: DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              surface.withValues(alpha: 0),
              surface.withValues(alpha: 0.55),
              surface.withValues(alpha: 0.92),
            ],
            stops: const [0, 0.45, 1],
          ),
        ),
      ),
    );
  }
}

/// Icon only; the label shows as a tooltip on long press or hover.
class _NavigationButton extends StatelessWidget {
  const _NavigationButton({
    this.vertical = false,
    required this.item,
    required this.selected,
    required this.onTap,
  });

  final bool vertical;
  final _NavigationItem item;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    // The whole slice of the dock answers a tap, not just the pill, so a
    // thumb slightly off the icon still switches tabs. The fixed slice also
    // lets the pill grow without moving its neighbours.
    return Tooltip(
      message: item.label,
      child: Semantics(
        selected: selected,
        button: true,
        label: item.label,
        onTap: onTap,
        excludeSemantics: true,
        child: ClickDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Center(
            child: Material(
              color: selected
                  ? colorScheme.secondaryContainer
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(17),
              child: InkWell(
                mouseCursor: WidgetStateMouseCursor.clickable,
                onTap: onTap,
                borderRadius: BorderRadius.circular(17),
                child: AnimatedContainer(
                  duration: MediaQuery.disableAnimationsOf(context)
                      ? Duration.zero
                      : Motion.short,
                  curve: Motion.curve,
                  width: vertical
                      ? 48
                      : selected
                      ? 60
                      : 44,
                  height: vertical ? 48 : 34,
                  child: Icon(
                    selected ? item.selectedIcon : item.icon,
                    size: 22,
                    color: selected
                        ? colorScheme.onSecondaryContainer
                        : colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _NavigationItem {
  const _NavigationItem({
    required this.icon,
    required this.selectedIcon,
    required this.label,
    required this.shellIndex,
  });

  final IconData icon;
  final IconData selectedIcon;
  final String label;
  final int shellIndex;
}
