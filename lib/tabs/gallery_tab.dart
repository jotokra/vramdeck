/// Local output gallery displaying generated images and videos with cached
/// `ffmpeg` thumbnails, PNG/MP4 prompt metadata inspection, zero-terminal OS
/// playback, and one-click cross-tab I2I / I2V handoffs.
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../parsers.dart';
import '../services/local_ai_paths.dart';
import '../services/png_metadata_parser.dart';
import '../services/windows_shell_ffi.dart';
import '../theme.dart';

/// Indexed media artifact discovered in ComfyUI or Quick Studio output folders.
class GalleryMediaItem {
  /// Absolute path to the image or video file on disk.
  final String path;

  /// File basename including extension.
  final String filename;

  /// Whether this item is a video file (`.mp4`, `.webm`, `.mov`, `.mkv`).
  final bool isVideo;

  /// File size on disk in bytes.
  final int sizeBytes;

  /// File modification timestamp used for newest-first gallery sorting.
  final DateTime modifiedAt;

  /// Cached JPEG thumbnail path generated via `ffmpeg` for video files, if available.
  final String? thumbnailPath;

  /// Creates a [GalleryMediaItem].
  const GalleryMediaItem({
    required this.path,
    required this.filename,
    required this.isVideo,
    required this.sizeBytes,
    required this.modifiedAt,
    this.thumbnailPath,
  });
}

/// Output media gallery with category filters, lightbox metadata viewer, and
/// one-click handoffs back into Quick Studio.
class GalleryTab extends StatefulWidget {
  /// Counter incremented by the parent shell whenever outputs should be rescanned.
  final int refreshToken;

  /// Callback attaching a selected image to Quick Studio's Image Edit (I2I) tab.
  final void Function(String imagePath) onSendToImageEdit;

  /// Callback attaching a selected image to Quick Studio's Video (I2V) scene list.
  final void Function(String imagePath) onSendToVideoI2v;

  /// Callback emitting short status notices to the application footer.
  final void Function(String notice) onNotice;

  /// Callback reporting errors in red in the footer and appending them to Monitor logs.
  final void Function(String error) onError;

  /// Creates the [GalleryTab].
  const GalleryTab({
    super.key,
    required this.refreshToken,
    required this.onSendToImageEdit,
    required this.onSendToVideoI2v,
    required this.onNotice,
    required this.onError,
  });

  @override
  State<GalleryTab> createState() => _GalleryTabState();
}

class _GalleryTabState extends State<GalleryTab> {
  static List<String> get _scanRoots => [
        LocalAiPaths.comfyOutputDir,
        LocalAiPaths.studioOutputDir,
      ];
  static String get _ffmpegExe => LocalAiPaths.ffmpegExe;
  static String get _ffprobeExe => LocalAiPaths.ffprobeExe;
  static const Set<String> _imgExts = {'.png', '.jpg', '.jpeg', '.webp'};
  static const Set<String> _vidExts = {'.mp4', '.webm', '.mov', '.mkv'};

  String _filter = 'All'; // 'All' | 'Images' | 'Videos'
  bool _loading = false;
  List<GalleryMediaItem> _items = const [];

  @override
  void initState() {
    super.initState();
    _scanGallery();
  }

  @override
  void didUpdateWidget(covariant GalleryTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.refreshToken != widget.refreshToken) {
      _scanGallery();
    }
  }

  Future<void> _scanGallery() async {
    setState(() => _loading = true);
    final found = <GalleryMediaItem>[];
    final thumbCacheDir = Directory(p.join(Directory.systemTemp.path, 'local_ai_v3_thumbs'));
    await thumbCacheDir.create(recursive: true);
    final hasFfmpeg = File(_ffmpegExe).existsSync();

    for (final rootPath in _scanRoots) {
      final dir = Directory(rootPath);
      if (!await dir.exists()) continue;
      try {
        await for (final entity in dir.list(recursive: true, followLinks: false)) {
          if (entity is! File) continue;
          final ext = p.extension(entity.path).toLowerCase();
          final isImg = _imgExts.contains(ext);
          final isVid = _vidExts.contains(ext);
          if (!isImg && !isVid) continue;
          try {
            final stat = await entity.stat();
            String? thumbPath;
            if (isVid && hasFfmpeg) {
              thumbPath = await _ensureVideoThumb(entity.path, stat.modified.millisecondsSinceEpoch, thumbCacheDir.path);
            }
            found.add(GalleryMediaItem(
              path: entity.path,
              filename: p.basename(entity.path),
              isVideo: isVid,
              sizeBytes: stat.size,
              modifiedAt: stat.modified,
              thumbnailPath: thumbPath,
            ));
          } catch (_) {}
        }
      } catch (_) {}
    }

    found.sort((a, b) => b.modifiedAt.compareTo(a.modifiedAt));
    if (!mounted) return;
    setState(() {
      _items = found;
      _loading = false;
    });
  }

  Future<String?> _ensureVideoThumb(String videoPath, int mtime, String cacheDir) async {
    final safeName = '${p.basenameWithoutExtension(videoPath)}_$mtime.jpg'.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    final outPath = p.join(cacheDir, safeName);
    if (await File(outPath).exists()) return outPath;
    try {
      final res = await Process.run(
        _ffmpegExe,
        ['-y', '-ss', '00:00:00.5', '-i', videoPath, '-frames:v', '1', '-update', '1', '-q:v', '4', outPath],
      ).timeout(const Duration(seconds: 10));
      if (res.exitCode == 0 && await File(outPath).exists()) return outPath;
    } catch (_) {}
    return null;
  }

  void _openInSystemPlayer(String path) {
    if (!WindowsShell.open(path)) {
      widget.onError('Could not open file in system player: $path');
    }
  }

  void _revealInExplorer(String path) {
    if (!WindowsShell.revealInExplorer(path)) {
      widget.onError('Could not open Explorer for: $path');
    }
  }

  Future<PngWorkflowMetadata> _parseVideoMetadata(String path) async {
    if (!File(_ffprobeExe).existsSync()) return const PngWorkflowMetadata();
    try {
      final res = await Process.run(
        _ffprobeExe,
        ['-v', 'quiet', '-print_format', 'json', '-show_format', '-show_streams', path],
      ).timeout(const Duration(seconds: 5));
      if (res.exitCode != 0) return const PngWorkflowMetadata();
      final decoded = jsonDecode(res.stdout as String);
      if (decoded is! Map<String, dynamic>) return const PngWorkflowMetadata();
      int? w, h;
      if (decoded['streams'] is List) {
        for (final s in decoded['streams'] as List) {
          if (s is Map<String, dynamic> && s['codec_type'] == 'video') {
            w = s['width'] is num ? (s['width'] as num).toInt() : null;
            h = s['height'] is num ? (s['height'] as num).toInt() : null;
            break;
          }
        }
      }
      final fmt = decoded['format'];
      final tags = fmt is Map<String, dynamic> ? fmt['tags'] : null;
      final promptRaw = tags is Map<String, dynamic> && tags['prompt'] is String ? tags['prompt'] as String : '';
      if (promptRaw.isNotEmpty) {
        return PngMetadataParser.parseComfyPromptJson(promptRaw, width: w, height: h);
      }
      return PngWorkflowMetadata(hasMetadata: w != null, width: w, height: h);
    } catch (_) {
      return const PngWorkflowMetadata();
    }
  }

  Future<void> _openLightbox(GalleryMediaItem item) async {
    final meta = item.isVideo
        ? await _parseVideoMetadata(item.path)
        : (item.path.toLowerCase().endsWith('.png')
            ? await PngMetadataParser.parseFile(item.path)
            : const PngWorkflowMetadata());
    if (!mounted) return;

    showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: AppColors.panel,
        child: Container(
          width: 920,
          height: 640,
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              Expanded(
                flex: 3,
                child: Container(
                  decoration: BoxDecoration(
                    color: AppColors.consoleBg,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: AppColors.border),
                  ),
                  child: item.isVideo
                      ? Stack(
                          alignment: Alignment.center,
                          children: [
                            if (item.thumbnailPath != null && File(item.thumbnailPath!).existsSync())
                              Positioned.fill(
                                child: ClipRRect(
                                  borderRadius: BorderRadius.circular(10),
                                  child: Image.file(File(item.thumbnailPath!), fit: BoxFit.contain),
                                ),
                              ),
                            FilledButton.icon(
                              onPressed: () => _openInSystemPlayer(item.path),
                              icon: const Icon(Icons.play_arrow_rounded),
                              label: const Text('Play Video in System Player (with Audio)'),
                            ),
                          ],
                        )
                      : ClipRRect(
                          borderRadius: BorderRadius.circular(10),
                          child: InteractiveViewer(
                            child: Image.file(File(item.path), fit: BoxFit.contain),
                          ),
                        ),
                ),
              ),
              const SizedBox(width: 16),
              Expanded(
                flex: 2,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(item.filename,
                              style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 15),
                              overflow: TextOverflow.ellipsis),
                        ),
                        IconButton(onPressed: () => Navigator.pop(ctx), icon: const Icon(Icons.close, size: 18)),
                      ],
                    ),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        StatusPill(
                          label: item.isVideo ? 'VIDEO' : 'IMAGE',
                          color: item.isVideo ? AppColors.accent : AppColors.green,
                          background: item.isVideo ? AppColors.accentBg : AppColors.greenBg,
                        ),
                        StatusPill(label: formatBytesGiB(item.sizeBytes), color: AppColors.muted),
                        if (meta.width != null && meta.height != null)
                          StatusPill(label: '${meta.width}×${meta.height}', color: AppColors.blue),
                        if (meta.seed.isNotEmpty) StatusPill(label: 'Seed: ${meta.seed}', color: AppColors.amber),
                      ],
                    ),
                    const SizedBox(height: 10),
                    if (meta.modelName.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Text('Model: ${meta.modelName}',
                            style: const TextStyle(fontSize: 12, color: AppColors.text)),
                      ),
                    Expanded(
                      child: Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: AppColors.consoleBg,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: AppColors.border),
                        ),
                        child: SingleChildScrollView(
                          child: SelectableText(
                            meta.positivePrompt.isNotEmpty
                                ? meta.positivePrompt
                                : 'File: ${item.path}\nModified: ${item.modifiedAt}',
                            style: const TextStyle(fontSize: 12, color: AppColors.muted, height: 1.4),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        if (!item.isVideo) ...[
                          FilledButton.icon(
                            onPressed: () {
                              Navigator.pop(ctx);
                              widget.onSendToImageEdit(item.path);
                            },
                            icon: const Icon(Icons.auto_fix_high, size: 15),
                            label: const Text('Send to Image Edit (i2i)'),
                          ),
                          FilledButton.tonalIcon(
                            onPressed: () {
                              Navigator.pop(ctx);
                              widget.onSendToVideoI2v(item.path);
                            },
                            icon: const Icon(Icons.movie_creation_outlined, size: 15),
                            label: const Text('Send to Video (I2V)'),
                          ),
                        ] else
                          FilledButton.icon(
                            onPressed: () => _openInSystemPlayer(item.path),
                            icon: const Icon(Icons.play_arrow, size: 16),
                            label: const Text('Play in System Player'),
                          ),
                        if (meta.positivePrompt.isNotEmpty)
                          OutlinedButton.icon(
                            onPressed: () {
                              Clipboard.setData(ClipboardData(text: meta.positivePrompt));
                              widget.onNotice('Copied prompt to clipboard');
                            },
                            icon: const Icon(Icons.copy, size: 14),
                            label: const Text('Copy Prompt'),
                          ),
                        OutlinedButton.icon(
                          onPressed: () => _revealInExplorer(item.path),
                          icon: const Icon(Icons.folder_open, size: 14),
                          label: const Text('Reveal in Explorer'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final visible = _items.where((item) {
      if (_filter == 'Images') return !item.isVideo;
      if (_filter == 'Videos') return item.isVideo;
      return true;
    }).toList();

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 14, 18, 10),
          child: Row(
            children: [
              const Text('Output Gallery', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 16)),
              const SizedBox(width: 10),
              StatusPill(label: '${visible.length} items', color: AppColors.blue),
              const SizedBox(width: 14),
              for (final f in const ['All', 'Images', 'Videos'])
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ChoiceChip(
                    label: Text(f),
                    selected: _filter == f,
                    onSelected: (_) => setState(() => _filter = f),
                  ),
                ),
              const Spacer(),
              OutlinedButton.icon(
                onPressed: _loading ? null : _scanGallery,
                icon: const Icon(Icons.refresh, size: 16),
                label: Text(_loading ? 'Scanning...' : 'Refresh'),
              ),
            ],
          ),
        ),
        Expanded(
          child: visible.isEmpty
              ? Center(
                  child: Text(
                    _loading
                        ? 'Scanning ${LocalAiPaths.comfyOutputDir} and ${LocalAiPaths.studioOutputDir}...'
                        : 'No generated media found yet.',
                    style: const TextStyle(color: AppColors.muted),
                  ),
                )
              : GridView.builder(
                  padding: const EdgeInsets.fromLTRB(18, 4, 18, 18),
                  gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                    maxCrossAxisExtent: 260,
                    crossAxisSpacing: 12,
                    mainAxisSpacing: 12,
                    childAspectRatio: 0.92,
                  ),
                  itemCount: visible.length,
                  itemBuilder: (_, idx) {
                    final item = visible[idx];
                    return InkWell(
                      borderRadius: BorderRadius.circular(10),
                      onTap: () => _openLightbox(item),
                      child: Card(
                        clipBehavior: Clip.antiAlias,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Expanded(
                              child: Stack(
                                fit: StackFit.expand,
                                children: [
                                  if (!item.isVideo)
                                    Image.file(File(item.path), fit: BoxFit.cover, cacheWidth: 360)
                                  else if (item.thumbnailPath != null && File(item.thumbnailPath!).existsSync())
                                    Image.file(File(item.thumbnailPath!), fit: BoxFit.cover, cacheWidth: 360)
                                  else
                                    Container(
                                      color: AppColors.consoleBg,
                                      child: const Icon(Icons.movie_outlined, size: 42, color: AppColors.accent),
                                    ),
                                  if (item.isVideo)
                                    Positioned(
                                      top: 8,
                                      right: 8,
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                                        decoration: BoxDecoration(
                                          color: Colors.black.withAlpha(180),
                                          borderRadius: BorderRadius.circular(6),
                                        ),
                                        child: const Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Icon(Icons.play_arrow, size: 13, color: Colors.white),
                                            SizedBox(width: 2),
                                            Text('MP4', style: TextStyle(fontSize: 10, color: Colors.white)),
                                          ],
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(item.filename,
                                      style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600),
                                      overflow: TextOverflow.ellipsis),
                                  Text(formatBytesGiB(item.sizeBytes),
                                      style: const TextStyle(fontSize: 10.5, color: AppColors.muted)),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}
