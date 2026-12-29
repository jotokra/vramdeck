/// Control plane monitoring view featuring 60-second rolling `fl_chart` graphs
/// for GPU, system RAM/commit/CPU/SSD, live LLM/ComfyUI inference telemetry,
/// and a filterable unified log console.
library;

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models.dart';
import '../parsers.dart';
import '../services/backend_adapter.dart';
import '../theme.dart';

/// Primary telemetry dashboard rendering live hardware graphs, per-process VRAM
/// attribution, inference gauges, and unified server logs.
class MonitorTab extends StatefulWidget {
  /// Rolling 60-second window of native hardware samples.
  final List<NativeTelemetrySample> history;

  /// Host CPU and memory metrics scraped from `llama-swap` `/metrics`.
  final LlamaSwapHostMetrics hostMetrics;

  /// Live LLM throughput and KV-cache metrics from `llama-server --metrics`.
  final LlamaCppInferenceMetrics llmMetrics;

  /// Execution slot snapshots from `/upstream/<model_id>/slots`.
  final List<LlamaSlotInfo> llmSlots;

  /// Live ComfyUI queue, sampling progress, and WebSocket latent preview.
  final ComfyExecutionProgress comfyProgress;

  /// Rolling prompt prefill speed history in tokens per second.
  final List<double> promptTpsHistory;

  /// Rolling token generation speed history in tokens per second.
  final List<double> decodeTpsHistory;

  /// Rolling aggregate host CPU utilization percentages.
  final List<double> cpuHistory;

  /// Unified chronological log entries from `llama-swap`, ComfyUI, and arbiter.
  final List<LogEntry> logs;

  /// Model ID currently loading on `llama-swap`, or `null` when idle/ready.
  final String? loadingModelId;

  /// Wall-clock timestamp when [loadingModelId] began loading.
  final DateTime? loadingStartedAt;

  /// Live upstream loading stage string for [loadingModelId].
  final String loadingStage;

  /// Whether ComfyUI is currently online (enables quick host-RAM release actions).
  final bool comfyOnline;

  /// Optional callback freeing cached ComfyUI VRAM and host RAM.
  final Future<void> Function()? onUnloadComfyUi;

  /// Optional callback restarting ComfyUI to release retained Python/PyTorch host RAM.
  final Future<void> Function()? onRestartComfyUi;

  /// Callback emitting short status feedback to the application footer.
  final void Function(String notice) onNotice;

  /// Creates the [MonitorTab] dashboard.
  const MonitorTab({
    super.key,
    required this.history,
    required this.hostMetrics,
    required this.llmMetrics,
    required this.llmSlots,
    required this.comfyProgress,
    required this.promptTpsHistory,
    required this.decodeTpsHistory,
    required this.cpuHistory,
    required this.logs,
    this.loadingModelId,
    this.loadingStartedAt,
    this.loadingStage = '',
    this.comfyOnline = false,
    this.onUnloadComfyUi,
    this.onRestartComfyUi,
    required this.onNotice,
  });

  @override
  State<MonitorTab> createState() => _MonitorTabState();
}

class _MonitorTabState extends State<MonitorTab> {
  String _logSourceFilter = 'all';
  String _logSearch = '';
  bool _followLogs = true;
  bool _logsExpanded = true;

  @override
  Widget build(BuildContext context) {
    final latest = widget.history.isEmpty ? null : widget.history.last;

    return ListView(
      padding: const EdgeInsets.all(18),
      children: [
        if (latest != null && latest.isCommitCritical)
          Container(
            margin: const EdgeInsets.only(bottom: 12),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: AppColors.redBg,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: AppColors.red),
            ),
            child: Row(
              children: [
                const Icon(Icons.warning_amber_rounded, color: AppColors.red, size: 20),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'Commit / Pagefile headroom low: only ${latest.commitAvailGiB.toStringAsFixed(1)} GiB remaining '
                    '(${latest.commitUsedGiB.toStringAsFixed(1)} / ${latest.commitTotalGiB.toStringAsFixed(1)} GiB used — '
                    '~${latest.pagefileTotalGiB.toStringAsFixed(1)} GiB Windows pagefile).',
                    style: const TextStyle(color: AppColors.red, fontSize: 12, fontWeight: FontWeight.w600),
                  ),
                ),
                if (widget.comfyOnline && widget.onUnloadComfyUi != null) ...[
                  const SizedBox(width: 8),
                  OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: AppColors.red,
                      side: BorderSide(color: AppColors.red.withAlpha(150)),
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      minimumSize: Size.zero,
                    ),
                    onPressed: widget.onUnloadComfyUi,
                    child: const Text('Free ComfyUI RAM', style: TextStyle(fontSize: 11.5)),
                  ),
                ],
                if (widget.comfyOnline && widget.onRestartComfyUi != null) ...[
                  const SizedBox(width: 6),
                  OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: AppColors.amber,
                      side: BorderSide(color: AppColors.amber.withAlpha(150)),
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      minimumSize: Size.zero,
                    ),
                    onPressed: widget.onRestartComfyUi,
                    child: const Text('Restart ComfyUI', style: TextStyle(fontSize: 11.5)),
                  ),
                ],
              ],
            ),
          ),
        LayoutBuilder(
          builder: (context, constraints) {
            final wide = constraints.maxWidth >= 1040;
            final gpuCard = _buildGpuCard(latest);
            final sysCard = _buildSystemCard(latest);
            final infCard = _buildInferenceCard();

            if (wide) {
              return Column(
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(child: gpuCard),
                      const SizedBox(width: 12),
                      Expanded(child: sysCard),
                    ],
                  ),
                  const SizedBox(height: 12),
                  infCard,
                ],
              );
            }
            return Column(
              children: [
                gpuCard,
                const SizedBox(height: 12),
                sysCard,
                const SizedBox(height: 12),
                infCard,
              ],
            );
          },
        ),
        const SizedBox(height: 12),
        _buildUnifiedLogConsole(),
      ],
    );
  }

  Widget _buildGpuCard(NativeTelemetrySample? latest) {
    final vramSpots = <FlSpot>[];
    final coreSpots = <FlSpot>[];
    final maxVram = latest?.vramTotalGiB ?? 16.0;
    for (var i = 0; i < widget.history.length; i++) {
      final s = widget.history[i];
      vramSpots.add(FlSpot(i.toDouble(), maxVram > 0 ? (s.vramUsedGiB / maxVram * 100).clamp(0, 100) : 0));
      coreSpots.add(FlSpot(i.toDouble(), s.gpuCoreUtilPercent.clamp(0, 100)));
    }

    final b = latest?.vramBuckets ?? const GpuProcessVramBuckets();

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    'GPU · ${latest?.gpuName ?? "RTX 4080 SUPER"}',
                    style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 15),
                  ),
                ),
                Text(
                  latest == null
                      ? '--'
                      : '${latest.vramUsedGiB.toStringAsFixed(2)} / ${latest.vramTotalGiB.toStringAsFixed(1)} GiB',
                  style: const TextStyle(color: AppColors.accent, fontWeight: FontWeight.w600, fontSize: 13),
                ),
              ],
            ),
            const SizedBox(height: 10),
            SizedBox(
              height: 145,
              child: _RollingDualChart(
                seriesA: vramSpots,
                colorA: AppColors.accent,
                seriesB: coreSpots,
                colorB: AppColors.green,
                maxY: 100,
                unitSuffix: '%',
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                _LegendChip(color: AppColors.accent, text: 'VRAM ${(latest?.vramPercent ?? 0).round()}%'),
                _LegendChip(color: AppColors.green, text: 'Core ${(latest?.gpuCoreUtilPercent ?? 0).round()}%'),
                _StatChip('${latest?.gpuTempC ?? 0}°C'),
                _StatChip('${(latest?.gpuPowerW ?? 0).round()}W / ${(latest?.gpuPowerLimitW ?? 320).round()}W'),
                _StatChip('${latest?.gpuGraphicsClockMHz ?? 0} MHz'),
                _StatChip('Fan ${latest?.gpuFanPercent ?? 0}%'),
              ],
            ),
            const SizedBox(height: 12),
            const Text('Per-Process Dedicated VRAM (Windows PDH)', style: TextStyle(color: AppColors.muted, fontSize: 11)),
            const SizedBox(height: 6),
            _StackedVramBar(buckets: b, totalGiB: latest?.vramTotalGiB ?? 16.0),
            const SizedBox(height: 6),
            Wrap(
              spacing: 10,
              runSpacing: 4,
              children: [
                _LegendChip(color: AppColors.accent, text: 'llama-server ${b.llamaServerGiB.toStringAsFixed(2)} GB'),
                _LegendChip(color: AppColors.blue, text: 'ComfyUI ${b.comfyUiGiB.toStringAsFixed(2)} GB'),
                _LegendChip(color: AppColors.amber, text: 'sd-server ${b.sdServerGiB.toStringAsFixed(2)} GB'),
                _LegendChip(color: AppColors.dim, text: 'Desktop ${b.desktopOtherGiB.toStringAsFixed(2)} GB'),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSystemCard(NativeTelemetrySample? latest) {
    final ramSpots = <FlSpot>[];
    final commitSpots = <FlSpot>[];
    final cpuSpots = <FlSpot>[];
    for (var i = 0; i < widget.history.length; i++) {
      final s = widget.history[i];
      ramSpots.add(FlSpot(i.toDouble(), s.ramPercent));
      commitSpots.add(FlSpot(i.toDouble(), s.commitPercent));
    }
    for (var i = 0; i < widget.cpuHistory.length; i++) {
      cpuSpots.add(FlSpot(i.toDouble(), widget.cpuHistory[i]));
    }

    final cDisk = latest?.diskC ?? const DiskSpaceInfo(drive: 'C:');
    final dDisk = latest?.diskD ?? const DiskSpaceInfo(drive: 'D:');

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Expanded(
                  child: Text('System · DDR5 RAM, Commit & Ryzen 7 9800X3D',
                      style: TextStyle(fontWeight: FontWeight.w600, fontSize: 15)),
                ),
                Text(
                  latest == null ? '--' : '${latest.ramUsedGiB.toStringAsFixed(1)} / ${latest.ramTotalGiB.toStringAsFixed(1)} GiB',
                  style: const TextStyle(color: AppColors.blue, fontWeight: FontWeight.w600, fontSize: 13),
                ),
              ],
            ),
            const SizedBox(height: 10),
            SizedBox(
              height: 145,
              child: _RollingDualChart(
                seriesA: ramSpots,
                colorA: AppColors.blue,
                seriesB: cpuSpots.isNotEmpty ? cpuSpots : commitSpots,
                colorB: cpuSpots.isNotEmpty ? AppColors.amber : AppColors.red,
                maxY: 100,
                unitSuffix: '%',
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                _LegendChip(color: AppColors.blue, text: 'RAM ${(latest?.ramPercent ?? 0).round()}%'),
                _LegendChip(
                  color: AppColors.amber,
                  text: 'CPU ${widget.hostMetrics.aggregateCpuPercent.toStringAsFixed(1)}% (${widget.hostMetrics.coreCpuPercents.length}T)',
                ),
                _StatChip(
                  'Commit ${(latest?.commitUsedGiB ?? 0).toStringAsFixed(1)} / ${(latest?.commitTotalGiB ?? 0).toStringAsFixed(1)} GiB '
                  '(Free ${(latest?.commitAvailGiB ?? 0).toStringAsFixed(1)} GiB)',
                  color: (latest?.isCommitCritical ?? false) ? AppColors.red : AppColors.muted,
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(child: _DiskBar(info: dDisk, highlight: true)),
                const SizedBox(width: 12),
                Expanded(child: _DiskBar(info: cDisk, highlight: false)),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildInferenceCard() {
    final llm = widget.llmMetrics;
    final comfy = widget.comfyProgress;
    final decodeSpots = [
      for (var i = 0; i < widget.decodeTpsHistory.length; i++) FlSpot(i.toDouble(), widget.decodeTpsHistory[i]),
    ];
    final promptSpots = [
      for (var i = 0; i < widget.promptTpsHistory.length; i++) FlSpot(i.toDouble(), widget.promptTpsHistory[i]),
    ];
    var maxTps = 80.0;
    for (final v in widget.decodeTpsHistory) {
      if (v > maxTps) maxTps = v * 1.2;
    }
    for (final v in widget.promptTpsHistory) {
      if (v > maxTps) maxTps = v * 1.1;
    }

    final isLlmLoading = widget.loadingModelId != null && widget.loadingModelId!.isNotEmpty;
    final loadElapsed = isLlmLoading && widget.loadingStartedAt != null
        ? DateTime.now().difference(widget.loadingStartedAt!).inSeconds.clamp(0, 3600)
        : 0;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final sideBySide = constraints.maxWidth >= 820;
            final llmCol = Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Text('Live LLM Inference (llama-server --metrics)',
                        style: TextStyle(fontWeight: FontWeight.w600, fontSize: 14)),
                    const Spacer(),
                    if (isLlmLoading)
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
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
                            const SizedBox(width: 6),
                            Text(
                              'Loading ${widget.loadingModelId}${loadElapsed > 0 ? " · ${formatDuration(loadElapsed)}" : ""}',
                              style: const TextStyle(
                                color: AppColors.amber,
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      )
                    else if (llm.modelId.isNotEmpty)
                      StatusPill(label: llm.modelId, color: AppColors.green, background: AppColors.greenBg)
                    else
                      const StatusPill(label: 'No LLM Loaded', color: AppColors.muted),
                  ],
                ),
                if (isLlmLoading) ...[
                  const SizedBox(height: 8),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: const LinearProgressIndicator(
                      minHeight: 6,
                      backgroundColor: AppColors.amberBg,
                      color: AppColors.amber,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    widget.loadingStage.isNotEmpty
                        ? widget.loadingStage
                        : 'Loading GGUF shards into pinned RAM & VRAM...',
                    style: const TextStyle(color: AppColors.amber, fontSize: 11.5),
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
                const SizedBox(height: 10),
                SizedBox(
                  height: 110,
                  child: _RollingDualChart(
                    seriesA: decodeSpots,
                    colorA: AppColors.green,
                    seriesB: promptSpots,
                    colorB: AppColors.blue,
                    maxY: maxTps,
                    unitSuffix: ' t/s',
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    _LegendChip(color: AppColors.green, text: 'Decode ${llm.predictedTokensPerSec.toStringAsFixed(1)} tok/s'),
                    _LegendChip(color: AppColors.blue, text: 'Prompt ${llm.promptTokensPerSec.toStringAsFixed(1)} tok/s'),
                    _StatChip('Slots processing: ${llm.requestsProcessing} · deferred: ${llm.requestsDeferred}'),
                  ],
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    const Text('128K KV-Cache:', style: TextStyle(color: AppColors.muted, fontSize: 12)),
                    const SizedBox(width: 10),
                    Expanded(
                      child: LinearProgressIndicator(
                        value: llm.kvCacheUsageRatio.clamp(0.0, 1.0),
                        minHeight: 8,
                        borderRadius: BorderRadius.circular(4),
                        backgroundColor: AppColors.panelAlt,
                        color: llm.kvCacheUsageRatio > 0.85 ? AppColors.amber : AppColors.accent,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Text('${(llm.kvCacheUsageRatio * 100).toStringAsFixed(1)}%',
                        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                  ],
                ),
              ],
            );

            final comfyCol = Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Text('ComfyUI Execution & Live Preview',
                        style: TextStyle(fontWeight: FontWeight.w600, fontSize: 14)),
                    const Spacer(),
                    StatusPill(
                      label: comfy.running
                          ? (comfy.maxStep > 0 ? 'Step ${comfy.step}/${comfy.maxStep}' : 'Running')
                          : 'Idle',
                      color: comfy.running ? AppColors.amber : AppColors.muted,
                      background: comfy.running ? AppColors.amberBg : AppColors.panelAlt,
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                LinearProgressIndicator(
                  value: comfy.running ? (comfy.maxStep > 0 ? comfy.progressRatio : null) : 0,
                  minHeight: 8,
                  borderRadius: BorderRadius.circular(4),
                  backgroundColor: AppColors.panelAlt,
                  color: AppColors.blue,
                ),
                const SizedBox(height: 8),
                Text(
                  comfy.running
                      ? '${comfy.activeNode}  ·  ${comfy.iterationsPerSec > 0 ? "${comfy.iterationsPerSec.toStringAsFixed(2)} it/s" : "warming up..."}  ·  Queue: ${comfy.queueRunningCount} active / ${comfy.queuePendingCount} pending'
                      : 'Ready for Qwen-Image 2.1 Omni v0.2, LTX-2.5, or Wan 2.2 jobs.',
                  style: const TextStyle(color: AppColors.muted, fontSize: 12),
                ),
                if (comfy.previewBytes != null) ...[
                  const SizedBox(height: 10),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: Image.memory(
                      comfy.previewBytes!,
                      height: 110,
                      fit: BoxFit.contain,
                      gaplessPlayback: true,
                    ),
                  ),
                ],
              ],
            );

            if (sideBySide) {
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(flex: 3, child: llmCol),
                  const SizedBox(width: 20),
                  Expanded(flex: 2, child: comfyCol),
                ],
              );
            }
            return Column(children: [llmCol, const Divider(height: 24), comfyCol]);
          },
        ),
      ),
    );
  }

  Widget _buildUnifiedLogConsole() {
    final q = _logSearch.trim().toLowerCase();
    final filtered = widget.logs.where((e) {
      if (_logSourceFilter != 'all' && e.source != _logSourceFilter) return false;
      if (q.isNotEmpty && !e.line.toLowerCase().contains(q)) return false;
      return true;
    }).toList();

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                InkWell(
                  onTap: () => setState(() => _logsExpanded = !_logsExpanded),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(_logsExpanded ? Icons.expand_more : Icons.chevron_right, size: 18),
                      const SizedBox(width: 4),
                      Text('Unified Live Logs (${filtered.length})',
                          style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14)),
                    ],
                  ),
                ),
                for (final src in const ['all', 'llama-swap', 'comfyui', 'arbiter', 'system'])
                  ChoiceChip(
                    label: Text(src),
                    selected: _logSourceFilter == src,
                    onSelected: (_) => setState(() => _logSourceFilter = src),
                  ),
                SizedBox(
                  width: 200,
                  child: TextField(
                    decoration: const InputDecoration(hintText: 'Filter logs...'),
                    onChanged: (v) => setState(() => _logSearch = v),
                  ),
                ),
                FilterChip(
                  label: Text(_followLogs ? 'Following' : 'Paused'),
                  selected: _followLogs,
                  onSelected: (_) => setState(() => _followLogs = !_followLogs),
                ),
                OutlinedButton(
                  onPressed: filtered.isEmpty
                      ? null
                      : () {
                          final text = filtered.map((e) => '[${e.source}] ${e.line}').join('\n');
                          Clipboard.setData(ClipboardData(text: text));
                          widget.onNotice('Copied ${filtered.length} log lines');
                        },
                  child: const Text('Copy'),
                ),
              ],
            ),
            if (_logsExpanded) ...[
              const SizedBox(height: 10),
              Container(
                height: 260,
                decoration: BoxDecoration(
                  color: AppColors.consoleBg,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: AppColors.border),
                ),
                child: filtered.isEmpty
                    ? const Center(child: Text('Waiting for live log events...', style: TextStyle(color: AppColors.muted)))
                    : SelectionArea(
                        child: ListView.builder(
                          padding: const EdgeInsets.all(10),
                          itemCount: filtered.length,
                          itemBuilder: (_, idx) {
                            final entry = filtered[_followLogs ? filtered.length - 1 - idx : idx];
                            final line = entry.line;
                            var col = AppColors.muted;
                            if (line.contains('ERROR') ||
                                line.contains('FATAL') ||
                                line.contains('OutOfMemoryError') ||
                                line.contains('CUDA out of memory') ||
                                line.contains('Traceback') ||
                                line.contains('Exception:')) {
                              col = AppColors.red;
                            } else if (line.contains('WARN')) {
                              col = AppColors.amber;
                            } else if (entry.source == 'arbiter') {
                              col = AppColors.accent;
                            } else if (entry.source == 'comfyui') {
                              col = AppColors.blue;
                            } else {
                              col = const Color(0xFFC2CCDE);
                            }
                            return Padding(
                              padding: const EdgeInsets.symmetric(vertical: 1),
                              child: Text(
                                '[${entry.source}] $line',
                                style: TextStyle(fontFamily: 'monospace', fontSize: 11.5, color: col),
                              ),
                            );
                          },
                        ),
                      ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _RollingDualChart extends StatelessWidget {
  final List<FlSpot> seriesA;
  final Color colorA;
  final List<FlSpot> seriesB;
  final Color colorB;
  final double maxY;
  final String unitSuffix;

  const _RollingDualChart({
    required this.seriesA,
    required this.colorA,
    required this.seriesB,
    required this.colorB,
    required this.maxY,
    required this.unitSuffix,
  });

  @override
  Widget build(BuildContext context) {
    final safeA = seriesA.isEmpty ? const [FlSpot(0, 0)] : seriesA;
    final safeB = seriesB.isEmpty ? const [FlSpot(0, 0)] : seriesB;
    return LineChart(
      LineChartData(
        minX: 0,
        maxX: 59,
        minY: 0,
        maxY: maxY,
        clipData: const FlClipData.all(),
        gridData: FlGridData(
          show: true,
          drawVerticalLine: false,
          horizontalInterval: maxY / 4,
          getDrawingHorizontalLine: (_) => const FlLine(color: AppColors.border, strokeWidth: 0.7),
        ),
        borderData: FlBorderData(show: false),
        titlesData: FlTitlesData(
          topTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
          rightTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
          bottomTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
          leftTitles: AxisTitles(
            sideTitles: SideTitles(
              showTitles: true,
              reservedSize: 42,
              interval: maxY / 2,
              getTitlesWidget: (v, _) => Text(
                '${v.round()}$unitSuffix',
                style: const TextStyle(color: AppColors.dim, fontSize: 10),
              ),
            ),
          ),
        ),
        lineTouchData: const LineTouchData(enabled: false),
        lineBarsData: [
          LineChartBarData(
            spots: safeA,
            isCurved: true,
            curveSmoothness: 0.25,
            color: colorA,
            barWidth: 2,
            dotData: const FlDotData(show: false),
            belowBarData: BarAreaData(show: true, color: colorA.withAlpha(38)),
          ),
          LineChartBarData(
            spots: safeB,
            isCurved: true,
            curveSmoothness: 0.25,
            color: colorB,
            barWidth: 1.7,
            dotData: const FlDotData(show: false),
          ),
        ],
      ),
      duration: Duration.zero,
    );
  }
}

class _StackedVramBar extends StatelessWidget {
  final GpuProcessVramBuckets buckets;
  final double totalGiB;

  const _StackedVramBar({required this.buckets, required this.totalGiB});

  @override
  Widget build(BuildContext context) {
    final cap = totalGiB > 0 ? totalGiB : 16.0;
    int flexFor(double g) => (g / cap * 1000).round().clamp(0, 1000);
    final fLlama = flexFor(buckets.llamaServerGiB);
    final fComfy = flexFor(buckets.comfyUiGiB);
    final fSd = flexFor(buckets.sdServerGiB);
    final fOther = flexFor(buckets.desktopOtherGiB);
    final fFree = (1000 - fLlama - fComfy - fSd - fOther).clamp(0, 1000);

    return ClipRRect(
      borderRadius: BorderRadius.circular(5),
      child: Container(
        height: 12,
        color: AppColors.panelAlt,
        child: Row(
          children: [
            if (fLlama > 0) Expanded(flex: fLlama, child: Container(color: AppColors.accent)),
            if (fComfy > 0) Expanded(flex: fComfy, child: Container(color: AppColors.blue)),
            if (fSd > 0) Expanded(flex: fSd, child: Container(color: AppColors.amber)),
            if (fOther > 0) Expanded(flex: fOther, child: Container(color: AppColors.dim)),
            if (fFree > 0) Expanded(flex: fFree, child: const SizedBox.shrink()),
          ],
        ),
      ),
    );
  }
}

class _DiskBar extends StatelessWidget {
  final DiskSpaceInfo info;
  final bool highlight;

  const _DiskBar({required this.info, required this.highlight});

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text('${info.drive} SSD', style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600)),
            const Spacer(),
            Text(
              info.totalGiB > 0 ? '${info.freeGiB.toStringAsFixed(0)} GB free' : '--',
              style: const TextStyle(color: AppColors.muted, fontSize: 11),
            ),
          ],
        ),
        const SizedBox(height: 4),
        LinearProgressIndicator(
          value: (info.usedPercent / 100).clamp(0.0, 1.0),
          minHeight: 7,
          borderRadius: BorderRadius.circular(4),
          backgroundColor: AppColors.panelAlt,
          color: info.freeGiB > 0 && info.freeGiB < 30
              ? AppColors.red
              : (highlight ? AppColors.accent : AppColors.blue),
        ),
      ],
    );
  }
}

class _LegendChip extends StatelessWidget {
  final Color color;
  final String text;

  const _LegendChip({required this.color, required this.text});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(width: 8, height: 8, decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
        const SizedBox(width: 5),
        Text(text, style: const TextStyle(fontSize: 11.5, color: AppColors.text)),
      ],
    );
  }
}

class _StatChip extends StatelessWidget {
  final String text;
  final Color color;

  const _StatChip(this.text, {this.color = AppColors.muted});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: AppColors.panelAlt,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: AppColors.border),
      ),
      child: Text(text, style: TextStyle(fontSize: 11, color: color)),
    );
  }
}
