/// The top bar: brand mark, name, and the live status pills (signaling,
/// permissions, agent).
library;

import 'package:flutter/material.dart';

import '../../agent/transport.dart';
import '../../app_version.dart';
import '../app_scope.dart';
import '../theme.dart';
import 'common.dart';

class TopBar extends StatelessWidget {
  const TopBar({required this.onEditServer, required this.onPreferences, super.key});

  final VoidCallback onEditServer;
  final VoidCallback onPreferences;

  @override
  Widget build(BuildContext context) {
    final model = AppScope.of(context);
    final agent = switch (model.agentState) {
      AgentTransportState.running => ('Ajan çalışıyor', FrekColors.accent),
      AgentTransportState.starting => ('Ajan başlıyor', FrekColors.warning),
      AgentTransportState.restarting => ('Ajan yeniden başlıyor', FrekColors.warning),
      AgentTransportState.failed => ('Ajan durdu', FrekColors.danger),
      AgentTransportState.stopped => ('Ajan kapalı', FrekColors.textMuted),
    };
    return Container(
      height: 68,
      // Left padding clears the macOS traffic lights (full-size content view).
      padding: const EdgeInsets.only(left: 92, right: 20),
      decoration: BoxDecoration(
        color: FrekColors.slate,
        border: Border(bottom: BorderSide(color: FrekColors.line.withValues(alpha: 0.5))),
      ),
      child: Row(
        children: [
          const BrandMark(),
          const SizedBox(width: 12),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Row(
                children: [
                  const Text(
                    'Frek Remote',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, letterSpacing: -0.2),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    switch (appVersion ?? model.agentVersion) {
                      final version when version.isNotEmpty => 'v$version',
                      _ => 'eşler arası uzak masaüstü',
                    },
                    style: const TextStyle(fontSize: 11.5, color: FrekColors.textMuted),
                  ),
                ],
              ),
              const SizedBox(height: 2),
              Text(
                '${model.signalingUrl} · ${model.agentPlatform.isEmpty ? 'macos' : model.agentPlatform}',
                style: const TextStyle(fontSize: 11, color: FrekColors.textMuted),
              ),
            ],
          ),
          const Spacer(),
          Pill(
            label: agent.$1,
            color: agent.$2,
            filled: true,
            leading: Dot(color: agent.$2, size: 6),
          ),
          const SizedBox(width: 8),
          Pill(
            label: model.signalingConnected ? 'Signaling bağlı' : 'Signaling yok',
            color: model.signalingConnected ? FrekColors.accent : FrekColors.danger,
            leading: Dot(
              color: model.signalingConnected ? FrekColors.accent : FrekColors.danger,
              size: 6,
            ),
          ),
          const SizedBox(width: 8),
          Pill(
            label: 'Ekran ${model.screenPermission ? '✓' : '✕'} · Giriş ${model.inputPermission ? '✓' : '✕'}',
            color: model.screenPermission && model.inputPermission
                ? FrekColors.textMuted
                : FrekColors.warning,
          ),
          const SizedBox(width: 8),
          IconButton(
            onPressed: onPreferences,
            icon: const Icon(Icons.tune, size: 18),
            tooltip: 'Tercihler',
            style: IconButton.styleFrom(
              foregroundColor: FrekColors.textMuted,
              backgroundColor: FrekColors.ink.withValues(alpha: 0.5),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(8),
                side: const BorderSide(color: FrekColors.line),
              ),
            ),
          ),
          const SizedBox(width: 8),
          IconButton(
            onPressed: onEditServer,
            icon: const Icon(Icons.dns_outlined, size: 18),
            tooltip: 'Sunucu ayarları',
            style: IconButton.styleFrom(
              foregroundColor: FrekColors.textMuted,
              backgroundColor: FrekColors.ink.withValues(alpha: 0.5),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(8),
                side: const BorderSide(color: FrekColors.line),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class BrandMark extends StatelessWidget {
  const BrandMark({this.size = 40, super.key});

  final double size;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(size * 0.28),
        gradient: const LinearGradient(
          colors: [FrekColors.slateHigh, FrekColors.ink],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        border: Border.all(color: FrekColors.accent.withValues(alpha: 0.35)),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: EdgeInsets.all(size * 0.12),
        child: Image.asset('assets/frek-icon.png', fit: BoxFit.contain),
      ),
    );
  }
}
