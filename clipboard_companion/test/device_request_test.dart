import 'dart:async';
import 'dart:io';

import 'package:clipboard_companion/core/device_request.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

void main() {
  late ServerSocket server;
  late http.Client client;

  /// Answers every connection with [head], then [send]s more. Completes
  /// [closed] once the client has gone.
  Future<Uri> answer(
    String head, {
    void Function(Socket socket)? send,
    required Completer<void> closed,
  }) async {
    server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((socket) {
      socket.write(head);
      send?.call(socket);
      void end([_]) {
        if (!closed.isCompleted) closed.complete();
        socket.destroy();
      }

      socket.listen((_) {}, onDone: end, onError: end);
      unawaited(socket.done.then(end, onError: end));
    });
    return Uri(scheme: 'http', host: '127.0.0.1', port: server.port);
  }

  setUp(() => client = http.Client());
  tearDown(() => client.close());

  test('an ordinary answer arrives whole', () async {
    final uri = await answer(
      'HTTP/1.1 401 Unauthorized\r\nContent-Length: 5\r\n\r\nhello',
      closed: Completer(),
    );
    final response = await requestDevice(
      client,
      'POST',
      uri,
      body: 'x',
      timeout: const Duration(seconds: 5),
    );
    expect(response.statusCode, 401);
    expect(response.body, 'hello');
  });

  test('a redirect is not followed', () async {
    final uri = await answer(
      'HTTP/1.1 302 Found\r\nLocation: /elsewhere\r\nContent-Length: 0\r\n\r\n',
      closed: Completer(),
    );
    final response = await requestDevice(
      client,
      'GET',
      uri,
      timeout: const Duration(seconds: 5),
    );
    expect(response.statusCode, 302);
  });

  test('an endless answer is cut off', () async {
    final closed = Completer<void>();
    final uri = await answer(
      'HTTP/1.1 200 OK\r\n\r\n',
      send: (socket) {
        final block = List<int>.filled(64 * 1024, 0x41);
        Timer.periodic(Duration.zero, (timer) {
          if (closed.isCompleted) return timer.cancel();
          socket.add(block);
        });
      },
      closed: closed,
    );
    await expectLater(
      requestDevice(client, 'GET', uri, timeout: const Duration(minutes: 5)),
      throwsA(isA<http.ClientException>()),
    );
    // Nothing goes on receiving it.
    await closed.future;
  }, timeout: const Timeout(Duration(seconds: 20)));

  test(
    'a device that does not finish its answer in time is hung up on',
    () async {
      final closed = Completer<void>();
      final uri = await answer(
        'HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhel',
        closed: closed,
      );
      await expectLater(
        requestDevice(
          client,
          'GET',
          uri,
          timeout: const Duration(milliseconds: 100),
        ),
        throwsA(isA<TimeoutException>()),
      );
      await closed.future;
    },
    timeout: const Timeout(Duration(seconds: 20)),
  );

  test(
    'a device that does not answer at all is hung up on',
    () async {
      final closed = Completer<void>();
      final uri = await answer('', closed: closed);
      await expectLater(
        requestDevice(
          client,
          'GET',
          uri,
          timeout: const Duration(milliseconds: 100),
        ),
        throwsA(isA<TimeoutException>()),
      );
      await closed.future;
    },
    timeout: const Timeout(Duration(seconds: 20)),
  );
}
