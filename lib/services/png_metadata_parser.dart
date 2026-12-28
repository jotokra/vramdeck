/// Pure-Dart PNG chunk scanner and ComfyUI prompt graph metadata extractor.
///
/// Reads `IHDR`, `tEXt`, and uncompressed `iTXt` chunks without external image
/// decoding libraries, and resolves linked `PrimitiveStringMultiline` and
/// `StringConcatenate` prompt graphs embedded in `.png` and `.mp4` outputs.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Generation parameters extracted from a PNG or MP4 ComfyUI workflow payload.
class PngWorkflowMetadata {
  /// Whether dimensions or prompt metadata were discovered.
  final bool hasMetadata;

  /// Resolved positive prompt text (including style node concatenation).
  final String positivePrompt;

  /// Resolved negative prompt text, if present.
  final String negativePrompt;

  /// Primary checkpoint or GGUF diffusion model filename used for generation.
  final String modelName;

  /// Sampler random seed as a string.
  final String seed;

  /// Output media width in pixels, if detected.
  final int? width;

  /// Output media height in pixels, if detected.
  final int? height;

  /// Sampling step count extracted from sampler nodes, if present.
  final int? steps;

  /// Raw embedded JSON or A1111 parameters text payload.
  final String rawPromptJson;

  /// Creates a [PngWorkflowMetadata] record.
  const PngWorkflowMetadata({
    this.hasMetadata = false,
    this.positivePrompt = '',
    this.negativePrompt = '',
    this.modelName = '',
    this.seed = '',
    this.width,
    this.height,
    this.steps,
    this.rawPromptJson = '',
  });
}

/// Pure-Dart PNG chunk parser extracting ComfyUI `tEXt` / `iTXt` (`prompt` and
/// `workflow`) chunks plus `IHDR` dimensions without external image packages.
class PngMetadataParser {
  static const List<int> _pngSig = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];

  /// Reads the PNG file at [path] and extracts its [PngWorkflowMetadata].
  ///
  /// Returns an empty metadata object if the file does not exist or is unreadable.
  static Future<PngWorkflowMetadata> parseFile(String path) async {
    final f = File(path);
    if (!await f.exists()) return const PngWorkflowMetadata();
    try {
      // ComfyUI writes tEXt chunks before IDAT or near the tail; reading the
      // file directly is fast for typical 0.5–3 MB PNG outputs.
      final bytes = await f.readAsBytes();
      return parseBytes(bytes);
    } catch (_) {
      return const PngWorkflowMetadata();
    }
  }

  /// Scans [bytes] for PNG `IHDR`, `tEXt`, and `iTXt` chunks and extracts
  /// ComfyUI or A1111-style generation metadata.
  static PngWorkflowMetadata parseBytes(Uint8List bytes) {
    if (bytes.length < 33) return const PngWorkflowMetadata();
    for (var i = 0; i < 8; i++) {
      if (bytes[i] != _pngSig[i]) return const PngWorkflowMetadata();
    }

    final data = ByteData.sublistView(bytes);
    var offset = 8;
    int? width;
    int? height;
    final textChunks = <String, String>{};

    while (offset + 12 <= bytes.length) {
      final length = data.getUint32(offset, Endian.big);
      final type = String.fromCharCodes(bytes.sublist(offset + 4, offset + 8));
      final chunkStart = offset + 8;
      final chunkEnd = chunkStart + length;
      if (chunkEnd + 4 > bytes.length) break;

      if (type == 'IHDR' && length >= 8) {
        width = data.getUint32(chunkStart, Endian.big);
        height = data.getUint32(chunkStart + 4, Endian.big);
      } else if (type == 'tEXt') {
        final chunkBytes = Uint8List.sublistView(bytes, chunkStart, chunkEnd);
        final nullIdx = chunkBytes.indexOf(0);
        if (nullIdx > 0 && nullIdx + 1 <= chunkBytes.length) {
          final key = latin1.decode(chunkBytes.sublist(0, nullIdx));
          final val = utf8.decode(chunkBytes.sublist(nullIdx + 1), allowMalformed: true);
          textChunks[key] = val;
        }
      } else if (type == 'iTXt') {
        final chunkBytes = Uint8List.sublistView(bytes, chunkStart, chunkEnd);
        final nullIdx = chunkBytes.indexOf(0);
        if (nullIdx > 0 && nullIdx + 3 < chunkBytes.length) {
          final key = latin1.decode(chunkBytes.sublist(0, nullIdx));
          final compressionFlag = chunkBytes[nullIdx + 1];
          // Skip compressionFlag(1), compressionMethod(1), langTag\0, translatedKey\0
          var p = nullIdx + 3;
          final langEnd = chunkBytes.indexOf(0, p);
          if (langEnd >= 0) {
            p = langEnd + 1;
            final transEnd = chunkBytes.indexOf(0, p);
            if (transEnd >= 0) {
              p = transEnd + 1;
              if (compressionFlag == 0 && p <= chunkBytes.length) {
                textChunks[key] = utf8.decode(chunkBytes.sublist(p), allowMalformed: true);
              }
            }
          }
        }
      } else if (type == 'IEND') {
        break;
      }

      offset = chunkEnd + 4; // +4 for CRC
    }

    final promptRaw = textChunks['prompt'] ?? '';
    final paramsRaw = textChunks['parameters'] ?? '';
    if (promptRaw.isEmpty && paramsRaw.isEmpty) {
      return PngWorkflowMetadata(
        hasMetadata: width != null,
        width: width,
        height: height,
      );
    }

    if (promptRaw.isNotEmpty) {
      return parseComfyPromptJson(promptRaw, width: width, height: height);
    }

    // Fallback for A1111 / sd-cpp style `parameters` text chunk
    return PngWorkflowMetadata(
      hasMetadata: true,
      positivePrompt: paramsRaw.split('\n').first.trim(),
      width: width,
      height: height,
      rawPromptJson: paramsRaw,
    );
  }

  /// Parses a ComfyUI API prompt graph JSON string [promptRaw] into structured
  /// [PngWorkflowMetadata].
  ///
  /// Follows node links through `PrimitiveStringMultiline`, `PrimitiveString`,
  /// and `StringConcatenate` so multi-node style prompts resolve cleanly.
  static PngWorkflowMetadata parseComfyPromptJson(String promptRaw, {int? width, int? height}) {
    var positive = '';
    var negative = '';
    var model = '';
    var seed = '';
    int? steps;
    var parsedW = width;
    var parsedH = height;

    try {
      final decoded = jsonDecode(promptRaw);
      if (decoded is Map<String, dynamic>) {
        String resolveString(dynamic value, [int depth = 0]) {
          if (depth > 8) return '';
          if (value is String) return value;
          if (value is List && value.isNotEmpty && value.first is String) {
            final target = decoded[value.first as String];
            if (target is Map<String, dynamic>) {
              final ct = target['class_type']?.toString() ?? '';
              final inp = target['inputs'];
              if (inp is Map<String, dynamic>) {
                if (ct == 'PrimitiveStringMultiline' || ct == 'PrimitiveString') {
                  return resolveString(inp['value'], depth + 1);
                }
                if (ct == 'StringConcatenate') {
                  final a = resolveString(inp['string_a'], depth + 1);
                  final b = resolveString(inp['string_b'], depth + 1);
                  final delim = inp['delimiter'] is String ? inp['delimiter'] as String : '';
                  if (a.isEmpty) return b;
                  if (b.isEmpty) return a;
                  return '$a$delim$b';
                }
              }
            }
          }
          return '';
        }

        final clipTexts = <String>[];
        for (final entry in decoded.entries) {
          final node = entry.value;
          if (node is! Map<String, dynamic>) continue;
          final classType = node['class_type']?.toString() ?? '';
          final inputs = node['inputs'];
          if (inputs is! Map<String, dynamic>) continue;

          // Model loaders
          if (model.isEmpty) {
            for (final k in const ['unet_name', 'ckpt_name', 'model_name']) {
              if (inputs[k] is String && (inputs[k] as String).isNotEmpty) {
                model = inputs[k] as String;
                break;
              }
            }
          }

          // Text encoders & LTX-2.5 prompt prep nodes (supports linked PrimitiveString/StringConcatenate)
          if (classType == 'TextEncodeQwenImage21' || classType == 'LTXV25ImgToVideo' || classType == 'LTXV25VidToVideo') {
            final pText = resolveString(inputs['prompt']).trim();
            if (pText.isNotEmpty && positive.isEmpty) {
              positive = pText;
            }
            final nText = resolveString(inputs['negative_prompt']).trim();
            if (nText.isNotEmpty && negative.isEmpty) {
              negative = nText;
            }
          } else if (classType.contains('CLIPTextEncode') || classType.contains('TextEncode')) {
            final t = resolveString(inputs['text'] ?? inputs['prompt']).trim();
            if (t.isNotEmpty) {
              clipTexts.add(t);
            }
          }

          // Samplers (seed, steps)
          if (classType.contains('KSampler') || classType.contains('RandomNoise')) {
            final s = inputs['seed'] ?? inputs['noise_seed'];
            if (s != null && seed.isEmpty) seed = s.toString();
            if (inputs['steps'] is num && steps == null) steps = (inputs['steps'] as num).toInt();
          }

          // Dimensions
          if (parsedW == null && inputs['width'] is num) parsedW = (inputs['width'] as num).toInt();
          if (parsedH == null && inputs['height'] is num) parsedH = (inputs['height'] as num).toInt();
        }

        if (positive.isEmpty && clipTexts.isNotEmpty) {
          positive = clipTexts.first;
          if (clipTexts.length > 1) negative = clipTexts[1];
        }
      }
    } catch (_) {}

    return PngWorkflowMetadata(
      hasMetadata: true,
      positivePrompt: positive,
      negativePrompt: negative,
      modelName: model,
      seed: seed,
      width: parsedW,
      height: parsedH,
      steps: steps,
      rawPromptJson: promptRaw,
    );
  }
}
