/// Modular backend contract and registry decoupling VramDeck's UI from any
/// single inference server implementation.
library;

import 'dart:async';

/// Modalities supported by a registered [AiBackendAdapter].
enum BackendCapability {
  /// Large language model text and reasoning generation.
  llm,

  /// Still image generation or image-to-image editing.
  image,

  /// Video generation or image-to-video animation.
  video,

  /// Synchronized audio, speech, or music generation.
  audio,
}

/// Point-in-time reachability and status summary for a backend server.
class BackendHealth {
  /// Whether the backend responded to its most recent health probe.
  final bool online;

  /// Server version string reported by the backend, if available.
  final String version;

  /// Short human-readable status note (e.g. loaded model or queue depth).
  final String detail;

  /// Round-trip health check latency in milliseconds.
  final double latencyMs;

  /// Creates a [BackendHealth] record.
  const BackendHealth({
    this.online = false,
    this.version = '',
    this.detail = '',
    this.latencyMs = 0,
  });
}

/// Single timestamped line displayed in VramDeck's unified log console.
class LogEntry {
  /// Local wall-clock timestamp when the log line was captured.
  final DateTime timestamp;

  /// Origin tag (`llama-swap`, `comfyui`, `arbiter`, or `system`).
  final String source;

  /// Raw log message text.
  final String line;

  /// Creates a [LogEntry].
  const LogEntry({
    required this.timestamp,
    required this.source,
    required this.line,
  });
}

/// Extensible backend contract enabling first-class orchestration across
/// heterogeneous local AI servers (`llama-swap`, ComfyUI, Ollama, TTS/STT, etc.).
///
/// Implementations attach to detached long-running daemons over HTTP, SSE, or
/// WebSockets and must never terminate the remote server from [dispose].
abstract class AiBackendAdapter {
  /// Stable lowercase identifier used as the key in [BackendRegistry].
  String get id;

  /// Human-readable name displayed in service cards and logs.
  String get displayName;

  /// Base HTTP endpoint URL for this backend (e.g. `http://127.0.0.1:8080`).
  String get baseUrl;

  /// Media modalities supported by this backend.
  Set<BackendCapability> get capabilities;

  /// Windows Scheduled Task name configured to auto-start this service at logon.
  String get scheduledTaskName;

  /// Broadcast stream emitting updated [BackendHealth] snapshots.
  Stream<BackendHealth> get healthStream;

  /// Broadcast stream emitting currently loaded model identifiers or VRAM labels.
  Stream<List<String>> get loadedModelsStream;

  /// Broadcast stream emitting live server log lines.
  Stream<LogEntry> get logStream;

  /// Most recent [BackendHealth] snapshot.
  BackendHealth get currentHealth;

  /// Most recently observed loaded model labels.
  List<String> get currentLoadedModels;

  /// Checks whether this backend is actively processing an inference job that
  /// must not be interrupted.
  Future<bool> isBusy();

  /// Requests this backend to unload all active models and release GPU VRAM.
  Future<void> unloadAll();

  /// Starts the backend as a detached background process.
  Future<void> startService();

  /// Explicitly stops the background backend process on user request.
  Future<void> stopService();

  /// Stops the backend, waits briefly for port release, and restarts it detached.
  Future<void> restartService() async {
    await stopService();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    await startService();
  }

  /// Releases local HTTP/WebSocket streams without stopping the detached server.
  void dispose();
}

/// Central lookup registry holding active [AiBackendAdapter] instances.
class BackendRegistry {
  final Map<String, AiBackendAdapter> _adapters = {};

  /// Registers [adapter] under its [AiBackendAdapter.id], replacing any existing
  /// adapter with the same identifier.
  void register(AiBackendAdapter adapter) {
    _adapters[adapter.id] = adapter;
  }

  /// Returns the registered adapter matching [id], or `null` if absent.
  AiBackendAdapter? byId(String id) => _adapters[id];

  /// Unmodifiable snapshot of every registered adapter.
  List<AiBackendAdapter> get all => List.unmodifiable(_adapters.values);

  /// Returns all registered adapters advertising [cap].
  List<AiBackendAdapter> withCapability(BackendCapability cap) =>
      _adapters.values.where((a) => a.capabilities.contains(cap)).toList();

  /// Disposes every registered adapter's client handles and clears the registry.
  void disposeAll() {
    for (final a in _adapters.values) {
      a.dispose();
    }
    _adapters.clear();
  }
}
