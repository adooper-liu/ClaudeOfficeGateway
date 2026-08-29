# 端口 443 决策记录

> **⚠️ 更新（2026-08-30）：已决定迁移端口 —— 443 → 8443。**
> 功能代码（`nginx/nginx.conf`、`start.ps1`、`status.ps1`、`bootstrap.ps1`、`setup-service.ps1`）已全部改为 8443。下方「若真要迁端口」一节即本次执行的迁移清单；其余内容保留为当时的决策分析。

> **用途**：记录「443 能不能改、为什么现在不改、要改得动哪几处」的结论，避免每次跟 Steam++ 抢 443 时重新调研。
> **结论日期**：2026-08-28。
> **读者**：想迁移端口，或排查「443 被占 / curl HTTP 500 / 服务起不来」的人。

---

## 结论（已定）

**保持 443 不动。** 443 冲突的标准解法是「用网关时退出 Steam++」，不是换端口。

理由：换端口要动的不是一处，而是散落 `nginx.conf` + `start.ps1` + 插件 URL 的 **5+ 处硬编码**；而冲突根因（Steam++ 占 443）退出即可解决，成本为零。这是「退出 Steam++」先于「迁移端口」的取舍。

---

## 为什么 443 不是单一配置

网关对外 URL 是 `https://llm-gateway.localhost`——**不带端口号 = 默认 443**。链路：

```
Office 插件 → Nginx(443 TLS) → injector(8100) → LiteLLM(8000) → DeepSeek /anthropic
```

「浏览器安全上下文必须 HTTPS」是要求 **HTTPS 方案**，不是要求 **443 这个端口**——自签证书签给的是域名（`llm-gateway.localhost`），跟端口无关，换成 8443 之类同样成立。所以**技术上可改**，只是改动点零散。

---

## 现状（2026-08-28 实测）

- 服务名 `ClaudeOfficeGateway`（显示名 "Claude Office LLM Gateway"），当前 **Stopped**。
- 443 实际被 **Steam++.Accelerator（Watt Toolkit）** 占用，**不是** nginx——所以服务起不来时，`curl https://llm-gateway.localhost` 会返回 Steam++ 的 HTTP 500。

---

## 若真要迁端口（已于 2026-08-30 执行）

**真正「改端口号」的必改点 = 8 处**（nginx.conf 1 + start.ps1 4 + status.ps1 3）。443 是散落字面量，没有统一变量，漏一处就出问题。

### 必改（端口号字面量）

| 位置 | 内容 |
|---|---|
| `nginx/conf/nginx.conf:11` | `listen 443 ssl;` |
| `start.ps1:337` | 443 占用自检 `Get-ListeningPid -Port 443` |
| `start.ps1:366` | Nginx 绑定等待 `Test-PortOwnedBySelf -Port 443` |
| `start.ps1:414` | 健康检查判定 `$nginxUp = Test-PortOwnedBySelf -Port 443` |
| `start.ps1:440` | 退出清理 `$pid443 = Get-ListeningPid -Port 443` |
| `status.ps1:115` | 探测端口表 `@{ Port = 443; Role = "Nginx (plugin HTTPS)" }` |
| `status.ps1:177` | Verdict 判定 `$allPorts = $portUp[443] -and $portUp[8000] -and $portUp[8100]` |
| `status.ps1:186` | DEGRADED 缺失报告 `if (-not $portUp[443]) { $missing += "443/nginx" }` |

### 必改（URL 不带端口 = 默认 443，迁后加 `:8443`）

| 位置 | 内容 |
|---|---|
| `start.ps1:381-382` | 测试提示 `https://llm-gateway.localhost/v1/models` |
| `status.ps1:63` | HTTP 探活 curl `https://llm-gateway.localhost/v1/models` |
| `bootstrap.ps1:227,267,272,289` | 探活/自检 curl `https://llm-gateway.localhost` |
| `setup-service.ps1:304,315` | 提示 + curl `https://llm-gateway.localhost` |
| Office 插件 Gateway URL | UI 手填，每台机器配 |

### 可不动（日志/注释，但不改会误导）

- `start.ps1` 日志/throw 字符串：342、343、346、371、376、418、421
- `start.ps1` 注释：26、173、333、334、436
- `status.ps1:153` 日志「HTTPS 443 reachable」

**坑**：README「改东西前的 checklist」已强调——`start.ps1` 用占位符运行时渲染 `nginx.conf`（`__GATEWAY_ROOT__`），直接改 `nginx.conf` 字面量不够；`start.ps1` 里那 4 处 `-Port 443` **和 `status.ps1` 里那 3 处 `443` 必须一起改**，否则「服务起来了但健康检查/status 一直在等 443，SCM 反复重启」。

---

## 标准解法（退出 Steam++，保留 443）

1. 退出 Steam++（Watt Toolkit），或关掉它的 HTTPS 加速——**不是永远不能开 Steam++，是 443 不能同时给两个程序**。
2. 确认 443 空闲：
   ```powershell
   netstat -ano | findstr "LISTENING" | findstr ":443 "
   ```
3. 启动网关（管理员 PowerShell）：
   ```powershell
   Restart-Service -Name ClaudeOfficeGateway -Force
   .\status.ps1
   ```
4. `status.ps1` 里 `:443` 的进程名应为 `nginx`（不是 `Steam++.Accelerator`），`Verdict: OK`。

---

## 相关文档

- [migration-checklist.md](./migration-checklist.md) —— 迁移实战清单，含「Steam++ / Watt Toolkit 与 443」症状表
- [portability.md](./portability.md) —— 搬到另一台 Windows 时的 443 冲突说明
