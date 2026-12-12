/// Side rail: recent peers (local history, not liveness) and the live event log.
library;

import 'package:flutter/material.dart';

import '../../state/app_model.dart';
import '../../state/settings.dart';
import '../app_scope.dart';
import '../theme.dart';
import 'common.dart';

class RecentPeersPanel extends StatelessWidget {
  const RecentPeersPanel({required this.onPick, super.key});

  final ValueChanged<String> onPick;

  @override
  Widget build(BuildContext context) {
    final model = AppScope.of(context);
    return PanelCard(
      title: 'Son cihazlar',
      subtitle: 'Yerel geçmiş; çevrimiçi durum bilgisi değildir.',
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 10),
      expand: true,
      child: model.recentPeers.isEmpty
          ? const Align(
              alignment: Alignment.topLeft,
              child: Text(
                'Henüz bağlantı geçmişi yok.',
                style: TextStyle(fontSize: 12, color: FrekColors.textMuted),
              ),
            )
          : ListView.separated(
              padding: EdgeInsets.zero,
              itemCount: model.recentPeers.length,
              separatorBuilder: (_, _) => const SizedBox(height: 2),
              itemBuilder: (context, index) {
                final peer = model.recentPeers[index];
                return _PeerRow(peer: peer, onTap: () => onPick(peer.deviceId));
              },
            ),
    );
  }
}

class _PeerRow extends StatelessWidget {
  const _PeerRow({required this.peer, required this.onTap});

  final RecentPeer peer;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(6),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 7),
        child: Row(
          children: [
            const Icon(Icons.computer_outlined, size: 15, color: FrekColors.textMuted),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                formatDeviceId(peer.deviceId),
                style: monoStyle.copyWith(fontSize: 12.5),
              ),
            ),
            Text(
              _relative(peer.lastConnected),
              style: const TextStyle(fontSize: 10.5, color: FrekColors.textMuted),
            ),
          ],
        ),
      ),
    );
  }

  static String _relative(DateTime at) {
    final diff = DateTime.now().difference(at);
    if (diff.inMinutes < 1) return 'az önce';
    if (diff.inHours < 1) return '${diff.inMinutes} dk önce';
    if (diff.inDays < 1) return '${diff.inHours} sa önce';
    return '${diff.inDays} gün önce';
  }
}

class ActivityPanel extends StatelessWidget {
  const ActivityPanel({super.key});

  @override
  Widget build(BuildContext context) {
    final model = AppScope.of(context);
    final entries = model.activity.reversed.toList();
    return PanelCard(
      title: 'Olay akışı',
      subtitle: 'Ajanın stdio IPC üzerinden gönderdiği olaylar.',
      padding: const EdgeInsets.fromLTRB(18, 16, 12, 10),
      trailing: Pill(label: '${model.activity.length} olay'),
      expand: true,
      child: ListView.builder(
          padding: const EdgeInsets.only(right: 4),
          itemCount: entries.length,
          itemBuilder: (context, index) {
            final entry = entries[index];
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Dot(color: _color(entry.kind), size: 6),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    _time(entry.at),
                    style: monoStyle.copyWith(fontSize: 10, color: FrekColors.textMuted),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      entry.text,
                      style: TextStyle(fontSize: 11, color: _textColor(entry.kind), height: 1.35),
                    ),
                  ),
                ],
              ),
            );
          },
      ),
    );
  }

  static Color _color(ActivityKind kind) => switch (kind) {
    ActivityKind.good => FrekColors.accent,
    ActivityKind.warn => FrekColors.warning,
    ActivityKind.error => FrekColors.danger,
    ActivityKind.info => FrekColors.textMuted,
  };

  static Color _textColor(ActivityKind kind) => switch (kind) {
    ActivityKind.good => FrekColors.text,
    ActivityKind.warn => FrekColors.warning,
    ActivityKind.error => FrekColors.danger,
    ActivityKind.info => FrekColors.textMuted,
  };

  static String _time(DateTime at) =>
      '${at.hour.toString().padLeft(2, '0')}:${at.minute.toString().padLeft(2, '0')}:${at.second.toString().padLeft(2, '0')}';
}
