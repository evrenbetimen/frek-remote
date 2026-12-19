/// Root widget: owns the [AppModel] and wires the scripted dev switches.
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../agent/frame_trace.dart';
import '../agent/protocol.dart';
import '../agent/transport.dart';
import '../agent/video_decoder.dart';
import '../launch_options.dart';
import '../state/app_model.dart';
import '../state/menu_bar.dart';
import '../state/settings.dart';
import 'app_scope.dart';
import 'shell.dart';
import 'theme.dart';

class FrekApp extends StatefulWidget {
  const FrekApp({
    required this.transportFactory,
    required this.settings,
    this.decoderFactory,
    required this.peers,
    required this.options,
    super.key,
  });

  final AgentTransportFactory transportFactory;
  final VideoDecoderFactory? decoderFactory;
  final SignalingSettings settings;
  final PeerHistory peers;
  final LaunchOptions options;

  @override
  State<FrekApp> createState() => _FrekAppState();
}

class _FrekAppState extends State<FrekApp> {
  late final AppModel _model;
  final StageKeyboard _keyboard = StageKeyboard();
  final MenuBarBridge _menuBar = MenuBarBridge();
  bool _scriptStarted = false;
  Timer? _exitTimer;
  FramePathTrace? _frameTrace;

  @override
  void initState() {
    super.initState();
    if (widget.options.frameTrace) {
      _frameTrace = FramePathTrace()..start();
    }
    _model = AppModel(
      transportFactory: widget.transportFactory,
      settings: widget.settings,
      peers: widget.peers,
      signalingUrlOverride: widget.options.signalingUrl,
      extraAgentArgs: widget.options.agentArgs,
      decoderFactory: widget.decoderFactory,
      frameTrace: _frameTrace,
    );
    _model.addListener(_onModelChanged);
    _menuBar.bind(_model);
    unawaited(_model.initialize());
    if (widget.options.exitAfter case final exitAfter?) {
      _exitTimer = Timer(exitAfter, () async {
        debugPrint('[selfcheck] exit-after elapsed; shutting down');
        // Keep the last partial second of the trace instead of dropping it.
        _frameTrace?.emit();
        await _model.shutdown();
        exit(0);
      });
    }
  }

  String _lastSnapshot = '';
  DateTime? _sessionStartedAt;
  bool _faultInjected = false;
  bool _audioRequested = false;
  bool _displayRequested = false;
  bool _fileOfferSent = false;

  /// Mirrors every state change into the log (so a scripted run is auditable)
  /// and applies the dev switches once the agent is on the signaling server.
  /// The switches call exactly what the buttons call.
  void _onModelChanged() {
    final host = _model.host;
    final session = _model.session;
    final sessionState = session?.state.name ?? 'none';
    final snapshot = [
      'agent=${_model.agentState.name}',
      'signaling=${_model.signalingConnected}',
      if (_model.signalingDeviceId case final id?) 'device=$id',
      'host=${_model.hostPhase.name}',
      if (host != null) 'password=${host.password}',
      'permissions=${_model.screenPermission ? 'screen' : '-'}/${_model.inputPermission ? 'input' : '-'}',
      'session=${session?.state.name ?? 'none'}',
      if (session?.role != null) 'role=${session!.role.name}',
      if (session?.transport != null) 'transport=${session!.transport!.name}',
      'bitrate=${_model.linkStats.bitrateBps}',
      'fps=${_model.linkStats.fps}',
      'frames=${_model.stream.frames}',
      'decoded=${_model.decodedFrames}',
      'texture=${_model.videoTextureId ?? '-'}',
      'kf=${_model.keyframeRequests}',
      'audio=${_model.audioEnabledFor(SessionRole.host) ?? '-'}/${_model.audioCapturingFor(SessionRole.host) ? 'live' : 'idle'}',
      if (_model.audioReasonFor(SessionRole.host) != null) 'audioReason=${_model.audioReasonFor(SessionRole.host)}',
      'input=${_model.inputForwarded}',
      'control=${_model.canForwardInput ? 'on' : 'off'}',
      'displays=${_model.displays.length}',
      if (_model.selectedDisplayId case final id?) 'display=$id',
      if (_model.displaySwitch case final pending?) 'displaySwitch=${pending.targetId}',
      if (_model.displaySwitchFailed) 'displaySwitchFailed=true',
      if (_model.switchingStream) 'streamSwitch=waiting',
      'clip=${_model.lastClipboard == null ? '-' : '${_model.lastClipboard!.direction.name}:${_model.lastClipboard!.bytes}'}',
      'xfer=${_model.activeTransfers}/${_model.transfers.length}',
      if (_model.scalePercent case final scale?) 'scale=$scale',
      if (_model.lastTransfer case final transfer?) ...[
        'last=${transfer.direction.name}:${transfer.state.name}:${transfer.bytes}/${transfer.total}',
        'xferBps=${transfer.speedBps.round()}',
        if (transfer.cancelRequested) 'xferCancel=asked',
        if (transfer.reason case final reason?) 'xferReason=$reason',
        if (transfer.path case final path?) 'xferPath=$path',
      ],
      if (_model.fileBlockedReason case final blocked?) 'xferBlocked=$blocked',
    ].join(' ');
    if (snapshot == _lastSnapshot) return;
    _lastSnapshot = snapshot;
    debugPrint('[selfcheck] $snapshot');

    final faultAfter = widget.options.decodeFaultAfter;
    if (faultAfter != null && !_faultInjected && sessionState == 'connected') {
      _sessionStartedAt ??= DateTime.now();
      if (DateTime.now().difference(_sessionStartedAt!).inSeconds >= faultAfter.inSeconds) {
        _faultInjected = true;
        debugPrint('[selfcheck] injecting decode fault (debugCorruptNextFrame)');
        unawaited(_model.debugCorruptNextFrame());
      }
    }

    // `--audio` does exactly what the panel's switch (or the viewer's mute
    // button) does, once a session exists.
    if (widget.options.audio && !_audioRequested) {
      if (_model.hostPhase == HostPhase.live) {
        _audioRequested = true;
        _model.setHostAudio(true);
      } else if (_model.session?.role == SessionRole.viewer &&
          _model.session?.state == SessionState.connected) {
        _audioRequested = true;
        _model.setViewerAudio(true);
      }
    }

    // `--select-display <id>` does exactly what tapping the picker does: it
    // asks the agent and renders whatever the agent answers.
    final wantedDisplay = widget.options.selectDisplay;
    if (wantedDisplay != null &&
        !_displayRequested &&
        _model.hostSession?.state == SessionState.connected) {
      _displayRequested = true;
      debugPrint('[selfcheck] selecting display $wantedDisplay');
      _model.selectDisplay(wantedDisplay);
    }

    // `--send-file <path>` calls exactly what the panel's button calls once the
    // picker has resolved, so a transfer can be scripted without a mouse.
    final wantedFile = widget.options.sendFile;
    if (wantedFile != null && !_fileOfferSent) {
      final session = _model.fileSession;
      if (session != null && _model.canSendFile) {
        _fileOfferSent = true;
        debugPrint('[selfcheck] sending file: $wantedFile');
        final problem = _model.sendFile(wantedFile);
        if (problem != null) debugPrint('[selfcheck] send refused: $problem');
      }
    }

    if (_scriptStarted || !_model.signalingConnected) return;
    // A scripted run must not be swallowed while the agent is still coming up:
    // startHosting/connect are no-ops until it is running.
    if (!_model.agentReady) return;
    _scriptStarted = true;
    if (widget.options.autoHost) {
      debugPrint('[selfcheck] auto-host: starting host');
      _model.startHosting();
    }
    final target = widget.options.autoConnect;
    if (target != null) {
      final error = _model.connect(deviceId: target, password: widget.options.autoPassword ?? '');
      debugPrint('[selfcheck] auto-connect $target -> ${error ?? 'command sent'}');
    }
  }

  @override
  void dispose() {
    _exitTimer?.cancel();
    _frameTrace?.stop();
    _menuBar.dispose();
    _model.removeListener(_onModelChanged);
    unawaited(_model.shutdown());
    _model.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AppScope(
      model: _model,
      child: MenuBarScope(
        bridge: _menuBar,
        child: StageKeyboardScope(
          keyboard: _keyboard,
          child: MaterialApp(
            title: 'Frek Remote',
            debugShowCheckedModeBanner: false,
            theme: buildFrekTheme(),
            home: const ShellScreen(),
          ),
        ),
      ),
    );
  }
}
