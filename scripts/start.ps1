# Start the website, the API and the background worker. Ctrl+C stops them.
#   powershell -ExecutionPolicy Bypass -File scripts\start.ps1 [-Port 8000] [-Rebuild]
param([int]$Port = 8000, [switch]$Rebuild)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$python = Join-Path $root 'backend\.venv\Scripts\python.exe'
if (-not (Test-Path $python)) { throw 'backend\.venv is missing. See docs/setup.md.' }
if (Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue) {
    throw "Port $Port is already in use. Stop that program or pass -Port."
}

# Build the website if that was never done or its code changed since.
$built = Get-Item (Join-Path $root 'frontend\dist\index.html') -ErrorAction SilentlyContinue
$sources = Get-ChildItem (Join-Path $root 'frontend\src'), (Join-Path $root 'frontend\public'), (Join-Path $root 'frontend\index.html') -Recurse -File -ErrorAction SilentlyContinue
if ($Rebuild -or -not $built -or ($sources | Where-Object LastWriteTime -gt $built.LastWriteTime)) {
    Push-Location (Join-Path $root 'frontend')
    try {
        if (-not (Test-Path 'node_modules')) { npm.cmd ci }
        npm.cmd run build
        if ($LASTEXITCODE -ne 0) { throw 'The website could not be built.' }
    } finally { Pop-Location }
}

$common = @{ FilePath = $python; WorkingDirectory = (Join-Path $root 'backend'); NoNewWindow = $true; PassThru = $true }
$api = Start-Process @common -ArgumentList '-m', 'uvicorn', 'app.main:app', '--host', '127.0.0.1', '--port', $Port
$worker = $null
try {
    Write-Host 'Starting. This can take a minute...'
    $ready = $false
    while (-not $ready -and -not $api.HasExited) {
        try { $ready = (Invoke-WebRequest "http://127.0.0.1:$Port/health" -UseBasicParsing -TimeoutSec 3).StatusCode -eq 200 }
        catch { Start-Sleep 1 }
    }
    if ($ready) { Write-Host "Ready: open http://127.0.0.1:$Port  (Ctrl+C stops everything)" -ForegroundColor Green }
    while (-not $api.HasExited) {
        if (-not $worker -or $worker.HasExited) {
            if ($worker) { Write-Host 'The worker stopped (reason above). Trying again in 30 seconds.'; Start-Sleep 30 }
            $worker = Start-Process @common -ArgumentList '-m', 'app.workers.validation_worker'
        }
        Start-Sleep 2
    }
    throw 'The API stopped. The reason is above.'
} finally {
    # Ctrl+C may already have ended them, so errors are ignored. /T also ends the child process that a virtual environment's python starts.
    foreach ($p in $api, $worker) { if ($p -and -not $p.HasExited) { cmd.exe /c "taskkill /PID $($p.Id) /T /F >nul 2>&1" } }
}
