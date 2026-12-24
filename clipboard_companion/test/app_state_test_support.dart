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
  final Map<String, shelf.Handler> _hosts = {};

  /// `METHOD path` of every request delivered to each host.
  final Map<String, List<String>> requests = {};

  void attach(String host, shelf.Handler handler) => _hosts[host] = handler;
  void detach(String host) => _hosts.remove(host);

  http.Client clientFor(String sourceHost) => MockClient((request) async {
    final handler = _hosts[request.url.host];
    if (handler == null) {
      throw SocketException('No route to ${request.url.host}');
    }
    (requests[request.url.host] ??= []).add(
      '${request.method} ${request.url.path}',
    );
    final response = await handler(
      shelf.Request(
        request.method,
        request.url,
        headers: request.headers,
        body: request.bodyBytes,
        context: {'shelf.io.connection_info': _Connection(sourceHost)},
      ),
    );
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

/// A started app at [host] on [lan], paired with [peerId] at [peerHost].
Future<AppState> startAppState(
  FakeLan lan, {
  required String host,
  required String peerId,
  required SecretKey key,
  String peerName = 'Mac',
  String? peerHost,
}) => http.runWithClient(() async {
  SharedPreferences.setMockInitialValues({});
  final state = AppState();
  await state.init(await SharedPreferences.getInstance());
  await state.pairedStore.addDevice(
    PairedDevice(id: peerId, name: peerName, host: peerHost),
    key,
  );
  await state.startSyncServices();
  expect(state.startupError, isNull);
  expect(state.isReady, isTrue);
  lan.attach(host, state.clipServer.buildHandler());
  return state;
}, () => lan.clientFor(host));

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
}) async {
  final envelope = await CryptoEnvelopeUtils.sealJson(
    json,
    purpose: purpose,
    sourceDeviceId: peerId,
    recipientDeviceId: recipientId,
    pairKey: key,
  );
  return lan
      .clientFor(sourceHost)
      .post(
        Uri.parse('http://$host:51888$path'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode(envelope.toJson()),
      );
}
