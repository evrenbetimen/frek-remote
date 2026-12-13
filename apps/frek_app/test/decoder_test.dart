import 'dart:async';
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

  void emit(UiEvent event) => eventsCtrl.add(event);

  void pushVideo(VideoFrame frame) => videoCtrl.add(frame);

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

/// A decoder that records what it was handed and can be failed on demand.
class FakeDecoder implements VideoDecoder {
  FakeDecoder({this.texture = 7});

  final int? texture;
  final StreamController<DecoderFrameReport> framesCtrl =
      StreamController<DecoderFrameReport>.broadcast();
  final StreamController<String> errorsCtrl = StreamController<String>.broadcast();
  final List<VideoFrame> pushed = <VideoFrame>[];
  bool disposed = false;
  int corruptCalls = 0;

  @override
  int? get textureId => texture;

  @override
  Stream<DecoderFrameReport> get frames => framesCtrl.stream;

  @override
  Stream<String> get errors => errorsCtrl.stream;

  @override
  Future<void> push(VideoFrame frame) async {
    pushed.add(frame);
  }

  @override
  Future<void> corruptNextFrame() async => corruptCalls++;

  @override
  Future<void> dispose() async {
    disposed = true;
    await framesCtrl.close();
    await errorsCtrl.close();
  }
}

VideoFrame frame({bool keyframe = true, int bytes = 900}) => VideoFrame(
  ptsUs: 1000,
  seq: 1,
  keyframe: keyframe,
  codec: 2,
  data: Uint8List(bytes),
);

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
    peers = [peer, ...current];
    return peers;
  }
}

void main() {
  late FakeTransport transport;
  late AppModel model;
  FakeDecoder? decoder;

  setUp(() async {
    transport = FakeTransport();
    decoder = FakeDecoder();
    model = AppModel(
      transportFactory: (_) => transport,
      settings: MemorySettings(),
      peers: MemoryPeers(),
      decoderFactory: ({required codec, required width, required height}) async => decoder,
    );
    await model.initialize();
    model.connect(deviceId: '123456789', password: 'ABCD2345');
    transport.emit(const SessionEvent(role: SessionRole.viewer, state: SessionState.connected));
    await Future<void>.delayed(Duration.zero);
  });

  tearDown(() async {
    model.dispose();
  });

  test('video.config builds a decoder and exposes its texture', () async {
    transport.emit(
      const VideoConfigEvent(codec: 'hev1.1.6.L153.B0', width: 1920, height: 1080, fps: 30),
    );
    await Future<void>.delayed(Duration.zero);
    expect(model.videoTextureId, 7);
    expect(model.decodedWidth, 1920);
    expect(model.decodedHeight, 1080);
  });

  test('access units reach the decoder, and its progress is the painted count', () async {
    transport.emit(
      const VideoConfigEvent(codec: 'hev1.1.6.L153.B0', width: 1280, height: 720, fps: 30),
    );
    await Future<void>.delayed(Duration.zero);

    transport.pushVideo(frame());
    await Future<void>.delayed(Duration.zero);
    expect(decoder!.pushed, hasLength(1));

    decoder!.framesCtrl.add(const DecoderFrameReport(frames: 42, width: 1920, height: 1080));
    await Future<void>.delayed(Duration.zero);
    expect(model.decodedFrames, 42);
    expect(model.decodedWidth, 1920);
  });

  test('a decode error asks the agent for a keyframe, throttled', () async {
    transport.emit(
      const VideoConfigEvent(codec: 'hev1.1.6.L153.B0', width: 1280, height: 720, fps: 30),
    );
    await Future<void>.delayed(Duration.zero);
    transport.sent.clear();

    decoder!.errorsCtrl.add('VideoToolbox decode status -12909');
    decoder!.errorsCtrl.add('second failure inside the throttle window');
    await Future<void>.delayed(Duration.zero);

    expect(
      transport.sent.where((c) => c['type'] == 'viewer.requestKeyframe'),
      hasLength(1),
    );
  });

  test('the debug hook reaches the decoder', () async {
    transport.emit(
      const VideoConfigEvent(codec: 'hev1.1.6.L153.B0', width: 1280, height: 720, fps: 30),
    );
    await Future<void>.delayed(Duration.zero);
    await model.debugCorruptNextFrame();
    expect(decoder!.corruptCalls, 1);
  });

  test('ending the session disposes the decoder and drops the texture', () async {
    transport.emit(
      const VideoConfigEvent(codec: 'hev1.1.6.L153.B0', width: 1280, height: 720, fps: 30),
    );
    await Future<void>.delayed(Duration.zero);
    expect(model.videoTextureId, 7);

    transport.emit(const SessionEvent(role: SessionRole.viewer, state: SessionState.ended));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(decoder!.disposed, isTrue);
    expect(model.videoTextureId, isNull);
  });

  AppModel modelWithPendingFactory(
    FakeTransport transport,
    Future<VideoDecoder?> Function() factory,
  ) {
    final local = AppModel(
      transportFactory: (_) => transport,
      settings: MemorySettings(),
      peers: MemoryPeers(),
      decoderFactory: ({required codec, required width, required height}) => factory(),
    );
    addTearDown(local.dispose);
    return local;
  }

  test('a keyframe arriving while the decoder is created is decoded when it is ready', () async {
    final gate = Completer<VideoDecoder?>();
    final localTransport = FakeTransport();
    final created = FakeDecoder();
    final local = modelWithPendingFactory(localTransport, () => gate.future);
    await local.initialize();
    local.connect(deviceId: '123456789', password: 'ABCD2345');
    localTransport.emit(const SessionEvent(role: SessionRole.viewer, state: SessionState.connected));
    await Future<void>.delayed(Duration.zero);

    localTransport.emit(
      const VideoConfigEvent(codec: 'hev1.1.6.L153.B0', width: 1920, height: 1080, fps: 30),
    );
    await Future<void>.delayed(Duration.zero);
    expect(local.videoTextureId, isNull);

    localTransport.pushVideo(frame(bytes: 900));
    localTransport.pushVideo(frame(keyframe: false, bytes: 120));
    await Future<void>.delayed(Duration.zero);

    gate.complete(created);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(local.videoTextureId, 7);
    // The keyframe and the delta that references it both survive the wait for
    // the platform surface, in wire order.
    expect(created.pushed.map((f) => f.data.length), <int>[900, 120]);
  });

  test('a decoder that finishes creating after the session ended is disposed', () async {
    final gate = Completer<VideoDecoder?>();
    final localTransport = FakeTransport();
    final created = FakeDecoder();
    final local = modelWithPendingFactory(localTransport, () => gate.future);
    await local.initialize();
    local.connect(deviceId: '123456789', password: 'ABCD2345');
    localTransport.emit(const SessionEvent(role: SessionRole.viewer, state: SessionState.connected));
    await Future<void>.delayed(Duration.zero);

    localTransport.emit(
      const VideoConfigEvent(codec: 'hev1.1.6.L153.B0', width: 1920, height: 1080, fps: 30),
    );
    await Future<void>.delayed(Duration.zero);
    localTransport.emit(const SessionEvent(role: SessionRole.viewer, state: SessionState.ended));
    await Future<void>.delayed(Duration.zero);

    gate.complete(created);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(created.disposed, isTrue);
    expect(local.videoTextureId, isNull);
  });

  test('an ended viewer session does not hide an active sharing session', () async {
    transport.emit(
      const VideoConfigEvent(codec: 'hev1.1.6.L153.B0', width: 1280, height: 720, fps: 30),
    );
    transport.emit(const SessionEvent(role: SessionRole.viewer, state: SessionState.ended));
    transport.emit(const SessionEvent(role: SessionRole.host, state: SessionState.connected));
    await Future<void>.delayed(Duration.zero);

    expect(model.session?.role, SessionRole.host);
    expect(model.session?.state, SessionState.connected);
  });
}
