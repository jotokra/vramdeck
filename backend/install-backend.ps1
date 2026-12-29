<#
.SYNOPSIS
    Bootstraps the detached Windows backend stack for VramDeck:
    directory structure, hidden launchers, Hugging Face hf_xet venv,
    ComfyUI + CUDA PyTorch + Triton + SageAttention + custom nodes,
    compatibility patches, and optional Windows Logon Scheduled Tasks.
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\backend\install-backend.ps1 -AiRoot D:\AI -RegisterTasks
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\backend\install-backend.ps1 -AiRoot D:\AI -SkipComfyUI
#>
param(
    [string]$AiRoot = $(if ($env:VRAMDECK_AI_ROOT) { $env:VRAMDECK_AI_ROOT } elseif ($env:LOCAL_AI_ROOT) { $env:LOCAL_AI_ROOT } else { "D:\AI" }),
    [string]$CudaIndex = "https://download.pytorch.org/whl/cu128",
    [switch]$SkipComfyUI,
    [switch]$SkipHfVenv,
    [switch]$RegisterTasks
)

$ErrorActionPreference = "Stop"
$scriptDir = $PSScriptRoot

function Resolve-Tool([string]$name, [string[]]$extraCandidates) {
    $cmd = Get-Command $name -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    foreach ($c in $extraCandidates) {
        if (Test-Path $c) { return $c }
    }
    return $null
}

$git = Resolve-Tool "git" @(
    (Join-Path $AiRoot "bin\git\cmd\git.exe"),
    "C:\Program Files\Git\cmd\git.exe"
)
$uv = Resolve-Tool "uv" @(
    "$env:USERPROFILE\.local\bin\uv.exe",
    "$env:LOCALAPPDATA\Programs\uv\uv.exe"
)

Write-Host "=== VramDeck Backend Bootstrap ($AiRoot) ===" -ForegroundColor Cyan

# 1. Directory scaffold
$dirs = @(
    $AiRoot,
    (Join-Path $AiRoot "bin\llama-swap"),
    (Join-Path $AiRoot "bin\llama-cpp"),
    (Join-Path $AiRoot "bin\sd-cpp"),
    (Join-Path $AiRoot "bin\ffmpeg\bin"),
    (Join-Path $AiRoot "logs"),
    (Join-Path $AiRoot "downloads"),
    (Join-Path $AiRoot "outputs"),
    (Join-Path $AiRoot "models\llama_cache"),
    (Join-Path $AiRoot "models\huggingface"),
    (Join-Path $AiRoot "ComfyUI\models\unet"),
    (Join-Path $AiRoot "ComfyUI\models\text_encoders"),
    (Join-Path $AiRoot "ComfyUI\models\vae"),
    (Join-Path $AiRoot "ComfyUI\models\loras"),
    (Join-Path $AiRoot "ComfyUI\models\latent_upscale_models"),
    (Join-Path $AiRoot "ComfyUI\user\default\workflows")
)
foreach ($d in $dirs) {
    New-Item -ItemType Directory -Force -Path $d | Out-Null
}

# 2. Install detached launchers & starter YAML config (non-destructive)
Copy-Item -Force (Join-Path $scriptDir "launch-hidden.vbs") (Join-Path $AiRoot "launch-hidden.vbs")
Copy-Item -Force (Join-Path $scriptDir "start-llama-swap-bg.ps1") (Join-Path $AiRoot "start-llama-swap-bg.ps1")
Copy-Item -Force (Join-Path $scriptDir "start-comfyui-bg.ps1") (Join-Path $AiRoot "start-comfyui-bg.ps1")
Copy-Item -Force (Join-Path $scriptDir "download_models.py") (Join-Path $AiRoot "download_models.py")

$targetYaml = Join-Path $AiRoot "llama-swap-config.yaml"
if (-not (Test-Path $targetYaml)) {
    $yamlText = Get-Content -Raw (Join-Path $scriptDir "llama-swap-config.example.yaml")
    $normalizedRoot = $AiRoot.TrimEnd("\")
    if ($normalizedRoot -ne "D:\AI") {
        $yamlText = $yamlText.Replace("D:\AI", $normalizedRoot)
    }
    Set-Content -Path $targetYaml -Value $yamlText -Encoding UTF8
    Write-Host "Created starter config: $targetYaml" -ForegroundColor Green
} else {
    Write-Host "Keeping existing config: $targetYaml" -ForegroundColor Yellow
}

# 3. Dedicated Python venv for VramDeck's built-in Hugging Face hf_xet downloader
if (-not $SkipHfVenv) {
    if (-not $uv) {
        Write-Warning "uv was not found on PATH. Install uv (https://docs.astral.sh/uv/) or create $AiRoot\venv manually with: pip install huggingface_hub hf-xet"
    } else {
        $env:UV_CACHE_DIR = Join-Path $AiRoot "models\uv_cache"
        $env:UV_LINK_MODE = "copy"
        $hfVenv = Join-Path $AiRoot "venv"
        $hfPy = Join-Path $hfVenv "Scripts\python.exe"
        if (-not (Test-Path $hfPy)) {
            Write-Host "=== Creating Hugging Face hf_xet Python 3.12 venv ===" -ForegroundColor Cyan
            & $uv venv --python 3.12 $hfVenv
        }
        & $uv pip install --python $hfPy huggingface_hub hf-xet
    }
}

# 4. ComfyUI + PyTorch CUDA + Triton + SageAttention + Required Custom Nodes
if (-not $SkipComfyUI) {
    if (-not $git) { throw "git is required to clone ComfyUI and custom nodes." }
    if (-not $uv)  { throw "uv is required to create the ComfyUI Python 3.12 environment (https://docs.astral.sh/uv/)." }

    $env:UV_CACHE_DIR = Join-Path $AiRoot "models\uv_cache"
    $env:UV_LINK_MODE = "copy"

    $comfyDir = Join-Path $AiRoot "ComfyUI"
    if (-not (Test-Path (Join-Path $comfyDir ".git"))) {
        Write-Host "=== Cloning ComfyUI ===" -ForegroundColor Cyan
        & $git clone --depth 1 "https://github.com/comfyanonymous/ComfyUI.git" $comfyDir
    }

    $comfyVenv = Join-Path $comfyDir ".venv"
    $comfyPy = Join-Path $comfyVenv "Scripts\python.exe"
    if (-not (Test-Path $comfyPy)) {
        Write-Host "=== Creating ComfyUI Python 3.12 venv ===" -ForegroundColor Cyan
        & $uv venv --python 3.12 $comfyVenv
    }

    Write-Host "=== Installing PyTorch CUDA ($CudaIndex) & ComfyUI requirements ===" -ForegroundColor Cyan
    & $uv pip install --python $comfyPy torch torchvision torchaudio --index-url $CudaIndex
    & $uv pip install --python $comfyPy -r (Join-Path $comfyDir "requirements.txt")
    & $uv pip install --python $comfyPy triton-windows

    $torchVer = (& $comfyPy -c "import torch; print(torch.__version__)").Trim()
    Write-Host "Detected PyTorch: $torchVer" -ForegroundColor Green
    if ($torchVer -match "^2\.9\.") {
        $saUrl = "https://github.com/woct0rdho/SageAttention/releases/download/v2.2.0-windows.post6/sageattention-2.2.0%2Bcu128torch2.9.1.post6-cp310-abi3-win_amd64.whl"
    } else {
        $saUrl = "https://github.com/woct0rdho/SageAttention/releases/download/v2.2.0-windows.post6/sageattention-2.2.0%2Bcu128torch2.10.0andhigher.post6-cp310-abi3-win_amd64.whl"
    }
    Write-Host "=== Installing SageAttention Windows wheel ===" -ForegroundColor Cyan
    & $uv pip install --python $comfyPy $saUrl

    Write-Host "=== Installing ComfyUI custom nodes ===" -ForegroundColor Cyan
    $nodesDir = Join-Path $comfyDir "custom_nodes"
    $repos = @(
        @{ Name = "ComfyUI-GGUF-Loader";     Url = "https://github.com/ChrisColeTech/ComfyUI-GGUF-Loader.git" },
        @{ Name = "ComfyUI-LTXVideo";        Url = "https://github.com/Lightricks/ComfyUI-LTXVideo.git" },
        @{ Name = "ComfyUI-WanVideoWrapper"; Url = "https://github.com/kijai/ComfyUI-WanVideoWrapper.git" },
        @{ Name = "ComfyUI-VideoHelperSuite"; Url = "https://github.com/Kosinkadink/ComfyUI-VideoHelperSuite.git" },
        @{ Name = "ComfyUI-KJNodes";         Url = "https://github.com/kijai/ComfyUI-KJNodes.git" },
        @{ Name = "cg-use-everywhere";       Url = "https://github.com/chrisgoringe/cg-use-everywhere.git" },
        @{ Name = "Nvidia_RTX_Nodes_ComfyUI"; Url = "https://github.com/Comfy-Org/Nvidia_RTX_Nodes_ComfyUI.git" }
    )
    foreach ($r in $repos) {
        $dst = Join-Path $nodesDir $r.Name
        if (-not (Test-Path $dst)) {
            Write-Host "Cloning $($r.Name)..."
            & $git clone --depth 1 $r.Url $dst
        }
        $req = Join-Path $dst "requirements.txt"
        if (Test-Path $req) {
            # Filter out torch lines so CUDA PyTorch is never downgraded to CPU wheels
            $filtered = Join-Path $AiRoot ("downloads\req_" + $r.Name + ".txt")
            Get-Content $req | Where-Object { $_ -notmatch "^\s*(torch|torchvision|torchaudio)([=<>!~]|$)" } | Set-Content $filtered
            & $uv pip install --python $comfyPy -r $filtered
        }
    }

    Write-Host "=== Applying ComfyUI-GGUF-Loader compatibility patch (Qwen-Image 2.1 + Gemma-4) ===" -ForegroundColor Cyan
    & $comfyPy (Join-Path $scriptDir "patch_comfyui_gguf_loader.py") --ai-root $AiRoot

    Write-Host "=== Verifying CUDA + Triton + SageAttention ===" -ForegroundColor Cyan
    & $comfyPy -c "import torch, triton, sageattention; print('torch:', torch.__version__, 'cuda:', torch.version.cuda, 'avail:', torch.cuda.is_available(), 'gpu:', torch.cuda.get_device_name(0) if torch.cuda.is_available() else 'none')"
}

# 5. Optional Windows Logon Scheduled Tasks (zero models preloaded at boot)
if ($RegisterTasks) {
    Write-Host "=== Registering Detached Logon Scheduled Tasks ===" -ForegroundColor Cyan
    $vbs = Join-Path $AiRoot "launch-hidden.vbs"
    $tasks = @(
        @{ Name = "LocalAI-LlamaSwap"; Script = (Join-Path $AiRoot "start-llama-swap-bg.ps1") },
        @{ Name = "LocalAI-ComfyUI";   Script = (Join-Path $AiRoot "start-comfyui-bg.ps1") }
    )
    foreach ($t in $tasks) {
        $action = New-ScheduledTaskAction -Execute "wscript.exe" -Argument "`"$vbs`" `"$($t.Script)`""
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Seconds 0)
        Register-ScheduledTask -TaskName $t.Name -Action $action -Trigger $trigger -Settings $settings -Force | Out-Null
        Write-Host "Registered Scheduled Task: $($t.Name)" -ForegroundColor Green
    }
}

# 6. Check required portable binaries and report missing downloads
Write-Host ""
Write-Host "=== Portable Binary Checklist ===" -ForegroundColor Cyan
$checks = @(
    @{ Name = "llama-swap";             Path = (Join-Path $AiRoot "bin\llama-swap\llama-swap.exe"); Url = "https://github.com/mostlygeek/llama-swap/releases" },
    @{ Name = "llama.cpp (CUDA)";       Path = (Join-Path $AiRoot "bin\llama-cpp\llama-server.exe"); Url = "https://github.com/ggml-org/llama.cpp/releases" },
    @{ Name = "stable-diffusion.cpp";   Path = (Join-Path $AiRoot "bin\sd-cpp\sd-server.exe");      Url = "https://github.com/leejet/stable-diffusion.cpp/releases" },
    @{ Name = "FFmpeg + FFprobe";       Path = (Join-Path $AiRoot "bin\ffmpeg\bin\ffmpeg.exe");     Url = "https://www.gyan.dev/ffmpeg/builds/ (essentials zip)" }
)
foreach ($c in $checks) {
    if (Test-Path $c.Path) {
        Write-Host "  [OK]      $($c.Name) -> $($c.Path)" -ForegroundColor Green
    } else {
        Write-Host "  [MISSING] $($c.Name) -> place at $($c.Path)" -ForegroundColor Yellow
        Write-Host "            Download: $($c.Url)" -ForegroundColor DarkGray
    }
}

Write-Host ""
Write-Host "Next steps: see docs/BACKEND_SETUP.md to download models and start the detached servers." -ForegroundColor Cyan
