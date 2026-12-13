/// Host panel: this machine's identity, its one-time password, permissions and
/// the access on/off control.
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../agent/protocol.dart';
import '../../state/app_model.dart';
import '../app_scope.dart';
import '../theme.dart';
import 'common.dart';

class HostPanel extends StatelessWidget {
  const HostPanel({super.key});

  @override
  Widget build(BuildContext context) {
    final model = AppScope.of(context);
    final host = model.host;
    final hosting = model.hostPhase != HostPhase.off;
    return PanelCard(
      title: 'Bu cihaza erişim',
      subtitle: 'Kimliği ve tek kullanımlık şifreyi paylaştığınız kişi bu ekranı görebilir.',
      trailing: Pill(
        label: switch (model.hostPhase) {
          HostPhase.off => 'Kapalı',
          HostPhase.opening => 'Açılıyor',
          HostPhase.live => 'Açık',
        },
        color: model.hostPhase == HostPhase.live ? FrekColors.accent : FrekColors.textMuted,
        filled: model.hostPhase == HostPhase.live,
        leading: Dot(
          color: model.hostPhase == HostPhase.live ? FrekColors.accent : FrekColors.textMuted,
          size: 6,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          FieldReadout(
            label: 'Kimlik',
            value: formatDeviceId(model.signalingDeviceId ?? host?.deviceId),
            valueStyle: monoStyle.copyWith(fontSize: 22, letterSpacing: 1.5),
            trailing: IconButton(
              tooltip: 'Kimliği kopyala',
              icon: const Icon(Icons.copy_rounded),
              iconSize: 16,
              onPressed: (model.signalingDeviceId ?? host?.deviceId) == null
                  ? null
                  : () => _copy(context, (model.signalingDeviceId ?? host!.deviceId)),
            ),
          ),
          const SizedBox(height: 16),
          FieldReadout(
            label: 'Tek kullanımlık şifre',
            value: host?.password ?? '— — — —',
            valueStyle: monoStyle.copyWith(
              fontSize: 22,
              letterSpacing: 3,
              color: host == null ? FrekColors.textMuted : FrekColors.accent,
            ),
            hint: host == null ? 'Erişim açıldığında şifre üretilir.' : null,
            trailing: IconButton(
              tooltip: 'Yeni şifre',
              icon: const Icon(Icons.casino_outlined),
              iconSize: 16,
              onPressed: model.hosting ? model.rotatePassword : null,
            ),
          ),
          const SizedBox(height: 18),
          SwitchListTile.adaptive(
            value: model.allowControl,
            onChanged: model.hosting ? model.setAllowControl : null,
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: const Text(
              'Uzaktan fare ve klavye kontrolüne izin ver',
              style: TextStyle(fontSize: 12.5),
            ),
            subtitle: Text(
              model.allowControl ? 'Bağlanan kişi bu bilgisayarı yönetebilir.' : 'Yalnızca izleme.',
              style: const TextStyle(fontSize: 11, color: FrekColors.textMuted),
            ),
          ),
          const SizedBox(height: 2),
          SwitchListTile.adaptive(
            // The agent owns this state: the switch shows what it reported and
            // never claims audio the agent has not confirmed.
            value: model.audioEnabledFor(SessionRole.host) ?? false,
            onChanged: model.hosting ? model.setHostAudio : null,
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: const Text('Sistem sesini paylaş', style: TextStyle(fontSize: 12.5)),
            subtitle: Text(
              !model.hosting
                  ? 'Erişim açıkken kullanılabilir.'
                  : switch (model.audioEnabledFor(SessionRole.host)) {
                      true =>
                        model.audioCapturingFor(SessionRole.host)
                            ? 'Ses gönderiliyor (ajan doğruladı).'
                            : 'Ses açık; yakalama bekleniyor.',
                      false =>
                        'Ses akışı yok${model.audioReasonFor(SessionRole.host) != null ? ' · ${model.audioReasonFor(SessionRole.host)}' : ''}',
                      null => 'Ajan ses durumunu bildirmedi.',
                    },
              style: const TextStyle(fontSize: 11, color: FrekColors.textMuted),
            ),
          ),
          const SizedBox(height: 2),
          Text(
            'Ses yakalama ScreenCaptureKit ister (macOS 12.3+). Windows\'ta sistem sesi '
            'yakalama henüz yazılmadı, o yüzden ses orada kapalı görünür.',
            style: const TextStyle(fontSize: 10.5, color: FrekColors.textMuted, height: 1.35),
          ),
          const SizedBox(height: 16),
          _DisplayPicker(model: model),
          const SizedBox(height: 16),
          _ClipboardNote(model: model),
          const SizedBox(height: 6),
          if (model.hostOpeningFailure != HostOpeningFailure.none) ...[
            _HostOpeningBanner(model: model),
            const SizedBox(height: 12),
          ],
          if (model.capturePermissionLost) ...[
            _CaptureLostBanner(model: model),
            const SizedBox(height: 12),
          ],
          _PermissionsCard(model: model),
          const SizedBox(height: 16),
          SizedBox(
            width: double.infinity,
            child: hosting
                ? OutlinedButton.icon(
                    onPressed: model.agentReady ? model.stopHosting : null,
                    icon: const Icon(Icons.stop_circle_outlined, size: 16),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: FrekColors.danger,
                      side: const BorderSide(color: FrekColors.danger),
                    ),
                    label: const Text('Erişimi kapat'),
                  )
                : FilledButton.icon(
                    onPressed: model.agentReady ? model.startHosting : null,
                    icon: const Icon(Icons.play_arrow_rounded, size: 18),
                    label: const Text('Erişime aç'),
                  ),
          ),
          if (model.hostSession case final session?) ...[
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: FrekColors.ink,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: session.state == SessionState.connected
                      ? FrekColors.accent.withValues(alpha: 0.4)
                      : FrekColors.line,
                ),
              ),
              child: Row(
                children: [
                  Dot(
                    color: session.state == SessionState.connected
                        ? FrekColors.accent
                        : FrekColors.warning,
                    size: 7,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '${_stateLabel(session.state)}: ${formatDeviceId(session.peer)}',
                      style: monoStyle.copyWith(fontSize: 12),
                    ),
                  ),
                  if (session.transport != null)
                    Pill(
                      label: session.transport == LinkKind.quic ? 'P2P QUIC' : 'Relay (TCP)',
                      color: FrekColors.accent,
                    ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  static String _stateLabel(SessionState state) => switch (state) {
    SessionState.connecting => 'Bağlanıyor',
    SessionState.connected => 'Bağlı',
    SessionState.reconnecting => 'Yeniden bağlanıyor',
    SessionState.ended => 'Bitti',
  };

  static void _copy(BuildContext context, String value) {
    Clipboard.setData(ClipboardData(text: value));
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text('Kopyalandı: $value'), duration: const Duration(seconds: 2)),
      );
  }
}

/// The host's own display list, straight from the agent's `displays` event, and
/// which one it is capturing. A selection is a request: the list re-announces
/// with the display that actually got opened, and that answer is what paints.
class _DisplayPicker extends StatelessWidget {
  const _DisplayPicker({required this.model});

  final AppModel model;

  @override
  Widget build(BuildContext context) {
    final switching = model.displaySwitch;
    final connected = model.hostSession?.state == SessionState.connected;
    final failed = model.displaySwitchFailed;
    final note =
        model.displaySwitchNote ??
        (connected
            ? 'Değişiklik yeni akışın anahtar karesiyle ekrana yansır; o ana kadar son '
                  'kare korunur.'
            : 'Ekran seçimi için önce bir izleyicinin bağlanması gerekiyor.');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Text(
              'PAYLAŞILAN EKRAN',
              style: TextStyle(
                fontSize: 10.5,
                letterSpacing: 2,
                color: FrekColors.textMuted,
                fontWeight: FontWeight.w600,
              ),
            ),
            const Spacer(),
            if (switching != null) ...[
              const SizedBox(
                width: 11,
                height: 11,
                child: CircularProgressIndicator(strokeWidth: 1.5, color: FrekColors.warning),
              ),
              const SizedBox(width: 6),
              const Text(
                'değiştiriliyor',
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w600,
                  color: FrekColors.warning,
                ),
              ),
            ],
          ],
        ),
        const SizedBox(height: 6),
        if (model.displays.isEmpty)
          const Text(
            'Ajan henüz ekran listesi bildirmedi.',
            style: TextStyle(fontSize: 11.5, color: FrekColors.textMuted),
          )
        else
          for (final display in model.displays)
            _DisplayRow(
              display: display,
              selected: display.id == model.selectedDisplayId,
              onTap: connected && switching == null && display.id != model.selectedDisplayId
                  ? () => model.selectDisplay(display.id)
                  : null,
            ),
        const SizedBox(height: 6),
        Text(
          note,
          style: TextStyle(
            fontSize: 10.5,
            height: 1.35,
            color: failed || switching != null ? FrekColors.warning : FrekColors.textMuted,
          ),
        ),
      ],
    );
  }
}

class _DisplayRow extends StatelessWidget {
  const _DisplayRow({required this.display, required this.selected, this.onTap});

  final RemoteDisplay display;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final color = selected ? FrekColors.accent : FrekColors.textMuted;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 5),
        child: Row(
          children: [
            Icon(
              selected ? Icons.radio_button_checked : Icons.radio_button_unchecked,
              size: 15,
              color: color,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                display.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12.5,
                  color: selected ? FrekColors.text : FrekColors.textMuted,
                ),
              ),
            ),
            Text(
              '${display.width}×${display.height}',
              style: monoStyle.copyWith(fontSize: 11, color: FrekColors.textMuted),
            ),
            if (display.primary) ...[
              const SizedBox(width: 6),
              const Pill(label: 'ana'),
            ],
          ],
        ),
      ),
    );
  }
}

/// What the clipboard moves, and who may push into it.
class _ClipboardNote extends StatelessWidget {
  const _ClipboardNote({required this.model});

  final AppModel model;

  @override
  Widget build(BuildContext context) {
    final last = model.lastClipboard;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Text(
              'PANO',
              style: TextStyle(
                fontSize: 10.5,
                letterSpacing: 2,
                color: FrekColors.textMuted,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(width: 8),
            Text(
              last == null
                  ? 'aktarım yok'
                  : last.direction == ClipboardDirection.sent
                  ? 'son aktarım: buradan gönderildi'
                  : 'son aktarım: buraya alındı',
              style: const TextStyle(fontSize: 11.5, color: FrekColors.textMuted),
            ),
          ],
        ),
        const SizedBox(height: 4),
        const Text(
          'Yalnızca metin, 32 KiB\'a kadar. Bağlanan kişi kontrol iznine sahipse panosundan '
          'buraya metin gönderilir; bu bilgisayarın panosu her iki durumda da ona gider.',
          style: TextStyle(fontSize: 10.5, height: 1.35, color: FrekColors.textMuted),
        ),
      ],
    );
  }
}

/// The two permissions, in the order a new user has to grant them, each with
/// the exact place to grant it, plus a probe that proves capture really works.
class _PermissionsCard extends StatelessWidget {
  const _PermissionsCard({required this.model});

  final AppModel model;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'İZİNLER',
          style: TextStyle(
            fontSize: 10.5,
            letterSpacing: 2,
            color: FrekColors.textMuted,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 6),
        _PermissionStep(
          index: 1,
          label: 'Ekran Kaydı',
          granted: model.screenPermission,
          path: 'Sistem Ayarları › Gizlilik ve Güvenlik › Ekran Kaydı',
          detail: 'Ekran görüntüsü almak için gerekli.',
        ),
        const SizedBox(height: 6),
        _PermissionStep(
          index: 2,
          label: 'Erişilebilirlik',
          granted: model.inputPermission,
          path: 'Sistem Ayarları › Gizlilik ve Güvenlik › Erişilebilirlik',
          detail: 'Fare ve klavye enjeksiyonu için gerekli.',
          // The one step the app cannot do for the user: macOS only grants
          // Accessibility from its own pane, and the app cannot open it.
          manual: true,
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            OutlinedButton.icon(
              onPressed: model.requestPermissions,
              icon: const Icon(Icons.lock_open_outlined, size: 15),
              label: const Text('İzinleri iste'),
            ),
            OutlinedButton.icon(
              onPressed: model.captureProbe == CaptureProbe.running ? null : model.probeCapture,
              icon: const Icon(Icons.filter_center_focus, size: 15),
              label: const Text('Yakalamayı dene'),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          _probeLine(model),
          style: TextStyle(
            fontSize: 10.5,
            height: 1.35,
            color: switch (model.captureProbe) {
              CaptureProbe.ok => FrekColors.accent,
              CaptureProbe.captureBlocked => FrekColors.danger,
              CaptureProbe.inputBlocked || CaptureProbe.unsupported => FrekColors.warning,
              CaptureProbe.idle || CaptureProbe.running => FrekColors.textMuted,
            },
          ),
        ),
      ],
    );
  }

  static String _probeLine(AppModel model) {
    final reason = model.captureProbeReason;
    final suffix = reason == null || reason.isEmpty ? '' : ' · $reason';
    return switch (model.captureProbe) {
      CaptureProbe.idle =>
        'İzinler sistem bayrağından okunur; gerçekten yakalayıp yakalayamadığınızı '
            '"Yakalamayı dene" gösterir.',
      CaptureProbe.running => 'Ekran yakalamayı deniyorum…',
      CaptureProbe.ok => 'Yakalama çalışıyor · ${model.captureProbeWidth}×${model.captureProbeHeight}',
      CaptureProbe.captureBlocked => 'Ekran Kaydı çalışmıyor$suffix',
      CaptureProbe.inputBlocked =>
        'Yakalama çalışıyor · Erişilebilirlik kapalı: fare ve klavye enjekte edilemiyor.',
      CaptureProbe.unsupported =>
        'Bu ajan yakalama testini yanıtlamıyor; yakalama ancak bir izleyici bağlandığında '
            'doğrulanır.',
    };
  }
}

class _PermissionStep extends StatelessWidget {
  const _PermissionStep({
    required this.index,
    required this.label,
    required this.granted,
    required this.path,
    required this.detail,
    this.manual = false,
  });

  final int index;
  final String label;
  final bool granted;
  final String path;
  final String detail;
  final bool manual;

  @override
  Widget build(BuildContext context) {
    final color = granted ? FrekColors.accent : FrekColors.warning;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 16,
          child: Text(
            '$index',
            style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: color),
          ),
        ),
        Icon(granted ? Icons.check_circle : Icons.error_outline, size: 14, color: color),
        const SizedBox(width: 7),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Flexible(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12.5),
                    ),
                  ),
                  const SizedBox(width: 6),
                  if (manual) ...[
                    const Pill(label: 'elle'),
                    const SizedBox(width: 6),
                  ],
                  Expanded(
                    child: Text(
                      granted ? 'açık' : detail,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 11, color: FrekColors.textMuted),
                    ),
                  ),
                ],
              ),
              if (!granted)
                Text(
                  manual
                      ? '$path — uygulama bu bölümü sizin yerinize açamaz; macOS bu izni '
                            'yalnızca siz açtığınızda verir.'
                      : path,
                  style: const TextStyle(fontSize: 10.5, height: 1.35, color: FrekColors.textMuted),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// A host session that ended because capture stopped working: name the
/// permission and offer the retry, instead of "session ended".
/// `Erişim açılıyor…` used to be the last word when the agent was not there to
/// take `host.start`. This says which of the three things happened instead.
class _HostOpeningBanner extends StatelessWidget {
  const _HostOpeningBanner({required this.model});

  final AppModel model;

  @override
  Widget build(BuildContext context) {
    final detail = switch (model.hostOpeningFailure) {
      HostOpeningFailure.agentRestarted =>
        'Ajan tam bu sırada yeniden başladı ve istek kayboldu. Yeniden deneyin.',
      HostOpeningFailure.agentError =>
        'Ajan isteği reddetti: ${model.hostOpeningError ?? 'sebep bildirmedi'}',
      HostOpeningFailure.noAnswer =>
        'Ajan ${AppModel.hostOpeningBudget.inSeconds} saniye içinde yanıt vermedi. '
            'Ajan çalışıyor mu, kontrol edip yeniden deneyin.',
      HostOpeningFailure.none => '',
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: FrekColors.warning.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: FrekColors.warning.withValues(alpha: 0.45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.timer_off_outlined, size: 14, color: FrekColors.warning),
              const SizedBox(width: 6),
              const Expanded(
                child: Text(
                  'Erişim açılamadı',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            detail,
            style: const TextStyle(fontSize: 10.5, height: 1.35, color: FrekColors.textMuted),
          ),
          const SizedBox(height: 6),
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              onPressed: model.agentReady ? model.startHosting : null,
              icon: const Icon(Icons.refresh, size: 14),
              label: const Text('Yeniden dene'),
            ),
          ),
        ],
      ),
    );
  }
}

class _CaptureLostBanner extends StatelessWidget {
  const _CaptureLostBanner({required this.model});

  final AppModel model;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: FrekColors.danger.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: FrekColors.danger.withValues(alpha: 0.45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.screen_share_outlined, size: 14, color: FrekColors.danger),
              const SizedBox(width: 6),
              const Expanded(
                child: Text(
                  'Ekran Kaydı izni geri alınmış görünüyor',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          const Text(
            'Oturum bu yüzden kapandı. Sistem Ayarları › Gizlilik ve Güvenlik › Ekran Kaydı '
            'bölümünde Frek Remote açık olmalı; açtıktan sonra erişime yeniden bağlanın.',
            style: TextStyle(fontSize: 10.5, height: 1.35, color: FrekColors.textMuted),
          ),
          if (model.captureProbeReason case final reason?)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                reason,
                style: monoStyle.copyWith(fontSize: 9.5, color: FrekColors.textMuted),
              ),
            ),
          const SizedBox(height: 6),
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              onPressed: model.agentReady ? model.startHosting : null,
              icon: const Icon(Icons.refresh, size: 14),
              label: const Text('Erişimi yeniden aç'),
            ),
          ),
        ],
      ),
    );
  }
}

