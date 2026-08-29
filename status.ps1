param(
    [int]$LogLines = 8
)

# status.ps1 — 只读体检。不启停服务、不杀进程，不需要管理员。
# 用法：在项目根目录执行  .\status.ps1

$ErrorActionPreference = "Continue"
$PSNativeCommandUseErrorActionPreference = $false
$ROOT = $PSScriptRoot
$logDir = Join-Path $ROOT "logs"

function Write-Section([string]$Title) {
    Write-Host ""
    Write-Host "=== $Title ==="
}

function Get-PortListeners([int]$Port) {
    # 不用 Get-NetTCPConnection / WMI：这台机器上它们会间歇失败，
    # 正是 start.ps1 曾经误判重启的原因。netstat 更稳。
    $found = @()
    netstat -ano | Select-String "LISTENING" | ForEach-Object {
        $line = $_.Line
        if ($line -notmatch (":$Port\s")) { return }
        if ($line -notmatch "\s+(\d+)\s*$") { return }
        $procId = [int]$Matches[1]
        $proc = Get-Process -Id $procId -ErrorAction SilentlyContinue
        $addr = ""
        if ($line -match "^\s*\S+\s+(\S+):$Port\s") { $addr = $Matches[1] }
        $found += [pscustomobject]@{
            Address = $addr
            Pid     = $procId
            Name    = $(if ($proc) { $proc.ProcessName } else { "?" })
        }
    }
    return $found
}

function Test-Http([string]$Url, [int]$TimeoutSec = 5, [hashtable]$Headers = $null) {
    try {
        $params = @{ Uri = $Url; UseBasicParsing = $true; TimeoutSec = $TimeoutSec }
        if ($Headers) { $params.Headers = $Headers }
        $resp = Invoke-WebRequest @params
        $body = $resp.Content
        if ($body.Length -gt 400) { $body = $body.Substring(0, 400) + "..." }
        return [pscustomobject]@{ Ok = $true; Status = [int]$resp.StatusCode; Body = $body; Error = "" }
    } catch {
        $status = 0
        $ex = $_.Exception
        if ($ex.Response -and $ex.Response.StatusCode) {
            $status = [int]$ex.Response.StatusCode
        }
        return [pscustomobject]@{ Ok = $false; Status = $status; Body = ""; Error = $ex.Message }
    }
}

function Test-GatewayHttps {
    # 自签证书：PS5.1 的 Invoke-WebRequest 很难跳过校验，改用 curl.exe -k。
    $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
    if (-not $curl) {
        return [pscustomobject]@{ Ok = $false; Status = 0; Error = "curl.exe not found" }
    }
    $code = & curl.exe -sk --max-time 8 -o NUL -w "%{http_code}" -H "x-api-key: sk-office-gateway-test-key" "https://llm-gateway.localhost:8443/v1/models"
    $ok = ($code -eq "200")
    return [pscustomobject]@{ Ok = $ok; Status = $code; Error = $(if ($ok) { "" } else { "HTTP $code" }) }
}

function Get-LogHits([string]$Path, [string[]]$Patterns, [int]$Count, [string]$SincePattern) {
    if (-not (Test-Path $Path)) {
        return @("(missing) $Path")
    }
    $lines = @(Get-Content -Path $Path -Tail 400 -ErrorAction SilentlyContinue)
    if (-not $lines) { return @("(empty)") }
    if ($SincePattern) {
        $last = -1
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match $SincePattern) { $last = $i }
        }
        if ($last -ge 0) {
            $lines = $lines[$last..($lines.Count - 1)]
        }
    }
    $hits = @($lines | Where-Object {
        $line = $_
        # LiteLLM /health without x-api-key triggers auth handler code paths that
        # optionally import prisma (litellm[extra-proxy]); we don't install that
        # for a file-only config — harmless noise, not a gateway outage.
        if ($line -match "No module named 'prisma'") { return $false }
        foreach ($p in $Patterns) { if ($line -match $p) { return $true } }
        return $false
    })
    if (-not $hits) { return @("(no errors since last start)") }
    if ($hits.Count -gt $Count) {
        return $hits[($hits.Count - $Count)..($hits.Count - 1)]
    }
    return $hits
}

# --- Windows service ---
Write-Section "Service"
$svcName = "ClaudeOfficeGateway"
try {
    $svc = Get-Service -Name $svcName -ErrorAction Stop
    Write-Host ("  {0,-12} {1}" -f "Name:", $svc.Name)
    Write-Host ("  {0,-12} {1}" -f "Status:", $svc.Status)
    Write-Host ("  {0,-12} {1}" -f "StartType:", $svc.StartType)
} catch {
    Write-Host "  (cannot query service: $($_.Exception.Message))"
    $svc = $null
}

# --- Ports ---
Write-Section "Ports"
$ports = @(
    @{ Port = 8443;  Role = "Nginx (plugin HTTPS)" },
    @{ Port = 8000; Role = "LiteLLM" },
    @{ Port = 8100; Role = "Injector" }
)
$portUp = @{}
foreach ($item in $ports) {
    $listeners = @(Get-PortListeners -Port $item.Port)
    $up = $listeners.Count -gt 0
    $portUp[$item.Port] = $up
    $mark = if ($up) { "UP  " } else { "DOWN" }
    Write-Host ("  {0}  :{1,-5}  {2}" -f $mark, $item.Port, $item.Role)
    if ($up) {
        foreach ($l in $listeners) {
            Write-Host ("           {0}  PID={1} ({2})" -f $l.Address, $l.Pid, $l.Name)
        }
    }
}

# --- HTTP ---
Write-Section "HTTP"
$inj = Test-Http "http://127.0.0.1:8100/_injector/health"
if ($inj.Ok) {
    Write-Host ("  injector health  {0}  {1}" -f $inj.Status, $inj.Body)
} else {
    Write-Host ("  injector health  FAIL  {0}" -f $inj.Error)
}

$lite = Test-Http "http://127.0.0.1:8000/v1/models" -Headers @{ "x-api-key" = "sk-office-gateway-test-key" }
if ($lite.Ok) {
    Write-Host ("  litellm /models  {0}  {1}" -f $lite.Status, $lite.Body)
} elseif ($portUp[8000]) {
    Write-Host ("  litellm /models  {0}  (port 8000 is UP but /v1/models failed — check master_key or upstream config)" -f $(if ($lite.Status) { $lite.Status } else { "FAIL" }))
} else {
    Write-Host ("  litellm /models  FAIL  {0}" -f $lite.Error)
}

$gw = Test-GatewayHttps
if ($gw.Ok) {
    Write-Host ("  gateway /models  {0}  HTTPS 8443 reachable" -f $gw.Status)
} else {
    Write-Host ("  gateway /models  FAIL  {0}" -f $gw.Error)
}

# --- Recent errors ---
Write-Section "Recent errors (since last start)"
$errPat = @("ERROR", "Error", "failed", "FAIL", "Traceback", "Exception")
$logs = @(
    @{ Label = "service.log";              File = (Join-Path $logDir "service.log");              Since = "=== Starting service ===" },
    @{ Label = "injector.log";             File = (Join-Path $logDir "injector.log");             Since = "Injector started" },
    @{ Label = "injector-uvicorn.err.log"; File = (Join-Path $logDir "injector-uvicorn.err.log"); Since = "" },
    @{ Label = "litellm-uvicorn.err.log";  File = (Join-Path $logDir "litellm-uvicorn.err.log");  Since = "" }
)
foreach ($log in $logs) {
    Write-Host ("  -- {0} --" -f $log.Label)
    foreach ($line in (Get-LogHits -Path $log.File -Patterns $errPat -Count $LogLines -SincePattern $log.Since)) {
        Write-Host ("    {0}" -f $line)
    }
}

# --- Verdict ---
Write-Section "Verdict"
$svcRunning = $svc -and ($svc.Status -eq "Running")
$allPorts = $portUp[8443] -and $portUp[8000] -and $portUp[8100]
$injOk = [bool]$inj.Ok

if ($allPorts -and $injOk) {
    $verdict = "OK"
    $detail = "Nginx + LiteLLM + injector are listening; injector health is ok. Plugin should be able to connect."
} elseif ($svcRunning -and -not $allPorts) {
    $verdict = "DEGRADED"
    $missing = @()
    if (-not $portUp[8443])  { $missing += "8443/nginx" }
    if (-not $portUp[8000]) { $missing += "8000/litellm" }
    if (-not $portUp[8100]) { $missing += "8100/injector" }
    $detail = "Service is Running but missing: " + ($missing -join ", ") + ". This is the split-brain/crash-loop case that shows up in Office as Connection error."
} elseif (-not $svcRunning -and -not $allPorts) {
    $verdict = "DOWN"
    $detail = "Service is not Running and ports are down. Start from an elevated prompt: Restart-Service -Name ClaudeOfficeGateway -Force"
} else {
    $verdict = "DEGRADED"
    $detail = "Ports look up but injector health failed, or service query disagreed with port state. Check logs above."
}

Write-Host ("  {0}" -f $verdict)
Write-Host ("  {0}" -f $detail)
Write-Host ""

if ($verdict -eq "OK") { exit 0 } else { exit 1 }
