import 'package:clipboard_companion/core/app_state.dart';
import 'package:clipboard_companion/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'app_state_test_support.dart';

/// Every control is in reach on a small phone, with large text, or held sideways, also
/// while the keyboard is open. A layout that does not fit fails these tests by itself.
void main() {
  setUp(mockAppStatePlugins);

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(() => pumpEventQueue(times: 50));
      await tester.pump(const Duration(milliseconds: 400));
    }
  }

  for (final (name, size, keyboardHeight, textScale) in [
    ('on a small phone', const Size(320, 568), 253.0, 1.0),
    ('with large text', const Size(360, 640), 260.0, 2.0),
    ('on a phone held sideways', const Size(568, 320), 170.0, 1.0),
  ]) {
    Future<AppState> open(WidgetTester tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = textScale;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearAllTestValues);
      // The test font is much wider than the real one.
      await tester.runAsync(() async {
        final font = FontLoader('Plus Jakarta Sans')
          ..addFont(rootBundle.load('assets/fonts/PlusJakartaSans.ttf'));
        await font.load();
      });
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async => call.method == 'Clipboard.getData'
            ? {'text': List.filled(12, 'one line of a long text').join('\n')}
            : null,
      );
      final state = (await tester.runAsync(
        () => startAppState(FakeLan(), host: '10.0.0.1'),
      ))!;
      addTearDown(state.dispose);
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: state,
          child: const ClipboardCompanionApp(),
        ),
      );
      await settle(tester);
      return state;
    }

    void openKeyboard(WidgetTester tester) =>
        tester.view.viewInsets = FakeViewPadding(bottom: keyboardHeight);

    testWidgets('the clipboard can be sent $name', (tester) async {
      await open(tester);
      await tester.tap(find.text('Send Clipboard'));
      openKeyboard(tester);
      await settle(tester);
      expect(
        find.widgetWithText(FilledButton, 'Send').hitTestable(),
        findsOneWidget,
      );
      expect(find.text('Cancel').hitTestable(), findsOneWidget);
    });

    testWidgets('this device can be renamed $name', (tester) async {
      await open(tester);
      await tester.tap(find.byTooltip('Devices'));
      await settle(tester);
      await tester.tap(find.byTooltip('Rename this device'));
      openKeyboard(tester);
      await settle(tester);
      expect(find.text('Save').hitTestable(), findsOneWidget);
    });

    testWidgets('a failed start can be repeated $name', (tester) async {
      final state = await open(tester);
      state
        ..isReady = false
        ..startupError = 'Sync port 51888 is already in use.';
      state.dismissError();
      await settle(tester);
      await tester.ensureVisible(find.text('Retry'));
      await tester.pump();
      expect(find.text('Retry').hitTestable(), findsOneWidget);
    });
  }
}
