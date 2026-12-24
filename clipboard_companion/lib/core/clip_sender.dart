import 'dart:convert';
import 'dart:developer' as developer;
import 'package:cryptography/cryptography.dart';
import 'package:http/http.dart' as http;
import 'device_request.dart';
import 'models.dart';
import 'paired_device_store.dart';
import 'crypto_utils.dart';
import 'device_link.dart';

class ClipSendSummary {
  /// Nothing was sent because the user has paused sync.
  final bool syncPaused;

  /// How the send to each paired device ended, by canonical device id.
  final Map<String, ClipDeliveryOutcome> outcomes;

  /// The names of those devices, by canonical device id.
  final Map<String, String> names;

  const ClipSendSummary({
    this.outcomes = const {},
    this.names = const {},
    this.syncPaused = false,
  });

  const ClipSendSummary.paused() : this(syncPaused: true);

  int count(ClipDeliveryOutcome outcome) =>
      outcomes.values.where((o) => o == outcome).length;

  /// What to tell the user after they sent something.
  String get message {
    if (syncPaused) return 'Sync is paused. Resume it to send.';
    if (outcomes.isEmpty) {
      return 'There is no device to send to. Add or resume one in Devices.';
    }
    return [
      for (final outcome in ClipDeliveryOutcome.values)
        if (count(outcome) > 0)
          switch (outcome.failureMessage) {
            null => 'Sent to ${_namesWith(outcome)}.',
            final reason => 'Not sent to ${_namesWith(outcome)}. $reason',
          },
    ].join(' ');
  }

  /// "A", "A and B", "A, B and C".
  String _namesWith(ClipDeliveryOutcome outcome) {
    final list = [
      for (final entry in outcomes.entries)
        if (entry.value == outcome) names[entry.key] ?? 'another device',
    ];
    if (list.length == 1) return list.single;
    return '${list.sublist(0, list.length - 1).join(', ')} and ${list.last}';
  }
}

class ClipSender {
  final DeviceIdentity identity;
  final PairedDeviceStore pairedStore;
  final http.Client _client;
  final Duration requestTimeout;

  ClipSender({
    required this.identity,
    required this.pairedStore,
    http.Client? client,
    this.requestTimeout = const Duration(seconds: 10),
  }) : _client = client ?? http.Client();

  /// Sends [clip] to every paired peer at once, so that one that does not answer
  /// does not hold up the others. [onDelivery] gets each result, with the canonical
  /// device id, as soon as it is known: a device that is asleep takes until the
  /// timeout.
  Future<ClipSendSummary> broadcast(
    ClipPayload clip,
    List<Peer> peers, {
    void Function(String deviceId, ClipDeliveryOutcome outcome)? onDelivery,
  }) async {
    final targets = <Peer>[];
    final keys = <SecretKey>[];
    for (final peer in peers) {
      if (canonicalDeviceId(peer.id) == identity.id) continue;
      // One key that cannot be read must not keep the clip from the others.
      final key = await pairedStore
          .getKey(peer.id)
          .catchError((Object _) => null);
      if (key == null) continue;
      targets.add(peer);
      keys.add(key);
    }
    final outcomes = await Future.wait([
      for (var i = 0; i < targets.length; i++)
        _send(clip, targets[i], keys[i]).then((outcome) {
          onDelivery?.call(canonicalDeviceId(targets[i].id), outcome);
          return outcome;
        }),
    ]);
    return ClipSendSummary(
      outcomes: {
        for (var i = 0; i < targets.length; i++)
          canonicalDeviceId(targets[i].id): outcomes[i],
      },
      names: {
        for (final peer in targets) canonicalDeviceId(peer.id): peer.name,
      },
    );
  }

  Future<ClipDeliveryOutcome> _send(
    ClipPayload clip,
    Peer peer,
    SecretKey key,
  ) async {
    if (peer.needsUpdate) return ClipDeliveryOutcome.needsUpdate;
    try {
      final envelope = await CryptoEnvelopeUtils.seal(
        clip,
        purpose: EnvelopePurpose.clip,
        sourceDeviceId: identity.id,
        recipientDeviceId: peer.id,
        pairKey: key,
      );
      final body = utf8.encode(jsonEncode(envelope.toJson()));
      if (body.length > maxRequestBodySize) return ClipDeliveryOutcome.tooLarge;
      final response = await requestDevice(
        _client,
        'POST',
        Uri(scheme: 'http', host: peer.host, port: peer.port, path: '/v1/clip'),
        headers: {'Content-Type': 'application/json'},
        body: body,
        timeout: requestTimeout,
      );
      if (response.statusCode != 200) {
        developer.log(
          'Failed to send to ${peer.name}: ${response.statusCode}',
          name: 'ClipSender',
        );
      }
      return switch (response.statusCode) {
        200 => ClipDeliveryOutcome.delivered,
        426 => ClipDeliveryOutcome.needsUpdate,
        401 => ClipDeliveryOutcome.refused,
        _ when isStaleResponse(response.statusCode, response.body) =>
          ClipDeliveryOutcome.clockOutOfSync,
        _ => ClipDeliveryOutcome.rejected,
      };
    } catch (e) {
      developer.log('Error sending to ${peer.name}: $e', name: 'ClipSender');
      return ClipDeliveryOutcome.unreachable;
    }
  }
}
