/// Persisted preferences: the signaling server URL.
///
/// Same file and same rules as the Electron shell
/// (`apps/desktop/electron/settings.ts`) so a shell switch keeps the user's
/// server: `~/Library/Application Support/org.frek.remote/settings.json`.
library;

import 'dart:convert';
import 'dart:io';

const String appSupportFolder = 'org.frek.remote';

/// The built-in default, matching `remoti-agent`'s own `--signaling` default.
const String defaultSignalingUrl = 'wss://signal.frek.org/ws';

Set<String> get _loopbackHosts => const {'localhost', '127.0.0.1', '[::1]', '::1'};

sealed class UrlResult {
  const UrlResult();
}

class UrlOk extends UrlResult {
  const UrlOk(this.url);

  final String url;
}

class UrlError extends UrlResult {
  const UrlError(this.message);

  final String message;
}

/// Turns user input into a signaling URL.
///
/// Accepts bare hosts and http(s) URLs (mapped to ws(s)), defaults the path to
/// `/ws`, and only allows unencrypted `ws://` for a loopback development
/// server. Mirrors the Electron implementation, messages included.
UrlResult normalizeSignalingUrl(String input) {
  final raw = input.trim();
  if (raw.isEmpty) return const UrlError('Sunucu adresi boş olamaz.');
  final looksAbsolute = RegExp(r'^[a-z][a-z0-9+.-]*://', caseSensitive: false).hasMatch(raw);
  final Uri uri;
  try {
    uri = Uri.parse(looksAbsolute ? raw : 'wss://$raw');
  } on FormatException {
    return const UrlError('Geçerli bir adres girin, örneğin wss://signal.frek.org/ws');
  }
  if (uri.host.isEmpty) {
    return const UrlError('Geçerli bir adres girin, örneğin wss://signal.frek.org/ws');
  }
  var scheme = uri.scheme.toLowerCase();
  if (scheme == 'https') scheme = 'wss';
  if (scheme == 'http') scheme = 'ws';
  if (scheme != 'wss' && scheme != 'ws') {
    return const UrlError('Adres wss:// ile başlamalı.');
  }
  if (scheme == 'ws' && !_loopbackHosts.contains(uri.host)) {
    return const UrlError(
      'Şifresiz ws:// yalnızca bu bilgisayardaki bir sunucu için kullanılabilir; wss:// kullanın.',
    );
  }
  if (uri.userInfo.isNotEmpty) {
    return const UrlError('Adres kullanıcı adı veya parola içeremez.');
  }
  final path = uri.path.isEmpty || uri.path == '/' ? '/ws' : uri.path;
  final host = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
  return UrlOk(
    Uri(
      scheme: scheme,
      host: host,
      port: uri.hasPort ? uri.port : null,
      path: path,
      query: uri.hasQuery ? uri.query : null,
    ).toString(),
  );
}

/// Where the signaling URL is kept. The file-backed implementation below is
/// what the app uses; tests and future platforms can supply their own.
abstract interface class SignalingSettings {
  Future<String> loadSignalingUrl();

  Future<void> saveSignalingUrl(String url);
}

/// Local history of peers this device connected to.
abstract interface class PeerHistory {
  Future<List<RecentPeer>> load();

  Future<List<RecentPeer>> record(List<RecentPeer> peers, RecentPeer peer);
}

class SettingsStore implements SignalingSettings {
  SettingsStore({required this.file, this.legacyFile});

  final File file;

  /// The Electron shell pinned `userData` to `.../Application Support/Remoti`,
  /// so an existing user's server lives there. Read it when this shell has no
  /// settings of its own yet; writes always go to [file].
  final File? legacyFile;

  /// `~/Library/Application Support/org.frek.remote/settings.json` on macOS.
  factory SettingsStore.forPlatform({Map<String, String>? environment}) {
    final env = environment ?? Platform.environment;
    final home = env['HOME'] ?? Directory.current.path;
    return SettingsStore(
      file: File('$home/Library/Application Support/$appSupportFolder/settings.json'),
      legacyFile: File('$home/Library/Application Support/Remoti/settings.json'),
    );
  }

  @override
  Future<String> loadSignalingUrl() async {
    final own = await _read(file);
    if (own != null) return own;
    final inherited = legacyFile == null ? null : await _read(legacyFile!);
    if (inherited != null) return inherited;
    return defaultSignalingUrl;
  }

  /// The normalised URL in [source], or `null` when it is missing or invalid.
  Future<String?> _read(File source) async {
    try {
      final parsed = jsonDecode(await source.readAsString());
      if (parsed is! Map<String, Object?>) return null;
      final candidate = parsed['signalingUrl'];
      if (candidate is! String) return null;
      return switch (normalizeSignalingUrl(candidate)) {
        UrlOk(:final url) => url,
        UrlError() => null,
      };
    } on Object {
      // Missing, unreadable or corrupt: treat as unset.
      return null;
    }
  }

  @override
  Future<void> saveSignalingUrl(String url) async {
    await file.parent.create(recursive: true);
    final tmp = File('${file.path}.$pid.tmp');
    await tmp.writeAsString('${const JsonEncoder.withIndent('  ').convert({'signalingUrl': url})}\n');
    await tmp.rename(file.path);
  }
}

/// Recent peers: local history only, never a liveness list (the core has no
/// peer directory yet — see docs/core-api-gaps.md gap 5).
class RecentPeersStore implements PeerHistory {
  RecentPeersStore({required this.file, this.limit = 8});

  final File file;
  final int limit;

  factory RecentPeersStore.forPlatform({Map<String, String>? environment}) {
    final env = environment ?? Platform.environment;
    final home = env['HOME'] ?? Directory.current.path;
    return RecentPeersStore(
      file: File('$home/Library/Application Support/$appSupportFolder/recent-peers.json'),
    );
  }

  @override
  Future<List<RecentPeer>> load() async {
    try {
      final parsed = jsonDecode(await file.readAsString());
      if (parsed is! List<Object?>) return const [];
      return [
        for (final entry in parsed)
          if (entry is Map<String, Object?>) ?RecentPeer.fromJson(entry),
      ].take(limit).toList();
    } on Object {
      return const [];
    }
  }

  @override
  Future<List<RecentPeer>> record(List<RecentPeer> peers, RecentPeer peer) async {
    final next = [peer, ...peers.where((p) => p.deviceId != peer.deviceId)].take(limit).toList();
    await save(next);
    return next;
  }

  Future<void> save(List<RecentPeer> peers) async {
    await file.parent.create(recursive: true);
    final tmp = File('${file.path}.$pid.tmp');
    await tmp.writeAsString(const JsonEncoder.withIndent('  ').convert([
      for (final peer in peers) peer.toJson(),
    ]));
    await tmp.rename(file.path);
  }
}

class RecentPeer {
  const RecentPeer({required this.deviceId, required this.label, required this.lastConnected});

  final String deviceId;
  final String label;
  final DateTime lastConnected;

  static RecentPeer? fromJson(Map<String, Object?> json) {
    final deviceId = json['deviceId'];
    final last = json['lastConnected'];
    if (deviceId is! String || last is! String) return null;
    final parsed = DateTime.tryParse(last);
    if (parsed == null) return null;
    return RecentPeer(
      deviceId: deviceId,
      label: json['label'] is String ? json['label']! as String : deviceId,
      lastConnected: parsed,
    );
  }

  Map<String, Object?> toJson() => {
    'deviceId': deviceId,
    'label': label,
    'lastConnected': lastConnected.toIso8601String(),
  };
}
