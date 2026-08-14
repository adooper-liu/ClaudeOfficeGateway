---
name: claude-office-gateway-windows-service-design
description: Design of a PowerShell‑based Windows Service that starts/stops LiteLLM + NGINX gateway automatically.
metadata:
  type: reference
---

# Claude Office Gateway – Windows Service Design (PowerShell)

**目标**：在 Windows 环境下，以纯 PowerShell 实现一个可靠的 Windows Service，满足以下需求：

- **a. 开机自启**
- **b. 自动重启**（服务异常退出时）
- **c. 依赖管理**：确保 LiteLLM 先启动、Nginx 后启动，且在停止时 Nginx 先关闭、LiteLLM 再关闭
- **d. 日志输出**：将启动/停止过程以及子进程的 stdout/stderr 写入文件或 Windows 事件日志
- **e. 运行账户**：使用最小权限的专用本地用户 `gatewayUser`

---

## 目录结构（已完成）
```
C:\ClaudeOfficeGateway\
│  start.ps1          # 启动 LiteLLM + Nginx（已改为服务入口）
│  stop.ps1           # 停止 LiteLLM + Nginx（供服务停止回调使用）
│  docs\
│      superpowers\
│          specs\
│              2026-07-31-claude-office-gateway-windows-service-design.md  # 本设计文档
│
├─certs\
│      localhost.pem
│      localhost.key
│      ca-cert.pem
│
├─nginx\
│      nginx.conf
│      logs\
│
└─litellm\
       config.yaml
       venv\
```

---

## 关键实现思路

1. **使用 `New-Service` 创建系统服务**
   - `BinaryPathName` 指向 `powershell.exe -File C:\ClaudeOfficeGateway\start.ps1`
   - `-StartupType Automatic` 让系统启动时自动启动服务
2. **在 `start.ps1` 中实现依赖启动顺序**
   - 启动 LiteLLM（后台 `Start-Process`）并等待 3 秒确保端口可用
   - 再启动 Nginx（同样使用 `Start-Process`）
   - 将子进程对象保存到全局变量，以便后续停止时通过 `Stop-Process` 结束
3. **服务停止回调**
   - PowerShell 本身没有直接的 SERVICE_CONTROL_STOP 处理，需要在 `start.ps1` 注册一个自定义 `Stop-ServiceHandler` 函数
   - 通过在注册表 `HKLM\SYSTEM\CurrentControlSet\Services\ClaudeOfficeGateway\Parameters` 中写入 `StopCommand`（调用 `stop.ps1`），并在 `stop.ps1` 中读取该键执行实际的停止逻辑
4. **自动重启**
   - 使用 `sc failure ClaudeOfficeGateway reset= 30 actions= restart/5000` 设置服务异常退出后 5 秒自动重启
5. **日志**
   - `start.ps1`、`stop.ps1` 的所有输出使用 `>> C:\ClaudeOfficeGateway\logs\service.log 2>&1`
   - 额外使用 `Write-EventLog` 将关键错误写入自定义事件日志源 `ClaudeGateway`
6. **运行账户**
   - 创建本地用户 `gatewayUser`（仅授予对 `C:\ClaudeOfficeGateway` 的读取/写入权限）
   - 在 `New-Service` 时通过 `-Credential (Get-Credential)` 指定该用户

---

## 详细脚本概览

### `start.ps1`
```powershell
param()
$ErrorActionPreference = "Stop"

#--- 日志路径 -------------------------------------------------
$logFile = "C:\ClaudeOfficeGateway\logs\service.log"
"=== Starting Service at $(Get-Date) ===" | Out-File -FilePath $logFile -Append

#--- 启动 LiteLLM -------------------------------------------
$liteLLMExe = "C:\ClaudeOfficeGateway\litellm\venv\Scripts\litellm.exe"
$liteLLMCmd = "--config C:\ClaudeOfficeGateway\litellm\config.yaml --port 8000"
$liteLLMProc = Start-Process -FilePath $liteLLMExe -ArgumentList $liteLLMCmd -PassThru -WindowStyle Hidden
"LiteLLM PID=$($liteLLMProc.Id)" | Out-File -FilePath $logFile -Append

# 等待 LiteLLM 启动完成（简单轮询）
$maxWait = 30; $wait = 0
while ($wait -lt $maxWait -and -not (Get-NetTCPConnection -LocalPort 8000 -ErrorAction SilentlyContinue)) {
    Start-Sleep -Seconds 1; $wait++
}
if ($wait -ge $maxWait) { Write-Error "LiteLLM failed to listen on 8000" }

#--- 启动 Nginx --------------------------------------------
Set-Location "C:\ClaudeOfficeGateway\nginx"
$nginxProc = Start-Process -FilePath ".\nginx.exe" -PassThru -WindowStyle Hidden
"Nginx PID=$($nginxProc.Id)" | Out-File -FilePath $logFile -Append

#--- 注册停止回调 ------------------------------------------------
# 将停止命令写入注册表，供服务控制管理器调用
$svcKey = "HKLM:\SYSTEM\CurrentControlSet\Services\ClaudeOfficeGateway\Parameters"
if (-not (Test-Path $svcKey)) { New-Item -Path $svcKey -Force }
Set-ItemProperty -Path $svcKey -Name "StopCommand" -Value "powershell.exe -File C:\ClaudeOfficeGateway\stop.ps1"

#--- 保持脚本运行，监听服务停止信号 ------------------------
# 使用 Wait-Process 等待子进程结束，保持服务进程存活
Wait-Process -Id $liteLLMProc.Id, $nginxProc.Id
```

### `stop.ps1`
```powershell
param()
$logFile = "C:\ClaudeOfficeGateway\logs\service.log"
"=== Stopping Service at $(Get-Date) ===" | Out-File -FilePath $logFile -Append

# 读取已经记录的 PID（可通过文件或临时环境变量保存，这里示例通过 Get-Process）
# 结束 Nginx
Get-Process -Name nginx -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
"Nginx stopped" | Out-File -FilePath $logFile -Append

# 结束 LiteLLM
Get-Process -Name litellm -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
"LiteLLM stopped" | Out-File -FilePath $logFile -Append
```

---

## 服务创建步骤（一次性执行）
```powershell
# 1. 创建专用用户（仅一次）
$passwd = Read-Host -AsSecureString "Enter password for gatewayUser"
New-LocalUser -Name "gatewayUser" -Password $passwd -FullName "Claude Office Gateway" -Description "User for running the LLM gateway service"
# 赋予目录权限
icacls "C:\ClaudeOfficeGateway" /grant "gatewayUser:(OI)(CI)F"

# 2. 创建 Windows Service（使用系统内置 PowerShell）
New-Service -Name "ClaudeOfficeGateway" `
    -BinaryPathName "powershell.exe -File C:\ClaudeOfficeGateway\start.ps1" `
    -DisplayName "Claude Office LLM Gateway" `
    -Description "Starts LiteLLM + Nginx gateway for Office add‑in" `
    -StartupType Automatic `
    -Credential (Get-Credential -UserName "gatewayUser" -Message "Service account")

# 3. 配置自动重启策略
sc failure ClaudeOfficeGateway reset= 30 actions= restart/5000

# 4. 手动启动以验证
Start-Service ClaudeOfficeGateway
```

---

## 验证流程（手动）
1. `Start-Service ClaudeOfficeGateway` → 检查 `C:\ClaudeOfficeGateway\logs\service.log` 是否记录两次启动的 PID。 
2. `Get-Service ClaudeOfficeGateway` → 状态应为 `Running`。 
3. `curl https://llm-gateway.localhost/v1/models -H "x-api-key: sk-office-gateway-test-key"` → 返回模型列表，说明 LiteLLM 与 Nginx 正常工作。 
4. `Stop-Service ClaudeOfficeGateway` → 再检查日志，确认两进程已被停止。 
5. 人为杀掉 `liteLLM` 或 `nginx` 进程 → 服务应在 5 秒后自动重启（`sc qc` 可查看恢复设置）。

---

## 迁移/升级注意事项
- **更换证书**：只需替换 `certs\localhost.pem/key`，服务不需要重建。
- **模型配置变更**：修改 `litellm\config.yaml`，再次 `Restart-Service ClaudeOfficeGateway` 即可生效。
- **用户权限变更**：如需改为域用户，只需在 `New-Service` 时指定新的凭据并确保目录 ACL 同步。
- **更换上游模型**（DeepSeek / OpenRouter / Qwen / Kimi / Ollama）：仅需在 `litellm\config.yaml` 中改 `litellm_params.model` 和 `litellm_params.api_base`，Office 插件与 `start.ps1` 无需任何修改。

---

## OpenRouter 免费模型使用说明（Office 插件侧）

- **Gateway URL**: https://llm-gateway.localhost
- **Token**: sk-office-gateway-test-key
- **Auth header**: x-api-key
- **API format**: anthropic

### 可用免费模型映射

| Office 里选的模型 | 实际后端模型 (OpenRouter) | 免费额度 |
|---|---|---|
| claude-sonnet-4-6 | Google Gemini 2.5 Flash | ✅ 免费 |
| claude-opus-4-6   | Meta Llama 4 Maverick   | ✅ 免费 |
| claude-haiku-4-5  | Mistral Nemo            | ✅ 免费 |

**获取密钥**：https://openrouter.ai/keys → 新建 API Key → 填入 `OPENROUTER_API_KEY` 环境变量（或运行 `.\setup-service.ps1 -ApiKey "sk-or-v1-..."`）。

Excel 插件 → Gateway URL 填入 `https://llm-gateway.localhost`，Token 填入 `sk-office-gateway-test-key`，选择 Anthropic API 格式即可连接。插件无感知底层为 OpenRouter 免费模型。

---

## 交付物
- 已创建的目录 `C:\ClaudeOfficeGateway\`（包括 `start.ps1`、`stop.ps1`、`certs`、`nginx`、`litellm` 等）
- 本设计文档 `C:\ClaudeOfficeGateway\docs\superpowers\specs\2026-07-31-claude-office-gateway-windows-service-design.md`
- 服务创建脚本（可放入 `setup-service.ps1`）供一次性执行

---

**请审阅以上设计文档**，确认是否需要补充或修改。如果满意，请告知，我将继续：
1️⃣ 将文档提交到 Git（`git add/commit`）
2️⃣ 通过 `writing-plans` skill 为实现该方案生成详细的实现计划。

如有任何细节需要调整，请在本文件中指出，我会立即更新。