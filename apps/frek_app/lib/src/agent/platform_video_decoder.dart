/// Binds the `frek_video` platform plugin to the shell's [VideoDecoder] seam.
library;

import 'dart:async';

import 'package:frek_video/frek_video.dart';

import 'frames.dart';
import 'video_decoder.dart';

class PlatformVideoDecoder implements VideoDecoder, PresentTracer {
  PlatformVideoDecoder._(this._surface);

  final FrekVideoSurface _surface;

  /// Returns `null` when the platform plugin cannot present frames (tests,
  /// unsupported platforms), so the caller can fall back to counting only.
  static Future<VideoDecoder?> create({
    required String codec,
    required int width,
    required int height,
  }) async {
    final surface = await FrekVideoSurface.create(codec: codec, width: width, height: height);
    if (surface == null) return null;
    return PlatformVideoDecoder._(surface);
  }

  @override
  int? get textureId => _surface.textureId;

  @override
  Stream<DecoderFrameReport> get frames => _surface.progress.map(
    (progress) => DecoderFrameReport(
      frames: progress.frames,
      width: progress.width,
      height: progress.height,
    ),
  );

  @override
  Stream<String> get errors => _surface.errors;

  @override
  Stream<PresentWindow> get presentWindows => _surface.trace.map(
    (window) => PresentWindow(
      decoded: window.decoded,
      presented: window.presented,
      coalesced: window.coalesced,
      samples: [
        for (final sample in window.samples)
          PresentSample(
            ptsUs: sample.ptsUs,
            decodeUs: sample.decodeUs,
            holdUs: sample.holdUs,
            gapUs: sample.gapUs,
          ),
      ],
    ),
  );

  @override
  Future<void> setTraceEnabled(bool enabled) => _surface.setTraceEnabled(enabled);

  @override
  Future<void> push(VideoFrame frame) =>
      _surface.push(frame.data, ptsUs: frame.ptsUs, keyframe: frame.keyframe);

  @override
  Future<void> corruptNextFrame() => _surface.debugCorruptNext();

  @override
  Future<void> dispose() => _surface.dispose();
}
