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
import 'dart:math' as math;

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/utilities/flutter_toast.dart' show ToastInset;
import 'package:musify/widgets/floating_surface.dart';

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

    return IconButton(
      padding: EdgeInsets.zero,
      tooltip: MaterialLocalizations.of(context).showMenuTooltip,
      onPressed: () => unawaited(_show(context)),
      icon: Icon(
        icon ?? FluentIcons.more_vertical_24_regular,
        size: iconSize,
        color: color ?? colorScheme.onSurfaceVariant,
      ),
    );
  }

  Future<void> _show(BuildContext context) async {
    final items = itemBuilder(context);
    if (items.isEmpty) return;
    final button = context.findRenderObject()! as RenderBox;
    final overlay =
        Navigator.of(
              context,
              rootNavigator: true,
            ).overlay!.context.findRenderObject()!
            as RenderBox;
    // Over the island, which floats above the pages, but stopping above
    // the dock: on the root navigator the route only sees the safe area,
    // so a long menu ran over the dock. The shell keeps the dock's top in
    // ToastInset.bottom, the same inset the toasts clear.
    final menuHeight =
        items.fold<double>(0, (sum, item) => sum + item.height) + 16;
    final value = await showMenu<T>(
      context: context,
      useRootNavigator: true,
      items: items,
      // The width bounds are the menu's own defaults, which passing any
      // constraints replaces; the height caps a menu taller than the space
      // above the dock to scrolling there.
      constraints: BoxConstraints(
        minWidth: 112,
        maxWidth: 280,
        maxHeight: math.max(
          0,
          overlay.size.height -
              MediaQuery.viewPaddingOf(context).top -
              ToastInset.bottom -
              FloatingSurface.edgeMargin -
              16,
        ),
      ),
      positionBuilder: (routeContext, constraints) {
        final rect = Rect.fromPoints(
          button.localToGlobal(Offset.zero, ancestor: overlay),
          button.localToGlobal(
            button.size.bottomRight(Offset.zero),
            ancestor: overlay,
          ),
        );
        final bottomLimit =
            constraints.maxHeight -
            ToastInset.bottom -
            FloatingSurface.edgeMargin;
        final top = math.min(
          rect.top,
          math.max<double>(8, bottomLimit - menuHeight),
        );
        return RelativeRect.fromRect(
          Rect.fromLTWH(rect.left, top, rect.width, rect.height),
          Offset.zero & constraints.biggest,
        );
      },
    );
    if (value != null && context.mounted) onSelected(value);
  }
}
