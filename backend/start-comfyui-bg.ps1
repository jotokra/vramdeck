<#
.SYNOPSIS
    Starts ComfyUI detached and headless on 127.0.0.1:8188 with a port guard,
    log rotation (stdout + stderr), and zero preloaded models.
.DESCRIPTION
    Resolves the AI root directory from -AiRoot, $env:VRAMDECK_AI_ROOT,
    $env:LOCAL_AI_ROOT, or the folder containing this script (default D:\AI).
#>
param(
    [string]$AiRoot = $(if ($env:VRAMDECK_AI_ROOT) { $env:VRAMDECK_AI_ROOT } elseif ($env:LOCAL_AI_ROOT) { $env:LOCAL_AI_ROOT } elseif ($PSScriptRoot) { $PSScriptRoot } else { "D:\AI" }),
    [int]$Port = 8188,
    [switch]$DisableSageAttention
)

$ErrorActionPreference = "Stop"

# Guard against duplicate instance on the same port
try {
    $tcp = New-Object System.Net.Sockets.TcpClient
    $iar = $tcp.BeginConnect("127.0.0.1", $Port, $null, $null)
    if ($iar.AsyncWaitHandle.WaitOne(250, $false)) {
        $tcp.EndConnect($iar)
        $tcp.Close()
        exit 0
    }
    $tcp.Close()
} catch {}

$logsDir = Join-Path $AiRoot "logs"
New-Item -ItemType Directory -Force -Path $logsDir | Out-Null
$logOut = Join-Path $logsDir "comfyui.log"
$logErr = Join-Path $logsDir "comfyui.err.log"
if (Test-Path $logOut) { Move-Item -Force $logOut (Join-Path $logsDir "comfyui.prev.log") -ErrorAction SilentlyContinue }
if (Test-Path $logErr) { Move-Item -Force $logErr (Join-Path $logsDir "comfyui.prev.err.log") -ErrorAction SilentlyContinue }

$extraPaths = @(
    (Join-Path $AiRoot "bin\git\cmd"),
    (Join-Path $AiRoot "bin\ffmpeg\bin"),
    (Join-Path $AiRoot "bin\sd-cpp")
)
foreach ($p in $extraPaths) {
    if ((Test-Path $p) -and ($env:PATH -notlike "*$p*")) {
        $env:PATH = "$p;$env:PATH"
    }
}

$env:HF_HOME = Join-Path $AiRoot "models\huggingface"
$env:HF_XET_HIGH_PERFORMANCE = "1"
$env:PYTHONUTF8 = "1"
$env:TRITON_DEFAULT_FP_FUSION = "1"

$comfyDir = Join-Path $AiRoot "ComfyUI"
$pythonExe = Join-Path $comfyDir ".venv\Scripts\python.exe"
$mainPy = Join-Path $comfyDir "main.py"

if (-not (Test-Path $pythonExe)) {
    throw "ComfyUI Python venv not found at $pythonExe. Run backend/install-backend.ps1 first."
}

$argsList = @($mainPy, "--listen", "127.0.0.1", "--port", "$Port", "--enable-manager")
if (-not $DisableSageAttention) {
    $argsList += "--use-sage-attention"
}

# Starts headless with ZERO models preloaded and NO browser auto-launch
Start-Process -FilePath $pythonExe `
    -ArgumentList $argsList `
    -WorkingDirectory $comfyDir `
    -WindowStyle Hidden `
    -RedirectStandardOutput $logOut `
    -RedirectStandardError $logErr
