/// Quick Studio workspace providing streaming LLM Chat, Image (T2I/I2I), and
/// Multi-Scene Video generation with dedicated ComfyUI style prompt nodes,
/// all coordinated through [GpuVramArbiter].
library;

import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../models.dart';
import '../parsers.dart';
import '../services/comfy_workflows.dart';
import '../services/comfyui_adapter.dart';
import '../services/llama_swap_adapter.dart';
import '../services/local_ai_paths.dart';
import '../services/vram_arbiter.dart';
import '../services/windows_shell_ffi.dart';
import '../theme.dart';

/// Multi-modal generation studio hosting `Chat`, `Image`, and `Video` sub-tabs.
class QuickStudioTab extends StatefulWidget {
  /// Target sub-tab index (`0` Chat, `1` Image, `2` Video) selected on handoff.
  final int initialSubTab;

  /// Optional image path forwarded from Gallery or Image generation for I2I/I2V.
  final String? handoffImagePath;

  /// Sequence counter incremented on every cross-tab handoff event.
  final int handoffSeq;

  /// Configured `llama-swap` model catalog used to populate LLM selectors.
  final List<ModelInfo> configuredModels;

  /// Adapter used for streaming OpenAI chat and `sd-server` image generation.
  final LlamaSwapAdapter llamaSwap;

  /// Adapter used for ComfyUI image/video queueing and multipart uploads.
  final ComfyUiAdapter comfyUi;

  /// Centralized GPU VRAM arbiter invoked before every generation call.
  final GpuVramArbiter arbiter;

  /// Live ComfyUI step progress displayed during active image/video renders.
  final ComfyExecutionProgress comfyProgress;

  /// Callback emitting short status notices to the application footer.
  final void Function(String notice) onNotice;

  /// Callback reporting errors in red in the footer and appending them to Monitor logs.
  final void Function(String error) onError;

  /// Optional callback navigating directly to the Monitor tab log console.
  final VoidCallback? onOpenLogs;

  /// Callback notifying the parent shell that a new image or video was saved.
  final VoidCallback onMediaGenerated;

  /// Callback forwarding an image into the Video multi-scene list.
  final void Function(String imagePath) onSendToVideoI2v;

  /// Callback forwarding an image into the Image sub-tab as an I2I reference.
  final void Function(String imagePath) onSendToImageEdit;

  /// Creates the [QuickStudioTab].
  const QuickStudioTab({
    super.key,
    required this.initialSubTab,
    required this.handoffImagePath,
    required this.handoffSeq,
    required this.configuredModels,
    required this.llamaSwap,
    required this.comfyUi,
    required this.arbiter,
    required this.comfyProgress,
    required this.onNotice,
    required this.onError,
    this.onOpenLogs,
    required this.onMediaGenerated,
    required this.onSendToVideoI2v,
    required this.onSendToImageEdit,
  });

  @override
  State<QuickStudioTab> createState() => _QuickStudioTabState();
}

class _QuickStudioTabState extends State<QuickStudioTab> {
  static String get quickStudioOutputDir => LocalAiPaths.studioOutputDir;

  static const List<(String, String)> _videoResolutions = [
    ('512x512', '512 × 512 (Square · Fast)'),
    ('768x768', '768 × 768 (Square)'),
    ('1024x1024', '1024 × 1024 (Square HD)'),
    ('768x512', '768 × 512 (3:2 Landscape)'),
    ('896x512', '896 × 512 (16:9 Fast)'),
    ('1024x576', '1024 × 576 (16:9 Wide)'),
    ('1280x704', '1280 × 704 (720p HD)'),
    ('1280x768', '1280 × 768 (5:3 HD)'),
    ('1536x896', '1536 × 896 (HD+)'),
    ('512x768', '512 × 768 (2:3 Portrait)'),
    ('576x1024', '576 × 1024 (9:16 Vertical)'),
    ('704x1280', '704 × 1280 (720p Vertical)'),
  ];

  static const List<(int, String)> _videoLengths = [
    (25, '25 frames (~1.0s)'),
    (49, '49 frames (~2.0s)'),
    (73, '73 frames (~3.0s)'),
    (97, '97 frames (~4.0s)'),
    (121, '121 frames (~5.0s)'),
    (145, '145 frames (~6.0s)'),
    (169, '169 frames (~7.0s)'),
    (193, '193 frames (~8.0s)'),
    (241, '241 frames (~10.0s)'),
    (289, '289 frames (~12.0s)'),
  ];

  int _subTab = 0; // 0=Chat, 1=Image, 2=Video
  int _lastHandledSeq = -1;
  String? _arbiterWarning;
  String? _lastStudioError;

  // --- Chat state ---
  String _chatModel = 'mistral-5-nano-fast';
  final _chatInputCtrl = TextEditingController();
  final _chatScrollCtrl = ScrollController();
  final List<ChatMessage> _messages = [];
  bool _chatStreaming = false;
  bool _chatUserCancelled = false;
  http.Client? _chatCancelClient;

  // --- Image state ---
  String _imageEngine = 'comfy_omni'; // 'comfy_omni' | 'sd_flux' | 'sd_qwen'
  final _imgPromptCtrl = TextEditingController();
  final _imgNegCtrl = TextEditingController();
  final _imgSeedCtrl = TextEditingController(text: '${Random().nextInt(999999999)}');
  final _imgRefPathCtrl = TextEditingController();
  String _imgResolution = '1024x1024';
  bool _imgLockSeed = false;
  bool _imgGenerating = false;
  String? _lastGeneratedImagePath;

  // --- Video state ---
  String _videoEngine = 'ltx25'; // 'ltx25' | 'wan22'
  String _videoStyleId = 'none';
  final _vidStylePromptCtrl = TextEditingController();
  bool _showStylePromptEditor = false;
  final _vidVisualCtrl = TextEditingController();
  final _vidSpeechCtrl = TextEditingController();
  final _vidSoundsCtrl = TextEditingController();
  final _vidSeedCtrl = TextEditingController(text: '${Random().nextInt(999999999)}');
  List<String> _vidSceneImagePaths = const [];
  double _vidSceneStrength = 0.75;
  String _vidResolution = '768x512';
  int _vidFrames = 97;
  bool _vidLockSeed = false;
  bool _vid2xUpscale = true;
  bool _vidGenerating = false;
  String? _lastGeneratedVideoPath;

  @override
  void initState() {
    super.initState();
    _subTab = widget.initialSubTab;
    _applyHandoffIfNeeded();
  }

  @override
  void didUpdateWidget(covariant QuickStudioTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.handoffSeq != _lastHandledSeq) {
      _subTab = widget.initialSubTab;
      _applyHandoffIfNeeded();
    }
    final llmIds = _llmModelIds;
    if (llmIds.isNotEmpty && !llmIds.contains(_chatModel)) {
      _chatModel = llmIds.first;
    }
  }

  void _applyHandoffIfNeeded() {
    _lastHandledSeq = widget.handoffSeq;
    final path = widget.handoffImagePath;
    if (path == null || path.isEmpty) return;
    if (widget.initialSubTab == 1) {
      _imageEngine = 'comfy_omni';
      _imgRefPathCtrl.text = path;
    } else if (widget.initialSubTab == 2) {
      _vidSceneImagePaths = WindowsShell.sortPathsNaturally([..._vidSceneImagePaths, path]);
    }
  }

  List<String> get _llmModelIds {
    final ids = widget.configuredModels.where((m) => !m.isImageModel).map((m) => m.id).toList();
    if (ids.isEmpty) {
      return const [
        'mistral-5-nano',
        'mistral-5-nano-fast',
        'mistral-5-nano-max',
        'mistral-5-nano-uncensored',
        'mistral-5-nano-uncensored-fast',
      ];
    }
    return ids;
  }

  @override
  void dispose() {
    _chatCancelClient?.close();
    _chatInputCtrl.dispose();
    _chatScrollCtrl.dispose();
    _imgPromptCtrl.dispose();
    _imgNegCtrl.dispose();
    _imgSeedCtrl.dispose();
    _imgRefPathCtrl.dispose();
    _vidStylePromptCtrl.dispose();
    _vidVisualCtrl.dispose();
    _vidSpeechCtrl.dispose();
    _vidSoundsCtrl.dispose();
    _vidSeedCtrl.dispose();
    super.dispose();
  }

  // -------------------------------------------------------------------------
  // Native OS File Pickers
  // -------------------------------------------------------------------------

  Future<void> _pickImageReferenceFile() async {
    final picked = await WindowsShell.pickImageFiles(
      allowMultiple: false,
      title: 'Select Reference Image for Image Edit (I2I)',
      initialDir: LocalAiPaths.comfyOutputDir,
    );
    if (picked.isNotEmpty && mounted) {
      setState(() => _imgRefPathCtrl.text = picked.first);
    }
  }

  Future<void> _pickVideoSceneImages() async {
    final picked = await WindowsShell.pickImageFiles(
      allowMultiple: true,
      title: 'Select Reference Scene Images (Multi-Select — Ordered Alphabetically)',
      initialDir: LocalAiPaths.comfyOutputDir,
    );
    if (picked.isEmpty || !mounted) return;
    final merged = WindowsShell.sortPathsNaturally([..._vidSceneImagePaths, ...picked]);
    setState(() => _vidSceneImagePaths = merged);
    widget.onNotice('Loaded ${merged.length} scene image(s) ordered alphabetically');
  }

  void _selectVideoStyle(String styleId) {
    final preset = VideoStylePreset.byId(styleId);
    setState(() {
      _videoStyleId = preset.id;
      _vidStylePromptCtrl.text = preset.prompt;
    });
  }

  String _cleanError(Object error) {
    final raw = error.toString().trim();
    return raw.startsWith('Exception: ') ? raw.substring('Exception: '.length) : raw;
  }

  void _reportStudioError(String message) {
    if (mounted) setState(() => _lastStudioError = message);
    widget.onError(message);
  }

  // -------------------------------------------------------------------------
  // Chat Actions
  // -------------------------------------------------------------------------

  Future<void> _sendChat() async {
    final text = _chatInputCtrl.text.trim();
    if (text.isEmpty || _chatStreaming) return;

    setState(() {
      _arbiterWarning = null;
      _lastStudioError = null;
      _chatUserCancelled = false;
    });
    final decision = await widget.arbiter.ensureReadyForLlm(
      targetModelId: _chatModel,
      freeComfyHostRam: true,
    );
    if (!decision.allowed) {
      if (mounted) setState(() => _arbiterWarning = decision.message);
      widget.onError(decision.message);
      return;
    }

    final userMsg = ChatMessage(id: 'u_${DateTime.now().microsecondsSinceEpoch}', role: 'user', content: text);
    final asstId = 'a_${DateTime.now().microsecondsSinceEpoch}';
    final asstMsg = ChatMessage(id: asstId, role: 'assistant', modelId: _chatModel, streaming: true);

    setState(() {
      _chatInputCtrl.clear();
      _messages.add(userMsg);
      _messages.add(asstMsg);
      _chatStreaming = true;
    });
    _scrollChatToBottom();

    final historyPayload = [
      for (final m in _messages.where((m) => !m.streaming && m.content.isNotEmpty))
        {'role': m.role, 'content': m.content},
    ];

    final cancelClient = http.Client();
    _chatCancelClient = cancelClient;

    try {
      await for (final delta in widget.llamaSwap.streamChat(
        model: _chatModel,
        messages: historyPayload,
        cancelClient: cancelClient,
      )) {
        if (!mounted) break;
        final idx = _messages.indexWhere((m) => m.id == asstId);
        if (idx < 0) break;
        final cur = _messages[idx];
        setState(() {
          _messages[idx] = cur.copyWith(
            content: cur.content + delta.contentDelta,
            reasoning: cur.reasoning + delta.reasoningDelta,
            promptTps: delta.promptPerSec > 0 ? delta.promptPerSec : cur.promptTps,
            decodeTps: delta.predictedPerSec > 0 ? delta.predictedPerSec : cur.decodeTps,
            completionTokens: delta.completionTokens > 0 ? delta.completionTokens : cur.completionTokens,
            streaming: !delta.done,
          );
        });
        _scrollChatToBottom();
      }
    } catch (e) {
      if (!_chatUserCancelled) {
        final msg = 'Chat generation failed: ${_cleanError(e)}';
        _reportStudioError(msg);
      }
      if (mounted) {
        final idx = _messages.indexWhere((m) => m.id == asstId);
        if (idx >= 0 && _messages[idx].content.isEmpty) {
          setState(() {
            _messages[idx] = _messages[idx].copyWith(
              content: _chatUserCancelled ? '[Stopped]' : '[Error: ${_cleanError(e)}]',
              streaming: false,
            );
          });
        }
      }
    } finally {
      cancelClient.close();
      _chatCancelClient = null;
      if (mounted) {
        final idx = _messages.indexWhere((m) => m.id == asstId);
        setState(() {
          if (idx >= 0) _messages[idx] = _messages[idx].copyWith(streaming: false);
          _chatStreaming = false;
        });
      }
    }
  }

  void _stopChat() {
    _chatUserCancelled = true;
    _chatCancelClient?.close();
    _chatCancelClient = null;
    setState(() => _chatStreaming = false);
    widget.onNotice('Stopped chat generation');
  }

  void _scrollChatToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_chatScrollCtrl.hasClients) {
        _chatScrollCtrl.jumpTo(_chatScrollCtrl.position.maxScrollExtent);
      }
    });
  }

  // -------------------------------------------------------------------------
  // Image Actions
  // -------------------------------------------------------------------------

  Future<void> _generateImage() async {
    final prompt = _imgPromptCtrl.text.trim();
    if (prompt.isEmpty || _imgGenerating) return;

    if (!_imgLockSeed) {
      _imgSeedCtrl.text = '${Random().nextInt(999999999)}';
    }
    final seed = int.tryParse(_imgSeedCtrl.text.trim()) ?? Random().nextInt(999999999);
    final dims = _imgResolution.split('x');
    final w = int.tryParse(dims[0]) ?? 1024;
    final h = int.tryParse(dims.length > 1 ? dims[1] : '1024') ?? 1024;

    setState(() {
      _imgGenerating = true;
      _arbiterWarning = null;
      _lastStudioError = null;
    });

    try {
      if (_imageEngine == 'sd_flux' || _imageEngine == 'sd_qwen') {
        final modelId = _imageEngine == 'sd_flux' ? 'flux-3-klein-uncensored' : 'qwen-image-2.1-uncensored';
        final decision = await widget.arbiter.ensureReadyForSdServer(modelId: modelId);
        if (!decision.allowed) {
          setState(() => _arbiterWarning = decision.message);
          widget.onError(decision.message);
          return;
        }
        widget.onNotice('Generating image via $modelId ($w×$h)...');
        final bytes = await widget.llamaSwap.generateImageViaSdServer(
          model: modelId,
          prompt: prompt,
          size: '${w}x$h',
        );
        await Directory(quickStudioOutputDir).create(recursive: true);
        final outFile = File(p.join(quickStudioOutputDir, '${modelId}_${DateTime.now().millisecondsSinceEpoch}.png'));
        await outFile.writeAsBytes(bytes);
        if (!mounted) return;
        setState(() => _lastGeneratedImagePath = outFile.path);
        widget.onMediaGenerated();
        widget.onNotice('Saved image -> ${outFile.path}');
      } else {
        // ComfyUI 4-Step Qwen-Image 2.1 Omni v0.2
        final decision = await widget.arbiter.ensureReadyForComfyUi(jobLabel: 'Qwen-Image 2.1 Omni');
        if (!decision.allowed) {
          setState(() => _arbiterWarning = decision.message);
          widget.onError(decision.message);
          return;
        }
        String? uploadedRef;
        final refPath = _imgRefPathCtrl.text.trim();
        if (refPath.isNotEmpty) {
          final f = File(refPath);
          if (!await f.exists()) {
            throw Exception('Reference image not found: $refPath');
          }
          uploadedRef = await widget.comfyUi.uploadImage(f);
        }

        final graph = ComfyWorkflowBuilders.buildQwenOmniImageGraph(
          prompt: prompt,
          negativePrompt: _imgNegCtrl.text.trim(),
          width: w,
          height: h,
          seed: seed,
          uploadedReferenceImage: uploadedRef,
        );
        widget.onNotice('Queued Qwen-Image 2.1 Omni 4-step on ComfyUI...');
        final promptId = await widget.comfyUi.queuePrompt(graph);
        final outputs = await widget.comfyUi.waitForPromptOutputs(promptId, timeout: const Duration(minutes: 5));
        if (outputs.isNotEmpty) {
          final first = outputs.first;
          final fullPath = first.subfolder.isNotEmpty
              ? p.join(LocalAiPaths.comfyOutputDir, first.subfolder, first.filename)
              : p.join(LocalAiPaths.comfyOutputDir, first.filename);
          if (mounted) setState(() => _lastGeneratedImagePath = fullPath);
          widget.onMediaGenerated();
          widget.onNotice('Generated image -> ${first.filename}');
        }
      }
    } catch (e) {
      _reportStudioError('Image generation failed: ${_cleanError(e)}');
    } finally {
      if (mounted) setState(() => _imgGenerating = false);
    }
  }

  // -------------------------------------------------------------------------
  // Video Actions
  // -------------------------------------------------------------------------

  Future<void> _generateVideo() async {
    if (_vidGenerating) return;
    final visual = _vidVisualCtrl.text.trim();
    final hasStyle = _videoStyleId != 'none' && _vidStylePromptCtrl.text.trim().isNotEmpty;
    if (visual.isEmpty && !hasStyle) {
      widget.onError('Enter a scene prompt or pick a video style preset first');
      return;
    }

    if (!_vidLockSeed) {
      _vidSeedCtrl.text = '${Random().nextInt(999999999)}';
    }
    final seed = int.tryParse(_vidSeedCtrl.text.trim()) ?? Random().nextInt(999999999);
    final dims = _vidResolution.split('x');
    final w = int.tryParse(dims[0]) ?? 768;
    final h = int.tryParse(dims.length > 1 ? dims[1] : '512') ?? 512;

    setState(() {
      _vidGenerating = true;
      _arbiterWarning = null;
      _lastStudioError = null;
    });

    try {
      final jobName = _videoEngine == 'ltx25'
          ? (_vidSceneImagePaths.length > 1
              ? 'LTX-2.5 (${_vidSceneImagePaths.length} Scenes)'
              : 'LTX-2.5 Video')
          : 'Wan 2.2 I2V';
      final decision = await widget.arbiter.ensureReadyForComfyUi(jobLabel: jobName);
      if (!decision.allowed) {
        setState(() => _arbiterWarning = decision.message);
        widget.onError(decision.message);
        return;
      }

      // Upload all alphabetically ordered reference scene images to ComfyUI
      final orderedLocalScenes = WindowsShell.sortPathsNaturally(_vidSceneImagePaths);
      final uploadedScenes = <String>[];
      for (var i = 0; i < orderedLocalScenes.length; i++) {
        final f = File(orderedLocalScenes[i]);
        if (!await f.exists()) {
          throw Exception('Scene ${i + 1} image not found: ${orderedLocalScenes[i]}');
        }
        widget.onNotice('Uploading Scene ${i + 1}/${orderedLocalScenes.length}: ${p.basename(f.path)}...');
        uploadedScenes.add(await widget.comfyUi.uploadImage(f));
      }

      if (_videoEngine == 'wan22' && uploadedScenes.isEmpty) {
        throw Exception('Wan 2.2 I2V requires at least one reference image (click Upload Ref Images)');
      }

      final styleOverride = _videoStyleId != 'none' ? _vidStylePromptCtrl.text.trim() : null;
      final graph = _videoEngine == 'ltx25'
          ? ComfyWorkflowBuilders.buildLtx25VideoGraph(
              visualPrompt: visual,
              speechPrompt: _vidSpeechCtrl.text.trim(),
              soundsPrompt: _vidSoundsCtrl.text.trim(),
              width: w,
              height: h,
              frames: _vidFrames,
              seed: seed,
              uploadedSceneImages: uploadedScenes,
              sceneStrength: _vidSceneStrength,
              stylePresetId: _videoStyleId,
              stylePromptOverride: styleOverride,
              enable2xUpscale: _vid2xUpscale,
            )
          : ComfyWorkflowBuilders.buildWan22I2vGraph(
              uploadedStartImage: uploadedScenes.first,
              motionPrompt: visual,
              width: w,
              height: h,
              frames: _vidFrames,
              seed: seed,
              stylePresetId: _videoStyleId,
              stylePromptOverride: styleOverride,
            );

      final styleLabel = _videoStyleId == 'none' ? '' : ' · Style: ${VideoStylePreset.byId(_videoStyleId).shortTag}';
      widget.onNotice(
        'Queued $jobName ($w×$h, $_vidFrames frames'
        '${uploadedScenes.isNotEmpty ? ", ${uploadedScenes.length} scene ref(s)" : ""}$styleLabel)...',
      );
      final promptId = await widget.comfyUi.queuePrompt(graph);
      final outputs = await widget.comfyUi.waitForPromptOutputs(promptId, timeout: const Duration(minutes: 20));
      if (outputs.isNotEmpty) {
        final first = outputs.first;
        final fullPath = first.subfolder.isNotEmpty
            ? p.join(LocalAiPaths.comfyOutputDir, first.subfolder, first.filename)
            : p.join(LocalAiPaths.comfyOutputDir, first.filename);
        if (mounted) setState(() => _lastGeneratedVideoPath = fullPath);
        widget.onMediaGenerated();
        widget.onNotice('Video finished -> ${first.filename}');
      }
    } catch (e) {
      _reportStudioError('Video generation failed: ${_cleanError(e)}');
    } finally {
      if (mounted) setState(() => _vidGenerating = false);
    }
  }

  void _openPathInSystemPlayer(String path) {
    if (!WindowsShell.open(path)) {
      widget.onError('Could not open file in system player: $path');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
          decoration: const BoxDecoration(
            color: AppColors.panel,
            border: Border(bottom: BorderSide(color: AppColors.border)),
          ),
          child: Row(
            children: [
              SegmentedButton<int>(
                segments: const [
                  ButtonSegment(value: 0, icon: Icon(Icons.chat_bubble_outline, size: 16), label: Text('Chat')),
                  ButtonSegment(value: 1, icon: Icon(Icons.image_outlined, size: 16), label: Text('Image')),
                  ButtonSegment(value: 2, icon: Icon(Icons.movie_creation_outlined, size: 16), label: Text('Video')),
                ],
                selected: {_subTab},
                onSelectionChanged: (s) => setState(() => _subTab = s.first),
              ),
              const SizedBox(width: 14),
              const StatusPill(
                label: 'Auto VRAM Arbiter Active',
                color: AppColors.accent,
                background: AppColors.accentBg,
              ),
              const Spacer(),
              if (widget.comfyProgress.running)
                FilledButton.tonalIcon(
                  style: FilledButton.styleFrom(backgroundColor: AppColors.redBg, foregroundColor: AppColors.red),
                  onPressed: () async {
                    await widget.comfyUi.interrupt();
                    widget.onNotice('Sent ComfyUI interrupt');
                  },
                  icon: const Icon(Icons.stop_circle_outlined, size: 16),
                  label: Text(
                    widget.comfyProgress.maxStep > 0
                        ? 'Cancel (${widget.comfyProgress.step}/${widget.comfyProgress.maxStep})'
                        : 'Cancel ComfyUI',
                  ),
                ),
            ],
          ),
        ),
        if (_arbiterWarning != null)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 8),
            color: AppColors.amberBg,
            child: Row(
              children: [
                const Icon(Icons.shield_outlined, color: AppColors.amber, size: 18),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(_arbiterWarning!, style: const TextStyle(color: AppColors.amber, fontSize: 12)),
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  onPressed: () => setState(() => _arbiterWarning = null),
                  icon: const Icon(Icons.close, size: 16, color: AppColors.amber),
                ),
              ],
            ),
          ),
        if (_lastStudioError != null)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 9),
            decoration: const BoxDecoration(
              color: AppColors.redBg,
              border: Border(bottom: BorderSide(color: AppColors.red)),
            ),
            child: Row(
              children: [
                const Icon(Icons.error_outline, color: AppColors.red, size: 18),
                const SizedBox(width: 8),
                Expanded(
                  child: SelectableText(
                    _lastStudioError!,
                    style: const TextStyle(color: AppColors.red, fontSize: 12, fontWeight: FontWeight.w500),
                  ),
                ),
                if (widget.onOpenLogs != null) ...[
                  const SizedBox(width: 8),
                  TextButton.icon(
                    style: TextButton.styleFrom(foregroundColor: AppColors.red),
                    onPressed: widget.onOpenLogs,
                    icon: const Icon(Icons.terminal, size: 15),
                    label: const Text('Inspect in Monitor Logs'),
                  ),
                ],
                IconButton(
                  visualDensity: VisualDensity.compact,
                  onPressed: () => setState(() => _lastStudioError = null),
                  icon: const Icon(Icons.close, size: 16, color: AppColors.red),
                ),
              ],
            ),
          ),
        Expanded(
          child: IndexedStack(
            index: _subTab,
            children: [
              _buildChatSubTab(),
              _buildImageSubTab(),
              _buildVideoSubTab(),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildChatSubTab() {
    final models = _llmModelIds;
    if (!models.contains(_chatModel)) _chatModel = models.first;
    final uncensored = _chatModel.toLowerCase().contains('uncensored');

    final loadingId = widget.llamaSwap.loadingModelId;
    final loadingElapsed = loadingId != null && widget.llamaSwap.loadingStartedAt != null
        ? DateTime.now().difference(widget.llamaSwap.loadingStartedAt!).inSeconds.clamp(0, 3600)
        : 0;

    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        children: [
          Row(
            children: [
              SizedBox(
                width: 320,
                child: DropdownButtonFormField<String>(
                  initialValue: _chatModel,
                  decoration: const InputDecoration(labelText: 'LLM Preset (llama-swap)'),
                  items: [
                    for (final id in models) DropdownMenuItem(value: id, child: Text(id, overflow: TextOverflow.ellipsis)),
                  ],
                  onChanged: _chatStreaming ? null : (v) => setState(() => _chatModel = v ?? _chatModel),
                ),
              ),
              const SizedBox(width: 10),
              if (uncensored)
                const StatusPill(label: 'Uncensored', color: AppColors.amber, background: AppColors.amberBg),
              const Spacer(),
              OutlinedButton.icon(
                onPressed: _chatStreaming ? null : () => setState(() => _messages.clear()),
                icon: const Icon(Icons.delete_outline, size: 16),
                label: const Text('Clear Chat'),
              ),
            ],
          ),
          if (loadingId != null) ...[
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: AppColors.amberBg,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: AppColors.amber.withAlpha(150)),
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
                          'Loading $loadingId${loadingElapsed > 0 ? " · ${formatDuration(loadingElapsed)}" : ""}'
                          '${widget.llamaSwap.loadingStage.isNotEmpty ? " — ${widget.llamaSwap.loadingStage}" : ""}',
                          style: const TextStyle(color: AppColors.amber, fontSize: 12, fontWeight: FontWeight.w600),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(3),
                    child: const LinearProgressIndicator(
                      minHeight: 4,
                      backgroundColor: AppColors.panelAlt,
                      color: AppColors.amber,
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 12),
          Expanded(
            child: Container(
              decoration: BoxDecoration(
                color: AppColors.consoleBg,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: AppColors.border),
              ),
              child: _messages.isEmpty
                  ? const Center(
                      child: Text(
                        'Start a conversation — GpuVramArbiter automatically frees ComfyUI if needed.',
                        style: TextStyle(color: AppColors.muted),
                      ),
                    )
                  : ListView.builder(
                      controller: _chatScrollCtrl,
                      padding: const EdgeInsets.all(14),
                      itemCount: _messages.length,
                      itemBuilder: (_, idx) => _ChatBubble(msg: _messages[idx]),
                    ),
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _chatInputCtrl,
                  minLines: 1,
                  maxLines: 4,
                  decoration: const InputDecoration(hintText: 'Message local LLM...'),
                  onSubmitted: (_) => _sendChat(),
                ),
              ),
              const SizedBox(width: 10),
              if (_chatStreaming)
                FilledButton.icon(
                  style: FilledButton.styleFrom(backgroundColor: AppColors.red, foregroundColor: Colors.white),
                  onPressed: _stopChat,
                  icon: const Icon(Icons.stop, size: 16),
                  label: const Text('Stop'),
                )
              else
                FilledButton.icon(
                  onPressed: _sendChat,
                  icon: const Icon(Icons.send_rounded, size: 16),
                  label: const Text('Send'),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildImageSubTab() {
    return ListView(
      padding: const EdgeInsets.all(18),
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Quick Image Generation & Edit (I2I)',
                    style: TextStyle(fontWeight: FontWeight.w600, fontSize: 15)),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    SizedBox(
                      width: 310,
                      child: DropdownButtonFormField<String>(
                        initialValue: _imageEngine,
                        decoration: const InputDecoration(labelText: 'Engine'),
                        items: const [
                          DropdownMenuItem(value: 'comfy_omni', child: Text('ComfyUI · Qwen-Image 2.1 Omni 4-Step (~5s)')),
                          DropdownMenuItem(value: 'sd_flux', child: Text('Fast API · flux-3-klein-uncensored (~9s)')),
                          DropdownMenuItem(value: 'sd_qwen', child: Text('Fast API · qwen-image-2.1-uncensored')),
                        ],
                        onChanged: (v) => setState(() => _imageEngine = v ?? _imageEngine),
                      ),
                    ),
                    SizedBox(
                      width: 180,
                      child: DropdownButtonFormField<String>(
                        initialValue: _imgResolution,
                        decoration: const InputDecoration(labelText: 'Resolution'),
                        items: const [
                          DropdownMenuItem(value: '1024x1024', child: Text('1024 × 1024')),
                          DropdownMenuItem(value: '832x1216', child: Text('832 × 1216 (Portrait)')),
                          DropdownMenuItem(value: '1216x832', child: Text('1216 × 832 (Landscape)')),
                        ],
                        onChanged: (v) => setState(() => _imgResolution = v ?? _imgResolution),
                      ),
                    ),
                    SizedBox(
                      width: 150,
                      child: TextField(
                        controller: _imgSeedCtrl,
                        decoration: const InputDecoration(labelText: 'Seed'),
                      ),
                    ),
                    FilterChip(
                      label: Text(_imgLockSeed ? 'Seed Locked' : 'Random Seed'),
                      selected: _imgLockSeed,
                      onSelected: (v) => setState(() => _imgLockSeed = v),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _imgPromptCtrl,
                  minLines: 2,
                  maxLines: 4,
                  decoration: const InputDecoration(labelText: 'Prompt', hintText: 'Describe the image or edit instruction...'),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _imgNegCtrl,
                  decoration: const InputDecoration(labelText: 'Negative Prompt (optional)'),
                ),
                if (_imageEngine == 'comfy_omni') ...[
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _imgRefPathCtrl,
                          decoration: InputDecoration(
                            labelText: 'Reference Image for I2I Edit (optional — browse or send from Gallery)',
                            hintText: LocalAiPaths.comfyOutputDir,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      OutlinedButton.icon(
                        onPressed: _pickImageReferenceFile,
                        icon: const Icon(Icons.folder_open, size: 16),
                        label: const Text('Browse...'),
                      ),
                      if (_imgRefPathCtrl.text.isNotEmpty) ...[
                        const SizedBox(width: 4),
                        IconButton(
                          tooltip: 'Clear reference image',
                          onPressed: () => setState(() => _imgRefPathCtrl.clear()),
                          icon: const Icon(Icons.clear),
                        ),
                      ],
                    ],
                  ),
                ],
                const SizedBox(height: 12),
                Row(
                  children: [
                    FilledButton.icon(
                      onPressed: _imgGenerating ? null : _generateImage,
                      icon: Icon(_imgGenerating ? Icons.hourglass_top : Icons.auto_awesome, size: 16),
                      label: Text(_imgGenerating ? 'Generating...' : 'Generate Image'),
                    ),
                    const SizedBox(width: 12),
                    if (_imgGenerating && widget.comfyProgress.running)
                      Text(
                        widget.comfyProgress.maxStep > 0
                            ? 'Step ${widget.comfyProgress.step}/${widget.comfyProgress.maxStep}'
                            : widget.comfyProgress.activeNode,
                        style: const TextStyle(color: AppColors.amber, fontSize: 12),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
        if (_lastGeneratedImagePath != null && File(_lastGeneratedImagePath!).existsSync()) ...[
          const SizedBox(height: 14),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text('Latest Output: $_lastGeneratedImagePath',
                            style: const TextStyle(fontSize: 12, color: AppColors.muted),
                            overflow: TextOverflow.ellipsis),
                      ),
                      OutlinedButton(
                        onPressed: () => widget.onSendToImageEdit(_lastGeneratedImagePath!),
                        child: const Text('Use as I2I Ref'),
                      ),
                      const SizedBox(width: 8),
                      FilledButton.tonal(
                        onPressed: () => widget.onSendToVideoI2v(_lastGeneratedImagePath!),
                        child: const Text('Add as Video Scene'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Center(
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: Image.file(File(_lastGeneratedImagePath!), height: 420, fit: BoxFit.contain),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildVideoSubTab() {
    final alignedFrames = ComfyWorkflowBuilders.alignLtxFrames(_vidFrames);
    final sceneFrameIdxs = ComfyWorkflowBuilders.computeSceneFrameIndices(_vidSceneImagePaths.length, alignedFrames);

    return ListView(
      padding: const EdgeInsets.all(18),
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Video Generation (Multi-Scene Keyframes · Style Prompt Nodes · Auto VRAM Arbiter)',
                    style: TextStyle(fontWeight: FontWeight.w600, fontSize: 15)),
                const SizedBox(height: 12),

                // --- Engine, Resolution, Length, Seed & Upscale controls ---
                Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    SizedBox(
                      width: 310,
                      child: DropdownButtonFormField<String>(
                        initialValue: _videoEngine,
                        decoration: const InputDecoration(labelText: 'Video Model'),
                        items: const [
                          DropdownMenuItem(value: 'ltx25', child: Text('LTX-2.5 Uncensored v1.1 (Multi-Scene + Audio)')),
                          DropdownMenuItem(value: 'wan22', child: Text('Wan 2.2 I2V A14B LightX2V 4-Step')),
                        ],
                        onChanged: (v) => setState(() => _videoEngine = v ?? _videoEngine),
                      ),
                    ),
                    SizedBox(
                      width: 230,
                      child: DropdownButtonFormField<String>(
                        initialValue: _vidResolution,
                        decoration: const InputDecoration(labelText: 'Resolution'),
                        items: [
                          for (final (val, label) in _videoResolutions)
                            DropdownMenuItem(value: val, child: Text(label)),
                        ],
                        onChanged: (v) => setState(() => _vidResolution = v ?? _vidResolution),
                      ),
                    ),
                    SizedBox(
                      width: 190,
                      child: DropdownButtonFormField<int>(
                        initialValue: _vidFrames,
                        decoration: const InputDecoration(labelText: 'Length (8k+1 @ 24fps)'),
                        items: [
                          for (final (val, label) in _videoLengths)
                            DropdownMenuItem(value: val, child: Text(label)),
                        ],
                        onChanged: (v) => setState(() => _vidFrames = v ?? _vidFrames),
                      ),
                    ),
                    SizedBox(
                      width: 135,
                      child: TextField(controller: _vidSeedCtrl, decoration: const InputDecoration(labelText: 'Seed')),
                    ),
                    FilterChip(
                      label: Text(_vidLockSeed ? 'Seed Locked' : 'Random Seed'),
                      selected: _vidLockSeed,
                      onSelected: (v) => setState(() => _vidLockSeed = v),
                    ),
                    if (_videoEngine == 'ltx25')
                      FilterChip(
                        label: const Text('2× Upscale + Refine'),
                        selected: _vid2xUpscale,
                        onSelected: (v) => setState(() => _vid2xUpscale = v),
                      ),
                  ],
                ),

                const SizedBox(height: 14),

                // --- Dedicated Video Style Preset Prompt Node selector ---
                Row(
                  children: [
                    const Text('Video Style Preset (Dedicated ComfyUI Style Node):',
                        style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: AppColors.text)),
                    const Spacer(),
                    if (_videoStyleId != 'none')
                      TextButton.icon(
                        onPressed: () => setState(() => _showStylePromptEditor = !_showStylePromptEditor),
                        icon: Icon(_showStylePromptEditor ? Icons.expand_less : Icons.tune, size: 15),
                        label: Text(_showStylePromptEditor ? 'Hide Style Node Prompt' : 'Inspect / Edit Style Node'),
                      ),
                  ],
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final preset in VideoStylePreset.all)
                      ChoiceChip(
                        label: Text(preset.shortTag, style: const TextStyle(fontSize: 12)),
                        selected: _videoStyleId == preset.id,
                        selectedColor: AppColors.accentBg,
                        onSelected: (_) => _selectVideoStyle(preset.id),
                      ),
                  ],
                ),
                if (_videoStyleId != 'none' && _showStylePromptEditor) ...[
                  const SizedBox(height: 8),
                  TextField(
                    controller: _vidStylePromptCtrl,
                    minLines: 2,
                    maxLines: 4,
                    style: const TextStyle(fontSize: 12, color: AppColors.muted),
                    decoration: InputDecoration(
                      labelText: 'Style Node Prompt (${VideoStylePreset.byId(_videoStyleId).label} — injected via PrimitiveStringMultiline -> StringConcatenate)',
                    ),
                  ),
                ],

                const SizedBox(height: 12),

                // --- User Scene & Action Prompt ---
                TextField(
                  controller: _vidVisualCtrl,
                  minLines: 2,
                  maxLines: 4,
                  decoration: InputDecoration(
                    labelText: _videoStyleId == 'none'
                        ? (_videoEngine == 'ltx25' ? 'Scene & Camera Motion Prompt' : 'Motion Prompt')
                        : 'User Scene Prompt (added on top of "${VideoStylePreset.byId(_videoStyleId).shortTag}" style node)',
                    hintText: 'Describe the subject, natural actions, transitions between scenes, and camera movement...',
                  ),
                ),
                if (_videoEngine == 'ltx25') ...[
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _vidSpeechCtrl,
                          decoration: const InputDecoration(labelText: '[SPEECH] Dialogue (optional)'),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: TextField(
                          controller: _vidSoundsCtrl,
                          decoration: const InputDecoration(labelText: '[SOUNDS] Ambient / SFX (optional)'),
                        ),
                      ),
                    ],
                  ),
                ],

                const SizedBox(height: 14),

                // --- Unlimited Reference Scene Image Uploader (Native OS Multi-Select) ---
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: AppColors.consoleBg,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: AppColors.border),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 10,
                        runSpacing: 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          FilledButton.tonalIcon(
                            onPressed: _vidGenerating ? null : _pickVideoSceneImages,
                            icon: const Icon(Icons.add_photo_alternate_outlined, size: 17),
                            label: Text(
                              _vidSceneImagePaths.isEmpty
                                  ? 'Upload Ref Images (Multi-Select)'
                                  : 'Add More Ref Scenes (${_vidSceneImagePaths.length})',
                            ),
                          ),
                          if (_vidSceneImagePaths.isNotEmpty)
                            OutlinedButton.icon(
                              onPressed: _vidGenerating ? null : () => setState(() => _vidSceneImagePaths = const []),
                              icon: const Icon(Icons.clear_all, size: 16),
                              label: const Text('Clear Scenes'),
                            ),
                          Text(
                            _vidSceneImagePaths.isEmpty
                                ? (_videoEngine == 'wan22'
                                    ? 'Required for Wan 2.2 I2V — pick a start frame.'
                                    : 'Optional: upload 1 or unlimited images. Ordered alphabetically (0 before 1, a before b) as timed scenes.')
                                : 'Auto-ordered alphabetically · ${_vidSceneImagePaths.length} scene keyframe(s) across $alignedFrames frames',
                            style: const TextStyle(color: AppColors.muted, fontSize: 11.5),
                          ),
                        ],
                      ),
                      if (_vidSceneImagePaths.isNotEmpty && _videoEngine == 'ltx25') ...[
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            Text(
                              'Scene Adherence Strength: ${_vidSceneStrength.toStringAsFixed(2)}',
                              style: const TextStyle(fontSize: 11.5, color: AppColors.muted),
                            ),
                            const SizedBox(width: 10),
                            SizedBox(
                              width: 220,
                              child: Slider(
                                value: _vidSceneStrength,
                                min: 0.30,
                                max: 1.00,
                                divisions: 14,
                                onChanged: _vidGenerating ? null : (v) => setState(() => _vidSceneStrength = v),
                              ),
                            ),
                          ],
                        ),
                      ],
                      if (_vidSceneImagePaths.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        SizedBox(
                          height: 132,
                          child: ListView.separated(
                            scrollDirection: Axis.horizontal,
                            itemCount: _vidSceneImagePaths.length,
                            separatorBuilder: (_, __) => const SizedBox(width: 10),
                            itemBuilder: (_, idx) {
                              final imgPath = _vidSceneImagePaths[idx];
                              final fIdx = idx < sceneFrameIdxs.length ? sceneFrameIdxs[idx] : 0;
                              final exists = File(imgPath).existsSync();
                              return Container(
                                width: 136,
                                decoration: BoxDecoration(
                                  color: AppColors.panel,
                                  borderRadius: BorderRadius.circular(8),
                                  border: Border.all(color: AppColors.border),
                                ),
                                clipBehavior: Clip.antiAlias,
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  children: [
                                    Expanded(
                                      child: Stack(
                                        fit: StackFit.expand,
                                        children: [
                                          if (exists)
                                            Image.file(File(imgPath), fit: BoxFit.cover, cacheWidth: 220)
                                          else
                                            const Center(child: Icon(Icons.broken_image_outlined, color: AppColors.red)),
                                          Positioned(
                                            top: 4,
                                            left: 4,
                                            child: Container(
                                              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                                              decoration: BoxDecoration(
                                                color: Colors.black.withAlpha(190),
                                                borderRadius: BorderRadius.circular(4),
                                              ),
                                              child: Text(
                                                'Scene ${idx + 1} · F$fIdx',
                                                style: const TextStyle(fontSize: 9.5, color: Colors.white, fontWeight: FontWeight.w600),
                                              ),
                                            ),
                                          ),
                                          Positioned(
                                            top: 2,
                                            right: 2,
                                            child: InkWell(
                                              onTap: _vidGenerating
                                                  ? null
                                                  : () {
                                                      final next = List<String>.from(_vidSceneImagePaths)..removeAt(idx);
                                                      setState(() => _vidSceneImagePaths = next);
                                                    },
                                              child: Container(
                                                padding: const EdgeInsets.all(2),
                                                decoration: BoxDecoration(
                                                  color: Colors.black.withAlpha(190),
                                                  shape: BoxShape.circle,
                                                ),
                                                child: const Icon(Icons.close, size: 13, color: Colors.white),
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    Padding(
                                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                                      child: Text(
                                        p.basename(imgPath),
                                        style: const TextStyle(fontSize: 10.5, color: AppColors.text),
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                  ],
                                ),
                              );
                            },
                          ),
                        ),
                      ],
                    ],
                  ),
                ),

                const SizedBox(height: 14),
                Row(
                  children: [
                    FilledButton.icon(
                      onPressed: _vidGenerating ? null : _generateVideo,
                      icon: Icon(_vidGenerating ? Icons.hourglass_top : Icons.movie_filter_outlined, size: 16),
                      label: Text(_vidGenerating ? 'Rendering Video...' : 'Generate Video'),
                    ),
                    const SizedBox(width: 10),
                    if (_vidGenerating)
                      OutlinedButton.icon(
                        onPressed: () => widget.comfyUi.interrupt(),
                        icon: const Icon(Icons.cancel_outlined, size: 16, color: AppColors.red),
                        label: const Text('Cancel', style: TextStyle(color: AppColors.red)),
                      ),
                    const SizedBox(width: 12),
                    if (widget.comfyProgress.running)
                      Expanded(
                        child: Text(
                          '${widget.comfyProgress.activeNode} · Step ${widget.comfyProgress.step}/${widget.comfyProgress.maxStep}',
                          style: const TextStyle(color: AppColors.amber, fontSize: 12),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
        if (_lastGeneratedVideoPath != null) ...[
          const SizedBox(height: 14),
          Card(
            child: ListTile(
              leading: const Icon(Icons.video_file_outlined, color: AppColors.accent),
              title: Text(p.basename(_lastGeneratedVideoPath!)),
              subtitle: Text(_lastGeneratedVideoPath!, style: const TextStyle(color: AppColors.muted, fontSize: 11.5)),
              trailing: FilledButton.tonalIcon(
                onPressed: () => _openPathInSystemPlayer(_lastGeneratedVideoPath!),
                icon: const Icon(Icons.play_arrow, size: 16),
                label: const Text('Play in System Player'),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class _ChatBubble extends StatelessWidget {
  final ChatMessage msg;

  const _ChatBubble({required this.msg});

  @override
  Widget build(BuildContext context) {
    final isUser = msg.role == 'user';
    return Align(
      alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        constraints: const BoxConstraints(maxWidth: 780),
        margin: const EdgeInsets.symmetric(vertical: 6),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: isUser ? AppColors.accentBg : AppColors.panel,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: isUser ? AppColors.accent : AppColors.border),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  isUser ? 'You' : (msg.modelId.isNotEmpty ? msg.modelId : 'Assistant'),
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: isUser ? AppColors.accent : AppColors.green,
                  ),
                ),
                if (!isUser && (msg.decodeTps > 0 || msg.completionTokens > 0)) ...[
                  const SizedBox(width: 8),
                  Text(
                    '${msg.decodeTps.toStringAsFixed(1)} tok/s · ${msg.completionTokens} tokens',
                    style: const TextStyle(fontSize: 10.5, color: AppColors.muted),
                  ),
                ],
                if (msg.streaming) ...[
                  const SizedBox(width: 8),
                  const SizedBox(width: 10, height: 10, child: CircularProgressIndicator(strokeWidth: 1.5)),
                ],
              ],
            ),
            if (msg.reasoning.isNotEmpty) ...[
              const SizedBox(height: 6),
              Theme(
                data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
                child: ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  childrenPadding: const EdgeInsets.only(bottom: 6),
                  dense: true,
                  title: Text(
                    'Thinking / Reasoning (${msg.reasoning.length} chars)',
                    style: const TextStyle(fontSize: 11.5, color: AppColors.amber, fontWeight: FontWeight.w600),
                  ),
                  children: [
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: AppColors.consoleBg,
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(color: AppColors.border),
                      ),
                      child: SelectableText(
                        msg.reasoning,
                        style: const TextStyle(fontSize: 11.5, color: AppColors.muted, height: 1.35),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            if (msg.content.isNotEmpty) ...[
              const SizedBox(height: 6),
              SelectableText(msg.content, style: const TextStyle(fontSize: 13, height: 1.4)),
            ],
          ],
        ),
      ),
    );
  }
}
