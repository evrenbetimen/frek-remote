/// The remote-framebuffer stage and the session strip under it.
///
/// The stage paints decoded frames and is also the input surface: pointer and
/// keyboard events are forwarded to the remote only while its host allows
/// control, and every hold is released when the surface loses focus.
///
/// Keys take one of two paths. Shortcuts and functional keys go out as raw key
/// codes; everything a layout or an input method decides (Turkish ç, a dead
/// key, a CJK conversion) goes through a hidden editable surface and leaves as
/// composed text, which is the only way those characters reach the remote.
library;

import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../agent/input.dart';
import '../../agent/protocol.dart';
import '../../agent/text_input.dart';
import '../../state/app_model.dart';
import '../app_scope.dart';
import '../theme.dart';
import 'common.dart';

class SessionStage extends StatelessWidget {
  const SessionStage({super.key});

  @override
  Widget build(BuildContext context) {
    final model = AppScope.of(context);
    final session = model.session;
    final stream = model.stream;
    final live = session?.state == SessionState.connected;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: FrekColors.ink,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: live ? FrekColors.accent.withValues(alpha: 0.35) : FrekColors.line.withValues(alpha: 0.5),
        ),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Stack(
          fit: StackFit.expand,
          children: [
            CustomPaint(painter: _GridPainter()),
            Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _StageHeader(model: model),
                  Expanded(child: Center(child: _StageBody(model: model, live: live))),
                  _StageFooter(model: model, stream: stream, live: live),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _StageHeader extends StatelessWidget {
  const _StageHeader({required this.model});

  final AppModel model;

  @override
  Widget build(BuildContext context) {
    final session = model.session;
    final stream = model.stream;
    return Row(
      children: [
        Pill(
          label: session == null ? 'BEKLEMEDE' : _stateLabel(session.state),
          color: session?.state == SessionState.connected
              ? FrekColors.accent
              : session == null
              ? FrekColors.textMuted
              : FrekColors.warning,
          filled: session?.state == SessionState.connected,
          leading: Dot(
            color: session?.state == SessionState.connected
                ? FrekColors.accent
                : FrekColors.textMuted,
            size: 6,
          ),
        ),
        const SizedBox(width: 8),
        if (stream.width > 0)
          Pill(label: '${stream.width}×${stream.height} · ${stream.codec}'),
        const Spacer(),
        if (session?.role == SessionRole.viewer && session?.state == SessionState.connected) ...[
          _ControlPill(model: model),
          const SizedBox(width: 10),
        ],
        Flexible(
          child: Text(
            'Uzak framebuffer alanı',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 10.5,
              letterSpacing: 1.6,
              color: FrekColors.textMuted.withValues(alpha: 0.8),
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ],
    );
  }

  static String _stateLabel(SessionState state) => switch (state) {
    SessionState.connecting => 'BAĞLANIYOR',
    SessionState.connected => 'CANLI',
    SessionState.reconnecting => 'YENİDEN BAĞLANIYOR',
    SessionState.ended => 'BİTTİ',
  };
}

/// Whether input is actually reaching the remote right now, and why not.
class _ControlPill extends StatelessWidget {
  const _ControlPill({required this.model});

  final AppModel model;

  @override
  Widget build(BuildContext context) {
    final blocked = model.inputBlockedReason;
    final active = blocked == null;
    return Tooltip(
      message: active ? 'Fare ve klavye uzak bilgisayara gidiyor' : blocked,
      child: Pill(
        label: active ? 'KONTROL AÇIK' : 'KONTROL KAPALI',
        color: active ? FrekColors.accent : FrekColors.warning,
        filled: active,
        leading: Icon(
          active ? Icons.mouse : Icons.mouse_outlined,
          size: 11,
          color: active ? FrekColors.ink : FrekColors.warning,
        ),
      ),
    );
  }
}

class _StageBody extends StatelessWidget {
  const _StageBody({required this.model, required this.live});

  final AppModel model;
  final bool live;

  @override
  Widget build(BuildContext context) {
    final session = model.session;
    if (session != null && session.role == SessionRole.host && live) {
      return _Centered(
        icon: Icons.screen_share_outlined,
        title: 'Ekranınız paylaşılıyor',
        subtitle:
            '${formatDeviceId(session.peer)} bağlı · '
            '${session.transport == LinkKind.quic ? 'doğrudan QUIC' : 'röle üzerinden'}',
        accent: true,
      );
    }
    if (live && session?.role == SessionRole.viewer && model.videoTextureId != null) {
      return _RemoteFrame(
        model: model,
        textureId: model.videoTextureId!,
        width: model.decodedWidth,
        height: model.decodedHeight,
      );
    }
    if (live && session?.role == SessionRole.viewer) {
      return _Centered(
        icon: Icons.photo_size_select_actual_outlined,
        title: '${model.stream.frames} kare alındı',
        subtitle: model.stream.frames == 0
            ? 'İlk kare bekleniyor…'
            : 'H.265 akışı geliyor; çözme (VideoToolbox) sonraki birimde.',
        accent: true,
      );
    }
    if (session != null && session.state == SessionState.connecting) {
      return _Centered(
        icon: Icons.sync,
        title: 'Oturum kuruluyor',
        subtitle: '${formatDeviceId(session.peer)} ile el sıkışma sürüyor…',
      );
    }
    return _Centered(
      icon: Icons.desktop_windows_outlined,
      title: 'Bağlantı yok',
      subtitle: 'Bağlandığınızda uzak ekran bu alanda görünecek.',
    );
  }
}

class _Centered extends StatelessWidget {
  const _Centered({
    required this.icon,
    required this.title,
    required this.subtitle,
    this.accent = false,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final bool accent;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 64,
          height: 64,
          decoration: BoxDecoration(
            color: accent ? FrekColors.accentSoft : FrekColors.slate.withValues(alpha: 0.6),
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
              color: accent ? FrekColors.accent.withValues(alpha: 0.5) : FrekColors.line,
            ),
          ),
          child: Icon(icon, size: 28, color: accent ? FrekColors.accent : FrekColors.textMuted),
        ),
        const SizedBox(height: 16),
        Text(
          title,
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: accent ? FrekColors.text : FrekColors.textMuted),
        ),
        const SizedBox(height: 6),
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Text(
            subtitle,
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 12, color: FrekColors.textMuted, height: 1.4),
          ),
        ),
      ],
    );
  }
}

class _StageFooter extends StatelessWidget {
  const _StageFooter({required this.model, required this.stream, required this.live});

  final AppModel model;
  final StreamStats stream;
  final bool live;

  @override
  Widget build(BuildContext context) {
    final showStream = stream.frames > 0 || stream.width > 0;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        if (showStream) ...[
          MetricTile(
            label: 'Kare',
            value: model.decodedFrames > 0
                ? '${model.decodedFrames}/${stream.frames}'
                : '${stream.frames}',
          ),
          const SizedBox(width: 22),
          MetricTile(label: 'Veri', value: '${stream.megaBytes.toStringAsFixed(1)} MB'),
          const SizedBox(width: 22),
          MetricTile(label: 'Akış', value: '${stream.fps} fps'),
          const SizedBox(width: 22),
          MetricTile(
            label: 'Anahtar kare',
            value: stream.lastKeyframeAt == null
                ? '—'
                : '${DateTime.now().difference(stream.lastKeyframeAt!).inSeconds} sn önce',
          ),
        ] else
          Text(
            live ? 'Akış bekleniyor…' : 'Video katmanı sonraki birimde bağlanacak.',
            style: const TextStyle(fontSize: 11.5, color: FrekColors.textMuted),
          ),
        const Spacer(),
        if (live && model.session?.role == SessionRole.viewer)
          TextButton.icon(
            onPressed: model.requestKeyframe,
            icon: const Icon(Icons.refresh, size: 14),
            label: const Text('Anahtar kare iste'),
          ),
      ],
    );
  }
}

/// One session strip: role, state, transport and the link's own telemetry.
class SessionStrip extends StatelessWidget {
  const SessionStrip({super.key});

  @override
  Widget build(BuildContext context) {
    final model = AppScope.of(context);
    final session = model.session;
    final stats = model.linkStats;
    final transport = stats.transport ?? session?.transport;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: FrekColors.slate,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: FrekColors.line.withValues(alpha: 0.5)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(
                session == null
                    ? Icons.link_off
                    : session.role == SessionRole.host
                    ? Icons.upload_outlined
                    : Icons.download_outlined,
                size: 15,
                color: FrekColors.textMuted,
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  session == null
                      ? 'Oturum yok'
                      : '${session.role == SessionRole.host ? 'Paylaşım' : 'Bağlantı'} · '
                            '${formatDeviceId(session.peer)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: monoStyle.copyWith(fontSize: 12.5),
                ),
              ),
              const SizedBox(width: 10),
              if (transport != null) Pill(label: linkKindLabel(transport)),
              if (stats.scalePercent case final scale? when scale < 100) ...[
                const SizedBox(width: 6),
                Tooltip(
                  message:
                      'Uyarlanabilir çözünürlük: yakalama %$scale oranında gönderiliyor',
                  child: Pill(label: 'ÖLÇEK · %$scale', color: FrekColors.warning),
                ),
              ],
              if (session?.role == SessionRole.viewer) ...[
                const SizedBox(width: 6),
                Tooltip(
                  message: switch (model.audioEnabledFor(SessionRole.viewer)) {
                    true =>
                      model.audioCapturingFor(SessionRole.viewer)
                          ? 'Uzak sesten paketler geliyor'
                          : 'Ses açık; henüz paket gelmedi',
                    false => 'Ses akışı yok${model.audioReasonFor(SessionRole.viewer) != null ? ' · ${model.audioReasonFor(SessionRole.viewer)}' : ''}',
                    null => 'Ajan ses durumu bildirmedi',
                  },
                  child: Pill(
                    label: model.audioEnabledFor(SessionRole.viewer) == true
                        ? (model.audioCapturingFor(SessionRole.viewer) ? 'SES · AKIYOR' : 'SES · AÇIK')
                        : model.audioEnabledFor(SessionRole.viewer) == false
                        ? 'SES · KAPALI'
                        : 'SES · —',
                    color: model.audioEnabledFor(SessionRole.viewer) == true
                        ? (model.audioCapturingFor(SessionRole.viewer) ? FrekColors.accent : FrekColors.warning)
                        : FrekColors.textMuted,
                  ),
                ),
                IconButton(
                  tooltip: model.audioEnabledFor(SessionRole.viewer) == true ? 'Sesi kapat' : 'Sesi aç',
                  iconSize: 15,
                  visualDensity: VisualDensity.compact,
                  icon: Icon(
                    model.audioEnabledFor(SessionRole.viewer) == true ? Icons.volume_up : Icons.volume_off,
                    color: FrekColors.textMuted,
                  ),
                  onPressed: session?.state == SessionState.connected
                      ? () => model.setViewerAudio(model.audioEnabledFor(SessionRole.viewer) != true)
                      : null,
                ),
              ],
              const Spacer(),
              if (session != null) ...[
                ClipboardIndicator(transfer: model.lastClipboard),
                const SizedBox(width: 8),
              ],
              if (session?.role == SessionRole.viewer && session?.state == SessionState.connected)
                TextButton.icon(
                  onPressed: model.requestKeyframe,
                  icon: const Icon(Icons.refresh, size: 14),
                  label: const Text('Anahtar kare'),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                flex: 2,
                child: MetricTile(
                  label: 'Bant genişliği',
                  value: stats.bitrateBps == 0 ? '—' : formatBitrate(stats.bitrateBps),
                  emphasis: true,
                ),
              ),
              Expanded(
                child: MetricTile(
                  label: 'Kare hızı',
                  value: stats.fps == 0 ? '—' : '${stats.fps} fps',
                ),
              ),
              Expanded(
                child: MetricTile(label: 'RTT', value: stats.rttMs == 0 ? '—' : '${stats.rttMs} ms'),
              ),
              Expanded(
                child: MetricTile(
                  label: 'Kayıp',
                  value: stats.loss == 0 ? '—' : '${(stats.loss * 100).toStringAsFixed(1)}%',
                ),
              ),
              Expanded(
                child: MetricTile(label: 'Düşen kare', value: '${model.framesDropped}'),
              ),
              Expanded(
                child: MetricTile(
                  label: 'Giden olay',
                  value: '${model.inputForwarded}',
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// The painted remote screen: a Flutter texture fed by VideoToolbox, plus the
/// input path back to the host.
class _RemoteFrame extends StatefulWidget {
  const _RemoteFrame({
    required this.model,
    required this.textureId,
    required this.width,
    required this.height,
  });

  final AppModel model;
  final int textureId;
  final int width;
  final int height;

  @override
  State<_RemoteFrame> createState() => _RemoteFrameState();
}

class _RemoteFrameState extends State<_RemoteFrame> with WidgetsBindingObserver {
  final FocusNode _focus = FocusNode(debugLabel: 'frek-remote-input');
  final FocusNode _editorFocus = FocusNode(debugLabel: 'frek-remote-text');
  final TextEditingController _editor = TextEditingController();
  final TextCommitter _committer = TextCommitter();
  final KeyPathRouter _router = KeyPathRouter();
  Offset? _pendingMove;
  bool _moveScheduled = false;
  int _heldButtons = 0;
  bool _focused = false;
  Size _viewport = Size.zero;
  String? _blocked;

  StageKeyboard? _keyboard;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _focus.addListener(_onFocusChanged);
    _editor.addListener(_onEditorValue);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _keyboard = StageKeyboardScope.maybeOf(context);
    if (_keyboard != null) _keyboard!.focusStage = _takeKeyboard;
  }

  /// Puts the keyboard back on the stage, where keys become remote input.
  void _takeKeyboard() {
    if (_blocked == null) {
      _editorFocus.requestFocus();
    } else {
      _focus.requestFocus();
    }
  }

  @override
  void dispose() {
    if (_keyboard?.focusStage == _takeKeyboard) _keyboard?.focusStage = null;
    WidgetsBinding.instance.removeObserver(this);
    _focus.removeListener(_onFocusChanged);
    _editor.removeListener(_onEditorValue);
    _editor.dispose();
    _editorFocus.dispose();
    _focus.dispose();
    super.dispose();
  }

  /// Leaving the app must not leave a key or button held on the remote.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      _router.clear();
      _resetEditor();
      widget.model.releaseRemoteInput();
    }
  }

  void _onFocusChanged() {
    // Either the stage holds the keyboard, or the panels do; the model gates
    // what is forwarded on exactly this, so the indicator and the wire agree.
    final focused = _focus.hasFocus || _editorFocus.hasFocus;
    widget.model.setKeyboardOnStage(focused);
    if (focused == _focused) return;
    if (!focused) {
      _router.clear();
      _resetEditor();
      widget.model.releaseRemoteInput();
    }
    setState(() => _focused = focused);
  }

  /// Sends what the platform text input committed, and only that: a value with
  /// an open composition is a preview (a dead key, a CJK conversion) the remote
  /// must never receive. Handled in [TextCommitter], tested without a window.
  void _onEditorValue() {
    final value = _editor.value;
    final text = _committer.next(value);
    if (text == null || text.isEmpty) return;
    if (!widget.model.sendInput(textEvent(text))) {
      // Control is off: drop it instead of letting it arrive when it returns.
      _resetEditor();
      return;
    }
    if (!(value.composing.isValid && !value.composing.isCollapsed)) {
      _editor.value = const TextEditingValue(
        text: '',
        selection: TextSelection.collapsed(offset: 0),
      );
      _committer.reset();
    }
  }

  void _resetEditor() {
    _committer.reset();
    if (_editor.text.isEmpty) return;
    _editor.value = const TextEditingValue(
      text: '',
      selection: TextSelection.collapsed(offset: 0),
    );
  }

  Size get _frameSize => Size(
    widget.width > 0 ? widget.width.toDouble() : 16,
    widget.height > 0 ? widget.height.toDouble() : 9,
  );

  Offset? _normalize(Offset local) => normalizePointer(local, _viewport, _frameSize);

  /// Coalesces pointer motion to one move per frame: a 120 Hz trackpad then
  /// stays far below the host's event budget instead of being rate-limited.
  void _queueMove(Offset local) {
    _pendingMove = local;
    if (_moveScheduled) return;
    _moveScheduled = true;
    WidgetsBinding.instance.scheduleFrame();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _moveScheduled = false;
      final point = _pendingMove == null ? null : _normalize(_pendingMove!);
      _pendingMove = null;
      if (point != null) widget.model.sendInput(mouseMoveEvent(point));
    });
  }

  void _onPointerMove(PointerMoveEvent event) => _queueMove(event.localPosition);

  void _onPointerHover(PointerHoverEvent event) => _queueMove(event.localPosition);

  void _onPointerDown(PointerDownEvent event) {
    widget.model.setKeyboardOnStage(true);
    // The editable surface is what gives the platform input method a document
    // to compose into, so it is what takes the keyboard — the surrounding
    // Focus node only watches for focus loss and classifies keys.
    (_blocked == null ? _editorFocus : _focus).requestFocus();
    final point = _normalize(event.localPosition);
    if (point != null) widget.model.sendInput(mouseMoveEvent(point));
    final added = event.buttons & ~_heldButtons;
    _heldButtons = event.buttons;
    for (final bit in knownMouseButtons) {
      if (added & bit != 0) widget.model.sendInput(mouseButtonEvent(bit, down: true));
    }
  }

  void _onPointerUp(PointerUpEvent event) {
    final removed = _heldButtons & ~event.buttons;
    _heldButtons = event.buttons;
    for (final bit in knownMouseButtons) {
      if (removed & bit != 0) widget.model.sendInput(mouseButtonEvent(bit, down: false));
    }
  }

  void _onPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    final ratio = MediaQuery.devicePixelRatioOf(context);
    widget.model.sendInput(
      wheelEvent(
        dx: wheelPixels(event.scrollDelta.dx, ratio),
        dy: wheelPixels(event.scrollDelta.dy, ratio),
      ),
    );
  }

  /// `Ctrl+Alt+K` is a local command: it moves the keyboard off the stage and
  /// into the panel chrome, and the stage says so. Tab is deliberately not used
  /// for this — while control is on, Tab belongs to the remote, which is what a
  /// remote desktop has to do.
  bool _isPanelChord(KeyEvent event) {
    if (event is! KeyDownEvent) return false;
    if (event.logicalKey != LogicalKeyboardKey.keyK) return false;
    final keyboard = HardwareKeyboard.instance;
    return keyboard.isControlPressed && keyboard.isAltPressed;
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (_isPanelChord(event) && _keyboard?.hasPanel == true) {
      _keyboard!.toPanel();
      return KeyEventResult.handled;
    }
    // Raw keys only for shortcuts and functional keys; everything else is left
    // to the platform text input, whose committed text is sent from
    // [_onEditorValue]. Sending both would type every character twice.
    if (_router.route(event) != KeyPath.raw) return KeyEventResult.ignored;
    final payload = switch (event) {
      KeyDownEvent() || KeyRepeatEvent() => keyEvent(event.physicalKey, down: true),
      KeyUpEvent() => keyEvent(event.physicalKey, down: false),
      _ => null,
    };
    if (payload == null) return KeyEventResult.ignored;
    // Not sent means the remote is not taking input, so the local shortcut
    // keeps working instead of being swallowed for nothing.
    return widget.model.sendInput(payload) ? KeyEventResult.handled : KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final model = widget.model;
    final aspect = widget.width > 0 && widget.height > 0 ? widget.width / widget.height : 16 / 9;
    final blocked = model.inputBlockedReason;
    _blocked = blocked;
    return Center(
      child: AspectRatio(
        aspectRatio: aspect,
        child: LayoutBuilder(
          builder: (context, constraints) {
            _viewport = constraints.biggest;
            return Focus(
              focusNode: _focus,
              onKeyEvent: _onKey,
              child: MouseRegion(
                cursor: blocked == null ? SystemMouseCursors.none : SystemMouseCursors.basic,
                child: Listener(
                  onPointerMove: _onPointerMove,
                  onPointerHover: _onPointerHover,
                  onPointerDown: _onPointerDown,
                  onPointerUp: _onPointerUp,
                  onPointerSignal: _onPointerSignal,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: _focused && blocked == null
                            ? FrekColors.accent.withValues(alpha: 0.75)
                            : FrekColors.accent.withValues(alpha: 0.35),
                        width: _focused && blocked == null ? 1.6 : 1,
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.45),
                          blurRadius: 18,
                          spreadRadius: 2,
                        ),
                      ],
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          Texture(textureId: widget.textureId),
                          if (model.switchingStream) const _SwitchingStreamBanner(),
                          Positioned(
                            left: 10,
                            bottom: 10,
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: FrekColors.ink.withValues(alpha: 0.7),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Dot(color: FrekColors.accent, size: 6),
                                    const SizedBox(width: 6),
                                    Text(
                                      'VideoToolbox · NV12 · ${widget.width}x${widget.height}',
                                      style: monoStyle.copyWith(
                                        fontSize: 10,
                                        color: FrekColors.text,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                          Positioned(
                            right: 10,
                            top: 10,
                            child: _InputHint(
                              focused: _focused,
                              blocked: blocked,
                              // Exactly when the panel took the keyboard; the
                              // model flag is set by the handoff, not guessed.
                              keyboardElsewhere: !_focused && model.keyboardOnStage == false,
                            ),
                          ),
                          if (blocked == null) _textSurface(),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  /// The platform's text input, invisible but real: this is what makes dead
  /// keys, Turkish diacritics and CJK composition work, because the OS composes
  /// into it and the committed text is what gets forwarded. It is only mounted
  /// while the remote accepts input, so with control off the local window keeps
  /// its own keys.
  Widget _textSurface() {
    return Positioned.fill(
      child: IgnorePointer(
        child: Opacity(
          opacity: 0,
          child: TextField(
            key: remoteTextSurfaceKey,
            controller: _editor,
            focusNode: _editorFocus,
            maxLines: 1,
            autocorrect: false,
            enableSuggestions: false,
            enableIMEPersonalizedLearning: false,
            keyboardType: TextInputType.text,
            textInputAction: TextInputAction.none,
            // The stage is the field: a click anywhere in it must not count as
            // a tap outside an editor and drop the keyboard again.
            onTapOutside: (_) {},
            showCursor: false,
            cursorColor: Colors.transparent,
            cursorWidth: 0,
            style: const TextStyle(color: Colors.transparent, fontSize: 1),
            decoration: const InputDecoration.collapsed(hintText: ''),
          ),
        ),
      ),
    );
  }
}

/// Shown while a switch is in flight: the old picture stays on purpose, so the
/// stage says why instead of looking frozen.
class _SwitchingStreamBanner extends StatelessWidget {
  const _SwitchingStreamBanner();

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.topCenter,
      child: Container(
        margin: const EdgeInsets.only(top: 12),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: FrekColors.ink.withValues(alpha: 0.88),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: FrekColors.warning.withValues(alpha: 0.6)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(
              width: 11,
              height: 11,
              child: CircularProgressIndicator(strokeWidth: 1.5, color: FrekColors.warning),
            ),
            const SizedBox(width: 8),
            Text(
              'Ekran değişiyor · son kare korunuyor, yeni akışın anahtar karesi bekleniyor',
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
                color: FrekColors.warning,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Tells the user who owns the keyboard: the remote, or this window.
class _InputHint extends StatelessWidget {
  const _InputHint({
    required this.focused,
    required this.blocked,
    this.keyboardElsewhere = false,
  });

  final bool focused;
  final String? blocked;

  /// The panels hold the keyboard; the stage must not claim it does.
  final bool keyboardElsewhere;

  @override
  Widget build(BuildContext context) {
    // Where the keyboard is matters more than why input is blocked: a user who
    // tabbed into the panel has to be told, even on a view-only session.
    final (icon, text, color) = keyboardElsewhere
        ? (Icons.keyboard_hide, 'Klavye panelde · Esc ile dön', FrekColors.textMuted)
        : blocked != null
        ? (Icons.block, blocked!, FrekColors.warning)
        : focused
        ? (Icons.keyboard, 'Klavye uzakta', FrekColors.accent)
        : (Icons.keyboard_outlined, 'Klavye için tıklayın', FrekColors.textMuted);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: FrekColors.ink.withValues(alpha: 0.78),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withValues(alpha: 0.5)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 11, color: color),
            const SizedBox(width: 5),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 190),
              child: Text(
                text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 10, color: color, fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Identifies the invisible editable surface in tests and in the widget tree.
const Key remoteTextSurfaceKey = ValueKey('frek-remote-text-surface');

/// The last clipboard transfer the agent reported, and how long ago. Muted
/// until there is one: the shell never raises this on its own.
class ClipboardIndicator extends StatefulWidget {
  const ClipboardIndicator({super.key, required this.transfer});

  final ClipboardTransfer? transfer;

  @override
  State<ClipboardIndicator> createState() => _ClipboardIndicatorState();
}

class _ClipboardIndicatorState extends State<ClipboardIndicator> {
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(ClipboardIndicator oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.transfer?.at != widget.transfer?.at) _sync();
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  /// Ticks only while the age is worth showing as a live number.
  void _sync() {
    _ticker?.cancel();
    _ticker = null;
    if (widget.transfer == null) return;
    _ticker = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      setState(() {});
      if (DateTime.now().difference(widget.transfer!.at) > const Duration(minutes: 5)) {
        timer.cancel();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final transfer = widget.transfer;
    if (transfer == null) {
      return const Tooltip(
        message: 'Bu oturumda pano aktarımı olmadı',
        child: Pill(label: 'PANO · —', color: FrekColors.textMuted),
      );
    }
    final sent = transfer.direction == ClipboardDirection.sent;
    final age = _age(transfer.at, DateTime.now());
    final at =
        '${transfer.at.hour.toString().padLeft(2, '0')}:'
        '${transfer.at.minute.toString().padLeft(2, '0')}:'
        '${transfer.at.second.toString().padLeft(2, '0')}';
    return Tooltip(
      message:
          'Son pano aktarımı: ${sent ? 'gönderildi' : 'alındı'} · '
          '${transfer.bytes} bayt · $at (${transfer.role == SessionRole.host ? 'paylaşım' : 'bağlantı'} tarafı)',
      child: Pill(
        label: 'PANO · ${sent ? '↑' : '↓'} $age',
        color: FrekColors.accent,
        leading: Icon(sent ? Icons.north_east : Icons.south_west, size: 10, color: FrekColors.accent),
      ),
    );
  }
}

String _age(DateTime at, DateTime now) {
  final delta = now.difference(at);
  if (delta.inSeconds < 2) return 'şimdi';
  if (delta.inSeconds < 60) return '${delta.inSeconds} sn';
  if (delta.inMinutes < 60) return '${delta.inMinutes} dk';
  return '${at.hour.toString().padLeft(2, '0')}:${at.minute.toString().padLeft(2, '0')}';
}

class _GridPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = FrekColors.line.withValues(alpha: 0.16)
      ..strokeWidth = 1;
    const step = 32.0;
    for (var x = step; x < size.width; x += step) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
    }
    for (var y = step; y < size.height; y += step) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
    }
    final glow = Paint()
      ..shader = RadialGradient(
        colors: [FrekColors.accent.withValues(alpha: 0.06), Colors.transparent],
      ).createShader(Rect.fromCircle(center: size.center(Offset.zero), radius: size.shortestSide * 0.7));
    canvas.drawRect(Offset.zero & size, glow);
  }

  @override
  bool shouldRepaint(covariant _GridPainter oldDelegate) => false;
}
