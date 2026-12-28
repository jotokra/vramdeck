import 'dart:async';

import '../models.dart';
import '../parsers.dart';
import 'backend_adapter.dart';
import 'comfyui_adapter.dart';
import 'llama_swap_adapter.dart';

enum ArbiterState {
  idle,
  llmLoaded,
  sdServerLoaded,
  comfyUiLoaded,
  transitioning,
}

class ArbiterDecision {
  final bool allowed;
  final bool busyBlocked;
  final String message;

  const ArbiterDecision({
    required this.allowed,
    this.busyBlocked = false,
    this.message = '',
  });
}

/// Narrow abstraction for llama-swap operations used by [GpuVramArbiter] so unit
/// tests can exercise every state transition deterministically without sockets.
abstract class LlamaSwapArbiterPort {
  Future<List<String>> fetchRunningModels();
  Future<List<LlamaSlotInfo>> fetchSlots(String modelId);
  Future<void> unloadAll();
}

/// Narrow abstraction for ComfyUI operations used by [GpuVramArbiter].
abstract class ComfyUiArbiterPort {
  Future<bool> isBusy();
  Future<ComfySystemStats> fetchSystemStats();
  Future<void> unloadAll();
}

class LiveLlamaSwapArbiterPort implements LlamaSwapArbiterPort {
  final LlamaSwapAdapter adapter;
  LiveLlamaSwapArbiterPort(this.adapter);

  @override
  Future<List<String>> fetchRunningModels() => adapter.fetchRunningModels();

  @override
  Future<List<LlamaSlotInfo>> fetchSlots(String modelId) => adapter.fetchSlots(modelId);

  @override
  Future<void> unloadAll() => adapter.unloadAll();
}

class LiveComfyUiArbiterPort implements ComfyUiArbiterPort {
  final ComfyUiAdapter adapter;
  LiveComfyUiArbiterPort(this.adapter);

  @override
  Future<bool> isBusy() => adapter.isBusy();

  @override
  Future<ComfySystemStats> fetchSystemStats() => adapter.pollState();

  @override
  Future<void> unloadAll() => adapter.unloadAll();
}

/// Coordinates exclusive 16 GB RTX 4080 SUPER VRAM ownership across llama-swap
/// LLMs (~15 GB), sd-server (~10 GB), and ComfyUI (~13.4 GB for LTX-2.5).
class GpuVramArbiter {
  final LlamaSwapArbiterPort llamaSwap;
  final ComfyUiArbiterPort comfyUi;
  final double Function() getNvmlVramUsedGiB;
  final Duration pollInterval;
  final Duration unloadTimeout;
  final double vramFreeThresholdGiB;

  final _stateCtrl = StreamController<ArbiterState>.broadcast();
  final _logCtrl = StreamController<LogEntry>.broadcast();

  ArbiterState _state = ArbiterState.idle;
  String _ownerLabel = 'Idle (0 models)';
  String _statusDetail = '';

  GpuVramArbiter({
    required this.llamaSwap,
    required this.comfyUi,
    required this.getNvmlVramUsedGiB,
    this.pollInterval = const Duration(milliseconds: 400),
    this.unloadTimeout = const Duration(seconds: 15),
    this.vramFreeThresholdGiB = 6.0,
  });

  ArbiterState get state => _state;
  String get ownerLabel => _ownerLabel;
  String get statusDetail => _statusDetail;
  Stream<ArbiterState> get stateStream => _stateCtrl.stream;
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
  }) {
    if (_state == ArbiterState.transitioning) return;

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

  /// Ensures GPU VRAM is safe before loading or chatting with an LLM in llama-swap.
  Future<ArbiterDecision> ensureReadyForLlm({String targetModelId = ''}) async {
    // 1. Never interrupt an active ComfyUI render.
    if (await comfyUi.isBusy()) {
      const msg = 'ComfyUI is actively rendering a job. Wait for it to finish or cancel it before starting an LLM.';
      _log('BLOCKED LLM request ($targetModelId): $msg');
      return const ArbiterDecision(allowed: false, busyBlocked: true, message: msg);
    }

    // 2. If ComfyUI holds significant VRAM (> 512 MiB), free it automatically.
    final stats = await comfyUi.fetchSystemStats();
    if (stats.online && stats.holdsSignificantVram) {
      _setState(
        ArbiterState.transitioning,
        ownerLabel: 'Transitioning -> LLM',
        detail: 'Freeing ComfyUI VRAM (${stats.torchVramTotalGiB.toStringAsFixed(1)} GiB)...',
      );
      _log('Auto-unloading ComfyUI (${stats.torchVramTotalGiB.toStringAsFixed(1)} GiB) before LLM "$targetModelId"...');
      try {
        await comfyUi.unloadAll();
        await _waitForComfyVramDrop();
      } catch (e) {
        _setState(ArbiterState.idle);
        return ArbiterDecision(allowed: false, message: 'Failed to free ComfyUI VRAM: $e');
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
        _setState(ArbiterState.idle);
        return ArbiterDecision(allowed: false, message: 'Failed to unload sd-server: $e');
      }
    }

    _setState(
      ArbiterState.llmLoaded,
      ownerLabel: targetModelId.isNotEmpty ? 'LLM: $targetModelId' : 'LLM Ready',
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

  void dispose() {
    _stateCtrl.close();
    _logCtrl.close();
  }
}
