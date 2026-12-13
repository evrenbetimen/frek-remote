import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frek_app/src/agent/frames.dart';
import 'package:frek_app/src/agent/input.dart';
import 'package:frek_app/src/agent/protocol.dart';
import 'package:frek_app/src/agent/transport.dart';
import 'package:frek_app/src/agent/video_decoder.dart';
import 'package:frek_app/src/launch_options.dart';
import 'package:frek_app/src/state/app_model.dart';
import 'package:frek_app/src/state/settings.dart';
import 'package:frek_app/src/ui/app.dart';
import 'package:frek_app/src/ui/app_scope.dart';
import 'package:frek_app/src/ui/widgets/stage.dart';

class FakeTransport implements AgentTransport {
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
  String url = 'ws://127.0.0.1:8787/ws';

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
  late FakeTransport transport;

  setUp(() => transport = FakeTransport());

  Future<AppModel> pumpShell(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1480, 940);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      FrekApp(
        transportFactory: (_) => transport,
        decoderFactory: ({required String codec, required int width, required int height}) async =>
            StubDecoder(),
        settings: MemorySettings(),
        peers: MemoryPeers(),
        options: const LaunchOptions(),
      ),
    );
    await tester.pumpAndSettle();
    transport.emit(const ReadyEvent(version: '0.1.0', platform: 'macos'));
    transport.emit(const VideoConfigEvent(codec: 'h264', width: 640, height: 360, fps: 30));
    transport.emit(const ControlEvent(allowed: true));
    transport.emit(const SessionEvent(role: SessionRole.viewer, state: SessionState.connected));
    transport.emit(
      const StatsEvent(bitrateBps: 1, fps: 30, rttMs: 1, loss: 0, transport: LinkKind.quic),
    );
    await tester.pumpAndSettle();
    return tester.widget<AppScope>(find.byType(AppScope)).notifier!;
  }

  /// DOM codes of the raw key events the shell forwarded.
  List<String> keyCodesSent() => transport.sent
      .where((c) => c['type'] == 'viewer.input' && c['event'] is Map)
      .map((c) => (c['event'] as Map)['key'])
      .whereType<Map>()
      .map((k) => k['code'] as String)
      .toList();

  /// Text envelopes the shell forwarded (`{text: {text: …}}`).
  Iterable<Map<String, Object?>> keyEnvelopes() => transport.sent.where((command) {
    if (command['type'] != 'viewer.input') return false;
    final event = command['event'];
    return event is Map && event.containsKey('text');
  });

  testWidgets('the keyboard starts on the stage and reaches the remote', (tester) async {
    final model = await pumpShell(tester);
    final surface = tester.widget<TextField>(find.byKey(remoteTextSurfaceKey));
    surface.focusNode!.requestFocus();
    await tester.pumpAndSettle();
    expect(model.keyboardOnStage, isTrue);

    final before = keyEnvelopes().length;
    expect(model.sendInput(textEvent('a')), isTrue);
    expect(keyEnvelopes().length, before + 1);
  });

  testWidgets('the panel chord takes the keyboard and nothing is forwarded', (tester) async {
    final model = await pumpShell(tester);
    final surface = tester.widget<TextField>(find.byKey(remoteTextSurfaceKey));
    surface.focusNode!.requestFocus();
    await tester.pumpAndSettle();
    expect(model.keyboardOnStage, isTrue);

    // Ctrl+Alt+K is the local handoff; the stage says so and stops forwarding.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();

    expect(model.keyboardOnStage, isFalse);
    expect(surface.focusNode!.hasFocus, isFalse);
    expect(find.text('Klavye panelde · Esc ile dön'), findsOneWidget);

    final before = keyEnvelopes().length;
    expect(model.sendInput(textEvent('a')), isFalse);
    expect(model.sendInput(keyEvent(PhysicalKeyboardKey.keyA, down: true)), isFalse);
    expect(keyEnvelopes().length, before);
    // A pointer event is still the stage's: a click is how it takes the keyboard back.
    expect(model.sendInput(mouseMoveEvent(const Offset(10, 10))), isTrue);
  });

  testWidgets('Escape hands the keyboard back to the stage', (tester) async {
    final model = await pumpShell(tester);
    final surface = tester.widget<TextField>(find.byKey(remoteTextSurfaceKey));
    surface.focusNode!.requestFocus();
    await tester.pumpAndSettle();

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(model.keyboardOnStage, isFalse);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(model.keyboardOnStage, isTrue);
    expect(surface.focusNode!.hasFocus, isTrue);
    expect(find.text('Klavye uzakta'), findsOneWidget);
    expect(model.sendInput(textEvent('a')), isTrue);
  });

  testWidgets('Escape from another panel control also returns to the stage', (tester) async {
    final model = await pumpShell(tester);
    final surface = tester.widget<TextField>(find.byKey(remoteTextSurfaceKey));
    surface.focusNode!.requestFocus();
    await tester.pumpAndSettle();

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(model.keyboardOnStage, isFalse);

    // Move on to a control outside the transfer panel, then Escape: the shell
    // catches it so nobody is stranded in the chrome.
    await tester.tap(find.text('İzinleri iste'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(model.keyboardOnStage, isTrue);
    expect(surface.focusNode!.hasFocus, isTrue);
  });

  testWidgets('Tab stays the remote\'s while control is on', (tester) async {
    final model = await pumpShell(tester);
    final surface = tester.widget<TextField>(find.byKey(remoteTextSurfaceKey));
    surface.focusNode!.requestFocus();
    await tester.pumpAndSettle();

    final before = keyCodesSent().length;
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();

    expect(
      keyCodesSent().length,
      greaterThan(before),
      reason: 'Tab must reach the remote, not move local focus',
    );
    expect(keyCodesSent(), contains('Tab'));
    expect(model.keyboardOnStage, isTrue);
    expect(surface.focusNode!.hasFocus, isTrue);
  });
}
