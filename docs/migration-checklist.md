# 迁移一次成功检查清单

> **用途**：复制项目到新路径 / 新电脑后，按本清单操作，避免重复踩坑。  
> **实战日期**：2026-08-14（`C:\` → `D:\ClaudeOfficeGateway`）。  
> **详细根因**：见 [`.cursor/skills/gateway-debugging-pitfalls/SKILL.md`](../.cursor/skills/gateway-debugging-pitfalls/SKILL.md) §4–§5。

---

## 迁移前（旧电脑）

- [ ] 打 zip 或复制整个项目目录，**排除** `litellm\venv\`、`logs\`
- [ ] DeepSeek API Key **不要**写进 zip（单独保管）
- [ ] 确认 `nginx\nginx.exe`、`nssm\nssm.exe`、`certs\` 都在包里

---

## 迁移前（新电脑预检）

- [ ] Windows 10/11 x64，能联网
- [ ] 已装 **Python 3.10–3.14**，且 `python --version` 可用
- [ ] **退出 Steam++ / Watt Toolkit**，或确认其 **不占 443**（见下）
- [ ] 443 / 8000 / 8100 无 IIS、旧 Nginx 占用：

```powershell
netstat -ano | findstr "LISTENING" | findstr ":8443 :8000 :8100"
```

- [ ] 准备 **管理员 PowerShell**（窗口标题须含「管理员」；`(miniconda3)` 提示 **≠** 已提权）

验证是否管理员：

```powershell
([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator)
# 必须 True
```

---

## 一键安装（唯一推荐命令）

```powershell
cd D:\ClaudeOfficeGateway   # 你的实际路径
Set-ExecutionPolicy -Scope Process Bypass
.\bootstrap.ps1 -Force -ApiKey "sk-你的DeepSeek密钥"
.\status.ps1
```

**期望**：`Verdict: OK`，且 `gateway /models 200`。

---

## 成功标准（`status.ps1`）

| 检查项 | 期望 |
|--------|------|
| Service Status | `Running` |
| :8443 | UP，`nginx` |
| :8000 | UP，`python` |
| :8100 | UP，`python` |
| injector health | 200 |
| litellm /models | 200 |
| gateway /models | 200 HTTPS |
| Verdict | **OK** |

---

## 已知坑速查（症状 → 原因 → 处理）

| 症状 | 根因 | 处理 |
|------|------|------|
| 8000 DOWN，`port 8000 never bound` | 只装了 `litellm`，未装 `litellm[proxy]`（缺 `backoff`） | 已写入 `bootstrap.ps1`；手动：`pip install "litellm[proxy]"` |
| `litellm-uvicorn.err.log` 里 `get_flat_dependant` | FastAPI ≥0.140.7 与 LiteLLM 1.96.x 不兼容 | 已 pin `fastapi>=0.136.3,<0.140.7`；勿 `pip install -U fastapi` 无上限 |
| 443 DOWN，nginx error.log `client_body_temp failed` | 换路径后缺 `nginx\temp\*` | 已写入 `bootstrap.ps1` / `start.ps1` 自动创建 |
| 443 UP 但是 `Steam++.Accelerator`，curl HTTP 500 | Steam++ 占 443，不是 Nginx | 退出 Steam++ 或关 HTTPS 加速 → `Restart-Service ClaudeOfficeGateway` |
| `nssm install` exit **5** | 非管理员 PowerShell | 右键「以管理员身份运行」；网关已 OK 时只写 Key 即可（见下） |
| bootstrap 中途失败，status 显示 **DOWN** | 服务被 stop/remove 过程中的瞬时状态 | 等 30s 或 `Restart-Service` 后再 `status.ps1` |
| `/v1/models` 200 但对话鉴权失败 | 未传 `-ApiKey`，`LLM_GATEWAY_API_KEY` 为空 | 管理员：`[Environment]::SetEnvironmentVariable('LLM_GATEWAY_API_KEY','sk-...','Machine')` + 重启服务 |
| `litellm-uvicorn.err` 里 `No module named 'prisma'` | 旧版 status 无 Key 探活 `/health` 的噪音 | **可忽略**；新版 `status.ps1` 已改带 Key 的 `/v1/models` |
| LiteLLM 启动极慢后超时 | 拉 GitHub model cost map 超时 | `start.ps1` 已设 `LITELLM_LOCAL_MODEL_COST_MAP=True` |
| Nginx `unknown directive "events"` | 运行时 config 带 UTF-8 BOM | 已用 BOM-less UTF-8 写 temp config |
| 服务 Running 但插件 Connection error | split-brain：8000/8100 UP 但 443 DOWN | 看 `service.log` + `nginx\logs\error.log`，修 443 后重启 |

---

## 网关已在跑，只需补 API Key（勿重装服务）

避免 `setup-service.ps1` 删服务重装触发 nssm exit 5：

```powershell
# 管理员 PowerShell
cd D:\ClaudeOfficeGateway
[Environment]::SetEnvironmentVariable("LLM_GATEWAY_API_KEY", "sk-你的DeepSeek密钥", "Machine")
Restart-Service -Name ClaudeOfficeGateway -Force
Start-Sleep -Seconds 15
.\status.ps1
```

或（网关探活 200 时 bootstrap 会自动走此路径）：

```powershell
.\bootstrap.ps1 -ApiKey "sk-你的DeepSeek密钥"
```

---

## Steam++ / Watt Toolkit 与 443

- **不是永远不能开**，是 **443 不能同时给两个程序**
- 用 Office 网关时：Steam++ 不能占 443
- 不用网关时：Steam++ 可正常开
- 判断：`status.ps1` 里 :443 的进程名是 `nginx` 还是 `Steam++.Accelerator`

---

## Office 插件（每台电脑都要配）

| 项 | 值 |
|----|-----|
| Gateway URL | `https://llm-gateway.localhost:8443` |
| Token | `sk-office-gateway-test-key` |
| API 格式 | Anthropic |
| 鉴权头 | `x-api-key` |

---

## 仍失败时的日志顺序

1. `.\status.ps1`
2. `logs\service.log`（最近一次 `=== Starting service ===` 之后）
3. `logs\litellm-uvicorn.err.log`
4. `logs\injector-uvicorn.err.log`
5. `nginx\logs\error.log`

管理员重启：

```powershell
Restart-Service -Name ClaudeOfficeGateway -Force
```
