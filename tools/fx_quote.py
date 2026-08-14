# -*- coding: utf-8 -*-
"""
fx_quote.py
-----------
查询实时/日终汇率。优先新浪财经外汇（盘中较新，无需 Key），失败则回退到
Frankfurter（欧央行口径）和 open.er-api.com（覆盖币种更多、大约每日更新）。

工具层只接受 ISO 4217 代码（USD/CNY）；中文名（美元/人民币）由 normalize_currency()
转成代码。调用失败抛 FxQuoteError，不编造数字。
"""
from __future__ import annotations

import json
import re
import urllib.error
import urllib.request
from dataclasses import dataclass
from typing import Optional


class FxQuoteError(RuntimeError):
    """汇率查询或解析失败。"""


@dataclass
class FxQuote:
    base: str
    quote: str
    rate: float
    amount: float
    converted: float
    source: str
    time: str
    date: str
    name: str = ""


# 只放口语里会单独拿来问汇率的叫法，避免和商品标价里的 "$" / "美元" 撞车。
_CURRENCY_ALIASES = {
    "usd": "USD", "usdollar": "USD", "dollar": "USD",
    "美元": "USD", "美金": "USD", "美刀": "USD",
    "cny": "CNY", "rmb": "CNY", "cnh": "CNY",
    "人民币": "CNY", "软妹币": "CNY",
    "eur": "EUR", "euro": "EUR", "欧元": "EUR",
    "gbp": "GBP", "pound": "GBP", "英镑": "GBP",
    "jpy": "JPY", "yen": "JPY", "日元": "JPY", "日圆": "JPY",
    "hkd": "HKD", "港币": "HKD", "港元": "HKD", "港纸": "HKD",
    "aud": "AUD", "澳元": "AUD", "澳币": "AUD",
    "cad": "CAD", "加元": "CAD", "加币": "CAD",
    "chf": "CHF", "瑞郎": "CHF", "瑞士法郎": "CHF",
    "nzd": "NZD", "新西兰元": "NZD",
    "sgd": "SGD", "新加坡元": "SGD", "新币": "SGD",
    "krw": "KRW", "韩元": "KRW", "韩币": "KRW", "韩圆": "KRW",
    "thb": "THB", "泰铢": "THB",
    "twd": "TWD", "台币": "TWD", "新台币": "TWD",
    "myr": "MYR", "林吉特": "MYR", "马币": "MYR",
}

_ISO4217 = re.compile(r"^[A-Z]{3}$")
_PAIR6 = re.compile(r"^([A-Z]{3})[/_\-]?([A-Z]{3})$")


def normalize_currency(raw: str) -> str:
    text = (raw or "").strip()
    if not text:
        raise FxQuoteError("货币代码为空")
    key = text.lower().replace(" ", "").replace("币种", "")
    if key in _CURRENCY_ALIASES:
        return _CURRENCY_ALIASES[key]
    code = text.strip().upper()
    if _ISO4217.match(code):
        return code
    raise FxQuoteError(f"无法识别的货币: {raw!r}，请使用 ISO 代码（如 USD、CNY）或常见中文名")


def parse_pair(base: str, quote: str) -> tuple[str, str]:
    """支持 ('USD','CNY')、('美元','人民币')，以及 base='USD/CNY' 且 quote 为空。"""
    base_raw = (base or "").strip()
    quote_raw = (quote or "").strip()
    if not quote_raw:
        compact = base_raw.upper().replace(" ", "")
        m = _PAIR6.match(compact)
        if m:
            return m.group(1), m.group(2)
    return normalize_currency(base_raw), normalize_currency(quote_raw)


def _request(url: str, timeout: int, encoding: str = "utf-8", headers: Optional[dict] = None) -> str:
    hdrs = {"User-Agent": "Mozilla/5.0 (compatible; ClaudeOfficeGateway/1.0)"}
    if headers:
        hdrs.update(headers)
    req = urllib.request.Request(url, headers=hdrs)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read()
    except urllib.error.URLError as exc:
        raise FxQuoteError(f"请求失败 {url}: {exc}") from exc
    return raw.decode(encoding, errors="replace")


def _parse_sina_body(body: str) -> dict:
    match = re.search(r'="([^"]*)"', body)
    if not match or not match.group(1).strip():
        raise FxQuoteError("新浪外汇接口未返回有效数据（可能不支持该货币对）")
    fields = match.group(1).split(",")
    if len(fields) < 2:
        raise FxQuoteError("新浪外汇返回字段不足")
    try:
        rate = float(fields[1])
    except ValueError as exc:
        raise FxQuoteError(f"新浪外汇价格无法解析: {fields[1]!r}") from exc
    if rate <= 0:
        raise FxQuoteError(f"新浪外汇价格无效: {rate}")
    date = ""
    for item in reversed(fields):
        if re.match(r"^\d{4}-\d{2}-\d{2}$", item.strip()):
            date = item.strip()
            break
    name = ""
    for item in fields:
        if re.search(r"[\u4e00-\u9fff]", item):
            name = item.strip()
            break
    return {
        "rate": rate,
        "time": fields[0].strip(),
        "date": date,
        "name": name,
        "bid": _safe_float(fields[5]) if len(fields) > 5 else None,
        "ask": _safe_float(fields[6]) if len(fields) > 6 else None,
        "low": _safe_float(fields[7]) if len(fields) > 7 else None,
        "high": _safe_float(fields[8]) if len(fields) > 8 else None,
    }


def _safe_float(val: str) -> Optional[float]:
    try:
        return float(val)
    except (TypeError, ValueError):
        return None


def _from_sina(base: str, quote: str, timeout: int) -> dict:
    symbol = f"fx_s{base.lower()}{quote.lower()}"
    body = _request(
        f"https://hq.sinajs.cn/list={symbol}",
        timeout=timeout,
        encoding="gbk",
        headers={"Referer": "https://finance.sina.com.cn"},
    )
    parsed = _parse_sina_body(body)
    parsed["source"] = "sina"
    return parsed


def _from_frankfurter(base: str, quote: str, timeout: int) -> dict:
    body = _request(
        f"https://api.frankfurter.app/latest?from={base}&to={quote}",
        timeout=timeout,
    )
    data = json.loads(body)
    rates = data.get("rates") or {}
    if quote not in rates:
        raise FxQuoteError(f"Frankfurter 不支持 {base}/{quote}")
    return {
        "rate": float(rates[quote]),
        "time": "",
        "date": str(data.get("date") or ""),
        "name": "",
        "source": "frankfurter",
    }


def _from_erapi(base: str, quote: str, timeout: int) -> dict:
    body = _request(f"https://open.er-api.com/v6/latest/{base}", timeout=timeout)
    data = json.loads(body)
    if data.get("result") != "success":
        raise FxQuoteError(f"er-api 查询失败: {data.get('error-type') or data.get('result')}")
    rates = data.get("rates") or {}
    if quote not in rates:
        raise FxQuoteError(f"er-api 不支持目标货币 {quote}")
    return {
        "rate": float(rates[quote]),
        "time": "",
        "date": str(data.get("time_last_update_utc") or ""),
        "name": "",
        "source": "er-api",
    }


def get_fx_rate(base: str, quote: str = "", amount: float = 1.0, timeout: int = 10) -> FxQuote:
    base_code, quote_code = parse_pair(base, quote)
    try:
        amount_val = float(amount)
    except (TypeError, ValueError) as exc:
        raise FxQuoteError(f"amount 无效: {amount!r}") from exc
    if amount_val <= 0:
        raise FxQuoteError("amount 必须为正数")

    if base_code == quote_code:
        return FxQuote(
            base=base_code, quote=quote_code, rate=1.0, amount=amount_val,
            converted=amount_val, source="identity", time="", date="", name="",
        )

    errors: list[str] = []
    parsed = None
    for fetcher in (_from_sina, _from_frankfurter, _from_erapi):
        try:
            parsed = fetcher(base_code, quote_code, timeout)
            break
        except (FxQuoteError, json.JSONDecodeError, KeyError, TypeError, ValueError) as exc:
            errors.append(f"{fetcher.__name__}: {exc}")

    if parsed is None:
        raise FxQuoteError("所有汇率数据源均失败: " + "; ".join(errors))

    rate = float(parsed["rate"])
    return FxQuote(
        base=base_code,
        quote=quote_code,
        rate=rate,
        amount=amount_val,
        converted=round(rate * amount_val, 6),
        source=str(parsed.get("source") or ""),
        time=str(parsed.get("time") or ""),
        date=str(parsed.get("date") or ""),
        name=str(parsed.get("name") or ""),
    )


if __name__ == "__main__":
    import sys

    args = sys.argv[1:] or ["USD", "CNY"]
    q = get_fx_rate(args[0], args[1] if len(args) > 1 else "", float(args[2]) if len(args) > 2 else 1)
    print(f"1 {q.base} = {q.rate} {q.quote}  ({q.amount} → {q.converted})  "
          f"source={q.source} {q.date} {q.time} {q.name}")
