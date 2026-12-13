/// End-to-end proof: the shell's own transport and model, driving the real
/// `remoti-agent` binary and a real signaling service on this machine.
///
/// Run it explicitly (it needs built binaries):
///   cargo build --release -p remoti-core --bin remoti-agent
///   cargo build --release -p remoti-signaling --bin remoti-signaling
///   FREK_E2E=1 flutter test test/real_session_test.dart
///
/// It starts `remoti-signaling`, lets the shell host through the model's own
/// stdio transport, then connects a second real agent as the viewer and asserts
/// the session transitions the UI would render.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:frek_app/src/agent/protocol.dart';
import 'package:frek_app/src/agent/transport.dart';
import 'package:frek_app/src/state/app_model.dart';
import 'package:frek_app/src/state/settings.dart';

Future<void> waitFor(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 60),
  String? because,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${because ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

void main() {
  final env = Platform.environment;
  final repo = env['FREK_REPO'] ?? Directory.current.parent.parent.path;
  final agentBin = '$repo/target/release/remoti-agent';
  final signalingBin = '$repo/target/release/remoti-signaling';
  final enabled =
      env['FREK_E2E'] != null &&
      File(agentBin).existsSync() &&
      File(signalingBin).existsSync();

  late Process signaling;
  late Directory tmp;
  late int httpPort;
  late int stunPort;
  late String wsUrl;

  setUpAll(() async {
    if (!enabled) return;
    tmp = Directory.systemTemp.createTempSync('frek-e2e');
    final base = 21000 + DateTime.now().millisecondsSinceEpoch % 2000;
    httpPort = base;
    stunPort = base + 1;
    wsUrl = 'ws://127.0.0.1:$httpPort/ws';
    signaling = await Process.start(signalingBin, [
      '--listen',
      '127.0.0.1:$httpPort',
      '--stun-listen',
      '127.0.0.1:$stunPort',
      '--relay-url',
      'ws://127.0.0.1:$httpPort/relay',
      '--public-stun',
      '127.0.0.1:$stunPort',
    ]);
    signaling.stderr.listen((_) {});
    // Wait for the HTTP listener to accept.
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (true) {
      try {
        final socket = await Socket.connect('127.0.0.1', httpPort, timeout: const Duration(milliseconds: 200));
        socket.destroy();
        break;
      } on Object {
        if (DateTime.now().isAfter(deadline)) fail('signaling did not start');
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
  });

  tearDownAll(() async {
    if (!enabled) return;
    signaling.kill();
    await signaling.exitCode;
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  test(
    'hosts through the shell transport and a real viewer completes a session',
    () async {
      final model = AppModel(
        transportFactory: (args) => StdioAgentTransport(
          binary: agentBin,
          baseArgs: [...args, '--stun', '127.0.0.1:$stunPort', '--capture', 'synthetic'],
        ),
        settings: SettingsStore(file: File('${tmp.path}/settings.json')),
        peers: RecentPeersStore(file: File('${tmp.path}/peers.json')),
        signalingUrlOverride: wsUrl,
      );
      addTearDown(() async {
        await model.shutdown();
        model.dispose();
      });

      await model.initialize();
      expect(model.agentReady, isTrue, reason: 'agent process should be running');
      await waitFor(() => model.signalingConnected, because: 'signaling connected');

      model.startHosting();
      await waitFor(() => model.host?.password.isNotEmpty ?? false, because: 'host.ready');
      final host = model.host!;
      expect(host.deviceId, matches(RegExp(r'^\d{9}$')));
      expect(host.password, matches(RegExp(r'^[A-Z0-9]{8}$')));

      final viewer = await Process.start(agentBin, [
        '--signaling',
        wsUrl,
        '--stun',
        '127.0.0.1:$stunPort',
        '--ephemeral-identity',
        'connect',
        host.deviceId,
        '--password',
        host.password,
      ]);
      viewer.stderr.listen((_) {});
      addTearDown(() {
        viewer.kill();
      });

      await waitFor(
        () => model.hostSession?.state == SessionState.connected,
        because: 'host session connected',
        timeout: const Duration(seconds: 90),
      );
      expect(model.hostSession?.transport, isNotNull);
      await waitFor(() => model.linkStats.bitrateBps > 0, because: 'link stats from the agent');
      expect(model.linkStats.fps, greaterThan(0));

      final firstPassword = host.password;
      model.rotatePassword();
      await waitFor(
        () => model.host?.password != firstPassword,
        because: 'rotated password',
        timeout: const Duration(seconds: 15),
      );

      model.stopHosting();
      await waitFor(() => model.hostPhase == HostPhase.off, because: 'host stopped');

      // The agent exits when its stdin closes: no orphan process survives.
      await model.shutdown();
      await waitFor(
        () => model.agentState == AgentTransportState.stopped,
        because: 'agent stopped',
        timeout: const Duration(seconds: 10),
      );
    },
    skip: enabled ? null : 'set FREK_E2E=1 with built remoti-agent and remoti-signaling binaries',
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'a live host reports its displays, answers a switch it cannot honour, and moves its clipboard',
    () async {
      final model = AppModel(
        transportFactory: (args) => StdioAgentTransport(
          binary: agentBin,
          baseArgs: [...args, '--stun', '127.0.0.1:$stunPort', '--capture', 'synthetic'],
        ),
        settings: SettingsStore(file: File('${tmp.path}/settings-b.json')),
        peers: RecentPeersStore(file: File('${tmp.path}/peers-b.json')),
        signalingUrlOverride: wsUrl,
      );
      addTearDown(() async {
        await model.shutdown();
        model.dispose();
      });

      await model.initialize();
      await waitFor(() => model.signalingConnected, because: 'signaling connected');
      model.startHosting();
      await waitFor(
        () => model.displays.isNotEmpty,
        because: 'displays event',
        timeout: const Duration(seconds: 30),
      );
      final listed = model.displays
          .map((d) => '${d.id}:${d.name} ${d.width}x${d.height}${d.primary ? ' primary' : ''}')
          .join(', ');
      // ignore: avoid_print
      print('[proof] displays: $listed · selected=${model.selectedDisplayId}');

      await waitFor(() => model.host?.password.isNotEmpty ?? false, because: 'host.ready');
      final host = model.host!;
      final viewer = await Process.start(agentBin, [
        '--signaling',
        wsUrl,
        '--stun',
        '127.0.0.1:$stunPort',
        '--ephemeral-identity',
        'connect',
        host.deviceId,
        '--password',
        host.password,
      ]);
      viewer.stderr.listen((_) {});
      addTearDown(viewer.kill);
      await waitFor(
        () => model.hostSession?.state == SessionState.connected,
        because: 'host session connected',
        timeout: const Duration(seconds: 90),
      );

      // A display id the agent does not have: it must answer with the display it
      // kept, and the shell must say the switch did not happen.
      final before = model.selectedDisplayId;
      model.selectDisplay(999999);
      // ignore: avoid_print
      print(
        '[proof] switch requested: target=999999 '
        'pending=${model.displaySwitch?.targetId} selected=$before',
      );
      await waitFor(
        () => model.displaySwitch == null,
        because: 'the agent answered the switch',
        timeout: const Duration(seconds: 15),
      );
      // ignore: avoid_print
      print(
        '[proof] switch answered: failed=${model.displaySwitchFailed} '
        'selected=${model.selectedDisplayId} note=${model.displaySwitchNote}',
      );
      expect(model.displaySwitchFailed, isTrue);
      expect(model.selectedDisplayId, before);

      // A real copy on this machine: the host's own watcher sends it, and only
      // the agent's event moves the indicator.
      final marker = 'frek clipboard ${DateTime.now().millisecondsSinceEpoch}';
      final copy = await Process.run('bash', ['-c', 'printf %s "\$0" | pbcopy', marker]);
      expect(copy.exitCode, 0);
      await waitFor(
        () => model.lastClipboard != null,
        because: 'clipboard event',
        timeout: const Duration(seconds: 15),
      );
      // ignore: avoid_print
      print(
        '[proof] clipboard: ${model.lastClipboard!.direction.name} '
        '${model.lastClipboard!.bytes} bytes role=${model.lastClipboard!.role.name} '
        'transfers=${model.clipboardTransfers}',
      );
      // Both sides watch one pasteboard on this machine, so a copy can bounce
      // once (sent, then the peer's value received); either way the indicator
      // only ever moves on the agent's own event.
      expect(model.lastClipboard!.bytes, greaterThan(0));
      expect(
        model.lastClipboard!.direction,
        anyOf(ClipboardDirection.sent, ClipboardDirection.received),
      );
      expect(model.clipboardTransfers, greaterThan(0));
    },
    skip: enabled ? null : 'set FREK_E2E=1 with built remoti-agent and remoti-signaling binaries',
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
