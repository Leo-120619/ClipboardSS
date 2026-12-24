import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../core/app_state.dart';
import '../core/models.dart';
import '../core/pairing_coordinator.dart' show PairingComparison;
import 'app_colors.dart';

/// The number to compare for a pairing under way in either role; null when there
/// is none.
Widget? pendingComparison(AppState state) {
  if (state.hostComparison case final comparison?) {
    return PairingComparisonPanel(
      localName: state.identity.name,
      comparison: comparison,
      onConfirm: state.confirmHostedPairing,
      onCancel: state.cancelHostedPairing,
    );
  }
  if (state.joinComparison case final comparison?) {
    return PairingComparisonPanel(
      localName: state.identity.name,
      comparison: comparison,
      onConfirm: state.confirmJoin,
      onCancel: state.cancelJoin,
    );
  }
  return null;
}

/// Pairs one device: enter the code it shows, or show a code to enter there.
/// Closes with the new device's name once both sides confirmed.
class AddDeviceScreen extends StatefulWidget {
  const AddDeviceScreen({super.key});

  @override
  State<AddDeviceScreen> createState() => _AddDeviceScreenState();
}

class _AddDeviceScreenState extends State<AddDeviceScreen> {
  final _code = TextEditingController();
  late final AppState _state = context.read<AppState>();
  late final Timer _countdown;
  PairedDevice? _pairedBefore;
  String? _selectedPeerId;
  bool _showingCode = false;
  bool _closing = false;

  @override
  void initState() {
    super.initState();
    _pairedBefore = _state.lastPaired;
    _showingCode = _state.hostCode != null;
    _countdown = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _state.hostCode != null) setState(() {});
    });
    _code.addListener(() => setState(() {}));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_state.scanForDevices());
    });
  }

  @override
  void dispose() {
    _countdown.cancel();
    _code.dispose();
    // A code nobody can see any more must not keep working, and nobody waits any
    // more for a device that has not answered yet. A pairing that is already being
    // compared goes on, on the Devices page.
    if (_state.hostCode != null && _state.hostComparison == null) {
      scheduleMicrotask(_state.stopHosting);
    }
    if (_state.joinInProgress && _state.joinComparison == null) {
      scheduleMicrotask(_state.cancelJoin);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    _closeWhenPaired(state);
    final comparison = pendingComparison(state);
    return Scaffold(
      appBar: AppBar(title: const Text('Add a device')),
      body: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                if (comparison != null)
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: comparison,
                    ),
                  )
                else ...[
                  SegmentedButton<bool>(
                    showSelectedIcon: false,
                    segments: const [
                      ButtonSegment(value: false, label: Text('Enter a code')),
                      ButtonSegment(value: true, label: Text('Show a code')),
                    ],
                    selected: {_showingCode},
                    onSelectionChanged: (selection) =>
                        _setShowingCode(selection.single),
                  ),
                  const SizedBox(height: 24),
                  if (_showingCode)
                    ..._showCode(state)
                  else
                    ..._enterCode(state),
                ],
                if (state.lastError case final error?) ...[
                  const SizedBox(height: 16),
                  Text(error, style: _body.copyWith(color: AppColors.danger)),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  TextStyle get _body => Theme.of(
    context,
  ).textTheme.bodyMedium!.copyWith(color: AppColors.muted, height: 1.5);

  void _closeWhenPaired(AppState state) {
    final device = state.lastPaired;
    if (_closing || device == null || identical(device, _pairedBefore)) return;
    _closing = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (ModalRoute.of(context)?.isCurrent ?? false) {
        Navigator.of(context).pop(device.name);
      }
    });
  }

  void _setShowingCode(bool showing) {
    setState(() => _showingCode = showing);
    _state.dismissError();
    _state.cancelJoin();
    showing ? _state.startHosting() : _state.stopHosting();
  }

  List<Widget> _enterCode(AppState state) {
    final candidates = state.pairingCandidates;
    // The only one found is the one to pair with.
    final selected = candidates.length == 1
        ? candidates.single
        : candidates.where((peer) => peer.id == _selectedPeerId).firstOrNull;
    final canPair =
        selected != null && _code.text.length == 6 && !state.joinInProgress;
    void pair() {
      if (canPair) unawaited(state.joinWithCode(_code.text, selected));
    }

    return [
      Text(
        'On the other device, open ClipboardSS, go to Devices, choose to add a '
        'device and show a code. Both must be on the same Wi-Fi.',
        style: _body,
      ),
      const SizedBox(height: 20),
      Row(
        children: [
          Expanded(
            child: Text(
              'Devices nearby',
              style: Theme.of(
                context,
              ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
            ),
          ),
          if (state.scanInProgress)
            const Padding(
              padding: EdgeInsets.all(12),
              child: SizedBox.square(
                dimension: 16,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  semanticsLabel: 'Looking for devices',
                ),
              ),
            )
          else
            TextButton(
              onPressed: state.scanForDevices,
              child: const Text('Scan again'),
            ),
        ],
      ),
      Card(
        clipBehavior: Clip.antiAlias,
        child: candidates.isEmpty
            ? Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  state.scanInProgress
                      ? 'Looking for devices…'
                      : 'No unpaired device found. Check that ClipboardSS is open on it, then scan again.',
                  style: _body,
                ),
              )
            : RadioGroup<String>(
                groupValue: selected?.id,
                onChanged: (id) => setState(() => _selectedPeerId = id),
                child: Column(
                  children: [
                    for (final peer in candidates)
                      RadioListTile<String>(
                        value: peer.id,
                        title: Text(
                          peer.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(peer.host),
                      ),
                  ],
                ),
              ),
      ),
      const SizedBox(height: 20),
      TextField(
        controller: _code,
        keyboardType: TextInputType.number,
        textAlign: TextAlign.center,
        inputFormatters: [
          FilteringTextInputFormatter.digitsOnly,
          LengthLimitingTextInputFormatter(6),
        ],
        style: Theme.of(
          context,
        ).textTheme.headlineSmall?.copyWith(letterSpacing: 6),
        decoration: const InputDecoration(
          labelText: 'Code shown on that device',
          border: OutlineInputBorder(),
        ),
        onSubmitted: (_) => pair(),
      ),
      const SizedBox(height: 16),
      FilledButton(
        onPressed: canPair ? pair : null,
        child: Text(state.joinInProgress ? 'Connecting…' : 'Pair'),
      ),
    ];
  }

  List<Widget> _showCode(AppState state) {
    final code = state.hostCode;
    if (code == null) {
      return [
        Text('The code is no longer valid.', style: _body),
        const SizedBox(height: 16),
        FilledButton(
          onPressed: state.startHosting,
          child: const Text('Show a new code'),
        ),
      ];
    }
    final left = state.hostCodeExpiry?.difference(DateTime.now());
    return [
      Text(
        'On the other device, choose to add a device, pick '
        '“${state.identity.name}” and enter this code. Both must be on the same Wi-Fi.',
        style: _body,
      ),
      const SizedBox(height: 20),
      Card(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            children: [
              Semantics(
                label: 'Pairing code ${code.split('').join(' ')}',
                excludeSemantics: true,
                child: Text(
                  code,
                  style: Theme.of(context).textTheme.displaySmall?.copyWith(
                    fontWeight: FontWeight.w700,
                    letterSpacing: 8,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
              if (left != null && !left.isNegative) ...[
                const SizedBox(height: 8),
                Text(
                  'Expires in ${left.inMinutes}:${(left.inSeconds % 60).toString().padLeft(2, '0')}',
                  style: _body.copyWith(
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    ];
  }
}

/// Both device names and the 6-digit number, with Confirm / Cancel.
class PairingComparisonPanel extends StatelessWidget {
  final String localName;
  final PairingComparison comparison;
  final VoidCallback onConfirm;
  final VoidCallback onCancel;

  const PairingComparisonPanel({
    super.key,
    required this.localName,
    required this.comparison,
    required this.onConfirm,
    required this.onCancel,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '$localName ↔ ${comparison.deviceName}',
          style: theme.textTheme.titleSmall?.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          'Check that ${comparison.deviceName} shows the same number:',
          style: theme.textTheme.bodySmall,
        ),
        const SizedBox(height: 8),
        Semantics(
          label:
              'Confirmation number ${comparison.confirmCode.split('').join(' ')}',
          excludeSemantics: true,
          child: Text(
            comparison.confirmCode,
            textAlign: TextAlign.center,
            style: theme.textTheme.displayMedium?.copyWith(
              fontWeight: FontWeight.bold,
              letterSpacing: 8,
              fontFeatures: const [FontFeature.tabularFigures()],
              color: theme.colorScheme.onSurface,
            ),
          ),
        ),
        const SizedBox(height: 12),
        if (comparison.localConfirmed)
          Row(
            children: [
              const SizedBox.square(
                dimension: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Waiting for ${comparison.deviceName} to confirm…',
                  style: theme.textTheme.bodySmall,
                ),
              ),
            ],
          ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: OutlinedButton(
                onPressed: onCancel,
                child: const Text('Cancel'),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: FilledButton(
                onPressed: comparison.localConfirmed ? null : onConfirm,
                child: const Text('Numbers match'),
              ),
            ),
          ],
        ),
      ],
    );
  }
}
