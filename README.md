# VramDeck

[![License: MITNC-1.0](https://img.shields.io/badge/License-MITNC--1.0-8B5CF6.svg)](LICENSE)
[![Flutter Windows](https://img.shields.io/badge/Flutter-Windows%20Desktop-02569B.svg)](https://flutter.dev)
[![Zero Native Plugins](https://img.shields.io/badge/Telemetry-Pure%20dart%3Affi-38D9A9.svg)](#architecture)

**VramDeck** is a native Windows desktop **Local AI Control Plane & Quick Studio** built with Flutter and pure `dart:ffi`. It unifies live hardware monitoring, automatic single-GPU VRAM arbitration, local model management, agent harness synchronization, and rapid LLM / Image / Multi-Scene Video generation across detached local servers (`llama-swap`, `llama.cpp`, `stable-diffusion.cpp`, and `ComfyUI`).

> **Detached-First Design:** Closing or restarting VramDeck **never** stops your running `llama-swap` (`:8080`) or `ComfyUI` (`:8188`) servers, and starting VramDeck **never** auto-loads a model into VRAM.

---

## Key Features

### 1. Live Native Hardware Telemetry (`Monitor` Tab & Persistent Header Strip)
- **Zero third-party GPU/sysinfo plugins** — runs in a background Dart `Isolate` (1 Hz) calling Windows DLLs directly via `dart:ffi`:
  - **`nvml.dll`**: GPU utilization, VRAM used/total, temperature, power draw & limit, graphics/memory clocks, fan speed (with `nvidia-smi` fallback).
  - **`pdh.dll`**: Per-process dedicated GPU VRAM on Windows WDDM (`\GPU Process Memory(*)\Dedicated Usage`) bucketed into **`llama-server`**, **`ComfyUI`**, **`sd-server`**, and **`Desktop / Other`**.
  - **`kernel32.dll`**: System RAM, live Windows commit/pagefile headroom (with low-commit alert + one-click **Free ComfyUI RAM** / **Restart ComfyUI** recovery actions), and drive free space.
- **Live Model Loading & Inference Telemetry**: Parses `llama-swap` SSE (`/api/events`, `/logs/stream`, `/logs/stream/upstream`), host `/metrics`, direct-loopback `llama-server --metrics` (prompt/decode tok/s, 128K KV-cache utilization, active slots), and ComfyUI WebSocket progress, `execution_error` tracebacks, and live latent previews. Displays live animated model-loading progress, elapsed time, and upstream loading stage across the persistent header strip, Models, Monitor, and Studio Chat views.
- **Unified Log Console**: Filterable, searchable, selectable, and copyable stream across `llama-swap` (proxy + upstream), `ComfyUI` (stdout + `comfyui.err.log` stderr + WebSocket errors), `arbiter`, and `system`.

### 2. Automatic GPU VRAM Arbiter (`GpuVramArbiter`)
- Coordinates exclusive VRAM ownership across large MoE LLMs, `sd-server`, and ComfyUI video/image pipelines to prevent OOM crashes:
  - **Active-Session Guard:** Never interrupts an actively streaming LLM slot (`is_processing == true`) or an active ComfyUI queue (`queue_running`).
  - **Automatic Handoff:** Automatically frees an idle ComfyUI cache (`POST /api/free`) before loading an LLM, and unloads an idle LLM (`POST /api/models/unload`) before queuing ComfyUI or `sd-server` jobs.
  - **Global Panic Action:** One-click **Free All VRAM** button in the persistent header strip.

### 3. Models, Backends, GGUF Inspector & Harness Sync (`Models` Tab)
- **Modular `AiBackendAdapter` Architecture**: First-class `LlamaSwapAdapter` and `ComfyUiAdapter` registered in `BackendRegistry` for easy extension (`Ollama`, TTS/STT, custom servers).
- **Pure-Dart GGUF v2/v3 Header Inspector**: Inspects multi-GB `.gguf` shards in milliseconds by reading only the leading header metadata (`architecture`, `name`, quantization, context length, layer count, MoE experts, shard count).
- **Comment-Preserving Config Editor & 1-Click Harness Sync**: Surgically edits presets in `llama-swap-config.yaml` and syncs active LLM presets to `pi` (`models.json`), `Mistral Vibe` (`config.toml`), and `Goose` (`custom_llama_swap.json`) — always showing a **unified Diff Preview Modal** and creating timestamped `.YYYYMMDD_HHMMSS.bak` backups before writing.
- **Built-in Hugging Face Search & `hf_xet` Downloader**: Searches HF repositories, lists file sizes, and downloads with live speed/progress into zero-duplicate staging before moving atomically to your model folders.

### 4. Quick Studio (`Chat` | `Image` | `Video`)
- **Chat**: Streaming OpenAI `/v1/chat/completions` with collapsible **Thinking / Reasoning** accordion (`reasoning_content`), live tok/s stats, and instant Stop Generation.
- **Image**: Switch between ComfyUI **Qwen-Image 2.1 Omni v0.2 4-Step Turbo** (T2I & Reference Image I2I) and `llama-swap` **`sd-server`** fast API (`flux-3-klein-uncensored`, `qwen-image-2.1-uncensored`).
- **Multi-Scene Video (LTX-2.5 + Wan 2.2 I2V)**:
  - **Unlimited Multi-Select Scene Reference Upload**: Native Windows File Explorer multi-select dialog (`comdlg32.dll` `GetOpenFileNameW`) automatically orders uploaded images naturally/alphabetically (`0` before `1` before `10`, `a` before `b`) as timed storyboard keyframes (`LTXV25ImgToVideo` + chained `LTXVAddGuide` + `LTXV25CropVideoGuide` + official `LTXV25KSampler` distilled 8-step & 2× upscale refine 3-step pipeline).
  - **Dedicated Video Style Preset Nodes**: Choose **Anime**, **Real (Photorealistic)**, **Cyberpunk**, **Medieval**, **Horror Setting**, or **Fantasy** — each wired as its own ComfyUI `PrimitiveStringMultiline` style node joined with your scene prompt via `StringConcatenate` (inspectable & editable live).
  - **12 Resolution Presets** (`512×512` up to `1536×896` & `704×1280` vertical) and **10 Lengths** (`25` to `289` 8k+1 frames @ 24 fps).

### 5. Output Gallery (`Gallery` Tab)
- Scans ComfyUI and Quick Studio output directories newest-first, generates cached `.mp4` thumbnails via `ffmpeg`, and parses embedded ComfyUI `prompt` metadata from both `.png` (`tEXt`/`iTXt`) and `.mp4` (`ffprobe`) files.
- Opens videos in your default OS player via pure Win32 `ShellExecuteW` (`shell32.dll`) with **zero terminal window**.
- **1-Click Cross-Tab Handoff**: `Send to Image Edit (i2i)`, `Send to Video (I2V)`, `Copy Prompt`, and `Reveal in Explorer`.

---

## Architecture

```mermaid
flowchart LR
    UI["VramDeck Flutter UI\n(Monitor · Models · Studio · Gallery)"] --> CTRL["ControlPlaneController\n(ChangeNotifier)"]
    CTRL --> ISO["TelemetryIsolateService\n(nvml.dll · pdh.dll · kernel32.dll)"]
    CTRL --> ARB["GpuVramArbiter\n(Exclusive 16 GB VRAM Guard)"]
    ARB --> LS["LlamaSwapAdapter\n(:8080 SSE / OpenAI / sd-server)"]
    ARB --> CU["ComfyUiAdapter\n(:8188 REST / WebSocket)"]
    CTRL --> SYNC["HarnessSyncService\n(YAML · pi · Vibe · Goose)"]
    CTRL --> INV["ModelInventory + GgufHeader\n+ HfDownloaderService"]
```

---

## Backend Setup & Installation (Full Working Stack)

VramDeck includes ready-to-use detached launcher scripts, a starter `llama-swap` configuration template, a ComfyUI + CUDA + SageAttention bootstrapper, a compatibility patcher, and an `hf_xet` model pack downloader under [`backend/`](backend/):

| File | Purpose |
| --- | --- |
| [`docs/BACKEND_SETUP.md`](docs/BACKEND_SETUP.md) | Complete step-by-step installation guide (binaries, ComfyUI nodes, models, Scheduled Tasks, troubleshooting) |
| [`backend/install-backend.ps1`](backend/install-backend.ps1) | Automated Windows bootstrapper (`D:\AI` scaffold, `hf_xet` venv, ComfyUI + CUDA + SageAttention + custom nodes, Scheduled Tasks, binary checklist) |
| [`backend/llama-swap-config.example.yaml`](backend/llama-swap-config.example.yaml) | Commented starter `llama-swap` preset configuration (`llama-server` + `sd-server` with `--metrics` & `--reasoning-preserve`) |
| [`backend/launch-hidden.vbs`](backend/launch-hidden.vbs), [`backend/start-llama-swap-bg.ps1`](backend/start-llama-swap-bg.ps1), [`backend/start-comfyui-bg.ps1`](backend/start-comfyui-bg.ps1) | Windowless detached launchers with port guards and stdout/stderr log rotation |
| [`backend/download_models.py`](backend/download_models.py) | Modular high-speed `hf_xet` downloader (`--pack qwen-image`, `ltx25`, `flux`, `wan22`, `llm`, `llm-uncensored`, `media`, `all`) |
| [`backend/patch_comfyui_gguf_loader.py`](backend/patch_comfyui_gguf_loader.py) | Idempotent patch for `ComfyUI-GGUF-Loader` (`qwen_image21` + Gemma-4 RMSNorm fix for LTX-2.5) |

### Quick Backend Bootstrap

```powershell
# 1. Scaffold D:\AI, install launchers, hf_xet venv, ComfyUI + custom nodes, and register logon tasks
powershell -ExecutionPolicy Bypass -File .\backend\install-backend.ps1 -AiRoot D:\AI -RegisterTasks

# 2. Place llama-swap.exe, llama-server.exe (CUDA), sd-server.exe (CUDA), and ffmpeg.exe into D:\AI\bin\
#    (exact download links are printed by install-backend.ps1 and listed in docs/BACKEND_SETUP.md)

# 3. Download desired model packs (or use VramDeck's built-in Models -> Hugging Face tab)
D:\AI\venv\Scripts\python.exe D:\AI\download_models.py --pack qwen-image --pack ltx25
```

See **[`docs/BACKEND_SETUP.md`](docs/BACKEND_SETUP.md)** for full instructions, binary links, and hardware sizing tips.

---

## Configuration

All local paths are centralized in [`lib/services/local_ai_paths.dart`](lib/services/local_ai_paths.dart):

| Variable / Default | Purpose |
| --- | --- |
| `VRAMDECK_AI_ROOT` (or `LOCAL_AI_ROOT`, default `D:\AI` on Windows) | Root folder containing `llama-swap-config.yaml`, `models/`, `ComfyUI/`, `outputs/`, `venv/`, and `bin/ffmpeg/` |
| `USERPROFILE` / `APPDATA` | Automatically resolves `pi`, `Mistral Vibe`, and `Goose` harness config paths for the current OS user |
| `http://127.0.0.1:8080` | Default `llama-swap` endpoint |
| `http://127.0.0.1:8188` | Default `ComfyUI` endpoint |

---

## Building & Testing (Windows)

**Prerequisites:** Flutter SDK (`>= 3.24`, Dart `>= 3.5`) with Windows Desktop enabled and Visual Studio Build Tools (C++ desktop workload).

```powershell
flutter pub get
flutter analyze
flutter test
flutter build windows --release
```

The compiled executable is output to `build\windows\x64\runner\Release\vramdeck.exe`.

---

## License

Licensed under the **MIT + NO CLAUDE License (MITNC-1.0)** (`SPDX-License-Identifier: LicenseRef-MITNC-1.0`).
See [`LICENSE`](LICENSE) for full terms.
