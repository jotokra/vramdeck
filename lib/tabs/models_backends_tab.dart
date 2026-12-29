/// Backend service management, comment-preserving YAML preset editor with
/// agent harness synchronization, local GGUF model inventory, and Hugging Face
/// `hf_xet` downloader tab.
library;

import 'dart:io';

import 'package:flutter/material.dart';

import '../models.dart';
import '../parsers.dart';
import '../services/backend_adapter.dart';
import '../services/gguf_parser.dart';
import '../services/harness_sync_service.dart';
import '../services/hf_downloader.dart';
import '../services/local_ai_paths.dart';
import '../services/model_inventory.dart';
import '../services/windows_shell_ffi.dart';
import '../theme.dart';

/// Models and backends management tab uniting detached server lifecycle
/// controls, safe-diff configuration editing, local GGUF inspection, and
/// Hugging Face model downloads.
class ModelsBackendsTab extends StatefulWidget {
  /// Current health snapshot for `llama-swap` (`:8080`).
  final BackendHealth llamaSwapHealth;

  /// Current health snapshot for ComfyUI (`:8188`).
  final BackendHealth comfyHealth;

  /// Catalog of models configured in `llama-swap`.
  final List<ModelInfo> configuredModels;

  /// Identifiers of models currently active (`ready`) on `llama-swap`.
  final List<String> llamaSwapRunning;

  /// Identifier of a model currently loading on `llama-swap`, or `null`.
  final String? llamaSwapLoadingModel;

  /// Identifier of a model currently unloading on `llama-swap`, or `null`.
  final String? llamaSwapStoppingModel;

  /// Wall-clock timestamp when [llamaSwapLoadingModel] started loading.
  final DateTime? llamaSwapLoadingStartedAt;

  /// Latest loading stage parsed from upstream `llama-server` logs.
  final String llamaSwapLoadingStage;

  /// Live system and PyTorch VRAM stats from ComfyUI.
  final ComfySystemStats comfyStats;

  /// Absolute path to the active `llama-swap-config.yaml` file.
  final String yamlPath;

  /// Most recent local model directory scan snapshot, or `null` while loading.
  final ModelInventorySnapshot? inventory;

  /// Whether a local model directory rescan is currently running.
  final bool scanningInventory;

  /// Callback starting the detached `llama-swap` service.
  final Future<void> Function() onStartLlamaSwap;

  /// Callback restarting the detached `llama-swap` service.
  final Future<void> Function() onRestartLlamaSwap;

  /// Callback unloading active `llama-swap` models from VRAM.
  final Future<void> Function() onUnloadLlamaSwap;

  /// Callback warming a specific `llama-swap` preset by model ID.
  final Future<void> Function(String modelId) onLoadLlamaSwapModel;

  /// Callback starting the detached ComfyUI service.
  final Future<void> Function() onStartComfyUi;

  /// Callback restarting the detached ComfyUI service.
  final Future<void> Function() onRestartComfyUi;

  /// Callback freeing cached ComfyUI PyTorch VRAM.
  final Future<void> Function() onUnloadComfyUi;

  /// Callback rescanning local LLM and ComfyUI model directories.
  final Future<void> Function() onRescanInventory;

  /// Callback emitting short status notices to the application footer.
  final void Function(String notice) onNotice;

  /// Callback reporting errors in red in the footer and appending them to Monitor logs.
  final void Function(String error) onError;

  /// Callback waiting for `llama-swap` SSE confirmation after saving YAML.
  final Future<bool> Function() onAwaitLlamaSwapHotReload;

  /// Creates the [ModelsBackendsTab].
  const ModelsBackendsTab({
    super.key,
    required this.llamaSwapHealth,
    required this.comfyHealth,
    required this.configuredModels,
    required this.llamaSwapRunning,
    this.llamaSwapLoadingModel,
    this.llamaSwapStoppingModel,
    this.llamaSwapLoadingStartedAt,
    this.llamaSwapLoadingStage = '',
    required this.comfyStats,
    required this.yamlPath,
    required this.inventory,
    required this.scanningInventory,
    required this.onStartLlamaSwap,
    required this.onRestartLlamaSwap,
    required this.onUnloadLlamaSwap,
    required this.onLoadLlamaSwapModel,
    required this.onStartComfyUi,
    required this.onRestartComfyUi,
    required this.onUnloadComfyUi,
    required this.onRescanInventory,
    required this.onNotice,
    required this.onError,
    required this.onAwaitLlamaSwapHotReload,
  });

  @override
  State<ModelsBackendsTab> createState() => _ModelsBackendsTabState();
}

class _ModelsBackendsTabState extends State<ModelsBackendsTab> {
  final _syncService = HarnessSyncService();
  final _hfService = HfDownloaderService();

  // Inventory filter
  String _invCategory = 'All';
  String _invSearch = '';

  // YAML Preset editor state
  List<LlamaSwapPreset> _yamlPresets = const [];
  String _selectedPresetId = '';
  bool _creatingNew = false;
  final _idCtrl = TextEditingController();
  final _aliasesCtrl = TextEditingController();
  final _cmdCtrl = TextEditingController();
  final _ttlCtrl = TextEditingController(text: '900');
  final _ctxCtrl = TextEditingController(text: '131072');
  final _moeShareCtrl = TextEditingController();
  final _tempCtrl = TextEditingController(text: '1.0');
  final _minPCtrl = TextEditingController(text: '0.005');
  String _reasoningEffort = 'high';
  bool _metricsEnabled = true;

  // Hugging Face downloader state
  final _hfQueryCtrl = TextEditingController(text: 'gguf');
  List<HfRepoSummary> _hfResults = const [];
  bool _hfSearching = false;
  String _selectedHfRepo = '';
  List<HfRepoFile> _hfRepoFiles = const [];
  bool _hfLoadingFiles = false;
  String _hfTargetCategory = HfDownloaderService.targetCategories.keys.first;
  HfDownloadHandle? _activeDownload;
  HfDownloadProgress? _downloadProgress;

  @override
  void initState() {
    super.initState();
    _loadYamlPresets();
  }

  @override
  void dispose() {
    _idCtrl.dispose();
    _aliasesCtrl.dispose();
    _cmdCtrl.dispose();
    _ttlCtrl.dispose();
    _ctxCtrl.dispose();
    _moeShareCtrl.dispose();
    _tempCtrl.dispose();
    _minPCtrl.dispose();
    _hfQueryCtrl.dispose();
    _activeDownload?.cancel();
    _hfService.dispose();
    super.dispose();
  }

  Future<void> _loadYamlPresets() async {
    try {
      final f = File(widget.yamlPath);
      if (!await f.exists()) return;
      final text = await f.readAsString();
      final parsed = _syncService.parsePresetsFromYaml(text);
      if (!mounted) return;
      setState(() {
        _yamlPresets = parsed;
        if (parsed.isNotEmpty && (_selectedPresetId.isEmpty || !parsed.any((p) => p.id == _selectedPresetId))) {
          _applyPresetToForm(parsed.first);
        }
      });
    } catch (_) {}
  }

  void _applyPresetToForm(LlamaSwapPreset p) {
    _creatingNew = false;
    _selectedPresetId = p.id;
    _idCtrl.text = p.id;
    _aliasesCtrl.text = p.aliases.join(', ');
    _cmdCtrl.text = p.cmd;
    _ttlCtrl.text = '${p.ttl}';
    _ctxCtrl.text = '${p.contextLength}';
    _moeShareCtrl.text = p.moeCacheCpuShare;
    _tempCtrl.text = '${p.temperature}';
    _minPCtrl.text = '${p.minP}';
    final eff = p.reasoningEffort;
    _reasoningEffort = const {'low', 'high', 'max'}.contains(eff) ? eff : 'none';
    _metricsEnabled = p.hasMetricsFlag;
  }

  void _startNewPreset() {
    setState(() {
      _creatingNew = true;
      _selectedPresetId = '';
      _idCtrl.text = 'custom-llm-preset';
      _aliasesCtrl.text = '';
      _cmdCtrl.text = r'${llama_server} ${mistral5_base_args} --reasoning-effort high';
      _ttlCtrl.text = '900';
      _ctxCtrl.text = '131072';
      _moeShareCtrl.text = '0.50';
      _tempCtrl.text = '1.0';
      _minPCtrl.text = '0.005';
      _reasoningEffort = 'high';
      _metricsEnabled = true;
    });
  }

  void _syncControlsIntoCmd() {
    var cmd = _cmdCtrl.text.trim();
    if (!cmd.contains('sd_server') && !cmd.contains('sd-server')) {
      cmd = LlamaSwapPreset.setFlagInCmd(
        cmd,
        '--reasoning-effort',
        _reasoningEffort == 'none' ? null : _reasoningEffort,
      );
      if (_moeShareCtrl.text.trim().isNotEmpty) {
        cmd = LlamaSwapPreset.setFlagInCmd(cmd, '--moe-cache-cpu-share', _moeShareCtrl.text.trim());
      }
      if (!cmd.contains('mistral5_base_args') && !cmd.contains('mistral5_uncensored_args')) {
        cmd = LlamaSwapPreset.setFlagInCmd(cmd, '-c', _ctxCtrl.text.trim());
        cmd = LlamaSwapPreset.setFlagInCmd(cmd, '--temp', _tempCtrl.text.trim());
        cmd = LlamaSwapPreset.setFlagInCmd(cmd, '--min-p', _minPCtrl.text.trim());
        cmd = LlamaSwapPreset.setBooleanFlagInCmd(cmd, '--metrics', _metricsEnabled);
      }
    }
    setState(() => _cmdCtrl.text = cmd);
  }

  Future<void> _previewAndSaveYamlPreset() async {
    final id = _idCtrl.text.trim();
    if (id.isEmpty) {
      widget.onError('Preset ID cannot be empty');
      return;
    }
    final f = File(widget.yamlPath);
    final original = await f.exists() ? await f.readAsString() : '';
    final existing = _yamlPresets.where((p) => p.id == id).firstOrNull;
    final aliases = _aliasesCtrl.text
        .split(',')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    final preset = LlamaSwapPreset(
      id: id,
      aliases: aliases,
      cmd: _cmdCtrl.text.trim(),
      ttl: int.tryParse(_ttlCtrl.text.trim()) ?? 900,
      unloadTimeout: existing?.unloadTimeout ?? 30,
      checkEndpoint: existing?.checkEndpoint ?? '',
    );
    final updated = _syncService.upsertPresetInYaml(original, preset);
    final preview = FileDiffPreview(
      label: 'llama-swap-config.yaml',
      filePath: widget.yamlPath,
      originalContent: original,
      updatedContent: updated,
      diffLines: HarnessSyncService.computeUnifiedDiff(original, updated),
    );
    if (!preview.hasChanges) {
      widget.onNotice('No changes detected in llama-swap-config.yaml');
      return;
    }
    if (!mounted) return;
    final confirmed = await _showDiffPreviewDialog(
      title: 'Confirm llama-swap-config.yaml Update',
      previews: [preview],
    );
    if (confirmed != true) return;

    final bak = await _syncService.saveWithTimestampedBackup(widget.yamlPath, updated);
    await _loadYamlPresets();
    final reloaded = await widget.onAwaitLlamaSwapHotReload();
    widget.onNotice(
      'Saved YAML (backup: ${bak.split(r'\').last}) · '
      '${reloaded ? "llama-swap SSE hot-reload confirmed" : "saved cleanly"}',
    );
  }

  Future<void> _previewAndSyncHarnesses() async {
    try {
      final previews = await _syncService.buildHarnessSyncPreviews(yamlPath: widget.yamlPath);
      if (!mounted) return;
      final changed = previews.where((p) => p.hasChanges).toList();
      if (changed.isEmpty) {
        widget.onNotice('pi, Mistral Vibe, and Goose are already in sync with llama-swap-config.yaml');
        return;
      }
      final confirmed = await _showDiffPreviewDialog(
        title: 'Sync Agent Harnesses (pi · Mistral Vibe · Goose)',
        previews: previews,
      );
      if (confirmed != true) return;

      var count = 0;
      for (final p in changed) {
        await _syncService.saveWithTimestampedBackup(p.filePath, p.updatedContent);
        count++;
      }
      widget.onNotice('Synced $count harness config(s) with timestamped .bak backups');
    } catch (e) {
      widget.onError('Harness sync failed: $e');
    }
  }

  Future<bool?> _showDiffPreviewDialog({
    required String title,
    required List<FileDiffPreview> previews,
  }) {
    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppColors.panel,
        title: Row(
          children: [
            const Icon(Icons.difference_outlined, color: AppColors.accent, size: 20),
            const SizedBox(width: 8),
            Expanded(child: Text(title, style: const TextStyle(fontSize: 16))),
          ],
        ),
        content: SizedBox(
          width: 780,
          height: 500,
          child: ListView.separated(
            itemCount: previews.length,
            separatorBuilder: (_, __) => const SizedBox(height: 12),
            itemBuilder: (_, idx) {
              final p = previews[idx];
              return Container(
                decoration: BoxDecoration(
                  color: AppColors.consoleBg,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: AppColors.border),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                      decoration: const BoxDecoration(
                        color: AppColors.panelAlt,
                        borderRadius: BorderRadius.vertical(top: Radius.circular(8)),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              '${p.label}  —  ${p.filePath}',
                              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          if (!p.hasChanges)
                            const StatusPill(label: 'No changes', color: AppColors.muted)
                          else ...[
                            StatusPill(label: '+${p.addedCount}', color: AppColors.green, background: AppColors.greenBg),
                            const SizedBox(width: 6),
                            StatusPill(label: '-${p.removedCount}', color: AppColors.red, background: AppColors.redBg),
                          ],
                        ],
                      ),
                    ),
                    if (p.hasChanges)
                      Padding(
                        padding: const EdgeInsets.all(10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            for (final line in p.diffLines)
                              Container(
                                width: double.infinity,
                                color: line.kind == DiffLineKind.added
                                    ? AppColors.greenBg.withAlpha(140)
                                    : (line.kind == DiffLineKind.removed
                                        ? AppColors.redBg.withAlpha(140)
                                        : Colors.transparent),
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                                child: Text(
                                  '${line.kind == DiffLineKind.added ? "+" : (line.kind == DiffLineKind.removed ? "-" : " ")} ${line.text}',
                                  style: TextStyle(
                                    fontFamily: 'monospace',
                                    fontSize: 11.5,
                                    color: line.kind == DiffLineKind.added
                                        ? AppColors.green
                                        : (line.kind == DiffLineKind.removed ? AppColors.red : AppColors.muted),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                  ],
                ),
              );
            },
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton.icon(
            onPressed: () => Navigator.pop(ctx, true),
            icon: const Icon(Icons.save_outlined, size: 16),
            label: const Text('Create .bak & Save'),
          ),
        ],
      ),
    );
  }

  Future<void> _inspectGgufFile(LocalModelFile file) async {
    final header = await GgufHeader.parseFile(file.path);
    if (!mounted) return;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppColors.panel,
        title: Text(file.name, style: const TextStyle(fontSize: 15)),
        content: SizedBox(
          width: 600,
          child: !header.valid
              ? Text('Could not parse GGUF header: ${header.error}', style: const TextStyle(color: AppColors.red))
              : SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          StatusPill(label: 'GGUF v${header.version}', color: AppColors.accent, background: AppColors.accentBg),
                          if (header.architecture.isNotEmpty)
                            StatusPill(label: 'Arch: ${header.architecture}', color: AppColors.blue),
                          StatusPill(label: 'Quant: ${header.quantization}', color: AppColors.green, background: AppColors.greenBg),
                          if (header.contextLength != null)
                            StatusPill(label: 'Ctx: ${header.contextLength}', color: AppColors.amber, background: AppColors.amberBg),
                          if (header.blockCount != null)
                            StatusPill(label: 'Layers: ${header.blockCount}', color: AppColors.text),
                          if (header.expertCount != null)
                            StatusPill(
                              label: 'MoE: ${header.expertUsedCount ?? "?"}/${header.expertCount} experts',
                              color: AppColors.accent,
                            ),
                          StatusPill(
                            label: 'Shards: ${header.shardIndex}/${header.shardCount}',
                            color: AppColors.muted,
                          ),
                          StatusPill(label: 'Tensors: ${header.tensorCount}', color: AppColors.muted),
                        ],
                      ),
                      const SizedBox(height: 12),
                      if (header.name.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: Text('Model Name: ${header.name}', style: const TextStyle(fontWeight: FontWeight.w600)),
                        ),
                      Text('Path: ${file.path}', style: const TextStyle(color: AppColors.muted, fontSize: 11.5)),
                      const SizedBox(height: 10),
                      Container(
                        constraints: const BoxConstraints(maxHeight: 280),
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: AppColors.consoleBg,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: AppColors.border),
                        ),
                        child: ListView(
                          shrinkWrap: true,
                          children: [
                            for (final e in header.metadata.entries)
                              Padding(
                                padding: const EdgeInsets.symmetric(vertical: 2),
                                child: Text(
                                  '${e.key} = ${e.value}',
                                  style: const TextStyle(fontFamily: 'monospace', fontSize: 11, color: AppColors.muted),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Close')),
        ],
      ),
    );
  }

  void _openUrl(String url) {
    if (!WindowsShell.open(url)) {
      widget.onError('Could not open URL: $url');
    }
  }

  Future<void> _searchHf() async {
    final q = _hfQueryCtrl.text.trim();
    if (q.isEmpty) return;
    setState(() {
      _hfSearching = true;
      _selectedHfRepo = '';
      _hfRepoFiles = const [];
    });
    try {
      final results = await _hfService.searchModels(q);
      if (!mounted) return;
      setState(() => _hfResults = results);
    } catch (e) {
      widget.onError('HF Search error: $e');
    } finally {
      if (mounted) setState(() => _hfSearching = false);
    }
  }

  Future<void> _selectHfRepo(String repoId) async {
    setState(() {
      _selectedHfRepo = repoId;
      _hfLoadingFiles = true;
      _hfRepoFiles = const [];
    });
    try {
      final files = await _hfService.listRepoFiles(repoId);
      if (!mounted) return;
      setState(() => _hfRepoFiles = files);
    } catch (e) {
      widget.onError('Could not list repo files: $e');
    } finally {
      if (mounted) setState(() => _hfLoadingFiles = false);
    }
  }

  Future<void> _downloadHfFile(HfRepoFile file) async {
    if (_activeDownload != null) {
      widget.onError('A download is already in progress. Cancel it first.');
      return;
    }
    final destDir = _hfService.resolveDestinationDir(_hfTargetCategory, _selectedHfRepo);
    try {
      final handle = await _hfService.startDownload(
        repoId: _selectedHfRepo,
        filename: file.filename,
        expectedBytes: file.sizeBytes,
        destinationDir: destDir,
        onProgress: (prog) {
          if (!mounted) return;
          setState(() {
            _downloadProgress = prog;
            if (prog.status == 'done' || prog.status == 'error' || prog.status == 'cancelled') {
              _activeDownload = null;
            }
          });
          if (prog.status == 'done') {
            widget.onNotice('Downloaded ${file.filename} -> ${prog.destPath}');
            widget.onRescanInventory();
          } else if (prog.status == 'error') {
            widget.onError('Download failed: ${prog.message}');
          }
        },
      );
      if (mounted) setState(() => _activeDownload = handle);
    } catch (e) {
      widget.onError('Download error: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(18),
      children: [
        _buildBackendServiceCards(),
        const SizedBox(height: 14),
        _buildYamlEditorAndHarnessSync(),
        const SizedBox(height: 14),
        _buildLocalInventoryCard(),
        const SizedBox(height: 14),
        _buildHuggingFaceDownloaderCard(),
      ],
    );
  }

  Widget _buildBackendServiceCards() {
    final loadingId = widget.llamaSwapLoadingModel;
    final stoppingId = widget.llamaSwapStoppingModel;
    final isLoading = loadingId != null && loadingId.isNotEmpty;
    final elapsedSec = isLoading && widget.llamaSwapLoadingStartedAt != null
        ? DateTime.now().difference(widget.llamaSwapLoadingStartedAt!).inSeconds.clamp(0, 3600)
        : 0;
    final elapsedSuffix = elapsedSec > 0 ? ' · ${formatDuration(elapsedSec)}' : '';

    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 900;
        final swapCard = _ServiceCard(
          title: 'llama-swap (:8080)',
          subtitle: 'llama.cpp LLMs + stable-diffusion.cpp sd-server',
          health: widget.llamaSwapHealth,
          taskName: 'LocalAI-LlamaSwap',
          loadedSummary: isLoading
              ? 'Loading: $loadingId$elapsedSuffix'
              : (stoppingId != null && stoppingId.isNotEmpty
                  ? 'Unloading: $stoppingId...'
                  : (widget.llamaSwapRunning.isEmpty
                      ? 'Idle — 0 models loaded'
                      : 'Loaded: ${widget.llamaSwapRunning.join(", ")}')),
          loadedSummaryHighlight: isLoading ? AppColors.amber : null,
          onStart: widget.onStartLlamaSwap,
          onRestart: widget.onRestartLlamaSwap,
          onUnload: widget.onUnloadLlamaSwap,
          onOpenUi: () => _openUrl('http://127.0.0.1:8080/ui/'),
          extraChild: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (isLoading) ...[
                Container(
                  margin: const EdgeInsets.only(bottom: 10),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: AppColors.amberBg,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: AppColors.amber.withAlpha(140)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const SizedBox(
                            width: 13,
                            height: 13,
                            child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.amber),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'Loading $loadingId$elapsedSuffix',
                              style: const TextStyle(
                                color: AppColors.amber,
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(3),
                        child: const LinearProgressIndicator(
                          minHeight: 5,
                          backgroundColor: AppColors.panelAlt,
                          color: AppColors.amber,
                        ),
                      ),
                      const SizedBox(height: 5),
                      Text(
                        widget.llamaSwapLoadingStage.isNotEmpty
                            ? widget.llamaSwapLoadingStage
                            : 'Reading GGUF weights into RAM & VRAM (95B MoE models take ~1m 45s)...',
                        style: const TextStyle(color: AppColors.text, fontSize: 11),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
              ],
              if (widget.configuredModels.isNotEmpty)
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final m in widget.configuredModels)
                      Builder(builder: (_) {
                        final chipLoading = m.isLoading || m.id == loadingId;
                        final chipStopping = m.isStopping || m.id == stoppingId;
                        final busyOther = (isLoading || (stoppingId != null && stoppingId.isNotEmpty)) && !chipLoading;
                        return ActionChip(
                          avatar: chipLoading
                              ? const SizedBox(
                                  width: 13,
                                  height: 13,
                                  child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.amber),
                                )
                              : chipStopping
                                  ? const SizedBox(
                                      width: 13,
                                      height: 13,
                                      child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.muted),
                                    )
                                  : Icon(
                                      m.loaded ? Icons.check_circle : Icons.play_arrow_rounded,
                                      size: 15,
                                      color: m.loaded ? AppColors.green : AppColors.muted,
                                    ),
                          label: Text(
                            chipLoading
                                ? '${m.id} (loading...)'
                                : (chipStopping ? '${m.id} (unloading...)' : m.id),
                            style: TextStyle(
                              fontSize: 11,
                              color: chipLoading ? AppColors.amber : null,
                              fontWeight: chipLoading ? FontWeight.w600 : null,
                            ),
                          ),
                          backgroundColor: chipLoading
                              ? AppColors.amberBg
                              : (m.loaded ? AppColors.greenBg : AppColors.panelAlt),
                          onPressed: (chipLoading || chipStopping || busyOther)
                              ? null
                              : () => m.loaded ? widget.onUnloadLlamaSwap() : widget.onLoadLlamaSwapModel(m.id),
                        );
                      }),
                  ],
                ),
            ],
          ),
        );

        final comfyCard = _ServiceCard(
          title: 'ComfyUI (:8188)',
          subtitle: widget.comfyStats.online
              ? 'ComfyUI ${widget.comfyStats.version} · PyTorch ${widget.comfyStats.pytorchVersion}'
              : 'Qwen-Image 2.1 Omni · LTX-2.5 · Wan 2.2',
          health: widget.comfyHealth,
          taskName: 'LocalAI-ComfyUI',
          loadedSummary: widget.comfyStats.online
              ? 'Torch VRAM: ${widget.comfyStats.torchVramTotalGiB.toStringAsFixed(2)} GiB · Free: ${widget.comfyStats.vramFreeGiB.toStringAsFixed(1)} GiB'
              : 'Offline',
          onStart: widget.onStartComfyUi,
          onRestart: widget.onRestartComfyUi,
          onUnload: widget.onUnloadComfyUi,
          onOpenUi: () => _openUrl('http://127.0.0.1:8188/'),
        );

        if (wide) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: swapCard),
              const SizedBox(width: 12),
              Expanded(child: comfyCard),
            ],
          );
        }
        return Column(children: [swapCard, const SizedBox(height: 12), comfyCard]);
      },
    );
  }

  Widget _buildYamlEditorAndHarnessSync() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 10,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                const Text('llama-swap-config.yaml Preset Editor & Harness Sync',
                    style: TextStyle(fontWeight: FontWeight.w600, fontSize: 15)),
                const StatusPill(label: 'Comment-Preserving · .bak Safety', color: AppColors.green, background: AppColors.greenBg),
                OutlinedButton.icon(
                  onPressed: _startNewPreset,
                  icon: const Icon(Icons.add, size: 16),
                  label: const Text('New Preset'),
                ),
                FilledButton.tonalIcon(
                  onPressed: _previewAndSyncHarnesses,
                  icon: const Icon(Icons.sync, size: 16),
                  label: const Text('Sync to pi, Mistral Vibe & Goose'),
                ),
              ],
            ),
            const SizedBox(height: 12),
            if (_yamlPresets.isNotEmpty)
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final p in _yamlPresets)
                    ChoiceChip(
                      label: Text(p.id, style: const TextStyle(fontSize: 11.5)),
                      selected: !_creatingNew && _selectedPresetId == p.id,
                      onSelected: (_) => setState(() => _applyPresetToForm(p)),
                    ),
                ],
              ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  flex: 2,
                  child: TextField(
                    controller: _idCtrl,
                    decoration: const InputDecoration(labelText: 'Preset ID'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  flex: 3,
                  child: TextField(
                    controller: _aliasesCtrl,
                    decoration: const InputDecoration(labelText: 'Aliases (comma-separated)'),
                  ),
                ),
                const SizedBox(width: 10),
                SizedBox(
                  width: 100,
                  child: TextField(
                    controller: _ttlCtrl,
                    decoration: const InputDecoration(labelText: 'TTL (s)'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                SizedBox(
                  width: 170,
                  child: DropdownButtonFormField<String>(
                    initialValue: _reasoningEffort,
                    decoration: const InputDecoration(labelText: '--reasoning-effort'),
                    items: const [
                      DropdownMenuItem(value: 'low', child: Text('low')),
                      DropdownMenuItem(value: 'high', child: Text('high')),
                      DropdownMenuItem(value: 'max', child: Text('max')),
                      DropdownMenuItem(value: 'none', child: Text('(none)')),
                    ],
                    onChanged: (v) {
                      if (v == null) return;
                      setState(() => _reasoningEffort = v);
                      _syncControlsIntoCmd();
                    },
                  ),
                ),
                SizedBox(
                  width: 150,
                  child: TextField(
                    controller: _moeShareCtrl,
                    decoration: const InputDecoration(labelText: '--moe-cache-cpu-share'),
                    onSubmitted: (_) => _syncControlsIntoCmd(),
                  ),
                ),
                SizedBox(
                  width: 120,
                  child: TextField(
                    controller: _ctxCtrl,
                    decoration: const InputDecoration(labelText: 'Context (-c)'),
                    onSubmitted: (_) => _syncControlsIntoCmd(),
                  ),
                ),
                SizedBox(
                  width: 90,
                  child: TextField(
                    controller: _tempCtrl,
                    decoration: const InputDecoration(labelText: '--temp'),
                    onSubmitted: (_) => _syncControlsIntoCmd(),
                  ),
                ),
                SizedBox(
                  width: 95,
                  child: TextField(
                    controller: _minPCtrl,
                    decoration: const InputDecoration(labelText: '--min-p'),
                    onSubmitted: (_) => _syncControlsIntoCmd(),
                  ),
                ),
                FilterChip(
                  label: const Text('--metrics'),
                  selected: _metricsEnabled,
                  onSelected: (v) {
                    setState(() => _metricsEnabled = v);
                    _syncControlsIntoCmd();
                  },
                ),
                OutlinedButton(
                  onPressed: _syncControlsIntoCmd,
                  child: const Text('Apply Flags to cmd'),
                ),
              ],
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _cmdCtrl,
              maxLines: 3,
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
              decoration: const InputDecoration(labelText: 'Command (cmd)'),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                FilledButton.icon(
                  onPressed: _previewAndSaveYamlPreset,
                  icon: const Icon(Icons.difference_outlined, size: 16),
                  label: const Text('Preview Diff & Save YAML'),
                ),
                const SizedBox(width: 10),
                Text('Target: ${widget.yamlPath}', style: const TextStyle(color: AppColors.muted, fontSize: 11.5)),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLocalInventoryCard() {
    final inv = widget.inventory;
    final categories = ['All', 'LLM', ...ModelInventoryService.comfySubdirs];
    final q = _invSearch.trim().toLowerCase();
    final filtered = (inv?.files ?? const <LocalModelFile>[]).where((f) {
      if (_invCategory != 'All' && f.category != _invCategory) return false;
      if (q.isNotEmpty && !f.name.toLowerCase().contains(q) && !f.subfolder.toLowerCase().contains(q)) {
        return false;
      }
      return true;
    }).toList();

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text('Unified Model Library (${LocalAiPaths.aiRoot}) & Pure-Dart GGUF Inspector',
                      style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 15)),
                ),
                if (inv != null)
                  StatusPill(
                    label: '${inv.files.length} files · ${formatBytesGiB(inv.totalBytes)}',
                    color: AppColors.blue,
                  ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  onPressed: widget.scanningInventory ? null : widget.onRescanInventory,
                  icon: const Icon(Icons.refresh, size: 15),
                  label: Text(widget.scanningInventory ? 'Scanning...' : 'Rescan'),
                ),
              ],
            ),
            const SizedBox(height: 10),
            if (inv != null)
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final cat in categories)
                    ChoiceChip(
                      label: Text(
                        cat == 'All'
                            ? 'All'
                            : '$cat (${formatBytesGiB(inv.categoryBytes[cat] ?? 0)})',
                        style: const TextStyle(fontSize: 11),
                      ),
                      selected: _invCategory == cat,
                      onSelected: (_) => setState(() => _invCategory = cat),
                    ),
                ],
              ),
            const SizedBox(height: 10),
            TextField(
              decoration: const InputDecoration(
                hintText: 'Filter local models by filename or folder...',
                prefixIcon: Icon(Icons.search, size: 18),
              ),
              onChanged: (v) => setState(() => _invSearch = v),
            ),
            const SizedBox(height: 10),
            Container(
              constraints: const BoxConstraints(maxHeight: 280),
              decoration: BoxDecoration(
                color: AppColors.consoleBg,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: AppColors.border),
              ),
              child: filtered.isEmpty
                  ? const Padding(
                      padding: EdgeInsets.all(18),
                      child: Center(child: Text('No local models match filter.', style: TextStyle(color: AppColors.muted))),
                    )
                  : ListView.separated(
                      shrinkWrap: true,
                      itemCount: filtered.length,
                      separatorBuilder: (_, __) => const Divider(height: 1, color: AppColors.border),
                      itemBuilder: (_, i) {
                        final f = filtered[i];
                        return ListTile(
                          dense: true,
                          title: Text(f.name, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500)),
                          subtitle: Text(
                            '${f.category}${f.subfolder.isNotEmpty ? " · ${f.subfolder}" : ""}',
                            style: const TextStyle(color: AppColors.muted, fontSize: 11),
                          ),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(formatBytesGiB(f.sizeBytes),
                                  style: const TextStyle(color: AppColors.text, fontSize: 12)),
                              const SizedBox(width: 8),
                              if (f.isGguf)
                                FilledButton.tonal(
                                  style: FilledButton.styleFrom(
                                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                    minimumSize: Size.zero,
                                  ),
                                  onPressed: () => _inspectGgufFile(f),
                                  child: const Text('Inspect GGUF', style: TextStyle(fontSize: 11)),
                                ),
                            ],
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHuggingFaceDownloaderCard() {
    final prog = _downloadProgress;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Text('Hugging Face Search & hf_xet Downloader',
                    style: TextStyle(fontWeight: FontWeight.w600, fontSize: 15)),
                SizedBox(width: 8),
                StatusPill(label: 'hf_xet · Zero-Dup Staging', color: AppColors.accent, background: AppColors.accentBg),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  flex: 3,
                  child: TextField(
                    controller: _hfQueryCtrl,
                    decoration: const InputDecoration(hintText: 'Search Hugging Face repos (e.g. mistral gguf, qwen image, ltx)...'),
                    onSubmitted: (_) => _searchHf(),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  flex: 2,
                  child: DropdownButtonFormField<String>(
                    initialValue: _hfTargetCategory,
                    decoration: const InputDecoration(labelText: 'Destination Category'),
                    items: [
                      for (final k in HfDownloaderService.targetCategories.keys)
                        DropdownMenuItem(value: k, child: Text(k, overflow: TextOverflow.ellipsis)),
                    ],
                    onChanged: (v) {
                      if (v != null) setState(() => _hfTargetCategory = v);
                    },
                  ),
                ),
                const SizedBox(width: 10),
                FilledButton.icon(
                  onPressed: _hfSearching ? null : _searchHf,
                  icon: const Icon(Icons.search, size: 16),
                  label: Text(_hfSearching ? 'Searching...' : 'Search'),
                ),
              ],
            ),
            if (prog != null) ...[
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: AppColors.panelAlt,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: AppColors.border),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '${prog.repoId} / ${prog.filename} (${prog.status})',
                            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (_activeDownload != null)
                          TextButton(
                            onPressed: () => _activeDownload?.cancel(),
                            child: const Text('Cancel', style: TextStyle(color: AppColors.red)),
                          ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    LinearProgressIndicator(
                      value: prog.status == 'done' ? 1.0 : (prog.totalBytes > 0 ? prog.fraction : null),
                      minHeight: 7,
                      borderRadius: BorderRadius.circular(4),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${formatBytesGiB(prog.downloadedBytes)} / ${formatBytesGiB(prog.totalBytes)} · '
                      '${prog.speedMBps.toStringAsFixed(1)} MB/s${prog.message.isNotEmpty ? " · ${prog.message}" : ""}',
                      style: const TextStyle(color: AppColors.muted, fontSize: 11),
                    ),
                  ],
                ),
              ),
            ],
            if (_hfResults.isNotEmpty) ...[
              const SizedBox(height: 12),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Container(
                      height: 220,
                      decoration: BoxDecoration(
                        color: AppColors.consoleBg,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: AppColors.border),
                      ),
                      child: ListView.separated(
                        itemCount: _hfResults.length,
                        separatorBuilder: (_, __) => const Divider(height: 1, color: AppColors.border),
                        itemBuilder: (_, i) {
                          final r = _hfResults[i];
                          final sel = r.id == _selectedHfRepo;
                          return ListTile(
                            dense: true,
                            selected: sel,
                            selectedTileColor: AppColors.accentBg,
                            title: Text(r.id, style: const TextStyle(fontSize: 12)),
                            subtitle: Text(
                              '↓ ${r.downloads} · ♥ ${r.likes}${r.pipelineTag.isNotEmpty ? " · ${r.pipelineTag}" : ""}',
                              style: const TextStyle(color: AppColors.muted, fontSize: 10.5),
                            ),
                            onTap: () => _selectHfRepo(r.id),
                          );
                        },
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Container(
                      height: 220,
                      decoration: BoxDecoration(
                        color: AppColors.consoleBg,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: AppColors.border),
                      ),
                      child: _hfLoadingFiles
                          ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
                          : _hfRepoFiles.isEmpty
                              ? const Center(
                                  child: Text('Select a repository to inspect files',
                                      style: TextStyle(color: AppColors.muted, fontSize: 12)),
                                )
                              : ListView.separated(
                                  itemCount: _hfRepoFiles.length,
                                  separatorBuilder: (_, __) => const Divider(height: 1, color: AppColors.border),
                                  itemBuilder: (_, i) {
                                    final f = _hfRepoFiles[i];
                                    return ListTile(
                                      dense: true,
                                      title: Text(f.filename, style: const TextStyle(fontSize: 11.5)),
                                      subtitle: Text(formatBytesGiB(f.sizeBytes),
                                          style: const TextStyle(color: AppColors.muted, fontSize: 10.5)),
                                      trailing: FilledButton.tonal(
                                        style: FilledButton.styleFrom(
                                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                          minimumSize: Size.zero,
                                        ),
                                        onPressed: _activeDownload != null ? null : () => _downloadHfFile(f),
                                        child: const Text('Download', style: TextStyle(fontSize: 11)),
                                      ),
                                    );
                                  },
                                ),
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _ServiceCard extends StatelessWidget {
  final String title;
  final String subtitle;
  final BackendHealth health;
  final String taskName;
  final String loadedSummary;
  final Color? loadedSummaryHighlight;
  final Future<void> Function() onStart;
  final Future<void> Function() onRestart;
  final Future<void> Function() onUnload;
  final VoidCallback onOpenUi;
  final Widget? extraChild;

  const _ServiceCard({
    required this.title,
    required this.subtitle,
    required this.health,
    required this.taskName,
    required this.loadedSummary,
    this.loadedSummaryHighlight,
    required this.onStart,
    required this.onRestart,
    required this.onUnload,
    required this.onOpenUi,
    this.extraChild,
  });

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 15)),
                      Text(subtitle, style: const TextStyle(color: AppColors.muted, fontSize: 11.5)),
                    ],
                  ),
                ),
                StatusPill(
                  label: health.online ? 'ONLINE ${health.version}' : 'OFFLINE',
                  color: health.online ? AppColors.green : AppColors.red,
                  background: health.online ? AppColors.greenBg : AppColors.redBg,
                ),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                StatusPill(label: 'Task: $taskName (Detached)', color: AppColors.blue),
                StatusPill(
                  label: loadedSummary,
                  color: loadedSummaryHighlight ?? AppColors.muted,
                  background: loadedSummaryHighlight != null ? AppColors.amberBg : AppColors.panelAlt,
                ),
              ],
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton(
                  onPressed: health.online ? null : onStart,
                  child: const Text('Start'),
                ),
                OutlinedButton(
                  onPressed: onRestart,
                  child: const Text('Restart'),
                ),
                OutlinedButton(
                  onPressed: health.online ? onUnload : null,
                  child: const Text('Unload VRAM'),
                ),
                TextButton.icon(
                  onPressed: onOpenUi,
                  icon: const Icon(Icons.open_in_new, size: 15),
                  label: const Text('Open Web UI'),
                ),
              ],
            ),
            if (extraChild != null) ...[
              const SizedBox(height: 12),
              const Text('Quick Load / Unload Presets:', style: TextStyle(color: AppColors.muted, fontSize: 11)),
              const SizedBox(height: 6),
              extraChild!,
            ],
          ],
        ),
      ),
    );
  }
}
