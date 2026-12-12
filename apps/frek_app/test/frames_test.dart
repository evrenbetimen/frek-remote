import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:frek_app/src/agent/frames.dart';

Uint8List _jsonFrame(Map<String, Object?> payload) => encodeJsonFrame(payload);

Uint8List _videoFrame({
  required int ptsUs,
  required int seq,
  required bool keyframe,
  required List<int> data,
}) {
  final header = ByteData(16)
    ..setUint64(0, ptsUs, Endian.little)
    ..setUint32(8, seq, Endian.little)
    ..setUint8(12, keyframe ? 1 : 0)
    ..setUint8(13, 2);
  final body = header.buffer.asUint8List();
  final out = Uint8List(4 + 1 + body.length + data.length);
  ByteData.sublistView(out, 0, 4).setUint32(0, 1 + body.length + data.length, Endian.little);
  out[4] = kindVideo;
  out.setRange(5, 5 + body.length, body);
  out.setRange(5 + body.length, out.length, data);
  return out;
}

void main() {
  group('FrameReader', () {
    test('decodes a JSON event frame', () {
      final reader = FrameReader();
      final frames = reader.push(_jsonFrame({'type': 'control', 'allowed': true}));
      expect(frames, hasLength(1));
      final frame = frames.single as JsonFrame;
      expect(frame.json['type'], 'control');
      expect(frame.json['allowed'], true);
    });

    test('decodes a video access unit with its 16-byte header', () {
      final reader = FrameReader();
      final frames = reader.push(
        _videoFrame(ptsUs: 123456, seq: 9, keyframe: true, data: const [0, 0, 1, 0x65]),
      );
      final frame = frames.single as VideoFrame;
      expect(frame.ptsUs, 123456);
      expect(frame.seq, 9);
      expect(frame.keyframe, isTrue);
      expect(frame.codecName, 'H.265');
      expect(frame.data, const [0, 0, 1, 0x65]);
    });

    test('reassembles frames split across chunk boundaries', () {
      final reader = FrameReader();
      final all = <int>[..._jsonFrame({'type': 'stats', 'fps': 30}), ..._jsonFrame({'type': 'control'})];
      final frames = <AgentFrame>[];
      // Deliberately awkward chunk sizes: header split in two, then the rest.
      for (var i = 0; i < all.length; i += 3) {
        final end = (i + 3 <= all.length) ? i + 3 : all.length;
        frames.addAll(reader.push(Uint8List.fromList(all.sublist(i, end))));
      }
      expect(frames, hasLength(2));
      expect((frames[0] as JsonFrame).json['type'], 'stats');
      expect((frames[1] as JsonFrame).json['type'], 'control');
    });

    test('rejects an impossible length instead of allocating', () {
      final reader = FrameReader();
      final bogus = Uint8List(8)..setRange(0, 4, [0xFF, 0xFF, 0xFF, 0xFF]);
      expect(() => reader.push(bogus), throwsA(isA<FramingException>()));
    });

    test('rejects an unknown frame kind', () {
      final reader = FrameReader();
      final out = Uint8List(6);
      ByteData.sublistView(out, 0, 4).setUint32(0, 2, Endian.little);
      out[4] = 0x09;
      expect(() => reader.push(out), throwsA(isA<FramingException>()));
    });
  });

  group('encodeJsonFrame', () {
    test('matches the Rust byte layout', () {
      final frame = encodeJsonFrame({'type': 'host.stop'});
      final payload = utf8.encode(jsonEncode({'type': 'host.stop'}));
      final len = ByteData.sublistView(frame, 0, 4).getUint32(0, Endian.little);
      expect(len, payload.length + 1);
      expect(frame.length, 4 + 1 + payload.length);
      expect(frame[4], kindJson);
      expect(utf8.decode(frame.sublist(5)), jsonEncode({'type': 'host.stop'}));
    });
  });
}
