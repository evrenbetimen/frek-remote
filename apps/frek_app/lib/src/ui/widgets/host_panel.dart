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
