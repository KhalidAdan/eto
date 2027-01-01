# The paperboy: prints the morning edition and carries it to the newsstand.
#
# Runs from Task Scheduler ("eto-morning-edition") daily at 5:30 with hourly
# retries until 11:30, plus at logon so a missed morning (overnight update
# reboot, machine asleep) catches up as soon as someone is back at the desk.
# Safe to fire any number of times: if today's edition already reached the
# newsstand it exits immediately, one that printed but never got there is
# picked up from that point, and every pipeline stage resumes from the
# journal, so a retry only redoes the work that failed.
#
# Logs: logs\paperboy-YYYY-MM-DD.log and, for the model server,
# logs\ollama-YYYY-MM-DD-HHmmss.log (gitignored).

$repo = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $repo
$today = Get-Date -Format yyyy-MM-dd
New-Item -ItemType Directory -Force (Join-Path $repo "logs") | Out-Null
$log = Join-Path $repo "logs\paperboy-$today.log"
function Write-Log($m) { "$(Get-Date -Format HH:mm:ss) $m" | Add-Content $log }

# Published means the edition is in what was pushed, not just on this disk. On
# 2027-01-01 the page build failed after the edition was written, and every
# retry saw the file and stopped.
& cmd /c "git cat-file -e origin/main:archive/$today.md 2>nul"
if ($LASTEXITCODE -eq 0) {
    Write-Log "edition already published; nothing to do"
    exit 0
}
$printed = Test-Path (Join-Path $repo "archive\$today.md")

# The logon trigger fires whenever someone signs in; before 5:30 that would
# print the morning edition on last night's news.
if ((Get-Date).TimeOfDay -lt [TimeSpan]"05:30") {
    Write-Log "before 5:30; too early to print the morning edition"
    exit 0
}

$free = (Get-PSDrive C, E -ErrorAction SilentlyContinue | ForEach-Object { "$($_.Name): $([int]($_.Free / 1MB)) MB" }) -join ", "
Write-Log "=== paperboy run starting (free: $free)"

# Scratch files stay on the paper's own drive. C: runs full, and npm stops
# when it can't write its log there: the 2027-01-01 edition.
$scratch = Join-Path $repo "logs\tmp"
New-Item -ItemType Directory -Force $scratch | Out-Null
$env:TEMP = $scratch
$env:TMP = $scratch
$env:npm_config_cache = Join-Path $repo "logs\npm-cache"

# The press needs its model server (models live on E:, NORTH-STAR section 10),
# and it needs that server on the GPU. On the CPU it judges ~0.4 pairs/s
# instead of ~10 and can't finish inside the task's 2-hour limit: the
# 2026-12-26 and 2026-12-27 missed editions. Ollama had been caught mid-update
# with its CUDA files not yet copied, fell back to the CPU, and every retry
# found it "already up".
#
# The paper runs its own server, on the port eto.toml names, and leaves the
# Ollama app's alone. Its settings:
# - one model at a time. The two together don't fit in 8 GB, and when Ollama
#   misreads the free memory it loads both anyway: the 5:59 crash on 2027-01-01.
# - no prompt cache. It took up to 8 GB of RAM, and listing it after every
#   answer wrote 600 MB of log a day onto C:.
# - no pruning, because the app shares the models folder.
$env:OLLAMA_MODELS = "E:\ollama\models"
$env:OLLAMA_MAX_LOADED_MODELS = "1"
$env:LLAMA_ARG_CACHE_RAM = "0"
$env:OLLAMA_NOPRUNE = "1"
function Read-Setting($pattern, $default) {
    $found = Select-String -Path (Join-Path $repo "eto.toml") -Pattern $pattern | Select-Object -First 1
    if ($found) { return $found.Matches[0].Groups[1].Value }
    return $default
}
$ollamaPort = [int](Read-Setting '^\s*ollama_url\s*=\s*"[^"]*:(\d+)' 11434)
$judge = Read-Setting '^\s*match\s*=\s*"([^"]+)"' "qwen3:4b-instruct"
$env:OLLAMA_HOST = "127.0.0.1:$ollamaPort"
$ollamaUrl = "http://$env:OLLAMA_HOST"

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

function Start-Ollama {
    Write-Log "starting ollama serve on port $ollamaPort"
    $serverLog = Join-Path $repo "logs\ollama-$(Get-Date -Format yyyy-MM-dd-HHmmss)"
    Start-Process -WindowStyle Hidden "$env:LOCALAPPDATA\Programs\Ollama\ollama.exe" -ArgumentList "serve" `
        -RedirectStandardError "$serverLog.log" -RedirectStandardOutput "$serverLog.out.log"
    Wait-Ollama 60 | Out-Null
    Get-ChildItem (Join-Path $repo "logs") -Filter "ollama-*.log" |
        Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-7) } |
        Remove-Item -Force -ErrorAction SilentlyContinue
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

# npm is invoked via cmd /c on purpose: PowerShell resolves bare `npm` to
# the npm.ps1 shim, which mangles arguments in scheduled, non-interactive
# sessions ("Unknown command: pm" — the 2026-07-27 missed edition). cmd
# resolves npm.cmd, which is reliable everywhere.
function Invoke-Npm($npmArgs) {
    & cmd /c "npm $npmArgs >> `"$log`" 2>&1"
    return $LASTEXITCODE
}

if ($printed) {
    Write-Log "today's edition is printed but never reached the newsstand; picking up from there"
} else {
    # A server left over from a run that was cut off may be in any state.
    Wait-OllamaUpdate
    Stop-Ollama
    Start-Ollama
    if (-not (Test-OllamaOnGpu)) {
        Write-Log "$judge is not on the GPU; restarting ollama"
        Stop-Ollama
        Start-Ollama
        if (-not (Test-OllamaOnGpu)) { Write-Log "PRESS FAILED: $judge still not on the GPU"; Stop-Ollama; exit 1 }
    }
    Write-Log "$judge is on the GPU"

    Write-Log "running the press (npm run dev)"
    $pressed = Invoke-Npm "run dev"
    Stop-Ollama
    if ($pressed -ne 0) { Write-Log "PRESS FAILED"; exit 1 }
}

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
