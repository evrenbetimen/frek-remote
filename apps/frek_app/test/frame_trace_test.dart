import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:frek_app/src/agent/frame_trace.dart';
import 'package:frek_app/src/agent/frames.dart';
import 'package:frek_app/src/agent/protocol.dart';
import 'package:frek_app/src/agent/transport.dart';
import 'package:frek_app/src/agent/video_decoder.dart';
import 'package:frek_app/src/state/app_model.dart';
import 'package:frek_app/src/state/settings.dart';

VideoFrame frame(int ptsUs, {bool keyframe = true}) => VideoFrame(
  ptsUs: ptsUs,
  seq: ptsUs,
  keyframe: keyframe,
  codec: 2,
  data: Uint8List(8),
);

void main() {
  late List<String> lines;
  late int now;

  FramePathTrace trace() => FramePathTrace(write: lines.add, nowUs: () => now);

  setUp(() {
    lines = <String>[];
    now = 0;
  });

  test('a second with nothing in it writes nothing', () {
    final sampler = trace();
    expect(sampler.takeWindow(), isNull);
    sampler.emit();
    expect(lines, isEmpty);
  });

  test('receive-to-present is the shell queue wait plus the decoder hold', () {
    final sampler = trace();
    now = 1000;
    sampler.onReceive(frame(5000));
    now = 1500; // 0.5 ms waiting for the decoder window
    sampler.onSubmit(frame(5000));
    sampler.onPresentWindow(
      const PresentWindow(
        decoded: 1,
        presented: 1,
        coalesced: 0,
        samples: [PresentSample(ptsUs: 5000, decodeUs: 3000, holdUs: 14000, gapUs: 0)],
      ),
    );

    final fields = sampler.takeWindow()!;
    expect(fields['recv'], 1);
    expect(fields['submit'], 1);
    expect(fields['decoded'], 1);
    expect(fields['presented'], 1);
    expect(fields['delay_ms_p50'], 14.5);
    expect(fields['queue_ms_p50'], 0.5);
    expect(fields['decode_ms_p50'], 3.0);
    expect(fields['hold_ms_p50'], 14.0);
  });

  test('present interval comes from the decoder, not from the shell clock', () {
    final sampler = trace();
    sampler.onPresentWindow(
      const PresentWindow(
        decoded: 3,
        presented: 3,
        coalesced: 0,
        samples: [
          PresentSample(ptsUs: 1, decodeUs: 1000, holdUs: 2000, gapUs: 0),
          PresentSample(ptsUs: 2, decodeUs: 1000, holdUs: 2000, gapUs: 8000),
          PresentSample(ptsUs: 3, decodeUs: 1000, holdUs: 2000, gapUs: 40000),
        ],
      ),
    );

    final fields = sampler.takeWindow()!;
    expect(fields['interval_ms_p50'], 8.0);
    expect(fields['interval_ms_max'], 40.0);
    // A frame that was never seen on the shell side still counts as presented.
    expect(fields['delay_ms_p50'], isNull);
  });

  test('dropped and coalesced frames are reported by reason', () {
    final sampler = trace();
    sampler.onReceive(frame(1, keyframe: false));
    sampler.onDrop(FrameDrop.beforeKeyframe);
    sampler.onDrop(FrameDrop.inFlightWindow);
    sampler.onDrop(FrameDrop.inFlightWindow);
    sampler.onPresentWindow(
      const PresentWindow(decoded: 2, presented: 1, coalesced: 1, samples: []),
    );

    final fields = sampler.takeWindow()!;
    expect(fields['dropped'], 3);
    expect(fields['drop_before_keyframe'], 1);
    expect(fields['drop_in_flight'], 2);
    expect(fields['drop_pending_queue'], 0);
    expect(fields['coalesced'], 1);
    expect(fields['presented'], 0);
  });

  test('percentiles are nearest rank over the whole second', () {
    final sampler = trace();
    for (var i = 0; i < 100; i++) {
      now = i;
      sampler.onReceive(frame(i));
      sampler.onSubmit(frame(i));
    }
    sampler.onPresentWindow(
      PresentWindow(
        decoded: 100,
        presented: 100,
        coalesced: 0,
        samples: [
          for (var i = 0; i < 100; i++)
            PresentSample(ptsUs: i, decodeUs: 1000, holdUs: (i + 1) * 1000, gapUs: 0),
        ],
      ),
    );

    final fields = sampler.takeWindow()!;
    // holdUs is 1..100 ms, and each frame's queue wait is 0.
    expect(fields['delay_ms_p50'], 50.0);
    expect(fields['delay_ms_p95'], 95.0);
    expect(fields['delay_ms_max'], 100.0);
  });

  test('the window resets after it is taken', () {
    final sampler = trace();
    sampler.onReceive(frame(1));
    expect(sampler.takeWindow(), isNotNull);
    expect(sampler.takeWindow(), isNull);
  });

  test('the line carries the agent log shape so rows line up by timestamp', () {
    final sampler = trace();
    sampler.onReceive(frame(1));
    sampler.emit();
    expect(lines, hasLength(1));

    final row = jsonDecode(lines.single) as Map<String, Object?>;
    expect(row['level'], 'INFO');
    expect(row['target'], 'frek_app::frame_path');
    expect(row['message'], 'shell frame path');
    expect(row['timestamp'], matches(r'^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d+Z$'));
    expect(DateTime.parse(row['timestamp']! as String).isUtc, isTrue);
    expect(row['recv'], 1);
  });

  test('the line reports the model own queue depth when one is attached', () {
    final sampler = trace();
    sampler.watchDepth(() => (inFlight: 2, pending: 3));
    sampler.onReceive(frame(1));
    final fields = sampler.takeWindow()!;
    expect(fields['in_flight'], 2);
    expect(fields['pending'], 3);
  });

  group('wired into the model', wiringTests);
}

class _Settings implements SignalingSettings {
  @override
  Future<String> loadSignalingUrl() async => defaultSignalingUrl;

  @override
  Future<void> saveSignalingUrl(String url) async {}
}

class _Peers implements PeerHistory {
  @override
  Future<List<RecentPeer>> load() async => <RecentPeer>[];

  @override
  Future<List<RecentPeer>> record(List<RecentPeer> peers, RecentPeer peer) async => [peer, ...peers];
}

/// The model, driven by hand, so the sampler can be checked where it is fed.
class _Transport implements AgentTransport {
  final StreamController<UiEvent> eventsCtrl = StreamController<UiEvent>.broadcast();
  final StreamController<VideoFrame> videoCtrl = StreamController<VideoFrame>.broadcast();
  final StreamController<String> logsCtrl = StreamController<String>.broadcast();
  final StreamController<AgentTransportState> statesCtrl =
      StreamController<AgentTransportState>.broadcast();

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
  Future<void> start() async {}

  @override
  void send(Map<String, Object?> command) {}

  @override
  Future<void> close() async {}
}

class _TracingDecoder implements VideoDecoder, PresentTracer {
  final StreamController<DecoderFrameReport> framesCtrl =
      StreamController<DecoderFrameReport>.broadcast();
  final StreamController<String> errorsCtrl = StreamController<String>.broadcast();
  final StreamController<PresentWindow> windowsCtrl =
      StreamController<PresentWindow>.broadcast();
  final List<VideoFrame> pushed = <VideoFrame>[];
  final List<bool> traceCalls = <bool>[];

  @override
  int? get textureId => 7;

  @override
  Stream<DecoderFrameReport> get frames => framesCtrl.stream;

  @override
  Stream<String> get errors => errorsCtrl.stream;

  @override
  Stream<PresentWindow> get presentWindows => windowsCtrl.stream;

  @override
  Future<void> setTraceEnabled(bool enabled) async => traceCalls.add(enabled);

  @override
  Future<void> push(VideoFrame frame) async => pushed.add(frame);

  @override
  Future<void> corruptNextFrame() async {}

  @override
  Future<void> dispose() async {}
}

void wiringTests() {
  late _Transport transport;
  late _TracingDecoder decoder;

  Future<AppModel> model({FramePathTrace? trace}) async {
    transport = _Transport();
    decoder = _TracingDecoder();
    final built = AppModel(
      transportFactory: (_) => transport,
      settings: _Settings(),
      peers: _Peers(),
      decoderFactory: ({required codec, required width, required height}) async => decoder,
      frameTrace: trace,
    );
    await built.initialize();
    built.connect(deviceId: '123456789', password: 'ABCD2345');
    transport.eventsCtrl.add(
      const SessionEvent(role: SessionRole.viewer, state: SessionState.connected),
    );
    transport.eventsCtrl.add(
      const VideoConfigEvent(codec: 'hev1.1.6.L153.B0', width: 1280, height: 720, fps: 30),
    );
    await Future<void>.delayed(Duration.zero);
    return built;
  }

  test('the decoder is only asked to trace when a sampler is attached', () async {
    final off = await model();
    await Future<void>.delayed(Duration.zero);
    expect(decoder.traceCalls, <bool>[false]);
    off.dispose();

    final on = await model(trace: FramePathTrace(write: (_) {}));
    await Future<void>.delayed(Duration.zero);
    expect(decoder.traceCalls, <bool>[true]);
    on.dispose();
  });

  test('the model feeds the sampler at every stage it can see', () async {
    final sampler = FramePathTrace(write: (_) {});
    final built = await model(trace: sampler);
    await Future<void>.delayed(Duration.zero);

    // A delta before the first keyframe is dropped, and counted as such.
    transport.videoCtrl.add(frame(1, keyframe: false));
    await Future<void>.delayed(Duration.zero);
    transport.videoCtrl.add(frame(2));
    await Future<void>.delayed(Duration.zero);

    decoder.windowsCtrl.add(
      const PresentWindow(
        decoded: 1,
        presented: 1,
        coalesced: 0,
        samples: [PresentSample(ptsUs: 2, decodeUs: 2000, holdUs: 5000, gapUs: 0)],
      ),
    );
    await Future<void>.delayed(Duration.zero);

    final fields = sampler.takeWindow()!;
    expect(fields['recv'], 2);
    expect(fields['drop_before_keyframe'], 1);
    expect(fields['submit'], 1);
    expect(fields['presented'], 1);
    expect(fields['decode_ms_p50'], 2.0);
    // The depth probe is live, so it reflects the queue after the push settled.
    expect(fields['in_flight'], 0);
    expect(fields['pending'], 0);
    built.dispose();
  });
}
