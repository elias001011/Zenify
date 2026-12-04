import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/services/data_manager.dart';
import 'package:musify/services/settings_manager.dart';
import 'package:musify/services/zenify_connect_service.dart';
import 'package:musify/widgets/custom_bar.dart';

class ZenifyConnectSettings extends StatelessWidget {
  const ZenifyConnectSettings({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n!;
    return Column(
      children: [
        ValueListenableBuilder<bool>(
          valueListenable: remoteControlEnabled,
          builder: (context, enabled, _) => CustomBar(
            l10n.zenifyConnect,
            FluentIcons.cast_24_regular,
            description: l10n.zenifyConnectDescription,
            trailing: Switch(
              value: enabled,
              onChanged: (value) {
                addOrUpdateData<bool>(
                  'settings',
                  'remoteControlEnabled',
                  value,
                );
                remoteControlEnabled.value = value;
              },
            ),
          ),
        ),
        CustomBar(
          l10n.zenifyConnectPairedDevices,
          FluentIcons.device_eq_24_regular,
          onTap: () async {
            await ZenifyConnectService.instance.loadPairings();
            if (!context.mounted) return;
            await showDialog<void>(
              context: context,
              builder: (_) => const _PairedDevicesDialog(),
            );
          },
        ),
      ],
    );
  }
}

class _PairedDevicesDialog extends StatelessWidget {
  const _PairedDevicesDialog();

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n!;
    final service = ZenifyConnectService.instance;
    return AlertDialog(
      title: Text(l10n.zenifyConnectPairedDevices),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420, maxHeight: 360),
        child: ValueListenableBuilder<List<ZenifyConnectPairing>>(
          valueListenable: service.pairedDevices,
          builder: (context, devices, _) => devices.isEmpty
              ? Text(l10n.zenifyConnectNoDevices)
              : SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (final device in devices)
                        ListTile(
                          key: ValueKey(device.id),
                          title: Text(device.name),
                          trailing: TextButton(
                            onPressed: () => service.forgetPairing(device.id),
                            child: Text(l10n.zenifyConnectForget),
                          ),
                        ),
                    ],
                  ),
                ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.cancel),
        ),
      ],
    );
  }
}
