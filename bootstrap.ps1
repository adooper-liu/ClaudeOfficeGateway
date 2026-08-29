<#
.SYNOPSIS
    ClaudeOfficeGateway 一键迁移/自举脚本。

.DESCRIPTION
    把整个 ClaudeOfficeGateway 文件夹复制到新电脑（或同一台电脑的新路径）之后，
    运行本脚本即可让项目重新变得"自包含、可直接使用"：

      1. 检测本机可用的 Python（LiteLLM 要求 >=3.10, <3.15）
      2. 重建 litellm\venv 虚拟环境（旧的 venv 硬编码了原电脑的 Python 绝对路径，
         直接复制过来是无法运行的，必须删除重建）
      3. 安装 LiteLLM 依赖（`litellm[proxy]` + FastAPI pin + injector 包）
      4. 创建 nginx\temp 运行时目录
      5. 把项目自带的自签名 CA 证书导入本机"受信任的根证书颁发机构"存储，
         否则 Office/WebView2 会因为证书不受信任而拒绝连接网关
      6. 调用 setup-service.ps1 注册 / 更新 Windows 服务（网关已 OK 且仅 -ApiKey 时跳过重装）

.PARAMETER Force
    即使检测到现有虚拟环境可用，也强制删除重建。

.PARAMETER SkipCert
    跳过证书导入步骤。

.PARAMETER SkipService
    跳过 Windows 服务注册步骤（只做环境准备，方便手动用 start.ps1 调试）。

.PARAMETER ApiKey / ApiBase / Provider / ServiceUser
    透传给 setup-service.ps1 的参数，用法与该脚本一致。

.EXAMPLE
    # 以管理员身份打开 PowerShell，然后：
    .\bootstrap.ps1 -ApiKey "sk-你的DeepSeek密钥"
#>
param(
    [switch]$Force,
    [switch]$SkipCert,
    [switch]$SkipService,
    [string]$ApiKey,
    [string]$ApiBase,
    [string]$Provider,
    [string]$ServiceUser = "gatewayUser"
)

$ErrorActionPreference = "Stop"
$ROOT    = $PSScriptRoot
$VenvDir = "$ROOT\litellm\venv"
$PyMin   = [version]"3.10.0"
$PyMaxExclusive = [version]"3.15.0"

function Write-Step  ($msg) { Write-Host "`n==> $msg" -ForegroundColor Cyan }
function Write-Ok    ($msg) { Write-Host "    [OK]   $msg" -ForegroundColor Green }
function Write-Warn2 ($msg) { Write-Host "    [WARN] $msg" -ForegroundColor Yellow }
function Write-Err2  ($msg) { Write-Host "    [FAIL] $msg" -ForegroundColor Red }

Write-Host "=================================================="
Write-Host " ClaudeOfficeGateway 一键迁移 / 自举脚本"
Write-Host " 项目目录: $ROOT"
Write-Host "=================================================="

# ---------------------------------------------------------------
# 0. 需要管理员权限（导入证书 + 注册 Windows 服务都需要）
# ---------------------------------------------------------------
$isAdmin = ([Security.Principal.WindowsPrincipal] `
    [Security.Principal.WindowsIdentity]::GetCurrent()`
    ).IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator)
if (-not $isAdmin) {
    Write-Err2 "本脚本需要管理员权限（用于导入证书、注册 Windows 服务）。"
    Write-Host "    请右键 PowerShell -> 以管理员身份运行，再重新执行本脚本。"
    exit 1
}
Write-Ok "已确认以管理员身份运行"

# ---------------------------------------------------------------
# 1. 检测可用的 Python 解释器
# ---------------------------------------------------------------
Write-Step "检测可用的 Python 解释器 (需要 >=3.10, <3.15)"

function Find-Python {
    $candidates = New-Object System.Collections.Generic.List[object]

    if (Get-Command py -ErrorAction SilentlyContinue) {
        foreach ($v in @("3.14", "3.13", "3.12", "3.11", "3.10")) {
            $candidates.Add(@{ Cmd = "py"; Args = @("-$v") })
        }
    }
    foreach ($cmd in @("python", "python3")) {
        if (Get-Command $cmd -ErrorAction SilentlyContinue) {
            $candidates.Add(@{ Cmd = $cmd; Args = @() })
        }
    }

    foreach ($c in $candidates) {
        try {
            $verStr = & $c.Cmd @($c.Args) -c "import sys; print('{}.{}.{}'.format(*sys.version_info[:3]))" 2>$null
            if (-not $verStr) { continue }
            $ver = [version]($verStr.Trim())
            if ($ver -ge $PyMin -and $ver -lt $PyMaxExclusive) {
                $exePath = (& $c.Cmd @($c.Args) -c "import sys; print(sys.executable)" 2>$null).Trim()
                if ($exePath -and (Test-Path $exePath)) {
                    return [PSCustomObject]@{ Path = $exePath; Version = $ver }
                }
            }
        } catch {
            continue
        }
    }
    return $null
}

$py = Find-Python
if (-not $py) {
    Write-Err2 "未找到符合要求的 Python (>=3.10, <3.15)。"
    Write-Host "    请先安装 Python: https://www.python.org/downloads/"
    Write-Host "    安装时务必勾选 'Add python.exe to PATH'，安装完成后重新运行本脚本。"
    exit 1
}
Write-Ok "使用 Python $($py.Version) -> $($py.Path)"

# ---------------------------------------------------------------
# 2. 检查 / 重建 LiteLLM 虚拟环境
#    旧 venv 的 pyvenv.cfg 和 litellm.exe 启动器里都写死了原电脑的
#    Python 绝对路径，换电脑或换路径后必须删除重建，不能直接复用。
# ---------------------------------------------------------------
Write-Step "检查 LiteLLM 虚拟环境"

function Test-VenvHealthy {
    param([string]$VenvPath)
    $exe     = "$VenvPath\Scripts\python.exe"
    $liteExe = "$VenvPath\Scripts\litellm.exe"
    if (-not (Test-Path $exe) -or -not (Test-Path $liteExe)) { return $false }
    try {
        & $exe -c "import litellm" 2>$null
        return ($LASTEXITCODE -eq 0)
    } catch {
        return $false
    }
}

$venvHealthy = (-not $Force) -and (Test-VenvHealthy -VenvPath $VenvDir)

if ($venvHealthy) {
    Write-Ok "现有虚拟环境可用，跳过重建（如需强制重建请加 -Force）"
} else {
    if (Test-Path $VenvDir) {
        Write-Warn2 "现有虚拟环境不可用（常见于跨电脑/跨路径复制文件夹），正在删除重建..."
        Remove-Item -Path $VenvDir -Recurse -Force
    } else {
        Write-Host "    未发现虚拟环境，将全新创建"
    }

    & $py.Path -m venv $VenvDir
    if ($LASTEXITCODE -ne 0) { Write-Err2 "创建虚拟环境失败"; exit 1 }
    Write-Ok "虚拟环境已创建: $VenvDir"

    Write-Step "安装 LiteLLM 与 injector 依赖（需要联网，可能需要几分钟）"
    & "$VenvDir\Scripts\python.exe" -m pip install -q --disable-pip-version-check --upgrade pip
    # LiteLLM 1.9x+ 把代理服务拆到 extra `proxy`：只装 `litellm` 时 `litellm.exe --config`
    # 会在 import backoff/orjson/apscheduler 处直接退出，start.ps1 只能看到
    # "port 8000 never bound"。必须装 `litellm[proxy]`。
    & "$VenvDir\Scripts\python.exe" -m pip install -q --disable-pip-version-check `
        "litellm[proxy]" "fastapi>=0.136.3,<0.140.7" "uvicorn[standard]>=0.30" "trafilatura>=2.0" pyyaml
    if ($LASTEXITCODE -ne 0) {
        Write-Err2 "安装 Python 依赖失败，请检查网络连接后重新运行本脚本"
        exit 1
    }
    Write-Ok "Python 依赖安装完成"
}

$liteLLMVersionLine = & "$VenvDir\Scripts\python.exe" -m pip show litellm 2>$null | Select-String "^Version:"
Write-Ok "$liteLLMVersionLine"

# Nginx 运行时目录（复制/换路径后常缺失，缺了 Nginx 绑不上 8443）
foreach ($sub in @("client_body_temp", "proxy_temp", "fastcgi_temp", "uwsgi_temp", "scgi_temp")) {
    $dir = Join-Path "$ROOT\nginx\temp" $sub
    if (-not (Test-Path $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
}

# ---------------------------------------------------------------
# 3. 导入自签名 CA 证书到本机受信任的根证书颁发机构
# ---------------------------------------------------------------
if ($SkipCert) {
    Write-Host "`n(已跳过证书导入 -SkipCert)"
} else {
    Write-Step "导入自签名证书到本机受信任的根证书颁发机构"
    $caPath = "$ROOT\certs\ca-cert.pem"

    if (-not (Test-Path $caPath)) {
        Write-Warn2 "未找到 $caPath，跳过证书导入。"
        Write-Warn2 "Office/WebView2 可能会因为证书不受信任而拒绝连接网关！"
    } else {
        $newCert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($caPath)
        $store = New-Object System.Security.Cryptography.X509Certificates.X509Store("Root", "LocalMachine")
        $store.Open("ReadWrite")
        try {
            $existing = $store.Certificates | Where-Object { $_.Thumbprint -eq $newCert.Thumbprint }
            if ($existing) {
                Write-Ok "证书已存在于受信任根存储中，跳过导入 (Thumbprint=$($newCert.Thumbprint))"
            } else {
                $store.Add($newCert)
                Write-Ok "证书导入成功 (Thumbprint=$($newCert.Thumbprint))"
            }
        } finally {
            $store.Close()
        }

        if ($newCert.NotAfter -lt (Get-Date)) {
            Write-Err2 "证书已于 $($newCert.NotAfter) 过期，需要重新生成证书（本脚本不负责生成新证书）！"
        } elseif ($newCert.NotAfter -lt (Get-Date).AddDays(30)) {
            Write-Warn2 "证书将于 $($newCert.NotAfter) 过期，请提前准备更新。"
        }
    }
}

# ---------------------------------------------------------------
# 4. 准备 Nginx 临时目录
# ---------------------------------------------------------------
Write-Step "准备 Nginx 临时目录"
$nginxTempDir = Join-Path $ROOT "nginx\temp"
$clientBodyTemp = Join-Path $nginxTempDir "client_body_temp"
$proxyTemp = Join-Path $nginxTempDir "proxy_temp"
New-Item -ItemType Directory -Path $clientBodyTemp -Force | Out-Null
New-Item -ItemType Directory -Path $proxyTemp -Force | Out-Null
try {
    & icacls $nginxTempDir /grant "Everyone:(OI)(CI)F" /T | Out-Null
} catch {
    Write-Warn2 "无法设置 Nginx 临时目录权限，将继续使用现有权限。"
}
Write-Ok "Nginx 临时目录已就绪: $nginxTempDir"

# ---------------------------------------------------------------
# 5. 注册 / 重建 Windows 服务
# ---------------------------------------------------------------
if ($SkipService) {
    Write-Host "`n(已跳过服务注册 -SkipService，之后可手动运行: .\setup-service.ps1)"
} elseif ($ApiKey -and -not $ApiBase -and -not $Provider) {
    # 网关已在跑、只是补 DeepSeek Key 时，不必删服务重装（容易触发 nssm exit 5）
    $svcOk = $false
    try {
        $svc = Get-Service -Name "ClaudeOfficeGateway" -ErrorAction Stop
        if ($svc.Status -eq "Running") {
            $probe = & curl.exe -sk --max-time 8 -o NUL -w "%{http_code}" -H "x-api-key: sk-office-gateway-test-key" "https://llm-gateway.localhost:8443/v1/models" 2>$null
            $svcOk = ($probe -eq "200")
        }
    } catch { $svcOk = $false }
    if ($svcOk) {
        Write-Step "网关已在运行，仅写入 LLM_GATEWAY_API_KEY 并重启服务"
        [Environment]::SetEnvironmentVariable("LLM_GATEWAY_API_KEY", $ApiKey, "Machine")
        Restart-Service -Name "ClaudeOfficeGateway" -Force
        Write-Ok "API Key 已写入系统环境变量，服务已重启"
    } else {
        Write-Step "注册 Windows 服务 (调用 setup-service.ps1)"
        $setupArgs = @{ ServiceUser = $ServiceUser; ApiKey = $ApiKey }
        & "$ROOT\setup-service.ps1" @setupArgs
    }
} else {
    Write-Step "注册 Windows 服务 (调用 setup-service.ps1)"
    $setupArgs = @{ ServiceUser = $ServiceUser }
    if ($ApiKey)   { $setupArgs["ApiKey"]   = $ApiKey }
    if ($ApiBase)  { $setupArgs["ApiBase"]  = $ApiBase }
    if ($Provider) { $setupArgs["Provider"] = $Provider }
    & "$ROOT\setup-service.ps1" @setupArgs
}

if (-not $ApiKey) {
    $existingKey = [Environment]::GetEnvironmentVariable("LLM_GATEWAY_API_KEY", "Machine")
    if (-not $existingKey) {
        Write-Warn2 "未传入 -ApiKey，且系统环境变量 LLM_GATEWAY_API_KEY 为空。"
        Write-Warn2 "进程起来后 /v1/models 可能可用，但转发到 DeepSeek 的对话会鉴权失败。"
        Write-Warn2 "请用管理员 PowerShell 再执行: .\\bootstrap.ps1 -ApiKey `"sk-你的DeepSeek密钥`""
    }
}

# ---------------------------------------------------------------
# 6. 探活验证
# ---------------------------------------------------------------
Write-Step "验证网关是否可用"
Start-Sleep -Seconds 5
$probeOk = $false
$curl = Get-Command curl.exe -ErrorAction SilentlyContinue
if ($curl) {
    $code = & curl.exe -sk --max-time 15 -o NUL -w "%{http_code}" -H "x-api-key: sk-office-gateway-test-key" "https://llm-gateway.localhost:8443/v1/models"
    if ($code -eq "200") { $probeOk = $true }
    else { Write-Warn2 "curl 探活返回 HTTP $code" }
} else {
    try {
        $resp = Invoke-WebRequest -Uri "https://llm-gateway.localhost:8443/v1/models" `
            -Headers @{ "x-api-key" = "sk-office-gateway-test-key" } `
            -TimeoutSec 15
        if ([int]$resp.StatusCode -eq 200) { $probeOk = $true }
    } catch {
        Write-Warn2 "探活失败: $($_.Exception.Message)"
    }
}
if ($probeOk) {
    Write-Ok "网关探活成功，HTTPS /v1/models = 200"
} else {
    Write-Warn2 "自动探活未通过。服务可能仍在启动，或本机 PowerShell 不认自签证书。"
    Write-Warn2 "请稍后在项目目录执行: .\\status.ps1"
}

Write-Host "`n=================================================="
Write-Host " 迁移完成！"
Write-Host " Gateway URL : https://llm-gateway.localhost:8443"
Write-Host " Token       : sk-office-gateway-test-key"
Write-Host " Auth header : x-api-key"
Write-Host "=================================================="
