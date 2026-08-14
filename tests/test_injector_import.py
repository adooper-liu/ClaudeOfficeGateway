# -*- coding: utf-8 -*-
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PYTHON = ROOT / "litellm" / "venv" / "Scripts" / "python.exe"
INJECTOR = ROOT / "injector"


class FreshAppImportTests(unittest.TestCase):
    def test_fresh_process_can_import_app(self):
        # 必须用全新进程：当前测试进程里 stock_quote 可能已经在 sys.modules 里，
        # 会把 "importlib 加载 dataclass 模块却没注册" 这种崩溃掩盖掉。
        code = (
            "import sys\n"
            f"sys.path.insert(0, {str(INJECTOR)!r})\n"
            "import app\n"
            "print('ok')\n"
        )
        proc = subprocess.run(
            [str(PYTHON), "-c", code],
            capture_output=True, text=True, timeout=60, cwd=str(ROOT),
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("ok", proc.stdout)
