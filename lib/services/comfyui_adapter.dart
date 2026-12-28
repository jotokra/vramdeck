/// [AiBackendAdapter] implementation for ComfyUI (`:8188`), handling system
/// stats polling, workflow queueing, multipart image uploads, WebSocket step
/// progress and binary latent previews, log tailing, and VRAM eviction.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:web_socket_channel/web_socket_channel.dart';

import '../models.dart';
import '../parsers.dart';
import 'backend_adapter.dart';
import 'local_ai_paths.dart';

/// Generated output file reference extracted from ComfyUI `/api/history/<id>`.
class ComfyPromptOutput {
  /// Output filename written by `SaveImage` or `SaveVideo`.
  final String filename;

  /// Relative subdirectory beneath ComfyUI's output folder (e.g. `video`).
  final String subfolder;

  /// ComfyUI output storage category (typically `output` or `temp`).
  final String type;

  /// Creates a [ComfyPromptOutput] descriptor.
  const ComfyPromptOutput({
    required this.filename,
    this.subfolder = '',
    this.type = 'output',
  });
}

/// First-class [AiBackendAdapter] attaching to a detached ComfyUI server.
class ComfyUiAdapter extends AiBackendAdapter {
  /// Windowless VBScript launcher used to start ComfyUI detached.
  static String get hiddenVbs => LocalAiPaths.hiddenVbsLauncher;

  /// PowerShell background startup script invoked by [startService].
  static String get startBgScript => LocalAiPaths.startComfyUiScript;

  /// Primary ComfyUI stdout log file written by the background launcher.
  static String get logFilePath => LocalAiPaths.comfyLogPrimary;

  /// Fallback log file written directly by ComfyUI when launched interactively.
  static String get fallbackLogFilePath => LocalAiPaths.comfyLogFallback;

  ServerConfig _config;
  final http.Client _http;

  /// Random session identifier sent with `/api/prompt` and `/ws?clientId=` so
  /// ComfyUI routes progress and preview frames back to this client.
  final String clientId;
  bool _disposed = false;
  WebSocketChannel? _ws;
  Timer? _logTailTimer;
  int _logFileOffset = 0;
  DateTime? _stepStartTime;
  int _lastStep = 0;

  final _healthCtrl = StreamController<BackendHealth>.broadcast();
  final _loadedCtrl = StreamController<List<String>>.broadcast();
  final _logCtrl = StreamController<LogEntry>.broadcast();
  final _progressCtrl = StreamController<ComfyExecutionProgress>.broadcast();
  final _completedCtrl = StreamController<String>.broadcast();

  BackendHealth _health = const BackendHealth();
  ComfySystemStats _stats = const ComfySystemStats();
  ComfyExecutionProgress _progress = const ComfyExecutionProgress();
  List<String> _loadedModels = const [];

  /// Creates a [ComfyUiAdapter] targeting [config] using an optional HTTP [client].
  ComfyUiAdapter({ServerConfig config = const ServerConfig(), http.Client? client})
      : _config = config,
        _http = client ?? http.Client(),
        clientId = _generateClientId();

  static String _generateClientId() {
    final r = Random.secure();
    final bytes = List<int>.generate(16, (_) => r.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  @override
  String get id => 'comfyui';
  @override
  String get displayName => 'ComfyUI';
  @override
  String get baseUrl => _config.comfyBaseUrl;
  @override
  Set<BackendCapability> get capabilities => const {
        BackendCapability.image,
        BackendCapability.video,
        BackendCapability.audio,
      };
  @override
  String get scheduledTaskName => 'LocalAI-ComfyUI';

  @override
  Stream<BackendHealth> get healthStream => _healthCtrl.stream;
  @override
  Stream<List<String>> get loadedModelsStream => _loadedCtrl.stream;
  @override
  Stream<LogEntry> get logStream => _logCtrl.stream;

  /// Broadcast stream emitting live [ComfyExecutionProgress] snapshots and
  /// decoded binary latent preview frames.
  Stream<ComfyExecutionProgress> get progressStream => _progressCtrl.stream;

  /// Broadcast stream emitting prompt UUIDs as soon as execution finishes.
  Stream<String> get promptCompletedStream => _completedCtrl.stream;

  @override
  BackendHealth get currentHealth => _health;
  @override
  List<String> get currentLoadedModels => _loadedModels;

  /// Most recent [ComfySystemStats] returned by `/api/system_stats`.
  ComfySystemStats get systemStats => _stats;

  /// Most recent [ComfyExecutionProgress] state.
  ComfyExecutionProgress get progress => _progress;

  /// Replaces the target [ServerConfig] used for subsequent requests.
  void updateConfig(ServerConfig config) {
    _config = config;
  }

  /// Connects the auto-reconnecting WebSocket listener, starts log file
  /// tailing, and performs an initial status poll.
  void connect() {
    _connectWebSocket();
    _startLogTail();
    pollState();
  }

  /// Polls `/api/system_stats` and `/api/queue` in parallel and updates cached
  /// health, queue counts, and PyTorch VRAM state.
  Future<ComfySystemStats> pollState() async {
    if (_disposed) return _stats;
    final sw = Stopwatch()..start();
    try {
      final results = await Future.wait([
        _http.get(Uri.parse('$baseUrl/api/system_stats')).timeout(const Duration(seconds: 3)),
        _http.get(Uri.parse('$baseUrl/api/queue')).timeout(const Duration(seconds: 3)),
      ]);
      sw.stop();
      if (results[0].statusCode == 200) {
        final stats = parseComfySystemStatsJson(results[0].body);
        _stats = stats;
        var qRun = 0, qPend = 0;
        if (results[1].statusCode == 200) {
          final q = jsonDecode(results[1].body);
          if (q is Map<String, dynamic>) {
            qRun = q['queue_running'] is List ? (q['queue_running'] as List).length : 0;
            qPend = q['queue_pending'] is List ? (q['queue_pending'] as List).length : 0;
          }
        }
        _progress = ComfyExecutionProgress(
          running: qRun > 0 || _progress.running,
          queueRunningCount: qRun,
          queuePendingCount: qPend,
          activePromptId: _progress.activePromptId,
          activeNode: _progress.activeNode,
          step: qRun > 0 ? _progress.step : 0,
          maxStep: qRun > 0 ? _progress.maxStep : 0,
          iterationsPerSec: qRun > 0 ? _progress.iterationsPerSec : 0,
          previewBytes: _progress.previewBytes,
        );
        if (!_progressCtrl.isClosed) _progressCtrl.add(_progress);

        final loaded = stats.holdsSignificantVram
            ? ['ComfyUI (${stats.torchVramTotalGiB.toStringAsFixed(1)} GiB cached)']
            : const <String>[];
        _loadedModels = loaded;
        if (!_loadedCtrl.isClosed) _loadedCtrl.add(loaded);

        _updateHealth(BackendHealth(
          online: true,
          version: stats.version,
          detail: qRun > 0
              ? 'Running ($qRun active, $qPend queued)'
              : (stats.holdsSignificantVram
                  ? 'VRAM ${stats.torchVramTotalGiB.toStringAsFixed(1)} GiB'
                  : 'Idle'),
          latencyMs: sw.elapsedMilliseconds.toDouble(),
        ));
        return stats;
      }
      _updateHealth(BackendHealth(online: false, detail: 'HTTP ${results[0].statusCode}'));
    } catch (_) {
      sw.stop();
      _stats = const ComfySystemStats(online: false);
      _updateHealth(const BackendHealth(online: false, detail: 'Offline'));
    }
    return _stats;
  }

  @override
  Future<bool> isBusy() async {
    try {
      final resp = await _http.get(Uri.parse('$baseUrl/api/queue')).timeout(const Duration(seconds: 2));
      if (resp.statusCode == 200) {
        final q = jsonDecode(resp.body);
        if (q is Map<String, dynamic> && q['queue_running'] is List) {
          return (q['queue_running'] as List).isNotEmpty;
        }
      }
    } catch (_) {}
    return false;
  }

  @override
  Future<void> unloadAll() async {
    final resp = await _http
        .post(
          Uri.parse('$baseUrl/api/free'),
          headers: const {'Content-Type': 'application/json'},
          body: '{"unload_models": true, "free_memory": true}',
        )
        .timeout(const Duration(seconds: 15));
    if (resp.statusCode >= 400) {
      throw Exception('ComfyUI /api/free failed (HTTP ${resp.statusCode})');
    }
    await pollState();
  }

  /// Requests immediate cancellation of the currently running ComfyUI workflow
  /// via `POST /api/interrupt`.
  Future<void> interrupt() async {
    await _http.post(Uri.parse('$baseUrl/api/interrupt')).timeout(const Duration(seconds: 5));
    await pollState();
  }

  /// Submits a ComfyUI API workflow [promptGraph] via `POST /api/prompt` and
  /// returns the assigned `prompt_id`.
  ///
  /// Throws an [Exception] if ComfyUI rejects the graph with an HTTP error or
  /// omits `prompt_id`.
  Future<String> queuePrompt(Map<String, dynamic> promptGraph) async {
    final resp = await _http
        .post(
          Uri.parse('$baseUrl/api/prompt'),
          headers: const {'Content-Type': 'application/json'},
          body: jsonEncode({'prompt': promptGraph, 'client_id': clientId}),
        )
        .timeout(const Duration(seconds: 15));
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw Exception('ComfyUI /api/prompt rejected (HTTP ${resp.statusCode}): ${resp.body}');
    }
    final decoded = jsonDecode(resp.body) as Map<String, dynamic>;
    final promptId = decoded['prompt_id'];
    if (promptId is! String || promptId.isEmpty) {
      throw Exception('ComfyUI did not return prompt_id: ${resp.body}');
    }
    _progress = ComfyExecutionProgress(
      running: true,
      queueRunningCount: 1,
      activePromptId: promptId,
    );
    if (!_progressCtrl.isClosed) _progressCtrl.add(_progress);
    return promptId;
  }

  /// Uploads a local image [file] to ComfyUI's input directory via multipart
  /// `POST /api/upload/image` and returns the registered input filename.
  Future<String> uploadImage(File file) async {
    final req = http.MultipartRequest('POST', Uri.parse('$baseUrl/api/upload/image'));
    req.fields['overwrite'] = 'true';
    req.files.add(await http.MultipartFile.fromPath('image', file.path));
    final streamed = await req.send().timeout(const Duration(seconds: 30));
    final resp = await http.Response.fromStream(streamed);
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw Exception('Image upload failed (HTTP ${resp.statusCode}): ${resp.body}');
    }
    final decoded = jsonDecode(resp.body) as Map<String, dynamic>;
    final name = decoded['name'];
    if (name is! String || name.isEmpty) {
      throw Exception('Upload succeeded but returned no filename');
    }
    return name;
  }

  /// Polls `/api/history/<promptId>` until execution finishes or [timeout]
  /// expires, returning every generated image, video, or audio output file.
  ///
  /// Throws an [Exception] if ComfyUI records an execution error, or a
  /// [TimeoutException] if [timeout] elapses first.
  Future<List<ComfyPromptOutput>> waitForPromptOutputs(
    String promptId, {
    Duration timeout = const Duration(minutes: 15),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      final resp = await _http
          .get(Uri.parse('$baseUrl/api/history/$promptId'))
          .timeout(const Duration(seconds: 5));
      if (resp.statusCode == 200) {
        final decoded = jsonDecode(resp.body);
        if (decoded is Map<String, dynamic> && decoded[promptId] is Map<String, dynamic>) {
          final entry = decoded[promptId] as Map<String, dynamic>;
          final status = entry['status'];
          if (status is Map<String, dynamic> && status['status_str'] == 'error') {
            throw Exception('ComfyUI execution error: ${jsonEncode(status['messages'] ?? status)}');
          }
          final outputs = entry['outputs'];
          if (outputs is Map<String, dynamic>) {
            final files = <ComfyPromptOutput>[];
            for (final nodeOut in outputs.values.whereType<Map<String, dynamic>>()) {
              for (final key in const ['images', 'videos', 'gifs', 'audio']) {
                final list = nodeOut[key];
                if (list is List) {
                  for (final f in list.whereType<Map<String, dynamic>>()) {
                    final name = f['filename'];
                    if (name is String && name.isNotEmpty) {
                      files.add(ComfyPromptOutput(
                        filename: name,
                        subfolder: f['subfolder'] is String ? f['subfolder'] as String : '',
                        type: f['type'] is String ? f['type'] as String : 'output',
                      ));
                    }
                  }
                }
              }
            }
            if (files.isNotEmpty || (status is Map<String, dynamic> && status['completed'] == true)) {
              return files;
            }
          }
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    throw TimeoutException('ComfyUI prompt $promptId timed out');
  }

  @override
  Future<void> startService() async {
    if (!Platform.isWindows) return;
    if (File(hiddenVbs).existsSync() && File(startBgScript).existsSync()) {
      await Process.start(
        'wscript.exe',
        [hiddenVbs, startBgScript],
        mode: ProcessStartMode.detached,
      );
    }
    for (var i = 0; i < 40; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await pollState();
      if (_health.online) return;
    }
  }

  @override
  Future<void> stopService() async {
    if (!Platform.isWindows) return;
    // Only invoked explicitly by user Stop/Restart — NEVER on app dispose!
    await Process.run('powershell.exe', const [
      '-NoProfile',
      '-Command',
      r'''Get-CimInstance Win32_Process -Filter "Name='python.exe' OR Name='pythonw.exe'" | Where-Object { $_.CommandLine -like '*ComfyUI*main.py*' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }''',
    ]);
    await pollState();
  }

  void _connectWebSocket() {
    Future<void>(() async {
      while (!_disposed) {
        try {
          final uri = Uri.parse('${_config.comfyWsBaseUrl}/ws?clientId=$clientId');
          final ch = WebSocketChannel.connect(uri);
          _ws = ch;
          await for (final event in ch.stream) {
            if (_disposed) break;
            if (event is String) {
              _handleWsText(event);
            } else if (event is List<int>) {
              _handleWsBinary(Uint8List.fromList(event));
            }
          }
        } catch (_) {
          // Reconnect cleanly after backoff
        } finally {
          _ws = null;
        }
        if (!_disposed) {
          await Future<void>.delayed(const Duration(seconds: 3));
        }
      }
    });
  }

  void _handleWsText(String raw) {
    try {
      final msg = jsonDecode(raw);
      if (msg is! Map<String, dynamic>) return;
      final type = msg['type'] is String ? msg['type'] as String : '';
      final data = msg['data'] is Map<String, dynamic> ? msg['data'] as Map<String, dynamic> : const <String, dynamic>{};

      if (type == 'progress') {
        final val = data['value'] is num ? (data['value'] as num).toInt() : 0;
        final max = data['max'] is num ? (data['max'] as num).toInt() : 0;
        var its = _progress.iterationsPerSec;
        final now = DateTime.now();
        if (val <= 1 || _stepStartTime == null) {
          _stepStartTime = now;
          _lastStep = val;
        } else if (val > _lastStep) {
          final dt = now.difference(_stepStartTime!).inMilliseconds / 1000.0;
          if (dt > 0.05) its = (val - _lastStep) / dt;
        }
        _progress = ComfyExecutionProgress(
          running: true,
          queueRunningCount: _progress.queueRunningCount > 0 ? _progress.queueRunningCount : 1,
          queuePendingCount: _progress.queuePendingCount,
          activePromptId: _progress.activePromptId,
          activeNode: data['node']?.toString() ?? _progress.activeNode,
          step: val,
          maxStep: max,
          iterationsPerSec: its,
          previewBytes: _progress.previewBytes,
        );
        if (!_progressCtrl.isClosed) _progressCtrl.add(_progress);
      } else if (type == 'executing') {
        final node = data['node']?.toString();
        final pid = data['prompt_id']?.toString() ?? _progress.activePromptId;
        if (node == null || node.isEmpty) {
          _stepStartTime = null;
          _progress = ComfyExecutionProgress(
            running: false,
            queueRunningCount: 0,
            queuePendingCount: _progress.queuePendingCount,
            previewBytes: _progress.previewBytes,
          );
          if (!_progressCtrl.isClosed) _progressCtrl.add(_progress);
          if (pid.isNotEmpty && !_completedCtrl.isClosed) _completedCtrl.add(pid);
          if (!_logCtrl.isClosed) {
            _logCtrl.add(LogEntry(timestamp: DateTime.now(), source: 'comfyui', line: '[INFO] Prompt $pid finished'));
          }
          pollState();
        } else {
          _progress = ComfyExecutionProgress(
            running: true,
            queueRunningCount: 1,
            queuePendingCount: _progress.queuePendingCount,
            activePromptId: pid,
            activeNode: 'Node #$node',
            step: _progress.step,
            maxStep: _progress.maxStep,
            iterationsPerSec: _progress.iterationsPerSec,
            previewBytes: _progress.previewBytes,
          );
          if (!_progressCtrl.isClosed) _progressCtrl.add(_progress);
        }
      } else if (type == 'execution_start') {
        final pid = data['prompt_id']?.toString() ?? '';
        _stepStartTime = DateTime.now();
        _lastStep = 0;
        if (!_logCtrl.isClosed) {
          _logCtrl.add(LogEntry(timestamp: DateTime.now(), source: 'comfyui', line: '[INFO] Executing prompt $pid'));
        }
      }
    } catch (_) {}
  }

  void _handleWsBinary(Uint8List bytes) {
    // ComfyUI binary preview frame: 4-byte big-endian event type (1 = preview), 4-byte image format, then JPEG/PNG bytes.
    if (bytes.length <= 8) return;
    final view = ByteData.sublistView(bytes);
    final eventType = view.getUint32(0, Endian.big);
    if (eventType == 1) {
      final imageBytes = Uint8List.sublistView(bytes, 8);
      _progress = ComfyExecutionProgress(
        running: _progress.running,
        queueRunningCount: _progress.queueRunningCount,
        queuePendingCount: _progress.queuePendingCount,
        activePromptId: _progress.activePromptId,
        activeNode: _progress.activeNode,
        step: _progress.step,
        maxStep: _progress.maxStep,
        iterationsPerSec: _progress.iterationsPerSec,
        previewBytes: imageBytes,
      );
      if (!_progressCtrl.isClosed) _progressCtrl.add(_progress);
    }
  }

  File _resolveLogFile() {
    final primary = File(logFilePath);
    if (primary.existsSync()) return primary;
    return File(fallbackLogFilePath);
  }

  void _startLogTail() {
    var file = _resolveLogFile();
    if (file.existsSync()) {
      try {
        final len = file.lengthSync();
        final start = len > 16384 ? len - 16384 : 0;
        final raf = file.openSync();
        raf.setPositionSync(start);
        final chunk = raf.readSync(len - start);
        raf.closeSync();
        _logFileOffset = len;
        final text = utf8.decode(chunk, allowMalformed: true);
        for (final l in text.replaceAll('\r\n', '\n').split('\n')) {
          if (l.trim().isNotEmpty && !_logCtrl.isClosed) {
            _logCtrl.add(LogEntry(timestamp: DateTime.now(), source: 'comfyui', line: l));
          }
        }
      } catch (_) {}
    }

    _logTailTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      file = _resolveLogFile();
      if (_disposed || !file.existsSync()) return;
      try {
        final len = file.lengthSync();
        if (len < _logFileOffset) _logFileOffset = 0;
        if (len == _logFileOffset) return;
        final raf = file.openSync();
        raf.setPositionSync(_logFileOffset);
        final chunk = raf.readSync(len - _logFileOffset);
        raf.closeSync();
        _logFileOffset = len;
        final text = utf8.decode(chunk, allowMalformed: true);
        for (final l in text.replaceAll('\r\n', '\n').split('\n')) {
          if (l.trim().isNotEmpty && !_logCtrl.isClosed) {
            _logCtrl.add(LogEntry(timestamp: DateTime.now(), source: 'comfyui', line: l));
          }
        }
      } catch (_) {}
    });
  }

  void _updateHealth(BackendHealth next) {
    _health = next;
    if (!_healthCtrl.isClosed) _healthCtrl.add(next);
  }

  @override
  void dispose() {
    // Deliberately NEVER stops ComfyUI process — only closes client WS/HTTP handles.
    _disposed = true;
    _logTailTimer?.cancel();
    _ws?.sink.close();
    _http.close();
    _healthCtrl.close();
    _loadedCtrl.close();
    _logCtrl.close();
    _progressCtrl.close();
    _completedCtrl.close();
  }
}
