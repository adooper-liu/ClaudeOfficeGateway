# ClaudeOfficeGateway —— 收官说明

> 日期：2026-08-14。本文是项目封板后的总览：**已经交付什么、日常怎么用、以及不要再往哪些方向砸时间。**  
> 改代码前仍以 `injector/app.py` 顶部注释和 `.cursor/skills/gateway-debugging-pitfalls/SKILL.md` 为准。

---

## 一句话

本项目是一台 **Windows 本机网关**：让闭源 Office 插件把 DeepSeek 当成 Anthropic 来用，并在网关侧补上插件沙箱没有的联网查询。对话工具清单已经到顶，继续加同类能力是浪费。

插件配置：

| 项 | 值 |
|---|---|
| URL | `https://llm-gateway.localhost:8443` |
| Token | `sk-office-gateway-test-key` |
| 格式 | Anthropic，头 `x-api-key` |

体检：`.\status.ps1`（期望 Verdict **OK**）。  
重启（管理员）：`Restart-Service -Name ClaudeOfficeGateway -Force`。

---

## 已经交付（到此为止）

| 能力 | 实现 | 说明 |
|---|---|---|
| Anthropic 伪装 | Nginx 443 → injector 8100 → LiteLLM 8000 → DeepSeek `/anthropic` | 插件三个 Claude 别名都映射到 `deepseek-v4-flash` |
| `web_search` | 只改请求体，响应透传 | DeepSeek 原生，不要再包一层搜索 |
| `get_weather` | 客户端工具循环 | wttr.in |
| `web_fetch` | 同上 | trafilatura；电商站常 403，应退回搜索快照 |
| `get_stock_quote` | 同上 | 腾讯行情；美股必须 `usAAPL`（前缀小写+代码大写） |
| `get_fx_rate` | 同上 | 新浪外汇，失败回退日终源 |
| 网关 skill 框架 | `skills/*.md` 热加载 | **空目录**；只给插件加不进去的内部 SOP |
| Windows 服务 | NSSM + `start.ps1` | 开机自启、崩溃重启、三端口自检 |
| 移植 | `bootstrap.ps1` | 复制文件夹 + 管理员一键，不是安装包 |
| 体检 | `status.ps1` | 只读；只显示**本次启动之后**的错误 |

每日简报 + SMTP 代码还在，**默认不要当正在用的功能**（收件人仍是占位，任务空跑会失败）。需要早报再配，见 `docs/daily-briefing-setup.md`。

---

## 不要触及的边界（避免资源浪费）

下面这些已经论证过：**做了插件也用不上、或会重蹈已踩的坑、或和现有能力重复。** 没有新的产品约束变化，就不要立项。

### 1. 不要再加客户端工具

对话里合格的工具已经齐了。每多一个，就要再付：关键词触发、SSE 占位、心跳、CORS、轮次上限、未完成 `tool_use` 剥离。

**不要做：**

- 再抓网页 / PDF / 无头浏览器（`web_fetch` 换皮，亚马逊 403 照旧）
- 任意 HTTP、代码执行（DeepSeek 没有 `code_execution`；在本机跑模型生成的代码风险高）
- 对话里 `send_email`（模型可能误发）
- 对话里定时任务、写 `.bas` / 可下载文件（插件沙箱拿不到网关磁盘上的文件）
- 汇率/股价的第二个数据源「增强」（现有接口够用，排障成本更高）

例外只有一种：又一个**短 JSON、有稳定公开接口、无副作用**的查询，并且现有五个都不够。默认当没有这种需求。

### 2. 不要在本网关做 MCP / Connectors / 查库

- 插件「有没有 Connectors」是**闭源产品**决定的，网关挂 MCP server **不会**出现在插件菜单里。
- 上游 DeepSeek **不支持 MCP**。LiteLLM/Kong 聚合了也转不过去。
- 查库用 Power Query 或导出 CSV；要完整 MCP 用 Claude Desktop / Claude Code。
- 自建 Excel 加载项（`D:\Github\claude-excel`）是另一条产品线，**不要把 MCP/查库需求 rec 进本网关**。

### 3. 不要用网关 skill 去模仿插件 skill

- 插件列表、斜杠命令 `/product-info-search`、When to use：网关 **做不到**，注入 system 也不会出现在 UI。
- 不要再写「商品数据提取」这类和插件 `product-info-search` 重叠的 markdown（已经删过一次）。
- `skills/` 只放公司内部 SOP（选品红线、报表口径）。没有内部规范就保持空。
- 「告诉模型网关有 web_fetch」不要写成 skill，工具注入已经够了。

### 4. 不要动插件做不到、网关也补不上的层

闭源插件沙箱：没有 `fetch`、没有外网。网关再稳，**插件自己执行的 JS 仍然没网**。不要为「插件说自己没网」去改路由——流量已经走网关。

VBA 宏生成、工作簿格式、批注、回读：插件自己的事。网关不要重写一套表格规范。

### 5. 不要把运维做成平台

`status.ps1` + NSSM 自愈 + 日志文件够用。不要上 Prometheus、运维 Web、告警邮件、第二套健康检查服务。那是多一个要维护的进程。

不要在普通权限终端里反复 `Restart-Service` 失败后改架构；需要重启就用管理员窗口。

### 6. 不要当商品安装包继续打磨

`bootstrap.ps1` 对「自己第二台 Windows」够了。不要做 MSI、引导装 Python、静默安装、跨 Mac/Linux，除非明确要给外人发行（目前不值得）。

不要复制 `litellm\venv` 当绿色版——路径写死，必坏。

### 7. 不要改「看起来能优化」但会拆掉透传的路径

- 普通对话必须 **字节级透传 SSE**。不要为了日志/审计去缓冲整段响应。
- 自建响应必须带 `_CORS_HEADERS`。缺了插件只显示 Connection error，curl 却正常。
- 客户端工具触发必须扫**全部历史用户消息**（`_all_user_text`），不要改回「只看最后一句」。
- 不要把未完成的 `get_weather` / `web_fetch` / `get_stock_quote` / `get_fx_rate` 的 `tool_use` 漏给插件。
- 不要用 WMI 做端口健康检查（已换成 StartTime / netstat 路线）。
- 含中文的 `.ps1` 必须 UTF-8 BOM；Nginx 运行时配置必须 **无 BOM**。

### 8. SMTP / 每日简报：代码留着，不要当主线

未配置收件人前，计划任务每天空跑报错。不需要早报就卸任务，不要「顺便」把发信接到对话。

```powershell
Unregister-ScheduledTask -TaskName ClaudeGateway-DailyBriefing -Confirm:$false
```

---

## 允许再动的（很窄）

| 可以 | 不可以理解成 |
|---|---|
| 修现有五个工具的稳定性（超时、大小写、403 文案） | 再发明第六个工具 |
| `skills/` 里加**内部**规范 | 复制插件已有 skill |
| 配通或卸掉每日简报 | 对话里发邮件 |
| 按 `docs/portability.md` 搬到第二台 Windows | 做成安装包 |
| 改 `litellm/config.yaml` 换上游模型 | 为换模型重写 injector |

排障第一刀：`.\status.ps1`。需要排除某一层时，把对应 `GATEWAY_ENABLE_*=0`（见 `injector/app.py` 顶部），不要同时改五处。

---

## 日常命令

```powershell
.\status.ps1
# 管理员：
Restart-Service -Name ClaudeOfficeGateway -Force
```

新电脑：`.\bootstrap.ps1 -Force -ApiKey "sk-..."` → `.\status.ps1` → 插件填 URL/Token。

---

## 文档索引

| 文档 | 用途 |
|---|---|
| 本文 `docs/wrap-up.md` | 封板结论与禁止事项 |
| `docs/project-overview.md` | 架构与改代码 checklist |
| `docs/gateway-skills.md` | 网关 skill 何时写、何时不写 |
| `docs/portability.md` | 搬到另一台电脑 |
| `docs/daily-briefing-setup.md` | 仅在你真要早报邮件时 |
| `.cursor/skills/gateway-debugging-pitfalls/SKILL.md` | 已踩坑，改 start.ps1 / injector 前必读 |

另：`D:\Github\claude-excel` 是开源自建加载项，需求应在那边做，不要回流到本网关。
