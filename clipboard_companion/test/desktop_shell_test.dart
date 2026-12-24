import 'package:clipboard_companion/core/app_state.dart';
import 'package:clipboard_companion/core/content_hasher.dart';
import 'package:clipboard_companion/core/crypto_utils.dart';
import 'package:clipboard_companion/core/models.dart';
import 'package:clipboard_companion/desktop/desktop_shell.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shelf/shelf.dart' show Response;
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import 'app_state_test_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const windowChannel = MethodChannel('window_manager');
  const trayChannel = MethodChannel('tray_manager');
  final binding = TestDefaultBinaryMessengerBinding.instance;

  tearDown(() {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      windowChannel,
      null,
    );
    binding.defaultBinaryMessenger.setMockMethodCallHandler(trayChannel, null);
  });

  test('minimizing hides the window in the notification area', () async {
    final windowCalls = <String>[];
    binding.defaultBinaryMessenger.setMockMethodCallHandler(windowChannel, (
      call,
    ) async {
      windowCalls.add(call.method);
      return switch (call.method) {
        'isFullScreen' ||
        'isMaximized' ||
        'isMinimized' ||
        'isVisible' => false,
        _ => null,
      };
    });
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      trayChannel,
      (_) async => null,
    );

    final appState = AppState();
    final listenersBefore = windowManager.listeners.toSet();
    await DesktopShell.init(appState, copyToClipboard: (_) async {});
    await Future<void>.delayed(Duration.zero);
    final shell = windowManager.listeners.singleWhere(
      (listener) => !listenersBefore.contains(listener),
    );
    addTearDown(() {
      windowManager.removeListener(shell);
      trayManager.removeListener(shell as TrayListener);
      appState.dispose();
    });

    windowCalls.clear();
    shell.onWindowMinimize();
    await Future<void>.delayed(Duration.zero);

    expect(windowCalls, contains('hide'));
  });

  test('"Pause sync" stops clips in both directions until resumed', () async {
    mockAppStatePlugins();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      windowChannel,
      (call) async => call.method.startsWith('is') ? false : null,
    );
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      trayChannel,
      (_) async => null,
    );
    const macId = 'aaaaaaaa-0000-0000-0000-000000000000';
    final key = SecretKey(List<int>.filled(32, 7));
    final lan = FakeLan();
    lan.attach('10.0.0.2', (_) => Response.ok('OK'));
    final appState = await startAppState(
      lan,
      host: '10.0.0.1',
      peerId: macId,
      peerHost: '10.0.0.2',
      key: key,
    );
    final listenersBefore = windowManager.listeners.toSet();
    await DesktopShell.init(appState, copyToClipboard: (_) async {});
    final shell = windowManager.listeners.singleWhere(
      (listener) => !listenersBefore.contains(listener),
    );
    final tray = shell as TrayListener;
    addTearDown(() {
      windowManager.removeListener(shell);
      trayManager.removeListener(tray);
      appState.dispose();
    });

    ClipPayload clip(String text) => ClipPayload(
      id: text,
      type: ClipType.text,
      createdAt: DateTime.now(),
      text: text,
      contentHash: ContentHasher.textHash(text),
      sourceDeviceName: 'Mac',
    );
    Future<int> receive(String text) async => (await postSealed(
      lan,
      '10.0.0.1',
      '/v1/clip',
      clip(text).toJson(),
      purpose: EnvelopePurpose.clip,
      peerId: macId,
      recipientId: appState.identity.id,
      key: key,
    )).statusCode;
    int sentToMac() => (lan.requests['10.0.0.2'] ?? [])
        .where((request) => request == 'POST /v1/clip')
        .length;
    Future<void> clickPause() async {
      tray.onTrayMenuItemClick(MenuItem(key: 'pause'));
      await pumpEventQueue();
    }

    expect(await receive('before'), 200);
    await appState.sendClip(clip('mine'));
    expect(sentToMac(), 1);

    await clickPause();
    expect(await receive('while paused'), 401);
    await appState.sendClip(clip('secret'));
    expect(sentToMac(), 1);
    expect(appState.clips.map((c) => c.text), isNot(contains('while paused')));

    await clickPause();
    expect(await receive('after'), 200);
    await appState.sendClip(clip('mine again'));
    expect(sentToMac(), 2);
  });
}
