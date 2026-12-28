/// Stateless formatting helpers and JSON/Prometheus parsers for `llama-swap`,
/// `llama-server`, and ComfyUI API payloads.
library;

import 'dart:convert';

import 'models.dart';

/// Percent-encodes each path segment of [value] while preserving `/` separators.
String urlEncodePath(String value) {
  return value.split('/').map(Uri.encodeComponent).join('/');
}

/// Formats a context window size in [tokens] into a compact badge label such as
/// `128K ctx` or `1.0M ctx`.
String formatContextWindow(int tokens) {
  if (tokens <= 0) return 'Context n/a';
  if (tokens >= 1000000) return '${(tokens / 1000000).toStringAsFixed(1)}M ctx';
  if (tokens >= 1024) {
    final k = tokens % 1024 == 0 ? tokens ~/ 1024 : tokens ~/ 1000;
    return '${k}K ctx';
  }
  return '$tokens ctx';
}

/// Formats a TTL duration in [seconds] into a concise human-readable string.
String formatDuration(int seconds) {
  if (seconds <= 0) return 'No TTL';
  if (seconds < 60) return '${seconds}s';
  final mins = seconds ~/ 60;
  final rem = seconds % 60;
  if (mins < 60) return rem > 0 ? '${mins}m ${rem}s' : '${mins}m';
  final hrs = mins ~/ 60;
  final remMin = mins % 60;
  return '${hrs}h ${remMin}m';
}

/// Formats a gigabyte quantity [gb] to one decimal place (e.g. `12.0 GB`).
String formatGb(double gb) => '${gb.toStringAsFixed(1)} GB';

/// Formats a byte count [bytes] as `GiB` when at least 1 GiB, or `MiB`
/// otherwise.
String formatBytesGiB(int bytes) {
  if (bytes <= 0) return '0.0 GB';
  final gib = bytes / (1024 * 1024 * 1024);
  if (gib >= 1.0) return '${gib.toStringAsFixed(2)} GiB';
  final mib = bytes / (1024 * 1024);
  return '${mib.toStringAsFixed(1)} MiB';
}

/// Builds a copy-ready `curl` example targeting [baseUrl] for the requested
/// [endpointKind] (`models` or OpenAI chat completions) and [modelId].
String buildCurlSnippet(String baseUrl, String endpointKind, String modelId) {
  final model = modelId.isEmpty ? 'your-model-id' : modelId;
  final escaped = jsonEncode(model);
  if (endpointKind == 'models') {
    return 'curl -s $baseUrl/v1/models';
  }
  return 'curl -s $baseUrl/v1/chat/completions '
      '-H "Content-Type: application/json" '
      '-d \'{"model":$escaped,"messages":[{"role":"user","content":"Hello!"}],"max_tokens":64}\'';
}

/// Parses `GET /running` JSON from `llama-swap` into active [RunningInfo] items.
///
/// Returns an empty list if [raw] is malformed or contains no `running` array.
List<RunningInfo> parseRunningJson(String raw) {
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) return const [];
    final list = decoded['running'];
    if (list is! List) return const [];
    return list.whereType<Map<String, dynamic>>().map((item) {
      return RunningInfo(
        model: _str(item['model']),
        state: _str(item['state'], 'ready'),
        proxy: _str(item['proxy']),
        command: _str(item['cmd']),
        ttl: _int(item['ttl']),
      );
    }).toList();
  } catch (_) {
    return const [];
  }
}

/// Returns whether [id] or its optional [raw] catalog metadata corresponds to
/// an image-generation model (`sd-server`) rather than a chat LLM.
bool isLikelyImageModelId(String id, [Map<String, dynamic>? raw]) {
  final lower = id.toLowerCase();
  if (lower.contains('flux') || lower.contains('qwen-image') || lower.contains('sd-') || lower.contains('sdxl')) {
    return true;
  }
  final meta = raw?['meta'];
  if (meta is Map<String, dynamic>) {
    final ls = meta['llamaswap'];
    if (ls is Map<String, dynamic> && ls['cmd'] is String && (ls['cmd'] as String).toLowerCase().contains('sd-server')) {
      return true;
    }
  }
  return false;
}

/// Parses `GET /v1/models` JSON [raw] and merges active runtime state from
/// [running] to produce the UI's [ModelInfo] catalog.
List<ModelInfo> parseModelsJson(String raw, List<RunningInfo> running) {
  final decoded = jsonDecode(raw);
  if (decoded is! Map<String, dynamic>) return const [];
  final data = decoded['data'];
  if (data is! List) return const [];
  final byModel = {for (final r in running) r.model: r};

  return data.whereType<Map<String, dynamic>>().map((item) {
    final id = _str(item['id']);
    final statusObj = item['status'];
    final status = statusObj is Map<String, dynamic> ? _str(statusObj['value'], 'unloaded') : 'unloaded';
    final ctxWin = _int(item['context_window']);
    final ctxLen = _int(item['context_length']);
    final meta = item['meta'];
    final ls = meta is Map<String, dynamic> ? meta['llamaswap'] : null;
    final aliases = ls is Map<String, dynamic> ? _strList(ls['aliases']) : const <String>[];
    var efforts = <String>[];
    final reasoning = item['reasoning'];
    if (reasoning is Map<String, dynamic>) {
      efforts = _strList(reasoning['supported_efforts']);
    }
    if (efforts.isEmpty && ls is Map<String, dynamic> && ls['reasoning'] is Map<String, dynamic>) {
      efforts = _strList((ls['reasoning'] as Map<String, dynamic>)['efforts']);
    }
    final caps = item['capabilities'];
    final tools = caps is Map<String, dynamic> && caps['function_calling'] == true;
    final run = byModel[id];
    final runtimeState = run?.state ?? status;

    return ModelInfo(
      id: id,
      status: status,
      runtimeState: runtimeState,
      ownedBy: _str(item['owned_by']),
      proxy: run?.proxy ?? '',
      contextWindow: ctxWin > 0 ? ctxWin : ctxLen,
      ttl: run?.ttl ?? 0,
      loaded: runtimeState == 'ready' || runtimeState == 'loaded',
      aliases: aliases,
      reasoningEfforts: efforts,
      functionCalling: tools,
      isImageModel: isLikelyImageModelId(id, item),
      raw: item,
    );
  }).toList();
}

/// Parses `llama-swap` profile metadata JSON [raw] into available profiles and
/// the currently active profile name.
({List<ProfileInfo> profiles, String active}) parseProfilesJson(String raw) {
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) return (profiles: const [], active: '');
    final active = _str(decoded['active']);
    final rawList = decoded['profiles'];
    final profiles = rawList is List
        ? rawList.whereType<Map<String, dynamic>>().map((item) {
            final id = _str(item['id']).isNotEmpty ? _str(item['id']) : _str(item['name']);
            return ProfileInfo(id: id, description: _str(item['description']));
          }).toList()
        : const <ProfileInfo>[];
    return (profiles: profiles, active: active);
  } catch (_) {
    return (profiles: const [], active: '');
  }
}

/// Parses Prometheus host metrics scraped from `llama-swap` `GET /metrics`.
///
/// Extracts per-core `llamaswap_cpu_util_percent` series along with host memory
/// and swap byte gauges converted to GiB.
LlamaSwapHostMetrics parseLlamaSwapHostMetrics(String raw) {
  if (raw.trim().isEmpty) return const LlamaSwapHostMetrics();
  final cores = <int, double>{};
  double memTotal = 0, memUsed = 0, memAvail = 0, swapTotal = 0, swapUsed = 0;
  final coreRegex = RegExp(r'^llamaswap_cpu_util_percent\{[^}]*core="(\d+)"[^}]*\}\s+([0-9eE.+\-]+)');

  for (final rawLine in raw.split('\n')) {
    final line = rawLine.trim();
    if (line.isEmpty || line.startsWith('#')) continue;

    final cm = coreRegex.firstMatch(line);
    if (cm != null) {
      final idx = int.tryParse(cm.group(1)!) ?? 0;
      final val = double.tryParse(cm.group(2)!) ?? 0;
      cores[idx] = val.clamp(0.0, 100.0);
      continue;
    }

    final sp = line.lastIndexOf(' ');
    if (sp <= 0) continue;
    final key = line.substring(0, sp).trim();
    final val = double.tryParse(line.substring(sp + 1).trim());
    if (val == null) continue;
    const gib = 1024.0 * 1024.0 * 1024.0;
    if (key == 'llamaswap_memory_total_bytes') {
      memTotal = val / gib;
    } else if (key == 'llamaswap_memory_used_bytes') {
      memUsed = val / gib;
    } else if (key == 'llamaswap_memory_available_bytes') {
      memAvail = val / gib;
    } else if (key == 'llamaswap_swap_total_bytes') {
      swapTotal = val / gib;
    } else if (key == 'llamaswap_swap_used_bytes') {
      swapUsed = val / gib;
    }
  }

  final sortedKeys = cores.keys.toList()..sort();
  final coreList = [for (final k in sortedKeys) cores[k]!];
  final avgCpu = coreList.isEmpty ? 0.0 : coreList.reduce((a, b) => a + b) / coreList.length;

  return LlamaSwapHostMetrics(
    coreCpuPercents: coreList,
    aggregateCpuPercent: avgCpu,
    memoryTotalGiB: memTotal,
    memoryUsedGiB: memUsed,
    memoryAvailableGiB: memAvail,
    swapTotalGiB: swapTotal,
    swapUsedGiB: swapUsed,
  );
}

/// Parses Prometheus inference metrics from `GET /upstream/<model_id>/metrics`
/// emitted by `llama-server --metrics`.
///
/// Associates the returned snapshot with [modelId].
LlamaCppInferenceMetrics parseLlamaCppMetrics(String raw, {String modelId = ''}) {
  if (raw.trim().isEmpty) return LlamaCppInferenceMetrics(modelId: modelId);
  double promptTps = 0, predTps = 0, kvRatio = 0;
  int processing = 0, deferred = 0;

  for (final rawLine in raw.split('\n')) {
    final line = rawLine.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    final sp = line.lastIndexOf(' ');
    if (sp <= 0) continue;
    var key = line.substring(0, sp).trim();
    // Strip optional Prometheus label sets so metric matching stays resilient.
    final brace = key.indexOf('{');
    if (brace > 0) key = key.substring(0, brace);
    final val = double.tryParse(line.substring(sp + 1).trim());
    if (val == null) continue;

    switch (key) {
      case 'llamacpp:prompt_tokens_seconds':
        promptTps = val;
      case 'llamacpp:predicted_tokens_seconds':
        predTps = val;
      case 'llamacpp:kv_cache_usage_ratio':
        kvRatio = val.clamp(0.0, 1.0);
      case 'llamacpp:requests_processing':
        processing = val.round();
      case 'llamacpp:requests_deferred':
        deferred = val.round();
    }
  }

  return LlamaCppInferenceMetrics(
    modelId: modelId,
    promptTokensPerSec: promptTps,
    predictedTokensPerSec: predTps,
    kvCacheUsageRatio: kvRatio,
    requestsProcessing: processing,
    requestsDeferred: deferred,
  );
}

/// Parses `GET /upstream/<model_id>/slots` JSON [raw] from `llama-server`.
///
/// Recognizes both modern boolean `is_processing` and legacy integer `state == 1`
/// fields for active slot detection.
List<LlamaSlotInfo> parseLlamaSlotsJson(String raw) {
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! List) return const [];
    return decoded.whereType<Map<String, dynamic>>().map((s) {
      final timings = s['timings'] is Map<String, dynamic> ? s['timings'] as Map<String, dynamic> : null;
      return LlamaSlotInfo(
        id: _int(s['id']),
        isProcessing: s['is_processing'] == true || s['state'] == 1,
        nCtx: _int(s['n_ctx']),
        nDecoded: _int(s['n_decoded']),
        promptPerSec: timings != null && timings['prompt_per_second'] is num
            ? (timings['prompt_per_second'] as num).toDouble()
            : 0,
        predictedPerSec: timings != null && timings['predicted_per_second'] is num
            ? (timings['predicted_per_second'] as num).toDouble()
            : 0,
      );
    }).toList();
  } catch (_) {
    return const [];
  }
}

/// Parses ComfyUI's `GET /api/system_stats` JSON [raw] into a [ComfySystemStats]
/// record with all memory fields converted to GiB.
ComfySystemStats parseComfySystemStatsJson(String raw) {
  try {
    final root = jsonDecode(raw);
    if (root is! Map<String, dynamic>) return const ComfySystemStats();
    final sys = root['system'] is Map<String, dynamic> ? root['system'] as Map<String, dynamic> : const <String, dynamic>{};
    final devices = root['devices'] is List ? root['devices'] as List : const [];
    final dev = devices.isNotEmpty && devices.first is Map<String, dynamic>
        ? devices.first as Map<String, dynamic>
        : const <String, dynamic>{};
    const gib = 1024.0 * 1024.0 * 1024.0;
    return ComfySystemStats(
      online: true,
      version: _str(sys['comfyui_version']),
      pytorchVersion: _str(sys['pytorch_version']),
      deviceName: _str(dev['name']),
      vramTotalGiB: _num(dev['vram_total']) / gib,
      vramFreeGiB: _num(dev['vram_free']) / gib,
      torchVramTotalGiB: _num(dev['torch_vram_total']) / gib,
      torchVramFreeGiB: _num(dev['torch_vram_free']) / gib,
      ramTotalGiB: _num(sys['ram_total']) / gib,
      ramFreeGiB: _num(sys['ram_free']) / gib,
    );
  } catch (_) {
    return const ComfySystemStats();
  }
}

/// Parses generic JSON hardware status responses into a [HardwareInfo] summary.
HardwareInfo parseHardwareInfo(String raw) {
  if (raw.trim().isEmpty) return const HardwareInfo();
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) {
      return HardwareInfo(available: true, summary: _truncate(raw.trim(), 96));
    }
    Map<String, dynamic> gpu = decoded;
    if (decoded['gpus'] is List && (decoded['gpus'] as List).isNotEmpty && (decoded['gpus'] as List).first is Map<String, dynamic>) {
      gpu = (decoded['gpus'] as List).first as Map<String, dynamic>;
    } else if (decoded['gpu'] is Map<String, dynamic>) {
      gpu = decoded['gpu'] as Map<String, dynamic>;
    }

    final gpuName = _firstStr(gpu, const ['name', 'model', 'device', 'gpu_name']);
    final vramUsed = _toGb(_firstNum(gpu, const ['vram_used_bytes', 'memory_used_bytes', 'vram_used_mb', 'memory_used_mb', 'vram_used', 'memory_used', 'used_vram']));
    final vramTotal = _toGb(_firstNum(gpu, const ['vram_total_bytes', 'memory_total_bytes', 'vram_total_mb', 'memory_total_mb', 'vram_total', 'memory_total', 'total_vram']));
    final vramPct = vramTotal > 0
        ? (vramUsed / vramTotal * 100).clamp(0.0, 100.0)
        : _firstNum(gpu, const ['vram_percent', 'memory_percent', 'vram_usage_percent']).clamp(0.0, 100.0);
    final gpuUtil = _firstNum(gpu, const ['utilization', 'gpu_utilization', 'gpu_percent', 'util_percent', 'load']).clamp(0.0, 100.0);

    final mem = (decoded['memory'] ?? decoded['ram'] ?? decoded['system'] ?? decoded) is Map<String, dynamic>
        ? (decoded['memory'] ?? decoded['ram'] ?? decoded['system'] ?? decoded) as Map<String, dynamic>
        : decoded;
    final ramUsed = _toGb(_firstNum(mem, const ['ram_used_bytes', 'used_bytes', 'ram_used_mb', 'used_mb', 'ram_used', 'used']));
    final ramTotal = _toGb(_firstNum(mem, const ['ram_total_bytes', 'total_bytes', 'ram_total_mb', 'total_mb', 'ram_total', 'total']));
    final ramPct = ramTotal > 0
        ? (ramUsed / ramTotal * 100).clamp(0.0, 100.0)
        : _firstNum(mem, const ['ram_percent', 'memory_percent']).clamp(0.0, 100.0);

    final cpu = decoded['cpu'] is Map<String, dynamic> ? decoded['cpu'] as Map<String, dynamic> : decoded;
    final cpuPct = _firstNum(cpu, const ['usage', 'percent', 'utilization', 'load', 'cpu_percent', 'cpu_usage']).clamp(0.0, 100.0);

    final summary = vramTotal > 0
        ? '${formatGb(vramUsed)} / ${formatGb(vramTotal)} VRAM'
        : (ramTotal > 0 ? '${formatGb(ramUsed)} / ${formatGb(ramTotal)} RAM' : (gpuName.isNotEmpty ? gpuName : 'Hardware online'));

    return HardwareInfo(
      available: true,
      gpuName: gpuName,
      vramUsedGb: vramUsed,
      vramTotalGb: vramTotal,
      vramPercent: vramPct,
      gpuUtilPercent: gpuUtil,
      ramUsedGb: ramUsed,
      ramTotalGb: ramTotal,
      ramPercent: ramPct,
      cpuPercent: cpuPct,
      summary: summary,
    );
  } catch (_) {
    return HardwareInfo(available: true, summary: _truncate(raw.trim(), 96));
  }
}

/// Parses generic JSON throughput responses into a [PerformanceInfo] snapshot.
PerformanceInfo parsePerformanceInfo(String raw) {
  if (raw.trim().isEmpty) return const PerformanceInfo();
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) {
      return PerformanceInfo(available: true, summary: _truncate(raw.trim(), 96));
    }
    final target = decoded['summary'] is Map<String, dynamic> ? decoded['summary'] as Map<String, dynamic> : decoded;
    final genTps = _firstNum(target, const ['tokens_per_second', 'generation_tps', 'gen_tps', 'eval_tps', 'avg_tokens_per_second', 'tps']);
    final promptTps = _firstNum(target, const ['prompt_tps', 'prompt_tokens_per_second', 'prefill_tps']);
    final latency = _firstNum(target, const ['avg_latency_ms', 'latency_ms', 'ttft_ms', 'avg_ttft_ms']);
    final total = _firstNum(target, const ['total_requests', 'requests', 'request_count']).round();
    final active = _firstNum(target, const ['active_requests', 'in_flight']).round();
    final summary = genTps > 0
        ? '${genTps.toStringAsFixed(1)} tok/s'
        : (total > 0 ? '$total requests' : 'Idle');

    return PerformanceInfo(
      available: true,
      promptTps: promptTps,
      generationTps: genTps,
      avgLatencyMs: latency,
      totalRequests: total,
      activeRequests: active,
      summary: summary,
    );
  } catch (_) {
    return PerformanceInfo(available: true, summary: _truncate(raw.trim(), 96));
  }
}

/// Summarizes a raw Prometheus text scrape [raw] by counting series lines and
/// selecting up to 12 high-signal metric highlights.
MetricsSummary parseMetricsSummary(String raw) {
  if (raw.trim().isEmpty) return const MetricsSummary();
  var series = 0;
  final highlights = <MetricHighlight>[];
  for (final rawLine in raw.split('\n')) {
    final line = rawLine.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    series++;
    final sp = line.lastIndexOf(' ');
    if (sp <= 0) continue;
    final key = line.substring(0, sp);
    final val = line.substring(sp + 1);
    final lower = key.toLowerCase();
    if (highlights.length < 12 &&
        (lower.contains('llama') ||
            lower.contains('model') ||
            lower.contains('request') ||
            lower.contains('token') ||
            lower.contains('process_resident_memory'))) {
      highlights.add(MetricHighlight(key, val));
    }
  }
  return MetricsSummary(available: true, seriesCount: series, highlights: highlights, raw: raw);
}

String _str(Object? v, [String fallback = '']) => v is String ? v : fallback;
int _int(Object? v) => v is num ? v.toInt() : 0;
double _num(Object? v) => v is num ? v.toDouble() : 0.0;
List<String> _strList(Object? v) => v is List ? v.whereType<String>().toList() : const [];

double _firstNum(Map<String, dynamic> obj, List<String> keys) {
  for (final k in keys) {
    final v = obj[k];
    if (v is num) return v.toDouble();
  }
  return 0;
}

String _firstStr(Map<String, dynamic> obj, List<String> keys) {
  for (final k in keys) {
    final v = obj[k];
    if (v is String && v.isNotEmpty) return v;
  }
  return '';
}

double _toGb(double value) {
  if (value <= 0) return 0;
  if (value > 10000000) return value / (1024 * 1024 * 1024);
  if (value > 512) return value / 1024;
  return value;
}

String _truncate(String s, int max) => s.length <= max ? s : s.substring(0, max);
