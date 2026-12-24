import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../core/content_hasher.dart';
import '../core/models.dart';
import 'windows_clipboard.dart';

/// Watches the Windows clipboard and auto-broadcasts new content to paired
/// devices; writes incoming clips back to the clipboard.
///
/// Mirrors ClipboardMonitor in the other apps: the hash of whatever this service
/// wrote to the clipboard (as read back, for images) is recorded, so that the
/// WM_CLIPBOARDUPDATE this causes is not taken for a copy.
class ClipboardSyncService {
  ClipboardSyncService({
    required this.clipboard,
    required this.deviceName,
    required this.broadcast,
    this.isPaused = _never,
    this.debounce = const Duration(milliseconds: 300),
    this._now = DateTime.now,
  });

  /// The same content again within this time is no new copy: many apps put it on
  /// the clipboard twice, and some tools put back what they find there.
  static const _sameCopy = Duration(seconds: 2);

  final WindowsClipboard clipboard;
  final String Function() deviceName;
  final Future<void> Function(ClipPayload clip) broadcast;

  /// While true, clipboard changes are neither read nor sent.
  final bool Function() isPaused;
  final Duration debounce;
  final DateTime Function() _now;

  static bool _never() => false;

  StreamSubscription<void>? _subscription;
  Timer? _pending;

  /// What this service wrote, until the change that causes was reported.
  String? _written;

  /// What was seen on the clipboard last.
  ({String hash, DateTime at})? _last;

  void start() {
    _subscription ??= clipboard.onChanged.listen((_) {
      // Coalesce bursts: apps with delayed rendering fire several
      // WM_CLIPBOARDUPDATEs per copy.
      _pending?.cancel();
      _pending = Timer(debounce, () => unawaited(processClipboardChange()));
    });
  }

  /// Reads the clipboard and broadcasts its content unless it is something this
  /// service wrote, or still the same copy.
  @visibleForTesting
  Future<void> processClipboardChange() async {
    if (isPaused()) {
      _written = null;
      _last = null;
      return;
    }
    final WindowsClipboardContent? content;
    try {
      content = await clipboard.read();
    } catch (e) {
      debugPrint('Clipboard read failed: $e');
      return;
    }
    if (content == null) {
      _written = null;
      _last = null;
      return;
    }

    final text = content.text;
    final png = content.pngBytes;
    final hash = text != null
        ? ContentHasher.textHash(text)
        : ContentHasher.imageHash(png!);
    final last = _last;
    final isKnown =
        hash == _written ||
        (last != null &&
            last.hash == hash &&
            _now().difference(last.at).abs() < _sameCopy);
    _written = null;
    _last = (hash: hash, at: _now());
    if (isKnown) return;

    final clip = text != null
        ? ClipPayload(
            id: const Uuid().v4(),
            type: ClipType.text,
            createdAt: DateTime.now(),
            text: text,
            contentHash: hash,
            sourceDeviceName: deviceName(),
          )
        : ClipPayload(
            id: const Uuid().v4(),
            type: ClipType.image,
            createdAt: DateTime.now(),
            imageBase64: base64Encode(png!),
            imageExtension: 'png',
            contentHash: hash,
            sourceDeviceName: deviceName(),
          );
    await broadcast(clip);
  }

  /// Writes an incoming clip to the Windows clipboard without re-broadcasting
  /// it. Also used for the history "copy" action.
  Future<void> writeIncoming(ClipPayload payload) async {
    final text = payload.text;
    if (payload.type == ClipType.text && text != null) {
      _written = ContentHasher.textHash(text);
      await clipboard.writeText(text);
      return;
    }

    final base64 = payload.imageBase64;
    if (base64 == null || base64.isEmpty) return;
    final Uint8List bytes;
    try {
      bytes = base64Decode(base64);
    } on FormatException {
      return;
    }
    _written = ContentHasher.imageHash(bytes);
    await clipboard.writeImage(bytes);
    // Windows re-encodes images (a received JPEG reads back as PNG), so the
    // change event must be matched against what the clipboard now holds.
    try {
      final png = (await clipboard.read())?.pngBytes;
      if (png != null) _written = ContentHasher.imageHash(png);
    } catch (e) {
      debugPrint('Clipboard read-back failed: $e');
    }
  }

  void dispose() {
    _pending?.cancel();
    _subscription?.cancel();
    _subscription = null;
  }
}
