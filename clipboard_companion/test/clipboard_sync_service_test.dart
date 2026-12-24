import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:clipboard_companion/core/content_hasher.dart';
import 'package:clipboard_companion/core/models.dart';
import 'package:clipboard_companion/desktop/clipboard_sync_service.dart';
import 'package:clipboard_companion/desktop/windows_clipboard.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

class FakeWindowsClipboard implements WindowsClipboard {
  final StreamController<void> changes = StreamController<void>.broadcast();
  WindowsClipboardContent? content;
  final List<String> writtenTexts = [];
  final List<Uint8List> writtenImages = [];

  @override
  Stream<void> get onChanged => changes.stream;

  @override
  Future<WindowsClipboardContent?> read() async => content;

  @override
  Future<void> writeText(String text) async {
    writtenTexts.add(text);
    content = WindowsClipboardContent.text(text);
  }

  @override
  Future<void> writeImage(Uint8List imageBytes) async {
    writtenImages.add(imageBytes);
    content = WindowsClipboardContent.image(imageBytes);
  }
}

/// Mirrors the real Windows clipboard, which re-encodes whatever image it is
/// given and hands back PNG bytes (CF_DIB/PNG) on the next read.
class TranscodingWindowsClipboard extends FakeWindowsClipboard {
  @override
  Future<void> writeImage(Uint8List imageBytes) async {
    writtenImages.add(imageBytes);
    final decoded = img.decodeImage(imageBytes)!;
    content = WindowsClipboardContent.image(img.encodePng(decoded));
  }
}

void main() {
  late FakeWindowsClipboard clipboard;
  late List<ClipPayload> broadcasts;
  late DateTime now;

  ClipboardSyncService makeService({
    Duration debounce = const Duration(milliseconds: 1),
    bool Function()? isPaused,
  }) {
    return ClipboardSyncService(
      clipboard: clipboard,
      deviceName: () => 'Test PC',
      broadcast: (clip) async => broadcasts.add(clip),
      debounce: debounce,
      isPaused: isPaused ?? () => false,
      now: () => now,
    );
  }

  ClipPayload textClip(String text) => ClipPayload(
    id: text,
    type: ClipType.text,
    createdAt: now,
    text: text,
    contentHash: ContentHasher.textHash(text),
    sourceDeviceName: 'Mac',
  );

  setUp(() {
    clipboard = FakeWindowsClipboard();
    broadcasts = [];
    now = DateTime(2026, 12, 24);
  });

  test('new clipboard text is broadcast as a text clip', () async {
    final service = makeService();
    clipboard.content = const WindowsClipboardContent.text('hello');

    await service.processClipboardChange();

    expect(broadcasts, hasLength(1));
    expect(broadcasts.single.type, ClipType.text);
    expect(broadcasts.single.text, 'hello');
    expect(broadcasts.single.contentHash, ContentHasher.textHash('hello'));
    expect(broadcasts.single.sourceDeviceName, 'Test PC');
  });

  test('nothing copied while sync is paused is ever sent', () async {
    var paused = true;
    final service = makeService(isPaused: () => paused);
    clipboard.content = const WindowsClipboardContent.text('private');
    await service.processClipboardChange();
    expect(broadcasts, isEmpty);

    paused = false;
    clipboard.content = const WindowsClipboardContent.text('public');
    await service.processClipboardChange();
    expect(broadcasts.map((clip) => clip.text), ['public']);
  });

  test('content written by writeIncoming is not re-broadcast', () async {
    final service = makeService();
    await service.writeIncoming(textClip('from mac'));
    expect(clipboard.writtenTexts, ['from mac']);

    // The write triggers WM_CLIPBOARDUPDATE -> processClipboardChange, at times
    // only once the PC has woken up again.
    now = now.add(const Duration(hours: 1));
    await service.processClipboardChange();
    expect(broadcasts, isEmpty);
    // Some tools write back every text without its formatting.
    now = now.add(const Duration(seconds: 1));
    await service.processClipboardChange();
    expect(broadcasts, isEmpty);
  });

  test('what was copied before is a copy again', () async {
    final service = makeService();
    Future<void> copy(String text) async {
      clipboard.content = WindowsClipboardContent.text(text);
      await service.processClipboardChange();
    }

    await copy('mine');
    await service.writeIncoming(textClip('theirs'));
    await service.processClipboardChange();
    await copy('mine');
    await copy('theirs');
    expect(broadcasts.map((clip) => clip.text), ['mine', 'mine', 'theirs']);

    // Marked private by the app it was copied in, or a file.
    clipboard.content = null;
    await service.processClipboardChange();
    await copy('theirs');
    expect(broadcasts, hasLength(4));
  });

  test('the same content again at once is the same copy', () async {
    final service = makeService();
    clipboard.content = const WindowsClipboardContent.text('hello');
    await service.processClipboardChange();
    // The app adds another format, which counts as a change.
    now = now.add(const Duration(seconds: 1));
    await service.processClipboardChange();
    expect(broadcasts, hasLength(1));

    now = now.add(const Duration(seconds: 3));
    await service.processClipboardChange();
    expect(broadcasts, hasLength(2));
  });

  test('image clipboard content is broadcast as a PNG clip', () async {
    final service = makeService();
    final png = img.encodePng(img.Image(width: 2, height: 2));
    clipboard.content = WindowsClipboardContent.image(png);

    await service.processClipboardChange();

    expect(broadcasts, hasLength(1));
    expect(broadcasts.single.type, ClipType.image);
    expect(broadcasts.single.imageExtension, 'png');
    expect(base64Decode(broadcasts.single.imageBase64!), png);
    expect(broadcasts.single.contentHash, ContentHasher.imageHash(png));
  });

  test(
    'incoming image clips are written to the clipboard and suppressed',
    () async {
      final service = makeService();
      final png = img.encodePng(img.Image(width: 2, height: 2));
      final incoming = ClipPayload(
        id: 'in-2',
        type: ClipType.image,
        createdAt: DateTime.now(),
        imageBase64: base64Encode(png),
        imageExtension: 'png',
        contentHash: ContentHasher.imageHash(png),
        sourceDeviceName: 'Mac',
      );

      await service.writeIncoming(incoming);
      expect(clipboard.writtenImages, hasLength(1));

      await service.processClipboardChange();
      expect(broadcasts, isEmpty);
    },
  );

  test('receivedJpegIsNotRebroadcast', () async {
    clipboard = TranscodingWindowsClipboard();
    final service = makeService();
    final jpeg = img.encodeJpg(img.Image(width: 2, height: 2));
    final incoming = ClipPayload(
      id: 'in-3',
      type: ClipType.image,
      createdAt: DateTime.now(),
      imageBase64: base64Encode(jpeg),
      imageExtension: 'jpg',
      contentHash: ContentHasher.imageHash(jpeg),
      sourceDeviceName: 'Mac',
    );

    await service.writeIncoming(incoming);
    expect(clipboard.writtenImages, hasLength(1));
    // The clipboard now holds PNG bytes that hash differently from the JPEG.
    expect(
      ContentHasher.imageHash(clipboard.content!.pngBytes!),
      isNot(ContentHasher.imageHash(jpeg)),
    );

    await service.processClipboardChange();
    expect(broadcasts, isEmpty);
  });

  test('change events are debounced into one read', () async {
    final service = makeService(debounce: const Duration(milliseconds: 20));
    service.start();
    clipboard.content = const WindowsClipboardContent.text('burst');

    clipboard.changes.add(null);
    clipboard.changes.add(null);
    clipboard.changes.add(null);
    await Future<void>.delayed(const Duration(milliseconds: 80));

    expect(broadcasts, hasLength(1));
    service.dispose();
  });

  test('empty clipboard reads are ignored', () async {
    final service = makeService();
    clipboard.content = null;

    await service.processClipboardChange();
    expect(broadcasts, isEmpty);
  });
}
