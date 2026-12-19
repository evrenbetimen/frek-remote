/// Opt-in instrumentation for the shell's half of the frame path.
///
/// The agent knows when it produced a frame; this says what happened to that
/// frame after the agent handed it over: when the access unit arrived at the
/// shell, how long it waited to be submitted to VideoToolbox, what the decoder
/// took, and when the engine actually pulled the picture for compositing.
///
/// One JSON line per second, in the same shape `remoti-agent --log-format json`
/// writes — `timestamp`, `level`, `target`, `message` and then flat numeric
/// fields — so a shell line and an agent line can be lined up by timestamp.
///
/// It never runs unless a launch switch turns it on, and it only observes: no
/// frame is held, dropped or duplicated because it is being measured.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'frames.dart';
import 'video_decoder.dart';

/// Where a frame stopped while the shell was still holding it.
enum FrameDrop {
  /// Arrived before the stream's first keyframe, so it referenced pictures the
  /// decoder never had.
  beforeKeyframe,

  /// The decoder's in-flight window was full; the shell refuses to build a
  /// backlog.
  inFlightWindow,

  /// Queued while the platform decoder was being created and pushed out by the
  /// queue's own cap.
  pendingQueue,
}

class FramePathTrace {
  FramePathTrace({
    void Function(String line)? write,
    int Function()? nowUs,
    this.interval = const Duration(seconds: 1),
  }) : _write = write ?? stderr.writeln,
       _nowUs = nowUs ?? _stopwatchMicros();

  final void Function(String line) _write;
  final int Function() _nowUs;
  final Duration interval;

  Timer? _timer;
  ({int inFlight, int pending}) Function()? _depthProbe;

  /// Receive and submit times per access unit, joined to the decoder's samples
  /// by pts. Both are pruned as the picture is presented, and by age.
  final Map<int, int> _receivedAt = <int, int>{};
  final Map<int, int> _submittedAt = <int, int>{};

  int _received = 0;
  int _submitted = 0;
  int _keyframeRequests = 0;
  final Map<FrameDrop, int> _drops = <FrameDrop, int>{};

  int _decoded = 0;
  int _presented = 0;
  int _coalesced = 0;
  final List<int> _delayUs = <int>[];
  final List<int> _queueUs = <int>[];
  final List<int> _decodeUs = <int>[];
  final List<int> _holdUs = <int>[];
  final List<int> _intervalUs = <int>[];

  static int Function() _stopwatchMicros() {
    final watch = Stopwatch()..start();
    return () => watch.elapsedMicroseconds;
  }

  /// Lets the line carry the model's own queue depth, which explains a rise in
  /// [queueUs] without guessing.
  void watchDepth(({int inFlight, int pending}) Function() probe) => _depthProbe = probe;

  void onReceive(VideoFrame frame) {
    _received++;
    _receivedAt[frame.ptsUs] = _nowUs();
    if (_receivedAt.length > 240) _receivedAt.remove(_receivedAt.keys.first);
  }

  void onSubmit(VideoFrame frame) {
    _submitted++;
    _submittedAt[frame.ptsUs] = _nowUs();
    if (_submittedAt.length > 240) _submittedAt.remove(_submittedAt.keys.first);
  }

  void onDrop(FrameDrop reason) => _drops[reason] = (_drops[reason] ?? 0) + 1;

  void onKeyframeRequest() => _keyframeRequests++;

  /// Adds one second of decoder-side samples to the window being built.
  void onPresentWindow(PresentWindow window) {
    _decoded += window.decoded;
    _coalesced += window.coalesced;
    for (final sample in window.samples) {
      _presented++;
      final received = _receivedAt.remove(sample.ptsUs);
      final submitted = _submittedAt.remove(sample.ptsUs);
      if (received != null && submitted != null) {
        _queueUs.add(submitted - received);
        // The decoder's hold starts at submit, the shell's queue wait happens
        // before it: receive-to-present is the sum of the two.
        _delayUs.add((submitted - received) + sample.holdUs);
      } else if (received != null && sample.holdUs > 0) {
        _delayUs.add(_nowUs() - received);
      }
      if (sample.decodeUs > 0) _decodeUs.add(sample.decodeUs);
      if (sample.holdUs > 0) _holdUs.add(sample.holdUs);
      if (sample.gapUs > 0) _intervalUs.add(sample.gapUs);
    }
  }

  /// Takes everything collected since the last call (one second's worth) and
  /// clears it. Returns the line's fields, or null when nothing moved.
  Map<String, Object?>? takeWindow() {
    final idle =
        _received == 0 && _presented == 0 && _decoded == 0 && _queueUs.isEmpty && _drops.isEmpty;
    final fields = <String, Object?>{
      'timestamp': DateTime.now().toUtc().toIso8601String(),
      'level': 'INFO',
      'target': 'frek_app::frame_path',
      'message': 'shell frame path',
      'recv': _received,
      'submit': _submitted,
      'decoded': _decoded,
      'presented': _presented,
      'coalesced': _coalesced,
      'dropped': _drops.values.fold<int>(0, (sum, count) => sum + count),
      'drop_before_keyframe': _drops[FrameDrop.beforeKeyframe] ?? 0,
      'drop_in_flight': _drops[FrameDrop.inFlightWindow] ?? 0,
      'drop_pending_queue': _drops[FrameDrop.pendingQueue] ?? 0,
      'keyframe_requests': _keyframeRequests,
      'delay_ms_p50': _ms(_percentile(_delayUs, 0.5)),
      'delay_ms_p95': _ms(_percentile(_delayUs, 0.95)),
      'delay_ms_max': _ms(_max(_delayUs)),
      'queue_ms_p50': _ms(_percentile(_queueUs, 0.5)),
      'decode_ms_p50': _ms(_percentile(_decodeUs, 0.5)),
      'hold_ms_p50': _ms(_percentile(_holdUs, 0.5)),
      'interval_ms_p50': _ms(_percentile(_intervalUs, 0.5)),
      'interval_ms_max': _ms(_max(_intervalUs)),
      if (_depthProbe?.call() case final depth?) ...{
        'in_flight': depth.inFlight,
        'pending': depth.pending,
      },
    };
    _reset();
    return idle ? null : fields;
  }

  /// Starts the per-second line. Call once, after the window is being fed.
  void start() {
    _timer?.cancel();
    _timer = Timer.periodic(interval, (_) => emit());
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  /// Writes one line for the window that just closed, if anything happened.
  void emit() {
    final fields = takeWindow();
    if (fields == null) return;
    _write(jsonEncode(fields));
  }

  void _reset() {
    _received = 0;
    _submitted = 0;
    _keyframeRequests = 0;
    _drops.clear();
    _decoded = 0;
    _presented = 0;
    _coalesced = 0;
    _delayUs.clear();
    _queueUs.clear();
    _decodeUs.clear();
    _holdUs.clear();
    _intervalUs.clear();
    final now = _nowUs();
    // A sample can go missing for a frame that never decoded; keep the maps
    // from growing over a long session.
    _receivedAt.removeWhere((_, at) => now - at > 5000000);
    _submittedAt.removeWhere((_, at) => now - at > 5000000);
  }

  static int? _max(List<int> values) => values.isEmpty ? null : values.reduce((a, b) => a > b ? a : b);

  /// Nearest-rank percentile: the smallest sample with at least `q` of the
  /// window at or below it. Null when the window holds no sample, so the line
  /// says "no measurement" instead of a zero that reads like one.
  static int? _percentile(List<int> values, double q) {
    if (values.isEmpty) return null;
    final sorted = List<int>.of(values)..sort();
    final index = (q * sorted.length).ceil().clamp(1, sorted.length) - 1;
    return sorted[index];
  }

  static double? _ms(int? micros) => micros == null ? null : double.parse((micros / 1000).toStringAsFixed(2));
}
