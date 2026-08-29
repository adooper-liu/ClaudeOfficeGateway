---
name: gateway-debugging-pitfalls
description: >-
  Known pitfalls and root-cause patterns for the ClaudeOfficeGateway project
  (Nginx + injector/app.py + LiteLLM + DeepSeek Anthropic-compatible endpoint,
  registered as a Windows Service via NSSM). Covers PowerShell/Windows service
  encoding and process-management traps, DeepSeek tool-calling capabilities
  and limits, and CORS/streaming bugs specific to the injector's client-side
  tool-loop (get_weather-style features). Use whenever modifying start.ps1,
  stop.ps1, setup-service.ps1, nginx.conf, or injector/app.py, or when
  debugging "Unable to connect", service restart loops, migration/bootstrap to a
  new Windows machine or path, or a client tool (get_weather, web_fetch, get_stock_quote, get_fx_rate, etc.) that the model reports as "unavailable".
---

# ClaudeOfficeGateway Debugging Pitfalls

Architecture: Office plugin (browser WebView, `fetch()`) → Nginx (443, TLS)
→ injector (`injector/app.py`, port 8100, FastAPI) → LiteLLM (port 8000)
→ DeepSeek Anthropic-compatible endpoint. All three processes are supervised
by `start.ps1`, wrapped as one Windows Service (`ClaudeOfficeGateway`) via
NSSM.

## 1. Windows Service / PowerShell traps

- **A raw PowerShell script cannot be registered directly as a Windows
  Service** (violates the SCM protocol, fails with error 1053). Always wrap
  it with **NSSM** (`nssm install <name> powershell.exe -File start.ps1`).
- **NSSM's own non-fatal stderr output gets escalated into a fatal
  `NativeCommandError`** by PowerShell when `$ErrorActionPreference = "Stop"`
  is set. Call NSSM through a wrapper that redirects stderr to a file instead
  of letting PowerShell capture it directly (`Invoke-Nssm` pattern).
- **UTF-8 files without a BOM get misread by PowerShell 5.1** when the
  system ANSI codepage is GBK (common on Chinese Windows) — Chinese
  characters in comments/strings corrupt the file, causing syntax errors
  (`Missing closing '}'`, `UnexpectedToken`) or, in `nginx.conf`, "unknown
  directive" errors. Any `.ps1` or `.conf` file containing Chinese text must
  be saved with a **UTF-8 BOM**.
- **WMI (`Get-CimInstance`/`Get-WmiObject`) process/service queries are
  unreliable on some machines** — intermittent failures cause false
  "unhealthy" reports in health-check loops, triggering unnecessary
  restarts. Prefer `Get-Process` + **`netstat -ano`** for port ownership
  (`Get-ListeningPid` / `Test-PortOwnedBySelf` in `start.ps1`; `status.ps1`
  also uses netstat). Identify "our" process by comparing `StartTime`
  against `$script:StartedAt`, not by walking a WMI process tree.
- **Concurrent `start.ps1` instances race for ports 443/8000/8100**
  (e.g. two instances launched around system wake/boot), causing one
  instance's Nginx to silently fail to bind 443 while an orphaned,
  unsupervised process from the other instance holds it. Use a **global
  named `System.Threading.Mutex`** at the top of `start.ps1` so only one
  instance ever runs; release it in `finally`.
- When killing a process tree, **kill the root process directly first**,
  then discover/kill descendants — don't rely solely on WMI traversal to
  find the root, since a flaky WMI call can leave the root alive and orphan
  the whole tree.
- `sc.exe config <svc> timeout= 300` is not a valid `sc.exe` argument —
  service start timeout must be changed via the registry
  (`HKLM\SYSTEM\CurrentControlSet\Control\ServicesPipeTimeout`), not `sc.exe`.

## 2. DeepSeek Anthropic-compatible endpoint (via LiteLLM)

- DeepSeek's `/anthropic` endpoint natively supports Anthropic's **server-side**
  `web_search_20250305` / `web_search_20260209` tool — DeepSeek's own servers
  search and integrate results in a single pass, transparent to us. Just
  inject the tool definition into `tools`; no orchestration needed, no extra
  latency risk, response is a normal single-pass stream.
- It does **not** support `web_fetch` (any variant), code execution, MCP, or
  computer use — confirmed via DeepSeek's own compatibility docs. Only the
  two web-search tool types work as server-side tools.
- A **client-side custom tool** (e.g. `get_weather`, or a future `web_fetch`)
  requires the full Anthropic tool_use/tool_result protocol to be
  orchestrated **by us**: detect `stop_reason == "tool_use"`, execute
  server-side, feed `tool_result` back, ask again. This is inherently slower
  (2+ extra upstream round trips) and is the source of every bug in §3.
- If tool_result pairing breaks (e.g. wrong `tool_use_id`, or a request gets
  reordered), LiteLLM/DeepSeek returns `No tool output found for tool call`.
  Route tool-using traffic through DeepSeek's **native Anthropic endpoint**
  (not the OpenAI-translated one) to avoid format-translation edge cases.

## 3. Injector (`injector/app.py`) client-tool-loop pitfalls

These bit us hard when building the `get_weather` feature — apply the same
checklist to any future client-side tool (e.g. `web_fetch`):

- **CORS headers are the #1 silent killer.** The passthrough path forwards
  LiteLLM's real response headers untouched, which happen to include
  `access-control-allow-origin: *` (LiteLLM has CORS middleware baked in).
  Any response **we construct ourselves** (`JSONResponse`, `StreamingResponse`
  for a tool loop or an error fallback) starts from zero headers. Missing
  `access-control-allow-origin` makes the **browser** (not the server) reject
  the response outright — the Office plugin shows a generic "Unable to
  connect. Check your network connection…" with no other clue.
  **`curl` will never catch this** — CORS is a browser-only enforcement, so a
  perfectly-passing `curl -i` test proves nothing about real client behavior.
  Fix: explicitly pass `headers={"access-control-allow-origin": "*"}` (see
  `_CORS_HEADERS` in `app.py`) to every self-built `JSONResponse` /
  `StreamingResponse`. When something works via `curl` but fails only in the
  actual browser-based client, check CORS headers first.
- **Silent multi-second gaps in a "streaming" response trip client
  stall-detection.** Buffering the entire tool loop result and emitting it
  as one SSE blob at the end means the client gets zero bytes for the
  2-4+ seconds the loop takes — some clients treat that as a dead connection
  and abort+retry (visible in logs as many "detected" log lines seconds
  apart with no real backoff). Fix: emit `message_start` immediately, then a
  **real, visible** text content block (e.g. "🔍 正在查询…") within
  milliseconds — don't rely only on invisible SSE comment pings, since a
  client's "stuck" heuristic may specifically require a real content event,
  not just any byte. Emit SSE comment heartbeats (`: keep-alive\n\n`) every
  ~1-2s as a second line of defense while the loop runs in the background
  (`asyncio.shield` + `asyncio.wait_for` polling pattern).
- **A failed/orphaned tool_use poisons conversation history.** If a
  tool_use is emitted but its tool_result never reaches the client (e.g.
  because the response got rejected for the CORS reason above), the
  conversation history now contains a dangling tool call. On the next turn
  in the **same conversation**, the model may see this and self-narrate that
  the tool is "不可用/unavailable" and avoid calling it again, silently
  falling back to `web_search` instead — even though the tool itself is
  fine. This looks like a code bug but isn't. **Always retest fixes in a
  brand-new conversation**, never in the one that experienced the failure.
- Log lines containing Chinese tool arguments may render as `????` when
  viewed through certain terminal/tool encodings even though the log file
  itself is correct UTF-8 (`logging.basicConfig(..., encoding="utf-8")`).
  Don't mistake this cosmetic garbling for an actual data-encoding bug —
  check the resulting URL-encoded request (e.g. `wttr.in/%E4%B8%8A%E6%B5%B7`)
  to confirm the real value round-tripped correctly.
- Status code for a streaming response must be committed with the very
  first byte (`message_start`), before the tool loop even runs — you cannot
  retroactively set an HTTP error status once streaming has started. Report
  upstream/tool errors **in-band** as assistant text instead.
- **Never let an unresolved `tool_use` for one of our own client tools reach
  the plugin.** The plugin has its own tool dispatcher and answers an unknown
  tool name with `No implementation for <tool>`, aborting the reply. This
  happens most easily when the loop hits its round cap while the model still
  wants another call: returning the last upstream response verbatim leaks that
  dangling `tool_use`. Strip those blocks (and reset `stop_reason` to
  `end_turn`) on every exit path — see `_drop_unresolved_tool_uses`. Keep the
  round cap generous (a genuine research turn legitimately fetches 4-5 URLs;
  3 rounds was far too few), and be careful to strip only *our* client tools,
  never DeepSeek's `server_tool_use` / `web_search_tool_result` blocks.
- **httpx timeout exceptions stringify to an empty string**, so
  `f"failed: {exc}"` logs a useless `failed: ` with no clue what happened.
  Always log `type(exc).__name__` too (`_describe_exc` pattern).
- **Don't let an error fallback re-enter the error-wrapping branch.** Building
  a friendly message *and* tagging it with a 4xx/5xx status means the
  `status_code >= 400` handler wraps it a second time, and the user sees a raw
  Python dict repr (`抱歉，处理请求时出错了：{'content': [...]}`). Synthesized
  fallback messages are already final — return them with status 200.
- Fetched page text gets appended into the conversation, so a generous
  per-page character cap multiplies across several fetches, inflating the
  upstream request until it trips the upstream read timeout. Keep the cap
  modest (a few thousand chars) rather than maximal.
- **A per-message keyword/URL heuristic makes tool availability flicker
  across turns of the same multi-turn conversation.** If "should I inject
  tool X" is decided only from the *latest* user message, a later turn whose
  wording doesn't match (e.g. a plain "继续"/"go on") genuinely won't get the
  tool that turn — the model then correctly (not hallucinating) reports it
  "isn't available", even though it worked two turns earlier. Fix: scan
  **all** user messages in the conversation history for the trigger
  condition, not just the last one, so once a tool is triggered it stays
  available for the rest of that conversation (`_all_user_text` pattern).
- **Loading a `@dataclass` module via `importlib.util.spec_from_file_location`
  + `exec_module` without first inserting it into `sys.modules` crashes at
  import** (`AttributeError: 'NoneType' object has no attribute '__dict__'`).
  `dataclasses` looks up `sys.modules[cls.__module__]` while the decorator
  runs. The injector then never binds 8100, Nginx never starts, and the
  Office plugin shows a generic `Connection error.` Existing unit tests can
  hide this if they already imported the same module normally (so
  `sys.modules` is populated). Fix: add `tools/` to `sys.path` and
  `import stock_quote` normally; keep a **fresh-subprocess** import test.
  Also redirect uvicorn's stderr to a file — `Start-Process -WindowStyle Hidden`
  otherwise swallows the traceback and logs only "port 8100 never bound".

## 4. Fresh venv / bootstrap (LiteLLM 1.9x+)

- **`pip install litellm` is not enough to run the proxy.** 1.9x split
  `backoff` / `orjson` / `apscheduler` into extra `litellm[proxy]`.
  `litellm.exe --config ... --port 8000` then dies at import with
  `ModuleNotFoundError: No module named 'backoff'`. Hidden `Start-Process`
  swallows that traceback unless stderr is redirected to
  `logs/litellm-uvicorn.err.log`. Symptom: service Paused/restart-loop,
  8000 DOWN, service.log says "port 8000 never bound".
- **Do not unbounded-upgrade FastAPI.** 0.140.7+ removed
  `get_flat_dependant`; LiteLLM 1.96.x still imports it
  (`cannot import name 'get_flat_dependant'`). Pin
  `fastapi>=0.136.3,<0.140.7`. `setup-service.ps1`'s `-U fastapi>=0.111`
  will otherwise pull 0.141 and break a working venv.
- **Steam++ Accelerator binds `0.0.0.0:443`.** `status.ps1` will show
  `:443 UP` as `Steam++.Accelerator`, and curl to the gateway URL returns
  HTTP 500 from Steam++ rather than Nginx. Stop Steam++ HTTPS acceleration
  before Nginx can bind 443.
- **`bootstrap.ps1` without `-ApiKey`** leaves `__LLM_GATEWAY_API_KEY__`
  empty. `/v1/models` can still return 200; DeepSeek chat will fail until
  machine env `LLM_GATEWAY_API_KEY` is set.
- **Missing `nginx/temp/*` after copy or path change.** Nginx `-p nginxDir`
  expects `<prefix>/temp/client_body_temp` (and proxy/fastcgi temp dirs).
  Without them: `[emerg] CreateDirectory() ".../nginx/temp/client_body_temp"
  failed` → 443 never binds. `bootstrap.ps1` and `start.ps1` now call
  `Ensure-NginxTempDirs`; symptom is 8000/8100 UP but 443 DOWN.
- **`setup-service.ps1` / NSSM exit code 5.** Windows "access denied" when
  creating the service — almost always **non-elevated PowerShell** (a conda
  `(miniconda3)` prompt is NOT admin). If the gateway already probes OK,
  **do not reinstall the service**; set `LLM_GATEWAY_API_KEY` in Machine
  env and `Restart-Service` only. `bootstrap.ps1` detects this path when
  `-ApiKey` is passed and `/v1/models` returns 200.
- **Service remove race.** `nssm remove` + immediate `nssm install` can fail
  if SCM hasn't finished deleting. `setup-service.ps1` now `Stop-Service
  -Force`, waits up to 30s for `sc query` to return "not installed", then
  installs. If install still fails but service exists, it **reconfigures NSSM
  in place** instead of aborting.
- **`prisma` in `litellm-uvicorn.err.log` is usually noise.** Probing
  LiteLLM `/health` without `x-api-key` hits auth error handlers that
  optionally `import prisma` (`litellm[extra-proxy]`). We don't use a DB.
  Does not mean LiteLLM crashed. `status.ps1` now probes `/v1/models` with
  the test master key and filters this traceback from "Recent errors".
- **`$env:DEBUG = $null` before LiteLLM.** Global `DEBUG=release` makes
  LiteLLM interpret `--debug release` and abort.
- **`LITELLM_LOCAL_MODEL_COST_MAP=True`** in `start.ps1` skips a GitHub raw
  fetch that can eat most of the 60s bind window on restricted networks.
- **LiteLLM stderr must be redirected** (`logs/litellm-uvicorn.err.log`) —
  same trap as injector; Hidden `Start-Process` otherwise hides `backoff` /
  `get_flat_dependant` tracebacks.
- **Do not `Stop-Process` whatever holds 443 in `start.ps1` finally** if it
  is Steam++ — only kill `nginx` on 443. Blind port cleanup used to fight
  Steam++ and leave split-brain.
- **Temp runtime configs must be BOM-less UTF-8.** PowerShell 5.1
  `Set-Content -Encoding utf8` writes BOM → Nginx `unknown directive "events"`
  or LiteLLM YAML parse failures.

## 5. Migration / bootstrap one-shot checklist

Human-readable checklist with symptom→fix table:
[`docs/migration-checklist.md`](../../docs/migration-checklist.md).

**Copy to new machine/path — do this once, in order:**

1. **Pre-flight:** Python 3.10–3.14, **elevated** PowerShell, Steam++ not on
   443, ports 443/8000/8100 free.
2. **Copy project** without `litellm\venv\` or `logs\`.
3. **Run:** `.\bootstrap.ps1 -Force -ApiKey "sk-..."` (admin).
4. **Verify:** `.\status.ps1` → Verdict **OK**, all three ports UP, gateway
   `/models` 200.
5. **Configure Office plugin** (URL/token — not automatic with folder copy).

**If gateway already OK and you only need the DeepSeek key** (admin):

```powershell
[Environment]::SetEnvironmentVariable("LLM_GATEWAY_API_KEY", "sk-...", "Machine")
Restart-Service -Name ClaudeOfficeGateway -Force
```

**Never copy `litellm\venv\`** — paths are hardcoded to the old Python.

**Dependency pins enforced by scripts (do not hand-upgrade away):**

| Package | Constraint | Why |
|---------|------------|-----|
| litellm | `[proxy]` extra | Proxy needs backoff, orjson, apscheduler, … |
| fastapi | `>=0.136.3,<0.140.7` | 0.140.7+ removed `get_flat_dependant` |
| injector | fastapi, uvicorn, trafilatura, pyyaml | Import-time failures block 8100 |

**Log triage order:** `status.ps1` → `logs/service.log` →
`logs/litellm-uvicorn.err.log` → `nginx/logs/error.log`.
