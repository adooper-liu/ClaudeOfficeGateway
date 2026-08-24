# -*- coding: utf-8 -*-
"""
app.py —— 轻量级请求注入代理，插在 Nginx 和 LiteLLM 之间。

职责一：web_search 透传注入
----------------------------
DeepSeek 的 Anthropic 兼容端点原生支持 Anthropic 标准的 `web_search_20250305`
服务端工具（模型自己判断要不要搜索、自己执行、把结果整合进回答，全程服务端完成，
不需要我们自己接第三方搜索 API 或写执行循环）。唯一的问题是：Office 插件自己拼的
请求体里不会带这个 tools 定义，导致这个能力虽然网关"随时可用"，但插件永远用不到。

这部分职责非常单一：只在转发前修改请求体（往 `tools` 数组里补一个 web_search 工具，
如果客户端自己已经带了别的工具就合并、不覆盖；已经带了 web_search 就不重复加），
响应完全原样透传——不解析、不缓冲、不等待整段生成完毕，流式 SSE 响应逐块直传，
和直接连 LiteLLM 时的体验完全一样。

职责二：客户端工具（get_weather / web_fetch / get_stock_quote / get_fx_rate）的本地编排闭环
----------------------------------------------
DeepSeek 只原生支持 web_search 这一个服务端工具，天气查询、网页正文抓取都不是
它能自己执行的能力，没有"模型自己执行"这条路。标准 Anthropic 协议里，客户端
自定义工具（client tool）的流程是：模型返回 stop_reason=tool_use → 客户端自己
执行 → 客户端把 tool_result 塞进下一轮请求 → 模型继续作答。但 Office 插件是闭源的，
根本不知道怎么处理 tool_use，所以这个编排循环必须由我们这一层代替插件完成，让插件
从头到尾只看到一个正常的最终文字回答，感知不到中间发生过一次工具调用。

客户端工具共用同一套通用闭环逻辑（见 `_run_client_tool_loop` /
`_client_tool_stream_response`），只是触发条件和执行函数（executor）不同：
  - get_weather：命中天气关键词时触发，执行函数查 wttr.in
  - web_fetch：用户消息里出现 URL 或抓取关键词时触发，trafilatura 抽正文
  - get_stock_quote：命中股价/行情关键词时触发，复用 tools/stock_quote.py（腾讯）
  - get_fx_rate：命中汇率关键词时触发，复用 tools/fx_quote.py（新浪，失败回退公开日终源）

为了不影响其它对话的流式体验，这条编排逻辑只在"看起来需要对应工具"时才触发：
  1. 只有命中触发条件的请求才会真正拿到对应工具的定义，模型才有可能调用它——
     这样可以保证这些 tool_use 永远只出现在我们能处理的路径里，不会在普通
     对话的流式响应里冷不丁冒出来、把插件晾在那儿。
  2. 命中后，对上游 LiteLLM 的每一轮请求内部强制走非流式（无论客户端原始
     stream 参数是什么），因为我们需要拿到完整的 tool_use 才能执行、回填、
     再问一次模型。但如果客户端要求的是流式，绝不能等整个工具循环（通常
     2~4 秒，2 次上游调用 + 1 次实际工具查询）跑完才开始往客户端发字节——
     实测发现某些客户端把"流式请求几秒钟收不到任何字节"直接判定为连接
     已断开，触发重试，而重试请求本身还是要重新跑一遍同样耗时的循环，
     于是不断重试、永远连不上（对应用户反馈的"Unable to connect"/反复
     "Working on it"）。修复方式：立刻回吐 message_start 打开连接占位，
     并紧接着回吐一段真实可见的文字提示（不是纯 SSE 注释——有客户端的
     "卡住"判断依据的是"多久没收到真实内容"而非"多久没收到字节"），
     工具循环在后台跑的同时用高频 SSE 心跳注释（": keep-alive"）兜底保活，
     循环结束后再把真实内容和 message_stop 发出去——不是逐 token 的真
     流式，但从连接建立到首字节的时延近似于 0，避免被判定为死连接。
  3. 【极重要】自建的响应（JSONResponse/StreamingResponse）必须手动带上
     CORS 头（见 _CORS_HEADERS）。透传路径能自动带上 access-control-allow-
     origin（因为直接转发了 LiteLLM 自己的响应头），但这里是全新构造的
     响应，默认没有任何 CORS 头——浏览器端 fetch() 跨域请求缺了这个头会
     被直接拦截在网络层，表现为插件里的"Unable to connect"，但 curl 测试
     完全正常（CORS 是浏览器独有的强制检查，curl 不管这个）。这是最容易
     漏掉、也最难排查的一个坑，务必不要在新增自建响应时忘记带上。
  4. 其余所有请求（不含触发关键词/URL 的）完全走原来的直通路径，字节级
     不变，不会有任何性能/体验回退。

职责三：skill（领域操作规范）注入
----------------------------------------------
Anthropic 官方的 Skills 依赖容器和代码执行，而 DeepSeek 明确不支持 code_execution，
所以原生 Skills 走不通，只能由网关自己模拟。好在 skill 的本质就是"一段注入上下文的
领域指令"，这部分完全可以在转发前直接塞进 system 字段。

`skills/*.md` 每个文件是一个 skill，frontmatter 里用 `triggers` 声明触发词；请求进来
时匹配对话里的用户消息，命中就把正文追加到 system 后面转发。这条路径和职责一走的是
同一条"只改请求体、响应完全透传"的快速通道，不需要工具循环，因此没有额外往返延迟，
也不会踩到职责二那一整套坑。文件按 mtime 热加载，改完 markdown 无需重启服务。

启用/关闭：
  GATEWAY_ENABLE_WEB_SEARCH（默认 "1"）
  GATEWAY_ENABLE_WEATHER    （默认 "1"）
  GATEWAY_ENABLE_WEB_FETCH  （默认 "1"）
  GATEWAY_ENABLE_STOCK      （默认 "1"）
  GATEWAY_ENABLE_FX         （默认 "1"）
  GATEWAY_ENABLE_SKILLS     （默认 "1"）
设为 "0" 时对应能力原样透传关闭，方便排障时快速排除这一层的影响。
"""
import asyncio
import json
import logging
import os
import re
import sys
import uuid
from dataclasses import asdict, dataclass
from pathlib import Path
from urllib.parse import quote
from typing import Any, Awaitable, Callable, AsyncIterator

import httpx
import trafilatura
import yaml
from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse, StreamingResponse

UPSTREAM = os.environ.get("GATEWAY_UPSTREAM", "http://127.0.0.1:8000")

# LiteLLM's own responses always carry these (browser CORS requires them for
# cross-origin fetch() calls from the Office task pane's own origin, which
# differs from https://llm-gateway.localhost). The passthrough path forwards
# them automatically since it relays LiteLLM's real headers untouched, but
# any response we build ourselves (client-tool-loop's JSONResponse /
# StreamingResponse) starts from a blank slate and needs them added back
# explicitly — omitting them silently makes the browser reject the response
# at the network layer (surfaces to the user as a generic "Unable to
# connect" with zero indication it was actually a CORS problem).
_CORS_HEADERS = {"access-control-allow-origin": "*"}

ENABLE_WEB_SEARCH = os.environ.get("GATEWAY_ENABLE_WEB_SEARCH", "1") != "0"
WEB_SEARCH_MAX_USES = int(os.environ.get("GATEWAY_WEB_SEARCH_MAX_USES", "3"))
WEB_SEARCH_TOOL_TYPE = "web_search_20250305"

# 3 轮太少：一次正经的资料查证，模型可能合理地连抓好几个页面（美国站、
# 加拿大站、重试不同 URL 形式……），实测很容易撞上上限。撞上限之后如果处理
# 不当，未执行的 tool_use 会被透传给插件，而插件不认识我们的自定义工具，
# 直接报 "No implementation for web_fetch"。
CLIENT_TOOL_MAX_ROUNDS = 6

# ---- get_weather ------------------------------------------------------
ENABLE_WEATHER = os.environ.get("GATEWAY_ENABLE_WEATHER", "1") != "0"
WEATHER_TOOL_NAME = "get_weather"
WEATHER_TOOL = {
    "name": WEATHER_TOOL_NAME,
    "description": (
        "查询指定城市当前的实时天气状况（温度、体感温度、湿度、风力、天气现象）"
        "以及当天/次日的高低温预报。当用户询问天气、气温、是否下雨/下雪等问题时使用。"
    ),
    "input_schema": {
        "type": "object",
        "properties": {
            "location": {
                "type": "string",
                "description": "城市名称，例如：宁波、北京、上海、Ningbo",
            }
        },
        "required": ["location"],
    },
}
_WEATHER_KEYWORDS = (
    "天气", "气温", "温度", "下雨", "下雪", "降雨", "降雪", "风力", "湿度", "紫外线",
    "weather", "temperature", "forecast", "rain", "snow", "humidity",
)

# ---- web_fetch ----------------------------------------------------------
ENABLE_WEB_FETCH = os.environ.get("GATEWAY_ENABLE_WEB_FETCH", "1") != "0"
WEB_FETCH_TOOL_NAME = "web_fetch"
# 每个页面截断得更狠一点（原来 8000）：抓取结果会原样回填进对话历史，
# 连抓 3~4 个页面就能把请求体撑到很大，上游生成随之变慢，实测撞过
# _post_upstream_json 的 120s 读超时。4000 字符足够覆盖正文要点。
WEB_FETCH_MAX_CHARS = 4000
WEB_FETCH_TOOL = {
    "name": WEB_FETCH_TOOL_NAME,
    "description": (
        "抓取指定 URL 网页的正文内容（自动过滤导航栏、广告、脚本等噪音，只保留可读"
        "正文），用于查看某个已知具体网址的详细内容。只有明确知道网址时才能用这个"
        "工具——如果只有关键词、没有具体 URL，应该先用 web_search 找到网址。"
    ),
    "input_schema": {
        "type": "object",
        "properties": {
            "url": {"type": "string", "description": "完整网页 URL，例如：https://example.com/page"}
        },
        "required": ["url"],
    },
}
# ---- skills（系统提示注入） --------------------------------------------
ENABLE_SKILLS = os.environ.get("GATEWAY_ENABLE_SKILLS", "1") != "0"
SKILLS_DIR = Path(__file__).resolve().parent.parent / "skills"

# ---- get_stock_quote / get_fx_rate ------------------------------------
ENABLE_STOCK = os.environ.get("GATEWAY_ENABLE_STOCK", "1") != "0"
STOCK_TOOL_NAME = "get_stock_quote"
STOCK_TOOL = {
    "name": STOCK_TOOL_NAME,
    "description": (
        "查询 A 股/港股/美股实时行情（现价、涨跌幅、开高低、成交额、行情时间）。"
        "参数必须是股票代码，不要传公司名：A 股用 600519 或 sh600519，"
        "港股用 hk00700，美股用 usAAPL。不知道代码时先 web_search 查代码再调用本工具。"
    ),
    "input_schema": {
        "type": "object",
        "properties": {
            "symbol": {
                "type": "string",
                "description": "股票代码，如 600519、sh600519、hk00700、usAAPL",
            }
        },
        "required": ["symbol"],
    },
}
_STOCK_KEYWORDS = (
    "股价", "股票", "行情", "涨跌幅", "证券", "A股", "港股", "美股", "沪深",
    "收盘价", "开盘价", "stock price", "ticker", "share price",
)

ENABLE_FX = os.environ.get("GATEWAY_ENABLE_FX", "1") != "0"
FX_TOOL_NAME = "get_fx_rate"
FX_TOOL = {
    "name": FX_TOOL_NAME,
    "description": (
        "查询实时汇率并按金额换算。from_currency / to_currency 用 ISO 代码（USD、CNY）"
        "或中文名（美元、人民币）。用户只说「美元汇率」时，to_currency 默认 CNY。"
        "不要用 web_search 回答汇率，数字必须来自本工具。"
    ),
    "input_schema": {
        "type": "object",
        "properties": {
            "from_currency": {
                "type": "string",
                "description": "源货币，如 USD、美元",
            },
            "to_currency": {
                "type": "string",
                "description": "目标货币，如 CNY、人民币。省略时默认 CNY",
            },
            "amount": {
                "type": "number",
                "description": "要换算的金额，默认 1",
            },
        },
        "required": ["from_currency"],
    },
}
# 不用单独的「美元」「CNY」当触发词，避免亚马逊商品标价把汇率工具误打开。
_FX_KEYWORDS = (
    "汇率", "外汇", "换汇", "中间价", "forex", "exchange rate",
    "兑人民币", "兑美元", "美元兑", "欧元兑", "英镑兑", "日元兑", "港币兑", "澳元兑",
    "USD/CNY", "USDCNY", "EUR/USD",
)


_TOOLS_DIR = Path(__file__).resolve().parent.parent / "tools"
if str(_TOOLS_DIR) not in sys.path:
    sys.path.insert(0, str(_TOOLS_DIR))
import fx_quote as _fx_mod  # noqa: E402
import stock_quote as _stock_mod  # noqa: E402

_URL_RE = re.compile(r"https?://[^\s<>\"')\]]+")
# 没有具体网址时的兜底信号：用户明确表达了"去看一下某个网页/官网/商品页"的
# 意图，但网址要等模型自己先 web_search 才能找到——这种"先搜索、再抓取
# 找到的链接"的两步流程必须让 web_fetch 从第一轮请求起就可用，否则模型
# 在拿到搜索结果后想追加抓取时，工具根本不存在，只能回退到"web_fetch 不
# 可用"。宁可稍微放宽一点触发面，也不要漏掉这个链路。
_FETCH_KEYWORDS = (
    "抓取", "官网", "商品页", "详情页", "产品页", "网页内容", "web_fetch",
    "抓网页", "读取网页", "打开网页", "打开链接", "查看网页",
)

LOG_PATH = Path(__file__).resolve().parent.parent / "logs" / "injector.log"
LOG_PATH.parent.mkdir(parents=True, exist_ok=True)
logging.basicConfig(
    filename=str(LOG_PATH),
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(message)s",
    encoding="utf-8",
)
logger = logging.getLogger("injector")

app = FastAPI()

_http_client: httpx.AsyncClient | None = None


@app.on_event("startup")
async def _startup() -> None:
    global _http_client
    # 220s 略高于 start.ps1 里 LiteLLM 的 --request_timeout 180s，
    # 与 nginx.conf 的 proxy_read_timeout/proxy_send_timeout 保持一致，
    # 避免这一层反而成为新的超时短板。
    _http_client = httpx.AsyncClient(timeout=httpx.Timeout(220.0, connect=15.0))
    logger.info(
        f"Injector started. upstream={UPSTREAM} web_search_enabled={ENABLE_WEB_SEARCH} "
        f"weather_enabled={ENABLE_WEATHER} web_fetch_enabled={ENABLE_WEB_FETCH} "
        f"stock_enabled={ENABLE_STOCK} fx_enabled={ENABLE_FX} "
        f"skills_enabled={ENABLE_SKILLS}"
    )
    if ENABLE_SKILLS:
        _load_skills()


@app.on_event("shutdown")
async def _shutdown() -> None:
    if _http_client is not None:
        await _http_client.aclose()


def _describe_exc(exc: BaseException) -> str:
    # httpx 的超时类异常 str() 往往是空字符串，只打 message 会得到
    # "failed for url='...': " 这种毫无线索的日志，排查时完全抓瞎。
    # 所以统一带上异常类型名。
    detail = str(exc)
    return f"{type(exc).__name__}: {detail}" if detail else type(exc).__name__


def _extract_text(content: Any) -> str:
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return " ".join(
            b.get("text", "") for b in content if isinstance(b, dict) and b.get("type") == "text"
        )
    return ""


def _all_user_text(messages: list) -> str:
    # 故意扫描全部历史用户消息，而不是只看最后一条：如果只看最后一条，
    # 多轮对话里后续一句不含关键词的追问/确认（比如"继续"）就会让工具
    # 在这一轮的请求里真的消失——不是模型幻觉，是我们这一轮确实没给它。
    # 一旦某个工具在对话里被触发过，就应该在整个对话里保持"在场"，
    # 不能忽隐忽现。
    if not messages:
        return ""
    return " ".join(
        _extract_text(m.get("content"))
        for m in messages
        if isinstance(m, dict) and m.get("role") == "user"
    )


def _looks_like_weather_query(messages: list) -> bool:
    text = _all_user_text(messages)
    if not text:
        return False
    text_lower = text.lower()
    return any(kw in text or kw in text_lower for kw in _WEATHER_KEYWORDS)


def _looks_like_fetch_query(messages: list) -> bool:
    text = _all_user_text(messages)
    if not text:
        return False
    if _URL_RE.search(text):
        return True
    text_lower = text.lower()
    return any(kw in text or kw in text_lower for kw in _FETCH_KEYWORDS)


def _looks_like_stock_query(messages: list) -> bool:
    text = _all_user_text(messages)
    if not text:
        return False
    text_lower = text.lower()
    return any(kw in text or kw in text_lower for kw in _STOCK_KEYWORDS)


def _looks_like_fx_query(messages: list) -> bool:
    text = _all_user_text(messages)
    if not text:
        return False
    text_lower = text.lower()
    return any(kw in text or kw in text_lower for kw in _FX_KEYWORDS)


@dataclass(frozen=True)
class Skill:
    name: str
    triggers: tuple[str, ...]
    body: str


_skills_cache: list[Skill] = []
_skills_stamp: tuple = ()


def _skills_stamp_now() -> tuple:
    if not SKILLS_DIR.is_dir():
        return ()
    stamps = []
    for path in sorted(SKILLS_DIR.glob("*.md")):
        try:
            stamps.append((path.name, path.stat().st_mtime_ns))
        except OSError:
            continue
    return tuple(stamps)


def _parse_skill_file(path: Path) -> Skill | None:
    try:
        text = path.read_text(encoding="utf-8")
    except OSError as exc:
        logger.error(f"Could not read skill file {path.name}: {_describe_exc(exc)}")
        return None

    if not text.lstrip().startswith("---"):
        logger.warning(f"Skill file {path.name} has no frontmatter, skipped")
        return None

    # 文件形如 "---\n<frontmatter>\n---\n<body>"，maxsplit=2 保证正文里再出现
    # "---"（比如 markdown 分隔线）也不会被切坏。
    parts = text.lstrip().split("---", 2)
    if len(parts) < 3:
        logger.warning(f"Skill file {path.name} has malformed frontmatter, skipped")
        return None

    try:
        meta = yaml.safe_load(parts[1]) or {}
    except yaml.YAMLError as exc:
        logger.error(f"Skill file {path.name} frontmatter is not valid YAML: {_describe_exc(exc)}")
        return None

    if not isinstance(meta, dict):
        logger.warning(f"Skill file {path.name} frontmatter is not a mapping, skipped")
        return None

    body = parts[2].strip()
    raw_triggers = meta.get("triggers") or []
    if isinstance(raw_triggers, str):
        raw_triggers = [raw_triggers]
    triggers = tuple(str(t).strip() for t in raw_triggers if str(t).strip())

    if not body or not triggers:
        logger.warning(f"Skill file {path.name} has empty body or no triggers, skipped")
        return None

    return Skill(name=str(meta.get("name") or path.stem), triggers=triggers, body=body)


def _load_skills() -> list[Skill]:
    """加载 skills/*.md，按文件 mtime 缓存。

    带 mtime 检查是为了能改完 markdown 立刻生效、不必重启服务（编写 skill
    时会频繁改动），代价只是每次请求对目录里少量文件各做一次 stat。
    """
    global _skills_cache, _skills_stamp
    stamp = _skills_stamp_now()
    if stamp == _skills_stamp:
        return _skills_cache

    skills = []
    for path in sorted(SKILLS_DIR.glob("*.md")) if SKILLS_DIR.is_dir() else []:
        skill = _parse_skill_file(path)
        if skill is not None:
            skills.append(skill)

    _skills_cache = skills
    _skills_stamp = stamp
    logger.info(f"Loaded {len(skills)} skill(s): {', '.join(s.name for s in skills) or '(none)'}")
    return _skills_cache


def _match_skills(messages: list) -> list[Skill]:
    skills = _load_skills()
    if not skills:
        return []
    # 和客户端工具的触发判断一致，扫描全部历史用户消息而不是只看最后一条，
    # 避免 skill 在多轮对话里忽隐忽现（后续一句"继续"就把规范丢了）。
    text = _all_user_text(messages)
    if not text:
        return []
    text_lower = text.lower()
    return [
        s for s in skills
        if any(t in text or t.lower() in text_lower for t in s.triggers)
    ]


def _inject_skills(payload: dict, skills: list[Skill]) -> None:
    """把命中的 skill 追加进 system 字段。

    刻意走"只改请求体、响应完全透传"这条快速通道（和 web_search 注入同一个
    模式），不需要工具循环——没有额外往返延迟，不重组 SSE，也就不会踩上
    客户端工具闭环那一整套坑（CORS 头、静默期、tool_use 泄露）。

    追加在插件自己的 system 提示**之后**：插件闭源、自带一套技能/输出规范，
    我们只是补充网关侧特有的（联网抓取流程、数据来源标注）要求，不覆盖它。
    """
    if not skills:
        return

    blocks = "\n\n".join(f'<skill name="{s.name}">\n{s.body}\n</skill>' for s in skills)
    guidance = (
        "以下是本网关针对当前任务补充的操作规范（skill）。"
        "Office 插件若已自带同主题 skill（例如 product-info-search），"
        "表格写入、字段体系、批注与回读以插件 skill 为准；"
        "本段只补充网关侧的联网工具用法，不覆盖插件规则。\n\n"
        + blocks
    )

    system = payload.get("system")
    if not system:
        payload["system"] = guidance
    elif isinstance(system, str):
        payload["system"] = system + "\n\n" + guidance
    elif isinstance(system, list):
        payload["system"] = system + [{"type": "text", "text": guidance}]
    else:
        logger.warning(f"Unexpected system field type {type(system).__name__}, skill injection skipped")
        return

    logger.info(f"Injected skill(s) into system prompt: {', '.join(s.name for s in skills)}")


def _prepare_tools(payload: dict, active_client_tools: list[dict]) -> list:
    tools = payload.get("tools")
    tools = list(tools) if isinstance(tools, list) else []

    if ENABLE_WEB_SEARCH and not any(
        isinstance(t, dict) and t.get("type") == WEB_SEARCH_TOOL_TYPE for t in tools
    ):
        tools.append({"type": WEB_SEARCH_TOOL_TYPE, "name": "web_search", "max_uses": WEB_SEARCH_MAX_USES})
        logger.info("Injected web_search tool into /v1/messages request")

    for tool_def in active_client_tools:
        name = tool_def["name"]
        if not any(isinstance(t, dict) and t.get("name") == name for t in tools):
            tools.append(tool_def)
            logger.info(f"Injected {name} tool into /v1/messages request")

    return tools


async def _fetch_weather(location: str) -> dict:
    location = (location or "").strip()
    if not location:
        return {"error": "location is empty"}
    # wttr.in 免费、无需 key，支持中文城市名；j1 格式带当前实况 + 3 天预报。
    url = f"https://wttr.in/{quote(location)}"
    try:
        resp = await _http_client.get(
            url, params={"format": "j1", "lang": "zh"}, timeout=httpx.Timeout(15.0, connect=8.0)
        )
        resp.raise_for_status()
        data = resp.json()
    except Exception as exc:  # noqa: BLE001 — 任何失败都原样告知模型，不编造数据
        logger.error(f"Weather fetch failed for location={location!r}: {_describe_exc(exc)}")
        return {"error": f"weather lookup failed: {_describe_exc(exc)}"}

    try:
        cur = data["current_condition"][0]
        area = data["nearest_area"][0]
        today = data["weather"][0]
        result = {
            "location": area["areaName"][0]["value"],
            "region": (area.get("region") or [{}])[0].get("value", ""),
            "observation_time": cur.get("observation_time"),
            "temp_c": cur.get("temp_C"),
            "feels_like_c": cur.get("FeelsLikeC"),
            "condition": cur.get("weatherDesc", [{}])[0].get("value", ""),
            "humidity_pct": cur.get("humidity"),
            "wind_kmph": cur.get("windspeedKmph"),
            "wind_dir": cur.get("winddir16Point"),
            "uv_index": cur.get("uvIndex"),
            "today_max_c": today.get("maxtempC"),
            "today_min_c": today.get("mintempC"),
        }
        if len(data.get("weather", [])) > 1:
            tomorrow = data["weather"][1]
            result["tomorrow_max_c"] = tomorrow.get("maxtempC")
            result["tomorrow_min_c"] = tomorrow.get("mintempC")
        return result
    except (KeyError, IndexError, TypeError) as exc:
        logger.error(f"Weather response parse failed for location={location!r}: {exc}")
        return {"error": f"could not parse weather data for '{location}'"}


async def _fetch_url_content(url: str) -> dict:
    url = (url or "").strip()
    if not url or not _URL_RE.match(url):
        return {"error": f"invalid or missing url: {url!r}"}
    try:
        resp = await _http_client.get(
            url,
            follow_redirects=True,
            timeout=httpx.Timeout(20.0, connect=10.0),
            headers={"User-Agent": "Mozilla/5.0 (compatible; ClaudeOfficeGateway/1.0)"},
        )
        resp.raise_for_status()
    except Exception as exc:  # noqa: BLE001 — 任何失败都原样告知模型，不编造数据
        logger.error(f"web_fetch failed for url={url!r}: {_describe_exc(exc)}")
        return {"error": f"fetch failed ({_describe_exc(exc)}) — 该站点可能屏蔽自动抓取或响应过慢"}

    try:
        text = trafilatura.extract(
            resp.text, url=str(resp.url), include_comments=False, include_tables=True, favor_recall=True,
        )
    except Exception as exc:  # noqa: BLE001
        logger.error(f"trafilatura extract failed for url={url!r}: {_describe_exc(exc)}")
        text = None

    if not text or not text.strip():
        return {"error": "could not extract readable content from this page (may require JavaScript, login, or be blocked)"}

    truncated = len(text) > WEB_FETCH_MAX_CHARS
    return {
        "url": str(resp.url),
        "content": text[:WEB_FETCH_MAX_CHARS],
        "truncated": truncated,
    }


async def _exec_get_weather(tool_input: dict) -> dict:
    location = (tool_input or {}).get("location", "")
    logger.info(f"Executing get_weather(location={location!r})")
    return await _fetch_weather(location)


async def _exec_web_fetch(tool_input: dict) -> dict:
    url = (tool_input or {}).get("url", "")
    logger.info(f"Executing web_fetch(url={url!r})")
    return await _fetch_url_content(url)


def _quote_currency(code: str) -> str:
    if code.startswith(("sh", "sz", "bj")):
        return "CNY"
    if code.startswith("hk"):
        return "HKD"
    if code.startswith("us"):
        return "USD"
    return ""


async def _exec_get_stock_quote(tool_input: dict) -> dict:
    symbol = (tool_input or {}).get("symbol") or (tool_input or {}).get("code") or ""
    logger.info(f"Executing get_stock_quote(symbol={symbol!r})")
    try:
        quotes = await asyncio.to_thread(_stock_mod.get_quotes, [str(symbol)])
    except Exception as exc:  # noqa: BLE001
        logger.error(f"get_stock_quote failed for symbol={symbol!r}: {_describe_exc(exc)}")
        return {"error": f"stock quote failed: {_describe_exc(exc)}"}
    q = quotes[0]
    return {
        "code": q.code,
        "name": q.name,
        "price": q.price,
        "prev_close": q.prev_close,
        "open": q.open,
        "high": q.high,
        "low": q.low,
        "change": q.change,
        "change_pct": q.change_pct,
        "volume_lots": q.volume_lots,
        "turnover_wan": q.turnover_wan,
        "time": q.time,
        "currency": _quote_currency(q.code),
    }


async def _exec_get_fx_rate(tool_input: dict) -> dict:
    base = (tool_input or {}).get("from_currency") or (tool_input or {}).get("base") or ""
    quote = (tool_input or {}).get("to_currency") or (tool_input or {}).get("quote") or "CNY"
    amount = (tool_input or {}).get("amount", 1)
    logger.info(f"Executing get_fx_rate(from={base!r}, to={quote!r}, amount={amount!r})")
    try:
        result = await asyncio.to_thread(_fx_mod.get_fx_rate, str(base), str(quote), amount)
    except Exception as exc:  # noqa: BLE001
        logger.error(f"get_fx_rate failed for {base!r}/{quote!r}: {_describe_exc(exc)}")
        return {"error": f"fx quote failed: {_describe_exc(exc)}"}
    return asdict(result)


ClientToolExecutor = Callable[[dict], Awaitable[dict]]


async def _post_upstream_json(payload: dict, headers: dict) -> tuple[int, dict]:
    resp = await _http_client.post(
        f"{UPSTREAM}/v1/messages",
        headers=headers,
        json=payload,
        timeout=httpx.Timeout(120.0, connect=15.0),
    )
    try:
        data = resp.json()
    except json.JSONDecodeError:
        data = {"error": {"type": "upstream_invalid_json", "message": resp.text[:500]}}
    return resp.status_code, data


def _text_only_message(text: str) -> dict:
    return {"content": [{"type": "text", "text": text}], "stop_reason": "end_turn"}


def _drop_unresolved_tool_uses(data: dict, executors: dict[str, ClientToolExecutor]) -> dict:
    """把我们自己的工具留下的、未执行的 tool_use 块从响应里摘掉。

    插件完全不认识 get_weather / web_fetch / get_stock_quote / get_fx_rate —— 一旦这种 tool_use 被透传出去，
    它会直接报 "No implementation for <tool>" 并中断整个回答。所以在返回给
    客户端之前必须保证响应里绝不残留这类块（撞上轮次上限时最容易发生）。
    """
    content = data.get("content", []) or []
    kept = [
        b for b in content
        if not (isinstance(b, dict) and b.get("type") == "tool_use" and b.get("name") in executors)
    ]
    if len(kept) == len(content):
        return data

    if not any(isinstance(b, dict) and b.get("type") == "text" and b.get("text", "").strip() for b in kept):
        kept.append({
            "type": "text",
            "text": "（工具调用次数已达上限，以下结论基于已获取到的资料，未能继续抓取更多页面。）",
        })

    cleaned = dict(data)
    cleaned["content"] = kept
    cleaned["stop_reason"] = "end_turn"
    return cleaned


async def _run_client_tool_loop(
    payload: dict, headers: dict, executors: dict[str, ClientToolExecutor],
) -> tuple[int, dict]:
    """通用客户端工具编排循环，get_weather 和 web_fetch 共用。

    `executors` 只包含这一次请求真正激活的工具名 -> 执行函数，模型也只会拿到
    对应的工具定义（见 proxy() 里的 active_client_tools），所以这里不需要
    再判断"要不要处理"——凡是出现在 executors 里的 tool_use 就一定要处理。
    """
    messages = list(payload.get("messages", []))
    status_code, data = 502, {}

    for round_idx in range(CLIENT_TOOL_MAX_ROUNDS):
        payload["messages"] = messages
        payload["stream"] = False
        try:
            status_code, data = await _post_upstream_json(payload, headers)
        except Exception as exc:  # noqa: BLE001
            # 抓取结果回填后请求体会显著变大，上游生成变慢，实测撞过 120s 读
            # 超时。这种情况必须转成一句人话回给用户（并且用 200 返回，不能
            # 再走 >=400 分支被二次包装成难读的 dict 字符串）。
            logger.error(f"Upstream call inside client tool loop failed: {_describe_exc(exc)}")
            hint = "上游模型响应超时了" if "Timeout" in type(exc).__name__ else "调用上游模型时出错了"
            note = "（已获取到的资料未丢失，可以再问一次或缩小查询范围。）"
            return 200, _text_only_message(f"抱歉，{hint}：{_describe_exc(exc)}\n\n{note}")

        if status_code >= 400:
            return status_code, data

        content = data.get("content", []) or []
        calls = [
            b for b in content
            if isinstance(b, dict) and b.get("type") == "tool_use" and b.get("name") in executors
        ]
        if data.get("stop_reason") != "tool_use" or not calls:
            return status_code, _drop_unresolved_tool_uses(data, executors)

        tool_results = []
        for call in calls:
            executor = executors[call.get("name")]
            result = await executor(call.get("input") or {})
            tool_results.append({
                "type": "tool_result",
                "tool_use_id": call.get("id"),
                "content": json.dumps(result, ensure_ascii=False),
            })

        messages.append({"role": "assistant", "content": content})
        messages.append({"role": "user", "content": tool_results})

    logger.warning(f"Client tool loop exceeded {CLIENT_TOOL_MAX_ROUNDS} rounds without resolving")
    return status_code, _drop_unresolved_tool_uses(data, executors)


def _sse_event(event: str, data: dict) -> bytes:
    return f"event: {event}\ndata: {json.dumps(data, ensure_ascii=False)}\n\n".encode("utf-8")


# SSE comment lines (":" prefix) are valid-but-ignored per the spec — every
# SSE parser (and any proxy/timeout logic watching for "any bytes at all")
# treats them as a harmless keep-alive without them ever reaching application
# code as an event.
_SSE_PING = b": keep-alive\n\n"
# 天气/网页抓取的工具循环通常 2~4s 就结束了——意味着如果 ping 间隔设太长
# （早期版本用的 8s），message_start 之后很可能整段闭环已经跑完，等于中间
# 完全没有心跳生效，客户端还是会经历几秒钟的静默期。如果客户端判定"卡住"用
# 的不是"距连接建立多久"而是"距上一个字节/事件多久"，这个静默期依然会触发
# 误判。缩短到 1.5s，确保循环运行期间至少有 1~2 次心跳真正发出去。
_CLIENT_TOOL_PING_INTERVAL_S = 1.5


def _content_block_events(block: dict, idx: int) -> list[bytes]:
    btype = block.get("type") if isinstance(block, dict) else None
    events = []
    if btype == "text":
        events.append(_sse_event("content_block_start", {
            "type": "content_block_start", "index": idx,
            "content_block": {"type": "text", "text": ""},
        }))
        events.append(_sse_event("content_block_delta", {
            "type": "content_block_delta", "index": idx,
            "delta": {"type": "text_delta", "text": block.get("text", "")},
        }))
    elif btype == "thinking":
        events.append(_sse_event("content_block_start", {
            "type": "content_block_start", "index": idx,
            "content_block": {"type": "thinking", "thinking": "", "signature": block.get("signature", "")},
        }))
        events.append(_sse_event("content_block_delta", {
            "type": "content_block_delta", "index": idx,
            "delta": {"type": "thinking_delta", "thinking": block.get("thinking", "")},
        }))
    else:
        # tool_use / server_tool_use / web_search_tool_result 等原子块，
        # 直接整体塞进 content_block_start，不再拆 delta。
        events.append(_sse_event("content_block_start", {
            "type": "content_block_start", "index": idx, "content_block": block,
        }))
    events.append(_sse_event("content_block_stop", {"type": "content_block_stop", "index": idx}))
    return events


async def _client_tool_stream_response(
    payload: dict, headers: dict, executors: dict[str, ClientToolExecutor], placeholder_text: str,
) -> AsyncIterator[bytes]:
    """渐进式回吐客户端工具循环的结果（SSE），get_weather / web_fetch 共用。

    为什么不能"攒够了再一次性吐出整段 SSE"：工具循环需要 2 轮以上上游调用
    加一次真正的工具执行（wttr.in / 抓网页），中间有几秒钟如果完全不发送
    任何字节，实测会被某些客户端判定为连接已断开并触发重试（重试还是要重新
    跑一遍同样耗时的循环，于是无限重试、永远连不上）。真正的 Anthropic API
    不会有这个问题，因为模型几乎立刻就开始吐字；我们的工具循环做不到这一点，
    所以改为：连接一建立就立刻发 message_start，紧接着立刻发一段真实可见的
    文字提示（不能只靠隐藏的 SSE 心跳注释——如果客户端判断"卡住"的依据是
    "多久没收到真实内容"而不是"多久没收到字节"，纯注释救不了），循环在后台
    跑的同时持续发心跳兜底，循环结束后再把真正的回答内容发出去。
    """
    message_id = f"msg_{uuid.uuid4().hex[:24]}"
    yield _sse_event("message_start", {
        "type": "message_start",
        "message": {
            "id": message_id,
            "type": "message",
            "role": "assistant",
            "model": payload.get("model", ""),
            "content": [],
            "stop_reason": None,
            "stop_sequence": None,
            "usage": {"input_tokens": 0, "output_tokens": 0},
        },
    })

    for event in _content_block_events({"type": "text", "text": placeholder_text}, 0):
        yield event

    loop_task = asyncio.ensure_future(_run_client_tool_loop(payload, headers, executors))
    while not loop_task.done():
        try:
            await asyncio.wait_for(asyncio.shield(loop_task), timeout=_CLIENT_TOOL_PING_INTERVAL_S)
        except asyncio.TimeoutError:
            yield _SSE_PING
        except Exception:  # noqa: BLE001 — surfaced properly below via loop_task.exception()
            break

    try:
        status_code, final_message = loop_task.result()
    except Exception as exc:  # noqa: BLE001 — 最后一道兜底，正常路径已在循环内部处理
        logger.exception("Client tool loop raised an unhandled exception")
        # 注意用 200：如果这里给个 >=400 的状态，下面的分支会把这段本已是
        # 成品的文案当成上游错误体再包一层，最终用户看到的是 dict 的字符串。
        status_code = 200
        final_message = _text_only_message(f"抱歉，处理请求时出错了：{_describe_exc(exc)}")

    if status_code >= 400:
        logger.error(f"Client tool loop returned upstream error status={status_code}: {final_message}")
        err_msg = (final_message.get("error") or {}).get("message") or str(final_message)[:200]
        final_message = _text_only_message(f"抱歉，处理请求时出错了：{err_msg}")

    content = final_message.get("content", []) or []
    for offset, block in enumerate(content):
        for event in _content_block_events(block, offset + 1):
            yield event

    yield _sse_event("message_delta", {
        "type": "message_delta",
        "delta": {
            "stop_reason": final_message.get("stop_reason", "end_turn"),
            "stop_sequence": final_message.get("stop_sequence"),
        },
        "usage": final_message.get("usage", {}),
    })
    yield _sse_event("message_stop", {"type": "message_stop"})


@app.get("/_injector/health")
async def health() -> dict:
    return {
        "status": "ok",
        "web_search_enabled": ENABLE_WEB_SEARCH,
        "weather_enabled": ENABLE_WEATHER,
        "web_fetch_enabled": ENABLE_WEB_FETCH,
        "stock_enabled": ENABLE_STOCK,
        "fx_enabled": ENABLE_FX,
        "skills_enabled": ENABLE_SKILLS,
        "skills": [{"name": s.name, "triggers": list(s.triggers)} for s in _load_skills()],
        "upstream": UPSTREAM,
    }


@app.api_route(
    "/{full_path:path}",
    methods=["GET", "POST", "PUT", "DELETE", "PATCH", "OPTIONS"],
)
async def proxy(request: Request, full_path: str):
    body = await request.body()
    is_messages_endpoint = request.method == "POST" and full_path.rstrip("/") == "v1/messages"

    forward_headers = {
        k: v for k, v in request.headers.items()
        if k.lower() not in ("host", "content-length")
    }

    if is_messages_endpoint and body:
        try:
            payload = json.loads(body)
        except (json.JSONDecodeError, UnicodeDecodeError):
            payload = None

        if isinstance(payload, dict) and "messages" in payload:
            messages = payload["messages"]

            active_tools: list[dict] = []
            executors: dict[str, ClientToolExecutor] = {}
            placeholder_parts: list[str] = []

            if ENABLE_WEATHER and _looks_like_weather_query(messages):
                active_tools.append(WEATHER_TOOL)
                executors[WEATHER_TOOL_NAME] = _exec_get_weather
                placeholder_parts.append("🔍 正在查询天气数据…")

            if ENABLE_WEB_FETCH and _looks_like_fetch_query(messages):
                active_tools.append(WEB_FETCH_TOOL)
                executors[WEB_FETCH_TOOL_NAME] = _exec_web_fetch
                placeholder_parts.append("🌐 正在读取网页内容…")

            if ENABLE_STOCK and _looks_like_stock_query(messages):
                active_tools.append(STOCK_TOOL)
                executors[STOCK_TOOL_NAME] = _exec_get_stock_quote
                placeholder_parts.append("📈 正在查询股票行情…")

            if ENABLE_FX and _looks_like_fx_query(messages):
                active_tools.append(FX_TOOL)
                executors[FX_TOOL_NAME] = _exec_get_fx_rate
                placeholder_parts.append("💱 正在查询汇率…")

            payload["tools"] = _prepare_tools(payload, active_tools)

            if ENABLE_SKILLS:
                _inject_skills(payload, _match_skills(messages))

            if executors:
                wants_stream = bool(payload.get("stream"))
                logger.info(
                    f"Client tool query detected ({'/'.join(executors)}), "
                    f"running local tool loop (client stream={wants_stream})"
                )
                placeholder_text = "\n".join(placeholder_parts) + "\n\n"
                if wants_stream:
                    # Status code must be committed with the first byte we send
                    # (message_start goes out before we know if the loop will
                    # fail), so upstream/tool errors are reported in-band as
                    # normal assistant text instead of via HTTP status here.
                    return StreamingResponse(
                        _client_tool_stream_response(payload, forward_headers, executors, placeholder_text),
                        status_code=200,
                        media_type="text/event-stream",
                        headers=_CORS_HEADERS,
                    )
                status_code, final_message = await _run_client_tool_loop(payload, forward_headers, executors)
                return JSONResponse(final_message, status_code=status_code, headers=_CORS_HEADERS)

            # Ensure upstream receives a sensible default for `max_tokens` when
            # the client did not provide one. Some upstream handlers (litellm
            # versions) require this parameter and will raise a 500 if missing.
            # Allow an environment override via GATEWAY_DEFAULT_MAX_TOKENS.
            if isinstance(payload, dict) and "max_tokens" not in payload:
                try:
                    default_max = int(os.environ.get("GATEWAY_DEFAULT_MAX_TOKENS", "4096"))
                except Exception:
                    default_max = 4096
                payload["max_tokens"] = default_max

            body = json.dumps(payload).encode("utf-8")

    upstream_req = _http_client.build_request(
        request.method,
        f"{UPSTREAM}/{full_path}",
        params=request.query_params,
        headers=forward_headers,
        content=body,
    )

    try:
        upstream_resp = await _http_client.send(upstream_req, stream=True)
    except httpx.RequestError as exc:
        logger.error(f"Upstream request failed: {exc}")
        return StreamingResponse(
            iter([json.dumps({"error": {"type": "upstream_unavailable", "message": str(exc)}}).encode()]),
            status_code=502,
            media_type="application/json",
            headers=_CORS_HEADERS,
        )

    async def _stream():
        try:
            async for chunk in upstream_resp.aiter_raw():
                yield chunk
        finally:
            await upstream_resp.aclose()

    response_headers = {
        k: v for k, v in upstream_resp.headers.items()
        if k.lower() not in ("content-length", "transfer-encoding", "connection")
    }

    return StreamingResponse(
        _stream(),
        status_code=upstream_resp.status_code,
        headers=response_headers,
        media_type=upstream_resp.headers.get("content-type"),
    )
