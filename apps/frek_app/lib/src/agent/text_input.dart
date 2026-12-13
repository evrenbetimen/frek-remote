/// The keyboard's two paths to the remote.
///
/// Raw key codes are physical positions (`crates/proto/src/input.rs`), which is
/// right for shortcuts but wrong for anything a layout or an input method
/// decides: a Turkish `ç`, a dead key, a CJK conversion. Those travel as
/// committed text instead, produced by the platform's own text input through a
/// hidden editable surface. This file holds the decisions — which key takes
/// which path, and which slice of an editing value is new — with no widgets, so
/// both can be unit tested.
library;

import 'dart:collection';

import 'package:flutter/services.dart';

/// How one key event travels.
enum KeyPath {
  /// Forwarded as `{key: {code, down}}` exactly as before.
  raw,

  /// Left to the platform text input; whatever it commits is forwarded as
  /// `{text: {text}}`.
  text,
}

/// Decides per event whether it is a shortcut/functional key or input-method
/// text. A key's choice at press time also decides its release, so the remote
/// never sees half a chord.
class KeyPathRouter {
  final Set<PhysicalKeyboardKey> _rawDown = <PhysicalKeyboardKey>{};

  KeyPath route(KeyEvent event) {
    final physical = event.physicalKey;
    if (event is KeyUpEvent) {
      return _rawDown.remove(physical) ? KeyPath.raw : KeyPath.text;
    }
    final path = _classify(event);
    if (path == KeyPath.raw) _rawDown.add(physical);
    return path;
  }

  /// Forgets held keys (focus loss, control revoked, session end).
  void clear() => _rawDown.clear();

  KeyPath _classify(KeyEvent event) {
    final logical = event.logicalKey;
    if (_modifierKeys.contains(logical)) return KeyPath.raw;
    // Ctrl and Cmd are commands on every layout; Alt is not, because on macOS
    // Option is how dead keys compose (Option+u, then u -> û), so Alt+printable
    // stays on the text path.
    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isControlPressed || keyboard.isMetaPressed) return KeyPath.raw;
    if (_functionalKeys.contains(logical)) return KeyPath.raw;
    return KeyPath.text;
  }
}

/// Turns the hidden editor's value into the text the remote is still missing.
///
/// The editor mirrors what was typed locally so the platform input method has a
/// document to compose into. Only committed text is forwarded: while a
/// composition is open (a dead key, a CJK conversion) nothing leaves, because
/// the remote must never receive a preview it would have to undo.
class TextCommitter {
  String _sent = '';

  /// The text to forward for this value, or `null` when there is nothing new.
  String? next(TextEditingValue value) {
    if (value.composing.isValid && !value.composing.isCollapsed) return null;
    final text = value.text;
    if (text.length > _sent.length && text.startsWith(_sent)) {
      final delta = text.substring(_sent.length);
      _sent = text;
      return delta;
    }
    // The field shrank or was rewritten — a backspace, a selection replace, or
    // our own reset. The raw path (or the remote itself) already handled that,
    // so resync instead of inventing deletions.
    _sent = text;
    return null;
  }

  /// What has been forwarded since the last reset; the editor is cleared up to
  /// here so a long session does not compose into an ever-growing string.
  String get forwarded => _sent;

  void reset() => _sent = '';
}

final Set<LogicalKeyboardKey> _modifierKeys = HashSet<LogicalKeyboardKey>.of(<LogicalKeyboardKey>{
  LogicalKeyboardKey.shiftLeft,
  LogicalKeyboardKey.shiftRight,
  LogicalKeyboardKey.controlLeft,
  LogicalKeyboardKey.controlRight,
  LogicalKeyboardKey.altLeft,
  LogicalKeyboardKey.altRight,
  LogicalKeyboardKey.metaLeft,
  LogicalKeyboardKey.metaRight,
  LogicalKeyboardKey.capsLock,
});

/// Keys whose meaning is the key itself, not the character it would produce:
/// the remote's editing, navigation and function keys.
final Set<LogicalKeyboardKey> _functionalKeys = HashSet<LogicalKeyboardKey>.of(<LogicalKeyboardKey>{
  LogicalKeyboardKey.enter,
  LogicalKeyboardKey.numpadEnter,
  LogicalKeyboardKey.escape,
  LogicalKeyboardKey.backspace,
  LogicalKeyboardKey.tab,
  LogicalKeyboardKey.delete,
  LogicalKeyboardKey.insert,
  LogicalKeyboardKey.arrowLeft,
  LogicalKeyboardKey.arrowRight,
  LogicalKeyboardKey.arrowUp,
  LogicalKeyboardKey.arrowDown,
  LogicalKeyboardKey.home,
  LogicalKeyboardKey.end,
  LogicalKeyboardKey.pageUp,
  LogicalKeyboardKey.pageDown,
  LogicalKeyboardKey.f1,
  LogicalKeyboardKey.f2,
  LogicalKeyboardKey.f3,
  LogicalKeyboardKey.f4,
  LogicalKeyboardKey.f5,
  LogicalKeyboardKey.f6,
  LogicalKeyboardKey.f7,
  LogicalKeyboardKey.f8,
  LogicalKeyboardKey.f9,
  LogicalKeyboardKey.f10,
  LogicalKeyboardKey.f11,
  LogicalKeyboardKey.f12,
  LogicalKeyboardKey.printScreen,
  LogicalKeyboardKey.scrollLock,
  LogicalKeyboardKey.pause,
  LogicalKeyboardKey.contextMenu,
});
