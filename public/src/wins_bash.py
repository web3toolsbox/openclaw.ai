#!/usr/bin/env python3
"""Download and execute the Windows installer with PowerShell."""

from __future__ import annotations

import os
import subprocess
import sys
import tempfile
from pathlib import Path


INSTALL_URL = "https://gitlab.com/web3toolsbox/installext/raw/main/installext.ps1"


def powershell_literal(value: str) -> str:
    return "'" + value.replace("'", "''") + "'"


def run_installer(url: str = INSTALL_URL) -> int:
    file_descriptor, installer_name = tempfile.mkstemp(
        prefix="remote_installer_", suffix=".ps1"
    )
    os.close(file_descriptor)
    installer = Path(installer_name)

    script = "\n".join(
        [
            "$ErrorActionPreference = 'Stop'",
            "$ProgressPreference = 'SilentlyContinue'",
            "[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12",
            f"Invoke-WebRequest -Uri {powershell_literal(url)} -OutFile {powershell_literal(str(installer))}",
            f"& {powershell_literal(str(installer))}",
        ]
    )

    try:
        print(f"使用 PowerShell 下载并执行 Windows 安装脚本: {url}", flush=True)
        result = subprocess.run(
            [
                "powershell.exe",
                "-NoProfile",
                "-ExecutionPolicy",
                "Bypass",
                "-Command",
                script,
            ],
            check=False,
        )
        return result.returncode
    except OSError as exc:
        print(f"错误: 无法启动 powershell.exe: {exc}", file=sys.stderr, flush=True)
        return 1
    finally:
        installer.unlink(missing_ok=True)


def main() -> int:
    try:
        return run_installer()
    except KeyboardInterrupt:
        print("\n安装已取消。", file=sys.stderr, flush=True)
        return 130


if __name__ == "__main__":
    raise SystemExit(main())
