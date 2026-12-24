import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/app_state.dart';
import '../core/device_activity.dart';
import '../core/device_link.dart';
import '../core/models.dart';
import '../core/received_file_notifications.dart';
import '../core/time_text.dart';
import 'add_device_screen.dart';
import 'app_colors.dart';

/// Paired devices with their connection and what was last exchanged with each,
/// then a list of recent activity. Adding a device is its own screen.
class DevicesScreen extends StatefulWidget {
  const DevicesScreen({super.key});

  @override
  State<DevicesScreen> createState() => _DevicesScreenState();
}

class _DevicesScreenState extends State<DevicesScreen> {
  static const _shortListLength = 8;

  final Set<String> _handledShareBatchIds = <String>{};
  bool _sharePromptVisible = false;
  bool _showAllActivity = false;
  late final Timer _clock;

  @override
  void initState() {
    super.initState();
    // Keeps "3 min. ago" right while the screen is open.
    _clock = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _clock.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();

    _showIncomingShareIfNeeded(context, state);
    return Scaffold(
      appBar: AppBar(title: const Text('Devices')),
      body: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: _body(context, state),
          ),
        ),
      ),
    );
  }

  Widget _body(BuildContext context, AppState state) {
    if (state.syncPermissionDenied) {
      return _Problem(
        title: 'Permission needed',
        message:
            'Allow access to nearby devices so that this one can find the others.',
        actionLabel: 'Allow',
        onAction: state.retrySyncServices,
      );
    }
    if (state.startupError case final error?) {
      return _Problem(
        title: 'Sync could not start',
        message: error,
        actionLabel: 'Try again',
        onAction: state.retrySyncServices,
      );
    }
    if (!state.isReady) {
      return const Center(child: CircularProgressIndicator());
    }

    final devices = state.pairedStore.devices;
    final finished = state.activity.entries.where((e) => !e.isActive).toList();
    final shown = _showAllActivity
        ? finished
        : finished.take(_shortListLength).toList();
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
      children: [
        if (state.lastError case final error?) ...[
          _ErrorBanner(message: error, onDismiss: state.dismissError),
          const SizedBox(height: 12),
        ],
        if (pendingComparison(state) case final panel?) ...[
          Card(
            child: Padding(padding: const EdgeInsets.all(16), child: panel),
          ),
          const SizedBox(height: 12),
        ],
        _ThisDeviceCard(state: state),
        const SizedBox(height: 24),
        _SectionTitle(
          title: 'Your devices',
          action: devices.isEmpty
              ? null
              : TextButton.icon(
                  onPressed: () => _addDevice(context, state),
                  icon: const Icon(Icons.add_rounded, size: 20),
                  label: const Text('Add device'),
                ),
        ),
        if (devices.isEmpty)
          _NoDevicesCard(onAdd: () => _addDevice(context, state))
        else
          for (final device in devices)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: _DeviceCard(
                state: state,
                device: device,
                onSendFile: () => _pickAndSend(context, state, device),
                onUnpair: () => _confirmUnpair(context, state, device),
              ),
            ),
        if (finished.isNotEmpty) ...[
          const SizedBox(height: 12),
          _SectionTitle(
            title: 'Recent activity',
            action: TextButton(
              onPressed: state.clearActivity,
              child: const Text('Clear'),
            ),
          ),
          Card(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final entry in shown) ...[
                  if (entry != shown.first)
                    const Divider(height: 1, color: AppColors.control),
                  _ActivityRow(state: state, entry: entry),
                ],
                if (shown.length < finished.length)
                  TextButton(
                    onPressed: () => setState(() => _showAllActivity = true),
                    child: Text('Show all ${finished.length}'),
                  ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Future<void> _addDevice(BuildContext context, AppState state) async {
    final messenger = ScaffoldMessenger.of(context);
    final name = await Navigator.of(
      context,
    ).push<String>(MaterialPageRoute(builder: (_) => const AddDeviceScreen()));
    if (name != null) {
      messenger.showSnackBar(SnackBar(content: Text('Paired with $name.')));
    }
  }

  Future<void> _confirmUnpair(
    BuildContext context,
    AppState state,
    PairedDevice device,
  ) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Unpair ${device.name}?'),
        content: Text(
          'Nothing more is sent to it or received from it, and its activity is '
          'removed from the list. Unpair this device on ${device.name} too. '
          'To sync again, pair them again.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            style: TextButton.styleFrom(foregroundColor: AppColors.danger),
            child: const Text('Unpair'),
          ),
        ],
      ),
    );
    if (confirmed == true) await state.unpairDevice(device.id);
  }

  Future<void> _pickAndSend(
    BuildContext context,
    AppState state,
    PairedDevice device,
  ) async {
    final result = await FilePicker.pickFiles(
      allowMultiple: true,
      withData: false,
    );
    final files = [
      for (final file in result?.files ?? const <PlatformFile>[])
        if (file.path case final path?) File(path),
    ];
    // The picker may have put the app in the background; wait until devices were
    // looked for again.
    await state.whenResumeSettled();
    await state.sendFilesTo(files, device.id);
  }

  Future<String?> _chooseReachableDevice(
    BuildContext context,
    AppState state, {
    required String title,
  }) {
    return showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                title: Text(title),
                subtitle: const Text('Choose a device'),
              ),
              for (final device in state.reachablePairedDevices)
                ListTile(
                  leading: const Icon(Icons.devices_rounded),
                  title: Text(device.name),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () => Navigator.pop(context, device.id),
                ),
              ListTile(
                leading: const Icon(Icons.close_rounded),
                title: const Text('Cancel'),
                onTap: () => Navigator.pop(context),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showIncomingShareIfNeeded(BuildContext context, AppState state) {
    final batch = state.pendingShareBatch;
    if (batch == null ||
        !shouldPromptForShareBatch(
          batch: batch,
          isReady: state.isReady,
          promptVisible: _sharePromptVisible,
          handledBatchIds: _handledShareBatchIds,
        )) {
      return;
    }
    _sharePromptVisible = true;
    _handledShareBatchIds.add(batch.id);
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      // Captured before the awaits below so the failure report never needs a
      // BuildContext across an async gap.
      final messenger = ScaffoldMessenger.of(context);
      try {
        // The share brought the app back from the background; wait for the
        // resume to re-probe devices before judging whether one is reachable.
        await state.hasReachableDeviceOnceSettled();
        if (!context.mounted) return;
        if (state.reachablePairedDevices.isEmpty) {
          messenger.showSnackBar(
            SnackBar(
              content: Text(
                state.pairedStore.devices.isEmpty
                    ? 'Add a device first, then share again.'
                    : 'None of your devices could be reached. Open ClipboardSS on one, then share again.',
              ),
            ),
          );
          await state.dismissPendingShare();
          return;
        }
        final deviceId = await _chooseReachableDevice(
          context,
          state,
          title: batch.attachments.length == 1
              ? 'Send ${batch.attachments.first.name}'
              : 'Send ${batch.attachments.length} shared files',
        );
        if (deviceId == null) {
          // Dismissed on purpose. The batch has to be consumed here: a batch that
          // stays pending re-opens this sheet on the next rebuild, forever.
          await state.dismissPendingShare();
          return;
        }
        // Another share may come in while this one is being sent.
        _sharePromptVisible = false;
        final result = await state.sendPendingShareTo(deviceId);
        if (result != null && result.hasFailures) {
          messenger.showSnackBar(
            SnackBar(
              content: Text(
                '${result.failed} of ${result.total} shared files could not be sent.'
                '${result.reason == null ? '' : ' ${result.reason}'}',
              ),
            ),
          );
        }
      } finally {
        _sharePromptVisible = false;
      }
    });
  }
}

/// [eventTime] in the user's locale and 12/24-hour setting.
String _when(BuildContext context, DateTime time) => eventTime(
  time,
  DateTime.now(),
  clock: (t) => _clockTime(context, t),
  monthDay: MaterialLocalizations.of(context).formatShortMonthDay,
);

String _capitalized(String text) => text[0].toUpperCase() + text.substring(1);

String _clockTime(BuildContext context, DateTime time) =>
    MaterialLocalizations.of(context).formatTimeOfDay(
      TimeOfDay.fromDateTime(time),
      alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
    );

TextStyle? _small(BuildContext context, [Color color = AppColors.muted]) =>
    Theme.of(context).textTheme.bodySmall?.copyWith(color: color, height: 1.4);

class _SectionTitle extends StatelessWidget {
  final String title;
  final Widget? action;

  const _SectionTitle({required this.title, this.action});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(left: 4, bottom: 8),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 40),
        child: Row(
          children: [
            Expanded(
              child: Semantics(
                header: true,
                child: Text(
                  title,
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ),
            ?action,
          ],
        ),
      ),
    );
  }
}

class _ErrorBanner extends StatelessWidget {
  final String message;
  final VoidCallback onDismiss;

  const _ErrorBanner({required this.message, required this.onDismiss});

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppColors.danger.withValues(alpha: 0.14),
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.only(left: 14),
        child: Row(
          children: [
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Text(message, style: _small(context, AppColors.text)),
              ),
            ),
            IconButton(
              onPressed: onDismiss,
              icon: const Icon(Icons.close_rounded, size: 18),
              tooltip: 'Dismiss',
            ),
          ],
        ),
      ),
    );
  }
}

class _Problem extends StatelessWidget {
  final String title;
  final String message;
  final String actionLabel;
  final VoidCallback onAction;

  const _Problem({
    required this.title,
    required this.message,
    required this.actionLabel,
    required this.onAction,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(title, style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            Text(message, textAlign: TextAlign.center, style: _small(context)),
            const SizedBox(height: 20),
            FilledButton(onPressed: onAction, child: Text(actionLabel)),
          ],
        ),
      ),
    );
  }
}

class _ThisDeviceCard extends StatelessWidget {
  final AppState state;

  const _ThisDeviceCard({required this.state});

  @override
  Widget build(BuildContext context) {
    final paused = state.isSyncPaused;
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 12, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('This device', style: _small(context)),
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              state.identity.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.titleSmall
                                  ?.copyWith(fontWeight: FontWeight.w700),
                            ),
                          ),
                          IconButton(
                            onPressed: () => _rename(context),
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(Icons.edit_rounded, size: 16),
                            color: AppColors.muted,
                            tooltip: 'Rename this device',
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                Text(
                  paused ? 'Sync paused' : 'Sync on',
                  style: _small(context),
                ),
                const SizedBox(width: 8),
                Semantics(
                  label: 'Sync',
                  child: Switch(
                    value: !paused,
                    onChanged: (on) => state.setSyncPaused(!on),
                  ),
                ),
              ],
            ),
            Text(_note(paused), style: _small(context)),
          ],
        ),
      ),
    );
  }

  String _note(bool paused) {
    if (paused) {
      return 'Nothing is sent or received until you turn sync back on.';
    }
    final files = Platform.isIOS
        ? 'Files you receive are in the Files app, under Clipboard Companion.'
        : 'Files you receive are saved to Downloads.';
    return Platform.isAndroid || Platform.isIOS
        ? 'Syncs while this app is open. $files'
        : files;
  }

  Future<void> _rename(BuildContext context) async {
    final name = await showDialog<String>(
      context: context,
      builder: (_) => _RenameDialog(name: state.identity.name),
    );
    if (name != null) await state.renameThisDevice(name);
  }
}

class _RenameDialog extends StatefulWidget {
  final String name;

  const _RenameDialog({required this.name});

  @override
  State<_RenameDialog> createState() => _RenameDialogState();
}

class _RenameDialogState extends State<_RenameDialog> {
  late final _controller = TextEditingController(text: widget.name);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Rename this device'),
      content: TextField(
        controller: _controller,
        autofocus: true,
        maxLength: 40,
        decoration: const InputDecoration(
          labelText: 'Name',
          helperText:
              'Devices you pair from now on show this name. Ones that are already paired keep the old one.',
          helperMaxLines: 3,
        ),
        onSubmitted: (name) => Navigator.pop(context, name),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context, _controller.text),
          child: const Text('Save'),
        ),
      ],
    );
  }
}

class _NoDevicesCard extends StatelessWidget {
  final VoidCallback onAdd;

  const _NoDevicesCard({required this.onAdd});

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          children: [
            const Icon(Icons.devices_rounded, size: 40, color: AppColors.muted),
            const SizedBox(height: 12),
            Text(
              'No devices yet',
              style: Theme.of(
                context,
              ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 4),
            Text(
              'Pair your computer or another phone to copy on one and paste on the other.',
              textAlign: TextAlign.center,
              style: _small(context),
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: onAdd,
              icon: const Icon(Icons.add_rounded, size: 20),
              label: const Text('Add a device'),
            ),
          ],
        ),
      ),
    );
  }
}

class _DeviceCard extends StatelessWidget {
  final AppState state;
  final PairedDevice device;
  final VoidCallback onSendFile;
  final VoidCallback onUnpair;

  const _DeviceCard({
    required this.state,
    required this.device,
    required this.onSendFile,
    required this.onUnpair,
  });

  @override
  Widget build(BuildContext context) {
    final status = state.statusOf(device);
    final times = state.activity.timesFor(device.id);
    final transfers = state.activity.active
        .where((entry) => entry.deviceId == device.id)
        .toList();
    final color = switch (status) {
      DeviceStatus.connected => AppColors.success,
      _ when status.isWarning => AppColors.warning,
      _ => AppColors.faint,
    };
    final advice = state.isSyncPaused
        ? 'Sync is paused for all devices.'
        : status.advice(device.name);
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 4, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                _DeviceIcon(dotColor: color),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        device.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Text.rich(
                        TextSpan(
                          children: [
                            TextSpan(
                              text: status.label,
                              style: TextStyle(
                                color: color == AppColors.faint
                                    ? AppColors.muted
                                    : color,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            if (_since(context, status, times)
                                case final since?)
                              TextSpan(text: since),
                          ],
                        ),
                        style: _small(context),
                      ),
                    ],
                  ),
                ),
                _menu(status),
              ],
            ),
            Padding(
              padding: const EdgeInsets.only(right: 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (advice != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      advice,
                      style: _small(
                        context,
                        status.isWarning ? AppColors.warning : AppColors.muted,
                      ),
                    ),
                  ],
                  if (!times.isEmpty || advice == null) ...[
                    const SizedBox(height: 10),
                    _LastTimes(times: times),
                  ],
                  for (final transfer in transfers)
                    _TransferProgress(
                      entry: transfer,
                      onCancel: () => state.cancelTransfer(transfer.id),
                    ),
                  if (!state.isSyncPaused) ...[
                    const SizedBox(height: 12),
                    _buttons(status),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  String? _since(BuildContext context, DeviceStatus status, DeviceTimes times) {
    if (status == DeviceStatus.connected) {
      final since = state.links.connectedSince(device.id);
      if (since == null) return null;
      final now = DateTime.now();
      // A clock time, not "5 min. ago", which would read as over.
      final time = now.difference(since).inHours < 1
          ? _clockTime(context, since)
          : _when(context, since);
      return ' since $time';
    }
    if (status == DeviceStatus.offline) {
      final seen = times.lastSeenAt;
      return seen == null
          ? ' · not seen yet'
          : ' · last seen ${_when(context, seen)}';
    }
    return null;
  }

  Widget _buttons(DeviceStatus status) {
    final canSend =
        status == DeviceStatus.connected || status == DeviceStatus.sendOnly;
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        if (!device.connected)
          FilledButton.tonalIcon(
            onPressed: () => state.setDevicePaused(device.id, false),
            icon: const Icon(Icons.play_arrow_rounded, size: 18),
            label: const Text('Resume'),
          )
        else if (status == DeviceStatus.needsPairing)
          // Nothing else helps then.
          FilledButton.tonalIcon(
            onPressed: onUnpair,
            icon: const Icon(Icons.link_off_rounded, size: 18),
            label: const Text('Unpair…'),
          )
        else ...[
          if (canSend)
            FilledButton.tonalIcon(
              onPressed: onSendFile,
              icon: const Icon(Icons.upload_file_rounded, size: 18),
              label: const Text('Send file'),
            )
          else
            FilledButton.tonalIcon(
              onPressed: status == DeviceStatus.checking
                  ? null
                  : () => state.checkDevice(device.id),
              icon: const Icon(Icons.refresh_rounded, size: 18),
              label: const Text('Check again'),
            ),
          TextButton.icon(
            onPressed: () => state.setDevicePaused(device.id, true),
            icon: const Icon(Icons.pause_rounded, size: 18),
            label: const Text('Pause'),
          ),
        ],
      ],
    );
  }

  Widget _menu(DeviceStatus status) {
    return PopupMenuButton<VoidCallback>(
      tooltip: 'More for ${device.name}',
      icon: const Icon(Icons.more_vert_rounded, color: AppColors.muted),
      onSelected: (action) => action(),
      itemBuilder: (context) => [
        if (device.host case final host?)
          PopupMenuItem(enabled: false, child: Text('Address: $host')),
        if (device.connected && !state.isSyncPaused)
          PopupMenuItem(
            value: () => state.checkDevice(device.id),
            child: const Text('Check connection'),
          ),
        PopupMenuItem(
          value: onUnpair,
          child: const Text(
            'Unpair…',
            style: TextStyle(color: AppColors.danger),
          ),
        ),
      ],
    );
  }
}

class _DeviceIcon extends StatelessWidget {
  final Color dotColor;

  const _DeviceIcon({required this.dotColor});

  @override
  Widget build(BuildContext context) {
    return SizedBox.square(
      dimension: 44,
      child: Stack(
        children: [
          const Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: AppColors.control,
                shape: BoxShape.circle,
              ),
              child: Icon(Icons.devices_rounded, size: 22),
            ),
          ),
          Positioned(
            right: 0,
            bottom: 0,
            child: Container(
              width: 14,
              height: 14,
              decoration: BoxDecoration(
                color: dotColor,
                shape: BoxShape.circle,
                border: Border.all(color: AppColors.panel, width: 2),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// "↑ Sent 2:05 PM  ↓ Received 3 min. ago", and why the last send failed.
class _LastTimes extends StatelessWidget {
  final DeviceTimes times;

  const _LastTimes({required this.times});

  @override
  Widget build(BuildContext context) {
    final sent = times.lastSentAt;
    final received = times.lastReceivedAt;
    final failed = times.lastFailedAt;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (times.isEmpty)
          Text('Nothing sent or received yet', style: _small(context))
        else if (sent != null || received != null)
          Wrap(
            spacing: 16,
            runSpacing: 4,
            children: [
              if (sent != null)
                _item(
                  context,
                  Icons.arrow_upward_rounded,
                  'Sent ${_when(context, sent)}',
                ),
              if (received != null)
                _item(
                  context,
                  Icons.arrow_downward_rounded,
                  'Received ${_when(context, received)}',
                ),
            ],
          ),
        if (failed != null) ...[
          const SizedBox(height: 4),
          Text(
            [
              'Last send failed ${_when(context, failed)}.',
              ?times.lastFailure,
            ].join(' '),
            style: _small(context, AppColors.danger),
          ),
        ],
      ],
    );
  }

  Widget _item(BuildContext context, IconData icon, String text) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Icon(icon, size: 16, color: AppColors.muted),
      const SizedBox(width: 4),
      Flexible(child: Text(text, style: _small(context))),
    ],
  );
}

/// A file on its way, inside its device's card.
class _TransferProgress extends StatelessWidget {
  final DeviceActivity entry;
  final VoidCallback onCancel;

  const _TransferProgress({required this.entry, required this.onCancel});

  @override
  Widget build(BuildContext context) {
    final percent = (entry.progress * 100).floor();
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '${entry.isSent ? 'Sending' : 'Receiving'} ${entry.title}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: _small(context, AppColors.text),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                percent > 0 ? '$percent%' : 'Starting…',
                style: _small(context),
              ),
              TextButton(
                onPressed: onCancel,
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                child: const Text('Cancel'),
              ),
            ],
          ),
          LinearProgressIndicator(
            value: percent > 0 ? entry.progress : null,
            borderRadius: BorderRadius.circular(2),
            semanticsLabel: entry.title,
          ),
        ],
      ),
    );
  }
}

/// One finished entry: what, where to or from, when, and what went wrong.
class _ActivityRow extends StatelessWidget {
  final AppState state;
  final DeviceActivity entry;

  const _ActivityRow({required this.state, required this.entry});

  @override
  Widget build(BuildContext context) {
    final (icon, color) = switch (entry.status) {
      ActivityStatus.failed => (Icons.error_outline_rounded, AppColors.danger),
      ActivityStatus.cancelled => (Icons.block_rounded, AppColors.muted),
      ActivityStatus.unconfirmed => (
        Icons.help_outline_rounded,
        AppColors.warning,
      ),
      ActivityStatus.done || ActivityStatus.inProgress => (
        entry.isSent
            ? Icons.arrow_upward_rounded
            : Icons.arrow_downward_rounded,
        AppColors.muted,
      ),
    };
    final name = entry.deviceName;
    final what = switch ((entry.isSent, entry.status)) {
      (true, ActivityStatus.failed) => 'Not sent to $name',
      (false, ActivityStatus.failed) => 'Not received from $name',
      (true, ActivityStatus.cancelled) => 'Sending to $name was cancelled',
      (false, ActivityStatus.cancelled) => 'Receiving from $name was cancelled',
      (true, _) => 'Sent to $name',
      (false, _) => 'Received from $name',
    };
    final size = entry.byteCount;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(icon, size: 18, color: color),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        entry.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodyMedium,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Text(
                      _capitalized(_when(context, entry.time)),
                      style: _small(context),
                    ),
                  ],
                ),
                Text(
                  [what, if (size != null) byteCountText(size)].join(' · '),
                  style: _small(context),
                ),
                if (entry.detail case final detail?)
                  Text(
                    detail,
                    style: _small(
                      context,
                      entry.status == ActivityStatus.cancelled
                          ? AppColors.muted
                          : color,
                    ),
                  ),
                if (_openLabel case final label?)
                  TextButton(
                    onPressed: () => _open(context),
                    style: TextButton.styleFrom(
                      padding: EdgeInsets.zero,
                      visualDensity: VisualDensity.compact,
                    ),
                    child: Text(label),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Where a received file can be opened from here, if anywhere.
  String? get _openLabel {
    if (entry.isSent ||
        entry.kind != ActivityKind.file ||
        entry.status != ActivityStatus.done) {
      return null;
    }
    if (Platform.isAndroid) return 'Open Downloads';
    return Platform.isWindows && entry.savedPath != null
        ? 'Show in folder'
        : null;
  }

  Future<void> _open(BuildContext context) async {
    final path = entry.savedPath;
    final opened = path == null
        ? await state.openDownloads()
        : revealInFolder(path);
    if (opened || !context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          path == null
              ? 'Downloads could not be opened.'
              : 'The file is no longer there.',
        ),
      ),
    );
  }
}
