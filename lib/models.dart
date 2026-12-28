import 'dart:convert';
import 'dart:typed_data';

class ServerConfig {
  final String binary;
  final String configPath;
  final String listen;
  final String llamaCache;
  final String huggingFaceHome;
  final String host;
  final int port;
  final String comfyHost;
  final int comfyPort;
  final int refreshIntervalMs;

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

  String get baseUrl => 'http://$host:$port';
  String get comfyBaseUrl => 'http://$comfyHost:$comfyPort';
  String get comfyWsBaseUrl => 'ws://$comfyHost:$comfyPort';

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

class ModelInfo {
  final String id;
  final String status;
  final String runtimeState;
  final String ownedBy;
  final String proxy;
  final int contextWindow;
  final int ttl;
  final bool loaded;
  final List<String> aliases;
  final List<String> reasoningEfforts;
  final bool functionCalling;
  final bool isImageModel;
  final Map<String, dynamic> raw;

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

  bool get isUncensored => id.toLowerCase().contains('uncensored');
  String get prettyJson => const JsonEncoder.withIndent('  ').convert(raw);
}

class RunningInfo {
  final String model;
  final String state;
  final String proxy;
  final String command;
  final int ttl;

  const RunningInfo({
    required this.model,
    this.state = 'unknown',
    this.proxy = '',
    this.command = '',
    this.ttl = 0,
  });
}

class ProfileInfo {
  final String id;
  final String description;

  const ProfileInfo({required this.id, this.description = ''});
}

class HardwareInfo {
  final bool available;
  final String gpuName;
  final double vramUsedGb;
  final double vramTotalGb;
  final double vramPercent;
  final double gpuUtilPercent;
  final double ramUsedGb;
  final double ramTotalGb;
  final double ramPercent;
  final double cpuPercent;
  final String summary;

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

class PerformanceInfo {
  final bool available;
  final double promptTps;
  final double generationTps;
  final double avgLatencyMs;
  final int totalRequests;
  final int activeRequests;
  final String summary;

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

class MetricHighlight {
  final String key;
  final String value;

  const MetricHighlight(this.key, this.value);
}

class MetricsSummary {
  final bool available;
  final int seriesCount;
  final List<MetricHighlight> highlights;
  final String raw;

  const MetricsSummary({
    this.available = false,
    this.seriesCount = 0,
    this.highlights = const [],
    this.raw = '',
  });
}

class PingResult {
  final bool ok;
  final String model;
  final String reply;
  final double latencyMs;
  final int completionTokens;
  final double tokensPerSec;
  final String error;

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

class Snapshot {
  final bool healthy;
  final bool owned;
  final int processId;
  final double healthLatencyMs;
  final String refreshedAt;
  final List<ModelInfo> models;
  final List<RunningInfo> running;
  final List<ProfileInfo> profiles;
  final String activeProfile;
  final String logs;
  final MetricsSummary metricsSummary;
  final HardwareInfo hardware;
  final PerformanceInfo performance;
  final String error;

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

  bool get hasActiveProfile => activeProfile.isNotEmpty;
}

// ---------------------------------------------------------------------------
// v3 Control Plane Models (Native Telemetry, Prometheus, Slots, ComfyUI, Studio)
// ---------------------------------------------------------------------------

class LlamaSwapHostMetrics {
  final List<double> coreCpuPercents;
  final double aggregateCpuPercent;
  final double memoryTotalGiB;
  final double memoryUsedGiB;
  final double memoryAvailableGiB;
  final double swapTotalGiB;
  final double swapUsedGiB;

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

class LlamaCppInferenceMetrics {
  final String modelId;
  final double promptTokensPerSec;
  final double predictedTokensPerSec;
  final double kvCacheUsageRatio; // 0.0 - 1.0
  final int requestsProcessing;
  final int requestsDeferred;

  const LlamaCppInferenceMetrics({
    this.modelId = '',
    this.promptTokensPerSec = 0,
    this.predictedTokensPerSec = 0,
    this.kvCacheUsageRatio = 0,
    this.requestsProcessing = 0,
    this.requestsDeferred = 0,
  });
}

class LlamaSlotInfo {
  final int id;
  final bool isProcessing;
  final int nCtx;
  final int nDecoded;
  final double promptPerSec;
  final double predictedPerSec;

  const LlamaSlotInfo({
    this.id = 0,
    this.isProcessing = false,
    this.nCtx = 0,
    this.nDecoded = 0,
    this.promptPerSec = 0,
    this.predictedPerSec = 0,
  });
}

class GpuProcessVramBuckets {
  final double llamaServerGiB;
  final double sdServerGiB;
  final double comfyUiGiB;
  final double desktopOtherGiB;

  const GpuProcessVramBuckets({
    this.llamaServerGiB = 0,
    this.sdServerGiB = 0,
    this.comfyUiGiB = 0,
    this.desktopOtherGiB = 0,
  });

  double get totalGiB => llamaServerGiB + sdServerGiB + comfyUiGiB + desktopOtherGiB;
}

class DiskSpaceInfo {
  final String drive;
  final double totalGiB;
  final double freeGiB;

  const DiskSpaceInfo({required this.drive, this.totalGiB = 0, this.freeGiB = 0});

  double get usedGiB => (totalGiB - freeGiB).clamp(0, totalGiB);
  double get usedPercent => totalGiB > 0 ? (usedGiB / totalGiB * 100).clamp(0, 100) : 0;
}

class NativeTelemetrySample {
  final DateTime timestamp;
  final bool gpuAvailable;
  final String gpuName;
  final double vramUsedGiB;
  final double vramTotalGiB;
  final double gpuCoreUtilPercent;
  final double gpuMemCtrlPercent;
  final int gpuTempC;
  final double gpuPowerW;
  final double gpuPowerLimitW;
  final int gpuGraphicsClockMHz;
  final int gpuMemClockMHz;
  final int gpuFanPercent;
  final GpuProcessVramBuckets vramBuckets;
  final double ramTotalGiB;
  final double ramUsedGiB;
  final double ramAvailGiB;
  final double commitTotalGiB;
  final double commitAvailGiB;
  final DiskSpaceInfo diskC;
  final DiskSpaceInfo diskD;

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

  double get vramPercent => vramTotalGiB > 0 ? (vramUsedGiB / vramTotalGiB * 100).clamp(0, 100) : 0;
  double get ramPercent => ramTotalGiB > 0 ? (ramUsedGiB / ramTotalGiB * 100).clamp(0, 100) : 0;
  double get commitUsedGiB => (commitTotalGiB - commitAvailGiB).clamp(0, commitTotalGiB);
  double get commitPercent => commitTotalGiB > 0 ? (commitUsedGiB / commitTotalGiB * 100).clamp(0, 100) : 0;
  bool get isCommitCritical => commitTotalGiB > 0 && commitAvailGiB < 6.0;
}

class ComfySystemStats {
  final bool online;
  final String version;
  final String pytorchVersion;
  final String deviceName;
  final double vramTotalGiB;
  final double vramFreeGiB;
  final double torchVramTotalGiB;
  final double torchVramFreeGiB;
  final double ramTotalGiB;
  final double ramFreeGiB;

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

  bool get holdsSignificantVram => torchVramTotalGiB > 0.5; // > 512 MiB
}

class ComfyExecutionProgress {
  final bool running;
  final int queueRunningCount;
  final int queuePendingCount;
  final String activePromptId;
  final String activeNode;
  final int step;
  final int maxStep;
  final double iterationsPerSec;
  final Uint8List? previewBytes;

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

  double get progressRatio => maxStep > 0 ? (step / maxStep).clamp(0.0, 1.0) : 0.0;
}

class ChatMessage {
  final String id;
  final String role; // 'user' | 'assistant'
  final String content;
  final String reasoning;
  final String modelId;
  final double promptTps;
  final double decodeTps;
  final int completionTokens;
  final bool streaming;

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
