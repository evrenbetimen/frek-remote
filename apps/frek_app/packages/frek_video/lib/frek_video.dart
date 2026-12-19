/// Flutter side of the `frek_video` plugin: one texture, one decoder.
library;

import 'dart:async';

import 'package:flutter/services.dart';

/// Colour/structure the decoder reports when it has painted a frame.
class DecodeProgress {
  const DecodeProgress({required this.frames, required this.width, required this.height});

  final int frames;
  final int width;
  final int height;
}

/// One picture the engine pulled for a composited frame, as the plugin timed
/// it. Durations are the plugin's own monotonic microseconds.
class PresentFrame {
  const PresentFrame({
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

/// One second of the plugin's present-stage counters. Only produced while
/// tracing is on.
class PresentSnapshot {
  const PresentSnapshot({
    required this.decoded,
    required this.presented,
    required this.coalesced,
    required this.samples,
  });

  final int decoded;
  final int presented;
  final int coalesced;
  final List<PresentFrame> samples;
}

/// A VideoToolbox-backed decoder presented as a Flutter texture.
class FrekVideoSurface {
  FrekVideoSurface._(this.textureId);

  static const MethodChannel _channel = MethodChannel('org.frek.remote/video');
  static FrekVideoSurface? _active;

  final int textureId;
  final StreamController<DecodeProgress> _progress = StreamController<DecodeProgress>.broadcast();
  final StreamController<String> _errors = StreamController<String>.broadcast();
  final StreamController<PresentSnapshot> _trace = StreamController<PresentSnapshot>.broadcast();
  bool _disposed = false;

  /// Cumulative decoded frame count, plus the decoded dimensions.
  Stream<DecodeProgress> get progress => _progress.stream;

  /// Decode failures; the shell turns each into a keyframe request.
  Stream<String> get errors => _errors.stream;

  /// One window per second of the present stage, while [setTraceEnabled] is on.
  Stream<PresentSnapshot> get trace => _trace.stream;

  /// Turns the plugin's per-frame tracing on or off. Off by default; while off
  /// the plugin does nothing extra per frame.
  Future<void> setTraceEnabled(bool enabled) async {
    if (_disposed) return;
    try {
      await _channel.invokeMethod<void>('setTrace', {'enabled': enabled});
    } on MissingPluginException {
      // Nothing to trace off-device.
    } on PlatformException {
      // Tracing is diagnostic; never let it take a session down.
    }
  }

  /// Creates the surface and its texture. Returns `null` when the platform
  /// plugin is unavailable (for example in a widget test).
  static Future<FrekVideoSurface?> create({
    required String codec,
    required int width,
    required int height,
  }) async {
    await _active?.dispose();
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>('create');
      final id = result?['textureId'];
      if (id is! int || id < 0) return null;
      final surface = FrekVideoSurface._(id);
      _channel.setMethodCallHandler(surface._onMethodCall);
      await _channel.invokeMethod<void>('configure', {
        'codec': codec,
        'width': width,
        'height': height,
      });
      _active = surface;
      return surface;
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  Future<dynamic> _onMethodCall(MethodCall call) async {
    switch (call.method) {
      case 'decoded':
        final args = call.arguments as Map<Object?, Object?>? ?? const {};
        _progress.add(
          DecodeProgress(
            frames: (args['frames'] as int?) ?? 0,
            width: (args['width'] as int?) ?? 0,
            height: (args['height'] as int?) ?? 0,
          ),
        );
      case 'decodeError':
        final args = call.arguments as Map<Object?, Object?>? ?? const {};
        _errors.add((args['message'] as String?) ?? 'decode error');
      case 'trace':
        final args = call.arguments as Map<Object?, Object?>? ?? const {};
        final rows = args['samples'] as List<Object?>? ?? const <Object?>[];
        _trace.add(
          PresentSnapshot(
            decoded: (args['decoded'] as int?) ?? 0,
            presented: (args['presented'] as int?) ?? 0,
            coalesced: (args['coalesced'] as int?) ?? 0,
            samples: [
              for (final row in rows)
                if (row is List && row.length == 4)
                  PresentFrame(
                    ptsUs: (row[0] as int?) ?? 0,
                    decodeUs: (row[1] as int?) ?? 0,
                    holdUs: (row[2] as int?) ?? 0,
                    gapUs: (row[3] as int?) ?? 0,
                  ),
            ],
          ),
        );
    }
    return null;
  }

  /// Hands one Annex-B access unit to VideoToolbox.
  Future<void> push(Uint8List data, {required int ptsUs, required bool keyframe}) async {
    if (_disposed) return;
    await _channel.invokeMethod<void>('push', {
      'data': data,
      'ptsUs': ptsUs,
      'keyframe': keyframe,
    });
  }

  /// Test hook: damages the next access unit so the recovery path can be seen.
  Future<void> debugCorruptNext() async {
    if (_disposed) return;
    await _channel.invokeMethod<void>('debugCorruptNext');
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    if (identical(_active, this)) {
      _active = null;
      _channel.setMethodCallHandler(null);
    }
    try {
      await _channel.invokeMethod<void>('dispose');
    } on MissingPluginException {
      // Nothing to release off-device.
    }
    await _progress.close();
    await _errors.close();
    await _trace.close();
  }
}
