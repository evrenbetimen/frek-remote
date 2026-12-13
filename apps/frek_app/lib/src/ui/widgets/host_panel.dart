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
          if (model.hostInputUnavailable) ...[
            Text(
              'Erişilebilirlik izni yok: bağlanan kişi fare ve klavye kullanamaz.',
              style: const TextStyle(fontSize: 11, color: FrekColors.warning, height: 1.35),
            ),
            const SizedBox(height: 6),
          ],
          _PermissionRow(
            label: 'Ekran Kaydı',
            granted: model.screenPermission,
            detail: 'Ekran görüntüsü almak için gerekli.',
          ),
          const SizedBox(height: 6),
          _PermissionRow(
            label: 'Erişilebilirlik',
            granted: model.inputPermission,
            detail: 'Fare ve klavye enjeksiyonu için gerekli.',
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              OutlinedButton.icon(
                onPressed: model.requestPermissions,
                icon: const Icon(Icons.lock_open_outlined, size: 15),
                label: const Text('İzinleri iste'),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'İstem her iki izin için de açılır; izin verildiği anda oturum '
                  'yeniden başlatılmadan uygulanır.',
                  style: TextStyle(
                    fontSize: 10.5,
                    height: 1.35,
                    color: FrekColors.textMuted.withValues(alpha: 0.9),
                  ),
                ),
              ),
            ],
          ),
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

class _PermissionRow extends StatelessWidget {
  const _PermissionRow({required this.label, required this.granted, required this.detail});

  final String label;
  final bool granted;
  final String detail;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Icon(
          granted ? Icons.check_circle : Icons.error_outline,
          size: 15,
          color: granted ? FrekColors.accent : FrekColors.warning,
        ),
        const SizedBox(width: 8),
        Text(label, style: const TextStyle(fontSize: 12.5)),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            granted ? 'açık' : detail,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 11, color: FrekColors.textMuted),
          ),
        ),
      ],
    );
  }
}
