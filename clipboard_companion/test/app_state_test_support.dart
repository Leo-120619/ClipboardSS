import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clipboard_companion/core/app_state.dart';
import 'package:clipboard_companion/core/crypto_utils.dart';
import 'package:clipboard_companion/core/models.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shelf/shelf.dart' as shelf;

import 'file_transfer_test_support.dart';

/// An in-memory network: requests to a host reach the handler registered for it,
/// and look like they came from the sender's address. Unknown hosts are
/// unreachable.
class FakeLan {
  final Map<String, ({shelf.Handler handler, Zone zone})> _hosts = {};

  /// `METHOD path` of every request delivered to each host.
  final Map<String, List<String>> requests = {};

  /// Requests to these hosts wait until the future completes, as with a phone that
  /// is asleep.
  final Map<String, Future<void>> hanging = {};

  /// The answers to requests for this path get lost.
  String? unansweredPath;

  /// The handler runs in the zone it was attached in, so that what an app sends
  /// while answering comes from its own address.
  void attach(String host, shelf.Handler handler) =>
      _hosts[host] = (handler: handler, zone: Zone.current);
  void detach(String host) => _hosts.remove(host);

  /// Runs [body] so that every request it makes comes from [sourceHost].
  T from<T>(String sourceHost, T Function() body) =>
      http.runWithClient(body, () => clientFor(sourceHost));

  http.Client clientFor(String sourceHost) => MockClient((request) async {
    await hanging[request.url.host];
    final target = _hosts[request.url.host];
    if (target == null) {
      throw SocketException('No route to ${request.url.host}');
    }
    (requests[request.url.host] ??= []).add(
      '${request.method} ${request.url.path}',
    );
    final response = await target.zone.run(
      () async => target.handler(
        shelf.Request(
          request.method,
          request.url,
          headers: request.headers,
          body: request.bodyBytes,
          context: {'shelf.io.connection_info': _Connection(sourceHost)},
        ),
      ),
    );
    if (request.url.path == unansweredPath) await Completer<void>().future;
    return http.Response.bytes(
      await response.read().expand((chunk) => chunk).toList(),
      response.statusCode,
      headers: response.headers,
    );
  });
}

class _Connection implements HttpConnectionInfo {
  _Connection(String host) : remoteAddress = InternetAddress(host);

  @override
  final InternetAddress remoteAddress;
  @override
  int get remotePort => 50000;
  @override
  int get localPort => 51888;
}

const _pathProvider = MethodChannel('plugins.flutter.io/path_provider');
const _secureStorage = MethodChannel(
  'plugins.it_nomads.com/flutter_secure_storage',
);

/// Stands in for the plugins `AppState` needs, so its real server, stores and
/// senders run in a test.
void mockAppStatePlugins() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final root = makeTempDir('app-state').path;
  final secrets = <String, String>{};

  messenger.setMockMethodCallHandler(_pathProvider, (_) async => root);
  messenger.setMockMethodCallHandler(_secureStorage, (call) async {
    final arguments = call.arguments as Map;
    final key = arguments['key'] as String?;
    switch (call.method) {
      case 'read':
        return secrets[key];
      case 'write':
        secrets[key!] = arguments['value'] as String;
      case 'delete':
        secrets.remove(key);
    }
    return null;
  });
  addTearDown(() {
    messenger.setMockMethodCallHandler(_pathProvider, null);
    messenger.setMockMethodCallHandler(_secureStorage, null);
  });
}

/// A started app at [host] on [lan], paired with [peerId] at [peerHost] if given.
Future<AppState> startAppState(
  FakeLan lan, {
  required String host,
  String? peerId,
  SecretKey? key,
  String peerName = 'Mac',
  String? peerHost,
  DateTime Function()? now,
}) => lan.from(host, () async {
  SharedPreferences.setMockInitialValues({});
  final state = AppState(serverPort: 0, now: now);
  await state.init(await SharedPreferences.getInstance());
  if (peerId != null) {
    await state.pairedStore.addDevice(
      PairedDevice(id: peerId, name: peerName, host: peerHost),
      key!,
    );
  }
  await state.startSyncServices();
  expect(state.startupError, isNull);
  expect(state.isReady, isTrue);
  lan.attach(host, state.clipServer.buildHandler());
  return state;
});

/// Posts what [peerId] would send to [recipientId] at [host], sealed with the
/// pair key.
Future<http.Response> postSealed(
  FakeLan lan,
  String host,
  String path,
  Map<String, dynamic> json, {
  required EnvelopePurpose purpose,
  required String peerId,
  required String recipientId,
  required SecretKey key,
  String sourceHost = '10.0.0.2',
  DateTime? sentAt,
}) async {
  final envelope = await CryptoEnvelopeUtils.sealJson(
    json,
    purpose: purpose,
    sourceDeviceId: peerId,
    recipientDeviceId: recipientId,
    pairKey: key,
    sentAt: sentAt,
  );
  return lan
      .clientFor(sourceHost)
      .post(
        Uri.parse('http://$host:51888$path'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode(envelope.toJson()),
      );
}

/// Pairs [guest] with [host], each user confirming the number they see.
Future<void> pairApps(
  FakeLan lan, {
  required AppState host,
  required String hostAddress,
  required AppState guest,
  required String guestAddress,
}) async {
  final code = host.startHosting();
  await lan.from(
    guestAddress,
    () => guest.joinWithCode(
      code,
      Peer(
        id: host.identity.id,
        name: host.identity.name,
        host: hostAddress,
        port: 51888,
      ),
    ),
  );
  expect(guest.lastError, isNull);
  expect(guest.joinComparison?.confirmCode, host.hostComparison?.confirmCode);
  final confirmed = lan.from(guestAddress, guest.confirmJoin);
  host.confirmHostedPairing();
  await confirmed;
  expect(guest.lastError, isNull);
}
