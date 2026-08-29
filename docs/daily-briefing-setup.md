# 每日股票简报自动化 —— 使用说明

这个功能会每天在固定时间：抓取实时股票行情 → 调用本机网关生成一段中文摘要 → 通过邮件发给你。
它是一条完全独立于 Office 插件对话的自动化脚本链路，不依赖、也不影响 Nginx/LiteLLM 现有的对话服务。

## 涉及文件

| 文件 | 作用 |
|---|---|
| `tools/stock_quote.py` | 调用腾讯免费公开行情接口，抓取实时股价（无需注册、无需 API Key） |
| `tools/send_email.py` | 通过 Outlook/Office365 SMTP 发送邮件 |
| `tools/daily_briefing.py` | 主脚本：串联"抓行情 → 网关生成摘要 → 发邮件"，并写详细日志 |
| `tools/daily_briefing_config.yaml` | 配置文件：股票列表、收件人、邮件主题模板（非敏感信息，可以直接编辑） |
| `setup-scheduled-task.ps1` | 注册/移除 Windows 定时任务 |
| `logs/daily-briefing.log` | 运行日志，每次执行的详细过程和报错都在这里 |

## 第一步：开通 Outlook 的 SMTP 应用密码

如果你的 Outlook/Office365 账号开启了双重验证（大多数个人账号默认开启），普通登录密码无法直接用于 SMTP 发信，需要单独生成一个"应用专用密码"：

1. 登录 <https://account.microsoft.com/security>
2. 找到"应用密码"（App passwords）选项，生成一个新的应用密码
3. 记下这个密码（只会显示一次）

> 如果你的账号是企业版 Microsoft 365 且管理员未启用"基本身份验证 (SMTP AUTH)"，可能需要先联系管理员在租户级别开启，否则会报 `SmtpClientAuthentication is disabled`。

## 第二步：设置环境变量（凭据）

打开**管理员** PowerShell，执行：

```powershell
setx GATEWAY_SMTP_USER "you@outlook.com"
setx GATEWAY_SMTP_PASSWORD "刚才生成的应用密码"
```

`setx` 设置的是持久化的用户级环境变量，写入注册表后：新打开的终端、新启动的计划任务都能读到，但**当前**已经打开的终端读不到——设置后需要新开一个终端窗口/重启一次电脑再继续。

凭据只存在于本机环境变量里，不会出现在仓库文件或对话记录中。

## 第三步：编辑配置文件

打开 `tools/daily_briefing_config.yaml`：

```yaml
stocks:
  - code: "600519"
    name: "贵州茅台"
  - code: "300750"
    name: "宁德时代"

recipients:
  - "请替换成你的收件邮箱@example.com"   # 改成真实收件人

subject_template: "每日股票简报 {date}"
```

- `stocks`：想关注的股票代码，纯数字即可（脚本会自动判断沪/深/北交所前缀）
- `recipients`：收件人邮箱，可以填多个
- 只要 `recipients` 里还残留 `example.com` 占位符，脚本会主动报错拒绝运行，提醒你先填好

## 第四步：手动测试一次

不用等到定时时间，直接手动跑一次，确认整条链路通畅：

```powershell
cd C:\ClaudeOfficeGateway
litellm\venv\Scripts\python.exe tools\daily_briefing.py
```

正常情况下会依次打印：
1. 行情抓取成功，共 N 支股票
2. 网关摘要生成成功
3. 邮件已发送至: xxx@xxx.com

同样的记录也会写入 `logs/daily-briefing.log`。如果某一步失败，日志里会有明确的失败原因（网关未启动 / SMTP 认证失败 / 行情接口异常等），根据提示排查即可。

> 注意：这一步依赖网关（`https://llm-gateway.localhost:8443`）已经在运行中，即执行过 `start.ps1` 或 Windows 服务已启动。如果网关不可用，脚本会自动降级为"直接发送原始行情数据"，仍然能收到邮件，只是没有 AI 生成的摘要文案，并且邮件标题会带上"（降级）"标记。

## 第五步：注册定时任务

确认手动测试成功后，注册每天自动运行：

```powershell
.\setup-scheduled-task.ps1 -Time "08:30"
```

- `-Time` 是每天触发的时间，24 小时制，例如 `"08:30"` 表示每天早上 8:30
- 脚本会先检查环境变量和配置文件是否就绪，没就绪只会给出警告（不会阻止注册），方便你后续再补配置
- 默认以"仅当前用户已登录"的方式运行任务，避免在命令行里保存明文密码；如果你需要电脑没登录也能触发，请用任务计划程序 GUI（`taskschd.msc`）手动把任务改成"不管用户是否登录都要运行"，并按提示保存一次账号密码

## 常用命令

```powershell
# 查看任务状态
Get-ScheduledTask -TaskName ClaudeGateway-DailyBriefing

# 立即手动触发一次（不用等到设定时间）
Start-ScheduledTask -TaskName ClaudeGateway-DailyBriefing

# 查看运行日志
Get-Content C:\ClaudeOfficeGateway\logs\daily-briefing.log -Tail 50

# 移除定时任务
.\setup-scheduled-task.ps1 -Remove
```

## 常见问题

| 现象 | 可能原因 | 处理方式 |
|---|---|---|
| 日志里 `SMTP 认证失败` | 应用密码错误，或账号未开启 SMTP AUTH | 重新生成应用密码；企业账号需管理员开启 SMTP AUTH |
| 日志里 `缺少邮件发送所需的环境变量` | `setx` 设置后没有重启终端/任务 | 重新打开终端或重启电脑后再测试 |
| 日志里 `收件人邮箱还是默认占位值` | 配置文件没改 | 编辑 `tools/daily_briefing_config.yaml` |
| 邮件标题带"（降级）" | 网关调用失败（比如网关服务没启动） | 检查 `https://llm-gateway.localhost:8443` 是否可访问，网关日志见 `logs/service.log` |
| 定时任务到点没触发 | 使用了默认的"仅登录时运行"，但电脑当时锁屏/未登录 | 改成"不管是否登录都运行"（见上文），或调整触发时间避开常见锁屏时段 |
