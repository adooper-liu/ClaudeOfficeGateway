param()

# NOTE: Before starting the service, get a free API key from https://openrouter.ai/keys
#   $env:OPENROUTER_API_KEY = "sk-or-v1-你的OpenRouter密钥"
# Most models in config.yaml are FREE (Gemini 2.5 Flash, Llama 4 Maverick, Mistral Nemo).
# If the service runs under a dedicated user (e.g., gatewayUser), place the above line in
# that user's PowerShell profile (C:\Users\gatewayUser\Documents\WindowsPowerShell\profile.ps1)
# so the variable is set automatically on login.
#
# To switch to a different upstream (DeepSeek / Qwen / Kimi / Ollama), only change:
#   litellm_params.model  and  litellm_params.api_base
# in C:\ClaudeOfficeGateway\litellm\config.yaml — this script stays the same.

$ErrorActionPreference = "Stop"

# ---------------------------------------------------------------
# Root directory — auto-detected from script location so the
# project can be moved to any path without editing configs.
# ---------------------------------------------------------------
$ROOT = $PSScriptRoot

# ---------------------------------------------------------------
# Single-instance guard. Observed in production: a sleep/wake cycle
# (or any other trigger that fires start.ps1 twice in quick succession)
# can race two copies of this script against each other. Both copies
# try to clean up ports 8000/8100/8443 and start their own LiteLLM/
# injector/Nginx — whichever process wins each port bind "sticks",
# so the result can be a split-brain instance: e.g. LiteLLM+injector
# from copy A, but Nginx from copy B, with only ONE of the two
# start.ps1 processes actually tracking (and later cleaning up /
# health-checking) any given component. The other component becomes
# a permanently orphaned, unsupervised process — nothing will ever
# restart it if it hangs, and nothing will ever kill it on shutdown.
# A named mutex makes this impossible: only one start.ps1 may ever
# hold it, so a second invocation exits immediately without touching
# any process or port.
# ---------------------------------------------------------------
$singleInstanceMutex = New-Object System.Threading.Mutex($false, "Global\ClaudeOfficeGateway_start_ps1")
$mutexAcquired = $false
try {
    $mutexAcquired = $singleInstanceMutex.WaitOne(0)
}
catch [System.Threading.AbandonedMutexException] {
    # Previous holder crashed without releasing — we still got ownership.
    $mutexAcquired = $true
}
if (-not $mutexAcquired) {
    "$(Get-Date -Format u) [WARN] Another start.ps1 instance already holds the single-instance mutex — exiting without touching any process or port." |
    Out-File -FilePath "$ROOT\logs\service.log" -Append -Encoding utf8
    Write-Host "Another instance of start.ps1 is already running. Exiting without making changes."
    exit 0
}

# Captured once, before this instance cleans up/starts anything. Used by
# Test-PortOwnedBySelf (see its definition below) to distinguish "a process
# this instance just started" from "a leftover orphan from an earlier run
# that happens to still be squatting the same port" — anything genuinely
# ours necessarily has a StartTime at or after this timestamp.
$script:StartedAt = Get-Date

# ---------------------------------------------------------------
# Ensure Python uses UTF‑8 for all I/O.  LiteLLM (via orjson) expects
# the process environment to be UTF‑8; otherwise the default Windows
# code page may cause `ascii codec can't encode` errors when the payload
# contains non‑ASCII characters.  Setting the two variables below forces
# a UTF‑8 locale for the child Python process, regardless of the system
# locale.
# ---------------------------------------------------------------
$env:PYTHONIOENCODING = "utf-8"
$env:PYTHONUTF8 = "1"
$logFile = "$ROOT\logs\service.log"

# Ensure log directory exists
$logDir = Split-Path $logFile
if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }

# Try to register event source (requires admin, will fail silently for non-admin users)
$hasEventLog = $false
try {
    if (-not (Get-EventLog -LogName Application -Source "ClaudeGateway" -ErrorAction SilentlyContinue)) {
        New-EventLog -LogName Application -Source "ClaudeGateway" -ErrorAction Stop
    }
    $hasEventLog = $true
}
catch {
    # Non-admin user or other issue - just use file logging
    $hasEventLog = $false
}

function Write-SvcLog {
    param([string]$msg, [string]$Severity = "Info")
    "$(Get-Date -Format u) [$Severity] $msg" | Out-File -FilePath $logFile -Append -Encoding utf8
    if ($Severity -eq "Error" -and $hasEventLog) {
        try {
            Write-EventLog -LogName Application -Source "ClaudeGateway" -EntryType Error -EventId 1000 -Message $msg -ErrorAction SilentlyContinue
        }
        catch { }
    }
}

function Ensure-NginxTempDirs {
    param([string]$NginxDir)
    # Nginx (-p $NginxDir) expects <prefix>/temp/* at runtime. Fresh copies / path
    # moves often omit this tree; startup then fails with CreateDirectory()
    # "<prefix>/temp/client_body_temp" failed.
    foreach ($sub in @("client_body_temp", "proxy_temp", "fastcgi_temp", "uwsgi_temp", "scgi_temp")) {
        $dir = Join-Path $NginxDir "temp\$sub"
        if (-not (Test-Path $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
    }
    # Relax permissions so nginx (possibly a different account) can create/modify
    # files under the temp dir. Best-effort — the service account may otherwise
    # lack write access on a fresh machine.
    try {
        & icacls (Join-Path $NginxDir "temp") /grant "Everyone:(OI)(CI)F" /T | Out-Null
    }
    catch {
        # Ignore permission tool failures; best-effort only.
    }
}

# ---------------------------------------------------------------
# litellm.exe is a pip-generated launcher shim that forks a child
# python.exe, which itself forks a grandchild python.exe that is the
# process actually bound to port 8000. Windows does not kill children
# when a parent exits, so stopping only the top-level PID leaves
# orphaned descendants running. This walks the whole descendant tree
# (via WMI parent/child links) and force-kills every PID in it.
# ---------------------------------------------------------------
function Get-ProcessTreeIds {
    param([int]$RootProcessId)
    $ids = [System.Collections.Generic.HashSet[int]]::new()
    if (-not $RootProcessId) { return $ids }
    $queue = [System.Collections.Generic.Queue[int]]::new()
    $queue.Enqueue($RootProcessId)
    while ($queue.Count -gt 0) {
        $procId = $queue.Dequeue()
        if (-not $ids.Add($procId)) { continue }
        Get-CimInstance Win32_Process -Filter "ParentProcessId=$procId" -ErrorAction SilentlyContinue |
        ForEach-Object { $queue.Enqueue([int]$_.ProcessId) }
    }
    return $ids
}

function Stop-ProcessTree {
    param([int]$RootProcessId)
    if (-not $RootProcessId) { return }
    # Belt-and-braces: always kill the root PID directly first via the plain
    # Win32 API (Stop-Process), which does NOT depend on WMI and therefore
    # can't be defeated by the WMI flakiness described below — only the
    # *descendant* discovery below needs WMI, so a WMI hiccup at worst means
    # we miss some grandchildren, never the root itself.
    Stop-Process -Id $RootProcessId -Force -ErrorAction SilentlyContinue
    foreach ($procId in (Get-ProcessTreeIds -RootProcessId $RootProcessId)) {
        Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue
    }
}

# Returns $true only if the process currently listening on $Port was started
# by *this* start.ps1 invocation — NOT merely "something is listening".
# This is what lets us tell our own LiteLLM/injector/Nginx apart from an
# unrelated orphaned process that happens to be squatting the same port
# (see the single-instance mutex comment above for how that can happen).
#
# Deliberately implemented WITHOUT Get-CimInstance/WMI: this machine has
# shown repeated transient WMI query failures (silently returning empty
# results for a few seconds at a time, no error) during troubleshooting.
# For the process-tree-based check that used to live here, a single such
# hiccup at exactly the wrong moment makes every port look "unowned"
# simultaneously, which previously caused a false-positive unhealthy
# restart — and worse, poisoned the matching cleanup pass too, which
# leaves the true worker processes running as fresh orphans (this is
# exactly what happened in production; see the mutex/orphan comments
# above for the original failure mode this class of bug produces).
# Get-Process/Get-NetTCPConnection go through plain Win32 APIs, not WMI,
# and have proven reliable throughout — so instead we compare the owning
# process's StartTime against $script:StartedAt (captured once, right
# before this script starts spawning anything): any process that is
# genuinely ours was necessarily created after that timestamp, while any
# leftover orphan from an earlier run necessarily predates it.
function Get-ListeningPid {
    param([int]$Port)
    # netstat 比 Get-NetTCPConnection 稳：这台机器上后者会间歇返回空，造成
    # "port never bound" / 健康检查误杀。匹配 ":$Port" 后面必须是空白，避免 :8443 误配 :84430。
    $needle = ":" + $Port
    $listenPattern = [regex]::Escape($needle) + "\s"
    foreach ($line in (netstat -ano)) {
        if ($line -notmatch "LISTENING") { continue }
        if ($line -notmatch $listenPattern) { continue }
        if ($line -match "\s+(\d+)\s*$") { return [int]$Matches[1] }
    }
    return $null
}

function Test-PortOwnedBySelf {
    param([int]$Port)
    $ownerPid = Get-ListeningPid -Port $Port
    if (-not $ownerPid) { return $false }
    $proc = Get-Process -Id $ownerPid -ErrorAction SilentlyContinue
    if (-not $proc) { return $false }
    try {
        return $proc.StartTime -ge $script:StartedAt
    }
    catch {
        # Some processes (rare, e.g. protected/system) don't expose StartTime.
        # Fail closed — treat as "not ours" rather than risk a false positive.
        return $false
    }
}

Write-SvcLog "=== Starting service ==="
Write-Host "=== Starting service ==="

# Clean up any residual processes from a previous crashed instance
# (SCM auto-restart may leave stale nginx/litellm listening on our ports)
Get-Process -Name nginx -ErrorAction SilentlyContinue | ForEach-Object {
    Write-SvcLog "Cleaning residual nginx PID=$($_.Id)"
    $_.CloseMainWindow()
    Start-Sleep -Seconds 1
    Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue
}
Get-NetTCPConnection -LocalPort 8000, 8100 -ErrorAction SilentlyContinue | ForEach-Object OwningProcess | Select-Object -Unique | ForEach-Object {
    $p = Get-Process -Id $_ -ErrorAction SilentlyContinue
    if ($p) {
        Write-SvcLog "Cleaning residual process on port 8000/8100: $($p.ProcessName) PID=$_"
        Stop-Process -Id $_ -Force -ErrorAction SilentlyContinue
    }
}
Start-Sleep -Seconds 2

#----- 1. Start LiteLLM -----
Write-SvcLog "Starting LiteLLM..."
Write-Host "Starting LiteLLM..."
# Path to the LiteLLM executable
$liteLLMExe = "$ROOT\litellm\venv\Scripts\litellm.exe"

# ---------------------------------------------------------------
# Render a temporary LiteLLM config by replacing placeholders with
# runtime environment variables.  This allows the gateway to switch
# between OpenRouter, NVIDIA, OpenAI, etc. without touching the repo.
# ---------------------------------------------------------------
$rawConfig = Get-Content -Path "$ROOT\litellm\config.yaml" -Raw
$apiBase = if ($env:LLM_GATEWAY_API_BASE) { $env:LLM_GATEWAY_API_BASE } else { [Environment]::GetEnvironmentVariable("LLM_GATEWAY_API_BASE", "Machine") }
$apiKey = if ($env:LLM_GATEWAY_API_KEY) { $env:LLM_GATEWAY_API_KEY }  else { [Environment]::GetEnvironmentVariable("LLM_GATEWAY_API_KEY", "Machine") }
$provider = if ($env:LLM_GATEWAY_PROVIDER) { $env:LLM_GATEWAY_PROVIDER } else { [Environment]::GetEnvironmentVariable("LLM_GATEWAY_PROVIDER", "Machine") }
$finalConfig = $rawConfig.Replace('__LLM_GATEWAY_API_BASE__', $apiBase).Replace('__LLM_GATEWAY_API_KEY__', $apiKey).Replace('__LLM_GATEWAY_PROVIDER__', $provider)
$tempConfig = "$env:TEMP\litellm_runtime_config.yaml"
# NOTE: Windows PowerShell 5.1's "Set-Content -Encoding utf8" always writes a
# UTF-8 BOM, which YAML/Nginx parsers can choke on. Write BOM-less UTF-8 instead.
[System.IO.File]::WriteAllText($tempConfig, $finalConfig, (New-Object System.Text.UTF8Encoding($false)))

# $liteLLMArgs = "--config `"$tempConfig`" --port 8000"
# 新的启动参数（加入超时 & max‑tokens）
# NOTE: 512 太小——逻辑推理类请求的思考过程会先耗尽这部分 token 预算，
# 导致 stop_reason=max_tokens 且 content 为空（客户端表现为"无响应/连接错误"）。
# 该值仅在客户端请求未显式携带 max_tokens 时生效，作为兜底默认值。
$liteLLMArgs = "--config `"$tempConfig`" --port 8000 --request_timeout 180 --max_tokens 4096"

# The global `DEBUG` environment variable on this machine is set to "release"
# which LiteLLM mistakenly interprets as the CLI flag `--debug release` and
# aborts with "Invalid value for '--debug'".  Clear it so the process starts
# cleanly.
$env:DEBUG = $null
# Skip LiteLLM's GitHub raw fetch of model_prices JSON. On networks that cannot
# reach raw.githubusercontent.com the default HTTP timeout can eat most of the
# bind-wait window, so a healthy process looks like "never bound port 8000".
$env:LITELLM_LOCAL_MODEL_COST_MAP = "True"

# Create venv if missing
if (-not (Test-Path $liteLLMExe)) {
    Write-SvcLog "Creating LiteLLM virtual environment..." "warn"
    python -m venv $ROOT\litellm\venv
    & $ROOT\litellm\venv\Scripts\python.exe -m pip install -q --disable-pip-version-check "litellm[proxy]"
}

# Hidden Start-Process swallows crash traces (same trap as injector). Keep
# LiteLLM's own stdout/stderr so "port 8000 never bound" is diagnosable.
$liteLLMUvicornErr = "$ROOT\logs\litellm-uvicorn.err.log"
$liteLLMUvicornOut = "$ROOT\logs\litellm-uvicorn.out.log"

# Start LiteLLM with a small retry loop to handle transient file-locks or
# Start-Process failures that can occur under the service account.
$liteLLMProc = $null
$attempt = 0
$maxAttempts = 3
while (-not $liteLLMProc -and $attempt -lt $maxAttempts) {
    $attempt++
    try {
        $liteLLMProc = Start-Process -FilePath $liteLLMExe -ArgumentList $liteLLMArgs -PassThru -WindowStyle Hidden -RedirectStandardError $liteLLMUvicornErr -RedirectStandardOutput $liteLLMUvicornOut
        Write-SvcLog "LiteLLM PID=$($liteLLMProc.Id)"
        Write-Host "LiteLLM PID=$($liteLLMProc.Id)"
    }
    catch {
        Write-SvcLog "LiteLLM Start-Process attempt $attempt failed: $($_.Exception.Message)" "warn"
        Start-Sleep -Seconds (2 * $attempt)
        if ($attempt -ge $maxAttempts) {
            Write-SvcLog "LiteLLM Start-Process failed after $maxAttempts attempts" "ERROR"
            throw
        }
    }
}

# Poll until port 8000 is bound by a process WE just started — not merely
# "something is listening", which could be an unrelated orphan left over
# from a previous split-brain start (see the mutex comment near the top).
# 60s: first import + local cost-map fallback still needs headroom on a cold venv.
$maxWait = 60
$waited = 0
while ($waited -lt $maxWait -and -not (Test-PortOwnedBySelf -Port 8000)) {
    Start-Sleep -Seconds 1
    $waited++
}
if ($waited -lt $maxWait) {
    Write-SvcLog "LiteLLM ready on port 8000"
    Write-Host "LiteLLM ready on port 8000"
}
else {
    Write-SvcLog "LiteLLM failed to start (port 8000 never bound by our own process tree — may be held by an unrelated process). See logs/litellm-uvicorn.err.log" "ERROR"
    Write-Host "ERROR: LiteLLM failed to start (see logs/litellm-uvicorn.err.log)"
    Stop-ProcessTree -RootProcessId $liteLLMProc.Id
    throw "LiteLLM did not listen on 8000 within ${maxWait}s"
}

#----- 2. Start the request injector (adds web_search tool, then forwards to LiteLLM) -----
# See injector/app.py — sits between Nginx and LiteLLM, only rewrites the request
# body (auto-append the Anthropic web_search server tool so DeepSeek can search
# the web on its own), streams the response through completely unmodified.
Write-SvcLog "Starting injector..."
Write-Host "Starting injector..."
$injectorPython = "$ROOT\litellm\venv\Scripts\python.exe"
$injectorArgs = "-m uvicorn app:app --app-dir `"$ROOT\injector`" --host 127.0.0.1 --port 8100 --log-level warning"
$env:GATEWAY_UPSTREAM = "http://127.0.0.1:8000"
# Hidden Start-Process 默认把崩溃栈吞掉。injector 若在 import 阶段就挂（例如
# 模块加载方式不对），端口永远不会绑上，日志里只剩一句 "failed to start"。
# Use unique per-launch log files to avoid collisions in service contexts
$ts = (Get-Date).ToString("yyyyMMdd-HHmmss-fff")
$injectorUvicornErr = "$ROOT\logs\injector-uvicorn.err.$ts.log"
$injectorUvicornOut = "$ROOT\logs\injector-uvicorn.out.$ts.log"

# Ensure the two redirection targets are never the same (Start-Process errors
# when RedirectStandardOutput and RedirectStandardError point to identical paths)
if ($injectorUvicornErr -eq $injectorUvicornOut) {
    $injectorUvicornOut = "$injectorUvicornOut.out"
}

try {
    $injectorProc = Start-Process -FilePath $injectorPython -ArgumentList $injectorArgs -PassThru -WindowStyle Hidden -RedirectStandardError $injectorUvicornErr -RedirectStandardOutput $injectorUvicornOut
    Write-SvcLog "Injector PID=$($injectorProc.Id)"
    Write-Host "Injector PID=$($injectorProc.Id)"
}
catch [System.InvalidOperationException] {
    # On some Windows service contexts Start-Process does not allow
    # RedirectStandardOutput/RedirectStandardError. Fall back to a plain
    # Start-Process without redirection so the service can continue.
    Write-SvcLog "Start-Process with redirect unsupported in this context — retrying without redirection" "warn"
    try {
        $injectorProc = Start-Process -FilePath $injectorPython -ArgumentList $injectorArgs -PassThru -WindowStyle Hidden
        Write-SvcLog "Injector PID=$($injectorProc.Id) (launched without redirection)"
        Write-Host "Injector PID=$($injectorProc.Id) (launched without redirection)"
    }
    catch {
        Write-SvcLog "Injector Start-Process failed even without redirection: $($_.Exception.Message)" "ERROR"
        throw
    }
}

$waited = 0
while ($waited -lt $maxWait -and -not (Test-PortOwnedBySelf -Port 8100)) {
    Start-Sleep -Seconds 1
    $waited++
}
if ($waited -lt $maxWait) {
    Write-SvcLog "Injector ready on port 8100"
    Write-Host "Injector ready on port 8100"
}
else {
    Write-SvcLog "Injector failed to start (port 8100 never bound by our own process tree — may be held by an unrelated process)" "ERROR"
    Write-Host "ERROR: Injector failed to start"
    Stop-ProcessTree -RootProcessId $liteLLMProc.Id
    Stop-ProcessTree -RootProcessId $injectorProc.Id
    throw "Injector did not listen on 8100 within ${maxWait}s"
}

#----- 3. Start Nginx -----
Write-SvcLog "Starting Nginx..."
Write-Host "Starting Nginx..."
$nginxDir = "$ROOT\nginx"

# Fail fast if 8443 is already held by something that is not our leftover nginx.
# (Moved off 443 because Steam++.Accelerator / Watt Toolkit binds 0.0.0.0:443;
#  the same guard now protects 8443 and fails fast instead of waiting a full
#  $maxWait then reporting a generic bind failure.)
$holder8443 = Get-ListeningPid -Port 8443
if ($holder8443) {
    $holderProc = Get-Process -Id $holder8443 -ErrorAction SilentlyContinue
    $holderName = if ($holderProc) { $holderProc.ProcessName } else { "?" }
    if ($holderName -ne "nginx") {
        Write-SvcLog "Port 8443 is held by $holderName PID=$holder8443 — Nginx cannot bind. Stop that process (often Steam++.Accelerator / Watt Toolkit HTTPS accel) then restart the service." "ERROR"
        Write-Host "ERROR: Port 8443 is occupied by $holderName (PID $holder8443). Stop it, then restart ClaudeOfficeGateway."
        Stop-ProcessTree -RootProcessId $liteLLMProc.Id
        Stop-ProcessTree -RootProcessId $injectorProc.Id
        throw "Port 8443 occupied by $holderName (PID $holder8443)"
    }
}

# Render a temporary nginx config by replacing __GATEWAY_ROOT__ with the
# actual project root path (forward slashes — nginx uses Unix-style paths).
Ensure-NginxTempDirs -NginxDir $nginxDir
$rawNginxConf = Get-Content -Path "$nginxDir\nginx.conf" -Raw
$nginxRoot = $ROOT -replace '\\', '/'
$finalNginxConf = $rawNginxConf.Replace('__GATEWAY_ROOT__', $nginxRoot)
$tempNginxConf = "$env:TEMP\nginx_runtime_config.conf"
# NOTE: Nginx's config parser rejects a UTF-8 BOM (treats it as part of the
# first directive name, e.g. "events" becomes "\ufeffevents"). Write BOM-less UTF-8.
[System.IO.File]::WriteAllText($tempNginxConf, $finalNginxConf, (New-Object System.Text.UTF8Encoding($false)))

$nginxProc = Start-Process -FilePath "$nginxDir\nginx.exe" -ArgumentList "-c `"$tempNginxConf`" -p `"$nginxDir`"" -PassThru -WindowStyle Hidden -WorkingDirectory $nginxDir
Write-SvcLog "Nginx PID=$($nginxProc.Id)"
Write-Host "Nginx PID=$($nginxProc.Id)"

$waited = 0
while ($waited -lt $maxWait -and -not (Test-PortOwnedBySelf -Port 8443)) {
    Start-Sleep -Seconds 1
    $waited++
}
if ($waited -ge $maxWait) {
    Write-SvcLog "Nginx failed to start (port 8443 never bound by our own process tree — likely already held by an unrelated process; check for a stray nginx.exe)" "ERROR"
    Write-Host "ERROR: Nginx failed to start"
    Stop-ProcessTree -RootProcessId $liteLLMProc.Id
    Stop-ProcessTree -RootProcessId $injectorProc.Id
    Stop-ProcessTree -RootProcessId $nginxProc.Id
    throw "Nginx did not bind port 8443 (as our own process) within ${maxWait}s"
}

Write-SvcLog "Gateway ready.  URL: https://llm-gateway.localhost:8443"
Write-Host "Gateway ready.  URL: https://llm-gateway.localhost:8443"
Write-SvcLog "Test: curl https://llm-gateway.localhost:8443/v1/models -H 'x-api-key: sk-office-gateway-test-key'"
Write-Host "Test: curl https://llm-gateway.localhost:8443/v1/models -H 'x-api-key: sk-office-gateway-test-key'"

#----- Keep the service alive — poll actual port availability -----
# NOTE: We intentionally do NOT rely on $liteLLMProc.HasExited here.
# `litellm.exe` is a pip-generated launcher shim that forks a child
# python.exe, which itself forks a grandchild python.exe that is the
# process actually bound to port 8000. Windows does not tie a parent's
# lifetime to its children, so the shim (or its child) can exit/respawn
# while the real worker keeps serving traffic just fine — tracking the
# shim's PID produced false-positive "process died" restarts that tore
# down a perfectly healthy Nginx along with it. Polling the port that
# each component must be listening on reflects real service health
# regardless of how many process layers sit underneath.
# Require N consecutive failed checks before declaring the service down,
# to absorb brief blips (e.g. a shim handing off to its worker).
$maxMissCount = 3
$liteLLMMisses = 0
$injectorMisses = 0
$nginxMisses = 0

try {
    while ($true) {
        Start-Sleep -Seconds 5

        # Checking "is our own process tree the one holding the port" — not
        # just "is something listening" — is what lets this loop detect and
        # self-heal a split-brain state where an unrelated orphan process
        # (e.g. left behind by a racing second start.ps1 instance before the
        # mutex guard existed) has taken over one of our ports while our own
        # tracked process silently failed to bind it.
        $liteLLMUp = Test-PortOwnedBySelf -Port 8000
        $injectorUp = Test-PortOwnedBySelf -Port 8100
        $nginxUp = Test-PortOwnedBySelf -Port 8443

        if ($liteLLMUp) { $liteLLMMisses = 0 } else { $liteLLMMisses++; Write-SvcLog "LiteLLM port 8000 not owned by our own process tree (miss $liteLLMMisses/$maxMissCount)" }
        if ($injectorUp) { $injectorMisses = 0 } else { $injectorMisses++; Write-SvcLog "Injector port 8100 not owned by our own process tree (miss $injectorMisses/$maxMissCount)" }
        if ($nginxUp) { $nginxMisses = 0 } else { $nginxMisses++; Write-SvcLog "Nginx port 8443 not owned by our own process tree (miss $nginxMisses/$maxMissCount)" }

        if ($liteLLMMisses -ge $maxMissCount -or $injectorMisses -ge $maxMissCount -or $nginxMisses -ge $maxMissCount) {
            Write-SvcLog "Service unhealthy: LiteLLM(8000) up=$liteLLMUp misses=$liteLLMMisses, Injector(8100) up=$injectorUp misses=$injectorMisses, Nginx(8443) up=$nginxUp misses=$nginxMisses"
            throw "One service stopped listening — let the SCM restart the service"
        }
    }
}
finally {
    Write-SvcLog "=== Stopping service ==="
    # Kill the full process trees (not just the top-level shim PIDs) so no
    # descendant (e.g. the real uvicorn worker several forks below litellm.exe)
    # is left running as an orphan.
    if (-not $nginxProc.HasExited) { $nginxProc.CloseMainWindow() | Out-Null; Start-Sleep 2 }
    Stop-ProcessTree -RootProcessId $nginxProc.Id
    Stop-ProcessTree -RootProcessId $injectorProc.Id
    Stop-ProcessTree -RootProcessId $liteLLMProc.Id
    # Belt-and-braces: kill leftover workers on 8000/8100. Do NOT blindly kill
    # whatever holds 8443 — don't kill a process we don't own.
    Get-NetTCPConnection -LocalPort 8000, 8100 -ErrorAction SilentlyContinue |
        ForEach-Object OwningProcess | Select-Object -Unique |
        ForEach-Object { Stop-Process -Id $_ -Force -ErrorAction SilentlyContinue }
    $pid8443 = Get-ListeningPid -Port 8443
    if ($pid8443) {
        $p8443 = Get-Process -Id $pid8443 -ErrorAction SilentlyContinue
        if ($p8443 -and $p8443.ProcessName -eq "nginx") {
            Stop-Process -Id $pid8443 -Force -ErrorAction SilentlyContinue
        }
    }
    Write-SvcLog "=== Stopped ==="
    Write-Host "=== Stopped ==="
    $singleInstanceMutex.ReleaseMutex()
    $singleInstanceMutex.Dispose()
}

