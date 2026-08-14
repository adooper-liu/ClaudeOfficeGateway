# -*- coding: utf-8 -*-
"""
send_email.py
-------------
通过 Outlook / Office365 SMTP 发送邮件。

凭据从环境变量读取，绝不写入仓库或配置文件：
    GATEWAY_SMTP_USER      发件人 Outlook 邮箱，如 someone@outlook.com
    GATEWAY_SMTP_PASSWORD  应用专用密码（若账号开启了双重验证，普通登录密码无法用于 SMTP）

可选环境变量（有默认值，一般不需要改）：
    GATEWAY_SMTP_HOST  默认 smtp.office365.com
    GATEWAY_SMTP_PORT  默认 587（STARTTLS）

设置方法（管理员 PowerShell，设置后需要重启终端/服务才能生效）：
    setx GATEWAY_SMTP_USER "you@outlook.com"
    setx GATEWAY_SMTP_PASSWORD "xxxxxxxxxxxxxxxx"
"""
from __future__ import annotations

import os
import smtplib
from email.mime.multipart import MIMEMultipart
from email.mime.text import MIMEText
from email.utils import formatdate
from typing import List, Optional


class EmailSendError(RuntimeError):
    """发信失败（凭据缺失/认证失败/网络问题等）时抛出。"""


def _get_credentials() -> tuple[str, str, str, int]:
    user = os.environ.get("GATEWAY_SMTP_USER")
    password = os.environ.get("GATEWAY_SMTP_PASSWORD")
    host = os.environ.get("GATEWAY_SMTP_HOST", "smtp.office365.com")
    port = int(os.environ.get("GATEWAY_SMTP_PORT", "587"))

    missing = [name for name, val in [("GATEWAY_SMTP_USER", user), ("GATEWAY_SMTP_PASSWORD", password)] if not val]
    if missing:
        raise EmailSendError(
            "缺少邮件发送所需的环境变量: " + ", ".join(missing) +
            "。请用管理员 PowerShell 执行 setx 设置后重启终端/服务，参见 docs/daily-briefing-setup.md"
        )
    return user, password, host, port


def send_email(
    to: List[str],
    subject: str,
    body: str,
    is_html: bool = False,
    timeout: int = 20,
) -> None:
    """
    发送一封邮件。

    Args:
        to: 收件人邮箱列表（至少一个）。
        subject: 邮件主题。
        body: 邮件正文。
        is_html: 正文是否为 HTML 格式，默认纯文本。
        timeout: SMTP 连接超时秒数。

    Raises:
        EmailSendError: 凭据缺失、SMTP 认证失败、网络异常等情况统一包装为此异常，
            调用方（daily_briefing.py）需要显式捕获并记录日志，不能静默失败。
    """
    if not to:
        raise EmailSendError("收件人列表不能为空")

    user, password, host, port = _get_credentials()

    msg = MIMEMultipart()
    msg["From"] = user
    msg["To"] = ", ".join(to)
    msg["Subject"] = subject
    msg["Date"] = formatdate(localtime=True)
    msg.attach(MIMEText(body, "html" if is_html else "plain", "utf-8"))

    try:
        with smtplib.SMTP(host, port, timeout=timeout) as server:
            server.ehlo()
            server.starttls()
            server.ehlo()
            server.login(user, password)
            server.sendmail(user, to, msg.as_string())
    except smtplib.SMTPAuthenticationError as exc:
        raise EmailSendError(
            f"SMTP 认证失败（账号或应用密码错误，或未开启 SMTP AUTH）: {exc}"
        ) from exc
    except (smtplib.SMTPException, OSError) as exc:
        raise EmailSendError(f"发送邮件失败: {exc}") from exc


if __name__ == "__main__":
    import sys

    recipient = sys.argv[1] if len(sys.argv) > 1 else None
    if not recipient:
        print("用法: python send_email.py <收件人邮箱>  # 发送一封测试邮件")
        raise SystemExit(1)

    send_email(
        to=[recipient],
        subject="ClaudeOfficeGateway 测试邮件",
        body="这是一封测试邮件，如果你收到了，说明 SMTP 配置正常。",
    )
    print(f"测试邮件已发送至 {recipient}")
