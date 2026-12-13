/// Preferences: the menu-bar presence, launch at login, and the stream
/// preference the next agent process will be told about.
library;

import 'package:flutter/material.dart';

import '../../state/app_model.dart';
import '../../state/menu_bar.dart';
import '../../state/settings.dart';
import '../theme.dart';

Future<void> showPreferencesDialog(BuildContext context, AppModel model) {
  final bridge = MenuBarScope.of(context);
  return showDialog<void>(
    context: context,
    builder: (context) => _PreferencesDialog(model: model, bridge: bridge),
  );
}

class _PreferencesDialog extends StatefulWidget {
  const _PreferencesDialog({required this.model, this.bridge});

  final AppModel model;
  final MenuBarBridge? bridge;

  @override
  State<_PreferencesDialog> createState() => _PreferencesDialogState();
}

class _PreferencesDialogState extends State<_PreferencesDialog> {
  StreamCodec _codec = StreamCodec.auto;
  StreamQuality _quality = StreamQuality.sharp;
  Future<LoginItemState>? _login;
  LoginItemState? _loginNow;
  bool _loginBusy = false;

  @override
  void initState() {
    super.initState();
    _codec = widget.model.streamPreferences.codec;
    _quality = widget.model.streamPreferences.quality;
    // The OS is the source of truth: ask it, do not remember the last click.
    _login = widget.bridge?.loginItemStatus() ?? Future<LoginItemState>.value(_noBridge);
  }

  static const LoginItemState _noBridge = LoginItemState(
    available: false,
    enabled: false,
    detail: 'Menü çubuğu köprüsü bu yapıda yok; açılışta başlatma okunamıyor.',
  );

  @override
  Widget build(BuildContext context) {
    final changed = _codec != widget.model.streamPreferences.codec ||
        _quality != widget.model.streamPreferences.quality;

    return AlertDialog(
      backgroundColor: FrekColors.slate,
      title: const Text('Tercihler', style: TextStyle(fontSize: 16)),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const _SectionLabel('MENÜ ÇUBUĞU'),
              const SizedBox(height: 6),
              const Text(
                'Uygulama menü çubuğunda yaşar: pencereyi kapatmak onu kapatmaz. '
                'Durum noktası erişimi gösterir; sağ tık menüyü açar, sol tık pencereyi getirir.',
                style: TextStyle(fontSize: 11.5, color: FrekColors.textMuted, height: 1.4),
              ),
              const SizedBox(height: 14),
              const _SectionLabel('AÇILIŞTA BAŞLAT'),
              const SizedBox(height: 6),
              _loginRow(),
              const SizedBox(height: 18),
              const _SectionLabel('YAYIN TERCİHİ'),
              const SizedBox(height: 6),
              const Text(
                'Kodek ve bitrate sınırı ajana başlarken verilir: kaydettiğinizde bir sonraki '
                'oturum bu ayarı kullanır, açık oturum kendi anlaşmasıyla devam eder.',
                style: TextStyle(fontSize: 11.5, color: FrekColors.textMuted, height: 1.4),
              ),
              const SizedBox(height: 10),
              _choiceRow<StreamCodec>(
                label: 'Kodek',
                value: _codec,
                values: StreamCodec.values,
                title: _codecTitle,
                onChanged: (value) => setState(() => _codec = value),
              ),
              const SizedBox(height: 8),
              _choiceRow<StreamQuality>(
                label: 'Kalite',
                value: _quality,
                values: StreamQuality.values,
                title: _qualityTitle,
                onChanged: (value) => setState(() => _quality = value),
              ),
              const SizedBox(height: 8),
              Text(
                '${_qualityTitle(_quality)} · en çok ${_quality.bitrateKbps} kbit/s, '
                '${_quality.maxFps} fps. Ajan bu sınırı tavsiye olarak kullanır; bağlantı '
                'izni verdiğinde üstüne çıkmaz.',
                style: monoStyle.copyWith(fontSize: 10, color: FrekColors.textMuted),
              ),
              if (_codec == StreamCodec.h265)
                const Padding(
                  padding: EdgeInsets.only(top: 6),
                  child: Text(
                    'H.265 donanım kodlayıcı ister; yoksa ajan H.264’e düşer ve bunu oturum '
                    'başında bildirir.',
                    style: TextStyle(fontSize: 10.5, color: FrekColors.textMuted, height: 1.35),
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: [
        if (changed && widget.model.agentReady)
          TextButton(
            onPressed: () async {
              await widget.model.setStreamPreferences(
                StreamPreferences(codec: _codec, quality: _quality),
              );
              await widget.model.restartAgent();
              if (context.mounted) Navigator.of(context).pop();
            },
            child: const Text('Kaydet ve şimdi uygula'),
          ),
        TextButton(
          onPressed: () async {
            await widget.model.setStreamPreferences(
              StreamPreferences(codec: _codec, quality: _quality),
            );
            if (context.mounted) Navigator.of(context).pop();
          },
          child: const Text('Kaydet'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Kapat'),
        ),
      ],
    );
  }

  Widget _loginRow() {
    final bridge = widget.bridge;
    return FutureBuilder<LoginItemState>(
      future: _login,
      builder: (context, snapshot) {
        final state = _loginNow ?? snapshot.data;
        if (state == null) {
          // A spinner here would be a promise this dialog cannot keep if the
          // platform never answers; a plain line is honest and settles.
          return const Text(
            'macOS’a soruluyor…',
            style: TextStyle(fontSize: 11.5, color: FrekColors.textMuted),
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Switch(
                  value: state.enabled,
                  onChanged: !state.available || _loginBusy || bridge == null
                      ? null
                      : (value) async {
                          setState(() => _loginBusy = true);
                          final next = await bridge.setLoginItem(value);
                          if (!mounted) return;
                          setState(() {
                            _loginNow = next;
                            _loginBusy = false;
                          });
                        },
                ),
                const SizedBox(width: 8),
                Text(
                  state.available ? 'Oturum açtığınızda başlat' : 'Bu yapıda kullanılamıyor',
                  style: const TextStyle(fontSize: 12.5),
                ),
              ],
            ),
            Text(
              state.detail,
              style: const TextStyle(fontSize: 10.5, color: FrekColors.textMuted, height: 1.35),
            ),
          ],
        );
      },
    );
  }

  Widget _choiceRow<T extends Object>({
    required String label,
    required T value,
    required List<T> values,
    required String Function(T) title,
    required ValueChanged<T> onChanged,
  }) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        SizedBox(
          width: 58,
          child: Text(label, style: const TextStyle(fontSize: 12)),
        ),
        Expanded(
          child: Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final option in values)
                ChoiceChip(
                  label: Text(title(option), style: const TextStyle(fontSize: 11.5)),
                  selected: option == value,
                  onSelected: (_) => onChanged(option),
                  visualDensity: VisualDensity.compact,
                  backgroundColor: FrekColors.ink,
                  selectedColor: FrekColors.accent.withValues(alpha: 0.22),
                ),
            ],
          ),
        ),
      ],
    );
  }

  static String _codecTitle(StreamCodec codec) => switch (codec) {
    StreamCodec.auto => 'Otomatik',
    StreamCodec.h265 => 'H.265',
    StreamCodec.h264 => 'H.264',
  };

  static String _qualityTitle(StreamQuality quality) => switch (quality) {
    StreamQuality.saver => 'Veri tasarrufu',
    StreamQuality.balanced => 'Dengeli',
    StreamQuality.sharp => 'Keskin',
  };
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: const TextStyle(
        fontSize: 9.5,
        letterSpacing: 1.1,
        color: FrekColors.textMuted,
        fontWeight: FontWeight.w600,
      ),
    );
  }
}
