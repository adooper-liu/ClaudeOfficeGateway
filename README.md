# ClaudeOfficeGateway —— 项目解读

> 写给"三个月后回来改东西"的自己：项目是什么、为什么长这样、哪些地方改时要小心。
> 代码细节以 `injector/app.py` 等位置的注释为准（它们就是最权威的"为什么这么写"）；本文档讲的是整体地图。

---

## 一、这是什么

一个**本地自托管的 LLM 网关**。核心目标：**让闭源的 Microsoft Office Copilot/AI 插件能够使用非 Anthropic、非 Microsoft 的第三方 LLM（当前是 DeepSeek）作为后端**。

它解决两个根本问题：

1. **Office 插件是闭源的**，没法改它去适配其他供应商，所以网关必须在中间层"伪装"成 Anthropic Messages API，让插件从头到尾以为自己一直在和 Anthropic 对话。
2. **DeepSeek 只原生支持 `web_search` 这一个服务端工具**（Anthropic 标准的 `web_search_20250305`），其他能力（天气、网页正文抓取）需要网关自己实现"客户端工具编排"——`stop_reason=tool_use` → 自己执行 → 回填 `tool_result` → 重新问模型。

---

## 二、整体架构

```
┌──────────────────┐
│ Office 插件/     │  客户端看到的入口
│ WebView2 浏览器   │  https://llm-gateway.localhost:8443（Anthropic 兼容协议）
└────────┬─────────┘
         │ HTTPS:8443（自签证书，已导入本机"受信任的根证书颁发机构"）
         ▼
┌──────────────────┐
│ Nginx            │  TLS 终止 + 反向代理；超时 220s（与 LiteLLM 对齐）
│ (nginx.exe)      │
└────────┬─────────┘
         │ HTTP:8100
         ▼
┌──────────────────────────────────────────────────┐
│ injector/app.py（FastAPI/uvicorn，845 行）        │
│ ── 请求体改造（响应策略两套） ──────────────────── │
│ ① web_search 工具自动注入（DeepSeek 原生支持）    │
│ ② skills/*.md 命中触发词 → 追加到 system 字段    │
│ ③ get_weather / web_fetch：本地工具编排闭环      │
│ ── 响应策略 ───────────────────────────────     │
│ 普通请求：字节级透传（流式 SSE 体验不变）         │
│ 客户端工具触发：自建响应（必须手动加 CORS 头！）  │
└────────┬─────────────────────────────────────────┘
         │ HTTP:8000
         ▼
┌──────────────────┐
│ LiteLLM          │  协议网关：Anthropic↔OpenAI/其他
│ (litellm.exe)    │  master_key=sk-office-gateway-test-key
└────────┬─────────┘
         │ HTTPS
         ▼
┌──────────────────┐
│ DeepSeek         │  api.deepseek.com/anthropic
│ (实际模型)       │  当前统一用 deepseek-v4-flash
└──────────────────┘
```

**三进程职责清晰**：Nginx（TLS+路由）、injector（请求体改造+客户端工具编排）、LiteLLM（上游协议网关）。任何一进程出问题整套就瘫，所以 `start.ps1` 的健康检查同时盯三个端口的"自我所有权"。

---

## 三、Injector 的四大职责（`injector/app.py`）

项目里最复杂的组件，大部分"魔法"都在这一层。`app.py` 顶部的三段职责注释就是最权威的设计说明，改之前先读完。

### 职责 1：web_search 服务端工具注入

- DeepSeek 通过 `/anthropic` 端点原生支持 `web_search_20250305`，**模型自己判断要不要搜索、自己执行、把结果整合进回答**，不需要网关执行。
- 插件不会主动带这个 tool 定义，所以 injector 在转发前**只改请求体**——往 `tools` 数组里补一个 web_search。
- **合并策略**：客户端自带工具 → 合并；已带 web_search → 不重复加。
- **响应完全字节级透传**，不解析、不缓冲、不等待整段生成完毕。流式 SSE 体验与直连 LiteLLM 完全相同。

### 职责 2：客户端工具编排（`get_weather` / `web_fetch`）

- 这两个**不是** DeepSeek 原生支持的，需要走标准 Anthropic 协议：`stop_reason=tool_use` → 客户端执行 → 回填 `tool_result` → 重新问模型。
- Office 插件是闭源不知道怎么处理 `tool_use`，所以**网关代替插件完成整个闭环**——插件从头到尾只看到一个最终文字回答。
- 共享一套通用编排逻辑（`_run_client_tool_loop`），只是触发条件和执行函数（executor）不同：
  - `get_weather`：命中天气关键词 → 查 wttr.in
  - `web_fetch`：最后一条用户消息里出现 URL → 用 trafilatura 抓正文（过滤导航栏/广告噪音）

**三个关键工程坑**（改这一层之前必读，代码注释里反复强调过）：

1. **只有命中触发条件的请求才拿到对应工具的定义**——这样 `tool_use` 永远不会出现在普通对话里把插件晾死。`CLIENT_TOOL_MAX_ROUNDS = 6`：3 轮太少，正经资料查证可能连抓好几个页面（不同站点、不同 URL 形式），实测容易撞限；撞限后如果处理不当未执行的 `tool_use` 会被透传给插件，插件不认识我们的自定义工具就报 `No implementation for web_fetch`。
2. **流式降级策略**：客户端要求流式时，绝不能等整个工具循环（通常 2~4 秒：2 次上游调用 + 1 次实际工具查询）跑完才开始往客户端发字节。**修复方式**：立刻回吐 `message_start` 占位，紧接着回吐**一段真实可见的文字**（不是纯 SSE 注释！），后台跑工具循环时用 `: keep-alive` 心跳兜底保活，循环结束后再发真实内容和 `message_stop`。原因：实测发现某些客户端"卡住"的判断依据是"多久没收到真实内容"而非"多久没收到字节"，纯注释心跳会被误判为死连接触发重试，重试又得跑同样耗时的循环，于是无限重试永远连不上（对应用户反馈的"Unable to connect"/反复"Working on it"）。
3. **自建响应必须手动加 CORS 头**（`_CORS_HEADERS = {"access-control-allow-origin": "*"}`）：透传路径能自动带上 `access-control-allow-origin`（因为直接转发 LiteLLM 自己的响应头），但 `JSONResponse` / `StreamingResponse` 全新构造默认无 CORS 头——浏览器 `fetch()` 跨域会直接拦截在网络层，表现为插件里的"Unable to connect"，但 `curl` 测试完全正常（CORS 是浏览器独有检查，curl 不管）。**这是最容易漏、也最难排查的坑，新增自建响应时务必带上。**

### 职责 3：skills/*.md 注入

- Anthropic 官方 Skills 依赖容器和代码执行，DeepSeek 不支持 `code_execution`，所以原生 Skills 走不通。
- 退而求其次：skill 本质就是"一段注入上下文的领域指令"，直接**追加到 `system` 字段**就行。
- `skills/*.md` 的 frontmatter 用 `triggers` 声明触发词，请求进来时**子串匹配**对话里的用户消息，命中就追加正文。
- 走的是"只改请求体、响应完全透传"的快速通道，无额外往返延迟，也不会踩到职责 2 那一整套坑。
- **文件按 mtime 热加载**，改完 markdown 无需重启服务。
- 与"插件自带 skill"的差异详见 [`docs/gateway-skills.md`](./gateway-skills.md)：网关 skill 不会出现在 UI 列表、没有斜杠命令、不能口头点名（除非触发词碰巧出现在那句话里），纯粹靠关键词子串匹配自动带上。

### 职责 4：透传（默认路径）

- 所有不含触发关键词/URL 的请求完全字节级透传，无性能/体验回退。
- 这是"基线"，任何对请求体的改造都必须保证不影响这条路径。

### 启用开关（环境变量）

```
GATEWAY_ENABLE_WEB_SEARCH（默认 1）
GATEWAY_ENABLE_WEATHER    （默认 1）
GATEWAY_ENABLE_WEB_FETCH  （默认 1）
GATEWAY_ENABLE_SKILLS     （默认 1）
```

设为 `0` 时对应能力原样透传关闭，**排障时第一步永远是先关掉怀疑的那一层**确认问题边界。

---

## 四、运维/部署脚本（PowerShell）

### `bootstrap.ps1` —— 一键迁移/自举

把整个文件夹复制到新电脑后运行，自动完成：检测 Python、重建 venv、安装 **`litellm[proxy]`**（含 FastAPI pin）、创建 **nginx\temp**、导入自签 CA、注册/更新 Windows 服务、探活。

- **一次成功清单**：[`docs/migration-checklist.md`](docs/migration-checklist.md)
- **完整移植说明**：[`docs/portability.md`](docs/portability.md)
- **踩坑技能（Agent）**：[`.cursor/skills/gateway-debugging-pitfalls/SKILL.md`](.cursor/skills/gateway-debugging-pitfalls/SKILL.md)

### `status.ps1` —— 只读体检

不启停服务。看服务状态、三端口、injector 健康检查、最近错误、OK/DEGRADED/DOWN。移植后用它确认新电脑真的能连。

### `start.ps1` —— 启动/守护

按顺序启动三个进程，每一步都有"端口被**自己**的进程持有才算成功"的判断。

**单实例互斥锁**（`Global\ClaudeOfficeGateway_start_ps1`）：防止睡眠唤醒等场景下两份脚本同时跑导致 split-brain（一个进程占了端口另一个变成孤儿，没有任何东西会重启或清理它）。

**进程树清理**（`Stop-ProcessTree`）：LiteLLM 是 pip 生成的 launcher shim，会 fork 多层 python.exe，Windows 不杀子进程，必须用 WMI 父/子链路遍历全树 kill。同时 belt-and-braces 用 `Stop-Process` 直接杀根 PID（不走 WMI，避免 WMI 偶发空结果问题）。

**`Test-PortOwnedBySelf`**：检查端口时**不只是"有人在听"，而是"是我们这个实例启动的进程在听"**——通过进程的 `StartTime` 与 `$script:StartedAt` 比较实现。端口查询用 **`netstat -ano`**（`Get-ListeningPid`），不用 WMI / `Get-NetTCPConnection`（本机曾间歇返回空导致误杀）。

**健康检查**：每 5s 轮询三个端口，连续 3 次不归自己所有 → throw 让 SCM 重启。

**配置注入**：从进程/系统环境变量读 `LLM_GATEWAY_API_BASE` / `API_KEY` / `PROVIDER`，替换 `litellm\config.yaml` 里的 `__LLM_GATEWAY_*__` 占位符后写到 `$env:TEMP`（**BOM-less UTF-8**，Windows PowerShell 5.1 默认 `Set-Content -Encoding utf8` 会写 BOM，YAML/Nginx 解析器会拒）。

**关键参数 & 为何这么设**：

| 参数                    | 值                   | 为什么                                                       |
| ----------------------- | -------------------- | ------------------------------------------------------------ |
| `--max_tokens`          | 4096                 | 默认 512 太小：推理类请求的思考过程会先耗光预算，导致 `stop_reason=max_tokens` 且 `content` 为空（客户端表现为"无响应/连接错误"）。仅在客户端未显式带 `max_tokens` 时生效。 |
| `--request_timeout`     | 180                  | 复杂推理响应慢。                                             |
| `proxy_*_timeout` | 220s                 | 必须 ≥ LiteLLM 的 `--request_timeout`，否则 Nginx 先于 LiteLLM 主动断开，客户端收到"连接错误"（Nginx 默认仅 60s）。 |
| `proxy_buffering off`   | —                    | 关闭响应缓冲，允许流式（SSE）边生成边转发。                  |
| `--debug` 陷阱          | `$env:DEBUG = $null` | 全局 `DEBUG=release` 会被 LiteLLM 误解析为 `--debug release` 然后 abort，清掉再启。 |

### `setup-service.ps1` —— 注册 Windows 服务（288 行）

用 `nssm/nssm.exe` 注册成 Windows 服务，开机自启 + 崩溃自动重启 + 用专门的 `gatewayUser` 跑（隔离权限，避免服务跑在管理员账户下）。

### `setup-scheduled-task.ps1` —— 注册定时任务

给 `tools/daily_briefing.py`（每日股票简报脚本）注册 Windows 任务计划，详见 [`docs/daily-briefing-setup.md`](./daily-briefing-setup.md)。

---

## 五、辅助工具链（`tools/`）

完全独立于 Office 插件对话链路，不影响也不依赖 Nginx/LiteLLM 服务。

- **`daily_briefing.py`**（定时任务）：读 `daily_briefing_config.yaml` → `stock_quote.get_quotes()` 抓实时行情 → POST 网关写中文摘要 → `send_email.send_email()` 发邮件。**容错设计**：网关摘要失败时降级用原始行情数据发邮件，保证"每天都能收到行情"这个核心诉求不因网关抖动而彻底失败；但日志里明确标记这次是降级发送。
- **`stock_quote.py`**：腾讯免费公开行情接口，无需注册/无需 API Key。错误类型 `StockQuoteError`。
- **`send_email.py`**：Outlook/Office365 SMTP（需应用密码）。错误类型 `EmailSendError`。

---

## 六、CORS 与证书的关键设计

| 项           | 值                                      | 说明                                                         |
| ------------ | --------------------------------------- | ------------------------------------------------------------ |
| 网关对外 URL | `https://llm-gateway.localhost:8443`         | 浏览器安全上下文必须 HTTPS                                   |
| 自签 CA      | `certs/ca-cert.pem`                     | **必须导入本机"受信任的根证书颁发机构"**，否则 WebView2/Office 拒连 |
| Server 证书  | `certs/localhost.pem` + `localhost.key` | 由上面 CA 签发                                               |
| 鉴权头       | `x-api-key: sk-office-gateway-test-key` | 即 LiteLLM `master_key`                                      |
| 真实上游     | `https://api.deepseek.com/anthropic`    | Anthropic 兼容端点                                           |
| CORS         | `access-control-allow-origin: *`        | 透传路径自动带上；**自建响应必须手动加**（见职责 2 第 3 点） |

---

## 七、当前模型映射（`litellm/config.yaml`）

三个别名（`claude-sonnet-4-6` / `claude-opus-4-6` / `claude-haiku-4-5`）目前**全部映射到同一个 `deepseek/deepseek-v4-flash`**——这是为了让 Office 插件里硬编码的 Claude 模型名能直接用。

切换到其他上游（OpenRouter / NVIDIA / Ollama / Qwen / Kimi …）只需改 `litellm_params.model` 和 `litellm_params.api_base` 两行（`start.ps1` 顶部注释里也强调过），`start.ps1` / `bootstrap.ps1` 不需要动。

---

## 八、相关文档

- [`docs/wrap-up.md`](./wrap-up.md) —— **收官说明：已交付能力 + 不要再砸时间的边界**
- [`docs/gateway-skills.md`](./gateway-skills.md) —— 网关 skill 与插件自带 skill 的差异、何时该写/不该写
- [`docs/migration-checklist.md`](./docs/migration-checklist.md) —— **迁移一次成功检查清单（2026-08-14 实战）**
- [`docs/port-443-decision.md`](./docs/port-443-decision.md) —— **端口 443→8443 决策记录：已迁移（含清单）**
- [`docs/portability.md`](./portability.md) —— 搬到另一台 Windows
- [`docs/daily-briefing-setup.md`](./daily-briefing-setup.md) —— 每日股票简报（非主线）
- `injector/app.py` 顶部职责注释 —— 改 injector 之前的必读
- `start.ps1` 顶部注释 —— 三进程守护逻辑的最权威说明
- `.cursor/skills/gateway-debugging-pitfalls/SKILL.md` —— 已踩坑

---

## 九、改东西前的 checklist

- [ ] 要改的是"请求体"还是"响应"？响应侧默认字节级透传，动之前确认不会破坏这条路径。
- [ ] 新增自建响应？检查是否加了 `_CORS_HEADERS`。
- [ ] 新增客户端工具？想清楚触发条件——别让普通对话里冒出来把插件晾死。
- [ ] 改了超时？三个对齐点：LiteLLM `--request_timeout`、Nginx `proxy_*_timeout`、客户端（Office）端超时——任一不对齐都会出现"客户端先断"的玄学问题。
- [ ] 改了 `config.yaml` 或 `nginx.conf`？`start.ps1` 用占位符运行时渲染（`__LLM_GATEWAY_*__` / `__GATEWAY_ROOT__`），直接改 `nginx.conf` 里的字面量没用。
- [ ] `setx` 设的环境变量不生效？`setx` 写到注册表，新打开的终端/新启动的计划任务才能读到，当前终端读不到——需要新开窗口或重启。
