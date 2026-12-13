/// Frek Remote — Flutter desktop shell (macOS first).
///
/// The window is a view over [AppModel], which supervises the real
/// `remoti-agent` Rust binary over its stdio IPC. Nothing here invents session
/// state: every badge, counter and log line comes from an agent event.
library;

import 'dart:io';

import 'package:flutter/material.dart';

import 'src/agent/platform_video_decoder.dart';
import 'src/agent/transport.dart';
import 'src/launch_options.dart';
import 'src/state/settings.dart';
import 'src/ui/app.dart';

void main(List<String> argv) {
  WidgetsFlutterBinding.ensureInitialized();
  // The macOS embedder does not forward process arguments to `main`, so the
  // runner passes them through FREK_ARGS (see macos/clt_runner/main.swift).
  final fromEnv = Platform.environment['FREK_ARGS']?.trim() ?? '';
  final options = LaunchOptions.parse([
    ...argv,
    if (fromEnv.isNotEmpty) ...fromEnv.split(' '),
  ]);
  final repoRoot = options.repoRoot ?? _guessRepoRoot();
  final binary =
      options.agentPath ??
      resolveAgentBinary(repoRoot: repoRoot, executablePath: Platform.resolvedExecutable);

  runApp(
    FrekApp(
      options: options,
      settings: SettingsStore.forPlatform(),
      peers: RecentPeersStore.forPlatform(),
      transportFactory: (agentArgs) => StdioAgentTransport(binary: binary, baseArgs: agentArgs),
      decoderFactory: PlatformVideoDecoder.create,
    ),
  );
}

/// Walks up from the executable (or the working directory) to the checkout that
/// holds both `crates/` and `target/`.
String? _guessRepoRoot() {
  bool looksLikeRepo(String path) =>
      Directory('$path/target').existsSync() && Directory('$path/crates').existsSync();

  var dir = File(Platform.resolvedExecutable).parent;
  for (var i = 0; i < 14; i++) {
    if (looksLikeRepo(dir.path)) return dir.path;
    final parent = dir.parent;
    if (parent.path == dir.path) break;
    dir = parent;
  }
  var cwd = Directory.current;
  for (var i = 0; i < 4; i++) {
    if (looksLikeRepo(cwd.path)) return cwd.path;
    final parent = cwd.parent;
    if (parent.path == cwd.path) break;
    cwd = parent;
  }
  return null;
}
