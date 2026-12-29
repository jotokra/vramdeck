<#
.SYNOPSIS
    Starts llama-swap detached in the background with a port guard, log rotation,
    and --watch-config hot-reloading.
.DESCRIPTION
    Resolves the AI root directory from -AiRoot, $env:VRAMDECK_AI_ROOT,
    $env:LOCAL_AI_ROOT, or the folder containing this script (default D:\AI).
#>
param(
    [string]$AiRoot = $(if ($env:VRAMDECK_AI_ROOT) { $env:VRAMDECK_AI_ROOT } elseif ($env:LOCAL_AI_ROOT) { $env:LOCAL_AI_ROOT } elseif ($PSScriptRoot) { $PSScriptRoot } else { "D:\AI" }),
    [string]$Listen = "127.0.0.1:8080",
    [string]$Config = ""
)

$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($Config)) {
    $Config = Join-Path $AiRoot "llama-swap-config.yaml"
}

# Guard against duplicate instance on the same port
$parts = $Listen -split ":"
$bindHost = $parts[0]
$bindPort = [int]$parts[1]
try {
    $tcp = New-Object System.Net.Sockets.TcpClient
    $iar = $tcp.BeginConnect($bindHost, $bindPort, $null, $null)
    if ($iar.AsyncWaitHandle.WaitOne(250, $false)) {
        $tcp.EndConnect($iar)
        $tcp.Close()
        exit 0
    }
    $tcp.Close()
} catch {}

$logsDir = Join-Path $AiRoot "logs"
New-Item -ItemType Directory -Force -Path $logsDir | Out-Null
$logOut = Join-Path $logsDir "llama-swap.log"
$logErr = Join-Path $logsDir "llama-swap.err.log"
if (Test-Path $logOut) { Move-Item -Force $logOut (Join-Path $logsDir "llama-swap.prev.log") -ErrorAction SilentlyContinue }
if (Test-Path $logErr) { Move-Item -Force $logErr (Join-Path $logsDir "llama-swap.prev.err.log") -ErrorAction SilentlyContinue }

$env:LLAMA_CACHE = Join-Path $AiRoot "models\llama_cache"
$env:HF_HOME = Join-Path $AiRoot "models\huggingface"
$env:HF_XET_HIGH_PERFORMANCE = "1"

$llamaSwapExe = Join-Path $AiRoot "bin\llama-swap\llama-swap.exe"
if (-not (Test-Path $llamaSwapExe)) {
    throw "llama-swap.exe not found at $llamaSwapExe. See docs/BACKEND_SETUP.md."
}

Start-Process -FilePath $llamaSwapExe `
    -ArgumentList "--config", $Config, "--listen", $Listen, "--watch-config" `
    -WorkingDirectory $AiRoot `
    -WindowStyle Hidden `
    -RedirectStandardOutput $logOut `
    -RedirectStandardError $logErr
