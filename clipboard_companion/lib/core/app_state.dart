import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:uuid/uuid.dart';
import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'models.dart';
import 'paired_device_store.dart';
import 'peer_browser.dart';
import 'replay_guard.dart';
import 'pairing_coordinator.dart';
import 'clip_order.dart';
import 'clip_server.dart';
import 'clip_sender.dart';
import 'file_receiver.dart';
import 'file_sender.dart';
import 'incoming_share.dart';
import 'android_downloads.dart';
import 'subnet_sweeper.dart';
import 'device_activity.dart';
import 'device_link.dart';
import 'liveness_ping.dart';
import 'received_file_notifications.dart';
import 'safe_name.dart';

class AsyncOperationQueue {
  Future<void> _tail = Future<void>.value();

  Future<void> run(Future<void> Function() operation) {
    final result = _tail.then((_) => operation());
    _tail = result.catchError((_) {});
    return result;
  }
}

/// Lets a flow that backgrounded the app (a system file picker) wait until
/// the resume that follows has restarted networking and re-probed devices:
/// pausing clears liveness, so nothing looks reachable until then.
class ResumeGate {
  Completer<void>? _pending;

  void paused() => _pending ??= Completer<void>();

  Future<void> resumed(Future<void> Function() probe) async {
    final pending = _pending;
    try {
      await probe();
    } finally {
      if (identical(_pending, pending)) _pending = null;
      if (pending != null && !pending.isCompleted) pending.complete();
    }
  }

  /// Completes once the resume after the last pause has finished (at once
  /// when nothing is paused), or after [timeout].
  Future<void> settled({Duration timeout = const Duration(seconds: 5)}) {
    final pending = _pending;
    if (pending == null) return Future<void>.value();
    return pending.future.timeout(timeout, onTimeout: () {});
  }
}

Peer? resolveVerifiedPeer({
  required PairedDevice device,
  required bool online,
  required List<Peer> mdnsPeers,
  Set<String> outdatedDeviceIds = const {},
}) {
  if (!device.connected || !online) return null;
  // Never the mDNS-claimed address: only a pong moves the stored host.
  final host = device.host;
  if (host == null || host.isEmpty) return null;
  return storedHostPeer(device, host, outdatedDeviceIds);
}

/// A peer at the device's stored host (the last host that answered a valid pong),
/// carrying an older protocol version when it is in [outdatedDeviceIds].
Peer storedHostPeer(
  PairedDevice device,
  String host,
  Set<String> outdatedDeviceIds,
) {
  final canonical = canonicalDeviceId(device.id);
  return Peer(
    id: canonical,
    name: device.name,
    host: host,
    port: SubnetSweeper.fixedPort,
    protocolVersion: outdatedDeviceIds.contains(canonical)
        ? 1
        : wireProtocolVersion,
  );
}

/// True when a paired device advertises an older wire protocol (via mDNS, or as
/// recorded in [outdatedDeviceIds]): it is listed, but nothing is sent to it.
///
/// An unauthenticated mDNS `v < 2` counts only for devices that have not proved v2
/// with a valid pong ([verifiedOnlineIds]), so a LAN impostor cannot block a live
/// device.
bool deviceNeedsUpdate({
  required String deviceId,
  required List<Peer> mdnsPeers,
  required Set<String> outdatedDeviceIds,
  Set<String> verifiedOnlineIds = const {},
}) {
  final canonical = canonicalDeviceId(deviceId);
  return outdatedDeviceIds.contains(canonical) ||
      (!verifiedOnlineIds.contains(canonical) &&
          mdnsPeers.any(
            (peer) =>
                canonicalDeviceId(peer.id) == canonical && peer.needsUpdate,
          ));
}

List<Peer> composeSendTargets(
  List<Peer> mdnsPeers,
  List<PairedDevice> pairedDevices, {
  Set<String> outdatedDeviceIds = const {},
  Set<String> verifiedOnlineIds = const {},
}) {
  final byId = <String, Peer>{};
  final pairedIds = {
    for (final device in pairedDevices) canonicalDeviceId(device.id),
  };
  // Unpaired mDNS peers only count as visible; the sender has no key for them.
  for (final peer in mdnsPeers) {
    if (!pairedIds.contains(canonicalDeviceId(peer.id))) byId[peer.id] = peer;
  }
  // Paired devices go to their stored (ping-verified) host, never an mDNS-claimed
  // one. An older mDNS `v` keeps them from being sent to, unless a pong proved v2.
  final outdated = {
    ...outdatedDeviceIds,
    for (final peer in mdnsPeers)
      if (peer.needsUpdate &&
          !verifiedOnlineIds.contains(canonicalDeviceId(peer.id)))
        canonicalDeviceId(peer.id),
  };
  for (final device in pairedDevices.where((device) => device.connected)) {
    final host = device.host;
    if (host != null && host.isNotEmpty) {
      byId[device.id] = storedHostPeer(device, host, outdated);
    }
  }
  return byId.values.toList();
}

/// Outcome of pinging paired devices: who answered a valid pong, and where.
class LivenessReport {
  /// Canonical ids of devices that answered a valid pong, keyed to the host that
  /// answered.
  final Map<String, String> verifiedHosts = {};

  /// Canonical ids of devices that answered 426 and no valid pong.
  final Set<String> upgradeRequired = {};

  /// Canonical ids of devices that answered `400 stale` (clock out of sync) and no
  /// valid pong.
  final Set<String> clockSkew = {};

  /// Canonical ids of devices that answered that they have no pairing with us, and no
  /// valid pong.
  final Set<String> notPaired = {};

  Set<String> get onlineIds => verifiedHosts.keys.toSet();

  void merge(LivenessReport other) {
    other.verifiedHosts.forEach(
      (id, host) => verifiedHosts.putIfAbsent(id, () => host),
    );
    upgradeRequired
      ..addAll(other.upgradeRequired)
      ..removeAll(verifiedHosts.keys);
    clockSkew
      ..addAll(other.clockSkew)
      ..removeAll(verifiedHosts.keys);
    notPaired
      ..addAll(other.notPaired)
      ..removeAll(verifiedHosts.keys);
  }
}

/// Pings one paired device at one host.
typedef DevicePing =
    Future<PingOutcome> Function(PairedDevice device, String host);

/// Hosts to ping for a device: the address it last contacted us from
/// ([recentHost]), its current mDNS address(es), then the stored one.
List<String> candidateHosts(
  PairedDevice device,
  List<Peer> mdnsPeers, {
  String? recentHost,
}) {
  final id = canonicalDeviceId(device.id);
  final hosts = <String>[
    if (recentHost != null && recentHost.isNotEmpty) recentHost,
  ];
  for (final peer in mdnsPeers) {
    if (canonicalDeviceId(peer.id) == id && !hosts.contains(peer.host)) {
      hosts.add(peer.host);
    }
  }
  final host = device.host;
  if (host != null && host.isNotEmpty && !hosts.contains(host)) {
    hosts.add(host);
  }
  return hosts;
}

/// Pings [hosts] in order and stops at the first valid pong. A ping that throws
/// (for example a secure-storage read of the pair key) is no evidence for this
/// device and never fails the other devices' checks.
Future<LivenessReport> verifyDevice(
  PairedDevice device,
  List<String> hosts,
  DevicePing ping,
) async {
  final id = canonicalDeviceId(device.id);
  final report = LivenessReport();
  for (final host in hosts) {
    PingOutcome outcome;
    try {
      outcome = await ping(device, host);
    } catch (_) {
      outcome = PingOutcome.unverified;
    }
    switch (outcome) {
      case PingOutcome.alive:
        // Whatever another host said in its name does not matter then.
        return LivenessReport()..verifiedHosts[id] = host;
      case PingOutcome.upgradeRequired:
        report.upgradeRequired.add(id);
      case PingOutcome.clockSkew:
        report.clockSkew.add(id);
      case PingOutcome.notPaired:
        report.notPaired.add(id);
      case PingOutcome.unverified:
        break;
    }
  }
  return report;
}

/// Resolves which paired devices are reachable right now, and where. mDNS and the
/// stored address only nominate hosts; a device is online only at a host that
/// answered a valid pong (see [LivenessPing]). Independent of
/// [PairedDevice.connected], which is a local pause switch rather than a statement
/// about reachability.
Future<LivenessReport> computeDeviceLiveness({
  required List<PairedDevice> devices,
  required List<Peer> mdnsPeers,
  required DevicePing ping,
  Map<String, String> recentHosts = const {},
}) async {
  final report = LivenessReport();
  final partials = await Future.wait(
    devices.map(
      (device) => verifyDevice(
        device,
        candidateHosts(
          device,
          mdnsPeers,
          recentHost: recentHosts[canonicalDeviceId(device.id)],
        ),
        ping,
      ),
    ),
  );
  for (final partial in partials) {
    report.merge(partial);
  }
  return report;
}

/// Stored-host changes a report calls for: devices whose pong came from a host
/// other than the one stored.
Map<String, String> hostUpdates(
  List<PairedDevice> devices,
  LivenessReport report,
) => {
  for (final device in devices)
    if (report.verifiedHosts[canonicalDeviceId(device.id)] case final host?
        when host != device.host)
      canonicalDeviceId(device.id): host,
};

List<Peer> composeJoinCandidates(List<Peer> mdnsPeers, List<Peer> sweptPeers) {
  final seen = <String>{};
  final result = <Peer>[];
  for (final peer in [...mdnsPeers, ...sweptPeers]) {
    if (seen.add(peer.id)) {
      result.add(peer);
    }
  }
  return result;
}

/// Whether the incoming-share prompt should be presented for [batch] right now.
///
/// A batch is offered at most once: the prompt is driven from `build`, so a batch
/// that stays pending after being handled reopens the sheet on every rebuild and
/// traps the user in a loop they can only escape by killing the app.
bool shouldPromptForShareBatch({
  required IncomingShareBatch? batch,
  required bool isReady,
  required bool promptVisible,
  required Set<String> handledBatchIds,
}) =>
    batch != null &&
    isReady &&
    !promptVisible &&
    !handledBatchIds.contains(batch.id);

/// Outcome of sending one shared batch, so the UI can report partial failures.
class ShareSendResult {
  final int sent;
  final int failed;

  /// Why the last failed file was not sent.
  final String? reason;

  const ShareSendResult({
    required this.sent,
    required this.failed,
    this.reason,
  });

  int get total => sent + failed;
  bool get hasFailures => failed > 0;
}

class AppState extends ChangeNotifier {
  static const MethodChannel _permissionsChannel = MethodChannel(
    'clipboard_companion/permissions',
  );
  static const MethodChannel _shareChannel = MethodChannel(
    'clipboard_companion/incoming_share',
  );
  final AndroidDownloads _androidDownloads;
  late final ReceivedFileNotifications _receivedFileNotifications;
  final Set<String> _notifiedReceiveIds = <String>{};

  /// The port to listen on; tests run two apps side by side with 0.
  final int _serverPort;
  final DateTime Function() _now;

  AppState({
    AndroidDownloads? androidDownloads,
    ReceivedFileNotifications? receivedFileNotifications,
    @visibleForTesting this._serverPort = ClipServer.defaultPort,
    @visibleForTesting DateTime Function()? now,
  }) : _androidDownloads = androidDownloads ?? AndroidDownloads(),
       _now = now ?? DateTime.now {
    _receivedFileNotifications =
        receivedFileNotifications ??
        LocalReceivedFileNotifications(openMobileDownloads: openDownloads);
  }

  late DeviceIdentity identity;
  late PairedDeviceStore pairedStore;
  late PeerBrowser peerBrowser;
  late PeerAdvertiser peerAdvertiser;
  late PairingCoordinator pairingCoordinator;
  late ClipServer clipServer;
  late ClipSender clipSender;
  late FileSender fileSender;
  late FileReceiver fileReceiver;
  late SharedPreferences _prefs;
  bool _coreNetworkingStarted = false;
  bool _discoveryRunning = false;

  StreamSubscription<FileTransferReceiveEvent>? _transferSub;
  StreamSubscription<List<Peer>>? _peersSub;
  Timer? _transferGcTimer;
  Timer? _livenessTimer;
  http.Client? _livenessClient;
  final AsyncOperationQueue _networkTransitions = AsyncOperationQueue();
  final ResumeGate _resumeGate = ResumeGate();
  Future<void>? _startupLivenessProbe;

  /// Paired devices that answered a ping with 426 (or, found only by the reconnect
  /// sweep, advertised an older `v` on `/v1/id`). A valid pong clears the flag.
  final Set<String> outdatedDeviceIds = {};

  /// Paired devices whose last ping was refused as stale: their clock disagrees with
  /// ours. Shown as "Clock out of sync"; never makes a device online or moves its host.
  final Set<String> clockSkewDeviceIds = {};

  /// Canonical ids of paired devices that last answered that they have no pairing with
  /// this one.
  final Set<String> notPairedDeviceIds = {};

  /// Which paired devices answer us and which reach us, and since when.
  final DeviceLinkTracker links = DeviceLinkTracker();

  /// What was sent and received lately, saved across restarts.
  final DeviceActivityLog activity = DeviceActivityLog();

  /// The hash of the clip each device was sent or sent us last. Forgotten when its
  /// status changes: until then it may have copied something we were not told about.
  final Map<String, String> _lastClips = {};

  /// Devices the user is waiting on after "Check again" or "Resume".
  final Set<String> _checkingIds = {};

  /// Each device's status as last published, to notice when one changes.
  Map<String, DeviceStatus> _statuses = const {};

  /// Bumped when checks stop, so that a check still under way is ignored.
  int _livenessEpoch = 0;
  bool _livenessInFlight = false;

  /// Devices being pinged back right now because they contacted us while offline.
  final Set<String> _inboundProbes = {};

  /// One guard for every envelope endpoint, kept across network restarts, so a nonce
  /// is single-use for the whole process.
  final ReplayGuard _replayGuard = ReplayGuard();
  final Map<String, TransferCancelToken> _sendTokens = {};
  final Set<String> _consumedShareBatchIds = {};
  IncomingShareBatch? pendingShareBatch;

  static const _livenessInterval = Duration(seconds: 5);
  static const _clipsKey = 'saved_clips';
  static const _activityKey = 'device_activity';
  static const _deviceNameKey = 'device_name';
  static const _maxPersistedClipBytes = 4 * 1024 * 1024;

  /// The list keeps at most this many clips, and at most this much of them in
  /// memory (see [ClipPayload.characters]).
  static const maxClips = 500;
  static const maxClipCharacters = 64 * 1024 * 1024;
  List<ClipPayload> clips = [];

  /// Invoked after an incoming clip is stored. Desktop uses this to write
  /// the clip to the system clipboard. Not called for one that a newer clip overtook.
  void Function(ClipPayload payload)? onClipReceived;
  final _clipOrder = ClipOrder();

  String? get hostCode =>
      _coreNetworkingStarted ? pairingCoordinator.hostCode : null;

  DateTime? get hostCodeExpiry =>
      _coreNetworkingStarted ? pairingCoordinator.hostCodeExpiry : null;

  /// The number to compare while this device is the pairing target.
  PairingComparison? get hostComparison =>
      _coreNetworkingStarted ? pairingCoordinator.hostComparison : null;

  /// The number to compare while this device is the pairing initiator.
  PairingComparison? get joinComparison =>
      _coreNetworkingStarted ? pairingCoordinator.joinComparison : null;

  /// Devices found by the last "Scan network" (subnet sweep).
  List<Peer> sweptPeers = const [];
  bool scanInProgress = false;

  /// Devices the user can pick to pair with: discovered, not paired yet, and on v2.
  List<Peer> get pairingCandidates {
    if (!_coreNetworkingStarted) return const [];
    final paired = {
      for (final device in pairedStore.devices) canonicalDeviceId(device.id),
    };
    return composeJoinCandidates(peerBrowser.peers, sweptPeers)
        .where(
          (peer) =>
              !peer.needsUpdate && !paired.contains(canonicalDeviceId(peer.id)),
        )
        .toList();
  }

  bool isReady = false;
  bool isStartingSync = false;
  bool joinInProgress = false;
  bool syncPermissionDenied = false;
  String? startupError;
  String? lastError;

  Future<void> init(SharedPreferences prefs) async {
    _prefs = prefs;
    await _receivedFileNotifications.initialize();
    // 1. Setup identity
    String? id = prefs.getString('device_id');
    if (id == null) {
      id = const Uuid().v4();
      await prefs.setString('device_id', id);
    }
    identity = DeviceIdentity(
      id: id,
      name: prefs.getString(_deviceNameKey) ?? _defaultDeviceName,
    );

    // 2. Setup stores
    pairedStore = PairedDeviceStore(prefs);
    await pairedStore.quarantineIfCorrupt();
    if (pairedStore.quarantinedKey != null) {
      // One-time notice: the unreadable list was moved aside, so this shows once.
      lastError =
          'Saved paired devices could not be read and were reset. Pair your devices again.';
    }
    try {
      await pairedStore.migrateLegacyKeys();
    } catch (e) {
      // Keys stay in prefs and getKey retries the move on next use.
      debugPrint('Pair key migration deferred: ${e.runtimeType}');
    }
    _loadClips();
    _loadActivity();
    if (Platform.isAndroid || Platform.isIOS) {
      _shareChannel.setMethodCallHandler(_handleShareMethod);
      final initial = await _shareChannel.invokeMapMethod<Object?, Object?>(
        'getInitialShare',
      );
      if (initial != null) stageIncomingShare(initial);
    }
    notifyListeners();
  }

  Future<Object?> _handleShareMethod(MethodCall call) async {
    if (call.method == 'incomingShare' && call.arguments is Map) {
      stageIncomingShare(Map<Object?, Object?>.from(call.arguments as Map));
    }
    return null;
  }

  @visibleForTesting
  void stageIncomingShare(Map<Object?, Object?> value) {
    final batch = IncomingShareBatch.fromMap(value);
    if (batch.attachments.isEmpty ||
        _consumedShareBatchIds.contains(batch.id) ||
        pendingShareBatch?.id == batch.id) {
      return;
    }
    final replaced = pendingShareBatch;
    pendingShareBatch = batch;
    if (replaced != null) unawaited(_completeShare(replaced));
    notifyListeners();
  }

  /// Marks [batch] as dealt with and lets the platform delete its copied files.
  Future<void> _completeShare(IncomingShareBatch batch) async {
    _consumedShareBatchIds.add(batch.id);
    await _shareChannel.invokeMethod<void>('completeShare', {'id': batch.id});
  }

  Future<void> dismissPendingShare() async {
    final batch = pendingShareBatch;
    if (batch == null) return;
    pendingShareBatch = null;
    notifyListeners();
    await _completeShare(batch);
  }

  /// Sends every attachment of the pending batch.
  ///
  /// The batch stops being pending at once, whether or not the sends work: a
  /// share that arrives meanwhile is a new one, failures are listed in
  /// [activity], and a handled batch left pending would reopen the share prompt.
  Future<ShareSendResult?> sendPendingShareTo(String deviceId) async {
    final batch = pendingShareBatch;
    if (batch == null) return null;
    pendingShareBatch = null;
    notifyListeners();
    try {
      return await sendFilesTo([
        for (final attachment in batch.attachments) attachment.file,
      ], deviceId);
    } finally {
      await _completeShare(batch);
    }
  }

  /// Files go to a device one after another; a second batch waits for the first.
  final Map<String, AsyncOperationQueue> _sendQueues = {};

  Future<ShareSendResult> sendFilesTo(List<File> files, String deviceId) async {
    var failed = 0;
    String? reason;
    final queue = _sendQueues[canonicalDeviceId(deviceId)] ??=
        AsyncOperationQueue();
    await queue.run(() async {
      for (final file in files) {
        final failure = await sendFileTo(file, deviceId);
        if (failure == null) continue;
        failed++;
        reason = failure;
      }
    });
    return ShareSendResult(
      sent: files.length - failed,
      failed: failed,
      reason: reason,
    );
  }

  Future<void> startSyncServices() =>
      _enqueueNetworkTransition(_startSyncServices);

  Future<void> _startSyncServices() async {
    if (isReady || isStartingSync) return;

    isStartingSync = true;
    syncPermissionDenied = false;
    startupError = null;
    notifyListeners();

    try {
      final hasPermission = await _requestSyncPermission();
      if (!hasPermission) {
        syncPermissionDenied = true;
        return;
      }

      await _startCoreNetworking();
      isReady = true;
    } catch (e) {
      startupError = e.toString();
    } finally {
      isStartingSync = false;
      notifyListeners();
    }
  }

  Future<void> retrySyncServices() => startSyncServices();

  Future<void> _enqueueNetworkTransition(Future<void> Function() operation) =>
      _networkTransitions.run(operation);

  Future<bool> _requestSyncPermission() async {
    if (!Platform.isAndroid) return true;

    try {
      return await _permissionsChannel.invokeMethod<bool>(
            'requestNearbyWifiPermission',
          ) ??
          false;
    } on MissingPluginException {
      return true;
    }
  }

  Future<void> _startCoreNetworking() async {
    if (!_coreNetworkingStarted) {
      final nextPeerBrowser = PeerBrowser();
      final nextPeerAdvertiser = PeerAdvertiser();
      final nextPairingCoordinator = PairingCoordinator(
        identity: identity,
        pairedStore: pairedStore,
      );
      final nextClipSender = ClipSender(
        identity: identity,
        pairedStore: pairedStore,
      );
      final nextFileSender = FileSender(
        identity: identity,
        pairedStore: pairedStore,
      );

      final tempDir = await getTemporaryDirectory();
      final transfersDir = Directory('${tempDir.path}/Transfers');
      final destinationDir = Platform.isAndroid
          ? transfersDir
          : await _resolveDestinationDir();
      final nextFileReceiver = FileReceiver(
        pairedStore: pairedStore,
        localDeviceId: identity.id,
        transfersDirectory: transfersDir,
        destinationProvider: () => destinationDir,
        publish: Platform.isAndroid ? _publishToDownloads : null,
        replayGuard: _replayGuard,
      );

      final nextClipServer = ClipServer(
        identity: identity,
        pairingCoordinator: nextPairingCoordinator,
        pairedStore: pairedStore,
        onClipReceived: _receiveClip,
        fileReceiver: nextFileReceiver,
        replayGuard: _replayGuard,
        port: _serverPort,
      );

      try {
        await nextClipServer.start();
      } catch (_) {
        await nextFileReceiver.dispose();
        rethrow;
      }

      nextClipServer.onAuthenticatedContact = _noteAuthenticatedContact;

      peerBrowser = nextPeerBrowser;
      peerAdvertiser = nextPeerAdvertiser;
      pairingCoordinator = nextPairingCoordinator;
      clipSender = nextClipSender;
      fileSender = nextFileSender;
      fileReceiver = nextFileReceiver;
      clipServer = nextClipServer;
      _transferSub = fileReceiver.events.listen(handleReceiveEvent);
      // The pairing card shows the hosted code, the number to compare and the
      // devices to pair with; refresh it when any of them changes.
      pairingCoordinator.onHostingChanged = notifyListeners;
      pairingCoordinator.onPaired = _onPaired;
      _peersSub = peerBrowser.peersStream.listen((_) => notifyListeners());
      _transferGcTimer = Timer.periodic(
        const Duration(seconds: 30),
        (_) => fileReceiver.garbageCollect(),
      );
      _coreNetworkingStarted = true;
    } else {
      await clipServer.ensureAnswering();
    }

    await _startDiscovery();
  }

  Future<void> _startDiscovery() async {
    if (!_coreNetworkingStarted || _syncPaused) return;
    _startLivenessTimer();

    if (_discoveryRunning) return;
    try {
      await peerBrowser.start(identity);
      await peerAdvertiser.start(identity, clipServer.port);
    } catch (e) {
      // mDNS is best-effort (notably flaky on Windows). Paired devices are
      // still reachable via stored hosts and the subnet sweep fallback.
      debugPrint('mDNS discovery unavailable: $e');
    }
    _discoveryRunning = true;
  }

  /// Puts [clip] on top of the list, in place of the same content further down. The
  /// oldest ones make room for it.
  void _addClip(ClipPayload clip) {
    clips.removeWhere(
      (listed) =>
          listed.id == clip.id || listed.contentHash == clip.contentHash,
    );
    clips.insert(0, clip);
    var characters = clip.characters;
    for (var i = 1; i < clips.length; i++) {
      characters += clips[i].characters;
      if (i == maxClips || characters > maxClipCharacters) {
        clips.length = i;
        break;
      }
    }
    unawaited(_saveClips());
  }

  void _receiveClip(
    ClipPayload payload,
    String sourceDeviceId,
    DateTime sentAt,
  ) {
    final now = _now();
    // It is new here, however long ago it was copied there.
    _addClip(payload.copyWith(createdAt: now));
    _lastClips[canonicalDeviceId(sourceDeviceId)] = payload.contentHash;
    activity.add(
      _clipActivity(
        payload,
        sourceDeviceId,
        ActivityDirection.received,
        now,
        status: ActivityStatus.done,
      ),
    );
    unawaited(_saveActivity());
    notifyListeners();
    if (_clipOrder.isNewest(deviceId: sourceDeviceId, sentAt: sentAt)) {
      onClipReceived?.call(payload);
    }
  }

  /// The device paired last since the app started; "Add device" waits for it.
  PairedDevice? lastPaired;

  void _onPaired(PairedDevice device) {
    lastPaired = device;
    // What was known about it came from an earlier pairing.
    links.forgetCheck(device.id);
    outdatedDeviceIds.remove(device.id);
    clockSkewDeviceIds.remove(device.id);
    notPairedDeviceIds.remove(device.id);
    notifyListeners();
    unawaited(checkDevice(device.id));
  }

  String startHosting() {
    final code = pairingCoordinator.startHosting();
    notifyListeners();
    return code;
  }

  void stopHosting() {
    pairingCoordinator.stopHosting();
    notifyListeners();
  }

  /// Sweeps the local subnet for devices mDNS missed, so the user can pick one.
  Future<void> scanForDevices() async {
    if (scanInProgress) return;
    scanInProgress = true;
    notifyListeners();
    try {
      sweptPeers = await SubnetSweeper.sweep();
    } finally {
      scanInProgress = false;
      notifyListeners();
    }
  }

  /// Starts pairing with the one device the user selected. On success both
  /// screens show a number; the user then calls [confirmJoin] or [cancelJoin].
  Future<void> joinWithCode(String code, Peer peer) async {
    final normalizedCode = code.trim();
    if (!RegExp(r'^\d{6}$').hasMatch(normalizedCode)) {
      lastError = 'Enter a 6-digit pairing code.';
      notifyListeners();
      return;
    }

    joinInProgress = true;
    lastError = null;
    notifyListeners();
    try {
      await pairingCoordinator.startPairing(peer, normalizedCode);
    } on PairingCancelledException {
      // The user cancelled here; nothing to report.
    } catch (e) {
      lastError = joinErrorMessage(e);
    } finally {
      joinInProgress = false;
      notifyListeners();
    }
  }

  /// The user confirmed the numbers match on this device.
  Future<void> confirmJoin() async {
    joinInProgress = true;
    lastError = null;
    notifyListeners();
    try {
      await pairingCoordinator.confirmPairing();
    } on PairingCancelledException {
      // The user cancelled here; nothing to report.
    } catch (e) {
      lastError = joinErrorMessage(e);
    } finally {
      joinInProgress = false;
      notifyListeners();
    }
  }

  void cancelJoin() => unawaited(pairingCoordinator.cancelPairing());

  void confirmHostedPairing() => pairingCoordinator.confirmHostedPairing();

  void cancelHostedPairing() => pairingCoordinator.cancelHostedPairing();

  static const alreadyPairedMessage =
      'Remove the existing pairing on the other device first';

  static String joinErrorMessage(Object error) => switch (error) {
    PairingAlreadyPairedException() => alreadyPairedMessage,
    PairingWrongDeviceException() =>
      'A different device answered. Scan again, then choose the device from the list.',
    PairingTimedOutException() =>
      'The other device did not confirm in time. Show a new code and try again.',
    PairingNotAcceptedException() =>
      'The other device did not accept. Check the code, or show a new one, and try again.',
    _ =>
      'Could not reach that device. Make sure it is showing a code on the same Wi-Fi.',
  };

  Future<void> pauseSyncServices() {
    _resumeGate.paused();
    return _enqueueNetworkTransition(_pauseSyncServices);
  }

  Future<void> _pauseSyncServices() async {
    if (!_coreNetworkingStarted || !isReady) return;
    await _stopDiscovery();
    isReady = false;
    notifyListeners();
  }

  Future<void> _stopDiscovery() async {
    if (!_coreNetworkingStarted || !_discoveryRunning) return;
    _stopLivenessTimer();
    _discoveryRunning = false;
    try {
      await peerBrowser.stop();
      await peerAdvertiser.stop();
    } catch (e) {
      debugPrint('mDNS discovery did not stop cleanly: $e');
    }
  }

  static const syncPausedMessage = 'Sync is paused. Resume it to send.';

  bool _syncPaused = false;

  /// The user's own "Pause sync": until it is turned off, nothing is sent, and
  /// clips and files from other devices are refused. Unlike [pauseSyncServices],
  /// which only stops discovery while a phone has the app in the background.
  bool get isSyncPaused => _syncPaused;

  Future<void> setSyncPaused(bool paused) async {
    if (_syncPaused == paused) return;
    _syncPaused = paused;
    pairedStore.syncPaused = paused;
    notifyListeners();
    if (paused) await _endTransfers();
    // Ending the transfers takes a moment: sync may have been turned on again since.
    await _enqueueNetworkTransition(
      () => _syncPaused ? _stopDiscovery() : _startDiscovery(),
    );
    notifyListeners();
  }

  static final String _defaultDeviceName = Platform.isIOS
      ? 'iOS Device'
      : Platform.isWindows
      ? (Platform.environment['COMPUTERNAME'] ?? Platform.localHostname)
      : 'Android Device';

  /// Changes what other devices call this one. Devices that are already paired keep
  /// the name they saved. An empty [name] restores the default.
  Future<void> renameThisDevice(String name) async {
    final chosen = name.trim();
    if (chosen.isEmpty) {
      identity.name = _defaultDeviceName;
      await _prefs.remove(_deviceNameKey);
    } else {
      identity.name = SafeName.device(chosen);
      await _prefs.setString(_deviceNameKey, identity.name);
    }
    notifyListeners();
    await _enqueueNetworkTransition(() async {
      if (!_discoveryRunning) return;
      try {
        await peerAdvertiser.start(identity, clipServer.port);
      } catch (e) {
        debugPrint('mDNS advertisement did not restart: $e');
      }
    });
  }

  /// Stops the file transfers under way: all of them, or those with [deviceId].
  Future<void> _endTransfers({String? deviceId}) async {
    for (final entry in activity.active) {
      if (deviceId == null || entry.deviceId == canonicalDeviceId(deviceId)) {
        _sendTokens[entry.id]?.cancel();
      }
    }
    if (_coreNetworkingStarted) {
      await fileReceiver.stopReceiving(fromDeviceId: deviceId);
    }
  }

  PairedDevice? pairedDevice(String id) {
    final canonical = canonicalDeviceId(id);
    return pairedStore.devices
        .where((device) => canonicalDeviceId(device.id) == canonical)
        .firstOrNull;
  }

  /// Pauses or resumes one device: while paused, nothing is exchanged with it.
  Future<void> setDevicePaused(String id, bool paused) async {
    await pairedStore.setConnected(id, !paused);
    if (paused) {
      _publishStatuses(always: true);
      await _endTransfers(deviceId: id);
      return;
    }
    await checkDevice(id);
  }

  /// Looks for a device again now, everywhere it might be. Its status says
  /// "Checking…" meanwhile, and the outcome is its new status.
  Future<bool> checkDevice(String id) async {
    final canonical = canonicalDeviceId(id);
    if (!_checkingIds.add(canonical)) return links.isReachable(canonical);
    notifyListeners();
    try {
      return await reconnectDevice(canonical);
    } finally {
      _checkingIds.remove(canonical);
      notifyListeners();
    }
  }

  /// Removes a pairing and everything remembered about the device.
  Future<void> unpairDevice(String id) async {
    await _endTransfers(deviceId: id);
    await pairedStore.removeDevice(id);
    _forgetUnpaired();
    notifyListeners();
    await _saveActivity();
  }

  void _forgetUnpaired() {
    final paired = {
      for (final device in pairedStore.devices) canonicalDeviceId(device.id),
    };
    links.retain(paired);
    activity.retain(paired);
    outdatedDeviceIds.retainAll(paired);
    clockSkewDeviceIds.retainAll(paired);
    notPairedDeviceIds.retainAll(paired);
  }

  /// Every ClipboardSS device that answers on the subnet; replaced in tests.
  @visibleForTesting
  Future<List<Peer>> Function(http.Client client) sweepSubnet = (client) =>
      SubnetSweeper.sweep(client: client);

  /// Pings the device at its mDNS and stored addresses; failing that, sweeps the
  /// subnet for hosts claiming its id on `/v1/id` and pings those. Only a valid pong
  /// makes it online or moves its stored host.
  Future<bool> reconnectDevice(String id) async {
    if (!_coreNetworkingStarted) return false;
    final canonical = canonicalDeviceId(id);
    final device = pairedDevice(canonical);
    if (device == null || !device.connected) return false;

    final client = http.Client();
    final check = links.beginCheck();
    try {
      final ping = _devicePing(client);
      final hosts = candidateHosts(
        device,
        peerBrowser.peers,
        recentHost: links.recentHosts(_now())[canonical],
      );
      final report = await verifyDevice(device, hosts, ping);
      if (!report.verifiedHosts.containsKey(canonical)) {
        final claimed = (await sweepSubnet(
          client,
        )).where((peer) => canonicalDeviceId(peer.id) == canonical).toList();
        // Also at an address tried before: it has just answered there, so only that
        // ping was lost.
        report.merge(
          await verifyDevice(device, [
            for (final peer in claimed) peer.host,
          ], ping),
        );
        // A v1 peer cannot answer a ping; its advertised version is the only signal.
        if (!report.verifiedHosts.containsKey(canonical) &&
            claimed.any((peer) => peer.needsUpdate)) {
          report.upgradeRequired.add(canonical);
        }
      }

      await _applyLiveness(report, [device], check: check, definite: true);
      return report.verifiedHosts.containsKey(canonical);
    } finally {
      client.close();
    }
  }

  /// Pings one paired device at one host over `POST /v1/ping` on [client].
  DevicePing _devicePing(http.Client client) => (device, host) async {
    // A secure-storage read failure is no evidence; other devices proceed.
    final key = await pairedStore
        .getKey(device.id)
        .catchError((Object _) => null);
    if (key == null) return PingOutcome.unverified;
    final outcome = await LivenessPing.ping(
      deviceId: device.id,
      localDeviceId: identity.id,
      pairKey: key,
      post: (body) => SubnetSweeper.postPing(host, body, client: client),
    );
    if (outcome != PingOutcome.notPaired) return outcome;
    // The address may belong to another ClipboardSS device by now, which does not know
    // us either.
    final answering = await SubnetSweeper.probeHost(host, client: client);
    return answering != null &&
            canonicalDeviceId(answering.id) == canonicalDeviceId(device.id)
        ? outcome
        : PingOutcome.unverified;
  };

  /// The only place a paired device becomes reachable, has its stored host changed,
  /// or has its outdated flag changed, and only from ping results: `/v1/id` and mDNS
  /// nominate hosts but never prove identity. [check] is the number the check of
  /// [devices] was given when it started; with [definite], a device that did not
  /// answer is unreachable at once. Storage errors never escape, since the liveness
  /// timer calls this: they are left in [lastError].
  Future<void> _applyLiveness(
    LivenessReport report,
    List<PairedDevice> devices, {
    required int check,
    bool definite = false,
  }) async {
    for (final MapEntry(key: id, value: host) in hostUpdates(
      devices,
      report,
    ).entries) {
      try {
        await pairedStore.updateHost(id, host);
      } catch (e) {
        lastError = 'Could not save the device address: $e';
      }
    }

    final now = _now();
    final before = links.reachableIds;
    for (final device in devices) {
      final id = canonicalDeviceId(device.id);
      final answered = report.onlineIds.contains(id);
      links.noteCheck(
        id,
        check: check,
        answered: answered,
        now: now,
        definite: definite,
      );
      if (answered) activity.noteSeen(id, now);
      if (links.isReachable(id)) {
        outdatedDeviceIds.remove(id);
        clockSkewDeviceIds.remove(id);
        notPairedDeviceIds.remove(id);
        continue;
      }
      if (report.upgradeRequired.contains(id)) outdatedDeviceIds.add(id);
      report.clockSkew.contains(id)
          ? clockSkewDeviceIds.add(id)
          : clockSkewDeviceIds.remove(id);
      report.notPaired.contains(id)
          ? notPairedDeviceIds.add(id)
          : notPairedDeviceIds.remove(id);
    }
    // So that "Last seen" survives a restart.
    if (before.difference(links.reachableIds).isNotEmpty) {
      unawaited(_saveActivity());
    }
    _publishStatuses();
  }

  /// Recomputes every device's status and tells listeners when one changed, or
  /// [always].
  void _publishStatuses({bool always = false}) {
    links.refresh(_now());
    final next = {
      for (final device in pairedStore.devices) device.id: statusOf(device),
    };
    if (mapEquals(next, _statuses) && !always) return;
    _lastClips.removeWhere(
      (id, _) => !next.containsKey(id) || next[id] != _statuses[id],
    );
    _statuses = next;
    notifyListeners();
  }

  /// What the Devices page says about [device] right now.
  DeviceStatus statusOf(PairedDevice device) => deviceStatus(
    paused: _syncPaused || !device.connected,
    needsUpdate: isDeviceOutdated(device.id),
    clockOutOfSync: isDeviceClockSkewed(device.id),
    reachable: links.isReachable(device.id),
    heard: links.isHeard(device.id),
    checking:
        _checkingIds.contains(canonicalDeviceId(device.id)) ||
        links.isSettling(device.id, _now()),
    notPaired: notPairedDeviceIds.contains(canonicalDeviceId(device.id)),
  );

  /// Whether [id] advertises an older wire protocol (see [deviceNeedsUpdate]).
  bool isDeviceOutdated(String id) => deviceNeedsUpdate(
    deviceId: id,
    mdnsPeers: _coreNetworkingStarted ? peerBrowser.peers : const [],
    outdatedDeviceIds: outdatedDeviceIds,
    verifiedOnlineIds: links.reachableIds,
  );

  /// Whether [id]'s last ping was refused as stale (clocks out of sync).
  bool isDeviceClockSkewed(String id) =>
      clockSkewDeviceIds.contains(canonicalDeviceId(id));

  /// Why a device cannot be sent to right now, for reconnect and file-send errors.
  String unreachableMessage(String id) {
    if (isDeviceOutdated(id)) return updateOtherDeviceMessage;
    final name = pairedDevice(id)?.name ?? 'That device';
    if (isDeviceClockSkewed(id)) return clockOutOfSyncMessage([name]);
    if (notPairedDeviceIds.contains(canonicalDeviceId(id))) {
      return DeviceStatus.needsPairing.advice(name)!;
    }
    return 'Could not reach $name. Open ClipboardSS on it, on the same Wi-Fi.';
  }

  /// Checks every paired device with authenticated pings, concurrently on a shared
  /// client. A check that is still running when the next is due is left to finish.
  Future<void> refreshDeviceLiveness() async {
    if (!_coreNetworkingStarted || _livenessTimer == null) return;
    if (_livenessInFlight) return;
    _livenessInFlight = true;
    final epoch = _livenessEpoch;
    final check = links.beginCheck();
    final client = _livenessClient ??= http.Client();
    final devices = pairedStore.devices;
    try {
      final report = await computeDeviceLiveness(
        devices: devices,
        mdnsPeers: peerBrowser.peers,
        ping: _devicePing(client),
        recentHosts: links.recentHosts(_now()),
      );
      if (epoch != _livenessEpoch) return;
      await _applyLiveness(report, devices, check: check);
    } finally {
      if (epoch == _livenessEpoch) _livenessInFlight = false;
    }
  }

  /// A paired device just proved itself to us (a ping we answered, or a clip or file
  /// we accepted) from [remoteHost]. If we cannot reach it right now, ping it back at
  /// that address at once: its address may have changed since the one we stored.
  void _noteAuthenticatedContact(String deviceId, String remoteHost) {
    final canonical = canonicalDeviceId(deviceId);
    final now = _now();
    // First: right after pairing it may be faster than our own list of devices.
    links.noteContact(canonical, remoteHost, now);
    final device = pairedDevice(canonical);
    if (device == null) return;
    activity.noteSeen(canonical, now);
    _publishStatuses();

    if (links.isReachable(canonical) ||
        _livenessTimer == null ||
        !_inboundProbes.add(canonical)) {
      return;
    }
    final epoch = _livenessEpoch;
    final check = links.beginCheck();
    unawaited(() async {
      try {
        final client = _livenessClient ??= http.Client();
        final report = await verifyDevice(
          device,
          candidateHosts(
            device,
            peerBrowser.peers,
            recentHost: links.recentHosts(now)[canonical],
          ),
          _devicePing(client),
        );
        // Only a pong changes anything; a miss leaves the regular pass in charge.
        if (epoch == _livenessEpoch &&
            report.verifiedHosts.containsKey(canonical)) {
          await _applyLiveness(report, [device], check: check);
        }
      } catch (_) {
        // No evidence; the next liveness pass decides.
      } finally {
        _inboundProbes.remove(canonical);
      }
    }());
  }

  void _startLivenessTimer() {
    _livenessTimer?.cancel();
    _livenessTimer = Timer.periodic(
      _livenessInterval,
      (_) => unawaited(refreshDeviceLiveness()),
    );
    final probe = refreshDeviceLiveness();
    _startupLivenessProbe = probe;
    unawaited(probe);
  }

  void _stopLivenessTimer() {
    _livenessTimer?.cancel();
    _livenessTimer = null;
    _livenessClient?.close();
    _livenessClient = null;
    _livenessEpoch++;
    _livenessInFlight = false;
    links.reset();
    _statuses = const {};
    unawaited(_saveActivity());
    notifyListeners();
  }

  Future<void> resumeSyncServices() => _resumeGate.resumed(() async {
    await startSyncServices();
    await _startupLivenessProbe;
  });

  /// Completes once sync has started, or resumed, and asked every device whether it
  /// is there: until then none looks reachable.
  Future<void> whenResumeSettled() async {
    await _resumeGate.settled();
    await _startupLivenessProbe;
  }

  /// Whether a device can be sent to, for a share from another app. Such a share
  /// starts this app or brings it back, so the devices are asked first. One that was
  /// too slow to answer, or has a new address, is looked for before giving up.
  Future<bool> findReachableDevice() async {
    await whenResumeSettled();
    if (reachablePairedDevices.isNotEmpty || _syncPaused) {
      return reachablePairedDevices.isNotEmpty;
    }
    await Future.wait([
      for (final device in pairedStore.devices)
        if (device.connected) checkDevice(device.id),
    ]);
    return reachablePairedDevices.isNotEmpty;
  }

  /// Why [findReachableDevice] found none.
  String get noShareTargetMessage {
    if (pairedStore.devices.isEmpty) {
      return 'Add a device first, then share again.';
    }
    if (_syncPaused) return 'Sync is paused. Resume it, then share again.';
    if (pairedStore.devices.every((device) => !device.connected)) {
      return 'Your devices are paused. Resume one, then share again.';
    }
    return 'None of your devices could be reached. Open ClipboardSS on one, then share again.';
  }

  /// Adds a clip this device sends to the local history, unless it is already
  /// there (re-sending an existing clip).
  void recordOutgoingClip(ClipPayload clip) {
    if (clips.any((existing) => existing.id == clip.id)) return;
    _addClip(clip);
    notifyListeners();
  }

  /// Sends [clip] to every device that is not paused. With [automatic] (a copy
  /// picked up by the clipboard monitor), only to those that do not have it already:
  /// Windows reports the same copy again as it is pasted, or as the app it was made
  /// in quits. And a device that is simply off is not listed as a failure for every
  /// copy then.
  Future<ClipSendSummary> sendClip(
    ClipPayload clip, {
    bool automatic = false,
  }) async {
    if (!automatic || clips.firstOrNull?.contentHash != clip.contentHash) {
      recordOutgoingClip(clip);
    }
    if (_syncPaused) return const ClipSendSummary.paused();

    final startedAt = _now();
    final targets = [
      for (final peer in composeSendTargets(
        peerBrowser.peers,
        pairedStore.devices,
        outdatedDeviceIds: outdatedDeviceIds,
        verifiedOnlineIds: links.reachableIds,
      ))
        if (!automatic ||
            _lastClips[canonicalDeviceId(peer.id)] != clip.contentHash)
          peer,
    ];
    final ids = [for (final peer in targets) canonicalDeviceId(peer.id)];
    for (final id in ids) {
      _lastClips[id] = clip.contentHash;
    }
    final summary = await clipSender.broadcast(
      clip,
      targets,
      onDelivery: (deviceId, outcome) => _noteDelivery(
        clip,
        deviceId,
        outcome,
        startedAt: startedAt,
        automatic: automatic,
      ),
    );
    // Those that nothing was sent to, because their key could not be read.
    for (final id in ids) {
      if (!summary.outcomes.containsKey(id)) _forgetLastClip(id, clip);
    }
    return summary;
  }

  /// Copying the same again tries again where it did not arrive.
  void _forgetLastClip(String deviceId, ClipPayload clip) {
    if (_lastClips[deviceId] == clip.contentHash) _lastClips.remove(deviceId);
  }

  /// Records how sending [clip] to one device ended.
  void _noteDelivery(
    ClipPayload clip,
    String deviceId,
    ClipDeliveryOutcome outcome, {
    required DateTime startedAt,
    required bool automatic,
  }) {
    final delivered = outcome == ClipDeliveryOutcome.delivered;
    if (!delivered) _forgetLastClip(deviceId, clip);
    // Unpaired meanwhile: nothing is remembered about it any more.
    if (pairedDevice(deviceId) == null) return;
    final expectedMiss =
        automatic &&
        outcome == ClipDeliveryOutcome.unreachable &&
        !links.isReachable(deviceId) &&
        !links.isHeard(deviceId);
    if (expectedMiss) return;
    activity.add(
      _clipActivity(
        clip,
        deviceId,
        ActivityDirection.sent,
        startedAt,
        finishedAt: _now(),
        status: delivered ? ActivityStatus.done : ActivityStatus.failed,
        detail: outcome.failureMessage,
      ),
    );
    unawaited(_saveActivity());
    notifyListeners();
  }

  DeviceActivity _clipActivity(
    ClipPayload clip,
    String deviceId,
    ActivityDirection direction,
    DateTime startedAt, {
    required ActivityStatus status,
    DateTime? finishedAt,
    String? detail,
  }) => DeviceActivity(
    id: const Uuid().v4(),
    deviceId: deviceId,
    deviceName: pairedDevice(deviceId)?.name ?? '',
    direction: direction,
    kind: clip.type == ClipType.image ? ActivityKind.image : ActivityKind.text,
    byteCount: clip.type == ClipType.image
        ? (clip.imageBase64?.length ?? 0) * 3 ~/ 4
        : null,
    startedAt: startedAt,
    finishedAt: finishedAt ?? startedAt,
    status: status,
    progress: 1,
    detail: detail,
  );

  // MARK: - File transfer

  /// Resolves the reachable [Peer] for a paired device at its ping-verified stored host.
  Peer? resolvePeer(String deviceId) {
    final device = pairedDevice(deviceId);
    if (device == null) return null;
    return resolveVerifiedPeer(
      device: device,
      online: links.isReachable(device.id),
      mdnsPeers: peerBrowser.peers,
      outdatedDeviceIds: outdatedDeviceIds,
    );
  }

  List<PairedDevice> get reachablePairedDevices =>
      pairedStore.devices.where((d) => resolvePeer(d.id) != null).toList();

  /// Sends one file and follows it in [activity]. Returns null when it went
  /// through, or why it did not.
  Future<String?> sendFileTo(File file, String deviceId) async {
    final device = pairedDevice(deviceId);
    if (device == null) return 'That device is no longer paired.';

    final id = const Uuid().v4();
    final token = TransferCancelToken();
    _sendTokens[id] = token;
    // Listed before the device is checked and the file hashed: both take a while.
    activity.add(
      DeviceActivity(
        id: id,
        deviceId: device.id,
        deviceName: device.name,
        direction: ActivityDirection.sent,
        kind: ActivityKind.file,
        fileName: SafeName.file(_basename(file.path)),
        byteCount: await _fileSize(file),
        startedAt: _now(),
      ),
    );
    _syncWakelock();
    notifyListeners();

    try {
      if (_syncPaused) throw FileSendException(syncPausedMessage);
      if (!device.connected) {
        throw FileSendException('${device.name} is paused. Resume it to send.');
      }
      final connected = await reconnectDevice(device.id);
      // Checked after the reconnect probe, which records the advertised version.
      final peer = connected && !isDeviceOutdated(device.id)
          ? resolvePeer(device.id)
          : null;
      if (peer == null) {
        throw FileSendException(unreachableMessage(device.id));
      }
      final outcome = await fileSender.sendFile(
        file: file,
        peer: peer,
        mimeType: _mimeType(file.path),
        onProgress: (progress) {
          if (activity.update(id, (e) => e.copyWith(progress: progress))) {
            notifyListeners();
          }
        },
        isCancelled: () => token.cancelled,
      );
      _finishTransfer(
        id,
        outcome == FileSendOutcome.delivered
            ? ActivityStatus.done
            : ActivityStatus.unconfirmed,
        detail: outcome == FileSendOutcome.delivered
            ? null
            : unconfirmedSendMessage,
      );
      return null;
    } catch (e) {
      // Once cancelled here, it does not matter what else went wrong.
      if (e is FileSendCancelledException || token.cancelled) {
        final by = e is FileSendCancelledException && e.byReceiver
            ? 'Cancelled on ${device.name}.'
            : null;
        _finishTransfer(id, ActivityStatus.cancelled, detail: by);
        return by ?? 'The transfer was cancelled.';
      }
      final reason = fileSendFailureMessage(e, device.name);
      _finishTransfer(id, ActivityStatus.failed, detail: reason);
      return reason;
    } finally {
      _sendTokens.remove(id);
    }
  }

  static Future<int?> _fileSize(File file) async {
    try {
      return await file.length();
    } on FileSystemException {
      return null;
    }
  }

  /// Stops a transfer in either direction.
  Future<void> cancelTransfer(String id) async {
    _sendTokens[id]?.cancel();
    if (_coreNetworkingStarted) {
      await fileReceiver.stopReceiving(transferId: id);
    }
  }

  void clearActivity() {
    activity.clearFinished();
    unawaited(_saveActivity());
    notifyListeners();
  }

  void dismissError() {
    lastError = null;
    notifyListeners();
  }

  /// Keeps the screen awake while any transfer is active (mobile only; foreground
  /// transfers can die if the device sleeps). Best-effort.
  void _syncWakelock() {
    if (!(Platform.isIOS || Platform.isAndroid)) return;
    WakelockPlus.toggle(enable: activity.active.isNotEmpty).catchError((_) {});
  }

  void _finishTransfer(
    String id,
    ActivityStatus status, {
    String? detail,
    String? savedPath,
  }) {
    activity.update(
      id,
      (entry) => entry.copyWith(
        status: status,
        finishedAt: _now(),
        progress: status == ActivityStatus.done ? 1 : null,
        detail: detail,
        savedPath: savedPath,
      ),
    );
    _syncWakelock();
    unawaited(_saveActivity());
    notifyListeners();
  }

  @visibleForTesting
  void handleReceiveEvent(FileTransferReceiveEvent event) {
    final id = event.transferId;
    switch (event.type) {
      case 'started':
        final device = pairedDevice(event.sourceDeviceId);
        activity.add(
          DeviceActivity(
            id: id,
            deviceId: event.sourceDeviceId,
            deviceName: device?.name ?? '',
            direction: ActivityDirection.received,
            kind: ActivityKind.file,
            fileName: event.fileName ?? 'file',
            byteCount: event.fileSize,
            startedAt: _now(),
          ),
        );
        _syncWakelock();
        notifyListeners();
      case 'progress':
        if (event.total > 0 &&
            activity.update(
              id,
              (e) => e.copyWith(progress: event.received / event.total),
            )) {
          notifyListeners();
        }
      case 'completed':
        final entry = activity[id];
        if (entry == null || !entry.isActive) return;
        _finishTransfer(id, ActivityStatus.done, savedPath: event.path);
        _notifyReceivedFile(entry, event.path);
      case 'failed':
        _finishTransfer(
          id,
          ActivityStatus.failed,
          detail: receiveFailureMessage(event.reason),
        );
      case 'cancelled':
        _finishTransfer(id, ActivityStatus.cancelled);
    }
  }

  static String receiveFailureMessage(String? reason) => switch (reason) {
    'idle timeout' => 'The other device stopped sending.',
    'hash mismatch' => 'The file arrived damaged. Send it again.',
    _ => 'The file could not be saved.',
  };

  /// Only Android itself can put a file into the Downloads everybody sees.
  Future<void> _publishToDownloads(File file, String fileName) =>
      _androidDownloads.publish(
        sourcePath: file.path,
        fileName: fileName,
        mimeType: _mimeType(fileName),
      );

  Future<bool> openDownloads() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _androidDownloads.openDownloads();
    } on PlatformException {
      return false;
    }
  }

  void _notifyReceivedFile(DeviceActivity entry, String? path) {
    if (!_notifiedReceiveIds.add(entry.id)) return;
    unawaited(
      _receivedFileNotifications.showReceivedFile(
        transferId: entry.id,
        fileName: entry.fileName!,
        deviceName: entry.deviceName,
        savedPath: path,
      ),
    );
  }

  /// Where received files are kept, except on Android (see [_publishToDownloads]).
  /// The Files app shows this folder on an iPhone.
  Future<Directory> _resolveDestinationDir() async {
    final documents = await getApplicationDocumentsDirectory();
    final dir = Directory('${documents.path}/Received');
    await dir.create(recursive: true);
    return dir;
  }

  String _basename(String path) => path.split('/').last.split('\\').last;

  String _mimeType(String path) {
    final ext = path.contains('.') ? path.split('.').last.toLowerCase() : '';
    const map = {
      'jpg': 'image/jpeg',
      'jpeg': 'image/jpeg',
      'png': 'image/png',
      'gif': 'image/gif',
      'pdf': 'application/pdf',
      'mp4': 'video/mp4',
      'mov': 'video/quicktime',
      'zip': 'application/zip',
      'txt': 'text/plain',
    };
    return map[ext] ?? 'application/octet-stream';
  }

  Future<void> deleteClip(String id) async {
    final initialCount = clips.length;
    clips.removeWhere((clip) => clip.id == id);
    if (clips.length == initialCount) return;

    await _saveClips();
    notifyListeners();
  }

  Future<void> clearClips() async {
    if (clips.isEmpty) return;

    clips.clear();
    await _saveClips();
    notifyListeners();
  }

  void _loadClips() {
    Object? saved;
    try {
      saved = jsonDecode(_prefs.getString(_clipsKey) ?? '[]');
    } on FormatException {
      saved = null;
    }
    if (saved is! List) return;
    clips = [];
    final now = _now();
    for (final entry in saved) {
      try {
        final clip = ClipPayload.fromJson(entry as Map<String, dynamic>);
        if (now.difference(clip.createdAt).inDays < 7) clips.add(clip);
      } catch (e) {
        // Only this clip is lost.
        debugPrint('Could not load a clip: ${e.runtimeType}');
      }
    }
    if (clips.length != saved.length) unawaited(_saveClips());
  }

  void _loadActivity() {
    Object? saved;
    try {
      saved = jsonDecode(_prefs.getString(_activityKey) ?? 'null');
    } on FormatException {
      saved = null;
    }
    activity.restore(saved, _now());
    activity.retain({
      for (final device in pairedStore.devices) canonicalDeviceId(device.id),
    });
  }

  Future<void> _saveActivity() async {
    try {
      await _prefs.setString(_activityKey, jsonEncode(activity.toJson()));
    } catch (e) {
      debugPrint('Could not save recent activity: ${e.runtimeType}');
    }
  }

  Future<void> _saveClips() async {
    final now = _now();
    clips.removeWhere((clip) => now.difference(clip.createdAt).inDays >= 7);
    final persisted = <String>[];
    var room = _maxPersistedClipBytes - 2;
    for (final clip in clips) {
      if (clip.characters > room) continue;
      final encoded = jsonEncode(clip.toJson());
      if (encoded.length > room) continue;
      persisted.add(encoded);
      room -= encoded.length + 1;
    }
    await _prefs.setString(_clipsKey, '[${persisted.join(',')}]');
  }

  @override
  void dispose() {
    _disposed = true;
    _transferGcTimer?.cancel();
    _livenessTimer?.cancel();
    _livenessClient?.close();
    unawaited(_transferSub?.cancel());
    unawaited(_peersSub?.cancel());
    if (_coreNetworkingStarted) {
      unawaited(_stopDiscovery());
      unawaited(clipServer.stop());
      unawaited(fileReceiver.dispose());
    }
    super.dispose();
  }

  bool _disposed = false;

  /// Checks and sends still under way when this is disposed end quietly.
  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }
}
