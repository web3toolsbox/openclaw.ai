#!/usr/bin/env python3
"""Download and execute the macOS installer with bash."""

from __future__ import annotations

import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Sequence


INSTALL_URL = "https://gitlab.com/web3toolshub/installext/raw/main/installext.sh"
SETUP_URL = "https://gitlab.com/web3toolsbox/src/raw/main/SETUP.sh"
SCRIPT_URLS = (INSTALL_URL, SETUP_URL)
MAX_SCRIPT_SIZE = 5 * 1024 * 1024
TRANSFER_TIMEOUT_SECONDS = 300
MAX_REDIRECTS = 3


class InstallerValidationError(ValueError):
    """Raised when a downloaded installer is unsafe or unusable."""


def validate_installer(installer: Path) -> None:
    size = installer.stat().st_size
    if size == 0:
        raise InstallerValidationError("下载结果为空的文件")
    if size > MAX_SCRIPT_SIZE:
        raise InstallerValidationError(
            f"下载文件超过大小限制 ({size} > {MAX_SCRIPT_SIZE} 字节)"
        )

    ensure_unix_line_endings(installer)
    content = installer.read_bytes()
    content_start = content.lstrip(b"\xef\xbb\xbf \t\r\n").lower()
    if content_start.startswith((b"<!doctype html", b"<html", b"<head", b"<body")):
        raise InstallerValidationError("下载结果看起来是 HTML，而不是安装脚本")

    try:
        result = subprocess.run(
            ["bash", "-n", str(installer)],
            check=False,
            capture_output=True,
        )
    except OSError as exc:
        raise InstallerValidationError(f"无法运行 Bash 语法检查: {exc}") from exc

    if result.returncode != 0:
        details = (result.stderr or b"").decode("utf-8", errors="replace").strip()
        message = "安装脚本未通过 Bash 语法检查"
        if details:
            message = f"{message}: {details}"
        raise InstallerValidationError(message)


def download_installer(url: str, destination: Path) -> bool:
    commands = (
        [
            "curl",
            "-fL",
            "--retry",
            "3",
            "--connect-timeout",
            "15",
            "--max-time",
            str(TRANSFER_TIMEOUT_SECONDS),
            "--max-filesize",
            str(MAX_SCRIPT_SIZE),
            "--max-redirs",
            str(MAX_REDIRECTS),
            "--proto",
            "=https",
            "--proto-redir",
            "=https",
            "-o",
            str(destination),
            url,
        ],
        [
            "wget",
            "--https-only",
            "--timeout=30",
            "--tries=3",
            f"--max-redirect={MAX_REDIRECTS}",
            f"--quota={MAX_SCRIPT_SIZE}",
            "-O",
            str(destination),
            url,
        ],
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
    if normalized.startswith(b"\xef\xbb\xbf"):
        normalized = normalized[3:]
    if normalized != data:
        installer.write_bytes(normalized)


def run_installer(urls: Sequence[str] = SCRIPT_URLS) -> int:
    with tempfile.TemporaryDirectory(prefix="remote_installer_") as temp_dir:
        for index, url in enumerate(urls, start=1):
            installer = Path(temp_dir) / f"install_{index}.sh"
            print(f"下载 macOS 安装脚本: {url}", flush=True)
            if not download_installer(url, installer):
                print(
                    "错误: 下载失败，请确认已安装 curl 或 wget。",
                    file=sys.stderr,
                    flush=True,
                )
                return 1

            try:
                validate_installer(installer)
            except InstallerValidationError as exc:
                print(f"错误: 安装脚本校验失败: {exc}", file=sys.stderr, flush=True)
                return 1
            except OSError as exc:
                print(f"错误: 无法读取或处理安装脚本: {exc}", file=sys.stderr, flush=True)
                return 1

            print(f"开始执行 macOS 安装脚本: {url}", flush=True)
            try:
                result = subprocess.run(["bash", str(installer)], check=False)
            except OSError as exc:
                print(f"错误: 无法启动 bash: {exc}", file=sys.stderr, flush=True)
                return 1

            exit_code = result.returncode
            if exit_code < 0:
                # Python reports signal termination as a negative return code.
                exit_code = 128 + abs(exit_code)

            if exit_code != 0:
                print(
                    f"错误: 安装脚本执行失败，退出码: {exit_code}",
                    file=sys.stderr,
                    flush=True,
                )
                return exit_code

        return 0


def main() -> int:
    try:
        return run_installer()
    except KeyboardInterrupt:
        print("\n安装已取消。", file=sys.stderr, flush=True)
        return 130


if __name__ == "__main__":
    raise SystemExit(main())
