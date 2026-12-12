/// Connect form: device id + one-time password, validated before anything is
/// sent to the agent.
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../agent/protocol.dart';
import '../../state/app_model.dart';
import '../app_scope.dart';
import '../theme.dart';
import 'common.dart';

class ConnectPanel extends StatefulWidget {
  const ConnectPanel({required this.deviceIdController, super.key});

  /// Owned by the shell so a recent-peer tap can prefill the form.
  final TextEditingController deviceIdController;

  @override
  State<ConnectPanel> createState() => _ConnectPanelState();
}

class _ConnectPanelState extends State<ConnectPanel> {
  final _formKey = GlobalKey<FormState>();
  final _password = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }

  void _submit(AppModel model) {
    FocusScope.of(context).unfocus();
    if (!(_formKey.currentState?.validate() ?? false)) return;
    final error = model.connect(deviceId: widget.deviceIdController.text, password: _password.text);
    setState(() => _error = error);
    if (error == null) {
      // Never keep the one-time password around longer than needed.
      _password.clear();
    }
  }

  @override
  Widget build(BuildContext context) {
    final model = AppScope.of(context);
    final session = model.viewerSession;
    final connected = session?.isActive ?? false;
    return PanelCard(
      title: 'Uzak cihaza bağlan',
      subtitle: 'Diğer bilgisayarın 9 haneli kimliğini ve tek kullanımlık şifresini girin.',
      trailing: connected
          ? Pill(
              label: switch (session!.state) {
                SessionState.connecting => 'Bağlanıyor',
                SessionState.reconnecting => 'Yeniden',
                _ => 'Bağlı',
              },
              color: session.state == SessionState.connected ? FrekColors.accent : FrekColors.warning,
              filled: true,
              leading: Dot(
                color: session.state == SessionState.connected
                    ? FrekColors.accent
                    : FrekColors.warning,
                size: 6,
              ),
            )
          : null,
      child: Form(
        key: _formKey,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextFormField(
              controller: widget.deviceIdController,
              enabled: !connected,
              style: monoStyle.copyWith(fontSize: 15, letterSpacing: 2),
              keyboardType: TextInputType.number,
              inputFormatters: [
                FilteringTextInputFormatter.allow(RegExp(r'[0-9 ]')),
                LengthLimitingTextInputFormatter(11),
              ],
              decoration: const InputDecoration(hintText: '123 456 789', labelText: 'Kimlik'),
              validator: (value) {
                if (validateDeviceId(value ?? '') == null) {
                  return 'Kimlik 9 haneli olmalı.';
                }
                return null;
              },
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _password,
              enabled: !connected,
              style: monoStyle.copyWith(fontSize: 15, letterSpacing: 3),
              textCapitalization: TextCapitalization.characters,
              inputFormatters: [
                FilteringTextInputFormatter.allow(RegExp(r'[A-Za-z0-9]')),
                LengthLimitingTextInputFormatter(12),
              ],
              decoration: const InputDecoration(hintText: 'ABCD2345', labelText: 'Şifre'),
              validator: (value) =>
                  normalizePassword(value ?? '').isEmpty ? 'Şifre boş olamaz.' : null,
              onFieldSubmitted: (_) => connected ? null : _submit(model),
            ),
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(
                _error!,
                style: const TextStyle(fontSize: 11.5, color: FrekColors.danger),
              ),
            ],
            const SizedBox(height: 14),
            if (connected)
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: model.disconnect,
                  icon: const Icon(Icons.link_off, size: 15),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: FrekColors.danger,
                    side: const BorderSide(color: FrekColors.danger),
                  ),
                  label: const Text('Bağlantıyı kes'),
                ),
              )
            else
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: model.agentReady ? () => _submit(model) : null,
                  icon: const Icon(Icons.login_rounded, size: 17),
                  label: const Text('Bağlan'),
                ),
              ),
            const SizedBox(height: 10),
            Row(
              children: [
                const Icon(Icons.lock_outline, size: 13, color: FrekColors.textMuted),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    'Görüntü uçtan uca şifreli; anahtarlar bu cihazda üretilir.',
                    style: TextStyle(
                      fontSize: 10.5,
                      color: FrekColors.textMuted.withValues(alpha: 0.9),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
