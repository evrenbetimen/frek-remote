/// The boundary between the UI and whatever runs the Rust session engine.
///
/// Today the engine is the existing `remoti-agent` binary, supervised as a
/// child process and spoken to over its stdio IPC ([StdioAgentTransport]).
/// A mobile shell can implement the same interface on top of FFI later; the
/// model and the widgets above only ever see this interface.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'frames.dart';
import 'protocol.dart';

enum AgentTransportState { stopped, starting, running, restarting, failed }

abstract interface class AgentTransport {
  /// Parsed agent events.
  Stream<UiEvent> get events;

  /// Encoded video access units, in arrival order. A shell that cannot decode
  /// may drain and count them; it must drain so the pipe never fills.
  Stream<VideoFrame> get video;

  /// Human-readable agent log lines (the agent writes them to stderr).
  Stream<String> get logs;

  Stream<AgentTransportState> get states;

  AgentTransportState get currentState;

  Future<void> start();

  /// Queues one command. Delivery is best-effort: when the agent's stdin
  /// backlog exceeds the limit the command is dropped instead of growing
  /// memory, matching the Electron shell.
  void send(Map<String, Object?> command);

  /// Closes the agent's stdin, which is the agent's own shutdown signal, then
  /// escalates to SIGTERM/SIGKILL if it does not exit.
  Future<void> close();
}

/// Resolves the `remoti-agent` binary.
///
/// Order: `FREK_AGENT_PATH`, `REMOTI_AGENT_PATH` (the Electron shell's name),
/// a bundled `<bundle>/Contents/Resources/bin/remoti-agent`, then the repo's
/// `target/release` and `target/debug` builds.
String resolveAgentBinary({
  Map<String, String>? environment,
  String? executablePath,
  String? repoRoot,
}) {
  final env = environment ?? Platform.environment;
  final exe = Platform.isWindows ? 'remoti-agent.exe' : 'remoti-agent';
  for (final key in ['FREK_AGENT_PATH', 'REMOTI_AGENT_PATH']) {
    final fromEnv = env[key];
    if (fromEnv != null && fromEnv.isNotEmpty) return fromEnv;
  }
  final roots = <String>[
    if (executablePath != null)
      // <...>/Contents/MacOS/frek_app -> <...>/Contents/Resources/bin
      File(executablePath).parent.parent.uri.resolve('Resources/bin/$exe').toFilePath(),
    if (repoRoot != null) '$repoRoot/target/release/$exe',
    if (repoRoot != null) '$repoRoot/target/debug/$exe',
  ];
  for (final candidate in roots) {
    if (File(candidate).existsSync()) return candidate;
  }
  if (roots.isNotEmpty) return roots.first;
  throw StateError('remoti-agent not found; set FREK_AGENT_PATH');
}

/// Supervises `remoti-agent ipc` as a child process.
class StdioAgentTransport implements AgentTransport {
  StdioAgentTransport({
    required this.binary,
    this.baseArgs = const [],
    this.environment,
    this.maxRestarts = 5,
    this.restartWindow = const Duration(seconds: 60),
    this.killGrace = const Duration(seconds: 2),
    this.maxStdinBacklogBytes = 1024 * 1024,
  });

  final String binary;

  /// Arguments before the `ipc` mode argument, e.g. `--signaling ws://…`.
  final List<String> baseArgs;
  final Map<String, String>? environment;
  final int maxRestarts;
  final Duration restartWindow;
  final Duration killGrace;
  final int maxStdinBacklogBytes;

  final StreamController<UiEvent> _events = StreamController<UiEvent>.broadcast();
  final StreamController<VideoFrame> _video = StreamController<VideoFrame>.broadcast();
  final StreamController<String> _logs = StreamController<String>.broadcast();
  final StreamController<AgentTransportState> _states =
      StreamController<AgentTransportState>.broadcast();

  Process? _process;
  StreamSubscription<List<int>>? _stdout;
  StreamSubscription<String>? _stderr;
  FrameReader _reader = FrameReader();
  final List<DateTime> _restarts = <DateTime>[];
  bool _closing = false;
  bool _restartPending = false;
  int _pendingBytes = 0;
  Future<void> _writeChain = Future<void>.value();
  AgentTransportState _state = AgentTransportState.stopped;

  @override
  Stream<UiEvent> get events => _events.stream;

  @override
  Stream<VideoFrame> get video => _video.stream;

  @override
  Stream<String> get logs => _logs.stream;

  @override
  Stream<AgentTransportState> get states => _states.stream;

  @override
  AgentTransportState get currentState => _state;

  @override
  Future<void> start() async {
    _closing = false;
    await _spawn();
  }

  Future<void> _spawn() async {
    _setState(AgentTransportState.starting);
    try {
      final process = await Process.start(
        binary,
        [...baseArgs, 'ipc'],
        environment: environment,
        runInShell: false,
      );
      _process = process;
      _reader = FrameReader();
      _stdout = process.stdout.listen(
        (chunk) => _onStdout(Uint8List.fromList(chunk)),
        onError: (Object error) => _log('stdout error: $error'),
        cancelOnError: false,
      );
      _stderr = process.stderr
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter())
          .listen(_log);
      _setState(AgentTransportState.running);
      unawaited(process.exitCode.then((code) => _onExit(code)));
    } on ProcessException catch (error) {
      _log('cannot start $binary: ${error.message}');
      _setState(AgentTransportState.failed);
      _events.add(ErrorEvent(code: 'agent_spawn', message: '$binary: ${error.message}'));
    }
  }

  void _onStdout(Uint8List chunk) {
    final List<AgentFrame> frames;
    try {
      frames = _reader.push(chunk);
    } on FramingException catch (error) {
      // A desynchronised stream cannot be recovered: restart the agent.
      _log('framing error: ${error.message}');
      _events.add(ErrorEvent(code: 'ipc_framing', message: error.message));
      unawaited(_restart('framing'));
      return;
    }
    for (final frame in frames) {
      switch (frame) {
        case JsonFrame(:final json):
          final event = UiEvent.parse(json);
          if (event != null) _events.add(event);
        case VideoFrame():
          _video.add(frame);
      }
    }
  }

  void _onExit(int code) {
    _stdout?.cancel();
    _stderr?.cancel();
    _stdout = null;
    _stderr = null;
    _process = null;
    if (_closing || _state == AgentTransportState.stopped) {
      _setState(AgentTransportState.stopped);
      return;
    }
    _log('agent exited with code $code');
    unawaited(_restart('exit $code'));
  }

  Future<void> _restart(String reason) async {
    if (_closing || _restartPending) return;
    final now = DateTime.now();
    _restarts.removeWhere((t) => now.difference(t) > restartWindow);
    if (_restarts.length >= maxRestarts) {
      _setState(AgentTransportState.failed);
      _events.add(
        ErrorEvent(
          code: 'agent_restart_limit',
          message: 'agent kept crashing ($reason); giving up after $maxRestarts restarts',
        ),
      );
      return;
    }
    _restartPending = true;
    _restarts.add(now);
    _setState(AgentTransportState.restarting);
    final delay = Duration(milliseconds: 500 * (1 << (_restarts.length - 1).clamp(0, 4)));
    _log('restarting agent in ${delay.inMilliseconds} ms ($reason)');
    await _killProcess();
    await Future<void>.delayed(delay);
    _restartPending = false;
    if (!_closing) await _spawn();
  }

  @override
  void send(Map<String, Object?> command) {
    final frame = encodeJsonFrame(command);
    if (_pendingBytes + frame.length > maxStdinBacklogBytes) {
      _log('stdin backlog full; dropped ${command['type']}');
      return;
    }
    _pendingBytes += frame.length;
    final process = _process;
    if (process == null) {
      _pendingBytes -= frame.length;
      // A command sent while the agent is being replaced has no one to take it;
      // say so instead of letting the caller believe it was delivered.
      _log('agent is not running; dropped ${command['type']}');
      return;
    }
    _writeChain = _writeChain.then((_) async {
      try {
        process.stdin.add(frame);
        await process.stdin.flush();
      } on Object catch (error) {
        _log('stdin write failed: $error');
      } finally {
        _pendingBytes -= frame.length;
      }
    });
  }

  @override
  Future<void> close() async {
    _closing = true;
    final process = _process;
    if (process != null) {
      // EOF on stdin is the agent's shutdown contract.
      await process.stdin.close().catchError((Object _) {});
      try {
        await process.exitCode.timeout(killGrace);
      } on TimeoutException {
        process.kill(ProcessSignal.sigterm);
        try {
          await process.exitCode.timeout(killGrace);
        } on TimeoutException {
          process.kill(ProcessSignal.sigkill);
        }
      }
    }
    await _killProcess();
    _setState(AgentTransportState.stopped);
    await Future.wait([
      _events.close(),
      _video.close(),
      _logs.close(),
      _states.close(),
    ]);
  }

  Future<void> _killProcess() async {
    final process = _process;
    if (process == null) return;
    _process = null;
    process.kill(ProcessSignal.sigkill);
  }

  void _log(String line) {
    if (!_logs.isClosed) _logs.add(line);
  }

  void _setState(AgentTransportState state) {
    _state = state;
    if (!_states.isClosed) _states.add(state);
  }
}

/// Creates the transport for a given agent argument list. The model builds one
/// per agent run so changing the signaling server simply respawns the agent.
typedef AgentTransportFactory = AgentTransport Function(List<String> args);
