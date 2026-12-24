import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clipboard_companion/core/app_state.dart';
import 'package:clipboard_companion/core/content_hasher.dart';
import 'package:clipboard_companion/core/crypto_utils.dart';
import 'package:clipboard_companion/core/device_activity.dart';
import 'package:clipboard_companion/core/device_link.dart';
import 'package:clipboard_companion/core/file_receiver.dart';
import 'package:clipboard_companion/core/models.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shelf/shelf.dart' as shelf;

import 'app_state_test_support.dart';
import 'file_transfer_test_support.dart';

/// Two real apps, "phone" and "pc", on an in-memory network.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const phoneHost = '10.0.0.1';
  const pcHost = '10.0.0.2';

  late FakeLan lan;
  late DateTime now;
  late AppState phone;
  late AppState pc;

  setUp(() async {
    mockAppStatePlugins();
    lan = FakeLan();
    now = DateTime.now();
    phone = await startAppState(lan, host: phoneHost, now: () => now);
    pc = await startAppState(lan, host: pcHost, now: () => now);
    phone.identity.name = 'Phone';
    pc.identity.name = 'PC';
    addTearDown(phone.dispose);
    addTearDown(pc.dispose);
  });

  Future<void> pair() async {
    await pairApps(
      lan,
      host: pc,
      hostAddress: pcHost,
      guest: phone,
      guestAddress: phoneHost,
    );
    // Both check each other as soon as they are paired.
    await pumpEventQueue(times: 200);
  }

  DeviceStatus statusOnPhone() =>
      phone.statusOf(phone.pairedDevice(pc.identity.id)!);
  Future<void> phoneChecks() =>
      lan.from(phoneHost, phone.refreshDeviceLiveness);
  Future<void> pcChecks() => lan.from(pcHost, pc.refreshDeviceLiveness);

  ClipPayload clip(String text) => ClipPayload(
    id: text,
    type: ClipType.text,
    createdAt: now,
    text: text,
    contentHash: ContentHasher.textHash(text),
    sourceDeviceName: 'Phone',
  );

  test(
    'two devices are shown connected right after pairing, and since when',
    () async {
      await pair();
      expect(phone.lastPaired?.name, 'PC');
      expect(pc.lastPaired?.name, 'Phone');
      expect(statusOnPhone(), DeviceStatus.connected);
      expect(
        pc.statusOf(pc.pairedDevice(phone.identity.id)!),
        DeviceStatus.connected,
      );
      expect(phone.links.connectedSince(pc.identity.id), now);
    },
  );

  test(
    'a device that checks in while its pairing is still being saved is not overlooked',
    () async {
      final key = SecretKey(List.filled(32, 5));
      await pc.pairedStore.addDevice(
        PairedDevice(id: phone.identity.id, name: 'Phone', host: phoneHost),
        key,
      );
      // The PC was faster: it has pinged the phone, and does not do so again at once.
      phone.clipServer.onAuthenticatedContact!(pc.identity.id, pcHost);
      lan.detach(phoneHost);
      await phone.pairedStore.addDevice(
        PairedDevice(id: pc.identity.id, name: 'PC', host: pcHost),
        key,
      );
      await lan.from(phoneHost, () => phone.checkDevice(pc.identity.id));
      expect(statusOnPhone(), DeviceStatus.connected);
    },
  );

  test(
    'a device that is switched off goes offline after two missed checks',
    () async {
      await pair();
      lan.detach(pcHost);
      now = now.add(const Duration(seconds: 5));
      await phoneChecks();
      expect(statusOnPhone(), DeviceStatus.connected);

      now = now.add(const Duration(seconds: 15));
      await phoneChecks();
      expect(statusOnPhone(), DeviceStatus.offline);
      expect(phone.links.connectedSince(pc.identity.id), isNull);
      expect(
        phone.activity.timesFor(pc.identity.id).lastSeenAt,
        now.subtract(const Duration(seconds: 20)),
      );
    },
  );

  test('a link that works one way only says which way', () async {
    await pair();
    // The PC stops answering but still reaches the phone, like behind a firewall.
    lan.detach(pcHost);
    for (var i = 0; i < 2; i++) {
      now = now.add(const Duration(seconds: 5));
      await phoneChecks();
      await pcChecks();
    }
    expect(statusOnPhone(), DeviceStatus.receiveOnly);
  });

  test('a device that was unpaired on the other side says so', () async {
    await pair();
    await pc.unpairDevice(phone.identity.id);
    for (var i = 0; i < 2; i++) {
      now = now.add(const Duration(seconds: 8));
      await phoneChecks();
    }
    expect(statusOnPhone(), DeviceStatus.needsPairing);
    expect(
      phone.unreachableMessage(pc.identity.id),
      'PC is no longer paired with this device. Unpair it here, then pair them again.',
    );

    // Another device now has the PC's address: it does not know the phone, but it is
    // not the PC.
    final tablet = await startAppState(lan, host: pcHost, now: () => now);
    addTearDown(tablet.dispose);
    await phoneChecks();
    expect(statusOnPhone(), DeviceStatus.offline);
  });

  test('a clip is listed on both sides with the device and the time', () async {
    await pair();
    final summary = await phone.sendClip(clip('secret text'));
    expect(summary.message, 'Sent to PC.');

    final sent = phone.activity.entries.single;
    expect((sent.title, sent.deviceName, sent.isSent), ('Text', 'PC', true));
    expect(sent.status, ActivityStatus.done);
    final received = pc.activity.entries.single;
    expect((received.deviceName, received.isSent), ('Phone', false));
    expect(phone.activity.timesFor(pc.identity.id).lastSentAt, now);
    expect(pc.activity.timesFor(phone.identity.id).lastReceivedAt, now);
    // The list says that something was sent, never what.
    expect(phone.activity.toJson().toString(), isNot(contains('secret')));
  });

  test(
    'a clip that the next one overtook is listed, but does not replace it on the clipboard',
    () async {
      await pair();
      final onClipboard = <String?>[];
      pc.onClipReceived = (clip) => onClipboard.add(clip.text);
      final key = (await phone.pairedStore.getKey(pc.identity.id))!;
      Future<void> send(String text, {required Duration after}) async {
        final response = await postSealed(
          lan,
          pcHost,
          '/v1/clip',
          clip(text).toJson(),
          purpose: EnvelopePurpose.clip,
          peerId: phone.identity.id,
          recipientId: pc.identity.id,
          key: key,
          sourceHost: phoneHost,
          sentAt: now.add(after),
        );
        expect(response.statusCode, 200);
      }

      await send('copied second', after: const Duration(seconds: 2));
      await send('copied first', after: Duration.zero);
      expect(onClipboard, ['copied second']);
      expect(pc.clips.map((c) => c.text), ['copied first', 'copied second']);

      // The phone's clock was set back: that is no delay on the way.
      await send('after the change', after: const Duration(minutes: -1));
      expect(onClipboard.last, 'after the change');
    },
  );

  test(
    'a device that is off is a failure when sending by hand, not for every copy',
    () async {
      await pair();
      lan.detach(pcHost);
      now = now.add(const Duration(seconds: 20));
      await phoneChecks();
      await phoneChecks();
      expect(statusOnPhone(), DeviceStatus.offline);

      await phone.sendClip(clip('copied'), automatic: true);
      expect(phone.activity.entries, isEmpty);

      final summary = await phone.sendClip(clip('sent by hand'));
      expect(summary.message, 'Not sent to PC. It could not be reached.');
      expect(phone.activity.entries.single.status, ActivityStatus.failed);
      expect(phone.activity.timesFor(pc.identity.id).lastFailedAt, now);
    },
  );

  test('a device is not sent what it already has', () async {
    await pair();
    Future<int> copyOnPc(String text) async => (await lan.from(
      pcHost,
      () => pc.sendClip(clip(text), automatic: true),
    )).count(ClipDeliveryOutcome.delivered);

    expect(await copyOnPc('one'), 1);
    // Windows reports the same copy again as it is pasted, or as its app quits.
    expect(await copyOnPc('one'), 0);
    expect(pc.clips, hasLength(1));
    await lan.from(phoneHost, () => phone.sendClip(clip('two')));
    expect(await copyOnPc('two'), 0);
    // Its clipboard holds something else by now.
    expect(await copyOnPc('one'), 1);
    // Sent by hand, it is sent.
    await lan.from(pcHost, () => pc.sendClip(clip('one')));
    expect(phone.clips.map((clip) => clip.text), ['one', 'two']);

    // Copying the same again is how to try again.
    lan.detach(phoneHost);
    expect(await copyOnPc('three'), 0);
    lan.from(
      phoneHost,
      () => lan.attach(phoneHost, phone.clipServer.buildHandler()),
    );
    expect(await copyOnPc('three'), 1);

    // Nobody told the PC what the phone copied meanwhile.
    await lan.from(pcHost, () => pc.setDevicePaused(phone.identity.id, true));
    await lan.from(pcHost, () => pc.setDevicePaused(phone.identity.id, false));
    expect(await copyOnPc('three'), 1);
  });

  group('a share from another app', () {
    /// The PC app, started again by the share. Its checks reach the phone, which
    /// answers as [phoneAnswers] says.
    Future<AppState> startedByShare({
      Future<void> Function(shelf.Request request)? beforeAnswer,
    }) async {
      await pair();
      final answers = phone.clipServer.buildHandler();
      lan.from(
        phoneHost,
        () => lan.attach(phoneHost, (request) async {
          await beforeAnswer?.call(request);
          return answers(request);
        }),
      );
      // The PC was started last, so the current preferences are its own.
      final started = AppState(serverPort: 0, now: () => now);
      addTearDown(started.dispose);
      await lan.from(pcHost, () async {
        await started.init(await SharedPreferences.getInstance());
        await started.startSyncServices();
      });
      expect(started.isReady, isTrue);
      expect(started.reachablePairedDevices, isEmpty);
      return started;
    }

    test('that starts this one waits for the devices to answer', () async {
      final answer = Completer<void>();
      final started = await startedByShare(beforeAnswer: (_) => answer.future);
      final found = lan.from(pcHost, started.findReachableDevice);
      await pumpEventQueue();
      answer.complete();
      expect(await found, isTrue);
    });

    test('is not given up before the devices were looked for', () async {
      // Asleep: too slow for the first check, which waits half a second.
      var checks = 0;
      final started = await startedByShare(
        beforeAnswer: (request) async {
          if (request.url.path == 'v1/ping' && checks++ == 0) {
            await Completer<void>().future;
          }
        },
      );
      started.sweepSubnet = (_) async => const [];
      expect(await lan.from(pcHost, started.findReachableDevice), isTrue);
    });

    test('says why it cannot be sent', () async {
      expect(phone.noShareTargetMessage, startsWith('Add a device first'));
      await pair();
      lan.detach(pcHost);
      expect(await lan.from(phoneHost, phone.findReachableDevice), isTrue);
      now = now.add(const Duration(minutes: 1));
      await phoneChecks();
      await phoneChecks();
      phone.sweepSubnet = (_) async => const [];
      expect(await lan.from(phoneHost, phone.findReachableDevice), isFalse);
      expect(phone.noShareTargetMessage, contains('could be reached'));
      await phone.setDevicePaused(pc.identity.id, true);
      expect(phone.noShareTargetMessage, contains('devices are paused'));
      await phone.setSyncPaused(true);
      expect(phone.noShareTargetMessage, startsWith('Sync is paused'));
    });
  });

  test(
    'a clip counts from when it arrived, not from when it was made',
    () async {
      await pair();
      now = DateTime.now();
      final old = ClipPayload(
        id: 'pinned',
        type: ClipType.text,
        createdAt: now.subtract(const Duration(days: 30)),
        text: 'pinned long ago',
        contentHash: ContentHasher.textHash('pinned long ago'),
        sourceDeviceName: 'Phone',
      );
      await phone.sendClip(old);
      await pumpEventQueue();
      expect(pc.clips.single.text, 'pinned long ago');
      expect(pc.clips.single.createdAt, now);
    },
  );

  test(
    'the same content again moves up instead of being listed twice',
    () async {
      await pair();
      for (final text in ['one', 'two', 'one']) {
        now = now.add(const Duration(seconds: 1));
        await phone.sendClip(clip(text));
      }
      expect(pc.clips.map((clip) => clip.text), ['one', 'two']);
      expect(pc.clips.first.createdAt, now);
      // Also what goes back and forth.
      await lan.from(pcHost, () => pc.sendClip(clip('two')));
      expect(pc.clips.map((clip) => clip.text), ['one', 'two']);
      expect(phone.clips.map((clip) => clip.text), ['two', 'one']);
    },
  );

  test(
    'a clip that arrives after its device was unpaired is not listed',
    () async {
      await pair();
      final answer = Completer<void>();
      final answers = pc.clipServer.buildHandler();
      lan.from(
        pcHost,
        () => lan.attach(pcHost, (request) async {
          final response = await answers(request);
          await answer.future;
          return response;
        }),
      );
      final sending = lan.from(phoneHost, () => phone.sendClip(clip('hello')));
      await pumpEventQueue(times: 50);
      await phone.unpairDevice(pc.identity.id);
      answer.complete();
      expect((await sending).message, 'Sent to PC.');
      expect(phone.activity.entries, isEmpty);
    },
  );

  test('sync that is turned off and on again at once stays on', () async {
    await pair();
    final stopped = Completer<void>();
    final receiver = phone.fileReceiver;
    phone.fileReceiver = _SlowToStop(stopped.future);
    final off = lan.from(phoneHost, () => phone.setSyncPaused(true));
    final on = lan.from(phoneHost, () => phone.setSyncPaused(false));
    await pumpEventQueue();
    stopped.complete();
    await Future.wait([off, on]);
    phone.fileReceiver = receiver;

    expect(phone.isSyncPaused, isFalse);
    await phoneChecks();
    expect(statusOnPhone(), DeviceStatus.connected);
  });

  test(
    'a phone is reached again after its socket was taken away in the background',
    () async {
      final sockets = <ServerSocket>[];
      final phone = await IOOverrides.runZoned(
        () => startAppState(lan, host: '10.0.0.3', now: () => now),
        serverSocketBind:
            (address, port, {backlog = 0, v6Only = false, shared = false}) =>
                Zone.root.run(() => ServerSocket.bind(address, port)).then((
                  socket,
                ) {
                  sockets.add(socket);
                  return socket;
                }),
      );
      addTearDown(phone.dispose);
      Future<bool> answers() async {
        try {
          final socket = await Socket.connect(
            '127.0.0.1',
            phone.clipServer.port,
          );
          socket.write(
            'GET /v1/id HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n',
          );
          final answer = await utf8.decodeStream(socket);
          socket.destroy();
          return answer.contains(phone.identity.id);
        } on SocketException {
          return false;
        }
      }

      expect(await answers(), isTrue);
      final server = phone.clipServer;
      await phone.pauseSyncServices();
      await phone.resumeSyncServices();
      expect(sockets, hasLength(1));
      expect(await answers(), isTrue);

      // iOS does this without telling the app.
      await phone.pauseSyncServices();
      await sockets.single.close();
      expect(await answers(), isFalse);
      await phone.resumeSyncServices();
      expect(phone.startupError, isNull);
      expect(await answers(), isTrue);
      expect(phone.clipServer, same(server));
    },
  );

  test('a paused device refuses, and the sender is told', () async {
    await pair();
    await lan.from(pcHost, () => pc.setDevicePaused(phone.identity.id, true));
    expect(
      pc.statusOf(pc.pairedDevice(phone.identity.id)!),
      DeviceStatus.paused,
    );

    final summary = await phone.sendClip(clip('hello'));
    expect(summary.message, startsWith('Not sent to PC. Sync is paused there'));
    expect(pc.clips, isEmpty);

    await lan.from(pcHost, () => pc.setDevicePaused(phone.identity.id, false));
    expect((await phone.sendClip(clip('again'))).message, 'Sent to PC.');
  });

  test('a file is followed from start to finish on both sides', () async {
    await pair();
    final file = File('${makeTempDir('send').path}/report.pdf')
      ..writeAsBytesSync(List<int>.filled(2000, 7));
    final failure = await lan.from(
      phoneHost,
      () => phone.sendFileTo(file, pc.identity.id),
    );
    expect(failure, isNull);

    final sent = phone.activity.entries.single;
    expect((sent.title, sent.byteCount), ('report.pdf', 2000));
    expect(sent.status, ActivityStatus.done);
    await pumpEventQueue();
    final received = pc.activity.entries.single;
    expect((received.title, received.byteCount), ('report.pdf', 2000));
    expect(
      (received.deviceName, received.status),
      ('Phone', ActivityStatus.done),
    );
    expect(File(received.savedPath!).lengthSync(), 2000);
    expect(phone.activity.active, isEmpty);
  });

  test(
    'files chosen while others are being sent wait for their turn',
    () async {
      await pair();
      final folder = makeTempDir('send').path;
      final files = [
        for (final name in ['a.txt', 'b.txt', 'c.txt'])
          File('$folder/$name')..writeAsStringSync(name),
      ];
      await lan.from(
        phoneHost,
        () => Future.wait([
          phone.sendFilesTo(files.sublist(0, 2), pc.identity.id),
          phone.sendFilesTo(files.sublist(2), pc.identity.id),
        ]),
      );
      await pumpEventQueue();
      expect(pc.activity.entries.map((e) => e.title), [
        'c.txt',
        'b.txt',
        'a.txt',
      ]);
    },
  );

  test('one lost check does not fail the files that are being sent', () async {
    await pair();
    final answer = pc.clipServer.buildHandler();
    var checks = 0;
    lan.from(
      pcHost,
      () => lan.attach(pcHost, (request) async {
        if (request.url.path == 'v1/ping' && ++checks == 1) {
          throw const SocketException('Timed out');
        }
        return answer(request);
      }),
    );
    phone.sweepSubnet = (_) async => [
      Peer(id: pc.identity.id, name: 'PC', host: pcHost, port: 51888),
    ];
    final folder = makeTempDir('send').path;
    final result = await lan.from(
      phoneHost,
      () => phone.sendFilesTo([
        for (final name in ['a.txt', 'b.txt'])
          File('$folder/$name')..writeAsStringSync(name),
      ], pc.identity.id),
    );
    expect((result.sent, result.reason), (2, null));
  });

  test('a file that cannot be sent says why in plain words', () async {
    await pair();
    final file = File('${makeTempDir('send').path}/a.txt')
      ..writeAsStringSync('hi');
    Future<String?> send() =>
        lan.from(phoneHost, () => phone.sendFileTo(file, pc.identity.id));

    await pc.setSyncPaused(true);
    expect(await send(), 'Sync is paused on PC.');
    expect(phone.activity.entries.first.detail, 'Sync is paused on PC.');

    await phone.setDevicePaused(pc.identity.id, true);
    expect(await send(), 'PC is paused. Resume it to send.');
  });

  test('a cancel is honoured while the last part is on its way', () async {
    await pair();
    final file = File('${makeTempDir('send').path}/a.txt')
      ..writeAsStringSync('hi');
    final answer = pc.clipServer.buildHandler();
    var losesConnection = false;
    lan.from(
      pcHost,
      () => lan.attach(pcHost, (request) async {
        if (request.url.path == 'v1/file/chunk') {
          await phone.cancelTransfer(phone.activity.active.single.id);
          if (losesConnection) throw const SocketException('Connection reset');
        }
        return answer(request);
      }),
    );

    for (losesConnection in [false, true]) {
      expect(
        await lan.from(phoneHost, () => phone.sendFileTo(file, pc.identity.id)),
        'The transfer was cancelled.',
      );
      expect(phone.activity.entries.first.status, ActivityStatus.cancelled);
    }
    await pumpEventQueue();
    expect(pc.activity.entries.map((e) => e.status), [
      ActivityStatus.cancelled,
      ActivityStatus.cancelled,
    ]);
  });

  test('either side can stop a file that is on its way', () async {
    await pair();
    final phoneId = phone.identity.id;
    final key = (await pc.pairedStore.getKey(phoneId))!;
    Future<PreparedTransfer> offer() async {
      final transfer = await prepareTransfer(
        data: List<int>.generate(10, (i) => i),
        chunkSize: 4,
        peerId: phoneId,
        key: key,
        recipientId: pc.identity.id,
      );
      expect(
        (await pc.fileReceiver.handleOffer(transfer.offer)).statusCode,
        200,
      );
      await pumpEventQueue();
      return transfer;
    }

    final first = await offer();
    expect(pc.activity.active.single.deviceName, 'Phone');
    await pc.cancelTransfer(first.transferId);
    await pumpEventQueue();
    expect(pc.activity.active, isEmpty);
    expect(pc.activity.entries.first.status, ActivityStatus.cancelled);
    expect(
      (await pc.fileReceiver.handleChunk(
        first.transferId,
        0,
        first.chunks[0],
      )).statusCode,
      410,
    );

    // Pausing the device ends what it was sending.
    await offer();
    await pc.setDevicePaused(phoneId, true);
    await pumpEventQueue();
    expect(pc.activity.active, isEmpty);
  });

  test(
    'what one device got is listed at once, while another does not answer',
    () async {
      await pair();
      const tabletId = '550e8400-e29b-41d4-a716-446655440000';
      await phone.pairedStore.addDevice(
        PairedDevice(id: tabletId, name: 'Tablet', host: '10.0.0.3'),
        SecretKey(List.filled(32, 5)),
      );
      final asleep = Completer<void>();
      lan.hanging['10.0.0.3'] = asleep.future;

      final sending = lan.from(phoneHost, () => phone.sendClip(clip('hello')));
      await pumpEventQueue(times: 200);
      expect(phone.activity.entries.single.deviceId, pc.identity.id);
      expect(phone.activity.entries.single.status, ActivityStatus.done);

      asleep.complete();
      final summary = await sending;
      expect(
        summary.message,
        'Sent to PC. Not sent to Tablet. It could not be reached.',
      );
      expect(phone.activity.entries, hasLength(2));
    },
  );

  test('unpairing forgets the device and what was exchanged with it', () async {
    await pair();
    await phone.sendClip(clip('hello'));
    await phone.unpairDevice(pc.identity.id);
    expect(phone.pairedStore.devices, isEmpty);
    expect(phone.activity.entries, isEmpty);
    expect(phone.activity.timesFor(pc.identity.id).isEmpty, isTrue);
  });

  test('the list and the last times are still there after a restart', () async {
    await pair();
    await phone.sendClip(clip('hello'));
    await pumpEventQueue();

    // The PC was started last, so the current preferences are its own.
    final restarted = AppState(serverPort: 0, now: () => now);
    addTearDown(restarted.dispose);
    await restarted.init(await SharedPreferences.getInstance());
    expect(restarted.identity.id, pc.identity.id);
    expect(restarted.activity.entries.single.deviceName, 'Phone');
    final times = restarted.activity.timesFor(phone.identity.id);
    expect((times.lastReceivedAt, times.lastSeenAt), (now, now));
  });

  test('the name other devices see can be changed and is kept', () async {
    await phone.renameThisDevice('  Ada\u202Es phone ');
    expect(phone.identity.name, 'Adas phone');
    await pair();
    expect(pc.pairedStore.devices.single.name, 'Adas phone');
    await phone.renameThisDevice('');
    expect(
      phone.identity.name,
      Platform.environment['COMPUTERNAME'] ?? 'Android Device',
    );
  });

  test(
    'a ping, clip or file request from an unpaired device changes nothing',
    () async {
      final stranger = SecretKey(List<int>.filled(32, 1));
      final response = await postSealed(
        lan,
        phoneHost,
        '/v1/clip',
        clip('x').toJson(),
        purpose: EnvelopePurpose.clip,
        peerId: '550e8400-e29b-41d4-a716-446655440000',
        recipientId: phone.identity.id,
        key: stranger,
      );
      expect(response.statusCode, 401);
      expect(phone.activity.entries, isEmpty);
      expect(phone.links.recentHosts(now), isEmpty);
    },
  );
}

/// A file is being written, so that receiving takes a moment to stop.
class _SlowToStop extends Fake implements FileReceiver {
  _SlowToStop(this._stopped);

  final Future<void> _stopped;

  @override
  Future<void> stopReceiving({String? transferId, String? fromDeviceId}) =>
      _stopped;
}
