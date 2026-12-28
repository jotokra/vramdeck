import 'dart:io';

import 'package:path/path.dart' as p;

/// Centralized local filesystem paths for VramDeck.
/// Override the AI root directory at runtime via `VRAMDECK_AI_ROOT` or `LOCAL_AI_ROOT`
/// (defaults to `D:\AI` on Windows or `~/AI` on Unix).
/// User agent harness configs resolve dynamically from `USERPROFILE` / `APPDATA` / `HOME`.
class LocalAiPaths {
  static String get aiRoot {
    final env = Platform.environment['VRAMDECK_AI_ROOT'] ?? Platform.environment['LOCAL_AI_ROOT'];
    if (env != null && env.trim().isNotEmpty) return env.trim();
    if (Platform.isWindows) return r'D:\AI';
    return p.join(userHome, 'AI');
  }

  static String get userHome {
    return Platform.environment['USERPROFILE'] ??
        Platform.environment['HOME'] ??
        Directory.current.path;
  }

  static String get appDataRoaming {
    final ad = Platform.environment['APPDATA'];
    if (ad != null && ad.trim().isNotEmpty) return ad.trim();
    return p.join(userHome, 'AppData', 'Roaming');
  }

  // llama-swap & background launchers
  static String get llamaSwapBinary => p.join(aiRoot, 'bin', 'llama-swap', 'llama-swap.exe');
  static String get llamaSwapConfig => p.join(aiRoot, 'llama-swap-config.yaml');
  static String get llamaCacheDir => p.join(aiRoot, 'models', 'llama_cache');
  static String get hfHomeDir => p.join(aiRoot, 'models', 'huggingface');
  static String get hfStageDir => p.join(aiRoot, 'downloads', 'hf_stage');
  static String get hfVenvPython => p.join(aiRoot, 'venv', 'Scripts', 'python.exe');
  static String get hiddenVbsLauncher => p.join(aiRoot, 'launch-hidden.vbs');
  static String get startLlamaSwapScript => p.join(aiRoot, 'start-llama-swap-bg.ps1');
  static String get startComfyUiScript => p.join(aiRoot, 'start-comfyui-bg.ps1');

  // Models, ComfyUI, outputs & ffmpeg
  static String get llmModelsDir => p.join(aiRoot, 'models');
  static String get comfyModelsDir => p.join(aiRoot, 'ComfyUI', 'models');
  static String get comfyOutputDir => p.join(aiRoot, 'ComfyUI', 'output');
  static String get studioOutputDir => p.join(aiRoot, 'outputs');
  static String get comfyLogPrimary => p.join(aiRoot, 'logs', 'comfyui.log');
  static String get comfyLogFallback => p.join(aiRoot, 'ComfyUI', 'user', 'comfyui_8188.log');
  static String get ffmpegExe => p.join(aiRoot, 'bin', 'ffmpeg', 'bin', 'ffmpeg.exe');
  static String get ffprobeExe => p.join(aiRoot, 'bin', 'ffmpeg', 'bin', 'ffprobe.exe');

  // Agent harness configuration files (resolved per-user, no hardcoded usernames)
  static String get piModelsPath => p.join(userHome, '.pi', 'agent', 'models.json');
  static String get vibeConfigPath => p.join(userHome, '.vibe', 'config.toml');
  static String get gooseProviderPath =>
      p.join(appDataRoaming, 'Block', 'goose', 'config', 'custom_providers', 'custom_llama_swap.json');
}
