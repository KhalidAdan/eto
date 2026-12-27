# The paperboy: prints the morning edition and carries it to the newsstand.
#
# Runs from Task Scheduler ("eto-morning-edition") daily at 5:30 with hourly
# retries until 11:30, plus at logon so a missed morning (overnight update
# reboot, machine asleep) catches up as soon as someone is back at the desk.
# Safe to fire any number of times: if today's edition already exists it exits
# immediately, and every pipeline stage resumes from the journal, so a retry
# only redoes the work that failed.
#
# Logs: logs\paperboy-YYYY-MM-DD.log (gitignored).

$repo = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $repo
$today = Get-Date -Format yyyy-MM-dd
New-Item -ItemType Directory -Force (Join-Path $repo "logs") | Out-Null
$log = Join-Path $repo "logs\paperboy-$today.log"
function Write-Log($m) { "$(Get-Date -Format HH:mm:ss) $m" | Add-Content $log }

if (Test-Path (Join-Path $repo "archive\$today.md")) {
    Write-Log "edition already published; nothing to do"
    exit 0
}

# The logon trigger fires whenever someone signs in; before 5:30 that would
# print the morning edition on last night's news.
if ((Get-Date).TimeOfDay -lt [TimeSpan]"05:30") {
    Write-Log "before 5:30; too early to print the morning edition"
    exit 0
}

Write-Log "=== paperboy run starting"

# The press needs its model server (models live on E:, NORTH-STAR section 10),
# and it needs that server on the GPU. On the CPU it judges ~0.4 pairs/s
# instead of ~10 and can't finish inside the task's 2-hour limit: the
# 2026-12-26 and 2026-12-27 missed editions. Ollama had been caught mid-update
# with its CUDA files not yet copied, fell back to the CPU, and every retry
# found it "already up".
$env:OLLAMA_MODELS = "E:\ollama\models"
$ollamaPort = 11434
$ollamaUrl = "http://127.0.0.1:$ollamaPort"
$judge = "qwen3:4b-instruct"
$match = Select-String -Path (Join-Path $repo "eto.toml") -Pattern '^\s*match\s*=\s*"([^"]+)"' | Select-Object -First 1
if ($match) { $judge = $match.Matches[0].Groups[1].Value }

function Wait-Ollama($seconds) {
    $until = (Get-Date).AddSeconds($seconds)
    do {
        try { Invoke-RestMethod "$ollamaUrl/api/version" -TimeoutSec 5 | Out-Null; return $true }
        catch { Start-Sleep -Seconds 2 }
    } while ((Get-Date) -lt $until)
    return $false
}

# Ollama updates itself at sign-in, which is also when the logon trigger
# fires. Never start a server while its installer is still copying files.
function Wait-OllamaUpdate {
    if (-not (Get-Process "OllamaSetup*" -ErrorAction SilentlyContinue)) { return }
    Write-Log "ollama is updating itself; waiting for the installer"
    $until = (Get-Date).AddMinutes(15)
    while ((Get-Process "OllamaSetup*" -ErrorAction SilentlyContinue) -and (Get-Date) -lt $until) {
        Start-Sleep -Seconds 5
    }
    Start-Sleep -Seconds 10 # the installer relaunches the app on its way out
}

# The Ollama app keeps its own server running, so let it go first; start one
# here only when there is no app to do it.
function Start-Ollama {
    if ((Get-Process "ollama app" -ErrorAction SilentlyContinue) -and (Wait-Ollama 90)) { return }
    Write-Log "starting ollama serve"
    Start-Process -WindowStyle Hidden "$env:LOCALAPPDATA\Programs\Ollama\ollama.exe" -ArgumentList "serve"
    Wait-Ollama 60 | Out-Null
}

function Stop-Ollama {
    $owner = (Get-NetTCPConnection -LocalPort $ollamaPort -State Listen -ErrorAction SilentlyContinue |
        Select-Object -First 1).OwningProcess
    if (-not $owner) { return }
    $server = Get-Process -Id $owner -ErrorAction SilentlyContinue
    if (-not $server -or $server.ProcessName -ne "ollama") { return }
    $runners = Get-CimInstance Win32_Process -Filter "ParentProcessId=$owner"
    Stop-Process -Id $owner -Force
    $runners | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

# Loads the judge and asks Ollama where it landed. The long timeout is for the
# first load after an Ollama update, when the NVIDIA driver compiles the GPU
# code for this card: minutes, once, and starting over if it is interrupted.
# Better spent here than against the press's own 5-minute limit.
function Test-OllamaOnGpu {
    try {
        $body = @{ model = $judge; prompt = "Say ok."; stream = $false; options = @{ num_predict = 1 } } | ConvertTo-Json
        Invoke-RestMethod "$ollamaUrl/api/generate" -Method Post -Body $body -ContentType "application/json" -TimeoutSec 900 | Out-Null
        $loaded = (Invoke-RestMethod "$ollamaUrl/api/ps" -TimeoutSec 10).models | Where-Object { $_.name -eq $judge }
        return ($null -ne $loaded -and $loaded.size_vram -gt 0)
    } catch {
        Write-Log "model check failed: $($_.Exception.Message)"
        return $false
    }
}

Wait-OllamaUpdate
if (Wait-Ollama 5) { Write-Log "ollama already up" } else { Start-Ollama }
if (-not (Test-OllamaOnGpu)) {
    Write-Log "$judge is not on the GPU; restarting ollama"
    Stop-Ollama
    Start-Ollama
    if (-not (Test-OllamaOnGpu)) { Write-Log "PRESS FAILED: $judge still not on the GPU"; exit 1 }
}
Write-Log "$judge is on the GPU"

# npm is invoked via cmd /c on purpose: PowerShell resolves bare `npm` to
# the npm.ps1 shim, which mangles arguments in scheduled, non-interactive
# sessions ("Unknown command: pm" — the 2026-07-27 missed edition). cmd
# resolves npm.cmd, which is reliable everywhere.
function Invoke-Npm($npmArgs) {
    & cmd /c "npm $npmArgs >> `"$log`" 2>&1"
    return $LASTEXITCODE
}

Write-Log "running the press (npm run dev)"
if ((Invoke-Npm "run dev") -ne 0) { Write-Log "PRESS FAILED"; exit 1 }

Write-Log "rendering the site (npm run render)"
if ((Invoke-Npm "run render") -ne 0) { Write-Log "RENDER FAILED"; exit 1 }

Write-Log "exporting durable journal tables (npm run export)"
Invoke-Npm "run export" | Out-Null

Write-Log "carrying to the newsstand (git push)"
& cmd /c "git add -A >> `"$log`" 2>&1"
& cmd /c "git commit -m `"the $today edition (paperboy)`" >> `"$log`" 2>&1"
& cmd /c "git push origin >> `"$log`" 2>&1"
if ($LASTEXITCODE -ne 0) { Write-Log "PUSH FAILED (exit $LASTEXITCODE)"; exit 1 }

Write-Log "emailing the edition (npm run email)"
if ((Invoke-Npm "run email") -ne 0) { Write-Log "EMAIL FAILED (non-fatal; paper is published)" }

Write-Log "backing up the journal (npm run backup)"
if ((Invoke-Npm "run backup") -ne 0) { Write-Log "BACKUP FAILED (non-fatal)" }

Write-Log "backing up the reader list (npm run backup:readers)"
if ((Invoke-Npm "run backup:readers") -ne 0) { Write-Log "READER BACKUP FAILED (non-fatal)" }

Write-Log "published: archive/$today.md -> eto.news"
exit 0
