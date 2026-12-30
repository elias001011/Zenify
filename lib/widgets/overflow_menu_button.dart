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

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:material_ui/material_ui.dart';

/// The overflow menu now open in a tab, if any. Its barrier covers the tab
/// only: the dock, the rail, the mini player and the island float above the
/// tabs, so a tap on one of them would otherwise act with the menu still
/// open in its tab. Those taps ask here first and only close the menu.
abstract final class OpenOverflowMenu {
  static NavigatorState? _navigator;
  static Route<dynamic>? _route;

  static void _opened(BuildContext context) {
    // onOpened runs before the route is pushed; take it once it is up.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!context.mounted) return;
      final navigator = Navigator.of(context);
      Route<dynamic>? top;
      navigator.popUntil((route) {
        top = route;
        return true;
      });
      _navigator = navigator;
      _route = top;
    });
  }

  static void _closed() {
    _navigator = null;
    _route = null;
  }

  /// Closes the open menu, if there is one; true when the tap was spent on
  /// that and must do nothing else.
  static bool close() {
    final navigator = _navigator;
    final route = _route;
    _closed();
    if (navigator == null || route == null || !navigator.mounted) {
      return false;
    }
    if (!route.isActive || !route.isCurrent) return false;
    navigator.pop();
    return true;
  }
}

class OverflowMenuButton<T> extends StatelessWidget {
  const OverflowMenuButton({
    super.key,
    required this.onSelected,
    required this.itemBuilder,
    this.icon,
    this.borderRadius,
    this.iconSize = 24,
    this.color,
  });

  final void Function(T value) onSelected;
  final List<PopupMenuEntry<T>> Function(BuildContext context) itemBuilder;

  final IconData? icon;
  final double iconSize;
  final Color? color;
  final BorderRadius? borderRadius;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    // No root navigator: the tab's own route carries the dock in its
    // MediaQuery bottom padding, so the stock menu fits itself above the
    // dock and grows out of the button, as in Musify. On the root
    // navigator it only saw the safe area and ran over the dock.
    return PopupMenuButton<T>(
      borderRadius: borderRadius ?? BorderRadius.circular(12),
      padding: EdgeInsets.zero,
      onOpened: () => OpenOverflowMenu._opened(context),
      onCanceled: OpenOverflowMenu._closed,
      onSelected: (value) {
        OpenOverflowMenu._closed();
        onSelected(value);
      },
      itemBuilder: itemBuilder,
      icon: Icon(
        icon ?? FluentIcons.more_vertical_24_regular,
        size: iconSize,
        color: color ?? colorScheme.onSurfaceVariant,
      ),
    );
  }
}
