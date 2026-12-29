import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vramdeck/models.dart';
import 'package:vramdeck/parsers.dart';
import 'package:vramdeck/services/comfy_workflows.dart';
import 'package:vramdeck/services/comfyui_adapter.dart';
import 'package:vramdeck/services/gguf_parser.dart';
import 'package:vramdeck/services/harness_sync_service.dart';
import 'package:vramdeck/services/llama_swap_adapter.dart';
import 'package:vramdeck/services/png_metadata_parser.dart';
import 'package:vramdeck/services/vram_arbiter.dart';
import 'package:vramdeck/services/windows_shell_ffi.dart';
import 'package:vramdeck/services/windows_telemetry_ffi.dart';
import 'package:vramdeck/v3_controller.dart';

class _FakeLlamaPort implements LlamaSwapArbiterPort {
  List<String> running;
  List<LlamaSlotInfo> slots;
  int unloadCalls = 0;

  _FakeLlamaPort({this.running = const [], this.slots = const []});

  @override
  Future<List<String>> fetchRunningModels() async => List<String>.from(running);

  @override
  Future<List<LlamaSlotInfo>> fetchSlots(String modelId) async => slots;

  @override
  Future<void> unloadAll() async {
    unloadCalls++;
    running = const [];
    slots = const [];
  }
}

class _FakeComfyPort implements ComfyUiArbiterPort {
  bool busy;
  ComfySystemStats stats;
  int unloadCalls = 0;

  _FakeComfyPort({
    this.busy = false,
    this.stats = const ComfySystemStats(online: true),
  });

  @override
  Future<bool> isBusy() async => busy;

  @override
  Future<ComfySystemStats> fetchSystemStats() async => stats;

  @override
  Future<void> unloadAll() async {
    unloadCalls++;
    stats = const ComfySystemStats(online: true, torchVramTotalGiB: 0.1);
  }
}

Uint8List _buildSyntheticGgufV3() {
  final bb = BytesBuilder();
  void u32(int v) {
    final b = ByteData(4)..setUint32(0, v, Endian.little);
    bb.add(b.buffer.asUint8List());
  }

  void u64(int v) {
    final b = ByteData(8)..setUint64(0, v, Endian.little);
    bb.add(b.buffer.asUint8List());
  }

  void str(String s) {
    final bytes = utf8.encode(s);
    u64(bytes.length);
    bb.add(bytes);
  }

  void kvStr(String k, String v) {
    str(k);
    u32(8);
    str(v);
  }

  void kvU32(String k, int v) {
    str(k);
    u32(4);
    u32(v);
  }

  bb.add(ascii.encode('GGUF'));
  u32(3);
  u64(420);
  u64(8);

  kvStr('general.architecture', 'mistral3');
  kvStr('general.name', 'Demo-MoE-95B');
  kvU32('general.file_type', 15);
  // Array entry (type=9, elemType=4 UINT32, count=3) to test array skipping
  str('tokenizer.dummy_ids');
  u32(9);
  u32(4);
  u64(3);
  u32(1);
  u32(2);
  u32(3);
  kvU32('mistral3.context_length', 131072);
  kvU32('mistral3.block_count', 48);
  kvU32('mistral3.expert_count', 128);
  kvU32('mistral3.expert_used_count', 8);

  return bb.toBytes();
}

Uint8List _buildSyntheticPngWithComfyPrompt(Map<String, dynamic> promptJson, {int width = 1024, int height = 1024}) {
  final bb = BytesBuilder();
  bb.add(const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);

  void addChunk(String type, List<int> data) {
    final len = ByteData(4)..setUint32(0, data.length, Endian.big);
    bb.add(len.buffer.asUint8List());
    bb.add(ascii.encode(type));
    bb.add(data);
    bb.add(const [0, 0, 0, 0]);
  }

  final ihdr = ByteData(13)
    ..setUint32(0, width, Endian.big)
    ..setUint32(4, height, Endian.big)
    ..setUint8(8, 8)
    ..setUint8(9, 2);
  addChunk('IHDR', ihdr.buffer.asUint8List());

  final payload = <int>[...latin1.encode('prompt'), 0, ...utf8.encode(jsonEncode(promptJson))];
  addChunk('tEXt', payload);
  addChunk('IEND', const []);

  return bb.toBytes();
}

void main() {
  group('Formatters, Prometheus & Slots Parsers', () {
    test('URL encoding, context formatters, and OpenAI curl snippet work cleanly', () {
      expect(urlEncodePath('author/model name'), 'author/model%20name');
      expect(formatContextWindow(131072), '128K ctx');
      expect(formatContextWindow(1000000), '1.0M ctx');
      expect(formatDuration(305), '5m 5s');
      expect(formatGb(12.0), '12.0 GB');
      expect(buildCurlSnippet('http://127.0.0.1:8080', 'openai', 'qwen2.5:14b'), contains('/v1/chat/completions'));
    });

    test('parseLlamaSwapHostMetrics extracts per-core CPU and memory/swap GiB', () {
      const sample = '''
# HELP llamaswap_cpu_util_percent CPU usage
llamaswap_cpu_util_percent{core="0"} 12.5
llamaswap_cpu_util_percent{core="1"} 27.5
llamaswap_memory_total_bytes 68289978368
llamaswap_memory_used_bytes 21474836480
llamaswap_memory_available_bytes 46815141888
llamaswap_swap_total_bytes 4294967296
llamaswap_swap_used_bytes 536870912
''';
      final m = parseLlamaSwapHostMetrics(sample);
      expect(m.coreCpuPercents, [12.5, 27.5]);
      expect(m.aggregateCpuPercent, closeTo(20.0, 0.01));
      expect(m.memoryUsedGiB, closeTo(20.0, 0.01));
      expect(m.swapTotalGiB, closeTo(4.0, 0.01));
      expect(m.swapUsedGiB, closeTo(0.5, 0.01));
    });

    test('parseLlamaCppMetrics extracts tok/s, KV-cache ratio, and active slots', () {
      const sample = '''
# HELP llamacpp:prompt_tokens_seconds Prompt speed
llamacpp:prompt_tokens_seconds 338.4
llamacpp:predicted_tokens_seconds 58.2
llamacpp:kv_cache_usage_ratio 0.42
llamacpp:requests_processing 1
llamacpp:requests_deferred 0
''';
      final m = parseLlamaCppMetrics(sample, modelId: 'mistral-5-nano');
      expect(m.modelId, 'mistral-5-nano');
      expect(m.promptTokensPerSec, closeTo(338.4, 0.01));
      expect(m.predictedTokensPerSec, closeTo(58.2, 0.01));
      expect(m.kvCacheUsageRatio, closeTo(0.42, 0.001));
      expect(m.requestsProcessing, 1);
      expect(m.requestsDeferred, 0);
    });

    test('parseLlamaSlotsJson detects active processing slot', () {
      const raw = '[{"id":0,"is_processing":true,"n_ctx":131072,"n_decoded":64,"timings":{"predicted_per_second":57.8}}]';
      final slots = parseLlamaSlotsJson(raw);
      expect(slots.length, 1);
      expect(slots.first.isProcessing, isTrue);
      expect(slots.first.nCtx, 131072);
      expect(slots.first.predictedPerSec, closeTo(57.8, 0.1));
    });
  });

  group('Pure-Dart GGUF Header Parser', () {
    test('parses synthetic GGUF v3 header, skips arrays, and resolves shards', () {
      final bytes = _buildSyntheticGgufV3();
      final header = GgufHeader.parseBytes(
        bytes,
        fileName: 'Demo-MoE-95B-UD-Q4_K_XL-00001-of-00002.gguf',
      );
      expect(header.valid, isTrue);
      expect(header.version, 3);
      expect(header.tensorCount, 420);
      expect(header.architecture, 'mistral3');
      expect(header.name, 'Demo-MoE-95B');
      expect(header.quantization, 'UD-Q4_K_XL');
      expect(header.contextLength, 131072);
      expect(header.blockCount, 48);
      expect(header.expertCount, 128);
      expect(header.expertUsedCount, 8);
      expect(header.shardIndex, 1);
      expect(header.shardCount, 2);
    });

    test('rejects invalid magic gracefully', () {
      final header = GgufHeader.parseBytes(Uint8List.fromList(List.filled(32, 0)));
      expect(header.valid, isFalse);
      expect(header.error, contains('magic'));
    });
  });

  group('GpuVramArbiter State Machine', () {
    test('refuses to evict an actively streaming LLM slot when ComfyUI requests GPU', () async {
      final llama = _FakeLlamaPort(
        running: ['mistral-5-nano-uncensored'],
        slots: const [LlamaSlotInfo(id: 0, isProcessing: true)],
      );
      final comfy = _FakeComfyPort();
      final arbiter = GpuVramArbiter(
        llamaSwap: llama,
        comfyUi: comfy,
        getNvmlVramUsedGiB: () => 14.8,
        pollInterval: const Duration(milliseconds: 5),
      );

      final decision = await arbiter.ensureReadyForComfyUi(jobLabel: 'LTX-2.5');
      expect(decision.allowed, isFalse);
      expect(decision.busyBlocked, isTrue);
      expect(llama.unloadCalls, 0);
      arbiter.dispose();
    });

    test('auto-unloads idle LLM before ComfyUI job', () async {
      const vram = 14.8;
      final llama = _FakeLlamaPort(
        running: ['mistral-5-nano'],
        slots: const [LlamaSlotInfo(id: 0, isProcessing: false)],
      );
      final comfy = _FakeComfyPort();
      final arbiter = GpuVramArbiter(
        llamaSwap: llama,
        comfyUi: comfy,
        getNvmlVramUsedGiB: () => llama.running.isEmpty ? 1.5 : vram,
        pollInterval: const Duration(milliseconds: 5),
      );

      final decision = await arbiter.ensureReadyForComfyUi(jobLabel: 'Qwen Omni');
      expect(decision.allowed, isTrue);
      expect(llama.unloadCalls, 1);
      expect(arbiter.state, ArbiterState.comfyUiLoaded);
      arbiter.dispose();
    });

    test('refuses to evict actively rendering ComfyUI job when LLM requests GPU', () async {
      final llama = _FakeLlamaPort();
      final comfy = _FakeComfyPort(
        busy: true,
        stats: const ComfySystemStats(online: true, torchVramTotalGiB: 13.4),
      );
      final arbiter = GpuVramArbiter(
        llamaSwap: llama,
        comfyUi: comfy,
        getNvmlVramUsedGiB: () => 13.8,
        pollInterval: const Duration(milliseconds: 5),
      );

      final decision = await arbiter.ensureReadyForLlm(targetModelId: 'mistral-5-nano');
      expect(decision.allowed, isFalse);
      expect(decision.busyBlocked, isTrue);
      expect(comfy.unloadCalls, 0);
      arbiter.dispose();
    });

    test('auto-frees idle ComfyUI VRAM (>512 MB) before LLM request', () async {
      final llama = _FakeLlamaPort();
      final comfy = _FakeComfyPort(
        busy: false,
        stats: const ComfySystemStats(online: true, torchVramTotalGiB: 9.2),
      );
      final arbiter = GpuVramArbiter(
        llamaSwap: llama,
        comfyUi: comfy,
        getNvmlVramUsedGiB: () => 2.0,
        pollInterval: const Duration(milliseconds: 5),
      );

      final decision = await arbiter.ensureReadyForLlm(targetModelId: 'mistral-5-nano-fast');
      expect(decision.allowed, isTrue);
      expect(comfy.unloadCalls, 1);
      expect(arbiter.state, ArbiterState.llmLoaded);
      arbiter.dispose();
    });

    test('freeAllVram unloads both llama-swap and ComfyUI cleanly', () async {
      final llama = _FakeLlamaPort(running: ['mistral-5-nano']);
      final comfy = _FakeComfyPort(stats: const ComfySystemStats(online: true, torchVramTotalGiB: 2.1));
      final arbiter = GpuVramArbiter(
        llamaSwap: llama,
        comfyUi: comfy,
        getNvmlVramUsedGiB: () => 1.0,
      );

      await arbiter.freeAllVram();
      expect(llama.unloadCalls, 1);
      expect(comfy.unloadCalls, 1);
      expect(arbiter.state, ArbiterState.idle);
      arbiter.dispose();
    });

    test('ensureReadyForLlm frees idle ComfyUI host RAM when requested and unloads previous idle LLM', () async {
      final llama = _FakeLlamaPort(
        running: ['mistral-5-nano-max'],
        slots: const [LlamaSlotInfo(id: 0, isProcessing: false)],
      );
      final comfy = _FakeComfyPort(
        busy: false,
        stats: const ComfySystemStats(online: true, torchVramTotalGiB: 0.1),
      );
      final arbiter = GpuVramArbiter(
        llamaSwap: llama,
        comfyUi: comfy,
        getNvmlVramUsedGiB: () => 1.0,
        pollInterval: const Duration(milliseconds: 5),
      );

      final decision = await arbiter.ensureReadyForLlm(
        targetModelId: 'mistral-5-nano-uncensored-max',
        freeComfyHostRam: true,
      );
      expect(decision.allowed, isTrue);
      expect(comfy.unloadCalls, 1);
      expect(llama.unloadCalls, 1);
      expect(arbiter.ownerLabel, 'Loading: mistral-5-nano-uncensored-max');
      arbiter.dispose();
    });

    test('ensureReadyForLlm refuses to switch away from an actively streaming LLM', () async {
      final llama = _FakeLlamaPort(
        running: ['mistral-5-nano-max'],
        slots: const [LlamaSlotInfo(id: 0, isProcessing: true)],
      );
      final comfy = _FakeComfyPort();
      final arbiter = GpuVramArbiter(
        llamaSwap: llama,
        comfyUi: comfy,
        getNvmlVramUsedGiB: () => 14.0,
        pollInterval: const Duration(milliseconds: 5),
      );

      final decision = await arbiter.ensureReadyForLlm(targetModelId: 'mistral-5-nano-uncensored-max');
      expect(decision.allowed, isFalse);
      expect(decision.busyBlocked, isTrue);
      expect(llama.unloadCalls, 0);
      arbiter.dispose();
    });
  });

  group('llama-swap SSE Loading State & Direct Proxy Resolution', () {
    test('parseSseModelStatus decodes JSON-encoded string payloads with starting/stopping/ready states', () {
      final encoded = jsonEncode([
        {'id': 'mistral-5-nano-uncensored-max', 'state': 'starting'},
        {'id': 'mistral-5-nano-max', 'state': 'stopping'},
        {'id': 'mistral-5-nano-fast', 'state': 'stopped'},
      ]);
      final parsed = LlamaSwapAdapter.parseSseModelStatus(encoded);
      expect(parsed.ready, isEmpty);
      expect(parsed.starting, ['mistral-5-nano-uncensored-max']);
      expect(parsed.stopping, ['mistral-5-nano-max']);
    });

    test('resolveDirectLoopbackProxy extracts direct loopback port and rejects remote hosts', () {
      expect(LlamaSwapAdapter.resolveDirectLoopbackProxy('http://localhost:10008'), 'http://127.0.0.1:10008');
      expect(LlamaSwapAdapter.resolveDirectLoopbackProxy('http://127.0.0.1:10004'), 'http://127.0.0.1:10004');
      expect(LlamaSwapAdapter.resolveDirectLoopbackProxy('http://192.168.1.50:10004'), isNull);
      expect(LlamaSwapAdapter.resolveDirectLoopbackProxy(''), isNull);
    });

    test('parseUpstreamLoadingStage extracts human-readable loading progress stages', () {
      expect(
        LlamaSwapAdapter.parseUpstreamLoadingStage(
          '0.02.637.769 I common_moe_cache_fit: --load-mode : dio (46512 MiB of host weights in pinned memory, 52519 MiB of RAM available)',
        ),
        contains('46512 MiB of host weights'),
      );
      expect(
        LlamaSwapAdapter.parseUpstreamLoadingStage('1.45.769.687 I srv server_run_i: model loaded'),
        contains('Model loaded'),
      );
    });
  });

  group('Safe YAML & Harness Sync + Backup Logic', () {
    final svc = HarnessSyncService();

    test('upsertPresetInYaml preserves comments, macros, and sibling presets', () {
      const sampleYaml = '''
# Top comment must survive!
healthCheckTimeout: 300
macros:
  llama_server: 'llama-server.exe'

models:
  # Keep this model comment too
  mistral-5-nano:
    cmd: >-
      \${llama_server} --reasoning-effort high
    ttl: 900
    unloadTimeout: 30

  mistral-5-nano-fast:
    cmd: >-
      \${llama_server} --reasoning-effort low
    ttl: 900
    unloadTimeout: 30
''';

      final updated = svc.upsertPresetInYaml(
        sampleYaml,
        const LlamaSwapPreset(
          id: 'mistral-5-nano-fast',
          aliases: ['fast-alias'],
          cmd: r'${llama_server} --reasoning-effort low --temp 0.8',
          ttl: 600,
          unloadTimeout: 30,
        ),
      );

      expect(updated, contains('# Top comment must survive!'));
      expect(updated, contains('# Keep this model comment too'));
      expect(updated, contains('ttl: 600'));
      expect(updated, contains('- "fast-alias"'));
      final parsed = svc.parsePresetsFromYaml(updated);
      expect(parsed.length, 2);
      expect(parsed.firstWhere((e) => e.id == 'mistral-5-nano-fast').ttl, 600);
    });

    test('buildVibeConfigToml updates llama-swap models while preserving [tools.bash]', () {
      const sampleToml = '''
active_model = "mistral-5-nano-max"
api_timeout = 300.0

[[providers]]
name = "llama-swap"
api_base = "http://127.0.0.1:8080/v1"

[[models]]
name = "mistral-5-nano"
provider = "llama-swap"
alias = "mistral-5-nano"
display_name = "Custom Display"

[tools.bash]
allowlist_extra = ["dotnet", "grep"]
''';

      final out = svc.buildVibeConfigToml(sampleToml, const [
        LlamaSwapPreset(id: 'mistral-5-nano', cmd: '--reasoning-effort high'),
        LlamaSwapPreset(id: 'new-local-llm', cmd: '--reasoning-effort max'),
      ]);

      expect(out, contains('display_name = "Custom Display"'));
      expect(out, contains('name = "new-local-llm"'));
      expect(out, contains('[tools.bash]'));
      expect(out, contains('allowlist_extra = ["dotnet", "grep"]'));
    });

    test('saveWithTimestampedBackup writes .bak before updating target file', () async {
      final tmp = await Directory.systemTemp.createTemp('vramdeck_test_');
      try {
        final target = p.join(tmp.path, 'sample.yaml');
        await File(target).writeAsString('old: value\n');

        final bak = await svc.saveWithTimestampedBackup(
          target,
          'new: value\n',
          now: DateTime(2026, 12, 28, 14, 5, 9),
        );

        expect(bak, endsWith('sample.yaml.20261228_140509.bak'));
        expect(await File(bak).readAsString(), 'old: value\n');
        expect(await File(target).readAsString(), 'new: value\n');
      } finally {
        await tmp.delete(recursive: true);
      }
    });
  });

  group('PNG Metadata Parser, Multi-Scene Video Workflows & Shell Sorting', () {
    test('extracts ComfyUI prompt, negative prompt, model, seed, and dimensions from PNG tEXt', () {
      final graph = ComfyWorkflowBuilders.buildQwenOmniImageGraph(
        prompt: 'A cyberpunk lighthouse at dusk',
        negativePrompt: 'blurry',
        width: 832,
        height: 1216,
        seed: 777123,
      );
      final pngBytes = _buildSyntheticPngWithComfyPrompt(graph, width: 832, height: 1216);
      final meta = PngMetadataParser.parseBytes(pngBytes);

      expect(meta.hasMetadata, isTrue);
      expect(meta.positivePrompt, 'A cyberpunk lighthouse at dusk');
      expect(meta.negativePrompt, 'blurry');
      expect(meta.modelName, 'qwen-image-2.1-omni-v0.2-Q6_K.gguf');
      expect(meta.seed, '777123');
      expect(meta.width, 832);
      expect(meta.height, 1216);
      expect(meta.steps, 4);
    });

    test('LTX-2.5 graph wires Style Prompt Node, Multi-Scene Guides, and official distilled/refine pipeline', () {
      final graph = ComfyWorkflowBuilders.buildLtx25VideoGraph(
        visualPrompt: 'Ocean waves crashing on black sand',
        soundsPrompt: 'Crashing waves and seagulls',
        width: 1280,
        height: 704,
        frames: 97,
        seed: 42,
        uploadedSceneImages: const ['scene_0.png', 'scene_1.png', 'scene_2.png'],
        sceneStrength: 0.8,
        stylePresetId: 'cyberpunk',
        enable2xUpscale: true,
      );
      expect(graph['user_prompt']['class_type'], 'PrimitiveStringMultiline');
      expect((graph['user_prompt']['inputs'] as Map)['value'], contains('[VISUAL] Ocean waves'));
      expect(graph['style_prompt']['class_type'], 'PrimitiveStringMultiline');
      expect((graph['style_prompt']['inputs'] as Map)['value'], contains('cyberpunk'));
      expect(graph['combined_prompt']['class_type'], 'StringConcatenate');
      expect((graph['3']['inputs'] as Map)['prompt'], ['combined_prompt', 0]);

      expect(graph['3']['class_type'], 'LTXV25ImgToVideo');
      expect((graph['3']['inputs'] as Map)['mode'], 'i2v');
      expect((graph['3']['inputs'] as Map)['length'], 97);
      expect(graph['sep_av']['class_type'], 'LTXVSeparateAVLatent');
      expect(graph['scene_2_guide']['class_type'], 'LTXVAddGuide');
      expect((graph['scene_2_guide']['inputs'] as Map)['frame_idx'], 48);
      expect(graph['scene_3_guide']['class_type'], 'LTXVAddGuide');
      expect((graph['scene_3_guide']['inputs'] as Map)['frame_idx'], 96);
      expect(graph['concat_av']['class_type'], 'LTXVConcatAVLatent');
      expect(graph['crop_guides']['class_type'], 'LTXV25CropVideoGuide');

      expect(graph['4']['class_type'], 'LTXV25KSampler');
      expect((graph['4']['inputs'] as Map)['schedule'], 'distilled (8 steps)');
      expect(graph['6']['class_type'], 'LTXV25LatentUpscale');
      expect(graph['7']['class_type'], 'LTXV25KSampler');
      expect((graph['7']['inputs'] as Map)['schedule'], 'refine (3 steps)');

      final parsedMeta = PngMetadataParser.parseComfyPromptJson(jsonEncode(graph));
      expect(parsedMeta.positivePrompt, contains('Ocean waves crashing on black sand'));
      expect(parsedMeta.positivePrompt, contains('cyberpunk'));

      for (final id in const ['anime', 'real', 'cyberpunk', 'medieval', 'horror', 'fantasy']) {
        final preset = VideoStylePreset.byId(id);
        expect(preset.id, id);
        expect(preset.prompt.length, greaterThan(120));
      }
    });

    test('WindowsShell sorts scene paths naturally (0 before 1 before 10, a before b) and parses multi-select buffers', () {
      final sorted = WindowsShell.sortPathsNaturally(const [
        r'D:\scenes\scene_10.png',
        r'D:\scenes\b_city.png',
        r'D:\scenes\scene_2.png',
        r'D:\scenes\0_intro.png',
        r'D:\scenes\a_forest.png',
        r'D:\scenes\1_mid.png',
        r'D:\scenes\scene_1.png',
      ]);
      expect(
        sorted.map((s) => p.basename(s)).toList(),
        const ['0_intro.png', '1_mid.png', 'a_forest.png', 'b_city.png', 'scene_1.png', 'scene_2.png', 'scene_10.png'],
      );

      final singleBuf = 'D:\\img\\one.png\x00\x00'.codeUnits;
      expect(WindowsShell.parseOpenFileNameBuffer(singleBuf), [r'D:\img\one.png']);

      final multiBuf = 'D:\\img\x00b.png\x00a.png\x00\x00'.codeUnits;
      expect(WindowsShell.parseOpenFileNameBuffer(multiBuf), [r'D:\img\b.png', r'D:\img\a.png']);
    });
  });

  group('ComfyUI Execution Error Parsing & Controller Error Logging', () {
    test('parseExecutionError extracts clean summary and OOM details without tensor dumps', () {
      final status = <String, dynamic>{
        'status_str': 'error',
        'completed': false,
        'messages': [
          ['execution_start', {'prompt_id': 'p-123'}],
          ['execution_cached', {'nodes': ['1', '2']}],
          [
            'execution_error',
            {
              'prompt_id': 'p-123',
              'node_id': '9',
              'node_type': 'KSamplerAdvanced',
              'exception_type': 'torch.OutOfMemoryError',
              'exception_message':
                  'Allocation on device 0 would exceed allowed memory. (out of memory)\n'
                  'Currently allocated     : 13.08 GiB\n'
                  'Requested               : 2.45 GiB\n'
                  'Device limit            : 15.99 GiB\n',
              'traceback': [
                '  File "execution.py", line 500, in execute\n',
                '  File "samplers.py", line 912, in sample\n',
                '  File "functional.py", line 3012, in rms_norm\n    return torch.rms_norm(input)\n',
              ],
              'current_inputs': {'latent_image': ['tensor([[[0., 0., 0., 0.]]])']},
            },
          ],
        ],
      };

      final parsed = ComfyUiAdapter.parseExecutionError(status, promptId: 'p-123');
      expect(parsed.promptId, 'p-123');
      expect(parsed.nodeId, '9');
      expect(parsed.nodeType, 'KSamplerAdvanced');
      expect(parsed.exceptionType, 'torch.OutOfMemoryError');
      expect(
        parsed.summary,
        'ComfyUI KSamplerAdvanced (#9) failed — torch.OutOfMemoryError: Allocation on device 0 would exceed allowed memory. (out of memory)',
      );
      expect(parsed.summary, isNot(contains('tensor(')));

      final lines = parsed.toLogLines(maxTracebackFrames: 2);
      expect(lines.first, contains('[ERROR] ComfyUI KSamplerAdvanced (#9) failed'));
      expect(lines.first, contains('[prompt p-123]'));
      expect(lines.any((l) => l.contains('Currently allocated     : 13.08 GiB')), isTrue);
      expect(lines.any((l) => l.contains('Requested               : 2.45 GiB')), isTrue);
      expect(lines.any((l) => l.contains('Traceback (last 2 of 3 frames):')), isTrue);
      expect(lines.any((l) => l.contains('rms_norm')), isTrue);
    });

    test('parseExecutionError handles direct WebSocket execution_error payloads', () {
      final wsData = <String, dynamic>{
        'prompt_id': 'ws-42',
        'node_id': '4',
        'node_type': 'LTXV25KSampler',
        'exception_type': 'RuntimeError',
        'exception_message': 'CUDA error: invalid configuration argument',
      };
      final parsed = ComfyUiAdapter.parseExecutionError(wsData);
      expect(parsed.summary, 'ComfyUI LTXV25KSampler (#4) failed — RuntimeError: CUDA error: invalid configuration argument');
    });

    test('ControlPlaneController.setError records red error state and appends to unified logs', () {
      final ctrl = ControlPlaneController();
      try {
        ctrl.setNotice('Queued video');
        expect(ctrl.notice, 'Queued video');
        expect(ctrl.lastError, isEmpty);

        ctrl.setError('Video generation failed: OutOfMemoryError');
        expect(ctrl.lastError, 'Video generation failed: OutOfMemoryError');
        expect(ctrl.notice, isEmpty);
        expect(ctrl.logs, isNotEmpty);
        expect(ctrl.logs.last.source, 'system');
        expect(ctrl.logs.last.line, '[ERROR] Video generation failed: OutOfMemoryError');

        ctrl.clearError();
        expect(ctrl.lastError, isEmpty);
        expect(ctrl.logs.last.line, '[ERROR] Video generation failed: OutOfMemoryError');
      } finally {
        ctrl.dispose();
      }
    });
  });

  group('Windows Native FFI Telemetry Smoke Test', () {
    test('collects live GPU/RAM/Commit/Disk metrics via pure dart:ffi on Windows', () {
      if (!Platform.isWindows) return;
      final collector = WindowsTelemetryCollector()..init();
      try {
        final sample = collector.sample(forceDisk: true);
        expect(sample.ramTotalGiB, greaterThan(2.0));
        expect(sample.commitTotalGiB, greaterThan(0.0));
        expect(sample.diskC.totalGiB, greaterThan(5.0));
        if (sample.gpuAvailable) {
          expect(sample.vramTotalGiB, greaterThan(2.0));
          expect(sample.gpuName, isNotEmpty);
          expect(sample.vramBuckets.totalGiB, lessThanOrEqualTo(sample.vramTotalGiB * 2.0));
        }
      } finally {
        collector.dispose();
      }
    });
  });
}
