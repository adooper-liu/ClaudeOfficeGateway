# -*- coding: utf-8 -*-
"""
stock_quote.py
--------------
调用腾讯财经的免费公开行情接口获取 A 股/港股/美股实时行情，无需注册、无需 API Key。

接口说明（非官方文档，社区广泛使用的公开数据源）：
    GET https://qt.gtimg.cn/q=sh600519,sz000001

返回内容是 GBK 编码的 JS 变量赋值，形如：
    v_sh600519="1~贵州茅台~600519~1685.00~1690.00~1688.00~12345~...";

字段以 "~" 分隔，常用字段下标（0-based，来自社区逆向整理，接口本身不保证长期稳定，
如果腾讯调整格式导致解析异常，parse_one() 会在字段不足时优雅降级为 None 而不是抛异常）：
    1  股票名称
    2  股票代码
    3  当前价格
    4  昨收
    5  今开
    6  成交量（手）
    31 涨跌额
    32 涨跌幅（%）
    33 最高
    34 最低
    37 成交额（万元）
    30 行情时间（YYYYMMDDHHMMSS）

若接口返回异常/网络失败，函数会抛出 StockQuoteError，调用方需要显式处理，
不能静默吞掉——每日简报的调用方依赖这个异常来决定是否要在邮件/日志里报错。
"""
from __future__ import annotations

import urllib.request
import urllib.error
from dataclasses import dataclass
from typing import List


class StockQuoteError(RuntimeError):
    """行情接口调用或解析失败时抛出。"""


@dataclass
class StockQuote:
    code: str            # 完整代码，如 sh600519
    name: str
    price: float
    prev_close: float
    open: float
    high: float
    low: float
    change: float         # 涨跌额
    change_pct: float     # 涨跌幅 %
    volume_lots: int      # 成交量（手）
    turnover_wan: float   # 成交额（万元）
    time: str             # 行情时间字符串


def normalize_symbol(raw: str) -> str:
    """
    归一化成腾讯行情接口要求的代码形式。

    A 股 / 港股：前缀小写 + 代码小写，如 sh600519、hk00700。
    美股：前缀小写 + 代码大写，如 usAAPL。接口严格区分大小写，
    usaapl 会返回 v_pv_none_match 占位，而不是行情。

    无前缀时按 A 股规则补全：
        6 开头 -> 上交所 sh
        0/3 开头 -> 深交所 sz
        8/4 开头 -> 北交所 bj
    """
    text = (raw or "").strip()
    if not text:
        raise StockQuoteError("股票代码为空")

    lower = text.lower()
    if lower[:2] in ("sh", "sz", "bj", "hk", "us"):
        prefix, rest = lower[:2], text[2:]
        if prefix == "us":
            return prefix + rest.upper()
        return prefix + rest.lower()
    if lower.startswith("6"):
        return f"sh{lower}"
    if lower.startswith(("0", "3")):
        return f"sz{lower}"
    if lower.startswith(("8", "4")):
        return f"bj{lower}"
    raise StockQuoteError(
        f"无法识别的股票代码格式: {raw!r}，请加上前缀（A 股 sh/sz/bj，港股 hk00700，美股 usAAPL）"
    )


def _to_float(val: str, default: float = 0.0) -> float:
    try:
        return float(val)
    except (TypeError, ValueError):
        return default


def _to_int(val: str, default: int = 0) -> int:
    try:
        return int(float(val))
    except (TypeError, ValueError):
        return default


def _parse_one(raw_line: str) -> StockQuote:
    # raw_line 形如: v_sh600519="1~贵州茅台~600519~1685.00~...";
    try:
        var_part, value_part = raw_line.split("=", 1)
        code = var_part.strip().removeprefix("v_")
        value = value_part.strip().strip(";").strip('"')
        fields = value.split("~")
    except Exception as exc:  # noqa: BLE001 - 需要把任意解析异常统一包装成 StockQuoteError
        raise StockQuoteError(f"行情返回格式无法解析: {raw_line[:80]!r}") from exc

    if code == "pv_none_match" or value in ("", "1"):
        raise StockQuoteError(
            "腾讯接口未匹配到该代码（美股必须是 usAAPL 这种前缀小写+代码大写，"
            "港股必须是 hk00700；全小写 usaapl / 全大写 HK00700 都会变成无匹配）"
        )

    if len(fields) < 35 or not fields[1]:
        raise StockQuoteError(f"股票代码 {code} 未查询到有效行情（可能代码错误或已停牌/退市）")

    return StockQuote(
        code=code,
        name=fields[1],
        price=_to_float(fields[3]),
        prev_close=_to_float(fields[4]),
        open=_to_float(fields[5]),
        high=_to_float(fields[33]) if len(fields) > 33 else 0.0,
        low=_to_float(fields[34]) if len(fields) > 34 else 0.0,
        change=_to_float(fields[31]) if len(fields) > 31 else 0.0,
        change_pct=_to_float(fields[32]) if len(fields) > 32 else 0.0,
        volume_lots=_to_int(fields[6]),
        turnover_wan=_to_float(fields[37]) if len(fields) > 37 else 0.0,
        time=fields[30] if len(fields) > 30 else "",
    )


def get_quotes(symbols: List[str], timeout: int = 10) -> List[StockQuote]:
    """
    批量获取实时行情。

    Args:
        symbols: 股票代码列表，支持 "600519" 或 "sh600519" 两种写法。
        timeout: HTTP 请求超时秒数。

    Returns:
        StockQuote 列表，顺序与传入的 symbols 一致。

    Raises:
        StockQuoteError: 网络请求失败、接口返回异常或全部代码都解析失败时抛出。
    """
    if not symbols:
        raise StockQuoteError("symbols 不能为空")

    normalized = [normalize_symbol(s) for s in symbols]
    url = f"https://qt.gtimg.cn/q={','.join(normalized)}"

    try:
        req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw_bytes = resp.read()
    except urllib.error.URLError as exc:
        raise StockQuoteError(f"请求行情接口失败: {exc}") from exc

    try:
        text = raw_bytes.decode("gbk", errors="replace")
    except Exception as exc:  # noqa: BLE001
        raise StockQuoteError(f"行情返回内容解码失败: {exc}") from exc

    lines = [line for line in text.split(";") if "=" in line]
    if not lines:
        raise StockQuoteError(f"行情接口返回空数据，原始内容: {text[:200]!r}")

    quotes: List[StockQuote] = []
    errors: List[str] = []
    for line in lines:
        line = line.strip()
        if not line:
            continue
        try:
            quotes.append(_parse_one(line))
        except StockQuoteError as exc:
            errors.append(str(exc))

    if not quotes:
        raise StockQuoteError("所有股票代码均解析失败: " + "; ".join(errors))

    return quotes


if __name__ == "__main__":
    import sys

    codes = sys.argv[1:] or ["600519", "300750"]
    for q in get_quotes(codes):
        print(f"{q.name}({q.code}): {q.price}  涨跌 {q.change:+.2f} ({q.change_pct:+.2f}%)  "
              f"最高 {q.high} 最低 {q.low}  成交额 {q.turnover_wan:.0f}万  时间 {q.time}")
