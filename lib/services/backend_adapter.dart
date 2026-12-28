import 'dart:async';

enum BackendCapability { llm, image, video, audio }

class BackendHealth {
  final bool online;
  final String version;
  final String detail;
  final double latencyMs;

  const BackendHealth({
    this.online = false,
    this.version = '',
    this.detail = '',
    this.latencyMs = 0,
  });
}

class LogEntry {
  final DateTime timestamp;
  final String source; // 'llama-swap' | 'comfyui' | 'arbiter' | 'system'
  final String line;

  const LogEntry({
    required this.timestamp,
    required this.source,
    required this.line,
  });
}

/// Extensible backend contract so adding Ollama, Whisper/TTS, or custom CLI servers
/// later requires only implementing this interface and registering it.
abstract class AiBackendAdapter {
  String get id;
  String get displayName;
  String get baseUrl;
  Set<BackendCapability> get capabilities;
  String get scheduledTaskName;

  Stream<BackendHealth> get healthStream;
  Stream<List<String>> get loadedModelsStream;
  Stream<LogEntry> get logStream;

  BackendHealth get currentHealth;
  List<String> get currentLoadedModels;

  Future<bool> isBusy();
  Future<void> unloadAll();
  Future<void> startService();
  Future<void> stopService();
  Future<void> restartService() async {
    await stopService();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    await startService();
  }

  /// Closing the control plane must NEVER stop persistent background servers;
  /// dispose only closes client connections/streams.
  void dispose();
}

class BackendRegistry {
  final Map<String, AiBackendAdapter> _adapters = {};

  void register(AiBackendAdapter adapter) {
    _adapters[adapter.id] = adapter;
  }

  AiBackendAdapter? byId(String id) => _adapters[id];
  List<AiBackendAdapter> get all => List.unmodifiable(_adapters.values);

  List<AiBackendAdapter> withCapability(BackendCapability cap) =>
      _adapters.values.where((a) => a.capabilities.contains(cap)).toList();

  void disposeAll() {
    for (final a in _adapters.values) {
      a.dispose();
    }
    _adapters.clear();
  }
}
