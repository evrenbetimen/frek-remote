import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frek_app/src/agent/frames.dart';
import 'package:frek_app/src/agent/input.dart';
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

class CountingDecoder implements VideoDecoder {
  final StreamController<DecoderFrameReport> framesCtrl =
      StreamController<DecoderFrameReport>.broadcast();
  final StreamController<String> errorsCtrl = StreamController<String>.broadcast();
  bool disposed = false;

  @override
  int? get textureId => 7;

  @override
  Stream<DecoderFrameReport> get frames => framesCtrl.stream;

  @override
  Stream<String> get errors => errorsCtrl.stream;

  @override
  Future<void> push(VideoFrame frame) async {}

  @override
  Future<void> corruptNextFrame() async {}

  @override
  Future<void> dispose() async {
    disposed = true;
    await framesCtrl.close();
    await errorsCtrl.close();
  }
}

class MemorySettings implements SignalingSettings {
  @override
  Future<String> loadSignalingUrl() async => 'ws://127.0.0.1:8787/ws';

  @override
  Future<void> saveSignalingUrl(String value) async {}
}

class MemoryPeers implements PeerHistory {
  @override
  Future<List<RecentPeer>> load() async => <RecentPeer>[];

  @override
  Future<List<RecentPeer>> record(List<RecentPeer> current, RecentPeer peer) async =>
      <RecentPeer>[peer, ...current];
}

/// The DOM `KeyboardEvent.code` set the core's `KeyCode` accepts
/// (`crates/proto/src/input.rs`). The mapper must cover exactly this list.
const List<String> coreDomCodes = <String>[
  'KeyA', 'KeyB', 'KeyC', 'KeyD', 'KeyE', 'KeyF', 'KeyG', 'KeyH', 'KeyI', 'KeyJ', 'KeyK', 'KeyL',
  'KeyM', 'KeyN', 'KeyO', 'KeyP', 'KeyQ', 'KeyR', 'KeyS', 'KeyT', 'KeyU', 'KeyV', 'KeyW', 'KeyX',
  'KeyY', 'KeyZ',
  'Digit0', 'Digit1', 'Digit2', 'Digit3', 'Digit4', 'Digit5', 'Digit6', 'Digit7', 'Digit8',
  'Digit9',
  'F1', 'F2', 'F3', 'F4', 'F5', 'F6', 'F7', 'F8', 'F9', 'F10', 'F11', 'F12',
  'Enter', 'Escape', 'Backspace', 'Tab', 'Space', 'Minus', 'Equal', 'BracketLeft', 'BracketRight',
  'Backslash', 'Semicolon', 'Quote', 'Backquote', 'Comma', 'Period', 'Slash', 'CapsLock',
  'ArrowLeft', 'ArrowRight', 'ArrowUp', 'ArrowDown', 'Home', 'End', 'PageUp', 'PageDown', 'Insert',
  'Delete',
  'ShiftLeft', 'ShiftRight', 'ControlLeft', 'ControlRight', 'AltLeft', 'AltRight', 'MetaLeft',
  'MetaRight',
];

void main() {
  group('key mapping', () {
    test('covers exactly the core key table, with no duplicates', () {
      final mapped = _domCodesOfAllKeys();
      expect(mapped.toSet().length, mapped.length, reason: 'no two keys share a code');
      expect(mapped.toSet(), coreDomCodes.toSet());
      expect(mapped.length, coreDomCodes.length);
    });

    test('keeps the physical layout independent of characters', () {
      expect(domCodeFor(PhysicalKeyboardKey.keyA), 'KeyA');
      expect(domCodeFor(PhysicalKeyboardKey.digit1), 'Digit1');
      expect(domCodeFor(PhysicalKeyboardKey.slash), 'Slash');
      expect(domCodeFor(PhysicalKeyboardKey.controlRight), 'ControlRight');
    });

    test('refuses keys the core would reject', () {
      expect(domCodeFor(PhysicalKeyboardKey.f13), isNull);
      expect(domCodeFor(PhysicalKeyboardKey.numpad1), isNull);
      expect(keyEvent(PhysicalKeyboardKey.numpad1, down: true), isNull);
    });

    test('builds the exact envelopes the agent expects', () {
      expect(keyEvent(PhysicalKeyboardKey.keyA, down: true), {
        'key': {'code': 'KeyA', 'down': true},
      });
      expect(mouseMoveEvent(const Offset(0.25, 0.75)), {
        'mouseMove': {'x': 0.25, 'y': 0.75},
      });
      expect(mouseButtonEvent(kPrimaryMouseButton, down: true), {
        'mouseButton': {'button': 'left', 'down': true},
      });
      expect(mouseButtonEvent(kSecondaryMouseButton, down: false), {
        'mouseButton': {'button': 'right', 'down': false},
      });
      expect(mouseButtonEvent(0x40, down: true), isNull);
      expect(wheelEvent(dx: 0, dy: 0), isNull);
      expect(releaseAllEvent, 'releaseAll');
    });
  });

  group('normalisation', () {
    test('maps the painted frame, not the whole stage', () {
      const viewport = Size(1000, 1000);
      const frame = Size(1920, 1080);
      final centre = normalizePointer(const Offset(500, 500), viewport, frame)!;
      expect(centre.dx, closeTo(0.5, 1e-9));
      expect(centre.dy, closeTo(0.5, 1e-9));

      // The letterbox bars are above and below a 16:9 frame in a square stage.
      final top = normalizePointer(const Offset(500, 0), viewport, frame)!;
      expect(top.dy, closeTo(0.0, 1e-9));
      final bottom = normalizePointer(const Offset(500, 1000), viewport, frame)!;
      expect(bottom.dy, closeTo(1.0, 1e-9));
      final left = normalizePointer(const Offset(0, 500), viewport, frame)!;
      expect(left.dx, closeTo(0.0, 1e-9));
    });

    test('returns nothing before the frame size is known', () {
      expect(normalizePointer(Offset.zero, const Size(400, 300), Size.zero), isNull);
    });

    test('scales scroll to device pixels and clamps to the host limit', () {
      expect(wheelPixels(10, 2), 20);
      expect(wheelPixels(-10, 1), -10);
      expect(wheelPixels(1000, 2), maxWheelPixels);
      expect(wheelPixels(-1000, 2), -maxWheelPixels);
      expect(wheelPixels(5, 0), 5);
    });
  });

  group('forwarding gate', () {
    late FakeTransport transport;
    late AppModel model;

    setUp(() async {
      transport = FakeTransport();
      model = AppModel(
        transportFactory: (_) => transport,
        settings: MemorySettings(),
        peers: MemoryPeers(),
        decoderFactory: ({required codec, required width, required height}) async =>
            CountingDecoder(),
      );
      await model.initialize();
      model.connect(deviceId: '123456789', password: 'ABCD2345');
      transport.emit(const SessionEvent(role: SessionRole.viewer, state: SessionState.connected));
      await Future<void>.delayed(Duration.zero);
      transport.sent.clear();
    });

    tearDown(() => model.dispose());

    List<Map<String, Object?>> inputCommands() =>
        transport.sent.where((c) => c['type'] == 'viewer.input').toList();

    test('sends nothing until the remote host grants control', () async {
      expect(model.canForwardInput, isFalse);
      expect(model.inputBlockedReason, 'Uzak bilgisayarın kontrol izni bekleniyor');
      expect(model.sendInput(keyEvent(PhysicalKeyboardKey.keyA, down: true)), isFalse);
      expect(inputCommands(), isEmpty);
    });

    test('forwards pointer and key envelopes once control is allowed', () async {
      transport.emit(const ControlEvent(allowed: true));
      await Future<void>.delayed(Duration.zero);

      expect(model.canForwardInput, isTrue);
      expect(model.inputBlockedReason, isNull);
      expect(model.sendInput(mouseMoveEvent(const Offset(0.5, 0.5))), isTrue);
      expect(model.sendInput(keyEvent(PhysicalKeyboardKey.keyA, down: true)), isTrue);

      final sent = inputCommands();
      expect(sent, hasLength(2));
      expect(sent.first['event'], {
        'mouseMove': {'x': 0.5, 'y': 0.5},
      });
      expect(sent.last['event'], {
        'key': {'code': 'KeyA', 'down': true},
      });
      expect(model.inputForwarded, 2);
      expect(model.lastInputAt, isNotNull);
    });

    test('releases held input when the host revokes control', () async {
      transport.emit(const ControlEvent(allowed: true));
      await Future<void>.delayed(Duration.zero);
      transport.sent.clear();

      transport.emit(const ControlEvent(allowed: false));
      await Future<void>.delayed(Duration.zero);

      expect(inputCommands(), hasLength(1));
      expect(inputCommands().single['event'], 'releaseAll');
      expect(model.canForwardInput, isFalse);
      expect(model.inputBlockedReason, 'Uzak bilgisayar kontrolü kapatmış');

      transport.sent.clear();
      expect(model.sendInput(keyEvent(PhysicalKeyboardKey.keyA, down: true)), isFalse);
      expect(inputCommands(), isEmpty);
    });

    test('releases held input before disconnecting', () async {
      transport.emit(const ControlEvent(allowed: true));
      await Future<void>.delayed(Duration.zero);
      transport.sent.clear();

      model.disconnect();
      final types = transport.sent.map((c) => c['type']).toList();
      expect(types.first, 'viewer.input');
      expect(transport.sent.first['event'], 'releaseAll');
      expect(types, contains('viewer.disconnect'));
    });

    test('sends nothing when the session has ended', () async {
      transport.emit(const ControlEvent(allowed: true));
      transport.emit(const SessionEvent(role: SessionRole.viewer, state: SessionState.ended));
      await Future<void>.delayed(Duration.zero);
      transport.sent.clear();

      expect(model.canForwardInput, isFalse);
      expect(model.inputBlockedReason, 'Bağlantı yok');
      expect(model.sendInput(mouseMoveEvent(Offset.zero)), isFalse);
      expect(inputCommands(), isEmpty);
    });

  });
}

/// All DOM codes the mapper knows, via the physical keys in the core's table.
List<String> _domCodesOfAllKeys() {
  final physical = <PhysicalKeyboardKey>[
    PhysicalKeyboardKey.keyA,
    PhysicalKeyboardKey.keyB,
    PhysicalKeyboardKey.keyC,
    PhysicalKeyboardKey.keyD,
    PhysicalKeyboardKey.keyE,
    PhysicalKeyboardKey.keyF,
    PhysicalKeyboardKey.keyG,
    PhysicalKeyboardKey.keyH,
    PhysicalKeyboardKey.keyI,
    PhysicalKeyboardKey.keyJ,
    PhysicalKeyboardKey.keyK,
    PhysicalKeyboardKey.keyL,
    PhysicalKeyboardKey.keyM,
    PhysicalKeyboardKey.keyN,
    PhysicalKeyboardKey.keyO,
    PhysicalKeyboardKey.keyP,
    PhysicalKeyboardKey.keyQ,
    PhysicalKeyboardKey.keyR,
    PhysicalKeyboardKey.keyS,
    PhysicalKeyboardKey.keyT,
    PhysicalKeyboardKey.keyU,
    PhysicalKeyboardKey.keyV,
    PhysicalKeyboardKey.keyW,
    PhysicalKeyboardKey.keyX,
    PhysicalKeyboardKey.keyY,
    PhysicalKeyboardKey.keyZ,
    PhysicalKeyboardKey.digit0,
    PhysicalKeyboardKey.digit1,
    PhysicalKeyboardKey.digit2,
    PhysicalKeyboardKey.digit3,
    PhysicalKeyboardKey.digit4,
    PhysicalKeyboardKey.digit5,
    PhysicalKeyboardKey.digit6,
    PhysicalKeyboardKey.digit7,
    PhysicalKeyboardKey.digit8,
    PhysicalKeyboardKey.digit9,
    PhysicalKeyboardKey.f1,
    PhysicalKeyboardKey.f2,
    PhysicalKeyboardKey.f3,
    PhysicalKeyboardKey.f4,
    PhysicalKeyboardKey.f5,
    PhysicalKeyboardKey.f6,
    PhysicalKeyboardKey.f7,
    PhysicalKeyboardKey.f8,
    PhysicalKeyboardKey.f9,
    PhysicalKeyboardKey.f10,
    PhysicalKeyboardKey.f11,
    PhysicalKeyboardKey.f12,
    PhysicalKeyboardKey.enter,
    PhysicalKeyboardKey.escape,
    PhysicalKeyboardKey.backspace,
    PhysicalKeyboardKey.tab,
    PhysicalKeyboardKey.space,
    PhysicalKeyboardKey.minus,
    PhysicalKeyboardKey.equal,
    PhysicalKeyboardKey.bracketLeft,
    PhysicalKeyboardKey.bracketRight,
    PhysicalKeyboardKey.backslash,
    PhysicalKeyboardKey.semicolon,
    PhysicalKeyboardKey.quote,
    PhysicalKeyboardKey.backquote,
    PhysicalKeyboardKey.comma,
    PhysicalKeyboardKey.period,
    PhysicalKeyboardKey.slash,
    PhysicalKeyboardKey.capsLock,
    PhysicalKeyboardKey.arrowLeft,
    PhysicalKeyboardKey.arrowRight,
    PhysicalKeyboardKey.arrowUp,
    PhysicalKeyboardKey.arrowDown,
    PhysicalKeyboardKey.home,
    PhysicalKeyboardKey.end,
    PhysicalKeyboardKey.pageUp,
    PhysicalKeyboardKey.pageDown,
    PhysicalKeyboardKey.insert,
    PhysicalKeyboardKey.delete,
    PhysicalKeyboardKey.shiftLeft,
    PhysicalKeyboardKey.shiftRight,
    PhysicalKeyboardKey.controlLeft,
    PhysicalKeyboardKey.controlRight,
    PhysicalKeyboardKey.altLeft,
    PhysicalKeyboardKey.altRight,
    PhysicalKeyboardKey.metaLeft,
    PhysicalKeyboardKey.metaRight,
  ];
  return physical.map((k) => domCodeFor(k) ?? '<unmapped:${k.debugName}>').toList();
}
