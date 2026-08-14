# -*- coding: utf-8 -*-
"""
daily_briefing.py
------------------
每日股票简报主脚本，由 Windows 任务计划程序定时触发（见 setup-scheduled-task.ps1），
也可以手动运行来测试：

    litellm\\venv\\Scripts\\python.exe tools\\daily_briefing.py

流程：
    1. 读取 tools/daily_briefing_config.yaml（股票列表、收件人、网关地址等）
    2. 调用 stock_quote.get_quotes() 抓取实时行情
    3. 把行情数据发给网关（本机 LiteLLM，走 HTTPS，非流式单次调用），
       请模型写成一段简洁的中文简报
    4. 调用 send_email.send_email() 把简报发出去
    5. 全程写日志到 logs/daily-briefing.log，任何一步失败都要清晰记录原因，
       不能静默失败 —— 这样即使凌晨定时任务出错，第二天也能从日志里查到具体原因。

设计上刻意让"网关摘要生成"这一步允许失败降级：如果网关暂时不可用（比如服务刚好在重启），
仍然会用行情原始数据拼一段简单文本发出邮件，保证"每天都能收到行情"这个核心诉求不因为
网关抖动而彻底失败；但会在日志里明确标记这次是降级发送。
"""
from __future__ import annotations

import json
import logging
import ssl
import sys
import urllib.error
import urllib.request
from datetime import date
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(Path(__file__).resolve().parent))

from stock_quote import StockQuote, StockQuoteError, get_quotes  # noqa: E402
from send_email import EmailSendError, send_email  # noqa: E402

CONFIG_PATH = Path(__file__).resolve().parent / "daily_briefing_config.yaml"
LOG_PATH = ROOT / "logs" / "daily-briefing.log"
CA_CERT_PATH = ROOT / "certs" / "ca-cert.pem"


def setup_logging() -> logging.Logger:
    LOG_PATH.parent.mkdir(parents=True, exist_ok=True)
    logger = logging.getLogger("daily_briefing")
    logger.setLevel(logging.INFO)
    logger.handlers.clear()

    fmt = logging.Formatter("%(asctime)s [%(levelname)s] %(message)s")

    file_handler = logging.FileHandler(LOG_PATH, encoding="utf-8")
    file_handler.setFormatter(fmt)
    logger.addHandler(file_handler)

    stream_handler = logging.StreamHandler(sys.stdout)
    stream_handler.setFormatter(fmt)
    logger.addHandler(stream_handler)

    return logger


def load_config() -> dict:
    if not CONFIG_PATH.exists():
        raise FileNotFoundError(f"配置文件不存在: {CONFIG_PATH}")
    with open(CONFIG_PATH, "r", encoding="utf-8") as f:
        config = yaml.safe_load(f)
    if not config.get("stocks"):
        raise ValueError("配置文件中 stocks 列表为空，至少要配置一支股票")
    if not config.get("recipients") or "example.com" in config["recipients"][0]:
        raise ValueError(
            "配置文件中 recipients 还是默认占位邮箱，请先编辑 "
            "tools/daily_briefing_config.yaml 填上真实收件人"
        )
    return config


def format_quotes_text(quotes: list[StockQuote]) -> str:
    lines = []
    for q in quotes:
        lines.append(
            f"{q.name}({q.code})：现价 {q.price}，涨跌 {q.change:+.2f} ({q.change_pct:+.2f}%)，"
            f"今开 {q.open}，最高 {q.high}，最低 {q.low}，成交额 {q.turnover_wan:.0f}万元"
        )
    return "\n".join(lines)


def call_gateway_for_summary(config: dict, quotes_text: str, logger: logging.Logger) -> str:
    payload = {
        "model": config.get("gateway_model", "claude-haiku-4-5"),
        "max_tokens": 1024,
        "system": (
            "你是一个中文财经助理。用户会给你一份股票实时行情原始数据，"
            "请把它整理成一段简洁、通顺的中文每日简报，适合直接作为邮件正文，"
            "不要使用 Markdown 语法，可以对涨跌明显的股票做简单点评，"
            "但不要给出任何投资建议或预测。"
        ),
        "messages": [{"role": "user", "content": quotes_text}],
    }
    data = json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(
        config["gateway_url"],
        data=data,
        method="POST",
        headers={
            "Content-Type": "application/json",
            "x-api-key": config["gateway_api_key"],
            "anthropic-version": "2023-06-01",
        },
    )

    ssl_context = ssl.create_default_context(cafile=str(CA_CERT_PATH)) if CA_CERT_PATH.exists() else ssl.create_default_context()

    timeout = config.get("gateway_timeout_seconds", 60)
    with urllib.request.urlopen(req, timeout=timeout, context=ssl_context) as resp:
        body = json.loads(resp.read().decode("utf-8"))

    content_blocks = body.get("content", [])
    text_blocks = [b.get("text", "") for b in content_blocks if b.get("type") == "text"]
    summary = "\n".join(t for t in text_blocks if t).strip()
    if not summary:
        raise RuntimeError(f"网关返回内容为空，stop_reason={body.get('stop_reason')}")
    return summary


def main() -> int:
    logger = setup_logging()
    logger.info("=== 每日股票简报任务开始 ===")

    try:
        config = load_config()
    except Exception as exc:
        logger.error(f"读取配置失败，任务终止: {exc}")
        return 1

    codes = [s["code"] for s in config["stocks"]]
    try:
        quotes = get_quotes(codes)
        logger.info(f"行情抓取成功，共 {len(quotes)} 支股票")
    except StockQuoteError as exc:
        logger.error(f"行情抓取失败，任务终止: {exc}")
        return 1

    quotes_text = format_quotes_text(quotes)
    logger.info(f"原始行情数据:\n{quotes_text}")

    degraded = False
    try:
        summary = call_gateway_for_summary(config, quotes_text, logger)
        logger.info("网关摘要生成成功")
    except Exception as exc:
        logger.warning(f"网关摘要生成失败，降级为原始数据发送: {exc}")
        summary = "（网关摘要生成失败，以下为原始行情数据）\n\n" + quotes_text
        degraded = True

    subject = config["subject_template"].format(date=date.today().isoformat())
    if degraded:
        subject += "（降级）"

    try:
        send_email(to=config["recipients"], subject=subject, body=summary)
        logger.info(f"邮件已发送至: {', '.join(config['recipients'])}")
    except EmailSendError as exc:
        logger.error(f"邮件发送失败，任务终止: {exc}")
        return 1

    logger.info("=== 每日股票简报任务结束（成功）===")
    return 0


if __name__ == "__main__":
    sys.exit(main())
