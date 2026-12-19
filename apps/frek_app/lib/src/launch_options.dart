/// Command-line switches used by the dev runner and the session prover.
///
/// `--agent <path>` overrides the agent binary, `--signaling <url>` overrides
/// (without persisting) the server, `--auto-host` / `--auto-connect <id>` drive
/// the UI once signaling is up, `--send-file <path>` offers a file the way the
/// panel's button does once a session is up, `--exit-after <seconds>` closes
/// the app afterwards, and `--frame-trace` writes one JSON line per second
/// about the frame path to stderr. They exist so the shell can be exercised
/// without a mouse; the resulting session and transfer are real ones.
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
    this.decodeFaultAfter,
    this.audio = false,
    this.selectDisplay,
    this.sendFile,
    this.frameTrace = false,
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

  /// Test hook: after this many seconds of a live viewer session, damage one
  /// access unit so the decode-recovery path can be observed end to end.
  final Duration? decodeFaultAfter;

  /// `--audio`: once a session exists, ask the agent for audio exactly as the
  /// panel's switch (host) or the mute button (viewer) does.
  final bool audio;

  /// `--select-display <id>`: once a viewer is connected, ask for that display
  /// exactly as the picker does, so the switch state can be scripted.
  final int? selectDisplay;

  /// `--send-file <path>`: once a session is up, offer that file exactly as the
  /// panel's button does after the file picker resolves.
  final String? sendFile;

  /// `--frame-trace`: write the shell's per-second frame-path line to stderr.
  /// Diagnostic only; it never changes what the shell decodes or presents.
  final bool frameTrace;

  /// Extra arguments for `remoti-agent` (currently just the capture backend).
  List<String> get agentArgs => [if (capture != null) ...['--capture', capture!]];

  static LaunchOptions parse(List<String> args) {
    String? agentPath;
    String? signalingUrl;
    String? autoConnect;
    String? autoPassword;
    String? repoRoot;
    String? capture;
    String? sendFile;
    var autoHost = false;
    var audio = false;
    var frameTrace = false;
    int? selectDisplay;
    Duration? exitAfter;
    Duration? decodeFaultAfter;

    /// The value of a `--flag value` or `--flag=value` option; `i` is advanced
    /// past the value only when it was a separate argument.
    String? readValue(int i, String flag, void Function(int) setNext) {
      final arg = args[i];
      if (arg.startsWith('$flag=')) return arg.substring(flag.length + 1);
      if (i + 1 < args.length) {
        setNext(i + 1);
        return args[i + 1];
      }
      return null;
    }

    for (var i = 0; i < args.length; i++) {
      var next = i;
      String? take(String flag) => readValue(i, flag, (value) => next = value);
      switch (args[i].split('=').first) {
        case '--agent':
          agentPath = take('--agent');
        case '--signaling':
          signalingUrl = take('--signaling');
        case '--repo':
          repoRoot = take('--repo');
        case '--auto-connect':
          autoConnect = take('--auto-connect');
        case '--password':
          autoPassword = take('--password');
        case '--capture':
          capture = take('--capture');
        case '--decode-fault-after':
          decodeFaultAfter = Duration(seconds: int.tryParse(take('--decode-fault-after') ?? '') ?? 0);
        case '--select-display':
          selectDisplay = int.tryParse(take('--select-display') ?? '');
        case '--send-file':
          sendFile = take('--send-file');
        case '--auto-host':
          autoHost = true;
        case '--frame-trace':
          frameTrace = true;
        case '--audio':
          audio = true;
        case '--exit-after':
          exitAfter = Duration(seconds: int.tryParse(take('--exit-after') ?? '') ?? 0);
      }
      i = next;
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
      decodeFaultAfter: decodeFaultAfter,
      audio: audio,
      selectDisplay: selectDisplay,
      sendFile: sendFile,
      frameTrace: frameTrace,
    );
  }
}
