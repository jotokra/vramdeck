/// Comment-preserving `llama-swap-config.yaml` preset editing, agent harness
/// synchronization (`pi`, `Mistral Vibe`, `Goose`), unified line diffs, and
/// timestamped `.bak` backup persistence.
library;

import 'dart:convert';
import 'dart:io';

import 'package:yaml/yaml.dart';

import '../parsers.dart';
import 'local_ai_paths.dart';

/// Structured representation of a model preset block inside `llama-swap-config.yaml`.
class LlamaSwapPreset {
  /// Unique YAML key under `models:` (also exposed via `/v1/models`).
  final String id;

  /// Optional list of alias model names routed to this preset.
  final List<String> aliases;

  /// Shell command line (`cmd: >-`) executed by `llama-swap` to spawn the model.
  final String cmd;

  /// Idle unload timeout in seconds (`ttl:`).
  final int ttl;

  /// Graceful shutdown grace period in seconds (`unloadTimeout:`).
  final int unloadTimeout;

  /// Optional health probe path (e.g. `/v1/models` for `sd-server` presets).
  final String checkEndpoint;

  /// Creates a [LlamaSwapPreset].
  const LlamaSwapPreset({
    required this.id,
    this.aliases = const [],
    required this.cmd,
    this.ttl = 900,
    this.unloadTimeout = 30,
    this.checkEndpoint = '',
  });

  /// Whether this preset runs an image generator (`sd-server`) rather than an LLM.
  bool get isImageModel =>
      isLikelyImageModelId(id) ||
      cmd.contains('sd-server') ||
      cmd.contains(r'${sd_server}') ||
      checkEndpoint == '/v1/models';

  /// Extracted `--reasoning-effort` flag value, or empty if absent.
  String get reasoningEffort => _extractFlag(cmd, '--reasoning-effort') ?? '';

  /// Extracted `--moe-cache-cpu-share` flag value, or empty if absent.
  String get moeCacheCpuShare => _extractFlag(cmd, '--moe-cache-cpu-share') ?? '';

  /// Parsed context window size from `-c`, defaulting to `131072`.
  int get contextLength => int.tryParse(_extractFlag(cmd, '-c') ?? '') ?? 131072;

  /// Parsed sampling temperature from `--temp`, defaulting to `1.0`.
  double get temperature => double.tryParse(_extractFlag(cmd, '--temp') ?? '') ?? 1.0;

  /// Parsed min-p threshold from `--min-p`, defaulting to `0.005`.
  double get minP => double.tryParse(_extractFlag(cmd, '--min-p') ?? '') ?? 0.005;

  /// Whether `--metrics` is enabled directly or inherited via common arg macros.
  bool get hasMetricsFlag =>
      cmd.contains('--metrics') ||
      cmd.contains('mistral5_base_args') ||
      cmd.contains('mistral5_uncensored_args');

  /// Returns a copy of this preset with selected fields overridden.
  LlamaSwapPreset copyWith({
    String? id,
    List<String>? aliases,
    String? cmd,
    int? ttl,
    int? unloadTimeout,
    String? checkEndpoint,
  }) {
    return LlamaSwapPreset(
      id: id ?? this.id,
      aliases: aliases ?? this.aliases,
      cmd: cmd ?? this.cmd,
      ttl: ttl ?? this.ttl,
      unloadTimeout: unloadTimeout ?? this.unloadTimeout,
      checkEndpoint: checkEndpoint ?? this.checkEndpoint,
    );
  }

  static String? _extractFlag(String cmd, String flag) {
    final m = RegExp('(?:^|\\s)${RegExp.escape(flag)}\\s+([^\\s]+)').firstMatch(cmd);
    return m?.group(1);
  }

  /// Inserts, replaces, or removes a CLI key-value [flag] inside [cmd].
  ///
  /// Passing `null` or an empty [value] removes the flag cleanly.
  static String setFlagInCmd(String cmd, String flag, String? value) {
    final normalized = cmd.replaceAll(RegExp(r'\s+'), ' ').trim();
    final rx = RegExp('(?:^|\\s)${RegExp.escape(flag)}\\s+[^\\s]+');
    if (value == null || value.trim().isEmpty) {
      return normalized.replaceAll(rx, '').replaceAll(RegExp(r'\s+'), ' ').trim();
    }
    if (rx.hasMatch(normalized)) {
      return normalized.replaceFirstMapped(rx, (m) {
        final leading = m.group(0)!.startsWith(' ') ? ' ' : '';
        return '$leading$flag ${value.trim()}';
      });
    }
    return '$normalized $flag ${value.trim()}'.trim();
  }

  /// Toggles a standalone boolean CLI [flag] inside [cmd] according to [enabled].
  static String setBooleanFlagInCmd(String cmd, String flag, bool enabled) {
    final normalized = cmd.replaceAll(RegExp(r'\s+'), ' ').trim();
    final rx = RegExp('(?:^|\\s)${RegExp.escape(flag)}(?=\\s|\$)');
    if (!enabled) {
      return normalized.replaceAll(rx, '').replaceAll(RegExp(r'\s+'), ' ').trim();
    }
    if (rx.hasMatch(normalized)) return normalized;
    return '$normalized $flag'.trim();
  }
}

/// Classification of a single line inside a [FileDiffPreview].
enum DiffLineKind {
  /// Unchanged context line surrounding an edit.
  context,

  /// Line present only in the updated file (`+`).
  added,

  /// Line removed from the original file (`-`).
  removed,
}

/// Single diff entry rendered in VramDeck's confirmation modal.
class DiffLine {
  /// Whether this line was added, removed, or retained as context.
  final DiffLineKind kind;

  /// Raw line text without the leading `+`/`-` prefix.
  final String text;

  /// Creates a [DiffLine].
  const DiffLine(this.kind, this.text);
}

/// Pending file modification preview displayed before creating backups and saving.
class FileDiffPreview {
  /// Friendly display label for the target config file.
  final String label;

  /// Absolute path to the file on disk.
  final String filePath;

  /// Exact file contents prior to modification.
  final String originalContent;

  /// Proposed file contents to write upon user confirmation.
  final String updatedContent;

  /// Compact unified diff lines highlighting every change with context.
  final List<DiffLine> diffLines;

  /// Creates a [FileDiffPreview].
  const FileDiffPreview({
    required this.label,
    required this.filePath,
    required this.originalContent,
    required this.updatedContent,
    required this.diffLines,
  });

  /// Whether [updatedContent] differs from [originalContent].
  bool get hasChanges => originalContent != updatedContent;

  /// Count of added lines in [diffLines].
  int get addedCount => diffLines.where((l) => l.kind == DiffLineKind.added).length;

  /// Count of removed lines in [diffLines].
  int get removedCount => diffLines.where((l) => l.kind == DiffLineKind.removed).length;
}

/// Parses and surgically updates `llama-swap-config.yaml` and keeps external
/// coding agent harnesses (`pi`, `Mistral Vibe`, and `Goose`) synchronized.
class HarnessSyncService {
  /// Default path to `llama-swap-config.yaml`.
  static String get defaultYamlPath => LocalAiPaths.llamaSwapConfig;

  /// Default path to `pi`'s `models.json`.
  static String get defaultPiModelsPath => LocalAiPaths.piModelsPath;

  /// Default path to Mistral Vibe's `config.toml`.
  static String get defaultVibeConfigPath => LocalAiPaths.vibeConfigPath;

  /// Default path to Block Goose's `custom_llama_swap.json`.
  static String get defaultGooseProviderPath => LocalAiPaths.gooseProviderPath;

  /// Parses model presets from `llama-swap-config.yaml`.
  List<LlamaSwapPreset> parsePresetsFromYaml(String yamlContent) {
    if (yamlContent.trim().isEmpty) return const [];
    final doc = loadYaml(yamlContent);
    if (doc is! YamlMap) return const [];
    final models = doc['models'];
    if (models is! YamlMap) return const [];

    final out = <LlamaSwapPreset>[];
    for (final entry in models.entries) {
      final id = entry.key.toString();
      final body = entry.value;
      if (body is! YamlMap) continue;
      final aliases = <String>[];
      final rawAliases = body['aliases'];
      if (rawAliases is YamlList) {
        for (final a in rawAliases) {
          aliases.add(a.toString());
        }
      }
      final cmd = body['cmd']?.toString().trim() ?? '';
      final ttl = body['ttl'] is int ? body['ttl'] as int : 900;
      final unloadTimeout = body['unloadTimeout'] is int ? body['unloadTimeout'] as int : 30;
      final checkEndpoint = body['checkEndpoint']?.toString() ?? '';
      out.add(LlamaSwapPreset(
        id: id,
        aliases: aliases,
        cmd: cmd,
        ttl: ttl,
        unloadTimeout: unloadTimeout,
        checkEndpoint: checkEndpoint,
      ));
    }
    return out;
  }

  /// Surgically updates or inserts a single preset inside `models:` without disturbing
  /// comments, macros, or any other preset blocks.
  String upsertPresetInYaml(String originalYaml, LlamaSwapPreset preset) {
    final eol = originalYaml.contains('\r\n') ? '\r\n' : '\n';
    final lines = originalYaml.replaceAll('\r\n', '\n').split('\n');
    final blockLines = _renderPresetYamlBlock(preset);

    final modelsIdx = lines.indexWhere((l) => RegExp(r'^models:\s*(#.*)?$').hasMatch(l));
    if (modelsIdx < 0) {
      final out = List<String>.from(lines);
      if (out.isNotEmpty && out.last.isNotEmpty) out.add('');
      out.add('models:');
      out.addAll(blockLines);
      return out.join(eol);
    }

    // Find end of `models:` top-level section
    var modelsEnd = lines.length;
    for (var i = modelsIdx + 1; i < lines.length; i++) {
      final l = lines[i];
      if (l.isNotEmpty && !l.startsWith(' ') && !l.startsWith('#')) {
        modelsEnd = i;
        break;
      }
    }

    // Locate existing `  <preset.id>:` block inside models:
    final keyPattern = RegExp('^  ${RegExp.escape(preset.id)}:\\s*(#.*)?\$');
    var start = -1;
    for (var i = modelsIdx + 1; i < modelsEnd; i++) {
      if (keyPattern.hasMatch(lines[i])) {
        start = i;
        break;
      }
    }

    final out = List<String>.from(lines);
    if (start >= 0) {
      var end = start + 1;
      while (end < modelsEnd) {
        final l = lines[end];
        // Next sibling model key or a comment right above a sibling model key ends this block
        if (RegExp(r'^  [A-Za-z0-9._-]+:\s*(#.*)?$').hasMatch(l)) break;
        if (l.startsWith('  #')) break;
        end++;
      }
      // Preserve trailing blank lines between sibling blocks
      while (end > start + 1 && lines[end - 1].trim().isEmpty) {
        end--;
      }
      out.replaceRange(start, end, blockLines);
    } else {
      // Append cleanly at end of models:
      var insertAt = modelsEnd;
      while (insertAt > modelsIdx + 1 && out[insertAt - 1].trim().isEmpty) {
        insertAt--;
      }
      out.insertAll(insertAt, ['', ...blockLines]);
    }

    return out.join(eol);
  }

  List<String> _renderPresetYamlBlock(LlamaSwapPreset preset) {
    final lines = <String>['  ${preset.id}:'];
    if (preset.aliases.isNotEmpty) {
      lines.add('    aliases:');
      for (final a in preset.aliases) {
        lines.add('      - "${a.replaceAll('"', r'\"')}"');
      }
    }
    if (preset.checkEndpoint.isNotEmpty) {
      lines.add('    checkEndpoint: ${preset.checkEndpoint}');
    }
    lines.add('    cmd: >-');
    final cmdLines = preset.cmd.replaceAll('\r\n', '\n').split('\n');
    for (final cl in cmdLines) {
      final t = cl.trim();
      if (t.isNotEmpty) lines.add('      $t');
    }
    lines.add('    ttl: ${preset.ttl}');
    lines.add('    unloadTimeout: ${preset.unloadTimeout}');
    return lines;
  }

  /// Generates updated `pi` `models.json` preserving `$schema`, compat, and other providers.
  String buildPiModelsJson(String existingJson, List<LlamaSwapPreset> llmPresets) {
    Map<String, dynamic> root;
    try {
      final parsed = jsonDecode(existingJson);
      root = parsed is Map<String, dynamic> ? Map<String, dynamic>.from(parsed) : <String, dynamic>{};
    } catch (_) {
      root = <String, dynamic>{r'$schema': 'https://pi.dev/schemas/models.schema.json'};
    }

    final providers = root['providers'] is Map<String, dynamic>
        ? Map<String, dynamic>.from(root['providers'] as Map<String, dynamic>)
        : <String, dynamic>{};
    final swapProvider = providers['llama-swap'] is Map<String, dynamic>
        ? Map<String, dynamic>.from(providers['llama-swap'] as Map<String, dynamic>)
        : <String, dynamic>{
            'name': 'Local llama-swap',
            'baseUrl': 'http://127.0.0.1:8080/v1',
            'api': 'openai-completions',
            'apiKey': 'local',
            'compat': {
              'supportsStore': false,
              'supportsDeveloperRole': false,
              'supportsReasoningEffort': false,
            },
          };

    final existingById = <String, Map<String, dynamic>>{};
    if (swapProvider['models'] is List) {
      for (final item in swapProvider['models'] as List) {
        if (item is Map<String, dynamic> && item['id'] is String) {
          existingById[item['id'] as String] = Map<String, dynamic>.from(item);
        }
      }
    }

    final updatedModels = <Map<String, dynamic>>[];
    for (final p in llmPresets) {
      final prev = existingById[p.id];
      if (prev != null) {
        prev['contextWindow'] = p.contextLength;
        updatedModels.add(prev);
      } else {
        updatedModels.add({
          'id': p.id,
          'name': _humanizeModelName(p.id),
          'reasoning': true,
          'input': ['text'],
          'contextWindow': p.contextLength,
          'maxTokens': 32768,
          'cost': {'input': 0, 'output': 0, 'cacheRead': 0, 'cacheWrite': 0},
          'samplingParams': {
            'temperature': p.temperature,
            'top_p': 1.0,
            'top_k': 0,
            'min_p': p.minP,
          },
        });
      }
    }

    swapProvider['models'] = updatedModels;
    providers['llama-swap'] = swapProvider;
    root['providers'] = providers;
    return '${const JsonEncoder.withIndent('  ').convert(root)}\n';
  }

  /// Surgically updates ONLY `[[models]]` blocks where `provider = "llama-swap"` in
  /// `Mistral Vibe` `config.toml`, keeping top-level keys, `[[providers]]`, other
  /// providers' models, and `[tools.bash]` 100% intact!
  String buildVibeConfigToml(String existingToml, List<LlamaSwapPreset> llmPresets) {
    final eol = existingToml.contains('\r\n') ? '\r\n' : '\n';
    final lines = existingToml.replaceAll('\r\n', '\n').split('\n');

    // Split into preamble + sections starting with `[...]`
    final sections = <List<String>>[];
    var current = <String>[];
    for (final line in lines) {
      if (RegExp(r'^\s*\[').hasMatch(line) && current.isNotEmpty) {
        sections.add(current);
        current = <String>[line];
      } else {
        current.add(line);
      }
    }
    if (current.isNotEmpty) sections.add(current);

    final existingSwapBlocks = <String, List<String>>{};
    final keptSections = <List<String>>[];
    var insertIndex = -1;

    for (final sec in sections) {
      final header = sec.first.trim();
      final isModelBlock = header == '[[models]]';
      final isLlamaSwapModel = isModelBlock &&
          sec.any((l) => RegExp(r'^\s*provider\s*=\s*"llama-swap"\s*$').hasMatch(l));
      if (isLlamaSwapModel) {
        if (insertIndex < 0) insertIndex = keptSections.length;
        String? name;
        for (final l in sec) {
          final m = RegExp(r'^\s*name\s*=\s*"([^"]+)"').firstMatch(l);
          if (m != null) {
            name = m.group(1);
            break;
          }
        }
        if (name != null) {
          existingSwapBlocks[name] = _trimTrailingBlanks(sec);
        }
      } else {
        keptSections.add(_trimTrailingBlanks(sec));
      }
    }

    final newSwapSections = <List<String>>[];
    for (final preset in llmPresets) {
      if (existingSwapBlocks.containsKey(preset.id)) {
        newSwapSections.add(existingSwapBlocks[preset.id]!);
      } else {
        final block = <String>[
          '[[models]]',
          'name = "${preset.id}"',
          'provider = "llama-swap"',
          'alias = "${preset.id}"',
          'display_name = "${_humanizeModelName(preset.id)}"',
          'temperature = ${preset.temperature}',
          'top_p = 1.0',
          'max_context_length = ${preset.contextLength}',
          'auto_compact_threshold = ${(preset.contextLength * 0.76).round()}',
          'input_price = 0.0',
          'output_price = 0.0',
        ];
        if (preset.reasoningEffort == 'max' || preset.reasoningEffort == 'high') {
          block.add('thinking = "${preset.reasoningEffort}"');
        }
        newSwapSections.add(block);
      }
    }

    if (insertIndex < 0) {
      // Insert before `[tools.*]` if present, otherwise at end
      insertIndex = keptSections.indexWhere((s) => s.first.trim().startsWith('[tools'));
      if (insertIndex < 0) insertIndex = keptSections.length;
    }
    keptSections.insertAll(insertIndex, newSwapSections);

    final outLines = <String>[];
    for (var i = 0; i < keptSections.length; i++) {
      final sec = keptSections[i];
      if (sec.isEmpty) continue;
      if (outLines.isNotEmpty) outLines.add('');
      outLines.addAll(sec);
    }
    return '${outLines.join(eol)}$eol';
  }

  /// Generates updated Goose `custom_llama_swap.json` preserving all provider metadata.
  String buildGooseProviderJson(String existingJson, List<LlamaSwapPreset> llmPresets) {
    Map<String, dynamic> root;
    try {
      final parsed = jsonDecode(existingJson);
      root = parsed is Map<String, dynamic> ? Map<String, dynamic>.from(parsed) : <String, dynamic>{};
    } catch (_) {
      root = <String, dynamic>{
        'name': 'custom_llama_swap',
        'engine': 'openai',
        'display_name': 'Local llama-swap',
        'base_url': 'http://127.0.0.1:8080/v1/chat/completions',
        'requires_auth': false,
        'supports_streaming': true,
        'dynamic_models': true,
      };
    }

    root['models'] = [
      for (final p in llmPresets)
        {
          'name': p.id,
          'context_limit': p.contextLength,
        },
    ];
    return '${const JsonEncoder.withIndent('  ').convert(root)}\n';
  }

  /// Computes a preview of syncing active LLM presets from [yamlPath] to `pi`, `Mistral Vibe`, and `Goose`.
  Future<List<FileDiffPreview>> buildHarnessSyncPreviews({
    String? yamlPath,
    String? piPath,
    String? vibePath,
    String? goosePath,
  }) async {
    final resolvedYaml = yamlPath ?? defaultYamlPath;
    final resolvedPi = piPath ?? defaultPiModelsPath;
    final resolvedVibe = vibePath ?? defaultVibeConfigPath;
    final resolvedGoose = goosePath ?? defaultGooseProviderPath;
    final yamlText = await File(resolvedYaml).readAsString();
    final presets = parsePresetsFromYaml(yamlText);
    final llmPresets = presets.where((p) => !p.isImageModel).toList();

    final previews = <FileDiffPreview>[];

    Future<void> addPreview(String label, String path, String Function(String existing) builder) async {
      final f = File(path);
      final existing = await f.exists() ? await f.readAsString() : '';
      final updated = builder(existing);
      previews.add(FileDiffPreview(
        label: label,
        filePath: path,
        originalContent: existing,
        updatedContent: updated,
        diffLines: computeUnifiedDiff(existing, updated),
      ));
    }

    await addPreview('pi (models.json)', resolvedPi, (e) => buildPiModelsJson(e, llmPresets));
    await addPreview('Mistral Vibe (config.toml)', resolvedVibe, (e) => buildVibeConfigToml(e, llmPresets));
    await addPreview('Goose (custom_llama_swap.json)', resolvedGoose, (e) => buildGooseProviderJson(e, llmPresets));
    return previews;
  }

  /// Creates `<filePath>.YYYYMMDD_HHMMSS.bak` (if existing) before writing [newContent].
  /// Returns the backup file path, or empty string if the file didn't previously exist.
  Future<String> saveWithTimestampedBackup(
    String filePath,
    String newContent, {
    DateTime? now,
  }) async {
    final file = File(filePath);
    var backupPath = '';
    if (await file.exists()) {
      final ts = _formatBackupStamp(now ?? DateTime.now());
      backupPath = '$filePath.$ts.bak';
      await file.copy(backupPath);
    } else {
      await file.parent.create(recursive: true);
    }
    await file.writeAsString(newContent);
    return backupPath;
  }

  static String _formatBackupStamp(DateTime dt) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${dt.year}${two(dt.month)}${two(dt.day)}_${two(dt.hour)}${two(dt.minute)}${two(dt.second)}';
  }

  static List<String> _trimTrailingBlanks(List<String> lines) {
    var end = lines.length;
    while (end > 0 && lines[end - 1].trim().isEmpty) {
      end--;
    }
    return lines.sublist(0, end);
  }

  static String _humanizeModelName(String id) {
    return id
        .split(RegExp(r'[-_]+'))
        .where((s) => s.isNotEmpty)
        .map((s) => s[0].toUpperCase() + s.substring(1))
        .join(' ');
  }

  /// Clean line-level LCS diff with compact context (2 lines around edits).
  static List<DiffLine> computeUnifiedDiff(String before, String after) {
    final a = before.replaceAll('\r\n', '\n').split('\n');
    final b = after.replaceAll('\r\n', '\n').split('\n');
    final n = a.length;
    final m = b.length;

    // Guard for huge files: fall back to prefix/suffix diff if n*m is large
    if (n * m > 400000) {
      return _simpleDiff(a, b);
    }

    final dp = List.generate(n + 1, (_) => List<int>.filled(m + 1, 0));
    for (var i = n - 1; i >= 0; i--) {
      for (var j = m - 1; j >= 0; j--) {
        if (a[i] == b[j]) {
          dp[i][j] = dp[i + 1][j + 1] + 1;
        } else {
          dp[i][j] = dp[i + 1][j] >= dp[i][j + 1] ? dp[i + 1][j] : dp[i][j + 1];
        }
      }
    }

    final raw = <DiffLine>[];
    var i = 0, j = 0;
    while (i < n && j < m) {
      if (a[i] == b[j]) {
        raw.add(DiffLine(DiffLineKind.context, a[i]));
        i++;
        j++;
      } else if (dp[i + 1][j] >= dp[i][j + 1]) {
        raw.add(DiffLine(DiffLineKind.removed, a[i]));
        i++;
      } else {
        raw.add(DiffLine(DiffLineKind.added, b[j]));
        j++;
      }
    }
    while (i < n) {
      raw.add(DiffLine(DiffLineKind.removed, a[i++]));
    }
    while (j < m) {
      raw.add(DiffLine(DiffLineKind.added, b[j++]));
    }

    return _filterContext(raw, radius: 2);
  }

  static List<DiffLine> _simpleDiff(List<String> a, List<String> b) {
    var start = 0;
    while (start < a.length && start < b.length && a[start] == b[start]) {
      start++;
    }
    var endA = a.length - 1;
    var endB = b.length - 1;
    while (endA >= start && endB >= start && a[endA] == b[endB]) {
      endA--;
      endB--;
    }
    final out = <DiffLine>[];
    for (var i = (start - 2).clamp(0, a.length); i < start; i++) {
      out.add(DiffLine(DiffLineKind.context, a[i]));
    }
    for (var i = start; i <= endA; i++) {
      out.add(DiffLine(DiffLineKind.removed, a[i]));
    }
    for (var j = start; j <= endB; j++) {
      out.add(DiffLine(DiffLineKind.added, b[j]));
    }
    for (var i = endA + 1; i <= (endA + 2).clamp(0, a.length - 1); i++) {
      out.add(DiffLine(DiffLineKind.context, a[i]));
    }
    return out;
  }

  static List<DiffLine> _filterContext(List<DiffLine> raw, {int radius = 2}) {
    final keep = List<bool>.filled(raw.length, false);
    for (var i = 0; i < raw.length; i++) {
      if (raw[i].kind != DiffLineKind.context) {
        final lo = (i - radius).clamp(0, raw.length - 1);
        final hi = (i + radius).clamp(0, raw.length - 1);
        for (var k = lo; k <= hi; k++) {
          keep[k] = true;
        }
      }
    }
    final out = <DiffLine>[];
    var skipping = false;
    for (var i = 0; i < raw.length; i++) {
      if (keep[i]) {
        if (skipping && out.isNotEmpty) {
          out.add(const DiffLine(DiffLineKind.context, '···'));
        }
        skipping = false;
        out.add(raw[i]);
      } else {
        skipping = true;
      }
    }
    return out;
  }
}
