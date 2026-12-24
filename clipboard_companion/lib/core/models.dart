import 'dart:convert';

import 'safe_name.dart';

enum ClipType { text, image }

String canonicalDeviceId(String id) => id.trim().toLowerCase();

final _deviceIdPattern = RegExp(r'^[a-z0-9-]{1,64}$');

/// Whether [canonicalId] is a plain identifier. Ids from other devices become
/// part of stored key names, so anything else is refused when pairing.
bool isValidDeviceId(String canonicalId) =>
    _deviceIdPattern.hasMatch(canonicalId);

class ClipPayload {
  final String id;
  final ClipType type;
  final DateTime createdAt;
  final String? text;
  final String? imageBase64;
  final String? imageExtension;
  final String? previewText;
  final String contentHash;
  final String sourceDeviceName;

  ClipPayload({
    required this.id,
    required this.type,
    required this.createdAt,
    this.text,
    this.imageBase64,
    this.imageExtension,
    this.previewText,
    required this.contentHash,
    required this.sourceDeviceName,
  });

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'type': type == ClipType.text ? 'text' : 'image',
      'createdAt':
          '${createdAt.toUtc().toIso8601String().split('.').first.replaceAll('Z', '')}Z',
      'text': text,
      'imageBase64': imageBase64,
      'imageExtension': imageExtension,
      'previewText':
          previewText ??
          (type == ClipType.text
              ? (text != null
                    ? (text!.length > 100
                          ? '${text!.substring(0, 100)}...'
                          : text!)
                    : '')
              : 'Image clip'),
      'contentHash': contentHash,
      'sourceDeviceName': sourceDeviceName,
    };
  }

  factory ClipPayload.fromJson(Map<String, dynamic> json) {
    return ClipPayload(
      id: json['id'] as String,
      type: json['type'] == 'image' ? ClipType.image : ClipType.text,
      createdAt: DateTime.parse(json['createdAt'] as String),
      text: json['text'] as String?,
      imageBase64: json['imageBase64'] as String?,
      imageExtension: json['imageExtension'] as String?,
      previewText: json['previewText'] as String?,
      contentHash: json['contentHash'] as String,
      sourceDeviceName: json['sourceDeviceName'] as String,
    );
  }
}

/// Envelope and discovery protocol version (mDNS TXT `v`, `/v1/id` `v`, envelope `v`).
const int wireProtocolVersion = 2;

class ClipEnvelope {
  final int v;
  final String sourceDeviceId;
  final String nonce;
  final String ciphertext;

  ClipEnvelope({
    required this.v,
    required String sourceDeviceId,
    required this.nonce,
    required this.ciphertext,
  }) : sourceDeviceId = canonicalDeviceId(sourceDeviceId);

  Map<String, dynamic> toJson() {
    return {
      'v': v,
      'sourceDeviceId': sourceDeviceId,
      'nonce': nonce,
      'ciphertext': ciphertext,
    };
  }

  factory ClipEnvelope.fromJson(Map<String, dynamic> json) {
    return ClipEnvelope(
      v: json['v'] as int,
      sourceDeviceId: json['sourceDeviceId'] as String,
      nonce: json['nonce'] as String,
      ciphertext: json['ciphertext'] as String,
    );
  }
}

class Peer {
  final String id;
  final String name;
  final String host;
  final int port;

  /// Wire protocol version the peer advertised (mDNS TXT `v` or `/v1/id` `v`).
  /// Peers resolved without an advertisement (stored host) are assumed current.
  final int protocolVersion;

  Peer({
    required String id,
    required String name,
    required this.host,
    required this.port,
    this.protocolVersion = wireProtocolVersion,
  }) : id = canonicalDeviceId(id),
       name = SafeName.device(name);

  /// The peer speaks an older wire protocol: list it, but never send to it.
  bool get needsUpdate => protocolVersion < wireProtocolVersion;
}

/// User-facing text for a peer that runs another wire protocol version.
const updateOtherDeviceMessage =
    'Update ClipboardSS on the other device to keep syncing.';

/// User-facing text for peers that answered `400 {"status":"stale"}`.
String clockOutOfSyncMessage(List<String> deviceNames) =>
    'Clock out of sync with ${deviceNames.join(', ')}.';

/// The `status` in a JSON answer from a peer; null when there is none.
String? responseStatus(String body) {
  try {
    final decoded = jsonDecode(body);
    final status = decoded is Map ? decoded['status'] : null;
    return status is String ? status : null;
  } on FormatException {
    return null;
  }
}

/// True when an HTTP answer is `400 {"status":"stale"}` (the peer's clock disagrees).
bool isStaleResponse(int statusCode, String body) =>
    statusCode == 400 && responseStatus(body) == 'stale';

class PairedDevice {
  final String id;
  final String name;
  final String? host;
  final bool connected;

  PairedDevice({
    required String id,
    required String name,
    this.host,
    this.connected = true,
  }) : id = canonicalDeviceId(id),
       name = SafeName.device(name);

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'name': name,
      if (host != null) 'host': host,
      'connected': connected,
    };
  }

  factory PairedDevice.fromJson(Map<String, dynamic> json) {
    return PairedDevice(
      id: json['id'] as String,
      name: json['name'] as String,
      host: json['host'] as String?,
      connected: json['connected'] as bool? ?? true,
    );
  }
}

class DeviceIdentity {
  final String id;

  /// What other devices call this one; the user can change it.
  String name;

  DeviceIdentity({required String id, required this.name})
    : id = canonicalDeviceId(id);
}
