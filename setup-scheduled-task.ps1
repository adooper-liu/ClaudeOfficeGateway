<#
.SYNOPSIS
    注册/更新/移除"每日股票简报"的 Windows 定时任务。

.DESCRIPTION
    用 Windows 任务计划程序，在每天固定时间运行 tools\daily_briefing.py，
    该脚本会抓取实时行情、调用网关生成摘要、并通过邮件发送。

    本脚本本身不需要管理员权限（普通用户级别的计划任务即可），
    但会检查邮件发送所需的环境变量、以及配置文件是否已经填好，
    避免注册了一个"必然失败"的定时任务。

.PARAMETER Time
    每天触发的时间，24 小时制，格式 "HH:mm"，默认 "08:30"。

.PARAMETER TaskName
    计划任务名称，默认 "ClaudeGateway-DailyBriefing"。

.PARAMETER Remove
    如果指定，则移除已注册的计划任务，而不是创建/更新。

.EXAMPLE
    .\setup-scheduled-task.ps1 -Time "08:30"

.EXAMPLE
    .\setup-scheduled-task.ps1 -Remove
#>
param(
    [string]$Time = "08:30",
    [string]$TaskName = "ClaudeGateway-DailyBriefing",
    [switch]$Remove
)

$ErrorActionPreference = "Stop"
$ROOT = $PSScriptRoot

function Write-Step  ($msg) { Write-Host "`n==> $msg" -ForegroundColor Cyan }
function Write-Ok    ($msg) { Write-Host "    [OK]   $msg" -ForegroundColor Green }
function Write-Warn2 ($msg) { Write-Host "    [WARN] $msg" -ForegroundColor Yellow }
function Write-Err2  ($msg) { Write-Host "    [FAIL] $msg" -ForegroundColor Red }

Write-Host "=================================================="
Write-Host " ClaudeOfficeGateway 每日股票简报 - 定时任务注册"
Write-Host "=================================================="

# ---------------------------------------------------------------
# 移除模式
# ---------------------------------------------------------------
if ($Remove) {
    Write-Step "移除计划任务 '$TaskName'"
    $existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $existing) {
        Write-Warn2 "未找到名为 '$TaskName' 的计划任务，无需移除"
    } else {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Ok "已移除"
    }
    exit 0
}

# ---------------------------------------------------------------
# 1. 校验触发时间格式
# ---------------------------------------------------------------
Write-Step "校验参数"
try {
    $parsedTime = [datetime]::ParseExact($Time, "HH:mm", $null)
} catch {
    Write-Err2 "Time 参数格式不对: '$Time'，需要形如 '08:30' 的 24 小时制时间"
    exit 1
}
Write-Ok "触发时间: $Time 每天"

# ---------------------------------------------------------------
# 2. 检查邮件发送所需的环境变量（Machine 或 User 级别均可）
# ---------------------------------------------------------------
Write-Step "检查 SMTP 凭据环境变量"
$smtpUser = [Environment]::GetEnvironmentVariable("GATEWAY_SMTP_USER", "User")
if (-not $smtpUser) { $smtpUser = [Environment]::GetEnvironmentVariable("GATEWAY_SMTP_USER", "Machine") }
$smtpPass = [Environment]::GetEnvironmentVariable("GATEWAY_SMTP_PASSWORD", "User")
if (-not $smtpPass) { $smtpPass = [Environment]::GetEnvironmentVariable("GATEWAY_SMTP_PASSWORD", "Machine") }

if (-not $smtpUser -or -not $smtpPass) {
    Write-Warn2 "尚未设置 GATEWAY_SMTP_USER / GATEWAY_SMTP_PASSWORD 环境变量！"
    Write-Warn2 "计划任务会被注册，但每次运行都会因为缺少凭据而失败。"
    Write-Warn2 "请先执行（管理员 PowerShell，之后需要重新打开终端生效）："
    Write-Host "    setx GATEWAY_SMTP_USER `"you@outlook.com`""
    Write-Host "    setx GATEWAY_SMTP_PASSWORD `"你的应用专用密码`""
    Write-Warn2 "详见 docs\daily-briefing-setup.md"
} else {
    Write-Ok "已检测到 SMTP 凭据环境变量 (用户: $smtpUser)"
}

# ---------------------------------------------------------------
# 3. 检查配置文件是否还是占位内容
# ---------------------------------------------------------------
Write-Step "检查 tools\daily_briefing_config.yaml"
$configPath = "$ROOT\tools\daily_briefing_config.yaml"
if (-not (Test-Path $configPath)) {
    Write-Err2 "找不到配置文件: $configPath"
    exit 1
}
$configRaw = Get-Content -Path $configPath -Raw
if ($configRaw -match "example\.com") {
    Write-Warn2 "配置文件里的收件人邮箱看起来还是默认占位值 (example.com)。"
    Write-Warn2 "计划任务会被注册，但运行时 daily_briefing.py 会主动拒绝发送并报错。"
    Write-Warn2 "请编辑 $configPath 填上真实收件人后再运行任务。"
} else {
    Write-Ok "配置文件已修改，未检测到默认占位邮箱"
}

# ---------------------------------------------------------------
# 4. 注册 / 更新计划任务
# ---------------------------------------------------------------
Write-Step "注册计划任务 '$TaskName'"

$pythonExe = "$ROOT\litellm\venv\Scripts\python.exe"
if (-not (Test-Path $pythonExe)) {
    Write-Err2 "找不到 $pythonExe，请先运行 bootstrap.ps1 完成环境搭建"
    exit 1
}

$scriptPath = "$ROOT\tools\daily_briefing.py"

$action = New-ScheduledTaskAction -Execute $pythonExe -Argument "`"$scriptPath`"" -WorkingDirectory "$ROOT\tools"
$trigger = New-ScheduledTaskTrigger -Daily -At $Time
$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 10) `
    -RestartCount 2 `
    -RestartInterval (New-TimeSpan -Minutes 5)

$existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($existing) {
    Write-Warn2 "已存在同名任务，将先移除再重新创建"
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
}

# 以当前用户身份注册，"仅当用户登录时运行"——避免需要在此保存明文密码。
# 如果你需要"无论是否登录都运行"，请手动用任务计划程序 GUI 修改，
# 或改用 Register-ScheduledTask -User <账号> -Password <密码> -RunLevel Highest
# （这样会把密码交给 Windows 凭据管理器托管，本脚本不建议在命令行里明文传密码）。
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings `
    -Description "ClaudeOfficeGateway 每日股票简报：抓取行情 + 网关摘要 + 邮件发送" | Out-Null

Write-Ok "计划任务已注册: $TaskName，每天 $Time 触发"

Write-Host "`n=================================================="
Write-Host " 完成！"
Write-Host " 手动测试:   $pythonExe `"$scriptPath`""
Write-Host " 查看任务:   Get-ScheduledTask -TaskName $TaskName"
Write-Host " 立即触发:   Start-ScheduledTask -TaskName $TaskName"
Write-Host " 移除任务:   .\setup-scheduled-task.ps1 -Remove"
Write-Host " 运行日志:   logs\daily-briefing.log"
Write-Host "=================================================="
