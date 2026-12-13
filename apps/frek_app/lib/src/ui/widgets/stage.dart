/// The remote-framebuffer stage and the session strip under it.
///
/// Decoding is not implemented in this unit, so the stage is deliberately a
/// placeholder: it shows the real stream the agent is delivering (codec,
/// resolution, frame and byte counters) without pretending to paint pixels.
library;

import 'package:flutter/material.dart';

import '../../agent/protocol.dart';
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
        Text(
          'Uzak framebuffer alanı',
          style: TextStyle(
            fontSize: 10.5,
            letterSpacing: 1.6,
            color: FrekColors.textMuted.withValues(alpha: 0.8),
            fontWeight: FontWeight.w600,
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
            ],
          ),
        ],
      ),
    );
  }
}

/// The painted remote screen: a Flutter texture fed by VideoToolbox.
class _RemoteFrame extends StatelessWidget {
  const _RemoteFrame({required this.textureId, required this.width, required this.height});

  final int textureId;
  final int width;
  final int height;

  @override
  Widget build(BuildContext context) {
    final aspect = width > 0 && height > 0 ? width / height : 16 / 9;
    return Center(
      child: AspectRatio(
        aspectRatio: aspect,
        child: DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: FrekColors.accent.withValues(alpha: 0.35)),
            boxShadow: [
              BoxShadow(color: Colors.black.withValues(alpha: 0.45), blurRadius: 18, spreadRadius: 2),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: Stack(
              fit: StackFit.expand,
              children: [
                Texture(textureId: textureId),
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
                            'VideoToolbox · NV12 · ${width}x$height',
                            style: monoStyle.copyWith(fontSize: 10, color: FrekColors.text),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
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
