/// Immutable data models shared across VramDeck's backend adapters, native
/// telemetry isolate, VRAM arbiter, and desktop UI tabs.
library;

import 'dart:convert';
import 'dart:typed_data';

/// Connection endpoints and filesystem settings for local AI backends.
class ServerConfig {
  /// Path to the `llama-swap` executable.
  final String binary;

  /// Path to the hot-reloaded `llama-swap-config.yaml` file.
  final String configPath;

  /// Host and port string (`host:port`) bound by `llama-swap`.
  final String listen;

  /// Directory passed via `LLAMA_CACHE` when starting `llama-swap`.
  final String llamaCache;

  /// Directory passed via `HF_HOME` for Hugging Face downloads and cache.
  final String huggingFaceHome;

  /// Hostname or IP address serving `llama-swap`.
  final String host;

  /// TCP port serving `llama-swap` (default `8080`).
  final int port;

  /// Hostname or IP address serving ComfyUI.
  final String comfyHost;

  /// TCP port serving ComfyUI (default `8188`).
  final int comfyPort;

  /// Polling interval in milliseconds used for periodic backend status updates.
  final int refreshIntervalMs;

  /// Creates a backend configuration with sensible local workstation defaults.
  const ServerConfig({
    this.binary = r'D:\AI\bin\llama-swap\llama-swap.exe',
    this.configPath = r'D:\AI\llama-swap-config.yaml',
    this.listen = '127.0.0.1:8080',
    this.llamaCache = r'D:\AI\models\llama_cache',
    this.huggingFaceHome = r'D:\AI\models\huggingface',
    this.host = '127.0.0.1',
    this.port = 8080,
    this.comfyHost = '127.0.0.1',
    this.comfyPort = 8188,
    this.refreshIntervalMs = 5000,
  });

  /// Base HTTP URL for `llama-swap`, e.g. `http://127.0.0.1:8080`.
  String get baseUrl => 'http://$host:$port';

  /// Base HTTP URL for ComfyUI, e.g. `http://127.0.0.1:8188`.
  String get comfyBaseUrl => 'http://$comfyHost:$comfyPort';

  /// Base WebSocket URL for ComfyUI live execution events and previews.
  String get comfyWsBaseUrl => 'ws://$comfyHost:$comfyPort';

  /// Returns a copy of this configuration with selected fields overridden.
  ServerConfig copyWith({
    String? binary,
    String? configPath,
    String? listen,
    String? llamaCache,
    String? huggingFaceHome,
    String? host,
    int? port,
    String? comfyHost,
    int? comfyPort,
    int? refreshIntervalMs,
  }) {
    return ServerConfig(
      binary: binary ?? this.binary,
      configPath: configPath ?? this.configPath,
      listen: listen ?? this.listen,
      llamaCache: llamaCache ?? this.llamaCache,
      huggingFaceHome: huggingFaceHome ?? this.huggingFaceHome,
      host: host ?? this.host,
      port: port ?? this.port,
      comfyHost: comfyHost ?? this.comfyHost,
      comfyPort: comfyPort ?? this.comfyPort,
      refreshIntervalMs: refreshIntervalMs ?? this.refreshIntervalMs,
    );
  }

  /// Builds a [ServerConfig] by parsing a `host:port` [listen] address onto [base].
  ///
  /// Wildcard bind addresses (`0.0.0.0` and `::1`) are normalized to `127.0.0.1`
  /// so HTTP clients always connect over IPv4 loopback.
  static ServerConfig fromListen(String listen, {ServerConfig base = const ServerConfig()}) {
    final trimmed = listen.trim().replaceFirst(RegExp(r'^https?://'), '');
    final idx = trimmed.lastIndexOf(':');
    var host = base.host;
    var port = base.port;
    if (idx > 0) {
      final h = trimmed.substring(0, idx);
      final p = int.tryParse(trimmed.substring(idx + 1));
      if (h.isNotEmpty) host = h;
      if (p != null && p > 0 && p <= 65535) port = p;
    } else if (trimmed.isNotEmpty) {
      host = trimmed;
    }
    if (host == '0.0.0.0' || host == '::1') host = '127.0.0.1';
    return base.copyWith(listen: '$host:$port', host: host, port: port);
  }
}

/// Metadata and live runtime status for a single model configured in `llama-swap`.
class ModelInfo {
  /// Primary model identifier exposed by `/v1/models`.
  final String id;

  /// Configured or reported status string (`unloaded`, `loading`, `ready`).
  final String status;

  /// Live runtime state merged from `/running` when active.
  final String runtimeState;

  /// Model owner tag reported by the OpenAI catalog response.
  final String ownedBy;

  /// Upstream proxy address assigned to the running child process, if loaded.
  final String proxy;

  /// Context window length in tokens, or `0` when unspecified.
  final int contextWindow;

  /// Idle unload timeout in seconds configured for the preset.
  final int ttl;

  /// Whether the model is currently loaded and ready to serve requests.
  final bool loaded;

  /// Alternative model names routed to this preset.
  final List<String> aliases;

  /// Supported reasoning effort levels advertised by the model metadata.
  final List<String> reasoningEfforts;

  /// Whether the model advertises tool / function calling support.
  final bool functionCalling;

  /// Whether the preset routes to an image generator (`sd-server`) rather than
  /// a chat LLM.
  final bool isImageModel;

  /// Raw JSON object returned by `/v1/models` for debugging and inspection.
  final Map<String, dynamic> raw;

  /// Creates a [ModelInfo] record.
  const ModelInfo({
    required this.id,
    this.status = 'unloaded',
    this.runtimeState = 'unloaded',
    this.ownedBy = '',
    this.proxy = '',
    this.contextWindow = 0,
    this.ttl = 0,
    this.loaded = false,
    this.aliases = const [],
    this.reasoningEfforts = const [],
    this.functionCalling = false,
    this.isImageModel = false,
    this.raw = const {},
  });

  /// Whether [id] identifies an uncensored variant.
  bool get isUncensored => id.toLowerCase().contains('uncensored');

  /// Whether this model is currently starting up or loading weights into memory.
  bool get isLoading => runtimeState == 'starting' || runtimeState == 'loading';

  /// Whether this model is currently shutting down / unloading.
  bool get isStopping => runtimeState == 'stopping';

  /// Pretty-printed JSON representation of [raw].
  String get prettyJson => const JsonEncoder.withIndent('  ').convert(raw);
}

/// Active child process entry returned by `GET /running` on `llama-swap`.
class RunningInfo {
  /// Identifier of the currently loaded model.
  final String model;

  /// Runtime lifecycle state (`ready`, `loading`, or `unknown`).
  final String state;

  /// Local upstream proxy URL serving the model process.
  final String proxy;

  /// Launch command string reported by `llama-swap`, if available.
  final String command;

  /// Idle unload TTL in seconds.
  final int ttl;

  /// Creates a [RunningInfo] record.
  const RunningInfo({
    required this.model,
    this.state = 'unknown',
    this.proxy = '',
    this.command = '',
    this.ttl = 0,
  });

  /// Whether this running process is ready to serve inference requests.
  bool get isReady => state == 'ready' || state == 'loaded';

  /// Whether this running process is still starting up / loading weights.
  bool get isStarting => state == 'starting' || state == 'loading';

  /// Whether this running process is currently unloading / terminating.
  bool get isStopping => state == 'stopping';
}

/// Named configuration profile returned by `llama-swap`.
class ProfileInfo {
  /// Profile identifier.
  final String id;

  /// Optional human-readable description of the profile.
  final String description;

  /// Creates a [ProfileInfo] entry.
  const ProfileInfo({required this.id, this.description = ''});
}

/// Generic JSON hardware summary parsed from legacy or custom status endpoints.
class HardwareInfo {
  /// Whether hardware data was successfully parsed.
  final bool available;

  /// Reported GPU device name.
  final String gpuName;

  /// Used GPU memory in gigabytes.
  final double vramUsedGb;

  /// Total GPU memory in gigabytes.
  final double vramTotalGb;

  /// GPU memory utilization percentage (`0.0` to `100.0`).
  final double vramPercent;

  /// GPU core utilization percentage (`0.0` to `100.0`).
  final double gpuUtilPercent;

  /// Used system RAM in gigabytes.
  final double ramUsedGb;

  /// Total system RAM in gigabytes.
  final double ramTotalGb;

  /// System RAM utilization percentage (`0.0` to `100.0`).
  final double ramPercent;

  /// Aggregate CPU utilization percentage (`0.0` to `100.0`).
  final double cpuPercent;

  /// Short human-readable hardware summary string.
  final String summary;

  /// Creates a [HardwareInfo] snapshot.
  const HardwareInfo({
    this.available = false,
    this.gpuName = '',
    this.vramUsedGb = 0,
    this.vramTotalGb = 0,
    this.vramPercent = 0,
    this.gpuUtilPercent = 0,
    this.ramUsedGb = 0,
    this.ramTotalGb = 0,
    this.ramPercent = 0,
    this.cpuPercent = 0,
    this.summary = '',
  });
}

/// Inference throughput summary parsed from JSON performance endpoints.
class PerformanceInfo {
  /// Whether performance metrics were present.
  final bool available;

  /// Prompt evaluation throughput in tokens per second.
  final double promptTps;

  /// Token generation throughput in tokens per second.
  final double generationTps;

  /// Average request latency in milliseconds.
  final double avgLatencyMs;

  /// Cumulative request count since server start.
  final int totalRequests;

  /// Number of requests currently executing.
  final int activeRequests;

  /// Short display summary of throughput or status.
  final String summary;

  /// Creates a [PerformanceInfo] snapshot.
  const PerformanceInfo({
    this.available = false,
    this.promptTps = 0,
    this.generationTps = 0,
    this.avgLatencyMs = 0,
    this.totalRequests = 0,
    this.activeRequests = 0,
    this.summary = '',
  });
}

/// Key-value Prometheus metric sample highlighted in diagnostic summaries.
class MetricHighlight {
  /// Prometheus metric series name (including labels when present).
  final String key;

  /// Raw formatted metric value.
  final String value;

  /// Creates a [MetricHighlight] pair.
  const MetricHighlight(this.key, this.value);
}

/// Compact summary of a raw Prometheus `/metrics` scrape.
class MetricsSummary {
  /// Whether Prometheus text metrics were available.
  final bool available;

  /// Total number of non-comment metric series lines parsed.
  final int seriesCount;

  /// Selected high-signal metric entries.
  final List<MetricHighlight> highlights;

  /// Unparsed Prometheus text payload.
  final String raw;

  /// Creates a [MetricsSummary].
  const MetricsSummary({
    this.available = false,
    this.seriesCount = 0,
    this.highlights = const [],
    this.raw = '',
  });
}

/// Outcome of a quick completion ping against a loaded LLM.
class PingResult {
  /// Whether the ping completed without error.
  final bool ok;

  /// Model identifier that handled the ping.
  final String model;

  /// Short reply text returned by the model.
  final String reply;

  /// Round-trip latency in milliseconds.
  final double latencyMs;

  /// Number of generated completion tokens.
  final int completionTokens;

  /// Observed decode throughput in tokens per second.
  final double tokensPerSec;

  /// Error detail when [ok] is `false`.
  final String error;

  /// Creates a [PingResult].
  const PingResult({
    required this.ok,
    required this.model,
    this.reply = '',
    this.latencyMs = 0,
    this.completionTokens = 0,
    this.tokensPerSec = 0,
    this.error = '',
  });
}

/// Aggregated state snapshot retained for compatibility with legacy parsers.
class Snapshot {
  /// Whether the target server responded with a healthy status.
  final bool healthy;

  /// Whether the server process was spawned directly by the client.
  final bool owned;

  /// Operating system process ID when locally owned, or `0`.
  final int processId;

  /// Health check latency in milliseconds.
  final double healthLatencyMs;

  /// Timestamp label of the most recent refresh.
  final String refreshedAt;

  /// Configured model catalog entries.
  final List<ModelInfo> models;

  /// Currently active child model processes.
  final List<RunningInfo> running;

  /// Available `llama-swap` profiles.
  final List<ProfileInfo> profiles;

  /// Currently active profile name, or empty when none is selected.
  final String activeProfile;

  /// Raw server log text.
  final String logs;

  /// Parsed Prometheus summary.
  final MetricsSummary metricsSummary;

  /// Parsed hardware information.
  final HardwareInfo hardware;

  /// Parsed inference performance metrics.
  final PerformanceInfo performance;

  /// Most recent error description, or empty on success.
  final String error;

  /// Creates a [Snapshot].
  const Snapshot({
    this.healthy = false,
    this.owned = false,
    this.processId = 0,
    this.healthLatencyMs = 0,
    this.refreshedAt = '',
    this.models = const [],
    this.running = const [],
    this.profiles = const [],
    this.activeProfile = '',
    this.logs = '',
    this.metricsSummary = const MetricsSummary(),
    this.hardware = const HardwareInfo(),
    this.performance = const PerformanceInfo(),
    this.error = '',
  });

  /// Whether an active `llama-swap` profile is set.
  bool get hasActiveProfile => activeProfile.isNotEmpty;
}

// ---------------------------------------------------------------------------
// v3 Control Plane Models (Native Telemetry, Prometheus, Slots, ComfyUI, Studio)
// ---------------------------------------------------------------------------

/// Host CPU, RAM, and swap metrics scraped from `llama-swap` `GET /metrics`.
class LlamaSwapHostMetrics {
  /// Per-logical-core CPU utilization percentages ordered by core index.
  final List<double> coreCpuPercents;

  /// Mean CPU utilization across all reported logical cores (`0.0` to `100.0`).
  final double aggregateCpuPercent;

  /// Total physical host memory in GiB.
  final double memoryTotalGiB;

  /// Used host memory in GiB.
  final double memoryUsedGiB;

  /// Available host memory in GiB.
  final double memoryAvailableGiB;

  /// Total swap / pagefile size in GiB.
  final double swapTotalGiB;

  /// Used swap / pagefile size in GiB.
  final double swapUsedGiB;

  /// Creates a [LlamaSwapHostMetrics] snapshot.
  const LlamaSwapHostMetrics({
    this.coreCpuPercents = const [],
    this.aggregateCpuPercent = 0,
    this.memoryTotalGiB = 0,
    this.memoryUsedGiB = 0,
    this.memoryAvailableGiB = 0,
    this.swapTotalGiB = 0,
    this.swapUsedGiB = 0,
  });
}

/// Live inference throughput and KV-cache metrics from `llama-server --metrics`.
class LlamaCppInferenceMetrics {
  /// Active LLM identifier from which these upstream metrics were scraped.
  final String modelId;

  /// Prompt prefill speed in tokens per second (`llamacpp:prompt_tokens_seconds`).
  final double promptTokensPerSec;

  /// Decode generation speed in tokens per second (`llamacpp:predicted_tokens_seconds`).
  final double predictedTokensPerSec;

  /// Fraction of the configured KV cache currently occupied (`0.0` to `1.0`).
  final double kvCacheUsageRatio;

  /// Number of slots actively processing requests (`llamacpp:requests_processing`).
  final int requestsProcessing;

  /// Number of queued/deferred requests (`llamacpp:requests_deferred`).
  final int requestsDeferred;

  /// Creates a [LlamaCppInferenceMetrics] snapshot.
  const LlamaCppInferenceMetrics({
    this.modelId = '',
    this.promptTokensPerSec = 0,
    this.predictedTokensPerSec = 0,
    this.kvCacheUsageRatio = 0,
    this.requestsProcessing = 0,
    this.requestsDeferred = 0,
  });
}

/// State of a single execution slot from `GET /upstream/<model_id>/slots`.
class LlamaSlotInfo {
  /// Zero-based slot index inside `llama-server`.
  final int id;

  /// Whether the slot is currently evaluating a prompt or streaming tokens.
  ///
  /// Used by the VRAM arbiter to avoid interrupting active chat or agent calls.
  final bool isProcessing;

  /// Total context window allocated to this slot in tokens.
  final int nCtx;

  /// Number of tokens decoded in the current or most recent request.
  final int nDecoded;

  /// Prompt evaluation speed in tokens per second reported by the slot.
  final double promptPerSec;

  /// Token decode speed in tokens per second reported by the slot.
  final double predictedPerSec;

  /// Creates a [LlamaSlotInfo] entry.
  const LlamaSlotInfo({
    this.id = 0,
    this.isProcessing = false,
    this.nCtx = 0,
    this.nDecoded = 0,
    this.promptPerSec = 0,
    this.predictedPerSec = 0,
  });
}

/// Per-process dedicated GPU VRAM usage bucketed from Windows PDH counters.
class GpuProcessVramBuckets {
  /// Dedicated GPU memory held by `llama-server.exe` processes in GiB.
  final double llamaServerGiB;

  /// Dedicated GPU memory held by `sd-server.exe` processes in GiB.
  final double sdServerGiB;

  /// Dedicated GPU memory held by ComfyUI Python processes in GiB.
  final double comfyUiGiB;

  /// Dedicated GPU memory held by desktop compositors, browsers, and other apps in GiB.
  final double desktopOtherGiB;

  /// Creates a [GpuProcessVramBuckets] breakdown.
  const GpuProcessVramBuckets({
    this.llamaServerGiB = 0,
    this.sdServerGiB = 0,
    this.comfyUiGiB = 0,
    this.desktopOtherGiB = 0,
  });

  /// Sum of dedicated GPU memory across all four process buckets in GiB.
  double get totalGiB => llamaServerGiB + sdServerGiB + comfyUiGiB + desktopOtherGiB;
}

/// Free and total storage metrics for a single logical drive (e.g. `C:` or `D:`).
class DiskSpaceInfo {
  /// Drive label such as `C:` or `D:`.
  final String drive;

  /// Total volume capacity in GiB.
  final double totalGiB;

  /// Free space available to the current user in GiB.
  final double freeGiB;

  /// Creates a [DiskSpaceInfo] snapshot for [drive].
  const DiskSpaceInfo({required this.drive, this.totalGiB = 0, this.freeGiB = 0});

  /// Occupied storage in GiB.
  double get usedGiB => (totalGiB - freeGiB).clamp(0, totalGiB);

  /// Percentage of [totalGiB] currently occupied (`0.0` to `100.0`).
  double get usedPercent => totalGiB > 0 ? (usedGiB / totalGiB * 100).clamp(0, 100) : 0;
}

/// Single 1 Hz hardware telemetry sample collected in a background Dart isolate
/// via pure `dart:ffi` (`nvml.dll`, `pdh.dll`, and `kernel32.dll`).
class NativeTelemetrySample {
  /// Local wall-clock timestamp when the sample was captured.
  final DateTime timestamp;

  /// Whether GPU metrics were successfully queried from NVML or `nvidia-smi`.
  final bool gpuAvailable;

  /// Display name of the primary NVIDIA GPU (e.g. `RTX 4080 SUPER`).
  final String gpuName;

  /// Total GPU VRAM currently used in GiB.
  final double vramUsedGiB;

  /// Total GPU VRAM capacity in GiB.
  final double vramTotalGiB;

  /// GPU compute/graphics engine utilization (`0.0` to `100.0`).
  final double gpuCoreUtilPercent;

  /// GPU memory controller utilization (`0.0` to `100.0`).
  final double gpuMemCtrlPercent;

  /// GPU core temperature in degrees Celsius.
  final int gpuTempC;

  /// Instantaneous board power draw in watts.
  final double gpuPowerW;

  /// Configured power management limit in watts.
  final double gpuPowerLimitW;

  /// Current graphics shader clock in MHz.
  final int gpuGraphicsClockMHz;

  /// Current memory clock in MHz.
  final int gpuMemClockMHz;

  /// Cooling fan speed percentage (`0` to `100`).
  final int gpuFanPercent;

  /// Per-process dedicated GPU memory breakdown from Windows PDH.
  final GpuProcessVramBuckets vramBuckets;

  /// Total physical system RAM in GiB.
  final double ramTotalGiB;

  /// Occupied physical system RAM in GiB.
  final double ramUsedGiB;

  /// Available physical system RAM in GiB.
  final double ramAvailGiB;

  /// Total Windows commit limit (physical RAM + pagefile) in GiB.
  final double commitTotalGiB;

  /// Remaining available Windows commit charge headroom in GiB.
  final double commitAvailGiB;

  /// Disk space snapshot for the `C:` system volume.
  final DiskSpaceInfo diskC;

  /// Disk space snapshot for the `D:` AI storage volume.
  final DiskSpaceInfo diskD;

  /// Creates a [NativeTelemetrySample].
  const NativeTelemetrySample({
    required this.timestamp,
    this.gpuAvailable = false,
    this.gpuName = 'RTX 4080 SUPER',
    this.vramUsedGiB = 0,
    this.vramTotalGiB = 16.0,
    this.gpuCoreUtilPercent = 0,
    this.gpuMemCtrlPercent = 0,
    this.gpuTempC = 0,
    this.gpuPowerW = 0,
    this.gpuPowerLimitW = 320,
    this.gpuGraphicsClockMHz = 0,
    this.gpuMemClockMHz = 0,
    this.gpuFanPercent = 0,
    this.vramBuckets = const GpuProcessVramBuckets(),
    this.ramTotalGiB = 0,
    this.ramUsedGiB = 0,
    this.ramAvailGiB = 0,
    this.commitTotalGiB = 0,
    this.commitAvailGiB = 0,
    this.diskC = const DiskSpaceInfo(drive: 'C:'),
    this.diskD = const DiskSpaceInfo(drive: 'D:'),
  });

  /// Percentage of [vramTotalGiB] currently in use (`0.0` to `100.0`).
  double get vramPercent => vramTotalGiB > 0 ? (vramUsedGiB / vramTotalGiB * 100).clamp(0, 100) : 0;

  /// Percentage of [ramTotalGiB] currently in use (`0.0` to `100.0`).
  double get ramPercent => ramTotalGiB > 0 ? (ramUsedGiB / ramTotalGiB * 100).clamp(0, 100) : 0;

  /// Currently committed virtual memory in GiB.
  double get commitUsedGiB => (commitTotalGiB - commitAvailGiB).clamp(0, commitTotalGiB);

  /// Estimated Windows pagefile size (`commitTotalGiB - ramTotalGiB`) in GiB.
  double get pagefileTotalGiB => (commitTotalGiB - ramTotalGiB).clamp(0, commitTotalGiB);

  /// Percentage of [commitTotalGiB] currently committed (`0.0` to `100.0`).
  double get commitPercent => commitTotalGiB > 0 ? (commitUsedGiB / commitTotalGiB * 100).clamp(0, 100) : 0;

  /// Whether Windows commit headroom has dropped below 6 GiB.
  ///
  /// Highlights imminent out-of-commit-memory risk on systems with a small fixed
  /// pagefile when large CPU-offloaded MoE models are loaded.
  bool get isCommitCritical => commitTotalGiB > 0 && commitAvailGiB < 6.0;
}

/// System and PyTorch VRAM stats returned by ComfyUI `GET /api/system_stats`.
class ComfySystemStats {
  /// Whether ComfyUI responded cleanly to `/api/system_stats`.
  final bool online;

  /// ComfyUI server version string (e.g. `0.50.0`).
  final String version;

  /// Installed PyTorch and CUDA runtime version (e.g. `2.14.1+cu130`).
  final String pytorchVersion;

  /// Primary CUDA device identifier reported by ComfyUI.
  final String deviceName;

  /// Total GPU VRAM reported by PyTorch in GiB.
  final double vramTotalGiB;

  /// Free GPU VRAM reported by PyTorch in GiB.
  final double vramFreeGiB;

  /// Total VRAM currently reserved by PyTorch's caching allocator in GiB.
  final double torchVramTotalGiB;

  /// Unused VRAM within PyTorch's reserved pool in GiB.
  final double torchVramFreeGiB;

  /// Total host RAM reported by ComfyUI in GiB.
  final double ramTotalGiB;

  /// Free host RAM reported by ComfyUI in GiB.
  final double ramFreeGiB;

  /// Creates a [ComfySystemStats] snapshot.
  const ComfySystemStats({
    this.online = false,
    this.version = '',
    this.pytorchVersion = '',
    this.deviceName = '',
    this.vramTotalGiB = 0,
    this.vramFreeGiB = 0,
    this.torchVramTotalGiB = 0,
    this.torchVramFreeGiB = 0,
    this.ramTotalGiB = 0,
    this.ramFreeGiB = 0,
  });

  /// Whether PyTorch currently reserves more than 512 MiB of GPU VRAM.
  ///
  /// Triggers automatic `POST /api/free` eviction before loading an LLM.
  bool get holdsSignificantVram => torchVramTotalGiB > 0.5;
}

/// Real-time ComfyUI queue and sampling progress received over WebSocket.
class ComfyExecutionProgress {
  /// Whether a workflow graph is actively executing.
  final bool running;

  /// Number of prompts currently executing in `/api/queue`.
  final int queueRunningCount;

  /// Number of prompts waiting in `/api/queue`.
  final int queuePendingCount;

  /// Prompt UUID currently executing, if any.
  final String activePromptId;

  /// Node ID or display label currently executing.
  final String activeNode;

  /// Completed sampling step count for the current sampler node.
  final int step;

  /// Total sampling steps for the current sampler node.
  final int maxStep;

  /// Observed sampling throughput in iterations per second.
  final double iterationsPerSec;

  /// Most recent JPEG/PNG latent preview image pushed over binary WebSocket frames.
  final Uint8List? previewBytes;

  /// Creates a [ComfyExecutionProgress] snapshot.
  const ComfyExecutionProgress({
    this.running = false,
    this.queueRunningCount = 0,
    this.queuePendingCount = 0,
    this.activePromptId = '',
    this.activeNode = '',
    this.step = 0,
    this.maxStep = 0,
    this.iterationsPerSec = 0,
    this.previewBytes,
  });

  /// Normalized progress fraction (`0.0` to `1.0`) for linear progress indicators.
  double get progressRatio => maxStep > 0 ? (step / maxStep).clamp(0.0, 1.0) : 0.0;
}

/// Single conversation message displayed in Quick Studio's Chat sub-tab.
class ChatMessage {
  /// Unique identifier used to update streaming bubbles in place.
  final String id;

  /// Message author role (`user` or `assistant`).
  final String role;

  /// Main visible message text (`delta.content`).
  final String content;

  /// Separated chain-of-thought text (`delta.reasoning_content`), rendered in a
  /// collapsible accordion.
  final String reasoning;

  /// Model identifier that produced this assistant message.
  final String modelId;

  /// Prompt evaluation throughput in tokens per second.
  final double promptTps;

  /// Token generation throughput in tokens per second.
  final double decodeTps;

  /// Number of generated completion tokens.
  final int completionTokens;

  /// Whether the assistant response is still actively streaming.
  final bool streaming;

  /// Creates a [ChatMessage].
  const ChatMessage({
    required this.id,
    required this.role,
    this.content = '',
    this.reasoning = '',
    this.modelId = '',
    this.promptTps = 0,
    this.decodeTps = 0,
    this.completionTokens = 0,
    this.streaming = false,
  });

  /// Returns a copy of this message with updated streaming content or timings.
  ChatMessage copyWith({
    String? content,
    String? reasoning,
    double? promptTps,
    double? decodeTps,
    int? completionTokens,
    bool? streaming,
  }) {
    return ChatMessage(
      id: id,
      role: role,
      content: content ?? this.content,
      reasoning: reasoning ?? this.reasoning,
      modelId: modelId,
      promptTps: promptTps ?? this.promptTps,
      decodeTps: decodeTps ?? this.decodeTps,
      completionTokens: completionTokens ?? this.completionTokens,
      streaming: streaming ?? this.streaming,
    );
  }
}
