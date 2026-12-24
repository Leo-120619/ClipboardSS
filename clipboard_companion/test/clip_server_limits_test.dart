import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clipboard_companion/core/clip_server.dart';
import 'package:clipboard_companion/core/file_receiver.dart';
import 'package:clipboard_companion/core/file_transfer_models.dart';
import 'package:clipboard_companion/core/models.dart';
import 'package:clipboard_companion/core/pairing_coordinator.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shelf/shelf.dart';
import 'file_transfer_test_support.dart';

const _cap = 20 * 1024 * 1024;
const _chunk = 64 * 1024;

/// A body stream of [total] bytes that records how many bytes were actually pulled.
class _CountingBody {
  final int total;
  int pulled = 0;
  _CountingBody(this.total);

  Stream<List<int>> stream() async* {
    while (pulled < total) {
      final size = (total - pulled) < _chunk ? total - pulled : _chunk;
      pulled += size;
      yield List<int>.filled(size, 0x41);
    }
  }
}

void main() {
  const peerId = '6f9619ff-8b86-d011-b42d-00c04fc964ff';
  final key = SecretKey(List<int>.filled(32, 5));

  Future<ClipServer> makeServer({
    bool withReceiver = false,
    Duration requestDeadline = ClipServer.defaultRequestDeadline,
  }) async {
    final store = await makePairedStore(peerId, key);
    final identity = DeviceIdentity(
      id: 'cccccccc-0000-0000-0000-000000000000',
      name: 'Companion',
    );
    return ClipServer(
      identity: identity,
      pairingCoordinator: PairingCoordinator(
        identity: identity,
        pairedStore: store,
      ),
      pairedStore: store,
      onClipReceived: (_, _, _) {},
      fileReceiver: withReceiver
          ? FileReceiver(
              pairedStore: store,
              localDeviceId: identity.id,
              transfersDirectory: makeTempDir('transfers'),
              destinationProvider: () => makeTempDir('dest'),
            )
          : null,
      port: 0,
      requestDeadline: requestDeadline,
    );
  }

  Future<Handler> makeHandler({bool withReceiver = false}) async =>
      (await makeServer(withReceiver: withReceiver)).buildHandler();

  Uri uri(String path) => Uri.parse('http://localhost$path');

  test('oversizedBodyReturns413', () async {
    final handler = await makeHandler();
    final body = _CountingBody(21 * 1024 * 1024);

    final response = await handler(
      Request('POST', uri('/v1/clip'), body: body.stream()),
    );

    expect(response.statusCode, 413);
    // The handler stops reading once the running total passes the cap.
    expect(body.pulled, lessThanOrEqualTo(_cap + _chunk));
  });

  test(
    'oversized Content-Length is rejected before reading the body',
    () async {
      final handler = await makeHandler();
      final body = _CountingBody(21 * 1024 * 1024);

      final response = await handler(
        Request(
          'POST',
          uri('/v1/clip'),
          headers: {'content-length': '${21 * 1024 * 1024}'},
          body: body.stream(),
        ),
      );

      expect(response.statusCode, 413);
      expect(body.pulled, lessThanOrEqualTo(_chunk));
    },
  );

  for (final path in [
    '/v1/pair/start',
    '/v1/pair/confirm',
    '/v1/file/offer',
    '/v1/file/finish',
    '/v1/file/cancel',
  ]) {
    test('$path rejects an oversized body with 413', () async {
      final handler = await makeHandler(withReceiver: true);
      final body = _CountingBody(21 * 1024 * 1024);

      final response = await handler(
        Request('POST', uri(path), body: body.stream()),
      );

      expect(response.statusCode, 413);
      expect(body.pulled, lessThanOrEqualTo(_cap + _chunk));
    });
  }

  test('readBodyCapped returns the full body when under the cap', () async {
    final bytes = await readBodyCapped(
      Request('POST', uri('/v1/clip'), body: [1, 2, 3]),
    );
    expect(bytes, [1, 2, 3]);
  });

  test('readBodyCapped throws once the running total exceeds max', () async {
    final body = _CountingBody(FileTransferConstants.chunkSize * 2);
    await expectLater(
      readBodyCapped(
        Request('POST', uri('/v1/clip'), body: body.stream()),
        max: 1000,
      ),
      throwsA(isA<BodyTooLargeException>()),
    );
    expect(body.pulled, lessThanOrEqualTo(1000 + _chunk));
  });

  test('readBodyCapped rejects a declared Content-Length over max', () async {
    final body = _CountingBody(10 * _chunk);
    await expectLater(
      readBodyCapped(
        Request(
          'POST',
          uri('/v1/clip'),
          headers: {'content-length': '2000'},
          body: body.stream(),
        ),
        max: 1000,
      ),
      throwsA(isA<BodyTooLargeException>()),
    );
    expect(body.pulled, lessThanOrEqualTo(_chunk));
  });

  /// What the server answers to [request] until it closes the connection.
  Future<String> exchange(ClipServer server, String request) async {
    final socket = await Socket.connect('127.0.0.1', server.port);
    // The server may hang up while the request is still being written.
    socket.done.ignore();
    socket.write(request);
    final answer = <int>[];
    try {
      await socket.forEach(answer.addAll);
    } on SocketException {
      // Hung up.
    }
    return utf8.decode(answer);
  }

  test(
    'a request that never ends is given up',
    () async {
      final server = await makeServer(
        requestDeadline: const Duration(milliseconds: 100),
      );
      await server.start();
      addTearDown(server.stop);

      for (final path in ['/v1/clip', '/v1/id', '/elsewhere']) {
        final answer = await exchange(
          server,
          'POST $path HTTP/1.1\r\nHost: x\r\nContent-Length: 1000\r\n\r\nabc',
        );
        expect(answer, startsWith('HTTP/1.1 408'), reason: path);
      }
    },
    timeout: const Timeout(Duration(seconds: 20)),
  );

  test(
    'a request that is too long is told so without waiting for it',
    () async {
      final server = await makeServer();
      await server.start();
      addTearDown(server.stop);

      final head = 'POST /v1/clip HTTP/1.1\r\nHost: x\r\n';
      expect(
        await exchange(server, '${head}Content-Length: 99999999\r\n\r\nabc'),
        startsWith('HTTP/1.1 413'),
      );
      // One byte too many, and no end.
      final most = '${_cap.toRadixString(16)}\r\n${'a' * _cap}\r\n';
      expect(
        await exchange(
          server,
          '${head}Transfer-Encoding: chunked\r\n\r\n${most}1\r\na\r\n',
        ),
        startsWith('HTTP/1.1 413'),
      );
    },
    timeout: const Timeout(Duration(seconds: 20)),
  );

  test('requests being received share a limited amount of memory', () async {
    final handler = await makeHandler();
    final waiting = Completer<void>();
    addTearDown(waiting.complete);
    // As large as a request may be, but its end does not arrive.
    Stream<List<int>> unfinished(Completer<void> isIn) async* {
      yield* _CountingBody(_cap).stream();
      isIn.complete();
      await waiting.future;
    }

    Request clip(Object body) => Request('POST', uri('/v1/clip'), body: body);
    for (var i = 0; i < ClipServer.maxBytesInFlight ~/ _cap; i++) {
      final isIn = Completer<void>();
      unawaited(Future.sync(() => handler(clip(unfinished(isIn)))));
      await isIn.future;
    }

    final refused = await handler(clip(_CountingBody(_cap).stream()));
    expect(refused.statusCode, 413);
    // What the refused one took up is free again.
    expect((await handler(clip('{}'))).statusCode, 400);
  });

  test(
    'more connections than any device needs are closed',
    () async {
      final server = await makeServer();
      await server.start();
      addTearDown(server.stop);
      Future<Socket> connect() => Socket.connect('127.0.0.1', server.port);

      final open = [
        for (var i = 0; i < ClipServer.maxConnections; i++) await connect(),
      ];
      expect(await (await connect()).isEmpty, isTrue);

      // There is room again once the others are gone.
      for (final socket in open) {
        socket.destroy();
      }
      String answer;
      do {
        answer = await exchange(
          server,
          'GET /v1/id HTTP/1.1\r\nConnection: close\r\n\r\n',
        );
      } while (answer.isEmpty);
      expect(answer, startsWith('HTTP/1.1 200'));
    },
    timeout: const Timeout(Duration(seconds: 20)),
  );

  group('error bodies do not echo exception text', () {
    for (final (path, status) in [
      ('/v1/pair/start', 403),
      ('/v1/pair/confirm', 400),
      ('/v1/clip', 400),
    ]) {
      test('$path returns a generic $status body', () async {
        final handler = await makeHandler();
        // Wrong field types make the handler throw a TypeError.
        final response = await handler(
          Request(
            'POST',
            uri(path),
            body: '{"deviceId": 5, "deviceName": 6, "v": "x"}',
          ),
        );
        expect(response.statusCode, status);
        final text = await response.readAsString();
        expect(text, isNot(contains('subtype')));
        expect(text, isNot(contains('Exception')));
        expect(text, isNot(contains('Error')));
      });
    }
  });
}
