import 'package:clipboard_companion/core/app_state.dart';
import 'package:clipboard_companion/core/device_link.dart';
import 'package:clipboard_companion/core/liveness_ping.dart';
import 'package:clipboard_companion/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const id = '6dfa617f-028a-41af-a8af-b4f371e62fff';

  test('a link is two-way only with a pong and a recent contact', () {
    expect(
      deviceLinkState(outbound: true, inbound: true),
      DeviceLinkState.twoWay,
    );
    expect(
      deviceLinkState(outbound: true, inbound: false),
      DeviceLinkState.sendOnly,
    );
    expect(
      deviceLinkState(outbound: false, inbound: true),
      DeviceLinkState.receiveOnly,
    );
    expect(
      deviceLinkState(outbound: false, inbound: false),
      DeviceLinkState.offline,
    );
  });

  test('link-local and loopback sources are not nominated', () {
    expect(nominableHost('192.168.0.9'), '192.168.0.9');
    expect(nominableHost('::ffff:192.168.0.9'), '192.168.0.9');
    expect(nominableHost('fe80::1c2f'), isNull);
    expect(nominableHost('127.0.0.1'), isNull);
    expect(nominableHost(''), isNull);
  });

  test('a contact is heard for 15 s and its address nominated for 60 s', () {
    final tracker = DeviceLinkTracker();
    final now = DateTime(2026, 12, 20, 9);
    tracker.noteContact(id.toUpperCase(), '10.0.0.44', isClip: true, now: now);

    expect(tracker.hearingFrom(now: now), {id});
    expect(tracker.recentHosts(now: now), {id: '10.0.0.44'});
    expect(tracker.activityFor(id)?.lastReceivedAt, now);

    final later = now.add(const Duration(seconds: 16));
    expect(tracker.hearingFrom(now: later), isEmpty);
    expect(tracker.recentHosts(now: later), {id: '10.0.0.44'});
    expect(
      tracker.recentHosts(now: now.add(const Duration(seconds: 61))),
      isEmpty,
    );

    tracker.retain({});
    expect(tracker.activityFor(id), isNull);
  });

  test('a send outcome keeps the last received time', () {
    final tracker = DeviceLinkTracker();
    final received = DateTime(2026, 12, 20, 9);
    final sent = received.add(const Duration(minutes: 1));
    tracker.noteContact(id, '10.0.0.44', isClip: true, now: received);
    tracker.recordOutcomes({id: ClipDeliveryOutcome.refused}, now: sent);

    final activity = tracker.activityFor(id)!;
    expect(activity.lastSentAt, sent);
    expect(activity.lastSendOutcome?.failureMessage, contains('paused'));
    expect(activity.lastReceivedAt, received);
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
