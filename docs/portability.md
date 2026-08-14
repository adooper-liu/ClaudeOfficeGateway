# 移植与可发行性

> 结论先说：**可以搬到另一台 Windows 电脑，但不是安装包。**  
> 真实形态是「复制项目文件夹 + 管理员跑一次 `bootstrap.ps1`」，再在 Office 插件里填网关地址。  
> 不能做到：双击 MSI、绿色免安装、Mac/Linux、把 `venv` 原样拷过去就能跑。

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
4. 本机 **443 / 8000 / 8100** 没被 IIS、其它 Nginx、旧网关占用。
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

1. 解压/复制到任意目录，例如 `D:\ClaudeOfficeGateway`。
2. 右键 **Windows PowerShell → 以管理员身份运行**（conda 的 `(base)` 提示不等于管理员）。
3. 执行（把密钥换成你的）：

```powershell
cd D:\ClaudeOfficeGateway
Set-ExecutionPolicy -Scope Process Bypass
.\bootstrap.ps1 -Force -ApiKey "sk-你的DeepSeek密钥"
```

脚本会：检测 Python → 重建 venv → 安装 LiteLLM / FastAPI / uvicorn / trafilatura → 导入自签 CA → 调用 `setup-service.ps1` 用 NSSM 注册 `ClaudeOfficeGateway` 服务 → 用 `curl -k` 探活 `https://llm-gateway.localhost/v1/models`。

4. 无论探活是否立刻成功，再跑一次只读体检：

```powershell
.\status.ps1
```

期望 **Verdict: OK**，且 `gateway /models 200`。若服务显示 Running 但 443 没在听，就是以前那种「服务绿、插件 Connection error」的分裂状态，按 `docs/gateway-skills.md` 无关，看 `.cursor/skills/gateway-debugging-pitfalls/SKILL.md` 或直接管理员执行：

```powershell
Restart-Service -Name ClaudeOfficeGateway -Force
.\status.ps1
```

5. 在**新电脑的 Office 插件**里填写（与旧电脑相同）：

| 项 | 值 |
|---|---|
| Gateway URL | `https://llm-gateway.localhost` |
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

- **443 被占用**：公司电脑开了 IIS 或其它 HTTPS 服务时，Nginx 起不来。先改掉冲突，或停掉占用 443 的服务。
- **`llm-gateway.localhost` 解析失败**（少见）：管理员记事本打开 `C:\Windows\System32\drivers\etc\hosts`，加一行 `127.0.0.1 llm-gateway.localhost`。
- **证书过期**：`bootstrap.ps1` 会检查 `ca-cert.pem` 的 NotAfter；过期后本脚本**不会**重新签发，要自己用原签发流程换 `certs\` 再导入。
- **PowerShell 5.1 探活**：旧版 `bootstrap.ps1` 用过 `-SkipCertificateCheck`（只有 PS7 才有）。现已改为 `curl.exe -k`。体检一律用 `.\status.ps1`。
- **美股代码大小写**：`tools/stock_quote.py` 必须是当前仓库这一版（`usAAPL` 不能被压成 `usaapl`）。拷旧备份会把 bug 带回去。
- **injector 依赖**：只装 `litellm`、不装 FastAPI/trafilatura 时，injector 会在 import 阶段就挂，443 永远起不来。现在 `bootstrap.ps1` 与 `setup-service.ps1` 都会装这几样。
- **测试 Token 写死**：`sk-office-gateway-test-key` 是 LiteLLM `master_key`，本机网关用可以；若把 443 暴露到局域网，应先改 `litellm/config.yaml` 里的 `master_key` 并同步改插件 Token。

---

## 建议怎么「发行」给自己用的第二台电脑

1. 打 zip（排除 `venv`、`logs`）。
2. 另传 DeepSeek Key（聊天/密码管理器，不要写进 zip）。
3. 新电脑：装 Python → 管理员 `bootstrap.ps1 -Force -ApiKey ...` → `status.ps1` → 配 Office 插件。
4. 不要做安装包，除非以后真的要给外人用——那时候再单独做签发证书、改 Token、写卸载、处理 443 冲突。
