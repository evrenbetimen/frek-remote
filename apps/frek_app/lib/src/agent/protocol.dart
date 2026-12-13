/// Typed view of the agent's stdio IPC protocol.
///
/// The Rust side (`crates/core_engine/src/ipc.rs`) documents the wire shape;
/// this file is the shell's half of it. Events are parsed leniently: an unknown
/// event type or field is never fatal, because the shell has to survive an
/// agent that is newer than it is.
library;

enum SessionRole { host, viewer }

enum SessionState { connecting, connected, reconnecting, ended }

enum LinkKind { quic, relay }

SessionRole? sessionRoleFrom(String? raw) => switch (raw) {
  'host' => SessionRole.host,
  'viewer' => SessionRole.viewer,
  _ => null,
};

SessionState? sessionStateFrom(String? raw) => switch (raw) {
  'connecting' => SessionState.connecting,
  'connected' => SessionState.connected,
  'reconnecting' => SessionState.reconnecting,
  'ended' => SessionState.ended,
  _ => null,
};

LinkKind? linkKindFrom(String? raw) => switch (raw) {
  'quic' => LinkKind.quic,
  'relay' => LinkKind.relay,
  _ => null,
};

/// Which way a clipboard value travelled, from the reporting machine's side.
enum ClipboardDirection { sent, received }

ClipboardDirection? clipboardDirectionFrom(String? raw) => switch (raw) {
  'sent' => ClipboardDirection.sent,
  'received' => ClipboardDirection.received,
  _ => null,
};

String linkKindLabel(LinkKind? kind) => switch (kind) {
  LinkKind.quic => 'Direct QUIC (P2P)',
  LinkKind.relay => 'Relayed (WebSocket)',
  null => 'Unknown transport',
};

/// Which way a file is moving, from the reporting machine's side.
enum FileDirection { send, receive }

FileDirection? fileDirectionFrom(String? raw) => switch (raw) {
  'send' => FileDirection.send,
  'receive' => FileDirection.receive,
  _ => null,
};

/// Where a transfer stands, as the core reports it. `rejected` is a decision
/// (too big, no space, wrong transport) and `cancelled` is an end that someone
/// asked for; neither is a failure to retry blindly.
enum FileState { transferring, done, cancelled, rejected, failed }

FileState? fileStateFrom(String? raw) => switch (raw) {
  'transferring' => FileState.transferring,
  'done' => FileState.done,
  'cancelled' => FileState.cancelled,
  'rejected' => FileState.rejected,
  'failed' => FileState.failed,
  _ => null,
};

/// Agent → shell events.
sealed class UiEvent {
  const UiEvent();

  /// Parses one JSON event frame. Returns `null` for event types this shell
  /// does not know yet.
  static UiEvent? parse(Map<String, Object?> json) {
    final type = json['type'];
    if (type is! String) return null;
    switch (type) {
      case 'ready':
        return ReadyEvent(
          version: _string(json['version']) ?? 'unknown',
          platform: _string(json['platform']) ?? 'unknown',
        );
      case 'signaling':
        return SignalingEvent(
          connected: json['connected'] == true,
          deviceId: _string(json['deviceId']),
          reason: _string(json['reason']),
        );
      case 'host.ready':
        return HostReadyEvent(
          deviceId: _string(json['deviceId']) ?? '',
          password: _string(json['password']) ?? '',
        );
      case 'host.stopped':
        return const HostStoppedEvent();
      case 'session':
        final role = sessionRoleFrom(_string(json['role']));
        final state = sessionStateFrom(_string(json['state']));
        if (role == null || state == null) return null;
        return SessionEvent(
          role: role,
          state: state,
          peer: _string(json['peer']),
          transport: linkKindFrom(_string(json['transport'])),
          reason: _string(json['reason']),
        );
      case 'video.config':
        return VideoConfigEvent(
          codec: _string(json['codec']) ?? '',
          width: _int(json['width']) ?? 0,
          height: _int(json['height']) ?? 0,
          fps: _int(json['fps']) ?? 0,
        );
      case 'control':
        return ControlEvent(allowed: json['allowed'] == true);
      case 'displays':
        return DisplaysEvent(
          displays: RemoteDisplay.list(json['displays']),
          selected: _int(json['selected']),
        );
      case 'clipboard':
        final role = sessionRoleFrom(_string(json['role']));
        final direction = clipboardDirectionFrom(_string(json['direction']));
        if (role == null || direction == null) return null;
        return ClipboardEvent(role: role, direction: direction, bytes: _int(json['bytes']) ?? 0);
      case 'stats':
        return StatsEvent(
          role: sessionRoleFrom(_string(json['role'])),
          bitrateBps: _int(json['bitrateBps']) ?? 0,
          fps: _int(json['fps']) ?? 0,
          rttMs: _int(json['rttMs']) ?? 0,
          loss: _double(json['loss']) ?? 0,
          transport: linkKindFrom(_string(json['transport'])),
          scalePercent: _int(json['scalePercent']),
        );
      case 'file':
        final role = sessionRoleFrom(_string(json['role']));
        final direction = fileDirectionFrom(_string(json['direction']));
        final state = fileStateFrom(_string(json['state']));
        final id = _int(json['id']);
        if (role == null || direction == null || state == null || id == null) return null;
        return FileEvent(
          role: role,
          id: id,
          direction: direction,
          name: _string(json['name']) ?? '',
          bytes: _int(json['bytes']) ?? 0,
          total: _int(json['total']) ?? 0,
          state: state,
          path: _string(json['path']),
          reason: _string(json['reason']),
        );
      case 'audio':
        return AudioEvent(
          role: sessionRoleFrom(_string(json['role'])) ?? SessionRole.viewer,
          enabled: json['enabled'] == true,
          capturing: json['capturing'] == true,
          reason: _string(json['reason']),
        );
      case 'input.available':
        return InputAvailableEvent(
          available: json['available'] == true,
          reason: _string(json['reason']),
        );
      case 'capture.probe':
        return CaptureProbeEvent(
          ok: json['ok'] == true,
          reason: _string(json['reason']),
          width: _int(json['width']) ?? 0,
          height: _int(json['height']) ?? 0,
        );
      case 'permissions':
        return PermissionsEvent(
          screen: json['screen'] == true,
          input: json['input'] == true,
        );
      case 'error':
        return ErrorEvent(
          code: _string(json['code']) ?? 'unknown',
          message: _string(json['message']) ?? '',
        );
    }
    return null;
  }
}

class ReadyEvent extends UiEvent {
  const ReadyEvent({required this.version, required this.platform});

  final String version;
  final String platform;
}

class SignalingEvent extends UiEvent {
  const SignalingEvent({required this.connected, this.deviceId, this.reason});

  final bool connected;
  final String? deviceId;
  final String? reason;
}

class HostReadyEvent extends UiEvent {
  const HostReadyEvent({required this.deviceId, required this.password});

  final String deviceId;
  final String password;
}

class HostStoppedEvent extends UiEvent {
  const HostStoppedEvent();
}

class SessionEvent extends UiEvent {
  const SessionEvent({
    required this.role,
    required this.state,
    this.peer,
    this.transport,
    this.reason,
  });

  final SessionRole role;
  final SessionState state;
  final String? peer;
  final LinkKind? transport;
  final String? reason;
}

class VideoConfigEvent extends UiEvent {
  const VideoConfigEvent({
    required this.codec,
    required this.width,
    required this.height,
    required this.fps,
  });

  final String codec;
  final int width;
  final int height;
  final int fps;
}

class ControlEvent extends UiEvent {
  const ControlEvent({required this.allowed});

  final bool allowed;
}

/// One clipboard value that crossed the link. Only the agent emits this, and
/// only after the value really moved: the shell renders it as-is and never
/// raises the indicator on its own.
class ClipboardEvent extends UiEvent {
  const ClipboardEvent({required this.role, required this.direction, required this.bytes});

  /// Which side of the session moved it.
  final SessionRole role;
  final ClipboardDirection direction;

  /// UTF-8 length of the text, capped at 32 KiB in the core.
  final int bytes;
}

/// A display the host can capture, as the agent enumerated it. Ids are the
/// agent's; the shell only echoes them back in `host.selectDisplay`.
class RemoteDisplay {
  const RemoteDisplay({
    required this.id,
    required this.name,
    required this.width,
    required this.height,
    required this.primary,
  });

  final int id;
  final String name;
  final int width;
  final int height;
  final bool primary;

  /// Parses the event's array, dropping entries that are not shaped like a
  /// display rather than failing the whole event.
  static List<RemoteDisplay> list(Object? raw) {
    if (raw is! List) return const <RemoteDisplay>[];
    final out = <RemoteDisplay>[];
    for (final item in raw) {
      if (item is! Map) continue;
      final id = _int(item['id']);
      if (id == null) continue;
      out.add(
        RemoteDisplay(
          id: id,
          name: _string(item['name']) ?? 'Ekran $id',
          width: _int(item['width']) ?? 0,
          height: _int(item['height']) ?? 0,
          primary: item['primary'] == true,
        ),
      );
    }
    return out;
  }
}

/// The host's display list and its current selection. Sent when hosting starts
/// and again after every selection change, so the shell follows the agent's
/// answer instead of tracking its own.
class DisplaysEvent extends UiEvent {
  const DisplaysEvent({required this.displays, required this.selected});

  final List<RemoteDisplay> displays;

  /// Id of the display being captured now. The agent resolves a request that
  /// no longer exists back to its primary, so this is the answer, not the
  /// request.
  final int? selected;
}

class StatsEvent extends UiEvent {
  const StatsEvent({
    required this.bitrateBps,
    required this.fps,
    required this.rttMs,
    required this.loss,
    this.role,
    this.transport,
    this.scalePercent,
  });

  final SessionRole? role;
  final int bitrateBps;
  final int fps;
  final int rttMs;
  final double loss;
  final LinkKind? transport;

  /// Adaptive-resolution scale on the host side; `null` when the agent does not
  /// report one, and 100 when the capture is sent at its native size.
  final int? scalePercent;
}

/// One file transfer, from the first byte to its verdict. Progress events carry
/// `bytes`; a terminal event carries `path` for a stored file and `reason` for
/// everything else. The shell renders these fields and computes nothing it
/// cannot see here.
class FileEvent extends UiEvent {
  const FileEvent({
    required this.role,
    required this.id,
    required this.direction,
    required this.name,
    required this.bytes,
    required this.total,
    required this.state,
    this.path,
    this.reason,
  });

  final SessionRole role;

  /// Per session and per role; the cancel command echoes it back with [role].
  final int id;
  final FileDirection direction;
  final String name;
  final int bytes;
  final int total;
  final FileState state;

  /// Where the file landed (receiver) or where it was read (sender).
  final String? path;

  /// The receiver's reason on rejection and failure; the core's own words.
  final String? reason;
}

/// The answer to [`UiCommand.captureProbe`]: the agent opened the capture
/// backend and grabbed one frame. This is the only way to tell a stale TCC flag
/// from a working pipeline — a granted permission can still fail to capture.
class CaptureProbeEvent extends UiEvent {
  const CaptureProbeEvent({
    required this.ok,
    this.reason,
    this.width = 0,
    this.height = 0,
  });

  final bool ok;

  /// The capture layer's own words when the probe failed.
  final String? reason;
  final int width;
  final int height;
}

class PermissionsEvent extends UiEvent {
  const PermissionsEvent({required this.screen, required this.input});

  final bool screen;

  /// Input injection (Accessibility) permission.
  final bool input;
}

/// Whether audio is really flowing. Only the agent can say: [enabled] is its own
/// switch, [capturing] is measured from the packets or chunks it is moving.
class AudioEvent extends UiEvent {
  const AudioEvent({
    required this.role,
    required this.enabled,
    required this.capturing,
    this.reason,
  });

  /// A machine can host and view at once, so each side reports separately and
  /// never overwrites the other's control.
  final SessionRole role;
  final bool enabled;
  final bool capturing;
  final String? reason;
}

/// Whether this machine's host can inject remote input at all (macOS
/// Accessibility). Separate from the viewer's control grant.
class InputAvailableEvent extends UiEvent {
  const InputAvailableEvent({required this.available, this.reason});

  final bool available;
  final String? reason;
}

class ErrorEvent extends UiEvent {
  const ErrorEvent({required this.code, required this.message});

  final String code;
  final String message;
}

/// Shell → agent commands. Each factory returns the exact JSON the agent parses.
abstract final class UiCommand {
  static Map<String, Object?> hostStart({bool allowControl = true}) => {
    'type': 'host.start',
    'allowControl': allowControl,
  };

  static Map<String, Object?> hostStop() => {'type': 'host.stop'};

  static Map<String, Object?> hostRotatePassword() => {'type': 'host.rotatePassword'};

  static Map<String, Object?> hostSetControl({required bool allowed}) => {
    'type': 'host.setControl',
    'allowed': allowed,
  };

  /// Turns system-audio sending on or off for the live host session.
  static Map<String, Object?> hostSetAudio({required bool enabled}) => {
    'type': 'host.setAudio',
    'enabled': enabled,
  };

  /// Captures a different display. [id] comes straight from the `displays`
  /// event; the agent re-announces the list with the display it ended up on.
  static Map<String, Object?> hostSelectDisplay({required int id}) => {
    'type': 'host.selectDisplay',
    'id': id,
  };

  /// [codecs] are the wire names the shell can decode today: `h264`, `h265`,
  /// `av1`. The agent picks the first one the host also supports.
  static Map<String, Object?> viewerConnect({
    required String deviceId,
    required String password,
    List<String> codecs = const ['h264'],
  }) => {'type': 'viewer.connect', 'deviceId': deviceId, 'password': password, 'codecs': codecs};

  static Map<String, Object?> viewerDisconnect() => {'type': 'viewer.disconnect'};

  /// Mutes or unmutes this viewer's audio playback.
  static Map<String, Object?> viewerSetAudio({required bool enabled}) => {
    'type': 'viewer.setAudio',
    'enabled': enabled,
  };

  static Map<String, Object?> viewerRequestKeyframe() => {'type': 'viewer.requestKeyframe'};

  /// [event] is one of the envelopes from `input.dart` (`mouseMove`,
  /// `mouseButton`, `wheel`, `key`) or the bare `'releaseAll'` string.
  static Map<String, Object?> viewerInput(Object event) => {
    'type': 'viewer.input',
    'event': event,
  };

  static Map<String, Object?> viewerReport({required int framesDropped, required int decodeQueue}) => {
    'type': 'viewer.report',
    'framesDropped': framesDropped,
    'decodeQueue': decodeQueue,
  };

  static Map<String, Object?> permissionsCheck() => {'type': 'permissions.check'};

  /// Offers a local file from this machine's host side. Only meaningful while a
  /// viewer is connected; the core answers with `file` events.
  static Map<String, Object?> hostSendFile(String path) => {
    'type': 'host.sendFile',
    'path': path,
  };

  /// Offers a local file from this machine's viewer side.
  static Map<String, Object?> viewerSendFile(String path) => {
    'type': 'viewer.sendFile',
    'path': path,
  };

  /// Abandons transfer [id] on [role]'s side of the session. Ids are per role,
  /// so the role goes with the id; the transfer only shows as cancelled when
  /// the core reports it.
  static Map<String, Object?> fileCancel({required SessionRole role, required int id}) => {
    'type': 'file.cancel',
    'id': id,
    'role': role.name,
  };

  static Map<String, Object?> permissionsRequest() => {'type': 'permissions.request'};

  /// Asks the agent to prove screen capture works right now by opening the
  /// backend and grabbing one frame. An agent that does not know this command
  /// stays silent, which the shell reports as "cannot prove it here".
  static Map<String, Object?> captureProbe() => {'type': 'capture.probe'};

  static Map<String, Object?> shutdown() => {'type': 'shutdown'};
}

String? _string(Object? value) => value is String ? value : null;

int? _int(Object? value) => switch (value) {
  int v => v,
  double v when v == v.roundToDouble() => v.round(),
  _ => null,
};

double? _double(Object? value) => switch (value) {
  double v => v,
  int v => v.toDouble(),
  _ => null,
};
