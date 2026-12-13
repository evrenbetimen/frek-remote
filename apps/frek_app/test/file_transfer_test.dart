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
import 'package:frek_app/src/agent/video_decoder.dart';
import 'package:frek_app/src/ui/app.dart';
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

FileEvent _file({
  SessionRole role = SessionRole.viewer,
  int id = 1,
  FileDirection direction = FileDirection.send,
  String name = 'rapor.pdf',
  int bytes = 0,
  int total = 0,
  FileState state = FileState.transferring,
  String? path,
  String? reason,
}) => FileEvent(
  role: role,
  id: id,
  direction: direction,
  name: name,
  bytes: bytes,
  total: total,
  state: state,
  path: path,
  reason: reason,
);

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

void main() {
  group('protocol', () {
    test('parses a progress event with the core field names', () {
      final event = UiEvent.parse({
        'type': 'file',
        'role': 'viewer',
        'id': 7,
        'direction': 'receive',
        'name': 'tatil.mov',
        'bytes': 2621440,
        'total': 52428800,
        'state': 'transferring',
      });
      expect(event, isA<FileEvent>());
      final file = event! as FileEvent;
      expect(file.role, SessionRole.viewer);
      expect(file.id, 7);
      expect(file.direction, FileDirection.receive);
      expect(file.bytes, 2621440);
      expect(file.total, 52428800);
      expect(file.state, FileState.transferring);
      expect(file.path, isNull);
      expect(file.reason, isNull);
    });

    test('keeps the receiver verdict and stored path', () {
      final done = UiEvent.parse({
        'type': 'file',
        'role': 'host',
        'id': 2,
        'direction': 'receive',
        'name': 'a.bin',
        'bytes': 1024,
        'total': 1024,
        'state': 'done',
        'path': '/Users/x/Downloads/Frek Remote/a.bin',
      })! as FileEvent;
      expect(done.state, FileState.done);
      expect(done.path, '/Users/x/Downloads/Frek Remote/a.bin');

      final refused = UiEvent.parse({
        'type': 'file',
        'role': 'viewer',
        'id': 3,
        'direction': 'send',
        'name': 'huge.iso',
        'bytes': 0,
        'total': 0,
        'state': 'rejected',
        'reason': 'karşı taraf reddediyor: diskte yeterli yer yok',
      })! as FileEvent;
      expect(refused.state, FileState.rejected);
      expect(refused.reason, 'karşı taraf reddediyor: diskte yeterli yer yok');
    });

    test('an unknown state or direction is dropped, not guessed', () {
      Map<String, Object?> base(String state, String direction) => {
        'type': 'file',
        'role': 'viewer',
        'id': 1,
        'direction': direction,
        'name': 'x',
        'bytes': 0,
        'total': 0,
        'state': state,
      };
      expect(UiEvent.parse(base('paused', 'send')), isNull);
      expect(UiEvent.parse(base('done', 'sideways')), isNull);
    });

    test('cancel carries the role with the id', () {
      expect(UiCommand.fileCancel(role: SessionRole.host, id: 9), {
        'type': 'file.cancel',
        'id': 9,
        'role': 'host',
      });
      expect(UiCommand.viewerSendFile('/tmp/a b.bin'), {
        'type': 'viewer.sendFile',
        'path': '/tmp/a b.bin',
      });
      expect(UiCommand.hostSendFile('/tmp/a.bin'), {
        'type': 'host.sendFile',
        'path': '/tmp/a.bin',
      });
    });

    test('stats may carry the host adaptive scale', () {
      final stats = UiEvent.parse({
        'type': 'stats',
        'role': 'host',
        'bitrateBps': 900000,
        'fps': 30,
        'rttMs': 12,
        'loss': 0.0,
        'transport': 'quic',
        'scalePercent': 50,
      })! as StatsEvent;
      expect(stats.scalePercent, 50);
      final without = UiEvent.parse({
        'type': 'stats',
        'role': 'viewer',
        'bitrateBps': 1,
        'fps': 1,
        'rttMs': 1,
        'loss': 0.0,
      })! as StatsEvent;
      expect(without.scalePercent, isNull);
    });
  });

  group('model', () {
    late Directory dir;
    late FakeTransport transport;
    late AppModel model;
    late DateTime now;

    Future<void> boot() async {
      dir = Directory.systemTemp.createTempSync('frek-transfer');
      transport = FakeTransport();
      now = DateTime(2026, 12, 13, 12);
      model = AppModel(
        transportFactory: (_) => transport,
        settings: SettingsStore(file: File('${dir.path}/settings.json')),
        peers: RecentPeersStore(file: File('${dir.path}/peers.json')),
        clock: () => now,
      );
      await model.initialize();
      transport.emit(const SessionEvent(role: SessionRole.viewer, state: SessionState.connected));
      await Future<void>.delayed(Duration.zero);
    }

    tearDown(() {
      model.dispose();
      try {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      } on FileSystemException {
        // A late peer-history write landed after the test; harmless.
      }
    });

    test('progress and speed come only from the core byte counts', () async {
      await boot();
      expect(model.transfers, isEmpty);

      transport.emit(_file(bytes: 0, total: 1024 * 1024));
      await Future<void>.delayed(Duration.zero);
      expect(model.transfers.single.bytes, 0);
      expect(model.transfers.single.fraction, 0);
      expect(model.transfers.single.speedBps, 0, reason: 'no second sample yet');

      now = now.add(const Duration(milliseconds: 500));
      transport.emit(_file(bytes: 512 * 1024, total: 1024 * 1024));
      await Future<void>.delayed(Duration.zero);
      final transfer = model.transfers.single;
      expect(transfer.bytes, 512 * 1024);
      expect(transfer.fraction, closeTo(0.5, 0.0001));
      expect(transfer.speedBps, closeTo(1024 * 1024, 1), reason: '512 KiB in 500 ms');

      // Bytes stop moving: the panel must stop claiming a rate.
      now = now.add(const Duration(seconds: 2));
      transport.emit(_file(bytes: 512 * 1024, total: 1024 * 1024));
      await Future<void>.delayed(Duration.zero);
      expect(model.transfers.single.speedBps, 0);
    });

    test('bursty progress events still produce a measured rate', () async {
      await boot();
      // The core reports up to ten times a second; a panel that only measured
      // between adjacent events would show nothing.
      const total = 8 * 1024 * 1024;
      var bytes = 0;
      for (var i = 0; i < 40; i++) {
        bytes += 64 * 1024;
        now = now.add(const Duration(milliseconds: 50));
        transport.emit(_file(bytes: bytes, total: total));
        await Future<void>.delayed(Duration.zero);
      }
      expect(model.transfers.single.speedBps, greaterThan(1024 * 1024));
      expect(model.transfers.single.fraction, closeTo(bytes / total, 0.0001));
    });

    test('an unknown total stays indeterminate instead of inventing 100%', () async {
      await boot();
      transport.emit(_file(bytes: 4096, total: 0));
      await Future<void>.delayed(Duration.zero);
      expect(model.transfers.single.fraction, isNull);
    });

    test('a refusal keeps its reason and never rewinds the bar', () async {
      await boot();
      transport.emit(_file(bytes: 0, total: 4096));
      now = now.add(const Duration(milliseconds: 400));
      transport.emit(_file(bytes: 3072, total: 4096));
      await Future<void>.delayed(Duration.zero);

      // The core's rejection event carries bytes: 0; the row keeps 3 KiB.
      transport.emit(
        _file(state: FileState.rejected, reason: 'karşı taraf reddetti: diskte yer yok'),
      );
      await Future<void>.delayed(Duration.zero);
      final transfer = model.transfers.single;
      expect(transfer.state, FileState.rejected);
      expect(transfer.bytes, 3072);
      expect(transfer.reason, 'karşı taraf reddetti: diskte yer yok');
      expect(transfer.finished, isTrue);
      expect(transfer.speedBps, 0);
    });

    test('a received file keeps the path the core stored it at', () async {
      await boot();
      transport.emit(
        _file(
          direction: FileDirection.receive,
          name: 'foto.png',
          bytes: 2048,
          total: 2048,
          state: FileState.done,
          path: '/Users/x/Downloads/Frek Remote/foto.png',
        ),
      );
      await Future<void>.delayed(Duration.zero);
      final transfer = model.transfers.single;
      expect(transfer.direction, FileDirection.receive);
      expect(transfer.path, '/Users/x/Downloads/Frek Remote/foto.png');
      expect(transfer.fraction, 1);
    });

    test('cancel asks the core and waits for its answer', () async {
      await boot();
      transport.emit(_file(id: 4, bytes: 100, total: 1000));
      await Future<void>.delayed(Duration.zero);

      model.cancelTransfer(SessionRole.viewer, 4);
      expect(transport.sent.last, {'type': 'file.cancel', 'id': 4, 'role': 'viewer'});
      // Pressing cancel is a request, not a result.
      expect(model.transfers.single.state, FileState.transferring);
      expect(model.transfers.single.cancelRequested, isTrue);

      transport.emit(_file(id: 4, bytes: 100, total: 1000, state: FileState.cancelled, reason: 'iptal edildi'));
      await Future<void>.delayed(Duration.zero);
      expect(model.transfers.single.state, FileState.cancelled);
      expect(model.transfers.single.reason, 'iptal edildi');
    });

    test('sending goes to the side of the session that owns the file', () async {
      await boot();
      expect(model.sendFile('/tmp/a.bin'), isNull);
      expect(transport.sent.last, {'type': 'viewer.sendFile', 'path': '/tmp/a.bin'});
      expect(model.canSendFile, isTrue);
    });

    test('a relay-only session refuses to start instead of failing later', () async {
      await boot();
      transport.emit(
        const StatsEvent(bitrateBps: 0, fps: 0, rttMs: 0, loss: 0, transport: LinkKind.relay),
      );
      await Future<void>.delayed(Duration.zero);
      expect(model.canSendFile, isFalse);
      expect(model.fileBlockedReason, contains('doğrudan bağlantı'));
      final before = transport.sent.length;
      expect(model.sendFile('/tmp/a.bin'), contains('doğrudan bağlantı'));
      expect(transport.sent.length, before, reason: 'nothing was offered to the agent');
    });

    test('a new connection starts with an empty transfer list', () async {
      await boot();
      transport.emit(_file(id: 1, bytes: 10, total: 10, state: FileState.done));
      await Future<void>.delayed(Duration.zero);
      expect(model.transfers, hasLength(1));

      transport.emit(const SessionEvent(role: SessionRole.viewer, state: SessionState.connecting));
      await Future<void>.delayed(Duration.zero);
      expect(model.transfers, isEmpty);
    });
  });

  group('panel', () {
    late FakeTransport transport;

    setUp(() => transport = FakeTransport());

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
    }

    testWidgets('a relay session explains itself instead of offering a send', (tester) async {
      await pumpShell(tester);
      transport.emit(const ReadyEvent(version: '0.1.0', platform: 'macos'));
      transport.emit(const SessionEvent(role: SessionRole.viewer, state: SessionState.connected));
      transport.emit(
        const StatsEvent(bitrateBps: 0, fps: 0, rttMs: 0, loss: 0, transport: LinkKind.relay),
      );
      await tester.pumpAndSettle();

      expect(
        find.textContaining('Dosya aktarımı doğrudan bağlantı gerektirir'),
        findsOneWidget,
      );
      expect(find.text('Dosya gönder'), findsNothing);
    });

    testWidgets('a direct session lists a transfer with its verdict', (tester) async {
      await pumpShell(tester);
      transport.emit(const ReadyEvent(version: '0.1.0', platform: 'macos'));
      transport.emit(const SessionEvent(role: SessionRole.viewer, state: SessionState.connected));
      transport.emit(
        const StatsEvent(bitrateBps: 0, fps: 0, rttMs: 0, loss: 0, transport: LinkKind.quic),
      );
      transport.emit(_file(bytes: 1, total: 4, name: 'rapor.pdf'));
      await tester.pumpAndSettle();
      expect(find.text('Dosya gönder'), findsOneWidget);
      expect(find.text('rapor.pdf'), findsOneWidget);
      expect(find.text('Alınan dosyalar: ~/Downloads/Frek Remote'), findsOneWidget);

      transport.emit(
        _file(
          id: 1,
          bytes: 1,
          total: 4,
          state: FileState.failed,
          reason: 'aktarım kesildi: 1 / 4 bayt alındı',
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Başarısız · aktarım kesildi'), findsOneWidget);
    });

    testWidgets('the scripted --send-file switch offers the file once a session is up', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1480, 940);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        FrekApp(
          transportFactory: (_) => transport,
          settings: MemorySettings(),
          peers: MemoryPeers(),
          options: const LaunchOptions(sendFile: '/tmp/home46/files/kucuk not.txt'),
        ),
      );
      await tester.pumpAndSettle();
      expect(transport.sent.where((c) => c['type'] == 'viewer.sendFile'), isEmpty);

      transport.emit(const ReadyEvent(version: '0.1.0', platform: 'macos'));
      transport.emit(const SessionEvent(role: SessionRole.viewer, state: SessionState.connected));
      await tester.pumpAndSettle();
      final offers = transport.sent.where((c) => c['type'] == 'viewer.sendFile').toList();
      expect(offers, hasLength(1), reason: 'offered once, not on every rebuild');
      expect(offers.single['path'], '/tmp/home46/files/kucuk not.txt');
    });

    testWidgets('using the panel does not take the stage keyboard', (tester) async {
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
      transport.emit(_file(bytes: 10, total: 100));
      await tester.pumpAndSettle();

      final surface = tester.widget<TextField>(find.byKey(remoteTextSurfaceKey));
      surface.focusNode!.requestFocus();
      await tester.pumpAndSettle();
      expect(surface.focusNode!.hasFocus, isTrue);

      await tester.tap(find.byIcon(Icons.close));
      await tester.pumpAndSettle();
      expect(
        surface.focusNode!.hasFocus,
        isTrue,
        reason: 'the transfer controls must not pull the keyboard off the stage',
      );
      expect(transport.sent.last['type'], 'file.cancel');
    });

    testWidgets('the panel is absent until there is a session', (tester) async {
      await pumpShell(tester);
      expect(find.text('Dosya aktarımı'), findsNothing);
      expect(find.text('Dosya gönder'), findsNothing);
    });
  });
}
