import 'package:material_ui/material_ui.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/widgets/dialog_parts.dart';

Future<bool> confirmPartialPlaylist(BuildContext context, Map playlist) async {
  if (playlist['playlistSongsIncomplete'] != true) return true;

  return await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          content: Text(context.l10n!.partialPlaylistWarning),
          actions: [
            DialogCancel(onPressed: () => Navigator.pop(context, false)),
            DialogConfirm(
              onPressed: () => Navigator.pop(context, true),
              label: context.l10n!.confirm,
            ),
          ],
        ),
      ) ??
      false;
}
