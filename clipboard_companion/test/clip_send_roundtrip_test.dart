import 'dart:convert';

import 'package:clipboard_companion/core/clip_sender.dart';
import 'package:clipboard_companion/core/clip_server.dart';
import 'package:clipboard_companion/core/content_hasher.dart';
import 'package:clipboard_companion/core/device_link.dart';
import 'package:clipboard_companion/core/models.dart';
import 'package:clipboard_companion/core/pairing_coordinator.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shelf/shelf.dart';

import 'file_transfer_test_support.dart';

/// The clip card's send button calls `AppState.sendClip`, which hands the clip to
/// [ClipSender]. These tests push every kind of clip through the sender into a
/// real receiving handler.
void main() {
  const phoneId = 'aaaaaaaa-0000-0000-0000-000000000000';
  const macId = 'cccccccc-0000-0000-0000-000000000000';
  final key = SecretKey(List<int>.filled(32, 9));
  // Smallest valid PNG header: signature + IHDR chunk type.
  final png = [
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
    0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, //
    0, 0, 0, 1, 0, 0, 0, 1, 8, 6, 0, 0, 0,
  ];

  Future<(ClipSender, List<ClipPayload>)> wire({bool paused = false}) async {
    final received = <ClipPayload>[];
    final receiverStore = await makePairedStore(phoneId, key);
    if (paused) await receiverStore.setConnected(phoneId, false);
    final mac = DeviceIdentity(id: macId, name: 'Mac');
    final handler = ClipServer(
      identity: mac,
      pairingCoordinator: PairingCoordinator(
        identity: mac,
        pairedStore: receiverStore,
      ),
      pairedStore: receiverStore,
      onClipReceived: received.add,
    ).buildHandler();

    final senderStore = await makePairedStore(macId, key);
    final sender = ClipSender(
      identity: DeviceIdentity(id: phoneId, name: 'Phone'),
      pairedStore: senderStore,
      client: MockClient((request) async {
        final response = await handler(
          Request('POST', request.url, body: request.bodyBytes),
        );
        return http.Response(
          await response.readAsString(),
          response.statusCode,
        );
      }),
    );
    return (sender, received);
  }

  final mac = Peer(id: macId, name: 'Mac', host: '10.0.0.2', port: 51888);

  test('a text clip sent from the clip card arrives intact', () async {
    final (sender, received) = await wire();
    final summary = await sender.broadcast(
      ClipPayload(
        id: 'text-1',
        type: ClipType.text,
        createdAt: DateTime.now(),
        text: 'hello — ünïcode\nline two',
        contentHash: ContentHasher.textHash('hello — ünïcode\nline two'),
        sourceDeviceName: 'Phone',
      ),
      [mac],
    );

    expect(summary.outcomes, {macId: ClipDeliveryOutcome.delivered});
    expect(received.single.text, 'hello — ünïcode\nline two');
  });

  test('an image clip sent from the clip card arrives intact', () async {
    final (sender, received) = await wire();
    final summary = await sender.broadcast(
      ClipPayload(
        id: 'image-1',
        type: ClipType.image,
        createdAt: DateTime.now(),
        imageBase64: base64Encode(png),
        imageExtension: 'png',
        contentHash: ContentHasher.imageHash(png),
        sourceDeviceName: 'Phone',
      ),
      [mac],
    );

    expect(summary.outcomes, {macId: ClipDeliveryOutcome.delivered});
    expect(received.single.type, ClipType.image);
    expect(base64Decode(received.single.imageBase64!), png);
  });

  test(
    'a clip that first came from the Mac can be sent back to it',
    () async {
      final (sender, received) = await wire();
      final clip = ClipPayload(
        id: 'from-mac',
        type: ClipType.text,
        createdAt: DateTime.now().subtract(const Duration(days: 2)),
        text: 'older clip',
        contentHash: ContentHasher.textHash('older clip'),
        sourceDeviceName: 'Mac',
      );

      await sender.broadcast(clip, [mac]);
      final again = await sender.broadcast(clip, [mac]);

      expect(again.outcomes, {macId: ClipDeliveryOutcome.delivered});
      expect(received.length, 2);
    },
  );

  test('a paused receiver is reported as refused, not unreachable', () async {
    final (sender, received) = await wire(paused: true);
    final summary = await sender.broadcast(
      ClipPayload(
        id: 'text-2',
        type: ClipType.text,
        createdAt: DateTime.now(),
        text: 'x',
        contentHash: ContentHasher.textHash('x'),
        sourceDeviceName: 'Phone',
      ),
      [mac],
    );

    expect(summary.outcomes, {macId: ClipDeliveryOutcome.refused});
    expect(received, isEmpty);
  });
}
