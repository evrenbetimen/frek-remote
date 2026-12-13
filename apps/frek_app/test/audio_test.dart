import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:frek_app/src/agent/frames.dart';
import 'package:frek_app/src/agent/protocol.dart';
import 'package:frek_app/src/agent/transport.dart';
import 'package:frek_app/src/state/app_model.dart';
import 'package:frek_app/src/state/settings.dart';

class AudioTransport implements AgentTransport {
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
  Future<List<RecentPeer>> record(List<RecentPeer> current, RecentPeer peer) async =>
      <RecentPeer>[peer, ...current];
}

void main() {
  late AudioTransport transport;
  late AppModel model;

  setUp(() async {
    transport = AudioTransport();
    model = AppModel(
      transportFactory: (_) => transport,
      settings: MemorySettings(),
      peers: MemoryPeers(),
    );
    await model.initialize();
    transport.emit(const ReadyEvent(version: '0.1.0', platform: 'macos'));
    await Future<void>.delayed(Duration.zero);
    transport.sent.clear();
  });

  tearDown(() => model.dispose());

  test('audio is unknown until the agent speaks', () {
    expect(model.audioEnabledFor(SessionRole.host), isNull);
    expect(model.audioCapturingFor(SessionRole.host), isFalse);
    expect(model.audioReasonFor(SessionRole.host), isNull);
  });

  test('the switch renders the agent state, never the request', () async {
    model.startHosting();
    transport.emit(const HostReadyEvent(deviceId: '123456789', password: 'ABCD2345'));
    await Future<void>.delayed(Duration.zero);
    transport.sent.clear();

    model.setHostAudio(true);
    expect(transport.sent.single['type'], 'host.setAudio');
    expect(transport.sent.single['enabled'], isTrue);
    // Nothing changed locally: only the agent may claim audio is on.
    expect(model.audioEnabledFor(SessionRole.host), isNull);

    transport.emit(const AudioEvent(role: SessionRole.host, enabled: true, capturing: false));
    await Future<void>.delayed(Duration.zero);
    expect(model.audioEnabledFor(SessionRole.host), isTrue);
    expect(model.audioCapturingFor(SessionRole.host), isFalse);

    transport.emit(const AudioEvent(role: SessionRole.host, enabled: true, capturing: true));
    await Future<void>.delayed(Duration.zero);
    expect(model.audioCapturingFor(SessionRole.host), isTrue);
  });

  test('a refused audio request explains itself', () async {
    model.startHosting();
    transport.emit(const HostReadyEvent(deviceId: '123456789', password: 'ABCD2345'));
    await Future<void>.delayed(Duration.zero);

    transport.emit(
      const AudioEvent(role: SessionRole.host, enabled: false, capturing: false, reason: 'bu arka uçta ses yakalama yok'),
    );
    await Future<void>.delayed(Duration.zero);

    expect(model.audioEnabledFor(SessionRole.host), isFalse);
    expect(model.audioReasonFor(SessionRole.host), 'bu arka uçta ses yakalama yok');
    expect(
      model.activity.any((e) => e.text.contains('bu arka uçta ses yakalama yok')),
      isTrue,
    );
  });

  test('a viewer mutes only through the agent', () async {
    model.connect(deviceId: '123456789', password: 'ABCD2345');
    transport.emit(const SessionEvent(role: SessionRole.viewer, state: SessionState.connected));
    await Future<void>.delayed(Duration.zero);
    transport.sent.clear();

    model.setViewerAudio(false);
    expect(transport.sent.single['type'], 'viewer.setAudio');
    expect(transport.sent.single['enabled'], isFalse);
    expect(model.audioEnabledFor(SessionRole.host), isNull);

    transport.emit(const AudioEvent(role: SessionRole.host, enabled: false, capturing: false));
    await Future<void>.delayed(Duration.zero);
    expect(model.audioEnabledFor(SessionRole.host), isFalse);
  });

  test('host and viewer audio never overwrite each other', () async {
    transport.emit(const AudioEvent(role: SessionRole.viewer, enabled: true, capturing: true));
    transport.emit(const AudioEvent(role: SessionRole.host, enabled: false, capturing: false));
    await Future<void>.delayed(Duration.zero);

    expect(model.audioEnabledFor(SessionRole.viewer), isTrue);
    expect(model.audioCapturingFor(SessionRole.viewer), isTrue);
    expect(model.audioEnabledFor(SessionRole.host), isFalse);
  });

  test('session teardown resets audio to unknown', () async {
    transport.emit(const AudioEvent(role: SessionRole.host, enabled: true, capturing: true));
    await Future<void>.delayed(Duration.zero);
    expect(model.audioEnabledFor(SessionRole.host), isTrue);

    transport.emit(const HostStoppedEvent());
    await Future<void>.delayed(Duration.zero);
    expect(model.audioEnabledFor(SessionRole.host), isNull);
    expect(model.audioCapturingFor(SessionRole.host), isFalse);
  });
}
