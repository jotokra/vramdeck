/// Persistent top telemetry header strip displayed across all VramDeck tabs.
library;

import 'package:flutter/material.dart';

import '../models.dart';
import '../parsers.dart';
import '../theme.dart';

/// Compact live status bar surfacing GPU VRAM/temperature/power, DDR5 RAM and
/// commit headroom, active GPU owner badge, model loading progress, backend
/// health indicators, and a global **Free All VRAM** button.
class PersistentTelemetryStrip extends StatelessWidget {
  /// Latest 1 Hz native hardware telemetry sample, or `null` while initializing.
  final NativeTelemetrySample? telemetry;

  /// Human-readable GPU ownership label from the VRAM arbiter.
  final String gpuOwnerLabel;

  /// Model ID currently loading into RAM/VRAM on `llama-swap`, or `null`.
  final String? loadingModelId;

  /// Wall-clock timestamp when [loadingModelId] began loading, or `null`.
  final DateTime? loadingStartedAt;

  /// Latest upstream loading stage message for [loadingModelId].
  final String loadingStage;

  /// Whether `llama-swap` (`:8080`) is currently reachable.
  final bool llamaSwapOnline;

  /// Whether ComfyUI (`:8188`) is currently reachable.
  final bool comfyOnline;

  /// Whether a global VRAM release is currently in progress.
  final bool freeingVram;

  /// Callback invoked when the user clicks **Free All VRAM**.
  final VoidCallback onFreeAllVram;

  /// Callback invoked when the user clicks the manual refresh icon.
  final VoidCallback onRefreshAll;

  /// Creates a [PersistentTelemetryStrip].
  const PersistentTelemetryStrip({
    super.key,
    required this.telemetry,
    required this.gpuOwnerLabel,
    this.loadingModelId,
    this.loadingStartedAt,
    this.loadingStage = '',
    required this.llamaSwapOnline,
    required this.comfyOnline,
    required this.freeingVram,
    required this.onFreeAllVram,
    required this.onRefreshAll,
  });

  @override
  Widget build(BuildContext context) {
    final t = telemetry;
    final vramPct = t?.vramPercent ?? 0;
    final gpuCol = vramPct >= 90
        ? AppColors.red
        : (vramPct >= 70 ? AppColors.amber : AppColors.green);
    final gpuBg = vramPct >= 90
        ? AppColors.redBg
        : (vramPct >= 70 ? AppColors.amberBg : AppColors.greenBg);

    final commitCritical = t?.isCommitCritical ?? false;
    final ramCol = commitCritical
        ? AppColors.red
        : ((t?.ramPercent ?? 0) >= 85 ? AppColors.amber : AppColors.blue);
    final ramBg = commitCritical
        ? AppColors.redBg
        : ((t?.ramPercent ?? 0) >= 85 ? AppColors.amberBg : AppColors.panelAlt);

    final gpuLabel = t == null || !t.gpuAvailable
        ? 'GPU: Initializing NVML...'
        : '${t.gpuName} · ${t.vramUsedGiB.toStringAsFixed(1)} / ${t.vramTotalGiB.toStringAsFixed(1)} GB · ${t.gpuTempC}°C · ${t.gpuPowerW.round()}W';

    final ramLabel = t == null || t.ramTotalGiB <= 0
        ? 'DDR5: --'
        : commitCritical
            ? 'DDR5 ${t.ramUsedGiB.toStringAsFixed(1)}/${t.ramTotalGiB.toStringAsFixed(1)} GB · LOW COMMIT ${t.commitAvailGiB.toStringAsFixed(1)} GB!'
            : 'DDR5 ${t.ramUsedGiB.toStringAsFixed(1)} / ${t.ramTotalGiB.toStringAsFixed(1)} GB';

    final isModelLoading = loadingModelId != null && loadingModelId!.isNotEmpty;
    final elapsedSec = isModelLoading && loadingStartedAt != null
        ? DateTime.now().difference(loadingStartedAt!).inSeconds.clamp(0, 3600)
        : 0;
    final loadingElapsed = elapsedSec > 0 ? ' · ${formatDuration(elapsedSec)}' : '';

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          decoration: BoxDecoration(
            color: AppColors.panel,
            border: isModelLoading
                ? null
                : const Border(bottom: BorderSide(color: AppColors.border)),
          ),
          child: Wrap(
            spacing: 10,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('VramDeck', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                  SizedBox(width: 6),
                  StatusPill(label: 'v3', color: AppColors.accent, background: AppColors.accentBg),
                ],
              ),
              StatusPill(label: gpuLabel, color: gpuCol, background: gpuBg),
              StatusPill(label: ramLabel, color: ramCol, background: ramBg),
              if (isModelLoading)
                Tooltip(
                  message: loadingStage.isNotEmpty
                      ? loadingStage
                      : 'Loading $loadingModelId into RAM/VRAM...',
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: AppColors.amberBg,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: AppColors.amber.withAlpha(150)),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const SizedBox(
                          width: 11,
                          height: 11,
                          child: CircularProgressIndicator(strokeWidth: 1.8, color: AppColors.amber),
                        ),
                        const SizedBox(width: 7),
                        Text(
                          'Loading: $loadingModelId$loadingElapsed',
                          style: const TextStyle(
                            color: AppColors.amber,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                )
              else
                StatusPill(
                  label: gpuOwnerLabel,
                  color: gpuOwnerLabel.startsWith('Idle') ? AppColors.muted : AppColors.accent,
                  background: gpuOwnerLabel.startsWith('Idle') ? AppColors.panelAlt : AppColors.accentBg,
                ),
              _HealthDot(label: ':8080', online: llamaSwapOnline),
              _HealthDot(label: ':8188', online: comfyOnline),
              FilledButton.tonalIcon(
                style: FilledButton.styleFrom(
                  backgroundColor: AppColors.redBg,
                  foregroundColor: AppColors.red,
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  minimumSize: Size.zero,
                ),
                onPressed: freeingVram ? null : onFreeAllVram,
                icon: Icon(freeingVram ? Icons.hourglass_top : Icons.cleaning_services_outlined, size: 15),
                label: Text(freeingVram ? 'Freeing...' : 'Free All VRAM', style: const TextStyle(fontSize: 12)),
              ),
              IconButton(
                tooltip: 'Refresh backends',
                visualDensity: VisualDensity.compact,
                onPressed: onRefreshAll,
                icon: const Icon(Icons.refresh, size: 18),
              ),
            ],
          ),
        ),
        if (isModelLoading)
          const LinearProgressIndicator(
            minHeight: 3,
            backgroundColor: AppColors.amberBg,
            color: AppColors.amber,
          ),
      ],
    );
  }
}

class _HealthDot extends StatelessWidget {
  final String label;
  final bool online;

  const _HealthDot({required this.label, required this.online});

  @override
  Widget build(BuildContext context) {
    final c = online ? AppColors.green : AppColors.red;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: AppColors.panelAlt,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppColors.border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(color: c, shape: BoxShape.circle),
          ),
          const SizedBox(width: 5),
          Text(label, style: TextStyle(fontSize: 11, color: online ? AppColors.text : AppColors.muted)),
        ],
      ),
    );
  }
}
