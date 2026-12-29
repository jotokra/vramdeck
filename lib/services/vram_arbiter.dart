/// Exclusive single-GPU VRAM arbitration state machine coordinating `llama-swap`
/// LLMs, `sd-server`, and ComfyUI workflows without OOM crashes or interrupting
/// active generations.
library;

import 'dart:async';

import '../models.dart';
import '../parsers.dart';
import 'backend_adapter.dart';
import 'comfyui_adapter.dart';
import 'llama_swap_adapter.dart';

/// Current GPU VRAM ownership state tracked by [GpuVramArbiter].
enum ArbiterState {
  /// No AI backend currently holds significant GPU VRAM.
  idle,

  /// An LLM preset is loaded inside `llama-swap`.
  llmLoaded,

  /// An `sd-server` image model is loaded inside `llama-swap`.
  sdServerLoaded,

  /// ComfyUI is actively executing or caching weights in PyTorch VRAM.
  comfyUiLoaded,

  /// An automatic unload/free handoff is currently in progress.
  transitioning,
}

/// Outcome returned by [GpuVramArbiter] before starting a GPU-bound job.
class ArbiterDecision {
  /// Whether the caller may safely proceed with GPU execution.
  final bool allowed;

  /// Whether execution was blocked specifically because another backend is
  /// actively streaming tokens or rendering a workflow.
  final bool busyBlocked;

  /// Human-readable explanation shown in warnings and arbiter logs.
  final String message;

  /// Creates an [ArbiterDecision].
  const ArbiterDecision({
    required this.allowed,
    this.busyBlocked = false,
    this.message = '',
  });
}

/// Narrow `llama-swap` port consumed by [GpuVramArbiter].
///
/// Abstracted away from HTTP sockets so unit tests can verify every state
/// transition deterministically.
abstract class LlamaSwapArbiterPort {
  /// Fetches model IDs currently running on `llama-swap` (`GET /running`).
  Future<List<String>> fetchRunningModels();

  /// Queries upstream slot status (`GET /upstream/<modelId>/slots`) to detect
  /// active token generation before eviction.
  Future<List<LlamaSlotInfo>> fetchSlots(String modelId);

  /// Unloads all active models on `llama-swap` (`POST /api/models/unload`).
  Future<void> unloadAll();
}

/// Narrow ComfyUI port consumed by [GpuVramArbiter].
abstract class ComfyUiArbiterPort {
  /// Checks whether ComfyUI's `queue_running` list is non-empty.
  Future<bool> isBusy();

  /// Polls ComfyUI's `/api/system_stats` to inspect cached PyTorch VRAM.
  Future<ComfySystemStats> fetchSystemStats();

  /// Frees ComfyUI models and CUDA cache (`POST /api/free`).
  Future<void> unloadAll();
}

/// Live HTTP-backed [LlamaSwapArbiterPort] delegating to [LlamaSwapAdapter].
class LiveLlamaSwapArbiterPort implements LlamaSwapArbiterPort {
  /// Underlying `llama-swap` backend adapter.
  final LlamaSwapAdapter adapter;

  /// Wraps [adapter] as a [LlamaSwapArbiterPort].
  LiveLlamaSwapArbiterPort(this.adapter);

  @override
  Future<List<String>> fetchRunningModels() => adapter.fetchRunningModels();

  @override
  Future<List<LlamaSlotInfo>> fetchSlots(String modelId) => adapter.fetchSlots(modelId);

  @override
  Future<void> unloadAll() => adapter.unloadAll();
}

/// Live HTTP-backed [ComfyUiArbiterPort] delegating to [ComfyUiAdapter].
class LiveComfyUiArbiterPort implements ComfyUiArbiterPort {
  /// Underlying ComfyUI backend adapter.
  final ComfyUiAdapter adapter;

  /// Wraps [adapter] as a [ComfyUiArbiterPort].
  LiveComfyUiArbiterPort(this.adapter);

  @override
  Future<bool> isBusy() => adapter.isBusy();

  @override
  Future<ComfySystemStats> fetchSystemStats() => adapter.pollState();

  @override
  Future<void> unloadAll() => adapter.unloadAll();
}

/// Coordinates exclusive single-GPU VRAM ownership across `llama-swap` LLMs,
/// `sd-server`, and ComfyUI.
///
/// Enforces two safety invariants:
/// 1. Never evict an actively streaming LLM slot (`is_processing == true`) or
///    an actively rendering ComfyUI queue entry.
/// 2. Automatically unload an idle conflicting backend and wait for VRAM
///    release before allowing a new workload to allocate GPU memory.
class GpuVramArbiter {
  /// Port used to inspect and unload `llama-swap` models.
  final LlamaSwapArbiterPort llamaSwap;

  /// Port used to inspect and free ComfyUI PyTorch VRAM.
  final ComfyUiArbiterPort comfyUi;

  /// Callback returning current NVML total VRAM usage in GiB (or `0.0` when
  /// NVML is unavailable).
  final double Function() getNvmlVramUsedGiB;

  /// Interval between VRAM release confirmation polls.
  final Duration pollInterval;

  /// Maximum duration to wait for an unloaded backend to release VRAM.
  final Duration unloadTimeout;

  /// NVML VRAM threshold in GiB below which an unload is considered settled.
  final double vramFreeThresholdGiB;

  final _stateCtrl = StreamController<ArbiterState>.broadcast();
  final _logCtrl = StreamController<LogEntry>.broadcast();

  ArbiterState _state = ArbiterState.idle;
  String _ownerLabel = 'Idle (0 models)';
  String _statusDetail = '';

  /// Creates a [GpuVramArbiter] coordinating [llamaSwap] and [comfyUi].
  GpuVramArbiter({
    required this.llamaSwap,
    required this.comfyUi,
    required this.getNvmlVramUsedGiB,
    this.pollInterval = const Duration(milliseconds: 400),
    this.unloadTimeout = const Duration(seconds: 15),
    this.vramFreeThresholdGiB = 6.0,
  });

  /// Current [ArbiterState] of the GPU state machine.
  ArbiterState get state => _state;

  /// Short label displayed in the header strip badge (e.g. `LLM: mistral-5-nano`).
  String get ownerLabel => _ownerLabel;

  /// Transient progress description emitted during a VRAM handoff transition.
  String get statusDetail => _statusDetail;

  /// Broadcast stream emitting state transitions.
  Stream<ArbiterState> get stateStream => _stateCtrl.stream;

  /// Broadcast stream emitting structured arbiter audit log lines.
  Stream<LogEntry> get logStream => _logCtrl.stream;

  void _setState(ArbiterState next, {String? ownerLabel, String? detail}) {
    _state = next;
    if (ownerLabel != null) _ownerLabel = ownerLabel;
    if (detail != null) _statusDetail = detail;
    if (!_stateCtrl.isClosed) _stateCtrl.add(next);
  }

  void _log(String msg) {
    if (!_logCtrl.isClosed) {
      _logCtrl.add(LogEntry(timestamp: DateTime.now(), source: 'arbiter', line: msg));
    }
  }

  /// Computes current owner label from cached backend states (no blocking I/O).
  void updateDerivedState({
    required List<String> llamaSwapRunning,
    required ComfySystemStats comfyStats,
    required ComfyExecutionProgress comfyProgress,
    String? llamaSwapLoadingModel,
    String? llamaSwapStoppingModel,
  }) {
    if (_state == ArbiterState.transitioning) return;

    if (llamaSwapLoadingModel != null && llamaSwapLoadingModel.isNotEmpty) {
      _setState(ArbiterState.llmLoaded, ownerLabel: 'Loading: $llamaSwapLoadingModel');
      return;
    }

    if (llamaSwapStoppingModel != null && llamaSwapStoppingModel.isNotEmpty) {
      _setState(ArbiterState.idle, ownerLabel: 'Unloading: $llamaSwapStoppingModel');
      return;
    }

    if (comfyProgress.running) {
      final stepInfo = comfyProgress.maxStep > 0
          ? 'Step ${comfyProgress.step}/${comfyProgress.maxStep}'
          : 'Rendering';
      _setState(ArbiterState.comfyUiLoaded, ownerLabel: 'ComfyUI: $stepInfo');
      return;
    }

    if (llamaSwapRunning.isNotEmpty) {
      final first = llamaSwapRunning.first;
      if (isLikelyImageModelId(first)) {
        _setState(ArbiterState.sdServerLoaded, ownerLabel: 'SD: $first');
      } else {
        _setState(ArbiterState.llmLoaded, ownerLabel: 'LLM: $first');
      }
      return;
    }

    if (comfyStats.online && comfyStats.holdsSignificantVram) {
      _setState(
        ArbiterState.comfyUiLoaded,
        ownerLabel: 'ComfyUI (${comfyStats.torchVramTotalGiB.toStringAsFixed(1)} GB cached)',
      );
      return;
    }

    _setState(ArbiterState.idle, ownerLabel: 'Idle (0 models)');
  }

  /// Ensures GPU VRAM and host RAM are clear before loading or chatting with an
  /// LLM in `llama-swap`.
  ///
  /// When ComfyUI is online and idle, frees its memory whenever PyTorch holds
  /// significant VRAM (`> 512 MiB`) OR when [freeComfyHostRam] is `true` so
  /// CPU-offloaded diffusion weights do not starve large MoE LLMs of RAM/commit.
  Future<ArbiterDecision> ensureReadyForLlm({
    String targetModelId = '',
    bool freeComfyHostRam = false,
  }) async {
    // 1. Never interrupt an active ComfyUI render.
    if (await comfyUi.isBusy()) {
      const msg = 'ComfyUI is actively rendering a job. Wait for it to finish or cancel it before starting an LLM.';
      _log('BLOCKED LLM request ($targetModelId): $msg');
      return const ArbiterDecision(allowed: false, busyBlocked: true, message: msg);
    }

    // 2. If ComfyUI holds VRAM (> 512 MiB) or host RAM pressure is high, free it automatically.
    final stats = await comfyUi.fetchSystemStats();
    if (stats.online && (stats.holdsSignificantVram || freeComfyHostRam)) {
      final reason = stats.holdsSignificantVram
          ? 'Freeing ComfyUI VRAM (${stats.torchVramTotalGiB.toStringAsFixed(1)} GiB)...'
          : 'Freeing cached ComfyUI host RAM before loading $targetModelId...';
      _setState(
        ArbiterState.transitioning,
        ownerLabel: 'Transitioning -> LLM',
        detail: reason,
      );
      _log('Auto-unloading ComfyUI (${stats.torchVramTotalGiB.toStringAsFixed(1)} GiB VRAM, hostRam=$freeComfyHostRam) before LLM "$targetModelId"...');
      try {
        await comfyUi.unloadAll();
        if (stats.holdsSignificantVram) {
          await _waitForComfyVramDrop();
        }
      } catch (e) {
        _setState(ArbiterState.idle, detail: '');
        return ArbiterDecision(allowed: false, message: 'Failed to free ComfyUI memory: $e');
      }
    }

    // 3. If sd-server is currently loaded in llama-swap, unload it cleanly first.
    final running = await llamaSwap.fetchRunningModels();
    final hasImageModel = running.any(isLikelyImageModelId);
    if (hasImageModel) {
      _setState(
        ArbiterState.transitioning,
        ownerLabel: 'Transitioning -> LLM',
        detail: 'Unloading sd-server before loading LLM...',
      );
      _log('Auto-unloading sd-server (${running.join(", ")}) before LLM "$targetModelId"...');
      try {
        await llamaSwap.unloadAll();
        await _waitForLlamaSwapUnload();
      } catch (e) {
        _setState(ArbiterState.idle, detail: '');
        return ArbiterDecision(allowed: false, message: 'Failed to unload sd-server: $e');
      }
    }

    // 4. If a DIFFERENT LLM is currently loaded in llama-swap, verify it is not
    // actively streaming and unload it cleanly first so the swap starts cleanly.
    final otherLlms = running.where((id) => !isLikelyImageModelId(id) && (targetModelId.isEmpty || id != targetModelId)).toList();
    if (otherLlms.isNotEmpty) {
      for (final otherId in otherLlms) {
        final slots = await llamaSwap.fetchSlots(otherId);
        if (slots.any((s) => s.isProcessing)) {
          final msg = 'LLM "$otherId" is actively streaming a response. Wait until it finishes before switching to "$targetModelId".';
          _log('BLOCKED LLM switch ($targetModelId): $msg');
          return ArbiterDecision(allowed: false, busyBlocked: true, message: msg);
        }
      }
      _setState(
        ArbiterState.transitioning,
        ownerLabel: 'Unloading ${otherLlms.first}...',
        detail: 'Unloading ${otherLlms.join(", ")} before loading $targetModelId...',
      );
      _log('Auto-unloading previous idle LLM [${otherLlms.join(", ")}] before loading "$targetModelId"...');
      try {
        await llamaSwap.unloadAll();
        await _waitForLlamaSwapUnload();
      } catch (e) {
        _setState(ArbiterState.idle, detail: '');
        return ArbiterDecision(allowed: false, message: 'Failed to unload ${otherLlms.first}: $e');
      }
    }

    final alreadyLoaded = running.contains(targetModelId);
    _setState(
      ArbiterState.llmLoaded,
      ownerLabel: targetModelId.isNotEmpty
          ? (alreadyLoaded ? 'LLM: $targetModelId' : 'Loading: $targetModelId')
          : 'LLM Ready',
      detail: '',
    );
    return const ArbiterDecision(allowed: true, message: 'GPU ready for LLM');
  }

  /// Ensures GPU VRAM is safe before queuing a ComfyUI image/video job.
  Future<ArbiterDecision> ensureReadyForComfyUi({String jobLabel = 'ComfyUI job'}) async {
    final running = await llamaSwap.fetchRunningModels();
    if (running.isNotEmpty) {
      // Safety guard: NEVER evict an actively streaming LLM slot!
      for (final modelId in running) {
        if (isLikelyImageModelId(modelId)) continue;
        final slots = await llamaSwap.fetchSlots(modelId);
        if (slots.any((s) => s.isProcessing)) {
          final msg = 'LLM "$modelId" is actively processing a request (agent or chat streaming). '
              'Wait until it finishes before starting $jobLabel.';
          _log('BLOCKED $jobLabel: $msg');
          return ArbiterDecision(allowed: false, busyBlocked: true, message: msg);
        }
      }

      // Idle model loaded in llama-swap -> auto-unload and wait for VRAM release.
      _setState(
        ArbiterState.transitioning,
        ownerLabel: 'Transitioning -> ComfyUI',
        detail: 'Unloading llama-swap (${running.join(", ")})...',
      );
      _log('Auto-unloading idle llama-swap model(s) [${running.join(", ")}] before $jobLabel...');
      try {
        await llamaSwap.unloadAll();
        await _waitForLlamaSwapUnload();
      } catch (e) {
        _setState(ArbiterState.idle);
        return ArbiterDecision(allowed: false, message: 'Failed to unload llama-swap model: $e');
      }
    }

    _setState(ArbiterState.comfyUiLoaded, ownerLabel: 'ComfyUI: $jobLabel', detail: '');
    return const ArbiterDecision(allowed: true, message: 'GPU ready for ComfyUI');
  }

  /// Ensures GPU VRAM is safe before running `sd-server` via llama-swap `/v1/images/generations`.
  Future<ArbiterDecision> ensureReadyForSdServer({String modelId = 'sd-server'}) async {
    if (await comfyUi.isBusy()) {
      const msg = 'ComfyUI is actively rendering. Wait or cancel before starting sd-server.';
      _log('BLOCKED sd-server ($modelId): $msg');
      return const ArbiterDecision(allowed: false, busyBlocked: true, message: msg);
    }

    final running = await llamaSwap.fetchRunningModels();
    for (final id in running) {
      if (isLikelyImageModelId(id)) continue;
      final slots = await llamaSwap.fetchSlots(id);
      if (slots.any((s) => s.isProcessing)) {
        final msg = 'LLM "$id" is actively processing a request. Wait before switching to $modelId.';
        _log('BLOCKED sd-server ($modelId): $msg');
        return ArbiterDecision(allowed: false, busyBlocked: true, message: msg);
      }
    }

    // Unload ComfyUI VRAM if cached
    final stats = await comfyUi.fetchSystemStats();
    if (stats.online && stats.holdsSignificantVram) {
      _setState(
        ArbiterState.transitioning,
        ownerLabel: 'Transitioning -> SD',
        detail: 'Freeing ComfyUI VRAM...',
      );
      _log('Auto-unloading ComfyUI (${stats.torchVramTotalGiB.toStringAsFixed(1)} GiB) before $modelId...');
      await comfyUi.unloadAll();
      await _waitForComfyVramDrop();
    }

    // Unload idle LLM if loaded so sd-server gets clean VRAM
    if (running.any((id) => !isLikelyImageModelId(id))) {
      _setState(
        ArbiterState.transitioning,
        ownerLabel: 'Transitioning -> SD',
        detail: 'Unloading idle LLM before $modelId...',
      );
      _log('Auto-unloading idle LLM (${running.join(", ")}) before $modelId...');
      await llamaSwap.unloadAll();
      await _waitForLlamaSwapUnload();
    }

    _setState(ArbiterState.sdServerLoaded, ownerLabel: 'SD: $modelId', detail: '');
    return const ArbiterDecision(allowed: true, message: 'GPU ready for sd-server');
  }

  /// Global panic button: cleanly unloads both llama-swap and ComfyUI models.
  Future<String> freeAllVram() async {
    _setState(
      ArbiterState.transitioning,
      ownerLabel: 'Freeing All VRAM...',
      detail: 'Unloading llama-swap & ComfyUI',
    );
    _log('Free All VRAM triggered by user.');
    final notes = <String>[];

    try {
      await llamaSwap.unloadAll();
      notes.add('llama-swap unloaded');
    } catch (e) {
      notes.add('llama-swap skipped ($e)');
    }

    try {
      await comfyUi.unloadAll();
      notes.add('ComfyUI freed');
    } catch (e) {
      notes.add('ComfyUI skipped ($e)');
    }

    _setState(ArbiterState.idle, ownerLabel: 'Idle (0 models)', detail: '');
    final summary = 'VRAM freed (${notes.join(" · ")})';
    _log(summary);
    return summary;
  }

  Future<void> _waitForLlamaSwapUnload() async {
    final deadline = DateTime.now().add(unloadTimeout);
    while (DateTime.now().isBefore(deadline)) {
      final running = await llamaSwap.fetchRunningModels();
      final vram = getNvmlVramUsedGiB();
      // When NVML is unavailable in tests or non-GPU hosts, vram <= 0 passes immediately once /running is empty.
      if (running.isEmpty && (vram <= 0 || vram < vramFreeThresholdGiB)) {
        return;
      }
      await Future<void>.delayed(pollInterval);
    }
  }

  Future<void> _waitForComfyVramDrop() async {
    final deadline = DateTime.now().add(unloadTimeout);
    while (DateTime.now().isBefore(deadline)) {
      final stats = await comfyUi.fetchSystemStats();
      if (!stats.online || !stats.holdsSignificantVram) {
        return;
      }
      await Future<void>.delayed(pollInterval);
    }
  }

  /// Releases internal broadcast stream controllers.
  void dispose() {
    _stateCtrl.close();
    _logCtrl.close();
  }
}
