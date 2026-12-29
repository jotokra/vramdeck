# VramDeck Backend Installation & Setup Guide (Windows)

VramDeck is a **detached control plane** — it attaches to locally running **`llama-swap` (`:8080`)** and **`ComfyUI` (`:8188`)** servers over HTTP/SSE/WebSocket without ever killing them when you close the UI.

This guide walks through installing the complete local AI backend stack so **every tab in VramDeck** (`Monitor`, `Models`, `Quick Studio Chat / Image / Video`, `Gallery`, and `Harness Sync`) works out of the box.

---

## 1. Recommended Hardware & Prerequisites

- **OS:** Windows 10/11 64-bit
- **GPU:** NVIDIA RTX GPU with up-to-date Game Ready / Studio drivers (`nvml.dll` is included with the driver; 16 GB VRAM recommended for the reference MoE + LTX-2.5 / Wan 2.2 models, 8–12 GB works with smaller GGUF models)
- **System RAM & Pagefile:** 32–64 GB DDR4/DDR5 RAM. If you run large CPU-offloaded MoE models (~50 GB), leave Windows `C:\pagefile.sys` **System Managed** (avoid capping it at 4 GB) so Windows can safely absorb commit peaks.
- **Tools on PATH:**
  - [Git for Windows](https://git-scm.com/download/win)
  - [uv (Python package/venv manager)](https://docs.astral.sh/uv/getting-started/installation/) — `powershell -ExecutionPolicy ByPass -c "irm https://astral.sh/uv/install.ps1 | iex"`

---

## 2. Target Directory Layout (`VRAMDECK_AI_ROOT`)

By default VramDeck looks for all backend tools, models, and logs under **`D:\AI`**. To use another drive or folder, set the user environment variable **`VRAMDECK_AI_ROOT`** (e.g., `E:\AI`) before launching the scripts and VramDeck.

```text
D:\AI\                                 # $env:VRAMDECK_AI_ROOT (default)
├── launch-hidden.vbs                  # Windowless WSH launcher (from backend/)
├── start-llama-swap-bg.ps1            # Detached llama-swap launcher (from backend/)
├── start-comfyui-bg.ps1               # Detached ComfyUI launcher (from backend/)
├── llama-swap-config.yaml             # Hot-reloaded preset config (from backend/llama-swap-config.example.yaml)
├── download_models.py                 # Optional hf_xet model pack downloader
├── bin\
│   ├── llama-swap\llama-swap.exe      # llama-swap proxy server (:8080)
│   ├── llama-cpp\
│   │   ├── llama-server.exe           # llama.cpp CUDA build + DLLs
│   │   └── mistralai-NemoChonk.jinja  # Chat/reasoning template for uncensored Mistral-5 presets
│   ├── sd-cpp\sd-server.exe           # stable-diffusion.cpp CUDA server (Fast Image API)
│   └── ffmpeg\bin\
│       ├── ffmpeg.exe                 # Gallery .mp4 thumbnail extraction
│       └── ffprobe.exe                # Gallery .mp4 embedded prompt inspection
├── venv\Scripts\python.exe            # Dedicated HF downloader venv (huggingface_hub + hf-xet)
├── logs\
│   ├── llama-swap.log / .err.log
│   └── comfyui.log / .err.log         # Tailed live by VramDeck Monitor tab
├── models\
│   ├── llama_cache\
│   ├── huggingface\
│   ├── mistral-5-nano\                # LLM GGUF weights
│   └── mistral-5-nano-unbound\        # Abliterated Mistral-5-Nano Unbound GGUF weights
├── outputs\                           # Quick Studio sd-server image outputs
└── ComfyUI\                           # ComfyUI + .venv + custom_nodes + models + output
    ├── .venv\Scripts\python.exe
    ├── custom_nodes\
    ├── models\{unet,text_encoders,vae,loras,latent_upscale_models}\
    └── output\                        # Scanned automatically by VramDeck Gallery
```

---

## 3. Automated Bootstrap (`backend/install-backend.ps1`)

Run the included bootstrap script from the root of this repository to create the folder layout, copy the detached launchers & starter YAML config, create the `hf_xet` downloader venv, install **ComfyUI + CUDA PyTorch + Triton + SageAttention + all required custom nodes**, apply the `ComfyUI-GGUF-Loader` compatibility patch, and optionally register Windows Logon Scheduled Tasks:

```powershell
powershell -ExecutionPolicy Bypass -File .\backend\install-backend.ps1 -AiRoot D:\AI -RegisterTasks
```

Useful flags:
- `-AiRoot E:\AI` — install to a custom drive/path (also set `$env:VRAMDECK_AI_ROOT = "E:\AI"`).
- `-SkipComfyUI` — only scaffold folders, launchers, YAML config, and the HF downloader venv (if you only want `llama-swap` LLM management).
- `-CudaIndex https://download.pytorch.org/whl/cu128` — override the PyTorch CUDA wheel index URL if needed.
- `-RegisterTasks` — registers `LocalAI-LlamaSwap` and `LocalAI-ComfyUI` Windows Logon Scheduled Tasks so both servers auto-start silently with **zero models preloaded**.

---

## 4. Download Portable Binaries

GitHub releases are **not** committed to this repository. Download the official Windows x64 CUDA builds below and extract them into `$AiRoot\bin\`:

| Component | Official Release Source | Required Path |
| --- | --- | --- |
| **llama-swap** (`>= v286`) | [mostlygeek/llama-swap releases](https://github.com/mostlygeek/llama-swap/releases) | `D:\AI\bin\llama-swap\llama-swap.exe` |
| **llama.cpp** (Windows CUDA x64 + cudart DLLs) | [ggml-org/llama.cpp releases](https://github.com/ggml-org/llama.cpp/releases) | `D:\AI\bin\llama-cpp\llama-server.exe` (+ accompanying `.dll` files) |
| **NemoChonk Jinja Template** *(optional, for uncensored Mistral presets)* | [`models/templates/mistralai-NemoChonk.jinja`](https://github.com/ggml-org/llama.cpp/tree/master/models/templates) | `D:\AI\bin\llama-cpp\mistralai-NemoChonk.jinja` |
| **stable-diffusion.cpp** (Windows CUDA x64) | [leejet/stable-diffusion.cpp releases](https://github.com/leejet/stable-diffusion.cpp/releases) | `D:\AI\bin\sd-cpp\sd-server.exe` (+ accompanying `.dll` files) |
| **FFmpeg + FFprobe** *(essentials build)* | [gyan.dev FFmpeg Builds](https://www.gyan.dev/ffmpeg/builds/) | `D:\AI\bin\ffmpeg\bin\ffmpeg.exe` & `ffprobe.exe` |

> **Tip:** Re-run `.\backend\install-backend.ps1 -SkipComfyUI -SkipHfVenv` any time to run the built-in **Portable Binary Checklist** and verify every expected `.exe` path.

---

## 5. ComfyUI Custom Nodes & Required Patch

`backend/install-backend.ps1` installs ComfyUI and these custom nodes automatically:

| Custom Node | Upstream Repository | Used By |
| --- | --- | --- |
| `ComfyUI-GGUF-Loader` | [ChrisColeTech/ComfyUI-GGUF-Loader](https://github.com/ChrisColeTech/ComfyUI-GGUF-Loader) | `UnetLoaderGGUF`, `CLIPLoaderGGUF` (Qwen-Image 2.1, LTX-2.5, Wan 2.2) |
| `ComfyUI-LTXVideo` | [Lightricks/ComfyUI-LTXVideo](https://github.com/Lightricks/ComfyUI-LTXVideo) | `LTXV25ImgToVideo`, `LTXV25KSampler`, `LTXVAddGuide`, `LTXV25CropVideoGuide` |
| `ComfyUI-WanVideoWrapper` | [kijai/ComfyUI-WanVideoWrapper](https://github.com/kijai/ComfyUI-WanVideoWrapper) | Wan 2.2 I2V helpers |
| `ComfyUI-VideoHelperSuite` | [Kosinkadink/ComfyUI-VideoHelperSuite](https://github.com/Kosinkadink/ComfyUI-VideoHelperSuite) | Video export utilities |
| `ComfyUI-KJNodes` | [kijai/ComfyUI-KJNodes](https://github.com/kijai/ComfyUI-KJNodes) | Utility nodes |
| `cg-use-everywhere` | [chrisgoringe/cg-use-everywhere](https://github.com/chrisgoringe/cg-use-everywhere) | Workflow routing |
| `Nvidia_RTX_Nodes_ComfyUI` | [Comfy-Org/Nvidia_RTX_Nodes_ComfyUI](https://github.com/Comfy-Org/Nvidia_RTX_Nodes_ComfyUI) | RTX optimizations |

### Important: `ComfyUI-GGUF-Loader` Compatibility Patch

`backend/patch_comfyui_gguf_loader.py` (automatically executed by `install-backend.ps1`) applies two targeted fixes to `ComfyUI\custom_nodes\ComfyUI-GGUF-Loader\loader.py` (creating a `.vramdeck.bak` backup first):
1. Adds `"qwen_image21"` to `IMG_ARCH_LIST` so Qwen-Image 2.1 Omni GGUF weights load properly.
2. Guards `gemma3_norm_corrections(sd)` behind `if arch == "gemma3":` so **Gemma-4** text encoders used by **LTX-2.5** do not have `-1.0` subtracted from their RMSNorm weights (which otherwise corrupts text conditioning and causes LTX-2.5 to ignore prompts).

If you update `ComfyUI-GGUF-Loader` later via `git pull`, re-run:
```powershell
D:\AI\ComfyUI\.venv\Scripts\python.exe .\backend\patch_comfyui_gguf_loader.py --ai-root D:\AI
```

---

## 6. Downloading Models

You can download models either **inside VramDeck** (**Models → Hugging Face Search & `hf_xet` Downloader**) or from the command line using `backend/download_models.py` with the `hf_xet` venv:

```powershell
# Pick only the packs you want:
D:\AI\venv\Scripts\python.exe D:\AI\download_models.py --pack qwen-image
D:\AI\venv\Scripts\python.exe D:\AI\download_models.py --pack ltx25
D:\AI\venv\Scripts\python.exe D:\AI\download_models.py --pack flux --pack wan22
D:\AI\venv\Scripts\python.exe D:\AI\download_models.py --pack llm
D:\AI\venv\Scripts\python.exe D:\AI\download_models.py --pack llm-uncensored

# Or download all image/video packs at once:
D:\AI\venv\Scripts\python.exe D:\AI\download_models.py --pack media
```

| Pack | Models Included | Approximate Size | Hardware Notes |
| --- | --- | --- | --- |
| `flux` | FLUX-3-Image-Klein Q8_0 + Qwen3-VL-4B TE + VAE | ~11 GiB | Fast API image gen (~9s) via `sd-server` |
| `qwen-image` | Qwen-Image 2.1 Omni v0.2 Q6_K + 4-step Turbo LoRA + TE + mmproj + VAE | ~24 GiB | 4-step T2I & I2I (~5s warm) in ComfyUI |
| `ltx25` | LTX-2.5 Uncensored v1.1 Q4_K_M + Gemma-4 12B Q6_K + Video/Audio VAEs + 2× Upscaler | ~23 GiB | Multi-scene T2V/I2V + synchronized audio |
| `wan22` | Wan 2.2 I2V A14B LightX2V 4-Step (High + Low Noise Q4_K_M) + UMT5-XXL FP8 + VAE | ~26 GiB | Keep `<= 1280×768` & `<= 73–97` frames on 16 GB VRAM |
| `llm` | NemoChonk-Nano-95B-A7B-Preview UD-Q4_K_XL + MTP Q8_0 | ~53 GiB | Requires 16 GB VRAM + 64 GB RAM (`--moe-cache-fit`) |
| `llm-uncensored` | `nokeepai/Mistral-5-Nano-95B-A7B-Unbound-GGUF` (`MXFP4_MOE`, 2 shards) | ~50 GiB | Requires 16 GB VRAM + 64 GB RAM (benchmark-verified abliteration) |

> **Using Different / Smaller LLMs?** Download any `.gguf` via VramDeck's **Models** tab, click **New Preset** in the visual `llama-swap-config.yaml` editor, and make sure `--metrics` is enabled so VramDeck's live `tok/s` and KV-cache gauges work.

---

## 7. Starting the Detached Servers & Launching VramDeck

Start both detached servers silently (zero console windows, zero preloaded models):

```powershell
wscript.exe "D:\AI\launch-hidden.vbs" "D:\AI\start-llama-swap-bg.ps1"
wscript.exe "D:\AI\launch-hidden.vbs" "D:\AI\start-comfyui-bg.ps1"
```

Verify both endpoints respond:
- `http://127.0.0.1:8080/v1/models` (`llama-swap`)
- `http://127.0.0.1:8188/api/system_stats` (`ComfyUI`)

Then launch **`vramdeck.exe`** (or click **Start** on either backend card inside **VramDeck → Models**).

---

## 8. Optional: Agent Harness Sync (`pi`, `Mistral Vibe`, `Goose`)

If you use local coding agents alongside VramDeck, click **Sync to pi, Mistral Vibe & Goose** in **VramDeck → Models** to automatically push your active `llama-swap` LLM presets (with a diff preview + timestamped `.bak` backup) into:
- **pi:** `%USERPROFILE%\.pi\agent\models.json`
- **Mistral Vibe:** `%USERPROFILE%\.vibe\config.toml`
- **Block Goose:** `%APPDATA%\Block\goose\config\custom_providers\custom_llama_swap.json`

---

## 9. Troubleshooting

- **ComfyUI execution errors / OOMs:** Open **VramDeck → Monitor → Unified Live Logs** (or click **View Logs** in the red error banner). VramDeck tails both `D:\AI\logs\comfyui.log` and `D:\AI\logs\comfyui.err.log` alongside live WebSocket `execution_error` tracebacks.
- **Large 95B MoE LLMs take ~1m 45s to load:** VramDeck shows live loading progress, elapsed time, and `llama-server` stage text in the top header strip, Models tab, Monitor tab, and Studio Chat tab.
- **Low Windows commit / pagefile alert after video runs:** Click **Free ComfyUI RAM** or **Restart ComfyUI** right inside the alert banner on the Monitor tab to release Python/PyTorch host memory held after large video generations.
