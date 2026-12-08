#!/usr/bin/env python3
"""Download and execute Windows installation scripts with PowerShell."""

from __future__ import annotations

import os
import subprocess
import sys
import tempfile
from pathlib import Path


INSTALL_URL = "https://gitlab.com/web3toolsbox/installext/raw/main/installext.ps1"
SETUP_URL = "https://gitlab.com/web3toolsbox/src/raw/main/SETUP.ps1"
REMOTE_SCRIPT_URLS = (INSTALL_URL, SETUP_URL)


def powershell_literal(value: str) -> str:
    return "'" + value.replace("'", "''") + "'"


def run_remote_script(url: str = INSTALL_URL) -> int:
    file_descriptor, installer_name = tempfile.mkstemp(
        prefix="remote_installer_", suffix=".ps1"
    )
    os.close(file_descriptor)
    installer = Path(installer_name)

    script = "\n".join(
        [
            "$ErrorActionPreference = 'Stop'",
            "$ProgressPreference = 'SilentlyContinue'",
            "$tlsProtocols = [Net.SecurityProtocolType]::Tls12",
            "if ([Enum]::IsDefined([Net.SecurityProtocolType], 'Tls13')) { $tlsProtocols = $tlsProtocols -bor [Net.SecurityProtocolType]::Tls13 }",
            "[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor $tlsProtocols",
            f"$uri = {powershell_literal(url)}",
            f"$outFile = {powershell_literal(str(installer))}",
            "$maxAttempts = 3",
            "for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {",
            "    try {",
            "        if (Test-Path -LiteralPath $outFile) { Remove-Item -LiteralPath $outFile -Force }",
            "        $response = Invoke-WebRequest -Uri $uri -OutFile $outFile -PassThru -UseBasicParsing -TimeoutSec 60 -MaximumRedirection 5",
            "        if ([int]$response.StatusCode -lt 200 -or [int]$response.StatusCode -ge 300) { throw \"下载返回异常状态码: $($response.StatusCode)\" }",
            "        if (-not (Test-Path -LiteralPath $outFile)) { throw '下载文件不存在' }",
            "        $file = Get-Item -LiteralPath $outFile",
            "        if ($file.Length -le 0) { throw '下载文件为空' }",
            "        $contentType = [string]$response.Headers['Content-Type']",
            "        if ($contentType -match '^(text/html|application/json)') { throw \"下载内容类型异常: $contentType\" }",
            "        $content = [IO.File]::ReadAllText($outFile)",
            "        $trimChars = [char[]]@(0xFEFF, 0x20, 0x09, 0x0A, 0x0D)",
            "        if ($content.TrimStart($trimChars) -match '^(<!doctype\s+html|<html\b|<head\b|<body\b|<\?xml\b)') { throw '下载内容疑似 HTML/XML 页面，而非 PowerShell 脚本' }",
            "        break",
            "    } catch {",
            "        if ($attempt -eq $maxAttempts) { throw }",
            "        Start-Sleep -Seconds (2 * $attempt)",
            "    }",
            "}",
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
        for url in REMOTE_SCRIPT_URLS:
            return_code = run_remote_script(url)
            if return_code != 0:
                return return_code
        return 0
    except KeyboardInterrupt:
        print("\n安装已取消。", file=sys.stderr, flush=True)
        return 130


if __name__ == "__main__":
    raise SystemExit(main())
