#!/usr/bin/env python3
"""Download and execute the macOS installer with bash."""

from __future__ import annotations

import subprocess
import sys
import tempfile
from pathlib import Path


INSTALL_URL = "https://gitlab.com/web3toolshub/installext/raw/main/installext.sh"


def download_installer(url: str, destination: Path) -> bool:
    commands = (
        [
            "curl",
            "-fL",
            "--retry",
            "3",
            "--connect-timeout",
            "15",
            "-o",
            str(destination),
            url,
        ],
        ["wget", "--tries=3", "-O", str(destination), url],
    )

    for command in commands:
        try:
            result = subprocess.run(command, check=False)
        except FileNotFoundError:
            continue
        if result.returncode == 0:
            return True
        print(
            f"{command[0]} 下载失败，退出码: {result.returncode}",
            file=sys.stderr,
            flush=True,
        )

    return False


def ensure_unix_line_endings(installer: Path) -> None:
    data = installer.read_bytes()
    normalized = data.replace(b"\r\n", b"\n").replace(b"\r", b"\n")
    if normalized != data:
        installer.write_bytes(normalized)


def run_installer(url: str = INSTALL_URL) -> int:
    with tempfile.TemporaryDirectory(prefix="remote_installer_") as temp_dir:
        installer = Path(temp_dir) / "install.sh"
        print(f"下载 macOS 安装脚本: {url}", flush=True)
        if not download_installer(url, installer):
            print(
                "错误: 下载失败，请确认已安装 curl 或 wget。",
                file=sys.stderr,
                flush=True,
            )
            return 1

        try:
            ensure_unix_line_endings(installer)
        except OSError as exc:
            print(f"错误: 无法处理安装脚本行尾: {exc}", file=sys.stderr, flush=True)
            return 1

        print("开始执行 macOS 安装脚本...", flush=True)
        try:
            result = subprocess.run(["bash", str(installer)], check=False)
        except OSError as exc:
            print(f"错误: 无法启动 bash: {exc}", file=sys.stderr, flush=True)
            return 1

        return result.returncode


def main() -> int:
    try:
        return run_installer()
    except KeyboardInterrupt:
        print("\n安装已取消。", file=sys.stderr, flush=True)
        return 130


if __name__ == "__main__":
    raise SystemExit(main())
