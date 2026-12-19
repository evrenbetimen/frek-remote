/// The decoder seam the state model talks to.
///
/// The macOS implementation is the `frek_video` plugin (VideoToolbox); tests and
/// platforms without a decoder use a null implementation, so the shell keeps
/// counting frames even when nothing can paint them.
library;

import 'dart:async';

import 'frames.dart';

class DecoderFrameReport {
  const DecoderFrameReport({required this.frames, required this.width, required this.height});

  final int frames;
  final int width;
  final int height;
}

/// One picture the engine pulled out of the texture for compositing.
///
/// Every duration is measured in the platform decoder's own monotonic clock,
/// so they never need to be compared with a Dart timestamp: `decodeUs` is the
/// submit-to-picture time and `holdUs` is the submit-to-compositor time (the
/// decode plus however long the pulled picture sat waiting for a display
/// link). `gapUs` is the distance to the previously pulled picture, and is 0
/// for the first one in a window.
class PresentSample {
  const PresentSample({
    required this.ptsUs,
    required this.decodeUs,
    required this.holdUs,
    required this.gapUs,
  });

  final int ptsUs;
  final int decodeUs;
  final int holdUs;
  final int gapUs;
}

/// One second of the decoder's present stage.
class PresentWindow {
  const PresentWindow({
    required this.decoded,
    required this.presented,
    required this.coalesced,
    required this.samples,
  });

  /// Pictures VideoToolbox finished.
  final int decoded;

  /// Pictures the engine took for a composited frame. Should equal
  /// [samples.length].
  final int presented;

  /// Pictures a newer one replaced before the engine ever took them.
  final int coalesced;

  final List<PresentSample> samples;
}

/// The half of the frame path only a platform decoder can see.
///
/// It is a separate interface from [VideoDecoder] because a decoder that only
/// counts frames has no present stage to measure, and nothing above this seam
/// may depend on tracing being available.
abstract interface class PresentTracer {
  /// Decoder-side samples, one window per second, only while tracing is on.
  Stream<PresentWindow> get presentWindows;

  /// Turns the decoder's own counters on or off. Off by default; while off the
  /// decoder does no per-frame work for tracing.
  Future<void> setTraceEnabled(bool enabled);
}

abstract interface class VideoDecoder {
  /// Flutter texture id to hand to a `Texture` widget, or `null` when the
  /// decoder cannot present frames on this platform.
  int? get textureId;

  /// Cumulative frames actually decoded (not merely received).
  Stream<DecoderFrameReport> get frames;

  /// Decode failures. The shell answers each by requesting a keyframe.
  Stream<String> get errors;

  /// Submits one access unit; completes when the decoder has taken it.
  Future<void> push(VideoFrame frame);

  /// Test hook for the recovery path; a no-op when unsupported.
  Future<void> corruptNextFrame();

  Future<void> dispose();
}

/// Creates a decoder for the negotiated stream.
typedef VideoDecoderFactory =
    Future<VideoDecoder?> Function({required String codec, required int width, required int height});

/// A decoder that only counts: used where no platform decoder exists.
class CountingDecoder implements VideoDecoder {
  CountingDecoder();

  final StreamController<DecoderFrameReport> _frames =
      StreamController<DecoderFrameReport>.broadcast();
  final StreamController<String> _errors = StreamController<String>.broadcast();
  int _count = 0;
  int _width = 0;
  int _height = 0;

  @override
  int? get textureId => null;

  @override
  Stream<DecoderFrameReport> get frames => _frames.stream;

  @override
  Stream<String> get errors => _errors.stream;

  @override
  Future<void> push(VideoFrame frame) async {
    _count++;
    _width = _width == 0 ? 0 : _width;
    _height = _height == 0 ? 0 : _height;
    if (_count == 1 || _count % 30 == 0) {
      _frames.add(DecoderFrameReport(frames: _count, width: _width, height: _height));
    }
  }

  @override
  Future<void> corruptNextFrame() async {}

  @override
  Future<void> dispose() async {
    await _frames.close();
    await _errors.close();
  }
}
