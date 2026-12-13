import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frek_app/src/agent/frames.dart';
import 'package:frek_app/src/agent/protocol.dart';
import 'package:frek_app/src/agent/transport.dart';
import 'package:frek_app/src/state/app_model.dart';
import 'package:frek_app/src/state/menu_bar.dart';
import 'package:frek_app/src/state/settings.dart';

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

class MemorySettings implements SignalingSettings, StreamPreferenceSettings {
  String url = 'ws://127.0.0.1:8787/ws';
  StreamPreferences stored = const StreamPreferences();

  @override
  Future<String> loadSignalingUrl() async => url;

  @override
  Future<void> saveSignalingUrl(String value) async => url = value;

  @override
  Future<StreamPreferences> loadStreamPreferences() async => stored;

  @override
  Future<void> saveStreamPreferences(StreamPreferences preferences) async => stored = preferences;
}

class MemoryPeers implements PeerHistory {
  @override
  Future<List<RecentPeer>> load() async => <RecentPeer>[];

  @override
  Future<List<RecentPeer>> record(List<RecentPeer> current, RecentPeer peer) async => <RecentPeer>[];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('frek/menubar');
  late List<MethodCall> pushed;
  late FakeTransport transport;
  late AppModel model;
  late Directory dir;

  setUp(() {
    pushed = <MethodCall>[];
    transport = FakeTransport();
    dir = Directory.systemTemp.createTempSync('frek-menubar');
    model = AppModel(
      transportFactory: (_) => transport,
      settings: MemorySettings(),
      peers: MemoryPeers(),
      clock: () => DateTime(2026, 12, 13, 12),
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          pushed.add(call);
          if (call.method == 'loginItemStatus' || call.method == 'setLoginItem') {
            return <String, Object?>{
              'available': true,
              'enabled': call.arguments is Map && (call.arguments as Map)['enabled'] == true,
              'detail': 'Oturum açtığınızda Frek Remote başlar.',
            };
          }
          return null;
        });
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    model.dispose();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  Map<String, Object?> lastUpdate() => Map<String, Object?>.from(
    pushed.lastWhere((call) => call.method == 'update').arguments as Map,
  );

  test('the status item is fed from agent events, not from guesses', () async {
    final bridge = MenuBarBridge();
    addTearDown(bridge.dispose);
    await model.initialize();
    bridge.bind(model);
    await Future<void>.delayed(Duration.zero);
    expect(pushed.first.method, 'update');
    expect(lastUpdate()['hosting'], isFalse);
    expect(lastUpdate()['tooltip'], 'Frek Remote · hazır');

    transport.emit(const ReadyEvent(version: '0.1.0', platform: 'macos'));
    transport.emit(const HostReadyEvent(deviceId: '123456789', password: 'ABCD2345'));
    await model.startHosting();
    await Future<void>.delayed(Duration.zero);
    expect(lastUpdate()['hosting'], isTrue);
    expect(lastUpdate()['password'], 'ABCD2345');
    expect(lastUpdate()['tooltip'], 'Frek Remote · erişim açık');
  });

  test('the menu can open access, and a copied password is only logged when it is current', () async {
    final bridge = MenuBarBridge();
    addTearDown(bridge.dispose);
    await model.initialize();
    bridge.bind(model);
    await Future<void>.delayed(Duration.zero);

    transport.emit(const ReadyEvent(version: '0.1.0', platform: 'macos'));
    await Future<void>.delayed(Duration.zero);

    transport.sent.clear();
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          channel.name,
          channel.codec.encodeMethodCall(const MethodCall('toggleHost')),
          (_) {},
        );
    await Future<void>.delayed(Duration.zero);
    expect(model.hostPhase, HostPhase.opening);
    expect(transport.sent.map((c) => c['type']), contains('host.start'));

    transport.emit(const HostReadyEvent(deviceId: '123456789', password: 'ABCD2345'));
    await Future<void>.delayed(Duration.zero);

    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(const MethodCall('passwordCopied', 'ZZZZ9999')),
      (_) {},
    );
    await Future<void>.delayed(Duration.zero);
    expect(model.activity.any((a) => a.text.contains('panoya kopyalandı')), isFalse);

    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(const MethodCall('passwordCopied', 'ABCD2345')),
      (_) {},
    );
    await Future<void>.delayed(Duration.zero);
    expect(model.activity.any((a) => a.text.contains('panoya kopyalandı')), isTrue);
  });

  test('the login item is reported from what macOS says', () async {
    final bridge = MenuBarBridge();
    addTearDown(bridge.dispose);
    bridge.bind(model);
    await Future<void>.delayed(Duration.zero);

    final initial = await bridge.loginItemStatus();
    expect(initial.available, isTrue);
    expect(initial.enabled, isFalse);

    final enabled = await bridge.setLoginItem(true);
    expect(enabled.enabled, isTrue);
    expect(enabled.detail, contains('Oturum açtığınızda'));
  });
}
