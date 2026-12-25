import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../crypto/device_crypto.dart';
import '../../state/recorder_controller.dart';
import '../../theme/app_theme.dart';
import '../widgets/scan_sheet.dart';
import '../widgets/widgets.dart';

class DeviceScreen extends StatelessWidget {
  const DeviceScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    if (!c.connected) {
      return _OfflineDeviceView(controller: c);
    }

    final info = c.info;
    final micBat = info?.battery;
    final caseBat = info?.boxBattery;
    return PageScaffold(
      appBar: AppBar(
        title: Row(
          children: [
            Image.asset(
              'assets/product/d3200_device_connected_white.webp',
              width: 40,
              height: 40,
              fit: BoxFit.contain,
              errorBuilder: (_, _, _) => Image.asset(
                'assets/product/hero_connected_white.png',
                width: 40,
                height: 40,
                fit: BoxFit.contain,
                errorBuilder: (_, _, _) => Icon(
                  Icons.headphones_rounded,
                  size: 28,
                  color: AppColors.textMuted,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                info?.hasIdentity == true ? 'soundcore Work' : 'Connected',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: 'Refresh',
            onPressed: c.phase == AppPhase.busy ? null : c.refreshInfo,
            icon: const Icon(Icons.refresh_rounded),
          ),
          IconButton(
            tooltip: 'Disconnect',
            onPressed: c.disconnect,
            icon: Icon(Icons.link_off_rounded, color: AppColors.coral),
          ),
        ],
      ),
      child: SafeArea(
        bottom: false,
        child: ListView(
          padding: EdgeInsets.fromLTRB(
            20,
            8,
            20,
            PageScaffold.bottomInset(context),
          ),
          children: [
            const SectionLabel('Battery'),
            _DeviceSection(
              key: const ValueKey('device-battery-section'),
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  Column(
                    children: [
                      Image.asset(
                        'assets/product/d3200_device_white.webp',
                        height: 40,
                        errorBuilder: (_, _, _) => const SizedBox.shrink(),
                      ),
                      const SizedBox(height: 4),
                      BatteryRing(
                        percent: micBat ?? 0,
                        charging: info?.charging ?? false,
                        size: 88,
                      ),
                      const SizedBox(height: 5),
                      Text(
                        'Microphone',
                        style: TextStyle(
                          color: AppColors.textSecondary,
                          fontWeight: FontWeight.w600,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                  Container(width: 1, height: 110, color: AppColors.border),
                  Column(
                    children: [
                      Image.asset(
                        'assets/product/d3200_chargebox_white.webp',
                        height: 40,
                        errorBuilder: (_, _, _) => const SizedBox.shrink(),
                      ),
                      const SizedBox(height: 4),
                      BatteryRing(
                        percent: caseBat ?? 0,
                        charging: info?.boxCharging ?? false,
                        size: 88,
                      ),
                      const SizedBox(height: 5),
                      Text(
                        'Charging case',
                        style: TextStyle(
                          color: AppColors.textSecondary,
                          fontWeight: FontWeight.w600,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 24),
            const SectionLabel('Recording'),
            _DeviceSection(
              key: const ValueKey('device-recording-section'),
              child: Column(
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: AccentButton(
                          label: c.recording ? 'Recording…' : 'Start',
                          icon: Icons.mic_rounded,
                          color: AppColors.coral,
                          onPressed: c.recording || c.blocksRecordingControl
                              ? null
                              : c.startRecord,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: AccentButton(
                          label: 'Stop',
                          icon: Icons.stop_rounded,
                          filled: false,
                          color: AppColors.coral,
                          onPressed: !c.recording || c.phase == AppPhase.busy
                              ? null
                              : c.pauseRecord,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  AccentButton(
                    label: 'Sync device clock',
                    icon: Icons.schedule_rounded,
                    filled: false,
                    onPressed: c.phase == AppPhase.busy ? null : c.syncTime,
                  ),
                ],
              ),
            ),
            const SizedBox(height: 24),
            const SectionLabel('Pairing & Binding'),
            _DeviceSection(
              key: const ValueKey('device-pairing-section'),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: AccentButton(
                          label: c.bound ? 'Bound' : 'Bind',
                          icon: Icons.link_rounded,
                          onPressed: c.bound || c.phase == AppPhase.busy
                              ? null
                              : () => c.bindDevice(),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: AccentButton(
                          label: 'Unbind',
                          icon: Icons.link_off_rounded,
                          filled: false,
                          color: AppColors.textSecondary,
                          onPressed: !c.bound || c.phase == AppPhase.busy
                              ? null
                              : () async {
                                  final ok = await showDialog<bool>(
                                    context: context,
                                    builder: (ctx) => AlertDialog(
                                                                            title: const Text('Unbind device?'),
                                      content: Text(
                                        'Sends an unbind command to the device (payload 00, same as Feishu).\n'
                                        '• Recordings are not cleared and the device is not reset\n'
                                        '• The connection drops on success\n'
                                        '• You can scan, connect, and rebind afterwards',
                                        style: TextStyle(
                                          color: AppColors.textSecondary,
                                          height: 1.4,
                                        ),
                                      ),
                                      actions: [
                                        TextButton(
                                          onPressed: () =>
                                              Navigator.pop(ctx, false),
                                          child: const Text('Cancel'),
                                        ),
                                        TextButton(
                                          onPressed: () =>
                                              Navigator.pop(ctx, true),
                                          child: const Text('Unbind'),
                                        ),
                                      ],
                                    ),
                                  );
                                  if (ok == true) await c.unbindDevice();
                                },
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  const Divider(),
                  const SizedBox(height: 10),
                  _FirmwareAuthPanel(controller: c),
                ],
              ),
            ),
            const SizedBox(height: 24),
            const SectionLabel('Device Info'),
            _DeviceSection(
              key: const ValueKey('device-info-section'),
              child: Column(
                children: [
                  const _DeviceInfoRow(label: 'Product', value: 'D3200'),
                  const Divider(),
                  _DeviceInfoRow(
                    label: 'Serial number',
                    value: info?.serialNumber.isNotEmpty == true
                        ? info!.serialNumber
                        : '—',
                  ),
                  const Divider(),
                  _DeviceInfoRow(
                    label: 'Firmware version',
                    value: info?.firmwareVersion.isNotEmpty == true
                        ? info!.firmwareVersion
                        : '—',
                  ),
                  const Divider(),
                  _DeviceInfoRow(label: 'Storage', value: info?.storageLabel ?? '—'),
                ],
              ),
            ),
            const SizedBox(height: 24),
            const SectionLabel('Danger Zone'),
            _DeviceSection(
              key: const ValueKey('device-danger-section'),
              child: AccentButton(
                label: 'Factory reset',
                icon: Icons.restart_alt_rounded,
                color: AppColors.coral,
                filled: false,
                onPressed: c.phase == AppPhase.busy
                    ? null
                    : () async {
                        final ok = await showDialog<bool>(
                          context: context,
                          builder: (ctx) => AlertDialog(
                                                        title: const Text('Factory reset?'),
                            content: Text(
                              'Sends a reset command (0x01/0xB8). '
                              'The device restores its default settings.',
                              style: TextStyle(color: AppColors.textSecondary),
                            ),
                            actions: [
                              TextButton(
                                onPressed: () => Navigator.pop(ctx, false),
                                child: const Text('Cancel'),
                              ),
                              TextButton(
                                onPressed: () => Navigator.pop(ctx, true),
                                child: Text(
                                  'Reset',
                                  style: TextStyle(color: AppColors.coral),
                                ),
                              ),
                            ],
                          ),
                        );
                        if (ok == true) await c.resetDevice();
                      },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _FirmwareAuthPanel extends StatelessWidget {
  const _FirmwareAuthPanel({required this.controller});

  final RecorderController controller;

  (String, Color) _statusBadge() {
    switch (controller.authState) {
      case DeviceAuthState.authenticated:
        return ('Authenticated', AppColors.mint);
      case DeviceAuthState.authenticating:
        return ('Authenticating…', AppColors.accent);
      case DeviceAuthState.noBindingKey:
        return ('No device key', AppColors.amber);
      case DeviceAuthState.failed:
        return ('Authentication failed', AppColors.coral);
      case DeviceAuthState.unknown:
        return (
          controller.hasAuthCredentials ? 'Key saved' : 'No key configured',
          controller.hasAuthCredentials ? AppColors.accent : AppColors.textMuted,
        );
      case DeviceAuthState.unconfigured:
        return ('No key configured', AppColors.textMuted);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final (badgeLabel, badgeColor) = _statusBadge();
    final busy = c.phase == AppPhase.busy;

    return Column(
      key: const ValueKey('device-auth-panel'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                'Firmware 03.56+ authentication (0B/8B)',
                style: TextStyle(
                  color: AppColors.textPrimary,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            StatusPill(label: badgeLabel, color: badgeColor),
          ],
        ),
        const SizedBox(height: 6),
        Text(
          c.hasAuthCredentials
              ? 'Account ID: ${_maskId(c.authCredentials!.accountId)}'
              : 'New firmware needs a binding key for 0B/8B authentication. If the device is not bound to the official app, use key binding directly; to coexist with the official app, import a btsnoop log or the key.',
          style: TextStyle(
            color: AppColors.textSecondary,
            fontSize: 12,
            height: 1.35,
          ),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: AccentButton(
                label: 'Key binding',
                icon: Icons.vpn_key_rounded,
                filled: !c.hasAuthCredentials,
                onPressed: busy ? null : () => c.bindDeviceWithKey(),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: AccentButton(
                label: 'Import key',
                icon: Icons.upload_file_rounded,
                filled: false,
                onPressed: busy ? null : () => _showAuthImportDialog(context, c),
              ),
            ),
          ],
        ),
        if (c.hasAuthCredentials) ...[
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: AccentButton(
                  label: 'Re-authenticate',
                  icon: Icons.verified_user_outlined,
                  filled: false,
                  onPressed: busy
                      ? null
                      : () async {
                          final ok = await c.authenticateSession();
                          if (ok) {
                            await c.syncTime();
                            await c.listFiles();
                          }
                        },
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: AccentButton(
                  label: 'Clear key',
                  icon: Icons.delete_outline_rounded,
                  filled: false,
                  color: AppColors.textSecondary,
                  onPressed: busy ? null : () => c.clearAuthCredentials(),
                ),
              ),
            ],
          ),
        ],
      ],
    );
  }

  static String _maskId(String id) {
    if (id.length <= 12) return id;
    return '${id.substring(0, 6)}…${id.substring(id.length - 6)}';
  }
}

Future<void> _showAuthImportDialog(
  BuildContext context,
  RecorderController controller,
) async {
  final existing = controller.authCredentials;
  final accountCtrl = TextEditingController(text: existing?.accountId ?? '');
  final keyCtrl = TextEditingController(text: existing?.bindingKeyHex ?? '');
  final emailCtrl = TextEditingController(text: existing?.email ?? '');
  var inputIsSharedSecret = false;
  String? formError;

  await showDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setState) => AlertDialog(
                title: const Text('Import firmware binding key'),
        content: SingleChildScrollView(
          child: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'Auto-extract the 0B/87 account ID and 0B/88 shared secret from an Android btsnoop_hci.log, or enter the hex key manually.',
                  style: TextStyle(
                    color: AppColors.textSecondary,
                    fontSize: 12,
                    height: 1.4,
                  ),
                ),
                const SizedBox(height: 12),
                AccentButton(
                  label: 'Extract from btsnoop_hci.log',
                  icon: Icons.folder_open_rounded,
                  filled: false,
                  onPressed: () async {
                    try {
                      final file = await openFile();
                      if (file == null) return;
                      final bytes = await file.readAsBytes();
                      final extracted = controller.parseBtsnoopBytes(bytes);
                      if (extracted.accountId == null &&
                          extracted.bindingKey == null) {
                        setState(() {
                          formError = 'No 0B/87 or 0B/88 binding frames found in the file';
                        });
                        return;
                      }
                      setState(() {
                        if (extracted.accountId != null) {
                          accountCtrl.text = extracted.accountId!;
                        }
                        if (extracted.bindingKey != null) {
                          keyCtrl.text = DeviceCrypto.toHex(
                            extracted.bindingKey!,
                          );
                          inputIsSharedSecret = false;
                        }
                        if (extracted.email != null) {
                          emailCtrl.text = extracted.email!;
                        }
                        formError = extracted.isComplete
                            ? null
                            : 'Only partial info extracted; fill in the remaining fields';
                      });
                    } catch (e) {
                      setState(() => formError = 'Could not read file: $e');
                    }
                  },
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: accountCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Account ID (40 hex digits)',
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: keyCtrl,
                  decoration: InputDecoration(
                    labelText: inputIsSharedSecret
                        ? '0B/88 Shared Secret (64 hex digits)'
                        : 'Binding Key (64 hex digits)',
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 6),
                CheckboxListTile(
                  value: inputIsSharedSecret,
                  onChanged: (v) =>
                      setState(() => inputIsSharedSecret = v == true),
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: const Text(
                    'Input is the raw 0B/88 shared_secret (HKDF derived automatically)',
                    style: TextStyle(fontSize: 12),
                  ),
                ),
                TextField(
                  controller: emailCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Account email (optional, for 0B/03)',
                    isDense: true,
                  ),
                ),
                if (formError != null) ...[
                  const SizedBox(height: 10),
                  Text(
                    formError!,
                    style: TextStyle(
                      color: AppColors.coral,
                      fontSize: 12,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () async {
              final accountId = accountCtrl.text.trim();
              final parsed = DeviceCrypto.parseHex(keyCtrl.text);
              if (accountId.isEmpty) {
                setState(() => formError = 'Enter an Account ID');
                return;
              }
              if (parsed == null || parsed.length != 32) {
                setState(() => formError = 'Key must be 32 bytes (64 hex digits)');
                return;
              }
              final email = emailCtrl.text.trim();
              final creds = inputIsSharedSecret
                  ? DeviceAuthCredentials.fromSharedSecret(
                      accountId: accountId,
                      sharedSecret: parsed,
                      email: email.isEmpty ? null : email,
                    )
                  : DeviceAuthCredentials(
                      accountId: accountId,
                      bindingKeyHex: DeviceCrypto.toHex(parsed),
                      email: email.isEmpty ? null : email,
                    );
              Navigator.pop(ctx);
              await controller.saveAuthCredentials(creds);
            },
            child: const Text('Save & authenticate'),
          ),
        ],
      ),
    ),
  );
  accountCtrl.dispose();
  keyCtrl.dispose();
  emailCtrl.dispose();
}

class _DeviceSection extends StatelessWidget {
  _DeviceSection({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(18),
  });

  final Widget child;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    return SurfaceCard(
      padding: padding,
      child: child,
    );
  }
}

class _DeviceInfoRow extends StatelessWidget {
  const _DeviceInfoRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                color: AppColors.textMuted,
                fontSize: 13,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: AppColors.textPrimary,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Disconnected Device tab: still show last known / bound unit.
class _OfflineDeviceView extends StatelessWidget {
  const _OfflineDeviceView({required this.controller});

  final RecorderController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final d = c.displayDevice;

    return PageScaffold(
      child: SafeArea(
        bottom: false,
        child: ListView(
          padding: EdgeInsets.fromLTRB(
            20,
            16,
            20,
            PageScaffold.bottomInset(context),
          ),
          children: [
            const PageTitle('Device'),
            const SizedBox(height: 18),
            if (d != null) ...[
              SurfaceCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Center(child: _OfflineProductImage()),
                    const SizedBox(height: 10),
                    Text(
                      d.displayName,
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.headlineMedium,
                    ),
                    if (c.bound || d.isBoundAdvertised) ...[
                      const SizedBox(height: 10),
                      Center(
                        child: StatusPill(
                          label: c.bound ? 'Bound' : 'Advertised as bound',
                          color: AppColors.accent,
                        ),
                      ),
                    ],
                    if (d.macAddress != null && d.macAddress!.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      Text(
                        d.macAddress!,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: AppColors.textMuted,
                          fontSize: 12,
                          fontFeatures: [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                    const SizedBox(height: 14),
                    Text(
                      'Device disconnected. Tap the button below to scan and reconnect.',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: AppColors.textSecondary,
                        fontSize: 13,
                        height: 1.35,
                      ),
                    ),
                    const SizedBox(height: 14),
                    AccentButton(
                      label: 'Scan & connect',
                      icon: Icons.radar_rounded,
                      onPressed: () => showScanDevicesSheet(context),
                    ),
                  ],
                ),
              ),
            ] else ...[
              SurfaceCard(
                child: Column(
                  children: [
                    Icon(
                      Icons.devices_other_rounded,
                      size: 48,
                      color: AppColors.textMuted,
                    ),
                    const SizedBox(height: 16),
                    Text(
                      'No device connected',
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'Scan for a nearby soundcore Work (D3200) and connect.',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: AppColors.textMuted,
                        fontSize: 13,
                      ),
                    ),
                    const SizedBox(height: 16),
                    AccentButton(
                      label: 'Scan devices',
                      icon: Icons.radar_rounded,
                      onPressed: () => showScanDevicesSheet(context),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _OfflineProductImage extends StatelessWidget {
  const _OfflineProductImage();

  @override
  Widget build(BuildContext context) {
    return Semantics(
      image: true,
      label: 'Device offline, Bluetooth disconnected',
      child: SizedBox(
        width: 220,
        height: 142,
        child: Stack(
          alignment: Alignment.center,
          children: [
            Opacity(
              opacity: 0.62,
              child: ColorFiltered(
                colorFilter: const ColorFilter.matrix([
                  0.2126,
                  0.7152,
                  0.0722,
                  0,
                  0,
                  0.2126,
                  0.7152,
                  0.0722,
                  0,
                  0,
                  0.2126,
                  0.7152,
                  0.0722,
                  0,
                  0,
                  0,
                  0,
                  0,
                  1,
                  0,
                ]),
                child: Image.asset(
                  'assets/product/d3200_device_connected_white.webp',
                  height: 132,
                  fit: BoxFit.contain,
                  excludeFromSemantics: true,
                  errorBuilder: (_, _, _) => Icon(
                    Icons.headphones_rounded,
                    size: 64,
                    color: AppColors.textMuted,
                  ),
                ),
              ),
            ),
            Positioned(
              top: 7,
              right: 27,
              child: Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: AppColors.coral.withValues(alpha: 0.08),
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: AppColors.coral.withValues(alpha: 0.24),
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: AppColors.coral.withValues(alpha: 0.12),
                      blurRadius: 14,
                      offset: const Offset(0, 5),
                    ),
                  ],
                ),
                child: Icon(
                  Icons.bluetooth_disabled_rounded,
                  size: 24,
                  color: AppColors.coral,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
