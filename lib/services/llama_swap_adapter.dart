/// [AiBackendAdapter] implementation for `llama-swap` (`:8080`), supporting
/// real-time SSE events, upstream `llama-server` Prometheus metrics and slot
/// inspection, streaming OpenAI chat with separated reasoning content, and
/// `sd-server` image generation.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../models.dart';
import '../parsers.dart';
import 'backend_adapter.dart';
import 'local_ai_paths.dart';

/// Incremental token chunk emitted by [LlamaSwapAdapter.streamChat].
class ChatStreamDelta {
  /// Visible response text delta (`choices[0].delta.content`).
  final String contentDelta;

  /// Chain-of-thought reasoning delta (`choices[0].delta.reasoning_content`).
  final String reasoningDelta;

  /// Prompt evaluation throughput in tokens per second when reported.
  final double promptPerSec;

  /// Decode generation throughput in tokens per second when reported.
  final double predictedPerSec;

  /// Cumulative completion tokens generated so far.
  final int completionTokens;

  /// Whether the SSE stream has received its terminal `[DONE]` marker.
  final bool done;

  /// Creates a [ChatStreamDelta].
  const ChatStreamDelta({
    this.contentDelta = '',
    this.reasoningDelta = '',
    this.promptPerSec = 0,
    this.predictedPerSec = 0,
    this.completionTokens = 0,
    this.done = false,
  });
}

/// First-class [AiBackendAdapter] attaching to a detached `llama-swap` server.
class LlamaSwapAdapter extends AiBackendAdapter {
  /// Windowless VBScript launcher used to start `llama-swap` detached.
  static String get hiddenVbs => LocalAiPaths.hiddenVbsLauncher;

  /// PowerShell background startup script invoked by [startService].
  static String get startBgScript => LocalAiPaths.startLlamaSwapScript;

  ServerConfig _config;
  final http.Client _http;
  http.Client? _eventsSseClient;
  http.Client? _logsSseClient;
  bool _disposed = false;

  final _healthCtrl = StreamController<BackendHealth>.broadcast();
  final _loadedCtrl = StreamController<List<String>>.broadcast();
  final _logCtrl = StreamController<LogEntry>.broadcast();
  final _modelsCtrl = StreamController<List<ModelInfo>>.broadcast();
  final _sseEventCtrl = StreamController<String>.broadcast();

  BackendHealth _health = const BackendHealth();
  List<String> _loadedModels = const [];
  List<ModelInfo> _models = const [];
  List<RunningInfo> _running = const [];
  LlamaSwapHostMetrics _hostMetrics = const LlamaSwapHostMetrics();
  LlamaCppInferenceMetrics _inferenceMetrics = const LlamaCppInferenceMetrics();
  List<LlamaSlotInfo> _slots = const [];

  /// Creates a [LlamaSwapAdapter] targeting [config] using an optional HTTP [client].
  LlamaSwapAdapter({ServerConfig config = const ServerConfig(), http.Client? client})
      : _config = config,
        _http = client ?? http.Client();

  @override
  String get id => 'llama-swap';
  @override
  String get displayName => 'llama-swap';
  @override
  String get baseUrl => _config.baseUrl;
  @override
  Set<BackendCapability> get capabilities => const {BackendCapability.llm, BackendCapability.image};
  @override
  String get scheduledTaskName => 'LocalAI-LlamaSwap';

  @override
  Stream<BackendHealth> get healthStream => _healthCtrl.stream;
  @override
  Stream<List<String>> get loadedModelsStream => _loadedCtrl.stream;
  @override
  Stream<LogEntry> get logStream => _logCtrl.stream;

  /// Broadcast stream emitting refreshed [ModelInfo] catalog lists.
  Stream<List<ModelInfo>> get modelsStream => _modelsCtrl.stream;

  /// Broadcast stream emitting raw `type` fields from `/api/events` SSE frames
  /// (used to verify YAML hot-reload completion).
  Stream<String> get sseEventTypeStream => _sseEventCtrl.stream;

  @override
  BackendHealth get currentHealth => _health;
  @override
  List<String> get currentLoadedModels => _loadedModels;

  /// Most recently fetched catalog of configured `llama-swap` models.
  List<ModelInfo> get currentModels => _models;

  /// Most recently observed active model process entries from `/running`.
  List<RunningInfo> get currentRunning => _running;

  /// Most recently parsed host CPU and memory gauges from `/metrics`.
  LlamaSwapHostMetrics get hostMetrics => _hostMetrics;

  /// Most recently parsed `llama-server --metrics` inference snapshot.
  LlamaCppInferenceMetrics get inferenceMetrics => _inferenceMetrics;

  /// Most recently parsed execution slot statuses from `/upstream/<id>/slots`.
  List<LlamaSlotInfo> get slots => _slots;

  /// Replaces the target [ServerConfig] used for subsequent HTTP requests.
  void updateConfig(ServerConfig config) {
    _config = config;
  }

  /// Opens real-time SSE listeners (`/api/events` and `/logs/stream`) and runs
  /// an initial read-only state poll without auto-loading any model.
  void connect() {
    _startEventsSse();
    _startLogsSse();
    pollState();
  }

  /// Polls `/running`, `/v1/models`, host `/metrics`, and active upstream
  /// `llama-server` telemetry in parallel.
  Future<void> pollState() async {
    if (_disposed) return;
    final sw = Stopwatch()..start();
    try {
      final resp = await _http
          .get(Uri.parse('$baseUrl/running'))
          .timeout(const Duration(seconds: 3));
      sw.stop();
      if (resp.statusCode == 200) {
        final running = parseRunningJson(resp.body);
        _running = running;
        final ids = running.map((r) => r.model).where((m) => m.isNotEmpty).toList();
        _loadedModels = ids;
        _updateHealth(BackendHealth(
          online: true,
          version: 'v286',
          detail: ids.isEmpty ? 'Idle (0 loaded)' : ids.join(', '),
          latencyMs: sw.elapsedMilliseconds.toDouble(),
        ));
        if (!_loadedCtrl.isClosed) _loadedCtrl.add(ids);

        // Fetch catalog + host /metrics in parallel
        await Future.wait([
          _fetchModels(running),
          _fetchHostMetrics(),
          _fetchUpstreamLlmTelemetry(ids),
        ]);
      } else {
        _updateHealth(BackendHealth(online: false, detail: 'HTTP ${resp.statusCode}'));
      }
    } catch (e) {
      sw.stop();
      _updateHealth(const BackendHealth(online: false, detail: 'Offline'));
    }
  }

  Future<void> _fetchModels(List<RunningInfo> running) async {
    try {
      final resp = await _http
          .get(Uri.parse('$baseUrl/v1/models'))
          .timeout(const Duration(seconds: 4));
      if (resp.statusCode == 200) {
        _models = parseModelsJson(resp.body, running);
        if (!_modelsCtrl.isClosed) _modelsCtrl.add(_models);
      }
    } catch (_) {}
  }

  Future<void> _fetchHostMetrics() async {
    try {
      final resp = await _http
          .get(Uri.parse('$baseUrl/metrics'))
          .timeout(const Duration(seconds: 3));
      if (resp.statusCode == 200) {
        _hostMetrics = parseLlamaSwapHostMetrics(resp.body);
      }
    } catch (_) {}
  }

  Future<void> _fetchUpstreamLlmTelemetry(List<String> loadedIds) async {
    final llmId = loadedIds.firstWhere(
      (id) => !isLikelyImageModelId(id),
      orElse: () => '',
    );
    if (llmId.isEmpty) {
      _inferenceMetrics = const LlamaCppInferenceMetrics();
      _slots = const [];
      return;
    }
    final enc = urlEncodePath(llmId);
    try {
      final results = await Future.wait([
        _http.get(Uri.parse('$baseUrl/upstream/$enc/metrics')).timeout(const Duration(seconds: 2)),
        _http.get(Uri.parse('$baseUrl/upstream/$enc/slots')).timeout(const Duration(seconds: 2)),
      ]);
      if (results[0].statusCode == 200) {
        _inferenceMetrics = parseLlamaCppMetrics(results[0].body, modelId: llmId);
      }
      if (results[1].statusCode == 200) {
        _slots = parseLlamaSlotsJson(results[1].body);
      }
    } catch (_) {
      // Upstream may still be warming up or unloading.
    }
  }

  /// Queries `GET /upstream/<modelId>/slots` to inspect active inference slots.
  ///
  /// Returns an empty list for image models or unreachable upstreams.
  Future<List<LlamaSlotInfo>> fetchSlots(String modelId) async {
    if (modelId.isEmpty || isLikelyImageModelId(modelId)) return const [];
    try {
      final enc = urlEncodePath(modelId);
      final resp = await _http
          .get(Uri.parse('$baseUrl/upstream/$enc/slots'))
          .timeout(const Duration(seconds: 2));
      if (resp.statusCode == 200) {
        final parsed = parseLlamaSlotsJson(resp.body);
        _slots = parsed;
        return parsed;
      }
    } catch (_) {}
    return const [];
  }

  /// Queries `GET /running` and returns the list of active model identifiers.
  Future<List<String>> fetchRunningModels() async {
    try {
      final resp = await _http
          .get(Uri.parse('$baseUrl/running'))
          .timeout(const Duration(seconds: 3));
      if (resp.statusCode == 200) {
        final running = parseRunningJson(resp.body);
        _running = running;
        final ids = running.map((r) => r.model).where((m) => m.isNotEmpty).toList();
        _loadedModels = ids;
        return ids;
      }
    } catch (_) {}
    return const [];
  }

  @override
  Future<bool> isBusy() async {
    final running = await fetchRunningModels();
    for (final id in running) {
      if (isLikelyImageModelId(id)) continue;
      final slots = await fetchSlots(id);
      if (slots.any((s) => s.isProcessing)) return true;
    }
    return false;
  }

  @override
  Future<void> unloadAll() async {
    final resp = await _http
        .post(Uri.parse('$baseUrl/api/models/unload'))
        .timeout(const Duration(seconds: 35));
    if (resp.statusCode >= 400) {
      throw Exception('Unload failed (HTTP ${resp.statusCode}): ${resp.body}');
    }
    _inferenceMetrics = const LlamaCppInferenceMetrics();
    _slots = const [];
    await pollState();
  }

  /// Warms [modelId] on `llama-swap` by hitting its upstream proxy endpoint and
  /// refreshes server state once ready.
  Future<void> loadModel(String modelId) async {
    final enc = urlEncodePath(modelId);
    final resp = await _http
        .get(Uri.parse('$baseUrl/upstream/$enc/?_=${DateTime.now().millisecondsSinceEpoch}'))
        .timeout(const Duration(seconds: 180));
    if (resp.statusCode >= 500) {
      throw Exception('Failed to load $modelId (HTTP ${resp.statusCode})');
    }
    await pollState();
  }

  /// Streams OpenAI `/v1/chat/completions` deltas for [model] and [messages],
  /// separating `reasoning_content` from visible `content`.
  ///
  /// Pass a caller-owned [cancelClient] and close it to abort generation mid-stream.
  Stream<ChatStreamDelta> streamChat({
    required String model,
    required List<Map<String, String>> messages,
    http.Client? cancelClient,
  }) async* {
    final client = cancelClient ?? http.Client();
    final ownsClient = cancelClient == null;
    try {
      final req = http.Request('POST', Uri.parse('$baseUrl/v1/chat/completions'));
      req.headers['Content-Type'] = 'application/json';
      req.headers['Accept'] = 'text/event-stream';
      req.body = jsonEncode({
        'model': model,
        'messages': messages,
        'stream': true,
      });

      final resp = await client.send(req).timeout(const Duration(seconds: 300));
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        final body = await resp.stream.bytesToString();
        throw Exception('Chat failed (HTTP ${resp.statusCode}): $body');
      }

      var promptTps = 0.0;
      var decodeTps = 0.0;
      var tokens = 0;

      final lineStream = resp.stream.transform(utf8.decoder).transform(const LineSplitter());
      await for (final line in lineStream) {
        if (!line.startsWith('data:')) continue;
        final data = line.substring(5).trim();
        if (data.isEmpty) continue;
        if (data == '[DONE]') {
          yield ChatStreamDelta(
            promptPerSec: promptTps,
            predictedPerSec: decodeTps,
            completionTokens: tokens,
            done: true,
          );
          break;
        }
        try {
          final parsed = jsonDecode(data) as Map<String, dynamic>;
          final timings = parsed['timings'];
          if (timings is Map<String, dynamic>) {
            if (timings['prompt_per_second'] is num) {
              promptTps = (timings['prompt_per_second'] as num).toDouble();
            }
            if (timings['predicted_per_second'] is num) {
              decodeTps = (timings['predicted_per_second'] as num).toDouble();
            }
            if (timings['predicted_n'] is num) {
              tokens = (timings['predicted_n'] as num).toInt();
            }
          }
          final usage = parsed['usage'];
          if (usage is Map<String, dynamic> && usage['completion_tokens'] is num) {
            tokens = (usage['completion_tokens'] as num).toInt();
          }
          final choices = parsed['choices'];
          if (choices is List && choices.isNotEmpty && choices.first is Map<String, dynamic>) {
            final delta = (choices.first as Map<String, dynamic>)['delta'];
            if (delta is Map<String, dynamic>) {
              final content = delta['content'] is String ? delta['content'] as String : '';
              final reasoning = delta['reasoning_content'] is String
                  ? delta['reasoning_content'] as String
                  : (delta['reasoning'] is String ? delta['reasoning'] as String : '');
              if (content.isNotEmpty || reasoning.isNotEmpty) {
                yield ChatStreamDelta(
                  contentDelta: content,
                  reasoningDelta: reasoning,
                  promptPerSec: promptTps,
                  predictedPerSec: decodeTps,
                  completionTokens: tokens,
                );
              }
            }
          }
        } catch (_) {}
      }
    } finally {
      if (ownsClient) client.close();
    }
  }

  /// Calls `POST /v1/images/generations` routed to `sd-server.exe` via
  /// `llama-swap` and decodes the returned `b64_json` PNG payload.
  Future<List<int>> generateImageViaSdServer({
    required String model,
    required String prompt,
    String size = '1024x1024',
  }) async {
    final resp = await _http
        .post(
          Uri.parse('$baseUrl/v1/images/generations'),
          headers: const {'Content-Type': 'application/json'},
          body: jsonEncode({
            'model': model,
            'prompt': prompt,
            'size': size,
            'n': 1,
            'response_format': 'b64_json',
          }),
        )
        .timeout(const Duration(seconds: 240));
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw Exception('Image generation failed (HTTP ${resp.statusCode}): ${resp.body}');
    }
    final decoded = jsonDecode(resp.body) as Map<String, dynamic>;
    final data = decoded['data'];
    if (data is List && data.isNotEmpty && data.first is Map<String, dynamic>) {
      final b64 = (data.first as Map<String, dynamic>)['b64_json'];
      if (b64 is String && b64.isNotEmpty) {
        return base64Decode(b64);
      }
    }
    throw Exception('sd-server response did not contain b64_json image bytes');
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
    } else {
      await Process.start(
        _config.binary,
        ['--config', _config.configPath, '--listen', _config.listen, '--watch-config'],
        environment: {'LLAMA_CACHE': _config.llamaCache, 'HF_HOME': _config.huggingFaceHome},
        mode: ProcessStartMode.detached,
      );
    }
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      await pollState();
      if (_health.online) return;
    }
  }

  @override
  Future<void> stopService() async {
    if (!Platform.isWindows) return;
    // Only invoked explicitly by user Stop/Restart button — NEVER on app dispose!
    await Process.run('powershell.exe', const [
      '-NoProfile',
      '-Command',
      r"Get-Process -Name 'llama-swap' -ErrorAction SilentlyContinue | Stop-Process -Force",
    ]);
    await pollState();
  }

  void _startEventsSse() {
    Future<void>(() async {
      while (!_disposed) {
        final client = http.Client();
        _eventsSseClient = client;
        try {
          final req = http.Request('GET', Uri.parse('$baseUrl/api/events'));
          req.headers['Accept'] = 'text/event-stream';
          final resp = await client.send(req).timeout(const Duration(seconds: 10));
          if (resp.statusCode == 200) {
            final lines = resp.stream.transform(utf8.decoder).transform(const LineSplitter());
            await for (final line in lines) {
              if (_disposed) break;
              if (!line.startsWith('data:')) continue;
              final payload = line.substring(5).trim();
              if (payload.isEmpty) continue;
              _handleSseEvent(payload);
            }
          }
        } catch (_) {
          // Reconnect quietly after backoff
        } finally {
          client.close();
          if (_eventsSseClient == client) _eventsSseClient = null;
        }
        if (!_disposed) {
          await Future<void>.delayed(const Duration(seconds: 3));
        }
      }
    });
  }

  void _handleSseEvent(String payload) {
    try {
      final obj = jsonDecode(payload);
      if (obj is! Map<String, dynamic>) return;
      final type = obj['type'] is String ? obj['type'] as String : '';
      if (type.isNotEmpty && !_sseEventCtrl.isClosed) {
        _sseEventCtrl.add(type);
      }
      if (type == 'modelStatus' && obj['data'] is List) {
        final list = obj['data'] as List;
        final active = <String>[];
        for (final entry in list.whereType<Map<String, dynamic>>()) {
          final st = entry['state'] is String ? entry['state'] as String : '';
          final id = entry['id'] is String ? entry['id'] as String : '';
          if (id.isNotEmpty && (st == 'ready' || st == 'loading')) {
            active.add(id);
          }
        }
        _loadedModels = active;
        if (!_loadedCtrl.isClosed) _loadedCtrl.add(active);
        pollState();
      } else if (type == 'logData' && obj['data'] is String) {
        for (final l in (obj['data'] as String).split('\n')) {
          if (l.trim().isNotEmpty && !_logCtrl.isClosed) {
            _logCtrl.add(LogEntry(timestamp: DateTime.now(), source: 'llama-swap', line: l));
          }
        }
      }
    } catch (_) {}
  }

  void _startLogsSse() {
    Future<void>(() async {
      // Seed with initial /logs snapshot once
      try {
        final snap = await _http.get(Uri.parse('$baseUrl/logs')).timeout(const Duration(seconds: 3));
        if (snap.statusCode == 200 && !_logCtrl.isClosed) {
          final lines = snap.body.replaceAll('\r\n', '\n').split('\n');
          final tail = lines.length > 150 ? lines.sublist(lines.length - 150) : lines;
          for (final l in tail) {
            if (l.trim().isNotEmpty) {
              _logCtrl.add(LogEntry(timestamp: DateTime.now(), source: 'llama-swap', line: l));
            }
          }
        }
      } catch (_) {}

      while (!_disposed) {
        final client = http.Client();
        _logsSseClient = client;
        try {
          final req = http.Request('GET', Uri.parse('$baseUrl/logs/stream'));
          req.headers['Accept'] = 'text/event-stream';
          final resp = await client.send(req).timeout(const Duration(seconds: 10));
          if (resp.statusCode == 200) {
            final lines = resp.stream.transform(utf8.decoder).transform(const LineSplitter());
            await for (final line in lines) {
              if (_disposed) break;
              final clean = line.startsWith('data:') ? line.substring(5).trim() : line;
              if (clean.isNotEmpty && !_logCtrl.isClosed) {
                _logCtrl.add(LogEntry(timestamp: DateTime.now(), source: 'llama-swap', line: clean));
              }
            }
          }
        } catch (_) {
        } finally {
          client.close();
          if (_logsSseClient == client) _logsSseClient = null;
        }
        if (!_disposed) {
          await Future<void>.delayed(const Duration(seconds: 4));
        }
      }
    });
  }

  void _updateHealth(BackendHealth next) {
    _health = next;
    if (!_healthCtrl.isClosed) _healthCtrl.add(next);
  }

  @override
  void dispose() {
    // Deliberately NEVER kills llama-swap process — only closes HTTP/SSE client handles.
    _disposed = true;
    _eventsSseClient?.close();
    _logsSseClient?.close();
    _http.close();
    _healthCtrl.close();
    _loadedCtrl.close();
    _logCtrl.close();
    _modelsCtrl.close();
    _sseEventCtrl.close();
  }
}
