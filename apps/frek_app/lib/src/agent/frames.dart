/// Length-prefixed framing for the agent's stdio channel.
///
/// Mirrors `crates/core_engine/src/ipc.rs`:
/// `frame := len: u32 LE (kind + payload) | kind: u8 | payload`,
/// `0x01` = JSON ([kindJson]), `0x02` = video access unit whose payload starts
/// with `pts_us: u64 LE | seq: u32 LE | flags: u8 | codec: u8 | reserved: u16`.
library;

import 'dart:convert';
import 'dart:typed_data';

const int kindJson = 0x01;
const int kindVideo = 0x02;
const int maxFrameBytes = 16 * 1024 * 1024;

/// Bytes of the video header that follow the kind byte.
const int videoHeaderBytes = 16;

class FramingException implements Exception {
  FramingException(this.message);

  final String message;

  @override
  String toString() => 'FramingException: $message';
}

/// One decoded frame from the agent.
sealed class AgentFrame {
  const AgentFrame();
}

class JsonFrame extends AgentFrame {
  const JsonFrame(this.json);

  final Map<String, Object?> json;
}

class VideoFrame extends AgentFrame {
  const VideoFrame({
    required this.ptsUs,
    required this.seq,
    required this.keyframe,
    required this.codec,
    required this.data,
  });

  final int ptsUs;
  final int seq;
  final bool keyframe;

  /// 1 = H.264, 2 = H.265, 3 = AV1 (the agent's codec byte).
  final int codec;
  final Uint8List data;

  String get codecName => switch (codec) {
    1 => 'H.264',
    2 => 'H.265',
    3 => 'AV1',
    _ => 'codec $codec',
  };
}

/// Incremental decoder: feed stdout chunks, get complete frames back.
class FrameReader {
  final BytesBuilder _pending = BytesBuilder(copy: true);

  /// Frames completed by this chunk, in wire order.
  List<AgentFrame> push(Uint8List chunk) {
    _pending.add(chunk);
    final buffer = _pending.takeBytes();
    final out = <AgentFrame>[];
    var offset = 0;
    while (buffer.length - offset >= 4) {
      final len = ByteData.sublistView(buffer, offset, offset + 4).getUint32(0, Endian.little);
      if (len == 0 || len > maxFrameBytes) {
        throw FramingException('invalid frame length $len');
      }
      if (buffer.length - offset - 4 < len) break;
      final frame = Uint8List.sublistView(buffer, offset + 4, offset + 4 + len);
      out.add(_decode(frame));
      offset += 4 + len;
    }
    if (offset < buffer.length) _pending.add(Uint8List.sublistView(buffer, offset));
    return out;
  }

  AgentFrame _decode(Uint8List frame) {
    final kind = frame[0];
    final payload = Uint8List.sublistView(frame, 1);
    switch (kind) {
      case kindJson:
        final decoded = jsonDecode(utf8.decode(payload));
        if (decoded is! Map<String, Object?>) {
          throw FramingException('json frame is not an object');
        }
        return JsonFrame(decoded);
      case kindVideo:
        if (payload.length < videoHeaderBytes) {
          throw FramingException('short video frame');
        }
        final header = ByteData.sublistView(payload, 0, videoHeaderBytes);
        return VideoFrame(
          ptsUs: header.getUint64(0, Endian.little),
          seq: header.getUint32(8, Endian.little),
          keyframe: header.getUint8(12) & 1 == 1,
          codec: header.getUint8(13),
          data: Uint8List.sublistView(payload, videoHeaderBytes),
        );
      default:
        throw FramingException('unknown frame kind $kind');
    }
  }
}

/// Encodes one JSON command frame, ready for the agent's stdin.
Uint8List encodeJsonFrame(Map<String, Object?> command) {
  final body = utf8.encode(jsonEncode(command));
  final out = Uint8List(4 + 1 + body.length);
  ByteData.sublistView(out, 0, 4).setUint32(0, 1 + body.length, Endian.little);
  out[4] = kindJson;
  out.setRange(5, out.length, body);
  return out;
}
