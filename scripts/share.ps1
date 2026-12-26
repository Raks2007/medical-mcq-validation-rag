# Open a temporary public link to the running app. Ctrl+C closes the link.
#   powershell -ExecutionPolicy Bypass -File scripts\share.ps1 [-Port 8000]
# Start the app first with scripts\start.ps1. The address changes every time.
param([int]$Port = 8000)
$ErrorActionPreference = 'Stop'
$app = "http://127.0.0.1:$Port"

function Get-Status([string]$Path, [hashtable]$Headers = @{}) {
    try { return [int](Invoke-WebRequest "$app$Path" -Headers $Headers -UseBasicParsing -TimeoutSec 10).StatusCode }
    catch { if ($_.Exception.Response) { return [int]$_.Exception.Response.StatusCode } else { return 0 } }
}
function Stop-WithMessage([string]$Text) { Write-Host $Text -ForegroundColor Red; exit 1 }

$cloudflared = (Get-Command cloudflared -ErrorAction SilentlyContinue).Source
if (-not $cloudflared) { $cloudflared = Join-Path ${env:ProgramFiles(x86)} 'cloudflared\cloudflared.exe' }
if (-not (Test-Path $cloudflared)) { Stop-WithMessage 'cloudflared is not installed. Run: winget install Cloudflare.cloudflared' }

if ((Get-Status '/health') -ne 200) { Stop-WithMessage "The app is not running on port $Port. Start it first with scripts\start.ps1." }
# A visitor must not see the internal pages. Versions without the protection show them.
$visitor = @{ 'CF-Connecting-IP' = '203.0.113.9'; 'X-Forwarded-Proto' = 'https' }
foreach ($page in '/docs', '/db-health') {
    if ((Get-Status $page $visitor) -ne 404) {
        Stop-WithMessage 'No link was opened: the running app is an old version without the internet protection. Press Ctrl+C in its window, start it again, and then run this command again.'
    }
}

$log = Join-Path $env:TEMP "mcq-link-$PID.log"
$arguments = 'tunnel', '--no-autoupdate', '--url', $app
$tunnel = Start-Process $cloudflared -ArgumentList $arguments -NoNewWindow -PassThru -RedirectStandardError $log
try {
    Write-Host 'Opening the link. This can take half a minute...'
    $url = $null
    $deadline = (Get-Date).AddSeconds(60)
    while (-not $url) {
        Start-Sleep 1
        $text = [string](Get-Content $log -Raw -ErrorAction SilentlyContinue)
        if ($text -match 'Registered tunnel connection' -and $text -match 'https://[a-z0-9-]+\.trycloudflare\.com') { $url = $Matches[0] }
        elseif ($tunnel.HasExited -or (Get-Date) -gt $deadline) {
            Write-Host ($text -split "`n" | Select-Object -Last 5 | Out-String)
            Stop-WithMessage 'The link could not be opened. The reason is above.'
        }
    }
    # Windows remembers a failed lookup for minutes, so show the address only once it exists.
    # Asking another server leaves the memory of this computer alone.
    $name = ([uri]$url).Host
    for ($i = 0; $i -lt 20; $i++) {
        if (Resolve-DnsName $name -Type A -Server 1.1.1.1 -DnsOnly -ErrorAction SilentlyContinue) { break }
        Start-Sleep 1
    }
    Start-Sleep 3
    Write-Host "`nPublic link: $url" -ForegroundColor Green
    Write-Host 'Anyone with the link sees the sign-in page. Only people with an account get in.'
    Write-Host 'It works while this window, the app and the computer stay on. Ctrl+C closes it.'
    $missed = 0
    while (-not $tunnel.HasExited) {
        Start-Sleep 5
        # Another program could take over the port, so no link without the app.
        if ((Get-Status '/health') -eq 200) { $missed = 0 } else { $missed++ }
        if ($missed -ge 3) { Stop-WithMessage 'The app stopped, so the link was closed.' }
    }
    Stop-WithMessage 'The link was closed by cloudflared.'
} finally {
    if (-not $tunnel.HasExited) { Stop-Process -Id $tunnel.Id -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Milliseconds 300
    Remove-Item $log -ErrorAction SilentlyContinue
}
