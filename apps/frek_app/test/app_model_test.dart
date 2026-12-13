import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:frek_app/src/agent/frames.dart';
import 'package:frek_app/src/agent/protocol.dart';
import 'package:frek_app/src/agent/transport.dart';
import 'package:frek_app/src/agent/video_decoder.dart';
import 'package:frek_app/src/state/app_model.dart';
import 'package:frek_app/src/state/settings.dart';

class FakeTransport implements AgentTransport {
  final StreamController<UiEvent> eventsCtrl = StreamController<UiEvent>.broadcast();
  final StreamController<VideoFrame> videoCtrl = StreamController<VideoFrame>.broadcast();
  final StreamController<String> logsCtrl = StreamController<String>.broadcast();
  final StreamController<AgentTransportState> statesCtrl =
      StreamController<AgentTransportState>.broadcast();

  final List<Map<String, Object?>> sent = <Map<String, Object?>>[];
  bool closed = false;
  AgentTransportState _state = AgentTransportState.stopped;

  void emit(UiEvent event) => eventsCtrl.add(event);

  void pushVideo(VideoFrame frame) => videoCtrl.add(frame);

  void signal(AgentTransportState state) {
    _state = state;
    statesCtrl.add(state);
  }

  AgentTransportState get state => _state;

  void setState(AgentTransportState state) => _state = state;

  @override
  Stream<UiEvent> get events => eventsCtrl.stream;

  @override
  Stream<VideoFrame> get video => videoCtrl.stream;

  @override
  Stream<String> get logs => logsCtrl.stream;

  @override
  Stream<AgentTransportState> get states => statesCtrl.stream;

  @override
  AgentTransportState get currentState => _state;

  @override
  Future<void> start() async {
    _state = AgentTransportState.running;
    statesCtrl.add(_state);
  }

  @override
  void send(Map<String, Object?> command) => sent.add(command);

  @override
  Future<void> close() async {
    closed = true;
    _state = AgentTransportState.stopped;
  }
}

VideoFrame _frame({required bool keyframe, int bytes = 1200}) => VideoFrame(
  ptsUs: 1000,
  seq: 1,
  keyframe: keyframe,
  codec: 2,
  data: Uint8List(bytes),
);

void main() {
  late Directory dir;
  late FakeTransport transport;
  late AppModel model;
  late List<List<String>> spawnedArgs;

  Future<void> boot({VideoDecoderFactory? decoderFactory}) async {
    dir = Directory.systemTemp.createTempSync('frek-model');
    transport = FakeTransport();
    spawnedArgs = <List<String>>[];
    model = AppModel(
      transportFactory: (args) {
        spawnedArgs.add(args);
        return transport;
      },
      settings: SettingsStore(file: File('${dir.path}/settings.json')),
      peers: RecentPeersStore(file: File('${dir.path}/peers.json')),
      decoderFactory: decoderFactory,
      clock: () => DateTime(2026, 12, 13, 1, 30),
    );
    await model.initialize();
  }

  tearDown(() async {
    model.dispose();
    try {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    } on FileSystemException {
      // A late peer-history write landed after the test; harmless.
    }
  });

  Future<void> waitFor(bool Function() predicate) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!predicate()) {
      if (DateTime.now().isAfter(deadline)) fail('condition did not become true');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  test('boots the agent, asks for permissions and reports readiness', () async {
    await boot();
    expect(spawnedArgs.single, [
      '--signaling',
      defaultSignalingUrl,
      // The stream preference the agent is told at startup; the defaults are
      // the core's own (any codec, 20 Mbit/s, 60 fps).
      '--codec',
      'auto',
      '--max-bitrate-kbps',
      '20000',
      '--max-fps',
      '60',
      '--log-format',
      'text',
    ]);
    expect(model.agentReady, isTrue);
    expect(transport.sent.first, {'type': 'permissions.check'});

    transport.emit(const ReadyEvent(version: '0.1.0', platform: 'macos'));
    await Future<void>.delayed(Duration.zero);
    expect(model.agentVersion, '0.1.0');
    expect(model.agentPlatform, 'macos');
  });

  test('host lifecycle follows the agent, never guesses', () async {
    await boot();
    model.startHosting();
    expect(model.hostPhase, HostPhase.opening);
    expect(transport.sent.last, {'type': 'host.start', 'allowControl': true});

    transport.emit(const HostReadyEvent(deviceId: '123456789', password: 'ABCD2345'));
    await Future<void>.delayed(Duration.zero);
    expect(model.hostPhase, HostPhase.live);
    expect(model.host?.password, 'ABCD2345');

    model.rotatePassword();
    expect(transport.sent.last, {'type': 'host.rotatePassword'});
    transport.emit(const HostReadyEvent(deviceId: '123456789', password: 'WXYZ9876'));
    await Future<void>.delayed(Duration.zero);
    expect(model.host?.password, 'WXYZ9876');

    model.stopHosting();
    expect(transport.sent.last, {'type': 'host.stop'});
    transport.emit(const HostStoppedEvent());
    await Future<void>.delayed(Duration.zero);
    expect(model.hostPhase, HostPhase.off);
    expect(model.host, isNull);
  });

  test('viewer connect validates before anything reaches the agent', () async {
    await boot();
    expect(model.connect(deviceId: '123', password: 'ABCD2345'), isNotNull);
    expect(model.connect(deviceId: '123456789', password: '  '), isNotNull);
    expect(transport.sent.where((c) => c['type'] == 'viewer.connect'), isEmpty);

    expect(model.connect(deviceId: '123 456 789', password: 'abcd 2345'), isNull);
    final command = transport.sent.last;
    expect(command['type'], 'viewer.connect');
    expect(command['deviceId'], '123456789');
    expect(command['password'], 'ABCD2345');
    expect(model.session?.state, SessionState.connecting);
  });

  test('a connected session fills the link and stream readouts', () async {
    await boot();
    model.connect(deviceId: '123456789', password: 'ABCD2345');
    transport.emit(const SessionEvent(role: SessionRole.viewer, state: SessionState.connected));
    await Future<void>.delayed(Duration.zero);
    expect(model.session?.state, SessionState.connected);

    transport.emit(
      const VideoConfigEvent(codec: 'hev1.1.6.L153.B0', width: 2560, height: 1440, fps: 30),
    );
    transport.emit(
      const StatsEvent(
        bitrateBps: 1500000,
        fps: 31,
        rttMs: 4,
        loss: 0.02,
        transport: LinkKind.quic,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(model.stream.width, 2560);
    expect(model.linkStats.rttMs, 4);
    expect(model.linkStats.transport, LinkKind.quic);
    // The connected peer is written to local history asynchronously.
    await waitFor(() => model.recentPeers.any((p) => p.deviceId == '123456789'));
  });

  test('drains video, counts it and feeds viewer.report back to the agent', () async {
    await boot();
    transport.pushVideo(_frame(keyframe: false));
    await Future<void>.delayed(Duration.zero);
    // Nothing is decodable before a keyframe, so the frame counts as dropped.
    expect(model.stream.frames, 0);
    expect(model.framesDropped, 1);

    transport.pushVideo(_frame(keyframe: true));
    transport.pushVideo(_frame(keyframe: false));
    await Future<void>.delayed(Duration.zero);
    expect(model.stream.frames, 2);
    expect(model.stream.codec, 'H.265');

    await Future<void>.delayed(const Duration(milliseconds: 1200));
    final report = transport.sent.lastWhere((c) => c['type'] == 'viewer.report');
    expect(report['framesDropped'], 1);
    expect(report['decodeQueue'], 0);
  });

  test('signaling loss is surfaced, and a session end clears live stats', () async {
    await boot();
    transport.emit(const SignalingEvent(connected: true, deviceId: '123456789'));
    await Future<void>.delayed(Duration.zero);
    expect(model.signalingConnected, isTrue);

    transport.emit(const StatsEvent(bitrateBps: 900000, fps: 30, rttMs: 8, loss: 0));
    await Future<void>.delayed(Duration.zero);
    expect(model.linkStats.bitrateBps, 900000);

    transport.emit(const SessionEvent(role: SessionRole.viewer, state: SessionState.ended));
    transport.emit(const SignalingEvent(connected: false, reason: 'socket closed'));
    await Future<void>.delayed(Duration.zero);
    expect(model.signalingConnected, isFalse);
    expect(model.signalingProblem, 'socket closed');
    expect(model.linkStats.bitrateBps, 0);
  });

  test('agent errors are recorded and invalid credentials end the session', () async {
    await boot();
    model.connect(deviceId: '123456789', password: 'ABCD2345');
    transport.emit(const ErrorEvent(code: 'invalid_password', message: 'password is empty'));
    await Future<void>.delayed(Duration.zero);
    expect(model.errors.first.code, 'invalid_password');
    expect(model.session?.state, SessionState.ended);
  });

  test('changing the signaling server respawns the agent with the new URL', () async {
    await boot();
    expect(transport.closed, isFalse);
    final error = await model.setSignalingUrl('ws://127.0.0.1:8787');
    expect(error, isNull);
    expect(transport.closed, isTrue);
    expect(spawnedArgs.length, 2);
    expect(spawnedArgs.last, [
      '--signaling',
      'ws://127.0.0.1:8787/ws',
      '--codec',
      'auto',
      '--max-bitrate-kbps',
      '20000',
      '--max-fps',
      '60',
      '--log-format',
      'text',
    ]);
    expect(model.signalingUrl, 'ws://127.0.0.1:8787/ws');

    final rejected = await model.setSignalingUrl('ws://example.com');
    expect(rejected, isNotNull);
    expect(model.signalingUrl, 'ws://127.0.0.1:8787/ws');
  });

  /// Hosting with a peer already connected, which is when the display picker is
  /// allowed to ask for a change.
  Future<void> hostingWithPeer() async {
    model.startHosting();
    transport.emit(const HostReadyEvent(deviceId: '123456789', password: 'ABCD2345'));
    transport.emit(const SessionEvent(role: SessionRole.host, state: SessionState.connected));
    await Future<void>.delayed(Duration.zero);
  }

  const twoDisplays = DisplaysEvent(
    displays: [
      RemoteDisplay(id: 1, name: 'Built-in', width: 3024, height: 1964, primary: true),
      RemoteDisplay(id: 2, name: 'DELL', width: 1920, height: 1080, primary: false),
    ],
    selected: 1,
  );

  group('display picker', () {
    test('renders the agent list and follows its answer, never the request', () async {
      await boot();
      await hostingWithPeer();
      transport.emit(twoDisplays);
      await Future<void>.delayed(Duration.zero);

      expect(model.displays.map((d) => d.id), [1, 2]);
      expect(model.selectedDisplayId, 1);
      expect(model.selectedDisplay?.name, 'Built-in');
      expect(model.displaySwitchNote, isNull);

      model.selectDisplay(2);
      expect(transport.sent.last, {'type': 'host.selectDisplay', 'id': 2});
      expect(model.displaySwitch?.targetId, 2);
      // Still on the old display until the agent says otherwise.
      expect(model.selectedDisplayId, 1);

      transport.emit(
        const DisplaysEvent(
          displays: [
            RemoteDisplay(id: 1, name: 'Built-in', width: 3024, height: 1964, primary: true),
            RemoteDisplay(id: 2, name: 'DELL', width: 1920, height: 1080, primary: false),
          ],
          selected: 2,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(model.displaySwitch, isNull);
      expect(model.displaySwitchFailed, isFalse);
      expect(model.selectedDisplayId, 2);
      expect(model.displaySwitchNote, contains('DELL'));
    });

    test('a switch the agent did not apply says so instead of pretending', () async {
      await boot();
      await hostingWithPeer();
      transport.emit(twoDisplays);
      await Future<void>.delayed(Duration.zero);

      model.selectDisplay(77);
      transport.emit(twoDisplays);
      await Future<void>.delayed(Duration.zero);

      expect(model.displaySwitch, isNull);
      expect(model.displaySwitchFailed, isTrue);
      expect(model.selectedDisplayId, 1);
      expect(model.displaySwitchNote, contains('seçilemedi'));
      expect(model.activity.any((a) => a.text.contains('Ekran değiştirilemedi')), isTrue);
    });

    test('nothing is sent before a peer is connected', () async {
      await boot();
      model.startHosting();
      transport.emit(const HostReadyEvent(deviceId: '123456789', password: 'ABCD2345'));
      transport.emit(twoDisplays);
      await Future<void>.delayed(Duration.zero);

      model.selectDisplay(2);
      expect(transport.sent.where((c) => c['type'] == 'host.selectDisplay'), isEmpty);
      expect(model.displaySwitch, isNull);
    });

    test('a single display is reported as such', () async {
      await boot();
      await hostingWithPeer();
      transport.emit(
        const DisplaysEvent(
          displays: [RemoteDisplay(id: 1, name: 'Built-in', width: 3024, height: 1964, primary: true)],
          selected: 1,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(model.displaySwitchNote, contains('Tek etkin ekran'));
    });
  });

  group('clipboard indicator', () {
    test('only real transfer events move it', () async {
      await boot();
      model.connect(deviceId: '123456789', password: 'ABCD2345');
      transport.emit(const SessionEvent(role: SessionRole.viewer, state: SessionState.connected));
      await waitFor(() => model.recentPeers.any((p) => p.deviceId == '123456789'));
      expect(model.lastClipboard, isNull);

      transport.emit(
        const ClipboardEvent(
          role: SessionRole.viewer,
          direction: ClipboardDirection.received,
          bytes: 21,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(model.lastClipboard?.direction, ClipboardDirection.received);
      expect(model.lastClipboard?.bytes, 21);
      expect(model.clipboardTransfers, 1);

      transport.emit(
        const ClipboardEvent(
          role: SessionRole.viewer,
          direction: ClipboardDirection.sent,
          bytes: 8,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(model.lastClipboard?.direction, ClipboardDirection.sent);
      expect(model.clipboardTransfers, 2);

      // A session end clears it: the indicator never outlives the link.
      transport.emit(const SessionEvent(role: SessionRole.viewer, state: SessionState.ended));
      await Future<void>.delayed(Duration.zero);
      expect(model.lastClipboard, isNull);
    });
  });

  test('a mid-session reconfiguration keeps the last frame until the new one paints', () async {
    final decoders = <SwitchDecoder>[];
    await boot(
      decoderFactory: ({required codec, required width, required height}) async {
        final decoder = SwitchDecoder(textureId: 10 + decoders.length);
        decoders.add(decoder);
        return decoder;
      },
    );
    model.connect(deviceId: '123456789', password: 'ABCD2345');
    transport.emit(const SessionEvent(role: SessionRole.viewer, state: SessionState.connected));
    await waitFor(() => model.recentPeers.any((p) => p.deviceId == '123456789'));
    transport.emit(const VideoConfigEvent(codec: 'h265', width: 1920, height: 1080, fps: 30));
    await waitFor(() => model.videoTextureId != null);
    expect(model.videoTextureId, 10);
    decoders.first.report(frames: 4, width: 1920, height: 1080);
    await Future<void>.delayed(Duration.zero);

    // The host switched displays: a new configuration arrives on the same link.
    transport.emit(const VideoConfigEvent(codec: 'h265', width: 2560, height: 1440, fps: 30));
    await waitFor(() => decoders.length == 2);
    expect(model.switchingStream, isTrue);
    expect(model.videoTextureId, 10, reason: 'the last frame stays up during the switch');

    decoders.last.report(frames: 1, width: 2560, height: 1440);
    await Future<void>.delayed(Duration.zero);
    expect(model.switchingStream, isFalse);
    expect(model.videoTextureId, 11);
    expect(decoders.first.disposed, isTrue);
  });
}

class SwitchDecoder implements VideoDecoder {
  SwitchDecoder({required int textureId}) : _textureId = textureId;

  final int _textureId;
  final StreamController<DecoderFrameReport> _frames =
      StreamController<DecoderFrameReport>.broadcast();
  final StreamController<String> _errors = StreamController<String>.broadcast();
  bool disposed = false;

  @override
  int? get textureId => _textureId;

  @override
  Stream<DecoderFrameReport> get frames => _frames.stream;

  @override
  Stream<String> get errors => _errors.stream;

  void report({required int frames, required int width, required int height}) => _frames.add(
    DecoderFrameReport(frames: frames, width: width, height: height),
  );

  @override
  Future<void> push(VideoFrame frame) async {}

  @override
  Future<void> corruptNextFrame() async {}

  @override
  Future<void> dispose() async {
    disposed = true;
    await _frames.close();
    await _errors.close();
  }
}
