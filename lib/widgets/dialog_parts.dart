import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/extensions/l10n.dart';

/// The shape both buttons of a dialog share: squared, radius 12.
final _dialogButtonShape = RoundedRectangleBorder(
  borderRadius: BorderRadius.circular(12),
);

/// The floor both buttons of a dialog share, so a short pair (No/Yes,
/// Cancel/Create) comes out even. It is only a minimum: a long label keeps
/// its natural width past it instead of the pair splitting into halves.
/// The height is the Material default the buttons already had.
const _dialogButtonMinimumSize = Size(112, 40);

/// The confirming button of a dialog: filled, squared, radius 12, label
/// alone (a decorative icon only inflated it past its pair). With
/// [dangerous] it takes the error colour. A null [onPressed] disables it.
class DialogConfirm extends StatelessWidget {
  const DialogConfirm({
    super.key,
    required this.label,
    this.dangerous = false,
    this.onPressed,
  });

  final String label;
  final bool dangerous;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return FilledButton(
      onPressed: onPressed,
      style: FilledButton.styleFrom(
        backgroundColor: dangerous ? Theme.of(context).colorScheme.error : null,
        shape: _dialogButtonShape,
        minimumSize: _dialogButtonMinimumSize,
      ),
      child: Text(label),
    );
  }
}

/// The secondary button of a dialog, when it is not Cancel: outlined,
/// squared, radius 12. A null [onPressed] disables it.
class DialogSecondary extends StatelessWidget {
  const DialogSecondary({super.key, required this.label, this.onPressed});

  final String label;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return OutlinedButton(
      onPressed: onPressed,
      style: OutlinedButton.styleFrom(
        side: BorderSide(color: Theme.of(context).colorScheme.outline),
        shape: _dialogButtonShape,
        minimumSize: _dialogButtonMinimumSize,
      ),
      child: Text(label),
    );
  }
}

/// The Cancel button of a dialog: outlined, squared, radius 12.
/// [onPressed] defaults to closing the dialog; [enabled] false disables it.
class DialogCancel extends StatelessWidget {
  const DialogCancel({super.key, this.onPressed, this.enabled = true});

  final VoidCallback? onPressed;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final onPressed = !enabled
        ? null
        : this.onPressed ?? () => Navigator.pop(context);
    return OutlinedButton(
      onPressed: onPressed,
      style: OutlinedButton.styleFrom(
        side: BorderSide(color: colorScheme.outline),
        shape: _dialogButtonShape,
        minimumSize: _dialogButtonMinimumSize,
      ),
      child: Text(context.l10n!.cancel),
    );
  }
}

/// The round icon at the top of a dialog: [icon] on a 56 circle, in the primary
/// colours (a 32 icon) or, with [secondary], the secondary ones (a 28 icon).
class DialogIconHeader extends StatelessWidget {
  const DialogIconHeader({
    super.key,
    required this.icon,
    this.secondary = false,
  });

  final IconData icon;
  final bool secondary;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Container(
      width: 56,
      height: 56,
      decoration: BoxDecoration(
        color: secondary
            ? colorScheme.secondaryContainer
            : colorScheme.primaryContainer,
        shape: BoxShape.circle,
      ),
      child: Icon(
        icon,
        color: secondary ? colorScheme.secondary : colorScheme.primary,
        size: secondary ? 28 : 32,
      ),
    );
  }
}

/// A dialog with one name field that starts as [initialName], headed by [icon]
/// and [title], with Cancel and a confirm button ([confirmLabel]).
/// Confirming closes the dialog first, then calls [onSubmit] with the dialog's
/// context and the trimmed name, which may be empty: refusing that is up to
/// [onSubmit].
Future<void> showNameDialog(
  BuildContext context, {
  required IconData icon,
  required String title,
  required String label,
  required String initialName,
  required String confirmLabel,
  required void Function(BuildContext dialogContext, String name) onSubmit,
}) {
  var name = initialName;
  return showDialog<void>(
    context: context,
    builder: (context) {
      final colorScheme = Theme.of(context).colorScheme;
      return AlertDialog(
        icon: Icon(icon, color: colorScheme.primary, size: 32),
        title: Text(
          title,
          style: TextStyle(
            color: colorScheme.onSurface,
            fontWeight: FontWeight.w600,
          ),
        ),
        content: TextFormField(
          decoration: InputDecoration(
            labelText: label,
            prefixIcon: Icon(
              FluentIcons.text_field_20_regular,
              color: colorScheme.onSurfaceVariant,
            ),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
            filled: true,
            fillColor: colorScheme.surfaceContainerLow,
          ),
          initialValue: name,
          autofocus: true,
          onChanged: (value) => name = value,
        ),
        actions: [
          const DialogCancel(),
          DialogConfirm(
            onPressed: () {
              Navigator.pop(context);
              onSubmit(context, name.trim());
            },
            label: confirmLabel,
          ),
        ],
      );
    },
  );
}
