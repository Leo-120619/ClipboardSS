import 'dart:convert';
import 'dart:async';

import 'package:clipboard_companion/core/clip_sender.dart';
import 'package:clipboard_companion/core/crypto_utils.dart';
import 'package:clipboard_companion/core/device_link.dart';
import 'package:clipboard_companion/core/models.dart';
import 'package:clipboard_companion/core/paired_device_store.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'fake_pair_key_storage.dart';

void main() {
  test('broadcast reports skipped peers and HTTP failures', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final pairedStore = PairedDeviceStore(
      prefs,
      keyStorage: FakePairKeyStorage(),
    );
    final pairedId = '550e8400-e29b-41d4-a716-446655440000';
    await pairedStore.addDevice(
      PairedDevice(id: pairedId, name: 'Mac'),
      SecretKey(List<int>.filled(32, 1)),
    );

    final sender = ClipSender(
      identity: DeviceIdentity(
        id: '4d967c79-47dc-4e1f-a3bd-d3160b082da7',
        name: 'Android',
      ),
      pairedStore: pairedStore,
      client: MockClient((request) async {
        return http.Response('Nope', 500);
      }),
    );

    final result = await sender.broadcast(_clip(), [
      Peer(id: pairedId, name: 'Mac', host: '10.0.0.2', port: 8080),
      Peer(
        id: 'a4f030ff-f094-4a28-a3d7-a0d4f0186545',
        name: 'Other',
        host: '10.0.0.3',
        port: 8080,
      ),
    ]);

    expect(result.outcomes, {pairedId: ClipDeliveryOutcome.rejected});
    expect(result.message, 'Not sent to Mac. It could not be saved there.');
  });

  test('broadcast wraps IPv6 literal hosts in URLs', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final pairedStore = PairedDeviceStore(
      prefs,
      keyStorage: FakePairKeyStorage(),
    );
    final peerId = '550e8400-e29b-41d4-a716-446655440000';
    await pairedStore.addDevice(
      PairedDevice(id: peerId, name: 'Mac'),
      SecretKey(List<int>.filled(32, 1)),
    );

    Uri? observedUrl;
    final sender = ClipSender(
      identity: DeviceIdentity(
        id: '4d967c79-47dc-4e1f-a3bd-d3160b082da7',
        name: 'Android',
      ),
      pairedStore: pairedStore,
      client: MockClient((request) async {
        observedUrl = request.url;
        return http.Response('OK', 200);
      }),
    );

    final result = await sender.broadcast(_clip(), [
      Peer(id: peerId, name: 'Mac', host: 'fe80::1', port: 8080),
    ]);

    expect(result.message, 'Sent to Mac.');
    expect(observedUrl, Uri.parse('http://[fe80::1]:8080/v1/clip'));
  });

  test('a device that answers but cannot take a clip was reached', () async {
    SharedPreferences.setMockInitialValues({});
    final pairedStore = PairedDeviceStore(
      await SharedPreferences.getInstance(),
      keyStorage: FakePairKeyStorage(),
    );
    const peerId = '550e8400-e29b-41d4-a716-446655440000';
    await pairedStore.addDevice(
      PairedDevice(id: peerId, name: 'Mac'),
      SecretKey(List<int>.filled(32, 1)),
    );
    // Too large, or not a readable image.
    for (final status in [413, 400]) {
      final sender = ClipSender(
        identity: DeviceIdentity(
          id: '4d967c79-47dc-4e1f-a3bd-d3160b082da7',
          name: 'Android',
        ),
        pairedStore: pairedStore,
        client: MockClient((_) async => http.Response('Bad Request', status)),
      );
      final result = await sender.broadcast(_clip(), [
        Peer(id: peerId, name: 'Mac', host: '10.0.0.2', port: 51888),
      ]);
      expect(result.outcomes, {
        peerId: ClipDeliveryOutcome.rejected,
      }, reason: '$status');
      expect(result.message, 'Not sent to Mac. It could not be saved there.');
    }
  });

  test('broadcast bounds stalled HTTP requests', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final pairedStore = PairedDeviceStore(
      prefs,
      keyStorage: FakePairKeyStorage(),
    );
    const peerId = '550e8400-e29b-41d4-a716-446655440000';
    await pairedStore.addDevice(
      PairedDevice(id: peerId, name: 'Mac'),
      SecretKey(List<int>.filled(32, 1)),
    );
    final sender = ClipSender(
      identity: DeviceIdentity(
        id: '4d967c79-47dc-4e1f-a3bd-d3160b082da7',
        name: 'Android',
      ),
      pairedStore: pairedStore,
      client: MockClient((request) => Completer<http.Response>().future),
      requestTimeout: const Duration(milliseconds: 10),
    );

    final result = await sender.broadcast(_clip(), [
      Peer(id: peerId, name: 'Mac', host: '10.0.0.2', port: 51888),
    ]);

    expect(result.outcomes, {peerId: ClipDeliveryOutcome.unreachable});
  });

  test(
    'broadcast seals for the recipient and skips peers needing an update',
    () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final pairedStore = PairedDeviceStore(
        prefs,
        keyStorage: FakePairKeyStorage(),
      );
      const currentId = '550e8400-e29b-41d4-a716-446655440000';
      const outdatedId = 'a4f030ff-f094-4a28-a3d7-a0d4f0186545';
      final key = SecretKey(List<int>.filled(32, 1));
      await pairedStore.addDevice(
        PairedDevice(id: currentId, name: 'Mac'),
        key,
      );
      await pairedStore.addDevice(
        PairedDevice(id: outdatedId, name: 'Old'),
        key,
      );

      final bodies = <String>[];
      final sender = ClipSender(
        identity: DeviceIdentity(
          id: '4d967c79-47dc-4e1f-a3bd-d3160b082da7',
          name: 'Android',
        ),
        pairedStore: pairedStore,
        client: MockClient((request) async {
          bodies.add(request.body);
          return http.Response('OK', 200);
        }),
      );

      final result = await sender.broadcast(_clip(), [
        Peer(id: currentId, name: 'Mac', host: '10.0.0.2', port: 51888),
        Peer(
          id: outdatedId,
          name: 'Old',
          host: '10.0.0.3',
          port: 51888,
          protocolVersion: 1,
        ),
      ]);

      expect(result.outcomes, {
        currentId: ClipDeliveryOutcome.delivered,
        outdatedId: ClipDeliveryOutcome.needsUpdate,
      });
      expect(
        result.message,
        'Sent to Mac. Not sent to Old. ClipboardSS needs an update there.',
      );
      expect(bodies, hasLength(1));
      final envelope = ClipEnvelope.fromJson(jsonDecode(bodies.single));
      expect(envelope.v, 2);
      final opened = await CryptoEnvelopeUtils.open(
        envelope,
        purpose: EnvelopePurpose.clip,
        recipientDeviceId: currentId,
        pairKey: key,
      );
      expect(opened.id, _clip().id);
    },
  );

  test('broadcast counts a 426 answer as needing an update', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final pairedStore = PairedDeviceStore(
      prefs,
      keyStorage: FakePairKeyStorage(),
    );
    const peerId = '550e8400-e29b-41d4-a716-446655440000';
    await pairedStore.addDevice(
      PairedDevice(id: peerId, name: 'Mac'),
      SecretKey(List<int>.filled(32, 1)),
    );
    final sender = ClipSender(
      identity: DeviceIdentity(
        id: '4d967c79-47dc-4e1f-a3bd-d3160b082da7',
        name: 'Android',
      ),
      pairedStore: pairedStore,
      client: MockClient(
        (request) async =>
            http.Response('{"status":"upgradeRequired","minVersion":2}', 426),
      ),
    );

    final result = await sender.broadcast(_clip(), [
      Peer(id: peerId, name: 'Mac', host: '10.0.0.2', port: 51888),
    ]);

    expect(result.outcomes, {peerId: ClipDeliveryOutcome.needsUpdate});
  });

  test(
    'broadcast reports a stale answer as clock out of sync with that device',
    () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final pairedStore = PairedDeviceStore(
        prefs,
        keyStorage: FakePairKeyStorage(),
      );
      const peerId = '550e8400-e29b-41d4-a716-446655440000';
      await pairedStore.addDevice(
        PairedDevice(id: peerId, name: 'Mac'),
        SecretKey(List<int>.filled(32, 1)),
      );
      final sender = ClipSender(
        identity: DeviceIdentity(
          id: '4d967c79-47dc-4e1f-a3bd-d3160b082da7',
          name: 'Android',
        ),
        pairedStore: pairedStore,
        client: MockClient(
          (request) async => http.Response('{"status":"stale"}', 400),
        ),
      );

      final result = await sender.broadcast(_clip(), [
        Peer(id: peerId, name: 'Mac', host: '10.0.0.2', port: 51888),
      ]);

      expect(result.message, 'Not sent to Mac. The clocks are out of sync.');
    },
  );

  test('one device that never answers does not hold up the others', () async {
    SharedPreferences.setMockInitialValues({});
    final pairedStore = PairedDeviceStore(
      await SharedPreferences.getInstance(),
      keyStorage: FakePairKeyStorage(),
    );
    final peers = [
      for (final (i, name) in ['Silent', 'Mac', 'PC'].indexed)
        Peer(id: 'device-$i', name: name, host: '10.0.0.$i', port: 51888),
    ];
    for (final peer in peers) {
      await pairedStore.addDevice(
        PairedDevice(id: peer.id, name: peer.name),
        SecretKey(List<int>.filled(32, 1)),
      );
    }
    final silent = Completer<http.Response>();
    final reached = <String>[];
    final sender = ClipSender(
      identity: DeviceIdentity(id: 'me', name: 'Android'),
      pairedStore: pairedStore,
      client: MockClient((request) async {
        if (request.url.host == '10.0.0.0') return silent.future;
        reached.add(request.url.host);
        // The others got it: only now does the first one refuse.
        if (reached.length == 2) silent.complete(http.Response('', 401));
        return http.Response('OK', 200);
      }),
      requestTimeout: const Duration(seconds: 5),
    );

    final result = await sender.broadcast(_clip(), peers);

    expect(
      result.message,
      'Sent to Mac and PC. Not sent to Silent. '
      'Sync is paused there, or it is no longer paired with this device.',
    );
  });

  test('a pairing that cannot be read does not hold up the others', () async {
    SharedPreferences.setMockInitialValues({});
    final keys = FakePairKeyStorage();
    final pairedStore = PairedDeviceStore(
      await SharedPreferences.getInstance(),
      keyStorage: keys,
    );
    final peers = [
      Peer(id: 'broken', name: 'Old PC', host: '10.0.0.1', port: 51888),
      Peer(id: 'mac', name: 'Mac', host: '10.0.0.2', port: 51888),
    ];
    for (final peer in peers) {
      await pairedStore.addDevice(
        PairedDevice(id: peer.id, name: peer.name),
        SecretKey(List<int>.filled(32, 1)),
      );
    }
    keys.unreadable = 'broken';
    final sender = ClipSender(
      identity: DeviceIdentity(id: 'me', name: 'Android'),
      pairedStore: pairedStore,
      client: MockClient((_) async => http.Response('OK', 200)),
    );

    final result = await sender.broadcast(_clip(), peers);
    expect(result.message, 'Sent to Mac.');
  });

  test('a clip that no device would take in is not sent', () async {
    SharedPreferences.setMockInitialValues({});
    final pairedStore = PairedDeviceStore(
      await SharedPreferences.getInstance(),
      keyStorage: FakePairKeyStorage(),
    );
    final peer = Peer(id: 'mac', name: 'Mac', host: '10.0.0.1', port: 51888);
    await pairedStore.addDevice(
      PairedDevice(id: peer.id, name: peer.name),
      SecretKey(List<int>.filled(32, 1)),
    );
    var requests = 0;
    final sender = ClipSender(
      identity: DeviceIdentity(id: 'me', name: 'Android'),
      pairedStore: pairedStore,
      client: MockClient((_) async {
        requests++;
        return http.Response('Payload Too Large', 413);
      }),
    );
    final clip = ClipPayload(
      id: 'clip-1',
      type: ClipType.text,
      createdAt: DateTime(2026, 7, 8),
      text: 'a' * (maxRequestBodySize * 3 ~/ 4),
      contentHash: 'hash',
      sourceDeviceName: 'Android',
    );

    expect(
      (await sender.broadcast(clip, [peer])).message,
      'Not sent to Mac. The clip is too large. Send it as a file instead.',
    );
    expect(requests, 0);
  });

  test('says so when there is nothing to send to', () async {
    expect(const ClipSendSummary().message, contains('no device to send to'));
    expect(const ClipSendSummary.paused().message, contains('Sync is paused'));
  });
}

ClipPayload _clip() {
  return ClipPayload(
    id: 'clip-1',
    type: ClipType.text,
    createdAt: DateTime(2026, 7, 8),
    text: 'hello',
    contentHash: base64Encode(utf8.encode('hash')),
    sourceDeviceName: 'Android',
  );
}
