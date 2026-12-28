/// Hugging Face Hub search client and cancellable `hf_xet` downloader using
/// zero-duplicate staging and atomic `os.replace` moves.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import 'local_ai_paths.dart';

/// Summary entry returned by the Hugging Face `/api/models` search endpoint.
class HfRepoSummary {
  /// Repository slug (`owner/repo`).
  final String id;

  /// Cumulative download count reported by Hugging Face.
  final int downloads;

  /// Community like count reported by Hugging Face.
  final int likes;

  /// Optional task pipeline tag (e.g. `text-generation`, `text-to-video`).
  final String pipelineTag;

  /// Creates an [HfRepoSummary].
  const HfRepoSummary({
    required this.id,
    this.downloads = 0,
    this.likes = 0,
    this.pipelineTag = '',
  });
}

/// File entry inside a Hugging Face repository with exact LFS or blob byte size.
class HfRepoFile {
  /// Repository-relative file path (`rfilename`).
  final String filename;

  /// Exact file size in bytes.
  final int sizeBytes;

  /// Creates an [HfRepoFile].
  const HfRepoFile({required this.filename, this.sizeBytes = 0});

  /// File size converted to GiB.
  double get sizeGiB => sizeBytes / (1024.0 * 1024.0 * 1024.0);
}

/// Live progress update streamed from the `hf_xet` Python download worker.
class HfDownloadProgress {
  /// Source Hugging Face repository slug (`owner/repo`).
  final String repoId;

  /// Repository-relative filename being downloaded.
  final String filename;

  /// Final destination path where the file will be moved upon completion.
  final String destPath;

  /// Bytes written to the staging directory so far.
  final int downloadedBytes;

  /// Expected total file size in bytes.
  final int totalBytes;

  /// Instantaneous download throughput in MB/s.
  final double speedMBps;

  /// Lifecycle status (`starting`, `downloading`, `moving`, `done`,
  /// `cancelled`, or `error`).
  final String status;

  /// Optional status detail or error description.
  final String message;

  /// Creates an [HfDownloadProgress] snapshot.
  const HfDownloadProgress({
    required this.repoId,
    required this.filename,
    this.destPath = '',
    this.downloadedBytes = 0,
    this.totalBytes = 0,
    this.speedMBps = 0,
    this.status = 'starting',
    this.message = '',
  });

  /// Normalized completion ratio (`0.0` to `1.0`).
  double get fraction => totalBytes > 0 ? (downloadedBytes / totalBytes).clamp(0.0, 1.0) : 0.0;
}

/// Cancellation handle for an active [HfDownloaderService.startDownload] job.
class HfDownloadHandle {
  final Process _process;
  bool _cancelled = false;

  /// Wraps the running Python download subprocess [_process].
  HfDownloadHandle(this._process);

  /// Whether [cancel] has been invoked on this download.
  bool get cancelled => _cancelled;

  /// Terminates the underlying `hf_xet` Python subprocess immediately.
  void cancel() {
    _cancelled = true;
    _process.kill(ProcessSignal.sigkill);
  }
}

/// Queries the Hugging Face Hub REST API and downloads model files via the
/// local Python virtual environment with `HF_XET_HIGH_PERFORMANCE=1`.
class HfDownloaderService {
  /// Path to the dedicated Python executable with `huggingface_hub` and `hf_xet`.
  static String get pythonExe => LocalAiPaths.hfVenvPython;

  /// Hugging Face cache root exported via `HF_HOME`.
  static String get hfHome => LocalAiPaths.hfHomeDir;

  /// Temporary staging folder used prior to atomic `os.replace`.
  static String get stageDir => LocalAiPaths.hfStageDir;

  /// Mapping of UI destination labels to local model category directories.
  static Map<String, String> get targetCategories => {
        'LLM (models/<repo>)': LocalAiPaths.llmModelsDir,
        'ComfyUI UNet / Diffusion': p.join(LocalAiPaths.comfyModelsDir, 'unet'),
        'ComfyUI Text Encoder': p.join(LocalAiPaths.comfyModelsDir, 'text_encoders'),
        'ComfyUI VAE': p.join(LocalAiPaths.comfyModelsDir, 'vae'),
        'ComfyUI LoRA': p.join(LocalAiPaths.comfyModelsDir, 'loras'),
      };

  final http.Client _http;

  /// Creates an [HfDownloaderService] with an optional HTTP [client].
  HfDownloaderService({http.Client? client}) : _http = client ?? http.Client();

  /// Searches Hugging Face repositories matching [query], ordered by downloads
  /// descending and capped at [limit] entries.
  Future<List<HfRepoSummary>> searchModels(String query, {int limit = 20}) async {
    final uri = Uri.https('huggingface.co', '/api/models', {
      'search': query.trim(),
      'sort': 'downloads',
      'direction': '-1',
      'limit': '$limit',
    });
    final resp = await _http.get(uri).timeout(const Duration(seconds: 15));
    if (resp.statusCode != 200) {
      throw Exception('Hugging Face search failed (HTTP ${resp.statusCode})');
    }
    final decoded = jsonDecode(resp.body);
    if (decoded is! List) return const [];
    final out = <HfRepoSummary>[];
    for (final item in decoded) {
      if (item is! Map<String, dynamic>) continue;
      final id = item['id'] is String ? item['id'] as String : '';
      if (id.isEmpty) continue;
      out.add(HfRepoSummary(
        id: id,
        downloads: item['downloads'] is num ? (item['downloads'] as num).toInt() : 0,
        likes: item['likes'] is num ? (item['likes'] as num).toInt() : 0,
        pipelineTag: item['pipeline_tag'] is String ? item['pipeline_tag'] as String : '',
      ));
    }
    return out;
  }

  /// Lists all files inside [repoId] along with exact blob/LFS sizes, sorted
  /// largest-first.
  Future<List<HfRepoFile>> listRepoFiles(String repoId) async {
    final encoded = repoId.split('/').map(Uri.encodeComponent).join('/');
    final uri = Uri.parse('https://huggingface.co/api/models/$encoded?blobs=true');
    final resp = await _http.get(uri).timeout(const Duration(seconds: 15));
    if (resp.statusCode != 200) {
      throw Exception('Failed to inspect $repoId (HTTP ${resp.statusCode})');
    }
    final decoded = jsonDecode(resp.body);
    if (decoded is! Map<String, dynamic>) return const [];
    final siblings = decoded['siblings'];
    if (siblings is! List) return const [];
    final out = <HfRepoFile>[];
    for (final s in siblings) {
      if (s is! Map<String, dynamic>) continue;
      final name = s['rfilename'] is String ? s['rfilename'] as String : '';
      if (name.isEmpty) continue;
      var size = s['size'] is num ? (s['size'] as num).toInt() : 0;
      if (size == 0 && s['lfs'] is Map<String, dynamic>) {
        final lfsSize = (s['lfs'] as Map<String, dynamic>)['size'];
        if (lfsSize is num) size = lfsSize.toInt();
      }
      out.add(HfRepoFile(filename: name, sizeBytes: size));
    }
    out.sort((a, b) => b.sizeBytes.compareTo(a.sizeBytes));
    return out;
  }

  /// Resolves final target directory (creates subfolder `<repoName>` for LLMs).
  String resolveDestinationDir(String categoryLabel, String repoId) {
    final base = targetCategories[categoryLabel] ?? LocalAiPaths.llmModelsDir;
    if (categoryLabel.startsWith('LLM')) {
      final folder = repoId.split('/').last.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
      return p.join(base, folder);
    }
    return base;
  }

  /// Spawns `D:\AI\venv\Scripts\python.exe` with `hf_xet` enabled, staging into
  /// `D:\AI\downloads\hf_stage` and atomically moving via `os.replace` (zero duplicate cache storage).
  Future<HfDownloadHandle> startDownload({
    required String repoId,
    required String filename,
    required int expectedBytes,
    required String destinationDir,
    required void Function(HfDownloadProgress progress) onProgress,
  }) async {
    if (!File(pythonExe).existsSync()) {
      throw Exception('HF Python venv not found at $pythonExe');
    }
    await Directory(stageDir).create(recursive: true);
    await Directory(destinationDir).create(recursive: true);

    final destPath = p.join(destinationDir, p.basename(filename));
    final stageRunDir = p.join(stageDir, 'job_${DateTime.now().millisecondsSinceEpoch}');

    const pyScript = r'''
import json, os, shutil, sys, threading, time
from huggingface_hub import hf_hub_download

repo_id, filename, stage_dir, dest_path, expected_str = sys.argv[1:6]
expected = int(expected_str) if expected_str.isdigit() else 0
os.makedirs(stage_dir, exist_ok=True)
os.makedirs(os.path.dirname(dest_path), exist_ok=True)

stop_evt = threading.Event()

def emit(obj):
    print(json.dumps(obj), flush=True)

def folder_bytes(path):
    total = 0
    for root, _, files in os.walk(path):
        for fn in files:
            try:
                total += os.path.getsize(os.path.join(root, fn))
            except OSError:
                pass
    return total

def monitor():
    prev_b = 0
    prev_t = time.monotonic()
    while not stop_evt.wait(0.45):
        cur_b = folder_bytes(stage_dir)
        now = time.monotonic()
        dt = max(now - prev_t, 0.05)
        mbps = max(0.0, (cur_b - prev_b) / (1024 * 1024) / dt)
        prev_b, prev_t = cur_b, now
        emit({"status": "downloading", "downloaded": cur_b, "total": expected, "speed_mbps": round(mbps, 2)})

emit({"status": "starting", "downloaded": 0, "total": expected, "speed_mbps": 0})
t = threading.Thread(target=monitor, daemon=True)
t.start()
try:
    local_path = hf_hub_download(
        repo_id=repo_id,
        filename=filename,
        local_dir=stage_dir,
    )
    stop_evt.set()
    t.join(timeout=1.0)
    emit({"status": "moving", "downloaded": expected, "total": expected, "speed_mbps": 0})
    os.replace(local_path, dest_path)
    shutil.rmtree(stage_dir, ignore_errors=True)
    final_size = os.path.getsize(dest_path) if os.path.exists(dest_path) else expected
    emit({"status": "done", "downloaded": final_size, "total": final_size, "dest": dest_path, "speed_mbps": 0})
except Exception as exc:
    stop_evt.set()
    shutil.rmtree(stage_dir, ignore_errors=True)
    emit({"status": "error", "message": str(exc)})
    sys.exit(1)
''';

    final proc = await Process.start(
      pythonExe,
      ['-c', pyScript, repoId, filename, stageRunDir, destPath, '$expectedBytes'],
      environment: {
        'HF_HOME': hfHome,
        'HF_XET_HIGH_PERFORMANCE': '1',
        'PYTHONUNBUFFERED': '1',
      },
    );

    final handle = HfDownloadHandle(proc);
    final stderrBuf = StringBuffer();

    proc.stderr.transform(utf8.decoder).listen((chunk) {
      stderrBuf.write(chunk);
    });

    proc.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
      try {
        final obj = jsonDecode(line);
        if (obj is Map<String, dynamic>) {
          onProgress(HfDownloadProgress(
            repoId: repoId,
            filename: filename,
            destPath: obj['dest'] is String ? obj['dest'] as String : destPath,
            downloadedBytes: obj['downloaded'] is num ? (obj['downloaded'] as num).toInt() : 0,
            totalBytes: obj['total'] is num ? (obj['total'] as num).toInt() : expectedBytes,
            speedMBps: obj['speed_mbps'] is num ? (obj['speed_mbps'] as num).toDouble() : 0,
            status: obj['status'] is String ? obj['status'] as String : 'downloading',
            message: obj['message'] is String ? obj['message'] as String : '',
          ));
        }
      } catch (_) {}
    });

    proc.exitCode.then((code) {
      if (handle.cancelled) {
        onProgress(HfDownloadProgress(
          repoId: repoId,
          filename: filename,
          destPath: destPath,
          totalBytes: expectedBytes,
          status: 'cancelled',
          message: 'Download cancelled',
        ));
      } else if (code != 0) {
        final err = stderrBuf.toString().trim();
        onProgress(HfDownloadProgress(
          repoId: repoId,
          filename: filename,
          destPath: destPath,
          totalBytes: expectedBytes,
          status: 'error',
          message: err.isNotEmpty ? err.split('\n').last : 'Exited with code $code',
        ));
      }
    });

    return handle;
  }

  /// Closes the underlying HTTP client.
  void dispose() {
    _http.close();
  }
}
