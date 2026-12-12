/// Command-line switches used by the dev runner and the session prover.
///
/// `--agent <path>` overrides the agent binary, `--signaling <url>` overrides
/// (without persisting) the server, `--auto-host` / `--auto-connect <id>` drive
/// the UI once signaling is up, and `--exit-after <seconds>` closes the app
/// afterwards. They exist so the shell can be exercised without a mouse; the
/// resulting session is a real one.
library;

class LaunchOptions {
  const LaunchOptions({
    this.agentPath,
    this.signalingUrl,
    this.autoHost = false,
    this.autoConnect,
    this.autoPassword,
    this.exitAfter,
    this.repoRoot,
    this.capture,
  });

  final String? agentPath;
  final String? signalingUrl;
  final bool autoHost;
  final String? autoConnect;
  final String? autoPassword;
  final Duration? exitAfter;
  final String? repoRoot;

  /// `auto` (real screen) or `synthetic`; forwarded to the agent as `--capture`.
  final String? capture;

  /// Extra arguments for `remoti-agent` (currently just the capture backend).
  List<String> get agentArgs => [if (capture != null) ...['--capture', capture!]];

  static LaunchOptions parse(List<String> args) {
    String? agentPath;
    String? signalingUrl;
    String? autoConnect;
    String? autoPassword;
    String? repoRoot;
    String? capture;
    var autoHost = false;
    Duration? exitAfter;

    String? readValue(int index, String flag) {
      final arg = args[index];
      if (arg.startsWith('$flag=')) return arg.substring(flag.length + 1);
      return index + 1 < args.length ? args[index + 1] : null;
    }

    for (var i = 0; i < args.length; i++) {
      switch (args[i].split('=').first) {
        case '--agent':
          agentPath = readValue(i, '--agent');
          i++;
        case '--signaling':
          signalingUrl = readValue(i, '--signaling');
          i++;
        case '--repo':
          repoRoot = readValue(i, '--repo');
          i++;
        case '--auto-connect':
          autoConnect = readValue(i, '--auto-connect');
          i++;
        case '--password':
          autoPassword = readValue(i, '--password');
          i++;
        case '--capture':
          capture = readValue(i, '--capture');
          i++;
        case '--auto-host':
          autoHost = true;
        case '--exit-after':
          exitAfter = Duration(seconds: int.tryParse(readValue(i, '--exit-after') ?? '') ?? 0);
          i++;
      }
    }
    return LaunchOptions(
      agentPath: agentPath,
      signalingUrl: signalingUrl,
      autoHost: autoHost,
      autoConnect: autoConnect,
      autoPassword: autoPassword,
      exitAfter: exitAfter,
      repoRoot: repoRoot,
      capture: capture,
    );
  }
}
