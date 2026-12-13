/// File transfer section: one compact row per transfer, the native file picker,
/// cancel, and the receiver's verdict.
///
/// Everything it prints comes from the core's `file` events: a percentage is
/// bytes/total from the core, a speed is the ratio between two of its byte
/// counts, and a refusal is the receiver's own reason.
///
/// The keyboard stays on the stage by default; `Ctrl+Alt+K` (or Tab, when the
/// remote is not taking input) moves it here, Escape gives it back. While the
/// keyboard is on the panel the stage says so and nothing is forwarded as
/// remote key input.
library;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../agent/protocol.dart';
import '../../state/app_model.dart';
import '../app_scope.dart';
import '../theme.dart';
import 'common.dart';

class TransferPanel extends StatefulWidget {
  const TransferPanel({super.key});

  @override
  State<TransferPanel> createState() => _TransferPanelState();
}

class _TransferPanelState extends State<TransferPanel> {
  final FocusNode _focus = FocusNode(debugLabel: 'frek-transfer-panel');
  StageKeyboard? _keyboard;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _keyboard = StageKeyboardScope.maybeOf(context);
    if (_keyboard != null) _keyboard!.focusPanel = _takeKeyboard;
  }

  @override
  void dispose() {
    if (_keyboard?.focusPanel == _takeKeyboard) _keyboard?.focusPanel = null;
    _focus.dispose();
    super.dispose();
  }

  void _takeKeyboard() {
    _focus.requestFocus();
    AppScope.of(context).setKeyboardOnStage(false);
  }

  /// Escape hands the keyboard back to the stage, where keys reach the remote.
  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.escape) {
      _keyboard?.toStage();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Future<void> _pickAndSend(BuildContext context, AppModel model) async {
    final file = await openFile(confirmButtonText: 'Gönder');
    if (file == null) return;
    final problem = model.sendFile(file.path);
    if (problem != null && context.mounted) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(problem), duration: const Duration(seconds: 3)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final model = AppScope.of(context);
    final transfers = model.transfers.reversed.toList(growable: false);
    if (model.fileSession == null && transfers.isEmpty) return const SizedBox.shrink();
    final blocked = model.fileBlockedReason;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 10, 10, 12),
      decoration: BoxDecoration(
        color: FrekColors.slate,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: FrekColors.line.withValues(alpha: 0.5)),
      ),
      child: Focus(
        focusNode: _focus,
        onKeyEvent: _onKey,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                const Icon(Icons.swap_vert, size: 15, color: FrekColors.textMuted),
                const SizedBox(width: 8),
                const Text(
                  'Dosya aktarımı',
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
                ),
                if (model.activeTransfers > 0) ...[
                  const SizedBox(width: 8),
                  Pill(label: '${model.activeTransfers} sürüyor', color: FrekColors.accent),
                ],
                const Spacer(),
                if (blocked == null)
                  TextButton.icon(
                    onPressed: () => _pickAndSend(context, model),
                    icon: const Icon(Icons.upload_file, size: 15),
                    label: const Text('Dosya gönder'),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      foregroundColor: FrekColors.accent,
                    ),
                  ),
              ],
            ),
            if (blocked != null)
              Padding(
                padding: const EdgeInsets.only(top: 2, right: 4),
                child: Text(
                  blocked,
                  style: const TextStyle(fontSize: 11, color: FrekColors.warning, height: 1.35),
                ),
              )
            else
              Padding(
                padding: const EdgeInsets.only(top: 2, right: 4),
                child: Text(
                  'Alınan dosyalar: ${AppModel.receiveDirLabel}',
                  style: const TextStyle(fontSize: 10.5, color: FrekColors.textMuted),
                ),
              ),
            if (transfers.isNotEmpty) ...[
              const SizedBox(height: 8),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 116),
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final transfer in transfers) _TransferRow(transfer: transfer),
                    ],
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _TransferRow extends StatelessWidget {
  const _TransferRow({required this.transfer});

  final FileTransfer transfer;

  @override
  Widget build(BuildContext context) {
    final sending = transfer.direction == FileDirection.send;
    final status = _statusColor(transfer.state);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8, right: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(
              sending ? Icons.north_east : Icons.south_west,
              size: 13,
              color: status,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        transfer.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: monoStyle.copyWith(fontSize: 11.5),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      _counter(transfer),
                      style: monoStyle.copyWith(
                        fontSize: 10.5,
                        color: FrekColors.textMuted,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                ClipRRect(
                  borderRadius: BorderRadius.circular(999),
                  child: LinearProgressIndicator(
                    // Only a stored file fills the bar. A cancelled or failed
                    // transfer keeps the fraction the core last reported, and
                    // one it never sized stays indeterminate.
                    value: transfer.state == FileState.done ? 1 : transfer.fraction,
                    minHeight: 3,
                    color: status,
                    backgroundColor: FrekColors.ink,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  _status(transfer),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 10.5, color: status, height: 1.3),
                ),
              ],
            ),
          ),
          SizedBox(
            width: 34,
            child: transfer.finished
                ? Icon(_stateIcon(transfer.state), size: 13, color: status)
                : IconButton(
                    tooltip: transfer.cancelRequested ? 'İptal isteniyor…' : 'Aktarımı iptal et',
                    iconSize: 13,
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(minWidth: 22, minHeight: 22),
                    onPressed: transfer.cancelRequested
                        ? null
                        : () => AppScope.of(context).cancelTransfer(transfer.role, transfer.id),
                    icon: Icon(
                      Icons.close,
                      color: transfer.cancelRequested ? FrekColors.textMuted : FrekColors.danger,
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  /// Bytes the core reported, over the size it reported (or `?` when it never
  /// gave one), plus a speed only when bytes are actually moving.
  String _counter(FileTransfer transfer) {
    // Only a completed transfer may be counted as its whole size; one that was
    // refused or cancelled shows where it stopped.
    if (transfer.state == FileState.done) {
      return transfer.total > 0 ? formatBytes(transfer.total) : formatBytes(transfer.bytes);
    }
    final total = transfer.total > 0 ? formatBytes(transfer.total) : '?';
    return '${formatBytes(transfer.bytes)} / $total';
  }

  String _status(FileTransfer transfer) {
    final reason = transfer.reason;
    final suffix = reason == null || reason.isEmpty || reason == cancelledReason
        ? ''
        : ' · $reason';
    return switch (transfer.state) {
      FileState.transferring =>
        '${formatTransferSpeed(transfer.speedBps)}'
            '${transfer.cancelRequested ? ' · iptal isteniyor…' : ''}',
      FileState.done => transfer.direction == FileDirection.send
          ? 'Alıcı kaydetti (onay geldi)'
          : 'Kaydedildi · ${transfer.path ?? AppModel.receiveDirLabel}',
      FileState.cancelled => 'İptal edildi$suffix',
      FileState.rejected => 'Reddedildi$suffix',
      FileState.failed => 'Başarısız$suffix',
    };
  }

  static Color _statusColor(FileState state) => switch (state) {
    FileState.transferring => FrekColors.text,
    FileState.done => FrekColors.accent,
    FileState.cancelled => FrekColors.warning,
    FileState.rejected || FileState.failed => FrekColors.danger,
  };

  static IconData _stateIcon(FileState state) => switch (state) {
    FileState.transferring => Icons.more_horiz,
    FileState.done => Icons.check,
    FileState.cancelled => Icons.block,
    FileState.rejected => Icons.gpp_bad_outlined,
    FileState.failed => Icons.error_outline,
  };
}
