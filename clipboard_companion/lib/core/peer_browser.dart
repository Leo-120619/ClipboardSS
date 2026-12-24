import 'dart:async';
import 'dart:io';
import 'package:bonsoir/bonsoir.dart';
import 'models.dart';

class PeerBrowser {
  final String _type = '_clipboardss._tcp';
  BonsoirDiscovery? _browser;
  StreamSubscription? _subscription;

  final StreamController<List<Peer>> _peersController =
      StreamController<List<Peer>>.broadcast();
  Stream<List<Peer>> get peersStream => _peersController.stream;

  final Map<String, Peer> _peers = {};
  List<Peer> get peers => _peers.values.toList();

  Future<void> start(DeviceIdentity identity) async {
    await stop();

    final selfId = canonicalDeviceId(identity.id);

    _browser = BonsoirDiscovery(type: _type);
    await _browser!.initialize();

    _subscription = _browser!.eventStream?.listen((event) {
      if (event is BonsoirDiscoveryServiceResolvedEvent ||
          event is BonsoirDiscoveryServiceFoundEvent) {
        if (event.service != null) {
          final resolved = event.service!;
          final host = bestHostAddress(resolved.hostAddresses);
          if (host != null) {
            final peer = peerFromAttributes(
              serviceName: resolved.name,
              attrs: resolved.attributes,
              host: host,
              port: resolved.port,
              selfId: selfId,
            );
            if (peer == null) {
              return;
            }

            _peers[resolved.name] = peer;
            _peersController.add(_peers.values.toList());
          } else {
            _browser!.serviceResolver.resolveService(resolved);
          }
        }
      } else if (event is BonsoirDiscoveryServiceLostEvent) {
        _peers.remove(event.service.name);
        _peersController.add(_peers.values.toList());
      }
    });

    await _browser!.start();
  }

  static String? _getValueCaseInsensitive(
    Map<String, String>? map,
    String key,
  ) {
    if (map == null) return null;
    if (map.containsKey(key)) return map[key];
    final lowerKey = key.toLowerCase();
    for (final entry in map.entries) {
      if (entry.key.toLowerCase() == lowerKey) {
        return entry.value;
      }
    }
    return null;
  }

  static Peer? peerFromAttributes({
    required String serviceName,
    required Map<String, String>? attrs,
    required String host,
    required int port,
    required String selfId,
  }) {
    final id = canonicalDeviceId(
      _getValueCaseInsensitive(attrs, 'deviceId') ?? serviceName,
    );
    if (id == selfId) {
      return null;
    }
    final name = _getValueCaseInsensitive(attrs, 'deviceName') ?? serviceName;
    // Older peers are still listed (marked "needs update"), never hidden.
    final version =
        int.tryParse(_getValueCaseInsensitive(attrs, 'v') ?? '') ?? 1;

    return Peer(
      id: id,
      name: name,
      host: host,
      port: port,
      protocolVersion: version,
    );
  }

  Future<void> stop() async {
    await _subscription?.cancel();
    await _browser?.stop();
    _subscription = null;
    _browser = null;
    _peers.clear();
    _peersController.add([]);
  }

  static String? bestHostAddress(List<String> hosts) {
    for (final host in hosts) {
      final address = InternetAddress.tryParse(host);
      if (address?.type == InternetAddressType.IPv4) return host;
    }

    for (final host in hosts) {
      if (InternetAddress.tryParse(host) != null) return host;
    }

    return hosts.firstOrNull;
  }
}

class PeerAdvertiser {
  final String _type = '_clipboardss._tcp';
  BonsoirBroadcast? _broadcast;

  /// [name] in ASCII, without what cannot be written so: some Android versions do not
  /// find a device that announces anything else. The full name is told when pairing.
  static String announcedName(String name) {
    final ascii = String.fromCharCodes(
      name
          .replaceAll(RegExp('[\u2018\u2019]'), "'")
          .replaceAll(RegExp('[\u201c\u201d]'), '"')
          .codeUnits
          .where((unit) => unit < 0x80),
    );
    if (ascii.trim().isNotEmpty) return ascii;
    return Platform.isIOS
        ? 'iOS Device'
        : Platform.isAndroid
        ? 'Android Device'
        : 'Windows PC';
  }

  Future<void> start(DeviceIdentity identity, int port) async {
    await stop();

    final service = BonsoirService(
      name: identity.id, // Using device ID as service name, similar to Mac
      type: _type,
      port: port,
      attributes: {
        'deviceId': identity.id,
        'deviceName': announcedName(identity.name),
        'v': '$wireProtocolVersion',
      },
    );

    _broadcast = BonsoirBroadcast(service: service);
    await _broadcast!.initialize();
    await _broadcast!.start();
  }

  Future<void> stop() async {
    await _broadcast?.stop();
    _broadcast = null;
  }
}
