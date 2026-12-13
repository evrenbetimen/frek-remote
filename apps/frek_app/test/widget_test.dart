import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frek_app/src/agent/frames.dart';
import 'package:frek_app/src/agent/protocol.dart';
import 'package:frek_app/src/agent/transport.dart';
import 'package:frek_app/src/agent/video_decoder.dart';
import 'package:frek_app/src/launch_options.dart';
import 'package:frek_app/src/state/settings.dart';
import 'package:frek_app/src/ui/app.dart';
import 'package:frek_app/src/ui/widgets/stage.dart';

class StubTransport implements AgentTransport {
  final StreamController<UiEvent> eventsCtrl = StreamController<UiEvent>.broadcast();
  final StreamController<VideoFrame> videoCtrl = StreamController<VideoFrame>.broadcast();
  final StreamController<String> logsCtrl = StreamController<String>.broadcast();
  final StreamController<AgentTransportState> statesCtrl =
      StreamController<AgentTransportState>.broadcast();

  final List<Map<String, Object?>> sent = <Map<String, Object?>>[];

  void emit(UiEvent event) => eventsCtrl.add(event);

  @override
  Stream<UiEvent> get events => eventsCtrl.stream;

  @override
  Stream<VideoFrame> get video => videoCtrl.stream;

  @override
  Stream<String> get logs => logsCtrl.stream;

  @override
  Stream<AgentTransportState> get states => statesCtrl.stream;

  @override
  AgentTransportState get currentState => AgentTransportState.running;

  @override
  Future<void> start() async => statesCtrl.add(AgentTransportState.running);

  @override
  void send(Map<String, Object?> command) => sent.add(command);

  @override
  Future<void> close() async {}
}

class StubDecoder implements VideoDecoder {
  final StreamController<DecoderFrameReport> framesCtrl =
      StreamController<DecoderFrameReport>.broadcast();
  final StreamController<String> errorsCtrl = StreamController<String>.broadcast();

  @override
  int? get textureId => 7;

  @override
  Stream<DecoderFrameReport> get frames => framesCtrl.stream;

  @override
  Stream<String> get errors => errorsCtrl.stream;

  @override
  Future<void> push(VideoFrame frame) async {}

  @override
  Future<void> corruptNextFrame() async {}

  @override
  Future<void> dispose() async {
    await framesCtrl.close();
    await errorsCtrl.close();
  }
}

class MemorySettings implements SignalingSettings {
  MemorySettings([this.url = 'ws://127.0.0.1:8787/ws']);

  String url;

  @override
  Future<String> loadSignalingUrl() async => url;

  @override
  Future<void> saveSignalingUrl(String value) async => url = value;
}

class MemoryPeers implements PeerHistory {
  List<RecentPeer> peers = <RecentPeer>[];

  @override
  Future<List<RecentPeer>> load() async => peers;

  @override
  Future<List<RecentPeer>> record(List<RecentPeer> current, RecentPeer peer) async {
    peers = [peer, ...current.where((p) => p.deviceId != peer.deviceId)];
    return peers;
  }
}

void main() {
  late StubTransport transport;

  setUp(() {
    transport = StubTransport();
  });

  Future<void> pumpShell(WidgetTester tester, {VideoDecoderFactory? decoderFactory}) async {
    // A macOS-typical window; the shell is a three-column layout.
    tester.view.physicalSize = const Size(1480, 940);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      FrekApp(
        transportFactory: (_) => transport,
        decoderFactory: decoderFactory,
        settings: MemorySettings(),
        peers: MemoryPeers(),
        options: const LaunchOptions(),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('renders the branded shell with the real panels', (tester) async {
    await pumpShell(tester);

    expect(find.text('Frek Remote'), findsOneWidget);
    expect(find.text('Bu cihaza erişim'), findsOneWidget);
    expect(find.text('Uzak cihaza bağlan'), findsOneWidget);
    expect(find.text('Son cihazlar'), findsOneWidget);
    expect(find.text('Olay akışı'), findsOneWidget);
    expect(find.text('Bağlantı yok'), findsOneWidget);
    expect(find.text('Signaling yok'), findsOneWidget);

    // The agent is asked for permissions as soon as it comes up.
    expect(transport.sent.first['type'], 'permissions.check');
  });

  testWidgets('shows identity and password once the agent reports them', (tester) async {
    await pumpShell(tester);
    transport.emit(const ReadyEvent(version: '0.1.0', platform: 'macos'));
    transport.emit(const HostReadyEvent(deviceId: '123456789', password: 'ABCD2345'));
    await tester.pumpAndSettle();

    expect(find.text('123 456 789'), findsWidgets);
    expect(find.text('ABCD2345'), findsWidgets);
    expect(find.text('Açık'), findsWidgets);
  });

  testWidgets('the host button sends host.start', (tester) async {
    await pumpShell(tester);
    transport.emit(const ReadyEvent(version: '0.1.0', platform: 'macos'));
    await tester.pumpAndSettle();

    expect(find.text('Erişime aç'), findsOneWidget);
    await tester.ensureVisible(find.text('Erişime aç'));
    await tester.pump();
    await tester.tap(find.text('Erişime aç'));
    await tester.pump();

    expect(transport.sent.map((c) => c['type']), contains('host.start'));
    final command = transport.sent.lastWhere((c) => c['type'] == 'host.start');
    expect(command['allowControl'], isTrue);
    expect(find.text('Açılıyor'), findsWidgets);
  });

  testWidgets('the connect form rejects a malformed identity', (tester) async {
    await pumpShell(tester);
    transport.emit(const ReadyEvent(version: '0.1.0', platform: 'macos'));
    await tester.pumpAndSettle();

    await tester.enterText(find.widgetWithText(TextFormField, 'Kimlik'), '12345');
    await tester.enterText(find.widgetWithText(TextFormField, 'Şifre'), 'ABCD2345');
    await tester.ensureVisible(find.text('Bağlan'));
    await tester.pump();
    await tester.tap(find.text('Bağlan'));
    await tester.pump();

    expect(find.text('Kimlik 9 haneli olmalı.'), findsOneWidget);
    expect(transport.sent.where((c) => c['type'] == 'viewer.connect'), isEmpty);
  });

  testWidgets('a valid connect form sends viewer.connect with a normalised password', (
    tester,
  ) async {
    await pumpShell(tester);
    transport.emit(const ReadyEvent(version: '0.1.0', platform: 'macos'));
    await tester.pumpAndSettle();

    await tester.enterText(find.widgetWithText(TextFormField, 'Kimlik'), '123 456 789');
    await tester.enterText(find.widgetWithText(TextFormField, 'Şifre'), 'abcd2345');
    await tester.ensureVisible(find.text('Bağlan'));
    await tester.pump();
    await tester.tap(find.text('Bağlan'));
    await tester.pump();

    final command = transport.sent.lastWhere((c) => c['type'] == 'viewer.connect');
    expect(command['deviceId'], '123456789');
    expect(command['password'], 'ABCD2345');
  });

  testWidgets('a connected session shows transport and live counters', (tester) async {
    await pumpShell(tester);
    transport.emit(const ReadyEvent(version: '0.1.0', platform: 'macos'));
    transport.emit(const SignalingEvent(connected: true, deviceId: '123456789'));
    transport.emit(const SessionEvent(role: SessionRole.host, state: SessionState.connected));
    transport.emit(
      const StatsEvent(bitrateBps: 2400000, fps: 30, rttMs: 3, loss: 0, transport: LinkKind.quic),
    );
    await tester.pumpAndSettle();

    expect(find.text('Signaling bağlı'), findsOneWidget);
    expect(find.text('CANLI'), findsOneWidget);
    expect(find.text('2.4 Mb/s'), findsWidgets);
    expect(find.text('Direct QUIC (P2P)'), findsWidgets);
    expect(find.text('Ekranınız paylaşılıyor'), findsOneWidget);
  });

  testWidgets('a live viewer stage forwards pointer and keys only when allowed', (tester) async {
    await pumpShell(tester, decoderFactory: ({required codec, required width, required height}) async => StubDecoder());
    transport.emit(const ReadyEvent(version: '0.1.0', platform: 'macos'));
    transport.emit(const SessionEvent(role: SessionRole.viewer, state: SessionState.connected));
    transport.emit(
      const VideoConfigEvent(codec: 'hev1.1.6.L153.B0', width: 1920, height: 1080, fps: 30),
    );
    await tester.pumpAndSettle();

    expect(find.byType(Texture), findsOneWidget);
    // Control is not granted yet, so the shell says so and sends nothing.
    expect(find.text('KONTROL KAPALI'), findsOneWidget);
    transport.sent.clear();

    final centre = tester.getCenter(find.byType(Texture));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: centre);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(centre + const Offset(30, 10));
    await tester.pumpAndSettle();
    expect(transport.sent.where((c) => c['type'] == 'viewer.input'), isEmpty);

    transport.emit(const ControlEvent(allowed: true));
    await tester.pumpAndSettle();
    expect(find.text('KONTROL AÇIK'), findsOneWidget);

    await mouse.moveTo(centre + const Offset(40, 20));
    await tester.pumpAndSettle();
    final moves = transport.sent
        .where((c) => c['type'] == 'viewer.input')
        .map((c) => c['event'])
        .toList();
    expect(moves, isNotEmpty);
    expect(moves.last, contains('mouseMove'));

    // Clicking takes the keyboard: the remote sees a press and a release.
    await tester.tap(find.byType(Texture));
    await tester.pumpAndSettle();

    // Functional keys still travel as key codes, so shortcuts work.
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();

    final events = transport.sent
        .where((c) => c['type'] == 'viewer.input')
        .map((c) => c['event'])
        .toList();
    expect(events, contains(equals({'mouseButton': {'button': 'left', 'down': true}})));
    expect(events, contains(equals({'mouseButton': {'button': 'left', 'down': false}})));
    expect(events, contains(equals({'key': {'code': 'ArrowLeft', 'down': true}})));
    expect(events, contains(equals({'key': {'code': 'ArrowLeft', 'down': false}})));

    // A printable key is not a key code any more: it goes through the platform
    // text input, which is what makes dead keys and non-Latin layouts work.
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await tester.pumpAndSettle();
    expect(
      transport.sent
          .where((c) => c['type'] == 'viewer.input')
          .map((c) => c['event'])
          .where((e) => e is Map && e.containsKey('key')),
      isNot(contains(equals({'key': {'code': 'KeyA', 'down': true}}))),
    );

    // What the input method commits is what the remote receives, as text.
    await tester.enterText(find.byKey(remoteTextSurfaceKey), 'çğıöşü');
    await tester.pumpAndSettle();
    expect(
      transport.sent
          .where((c) => c['type'] == 'viewer.input')
          .map((c) => c['event']),
      contains(equals({'text': {'text': 'çğıöşü'}})),
    );

    // With control revoked the editable surface is gone again, so the local
    // window keeps its own keys.
    transport.emit(const ControlEvent(allowed: false));
    await tester.pumpAndSettle();
    expect(find.byKey(remoteTextSurfaceKey), findsNothing);
  });
}
