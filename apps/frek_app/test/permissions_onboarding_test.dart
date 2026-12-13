import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frek_app/src/agent/frames.dart';
import 'package:frek_app/src/agent/protocol.dart';
import 'package:frek_app/src/agent/transport.dart';
import 'package:frek_app/src/launch_options.dart';
import 'package:frek_app/src/state/app_model.dart';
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
  late Directory dir;
  late AppModel model;

  setUp(() {
    transport = FakeTransport();
    dir = Directory.systemTemp.createTempSync('frek-perm');
    model = AppModel(
      transportFactory: (_) => transport,
      settings: SettingsStore(file: File('${dir.path}/settings.json')),
      peers: RecentPeersStore(file: File('${dir.path}/peers.json')),
      clock: () => DateTime(2026, 12, 13, 12),
    );
  });

  tearDown(() async {
    await model.initialize().catchError((_) => null);
    model.dispose();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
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

  testWidgets('the card lists both permissions in order, with the pane a user must open', (
    tester,
  ) async {
    await pumpShell(tester);
    transport.emit(const PermissionsEvent(screen: false, input: false));
    await tester.pumpAndSettle();

    expect(find.text('İZİNLER'), findsOneWidget);
    expect(find.text('Ekran Kaydı'), findsOneWidget);
    expect(find.text('Erişilebilirlik'), findsOneWidget);
    expect(
      find.text('Sistem Ayarları › Gizlilik ve Güvenlik › Ekran Kaydı'),
      findsOneWidget,
    );
    // The one step the app cannot do for the user says so, and where.
    expect(find.text('elle'), findsOneWidget);
    expect(
      find.textContaining('Sistem Ayarları › Gizlilik ve Güvenlik › Erişilebilirlik — uygulama'),
      findsOneWidget,
    );
  });

  testWidgets('a probe that fails names the capture layer\'s reason', (tester) async {
    await pumpShell(tester);
    transport.emit(const PermissionsEvent(screen: true, input: true));
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('Yakalamayı dene'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Yakalamayı dene'));
    await tester.pump();
    expect(transport.sent.where((c) => c['type'] == 'capture.probe'), hasLength(1));
    expect(find.text('Ekran yakalamayı deniyorum…'), findsOneWidget);

    transport.emit(
      const CaptureProbeEvent(
        ok: false,
        reason: 'screen capture permission denied: display image unavailable (permission revoked?)',
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Ekran Kaydı çalışmıyor · screen capture permission denied'),
      findsOneWidget,
    );
  });

  testWidgets('a probe that works still names a missing Accessibility grant', (tester) async {
    await pumpShell(tester);
    transport.emit(const PermissionsEvent(screen: true, input: false));
    transport.emit(const InputAvailableEvent(available: false));
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('Yakalamayı dene'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Yakalamayı dene'));
    await tester.pump();
    transport.emit(const CaptureProbeEvent(ok: true, width: 1280, height: 720));
    await tester.pumpAndSettle();

    expect(find.textContaining('Yakalama çalışıyor · Erişilebilirlik kapalı'), findsOneWidget);
  });

  testWidgets('an agent that ignores the probe is reported as unable to prove it', (
    tester,
  ) async {
    await pumpShell(tester);
    transport.emit(const PermissionsEvent(screen: true, input: true));
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('Yakalamayı dene'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Yakalamayı dene'));
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();

    expect(find.textContaining('Bu ajan yakalama testini yanıtlamıyor'), findsOneWidget);
  });

  testWidgets('a host session killed by a revoked permission says so and offers a retry', (
    tester,
  ) async {
    await pumpShell(tester);
    transport.emit(const PermissionsEvent(screen: true, input: true));
    transport.emit(const HostReadyEvent(deviceId: '123456789', password: 'ABCD2345'));
    await tester.pumpAndSettle();

    transport.emit(
      const SessionEvent(
        role: SessionRole.host,
        state: SessionState.connected,
        peer: '987654321',
      ),
    );
    await tester.pumpAndSettle();

    transport.emit(
      const SessionEvent(
        role: SessionRole.host,
        state: SessionState.ended,
        reason: 'capture: screen capture permission denied: display image unavailable '
            '(permission revoked?)',
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Ekran Kaydı izni geri alınmış görünüyor'), findsOneWidget);

    transport.sent.clear();
    await tester.ensureVisible(find.text('Erişimi yeniden aç'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Erişimi yeniden aç'));
    await tester.pump();
    expect(transport.sent.map((c) => c['type']), contains('host.start'));
    // Asking again clears the banner instead of leaving a stale accusation.
    expect(find.text('Ekran Kaydı izni geri alınmış görünüyor'), findsNothing);
  });

  testWidgets('the structured capture error wins over the session-end string', (tester) async {
    await pumpShell(tester);
    transport.emit(const PermissionsEvent(screen: true, input: true));
    transport.emit(const HostReadyEvent(deviceId: '123456789', password: 'ABCD2345'));
    await tester.pumpAndSettle();

    const fromString = 'capture: screen capture permission denied: display image unavailable '
        '(permission revoked?)';
    transport.emit(
      const SessionEvent(
        role: SessionRole.host,
        state: SessionState.ended,
        reason: fromString,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Ekran Kaydı çalışmıyor · $fromString'), findsOneWidget);

    // The core's own error is the better word for the same loss.
    const fromEvent = 'screen capture permission denied: Screen Recording is off';
    transport.emit(const ErrorEvent(code: 'capture_permission', message: fromEvent));
    await tester.pumpAndSettle();
    expect(find.text('Ekran Kaydı çalışmıyor · $fromEvent'), findsOneWidget);
    expect(find.text('Ekran Kaydı çalışmıyor · $fromString'), findsNothing);
    expect(find.textContaining('kaynak: ajan hatası capture_permission'), findsOneWidget);

    // A later string must not overwrite the event's reason.
    const later = 'capture: screen capture permission denied: something else entirely';
    transport.emit(
      const SessionEvent(
        role: SessionRole.host,
        state: SessionState.ended,
        reason: later,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Ekran Kaydı çalışmıyor · $fromEvent'), findsOneWidget);
    // The session log still records what the agent said; only one capture-loss
    // line exists, and it is the event's.
    expect(find.text('Ekran Kaydı izni geri alınmış görünüyor'), findsOneWidget);
  });

  test('the capture loss records where its reason came from', () async {
    await model.initialize();
    const fromString = 'capture: screen capture permission denied: display image unavailable '
        '(permission revoked?)';
    const fromEvent = 'screen capture permission denied: Screen Recording is off';

    transport.emit(
      const SessionEvent(
        role: SessionRole.host,
        state: SessionState.ended,
        reason: fromString,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(model.capturePermissionLost, isTrue);
    expect(model.captureLossSource, CaptureLossSource.reason);
    expect(model.captureProbeReason, fromString);
    expect(model.activity.any((a) => a.text.contains('kaynak: oturum bitiş nedeni')), isTrue);

    transport.emit(const ErrorEvent(code: 'capture_permission', message: fromEvent));
    await Future<void>.delayed(Duration.zero);
    expect(model.captureLossSource, CaptureLossSource.event);
    expect(model.captureProbeReason, fromEvent);
    expect(model.activity.any((a) => a.text.contains('kaynak: ajan hatası capture_permission')), isTrue);

    // A later string for the same loss never replaces the event's reason.
    transport.emit(
      const SessionEvent(
        role: SessionRole.host,
        state: SessionState.ended,
        reason: 'capture: screen capture permission denied: later attempt',
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(model.captureProbeReason, fromEvent);
    expect(model.captureLossSource, CaptureLossSource.event);
    // No third capture-loss line: the late string was folded into the event's.
    expect(model.activity.where((a) => a.text.contains('kaynak: oturum bitiş nedeni')).length, 1);
  });
}
