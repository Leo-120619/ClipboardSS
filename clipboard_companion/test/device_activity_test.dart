import 'dart:convert';

import 'package:clipboard_companion/core/device_activity.dart';
import 'package:flutter_test/flutter_test.dart';

/// The same cases are in DeviceActivityTests.swift and DeviceActivityTests.cs.
void main() {
  const mac = '6dfa617f-028a-41af-a8af-b4f371e62fff';
  const pc = '550e8400-e29b-41d4-a716-446655440000';
  final start = DateTime(2026, 12, 20, 9);

  DeviceActivity entry(
    String id, {
    String deviceId = mac,
    ActivityDirection direction = ActivityDirection.sent,
    ActivityKind kind = ActivityKind.text,
    ActivityStatus status = ActivityStatus.done,
    DateTime? at,
    String? detail,
    String? fileName,
  }) => DeviceActivity(
    id: id,
    deviceId: deviceId,
    deviceName: 'Mac',
    direction: direction,
    kind: kind,
    startedAt: at ?? start,
    finishedAt: status == ActivityStatus.inProgress ? null : at ?? start,
    status: status,
    detail: detail,
    fileName: fileName,
  );

  test('lists the newest first and keeps the last 50 for 7 days', () {
    final log = DeviceActivityLog();
    log.add(entry('running', status: ActivityStatus.inProgress));
    for (var i = 0; i < 60; i++) {
      log.add(entry('$i', at: start.add(Duration(minutes: i))));
    }
    expect(log.entries.first.id, '59');
    expect(log.entries, hasLength(DeviceActivityLog.maxEntries));
    // A transfer that is still running is never dropped.
    expect(log['running'], isNotNull);

    log.prune(start.add(const Duration(days: 7, minutes: 58)));
    expect(log.entries.map((e) => e.id), ['59', '58', 'running']);
  });

  test('a finished entry cannot be reopened by late progress', () {
    final log = DeviceActivityLog();
    log.add(entry('a', status: ActivityStatus.inProgress));
    expect(log.update('a', (e) => e.copyWith(progress: .5)), isTrue);
    expect(log.active.single.progress, .5);
    expect(
      log.update(
        'a',
        (e) => e.copyWith(status: ActivityStatus.cancelled, finishedAt: start),
      ),
      isTrue,
    );
    expect(log.update('a', (e) => e.copyWith(progress: .6)), isFalse);
    expect(log.entries.single.status, ActivityStatus.cancelled);
    expect(log.active, isEmpty);
  });

  test('knows when each device was last sent to and received from', () {
    final log = DeviceActivityLog();
    DateTime at(int minutes) => start.add(Duration(minutes: minutes));
    log.add(entry('1', at: at(1)));
    log.add(entry('2', direction: ActivityDirection.received, at: at(2)));
    log.add(
      entry('3', status: ActivityStatus.failed, at: at(3), detail: 'Why.'),
    );
    log.add(entry('4', deviceId: pc, at: at(4)));
    log.add(entry('5', status: ActivityStatus.cancelled, at: at(5)));

    final times = log.timesFor(mac.toUpperCase());
    expect(times.lastSentAt, at(1));
    expect(times.lastReceivedAt, at(2));
    expect((times.lastFailedAt, times.lastFailure), (at(3), 'Why.'));
    expect(log.timesFor(pc).lastSentAt, at(4));

    // A send that goes through settles the earlier failure.
    log.add(entry('6', at: at(6)));
    expect(log.timesFor(mac).lastFailedAt, isNull);
    expect(log.timesFor(mac).lastSentAt, at(6));
  });

  // "Offline · last seen 12:20" next to "Sent 2:10" would make no sense.
  test('a device that took or sent something was seen then', () {
    DateTime at(int minutes) => start.add(Duration(minutes: minutes));
    final log = DeviceActivityLog()
      ..noteSeen(mac, at(1))
      ..add(entry('sent', at: at(5)));
    expect(log.timesFor(mac).lastSeenAt, at(5));
    log.add(
      entry('received', direction: ActivityDirection.received, at: at(6)),
    );
    expect(log.timesFor(mac).lastSeenAt, at(6));
    // Nobody answered these.
    log.add(entry('failed', status: ActivityStatus.failed, at: at(7)));
    log.add(
      entry('unconfirmed', status: ActivityStatus.unconfirmed, at: at(8)),
    );
    expect(log.timesFor(mac).lastSeenAt, at(6));
    // One that ended before the device was last seen changes nothing.
    log.noteSeen(mac, at(10));
    log.add(entry('earlier', at: at(9)));
    expect(log.timesFor(mac).lastSeenAt, at(10));
  });

  test('clearing the list keeps the times and what is still running', () {
    final log = DeviceActivityLog();
    log.add(entry('done'));
    log.add(entry('running', status: ActivityStatus.inProgress));
    log.clearFinished();
    expect(log.entries.map((e) => e.id), ['running']);
    expect(log.timesFor(mac).lastSentAt, start);
  });

  test('survives a restart, without what was still running', () {
    final log = DeviceActivityLog();
    log.add(
      entry(
        'file',
        kind: ActivityKind.file,
        fileName: 'a.pdf',
        status: ActivityStatus.failed,
        detail: 'Why.',
      ),
    );
    log.add(entry('running', status: ActivityStatus.inProgress));
    log.noteSeen(pc, start);

    final restored = DeviceActivityLog()
      ..restore(jsonDecode(jsonEncode(log.toJson())), start);
    final file = restored.entries.single;
    expect((file.title, file.detail, file.time), ('a.pdf', 'Why.', start));
    expect(restored.timesFor(mac).lastFailure, 'Why.');
    expect(restored.timesFor(pc).lastSeenAt, start);
  });

  test('skips saved entries it cannot read', () {
    final log = DeviceActivityLog()..add(entry('good'));
    final json = log.toJson();
    (json['entries'] as List).insert(0, {'id': 'bad', 'status': 'unheard of'});
    json['devices'] = {mac: 7};
    final restored = DeviceActivityLog()..restore(json, start);
    expect(restored.entries.map((e) => e.id), ['good']);
    restored.restore('nonsense', start);
    expect(restored.entries, isEmpty);
  });

  test('forgets unpaired devices', () {
    final log = DeviceActivityLog()
      ..add(entry('1'))
      ..add(entry('2', deviceId: pc))
      ..retain({pc});
    expect(log.entries.map((e) => e.id), ['2']);
    expect(log.timesFor(mac).isEmpty, isTrue);
  });
}
