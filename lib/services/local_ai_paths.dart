/// Centralized local filesystem paths for VramDeck.
///
/// Paths resolve dynamically from environment variables (`VRAMDECK_AI_ROOT`,
/// `LOCAL_AI_ROOT`, `USERPROFILE`, `APPDATA`, `HOME`) so the application works
/// out of the box without hardcoding user-specific directories.
library;

import 'dart:io';

import 'package:path/path.dart' as p;

/// Resolves local directories and executable paths for AI backends, model
/// storage, outputs, and agent harness configurations.
class LocalAiPaths {
  /// Root directory containing local AI binaries, models, configs, and ComfyUI.
  ///
  /// Checks `VRAMDECK_AI_ROOT` and `LOCAL_AI_ROOT` before falling back to
  /// `D:\AI` on Windows or `~/AI` on Unix platforms.
  static String get aiRoot {
    final env = Platform.environment['VRAMDECK_AI_ROOT'] ?? Platform.environment['LOCAL_AI_ROOT'];
    if (env != null && env.trim().isNotEmpty) return env.trim();
    if (Platform.isWindows) return r'D:\AI';
    return p.join(userHome, 'AI');
  }

  /// Current operating system user's home directory.
  static String get userHome {
    return Platform.environment['USERPROFILE'] ??
        Platform.environment['HOME'] ??
        Directory.current.path;
  }

  /// Roaming application data directory used on Windows (`%APPDATA%`).
  static String get appDataRoaming {
    final ad = Platform.environment['APPDATA'];
    if (ad != null && ad.trim().isNotEmpty) return ad.trim();
    return p.join(userHome, 'AppData', 'Roaming');
  }

  /// Path to the `llama-swap.exe` executable.
  static String get llamaSwapBinary => p.join(aiRoot, 'bin', 'llama-swap', 'llama-swap.exe');

  /// Path to the hot-reloaded `llama-swap-config.yaml` file.
  static String get llamaSwapConfig => p.join(aiRoot, 'llama-swap-config.yaml');

  /// Cache directory passed to `LLAMA_CACHE`.
  static String get llamaCacheDir => p.join(aiRoot, 'models', 'llama_cache');

  /// Hugging Face cache directory passed to `HF_HOME`.
  static String get hfHomeDir => p.join(aiRoot, 'models', 'huggingface');

  /// Temporary staging directory for in-progress `hf_xet` downloads.
  static String get hfStageDir => p.join(aiRoot, 'downloads', 'hf_stage');

  /// Dedicated Python virtual environment interpreter with `huggingface_hub`
  /// and `hf_xet` installed.
  static String get hfVenvPython => p.join(aiRoot, 'venv', 'Scripts', 'python.exe');

  /// Windowless Windows Script Host wrapper used to start detached background
  /// servers without flashing a console window.
  static String get hiddenVbsLauncher => p.join(aiRoot, 'launch-hidden.vbs');

  /// Detached startup script for `llama-swap` (`:8080`).
  static String get startLlamaSwapScript => p.join(aiRoot, 'start-llama-swap-bg.ps1');

  /// Detached startup script for ComfyUI (`:8188`).
  static String get startComfyUiScript => p.join(aiRoot, 'start-comfyui-bg.ps1');

  /// Root directory scanned for local LLM weights (`.gguf`, `.safetensors`).
  static String get llmModelsDir => p.join(aiRoot, 'models');

  /// Root ComfyUI models directory containing `unet`, `text_encoders`, `vae`,
  /// `loras`, and `latent_upscale_models`.
  static String get comfyModelsDir => p.join(aiRoot, 'ComfyUI', 'models');

  /// ComfyUI output directory scanned by the Gallery tab.
  static String get comfyOutputDir => p.join(aiRoot, 'ComfyUI', 'output');

  /// Output directory for images generated directly via `sd-server` in Quick Studio.
  static String get studioOutputDir => p.join(aiRoot, 'outputs');

  /// Primary ComfyUI stdout log path written by `start-comfyui-bg.ps1`.
  static String get comfyLogPrimary => p.join(aiRoot, 'logs', 'comfyui.log');

  /// Primary ComfyUI stderr log path written by `start-comfyui-bg.ps1`, where
  /// Python logging, PyTorch OOM reports, and execution tracebacks are written.
  static String get comfyErrLogPrimary => p.join(aiRoot, 'logs', 'comfyui.err.log');

  /// Fallback ComfyUI log path written directly by ComfyUI's built-in logger.
  static String get comfyLogFallback => p.join(aiRoot, 'ComfyUI', 'user', 'comfyui_8188.log');

  /// Portable `ffmpeg.exe` binary used to generate cached `.mp4` thumbnails.
  static String get ffmpegExe => p.join(aiRoot, 'bin', 'ffmpeg', 'bin', 'ffmpeg.exe');

  /// Portable `ffprobe.exe` binary used to extract embedded ComfyUI prompts
  /// from generated `.mp4` files.
  static String get ffprobeExe => p.join(aiRoot, 'bin', 'ffmpeg', 'bin', 'ffprobe.exe');

  /// `pi` coding agent provider configuration (`~/.pi/agent/models.json`).
  static String get piModelsPath => p.join(userHome, '.pi', 'agent', 'models.json');

  /// Mistral Vibe CLI configuration (`~/.vibe/config.toml`).
  static String get vibeConfigPath => p.join(userHome, '.vibe', 'config.toml');

  /// Block Goose custom OpenAI provider file (`custom_llama_swap.json`).
  static String get gooseProviderPath =>
      p.join(appDataRoaming, 'Block', 'goose', 'config', 'custom_providers', 'custom_llama_swap.json');
}
