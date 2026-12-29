/// Central state coordinator for the VramDeck control plane.
///
/// Wires together the [BackendRegistry], [LlamaSwapAdapter], [ComfyUiAdapter],
/// [GpuVramArbiter], [TelemetryIsolateService], and [ModelInventoryService]
/// under a single [ChangeNotifier] observed by the UI shell.
library;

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

/// Application-wide [ChangeNotifier] coordinating telemetry, backend adapters,
/// GPU VRAM arbitration, model inventory, and cross-tab media handoffs.
///
/// Attaches to detached background servers (`llama-swap :8080` and
/// `ComfyUI :8188`) without auto-loading models on startup or stopping servers
/// when the window closes.
class ControlPlaneController extends ChangeNotifier {
  /// Active server endpoints and filesystem path configuration.
  final ServerConfig config;

  /// Extensible registry holding all active [AiBackendAdapter] instances.
  final BackendRegistry registry = BackendRegistry();

  /// Adapter managing `llama-swap` LLMs and `sd-server` image endpoints.
  late final LlamaSwapAdapter llamaSwap;

  /// Adapter managing ComfyUI workflows, WebSocket previews, and VRAM release.
  late final ComfyUiAdapter comfyUi;

  /// Exclusive single-GPU VRAM coordinator shared by studio and model actions.
  late final GpuVramArbiter arbiter;

  /// Background isolate collecting 1 Hz Windows FFI hardware telemetry.
  final TelemetryIsolateService telemetryRunner = TelemetryIsolateService();

  /// Scanner indexing local LLM and ComfyUI model directories on disk.
  final ModelInventoryService inventoryService = ModelInventoryService();

  final List<StreamSubscription<dynamic>> _subs = [];
  Timer? _backendPollTimer;
  bool _disposed = false;

  /// Index of the active top-level tab (`0` Monitor, `1` Models, `2` Studio, `3` Gallery).
  int activeTab = 0;

  /// Index of the target Quick Studio sub-tab (`0` Chat, `1` Image, `2` Video).
  int studioSubTab = 0;

  /// Local image path passed during a cross-tab handoff to Quick Studio.
  String? studioHandoffImagePath;

  /// Monotonically incremented counter signaling a new cross-tab handoff event.
  int studioHandoffSeq = 0;

  /// Counter incremented whenever newly generated outputs should refresh the Gallery.
  int galleryRefreshToken = 0;

  static const int _maxHistory = 60;
  static const int _maxLogs = 1200;

  /// Rolling 60-second window of native hardware telemetry samples.
  final List<NativeTelemetrySample> telemetryHistory = [];

  /// Rolling 60-sample prompt prefill throughput history in tokens per second.
  final List<double> promptTpsHistory = [];

  /// Rolling 60-sample token decode throughput history in tokens per second.
  final List<double> decodeTpsHistory = [];

  /// Rolling 60-sample aggregate host CPU utilization history (`0.0` to `100.0`).
  final List<double> cpuHistory = [];

  /// Unified bounded ring buffer of log lines across all backends and the arbiter.
  final List<LogEntry> logs = [];

  /// Most recent local model directory scan result, or `null` before first scan.
  ModelInventorySnapshot? inventory;

  /// Whether [rescanInventory] is currently walking local model directories.
  bool scanningInventory = false;

  /// Whether [freeAllVram] is currently executing.
  bool freeingVram = false;

  /// Most recent informational status message shown in the bottom footer.
  String notice = '';

  /// Most recent error message shown in the bottom footer.
  String lastError = '';

  /// Creates a [ControlPlaneController], optionally injecting custom [config],
  /// [llamaSwapAdapter], or [comfyUiAdapter] instances for testing.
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

  /// Most recent [NativeTelemetrySample], or `null` until the isolate ticks.
  NativeTelemetrySample? get latestTelemetry =>
      telemetryHistory.isEmpty ? null : telemetryHistory.last;

  /// Starts the hardware telemetry isolate, attaches backend SSE/WebSocket
  /// streams, triggers an initial disk inventory scan, and begins 2-second
  /// metrics polling.
  ///
  /// Never auto-loads any AI model on startup.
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

    // Lightweight periodic poll (2 s) for Prometheus metrics, ComfyUI stats, and queue state.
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
      llamaSwapLoadingModel: llamaSwap.loadingModelId,
      llamaSwapStoppingModel: llamaSwap.stoppingModelId,
    );
  }

  void _appendLog(LogEntry entry, {bool notify = true}) {
    if (_disposed) return;
    logs.add(entry);
    if (logs.length > _maxLogs) {
      logs.removeRange(0, logs.length - _maxLogs);
    }
    if (notify) notifyListeners();
  }

  /// Switches the active top-level navigation tab to [idx].
  ///
  /// Automatically bumps [galleryRefreshToken] when opening the Gallery tab.
  void setTab(int idx) {
    if (activeTab == idx) return;
    activeTab = idx;
    if (idx == 3) {
      galleryRefreshToken++;
    }
    notifyListeners();
  }

  /// Updates the footer status bar with an informational [msg] and clears [lastError].
  void setNotice(String msg) {
    notice = msg;
    lastError = '';
    notifyListeners();
  }

  /// Records an error [msg] displayed prominently in red in the footer status
  /// bar and appends a corresponding `[ERROR]` entry to [logs] under [source].
  void setError(String msg, {String source = 'system'}) {
    lastError = msg;
    notice = '';
    _appendLog(
      LogEntry(timestamp: DateTime.now(), source: source, line: '[ERROR] $msg'),
      notify: false,
    );
    notifyListeners();
  }

  /// Dismisses the active [lastError] banner from the bottom status footer.
  void clearError() {
    if (lastError.isEmpty) return;
    lastError = '';
    notifyListeners();
  }

  /// Signals the Gallery tab to rescan output directories after a generation finishes.
  void onMediaGenerated() {
    galleryRefreshToken++;
    notifyListeners();
  }

  /// Navigates to Quick Studio's Image sub-tab with [imagePath] pre-attached
  /// for image-to-image editing.
  void sendToImageEdit(String imagePath) {
    activeTab = 2;
    studioSubTab = 1;
    studioHandoffImagePath = imagePath;
    studioHandoffSeq++;
    notice = 'Attached reference image for I2I Edit';
    notifyListeners();
  }

  /// Navigates to Quick Studio's Video sub-tab and appends [imagePath] to the
  /// alphabetically ordered reference scene list.
  void sendToVideoI2v(String imagePath) {
    activeTab = 2;
    studioSubTab = 2;
    studioHandoffImagePath = imagePath;
    studioHandoffSeq++;
    notice = 'Attached reference image to Video scenes';
    notifyListeners();
  }

  /// Polls both `llama-swap` and ComfyUI immediately and updates the footer notice.
  Future<void> refreshAll() async {
    await _pollBackends();
    setNotice('Refreshed llama-swap (:8080) & ComfyUI (:8188)');
  }

  /// Unloads active models across both `llama-swap` and ComfyUI via [arbiter].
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

  /// Coordinates GPU ownership through [arbiter] and warms [modelId] on `llama-swap`.
  ///
  /// Guards against concurrent duplicate loads and frees idle ComfyUI host RAM
  /// before loading large LLMs so pagefile/commit stays healthy.
  Future<void> loadLlamaSwapModel(String modelId) async {
    if (llamaSwap.loadingModelId != null) {
      setError('Already loading "${llamaSwap.loadingModelId}". Wait for it to finish or click Unload VRAM first.');
      return;
    }
    final isImg = llamaSwap.currentModels.any((m) => m.id == modelId && m.isImageModel);
    final commitAvail = latestTelemetry?.commitAvailGiB ?? 999.0;
    final decision = isImg
        ? await arbiter.ensureReadyForSdServer(modelId: modelId)
        : await arbiter.ensureReadyForLlm(
            targetModelId: modelId,
            freeComfyHostRam: commitAvail < 24.0 || comfyUi.systemStats.online,
          );
    if (!decision.allowed) {
      setError(decision.message);
      return;
    }
    setNotice('Loading $modelId (large MoE models take ~1-2 min to load into pinned RAM/VRAM)...');
    try {
      await llamaSwap.loadModel(modelId);
      setNotice('Loaded $modelId');
    } catch (e) {
      setError('Failed to load $modelId: $e');
    }
  }

  /// Launches the detached `llama-swap` background server.
  Future<void> startLlamaSwap() async {
    setNotice('Starting llama-swap (detached)...');
    try {
      await llamaSwap.startService();
      setNotice('llama-swap started on :8080');
    } catch (e) {
      setError('Failed to start llama-swap: $e');
    }
  }

  /// Stops and restarts the detached `llama-swap` background server.
  Future<void> restartLlamaSwap() async {
    setNotice('Restarting llama-swap...');
    try {
      await llamaSwap.restartService();
      setNotice('llama-swap restarted');
    } catch (e) {
      setError('Restart llama-swap failed: $e');
    }
  }

  /// Unloads any currently active model on `llama-swap`.
  Future<void> unloadLlamaSwap() async {
    try {
      await llamaSwap.unloadAll();
      setNotice('Unloaded llama-swap VRAM');
    } catch (e) {
      setError('Unload llama-swap failed: $e');
    }
  }

  /// Launches the detached ComfyUI background server.
  Future<void> startComfyUi() async {
    setNotice('Starting ComfyUI (detached)...');
    try {
      await comfyUi.startService();
      setNotice('ComfyUI start triggered on :8188');
    } catch (e) {
      setError('Failed to start ComfyUI: $e');
    }
  }

  /// Stops and restarts the detached ComfyUI background server.
  Future<void> restartComfyUi() async {
    setNotice('Restarting ComfyUI...');
    try {
      await comfyUi.restartService();
      setNotice('ComfyUI restarted');
    } catch (e) {
      setError('Restart ComfyUI failed: $e');
    }
  }

  /// Requests ComfyUI to unload cached models and release PyTorch CUDA memory.
  Future<void> unloadComfyUi() async {
    try {
      await comfyUi.unloadAll();
      setNotice('Freed ComfyUI VRAM');
    } catch (e) {
      setError('Free ComfyUI VRAM failed: $e');
    }
  }

  /// Rescans local LLM and ComfyUI model directories on disk.
  Future<void> rescanInventory() async {
    if (scanningInventory) return;
    scanningInventory = true;
    notifyListeners();
    try {
      inventory = await inventoryService.scan();
    } catch (e) {
      setError('Inventory scan failed: $e');
    } finally {
      scanningInventory = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// Waits up to [timeout] for a `modelStatus` or `uiConfig` SSE event confirming
  /// that `llama-swap` hot-reloaded after saving `llama-swap-config.yaml`.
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

  /// Releases client subscriptions, HTTP clients, and the telemetry isolate.
  ///
  /// Deliberately never stops detached `llama-swap` or ComfyUI background services.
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
