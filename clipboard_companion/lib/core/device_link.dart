import 'models.dart';

/// How one clip send to one device ended.
enum ClipDeliveryOutcome {
  delivered,

  /// 401: the other device has this one paused, or no longer paired.
  refused,
  needsUpdate,
  clockOutOfSync,

  /// It answered, but could not take the clip: unreadable, or an error there.
  rejected,

  /// More than a request may hold, so it was not even sent.
  tooLarge,
  unreachable;

  /// Why it did not arrive; null when it did.
  String? get failureMessage => switch (this) {
    ClipDeliveryOutcome.delivered => null,
    ClipDeliveryOutcome.refused =>
      'Sync is paused there, or it is no longer paired with this device.',
    ClipDeliveryOutcome.needsUpdate => 'ClipboardSS needs an update there.',
    ClipDeliveryOutcome.clockOutOfSync => 'The clocks are out of sync.',
    ClipDeliveryOutcome.rejected => 'It could not be saved there.',
    ClipDeliveryOutcome.tooLarge =>
      'The clip is too large. Send it as a file instead.',
    ClipDeliveryOutcome.unreachable => 'It could not be reached.',
  };
}

/// What the Devices page says about one paired device.
enum DeviceStatus {
  paused,
  needsUpdate,
  clockOutOfSync,

  /// We reach it and it reaches us.
  connected,

  /// We reach it, but it has not checked in with us.
  sendOnly,

  /// It reaches us, but we cannot reach it.
  receiveOnly,
  checking,

  /// It answers, but was unpaired there.
  needsPairing,
  offline;

  String get label => switch (this) {
    paused => 'Paused',
    needsUpdate => 'Needs update',
    clockOutOfSync => 'Clock out of sync',
    connected => 'Connected',
    sendOnly => 'Send only',
    receiveOnly => 'Receive only',
    checking => 'Checking…',
    needsPairing => 'Needs pairing',
    offline => 'Offline',
  };

  /// Whether the user can do something about it.
  bool get isWarning => switch (this) {
    needsUpdate ||
    clockOutOfSync ||
    needsPairing ||
    sendOnly ||
    receiveOnly => true,
    paused || connected || checking || offline => false,
  };

  /// What it means and what to do; null when the label says it all.
  String? advice(String name) => switch (this) {
    paused => 'Nothing is sent or received until you resume.',
    needsUpdate => 'Update ClipboardSS on $name to sync with it.',
    clockOutOfSync => 'Set the date and time to automatic on both devices.',
    sendOnly =>
      'You can send to $name, but it has not checked in here. Open ClipboardSS on $name.',
    receiveOnly =>
      '$name can send here, but this device cannot reach it. Check for a firewall or VPN on $name.',
    needsPairing =>
      '$name is no longer paired with this device. Unpair it here, then pair them again.',
    connected || checking || offline => null,
  };
}

DeviceStatus deviceStatus({
  required bool paused,
  required bool needsUpdate,
  required bool clockOutOfSync,

  /// It answers our pings.
  required bool reachable,

  /// It contacted us within [DeviceLinkTracker.inboundFreshness].
  required bool heard,

  /// There is no final answer yet.
  required bool checking,

  /// It refused our last ping. Anyone could say so, so it only explains an offline
  /// device.
  required bool notPaired,
}) {
  if (paused) return DeviceStatus.paused;
  if (needsUpdate) return DeviceStatus.needsUpdate;
  if (clockOutOfSync) return DeviceStatus.clockOutOfSync;
  if (reachable && heard) return DeviceStatus.connected;
  if (checking) return DeviceStatus.checking;
  if (reachable) return DeviceStatus.sendOnly;
  if (heard) return DeviceStatus.receiveOnly;
  return notPaired ? DeviceStatus.needsPairing : DeviceStatus.offline;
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

/// Follows both directions of the link to each paired device: which ones answer
/// our pings, which ones contact us, and since when both work. In-memory only.
class DeviceLinkTracker {
  /// A device counts as reaching us while its last authenticated request is this
  /// recent (three missed 5 s pings).
  static const inboundFreshness = Duration(seconds: 15);

  /// How long the address a device last contacted us from is worth pinging.
  static const inboundHostLifetime = Duration(seconds: 60);

  /// Checks in a row a device must miss before it stops counting as reachable:
  /// one lost packet must not make it look offline.
  static const missesBeforeUnreachable = 2;

  final Map<String, DateTime> _lastContact = {};
  final Map<String, ({String host, DateTime at})> _lastHost = {};
  final Map<String, _Outbound> _outbound = {};
  final Map<String, DateTime> _connectedSince = {};
  Set<String> _heard = const {};
  int _checks = 0;

  /// Records an authenticated request (an answered ping, or an accepted clip or
  /// file). A source address that is no use to us keeps the last useful one.
  void noteContact(String deviceId, String remoteHost, DateTime now) {
    final id = canonicalDeviceId(deviceId);
    _lastContact[id] = now;
    final host = nominableHost(remoteHost);
    if (host != null) _lastHost[id] = (host: host, at: now);
  }

  /// Addresses devices contacted us from within [inboundHostLifetime]. They only
  /// nominate a host to ping; a pong still has to prove it.
  Map<String, String> recentHosts(DateTime now) => {
    for (final entry in _lastHost.entries)
      if (now.difference(entry.value.at) <= inboundHostLifetime)
        entry.key: entry.value.host,
  };

  /// Numbers a check that is about to start, for [noteCheck].
  int beginCheck() => ++_checks;

  /// Records whether [deviceId] answered the check numbered [check]. A miss older
  /// than what is already known is ignored: checks overlap, and a slow one must not
  /// undo a newer one. An answer always counts, since a slow check looks in more
  /// places. With [definite], one miss is enough.
  void noteCheck(
    String deviceId, {
    required int check,
    required bool answered,
    required DateTime now,
    bool definite = false,
  }) {
    final id = canonicalDeviceId(deviceId);
    final known = _outbound[id];
    final isOlder = known != null && known.check > check;
    if (answered) {
      _outbound[id] = _Outbound(
        isOlder ? known.check : check,
        reachableSince: known?.reachableSince ?? now,
      );
      return;
    }
    if (isOlder) return;
    final misses = (known?.misses ?? 0) + 1;
    final stillReachable = !definite && misses < missesBeforeUnreachable;
    _outbound[id] = _Outbound(
      check,
      reachableSince: stillReachable ? known?.reachableSince : null,
      misses: misses,
      missingSince: known?.missingSince ?? now,
    );
  }

  bool isReachable(String deviceId) =>
      _outbound[canonicalDeviceId(deviceId)]?.reachableSince != null;

  Set<String> get reachableIds => {
    for (final entry in _outbound.entries)
      if (entry.value.reachableSince != null) entry.key,
  };

  /// Whether a device reaches us.
  bool isHeard(String deviceId) => _heard.contains(canonicalDeviceId(deviceId));

  /// While a device is unreachable, only a contact made since it stopped answering
  /// says that it still reaches us. One that left the network checked in just
  /// before that.
  bool _isHeardAt(String id, DateTime lastContact, DateTime now) {
    final outbound = _outbound[id];
    final missingSince = outbound?.reachableSince == null
        ? outbound?.missingSince
        : null;
    return now.difference(lastContact) <= inboundFreshness &&
        (missingSince == null || lastContact.isAfter(missingSince));
  }

  /// Whether it is too early to call the link one-way or down: the first check
  /// has not ended, or the device answered it only just now and has had no time
  /// to check in itself.
  bool isSettling(String deviceId, DateTime now) {
    final outbound = _outbound[canonicalDeviceId(deviceId)];
    if (outbound == null) return true;
    final since = outbound.reachableSince;
    return since != null && now.difference(since) < inboundFreshness;
  }

  /// When both directions last started working; null while they do not.
  DateTime? connectedSince(String deviceId) =>
      _connectedSince[canonicalDeviceId(deviceId)];

  /// Brings the time-based state up to [now]. Returns whether it changed.
  bool refresh(DateTime now) {
    final heard = {
      for (final entry in _lastContact.entries)
        if (_isHeardAt(entry.key, entry.value, now)) entry.key,
    };
    final both = heard.intersection(reachableIds);
    final changed =
        heard.length != _heard.length ||
        !heard.containsAll(_heard) ||
        both.length != _connectedSince.length ||
        !both.containsAll(_connectedSince.keys);
    _heard = heard;
    _connectedSince.removeWhere((id, _) => !both.contains(id));
    for (final id in both) {
      _connectedSince.putIfAbsent(id, () => now);
    }
    return changed;
  }

  /// Forgets what is known about the way to [deviceId], so that it is checked
  /// afresh.
  void forgetCheck(String deviceId) {
    final id = canonicalDeviceId(deviceId);
    _outbound.remove(id);
    _connectedSince.remove(id);
  }

  /// Forgets every link, for when checks stop (sync paused, app in the background).
  void reset() {
    _outbound.clear();
    _connectedSince.clear();
    _lastContact.clear();
    _heard = const {};
  }

  /// Forgets devices that are no longer paired.
  void retain(Set<String> pairedIds) {
    _lastContact.removeWhere((id, _) => !pairedIds.contains(id));
    _lastHost.removeWhere((id, _) => !pairedIds.contains(id));
    _outbound.removeWhere((id, _) => !pairedIds.contains(id));
    _connectedSince.removeWhere((id, _) => !pairedIds.contains(id));
    _heard = _heard.intersection(pairedIds);
  }
}

class _Outbound {
  /// The check this comes from.
  final int check;
  final DateTime? reachableSince;
  final int misses;

  /// When the first of these misses was noted.
  final DateTime? missingSince;
  const _Outbound(
    this.check, {
    this.reachableSince,
    this.misses = 0,
    this.missingSince,
  });
}
