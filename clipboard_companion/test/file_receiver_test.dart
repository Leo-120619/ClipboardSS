import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:clipboard_companion/core/content_hasher.dart';
import 'package:clipboard_companion/core/crypto_utils.dart';
import 'package:clipboard_companion/core/file_receiver.dart';
import 'package:clipboard_companion/core/file_transfer_models.dart';
import 'package:clipboard_companion/core/file_transfer_crypto.dart';
import 'package:clipboard_companion/core/models.dart';
import 'package:clipboard_companion/core/paired_device_store.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:uuid/uuid.dart';
import 'file_transfer_test_support.dart';

void main() {
  const peerId = '6f9619ff-8b86-d011-b42d-00c04fc964ff';
  final key = SecretKey(List<int>.filled(32, 7));

  Future<(FileReceiver, Directory, MutableClock)> makeReceiver() async {
    final store = await makePairedStore(peerId, key);
    final destDir = makeTempDir('dest');
    final clock = MutableClock(DateTime(2026, 1, 1, 12));
    final receiver = FileReceiver(
      pairedStore: store,
      localDeviceId: receiverId,
      transfersDirectory: makeTempDir('transfers'),
      destinationProvider: () => destDir,
      now: clock.now,
    );
    return (receiver, destDir, clock);
  }

  final data = List<int>.generate(10, (i) => i);

  test('happy path reassembles the file and removes the temp file', () async {
    final (receiver, destDir, _) = await makeReceiver();
    final t = await prepareTransfer(
      data: data,
      chunkSize: 4,
      peerId: peerId,
      key: key,
    );

    expect((await receiver.handleOffer(t.offer)).statusCode, 200);
    for (var i = 0; i < t.chunks.length; i++) {
      expect(
        (await receiver.handleChunk(t.transferId, i, t.chunks[i])).statusCode,
        200,
      );
    }
    final finish = await sealControl(
      FileFinishPayload(t.transferId).toJson(),
      peerId,
      key,
      purpose: EnvelopePurpose.fileFinish,
    );
    expect((await receiver.handleFinish(finish)).statusCode, 200);

    expect(await File('${destDir.path}/file.bin').readAsBytes(), data);
  });

  test('stopping from this side ends a transfer that is under way', () async {
    final (receiver, _, _) = await makeReceiver();
    final events = <String>[];
    receiver.events.listen((e) => events.add('${e.type} ${e.transferId}'));
    final t = await prepareTransfer(
      data: data,
      chunkSize: 4,
      peerId: peerId,
      key: key,
    );
    await receiver.handleOffer(t.offer);

    await receiver.stopReceiving(fromDeviceId: 'someone-else');
    expect(
      (await receiver.handleChunk(t.transferId, 0, t.chunks[0])).statusCode,
      200,
    );

    await receiver.stopReceiving(fromDeviceId: peerId.toUpperCase());
    final refused = await receiver.handleChunk(t.transferId, 1, t.chunks[1]);
    expect(refused.statusCode, 410);
    await pumpEventQueue();
    expect(events.last, 'cancelled ${t.transferId}');
  });

  test('a file offered while sync is paused is refused', () async {
    final (receiver, _, _) = await makeReceiver();
    final t = await prepareTransfer(
      data: data,
      chunkSize: 4,
      peerId: peerId,
      key: key,
    );
    receiver.pairedStore.syncPaused = true;
    final refused = await receiver.handleOffer(t.offer);
    expect((refused.statusCode, statusOf(refused)), (401, 'paused'));
  });

  test('a disguised file name is cleaned on screen and on disk', () async {
    final (receiver, destDir, _) = await makeReceiver();
    final started = receiver.events.firstWhere((e) => e.type == 'started');
    // A folder already has the cleaned name: the file must not land in it or fail.
    Directory('${destDir.path}/invoicefdp.exe').createSync();
    final t = await prepareTransfer(
      data: data,
      chunkSize: 4,
      peerId: peerId,
      key: key,
      fileName: '../x/invoice\u202Efdp.exe',
    );
    await receiver.handleOffer(t.offer);
    for (var i = 0; i < t.chunks.length; i++) {
      await receiver.handleChunk(t.transferId, i, t.chunks[i]);
    }
    final finish = await sealControl(
      FileFinishPayload(t.transferId).toJson(),
      peerId,
      key,
      purpose: EnvelopePurpose.fileFinish,
    );
    expect((await receiver.handleFinish(finish)).statusCode, 200);

    expect((await started).fileName, 'invoicefdp.exe');
    expect(
      await File('${destDir.path}/invoicefdp (1).exe').readAsBytes(),
      data,
    );
  });

  test('partial files from an earlier run are removed at launch', () async {
    final transfers = makeTempDir('transfers');
    final leftover = File('${transfers.path}/old.part')..writeAsStringSync('x');
    final other = File('${transfers.path}/keep.txt')..writeAsStringSync('x');
    FileReceiver(
      pairedStore: await makePairedStore(peerId, key),
      localDeviceId: receiverId,
      transfersDirectory: transfers,
      destinationProvider: () => transfers,
    );
    expect(leftover.existsSync(), isFalse);
    expect(other.existsSync(), isTrue);
  });

  test('out-of-order chunks still complete', () async {
    final (receiver, destDir, _) = await makeReceiver();
    final t = await prepareTransfer(
      data: data,
      chunkSize: 4,
      peerId: peerId,
      key: key,
    );
    await receiver.handleOffer(t.offer);
    for (final i in [2, 0, 1]) {
      expect(
        (await receiver.handleChunk(t.transferId, i, t.chunks[i])).statusCode,
        200,
      );
    }
    final finish = await sealControl(
      FileFinishPayload(t.transferId).toJson(),
      peerId,
      key,
      purpose: EnvelopePurpose.fileFinish,
    );
    expect((await receiver.handleFinish(finish)).statusCode, 200);
    expect(await File('${destDir.path}/file.bin').readAsBytes(), data);
  });

  test('duplicate chunk is idempotent', () async {
    final (receiver, _, _) = await makeReceiver();
    final t = await prepareTransfer(
      data: data,
      chunkSize: 4,
      peerId: peerId,
      key: key,
    );
    await receiver.handleOffer(t.offer);
    await receiver.handleChunk(t.transferId, 0, t.chunks[0]);
    final second = await receiver.handleChunk(t.transferId, 0, t.chunks[0]);
    expect(second.statusCode, 200);
    expect(second.body['received'], 1);
  });

  test('a malformed duplicate chunk is authenticated and rejected', () async {
    final (receiver, _, _) = await makeReceiver();
    final t = await prepareTransfer(
      data: [1, 2, 3, 4],
      chunkSize: 4,
      peerId: peerId,
      key: key,
    );
    await receiver.handleOffer(t.offer);
    await receiver.handleChunk(t.transferId, 0, t.chunks[0]);
    expect(
      (await receiver.handleChunk(
        t.transferId,
        0,
        List<int>.filled(16, 0),
      )).statusCode,
      400,
    );
  });

  test('offer validation rejects unsafe ids and invalid math', () async {
    final (receiver, _, _) = await makeReceiver();
    Future<dynamic> offer(String id, int size, int chunkSize, int chunkCount) =>
        sealControl(
          FileOfferPayload(
            transferId: id,
            fileName: 'file.bin',
            fileSize: size,
            mimeType: 'application/octet-stream',
            fileHash: 'h',
            chunkSize: chunkSize,
            chunkCount: chunkCount,
            createdAt: DateTime.now(),
            sourceDeviceName: 'Peer',
          ).toJson(),
          peerId,
          key,
          purpose: EnvelopePurpose.fileOffer,
        );
    final invalidId = await receiver.handleOffer(
      await offer('../../evil', 1, 1, 1),
    );
    expect(invalidId.statusCode, 400);
    expect(statusOf(invalidId), 'invalidId');
    final invalidOffer = await receiver.handleOffer(
      await offer('00000000-0000-0000-0000-000000000000', 1, -1, 1),
    );
    expect(invalidOffer.statusCode, 400);
    expect(statusOf(invalidOffer), 'invalidOffer');
  });

  test('finish before all chunks returns 409 incomplete', () async {
    final (receiver, _, _) = await makeReceiver();
    final t = await prepareTransfer(
      data: data,
      chunkSize: 4,
      peerId: peerId,
      key: key,
    );
    await receiver.handleOffer(t.offer);
    await receiver.handleChunk(t.transferId, 0, t.chunks[0]);
    final finish = await sealControl(
      FileFinishPayload(t.transferId).toJson(),
      peerId,
      key,
      purpose: EnvelopePurpose.fileFinish,
    );
    final response = await receiver.handleFinish(finish);
    expect(response.statusCode, 409);
    expect(statusOf(response), 'incomplete');
  });

  test('hash mismatch returns 422 and deletes the temp file', () async {
    final (receiver, destDir, _) = await makeReceiver();
    final t = await prepareTransfer(
      data: data,
      chunkSize: 4,
      peerId: peerId,
      key: key,
      overrideHash: '0' * 64,
    );
    await receiver.handleOffer(t.offer);
    for (var i = 0; i < t.chunks.length; i++) {
      await receiver.handleChunk(t.transferId, i, t.chunks[i]);
    }
    final finish = await sealControl(
      FileFinishPayload(t.transferId).toJson(),
      peerId,
      key,
      purpose: EnvelopePurpose.fileFinish,
    );
    final response = await receiver.handleFinish(finish);
    expect(response.statusCode, 422);
    expect(statusOf(response), 'hashMismatch');
    expect(File('${destDir.path}/file.bin').existsSync(), isFalse);
  });

  test('cancel removes the session; later chunks get 410', () async {
    final (receiver, _, _) = await makeReceiver();
    final t = await prepareTransfer(
      data: data,
      chunkSize: 4,
      peerId: peerId,
      key: key,
    );
    await receiver.handleOffer(t.offer);
    await receiver.handleChunk(t.transferId, 0, t.chunks[0]);
    final cancel = await sealControl(
      FileCancelPayload(t.transferId).toJson(),
      peerId,
      key,
      purpose: EnvelopePurpose.fileCancel,
    );
    expect((await receiver.handleCancel(cancel)).statusCode, 200);
    expect(
      (await receiver.handleChunk(t.transferId, 1, t.chunks[1])).statusCode,
      410,
    );
  });

  test('idle sessions are garbage-collected', () async {
    final (receiver, _, clock) = await makeReceiver();
    final t = await prepareTransfer(
      data: data,
      chunkSize: 4,
      peerId: peerId,
      key: key,
    );
    await receiver.handleOffer(t.offer);
    await receiver.handleChunk(t.transferId, 0, t.chunks[0]);
    clock.advance(const Duration(seconds: 61));
    await receiver.garbageCollect();
    expect(
      (await receiver.handleChunk(t.transferId, 1, t.chunks[1])).statusCode,
      404,
    );
  });

  test('chunk for an unknown transfer returns 404', () async {
    final (receiver, _, _) = await makeReceiver();
    expect(
      (await receiver.handleChunk(
        'nope',
        0,
        List<int>.filled(32, 0),
      )).statusCode,
      404,
    );
  });

  test('offer from an unpaired device returns 401', () async {
    final (receiver, _, _) = await makeReceiver();
    final strangerKey = SecretKey(List<int>.filled(32, 9));
    final t = await prepareTransfer(
      data: data,
      chunkSize: 4,
      peerId: 'aaaaaaaa-0000-0000-0000-000000000000',
      key: strangerKey,
    );
    expect((await receiver.handleOffer(t.offer)).statusCode, 401);
  });

  test('a duplicate active transferId is rejected with 409', () async {
    final (receiver, _, _) = await makeReceiver();
    final t = await prepareTransfer(
      data: [1, 2, 3, 4],
      chunkSize: 4,
      peerId: peerId,
      key: key,
    );
    expect((await receiver.handleOffer(t.offer)).statusCode, 200);
    // Same payload under a fresh nonce: rejected by the active-session check, not
    // the replay guard.
    final payload = await CryptoEnvelopeUtils.openJson(
      t.offer,
      purpose: EnvelopePurpose.fileOffer,
      recipientDeviceId: receiverId,
      pairKey: key,
    );
    final resealed = await sealControl(
      payload..remove('sentAt'),
      peerId,
      key,
      purpose: EnvelopePurpose.fileOffer,
    );
    final response = await receiver.handleOffer(resealed);
    expect(response.statusCode, 409);
    expect(statusOf(response), 'duplicate');
  });

  test('colliding file names get a unique suffix', () async {
    final (receiver, destDir, _) = await makeReceiver();
    File('${destDir.path}/file.bin').writeAsStringSync('existing');
    final t = await prepareTransfer(
      data: [1, 2, 3, 4],
      chunkSize: 4,
      peerId: peerId,
      key: key,
    );
    await receiver.handleOffer(t.offer);
    await receiver.handleChunk(t.transferId, 0, t.chunks[0]);
    final finish = await sealControl(
      FileFinishPayload(t.transferId).toJson(),
      peerId,
      key,
      purpose: EnvelopePurpose.fileFinish,
    );
    expect((await receiver.handleFinish(finish)).statusCode, 200);
    expect(await File('${destDir.path}/file (1).bin').readAsBytes(), [
      1,
      2,
      3,
      4,
    ]);
  });

  test(
    'a captured offer envelope is not accepted as finish or cancel',
    () async {
      final (receiver, _, _) = await makeReceiver();
      final t = await prepareTransfer(
        data: List<int>.generate(8, (i) => i),
        chunkSize: 4,
        peerId: peerId,
        key: key,
      );
      expect((await receiver.handleOffer(t.offer)).statusCode, 200);

      expect((await receiver.handleFinish(t.offer)).statusCode, 401);
      await receiver.handleCancel(t.offer);

      // The session survived: chunks are still accepted.
      expect(
        (await receiver.handleChunk(t.transferId, 0, t.chunks[0])).statusCode,
        200,
      );
    },
  );

  test('an offer sealed for another recipient is rejected', () async {
    final (receiver, _, _) = await makeReceiver();
    final t = await prepareTransfer(
      data: [1, 2, 3],
      chunkSize: 4,
      peerId: peerId,
      key: key,
      recipientId: '99999999-0000-0000-0000-000000000000',
    );
    expect((await receiver.handleOffer(t.offer)).statusCode, 401);
  });

  group('replay protection', () {
    test('replayedOfferAfterFinishIsRejected', () async {
      final (receiver, destDir, _) = await makeReceiver();
      final t = await prepareTransfer(
        data: [1, 2, 3, 4, 5, 6, 7, 8],
        chunkSize: 4,
        peerId: peerId,
        key: key,
      );
      expect((await receiver.handleOffer(t.offer)).statusCode, 200);
      for (var i = 0; i < t.chunks.length; i++) {
        await receiver.handleChunk(t.transferId, i, t.chunks[i]);
      }
      final finish = await sealControl(
        FileFinishPayload(t.transferId).toJson(),
        peerId,
        key,
        purpose: EnvelopePurpose.fileFinish,
      );
      expect((await receiver.handleFinish(finish)).statusCode, 200);

      final replayedOffer = await receiver.handleOffer(t.offer);
      expect(replayedOffer.statusCode, 409);
      expect(statusOf(replayedOffer), 'replayed');
      // No session was created: replayed chunks and finish go nowhere.
      expect(
        (await receiver.handleChunk(t.transferId, 0, t.chunks[0])).statusCode,
        404,
      );
      final replayedFinish = await receiver.handleFinish(finish);
      expect(replayedFinish.statusCode, 409);
      expect(statusOf(replayedFinish), 'replayed');
      expect(destDir.listSync().map((e) => e.uri.pathSegments.last), [
        'file.bin',
      ]);
    });

    test('a replayed cancel is rejected', () async {
      final (receiver, _, _) = await makeReceiver();
      final cancel = await sealControl(
        FileCancelPayload('abc').toJson(),
        peerId,
        key,
        purpose: EnvelopePurpose.fileCancel,
      );
      expect((await receiver.handleCancel(cancel)).statusCode, 200);
      final replayed = await receiver.handleCancel(cancel);
      expect(replayed.statusCode, 409);
      expect(statusOf(replayed), 'replayed');
    });

    test(
      'an offer sent 20 minutes ago is stale and creates no session',
      () async {
        final (receiver, _, _) = await makeReceiver();
        final t = await prepareTransfer(
          data: [1, 2, 3, 4],
          chunkSize: 4,
          peerId: peerId,
          key: key,
          sentAt: DateTime.now().subtract(const Duration(minutes: 20)),
        );
        final response = await receiver.handleOffer(t.offer);
        expect(response.statusCode, 400);
        expect(statusOf(response), 'stale');
        expect(
          (await receiver.handleChunk(t.transferId, 0, t.chunks[0])).statusCode,
          404,
        );
      },
    );

    test('an offer sent 4 minutes ago is accepted', () async {
      final (receiver, _, _) = await makeReceiver();
      final t = await prepareTransfer(
        data: [1],
        chunkSize: 4,
        peerId: peerId,
        key: key,
        sentAt: DateTime.now().subtract(const Duration(minutes: 4)),
      );
      expect((await receiver.handleOffer(t.offer)).statusCode, 200);
    });

    test('a forged envelope does not burn the genuine nonce', () async {
      final (receiver, _, _) = await makeReceiver();
      final t = await prepareTransfer(
        data: [1],
        chunkSize: 4,
        peerId: peerId,
        key: key,
      );
      final bytes = base64Decode(t.offer.ciphertext);
      bytes[0] ^= 0xff;
      final forged = ClipEnvelope(
        v: t.offer.v,
        sourceDeviceId: t.offer.sourceDeviceId,
        nonce: t.offer.nonce,
        ciphertext: base64Encode(bytes),
      );
      expect((await receiver.handleOffer(forged)).statusCode, 401);
      expect((await receiver.handleOffer(t.offer)).statusCode, 200);
    });
  });

  group('robustness', () {
    const otherId = 'dddddddd-0000-0000-0000-000000000000';
    final otherKey = SecretKey(List<int>.filled(32, 3));

    Future<
      ({
        FileReceiver receiver,
        Directory dest,
        MutableClock clock,
        PairedDeviceStore store,
        Directory transfers,
      })
    >
    makeRobust({
      int freeSpace = 1 << 40,
      Future<void> Function(File file, String fileName)? publish,
      Future<void> Function(RandomAccessFile, int, List<int>)? chunkWriter,
      Future<String> Function(String path)? fileHasher,
    }) async {
      final store = await makePairedStore(peerId, key);
      await store.addDevice(PairedDevice(id: otherId, name: 'Other'), otherKey);
      final dest = makeTempDir('dest');
      final transfers = makeTempDir('transfers');
      final clock = MutableClock(DateTime(2026, 1, 1, 12));
      final receiver = FileReceiver(
        pairedStore: store,
        localDeviceId: receiverId,
        transfersDirectory: transfers,
        destinationProvider: () => dest,
        now: clock.now,
        freeSpaceProvider: () async => freeSpace,
        publish: publish,
        chunkWriter: chunkWriter,
        fileHasher: fileHasher,
      );
      return (
        receiver: receiver,
        dest: dest,
        clock: clock,
        store: store,
        transfers: transfers,
      );
    }

    Future<ClipEnvelope> finishFor(
      String id, {
      String from = peerId,
      SecretKey? sealKey,
    }) => sealControl(
      FileFinishPayload(id).toJson(),
      from,
      sealKey ?? key,
      purpose: EnvelopePurpose.fileFinish,
    );

    Future<ClipEnvelope> cancelFor(
      String id, {
      String from = peerId,
      SecretKey? sealKey,
    }) => sealControl(
      FileCancelPayload(id).toJson(),
      from,
      sealKey ?? key,
      purpose: EnvelopePurpose.fileCancel,
    );

    Future<ClipEnvelope> offerOfSize(
      int size, {
      String from = peerId,
      SecretKey? sealKey,
      String? transferId,
    }) {
      const chunkSize = FileTransferConstants.chunkSize;
      return sealControl(
        FileOfferPayload(
          transferId: transferId ?? const Uuid().v4(),
          fileName: 'big.bin',
          fileSize: size,
          mimeType: 'application/octet-stream',
          fileHash: 'h',
          chunkSize: chunkSize,
          chunkCount: (size + chunkSize - 1) ~/ chunkSize,
          createdAt: DateTime.now(),
          sourceDeviceName: 'Peer',
        ).toJson(),
        from,
        sealKey ?? key,
        purpose: EnvelopePurpose.fileOffer,
      );
    }

    test('junkChunkDoesNotDestroySession', () async {
      final r = await makeRobust();
      final t = await prepareTransfer(
        data: data,
        chunkSize: 4,
        peerId: peerId,
        key: key,
      );
      expect((await r.receiver.handleOffer(t.offer)).statusCode, 200);

      final corrupt = List<int>.from(t.chunks[0]);
      corrupt[0] ^= 0xFF;
      final junk = await r.receiver.handleChunk(t.transferId, 0, corrupt);
      expect(junk.statusCode, 400);
      expect(statusOf(junk), 'authFailed');
      final badIndex = await r.receiver.handleChunk(
        t.transferId,
        99,
        t.chunks[0],
      );
      expect(badIndex.statusCode, 400);
      expect(statusOf(badIndex), 'badIndex');
      final fileKey = await FileTransferCrypto.deriveFileKey(key, t.transferId);
      final short = await FileTransferCrypto.sealChunk([9], fileKey, 0);
      final badSize = await r.receiver.handleChunk(t.transferId, 0, short);
      expect(badSize.statusCode, 400);
      expect(statusOf(badSize), 'badSize');

      for (var i = 0; i < t.chunks.length; i++) {
        expect(
          (await r.receiver.handleChunk(
            t.transferId,
            i,
            t.chunks[i],
          )).statusCode,
          200,
        );
      }
      expect(
        (await r.receiver.handleFinish(
          await finishFor(t.transferId),
        )).statusCode,
        200,
      );
      expect(await File('${r.dest.path}/file.bin').readAsBytes(), data);
    });

    test('finishFromDifferentPairedDeviceIsRejected', () async {
      final r = await makeRobust();
      final t = await prepareTransfer(
        data: [1, 2, 3, 4],
        chunkSize: 4,
        peerId: peerId,
        key: key,
      );
      await r.receiver.handleOffer(t.offer);
      await r.receiver.handleChunk(t.transferId, 0, t.chunks[0]);

      expect(
        (await r.receiver.handleFinish(
          await finishFor(t.transferId, from: otherId, sealKey: otherKey),
        )).statusCode,
        404,
      );
      expect(
        (await r.receiver.handleCancel(
          await cancelFor(t.transferId, from: otherId, sealKey: otherKey),
        )).statusCode,
        404,
      );
      expect(
        (await r.receiver.handleFinish(
          await finishFor(t.transferId),
        )).statusCode,
        200,
      );
    });

    test('finishWhilePausedIsRejected', () async {
      final r = await makeRobust();
      final t = await prepareTransfer(
        data: [1, 2, 3, 4],
        chunkSize: 4,
        peerId: peerId,
        key: key,
      );
      await r.receiver.handleOffer(t.offer);
      await r.receiver.handleChunk(t.transferId, 0, t.chunks[0]);

      await r.store.setConnected(peerId, false);
      final paused = await r.receiver.handleFinish(
        await finishFor(t.transferId),
      );
      expect(paused.statusCode, 401);
      expect(statusOf(paused), 'paused');
      expect(
        (await r.receiver.handleCancel(
          await cancelFor(t.transferId),
        )).statusCode,
        401,
      );

      await r.store.setConnected(peerId, true);
      expect(
        (await r.receiver.handleFinish(
          await finishFor(t.transferId),
        )).statusCode,
        200,
      );
    });

    test('offerLargerThanFreeSpaceIsRejected', () async {
      const reserve = FileTransferConstants.freeSpaceReserve;
      expect(reserve, 500 * 1024 * 1024);
      final r = await makeRobust(freeSpace: reserve + 1000);
      final tooLarge = await r.receiver.handleOffer(await offerOfSize(1001));
      expect(tooLarge.statusCode, 400);
      expect(statusOf(tooLarge), 'tooLarge');
      expect(
        (await r.receiver.handleOffer(await offerOfSize(1000))).statusCode,
        200,
      );
    });

    test('concurrent offers cannot overcommit free space', () async {
      final r = await makeRobust(
        freeSpace: FileTransferConstants.freeSpaceReserve + 1000,
      );
      expect(
        (await r.receiver.handleOffer(await offerOfSize(600))).statusCode,
        200,
      );
      final second = await r.receiver.handleOffer(await offerOfSize(600));
      expect(second.statusCode, 400);
      expect(statusOf(second), 'tooLarge');
      expect(
        (await r.receiver.handleOffer(await offerOfSize(400))).statusCode,
        200,
      );
    });

    group('a file that is copied to its place', () {
      test('needs its space twice', () async {
        final r = await makeRobust(
          freeSpace: FileTransferConstants.freeSpaceReserve + 1000,
          publish: (_, _) async {},
        );
        Future<int> offer(int size) async =>
            (await r.receiver.handleOffer(await offerOfSize(size))).statusCode;
        expect(await offer(501), 400);
        expect(await offer(300), 200);
        expect(await offer(201), 400);
        expect(await offer(200), 200);
      });

      Future<PreparedTransfer> received(FileReceiver receiver) async {
        final t = await prepareTransfer(
          data: data,
          chunkSize: 4,
          peerId: peerId,
          key: key,
        );
        await receiver.handleOffer(t.offer);
        for (var i = 0; i < t.chunks.length; i++) {
          await receiver.handleChunk(t.transferId, i, t.chunks[i]);
        }
        return t;
      }

      test('is delivered once it is there', () async {
        final published = <(String, List<int>)>[];
        final copied = Completer<void>();
        final r = await makeRobust(
          publish: (file, name) async {
            published.add((name, await file.readAsBytes()));
            await copied.future;
          },
        );
        final events = <String>[];
        r.receiver.events.listen((e) => events.add('${e.type} ${e.path}'));
        final t = await received(r.receiver);
        await pumpEventQueue();
        events.clear();
        final finishing = r.receiver.handleFinish(
          await finishFor(t.transferId),
        );
        while (published.isEmpty) {
          await Future<void>.delayed(Duration.zero);
        }
        await pumpEventQueue();
        expect(events, isEmpty);
        copied.complete();

        expect((await finishing).statusCode, 200);
        await pumpEventQueue();
        expect(events, ['completed null']);
        expect(published.single.$1, 'file.bin');
        expect(published.single.$2, data);
        expect(r.transfers.listSync(), isEmpty);
        expect(r.dest.listSync(), isEmpty);
      });

      test('is not delivered when it cannot be copied', () async {
        final r = await makeRobust(
          publish: (_, _) async => throw const FileSystemException('full'),
        );
        final failed = r.receiver.events.firstWhere((e) => e.type == 'failed');
        final t = await received(r.receiver);
        final response = await r.receiver.handleFinish(
          await finishFor(t.transferId),
        );
        expect((response.statusCode, statusOf(response)), (422, 'error'));
        expect((await failed).transferId, t.transferId);
        expect(r.transfers.listSync(), isEmpty);
      });
    });

    test(
      'files with the same name that finish together are both kept',
      () async {
        final r = await makeRobust();
        Future<void> receive(List<int> content) async {
          final t = await prepareTransfer(
            data: content,
            chunkSize: 4,
            peerId: peerId,
            key: key,
          );
          await r.receiver.handleOffer(t.offer);
          await r.receiver.handleChunk(t.transferId, 0, t.chunks.single);
          final response = await r.receiver.handleFinish(
            await finishFor(t.transferId),
          );
          expect(response.statusCode, 200);
        }

        await IOOverrides.runZoned(
          () => Future.wait([
            receive([1]),
            receive([2]),
          ]),
          createFile: (path) {
            final file = Zone.root.run(() => File(path));
            return path.endsWith('.part') ? _SlowToRename(file) : file;
          },
        );
        expect(
          {
            for (final file in r.dest.listSync().cast<File>())
              file.uri.pathSegments.last: file.lengthSync(),
          },
          {'file.bin': 1, 'file (1).bin': 1},
        );
      },
    );

    test('a hash read failure at finish returns 422 error', () async {
      final r = await makeRobust(
        fileHasher: (_) async => throw const FileSystemException('gone'),
      );
      final t = await prepareTransfer(
        data: [1, 2, 3, 4],
        chunkSize: 4,
        peerId: peerId,
        key: key,
      );
      await r.receiver.handleOffer(t.offer);
      await r.receiver.handleChunk(t.transferId, 0, t.chunks[0]);
      final response = await r.receiver.handleFinish(
        await finishFor(t.transferId),
      );
      expect(response.statusCode, 422);
      expect(statusOf(response), 'error');
      expect(
        (await r.receiver.handleFinish(
          await finishFor(t.transferId),
        )).statusCode,
        404,
      );
    });

    test('ninthConcurrentSessionIsRejected', () async {
      expect(FileTransferConstants.maxSessionsPerDevice, 8);
      final r = await makeRobust();
      for (var i = 0; i < 8; i++) {
        expect(
          (await r.receiver.handleOffer(await offerOfSize(1))).statusCode,
          200,
        );
      }
      final ninth = await r.receiver.handleOffer(await offerOfSize(1));
      expect(ninth.statusCode, 429);
      expect(statusOf(ninth), 'tooManyTransfers');
      // The limit is per device.
      expect(
        (await r.receiver.handleOffer(
          await offerOfSize(1, from: otherId, sealKey: otherKey),
        )).statusCode,
        200,
      );
    });

    test('failedWriteDoesNotMarkChunkReceived', () async {
      var failures = 1;
      final r = await makeRobust(
        chunkWriter: (raf, offset, bytes) async {
          if (failures > 0) {
            failures--;
            throw const FileSystemException('disk full');
          }
          await raf.setPosition(offset);
          await raf.writeFrom(bytes);
        },
      );
      final t = await prepareTransfer(
        data: [1, 2, 3, 4],
        chunkSize: 4,
        peerId: peerId,
        key: key,
      );
      await r.receiver.handleOffer(t.offer);

      final failed = await r.receiver.handleChunk(t.transferId, 0, t.chunks[0]);
      expect(failed.statusCode, 400);
      expect(statusOf(failed), 'writeFailed');
      expect(
        (await r.receiver.handleFinish(
          await finishFor(t.transferId),
        )).statusCode,
        409,
      );
      expect(
        (await r.receiver.handleChunk(t.transferId, 0, t.chunks[0])).statusCode,
        200,
      );
      expect(
        (await r.receiver.handleFinish(
          await finishFor(t.transferId),
        )).statusCode,
        200,
      );
      expect(await File('${r.dest.path}/file.bin').readAsBytes(), [1, 2, 3, 4]);
    });

    test('cancelledIdsArePruned', () async {
      final r = await makeRobust();
      final t = await prepareTransfer(
        data: [1, 2, 3, 4],
        chunkSize: 4,
        peerId: peerId,
        key: key,
      );
      await r.receiver.handleOffer(t.offer);
      expect(
        (await r.receiver.handleCancel(
          await cancelFor(t.transferId),
        )).statusCode,
        200,
      );
      r.clock.advance(const Duration(seconds: 599));
      await r.receiver.garbageCollect();
      expect(
        (await r.receiver.handleChunk(t.transferId, 0, t.chunks[0])).statusCode,
        410,
      );
      r.clock.advance(const Duration(seconds: 2));
      await r.receiver.garbageCollect();
      expect(r.receiver.cancelledTransferCount, 0);
      expect(
        (await r.receiver.handleChunk(t.transferId, 0, t.chunks[0])).statusCode,
        404,
      );
    });

    test('concurrent identical offers create one session', () async {
      final r = await makeRobust();
      final id = const Uuid().v4();
      final results = await Future.wait([
        r.receiver.handleOffer(await offerOfSize(1, transferId: id)),
        r.receiver.handleOffer(await offerOfSize(1, transferId: id)),
      ]);
      expect(results.map((e) => e.statusCode).toList()..sort(), [200, 409]);
      expect(r.receiver.activeSessionCount, 1);
    });

    test('concurrentChunksAreWrittenInOrder', () async {
      // The production writer: setPosition + writeFrom on one shared handle.
      final r = await makeRobust();
      final payload = List<int>.generate(64, (i) => (i * 7) & 0xFF);
      final t = await prepareTransfer(
        data: payload,
        chunkSize: 4,
        peerId: peerId,
        key: key,
      );
      await r.receiver.handleOffer(t.offer);

      final results = await Future.wait([
        for (var i = 0; i < t.chunks.length; i++)
          r.receiver.handleChunk(t.transferId, i, t.chunks[i]),
      ]);
      expect(results.map(statusOf).toSet(), {'ok'});
      expect(
        (await r.receiver.handleFinish(
          await finishFor(t.transferId),
        )).statusCode,
        200,
      );
      expect(await File('${r.dest.path}/file.bin').readAsBytes(), payload);
    });

    group('finish while hashing', () {
      /// A hasher the test releases: lets other requests land mid-hash.
      ({
        Future<String> Function(String) hasher,
        Future<void> started,
        void Function() release,
        int Function() calls,
      })
      gatedHasher() {
        final started = Completer<void>();
        final release = Completer<void>();
        var calls = 0;
        return (
          hasher: (path) async {
            calls++;
            if (!started.isCompleted) started.complete();
            await release.future;
            return ContentHasher.fileHashOfFile(File(path));
          },
          started: started.future,
          release: () => release.complete(),
          calls: () => calls,
        );
      }

      Future<PreparedTransfer> delivered(FileReceiver receiver) async {
        final t = await prepareTransfer(
          data: List<int>.generate(10, (i) => i),
          chunkSize: 4,
          peerId: peerId,
          key: key,
        );
        await receiver.handleOffer(t.offer);
        for (var i = 0; i < t.chunks.length; i++) {
          await receiver.handleChunk(t.transferId, i, t.chunks[i]);
        }
        return t;
      }

      test('finishRefreshesLastActivity', () async {
        final gate = gatedHasher();
        final r = await makeRobust(fileHasher: gate.hasher);
        final t = await delivered(r.receiver);
        final events = <String>[];
        final sub = r.receiver.events.listen((e) => events.add(e.type));
        r.clock.advance(const Duration(seconds: 59));

        final finishing = r.receiver.handleFinish(
          await finishFor(t.transferId),
        );
        await gate.started;
        // The hash of a large file outlasts the idle timeout.
        r.clock.advance(const Duration(seconds: 120));
        await r.receiver.garbageCollect();
        gate.release();
        final response = await finishing;
        await Future<void>.delayed(Duration.zero);
        await sub.cancel();

        expect(response.statusCode, 200);
        expect(
          await File('${r.dest.path}/file.bin').readAsBytes(),
          List<int>.generate(10, (i) => i),
        );
        expect(events, ['completed']);
      });

      test('a second concurrent finish does not finalize twice', () async {
        final gate = gatedHasher();
        final r = await makeRobust(fileHasher: gate.hasher);
        final t = await delivered(r.receiver);
        final events = <String>[];
        final sub = r.receiver.events.listen((e) => events.add(e.type));

        final first = r.receiver.handleFinish(await finishFor(t.transferId));
        await gate.started;
        final second = await r.receiver.handleFinish(
          await finishFor(t.transferId),
        );
        gate.release();
        final response = await first;
        await Future<void>.delayed(Duration.zero);
        await sub.cancel();

        expect(response.statusCode, 200);
        expect(second.statusCode, 409);
        expect(statusOf(second), 'finishing');
        expect(gate.calls(), 1);
        expect(events, ['completed']);
        expect(r.dest.listSync().map((e) => e.uri.pathSegments.last), [
          'file.bin',
        ]);
      });

      test('a cancel during the hash wins: nothing is saved', () async {
        final gate = gatedHasher();
        final r = await makeRobust(fileHasher: gate.hasher);
        final t = await delivered(r.receiver);
        final events = <String>[];
        final sub = r.receiver.events.listen((e) => events.add(e.type));

        final finishing = r.receiver.handleFinish(
          await finishFor(t.transferId),
        );
        await gate.started;
        expect(
          (await r.receiver.handleCancel(
            await cancelFor(t.transferId),
          )).statusCode,
          200,
        );
        gate.release();
        final response = await finishing;
        await Future<void>.delayed(Duration.zero);
        await sub.cancel();

        expect(response.statusCode, 410);
        expect(r.dest.listSync(), isEmpty);
        expect(r.transfers.listSync(), isEmpty);
        expect(events, ['cancelled']);
      });
    });

    test('chunk writes for one session never overlap', () async {
      var inFlight = 0;
      var maxInFlight = 0;
      final r = await makeRobust(
        chunkWriter: (raf, offset, bytes) async {
          inFlight++;
          if (inFlight > maxInFlight) maxInFlight = inFlight;
          await Future<void>.delayed(const Duration(milliseconds: 2));
          await raf.setPosition(offset);
          await raf.writeFrom(bytes);
          inFlight--;
        },
      );
      final t = await prepareTransfer(
        data: List<int>.generate(16, (i) => i),
        chunkSize: 4,
        peerId: peerId,
        key: key,
      );
      await r.receiver.handleOffer(t.offer);
      await Future.wait([
        for (var i = 0; i < t.chunks.length; i++)
          r.receiver.handleChunk(t.transferId, i, t.chunks[i]),
      ]);
      expect(maxInFlight, 1);
    });

    test(
      'a cancel landing mid-write leaves the torn-down session alone',
      () async {
        final writeStarted = Completer<void>();
        final release = Completer<void>();
        final r = await makeRobust(
          chunkWriter: (raf, offset, bytes) async {
            writeStarted.complete();
            await release.future;
          },
        );
        final t = await prepareTransfer(
          data: [1, 2, 3, 4],
          chunkSize: 4,
          peerId: peerId,
          key: key,
        );
        await r.receiver.handleOffer(t.offer);
        final events = <String>[];
        final sub = r.receiver.events.listen((e) => events.add(e.type));

        final cancelEnvelope = await cancelFor(t.transferId);
        final chunk = r.receiver.handleChunk(t.transferId, 0, t.chunks[0]);
        await writeStarted.future;
        final cancel = r.receiver.handleCancel(cancelEnvelope);
        await Future<void>.delayed(Duration.zero);
        release.complete();
        expect((await cancel).statusCode, 200);
        final response = await chunk;
        await Future<void>.delayed(Duration.zero);
        await sub.cancel();

        expect(statusOf(response), 'cancelled');
        expect(events, ['cancelled']);
        expect(r.receiver.activeSessionCount, 0);
      },
    );
  });
}

/// A file on a busy disk.
class _SlowToRename extends Fake implements File {
  _SlowToRename(this._file);

  final File _file;

  @override
  String get path => _file.path;

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) =>
      _file.open(mode: mode);

  @override
  Future<bool> exists() => _file.exists();

  @override
  Future<File> rename(String newPath) async {
    await Future<void>.delayed(const Duration(milliseconds: 50));
    return _file.rename(newPath);
  }
}
