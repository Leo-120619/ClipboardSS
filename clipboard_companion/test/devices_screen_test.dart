import 'dart:async';

import 'package:clipboard_companion/core/app_state.dart';
import 'package:clipboard_companion/core/device_activity.dart';
import 'package:clipboard_companion/core/models.dart';
import 'package:clipboard_companion/main.dart';
import 'package:clipboard_companion/ui/devices_screen.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shelf/shelf.dart' show Response;

import 'app_state_test_support.dart';

void main() {
  const mac = '550e8400-e29b-41d4-a716-446655440000';
  const host = '10.0.0.1';
  const macHost = '10.0.0.2';
  final key = SecretKey(List<int>.filled(32, 7));
  late FakeLan lan;

  setUp(() {
    mockAppStatePlugins();
    lan = FakeLan();
  });

  Future<AppState> start(WidgetTester tester, {bool paired = true}) async {
    tester.view.physicalSize = const Size(900, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final state = (await tester.runAsync(
      () => startAppState(
        lan,
        host: host,
        peerId: paired ? mac : null,
        key: key,
        peerName: 'MacBook Pro',
        peerHost: macHost,
      ),
    ))!;
    addTearDown(state.dispose);
    return state;
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(() => pumpEventQueue(times: 50));
      await tester.pump(const Duration(milliseconds: 400));
    }
  }

  Future<void> open(WidgetTester tester, AppState state) async {
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: state,
        child: const ClipboardCompanionApp(),
      ),
    );
    await settle(tester);
  }

  Future<void> openDevices(WidgetTester tester, AppState state) async {
    await open(tester, state);
    await tester.tap(find.byTooltip('Devices'));
    await settle(tester);
  }

  /// Makes the Mac look connected since [since].
  void connect(AppState state, DateTime since) {
    state.links
      ..noteCheck(
        mac,
        check: state.links.beginCheck(),
        answered: true,
        now: since,
      )
      ..noteContact(mac, macHost, since)
      ..refresh(since)
      ..noteContact(mac, macHost, DateTime.now())
      ..refresh(DateTime.now());
  }

  testWidgets('shows since when a device is connected and what was exchanged', (
    tester,
  ) async {
    final state = await start(tester);
    final now = DateTime.now();
    connect(state, now.subtract(const Duration(minutes: 10)));
    state.activity.add(
      DeviceActivity(
        id: '1',
        deviceId: mac,
        deviceName: 'MacBook Pro',
        direction: ActivityDirection.received,
        kind: ActivityKind.file,
        fileName: 'report.pdf',
        byteCount: 4200000,
        startedAt: now.subtract(const Duration(minutes: 5)),
        finishedAt: now.subtract(const Duration(minutes: 5)),
        status: ActivityStatus.done,
      ),
    );
    await open(tester, state);
    expect(find.text('Connected to MacBook Pro'), findsOneWidget);

    await tester.tap(find.byTooltip('Devices'));
    await settle(tester);
    expect(find.textContaining('Connected since'), findsOneWidget);
    expect(find.text('Received 5 min. ago'), findsOneWidget);
    expect(find.text('report.pdf'), findsOneWidget);
    expect(find.text('Received from MacBook Pro · 4.2 MB'), findsOneWidget);

    await tester.tap(find.text('Clear'));
    await settle(tester);
    expect(find.text('report.pdf'), findsNothing);
    expect(find.text('Received 5 min. ago'), findsOneWidget);
  });

  testWidgets(
    'a device that is off can still be paused, resumed and unpaired',
    (tester) async {
      final state = await start(tester);
      await openDevices(tester, state);
      expect(find.text('Send file'), findsNothing);

      await tester.tap(find.text('Pause'));
      await settle(tester);
      expect(find.text('Paused'), findsOneWidget);
      expect(state.pairedDevice(mac)!.connected, isFalse);
      await tester.tap(find.text('Resume'));
      await settle(tester);
      expect(state.pairedDevice(mac)!.connected, isTrue);

      Future<void> unpair(String answer) async {
        await tester.tap(find.byTooltip('More for MacBook Pro'));
        await settle(tester);
        await tester.tap(find.text('Unpair…'));
        await settle(tester);
        await tester.tap(find.text(answer));
        await settle(tester);
      }

      await unpair('Cancel');
      expect(state.pairedStore.devices, hasLength(1));
      await unpair('Unpair');
      expect(state.pairedStore.devices, isEmpty);
      expect(find.text('No devices yet'), findsOneWidget);
    },
  );

  testWidgets('offers to unpair a device that was unpaired on the other side', (
    tester,
  ) async {
    final state = await start(tester);
    await tester.runAsync(() async {
      lan.attach(
        macHost,
        (request) => request.url.path == 'v1/id'
            ? Response.ok(
                '{"deviceId":"$mac","deviceName":"MacBook Pro","v":2}',
              )
            : Response(401),
      );
      await lan.from(host, () => state.checkDevice(mac));
    });
    await open(tester, state);
    expect(find.text('MacBook Pro: Needs pairing'), findsOneWidget);

    await tester.tap(find.byTooltip('Devices'));
    await settle(tester);
    expect(find.text('Needs pairing'), findsOneWidget);
    expect(find.text('Check again'), findsNothing);
    expect(find.text('Pause'), findsNothing);

    await tester.tap(find.text('Unpair…'));
    await settle(tester);
    await tester.tap(find.text('Unpair'));
    await settle(tester);
    expect(find.text('No devices yet'), findsOneWidget);
  });

  testWidgets('a share is offered once, also while the Devices page is open', (
    tester,
  ) async {
    const share = MethodChannel('clipboard_companion/incoming_share');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      share,
      (_) async => null,
    );
    final state = await start(tester);
    connect(state, DateTime.now());
    void receive(String id) => state.stageIncomingShare({
      'id': id,
      'attachments': [
        {'path': '/tmp/none', 'name': '$id.pdf', 'mimeType': '', 'size': 4},
      ],
    });

    await openDevices(tester, state);
    receive('one');
    await settle(tester);
    expect(find.text('Send one.pdf'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await settle(tester);
    expect(find.text('Choose a device'), findsNothing);
    expect(state.pendingShareBatch, isNull);
    await tester.tap(find.byTooltip('Back'));
    await settle(tester);
    expect(find.byType(DevicesScreen), findsNothing);

    // From the clip list, the page opens for it.
    receive('two');
    await settle(tester);
    expect(find.text('Send two.pdf'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await settle(tester);
    expect(find.byType(DevicesScreen), findsOneWidget);
  });

  testWidgets('says what became of a clip after the send sheet has closed', (
    tester,
  ) async {
    final answer = Completer<void>();
    lan.attach(macHost, (_) async {
      await answer.future;
      return Response.ok('OK');
    });
    final state = await start(tester);
    await open(tester, state);
    await tester.tap(find.text('Send Clipboard'));
    await settle(tester);
    await tester.enterText(find.byType(TextField).last, 'hello');
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Send'));
    await settle(tester);
    // The Mac takes longer to answer than the sheet to close.
    expect(find.byType(ClipboardSendSheet), findsNothing);
    answer.complete();
    await settle(tester);
    expect(find.text('Sent to MacBook Pro.'), findsOneWidget);
  });

  testWidgets('adds a device with the code it shows', (tester) async {
    final state = await start(tester, paired: false);
    final other = (await tester.runAsync(
      () => startAppState(lan, host: macHost),
    ))!;
    addTearDown(other.dispose);
    other.identity.name = 'Studio PC';
    final code = other.startHosting();

    await openDevices(tester, state);
    await tester.tap(find.text('Add a device'));
    await settle(tester);
    state.sweptPeers = [
      Peer(
        id: other.identity.id,
        name: 'Studio PC',
        host: macHost,
        port: 51888,
      ),
    ];
    await tester.enterText(find.byType(TextField), code);
    await settle(tester);
    await tester.tap(find.text('Pair'));
    await settle(tester);
    expect(find.text(other.hostComparison!.confirmCode), findsOneWidget);

    await tester.tap(find.text('Numbers match'));
    other.confirmHostedPairing();
    await settle(tester);
    expect(find.text('Paired with Studio PC.'), findsOneWidget);
    expect(find.text('Your devices'), findsOneWidget);
    expect(find.text('Studio PC'), findsOneWidget);
  });

  testWidgets('going back ends a pairing that is still connecting', (
    tester,
  ) async {
    final state = await start(tester, paired: false);
    final other = (await tester.runAsync(
      () => startAppState(lan, host: macHost),
    ))!;
    addTearDown(other.dispose);
    final code = other.startHosting();
    lan.unansweredPath = '/v1/pair/reveal';

    await openDevices(tester, state);
    await tester.tap(find.text('Add a device'));
    await settle(tester);
    state.sweptPeers = [
      Peer(
        id: other.identity.id,
        name: 'Studio PC',
        host: macHost,
        port: 51888,
      ),
    ];
    await tester.enterText(find.byType(TextField), code);
    await settle(tester);
    await tester.tap(find.text('Pair'));
    await settle(tester);
    expect(find.text('Connecting…'), findsOneWidget);
    expect(other.hostComparison, isNotNull);

    await tester.tap(find.byTooltip('Back'));
    await settle(tester);
    expect(state.joinInProgress, isFalse);
    expect(state.lastError, isNull);
    expect(other.hostComparison, isNull);
  });

  testWidgets('a code is only valid while its page is open', (tester) async {
    final state = await start(tester, paired: false);
    await openDevices(tester, state);
    await tester.tap(find.text('Add a device'));
    await settle(tester);
    await tester.tap(find.text('Show a code'));
    await settle(tester);
    expect(find.text(state.hostCode!), findsOneWidget);
    expect(find.textContaining('Expires in 2:5'), findsOneWidget);

    await tester.tap(find.byTooltip('Back'));
    await settle(tester);
    expect(state.hostCode, isNull);
  });
}
