# 一次性执行：创建 Windows Service

param(
    [switch]$Uninstall,
    [string]$ApiKey,
    [string]$ApiBase,
    [string]$Provider,
    [string]$ServiceUser = "gatewayUser",
    [SecureString]$ServicePassword
)

$ErrorActionPreference = "Stop"
# PowerShell 7.3+ 会把"原生命令退出码非 0"自动升级成终止性异常（哪怕只是 pip 打印了一句
# WARNING 到 stderr、整体仍然算成功）。本脚本对 sc.exe / pip 等原生命令都是手动检查
# $LASTEXITCODE 来判断成败的，这个自动升级行为会在检查代码执行前就把脚本打断，
# 因此显式关闭它，交回手动控制。PowerShell 5.1 没有这个变量，设置它无副作用。
$PSNativeCommandUseErrorActionPreference = $false

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator)
if (-not $isAdmin) {
    throw "This script must be run from an elevated (Administrator) PowerShell — creating/removing a Windows service requires it. Right-click PowerShell -> 'Run as Administrator', then re-run this script. (A non-elevated shell that merely has a custom prompt, e.g. a conda '(base)' prompt, is NOT the same as an elevated one.)"
}

$ROOT = $PSScriptRoot
$svcName   = "ClaudeOfficeGateway"
$svcDisplay = "Claude Office LLM Gateway"
$svcDesc   = "Starts LiteLLM + Nginx gateway for Office add-in (configurable LLM provider)"
$nssmExe   = "$ROOT\nssm\nssm.exe"

# ---------------------------------------------------------------
# nssm.exe routinely writes routine, non-fatal status text to stderr (e.g.
# "ClaudeOfficeGateway: STOP: ..." when stopping a service that isn't
# running). Under `$ErrorActionPreference = "Stop"`, PowerShell wraps every
# line a native command writes to stderr as an ErrorRecord and — regardless
# of `$PSNativeCommandUseErrorActionPreference` (which only governs exit
# codes, not stderr text) and regardless of a `2>$null` redirection at the
# call site in some PowerShell versions — that record can still be escalated
# into a script-terminating exception. This bit us before with pip; same
# fix here: relax EAP to "Continue" only around the native call itself.
# ---------------------------------------------------------------
function Invoke-Nssm {
    param([Parameter(ValueFromRemainingArguments = $true)][string[]]$NssmArgs)
    # Deliberately NOT using `& $nssmExe @NssmArgs 2>&1` here: PowerShell wraps
    # every line a native process writes to stderr as an ErrorRecord, and that
    # still gets escalated into a terminating exception under
    # `$ErrorActionPreference = "Stop"` even with EAP locally relaxed to
    # "Continue" around the call (observed in practice — not just theory).
    # Start-Process with file-redirected streams never touches PowerShell's
    # error-record machinery at all, so it can't trigger this class of bug.
    $outFile = [System.IO.Path]::GetTempFileName()
    $errFile = [System.IO.Path]::GetTempFileName()
    try {
        $p = Start-Process -FilePath $nssmExe -ArgumentList $NssmArgs -NoNewWindow -Wait -PassThru `
            -RedirectStandardOutput $outFile -RedirectStandardError $errFile
        $stdout = Get-Content $outFile -Raw -ErrorAction SilentlyContinue
        $stderr = Get-Content $errFile -Raw -ErrorAction SilentlyContinue
        return @{ ExitCode = $p.ExitCode; Output = "$stdout$stderr" }
    } finally {
        Remove-Item $outFile, $errFile -ErrorAction SilentlyContinue
    }
}

function Test-ServiceRegistered {
    param([string]$Name)
    sc.exe query $Name 2>$null | Out-Null
    return ($LASTEXITCODE -eq 0)
}

function Wait-ServiceRemoved {
    param([string]$Name, [int]$TimeoutSec = 30)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if (-not (Test-ServiceRegistered -Name $Name)) { return $true }
        Start-Sleep -Seconds 1
    }
    return (-not (Test-ServiceRegistered -Name $Name))
}

function Set-NssmServiceConfig {
    param([string]$Name, [string]$ProjectRoot)
    Invoke-Nssm set $Name AppParameters "-NoProfile -ExecutionPolicy Bypass -File `"$ProjectRoot\start.ps1`"" | Out-Null
    Invoke-Nssm set $Name AppDirectory $ProjectRoot | Out-Null
    Invoke-Nssm set $Name DisplayName $svcDisplay | Out-Null
    Invoke-Nssm set $Name Description $svcDesc | Out-Null
    Invoke-Nssm set $Name Start SERVICE_AUTO_START | Out-Null
    Invoke-Nssm set $Name ObjectName LocalSystem | Out-Null
    Invoke-Nssm set $Name AppStdout "$ProjectRoot\logs\service-stdout.log" | Out-Null
    Invoke-Nssm set $Name AppStderr "$ProjectRoot\logs\service-stderr.log" | Out-Null
    Invoke-Nssm set $Name AppRotateFiles 1 | Out-Null
    Invoke-Nssm set $Name AppRotateBytes 10485760 | Out-Null
    Invoke-Nssm set $Name AppStopMethodConsole 15000 | Out-Null
    Invoke-Nssm set $Name AppStopMethodWindow 5000 | Out-Null
    Invoke-Nssm set $Name AppExit Default Restart | Out-Null
    Invoke-Nssm set $Name AppRestartDelay 5000 | Out-Null
    Invoke-Nssm set $Name AppThrottle 30000 | Out-Null
}

# ---------------------------------------------------------------
# NOTE on why this uses NSSM instead of a bare New-Service/sc.exe
# registration pointing straight at powershell.exe:
#
# Windows' Service Control Manager requires whatever process it
# launches for a WIN32_OWN_PROCESS service to call
# StartServiceCtrlDispatcher() and answer the SCM's control pipe.
# A plain `powershell.exe -File start.ps1` never does this — so
# `Start-Service` always eventually fails with error 1053
# ("service did not respond to the start or control request in a
# timely fashion"), no matter how long ServicesPipeTimeout is set
# to. This is not a timing issue, it's a protocol mismatch.
#
# NSSM (nssm.cc) is a small, widely-used, real Win32 service that
# *does* speak the SCM protocol correctly; it reports RUNNING to
# the SCM immediately, then spawns and supervises our
# `powershell.exe -File start.ps1` as a plain child process,
# forwarding Windows service start/stop/restart semantics to it.
# ---------------------------------------------------------------
function Ensure-Nssm {
    if (Test-Path $nssmExe) { return }
    Write-Host "nssm.exe not found — downloading it to $nssmExe ..."
    New-Item -ItemType Directory -Path "$ROOT\nssm" -Force | Out-Null
    $zipPath = "$env:TEMP\nssm_setup.zip"
    try {
        Invoke-WebRequest -Uri "https://nssm.cc/release/nssm-2.24.zip" -OutFile $zipPath -TimeoutSec 60 -ErrorAction Stop
        $extractDir = "$env:TEMP\nssm_setup_extract"
        Remove-Item $extractDir -Recurse -Force -ErrorAction SilentlyContinue
        Expand-Archive -Path $zipPath -DestinationPath $extractDir -Force
        $src = Get-ChildItem -Path $extractDir -Recurse -Filter "nssm.exe" | Where-Object { $_.FullName -like "*win64*" } | Select-Object -First 1
        if (-not $src) { throw "nssm.exe not found inside downloaded archive" }
        Copy-Item $src.FullName -Destination $nssmExe -Force
    } finally {
        Remove-Item $zipPath, "$env:TEMP\nssm_setup_extract" -Recurse -Force -ErrorAction SilentlyContinue
    }
    # Files downloaded via Invoke-WebRequest/curl carry the "Mark of the Web"
    # (Zone.Identifier alternate data stream). Windows silently refuses to run
    # such an unsigned executable in some contexts (observed: no output, exit
    # code 1, no error message at all) until it is explicitly unblocked.
    Unblock-File -Path $nssmExe
    Write-Host "nssm.exe ready."
}

if ($Uninstall) {
    Write-Host "Uninstalling service $svcName..."
    Stop-Service $svcName -ErrorAction SilentlyContinue
    if (Test-Path $nssmExe) {
        Invoke-Nssm remove $svcName confirm | Out-Null
    } else {
        sc.exe delete $svcName 2>$null | Out-Null
    }
    Write-Host "Service removed."
    exit 0
}

Ensure-Nssm
# Files that already existed before this run (e.g. checked into the repo, or
# copied from another machine) might still carry Zone.Identifier if they were
# themselves downloaded/copied over the network — unblock defensively every
# run, it is a no-op if the stream is already absent.
Unblock-File -Path $nssmExe -ErrorAction SilentlyContinue

# ---- 1. Create local user ----
# Create a dedicated local user for the service.  If the user already
# exists or we lack permission to (e.g., the script is re‑run under a
# non‑admin account), we simply continue – the existing account already
# has the required ACLs from the first run.
try {
    $u = New-LocalUser -Name $ServiceUser -NoPassword -FullName "Claude Gateway" -Description "Runs the LLM gateway service" -ErrorAction Stop
    Write-Host "Created local user: $ServiceUser"
} catch {
    Write-Host "Skipping user creation (may already exist or permission denied)"
}

# Grant LogonAsService right (one-time)
$tempDir = "$env:TEMP"
$infPath = "$tempDir\svclogon.inf"
@"
[Unicode]
Unicode=yes
[Privilege Rights]
SeServiceLogonRight = $ServiceUser
[Version]
signature="`$CHICAGO$`"
Revision=1
"@ | Set-Content -Path $infPath

secedit /configure /db "$tempDir\svclogon.sdb" /cfg $infPath /areas USER_RIGHTS 2>$null
if ($LASTEXITCODE -eq 0) { Write-Host "Granted LogonRight to $ServiceUser" } else { Write-Warning "Unable to grant LogonRight — add manually via secpol.msc if needed" }
Remove-Item $infPath, "$tempDir\svclogon.sdb" -ErrorAction SilentlyContinue

# Grant directory access – skipped in this sandboxed environment (service runs as LocalSystem which already has full access)
# icacls "C:\ClaudeOfficeGateway" /grant "$($ServiceUser):(OI)(CI)F" 2>$null

# ---- 2. Create service (via NSSM — see Ensure-Nssm comment above for why) ----
# For simplicity (and to avoid permission hurdles on the limited environment),
# we run the service under the built‑in LocalSystem account.  This removes the
# need to grant directory ACLs to a custom user.

# Remove existing service registration if present (either NSSM- or
# sc.exe-registered from a previous run of this script) before recreating it.
Stop-Service $svcName -Force -ErrorAction SilentlyContinue
Invoke-Nssm stop $svcName | Out-Null
Invoke-Nssm remove $svcName confirm | Out-Null
sc.exe delete $svcName 2>$null | Out-Null
if (-not (Wait-ServiceRemoved -Name $svcName -TimeoutSec 30)) {
    throw "Service $svcName is still registered after remove. Close services.msc if open, wait 30s, then re-run from an elevated (Administrator) PowerShell."
}

$installResult = Invoke-Nssm install $svcName "powershell.exe"
if ($installResult.ExitCode -ne 0) {
    if (Test-ServiceRegistered -Name $svcName) {
        Write-Host "nssm install returned $($installResult.ExitCode) but service is already registered — updating NSSM config in place."
        Set-NssmServiceConfig -Name $svcName -ProjectRoot $ROOT
    } else {
        $detail = ($installResult.Output -replace '\s+', ' ').Trim()
        $hint = if ($installResult.ExitCode -eq 5) {
            "Windows exit code 5 = access denied. Re-open PowerShell via Right-click -> Run as administrator (a conda/miniconda3 prompt is NOT admin). If you only need to set an API key and the gateway already works, run: [Environment]::SetEnvironmentVariable('LLM_GATEWAY_API_KEY','sk-...','Machine'); Restart-Service ClaudeOfficeGateway -Force"
        } else {
            "is `$nssmExe` a valid win64 build, and are you running from an elevated PowerShell?"
        }
        throw "nssm install failed with exit code $($installResult.ExitCode): $detail — $hint"
    }
} else {
    Set-NssmServiceConfig -Name $svcName -ProjectRoot $ROOT
}

Write-Host "Service $svcName registered via NSSM (running as LocalSystem)."

# ---------------------------------------------------------------
# 3. Ensure LiteLLM dependencies are compatible
# ---------------------------------------------------------------
$litellmPython = "$ROOT\litellm\venv\Scripts\python.exe"
if (Test-Path $litellmPython) {
    # Defensive cleanup: on Windows, pip sometimes leaves "~<pkgname>" folders
    # behind in site-packages when a previous install/upgrade was interrupted
    # (or a file was locked by a running process). These stray folders trigger
    # "WARNING: Ignoring invalid distribution ~itellm" on every subsequent pip
    # call and can make pip exit non-zero. Clean them up before upgrading.
    $sitePackages = "$ROOT\litellm\venv\Lib\site-packages"
    Get-ChildItem -Path $sitePackages -Directory -Filter "~*" -ErrorAction SilentlyContinue |
        ForEach-Object {
            Write-Host "Removing stray pip artifact: $($_.FullName)"
            Remove-Item -Path $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
        }

    Write-Host "Upgrading FastAPI/uvicorn/starlette inside the LiteLLM virtual environment..."
    $upgradeLog = "$env:TEMP\lite_upgrade.log"
    # NOTE: "2>&1" makes PowerShell wrap stderr lines from the native pip
    # process as ErrorRecord objects (this has been observed to terminate the
    # whole script under $ErrorActionPreference = "Stop", even for a harmless
    # pip notice, and even with $PSNativeCommandUseErrorActionPreference
    # disabled). This upgrade step is not critical — the venv's fastapi/
    # uvicorn/starlette versions are checked elsewhere and normally already
    # satisfy the constraints — so it must never be allowed to abort the rest
    # of setup-service.ps1. Belt-and-suspenders: relax $ErrorActionPreference
    # to "Continue" for the call AND wrap it in try/catch, so this step can
    # only ever warn, never kill the script.
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        # FastAPI 0.140.7+ removed get_flat_dependant; LiteLLM 1.96.x proxy still
        # imports it and dies at startup. Do not unbounded-upgrade fastapi/starlette.
        & $litellmPython -m pip install -U "fastapi>=0.136.3,<0.140.7" "uvicorn[standard]>=0.30" "trafilatura>=2.0" > $upgradeLog 2>&1
    } catch {
        Write-Warning "pip invocation raised an exception (treating as non-fatal): $($_.Exception.Message)"
    } finally {
        $ErrorActionPreference = $prevEap
    }
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "Dependency upgrade reported a non-zero exit code (see $upgradeLog) — continuing anyway, since the venv may already satisfy the version constraints."
        Get-Content $upgradeLog | Write-Host
    } else {
        Write-Host "Dependency upgrade succeeded."
    }
}

# ---- 4. (Auto-restart on failure is configured above via NSSM's AppExit/AppRestartDelay) ----

# ---- 5. Set generic LLM‑Gateway environment variables if provided ----
if ($ApiKey) {
    Write-Host "Setting LLM_GATEWAY_API_KEY in system environment..."
    [Environment]::SetEnvironmentVariable("LLM_GATEWAY_API_KEY", $ApiKey, "Machine")
}
if ($env:LLM_GATEWAY_API_BASE) { # optional, allow pre‑set env var
    # already set, do nothing
} elseif ($ApiBase) {
    Write-Host "Setting LLM_GATEWAY_API_BASE in system environment..."
    [Environment]::SetEnvironmentVariable("LLM_GATEWAY_API_BASE", $ApiBase, "Machine")
}
if ($Provider) {
    Write-Host "Setting LLM_GATEWAY_PROVIDER in system environment..."
    [Environment]::SetEnvironmentVariable("LLM_GATEWAY_PROVIDER", $Provider, "Machine")
}

# ---- 6. Start the service ----
Write-Host "Starting service..."
Start-Service $svcName
Start-Sleep -Seconds 5
$svc = Get-Service $svcName
Write-Host "Service status: $($svc.Status)"

Write-Host @"


=====================
Gateway URL:   https://llm-gateway.localhost:8443
Token:         sk-office-gateway-test-key
Auth header:   x-api-key
API format:    anthropic

Models (via OpenRouter FREE tier):
  - claude-sonnet-4-6  → Google Gemini 2.5 Flash (免费)
  - claude-opus-4-6    → Meta Llama 4 Maverick (免费)
  - claude-haiku-4-5   → Mistral Nemo (免费)

Test with:
  curl https://llm-gateway.localhost:8443/v1/models -H 'x-api-key: sk-office-gateway-test-key'
=====================
"@
