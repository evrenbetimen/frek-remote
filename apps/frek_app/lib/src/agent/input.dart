/// Maps local pointer and keyboard input to the agent's `viewer.input`
/// envelopes.
///
/// Pure Dart (no widgets), because the mapping is the part that has to be
/// right: DOM `KeyboardEvent.code` is a *physical* position, coordinates are
/// normalized to the painted frame rather than the stage, and the host's
/// sanitizer clamps what it receives anyway.
library;

import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';

/// The agent's wheel clamp, in device pixels (`InputPolicy::max_wheel`).
const double maxWheelPixels = 1200;

/// DOM `KeyboardEvent.code` for a physical key, or `null` when the core's
/// `KeyCode` table does not know it (numpad, media keys, Fn, IME keys).
///
/// Unknown keys are never forwarded: the agent would reject the whole command.
String? domCodeFor(PhysicalKeyboardKey key) => _domCodes[key];

/// Maps a pointer position inside [viewport] to `[0, 1]` over the letterboxed
/// [frame], the same way the Electron shell's `contentBox` does. Returns `null`
/// before the first frame tells us its size.
Offset? normalizePointer(Offset local, Size viewport, Size frame) {
  if (frame.width <= 0 || frame.height <= 0 || viewport.width <= 0 || viewport.height <= 0) {
    return null;
  }
  final scale = math.min(viewport.width / frame.width, viewport.height / frame.height);
  final width = frame.width * scale;
  final height = frame.height * scale;
  final left = (viewport.width - width) / 2;
  final top = (viewport.height - height) / 2;
  return Offset(
    ((local.dx - left) / width).clamp(0.0, 1.0),
    ((local.dy - top) / height).clamp(0.0, 1.0),
  );
}

/// Scroll delta in device pixels. Flutter reports logical pixels, the host
/// injects pixels, so a Retina trackpad needs the ratio applied.
double wheelPixels(double delta, double devicePixelRatio) {
  final scaled = delta * (devicePixelRatio <= 0 ? 1 : devicePixelRatio);
  return scaled.clamp(-maxWheelPixels, maxWheelPixels);
}

/// Buttons the core knows, as the single-bit masks Flutter reports.
const List<int> knownMouseButtons = <int>[
  kPrimaryMouseButton,
  kSecondaryMouseButton,
  kMiddleMouseButton,
  kBackMouseButton,
  kForwardMouseButton,
];

const Map<int, String> _domButtonNames = <int, String>{
  kPrimaryMouseButton: 'left',
  kSecondaryMouseButton: 'right',
  kMiddleMouseButton: 'middle',
  kBackMouseButton: 'back',
  kForwardMouseButton: 'forward',
};

/// `{mouseButton: {button, down}}`, or `null` for a button the core refuses.
Map<String, Object?>? mouseButtonEvent(int button, {required bool down}) {
  final name = _domButtonNames[button];
  if (name == null) return null;
  return <String, Object?>{
    'mouseButton': <String, Object?>{'button': name, 'down': down},
  };
}

Map<String, Object?> mouseMoveEvent(Offset point) => <String, Object?>{
  'mouseMove': <String, Object?>{'x': point.dx, 'y': point.dy},
};

Map<String, Object?>? wheelEvent({required double dx, required double dy}) {
  if (dx == 0 && dy == 0) return null;
  return <String, Object?>{
    'wheel': <String, Object?>{'dx': dx, 'dy': dy},
  };
}

/// `{key: {code, down}}`, or `null` for a key the core's table lacks.
Map<String, Object?>? keyEvent(PhysicalKeyboardKey key, {required bool down}) {
  final code = domCodeFor(key);
  if (code == null) return null;
  return <String, Object?>{
    'key': <String, Object?>{'code': code, 'down': down},
  };
}

/// `{text: {text}}`: committed text from a layout or an input method, injected
/// as a string rather than replayed as keycodes. The core filters control and
/// bidi characters and caps one event at 256 characters, so callers keep the
/// slice small.
Map<String, Object?>? textEvent(String text) {
  if (text.isEmpty) return null;
  return <String, Object?>{
    'text': <String, Object?>{'text': text},
  };
}

/// `InputEvent::ReleaseAll` is an opaque unit variant, so it serializes to the
/// bare string rather than an object.
const Object releaseAllEvent = 'releaseAll';

/// Physical key → DOM code, limited to the core's `KeyCode` list
/// (`crates/proto/src/input.rs`). Kept as constants rather than computed from
/// HID usage so a keyboard the table does not name is visibly unsupported.
final Map<PhysicalKeyboardKey, String> _domCodes = <PhysicalKeyboardKey, String>{
  PhysicalKeyboardKey.keyA: 'KeyA',
  PhysicalKeyboardKey.keyB: 'KeyB',
  PhysicalKeyboardKey.keyC: 'KeyC',
  PhysicalKeyboardKey.keyD: 'KeyD',
  PhysicalKeyboardKey.keyE: 'KeyE',
  PhysicalKeyboardKey.keyF: 'KeyF',
  PhysicalKeyboardKey.keyG: 'KeyG',
  PhysicalKeyboardKey.keyH: 'KeyH',
  PhysicalKeyboardKey.keyI: 'KeyI',
  PhysicalKeyboardKey.keyJ: 'KeyJ',
  PhysicalKeyboardKey.keyK: 'KeyK',
  PhysicalKeyboardKey.keyL: 'KeyL',
  PhysicalKeyboardKey.keyM: 'KeyM',
  PhysicalKeyboardKey.keyN: 'KeyN',
  PhysicalKeyboardKey.keyO: 'KeyO',
  PhysicalKeyboardKey.keyP: 'KeyP',
  PhysicalKeyboardKey.keyQ: 'KeyQ',
  PhysicalKeyboardKey.keyR: 'KeyR',
  PhysicalKeyboardKey.keyS: 'KeyS',
  PhysicalKeyboardKey.keyT: 'KeyT',
  PhysicalKeyboardKey.keyU: 'KeyU',
  PhysicalKeyboardKey.keyV: 'KeyV',
  PhysicalKeyboardKey.keyW: 'KeyW',
  PhysicalKeyboardKey.keyX: 'KeyX',
  PhysicalKeyboardKey.keyY: 'KeyY',
  PhysicalKeyboardKey.keyZ: 'KeyZ',
  PhysicalKeyboardKey.digit0: 'Digit0',
  PhysicalKeyboardKey.digit1: 'Digit1',
  PhysicalKeyboardKey.digit2: 'Digit2',
  PhysicalKeyboardKey.digit3: 'Digit3',
  PhysicalKeyboardKey.digit4: 'Digit4',
  PhysicalKeyboardKey.digit5: 'Digit5',
  PhysicalKeyboardKey.digit6: 'Digit6',
  PhysicalKeyboardKey.digit7: 'Digit7',
  PhysicalKeyboardKey.digit8: 'Digit8',
  PhysicalKeyboardKey.digit9: 'Digit9',
  PhysicalKeyboardKey.f1: 'F1',
  PhysicalKeyboardKey.f2: 'F2',
  PhysicalKeyboardKey.f3: 'F3',
  PhysicalKeyboardKey.f4: 'F4',
  PhysicalKeyboardKey.f5: 'F5',
  PhysicalKeyboardKey.f6: 'F6',
  PhysicalKeyboardKey.f7: 'F7',
  PhysicalKeyboardKey.f8: 'F8',
  PhysicalKeyboardKey.f9: 'F9',
  PhysicalKeyboardKey.f10: 'F10',
  PhysicalKeyboardKey.f11: 'F11',
  PhysicalKeyboardKey.f12: 'F12',
  PhysicalKeyboardKey.enter: 'Enter',
  PhysicalKeyboardKey.escape: 'Escape',
  PhysicalKeyboardKey.backspace: 'Backspace',
  PhysicalKeyboardKey.tab: 'Tab',
  PhysicalKeyboardKey.space: 'Space',
  PhysicalKeyboardKey.minus: 'Minus',
  PhysicalKeyboardKey.equal: 'Equal',
  PhysicalKeyboardKey.bracketLeft: 'BracketLeft',
  PhysicalKeyboardKey.bracketRight: 'BracketRight',
  PhysicalKeyboardKey.backslash: 'Backslash',
  PhysicalKeyboardKey.semicolon: 'Semicolon',
  PhysicalKeyboardKey.quote: 'Quote',
  PhysicalKeyboardKey.backquote: 'Backquote',
  PhysicalKeyboardKey.comma: 'Comma',
  PhysicalKeyboardKey.period: 'Period',
  PhysicalKeyboardKey.slash: 'Slash',
  PhysicalKeyboardKey.capsLock: 'CapsLock',
  PhysicalKeyboardKey.arrowLeft: 'ArrowLeft',
  PhysicalKeyboardKey.arrowRight: 'ArrowRight',
  PhysicalKeyboardKey.arrowUp: 'ArrowUp',
  PhysicalKeyboardKey.arrowDown: 'ArrowDown',
  PhysicalKeyboardKey.home: 'Home',
  PhysicalKeyboardKey.end: 'End',
  PhysicalKeyboardKey.pageUp: 'PageUp',
  PhysicalKeyboardKey.pageDown: 'PageDown',
  PhysicalKeyboardKey.insert: 'Insert',
  PhysicalKeyboardKey.delete: 'Delete',
  PhysicalKeyboardKey.shiftLeft: 'ShiftLeft',
  PhysicalKeyboardKey.shiftRight: 'ShiftRight',
  PhysicalKeyboardKey.controlLeft: 'ControlLeft',
  PhysicalKeyboardKey.controlRight: 'ControlRight',
  PhysicalKeyboardKey.altLeft: 'AltLeft',
  PhysicalKeyboardKey.altRight: 'AltRight',
  PhysicalKeyboardKey.metaLeft: 'MetaLeft',
  PhysicalKeyboardKey.metaRight: 'MetaRight',
};
