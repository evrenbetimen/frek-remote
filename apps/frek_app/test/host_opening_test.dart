import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frek_app/src/agent/frames.dart';
import 'package:frek_app/src/agent/protocol.dart';
import 'package:frek_app/src/agent/transport.dart';
import 'package:frek_app/src/launch_options.dart';
import 'package:frek_app/src/state/settings.dart';
import 'package:frek_app/src/ui/app.dart';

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

class MemorySettings implements SignalingSettings {
  @override
  Future<String> loadSignalingUrl() async => 'ws://127.0.0.1:8787/ws';

  @override
  Future<void> saveSignalingUrl(String value) async {}
}

class MemoryPeers implements PeerHistory {
  @override
  Future<List<RecentPeer>> load() async => <RecentPeer>[];

  @override
  Future<List<RecentPeer>> record(List<RecentPeer> current, RecentPeer peer) async => <RecentPeer>[];
}

void main() {
  late FakeTransport transport;

  // One second past the shell's budget, so the expiry has certainly fired.
  const pastBudget = Duration(seconds: 9);

  setUp(() {
    transport = FakeTransport();
  });

  Future<void> pumpShell(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1480, 940);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      FrekApp(
        transportFactory: (_) => transport,
        settings: MemorySettings(),
        peers: MemoryPeers(),
        options: const LaunchOptions(),
      ),
    );
    await tester.pumpAndSettle();
    transport.emit(const ReadyEvent(version: '0.1.0', platform: 'macos'));
    await tester.pumpAndSettle();
  }

  Future<void> tapOpen(WidgetTester tester) async {
    await tester.ensureVisible(find.text('Erişime aç'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Erişime aç'));
    await tester.pump();
  }

  testWidgets('an agent that restarts mid-request says so instead of spinning', (tester) async {
    await pumpShell(tester);
    transport.emit(const PermissionsEvent(screen: true, input: true));
    await tester.pumpAndSettle();

    transport.sent.clear();
    await tapOpen(tester);
    expect(transport.sent.map((c) => c['type']), contains('host.start'));

    // The replacement process never receives the command that was in flight.
    transport.statesCtrl.add(AgentTransportState.restarting);
    await tester.pumpAndSettle();

    expect(find.text('Erişim açılamadı'), findsOneWidget);
    expect(find.textContaining('Ajan tam bu sırada yeniden başladı'), findsOneWidget);
    // It is not still pretending to open.
    expect(find.text('Erişim açılıyor…'), findsNothing);
  });

  testWidgets('the retry clears the message and follows a live host', (tester) async {
    await pumpShell(tester);
    transport.emit(const PermissionsEvent(screen: true, input: true));
    await tester.pumpAndSettle();

    await tapOpen(tester);
    await tester.pump(pastBudget);
    await tester.pumpAndSettle();
    expect(find.text('Erişim açılamadı'), findsOneWidget);
    expect(
      find.text(
        'Ajan 8 saniye içinde yanıt vermedi. Ajan çalışıyor mu, kontrol edip yeniden deneyin.',
      ),
      findsOneWidget,
    );

    transport.sent.clear();
    await tester.ensureVisible(find.text('Yeniden dene'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Yeniden dene'));
    await tester.pump();
    expect(transport.sent.map((c) => c['type']), contains('host.start'));
    expect(find.text('Erişim açılamadı'), findsNothing);

    transport.emit(const HostReadyEvent(deviceId: '123456789', password: 'ABCD2345'));
    await tester.pumpAndSettle();
    // Password on the card and the activity line that announced it.
    expect(find.text('ABCD2345'), findsWidgets);
  });
}
