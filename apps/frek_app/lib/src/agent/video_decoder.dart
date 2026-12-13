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
