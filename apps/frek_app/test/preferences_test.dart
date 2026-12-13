import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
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

class MemorySettings implements SignalingSettings, StreamPreferenceSettings {
  StreamPreferences stored = const StreamPreferences();

  @override
  Future<String> loadSignalingUrl() async => 'ws://127.0.0.1:8787/ws';

  @override
  Future<void> saveSignalingUrl(String value) async {}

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
  group('settings.json', () {
    late Directory dir;
    late SettingsStore store;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('frek-prefs');
      store = SettingsStore(file: File('${dir.path}/settings.json'));
    });

    tearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });

    test('a stream preference survives a server change', () async {
      await store.saveStreamPreferences(
        const StreamPreferences(codec: StreamCodec.h264, quality: StreamQuality.saver),
      );
      await store.saveSignalingUrl('ws://127.0.0.1:8787');

      final reloaded = await store.loadStreamPreferences();
      expect(reloaded.codec, StreamCodec.h264);
      expect(reloaded.quality, StreamQuality.saver);
      expect(await store.loadSignalingUrl(), 'ws://127.0.0.1:8787/ws');

      final raw = jsonDecode(await File('${dir.path}/settings.json').readAsString());
      expect(raw, isA<Map<String, Object?>>());
      expect((raw as Map<String, Object?>)['signalingUrl'], 'ws://127.0.0.1:8787');
      expect((raw['stream'] as Map<String, Object?>)['codec'], 'h264');
    });

    test('an unknown or missing stream block falls back to the core defaults', () async {
      await File('${dir.path}/settings.json').writeAsString('{"stream":{"codec":"av1"}}');
      final loaded = await store.loadStreamPreferences();
      expect(loaded.codec, StreamCodec.auto);
      expect(loaded.quality, StreamQuality.sharp);
    });

    test('the flags are exactly what the agent accepts', () {
      const prefs = StreamPreferences(codec: StreamCodec.h265, quality: StreamQuality.balanced);
      expect(prefs.agentArgs, [
        '--codec',
        'h265',
        '--max-bitrate-kbps',
        '12000',
        '--max-fps',
        '60',
      ]);
    });
  });

  group('preferences dialog', () {
    late FakeTransport transport;
    late MemorySettings settings;

    setUp(() {
      transport = FakeTransport();
      settings = MemorySettings();
      // This build has no menu-bar host: answer like a test host that cannot
      // read the login item, so the row has to say so.
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('frek/menubar'),
        (call) async => call.method == 'loginItemStatus' || call.method == 'setLoginItem'
            ? <String, Object?>{
                'available': false,
                'enabled': false,
                'detail': 'Bu yapıda menü çubuğu köprüsü yok.',
              }
            : null,
      );
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('frek/menubar'),
        null,
      );
    });

    testWidgets('saving a codec preference reaches the next agent process', (tester) async {
      tester.view.physicalSize = const Size(1480, 940);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        FrekApp(
          transportFactory: (_) => transport,
          settings: settings,
          peers: MemoryPeers(),
          options: const LaunchOptions(),
        ),
      );
      await tester.pumpAndSettle();
      transport.emit(const ReadyEvent(version: '0.1.0', platform: 'macos'));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Tercihler'));
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.pumpAndSettle();

      expect(find.text('YAYIN TERCİHİ'), findsOneWidget);
      // No menu-bar host in a test build: the row must say so, not pretend.
      expect(find.text('Bu yapıda kullanılamıyor'), findsOneWidget);
      expect(find.text('Bu yapıda menü çubuğu köprüsü yok.'), findsOneWidget);

      await tester.tap(find.text('H.264'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Veri tasarrufu'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Kaydet'));
      await tester.pumpAndSettle();

      expect(settings.stored.codec, StreamCodec.h264);
      expect(settings.stored.quality, StreamQuality.saver);
      expect(find.text('Tercihler'), findsNothing);
    });
  });
}
