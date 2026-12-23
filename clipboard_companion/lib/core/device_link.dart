import 'models.dart';

/// What the two directions of a paired link look like right now.
enum DeviceLinkState {
  /// We reach it (valid pong) and it reaches us (recent authenticated request).
  twoWay,

  /// We reach it, but it has not checked in with us lately.
  sendOnly,

  /// It reaches us, but our pings to it get no valid pong.
  receiveOnly,
  offline,
}

/// How one clip send to one device ended.
enum ClipDeliveryOutcome {
  delivered,

  /// 401: the other device has this one paused, or no longer paired.
  refused,
  needsUpdate,
  clockOutOfSync,
  unreachable;

  String? get failureMessage => switch (this) {
    ClipDeliveryOutcome.delivered => null,
    ClipDeliveryOutcome.refused =>
      'refused (paused or unpaired on that device)',
    ClipDeliveryOutcome.needsUpdate => 'that device needs an update',
    ClipDeliveryOutcome.clockOutOfSync => 'clocks are out of sync',
    ClipDeliveryOutcome.unreachable => 'could not reach it',
  };
}

DeviceLinkState deviceLinkState({
  required bool outbound,
  required bool inbound,
}) {
  if (outbound) {
    return inbound ? DeviceLinkState.twoWay : DeviceLinkState.sendOnly;
  }
  return inbound ? DeviceLinkState.receiveOnly : DeviceLinkState.offline;
}

/// The address a request came from, in a form worth pinging back: IPv4-mapped IPv6
/// is unwrapped, and link-local IPv6 (useless without its interface scope) and
/// loopback are dropped.
String? nominableHost(String remoteHost) {
  var host = remoteHost.trim();
  if (host.toLowerCase().startsWith('::ffff:')) host = host.substring(7);
  if (host.isEmpty ||
      host.toLowerCase().startsWith('fe80') ||
      host == '::1' ||
      host.startsWith('127.')) {
    return null;
  }
  return host;
}

/// The last clip sent to and received from one paired device this session.
class DeviceClipActivity {
  final DateTime? lastSentAt;

  /// How the last send ended; null until a clip was sent this session.
  final ClipDeliveryOutcome? lastSendOutcome;
  final DateTime? lastReceivedAt;

  const DeviceClipActivity({
    this.lastSentAt,
    this.lastSendOutcome,
    this.lastReceivedAt,
  });
}

/// Remembers when, and from which address, each paired device last authenticated
/// to this one, and how the last clip exchange with it went. In-memory only.
class DeviceLinkTracker {
  /// A device counts as reaching us while its last authenticated request is this
  /// recent (three missed 5 s pings).
  static const inboundFreshness = Duration(seconds: 15);

  /// How long the address a device last contacted us from is worth pinging.
  static const inboundHostLifetime = Duration(seconds: 60);

  final Map<String, ({String? host, DateTime at})> _lastInbound = {};
  final Map<String, DeviceClipActivity> _activity = {};

  /// Records an authenticated request (an answered ping or an accepted clip).
  void noteContact(
    String deviceId,
    String remoteHost, {
    required bool isClip,
    DateTime? now,
  }) {
    final id = canonicalDeviceId(deviceId);
    final at = now ?? DateTime.now();
    _lastInbound[id] = (host: nominableHost(remoteHost), at: at);
    if (isClip) {
      final previous = _activity[id];
      _activity[id] = DeviceClipActivity(
        lastSentAt: previous?.lastSentAt,
        lastSendOutcome: previous?.lastSendOutcome,
        lastReceivedAt: at,
      );
    }
  }

  /// Canonical ids of devices heard from within [inboundFreshness].
  Set<String> hearingFrom({DateTime? now}) {
    final at = now ?? DateTime.now();
    return {
      for (final entry in _lastInbound.entries)
        if (at.difference(entry.value.at) <= inboundFreshness) entry.key,
    };
  }

  /// Addresses devices contacted us from within [inboundHostLifetime]. They only
  /// nominate a host to ping; a pong still has to prove it.
  Map<String, String> recentHosts({DateTime? now}) {
    final at = now ?? DateTime.now();
    return {
      for (final entry in _lastInbound.entries)
        if (entry.value.host case final host?
            when at.difference(entry.value.at) <= inboundHostLifetime)
          entry.key: host,
    };
  }

  void recordOutcomes(
    Map<String, ClipDeliveryOutcome> outcomes, {
    DateTime? now,
  }) {
    final at = now ?? DateTime.now();
    outcomes.forEach((deviceId, outcome) {
      final id = canonicalDeviceId(deviceId);
      _activity[id] = DeviceClipActivity(
        lastSentAt: at,
        lastSendOutcome: outcome,
        lastReceivedAt: _activity[id]?.lastReceivedAt,
      );
    });
  }

  DeviceClipActivity? activityFor(String deviceId) =>
      _activity[canonicalDeviceId(deviceId)];

  /// Forgets devices that are no longer paired.
  void retain(Set<String> pairedIds) {
    _lastInbound.removeWhere((id, _) => !pairedIds.contains(id));
    _activity.removeWhere((id, _) => !pairedIds.contains(id));
  }
}
