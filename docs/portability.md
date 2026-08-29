# 移植与可发行性

> 结论先说：**可以搬到另一台 Windows 电脑，但不是安装包。**  
> 真实形态是「复制项目文件夹 + 管理员跑一次 `bootstrap.ps1`」，再在 Office 插件里填网关地址。  
> 不能做到：双击 MSI、绿色免安装、Mac/Linux、把 `venv` 原样拷过去就能跑。

**一次成功检查清单（推荐打印/对照）：** [`docs/migration-checklist.md`](migration-checklist.md)  
**Agent / 排障技能：** [`.cursor/skills/gateway-debugging-pitfalls/SKILL.md`](../.cursor/skills/gateway-debugging-pitfalls/SKILL.md)

---

## 评估（2026-08-14）

| 维度 | 现状 | 说明 |
|---|---|---|
| 目标系统 | 仅 Windows 10/11 x64 | Nginx / NSSM / 服务注册 / 证书存储都按 Windows 写死 |
| 一键程度 | **有管理员 + 已装 Python 时，接近一键** | `bootstrap.ps1` 会重建 venv、装依赖、导证书、注册服务 |
| 路径无关 | 可以 | `start.ps1` 用 `$PSScriptRoot`，Nginx 配置运行时替换 `__GATEWAY_ROOT__` |
| 虚拟环境 | **不能随文件夹复制** | `venv` 里写死了原电脑 Python 路径，`bootstrap.ps1` 会删掉重建 |
| 密钥 | 不在仓库里 | `config.yaml` 只有占位符 `__LLM_GATEWAY_API_KEY__`，必须用 `-ApiKey` 或系统环境变量注入 |
| 证书 | 可随项目复制 | 自签 CA 要导入**新电脑**的「受信任的根证书颁发机构」，否则 Office WebView2 拒连 |
| 主机名 | `llm-gateway.localhost` | 现代 Windows 把 `*.localhost` 指到 127.0.0.1，一般不用改 hosts |
| Office 插件 | **不随网关走** | 闭源，新电脑要自己装插件并改 Gateway URL / Token |
| 每日简报 | 不在一键流程里 | SMTP 密码、收件人要另配，见 `docs/daily-briefing-setup.md` |
| 对外发行 | 不适合当商品安装包 | 依赖 Nginx/NSSM/Python 生态许可；自签证书、明文测试 Token、本机 443 独占 |

**和「真正可发行产品」的差距：** 没有打包器、没有引导装 Python、没有静默安装、没有卸载程序把证书/环境变量清干净。对「自己再用一台办公电脑」够用；对「发给客户双击安装」不够。

---

## 新电脑前置条件

1. Windows 10/11 64 位，能联网（装 pip 包、下 NSSM、调 DeepSeek）。
2. **Python 3.10–3.14**（含），安装时勾选 *Add python.exe to PATH*。  
   没有 Python 时 `bootstrap.ps1` 会直接退出并给出下载地址。
3. **管理员 PowerShell**（导入根证书 + 注册 Windows 服务）。
4. 本机 **8443 / 8000 / 8100** 没被 IIS、其它 Nginx、旧网关占用。
5. 一个有效的 **DeepSeek API Key**（当前 `litellm/config.yaml` 走 `api.deepseek.com/anthropic`）。

不需要：Visual Studio、WSL、Docker。

---

## 从本机拷什么、别拷什么

**要拷（整个项目目录即可，路径随意，不必仍是 `C:\ClaudeOfficeGateway`）：**

- `start.ps1` / `stop.ps1` / `bootstrap.ps1` / `setup-service.ps1` / `status.ps1`
- `injector\` `tools\` `skills\` `docs\` `certs\` `nssm\`（有 `nssm.exe` 更好，没有会现下）
- `nginx\`（**必须含 `nginx.exe` 及 conf**，这是预编译二进制，bootstrap 不会装 Nginx）
- `litellm\config.yaml`（不要拷 `litellm\venv`）

**不要依赖拷过去的：**

| 路径 | 原因 |
|---|---|
| `litellm\venv\` | 写死原机 Python 路径，过去必坏；bootstrap 会删重建 |
| `logs\` | 体积大且无用，还可误导排障 |
| `.cursor\` / 编辑器缓存 | 与运行无关 |

密钥、SMTP 密码本来就不在文件夹里，拷贝不会泄漏；新机器上要重新注入。

建议在**旧电脑**先打一份干净压缩包（排除 venv 和 logs）：

```powershell
Compress-Archive -Path C:\ClaudeOfficeGateway\* -DestinationPath $env:USERPROFILE\Desktop\ClaudeOfficeGateway.zip -Force
# 若 venv 很大，先删或排除后再压：不要把 litellm\venv 打进去
```

更干净的做法：用资源管理器复制文件夹，到新电脑后若看到 `litellm\venv` 也不必手动删，`bootstrap.ps1` 会处理。

---

## 一键安装（新电脑）

> **2026-08-14 实战总结：** 完整踩坑表见 [`migration-checklist.md`](migration-checklist.md)。下面是最短路径。

### 迁移前 30 秒预检

1. **管理员 PowerShell**（标题含「管理员」；`(miniconda3)` ≠ 管理员）
2. **退出 Steam++** 或确认 443 空闲：`netstat -ano | findstr "LISTENING" | findstr ":8443 "`
3. 准备好 **DeepSeek API Key**

### 安装

1. 解压/复制到任意目录，例如 `D:\ClaudeOfficeGateway`。
2. 右键 **Windows PowerShell → 以管理员身份运行**。
3. 执行（把密钥换成你的）：

```powershell
cd D:\ClaudeOfficeGateway
Set-ExecutionPolicy -Scope Process Bypass
.\bootstrap.ps1 -Force -ApiKey "sk-你的DeepSeek密钥"
```

脚本会：检测 Python → 重建 venv → 安装 **`litellm[proxy]`** + FastAPI（pin `<0.140.7`）+ injector 依赖 → 创建 **nginx\temp\*** → 导入自签 CA → 注册/更新 Windows 服务 → `curl -k` 探活。

> 若网关**已在跑**且探活 200，仅传 `-ApiKey` 时 bootstrap **不会删服务重装**，只写入系统环境变量并重启——避免 nssm exit 5。

4. 体检（**必做**）：

```powershell
.\status.ps1
```

期望 **Verdict: OK**，且 `gateway /models 200`。若服务显示 Running 但 8443 没在听，看 [`migration-checklist.md`](migration-checklist.md) 症状表，或管理员执行：

```powershell
Restart-Service -Name ClaudeOfficeGateway -Force
.\status.ps1
```

5. 在**新电脑的 Office 插件**里填写（与旧电脑相同）：

| 项 | 值 |
|---|---|
| Gateway URL | `https://llm-gateway.localhost:8443` |
| Token | `sk-office-gateway-test-key` |
| API 格式 | Anthropic |
| 鉴权头 | `x-api-key` |

插件不会因为你拷了网关文件夹而自动改配置。

---

## 可选：每日股票简报

网关对话能用之后，简报仍要单独配（SMTP 在用户环境变量里，不会随文件夹走）：

1. 按 `docs/daily-briefing-setup.md` 设置 `GATEWAY_SMTP_USER` / `GATEWAY_SMTP_PASSWORD`。
2. 改 `tools/daily_briefing_config.yaml` 的股票和收件人。
3. 管理员执行 `.\setup-scheduled-task.ps1`。

不配简报不影响 Office 对话。

---

## 可选：只准备环境、先不注册服务

适合先手动 `.\start.ps1` 看日志：

```powershell
.\bootstrap.ps1 -Force -SkipService -ApiKey "sk-你的DeepSeek密钥"
.\start.ps1
```

确认无误后再：`.\setup-service.ps1 -ApiKey "sk-你的DeepSeek密钥"`。

---

## 卸掉（新电脑不要了）

管理员 PowerShell：

```powershell
cd D:\ClaudeOfficeGateway
.\setup-service.ps1 -Uninstall
```

证书仍留在「受信任的根证书颁发机构」里，一般可不管。若要删：`certlm.msc` → 受信任的根证书颁发机构 → 找到本项目 CA（`certs\ca-cert.pem`）删除。系统环境变量 `LLM_GATEWAY_API_KEY` 可在「系统属性 → 环境变量」里删。

---

## 一键流程覆盖不到、需要心里有数的点

完整 **症状 → 原因 → 处理** 表：[`migration-checklist.md`](migration-checklist.md)。

要点摘要：

- **443 被占用**：常见 **Steam++ / Watt Toolkit**（`Steam++.Accelerator`）→ curl HTTP 500。用网关时退出 Steam++；不是永远不能开 Steam++，是不能同时占 443。
- **`litellm[proxy]` + FastAPI pin**：只装 `litellm` → 8000 起不来（缺 `backoff`）；FastAPI ≥0.140.7 → `get_flat_dependant` 崩溃。脚本已 pin，勿手升 FastAPI。
- **`nginx\temp\` 缺失**：换路径后 Nginx 绑不上 443；bootstrap/start 已自动创建。
- **管理员 vs conda**：nssm exit 5 = 未提权；网关已 OK 时只写 `LLM_GATEWAY_API_KEY`，勿重装服务。
- **`-ApiKey` 必传**：否则 `/v1/models` 200 但对话鉴权失败。
- **`prisma` 日志噪音**：status 探活引起，非服务崩溃（已修复探活方式）。
- **`llm-gateway.localhost` 解析失败**（少见）：hosts 加 `127.0.0.1 llm-gateway.localhost`。
- **证书过期**：bootstrap 会警告；过期需自行换 `certs\` 再导入。
- **injector 依赖**：fastapi / uvicorn / trafilatura / pyyaml 缺一不可。
- **测试 Token**：`sk-office-gateway-test-key` 仅适合本机；暴露到局域网前先改 `master_key`。

---

## 建议怎么「发行」给自己用的第二台电脑

1. 打 zip（排除 `venv`、`logs`）。
2. 另传 DeepSeek Key（聊天/密码管理器，不要写进 zip）。
3. 新电脑：装 Python → 管理员 `bootstrap.ps1 -Force -ApiKey ...` → `status.ps1` → 配 Office 插件。
4. 不要做安装包，除非以后真的要给外人用——那时候再单独做签发证书、改 Token、写卸载、处理 443 冲突。
