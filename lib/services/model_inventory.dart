import 'dart:io';

import 'package:path/path.dart' as p;

import 'local_ai_paths.dart';

class LocalModelFile {
  final String name;
  final String path;
  final String category; // 'LLM' | 'unet' | 'text_encoders' | 'vae' | 'loras' | 'latent_upscale_models'
  final String subfolder;
  final int sizeBytes;
  final DateTime modifiedAt;

  const LocalModelFile({
    required this.name,
    required this.path,
    required this.category,
    required this.subfolder,
    required this.sizeBytes,
    required this.modifiedAt,
  });

  bool get isGguf => name.toLowerCase().endsWith('.gguf');
  double get sizeGiB => sizeBytes / (1024.0 * 1024.0 * 1024.0);
}

class ModelInventorySnapshot {
  final List<LocalModelFile> files;
  final Map<String, int> categoryBytes;
  final int totalBytes;
  final DateTime scannedAt;

  const ModelInventorySnapshot({
    this.files = const [],
    this.categoryBytes = const {},
    this.totalBytes = 0,
    required this.scannedAt,
  });
}

class ModelInventoryService {
  static String get llmRoot => LocalAiPaths.llmModelsDir;
  static String get comfyModelsRoot => LocalAiPaths.comfyModelsDir;
  static const List<String> comfySubdirs = [
    'unet',
    'text_encoders',
    'vae',
    'loras',
    'latent_upscale_models',
  ];

  static const Set<String> _modelExts = {'.gguf', '.safetensors', '.ckpt', '.pt', '.pth', '.bin'};

  Future<ModelInventorySnapshot> scan({
    String? llmDirectory,
    String? comfyModelsDirectory,
  }) async {
    final resolvedLlmDir = llmDirectory ?? llmRoot;
    final resolvedComfyDir = comfyModelsDirectory ?? comfyModelsRoot;
    final files = <LocalModelFile>[];
    final totals = <String, int>{
      'LLM': 0,
      for (final c in comfySubdirs) c: 0,
    };

    // 1. Scan LLM models under <AI_ROOT>/models (skip cache folders like huggingface/ and llama_cache/)
    final llmDir = Directory(resolvedLlmDir);
    if (await llmDir.exists()) {
      await _walkDirectory(
        root: llmDir,
        category: 'LLM',
        skipTopDirs: const {'huggingface', 'llama_cache'},
        out: files,
      );
    }

    // 2. Scan ComfyUI model categories under <AI_ROOT>/ComfyUI/models/<category>
    for (final cat in comfySubdirs) {
      final dir = Directory(p.join(resolvedComfyDir, cat));
      if (await dir.exists()) {
        await _walkDirectory(root: dir, category: cat, skipTopDirs: const {}, out: files);
      }
    }

    var grandTotal = 0;
    for (final f in files) {
      totals[f.category] = (totals[f.category] ?? 0) + f.sizeBytes;
      grandTotal += f.sizeBytes;
    }

    files.sort((a, b) => b.sizeBytes.compareTo(a.sizeBytes));
    return ModelInventorySnapshot(
      files: files,
      categoryBytes: totals,
      totalBytes: grandTotal,
      scannedAt: DateTime.now(),
    );
  }

  Future<void> _walkDirectory({
    required Directory root,
    required String category,
    required Set<String> skipTopDirs,
    required List<LocalModelFile> out,
  }) async {
    try {
      await for (final entity in root.list(recursive: true, followLinks: false)) {
        if (entity is! File) continue;
        final rel = p.relative(entity.path, from: root.path);
        final segments = p.split(rel);
        if (segments.isNotEmpty && skipTopDirs.contains(segments.first.toLowerCase())) {
          continue;
        }
        final ext = p.extension(entity.path).toLowerCase();
        if (!_modelExts.contains(ext)) continue;
        try {
          final stat = await entity.stat();
          out.add(LocalModelFile(
            name: p.basename(entity.path),
            path: entity.path,
            category: category,
            subfolder: segments.length > 1 ? segments.sublist(0, segments.length - 1).join('/') : '',
            sizeBytes: stat.size,
            modifiedAt: stat.modified,
          ));
        } catch (_) {}
      }
    } catch (_) {}
  }
}
