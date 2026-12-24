import 'package:clipboard_companion/core/app_state.dart';
import 'package:clipboard_companion/core/device_link.dart';
import 'package:clipboard_companion/core/liveness_ping.dart';
import 'package:clipboard_companion/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

/// The status and tracker cases are the same in DeviceLinkTests.swift and
/// DeviceLinkTests.cs.
void main() {
  const id = '6dfa617f-028a-41af-a8af-b4f371e62fff';
  final start = DateTime(2026, 12, 20, 9);
  DateTime at(int seconds) => start.add(Duration(seconds: seconds));

  group('status', () {
    DeviceStatus status({
      bool paused = false,
      bool needsUpdate = false,
      bool clockOutOfSync = false,
      bool reachable = false,
      bool heard = false,
      bool checking = false,
      bool notPaired = false,
    }) => deviceStatus(
      paused: paused,
      needsUpdate: needsUpdate,
      clockOutOfSync: clockOutOfSync,
      reachable: reachable,
      heard: heard,
      checking: checking,
      notPaired: notPaired,
    );

    test('is connected only when both directions work', () {
      expect(status(reachable: true, heard: true), DeviceStatus.connected);
      expect(status(reachable: true), DeviceStatus.sendOnly);
      expect(status(heard: true), DeviceStatus.receiveOnly);
      expect(status(), DeviceStatus.offline);
    });

    test('says it is checking instead of guessing', () {
      expect(status(checking: true), DeviceStatus.checking);
      expect(status(checking: true, reachable: true), DeviceStatus.checking);
      expect(status(checking: true, heard: true), DeviceStatus.checking);
      expect(
        status(checking: true, reachable: true, heard: true),
        DeviceStatus.connected,
      );
    });

    test('names what stops syncing before the state of the link', () {
      expect(
        status(paused: true, needsUpdate: true, reachable: true, heard: true),
        DeviceStatus.paused,
      );
      expect(
        status(needsUpdate: true, clockOutOfSync: true),
        DeviceStatus.needsUpdate,
      );
      expect(
        status(clockOutOfSync: true, heard: true),
        DeviceStatus.clockOutOfSync,
      );
    });

    test('a refusal only explains why a device is offline', () {
      expect(status(notPaired: true), DeviceStatus.needsPairing);
      expect(status(notPaired: true, paused: true), DeviceStatus.paused);
      expect(status(notPaired: true, checking: true), DeviceStatus.checking);
      // Anyone can send a refusal; what the device itself sent with our key says
      // otherwise.
      expect(status(notPaired: true, heard: true), DeviceStatus.receiveOnly);
      expect(status(notPaired: true, reachable: true), DeviceStatus.sendOnly);
    });

    test('explains every state the user can do something about', () {
      for (final status in DeviceStatus.values) {
        if (status.isWarning) expect(status.advice('Mac'), isNotNull);
      }
      expect(DeviceStatus.needsUpdate.advice('Mac'), contains('on Mac'));
    });
  });

  test('link-local and loopback sources are not nominated', () {
    expect(nominableHost('192.168.0.9'), '192.168.0.9');
    expect(nominableHost('::ffff:192.168.0.9'), '192.168.0.9');
    expect(nominableHost('fe80::1c2f'), isNull);
    expect(nominableHost('127.0.0.1'), isNull);
    expect(nominableHost(''), isNull);
  });

  group('tracker', () {
    late DeviceLinkTracker tracker;
    setUp(() => tracker = DeviceLinkTracker());
    void check(int seconds, {required bool answered, bool definite = false}) =>
        tracker.noteCheck(
          id,
          check: tracker.beginCheck(),
          answered: answered,
          definite: definite,
          now: at(seconds),
        );

    test('a contact is heard for 15 s and its address nominated for 60 s', () {
      tracker.noteContact(id.toUpperCase(), '10.0.0.44', at(0));
      expect(tracker.refresh(at(0)), isTrue);
      expect(tracker.isHeard(id), isTrue);
      expect(tracker.refresh(at(15)), isFalse);

      expect(tracker.refresh(at(16)), isTrue);
      expect(tracker.isHeard(id), isFalse);
      expect(tracker.recentHosts(at(60)), {id: '10.0.0.44'});
      expect(tracker.recentHosts(at(61)), isEmpty);
    });

    test('a contact without a usable address keeps the last good one', () {
      tracker.noteContact(id, '10.0.0.44', at(0));
      tracker.noteContact(id, 'fe80::1c2f', at(5));
      expect(tracker.recentHosts(at(5)), {id: '10.0.0.44'});
    });

    test('one missed check does not make a device unreachable, two do', () {
      check(0, answered: true);
      check(5, answered: false);
      expect(tracker.isReachable(id), isTrue);
      check(10, answered: true);
      check(15, answered: false);
      expect(tracker.isReachable(id), isTrue);
      check(20, answered: false);
      expect(tracker.isReachable(id), isFalse);
    });

    test('a device that left is not said to still reach this one', () {
      check(0, answered: true);
      tracker.noteContact(id, '10.0.0.44', at(4));
      check(5, answered: false);
      tracker.refresh(at(5));
      expect(tracker.isHeard(id), isTrue, reason: 'one lost packet');
      check(10, answered: false);
      tracker.refresh(at(10));
      expect(tracker.isHeard(id), isFalse);

      // It does reach this one: something is in the way in the other direction.
      tracker.noteContact(id, '10.0.0.44', at(11));
      tracker.refresh(at(11));
      expect(tracker.isHeard(id), isTrue);
      check(15, answered: false);
      tracker.refresh(at(15));
      expect(tracker.isHeard(id), isTrue);
    });

    test('a definite miss counts at once', () {
      check(0, answered: true);
      check(5, answered: false, definite: true);
      expect(tracker.isReachable(id), isFalse);
    });

    test('a slow check cannot undo a newer one', () {
      final slow = tracker.beginCheck();
      check(1, answered: true);
      tracker.noteCheck(
        id,
        check: slow,
        answered: false,
        definite: true,
        now: at(2),
      );
      expect(tracker.isReachable(id), isTrue);
    });

    test('a slow check that finds the device counts', () {
      final slow = tracker.beginCheck();
      final next = tracker.beginCheck();
      check(1, answered: false, definite: true);
      tracker.noteCheck(id, check: slow, answered: true, now: at(2));
      expect(tracker.isReachable(id), isTrue);
      tracker.noteCheck(
        id,
        check: next,
        answered: false,
        definite: true,
        now: at(3),
      );
      expect(tracker.isReachable(id), isTrue);
    });

    test('knows since when both directions work', () {
      check(0, answered: true);
      tracker.refresh(at(0));
      expect(tracker.connectedSince(id), isNull);

      tracker.noteContact(id, '10.0.0.44', at(3));
      tracker.refresh(at(3));
      check(5, answered: true);
      tracker.refresh(at(5));
      expect(tracker.connectedSince(id), at(3));

      tracker.refresh(at(30));
      expect(tracker.connectedSince(id), isNull);
    });

    test('gives a device time to check in before calling it one-way', () {
      expect(tracker.isSettling(id, at(0)), isTrue);
      check(0, answered: true);
      expect(tracker.isSettling(id, at(14)), isTrue);
      expect(tracker.isSettling(id, at(15)), isFalse);
      check(16, answered: false, definite: true);
      expect(tracker.isSettling(id, at(16)), isFalse);
    });

    test('forgets unpaired devices', () {
      tracker.noteContact(id, '10.0.0.44', at(0));
      check(0, answered: true);
      tracker.refresh(at(0));
      tracker.retain({});
      expect(tracker.isHeard(id), isFalse);
      expect(tracker.reachableIds, isEmpty);
      expect(tracker.recentHosts(at(0)), isEmpty);
      expect(tracker.connectedSince(id), isNull);
    });
  });

  test(
    'the address a device contacted us from is pinged first; a pong there moves the stored host',
    () async {
      final device = PairedDevice(id: id, name: 'Mac', host: '10.0.0.9');
      expect(candidateHosts(device, const [], recentHost: '10.0.0.44'), [
        '10.0.0.44',
        '10.0.0.9',
      ]);
      expect(candidateHosts(device, const [], recentHost: '10.0.0.9'), [
        '10.0.0.9',
      ]);

      final report = await computeDeviceLiveness(
        devices: [device],
        mdnsPeers: const [],
        recentHosts: const {id: '10.0.0.44'},
        ping: (_, host) async =>
            host == '10.0.0.44' ? PingOutcome.alive : PingOutcome.unverified,
      );
      expect(report.verifiedHosts, {id: '10.0.0.44'});
      expect(hostUpdates([device], report), {id: '10.0.0.44'});
    },
  );

  test('an inbound address alone never makes a device online', () async {
    final report = await computeDeviceLiveness(
      devices: [PairedDevice(id: id, name: 'Mac', host: '10.0.0.9')],
      mdnsPeers: const [],
      recentHosts: const {id: '10.0.0.44'},
      ping: (_, _) async => PingOutcome.unverified,
    );
    expect(report.onlineIds, isEmpty);
  });
}
