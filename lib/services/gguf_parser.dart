/// Pure-Dart binary parser for GGUF v2 and v3 model file headers and KV metadata.
///
/// Reads at most the leading 512 KiB of a file so multi-gigabyte sharded models
/// inspect in milliseconds without loading weights into RAM.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Parsed structural metadata extracted from a GGUF v2 or v3 binary header.
class GgufHeader {
  /// Whether the file began with a valid `GGUF` magic header and supported version.
  final bool valid;

  /// Diagnostic error message when [valid] is `false`.
  final String error;

  /// GGUF format version number (`2` or `3`).
  final int version;

  /// Total tensor count declared in the GGUF header.
  final int tensorCount;

  /// Total metadata key-value entry count declared in the GGUF header.
  final int metadataKvCount;

  /// Model architecture string (`general.architecture`, e.g. `mistral3`, `flux`).
  final String architecture;

  /// Human-readable model name (`general.name`).
  final String name;

  /// Raw integer file type code (`general.file_type`), if present.
  final int? fileTypeCode;

  /// Resolved quantization label derived from filename or [fileTypeCode].
  final String quantization;

  /// Trained context length in tokens (`<arch>.context_length`), if present.
  final int? contextLength;

  /// Number of transformer layers / blocks (`<arch>.block_count`), if present.
  final int? blockCount;

  /// Total routed MoE expert count (`<arch>.expert_count`), if present.
  final int? expertCount;

  /// Active experts per token (`<arch>.expert_used_count`), if present.
  final int? expertUsedCount;

  /// Total shard count for split GGUF checkpoints (`1` for single-file models).
  final int shardCount;

  /// One-based shard index of this file within a split checkpoint.
  final int shardIndex;

  /// Compact map of up to 48 scalar KV metadata pairs for inspector display.
  final Map<String, String> metadata;

  /// Creates a [GgufHeader] metadata snapshot.
  const GgufHeader({
    this.valid = false,
    this.error = '',
    this.version = 0,
    this.tensorCount = 0,
    this.metadataKvCount = 0,
    this.architecture = '',
    this.name = '',
    this.fileTypeCode,
    this.quantization = '',
    this.contextLength,
    this.blockCount,
    this.expertCount,
    this.expertUsedCount,
    this.shardCount = 1,
    this.shardIndex = 1,
    this.metadata = const {},
  });

  static const int _maxHeaderBytes = 512 * 1024;

  /// Reads up to 512 KiB from [filePath] and parses its GGUF header.
  ///
  /// Returns an invalid [GgufHeader] with [error] populated if the file does not
  /// exist or cannot be read.
  static Future<GgufHeader> parseFile(String filePath) async {
    final file = File(filePath);
    if (!await file.exists()) {
      return GgufHeader(valid: false, error: 'File not found: $filePath');
    }
    RandomAccessFile? raf;
    try {
      raf = await file.open();
      final len = await raf.length();
      final toRead = len < _maxHeaderBytes ? len : _maxHeaderBytes;
      final bytes = await raf.read(toRead);
      final name = filePath.split(RegExp(r'[/\\]')).last;
      return parseBytes(bytes, fileName: name);
    } catch (e) {
      return GgufHeader(valid: false, error: 'Read failed: $e');
    } finally {
      await raf?.close();
    }
  }

  /// Parses a GGUF v2 or v3 binary header directly from [bytes].
  ///
  /// Optional [fileName] assists in resolving quantization tags (e.g.
  /// `UD-Q4_K_XL`) and multi-shard suffix patterns (`-00001-of-00002.gguf`).
  static GgufHeader parseBytes(Uint8List bytes, {String fileName = ''}) {
    if (bytes.length < 24) {
      return const GgufHeader(valid: false, error: 'File too short for GGUF header');
    }
    if (bytes[0] != 0x47 || bytes[1] != 0x47 || bytes[2] != 0x55 || bytes[3] != 0x46) {
      return const GgufHeader(valid: false, error: 'Invalid GGUF magic (expected "GGUF")');
    }

    final reader = _BinReader(bytes);
    reader.skip(4);
    final version = reader.readUint32();
    if (version < 2 || version > 3) {
      return GgufHeader(valid: false, version: version, error: 'Unsupported GGUF version: $version');
    }

    final tensorCount = reader.readUint64();
    final kvCount = reader.readUint64();

    final rawMeta = <String, dynamic>{};
    final displayMeta = <String, String>{};

    for (var i = 0; i < kvCount; i++) {
      if (!reader.hasBytes(12)) break;
      final key = reader.readString();
      if (key == null) break;
      if (!reader.hasBytes(4)) break;
      final valType = reader.readUint32();
      final value = _readValue(reader, valType);
      if (value == _eofSentinel) break;

      if (value != _skippedArraySentinel && value != null) {
        rawMeta[key] = value;
        if (displayMeta.length < 48) {
          displayMeta[key] = _formatDisplayValue(value);
        }
      }
    }

    final arch = rawMeta['general.architecture']?.toString() ?? '';
    final modelName = rawMeta['general.name']?.toString() ?? '';
    final fileType = _asInt(rawMeta['general.file_type']);
    final ctxLen = _lookupInt(rawMeta, arch, 'context_length');
    final blocks = _lookupInt(rawMeta, arch, 'block_count');
    final experts = _lookupInt(rawMeta, arch, 'expert_count');
    final expertsUsed = _lookupInt(rawMeta, arch, 'expert_used_count');

    var shardIndex = (_asInt(rawMeta['split.no']) ?? 0) + 1;
    var shardCount = _asInt(rawMeta['split.count']) ?? 1;
    final shardMatch = RegExp(r'-(\d{5})-of-(\d{5})\.gguf$', caseSensitive: false).firstMatch(fileName);
    if (shardMatch != null) {
      shardIndex = int.tryParse(shardMatch.group(1)!) ?? shardIndex;
      shardCount = int.tryParse(shardMatch.group(2)!) ?? shardCount;
    }

    final quant = _resolveQuantization(fileType, fileName);

    return GgufHeader(
      valid: true,
      version: version,
      tensorCount: tensorCount,
      metadataKvCount: kvCount,
      architecture: arch,
      name: modelName,
      fileTypeCode: fileType,
      quantization: quant,
      contextLength: ctxLen,
      blockCount: blocks,
      expertCount: experts,
      expertUsedCount: expertsUsed,
      shardCount: shardCount < 1 ? 1 : shardCount,
      shardIndex: shardIndex < 1 ? 1 : shardIndex,
      metadata: displayMeta,
    );
  }

  static const _GgufSentinel _eofSentinel = _GgufSentinel.eof;
  static const _GgufSentinel _skippedArraySentinel = _GgufSentinel.skippedArray;

  static Object? _readValue(_BinReader r, int type) {
    switch (type) {
      case 0: // UINT8
        return r.hasBytes(1) ? r.readUint8() : _eofSentinel;
      case 1: // INT8
        return r.hasBytes(1) ? r.readInt8() : _eofSentinel;
      case 2: // UINT16
        return r.hasBytes(2) ? r.readUint16() : _eofSentinel;
      case 3: // INT16
        return r.hasBytes(2) ? r.readInt16() : _eofSentinel;
      case 4: // UINT32
        return r.hasBytes(4) ? r.readUint32() : _eofSentinel;
      case 5: // INT32
        return r.hasBytes(4) ? r.readInt32() : _eofSentinel;
      case 6: // FLOAT32
        return r.hasBytes(4) ? r.readFloat32() : _eofSentinel;
      case 7: // BOOL
        return r.hasBytes(1) ? (r.readUint8() != 0) : _eofSentinel;
      case 8: // STRING
        final s = r.readString();
        return s ?? _eofSentinel;
      case 9: // ARRAY
        if (!r.hasBytes(12)) return _eofSentinel;
        final elemType = r.readUint32();
        final count = r.readUint64();
        final fixedSize = _fixedScalarSize(elemType);
        if (fixedSize != null) {
          final byteSpan = count * fixedSize;
          if (!r.hasBytes(byteSpan)) return _eofSentinel;
          r.skip(byteSpan);
          return _skippedArraySentinel;
        }
        // String or nested array: skip element by element while in buffer
        for (var i = 0; i < count; i++) {
          final el = _readValue(r, elemType);
          if (el == _eofSentinel) return _eofSentinel;
        }
        return _skippedArraySentinel;
      case 10: // UINT64
        return r.hasBytes(8) ? r.readUint64() : _eofSentinel;
      case 11: // INT64
        return r.hasBytes(8) ? r.readInt64() : _eofSentinel;
      case 12: // FLOAT64
        return r.hasBytes(8) ? r.readFloat64() : _eofSentinel;
      default:
        return _eofSentinel;
    }
  }

  static int? _fixedScalarSize(int type) {
    switch (type) {
      case 0:
      case 1:
      case 7:
        return 1;
      case 2:
      case 3:
        return 2;
      case 4:
      case 5:
      case 6:
        return 4;
      case 10:
      case 11:
      case 12:
        return 8;
      default:
        return null;
    }
  }

  static int? _asInt(dynamic v) => v is int ? v : (v is num ? v.toInt() : null);

  static int? _lookupInt(Map<String, dynamic> meta, String arch, String suffix) {
    if (arch.isNotEmpty && meta.containsKey('$arch.$suffix')) {
      return _asInt(meta['$arch.$suffix']);
    }
    for (final entry in meta.entries) {
      if (entry.key.endsWith('.$suffix')) {
        return _asInt(entry.value);
      }
    }
    return null;
  }

  static String _formatDisplayValue(dynamic v) {
    if (v is double) return v.toStringAsFixed(4);
    final s = v.toString();
    return s.length > 140 ? '${s.substring(0, 140)}...' : s;
  }

  static String _resolveQuantization(int? fileType, String fileName) {
    final fromName = RegExp(
      r'(UD-Q\d_[A-Z0-9_]+|MXFP4_MOE|IQ\d_[A-Z0-9_]+|Q\d_K_[A-Z]+|Q\d_[0K]|BF16|F16|F32)',
      caseSensitive: false,
    ).firstMatch(fileName);
    if (fromName != null) return fromName.group(1)!.toUpperCase();

    const map = <int, String>{
      0: 'ALL_F32',
      1: 'MOSTLY_F16',
      2: 'MOSTLY_Q4_0',
      3: 'MOSTLY_Q4_1',
      7: 'MOSTLY_Q8_0',
      8: 'MOSTLY_Q5_0',
      9: 'MOSTLY_Q5_1',
      10: 'MOSTLY_Q2_K',
      11: 'MOSTLY_Q3_K_S',
      12: 'MOSTLY_Q3_K_M',
      13: 'MOSTLY_Q3_K_L',
      14: 'MOSTLY_Q4_K_S',
      15: 'MOSTLY_Q4_K_M',
      16: 'MOSTLY_Q5_K_S',
      17: 'MOSTLY_Q5_K_M',
      18: 'MOSTLY_Q6_K',
      19: 'MOSTLY_IQ2_XXS',
      20: 'MOSTLY_IQ2_XS',
      21: 'MOSTLY_Q2_K_S',
      22: 'MOSTLY_IQ3_XS',
      23: 'MOSTLY_IQ3_XXS',
      24: 'MOSTLY_IQ1_S',
      25: 'MOSTLY_IQ4_NL',
      26: 'MOSTLY_IQ3_S',
      27: 'MOSTLY_IQ3_M',
      28: 'MOSTLY_IQ2_S',
      29: 'MOSTLY_IQ2_M',
      30: 'MOSTLY_IQ4_XS',
      31: 'MOSTLY_IQ1_M',
      32: 'MOSTLY_BF16',
      36: 'MOSTLY_TQ1_0',
      37: 'MOSTLY_TQ2_0',
      38: 'MOSTLY_MXFP4_MOE',
    };
    if (fileType != null && map.containsKey(fileType)) return map[fileType]!;
    return fileType != null ? 'Type #$fileType' : 'Unknown';
  }
}

enum _GgufSentinel { eof, skippedArray }

class _BinReader {
  final Uint8List bytes;
  final ByteData data;
  int offset = 0;

  _BinReader(this.bytes) : data = ByteData.sublistView(bytes);

  bool hasBytes(int n) => n >= 0 && offset + n <= bytes.length;
  void skip(int n) => offset += n;

  int readUint8() {
    final v = data.getUint8(offset);
    offset += 1;
    return v;
  }

  int readInt8() {
    final v = data.getInt8(offset);
    offset += 1;
    return v;
  }

  int readUint16() {
    final v = data.getUint16(offset, Endian.little);
    offset += 2;
    return v;
  }

  int readInt16() {
    final v = data.getInt16(offset, Endian.little);
    offset += 2;
    return v;
  }

  int readUint32() {
    final v = data.getUint32(offset, Endian.little);
    offset += 4;
    return v;
  }

  int readInt32() {
    final v = data.getInt32(offset, Endian.little);
    offset += 4;
    return v;
  }

  int readUint64() {
    final v = data.getUint64(offset, Endian.little);
    offset += 8;
    return v;
  }

  int readInt64() {
    final v = data.getInt64(offset, Endian.little);
    offset += 8;
    return v;
  }

  double readFloat32() {
    final v = data.getFloat32(offset, Endian.little);
    offset += 4;
    return v;
  }

  double readFloat64() {
    final v = data.getFloat64(offset, Endian.little);
    offset += 8;
    return v;
  }

  String? readString() {
    if (!hasBytes(8)) return null;
    final len = readUint64();
    if (len < 0 || !hasBytes(len)) return null;
    final slice = Uint8List.sublistView(bytes, offset, offset + len);
    offset += len;
    return utf8.decode(slice, allowMalformed: true);
  }
}
