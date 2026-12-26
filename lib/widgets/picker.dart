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

import 'package:material_ui/material_ui.dart';
import 'package:musify/widgets/dialog_parts.dart';

/// A dialog on every platform. Use a context inside it to return a choice.
Future<T?> showPicker<T>(
  BuildContext context, {
  required String title,
  required Widget content,
  double? height,
}) {
  return showDialog<T>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text(title),
      // The 16 below the content is the breathing room above Cancel: the
      // actions carry no top padding of their own, so at 0 the list sat
      // flush against the button.
      contentPadding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      // No stretch or glow: on a list that fits it moved for nothing.
      content: ScrollConfiguration(
        behavior: ScrollConfiguration.of(dialogContext)
            .copyWith(overscroll: false),
        child: SizedBox(width: 420, height: height, child: content),
      ),
      actions: [
        DialogSecondary(
          onPressed: () => Navigator.of(dialogContext).pop(),
          label: MaterialLocalizations.of(dialogContext).cancelButtonLabel,
        ),
      ],
    ),
  );
}
