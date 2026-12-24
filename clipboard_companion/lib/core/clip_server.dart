import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:typed_data';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as io;
import 'package:shelf_router/shelf_router.dart';
import 'models.dart';
import 'pairing_coordinator.dart';
import 'paired_device_store.dart';
import 'crypto_utils.dart';
import 'file_receiver.dart';
import 'file_transfer_models.dart';
import 'image_validation.dart';
import 'liveness_ping.dart';
import 'replay_guard.dart';

class ClipServerStartException implements Exception {
  final String message;
  const ClipServerStartException(this.message);

  @override
  String toString() => message;
}

/// Thrown by [readBodyCapped] when a request body is larger than allowed.
class BodyTooLargeException implements Exception {
  const BodyTooLargeException();

  @override
  String toString() => 'Request body too large';
}

/// Reads a request body without ever buffering more than [max] bytes (shelf has no cap of
/// its own). Rejects up front when `Content-Length` already exceeds [max], and stops reading
/// as soon as the running total does, when [hasRoomFor] refuses a part of it, or with a
/// [TimeoutException] when it is not complete within [deadline].
///
/// Stops by pausing: cancelling closes the connection before an answer is out, and without
/// a listener the server waits for the rest of the body before it answers.
Future<Uint8List> readBodyCapped(
  Request request, {
  int max = maxRequestBodySize,
  Duration? deadline,
  bool Function(int bytes)? hasRoomFor,
}) {
  final body = Completer<Uint8List>();
  final received = BytesBuilder(copy: false);
  final subscription = request.read().listen(null);

  void stop(Object error, [StackTrace? stackTrace]) {
    subscription.pause();
    if (!body.isCompleted) body.completeError(error, stackTrace);
  }

  subscription
    ..onData((part) {
      if (received.length + part.length > max ||
          !(hasRoomFor?.call(part.length) ?? true)) {
        return stop(const BodyTooLargeException());
      }
      received.add(part);
    })
    ..onError(stop)
    ..onDone(() {
      if (!body.isCompleted) body.complete(received.takeBytes());
    });
  if ((request.contentLength ?? 0) > max) stop(const BodyTooLargeException());
  if (deadline == null) return body.future;

  final timer = Timer(
    deadline,
    () => stop(TimeoutException('The request did not arrive', deadline)),
  );
  return body.future.whenComplete(timer.cancel);
}

/// 426 for an envelope whose `v` is not [wireProtocolVersion].
Response _upgradeRequired() => Response(
  426,
  body: jsonEncode(upgradeRequiredBody),
  headers: {'Content-Type': 'application/json'},
);

const upgradeRequiredBody = {
  'status': 'upgradeRequired',
  'minVersion': wireProtocolVersion,
};

/// Hands on a connection only while there is room and closes the others unread.
class _LimitedServerSocket extends StreamView<Socket> implements ServerSocket {
  final ServerSocket _socket;

  _LimitedServerSocket(this._socket, bool Function() hasRoom)
    : super(
        _socket.where((connection) {
          final accepted = hasRoom();
          if (!accepted) connection.destroy();
          return accepted;
        }),
      );

  @override
  InternetAddress get address => _socket.address;

  @override
  int get port => _socket.port;

  @override
  Future<ServerSocket> close() => _socket.close();
}

class ClipServer {
  static const defaultPort = 51888;

  /// More than this at once is no device syncing (as on the Mac and Windows).
  static const maxConnections = 64;

  /// How long a request may take to arrive (as on the Mac and Windows).
  static const defaultRequestDeadline = Duration(seconds: 15);

  /// What requests being received may take up together: nobody has proved to be a
  /// paired device before a request is complete.
  static const maxBytesInFlight = 64 * 1024 * 1024;

  final DeviceIdentity identity;
  final PairingCoordinator pairingCoordinator;
  final PairedDeviceStore pairedStore;
  final void Function(
    ClipPayload payload,
    String sourceDeviceId,
    DateTime sentAt,
  )
  onClipReceived;
  final FileReceiver? fileReceiver;

  /// Shared with [fileReceiver] in production (one guard per process).
  final ReplayGuard replayGuard;

  /// Called for every request a paired device authenticated with its pair key (an
  /// answered ping, an accepted clip, a file request), with the address it came from.
  void Function(String deviceId, String remoteHost)? onAuthenticatedContact;

  static String _remoteHost(Request request) =>
      (request.context['shelf.io.connection_info'] as HttpConnectionInfo?)
          ?.remoteAddress
          .address ??
      '';

  /// The port to listen on; 0 picks a free one.
  final int _requestedPort;
  final Duration requestDeadline;
  ServerSocket? _socket;
  HttpServer? _server;
  int _bytesInFlight = 0;
  int get port => _server?.port ?? 0;

  ClipServer({
    required this.identity,
    required this.pairingCoordinator,
    required this.pairedStore,
    required this.onClipReceived,
    this.fileReceiver,
    ReplayGuard? replayGuard,
    int port = defaultPort,
    this.requestDeadline = defaultRequestDeadline,
  }) : replayGuard = replayGuard ?? ReplayGuard(),
       _requestedPort = port;

  static String identityBody(String deviceId, String deviceName) => jsonEncode({
    'deviceId': deviceId,
    'deviceName': deviceName,
    'v': wireProtocolVersion,
  });

  static String startErrorMessage(SocketException error) {
    final lower = error.message.toLowerCase();
    final addressInUse =
        error.osError?.errorCode == 48 ||
        error.osError?.errorCode == 98 ||
        error.osError?.errorCode == 10048 ||
        lower.contains('shared flag') ||
        lower.contains('address already in use');
    return addressInUse
        ? 'Sync port 51888 is already in use.'
        : 'Could not start sync networking: ${error.message}';
  }

  /// Builds the request handler (routes + pipeline). Exposed for testing without binding
  /// a socket.
  Handler buildHandler() {
    final router = Router();

    router.get('/v1/id', (Request request) {
      return Response.ok(
        identityBody(identity.id, identity.name),
        headers: {'Content-Type': 'application/json'},
      );
    });
    router.post('/v1/pair/start', _handlePairStart);
    router.post('/v1/pair/reveal', _handlePairReveal);
    // The target may hold this up to 60 s for its user; the request deadline only
    // covers receiving it, and clients use a 75 s timeout for it.
    router.post('/v1/pair/confirm', _handlePairConfirm);
    router.post(LivenessPing.path, _handlePing);
    router.post('/v1/clip', _handleClip);
    router.post('/v1/file/offer', _handleFileOffer);
    router.post('/v1/file/chunk', _handleFileChunk);
    router.post('/v1/file/finish', _handleFileFinish);
    router.post('/v1/file/cancel', _handleFileCancel);

    return const Pipeline()
        .addMiddleware(logRequests())
        .addMiddleware(_receiveFirst)
        .addHandler(router.call);
  }

  /// Takes in the whole request before [handler] runs (see [_bodyOf]). One that is not
  /// complete within [requestDeadline], is too long, or for which there is no room at the
  /// moment, is refused, and the server closes its connection.
  Handler _receiveFirst(Handler handler) => (request) async {
    var received = 0;
    try {
      final Uint8List body;
      try {
        body = await readBodyCapped(
          request,
          deadline: requestDeadline,
          hasRoomFor: (bytes) {
            received += bytes;
            _bytesInFlight += bytes;
            return _bytesInFlight <= maxBytesInFlight;
          },
        );
      } on BodyTooLargeException {
        return Response(413, body: 'Payload Too Large');
      } on TimeoutException {
        return Response(408, body: 'Request Timeout');
      } on HttpException {
        // The other device hung up.
        return Response(400, body: 'Bad request');
      }
      return await handler(request.change(context: {_bodyKey: body}));
    } finally {
      _bytesInFlight -= received;
    }
  };

  static const _bodyKey = 'clipboardss.body';

  Uint8List _bodyOf(Request request) => request.context[_bodyKey]! as Uint8List;

  dynamic _jsonOf(Request request) => jsonDecode(utf8.decode(_bodyOf(request)));

  Future<void> start() async {
    final ServerSocket socket;
    try {
      socket = await ServerSocket.bind(InternetAddress.anyIPv4, _requestedPort);
    } on SocketException catch (e) {
      throw ClipServerStartException(startErrorMessage(e));
    }
    late final HttpServer server;
    server = HttpServer.listenOn(
      _LimitedServerSocket(
        socket,
        () => server.connectionsInfo().total < maxConnections,
      ),
    )..idleTimeout = const Duration(seconds: 30);
    io.serveRequests(server, buildHandler());
    _socket = socket;
    _server = server;
    developer.log('Listening on port ${server.port}', name: 'ClipServer');
  }

  Future<void> stop() async {
    final socket = _socket;
    final server = _server;
    _socket = null;
    _server = null;
    await socket?.close();
    await server?.close(force: true);
  }

  /// Starts again if the server does not answer any more: iOS can take its socket away
  /// while the app is suspended, and does not say so.
  Future<void> ensureAnswering() async {
    if (await _isAnswering()) return;
    try {
      await stop().timeout(_patience);
    } catch (e) {
      developer.log('The old server did not stop: $e', name: 'ClipServer');
    }
    await start();
  }

  static const _patience = Duration(seconds: 2);

  Future<bool> _isAnswering() async {
    Socket? socket;
    try {
      socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        port,
        timeout: _patience,
      )..done.ignore();
      socket.write(
        'GET /v1/id HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n',
      );
      await socket.first.timeout(_patience);
      return true;
    } catch (_) {
      return false;
    } finally {
      socket?.destroy();
    }
  }

  Future<Response> _handlePairStart(Request request) async {
    try {
      final body = _jsonOf(request);

      final initiatorId = body['deviceId'] as String;
      final initiatorName = body['deviceName'] as String;
      final commitmentBase64 = body['commitment'] as String;

      final connInfo =
          request.context['shelf.io.connection_info'] as HttpConnectionInfo?;
      final remoteHost = connInfo?.remoteAddress.address ?? '';
      final targetPubKeyBase64 = await pairingCoordinator.handlePairStart(
        initiatorId,
        initiatorName,
        commitmentBase64,
        remoteHost,
      );

      final respData = {
        'deviceId': identity.id,
        'deviceName': identity.name,
        'ephemeralPublicKey': targetPubKeyBase64,
      };

      return Response.ok(
        jsonEncode(respData),
        headers: {'Content-Type': 'application/json'},
      );
    } on PairingRejectedException catch (e) {
      developer.log('Pair start rejected: ${e.reason}', name: 'ClipServer');
      return Response.forbidden('Rejected');
    } on TypeError {
      // Missing or mistyped fields, e.g. a v1 start without `commitment`.
      return Response.forbidden('Rejected');
    } catch (e) {
      developer.log('Pair start error: $e', name: 'ClipServer');
      return Response.internalServerError(body: 'Internal error');
    }
  }

  Future<Response> _handlePairReveal(Request request) async {
    try {
      final body = _jsonOf(request);
      final outcome = await pairingCoordinator.handlePairReveal(
        body['deviceId'] as String,
        body['ephemeralPublicKey'] as String,
        body['salt'] as String,
      );
      switch (outcome) {
        case PairRevealOutcome.ok:
          return Response.ok(
            jsonEncode({'status': 'ok'}),
            headers: {'Content-Type': 'application/json'},
          );
        case PairRevealOutcome.rejected:
          return Response(401, body: 'Unauthorized');
        case PairRevealOutcome.invalid:
          return Response(400, body: 'Bad request');
      }
    } catch (e) {
      developer.log('Pair reveal error: ${e.runtimeType}', name: 'ClipServer');
      return Response(400, body: 'Bad request');
    }
  }

  Future<Response> _handlePairConfirm(Request request) async {
    try {
      final body = _jsonOf(request);

      final initiatorId = body['deviceId'] as String;
      final proof = body['proof'] as String;

      final outcome = await pairingCoordinator.handlePairConfirmRequest(
        initiatorId,
        proof,
      );
      switch (outcome) {
        case PairConfirmOutcome.paired:
          return Response.ok(
            jsonEncode({'status': 'ok'}),
            headers: {'Content-Type': 'application/json'},
          );
        case PairConfirmOutcome.timedOut:
          return Response(
            408,
            body: jsonEncode({'status': 'timeout'}),
            headers: {'Content-Type': 'application/json'},
          );
        case PairConfirmOutcome.alreadyPaired:
          return Response(
            409,
            body: jsonEncode({'status': 'alreadyPaired'}),
            headers: {'Content-Type': 'application/json'},
          );
        case PairConfirmOutcome.rejected:
          return Response(401, body: 'Invalid proof');
      }
    } catch (e) {
      developer.log('Pair confirm error: $e', name: 'ClipServer');
      return Response(400, body: 'Bad request');
    }
  }

  Future<Response> _handlePing(Request request) async {
    try {
      final envelope = ClipEnvelope.fromJson(_jsonOf(request));
      final (status, body) = await LivenessPing.respond(
        envelope: envelope,
        localDeviceId: identity.id,
        getKey: pairedStore.getKey,
        replayGuard: replayGuard,
      );
      // A pong is only sealed for a ping that opened with the pair key.
      if (status == 200) {
        onAuthenticatedContact?.call(
          envelope.sourceDeviceId,
          _remoteHost(request),
        );
      }
      return Response(
        status,
        body: jsonEncode(body),
        headers: {'Content-Type': 'application/json'},
      );
    } catch (_) {
      return Response(400, body: jsonEncode({'status': 'error'}));
    }
  }

  Future<Response> _handleClip(Request request) async {
    try {
      final body = _jsonOf(request);

      final envelope = ClipEnvelope.fromJson(body);
      if (envelope.v != wireProtocolVersion) return _upgradeRequired();

      final key = await pairedStore.getKey(envelope.sourceDeviceId);
      if (key == null) {
        return Response(401, body: 'Not paired');
      }
      if (!pairedStore.isConnected(envelope.sourceDeviceId)) {
        // Pausing is local; remote devices may still try to send and receive 401.
        return Response(401, body: 'Paused');
      }

      final json = await CryptoEnvelopeUtils.openJson(
        envelope,
        purpose: EnvelopePurpose.clip,
        recipientDeviceId: identity.id,
        pairKey: key,
      );
      final sentAt = sentAtOf(json);
      // Only after a successful open, and before any side effect.
      final rejection = replayRejection(
        replayGuard.check(
          sourceDeviceId: envelope.sourceDeviceId,
          nonce: envelope.nonce,
          sentAt: sentAt,
        ),
      );
      if (rejection != null) {
        final (status, body) = rejection;
        return Response(
          status,
          body: jsonEncode(body),
          headers: {'Content-Type': 'application/json'},
        );
      }
      final payload = acceptReceivedClip(ClipPayload.fromJson(json));
      if (payload == null) {
        return Response(400, body: 'Invalid image payload');
      }
      onAuthenticatedContact?.call(
        envelope.sourceDeviceId,
        _remoteHost(request),
      );
      onClipReceived(payload, envelope.sourceDeviceId, sentAt);

      return Response.ok('OK');
    } catch (e) {
      developer.log('Clip handle error: $e', name: 'ClipServer');
      return Response(400, body: 'Bad request');
    }
  }

  // MARK: - File transfer

  Response _fileResponse(FileTransferResponse result) => Response(
    result.statusCode,
    body: jsonEncode(result.body),
    headers: {'Content-Type': 'application/json'},
  );

  Future<Response> _handleFileOffer(Request request) =>
      _handleFileControl(request, (receiver) => receiver.handleOffer);

  /// A sealed offer, finish or cancel.
  Future<Response> _handleFileControl(
    Request request,
    Future<FileTransferResponse> Function(ClipEnvelope envelope) Function(
      FileReceiver receiver,
    )
    handler,
  ) async {
    final receiver = fileReceiver;
    if (receiver == null) return Response.notFound('Not Found');
    try {
      final envelope = ClipEnvelope.fromJson(_jsonOf(request));
      final result = await handler(receiver)(envelope);
      if (result.authenticated) {
        onAuthenticatedContact?.call(
          envelope.sourceDeviceId,
          _remoteHost(request),
        );
      }
      return _fileResponse(result);
    } catch (e) {
      return Response(400, body: jsonEncode({'status': 'error'}));
    }
  }

  Future<Response> _handleFileChunk(Request request) async {
    final receiver = fileReceiver;
    if (receiver == null) return Response.notFound('Not Found');
    // Codecs lowercase header keys.
    final transferId =
        request.headers[FileTransferConstants.transferIdHeader.toLowerCase()] ??
        '';
    final index =
        int.tryParse(
          request.headers[FileTransferConstants.chunkIndexHeader
                  .toLowerCase()] ??
              '',
        ) ??
        -1;
    final body = _bodyOf(request);
    // Chunk plaintext, tag and some slack.
    if (body.length > FileTransferConstants.chunkSize + 4096) {
      return _fileResponse(FileTransferResponse(400, {'status': 'tooLarge'}));
    }
    return _fileResponse(await receiver.handleChunk(transferId, index, body));
  }

  Future<Response> _handleFileFinish(Request request) =>
      _handleFileControl(request, (receiver) => receiver.handleFinish);

  Future<Response> _handleFileCancel(Request request) =>
      _handleFileControl(request, (receiver) => receiver.handleCancel);
}
