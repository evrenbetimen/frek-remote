/// The status item's state, pushed from the shell and rendered by
/// `macos/Runner/MenuBar.swift`.
///
/// The native side never guesses: it shows the last snapshot and forwards
/// clicks, and the shell decides what a click means. On a platform without the
/// channel (tests, other targets) every call is a no-op and [available] stays
/// false, so nothing in the UI depends on the menu bar existing.
library;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'app_model.dart';

class MenuBarBridge {
  MenuBarBridge({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('frek/menubar');

  final MethodChannel _channel;
  AppModel? _model;
  bool _available = true;
  bool _pushing = false;

  bool get available => _available;

  /// Starts mirroring [model] into the status item and answers its menu.
  void bind(AppModel model) {
    _model?.removeListener(_push);
    _model = model;
    model.addListener(_push);
    _channel.setMethodCallHandler(_onCall);
    _push();
  }

  void dispose() {
    _model?.removeListener(_push);
    _model = null;
    _channel.setMethodCallHandler(null);
  }

  Future<void> _push() async {
    final model = _model;
    if (model == null || _pushing) return;
    _pushing = true;
    try {
      await _channel.invokeMethod<void>('update', <String, Object?>{
        'agentReady': model.agentReady,
        'hosting': model.hosting,
        'sessionLive': model.hostSessionLive,
        'sessionPeer': _prettyId(model.hostSessionPeer),
        'password': model.host?.password,
        'lastActivity': model.lastActivityText,
        'tooltip': _tooltip(model),
      });
      _available = true;
    } on MissingPluginException {
      _available = false;
    } on PlatformException catch (error) {
      _available = false;
      debugPrint('menu bar unavailable: ${error.message}');
    } finally {
      _pushing = false;
    }
  }

  Future<Object?> _onCall(MethodCall call) async {
    final model = _model;
    switch (call.method) {
      case 'toggleHost':
        if (model == null) return null;
        if (model.hosting) {
          model.stopHosting();
        } else {
          await model.startHosting();
        }
        return null;
      case 'passwordCopied':
        final password = call.arguments;
        if (model != null && password is String) model.notePasswordCopied(password);
        return null;
      case 'quit':
        if (model != null) await model.shutdown();
        // Only after the agent is closed does the process go away.
        try {
          await _channel.invokeMethod<void>('terminate');
        } on PlatformException {
          // Nothing else to do: the window is already going away.
        }
        return null;
      default:
        return null;
    }
  }

  /// What the OS actually reports for the login item — never a remembered click.
  Future<LoginItemState> loginItemStatus() async {
    try {
      final result = await _channel.invokeMapMethod<String, Object?>('loginItemStatus');
      return LoginItemState.fromMap(result);
    } on MissingPluginException {
      _available = false;
      return _noBridge;
    } on PlatformException catch (error) {
      return LoginItemState(available: false, enabled: false, detail: error.message ?? error.code);
    } on Object catch (error) {
      // A test host answers `null` for a channel it does not know; either way
      // the honest answer is that the state could not be read.
      return LoginItemState(available: false, enabled: false, detail: '$error');
    }
  }

  Future<LoginItemState> setLoginItem(bool enabled) async {
    try {
      final result = await _channel.invokeMapMethod<String, Object?>('setLoginItem', {
        'enabled': enabled,
      });
      return LoginItemState.fromMap(result);
    } on MissingPluginException {
      return _noBridge;
    } on PlatformException catch (error) {
      return LoginItemState(available: false, enabled: false, detail: error.message ?? error.code);
    } on Object catch (error) {
      return LoginItemState(available: false, enabled: false, detail: '$error');
    }
  }

  static const LoginItemState _noBridge = LoginItemState(
    available: false,
    enabled: false,
    detail: 'Bu yapıda menü çubuğu köprüsü yok.',
  );

  static String _tooltip(AppModel model) {
    if (model.hostSessionLive) return 'Frek Remote · oturum canlı';
    if (model.hosting) return 'Frek Remote · erişim açık';
    return 'Frek Remote · hazır';
  }

  static String? _prettyId(String? id) {
    if (id == null || id.length != 9) return id;
    return '${id.substring(0, 3)} ${id.substring(3, 6)} ${id.substring(6)}';
  }
}

class LoginItemState {
  const LoginItemState({
    required this.available,
    required this.enabled,
    required this.detail,
  });

  factory LoginItemState.fromMap(Map<String, Object?>? map) {
    if (map == null) {
      return const LoginItemState(
        available: false,
        enabled: false,
        detail: 'Menü çubuğu köprüsü durum bildirmedi.',
      );
    }
    return LoginItemState(
      available: map['available'] == true,
      enabled: map['enabled'] == true,
      detail: (map['detail'] as String?) ?? '',
    );
  }

  final bool available;
  final bool enabled;

  /// What macOS said, in its own words: `requiresApproval` and friends are not
  /// something the shell can paper over.
  final String detail;
}

/// Hands the bridge to the widget tree so the preferences dialog can read the
/// login item's real state without a second channel.
class MenuBarScope extends InheritedWidget {
  const MenuBarScope({required this.bridge, required super.child, super.key});

  final MenuBarBridge bridge;

  static MenuBarBridge? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<MenuBarScope>()?.bridge;

  @override
  bool updateShouldNotify(MenuBarScope oldWidget) => oldWidget.bridge != bridge;
}
