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

import 'package:dart_cast/dart_cast.dart';
import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:material_ui/material_ui.dart';
import 'package:musify/extensions/l10n.dart';
import 'package:musify/main.dart' show audioHandler;
import 'package:musify/services/cast_manager.dart';
import 'package:musify/services/settings_manager.dart' show offlineMode;
import 'package:musify/services/zenify_connect_cast_session.dart';
import 'package:musify/services/zenify_connect_service.dart';
import 'package:musify/utilities/flutter_toast.dart';
import 'package:musify/utilities/formatter.dart';

/// Opens the dialog to cast the song that is playing to a TV or a speaker on
/// the network: the devices it finds, and the controls of the one that has
/// the song.
Future<void> showCastDialog(BuildContext context) async {
  if (offlineMode.value) return;
  if (!CastManager.hasActiveSession && audioHandler.mediaItem.value == null) {
    showToast(context, context.l10n!.castNothingPlaying);
    return;
  }
  final cast = CastManager.instance;
  // Looking costs a few seconds of network: only when none has the song.
  if (!cast.isCasting) unawaited(cast.scan());
  final closeDiscovery = ZenifyConnectService.instance.openDiscoveryView();
  try {
    await showDialog<void>(
      context: context,
      builder: (_) => const _CastDialog(),
    );
  } finally {
    unawaited(cast.stopScan());
    cast.cancelConnect();
    closeDiscovery();
  }
}

class _CastDialog extends StatefulWidget {
  const _CastDialog();

  @override
  State<_CastDialog> createState() => _CastDialogState();
}

class _CastDialogState extends State<_CastDialog> {
  @override
  void initState() {
    super.initState();
    offlineMode.addListener(_onOfflineModeChanged);
  }

  @override
  void dispose() {
    offlineMode.removeListener(_onOfflineModeChanged);
    super.dispose();
  }

  void _onOfflineModeChanged() {
    if (!offlineMode.value || !mounted) return;
    final route = ModalRoute.of(context);
    if (route != null && route.isActive) route.navigator?.removeRoute(route);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n!;
    final cast = CastManager.instance;
    final connect = ZenifyConnectService.instance;
    final scheme = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Row(
        children: [
          Icon(FluentIcons.cast_24_regular, color: scheme.primary),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              l10n.castToDevice,
              style: TextStyle(
                color: scheme.onSurface,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
      contentPadding: const EdgeInsets.fromLTRB(24, 12, 24, 0),
      content: SizedBox(
        width: 420,
        child: ListenableBuilder(
          listenable: Listenable.merge([
            cast.devices,
            cast.scanning,
            cast.connecting,
            cast.active,
            connect.peers,
            connect.outgoingPairing,
            connect.incomingController,
          ]),
          builder: (context, _) => SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (cast.active.value case final device?)
                  _ActiveDevice(device: device),
                if (connect.incomingController.value case final controller?)
                  _IncomingController(name: controller),
                if (connect.outgoingPairing.value case final pairing?)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Text(
                      l10n.zenifyConnectPairOnOtherDevice(pairing.code),
                    ),
                  ),
                for (final peer in connect.peers.value)
                  if (ZenifyConnectCastSession.deviceId(peer) !=
                      cast.active.value?.id)
                    _ZenifyDeviceTile(peer: peer),
                if (cast.scanning.value)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Row(
                      children: [
                        const SizedBox(
                          width: 24,
                          child: Center(
                            child: SizedBox.square(
                              dimension: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Text(l10n.castScanning),
                      ],
                    ),
                  ),
                for (final device in cast.devices.value)
                  if (device.id != cast.active.value?.id)
                    _DeviceTile(device: device),
                if (cast.devices.value.isEmpty &&
                    connect.peers.value.isEmpty &&
                    !cast.scanning.value &&
                    cast.active.value == null)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          l10n.castNoDevices,
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                        const SizedBox(height: 6),
                        Text(
                          l10n.castNoDevicesHint,
                          style: TextStyle(color: scheme.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
      actions: [
        ListenableBuilder(
          listenable: Listenable.merge([cast.scanning, cast.connecting]),
          builder: (context, _) => TextButton(
            onPressed: cast.scanning.value || cast.connecting.value != null
                ? null
                : cast.scan,
            child: Text(l10n.castScanAgain),
          ),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(MaterialLocalizations.of(context).closeButtonLabel),
        ),
      ],
    );
  }
}

class _ZenifyDeviceTile extends StatelessWidget {
  const _ZenifyDeviceTile({required this.peer});

  final ZenifyConnectPeer peer;

  @override
  Widget build(BuildContext context) {
    final cast = CastManager.instance;
    final l10n = context.l10n!;
    final connecting =
        cast.connecting.value?.id == ZenifyConnectCastSession.deviceId(peer);
    return ListTile(
      contentPadding: EdgeInsets.zero,
      horizontalTitleGap: 12,
      minLeadingWidth: 24,
      visualDensity: VisualDensity.compact,
      mouseCursor: WidgetStateMouseCursor.clickable,
      leading: Icon(
        FluentIcons.desktop_24_regular,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
      title: Text(peer.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(l10n.zenifyConnect),
      trailing: connecting
          ? const SizedBox.square(
              dimension: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : null,
      onTap: cast.connecting.value != null
          ? null
          : () async {
              final result = await cast.connectZenify(peer);
              if (result == CastConnectResult.failed && context.mounted) {
                showToast(context, l10n.castFailed);
              }
            },
    );
  }
}

class _DeviceTile extends StatelessWidget {
  const _DeviceTile({required this.device});

  final CastDevice device;

  @override
  Widget build(BuildContext context) {
    final cast = CastManager.instance;
    final scheme = Theme.of(context).colorScheme;
    final isConnecting = cast.connecting.value?.id == device.id;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      horizontalTitleGap: 12,
      minLeadingWidth: 24,
      visualDensity: VisualDensity.compact,
      mouseCursor: WidgetStateMouseCursor.clickable,
      leading: Icon(
        device.protocol == CastProtocol.chromecast
            ? FluentIcons.cast_24_regular
            : FluentIcons.tv_24_regular,
        color: scheme.onSurfaceVariant,
      ),
      title: Text(device.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        device.protocol == CastProtocol.chromecast ? 'Chromecast' : 'DLNA',
      ),
      trailing: isConnecting
          ? const SizedBox.square(
              dimension: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : null,
      onTap: cast.connecting.value != null
          ? null
          : () async {
              final result = await cast.connect(device);
              if (result == CastConnectResult.failed && context.mounted) {
                showToast(context, context.l10n!.castFailed);
              }
            },
    );
  }
}

/// Where the device is in the song, in seconds. It seeks once, when the thumb
/// is let go: a device is asked over the network, not on every pixel.
class _SeekBar extends StatefulWidget {
  const _SeekBar({required this.at, required this.total});

  final int at;
  final int total;

  @override
  State<_SeekBar> createState() => _SeekBarState();
}

class _SeekBarState extends State<_SeekBar> {
  double? _dragging;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.total > 0;
    return Slider(
      value: (_dragging ?? widget.at.toDouble()).clamp(
        0.0,
        enabled ? widget.total.toDouble() : 1.0,
      ),
      max: enabled ? widget.total.toDouble() : 1,
      onChanged: enabled ? (value) => setState(() => _dragging = value) : null,
      onChangeEnd: (value) {
        setState(() => _dragging = null);
        unawaited(CastManager.instance.seek(Duration(seconds: value.round())));
      },
    );
  }
}

/// The device that has the song: play or pause, where it is, and stop.
class _ActiveDevice extends StatelessWidget {
  const _ActiveDevice({required this.device});

  final CastDevice device;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n!;
    final cast = CastManager.instance;
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: scheme.secondaryContainer,
          borderRadius: BorderRadius.circular(16),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                l10n.castCastingTo(device.name),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontWeight: FontWeight.w700,
                  color: scheme.onSecondaryContainer,
                ),
              ),
              const SizedBox(height: 4),
              Row(
                children: [
                  ValueListenableBuilder<SessionState?>(
                    valueListenable: cast.state,
                    builder: (context, _, __) {
                      final playing = cast.isPlaying;
                      return IconButton(
                        mouseCursor: WidgetStateMouseCursor.clickable,
                        padding: EdgeInsets.zero,
                        visualDensity: VisualDensity.compact,
                        constraints: const BoxConstraints.tightFor(
                          width: 36,
                          height: 36,
                        ),
                        onPressed: cast.togglePlay,
                        tooltip: playing ? l10n.pause : l10n.play,
                        icon: Icon(
                          playing
                              ? FluentIcons.pause_24_filled
                              : FluentIcons.play_24_filled,
                          color: scheme.onSecondaryContainer,
                        ),
                      );
                    },
                  ),
                  Expanded(
                    child: ListenableBuilder(
                      listenable: Listenable.merge([
                        cast.position,
                        cast.duration,
                      ]),
                      builder: (context, _) {
                        final total = cast.duration.value.inSeconds;
                        final at = cast.position.value.inSeconds.clamp(
                          0,
                          total,
                        );
                        return Row(
                          children: [
                            Expanded(
                              child: _SeekBar(at: at, total: total),
                            ),
                            Text(
                              formatDuration(at),
                              style: TextStyle(
                                fontSize: 12,
                                color: scheme.onSecondaryContainer,
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                ],
              ),
              Align(
                alignment: AlignmentDirectional.centerEnd,
                child: TextButton.icon(
                  onPressed: cast.disconnect,
                  icon: const Icon(FluentIcons.dismiss_circle_24_regular),
                  label: Text(l10n.castStop),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Another device plays on this one: it can be ended from here as well.
class _IncomingController extends StatelessWidget {
  const _IncomingController({required this.name});

  final String name;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n!;
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: scheme.secondaryContainer,
          borderRadius: BorderRadius.circular(16),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                l10n.castPlayingFrom(name),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontWeight: FontWeight.w700,
                  color: scheme.onSecondaryContainer,
                ),
              ),
              Align(
                alignment: AlignmentDirectional.centerEnd,
                child: TextButton.icon(
                  onPressed: () => unawaited(
                    ZenifyConnectService.instance.stopReceiverSession(),
                  ),
                  icon: const Icon(FluentIcons.dismiss_circle_24_regular),
                  label: Text(l10n.castStop),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
