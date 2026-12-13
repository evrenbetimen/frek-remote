/// The window layout: status bar, host panel, remote stage, connect form and
/// the side rail.
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../state/app_model.dart';
import 'app_scope.dart';
import 'theme.dart';
import 'widgets/common.dart';
import 'widgets/connect_panel.dart';
import 'widgets/host_panel.dart';
import 'widgets/preferences_dialog.dart';
import 'widgets/sidebar.dart';
import 'widgets/stage.dart';
import 'widgets/top_bar.dart';
import 'widgets/transfer_panel.dart';

class ShellScreen extends StatefulWidget {
  const ShellScreen({super.key});

  @override
  State<ShellScreen> createState() => _ShellScreenState();
}

class _ShellScreenState extends State<ShellScreen> {
  final TextEditingController _deviceId = TextEditingController();

  @override
  void dispose() {
    _deviceId.dispose();
    super.dispose();
  }

  Future<void> _openPreferences(AppModel model) => showPreferencesDialog(context, model);

  Future<void> _editServer(AppModel model) async {
    final controller = TextEditingController(text: model.signalingUrl);
    String? error;
    await showDialog<void>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setLocal) => AlertDialog(
          backgroundColor: FrekColors.slate,
          title: const Text('Signaling sunucusu', style: TextStyle(fontSize: 16)),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Ajan bu adrese WebSocket ile bağlanır. Değiştirmek ajanı yeniden başlatır ve '
                  'açık oturumları kapatır.',
                  style: TextStyle(fontSize: 12, color: FrekColors.textMuted, height: 1.4),
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: controller,
                  autofocus: true,
                  style: monoStyle.copyWith(fontSize: 13),
                  decoration: const InputDecoration(hintText: 'wss://signal.frek.org/ws'),
                ),
                if (error != null) ...[
                  const SizedBox(height: 8),
                  Text(error!, style: const TextStyle(color: FrekColors.danger, fontSize: 11.5)),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Vazgeç'),
            ),
            FilledButton(
              onPressed: () async {
                final message = await model.setSignalingUrl(controller.text);
                if (message == null) {
                  if (context.mounted) Navigator.of(context).pop();
                } else {
                  setLocal(() => error = message);
                }
              },
              child: const Text('Kaydet ve yeniden başlat'),
            ),
          ],
        ),
      ),
    );
    controller.dispose();
  }

  void _pickPeer(AppModel model, String deviceId) {
    setState(() => _deviceId.text = deviceId);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text('Kimlik forma yazıldı: $deviceId'), duration: const Duration(seconds: 2)),
      );
  }

  /// Escape anywhere outside the stage hands the keyboard back to it, so a user
  /// who tabbed into the chrome is never stranded there.
  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent || event.logicalKey != LogicalKeyboardKey.escape) {
      return KeyEventResult.ignored;
    }
    if (AppScope.of(context).keyboardOnStage) return KeyEventResult.ignored;
    StageKeyboardScope.maybeOf(context)?.toStage();
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final model = AppScope.of(context);
    final shell = Scaffold(
      body: Column(
        children: [
          TopBar(
            onEditServer: () => _editServer(model),
            onPreferences: () => _openPreferences(model),
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SizedBox(
                    width: 318,
                    child: SingleChildScrollView(
                      child: const HostPanel(),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      children: [
                        const Expanded(child: SessionStage()),
                        const SizedBox(height: 10),
                        const SessionStrip(),
                        const SizedBox(height: 10),
                        const TransferPanel(),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  SizedBox(
                    width: 290,
                    child: Column(
                      children: [
                        ConnectPanel(deviceIdController: _deviceId),
                        const SizedBox(height: 12),
                        SizedBox(
                          height: 188,
                          child: RecentPeersPanel(onPick: (id) => _pickPeer(model, id)),
                        ),
                        const SizedBox(height: 12),
                        const Expanded(child: ActivityPanel()),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          _StatusBar(),
        ],
      ),
    );
    return Focus(onKeyEvent: _onKey, child: shell);
  }
}

class _StatusBar extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final model = AppScope.of(context);
    final lastError = model.errors.isEmpty ? null : model.errors.first;
    return Container(
      height: 30,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      decoration: BoxDecoration(
        color: FrekColors.slate,
        border: Border(top: BorderSide(color: FrekColors.line.withValues(alpha: 0.5))),
      ),
      child: Row(
        children: [
          Dot(
            color: model.agentReady ? FrekColors.accent : FrekColors.warning,
            size: 6,
          ),
          const SizedBox(width: 8),
          Text(
            'remoti-agent ${model.agentReady ? 'çalışıyor' : 'hazır değil'} · stdio IPC',
            style: const TextStyle(fontSize: 11, color: FrekColors.textMuted),
          ),
          const SizedBox(width: 12),
          Text(
            model.signalingUrl,
            style: monoStyle.copyWith(fontSize: 11, color: FrekColors.textMuted),
          ),
          const Spacer(),
          if (lastError != null)
            Tooltip(
              message: '${lastError.code}: ${lastError.message}',
              child: Row(
                children: [
                  const Icon(Icons.error_outline, size: 12, color: FrekColors.danger),
                  const SizedBox(width: 6),
                  Text(
                    '${model.errors.length} hata',
                    style: const TextStyle(fontSize: 11, color: FrekColors.danger),
                  ),
                ],
              ),
            ),
          const SizedBox(width: 12),
          IconButton(
            onPressed: model.restartAgent,
            iconSize: 13,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 20, minHeight: 20),
            tooltip: 'Ajanı yeniden başlat',
            icon: const Icon(Icons.restart_alt, color: FrekColors.textMuted),
          ),
        ],
      ),
    );
  }
}
