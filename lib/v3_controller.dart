import 'dart:async';

import 'package:flutter/foundation.dart';

import 'models.dart';
import 'services/backend_adapter.dart';
import 'services/comfyui_adapter.dart';
import 'services/llama_swap_adapter.dart';
import 'services/local_ai_paths.dart';
import 'services/model_inventory.dart';
import 'services/telemetry_isolate.dart';
import 'services/vram_arbiter.dart';

/// Central v3 ChangeNotifier controller (matching v2's state management pattern).
/// Attaches to detached background servers (`llama-swap :8080`, `ComfyUI :8188`)
/// without ever auto-loading models on startup or stopping servers on window close.
class ControlPlaneController extends ChangeNotifier {
  final ServerConfig config;
  final BackendRegistry registry = BackendRegistry();
  late final LlamaSwapAdapter llamaSwap;
  late final ComfyUiAdapter comfyUi;
  late final GpuVramArbiter arbiter;
  final TelemetryIsolateService telemetryRunner = TelemetryIsolateService();
  final ModelInventoryService inventoryService = ModelInventoryService();

  final List<StreamSubscription<dynamic>> _subs = [];
  Timer? _backendPollTimer;
  bool _disposed = false;

  // Navigation & cross-tab handoff state
  int activeTab = 0; // 0=Monitor, 1=Models & Backends, 2=Quick Studio, 3=Gallery
  int studioSubTab = 0; // 0=Chat, 1=Image, 2=Video
  String? studioHandoffImagePath;
  int studioHandoffSeq = 0;
  int galleryRefreshToken = 0;

  // Rolling telemetry series (max 60 samples = 60s window)
  static const int _maxHistory = 60;
  final List<NativeTelemetrySample> telemetryHistory = [];
  final List<double> promptTpsHistory = [];
  final List<double> decodeTpsHistory = [];
  final List<double> cpuHistory = [];
  final List<LogEntry> logs = [];

  // Inventory & UI feedback
  ModelInventorySnapshot? inventory;
  bool scanningInventory = false;
  bool freeingVram = false;
  String notice = '';
  String lastError = '';

  ControlPlaneController({
    ServerConfig? config,
    LlamaSwapAdapter? llamaSwapAdapter,
    ComfyUiAdapter? comfyUiAdapter,
  }) : config = config ??
            ServerConfig(
              binary: LocalAiPaths.llamaSwapBinary,
              configPath: LocalAiPaths.llamaSwapConfig,
              llamaCache: LocalAiPaths.llamaCacheDir,
              huggingFaceHome: LocalAiPaths.hfHomeDir,
            ) {
    llamaSwap = llamaSwapAdapter ?? LlamaSwapAdapter(config: this.config);
    comfyUi = comfyUiAdapter ?? ComfyUiAdapter(config: this.config);

    registry.register(llamaSwap);
    registry.register(comfyUi);

    arbiter = GpuVramArbiter(
      llamaSwap: LiveLlamaSwapArbiterPort(llamaSwap),
      comfyUi: LiveComfyUiArbiterPort(comfyUi),
      getNvmlVramUsedGiB: () => latestTelemetry?.vramUsedGiB ?? 0.0,
    );
  }

  NativeTelemetrySample? get latestTelemetry =>
      telemetryHistory.isEmpty ? null : telemetryHistory.last;

  /// Connects live streams and starts the native telemetry isolate.
  /// Never auto-loads any model on startup.
  Future<void> startup() async {
    _subs.add(telemetryRunner.stream.listen((sample) {
      if (_disposed) return;
      telemetryHistory.add(sample);
      if (telemetryHistory.length > _maxHistory) {
        telemetryHistory.removeAt(0);
      }
      _syncDerivedArbiterState();
      notifyListeners();
    }));

    _subs.add(llamaSwap.healthStream.listen((_) => _onBackendUpdate()));
    _subs.add(llamaSwap.loadedModelsStream.listen((_) => _onBackendUpdate()));
    _subs.add(llamaSwap.modelsStream.listen((_) => _onBackendUpdate()));
    _subs.add(llamaSwap.logStream.listen(_appendLog));

    _subs.add(comfyUi.healthStream.listen((_) => _onBackendUpdate()));
    _subs.add(comfyUi.loadedModelsStream.listen((_) => _onBackendUpdate()));
    _subs.add(comfyUi.progressStream.listen((_) => _onBackendUpdate()));
    _subs.add(comfyUi.logStream.listen(_appendLog));
    _subs.add(comfyUi.promptCompletedStream.listen((_) {
      galleryRefreshToken++;
      notifyListeners();
    }));

    _subs.add(arbiter.stateStream.listen((_) {
      if (!_disposed) notifyListeners();
    }));
    _subs.add(arbiter.logStream.listen(_appendLog));

    await telemetryRunner.start();
    llamaSwap.connect();
    comfyUi.connect();
    rescanInventory();

    // Lightweight periodic poll (2s) for Prometheus metrics, ComfyUI stats & queue
    _backendPollTimer = Timer.periodic(const Duration(seconds: 2), (_) => _pollBackends());
  }

  Future<void> _pollBackends() async {
    if (_disposed) return;
    await Future.wait([
      llamaSwap.pollState(),
      comfyUi.pollState(),
    ]);
    if (_disposed) return;
    _pushMetricHistories();
    _syncDerivedArbiterState();
    notifyListeners();
  }

  void _pushMetricHistories() {
    final llm = llamaSwap.inferenceMetrics;
    promptTpsHistory.add(llm.promptTokensPerSec);
    if (promptTpsHistory.length > _maxHistory) promptTpsHistory.removeAt(0);

    decodeTpsHistory.add(llm.predictedTokensPerSec);
    if (decodeTpsHistory.length > _maxHistory) decodeTpsHistory.removeAt(0);

    final cpu = llamaSwap.hostMetrics.aggregateCpuPercent;
    if (llamaSwap.hostMetrics.coreCpuPercents.isNotEmpty) {
      cpuHistory.add(cpu);
      if (cpuHistory.length > _maxHistory) cpuHistory.removeAt(0);
    }
  }

  void _onBackendUpdate() {
    if (_disposed) return;
    _syncDerivedArbiterState();
    notifyListeners();
  }

  void _syncDerivedArbiterState() {
    arbiter.updateDerivedState(
      llamaSwapRunning: llamaSwap.currentLoadedModels,
      comfyStats: comfyUi.systemStats,
      comfyProgress: comfyUi.progress,
    );
  }

  void _appendLog(LogEntry entry) {
    if (_disposed) return;
    logs.add(entry);
    if (logs.length > 600) {
      logs.removeRange(0, logs.length - 600);
    }
    notifyListeners();
  }

  void setTab(int idx) {
    if (activeTab == idx) return;
    activeTab = idx;
    if (idx == 3) {
      galleryRefreshToken++;
    }
    notifyListeners();
  }

  void setNotice(String msg) {
    notice = msg;
    lastError = '';
    notifyListeners();
  }

  void setError(String msg) {
    lastError = msg;
    notifyListeners();
  }

  void onMediaGenerated() {
    galleryRefreshToken++;
    notifyListeners();
  }

  /// 1-click cross-tab handoff: Gallery / Studio -> Quick Studio Image Edit (I2I)
  void sendToImageEdit(String imagePath) {
    activeTab = 2;
    studioSubTab = 1;
    studioHandoffImagePath = imagePath;
    studioHandoffSeq++;
    notice = 'Attached reference image for I2I Edit';
    notifyListeners();
  }

  /// 1-click cross-tab handoff: Gallery / Studio -> Quick Studio Video (I2V)
  void sendToVideoI2v(String imagePath) {
    activeTab = 2;
    studioSubTab = 2;
    studioHandoffImagePath = imagePath;
    studioHandoffSeq++;
    notice = 'Attached start image for Video (I2V)';
    notifyListeners();
  }

  Future<void> refreshAll() async {
    await _pollBackends();
    setNotice('Refreshed llama-swap (:8080) & ComfyUI (:8188)');
  }

  Future<void> freeAllVram() async {
    if (freeingVram) return;
    freeingVram = true;
    notifyListeners();
    try {
      final summary = await arbiter.freeAllVram();
      await _pollBackends();
      setNotice(summary);
    } catch (e) {
      setError('Free VRAM failed: $e');
    } finally {
      freeingVram = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> loadLlamaSwapModel(String modelId) async {
    final isImg = llamaSwap.currentModels.any((m) => m.id == modelId && m.isImageModel);
    final decision = isImg
        ? await arbiter.ensureReadyForSdServer(modelId: modelId)
        : await arbiter.ensureReadyForLlm(targetModelId: modelId);
    if (!decision.allowed) {
      setError(decision.message);
      return;
    }
    setNotice('Loading $modelId...');
    try {
      await llamaSwap.loadModel(modelId);
      setNotice('Loaded $modelId');
    } catch (e) {
      setError('Failed to load $modelId: $e');
    }
  }

  Future<void> startLlamaSwap() async {
    setNotice('Starting llama-swap (detached)...');
    try {
      await llamaSwap.startService();
      setNotice('llama-swap started on :8080');
    } catch (e) {
      setError('Failed to start llama-swap: $e');
    }
  }

  Future<void> restartLlamaSwap() async {
    setNotice('Restarting llama-swap...');
    try {
      await llamaSwap.restartService();
      setNotice('llama-swap restarted');
    } catch (e) {
      setError('Restart llama-swap failed: $e');
    }
  }

  Future<void> unloadLlamaSwap() async {
    try {
      await llamaSwap.unloadAll();
      setNotice('Unloaded llama-swap VRAM');
    } catch (e) {
      setError('Unload llama-swap failed: $e');
    }
  }

  Future<void> startComfyUi() async {
    setNotice('Starting ComfyUI (detached)...');
    try {
      await comfyUi.startService();
      setNotice('ComfyUI start triggered on :8188');
    } catch (e) {
      setError('Failed to start ComfyUI: $e');
    }
  }

  Future<void> restartComfyUi() async {
    setNotice('Restarting ComfyUI...');
    try {
      await comfyUi.restartService();
      setNotice('ComfyUI restarted');
    } catch (e) {
      setError('Restart ComfyUI failed: $e');
    }
  }

  Future<void> unloadComfyUi() async {
    try {
      await comfyUi.unloadAll();
      setNotice('Freed ComfyUI VRAM');
    } catch (e) {
      setError('Free ComfyUI VRAM failed: $e');
    }
  }

  Future<void> rescanInventory() async {
    if (scanningInventory) return;
    scanningInventory = true;
    notifyListeners();
    try {
      inventory = await inventoryService.scan();
    } catch (e) {
      lastError = 'Inventory scan failed: $e';
    } finally {
      scanningInventory = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// Watches `llama-swap` `/api/events` SSE stream briefly to confirm hot-reload after saving YAML.
  Future<bool> awaitLlamaSwapHotReload({Duration timeout = const Duration(seconds: 4)}) async {
    try {
      await llamaSwap.sseEventTypeStream
          .firstWhere((t) => t == 'modelStatus' || t == 'uiConfig')
          .timeout(timeout);
      await llamaSwap.pollState();
      return true;
    } catch (_) {
      await llamaSwap.pollState();
      return false;
    }
  }

  /// Closing the Flutter v3 window NEVER stops `llama-swap` or `ComfyUI` background services.
  @override
  void dispose() {
    _disposed = true;
    _backendPollTimer?.cancel();
    for (final s in _subs) {
      s.cancel();
    }
    _subs.clear();
    telemetryRunner.dispose();
    arbiter.dispose();
    registry.disposeAll();
    super.dispose();
  }
}
