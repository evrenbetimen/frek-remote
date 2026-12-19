/// The shell's single source of truth.
///
/// Every field below is set from real `remoti-agent` events (or from a user
/// action that sends a real command); nothing is simulated. The model is
/// framework-free so the same code can be driven headlessly in a test or a CLI
/// session prover.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../agent/frame_trace.dart';
import '../agent/frames.dart';
import '../agent/input.dart';
import '../agent/protocol.dart';
import '../agent/transport.dart';
import '../agent/video_decoder.dart';
import 'settings.dart';

enum HostPhase { off, opening, live }

/// Why an `Erişime aç` that never reached live gave up. `agentRestarted` and
/// `agentError` mean the request went to a process that was not there to take
/// it; `noAnswer` means the agent took it and never said anything back.
enum HostOpeningFailure { none, noAnswer, agentRestarted, agentError }

/// What the last "can this machine really capture?" check found. `unsupported`
/// is the honest answer for an agent that does not answer the probe: the shell
/// then says capture can only be proven by a real viewer.
enum CaptureProbe { idle, running, ok, captureBlocked, inputBlocked, unsupported }

/// Which signal said the capture permission was lost. The structured
/// `error{code:"capture_permission"}` event is the core's own word and wins over
/// the session-end reason string, which is all an older core sends.
enum CaptureLossSource { event, reason }

enum ActivityKind { info, good, warn, error }

class HostInfo {
  HostInfo({required this.deviceId, required this.password, required this.allowControl});

  String deviceId;
  String password;
  bool allowControl;
}

class SessionInfo {
  const SessionInfo({
    required this.role,
    required this.state,
    this.peer,
    this.transport,
    this.reason,
    this.since,
  });

  final SessionRole role;
  final SessionState state;
  final String? peer;
  final LinkKind? transport;
  final String? reason;
  final DateTime? since;

  bool get isActive => state == SessionState.connecting || state == SessionState.connected;

  SessionInfo copyWith({
    SessionState? state,
    LinkKind? transport,
    String? reason,
    DateTime? since,
    String? peer,
  }) => SessionInfo(
    role: role,
    state: state ?? this.state,
    peer: peer ?? this.peer,
    transport: transport ?? this.transport,
    reason: reason ?? this.reason,
    since: since ?? this.since,
  );
}

class StreamStats {
  const StreamStats({
    required this.codec,
    required this.width,
    required this.height,
    required this.fps,
    required this.frames,
    required this.bytes,
    this.firstFrameAt,
    this.lastKeyframeAt,
  });

  final String codec;
  final int width;
  final int height;
  final int fps;
  final int frames;
  final int bytes;
  final DateTime? firstFrameAt;
  final DateTime? lastKeyframeAt;

  double get megaBytes => bytes / (1024 * 1024);

  StreamStats copyWith({
    String? codec,
    int? width,
    int? height,
    int? fps,
    int? frames,
    int? bytes,
    DateTime? firstFrameAt,
    DateTime? lastKeyframeAt,
  }) => StreamStats(
    codec: codec ?? this.codec,
    width: width ?? this.width,
    height: height ?? this.height,
    fps: fps ?? this.fps,
    frames: frames ?? this.frames,
    bytes: bytes ?? this.bytes,
    firstFrameAt: firstFrameAt ?? this.firstFrameAt,
    lastKeyframeAt: lastKeyframeAt ?? this.lastKeyframeAt,
  );

  static const StreamStats empty = StreamStats(
    codec: '',
    width: 0,
    height: 0,
    fps: 0,
    frames: 0,
    bytes: 0,
  );
}

class LinkStats {
  const LinkStats({
    this.bitrateBps = 0,
    this.fps = 0,
    this.rttMs = 0,
    this.loss = 0,
    this.transport,
    this.scalePercent,
  });

  final int bitrateBps;
  final int fps;
  final int rttMs;
  final double loss;
  final LinkKind? transport;

  /// Adaptive-resolution scale the host reports, or null when it says nothing.
  final int? scalePercent;

  static const LinkStats empty = LinkStats();
}

class ActivityEntry {
  const ActivityEntry(this.at, this.text, this.kind);

  final DateTime at;
  final String text;
  final ActivityKind kind;
}

class AppError {
  const AppError(this.at, this.code, this.message);

  final DateTime at;
  final String code;
  final String message;
}

/// The last clipboard value that really crossed the link, as the agent reported
/// it. The shell never raises this on its own: no event, no indicator.
class ClipboardTransfer {
  const ClipboardTransfer({
    required this.role,
    required this.direction,
    required this.bytes,
    required this.at,
  });

  final SessionRole role;
  final ClipboardDirection direction;
  final int bytes;
  final DateTime at;
}

/// A display the host was asked to switch to and has not answered yet.
class DisplaySwitch {
  const DisplaySwitch({required this.targetId, required this.at});

  final int targetId;
  final DateTime at;
}

/// One file transfer, as the core reported it. Every number here came from a
/// `file` event: [bytes] only moves on the core's own counts, and [fraction] is
/// null (an indeterminate bar) when the core never reported a total.
class FileTransfer {
  FileTransfer({
    required this.role,
    required this.id,
    required this.direction,
    required this.name,
    required this.total,
  });

  final SessionRole role;

  /// Per session and per role; reused when cancelling.
  final int id;
  final FileDirection direction;
  final String name;

  int bytes = 0;
  int total;
  FileState state = FileState.transferring;

  /// Where the file landed (receive) or was read (send), once the core says.
  String? path;

  /// The core's own words on a refusal or failure.
  String? reason;

  /// Bytes per second between two of the core's progress events. Zero when
  /// nothing has moved recently, because a stale rate is a claim nobody made.
  double speedBps = 0;

  /// The anchor the speed is measured from: bytes seen at [sampleAt]. Progress
  /// events arrive in bursts, so the rate is taken over at least
  /// [_speedWindow] instead of between two adjacent events.
  DateTime? sampleAt;
  int sampleBytes = 0;

  /// The cancel button was pressed and the core has not answered yet.
  bool cancelRequested = false;

  bool get finished => state != FileState.transferring;

  double? get fraction => total > 0 ? (bytes / total).clamp(0.0, 1.0) : null;
}

class AppModel extends ChangeNotifier {
  /// How many past transfers the panel keeps; older rows fall off the top.
  static const int _maxTransfers = 12;

  AppModel({
    required AgentTransportFactory transportFactory,
    required SignalingSettings settings,
    required PeerHistory peers,
    String? signalingUrlOverride,
    List<String> extraAgentArgs = const <String>[],
    VideoDecoderFactory? decoderFactory,
    DateTime Function()? clock,
    FramePathTrace? frameTrace,
  }) : _transportFactory = transportFactory,
       _signalingUrlOverride = signalingUrlOverride,
       _extraAgentArgs = extraAgentArgs,
       _decoderFactory = decoderFactory,
       _settings = settings,
       _peers = peers,
       _clock = clock ?? DateTime.now,
       _frameTrace = frameTrace {
    _frameTrace?.watchDepth(() => (inFlight: _inFlight, pending: _pendingFrames.length));
  }

  final AgentTransportFactory _transportFactory;
  final SignalingSettings _settings;
  final PeerHistory _peers;
  final DateTime Function() _clock;
  final String? _signalingUrlOverride;
  final List<String> _extraAgentArgs;
  final VideoDecoderFactory? _decoderFactory;

  /// Opt-in, null unless the shell was started with `--frame-trace`; only
  /// reads the frame path.
  final FramePathTrace? _frameTrace;

  AgentTransport? _transport;
  final List<StreamSubscription<Object?>> _subscriptions = <StreamSubscription<Object?>>[];

  AgentTransportState _agentState = AgentTransportState.stopped;
  String _agentVersion = '';
  String _agentPlatform = '';
  String _signalingUrl = defaultSignalingUrl;
  bool _signalingConnected = false;
  String? _signalingDeviceId;
  String? _signalingProblem;
  bool _screenPermission = false;
  bool _inputPermission = false;
  bool _permissionsKnown = false;
  final Map<SessionRole, bool> _audioEnabled = <SessionRole, bool>{};
  final Map<SessionRole, bool> _audioCapturing = <SessionRole, bool>{};
  final Map<SessionRole, String?> _audioReason = <SessionRole, String?>{};
  HostPhase _hostPhase = HostPhase.off;
  /// An agent that dies or restarts while `host.start` is in flight never sees
  /// the command, and nothing used to say so: the panel sat on `Erişim
  /// açılıyor…` forever.
  static const Duration hostOpeningBudget = Duration(seconds: 8);
  HostOpeningFailure _hostOpeningFailure = HostOpeningFailure.none;
  String? _hostOpeningError;
  Timer? _hostOpeningTimer;
  bool _agentRestartedWhileOpening = false;
  StreamPreferences _streamPreferences = const StreamPreferences();
  HostInfo? _host;
  SessionInfo? _viewerSession;
  SessionInfo? _hostSession;
  bool? _remoteControlAllowed;
  LinkStats _linkStats = LinkStats.empty;
  StreamStats _stream = StreamStats.empty;
  List<RecentPeer> _recentPeers = const <RecentPeer>[];
  final List<ActivityEntry> _activity = <ActivityEntry>[];
  final List<AppError> _errors = <AppError>[];
  bool _allowControl = true;
  String? _serverError;
  Timer? _reportTimer;
  int _framesDropped = 0;
  int _unreportedDrops = 0;
  VideoDecoder? _decoder;
  VideoDecoder? _retiredDecoder;
  int? _incomingTextureId;
  int? _videoTextureId;
  int _decodedFrames = 0;
  int _decoderWidth = 0;
  int _decoderHeight = 0;
  int _inFlight = 0;
  int _inputForwarded = 0;
  DateTime? _lastInputAt;
  bool _hostInputUnavailable = false;
  final List<VideoFrame> _pendingFrames = <VideoFrame>[];
  int _decoderGeneration = 0;
  DateTime? _lastKeyframeRequest;
  int _keyframeRequests = 0;
  bool _sawKeyframe = false;
  bool _disposed = false;
  bool _keyboardOnStage = true;
  List<RemoteDisplay> _displays = const <RemoteDisplay>[];
  int? _selectedDisplay;
  DisplaySwitch? _displaySwitch;
  Timer? _displaySwitchTimer;
  String? _displaySwitchNote;
  bool _displaySwitchFailed = false;
  ClipboardTransfer? _lastClipboard;
  int _clipboardTransfers = 0;
  DateTime? _streamSwitchAt;
  final List<FileTransfer> _transfers = <FileTransfer>[];
  CaptureProbe _captureProbe = CaptureProbe.idle;
  String? _captureProbeReason;
  int _captureProbeWidth = 0;
  int _captureProbeHeight = 0;
  Timer? _captureProbeTimer;
  bool _capturePermissionLost = false;
  CaptureLossSource? _captureLossSource;

  AgentTransportState get agentState => _agentState;
  bool get agentReady => _agentState == AgentTransportState.running;
  String get agentVersion => _agentVersion;
  String get agentPlatform => _agentPlatform;
  String get signalingUrl => _signalingUrl;
  bool get signalingConnected => _signalingConnected;
  String? get signalingDeviceId => _signalingDeviceId;
  String? get signalingProblem => _signalingProblem;
  bool get screenPermission => _screenPermission;
  bool get inputPermission => _inputPermission;
  bool get permissionsKnown => _permissionsKnown;

  /// What the agent last said about one side's audio; null means it has not
  /// spoken yet, so the UI shows unknown instead of guessing.
  bool? audioEnabledFor(SessionRole role) => _audioEnabled[role];

  bool audioCapturingFor(SessionRole role) => _audioCapturing[role] ?? false;

  String? audioReasonFor(SessionRole role) => _audioReason[role];

  HostPhase get hostPhase => _hostPhase;

  HostOpeningFailure get hostOpeningFailure => _hostOpeningFailure;

  /// What the next agent process will be told about codec and rate.
  StreamPreferences get streamPreferences => _streamPreferences;

  /// The newest activity line, flat enough for the menu bar.
  String get lastActivityText {
    final entry = _activity.isEmpty ? null : _activity.last;
    if (entry == null) return '';
    return entry.text.replaceAll('\n', ' · ');
  }

  /// True while this machine hosts a live session (a viewer is connected).
  bool get hostSessionLive =>
      _hostSession?.state == SessionState.connected || _hostSession?.state == SessionState.reconnecting;

  String? get hostSessionPeer => _hostSession?.peer;

  /// The agent's own words when it answered `host.start` with an error.
  String? get hostOpeningError => _hostOpeningError;
  HostInfo? get host => _host;
  bool get allowControl => _allowControl;
  /// The session the stage should narrate: an active viewer session wins
  /// because that is the one carrying video, but an ended one must not hide an
  /// active sharing session.
  SessionInfo? get session {
    final viewer = _viewerSession;
    final host = _hostSession;
    if (viewer != null && viewer.state != SessionState.ended) return viewer;
    if (host != null && host.state != SessionState.ended) return host;
    return viewer ?? host;
  }
  SessionInfo? get hostSession => _hostSession;
  SessionInfo? get viewerSession => _viewerSession;

  /// Whether the *remote* host lets this machine control it. This is separate
  /// from [allowControl], which is the policy for this machine's own host.
  bool? get remoteControlAllowed => _remoteControlAllowed;

  /// The single gate for input forwarding: the UI and the sender read this so
  /// the indicator can never disagree with what is actually sent.
  bool get canForwardInput =>
      !_disposed &&
      _viewerSession?.state == SessionState.connected &&
      _remoteControlAllowed == true;

  /// Why input is not being forwarded, or null when it is.
  String? get inputBlockedReason {
    if (_disposed) return 'Uygulama kapandı';
    final session = _viewerSession;
    if (session == null || session.state != SessionState.connected) {
      return 'Bağlantı yok';
    }
    return switch (_remoteControlAllowed) {
      true => null,
      false => 'Uzak bilgisayar kontrolü kapatmış',
      null => 'Uzak bilgisayarın kontrol izni bekleniyor',
    };
  }

  /// Whether the shell's keyboard belongs to the stage (and therefore to the
  /// remote) or to the panel chrome. Key and text events are only forwarded in
  /// the first case, so what the stage claims and what is sent cannot disagree.
  bool get keyboardOnStage => _keyboardOnStage;

  void setKeyboardOnStage(bool onStage) {
    if (_keyboardOnStage == onStage) return;
    _keyboardOnStage = onStage;
    notifyListeners();
  }

  int get inputForwarded => _inputForwarded;
  DateTime? get lastInputAt => _lastInputAt;

  /// True when this machine's own host cannot inject input (missing
  /// Accessibility), which is a property of the *host* side of a session.
  bool get hostInputUnavailable => _hostInputUnavailable;

  CaptureProbe get captureProbe => _captureProbe;

  /// The capture layer's own words when the probe failed.
  String? get captureProbeReason => _captureProbeReason;

  int get captureProbeWidth => _captureProbeWidth;

  int get captureProbeHeight => _captureProbeHeight;

  /// True when a host session ended because screen capture stopped working —
  /// the usual cause is a permission that was taken back after it was granted.
  bool get capturePermissionLost => _capturePermissionLost;

  /// Where [capturePermissionLost]'s reason came from; the activity log names it
  /// so a later debugger knows whether the event or the string produced it.
  CaptureLossSource? get captureLossSource => _captureLossSource;

  LinkStats get linkStats => _linkStats;
  StreamStats get stream => _stream;
  List<RecentPeer> get recentPeers => _recentPeers;
  List<ActivityEntry> get activity => List<ActivityEntry>.unmodifiable(_activity);
  List<AppError> get errors => List<AppError>.unmodifiable(_errors);
  String? get serverError => _serverError;
  bool get hosting => _hostPhase == HostPhase.live;
  int get framesDropped => _framesDropped;

  /// Keyframes this shell has asked the agent for (decode errors and the button).
  int get keyframeRequests => _keyframeRequests;

  /// Texture id of the painted remote image, or `null` while no decoder is up.
  int? get videoTextureId => _videoTextureId;

  /// Frames the platform decoder actually produced.
  int get decodedFrames => _decodedFrames;

  /// Displays the agent said it can capture, and the one it is capturing now.
  /// Both come straight from the `displays` event; nothing here is invented.
  List<RemoteDisplay> get displays => _displays;

  int? get selectedDisplayId => _selectedDisplay;

  RemoteDisplay? get selectedDisplay {
    for (final display in _displays) {
      if (display.id == _selectedDisplay) return display;
    }
    return null;
  }

  /// The switch this machine asked for and the agent has not answered, or
  /// `null` when the shell is not waiting on one.
  DisplaySwitch? get displaySwitch => _displaySwitch;

  /// What the last switch resolved to, in words the panel can show.
  String? get displaySwitchNote => _displaySwitchNote;

  /// True when the agent's answer was a different display than the one asked
  /// for: the selection did not move.
  bool get displaySwitchFailed => _displaySwitchFailed;

  /// The last clipboard transfer the agent reported, or `null` when none has
  /// happened in this session.
  ClipboardTransfer? get lastClipboard => _lastClipboard;

  int get clipboardTransfers => _clipboardTransfers;

  /// Adaptive-resolution scale the host reports for what it is sending, or
  /// null when the agent has not said. Only shown when it is not 100.
  int? get scalePercent => _linkStats.scalePercent;

  /// Transfers this session, oldest first. Terminal rows stay so a refusal is
  /// still readable after it happened.
  List<FileTransfer> get transfers => List<FileTransfer>.unmodifiable(_transfers);

  /// The transfer that moved last, for the one-line readouts.
  FileTransfer? get lastTransfer => _transfers.isEmpty ? null : _transfers.last;

  int get activeTransfers => _transfers.where((t) => !t.finished).length;

  /// Default destination the core writes received files to (`--recv-dir`
  /// overrides it; the shell never passes one).
  static const String receiveDirLabel = '~/Downloads/Frek Remote';

  /// The session a file would move over: the viewer session when it is up,
  /// otherwise this machine's own host session. Null when there is none.
  SessionInfo? get fileSession {
    final viewer = _viewerSession;
    if (viewer != null && viewer.state == SessionState.connected) return viewer;
    final host = _hostSession;
    if (host != null && host.state == SessionState.connected) return host;
    return null;
  }

  LinkKind? get fileTransport => _linkStats.transport ?? fileSession?.transport;

  /// Why a file cannot be offered right now, or null when it can. The relay
  /// case is named up front: a transfer offered over it is refused, and the
  /// user should not have to learn that from a failed row.
  String? get fileBlockedReason {
    if (_disposed) return 'Uygulama kapandı';
    if (fileSession == null) return 'Dosya göndermek için bağlı bir oturum gerekiyor.';
    if (fileTransport == LinkKind.relay) {
      return 'Dosya aktarımı doğrudan bağlantı gerektirir; bu oturum aktarma sunucusundan geçiyor.';
    }
    return null;
  }

  bool get canSendFile => fileBlockedReason == null;

  /// True between a mid-session stream reconfiguration (a display switch on the
  /// host side) and the first frame of the new stream. The stage keeps painting
  /// the last frame meanwhile instead of going blank.
  bool get switchingStream => _streamSwitchAt != null;

  DateTime? get streamSwitchAt => _streamSwitchAt;

  /// Decoded dimensions (fall back to the negotiated ones while waiting).
  int get decodedWidth => _decoderWidth == 0 ? _stream.width : _decoderWidth;

  int get decodedHeight => _decoderHeight == 0 ? _stream.height : _decoderHeight;

  Future<void> initialize() async {
    _signalingUrl = _signalingUrlOverride ?? await _settings.loadSignalingUrl();
    if (_settings case final StreamPreferenceSettings settings) {
      _streamPreferences = await settings.loadStreamPreferences();
    }
    _recentPeers = await _peers.load();
    _note('Yerel geçmiş yüklendi (${_recentPeers.length} cihaz)', ActivityKind.info);
    notifyListeners();
    await _boot();
  }

  Future<void> _boot() async {
    await _teardownTransport();
    final transport = _transportFactory([
      '--signaling',
      _signalingUrl,
      ..._streamPreferences.agentArgs,
      ..._extraAgentArgs,
      '--log-format',
      'text',
    ]);
    _transport = transport;
    _subscriptions.add(transport.events.listen(_onEvent));
    _subscriptions.add(transport.video.listen(_onVideo));
    _subscriptions.add(transport.logs.listen((line) => _note(line, ActivityKind.info, quiet: true)));
    _subscriptions.add(transport.states.listen(_onTransportState));
    await transport.start();
    if (transport.currentState == AgentTransportState.running) {
      _agentState = AgentTransportState.running;
      _send(UiCommand.permissionsCheck());
    }
    notifyListeners();
  }

  Future<void> _teardownTransport() async {
    for (final sub in _subscriptions) {
      await sub.cancel();
    }
    _subscriptions.clear();
    final transport = _transport;
    _transport = null;
    if (transport != null) await transport.close();
    _agentState = AgentTransportState.stopped;
  }

  void _send(Map<String, Object?> command) => _transport?.send(command);

  // ---------------------------------------------------------------- actions

  Future<void> startHosting() async {
    if (!agentReady) return;
    _capturePermissionLost = false;
    _captureLossSource = null;
    _hostOpeningFailure = HostOpeningFailure.none;
    _hostOpeningError = null;
    _agentRestartedWhileOpening = false;
    _hostPhase = HostPhase.opening;
    _note('Erişim açılıyor…', ActivityKind.info);
    _send(UiCommand.hostStart(allowControl: _allowControl));
    _hostOpeningTimer?.cancel();
    _hostOpeningTimer = Timer(hostOpeningBudget, _onHostOpeningExpired);
    notifyListeners();
  }

  void stopHosting() {
    _closeOpening();
    _send(UiCommand.hostStop());
    _note('Erişim kapatılıyor…', ActivityKind.warn);
    notifyListeners();
  }

  void _closeOpening() {
    _hostOpeningTimer?.cancel();
    _hostOpeningTimer = null;
    _hostOpeningFailure = HostOpeningFailure.none;
    _hostOpeningError = null;
    _agentRestartedWhileOpening = false;
  }

  void _onHostOpeningExpired() {
    _hostOpeningTimer = null;
    if (_hostPhase != HostPhase.opening) return;
    _hostPhase = HostPhase.off;
    _host = null;
    final error = _hostOpeningError;
    if (_agentRestartedWhileOpening) {
      _hostOpeningFailure = HostOpeningFailure.agentRestarted;
      _note(
        'Erişim açılamadı · ajan açılırken yeniden başladı, istek kayboldu',
        ActivityKind.error,
      );
    } else if (error != null) {
      _hostOpeningFailure = HostOpeningFailure.agentError;
      _note('Erişim açılamadı · $error', ActivityKind.error);
    } else {
      _hostOpeningFailure = HostOpeningFailure.noAnswer;
      _note(
        'Erişim açılamadı · ajan ${hostOpeningBudget.inSeconds} saniye içinde yanıt vermedi',
        ActivityKind.error,
      );
    }
    notifyListeners();
  }

  void rotatePassword() {
    _send(UiCommand.hostRotatePassword());
    _note('Yeni tek kullanımlık şifre istendi', ActivityKind.info);
  }

  void setAllowControl(bool allowed) {
    _allowControl = allowed;
    final host = _host;
    if (host != null) host.allowControl = allowed;
    _send(UiCommand.hostSetControl(allowed: allowed));
    _note(allowed ? 'Uzak kontrol açık' : 'Yalnızca izleme modu', ActivityKind.info);
    notifyListeners();
  }

  /// Asks the agent to capture another display. The picker renders the agent's
  /// `displays` answer, so the selection moves only when it does — the request
  /// itself is never painted as if it had already happened.
  void selectDisplay(int id) {
    if (!hosting) return;
    if (_hostSession?.state != SessionState.connected) {
      _note('Ekran değişikliği için bağlı bir izleyici gerekiyor', ActivityKind.warn);
      notifyListeners();
      return;
    }
    if (_displaySwitch != null) return;
    if (id == _selectedDisplay) return;
    _displaySwitch = DisplaySwitch(targetId: id, at: _clock());
    _displaySwitchNote = 'Ekran değiştiriliyor…';
    _displaySwitchFailed = false;
    _send(UiCommand.hostSelectDisplay(id: id));
    _note(
      'Ekran değişikliği istendi: ${_displayName(id)} · yeni akışın anahtar karesi bekleniyor',
      ActivityKind.info,
    );
    _displaySwitchTimer?.cancel();
    // The answer is the `displays` event. This only stops a silent agent from
    // leaving the panel spinning forever, and says exactly that.
    _displaySwitchTimer = Timer(const Duration(seconds: 10), () {
      if (_displaySwitch == null) return;
      _displaySwitch = null;
      _displaySwitchFailed = true;
      _displaySwitchNote = 'Ajan ekran değişikliğini yanıtlamadı';
      _note('Ekran değişikliğine yanıt gelmedi', ActivityKind.warn);
      notifyListeners();
    });
    notifyListeners();
  }

  String _displayName(int? id) {
    if (id == null) return 'bilinmeyen ekran';
    for (final display in _displays) {
      if (display.id == id) return display.name;
    }
    return 'Ekran $id';
  }

  /// Returns `null` on success or a message describing why the input is invalid.
  String? connect({required String deviceId, required String password}) {
    final cleanId = validateDeviceId(deviceId);
    if (cleanId == null) {
      return 'Kimlik 9 haneli olmalı.';
    }
    if (normalizePassword(password).isEmpty) {
      return 'Şifre boş olamaz.';
    }
    _viewerSession = SessionInfo(
      role: SessionRole.viewer,
      state: SessionState.connecting,
      peer: cleanId,
      since: _clock(),
    );
    _stream = StreamStats.empty;
    _linkStats = LinkStats.empty;
    _sawKeyframe = false;
    _send(
      UiCommand.viewerConnect(
        deviceId: cleanId,
        password: normalizePassword(password),
        // Decoding is not implemented in this unit (see the report): ask for
        // the codecs the agent can send, in preference order.
        codecs: const ['h264', 'h265'],
      ),
    );
    _note('Bağlanılıyor: ${formatDeviceId(cleanId)}', ActivityKind.info);
    notifyListeners();
    return null;
  }

  void disconnect() {
    // Drop anything this machine is still holding on the remote before the
    // link goes away; otherwise the remote keeps a stuck modifier.
    releaseRemoteInput();
    _send(UiCommand.viewerDisconnect());
    _note('Bağlantı kesiliyor…', ActivityKind.warn);
    notifyListeners();
  }

  /// Asks the agent to start or stop sending system audio from this host. The
  /// switch renders the agent's own state, so nothing changes here until it
  /// reports back.
  void setHostAudio(bool enabled) {
    if (!hosting) return;
    _send(UiCommand.hostSetAudio(enabled: enabled));
    _note(
      enabled ? 'Ses paylaşımı istendi…' : 'Ses paylaşımı kapatılması istendi…',
      ActivityKind.info,
    );
    notifyListeners();
  }

  /// Mutes or unmutes the audio the remote host sends to this viewer.
  void setViewerAudio(bool enabled) {
    if (_viewerSession?.state != SessionState.connected) return;
    _send(UiCommand.viewerSetAudio(enabled: enabled));
    _note(enabled ? 'Uzak ses açılıyor…' : 'Uzak ses sessize alınıyor…', ActivityKind.info);
    notifyListeners();
  }

  void requestPermissions() {
    _send(UiCommand.permissionsRequest());
    _note(
      'İzin isteği gönderildi. macOS, Ekran Kaydı için kendisi sorar; Erişilebilirlik '
      'için Sistem Ayarları > Gizlilik ve Güvenlik > Erişilebilirlik bölümünü kullanın.',
      ActivityKind.warn,
    );
    notifyListeners();
  }

  void checkPermissions() {
    _send(UiCommand.permissionsCheck());
  }

  /// Asks the agent to prove capture works right now (open the backend, grab one
  /// frame). A TCC flag that reads "granted" can still fail to capture, so the
  /// probe — not the flag — is what the panel reports as a working permission.
  void probeCapture() {
    if (!agentReady || _captureProbe == CaptureProbe.running) return;
    _captureProbe = CaptureProbe.running;
    _captureProbeReason = null;
    _note('Ekran yakalama deneniyor…', ActivityKind.info);
    _send(UiCommand.permissionsCheck());
    _send(UiCommand.captureProbe());
    _captureProbeTimer?.cancel();
    // An agent from before this command stays silent; say so instead of
    // spinning or claiming a result it never gave.
    _captureProbeTimer = Timer(const Duration(seconds: 3), () {
      if (_captureProbe != CaptureProbe.running) return;
      _captureProbe = CaptureProbe.unsupported;
      _note(
        'Ajan yakalama testini yanıtlamıyor; ekran yakalama yalnızca bir izleyici bağlandığında '
        'doğrulanabilir',
        ActivityKind.warn,
      );
      notifyListeners();
    });
    notifyListeners();
  }

  void requestKeyframe() {
    _keyframeRequests++;
    _send(UiCommand.viewerRequestKeyframe());
    _note('Anahtar kare istendi', ActivityKind.info);
  }

  /// Offers [path] to the peer over the active session. Returns null when the
  /// offer was sent, or the reason it was not. The row appears when the core
  /// reports the transfer, so nothing is painted before it exists.
  String? sendFile(String path) {
    final blocked = fileBlockedReason;
    if (blocked != null) {
      _note(blocked, ActivityKind.warn);
      notifyListeners();
      return blocked;
    }
    if (path.trim().isEmpty) return 'Dosya yolu boş.';
    final role = fileSession!.role;
    _send(
      role == SessionRole.viewer
          ? UiCommand.viewerSendFile(path)
          : UiCommand.hostSendFile(path),
    );
    _note('Dosya gönderme isteği gönderildi: $path', ActivityKind.info);
    notifyListeners();
    return null;
  }

  /// Asks the core to abandon `id`. The row keeps its current progress and only
  /// says "cancelled" when the core's own event says so.
  void cancelTransfer(SessionRole role, int id) {
    for (final transfer in _transfers) {
      if (transfer.role == role && transfer.id == id) {
        if (transfer.finished || transfer.cancelRequested) return;
        transfer.cancelRequested = true;
        break;
      }
    }
    _send(UiCommand.fileCancel(role: role, id: id));
    _note('Aktarım iptali istendi · #$id', ActivityKind.warn);
    notifyListeners();
  }

  /// Validates and persists [raw]; restarting the agent is what applies it,
  /// so the caller's sessions end with the agent.
  Future<String?> setSignalingUrl(String raw) async {
    final result = normalizeSignalingUrl(raw);
    switch (result) {
      case UrlError(:final message):
        _serverError = message;
        notifyListeners();
        return message;
      case UrlOk(:final url):
        _serverError = null;
        if (url == _signalingUrl) {
          notifyListeners();
          return null;
        }
        _signalingUrl = url;
        await _settings.saveSignalingUrl(url);
        _note('Sunucu değişti: $url', ActivityKind.info);
        _resetSessionState();
        notifyListeners();
        await _boot();
        return null;
    }
  }

  /// Records a new stream preference and says plainly that the agent has to be
  /// started again for it to reach the wire: a live session keeps the codec it
  /// negotiated.
  Future<void> setStreamPreferences(StreamPreferences preferences) async {
    if (preferences == _streamPreferences) return;
    _streamPreferences = preferences;
    if (_settings case final StreamPreferenceSettings settings) {
      await settings.saveStreamPreferences(preferences);
    }
    _note(
      'Yayın tercihi kaydedildi · kodek ${preferences.codec.name}, '
      '${preferences.quality.bitrateKbps} kbit/s · sıradaki oturumda geçerli',
      ActivityKind.info,
    );
    notifyListeners();
  }

  /// Notes that the menu bar copied the one-time password. Only a copy of the
  /// password this shell is actually showing counts.
  void notePasswordCopied(String password) {
    if (!hosting || _host?.password != password) return;
    _note('Tek kullanımlık şifre panoya kopyalandı', ActivityKind.good);
    notifyListeners();
  }

  /// Replaces the agent process with a fresh one (same signaling URL).
  Future<void> restartAgent() async {
    _resetSessionState();
    _note('Ajan yeniden başlatılıyor…', ActivityKind.warn);
    notifyListeners();
    await _boot();
  }

  Future<void> shutdown() async {
    _captureProbeTimer?.cancel();
    _hostOpeningTimer?.cancel();
    _reportTimer?.cancel();
    _reportTimer = null;
    _send(UiCommand.shutdown());
    await _teardownTransport();
  }

  // ------------------------------------------------------------- event pumps

  void _onTransportState(AgentTransportState state) {
    _agentState = state;
    if (state == AgentTransportState.restarting || state == AgentTransportState.failed) {
      final wasOpening = _hostPhase == HostPhase.opening;
      // The replacement process starts with no host and no session and emits no
      // `ended` events for the old ones, so drop that state here.
      _resetSessionState();
      // A request in flight belongs to the process that just went away; waiting
      // out the budget would only make the user stare at a spinner.
      if (wasOpening) {
        _hostOpeningTimer?.cancel();
        _hostOpeningTimer = null;
        _hostOpeningFailure = HostOpeningFailure.agentRestarted;
        _hostOpeningError = null;
        _note(
          state == AgentTransportState.restarting
              ? 'Erişim açılamadı · ajan açılırken yeniden başladı, istek kayboldu'
              : 'Erişim açılamadı · ajan açılırken durdu, istek kayboldu',
          ActivityKind.error,
        );
      }
      _note(
        state == AgentTransportState.restarting
            ? 'Ajan yeniden başlatılıyor; oturumlar kapatıldı'
            : 'Ajan çalışmıyor; oturumlar kapatıldı',
        state == AgentTransportState.restarting ? ActivityKind.warn : ActivityKind.error,
      );
    }
    notifyListeners();
  }

  void _onEvent(UiEvent event) {
    switch (event) {
      case ReadyEvent(:final version, :final platform):
        _agentVersion = version;
        _agentPlatform = platform;
        _note('Ajan hazır: v$version ($platform)', ActivityKind.good);
        _send(UiCommand.permissionsCheck());
      case SignalingEvent(:final connected, :final deviceId, :final reason):
        _signalingConnected = connected;
        _signalingDeviceId = deviceId ?? (connected ? _signalingDeviceId : null);
        _signalingProblem = connected ? null : reason;
        _note(
          connected
              ? 'Signaling bağlandı${deviceId != null ? ' · kimlik $deviceId' : ''}'
              : 'Signaling bağlantısı yok${reason != null ? ' · $reason' : ''}',
          connected ? ActivityKind.good : ActivityKind.warn,
        );
      case HostReadyEvent(:final deviceId, :final password):
        _closeOpening();
        _hostPhase = HostPhase.live;
        final host = _host;
        if (host == null) {
          _host = HostInfo(deviceId: deviceId, password: password, allowControl: _allowControl);
        } else {
          host
            ..deviceId = deviceId
            ..password = password;
        }
        _note('Erişime açık · şifre $password', ActivityKind.good);
      case HostStoppedEvent():
        _closeOpening();
        _hostPhase = HostPhase.off;
        _host = null;
        _hostSession = null;
        _stream = StreamStats.empty;
        _audioEnabled.remove(SessionRole.host);
        _audioCapturing.remove(SessionRole.host);
        _audioReason.remove(SessionRole.host);
        _clearDisplays();
        _note('Erişim kapatıldı', ActivityKind.info);
      case SessionEvent(:final role, :final state, :final peer, :final transport, :final reason):
        _applySession(role: role, state: state, peer: peer, transport: transport, reason: reason);
      case VideoConfigEvent(:final codec, :final width, :final height, :final fps):
        _stream = _stream.copyWith(codec: codec, width: width, height: height, fps: fps);
        _note('Video: $codec · ${width}x$height · $fps fps', ActivityKind.info);
        _startDecoder(codec: codec, width: width, height: height);
      case ControlEvent(:final allowed):
        // The agent emits `control` for the viewer's session (the remote host's
        // grant), never for this machine's own hosting policy.
        final revoked = _remoteControlAllowed == true && !allowed;
        _remoteControlAllowed = allowed;
        if (revoked) releaseRemoteInput();
      case DisplaysEvent(:final displays, :final selected):
        final previous = _selectedDisplay;
        _displays = displays;
        _selectedDisplay = selected;
        final pending = _displaySwitch;
        if (pending != null) {
          // The agent re-announces the list after every change, so this event is
          // the answer: the selection it names is the one being captured now.
          _displaySwitchTimer?.cancel();
          _displaySwitchTimer = null;
          _displaySwitch = null;
          if (selected == pending.targetId) {
            _displaySwitchFailed = false;
            _displaySwitchNote = 'Ekran değişti: ${_displayName(selected)}';
            _note('Ekran değişti · ${_displayName(selected)}', ActivityKind.good);
          } else {
            _displaySwitchFailed = true;
            _displaySwitchNote = 'Ekran seçilemedi; ${_displayName(selected)} sürüyor';
            _note(
              'Ekran değiştirilemedi · ${_displayName(pending.targetId)} açılamadı, '
              '${_displayName(selected)} sürüyor',
              ActivityKind.warn,
            );
          }
        } else if (previous != null && previous != selected) {
          _displaySwitchNote = 'Ekran değişti: ${_displayName(selected)}';
          _note('Ekran değişti · ${_displayName(selected)}', ActivityKind.info);
        } else if (displays.length <= 1) {
          _displaySwitchNote = 'Tek etkin ekran var; seçim değişmiyor.';
        }
      case ClipboardEvent(:final role, :final direction, :final bytes):
        _lastClipboard = ClipboardTransfer(
          role: role,
          direction: direction,
          bytes: bytes,
          at: _clock(),
        );
        _clipboardTransfers++;
        _note(
          'Pano · ${direction == ClipboardDirection.sent ? 'gönderildi' : 'alındı'} '
          '· $bytes bayt · ${_roleLabel(role)}',
          ActivityKind.info,
        );
      case InputAvailableEvent(:final available, :final reason):
        _hostInputUnavailable = !available;
        if (!available) {
          _note(
            'Bu bilgisayar uzaktan girişi uygulayamıyor · Erişilebilirlik izni yok'
            '${reason != null ? ' ($reason)' : ''}',
            ActivityKind.warn,
          );
        } else if (_hostSession != null) {
          _note('Uzak giriş uygulanabiliyor', ActivityKind.good);
        }
      case StatsEvent(:final bitrateBps, :final fps, :final rttMs, :final loss, :final transport, :final scalePercent):
        _linkStats = LinkStats(
          bitrateBps: bitrateBps,
          fps: fps,
          rttMs: rttMs,
          loss: loss,
          transport: transport ?? _linkStats.transport,
          scalePercent: scalePercent,
        );
      case CaptureProbeEvent(:final ok, :final reason, :final width, :final height):
        _captureProbeTimer?.cancel();
        _captureProbeTimer = null;
        _captureProbe = ok
            ? (_hostInputUnavailable || !_inputPermission ? CaptureProbe.inputBlocked : CaptureProbe.ok)
            : CaptureProbe.captureBlocked;
        _captureProbeReason = reason;
        _captureProbeWidth = width;
        _captureProbeHeight = height;
        if (ok) {
          _capturePermissionLost = false;
          _note(
            _captureProbe == CaptureProbe.ok
                ? 'Ekran yakalama çalışıyor · ${width}x$height'
                : 'Ekran yakalama çalışıyor; fare ve klavye enjekte edilemiyor · Erişilebilirlik kapalı',
            _captureProbe == CaptureProbe.ok ? ActivityKind.good : ActivityKind.warn,
          );
        } else {
          _note(
            'Ekran yakalama başarısız${reason != null ? ' · $reason' : ''}',
            ActivityKind.error,
          );
        }
      case FileEvent():
        _onFile(event);
      case PermissionsEvent(:final screen, :final input):
        _screenPermission = screen;
        _inputPermission = input;
        _permissionsKnown = true;
        _note(
          'İzinler · Ekran Kaydı ${screen ? 'açık' : 'kapalı'} · Erişilebilirlik ${input ? 'açık' : 'kapalı'}',
          screen && input ? ActivityKind.good : ActivityKind.warn,
        );
      case AudioEvent(:final role, :final enabled, :final capturing, :final reason):
        final changed =
            _audioEnabled[role] != enabled || (_audioCapturing[role] ?? false) != capturing;
        _audioEnabled[role] = enabled;
        _audioCapturing[role] = capturing;
        _audioReason[role] = reason;
        _note(
          '${_roleLabel(role)} · '
          '${enabled ? (capturing ? 'ses akıyor' : 'ses açık, paket bekleniyor') : 'ses kapalı'}'
          '${reason != null ? ' · $reason' : ''}',
          enabled ? ActivityKind.good : ActivityKind.info,
          quiet: !changed,
        );
      case ErrorEvent(:final code, :final message):
        _errors.insert(0, AppError(_clock(), code, message));
        if (_errors.length > 20) _errors.removeLast();
        _note('Hata [$code] $message', ActivityKind.error);
        if (code == 'capture_permission') _markCaptureLost(message, CaptureLossSource.event);
        if (_hostPhase == HostPhase.opening) _hostOpeningError = '$code: $message';
        if (code == 'invalid_device_id' || code == 'invalid_password') {
          _viewerSession = _viewerSession?.copyWith(state: SessionState.ended, reason: message);
        }
    }
    notifyListeners();
  }

  void _applySession({
    required SessionRole role,
    required SessionState state,
    String? peer,
    LinkKind? transport,
    String? reason,
  }) {
    final previous = role == SessionRole.viewer ? _viewerSession : _hostSession;
    final next = SessionInfo(
      role: role,
      state: state,
      peer: peer ?? previous?.peer,
      transport: transport ?? previous?.transport,
      reason: reason,
      since: state == SessionState.connecting ? _clock() : previous?.since,
    );
    if (role == SessionRole.viewer) {
      _viewerSession = next;
    } else {
      _hostSession = next;
    }
    // Ids belong to one link and one role: a new connection starts with an
    // empty transfer list instead of letting old rows answer for it.
    if (state == SessionState.connecting ||
        (state == SessionState.connected && previous?.state != SessionState.connected)) {
      _transfers.clear();
    }
    switch (state) {
      case SessionState.connecting:
        _note('${_roleLabel(role)} oturumu kuruluyor…', ActivityKind.info);
      case SessionState.connected:
        _note(
          '${_roleLabel(role)} oturumu kuruldu${next.peer != null ? ' · ${formatDeviceId(next.peer)}' : ''}'
          '${next.transport != null ? ' · ${linkKindLabel(next.transport)}' : ''}',
          ActivityKind.good,
        );
        if (role == SessionRole.viewer && next.peer != null) {
          unawaited(
            _peers.record(_recentPeers, RecentPeer(
              deviceId: next.peer!,
              label: 'Cihaz ${formatDeviceId(next.peer)}',
              lastConnected: _clock(),
            )).then((peers) {
              _recentPeers = peers;
              notifyListeners();
            }),
          );
        }
      case SessionState.reconnecting:
        _note('${_roleLabel(role)} oturumu yeniden bağlanıyor…', ActivityKind.warn);
      case SessionState.ended:
        _note(
          '${_roleLabel(role)} oturumu bitti${reason != null ? ' · $reason' : ''}',
          ActivityKind.warn,
        );
        if (role == SessionRole.host && reason != null && _isCapturePermissionLoss(reason)) {
          _markCaptureLost(reason, CaptureLossSource.reason);
        }
        // Link and stream counters belong to the viewer session.
        if (role == SessionRole.viewer) {
          _linkStats = LinkStats.empty;
          _stream = StreamStats.empty;
          _sawKeyframe = false;
          _remoteControlAllowed = null;
          _lastClipboard = null;
          unawaited(_stopDecoder());
        }
    }
  }

  /// Folds one `file` event into the transfer list. The core's counts are the
  /// only progress this method accepts: a terminal event that carries no count
  /// keeps the last reported one instead of rewinding the bar, and the speed is
  /// a ratio between two of those counts, dropped to zero when bytes stop
  /// moving so a stalled transfer never shows a rate.
  void _onFile(FileEvent event) {
    final now = _clock();
    FileTransfer? transfer;
    for (final candidate in _transfers) {
      if (candidate.role == event.role && candidate.id == event.id) {
        transfer = candidate;
        break;
      }
    }
    final created = transfer == null;
    if (created) {
      transfer = FileTransfer(
        role: event.role,
        id: event.id,
        direction: event.direction,
        name: event.name,
        total: event.total,
      );
      _transfers.add(transfer);
      if (_transfers.length > _maxTransfers) {
        _transfers.removeRange(0, _transfers.length - _maxTransfers);
      }
    }
    final previous = transfer;
    final previousBytes = previous.bytes;
    if (event.total > 0) previous.total = event.total;
    _sampleSpeed(previous, event, now);
    // Progress from the core's progress events and from a completed send.
    // A refusal or a failure may carry a zero (or a full) count that says
    // nothing about how much really moved.
    if (event.state == FileState.transferring || event.state == FileState.done) {
      previous.bytes = event.bytes >= previousBytes || event.state == FileState.done
          ? event.bytes
          : previousBytes;
    }
    previous.state = event.state;
    if (event.path != null) previous.path = event.path;
    if (event.reason != null) previous.reason = event.reason;

    if (created) {
      _note(
        '${event.direction == FileDirection.send ? 'Dosya gönderiliyor' : 'Dosya alınıyor'}: '
        '${_transferLabel(previous)}',
        ActivityKind.info,
      );
    }
    if (event.state != FileState.transferring) {
      _note(_transferVerdict(previous), switch (event.state) {
        FileState.done => ActivityKind.good,
        FileState.cancelled => ActivityKind.warn,
        FileState.rejected || FileState.failed => ActivityKind.error,
        FileState.transferring => ActivityKind.info,
      });
    }
    notifyListeners();
  }

  /// How long a rate is measured over, and how long a transfer may sit still
  /// before the panel stops showing a rate at all.
  static const Duration _speedWindow = Duration(milliseconds: 200);
  static const Duration _speedStale = Duration(seconds: 2);

  /// Keeps [FileTransfer.speedBps] a measured value: the rate over the last
  /// window of real byte counts, and zero once nothing has moved for [_speedStale].
  void _sampleSpeed(FileTransfer transfer, FileEvent event, DateTime now) {
    if (event.state != FileState.transferring) {
      transfer.speedBps = 0;
      return;
    }
    final anchor = transfer.sampleAt;
    if (anchor == null || event.bytes <= transfer.sampleBytes) {
      if (anchor == null) {
        transfer.sampleAt = now;
        transfer.sampleBytes = event.bytes;
      } else if (now.difference(anchor) >= _speedStale) {
        transfer.speedBps = 0;
        transfer.sampleAt = now;
        transfer.sampleBytes = event.bytes;
      }
      return;
    }
    final elapsedMs = now.difference(anchor).inMilliseconds;
    if (elapsedMs < _speedWindow.inMilliseconds) return;
    final instant = (event.bytes - transfer.sampleBytes) * 1000 / elapsedMs;
    transfer.speedBps = transfer.speedBps == 0 ? instant : transfer.speedBps * 0.4 + instant * 0.6;
    transfer.sampleAt = now;
    transfer.sampleBytes = event.bytes;
  }

  String _transferLabel(FileTransfer transfer) =>
      transfer.total > 0 ? '${transfer.name} (${formatBytes(transfer.total)})' : transfer.name;

  /// The one-line verdict for a finished transfer, built from what the core
  /// said: its state and, for a refusal or failure, its reason verbatim.
  String _transferVerdict(FileTransfer transfer) {
    final reason = transfer.reason;
    final suffix = reason == null || reason.isEmpty || reason == cancelledReason
        ? ''
        : ' · $reason';
    return switch (transfer.state) {
      FileState.done => transfer.direction == FileDirection.send
          ? 'Dosya gönderildi · alıcı kaydetti: ${transfer.name}'
          : 'Dosya kaydedildi: ${transfer.path ?? transfer.name}',
      FileState.cancelled => 'Aktarım iptal edildi: ${transfer.name}$suffix',
      FileState.rejected => 'Aktarım reddedildi: ${transfer.name}$suffix',
      FileState.failed => 'Aktarım başarısız: ${transfer.name}$suffix',
      FileState.transferring => 'Aktarım sürüyor: ${transfer.name}',
    };
  }

  void _onVideo(VideoFrame frame) {
    // Counters come from the wire; decoded pictures come from the decoder, so a
    // missing decoder never inflates the stream numbers.
    _frameTrace?.onReceive(frame);
    if (!_sawKeyframe) {
      if (!frame.keyframe) {
        _framesDropped++;
        _unreportedDrops++;
        _frameTrace?.onDrop(FrameDrop.beforeKeyframe);
        return;
      }
      _sawKeyframe = true;
    }
    final now = _clock();
    _stream = _stream.copyWith(
      frames: _stream.frames + 1,
      bytes: _stream.bytes + frame.data.length,
      firstFrameAt: _stream.firstFrameAt ?? now,
      lastKeyframeAt: frame.keyframe ? now : _stream.lastKeyframeAt,
      codec: _stream.codec.isEmpty ? frame.codecName : _stream.codec,
    );
    if (_stream.frames % 15 == 0) notifyListeners();
    _reportTimer ??= Timer.periodic(const Duration(seconds: 1), (_) => _report());
    _submitToDecoder(frame);
  }

  /// Builds the platform decoder for the negotiated stream. Without a factory
  /// (tests) or without a platform decoder, frames are only counted.
  Future<void> _startDecoder({required String codec, required int width, required int height}) async {
    final factory = _decoderFactory;
    if (factory == null || _disposed) return;
    // A configuration arriving inside a live session means the host restarted
    // capture (it switched displays). Blanking the stage until the new stream's
    // keyframe arrives would look like a dead session, so the old decoder and
    // its last picture stay up until the new one paints.
    final previous = _decoder;
    final keepLastFrame = previous != null && _videoTextureId != null;
    if (keepLastFrame) {
      _decoder = null;
      _retiredDecoder = previous;

      _streamSwitchAt = _clock();
      _pendingFrames.clear();
      _inFlight = 0;
      _note(
        'Yeni akış yapılandırıldı ($codec ${width}x$height) · son kare korunuyor, '
        'anahtar kare bekleniyor',
        ActivityKind.info,
      );
      notifyListeners();
    } else {
      await _stopDecoder();
    }
    final generation = _decoderGeneration;
    try {
      final decoder = await factory(codec: codec, width: width, height: height);
      // The session may have ended (or a newer configuration may have arrived)
      // while the platform surface was being created: never install a decoder
      // for a session that is gone.
      if (generation != _decoderGeneration || _disposed) {
        await decoder?.dispose();
        return;
      }
      if (decoder == null) {
        _note('Bu platformda video çözücü yok; kareler yalnızca sayılıyor', ActivityKind.warn);
        if (keepLastFrame) await _releaseRetiredFrame();
        notifyListeners();
        return;
      }
      _decoder = decoder;
      if (keepLastFrame) {
        // Painted only once it decodes, so the switch never shows a blank frame.
        _incomingTextureId = decoder.textureId;
      } else {
        _videoTextureId = decoder.textureId;
      }
      _decodedFrames = 0;
      _subscriptions.add(
        decoder.frames.listen((report) {
          _decodedFrames = report.frames;
          if (report.width > 0) _decoderWidth = report.width;
          if (report.height > 0) _decoderHeight = report.height;
          if (report.frames > 0) _promoteIncomingFrame();
          notifyListeners();
        }),
      );
      _subscriptions.add(
        decoder.errors.listen((message) {
          _note('Çözme hatası: $message · anahtar kare isteniyor', ActivityKind.warn);
          _requestKeyframeThrottled();
        }),
      );
      // The present stage lives inside the platform decoder; ask it only when
      // something is going to read the samples.
      if (decoder is PresentTracer) {
        final tracer = decoder as PresentTracer;
        if (_frameTrace case final trace?) {
          _subscriptions.add(tracer.presentWindows.listen(trace.onPresentWindow));
        }
        unawaited(tracer.setTraceEnabled(_frameTrace != null));
      }
      _note(
        _videoTextureId != null
            ? 'Video çözücü hazır (VideoToolbox) · doku $_videoTextureId'
            : 'Video çözücü hazır (kare sayacı)',
        ActivityKind.good,
      );
      // Replay what arrived while the surface was being created — the keyframe
      // and the deltas that reference it — so the first picture does not wait
      // for the next periodic keyframe and no delta is lost in between.
      final pending = List<VideoFrame>.of(_pendingFrames);
      _pendingFrames.clear();
      for (final frame in pending) {
        _submitToDecoder(frame);
      }
    } on Object catch (error) {
      _note('Video çözücü başlatılamadı: $error', ActivityKind.error);
      if (keepLastFrame) await _releaseRetiredFrame();
    } finally {
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> _stopDecoder() async {
    final decoder = _decoder;
    final retired = _retiredDecoder;
    _decoder = null;
    _retiredDecoder = null;

    _incomingTextureId = null;
    _streamSwitchAt = null;
    _decoderGeneration++;
    _pendingFrames.clear();
    _videoTextureId = null;
    _decodedFrames = 0;
    _inFlight = 0;
    if (decoder != null) await decoder.dispose();
    if (retired != null) await retired.dispose();
  }

  /// Swaps the stage onto the new stream's texture once it has a picture, and
  /// retires the frame that was kept up during the switch.
  void _promoteIncomingFrame() {
    final incoming = _incomingTextureId;
    if (incoming == null) return;
    _incomingTextureId = null;
    _videoTextureId = incoming;
    _streamSwitchAt = null;
    final retired = _retiredDecoder;
    _retiredDecoder = null;

    if (retired != null) unawaited(retired.dispose());
    _note('Yeni akıştan ilk kare geldi', ActivityKind.good);
  }

  /// Drops the kept frame when there is nothing to switch to.
  Future<void> _releaseRetiredFrame() async {
    final retired = _retiredDecoder;
    _retiredDecoder = null;

    _streamSwitchAt = null;
    _videoTextureId = null;
    if (retired != null) await retired.dispose();
  }

  void _submitToDecoder(VideoFrame frame) {
    final decoder = _decoder;
    if (decoder == null) {
      // Creation is in flight: keep the keyframe plus the deltas that follow
      // it, so the decoder can start mid-GOP. A new keyframe restarts the queue.
      if (frame.keyframe) {
        _pendingFrames.clear();
      } else if (_pendingFrames.isEmpty) {
        _framesDropped++;
        _unreportedDrops++;
        _frameTrace?.onDrop(FrameDrop.beforeKeyframe);
        return;
      }
      if (_pendingFrames.length >= 16) {
        _pendingFrames.removeAt(1);
        _framesDropped++;
        _unreportedDrops++;
        _frameTrace?.onDrop(FrameDrop.pendingQueue);
      }
      _pendingFrames.add(frame);
      return;
    }
    // Pull-style window: never let the decoder build a backlog.
    if (_inFlight >= 2) {
      _framesDropped++;
      _unreportedDrops++;
      _frameTrace?.onDrop(FrameDrop.inFlightWindow);
      return;
    }
    _inFlight++;
    _frameTrace?.onSubmit(frame);
    unawaited(
      decoder
          .push(frame)
          .catchError((Object error) {
            _note('Kare çözülemedi: $error', ActivityKind.warn);
            _requestKeyframeThrottled();
          })
          .whenComplete(() {
            _inFlight = _inFlight > 0 ? _inFlight - 1 : 0;
          }),
    );
  }

  void _requestKeyframeThrottled() {
    final now = _clock();
    final last = _lastKeyframeRequest;
    if (last != null && now.difference(last) < const Duration(milliseconds: 250)) return;
    _lastKeyframeRequest = now;
    _keyframeRequests++;
    _frameTrace?.onKeyframeRequest();
    _send(UiCommand.viewerRequestKeyframe());
  }

  /// Forwards one input envelope, or nothing when the session does not allow
  /// it. Returning whether it was sent lets the UI keep its indicator honest.
  bool sendInput(Object? event) {
    if (event == null || !canForwardInput) return false;
    // Keys and committed text belong to whichever side holds the shell's
    // keyboard. Pointer events stay the stage's: a click on the stage is how it
    // takes the keyboard back.
    if (!_keyboardOnStage && _isKeyboardPayload(event)) return false;
    _send(UiCommand.viewerInput(event));
    _inputForwarded++;
    _lastInputAt = _clock();
    return true;
  }

  static bool _isKeyboardPayload(Object event) =>
      event is Map && (event.containsKey('key') || event.containsKey('text'));

  /// Release every key and button the remote currently holds. Sent on focus
  /// loss, on session end and when control is revoked, so nothing stays stuck.
  void releaseRemoteInput() {
    if (_viewerSession == null) return;
    _send(UiCommand.viewerInput(releaseAllEvent));
  }

  /// Test hook: corrupt the next access unit to exercise decode recovery.
  Future<void> debugCorruptNextFrame() async {
    await _decoder?.corruptNextFrame();
  }

  void _report() {
    _send(UiCommand.viewerReport(framesDropped: _unreportedDrops, decodeQueue: 0));
    _unreportedDrops = 0;
  }

  /// The session did not "just end": capture stopped working, which is almost
  /// always a permission taken back outside the app. The core's structured
  /// `capture_permission` error wins over the session-end string; a later
  /// string never replaces an event's reason.
  void _markCaptureLost(String reason, CaptureLossSource source) {
    if (source == CaptureLossSource.reason && _captureLossSource == CaptureLossSource.event) {
      _capturePermissionLost = true;
      _captureProbe = CaptureProbe.captureBlocked;
      return;
    }
    _capturePermissionLost = true;
    _captureLossSource = source;
    _captureProbe = CaptureProbe.captureBlocked;
    _captureProbeReason = reason;
    _note(
      'Ekran Kaydı izni geri alınmış görünüyor · '
      '${source == CaptureLossSource.event ? 'kaynak: ajan hatası capture_permission' : 'kaynak: oturum bitiş nedeni'}',
      ActivityKind.error,
    );
  }

  /// The core's capture error, as it reaches the shell in a session end reason
  /// ("capture: screen capture permission denied: display image unavailable
  /// (permission revoked?)") or an `error` event with this code.
  static bool _isCapturePermissionLoss(String text) {
    final lower = text.toLowerCase();
    return lower.contains('screen capture permission denied') ||
        lower.contains('screen recording') ||
        lower.contains('capture_permission');
  }

  void _clearDisplays() {
    _displays = const <RemoteDisplay>[];
    _selectedDisplay = null;
    _displaySwitch = null;
    _displaySwitchNote = null;
    _displaySwitchFailed = false;
    _displaySwitchTimer?.cancel();
    _displaySwitchTimer = null;
  }

  void _resetSessionState() {
    releaseRemoteInput();
    _clearDisplays();
    _lastClipboard = null;
    _viewerSession = null;
    _hostSession = null;
    _remoteControlAllowed = null;
    _host = null;
    _hostPhase = HostPhase.off;
    _signalingConnected = false;
    _signalingDeviceId = null;
    _signalingProblem = null;
    _permissionsKnown = false;
    _audioEnabled.clear();
    _audioCapturing.clear();
    _audioReason.clear();
    _linkStats = LinkStats.empty;
    _stream = StreamStats.empty;
    _sawKeyframe = false;
    _transfers.clear();
    unawaited(_stopDecoder());
  }

  void _note(String text, ActivityKind kind, {bool quiet = false}) {
    if (quiet && _activity.isNotEmpty) {
      final last = _activity.last;
      if (last.text == text) return;
    }
    _activity.add(ActivityEntry(_clock(), text, kind));
    if (_activity.length > 200) _activity.removeAt(0);
  }

  @override
  void dispose() {
    if (_disposed) return;
    releaseRemoteInput();
    _disposed = true;
    _reportTimer?.cancel();
    _displaySwitchTimer?.cancel();
    for (final sub in _subscriptions) {
      unawaited(sub.cancel());
    }
    unawaited(_transport?.close());
    unawaited(_stopDecoder());
    super.dispose();
  }
}

String _roleLabel(SessionRole role) => role == SessionRole.host ? 'Paylaşım' : 'Bağlantı';

/// Returns the 9-digit id with whitespace removed, or `null` when invalid.
String? validateDeviceId(String raw) {
  final digits = raw.replaceAll(RegExp(r'\s'), '');
  if (digits.length != 9 || !RegExp(r'^\d{9}$').hasMatch(digits)) return null;
  return digits;
}

/// The agent normalises passwords the same way: alphanumerics, upper case.
String normalizePassword(String raw) =>
    raw.replaceAll(RegExp('[^A-Za-z0-9]'), '').toUpperCase();

/// `123456789` -> `123 456 789`; the same grouping the Electron shell shows.
String formatDeviceId(String? id) {
  if (id == null || id.isEmpty) return '— — —';
  return id.replaceAllMapped(RegExp(r'(\d{3})(?=\d)'), (m) => '${m[1]} ');
}

String formatBitrate(int bps) {
  if (bps >= 1000000) return '${(bps / 1000000).toStringAsFixed(1)} Mb/s';
  return '${(bps / 1000).round()} kb/s';
}

/// The core's generic cancellation reason; the row already says "cancelled".
const String cancelledReason = 'iptal edildi';

/// `12345` -> `12,1 KiB`. Binary units, one decimal above KiB.
String formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KiB';
  if (bytes < 1024 * 1024 * 1024) return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MiB';
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GiB';
}

/// A measured rate, or `—` when nothing is moving: a zero is not a speed.
String formatTransferSpeed(double bytesPerSecond) {
  if (bytesPerSecond <= 0) return '—';
  return '${formatBytes(bytesPerSecond.round())}/s';
}
