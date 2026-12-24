import 'models.dart';
import 'safe_name.dart';

enum ActivityDirection { sent, received }

enum ActivityKind { text, image, file }

enum ActivityStatus {
  inProgress,
  done,

  /// Sent, but the receiver did not confirm in time; it may still have saved
  /// the file.
  unconfirmed,
  failed,
  cancelled,
}

const unconfirmedSendMessage =
    'The other device did not confirm in time. Check whether the file arrived there.';

/// One clip or file sent to, or received from, one paired device. Records what
/// happened and when, never the content of a clip.
class DeviceActivity {
  final String id;
  final String deviceId;
  final String deviceName;
  final ActivityDirection direction;
  final ActivityKind kind;

  /// Null for clips.
  final String? fileName;
  final int? byteCount;
  final DateTime startedAt;

  /// Null while a file is still being sent or received.
  final DateTime? finishedAt;
  final ActivityStatus status;

  /// 0 to 1.
  final double progress;

  /// Why it did not go through, in words for the user.
  final String? detail;

  /// Where a received file was saved, when that is a place the user can open.
  final String? savedPath;

  DeviceActivity({
    required this.id,
    required String deviceId,
    required this.deviceName,
    required this.direction,
    required this.kind,
    required this.startedAt,
    this.fileName,
    this.byteCount,
    this.finishedAt,
    this.status = ActivityStatus.inProgress,
    this.progress = 0,
    this.detail,
    this.savedPath,
  }) : deviceId = canonicalDeviceId(deviceId);

  bool get isActive => status == ActivityStatus.inProgress;
  bool get isSent => direction == ActivityDirection.sent;

  /// When it ended, or started if it is still running.
  DateTime get time => finishedAt ?? startedAt;

  /// "Text", "Image" or the file's name.
  String get title => switch (kind) {
    ActivityKind.text => 'Text',
    ActivityKind.image => 'Image',
    ActivityKind.file => fileName ?? 'File',
  };

  DeviceActivity copyWith({
    DateTime? finishedAt,
    ActivityStatus? status,
    double? progress,
    String? detail,
    String? savedPath,
  }) => DeviceActivity(
    id: id,
    deviceId: deviceId,
    deviceName: deviceName,
    direction: direction,
    kind: kind,
    startedAt: startedAt,
    fileName: fileName,
    byteCount: byteCount,
    finishedAt: finishedAt ?? this.finishedAt,
    status: status ?? this.status,
    progress: progress ?? this.progress,
    detail: detail ?? this.detail,
    savedPath: savedPath ?? this.savedPath,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'deviceId': deviceId,
    'deviceName': deviceName,
    'direction': direction.name,
    'kind': kind.name,
    if (fileName != null) 'fileName': fileName,
    if (byteCount != null) 'byteCount': byteCount,
    'startedAt': startedAt.toUtc().toIso8601String(),
    if (finishedAt != null) 'finishedAt': finishedAt!.toUtc().toIso8601String(),
    'status': status.name,
    if (detail != null) 'detail': detail,
    if (savedPath != null) 'savedPath': savedPath,
  };

  factory DeviceActivity.fromJson(Map<String, dynamic> json) => DeviceActivity(
    id: json['id'] as String,
    deviceId: json['deviceId'] as String,
    deviceName: SafeName.device(json['deviceName'] as String),
    direction: ActivityDirection.values.byName(json['direction'] as String),
    kind: ActivityKind.values.byName(json['kind'] as String),
    fileName: json['fileName'] as String?,
    byteCount: json['byteCount'] as int?,
    startedAt: DateTime.parse(json['startedAt'] as String).toLocal(),
    finishedAt: switch (json['finishedAt']) {
      final String at => DateTime.parse(at).toLocal(),
      _ => null,
    },
    status: ActivityStatus.values.byName(json['status'] as String),
    progress: 1,
    detail: json['detail'] as String?,
    savedPath: json['savedPath'] as String?,
  );
}

/// When one paired device was last heard from, and last sent to or received from.
class DeviceTimes {
  final DateTime? lastSeenAt;
  final DateTime? lastSentAt;
  final DateTime? lastReceivedAt;

  /// When and why the last send failed; null once a later one goes through.
  final DateTime? lastFailedAt;
  final String? lastFailure;

  const DeviceTimes({
    this.lastSeenAt,
    this.lastSentAt,
    this.lastReceivedAt,
    this.lastFailedAt,
    this.lastFailure,
  });

  /// Nothing was sent or received, not even in vain.
  bool get isEmpty =>
      lastSentAt == null && lastReceivedAt == null && lastFailedAt == null;

  DeviceTimes seen(DateTime at) => DeviceTimes(
    lastSeenAt: at,
    lastSentAt: lastSentAt,
    lastReceivedAt: lastReceivedAt,
    lastFailedAt: lastFailedAt,
    lastFailure: lastFailure,
  );

  DeviceTimes sent(DateTime at) => DeviceTimes(
    lastSeenAt: lastSeenAt,
    lastSentAt: at,
    lastReceivedAt: lastReceivedAt,
  );

  DeviceTimes failed(DateTime at, String? why) => DeviceTimes(
    lastSeenAt: lastSeenAt,
    lastSentAt: lastSentAt,
    lastReceivedAt: lastReceivedAt,
    lastFailedAt: at,
    lastFailure: why,
  );

  DeviceTimes received(DateTime at) => DeviceTimes(
    lastSeenAt: lastSeenAt,
    lastSentAt: lastSentAt,
    lastReceivedAt: at,
    lastFailedAt: lastFailedAt,
    lastFailure: lastFailure,
  );

  Map<String, dynamic> toJson() => {
    if (lastSeenAt != null) 'lastSeenAt': _iso(lastSeenAt!),
    if (lastSentAt != null) 'lastSentAt': _iso(lastSentAt!),
    if (lastReceivedAt != null) 'lastReceivedAt': _iso(lastReceivedAt!),
    if (lastFailedAt != null) 'lastFailedAt': _iso(lastFailedAt!),
    if (lastFailure != null) 'lastFailure': lastFailure,
  };

  factory DeviceTimes.fromJson(Map<String, dynamic> json) => DeviceTimes(
    lastSeenAt: _date(json['lastSeenAt']),
    lastSentAt: _date(json['lastSentAt']),
    lastReceivedAt: _date(json['lastReceivedAt']),
    lastFailedAt: _date(json['lastFailedAt']),
    lastFailure: json['lastFailure'] as String?,
  );

  static String _iso(DateTime time) => time.toUtc().toIso8601String();
  static DateTime? _date(Object? value) =>
      value is String ? DateTime.parse(value).toLocal() : null;
}

/// What was sent and received lately, newest first, plus the last times per
/// device. Kept short: [maxEntries] entries for [retention], like clips.
class DeviceActivityLog {
  static const maxEntries = 50;
  static const retention = Duration(days: 7);

  final List<DeviceActivity> _entries = [];
  final Map<String, DeviceTimes> _times = {};

  List<DeviceActivity> get entries => List.unmodifiable(_entries);

  Iterable<DeviceActivity> get active => _entries.where((e) => e.isActive);

  DeviceActivity? operator [](String id) =>
      _entries.where((e) => e.id == id).firstOrNull;

  DeviceTimes timesFor(String deviceId) =>
      _times[canonicalDeviceId(deviceId)] ?? const DeviceTimes();

  void add(DeviceActivity entry) {
    _entries.removeWhere((e) => e.id == entry.id);
    _entries.insert(0, entry);
    if (!entry.isActive) _record(entry);
    prune(entry.startedAt);
  }

  /// Changes a running entry. A finished one stays as it is, so progress that
  /// arrives late cannot reopen it. Returns whether anything changed.
  bool update(String id, DeviceActivity Function(DeviceActivity entry) change) {
    final index = _entries.indexWhere((e) => e.id == id);
    if (index == -1 || !_entries[index].isActive) return false;
    final next = change(_entries[index]);
    _entries[index] = next;
    if (!next.isActive) _record(next);
    return true;
  }

  void noteSeen(String deviceId, DateTime at) {
    final id = canonicalDeviceId(deviceId);
    _times[id] = timesFor(id).seen(at);
  }

  void _record(DeviceActivity entry) {
    final times = timesFor(entry.deviceId);
    final next = switch ((entry.direction, entry.status)) {
      (
        ActivityDirection.sent,
        ActivityStatus.done || ActivityStatus.unconfirmed,
      ) =>
        times.sent(entry.time),
      (ActivityDirection.sent, ActivityStatus.failed) => times.failed(
        entry.time,
        entry.detail,
      ),
      (ActivityDirection.received, ActivityStatus.done) => times.received(
        entry.time,
      ),
      _ => times,
    };
    // It answered, so it was there: "last seen" must not be older than what
    // was exchanged.
    final isNews =
        entry.status == ActivityStatus.done &&
        !(times.lastSeenAt?.isAfter(entry.time) ?? false);
    _times[entry.deviceId] = isNews ? next.seen(entry.time) : next;
  }

  /// Drops entries that are too old or too many; running ones always stay.
  void prune(DateTime now) {
    final cutoff = now.subtract(retention);
    _entries.removeWhere((e) => !e.isActive && e.time.isBefore(cutoff));
    for (var i = _entries.length - 1; _entries.length > maxEntries; i--) {
      if (i < 0) break;
      if (!_entries[i].isActive) _entries.removeAt(i);
    }
  }

  void clearFinished() => _entries.removeWhere((e) => !e.isActive);

  /// Forgets everything about devices that are no longer paired.
  void retain(Set<String> pairedIds) {
    _entries.removeWhere((e) => !pairedIds.contains(e.deviceId));
    _times.removeWhere((id, _) => !pairedIds.contains(id));
  }

  Map<String, dynamic> toJson() => {
    'entries': [
      for (final entry in _entries)
        if (!entry.isActive) entry.toJson(),
    ],
    'devices': {
      for (final MapEntry(:key, :value) in _times.entries) key: value.toJson(),
    },
  };

  /// Restores a saved log. Anything unreadable is skipped: it is only history.
  void restore(Object? json, DateTime now) {
    _entries.clear();
    _times.clear();
    if (json is! Map<String, dynamic>) return;
    if (json['entries'] case final List<dynamic> entries) {
      for (final entry in entries) {
        try {
          final restored = DeviceActivity.fromJson(
            entry as Map<String, dynamic>,
          );
          if (!restored.isActive) _entries.add(restored);
        } catch (_) {
          continue;
        }
      }
    }
    if (json['devices'] case final Map<String, dynamic> devices) {
      devices.forEach((id, times) {
        try {
          _times[canonicalDeviceId(id)] = DeviceTimes.fromJson(
            times as Map<String, dynamic>,
          );
        } catch (_) {
          // Skipped.
        }
      });
    }
    prune(now);
  }
}

/// Cancellation flag polled by `FileSender.sendFile(isCancelled:)`.
class TransferCancelToken {
  bool cancelled = false;
  void cancel() => cancelled = true;
}
