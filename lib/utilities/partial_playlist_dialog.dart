import 'package:material_ui/material_ui.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/widgets/dialog_parts.dart';

Future<bool> confirmPartialPlaylist(BuildContext context, Map playlist) async {
  if (playlist['playlistSongsIncomplete'] != true) return true;

  return await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          content: Text(dialogContext.l10n!.partialPlaylistWarning),
          actions: [
            DialogCancel(
              onPressed: () => Navigator.of(dialogContext).pop(false),
            ),
            DialogConfirm(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              label: dialogContext.l10n!.confirm,
            ),
          ],
        ),
      ) ??
      false;
}
