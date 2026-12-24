import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// The longest answer another device has a reason to send.
const int maxAnswerBytes = 64 * 1024;

/// Sends a request to another device and returns its answer. Hangs up after
/// [timeout], when [cancelled] fails, or once the answer is longer than
/// [maxAnswerBytes]: `timeout()` on the client's own methods would go on
/// receiving it.
Future<http.Response> requestDevice(
  http.Client client,
  String method,
  Uri url, {
  Map<String, String> headers = const {},
  Object body = '',
  required Duration timeout,
  Future<Never>? cancelled,
}) async {
  final done = Completer<void>();
  final request = http.AbortableRequest(method, url, abortTrigger: done.future)
    // No device redirects; one that does would have this phone call any address.
    ..followRedirects = false
    ..headers.addAll(headers)
    ..bodyBytes = body is List<int> ? body : utf8.encode(body as String);

  Future<http.Response> exchange() async {
    final response = await client.send(request);
    final answer = BytesBuilder(copy: false);
    await for (final part in response.stream) {
      if (answer.length + part.length > maxAnswerBytes) {
        throw http.ClientException('The answer is too long', url);
      }
      answer.add(part);
    }
    return http.Response.bytes(
      answer.takeBytes(),
      response.statusCode,
      headers: response.headers,
    );
  }

  try {
    final answer = exchange();
    return await (cancelled == null ? answer : Future.any([answer, cancelled]))
        .timeout(timeout);
  } finally {
    done.complete();
  }
}
