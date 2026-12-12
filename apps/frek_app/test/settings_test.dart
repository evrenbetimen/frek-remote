import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:frek_app/src/state/settings.dart';

void main() {
  group('normalizeSignalingUrl', () {
    test('defaults the scheme to wss and the path to /ws', () {
      expect(
        (normalizeSignalingUrl('signal.frek.org') as UrlOk).url,
        'wss://signal.frek.org/ws',
      );
      expect(
        (normalizeSignalingUrl('https://signal.frek.org') as UrlOk).url,
        'wss://signal.frek.org/ws',
      );
      expect(
        (normalizeSignalingUrl(' wss://signal.frek.org/custom ') as UrlOk).url,
        'wss://signal.frek.org/custom',
      );
    });

    test('allows unencrypted ws only on loopback', () {
      expect((normalizeSignalingUrl('ws://127.0.0.1:8787') as UrlOk).url, 'ws://127.0.0.1:8787/ws');
      expect((normalizeSignalingUrl('http://localhost:8787/ws') as UrlOk).url, 'ws://localhost:8787/ws');
      expect(normalizeSignalingUrl('ws://example.com'), isA<UrlError>());
    });

    test('rejects empty, malformed and credential-bearing input', () {
      expect(normalizeSignalingUrl('   '), isA<UrlError>());
      expect(normalizeSignalingUrl('ftp://signal.frek.org'), isA<UrlError>());
      expect(normalizeSignalingUrl('wss://user:pass@signal.frek.org/ws'), isA<UrlError>());
    });

    test('strips the fragment and keeps the query', () {
      expect(
        (normalizeSignalingUrl('wss://signal.frek.org/ws?x=1#frag') as UrlOk).url,
        'wss://signal.frek.org/ws?x=1',
      );
    });
  });

  group('SettingsStore', () {
    late Directory dir;

    setUp(() => dir = Directory.systemTemp.createTempSync('frek-settings'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('returns the built-in default on first run', () async {
      final store = SettingsStore(file: File('${dir.path}/settings.json'));
      expect(await store.loadSignalingUrl(), defaultSignalingUrl);
    });

    test('round-trips a saved URL', () async {
      final file = File('${dir.path}/settings.json');
      final store = SettingsStore(file: file);
      await store.saveSignalingUrl('ws://127.0.0.1:8787/ws');
      expect(await store.loadSignalingUrl(), 'ws://127.0.0.1:8787/ws');
      final written = jsonDecode(await file.readAsString()) as Map<String, Object?>;
      expect(written['signalingUrl'], 'ws://127.0.0.1:8787/ws');
    });

    test('ignores an invalid stored URL', () async {
      final file = File('${dir.path}/settings.json');
      await file.writeAsString(jsonEncode({'signalingUrl': 'ws://example.com'}));
      expect(await SettingsStore(file: file).loadSignalingUrl(), defaultSignalingUrl);
    });
  });

  group('RecentPeersStore', () {
    late Directory dir;
    late RecentPeersStore store;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('frek-peers');
      store = RecentPeersStore(file: File('${dir.path}/recent-peers.json'), limit: 3);
    });
    tearDown(() => dir.deleteSync(recursive: true));

    test('records most recent first and dedupes', () async {
      var peers = await store.load();
      expect(peers, isEmpty);

      peers = await store.record(
        peers,
        RecentPeer(deviceId: '111111111', label: 'a', lastConnected: DateTime(2026, 1, 1)),
      );
      peers = await store.record(
        peers,
        RecentPeer(deviceId: '222222222', label: 'b', lastConnected: DateTime(2026, 1, 2)),
      );
      peers = await store.record(
        peers,
        RecentPeer(deviceId: '111111111', label: 'a', lastConnected: DateTime(2026, 1, 3)),
      );
      expect(peers.map((p) => p.deviceId), ['111111111', '222222222']);
      expect((await store.load()).first.lastConnected, DateTime(2026, 1, 3));
    });

    test('caps the list at the configured limit', () async {
      var peers = await store.load();
      for (var i = 0; i < 6; i++) {
        peers = await store.record(
          peers,
          RecentPeer(deviceId: '10000000$i', label: 'p$i', lastConnected: DateTime(2026, 1, i + 1)),
        );
      }
      expect(peers, hasLength(3));
      expect(peers.first.deviceId, '100000005');
    });

    test('survives a corrupt history file', () async {
      await File('${dir.path}/recent-peers.json').writeAsString('{not json');
      expect(await store.load(), isEmpty);
    });
  });
}
