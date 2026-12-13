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

/// Host-side codec preference, forwarded to the agent as `--codec`.
///
/// The core also knows AV1, but the shell's decoder upstream leans on hardware
/// H.265/H.264, so only the three the app can honestly offer are listed.
enum StreamCodec { auto, h265, h264 }

extension StreamCodecFlag on StreamCodec {
  /// The value `remoti-agent --codec` accepts.
  String get flag => switch (this) {
    StreamCodec.auto => 'auto',
    StreamCodec.h265 => 'h265',
    StreamCodec.h264 => 'h264',
  };
}

/// A bitrate/frame-rate ceiling for the encoder, forwarded as
/// `--max-bitrate-kbps` and `--max-fps`. The core's own defaults are the
/// "sharp" column, so an untouched install behaves exactly as before.
enum StreamQuality { saver, balanced, sharp }

extension StreamQualityNumbers on StreamQuality {
  int get bitrateKbps => switch (this) {
    StreamQuality.saver => 4000,
    StreamQuality.balanced => 12000,
    StreamQuality.sharp => 20000,
  };

  int get maxFps => switch (this) {
    StreamQuality.saver => 30,
    StreamQuality.balanced => 60,
    StreamQuality.sharp => 60,
  };
}

/// The stream preferences the shell persists and the agent reads at startup.
class StreamPreferences {
  const StreamPreferences({
    this.codec = StreamCodec.auto,
    this.quality = StreamQuality.sharp,
  });

  final StreamCodec codec;
  final StreamQuality quality;

  StreamPreferences copyWith({StreamCodec? codec, StreamQuality? quality}) =>
      StreamPreferences(codec: codec ?? this.codec, quality: quality ?? this.quality);

  /// Exactly the flags the next agent process gets.
  List<String> get agentArgs => [
    '--codec',
    codec.flag,
    '--max-bitrate-kbps',
    '${quality.bitrateKbps}',
    '--max-fps',
    '${quality.maxFps}',
  ];

  Map<String, Object?> toJson() => {'codec': codec.name, 'quality': quality.name};

  static StreamPreferences fromJson(Object? json) {
    if (json is! Map<String, Object?>) return const StreamPreferences();
    return StreamPreferences(
      codec: StreamCodec.values.firstWhere(
        (value) => value.name == json['codec'],
        orElse: () => StreamCodec.auto,
      ),
      quality: StreamQuality.values.firstWhere(
        (value) => value.name == json['quality'],
        orElse: () => StreamQuality.sharp,
      ),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is StreamPreferences && other.codec == codec && other.quality == quality;

  @override
  int get hashCode => Object.hash(codec, quality);
}

/// Where the signaling URL is kept. The file-backed implementation below is
/// what the app uses; tests and future platforms can supply their own.
abstract interface class SignalingSettings {
  Future<String> loadSignalingUrl();

  Future<void> saveSignalingUrl(String url);
}

/// Stream preferences, for a store that can keep more than the server URL.
/// Kept separate so a test double that only cares about the server does not
/// have to grow methods it never uses.
abstract interface class StreamPreferenceSettings {
  Future<StreamPreferences> loadStreamPreferences();

  Future<void> saveStreamPreferences(StreamPreferences preferences);
}

/// Local history of peers this device connected to.
abstract interface class PeerHistory {
  Future<List<RecentPeer>> load();

  Future<List<RecentPeer>> record(List<RecentPeer> peers, RecentPeer peer);
}

class SettingsStore implements SignalingSettings, StreamPreferenceSettings {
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
    // Rewrite the whole file only from what is already in it, so a stream
    // preference saved earlier survives a server change.
    final next = {...await _readMap(file) ?? const <String, Object?>{}, 'signalingUrl': url};
    await _write(next);
  }

  @override
  Future<StreamPreferences> loadStreamPreferences() async {
    final own = await _readMap(file);
    return StreamPreferences.fromJson(own?['stream']);
  }

  @override
  Future<void> saveStreamPreferences(StreamPreferences preferences) async {
    final next = {...await _readMap(file) ?? const <String, Object?>{}, 'stream': preferences.toJson()};
    await _write(next);
  }

  Future<Map<String, Object?>?> _readMap(File source) async {
    try {
      final parsed = jsonDecode(await source.readAsString());
      return parsed is Map<String, Object?> ? parsed : null;
    } on Object {
      return null;
    }
  }

  Future<void> _write(Map<String, Object?> content) async {
    await file.parent.create(recursive: true);
    final tmp = File('${file.path}.$pid.tmp');
    await tmp.writeAsString('${const JsonEncoder.withIndent('  ').convert(content)}\n');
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
