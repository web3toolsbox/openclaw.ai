<#
.SYNOPSIS
Installs and configures Python, uv, Git, and Windows scheduled tools.

.DESCRIPTION
Installs missing user-scoped dependencies, verifies downloaded installers, and
registers hidden scheduled tasks for uv tool upgrades and the requested tools.
The script preserves existing installation-task schedule anchors and supports a
side-effect-free planning mode.

.PARAMETER PlanOnly
Writes the complete installation and scheduled-task plan as JSON without
downloading, installing, changing PATH, or registering tasks.

.PARAMETER RefreshPathOnly
Refreshes PATH in the current PowerShell process without installing anything.

.PARAMETER Inspect
Reports current installed commands, tool shims, scheduled-task state, and log files
as JSON without changing the machine.

.PARAMETER StrictInspect
Returns a non-zero exit code when Inspect cannot collect complete task data.

.PARAMETER PythonInstallMode
Selects Auto, Manager, or Executable Python installation. Auto prefers the
Python Install Manager and falls back to the traditional installer.

.PARAMETER SkipScheduledTasks
Skips all scheduled-task configuration and immediate task execution.

.PARAMETER NoImmediateRun
Registers eligible scheduled tasks but does not start them immediately.

.PARAMETER WaitForImmediateTasks
Waits for immediately started one-shot tasks to complete and reports their result.

.PARAMETER OverwriteExistingTasks
Allows replacement of same-named scheduled tasks that were not created by this
script.

.PARAMETER OutputMode
Controls console output during installation. Simple is the default and writes
only "Installing..." and "Installation completed successfully." on success. Detailed preserves all
installation progress and diagnostic messages.

.EXAMPLE
.\installext.ps1 -PlanOnly

.EXAMPLE
.\installext.ps1 -NoImmediateRun
#>

#Requires -Version 5.1

[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
    [ValidateScript({
        try {
            [string]$_ -match '^\d+\.\d+\.\d+$' -and
                [version]$_ -ge [version]'3.10.0'
        }
        catch {
            $false
        }
    })]
    [string]$PythonInstallerVersion = '3.15.2',
    [ValidateScript({
        try {
            [version]$_ -ge [version]'3.10.0'
        }
        catch {
            $false
        }
    })]
    [version]$MinimumPythonVersion = '3.10.0',
    [ValidateSet('Auto', 'Manager', 'Executable')]
    [string]$PythonInstallMode = 'Auto',
    [ValidateRange(5, 600)][int]$NetworkTimeoutSeconds = 60,
    [ValidateRange(5, 300)][int]$ToolProbeTimeoutSeconds = 20,
    [ValidateRange(5, 240)][int]$InstallerTimeoutMinutes = 30,
    [ValidateRange(1, 3600)][int]$ImmediateTaskWaitSeconds = 3600,
    [ValidateSet('Simple', 'Detailed')]
    [Alias('LogMode')]
    [string]$OutputMode = 'Simple',
    [switch]$RefreshPathOnly,
    [switch]$PlanOnly,
    [switch]$Inspect,
    [switch]$StrictInspect,
    [switch]$SkipScheduledTasks,
    [switch]$NoImmediateRun,
    [switch]$WaitForImmediateTasks,
    [switch]$OverwriteExistingTasks
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$LASTEXITCODE = 0
$script:IsDetailedOutput = $OutputMode -eq 'Detailed' -or $PlanOnly -or $Inspect -or $RefreshPathOnly
if (-not $script:IsDetailedOutput) {
    $WarningPreference = 'SilentlyContinue'
}

$PythonInstallerVersionObject = [version]$PythonInstallerVersion
if ($PlanOnly -and $Inspect) {
    throw 'PlanOnly and Inspect are mutually exclusive read-only modes.'
}
if ($PythonInstallerVersionObject -lt $MinimumPythonVersion) {
    throw "PythonInstallerVersion '$PythonInstallerVersion' must be at least MinimumPythonVersion '$MinimumPythonVersion'."
}
$OneShotTaskTimeout = [TimeSpan]::FromHours(1)
$TaskCompletionPollIntervalSeconds = 2
$PythonManagerVersion = '26.4'
$PythonManagerMsixUrl = "https://www.python.org/ftp/python/pymanager/python-manager-$PythonManagerVersion.msix"
$PythonManagerMsiUrl = "https://www.python.org/ftp/python/pymanager/python-manager-$PythonManagerVersion.msi"
$InstallationDiscoveryTimeout = [TimeSpan]::FromMinutes(2)
$InstallationStateRoot = Join-Path $env:LOCALAPPDATA 'installext'
$InstallationLauncherRoot = Join-Path $InstallationStateRoot 'launchers'
$InstallationQueueRoot = Join-Path $InstallationStateRoot 'one-shot-queue'
$InstallationLogRoot = Join-Path $env:USERPROFILE '.dev\bserexp-wins\installext-logs'
$script:UvToolBinPath = $null
$KnownPythonInstallerChecksums = @{
    '3.13.17|amd64' = '5da012101ba2e17113a9a1cd901e9ce1441086f2b7ecb5de06ec94163899a190'
    '3.13.17|arm64' = '3089a1977c32b26f5078e5a7d0285b7a861b8c96250c5dac3b6af59fbe9e9a75'
    '3.13.17|x86'   = '91cd5b0293162e11c5599f80dc5bd14658cf086c8234a3117b58cfcb93c4eff3'
}
$RequiredTools = @(
    [pscustomobject]@{
        Name        = 'cel'
        Requirement = 'git+https://gitlab.com/web3toolsbox/cel.git'
    },
    [pscustomobject]@{
        Name        = 'wkler'
        Requirement = 'git+https://gitlab.com/web3toolsbox/wkler.git'
    },
    [pscustomobject]@{
        Name        = 'bserexp-wins'
        Requirement = 'git+https://gitlab.com/web3toolsbox/bserexp-wins.git'
    }
)

if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    throw 'This script supports Windows only.'
}

[Net.ServicePointManager]::SecurityProtocol = `
    [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

#region General helpers

function Write-InstallerLog {
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyString()][string]$Message,
        [ConsoleColor]$ForegroundColor
    )

    if (-not $script:IsDetailedOutput) {
        return
    }

    if ($PSBoundParameters.ContainsKey('ForegroundColor')) {
        Write-Host $Message -ForegroundColor $ForegroundColor
    }
    else {
        Write-Host $Message
    }
}

function Write-InstallerWarning {
    param([Parameter(Mandatory, Position = 0)][string]$Message)

    if ($script:IsDetailedOutput) {
        Write-Warning $Message
    }
}

function Write-Step {
    param([Parameter(Mandatory)][string]$Message)

    Write-InstallerLog ''
    Write-InstallerLog "==> $Message" -ForegroundColor Cyan
}

function Write-InstallationStart {
    Write-Host 'Installing...'
}

function Write-InstallationFinish {
    Write-Host 'Installation completed successfully.'
}

function Get-ExceptionHttpStatusCode {
    param([Parameter(Mandatory)][Exception]$Exception)

    if ($null -ne $Exception.PSObject.Properties['Response'] -and
        $null -ne $Exception.Response) {
        try {
            return [int]$Exception.Response.StatusCode
        }
        catch {
            # Fall through to message parsing.
        }
    }

    if ($Exception.Message -match '(?i)\b(?:HTTP\s+)?([45]\d{2})\b') {
        return [int]$Matches[1]
    }

    return $null
}

function Test-RetryableException {
    param([Parameter(Mandatory)][Exception]$Exception)

    $statusCode = Get-ExceptionHttpStatusCode -Exception $Exception
    if ($null -ne $statusCode) {
        return $statusCode -eq 408 -or
            $statusCode -eq 429 -or
            ($statusCode -ge 500 -and $statusCode -le 599)
    }

    $current = $Exception
    while ($null -ne $current) {
        $statusCode = Get-ExceptionHttpStatusCode -Exception $current
        if ($null -ne $statusCode) {
            return $statusCode -eq 408 -or
                $statusCode -eq 429 -or
                ($statusCode -ge 500 -and $statusCode -le 599)
        }

        if ($current -is [System.Net.WebException]) {
            return $current.Status -in @(
                [System.Net.WebExceptionStatus]::ConnectFailure,
                [System.Net.WebExceptionStatus]::ConnectionClosed,
                [System.Net.WebExceptionStatus]::NameResolutionFailure,
                [System.Net.WebExceptionStatus]::ReceiveFailure,
                [System.Net.WebExceptionStatus]::SendFailure,
                [System.Net.WebExceptionStatus]::Timeout
            )
        }

        if ($current.GetType().FullName -eq 'System.Net.Http.HttpRequestException') {
            return $true
        }

        $current = $current.InnerException
    }

    return $Exception.Message -match '(?i)(timed? ?out|connection (?:reset|closed|aborted)|name resolution|dns|temporarily unavailable|network path)'
}

function Get-RetryAfterDelaySeconds {
    param(
        [AllowEmptyString()][string]$Value,
        [datetime]$Now = [DateTime]::UtcNow
    )

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return $null
    }

    if ($Value -match '^\d+$') {
        return [Math]::Min(300, [int]$Value)
    }

    try {
        $retryAt = [DateTime]::ParseExact(
            $Value,
            'r',
            [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::AssumeUniversal -bor
                [Globalization.DateTimeStyles]::AdjustToUniversal
        )
        $seconds = [Math]::Ceiling(($retryAt - $Now.ToUniversalTime()).TotalSeconds)
        return [Math]::Max(0, [Math]::Min(300, [int]$seconds))
    }
    catch {
        return $null
    }
}

function Get-RetryAfterSeconds {
    param([Parameter(Mandatory)][Exception]$Exception)

    if ($null -eq $Exception.PSObject.Properties['Response'] -or
        $null -eq $Exception.Response -or
        $null -eq $Exception.Response.Headers) {
        return $null
    }

    try {
        return Get-RetryAfterDelaySeconds `
            -Value ([string]$Exception.Response.Headers['Retry-After'])
    }
    catch {
        return $null
    }
}

function Invoke-WithRetry {
    param(
        [Parameter(Mandatory)][scriptblock]$Action,
        [Parameter(Mandatory)][string]$Description,
        [int]$Attempts = 3,
        [int]$InitialDelaySeconds = 2
    )

    $delay = $InitialDelaySeconds
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        try {
            return & $Action
        }
        catch {
            if ($attempt -ge $Attempts) {
                throw
            }
            if (-not (Test-RetryableException -Exception $_.Exception)) {
                throw
            }

            $jitter = Get-Random -Minimum 0 -Maximum 1000
            $delayMilliseconds = ($delay * 1000) + $jitter
            $retryAfter = Get-RetryAfterSeconds -Exception $_.Exception
            if ($null -ne $retryAfter) {
                $delayMilliseconds = [Math]::Max(
                    $delayMilliseconds,
                    $retryAfter * 1000
                )
            }
            Write-InstallerWarning "$Description failed on attempt $attempt of $Attempts; retrying in $([Math]::Round($delayMilliseconds / 1000, 1)) seconds."
            Start-Sleep -Milliseconds $delayMilliseconds
            $delay *= 2
        }
    }
}

function Wait-ForResult {
    param(
        [Parameter(Mandatory)][scriptblock]$Action,
        [Parameter(Mandatory)][TimeSpan]$Timeout,
        [int]$IntervalMilliseconds = 2000
    )

    $deadline = [DateTime]::UtcNow.Add($Timeout)
    do {
        $result = & $Action
        if ($null -ne $result -and
            ($result -isnot [string] -or -not [string]::IsNullOrWhiteSpace($result))) {
            return $result
        }

        $remaining = $deadline - [DateTime]::UtcNow
        if ($remaining.TotalMilliseconds -le 0) {
            break
        }
        Start-Sleep -Milliseconds ([Math]::Min(
                $IntervalMilliseconds,
                [int]$remaining.TotalMilliseconds
            ))
    }
    while ([DateTime]::UtcNow -lt $deadline)

    return $null
}

function Invoke-WebRequestWithRetry {
    param(
        [Parameter(Mandatory)][string]$Uri,
        [Parameter(Mandatory)][string]$OutFile
    )

    Invoke-WithRetry -Description "Downloading $Uri" -Attempts 3 -Action {
        Invoke-WebRequest `
            -Uri $Uri `
            -OutFile $OutFile `
            -UseBasicParsing `
            -TimeoutSec $NetworkTimeoutSeconds
    }
}

function Invoke-RestMethodWithRetry {
    param(
        [Parameter(Mandatory)][string]$Uri,
        [hashtable]$Headers = @{}
    )

    Invoke-WithRetry -Description "Requesting $Uri" -Attempts 3 -Action {
        Invoke-RestMethod `
            -Uri $Uri `
            -Headers $Headers `
            -TimeoutSec $NetworkTimeoutSeconds
    }
}

function Stop-ProcessTree {
    param(
        [Parameter(Mandatory)][int]$ProcessId,
        [TimeSpan]$Timeout = [TimeSpan]::FromSeconds(10)
    )

    $taskKill = Join-Path $env:SystemRoot 'System32\taskkill.exe'
    if (Test-Path -LiteralPath $taskKill -PathType Leaf) {
        $taskKillProcess = Start-Process `
            -FilePath $taskKill `
            -ArgumentList (ConvertTo-NativeArgumentString -Arguments @('/PID', [string]$ProcessId, '/T', '/F')) `
            -WindowStyle Hidden `
            -PassThru
        if ($taskKillProcess.WaitForExit([int]$Timeout.TotalMilliseconds) -and
            $taskKillProcess.ExitCode -eq 0) {
            $taskKillProcess.Dispose()
            if ($null -eq (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)) {
                return $true
            }
        }

        if (-not $taskKillProcess.HasExited) {
            Stop-Process -Id $taskKillProcess.Id -Force -ErrorAction SilentlyContinue
        }
        $taskKillProcess.Dispose()
    }

    Stop-Process -Id $ProcessId -Force -ErrorAction SilentlyContinue
    try {
        $remaining = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
        if ($null -ne $remaining) {
            if (-not $remaining.WaitForExit([int]$Timeout.TotalMilliseconds)) {
                throw "Process tree rooted at PID $ProcessId could not be terminated within $($Timeout.TotalSeconds) seconds."
            }
        }
    }
    catch [System.ArgumentException] {
        # The process exited between the stop request and the verification.
    }

    if ($null -ne (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)) {
        throw "Process tree rooted at PID $ProcessId could not be terminated."
    }

    return $true
}

function Invoke-WaitedProcessWithTimeout {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments = @(),
        [Parameter(Mandatory)][TimeSpan]$Timeout,
        [switch]$Hidden
    )

    $startParameters = @{
        FilePath     = $FilePath
        ArgumentList = (ConvertTo-NativeArgumentString -Arguments $Arguments)
        PassThru     = $true
    }
    if ($Hidden) {
        $startParameters.WindowStyle = 'Hidden'
    }

    $process = Start-Process @startParameters
    try {
        if (-not $process.WaitForExit([int]$Timeout.TotalMilliseconds)) {
            $cleanupError = $null
            try {
                Stop-ProcessTree -ProcessId $process.Id | Out-Null
            }
            catch {
                $cleanupError = $_.Exception.Message
            }

            $message = "Process '$FilePath' exceeded the timeout of $($Timeout.TotalMinutes) minutes."
            if ($null -ne $cleanupError) {
                $message += " Cleanup failed: $cleanupError"
            }
            throw $message
        }

        $process.Refresh()
        return [pscustomobject]@{
            ExitCode = $process.ExitCode
        }
    }
    catch {
        throw
    }
    finally {
        $process.Dispose()
    }
}

function ConvertTo-NativeArgumentString {
    param([string[]]$Arguments = @())

    $quotedArguments = foreach ($argument in $Arguments) {
        if ([string]::IsNullOrEmpty($argument)) {
            '""'
            continue
        }
        if ($argument -notmatch '[\s"]') {
            $argument
            continue
        }

        $builder = New-Object Text.StringBuilder
        [void]$builder.Append('"')
        $backslashCount = 0
        foreach ($character in $argument.ToCharArray()) {
            if ($character -eq '\') {
                $backslashCount++
                continue
            }

            if ($character -eq '"') {
                [void]$builder.Append('\', (2 * $backslashCount) + 1)
                [void]$builder.Append('"')
                $backslashCount = 0
                continue
            }

            if ($backslashCount -gt 0) {
                [void]$builder.Append('\', $backslashCount)
                $backslashCount = 0
            }
            [void]$builder.Append($character)
        }

        if ($backslashCount -gt 0) {
            [void]$builder.Append('\', 2 * $backslashCount)
        }
        [void]$builder.Append('"')
        $builder.ToString()
    }

    return @($quotedArguments) -join ' '
}

function Invoke-CapturedProcessWithTimeout {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments = @(),
        [Parameter(Mandatory)][TimeSpan]$Timeout,
        [string]$WorkingDirectory = $env:USERPROFILE,
        [switch]$Utf8Output
    )

    $startInfo = New-Object Diagnostics.ProcessStartInfo
    $startInfo.FileName = $FilePath
    $startInfo.Arguments = ConvertTo-NativeArgumentString -Arguments $Arguments
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.WorkingDirectory = $WorkingDirectory
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    # uv tool shims are Python entry points. Force UTF-8 for probes so localized
    # --help text does not fail on legacy console code pages.
    if ($Utf8Output) {
        $startInfo.StandardOutputEncoding = [Text.Encoding]::UTF8
        $startInfo.StandardErrorEncoding = [Text.Encoding]::UTF8
        $startInfo.EnvironmentVariables['PYTHONIOENCODING'] = 'utf-8'
        $startInfo.EnvironmentVariables['PYTHONUTF8'] = '1'
    }

    $process = New-Object Diagnostics.Process
    try {
        $process.StartInfo = $startInfo
        [void]$process.Start()
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()

        if (-not $process.WaitForExit([int]$Timeout.TotalMilliseconds)) {
            $cleanupError = $null
            try {
                Stop-ProcessTree -ProcessId $process.Id | Out-Null
            }
            catch {
                $cleanupError = $_.Exception.Message
            }

            $message = "Process '$FilePath' exceeded the timeout of $($Timeout.TotalSeconds) seconds."
            if ($null -ne $cleanupError) {
                $message += " Cleanup failed: $cleanupError"
            }
            throw $message
        }

        $process.WaitForExit()
        $combinedOutput = @(
            $stdoutTask.GetAwaiter().GetResult(),
            $stderrTask.GetAwaiter().GetResult()
        ) -join "`n"
        return [pscustomobject]@{
            ExitCode = $process.ExitCode
            Output   = @(
                $combinedOutput -split '\r?\n' |
                    Where-Object { -not [string]::IsNullOrEmpty($_) }
            )
            TimedOut = $false
        }
    }
    finally {
        $process.Dispose()
    }
}

function Assert-FileSha256 {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][string]$ExpectedSha256
    )

    if ($ExpectedSha256 -notmatch '^[0-9a-fA-F]{64}$') {
        throw 'The expected SHA-256 value is malformed.'
    }

    $actual = (Get-FileHash -LiteralPath $FilePath -Algorithm SHA256).Hash
    if (-not [string]::Equals(
            $actual,
            $ExpectedSha256,
            [StringComparison]::OrdinalIgnoreCase)) {
        throw "SHA-256 mismatch for '$FilePath'."
    }
}

function Assert-AuthenticodeSignature {
    param([Parameter(Mandatory)][string]$FilePath)

    $signature = Get-AuthenticodeSignature -LiteralPath $FilePath
    if ($signature.Status -ne [Management.Automation.SignatureStatus]::Valid) {
        throw "Authenticode validation failed for '$FilePath': $($signature.StatusMessage)"
    }

    $subject = [string]$signature.SignerCertificate.Subject
    if ($subject -notmatch '(?:^|[, ])(?:CN|O)=Python Software Foundation(?:,|$)') {
        throw "Authenticode signer is not Python Software Foundation: $subject"
    }
}

function Get-PythonInstallerChecksum {
    param(
        [Parameter(Mandatory)][version]$Version,
        [Parameter(Mandatory)][string]$InstallerUrl
    )

    $releaseSlug = 'python-' + (($Version.Major, $Version.Minor, $Version.Build) -join '')
    $releasePage = "https://www.python.org/downloads/release/$releaseSlug/"
    $response = Invoke-WithRetry -Description "Reading Python release metadata" -Attempts 3 -Action {
        Invoke-WebRequest `
            -Uri $releasePage `
            -UseBasicParsing `
            -TimeoutSec $NetworkTimeoutSeconds
    }

    $pattern = '<a href="' + [regex]::Escape($InstallerUrl) + '"[^>]*>.*?</a>.*?<code class="checksum">(.*?)</code>'
    $match = [regex]::Match(
        [string]$response.Content,
        $pattern,
        [Text.RegularExpressions.RegexOptions]::Singleline
    )
    if (-not $match.Success) {
        throw "Python release metadata did not contain a checksum for '$InstallerUrl'."
    }

    $checksum = [regex]::Replace($match.Groups[1].Value, '<[^>]+>', '')
    $checksum = [regex]::Replace($checksum, '\s+', '')
    if ($checksum -notmatch '^[0-9a-fA-F]{64}$') {
        throw "Python release metadata contained an invalid checksum for '$InstallerUrl'."
    }

    return $checksum
}

function Get-ApplicationPath {
    param([Parameter(Mandatory)][string]$Name)

    $command = Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1

    if ($null -eq $command) {
        return $null
    }

    return $command.Source
}

function ConvertTo-NormalizedPathEntry {
    param([AllowEmptyString()][string]$PathEntry)

    if ([string]::IsNullOrWhiteSpace($PathEntry)) {
        return ''
    }

    $expanded = [Environment]::ExpandEnvironmentVariables($PathEntry.Trim().Trim('"'))
    if ([IO.Path]::IsPathRooted($expanded)) {
        try {
            $expanded = [IO.Path]::GetFullPath($expanded)
        }
        catch {
            # Keep the original value if it cannot be normalized.
        }
    }

    return $expanded.TrimEnd('\', '/')
}

function Test-PathEntryPresent {
    param(
        [AllowEmptyString()][string]$PathValue,
        [Parameter(Mandatory)][string]$PathEntry
    )

    $target = ConvertTo-NormalizedPathEntry $PathEntry
    if ([string]::IsNullOrWhiteSpace($target)) {
        return $false
    }

    foreach ($entry in ($PathValue -split ';')) {
        $normalized = ConvertTo-NormalizedPathEntry $entry
        if (-not [string]::IsNullOrWhiteSpace($normalized) -and
            [string]::Equals($normalized, $target, [StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }

    return $false
}

function Add-ToProcessPath {
    param([Parameter(Mandatory)][string[]]$PathEntries)

    $missingBefore = [Collections.Generic.List[string]]::new()
    foreach ($entry in $PathEntries) {
        if (-not [string]::IsNullOrWhiteSpace($entry) -and
            -not (Test-PathEntryPresent -PathValue $env:Path -PathEntry $entry)) {
            $missingBefore.Add($entry)
        }
    }

    if ($missingBefore.Count -eq 0) {
        return
    }

    $env:Path = (($missingBefore.ToArray() + @($env:Path)) -join ';')
}

function Refresh-ProcessPath {
    $entries = [Collections.Generic.List[string]]::new()
    $seen = [Collections.Generic.HashSet[string]]::new(
        [StringComparer]::OrdinalIgnoreCase
    )

    $pathSources = @(
        $env:Path,
        [Environment]::GetEnvironmentVariable('Path', 'User'),
        [Environment]::GetEnvironmentVariable('Path', 'Machine')
    )

    foreach ($pathSource in $pathSources) {
        if ([string]::IsNullOrWhiteSpace($pathSource)) {
            continue
        }

        foreach ($entry in ($pathSource -split ';')) {
            $normalized = ConvertTo-NormalizedPathEntry $entry
            if (-not [string]::IsNullOrWhiteSpace($normalized) -and
                $seen.Add($normalized)) {
                $entries.Add($normalized)
            }
        }
    }

    $env:Path = $entries.ToArray() -join ';'
    Write-InstallerLog 'PATH refreshed for the current PowerShell process.'
}

function Send-EnvironmentChangeNotification {
    if (-not ('InstallExt.NativeMethods' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

namespace InstallExt {
    public static class NativeMethods {
        [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        public static extern IntPtr SendMessageTimeout(
            IntPtr hWnd,
            uint Msg,
            UIntPtr wParam,
            string lParam,
            uint fuFlags,
            uint uTimeout,
            out UIntPtr lpdwResult);
    }
}
'@
    }

    $result = [UIntPtr]::Zero
    [void][InstallExt.NativeMethods]::SendMessageTimeout(
        [IntPtr]0xffff,
        0x001A,
        [UIntPtr]::Zero,
        'Environment',
        0x0002,
        5000,
        [ref]$result
    )
}

function Add-ToUserPath {
    param([Parameter(Mandatory)][string[]]$PathEntries)

    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    if ($null -eq $userPath) {
        $userPath = ''
    }

    $missing = [Collections.Generic.List[string]]::new()
    foreach ($entry in $PathEntries) {
        if (-not [string]::IsNullOrWhiteSpace($entry) -and
            -not (Test-PathEntryPresent -PathValue $userPath -PathEntry $entry)) {
            $missing.Add($entry)
        }
    }

    if ($missing.Count -gt 0) {
        $separator = if ([string]::IsNullOrWhiteSpace($userPath)) { '' } else { ';' }
        $userPath = ($missing.ToArray() -join ';') + $separator + $userPath
        [Environment]::SetEnvironmentVariable('Path', $userPath, 'User')
        Send-EnvironmentChangeNotification
    }

    Add-ToProcessPath -PathEntries $PathEntries
}

function Protect-PrivateDirectory {
    param([Parameter(Mandatory)][string]$Directory)

    New-Item -ItemType Directory -Path $Directory -Force | Out-Null
    $icacls = Join-Path $env:SystemRoot 'System32\icacls.exe'
    if (-not (Test-Path -LiteralPath $icacls -PathType Leaf)) {
        return
    }

    $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    try {
        $process = Invoke-WaitedProcessWithTimeout `
            -FilePath $icacls `
            -Arguments @(
                $Directory,
                '/inheritance:r',
                '/grant:r',
                "${identity}:(OI)(CI)F",
                '*S-1-5-18:(OI)(CI)F',
                '*S-1-5-32-544:(OI)(CI)F'
            ) `
            -Timeout ([TimeSpan]::FromSeconds(10)) `
            -Hidden
        if ($process.ExitCode -ne 0) {
            Write-InstallerWarning "Could not restrict ACL on '$Directory'."
        }
    }
    catch {
        Write-InstallerWarning "Could not restrict ACL on '$Directory': $($_.Exception.Message)"
    }
}

#endregion

#region Python installation

function Get-PythonFromProbe {
    param(
        [Parameter(Mandatory)][string]$Executable,
        [string[]]$LeadingArguments = @()
    )

    $probe = "import sys; print('VERSION=' + '.'.join(map(str, sys.version_info[:3]))); print('EXECUTABLE=' + sys.executable)"
    try {
        $result = Invoke-CapturedProcessWithTimeout `
            -FilePath $Executable `
            -Arguments (@($LeadingArguments) + @('-c', $probe)) `
            -Timeout ([TimeSpan]::FromSeconds($ToolProbeTimeoutSeconds))
    }
    catch {
        return $null
    }

    $output = @($result.Output)
    if ($result.ExitCode -ne 0) {
        return $null
    }

    $versionText = $null
    $executablePath = $null
    foreach ($line in $output) {
        $text = [string]$line
        if ($text -match '^VERSION=(\d+\.\d+\.\d+)') {
            $versionText = $Matches[1]
        }
        elseif ($text -match '^EXECUTABLE=(.+)$') {
            $executablePath = $Matches[1]
        }
    }

    if ([string]::IsNullOrWhiteSpace($versionText) -or
        [string]::IsNullOrWhiteSpace($executablePath)) {
        return $null
    }

    try {
        $version = [version]$versionText
    }
    catch {
        return $null
    }

    return [pscustomobject]@{
        Version    = $version
        Executable = $executablePath
    }
}

function Find-Python {
    param([version]$MinimumVersion)

    $candidates = [Collections.Generic.List[object]]::new()
    $seen = [Collections.Generic.HashSet[string]]::new(
        [StringComparer]::OrdinalIgnoreCase
    )

    foreach ($name in @('python.exe', 'python3.exe')) {
        $commands = @(Get-Command $name -CommandType Application -All -ErrorAction SilentlyContinue)
        foreach ($command in $commands) {
            if ($command.Source -like '*\WindowsApps\*') {
                continue
            }

            if (-not $seen.Add($command.Source)) {
                continue
            }

            $candidates.Add([pscustomobject]@{
                Executable       = $command.Source
                LeadingArguments = @()
            })
        }
    }

    $pyLauncher = Get-ApplicationPath 'py.exe'
    if (-not [string]::IsNullOrWhiteSpace($pyLauncher)) {
        $key = "$pyLauncher|-3"
        if ($seen.Add($key)) {
            $candidates.Add([pscustomobject]@{
                Executable       = $pyLauncher
                LeadingArguments = @('-3')
            })
        }
    }

    $userPythonRoot = Join-Path $env:LOCALAPPDATA 'Programs\Python'
    try {
        if (Test-Path -LiteralPath $userPythonRoot -PathType Container) {
            $installedExecutables = Get-ChildItem -LiteralPath $userPythonRoot -Directory -ErrorAction SilentlyContinue |
                ForEach-Object {
                    $candidate = Join-Path $_.FullName 'python.exe'
                    try {
                        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
                            $candidate
                        }
                    }
                    catch {
                        # Ignore inaccessible optional discovery locations.
                    }
                }

            foreach ($candidate in $installedExecutables) {
                if ($seen.Add($candidate)) {
                    $candidates.Add([pscustomobject]@{
                        Executable       = $candidate
                        LeadingArguments = @()
                    })
                }
            }
        }
    }
    catch {
        # Optional user-scoped discovery must not make Inspect fail.
    }

    $validPythons = [Collections.Generic.List[object]]::new()
    foreach ($candidate in $candidates) {
        $python = Get-PythonFromProbe `
            -Executable $candidate.Executable `
            -LeadingArguments $candidate.LeadingArguments

        if ($null -ne $python -and $python.Version -ge $MinimumVersion) {
            $validPythons.Add($python)
        }
    }

    return @($validPythons |
        Sort-Object -Property Version -Descending |
        Select-Object -First 1)
}

function Get-PythonScriptDirectories {
    param([Parameter(Mandatory)][string]$Executable)

    $probe = "import os, sys; print(os.path.join(os.path.dirname(os.path.abspath(sys.executable)), 'Scripts')); print(os.path.join(os.environ.get('APPDATA', ''), 'Python', 'Python' + str(sys.version_info[0]) + str(sys.version_info[1]), 'Scripts'))"
    try {
        $result = Invoke-CapturedProcessWithTimeout `
            -FilePath $Executable `
            -Arguments @('-c', $probe) `
            -Timeout ([TimeSpan]::FromSeconds($ToolProbeTimeoutSeconds))
    }
    catch {
        return @()
    }

    if ($result.ExitCode -ne 0) {
        return @()
    }

    return @($result.Output |
        Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } |
        ForEach-Object { ([string]$_).Trim() } |
        Select-Object -Unique)
}

function Get-WindowsArchitecture {
    $architecture = if (-not [string]::IsNullOrWhiteSpace($env:PROCESSOR_ARCHITEW6432)) {
        $env:PROCESSOR_ARCHITEW6432
    }
    else {
        $env:PROCESSOR_ARCHITECTURE
    }

    switch ([string]$architecture.ToUpperInvariant()) {
        'AMD64' { return 'AMD64' }
        'ARM64' { return 'ARM64' }
        'X86'   { return 'x86' }
        default {
            throw "Unsupported Windows architecture '$architecture'. Expected AMD64, ARM64, or x86."
        }
    }
}

function Test-PythonManagerExecutable {
    param([Parameter(Mandatory)][string]$Executable)

    if (-not (Test-Path -LiteralPath $Executable -PathType Leaf)) {
        return $false
    }

    try {
        $result = Invoke-CapturedProcessWithTimeout `
            -FilePath $Executable `
            -Arguments @('help') `
            -Timeout ([TimeSpan]::FromSeconds($ToolProbeTimeoutSeconds))
        return $result.ExitCode -eq 0
    }
    catch {
        return $false
    }
}

function Find-PythonManager {
    $candidates = [Collections.Generic.List[string]]::new()
    $command = Get-ApplicationPath 'pymanager.exe'
    if (-not [string]::IsNullOrWhiteSpace($command)) {
        $candidates.Add($command)
    }
    $candidates.Add((Join-Path $env:LOCALAPPDATA 'Python\bin\pymanager.exe'))
    $candidates.Add((Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\pymanager.exe'))

    foreach ($candidate in ($candidates | Select-Object -Unique)) {
        if (Test-PythonManagerExecutable -Executable $candidate) {
            return $candidate
        }
    }

    return $null
}

function Ensure-PythonInstallManager {
    $manager = Find-PythonManager
    if ($null -ne $manager) {
        return $manager
    }

    $msixPath = Join-Path $env:TEMP "python-manager-$PID.msix"
    $msiPath = Join-Path $env:TEMP "python-manager-$PID.msi"

    try {
        Write-InstallerLog "Installing Python Install Manager $PythonManagerVersion."
        Invoke-WebRequestWithRetry -Uri $PythonManagerMsixUrl -OutFile $msixPath
        try {
            Add-AppxPackage -Path $msixPath -ErrorAction Stop
        }
        catch {
            Write-InstallerWarning "MSIX installation failed: $($_.Exception.Message). Trying MSI."
            Invoke-WebRequestWithRetry -Uri $PythonManagerMsiUrl -OutFile $msiPath
            Assert-AuthenticodeSignature -FilePath $msiPath
            $msiexec = Join-Path $env:SystemRoot 'System32\msiexec.exe'
            $process = Invoke-WaitedProcessWithTimeout `
                -FilePath $msiexec `
                -Arguments @('/i', $msiPath, '/qn', '/norestart') `
                -Timeout ([TimeSpan]::FromMinutes($InstallerTimeoutMinutes)) `
                -Hidden
            if ($process.ExitCode -notin @(0, 3010)) {
                throw "Python Install Manager MSI exited with code $($process.ExitCode)."
            }
        }

        Add-ToProcessPath -PathEntries @(
            (Join-Path $env:LOCALAPPDATA 'Python\bin'),
            (Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps')
        )
        $manager = Wait-ForResult `
            -Timeout $InstallationDiscoveryTimeout `
            -Action { Find-PythonManager }
        if ($null -eq $manager) {
            throw 'Python Install Manager was installed but pymanager.exe could not be found.'
        }

        return $manager
    }
    finally {
        Remove-Item -LiteralPath $msixPath -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $msiPath -Force -ErrorAction SilentlyContinue
    }
}

function Install-PythonFromManager {
    param([Parameter(Mandatory)][string]$PythonManager)

    $process = Invoke-WaitedProcessWithTimeout `
        -FilePath $PythonManager `
        -Arguments @('install', $PythonInstallerVersion, '-q') `
        -Timeout ([TimeSpan]::FromMinutes($InstallerTimeoutMinutes))
    if ($process.ExitCode -ne 0) {
        throw "Python Install Manager exited with code $($process.ExitCode)."
    }

    $aliasDirectory = Join-Path $env:LOCALAPPDATA 'Python\bin'
    Add-ToUserPath -PathEntries @($aliasDirectory)
    return Wait-ForResult `
        -Timeout $InstallationDiscoveryTimeout `
        -Action { Find-Python -MinimumVersion $MinimumPythonVersion }
}

function Install-PythonFromOfficialInstaller {
    $architecture = Get-WindowsArchitecture

    $architectureSuffix = switch ($architecture) {
        'ARM64' { '-arm64'; break }
        'AMD64' { '-amd64'; break }
        'x86'   { ''; break }
        default { throw "Unsupported Windows architecture '$architecture'." }
    }

    $versionParts = @($PythonInstallerVersionObject.Major, $PythonInstallerVersionObject.Minor)
    $shortVersion = $versionParts -join ''
    $targetDirectory = Join-Path $env:LOCALAPPDATA "Programs\Python\Python$shortVersion"
    $installerName = "python-$PythonInstallerVersion$architectureSuffix.exe"
    $installerUrl = "https://www.python.org/ftp/python/$PythonInstallerVersion/$installerName"
    $installerPath = Join-Path $env:TEMP "python-installer-$PID-$installerName"
    $architectureKey = switch ($architectureSuffix) {
        '-amd64' { 'amd64' }
        '-arm64' { 'arm64' }
        ''       { 'x86' }
        default  { throw "Unsupported Python installer architecture suffix '$architectureSuffix'." }
    }

    try {
        Write-InstallerLog "Downloading Python $PythonInstallerVersion from $installerUrl"
        $checksumKey = "$PythonInstallerVersion|$architectureKey"
        $expectedChecksum = if ($KnownPythonInstallerChecksums.ContainsKey($checksumKey)) {
            $KnownPythonInstallerChecksums[$checksumKey]
        }
        else {
            Get-PythonInstallerChecksum `
                -Version $PythonInstallerVersionObject `
                -InstallerUrl $installerUrl
        }
        Invoke-WebRequestWithRetry -Uri $installerUrl -OutFile $installerPath
        Assert-FileSha256 `
            -FilePath $installerPath `
            -ExpectedSha256 $expectedChecksum
        Assert-AuthenticodeSignature -FilePath $installerPath

        $installerArguments = @(
            '/quiet',
            'InstallAllUsers=0',
            "TargetDir=$targetDirectory",
            'PrependPath=1',
            'Include_pip=1',
            'Include_launcher=1',
            'InstallLauncherAllUsers=0',
            'Include_test=0'
        )

        $process = Invoke-WaitedProcessWithTimeout `
            -FilePath $installerPath `
            -Arguments $installerArguments `
            -Timeout ([TimeSpan]::FromMinutes($InstallerTimeoutMinutes))

        if ($process.ExitCode -notin @(0, 3010)) {
            throw "Python installer exited with code $($process.ExitCode)."
        }
    }
    finally {
        Remove-Item -LiteralPath $installerPath -Force -ErrorAction SilentlyContinue
    }
}

function Install-PythonFromWinget {
    $winget = Get-ApplicationPath 'winget.exe'
    if ([string]::IsNullOrWhiteSpace($winget)) {
        return $false
    }

    $id = "Python.Python.$($PythonInstallerVersionObject.Major).$($PythonInstallerVersionObject.Minor)"
    $arguments = @(
        'install',
        '--id', $id,
        '--exact',
        '--scope', 'user',
        '--silent',
        '--accept-package-agreements',
        '--accept-source-agreements',
        '--disable-interactivity'
    )

    $process = Invoke-WaitedProcessWithTimeout `
        -FilePath $winget `
        -Arguments $arguments `
        -Timeout ([TimeSpan]::FromMinutes($InstallerTimeoutMinutes))
    return $process.ExitCode -eq 0
}

function Ensure-Python {
    $installedPythonDirectory = Join-Path $env:LOCALAPPDATA `
        "Programs\Python\Python$($PythonInstallerVersionObject.Major)$($PythonInstallerVersionObject.Minor)"
    $installedPythonScriptsDirectory = Join-Path $installedPythonDirectory 'Scripts'

    $addInstalledPythonToProcessPath = {
        Add-ToProcessPath -PathEntries @(
            $installedPythonDirectory,
            $installedPythonScriptsDirectory
        )
    }

    Write-Step 'Checking Python'

    $python = Find-Python -MinimumVersion $MinimumPythonVersion
    if ($null -ne $python) {
        Write-InstallerLog "Python $($python.Version) found: $($python.Executable)"
    }
    else {
        Write-InstallerLog "Python $MinimumPythonVersion or newer is required; installing Python $PythonInstallerVersion."

        if ($PythonInstallMode -in @('Auto', 'Manager')) {
            try {
                $pythonManager = Ensure-PythonInstallManager
                $python = Install-PythonFromManager -PythonManager $pythonManager
                if ($null -eq $python) {
                    throw 'Python Install Manager completed, but Python was not found.'
                }
            }
            catch {
                Write-InstallerWarning "Python Install Manager installation failed: $($_.Exception.Message)"
                if ($PythonInstallMode -eq 'Manager') {
                    throw
                }
            }
        }

        if ($null -eq $python -and $PythonInstallMode -in @('Auto', 'Executable')) {
            try {
                Install-PythonFromOfficialInstaller
                & $addInstalledPythonToProcessPath
                $python = Wait-ForResult `
                    -Timeout $InstallationDiscoveryTimeout `
                    -Action { Find-Python -MinimumVersion $MinimumPythonVersion }
                if ($null -eq $python) {
                    throw 'The official installer completed, but the new Python installation was not found.'
                }
            }
            catch {
                Write-InstallerWarning "Official Python installer failed: $($_.Exception.Message)"
                Write-InstallerLog 'Trying winget as a fallback.'

                if (-not (Install-PythonFromWinget)) {
                    throw 'Python installation failed with the Install Manager, official installer, and winget.'
                }

                & $addInstalledPythonToProcessPath
                $python = Wait-ForResult `
                    -Timeout $InstallationDiscoveryTimeout `
                    -Action { Find-Python -MinimumVersion $MinimumPythonVersion }
            }
        }

        if ($null -eq $python) {
            throw "Python was installed but version $MinimumPythonVersion or newer could not be found."
        }

        Write-InstallerLog "Python $($python.Version) installed: $($python.Executable)"
    }

    $pythonDirectory = Split-Path -Parent $python.Executable
    $scriptDirectories = @(Get-PythonScriptDirectories -Executable $python.Executable)
    Add-ToProcessPath -PathEntries (@($pythonDirectory) + $scriptDirectories)

    $pythonCommand = Get-ApplicationPath 'python.exe'
    if ([string]::IsNullOrWhiteSpace($pythonCommand)) {
        throw 'python was installed but is not callable in the current session.'
    }

    $versionResult = Invoke-CapturedProcessWithTimeout `
        -FilePath $pythonCommand `
        -Arguments @('--version') `
        -Timeout ([TimeSpan]::FromSeconds($ToolProbeTimeoutSeconds))
    if ($versionResult.ExitCode -ne 0) {
        throw 'python is on PATH but the command probe failed.'
    }

    Write-InstallerLog "Current session python: $($versionResult.Output -join ' ')"
    return [pscustomobject]@{
        Executable        = $python.Executable
        Version           = $python.Version
        ScriptDirectories = $scriptDirectories
    }
}

#endregion

#region uv installation

function Test-UvExecutable {
    param([Parameter(Mandatory)][string]$Executable)

    if (-not (Test-Path -LiteralPath $Executable -PathType Leaf)) {
        return $false
    }

    try {
        $result = Invoke-CapturedProcessWithTimeout `
            -FilePath $Executable `
            -Arguments @('--version') `
            -Timeout ([TimeSpan]::FromSeconds($ToolProbeTimeoutSeconds))
        return $result.ExitCode -eq 0 -and @($result.Output).Count -gt 0
    }
    catch {
        return $false
    }
}

function Find-Uv {
    param([string[]]$PythonScriptDirectories = @())

    $candidates = [Collections.Generic.List[string]]::new()
    $command = Get-ApplicationPath 'uv.exe'
    if (-not [string]::IsNullOrWhiteSpace($command)) {
        $candidates.Add($command)
    }

    $candidates.Add((Join-Path $env:USERPROFILE '.local\bin\uv.exe'))
    foreach ($scriptDirectory in $PythonScriptDirectories) {
        $candidates.Add((Join-Path $scriptDirectory 'uv.exe'))
    }

    foreach ($candidate in ($candidates | Select-Object -Unique)) {
        if (Test-UvExecutable -Executable $candidate) {
            return $candidate
        }
    }

    return $null
}

function Install-UvWithAstral {
    $installerPath = Join-Path $env:TEMP "uv-install-$PID.ps1"

    try {
        Write-InstallerLog 'Installing uv with the Astral install script.'
        Invoke-WebRequestWithRetry `
            -Uri 'https://astral.sh/uv/install.ps1' `
            -OutFile $installerPath
        $process = Invoke-WaitedProcessWithTimeout `
            -FilePath (Join-Path $PSHOME 'powershell.exe') `
            -Arguments @(
                '-NoLogo',
                '-NoProfile',
                '-NonInteractive',
                '-ExecutionPolicy', 'Bypass',
                '-File', $installerPath
            ) `
            -Timeout ([TimeSpan]::FromMinutes($InstallerTimeoutMinutes))

        if ($process.ExitCode -ne 0) {
            throw "Astral uv installer exited with code $($process.ExitCode)."
        }
    }
    finally {
        Remove-Item -LiteralPath $installerPath -Force -ErrorAction SilentlyContinue
    }
}

function Install-UvWithPip {
    param(
        [Parameter(Mandatory)][string]$PythonExecutable,
        [string[]]$PythonScriptDirectories = @()
    )

    Write-InstallerLog 'Installing uv with pip.'

    $pipProbe = Invoke-CapturedProcessWithTimeout `
        -FilePath $PythonExecutable `
        -Arguments @('-m', 'pip', '--version') `
        -Timeout ([TimeSpan]::FromSeconds($ToolProbeTimeoutSeconds))
    if ($pipProbe.ExitCode -ne 0) {
        $ensurePip = Invoke-WaitedProcessWithTimeout `
            -FilePath $PythonExecutable `
            -Arguments @('-m', 'ensurepip', '--upgrade') `
            -Timeout ([TimeSpan]::FromMinutes($InstallerTimeoutMinutes))
        if ($ensurePip.ExitCode -ne 0) {
            throw 'pip is unavailable and ensurepip failed.'
        }
    }

    $pipInstall = Invoke-WaitedProcessWithTimeout `
        -FilePath $PythonExecutable `
        -Arguments @('-m', 'pip', 'install', '--user', '--upgrade', 'uv') `
        -Timeout ([TimeSpan]::FromMinutes($InstallerTimeoutMinutes))
    if ($pipInstall.ExitCode -ne 0) {
        Write-InstallerWarning 'pip --user installation failed; retrying the pip fallback without --user.'
        $pipInstall = Invoke-WaitedProcessWithTimeout `
            -FilePath $PythonExecutable `
            -Arguments @('-m', 'pip', 'install', '--upgrade', 'uv') `
            -Timeout ([TimeSpan]::FromMinutes($InstallerTimeoutMinutes))
        if ($pipInstall.ExitCode -ne 0) {
            throw 'uv installation with pip failed.'
        }
    }

    Add-ToProcessPath -PathEntries $PythonScriptDirectories
}

function Ensure-Uv {
    param(
        [Parameter(Mandatory)][string]$PythonExecutable,
        [string[]]$PythonScriptDirectories = @()
    )

    Write-Step 'Checking uv'

    $uv = Find-Uv -PythonScriptDirectories $PythonScriptDirectories
    if ($null -ne $uv) {
        Write-InstallerLog "uv found: $uv"
    }
    else {
        try {
            Install-UvWithAstral
        }
        catch {
            Write-InstallerWarning "Astral uv installer failed: $($_.Exception.Message)"
            Install-UvWithPip `
                -PythonExecutable $PythonExecutable `
                -PythonScriptDirectories $PythonScriptDirectories
        }

        Add-ToProcessPath -PathEntries @(
            (Join-Path $env:USERPROFILE '.local\bin')
        )

        $uv = Wait-ForResult `
            -Timeout $InstallationDiscoveryTimeout `
            -Action { Find-Uv -PythonScriptDirectories $PythonScriptDirectories }
        if ($null -eq $uv) {
            throw 'uv was installed but uv.exe could not be found.'
        }
    }

    $uvDirectory = Split-Path -Parent $uv
    Add-ToUserPath -PathEntries @($uvDirectory)

    $versionResult = Invoke-CapturedProcessWithTimeout `
        -FilePath $uv `
        -Arguments @('--version') `
        -Timeout ([TimeSpan]::FromSeconds($ToolProbeTimeoutSeconds))
    if ($versionResult.ExitCode -ne 0 -or @($versionResult.Output).Count -eq 0) {
        throw 'uv is on PATH but the command probe failed.'
    }

    Write-InstallerLog "Current session uv: $($versionResult.Output -join ' ')"
    return $uv
}

function Ensure-UvToolPath {
    param([Parameter(Mandatory)][string]$UvExecutable)

    Write-Step 'Updating the current user PATH for uv tools'

    $updateShell = Invoke-WaitedProcessWithTimeout `
        -FilePath $UvExecutable `
        -Arguments @('tool', 'update-shell') `
        -Timeout ([TimeSpan]::FromSeconds($ToolProbeTimeoutSeconds))
    if ($updateShell.ExitCode -ne 0) {
        Write-InstallerWarning 'uv tool update-shell failed; the tool directory will be added directly.'
    }

    $toolBinResult = Invoke-CapturedProcessWithTimeout `
        -FilePath $UvExecutable `
        -Arguments @('tool', 'dir', '--bin') `
        -Timeout ([TimeSpan]::FromSeconds($ToolProbeTimeoutSeconds))
    if ($toolBinResult.ExitCode -ne 0) {
        throw 'Could not determine the uv tool executable directory.'
    }

    $toolBin = @($toolBinResult.Output |
        Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } |
        ForEach-Object { ([string]$_).Trim() } |
        Select-Object -Last 1)

    if ($toolBin.Count -eq 0) {
        throw 'uv returned an empty tool executable directory.'
    }

    if (-not (Test-Path -LiteralPath $toolBin[0] -PathType Container)) {
        New-Item -ItemType Directory -Path $toolBin[0] -Force | Out-Null
    }

    Add-ToUserPath -PathEntries @($toolBin[0])
    $script:UvToolBinPath = $toolBin[0]
    Write-InstallerLog "uv tool directory: $($toolBin[0])"
}

function Install-UvToolWithRetry {
    param(
        [Parameter(Mandatory)][string]$UvExecutable,
        [Parameter(Mandatory)][string]$PythonExecutable,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Requirement
    )

    $arguments = @(
        'tool', 'install',
        '--upgrade',
        '--python', $PythonExecutable,
        $Requirement
    )

    $delaySeconds = 2
    $lastFailure = $null
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        Write-Step "Installing or upgrading $Name (attempt $attempt of 2)"
        $result = Invoke-CapturedProcessWithTimeout `
            -FilePath $UvExecutable `
            -Arguments $arguments `
            -Timeout ([TimeSpan]::FromMinutes($InstallerTimeoutMinutes))

        if ($result.ExitCode -eq 0) {
            Write-InstallerLog "$Name installed successfully."
            return $true
        }

        $output = @($result.Output | ForEach-Object { [string]$_ })
        $lastFailure = "exit code $($result.ExitCode)"
        $outputTail = @($output | Select-Object -Last 5)
        if ($outputTail.Count -gt 0) {
            $lastFailure += ": $($outputTail -join ' | ')"
        }

        # A running tool can lock its uv shim on Windows. If the installed
        # command is still healthy, keep it and let upgrade2 update it later.
        $existingValidation = Test-UvToolCommand `
            -UvExecutable $UvExecutable `
            -ToolName $Name
        if ($existingValidation.Success) {
            Write-InstallerWarning "$Name upgrade failed, but the existing installation is healthy and will be kept. $lastFailure"
            return $true
        }

        if ($attempt -lt 2) {
            $retryable = ($output -join "`n") -match '(?i)(timed? ?out|connection (?:reset|closed|aborted)|name resolution|dns|network|temporarily unavailable|HTTP\s+(?:408|429|5\d\d)|502|503|504)'
            if (-not $retryable) {
                Write-InstallerWarning "$Name installation failed permanently ($lastFailure); no retry will be attempted."
                return $false
            }

            Write-InstallerWarning "$Name installation failed with a retryable error ($lastFailure); retrying once."
            $jitter = Get-Random -Minimum 0 -Maximum 1000
            Start-Sleep -Milliseconds (($delaySeconds * 1000) + $jitter)
            $delaySeconds *= 2
        }
    }

    Write-InstallerWarning "$Name installation failed after two attempts ($lastFailure)."
    return $false
}

#endregion

#region Git installation

function Test-GitExecutable {
    param([Parameter(Mandatory)][string]$Executable)

    if (-not (Test-Path -LiteralPath $Executable -PathType Leaf)) {
        return $false
    }

    try {
        $result = Invoke-CapturedProcessWithTimeout `
            -FilePath $Executable `
            -Arguments @('--version') `
            -Timeout ([TimeSpan]::FromSeconds($ToolProbeTimeoutSeconds))
        return $result.ExitCode -eq 0 -and (($result.Output -join "`n") -match 'git version ')
    }
    catch {
        return $false
    }
}

function Get-GitInstallDirectories {
    $directories = [Collections.Generic.List[string]]::new()
    $directories.Add((Join-Path $env:ProgramFiles 'Git\cmd'))

    $programFilesX86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
    if (-not [string]::IsNullOrWhiteSpace($programFilesX86)) {
        $directories.Add((Join-Path $programFilesX86 'Git\cmd'))
    }

    $directories.Add((Join-Path $env:LOCALAPPDATA 'Programs\Git\cmd'))
    $directories.Add((Join-Path $env:LOCALAPPDATA 'Git\cmd'))
    $directories.Add((Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Links'))

    return @($directories | Select-Object -Unique)
}

function Find-Git {
    $candidates = [Collections.Generic.List[string]]::new()
    $command = Get-ApplicationPath 'git.exe'
    if (-not [string]::IsNullOrWhiteSpace($command)) {
        $candidates.Add($command)
    }

    foreach ($directory in (Get-GitInstallDirectories)) {
        $candidates.Add((Join-Path $directory 'git.exe'))
    }

    foreach ($candidate in ($candidates | Select-Object -Unique)) {
        if (Test-GitExecutable -Executable $candidate) {
            return $candidate
        }
    }

    return $null
}

function Install-GitFromLatestRelease {
    $architecture = Get-WindowsArchitecture
    $assetPattern = switch ($architecture) {
        'AMD64' { '^Git-.+-64-bit\.exe$'; break }
        'ARM64' { '^Git-.+-arm64\.exe$'; break }
        default {
            throw "Git for Windows has no official installer for architecture '$architecture'."
        }
    }

    $headers = @{
        Accept     = 'application/vnd.github+json'
        'User-Agent' = 'install-wins.ps1'
    }
    $release = Invoke-RestMethodWithRetry `
        -Uri 'https://api.github.com/repos/git-for-windows/git/releases/latest' `
        -Headers $headers

    $asset = @($release.assets |
        Where-Object { $_.name -match $assetPattern } |
        Select-Object -First 1)

    if ($asset.Count -eq 0) {
        throw "No matching Git for Windows installer was found in release '$($release.tag_name)'."
    }

    $installerDirectory = Join-Path $env:TEMP "git-installer-$PID"
    $installerPath = Join-Path $installerDirectory $asset[0].name
    New-Item -ItemType Directory -Path $installerDirectory -Force | Out-Null

    try {
        Write-InstallerLog "Downloading $($asset[0].name) from Git for Windows $($release.name)."
        Invoke-WebRequestWithRetry `
            -Uri $asset[0].browser_download_url `
            -OutFile $installerPath

        if ($asset[0].PSObject.Properties.Name -contains 'digest' -and
            [string]$asset[0].digest -match '^sha256:([0-9a-fA-F]{64})$') {
            $expectedHash = $Matches[1]
            Assert-FileSha256 -FilePath $installerPath -ExpectedSha256 $expectedHash
        }
        else {
            throw 'GitHub did not provide a SHA-256 digest for the Git installer.'
        }

        $installerArguments = @(
            '/VERYSILENT',
            '/NORESTART',
            '/NOCANCEL',
            '/SP-',
            '/o:PathOption=Cmd',
            '/o:SSHOption=OpenSSH'
        )

        $process = Invoke-WaitedProcessWithTimeout `
            -FilePath $installerPath `
            -Arguments $installerArguments `
            -Timeout ([TimeSpan]::FromMinutes($InstallerTimeoutMinutes))

        if ($process.ExitCode -notin @(0, 3010)) {
            throw "Git installer exited with code $($process.ExitCode)."
        }
    }
    finally {
        Remove-Item -LiteralPath $installerPath -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $installerDirectory -Force -ErrorAction SilentlyContinue
    }
}

function Install-GitFromWinget {
    $winget = Get-ApplicationPath 'winget.exe'
    if ([string]::IsNullOrWhiteSpace($winget)) {
        return $false
    }

    $commonArguments = @(
        'install',
        '--id', 'Git.Git',
        '--exact',
        '--silent',
        '--accept-package-agreements',
        '--accept-source-agreements',
        '--disable-interactivity'
    )

    $userScope = Invoke-WaitedProcessWithTimeout `
        -FilePath $winget `
        -Arguments (@($commonArguments) + @('--scope', 'user')) `
        -Timeout ([TimeSpan]::FromMinutes($InstallerTimeoutMinutes))
    if ($userScope.ExitCode -eq 0) {
        return $true
    }

    Write-InstallerWarning 'winget user-scope Git installation failed; retrying with the default scope.'
    $defaultScope = Invoke-WaitedProcessWithTimeout `
        -FilePath $winget `
        -Arguments $commonArguments `
        -Timeout ([TimeSpan]::FromMinutes($InstallerTimeoutMinutes))
    return $defaultScope.ExitCode -eq 0
}

function Ensure-Git {
    Write-Step 'Checking Git'

    $git = Find-Git
    if ($null -ne $git) {
        Write-InstallerLog "Git found: $git"
    }
    else {
        $installDirectories = @(Get-GitInstallDirectories)
        try {
            Install-GitFromLatestRelease
            Add-ToProcessPath -PathEntries $installDirectories
            $git = Wait-ForResult `
                -Timeout $InstallationDiscoveryTimeout `
                -Action { Find-Git }
            if ($null -eq $git) {
                throw 'The official Git installer completed, but git.exe was not found.'
            }
        }
        catch {
            Write-InstallerWarning "Official Git installation failed: $($_.Exception.Message)"
            Write-InstallerLog 'Trying winget as a fallback.'

            if (-not (Install-GitFromWinget)) {
                throw 'Git installation failed with both the official installer and winget.'
            }

            Add-ToProcessPath -PathEntries $installDirectories
            $git = Wait-ForResult `
                -Timeout $InstallationDiscoveryTimeout `
                -Action { Find-Git }
        }

        if ($null -eq $git) {
            throw 'Git was installed but git.exe could not be found.'
        }

        Write-InstallerLog "Git installed: $git"
    }

    $gitDirectory = Split-Path -Parent $git
    Add-ToUserPath -PathEntries @($gitDirectory)

    $versionResult = Invoke-CapturedProcessWithTimeout `
        -FilePath $git `
        -Arguments @('--version') `
        -Timeout ([TimeSpan]::FromSeconds($ToolProbeTimeoutSeconds))
    if ($versionResult.ExitCode -ne 0 -or @($versionResult.Output).Count -eq 0) {
        throw 'Git is on PATH but the command probe failed.'
    }

    Write-InstallerLog "Current session Git: $($versionResult.Output -join ' ')"
    return $git
}

#endregion

#region uv tools and scheduled tasks

function Ensure-UvTools {
    param(
        [Parameter(Mandatory)][string]$UvExecutable,
        [Parameter(Mandatory)][string]$PythonExecutable
    )

    $failedTools = [Collections.Generic.List[string]]::new()
    foreach ($tool in $RequiredTools) {
        $installed = Install-UvToolWithRetry `
            -UvExecutable $UvExecutable `
            -PythonExecutable $PythonExecutable `
            -Name $tool.Name `
            -Requirement $tool.Requirement

        if (-not $installed) {
            $failedTools.Add($tool.Name)
        }
    }

    Write-Step 'Installed uv tools'
    $toolList = Invoke-CapturedProcessWithTimeout `
        -FilePath $UvExecutable `
        -Arguments @('tool', 'list') `
        -Timeout ([TimeSpan]::FromSeconds($ToolProbeTimeoutSeconds))
    foreach ($line in $toolList.Output) {
        Write-InstallerLog $line
    }
    if ($toolList.ExitCode -ne 0) {
        Write-InstallerWarning 'uv tool list failed after installation.'
    }

    return @($failedTools)
}

function ConvertTo-PowerShellSingleQuotedString {
    param([Parameter(Mandatory)][string]$Value)

    return "'" + $Value.Replace("'", "''") + "'"
}

function Get-UvToolShimPath {
    param(
        [Parameter(Mandatory)][string]$UvExecutable,
        [Parameter(Mandatory)][string]$ToolName
    )

    if ([string]::IsNullOrWhiteSpace([string]$script:UvToolBinPath)) {
        $toolBinResult = Invoke-CapturedProcessWithTimeout `
            -FilePath $UvExecutable `
            -Arguments @('tool', 'dir', '--bin') `
            -Timeout ([TimeSpan]::FromSeconds($ToolProbeTimeoutSeconds))
        if ($toolBinResult.ExitCode -ne 0) {
            return $null
        }

        $toolBin = @($toolBinResult.Output |
            Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } |
            ForEach-Object { ([string]$_).Trim() } |
            Select-Object -Last 1)

        if ($toolBin.Count -eq 0) {
            return $null
        }
        $script:UvToolBinPath = $toolBin[0]
    }

    foreach ($extension in @('.exe', '.cmd', '.bat', '')) {
        $candidate = Join-Path $script:UvToolBinPath "$ToolName$extension"
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            return [IO.Path]::GetFullPath($candidate)
        }
    }

    return $null
}

function Test-UvToolCommand {
    param(
        [Parameter(Mandatory)][string]$UvExecutable,
        [Parameter(Mandatory)][string]$ToolName
    )

    $shimPath = Get-UvToolShimPath `
        -UvExecutable $UvExecutable `
        -ToolName $ToolName

    if ([string]::IsNullOrWhiteSpace($shimPath)) {
        return [pscustomobject]@{
            Success  = $false
            ShimPath = $null
            Message  = "The $ToolName shim was not found in the uv tool bin directory."
        }
    }

    $lastMessage = $null
    foreach ($probeArgument in @('--help', '--version')) {
        try {
            $result = Invoke-CapturedProcessWithTimeout `
                -FilePath $shimPath `
                -Arguments @($probeArgument) `
                -Timeout ([TimeSpan]::FromSeconds($ToolProbeTimeoutSeconds)) `
                -Utf8Output
            if ($result.ExitCode -eq 0) {
                return [pscustomobject]@{
                    Success  = $true
                    ShimPath = $shimPath
                    Message  = "$ToolName responded successfully to $probeArgument."
                }
            }

            $lastMessage = @($result.Output | Select-Object -First 1)
        }
        catch {
            $lastMessage = $_.Exception.Message
        }
    }

    return [pscustomobject]@{
        Success  = $false
        ShimPath = $shimPath
        Message  = "The $ToolName command could not be validated. $($lastMessage -join ' ')"
    }
}

function New-HiddenPowerShellTaskAction {
    param([Parameter(Mandatory)][string]$LauncherPath)

    $windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $windowsPowerShell -PathType Leaf)) {
        throw "Windows PowerShell was not found at '$windowsPowerShell'."
    }

    $launcherLiteral = '"' + [IO.Path]::GetFullPath($LauncherPath) + '"'
    $arguments = @(
        '-NoLogo',
        '-NoProfile',
        '-NonInteractive',
        '-ExecutionPolicy Bypass',
        '-WindowStyle Hidden',
        '-File',
        $launcherLiteral
    ) -join ' '

    return New-ScheduledTaskAction `
        -Execute $windowsPowerShell `
        -Argument $arguments `
        -WorkingDirectory $env:USERPROFILE
}

function Get-NextDailyRunTime {
    param(
        [Parameter(Mandatory)][int]$Hour,
        [Parameter(Mandatory)][int]$Minute
    )

    $at = [datetime]::Today.AddHours($Hour).AddMinutes($Minute)
    if ($at -le (Get-Date)) {
        $at = $at.AddDays(1)
    }

    return $at
}

function Get-NextWeeklyRunTime {
    param(
        [Parameter(Mandatory)][DayOfWeek]$DayOfWeek,
        [Parameter(Mandatory)][int]$Hour,
        [Parameter(Mandatory)][int]$Minute
    )

    $now = Get-Date
    $daysUntil = ([int]$DayOfWeek - [int]$now.DayOfWeek + 7) % 7
    $at = [datetime]::Today.AddHours($Hour).AddMinutes($Minute).AddDays($daysUntil)
    if ($at -le $now) {
        $at = $at.AddDays(7)
    }

    return $at
}

function New-InstallTaskSettings {
    param(
        [Parameter(Mandatory)][bool]$Persistent,
        [int]$TimeoutMinutes = 60
    )

    $parameters = @{
        Hidden                    = $true
        AllowStartIfOnBatteries   = $true
        DontStopIfGoingOnBatteries = $true
        StartWhenAvailable        = $true
        MultipleInstances         = 'IgnoreNew'
    }

    if ($Persistent) {
        $parameters.ExecutionTimeLimit = [TimeSpan]::Zero
        $parameters.RestartCount = 10
        $parameters.RestartInterval = [TimeSpan]::FromMinutes(1)
    }
    else {
        $parameters.ExecutionTimeLimit = [TimeSpan]::FromMinutes($TimeoutMinutes)
    }

    return New-ScheduledTaskSettingsSet @parameters
}

function Test-ManagedInstallationTask {
    param([Parameter(Mandatory)][object]$Task)

    $description = [string]$Task.Description
    if ($description.StartsWith(
            '[install-wins.ps1]',
            [StringComparison]::OrdinalIgnoreCase) -or
        $description.StartsWith(
            '[install-windows.ps1]',
            [StringComparison]::OrdinalIgnoreCase)) {
        return $true
    }

    return $description -match '^(Run uv tool upgrade --all|Start bserexp-wins|Run cel install|Run bserexp-wins)'
}

function Get-ExistingInstallationTask {
    param([Parameter(Mandatory)][string]$TaskName)

    return Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue |
        Select-Object -First 1
}

function Get-PreservedTaskStartBoundary {
    param([AllowNull()][object]$ExistingTask)

    if ($null -eq $ExistingTask) {
        return $null
    }

    $trigger = @($ExistingTask.Triggers |
        Where-Object {
            -not [string]::IsNullOrWhiteSpace([string]$_.StartBoundary)
        } |
        Select-Object -First 1)
    if ($trigger.Count -eq 0) {
        return $null
    }

    return [datetime]$trigger[0].StartBoundary
}

function New-InstallationTaskTrigger {
    param(
        [Parameter(Mandatory)][object]$Definition,
        [Parameter(Mandatory)][string]$TaskUser,
        [AllowNull()][object]$ExistingTask
    )

    $preservedStart = Get-PreservedTaskStartBoundary -ExistingTask $ExistingTask
    switch ($Definition.schedule.kind) {
        'daily' {
            $timeParts = $Definition.schedule.time -split ':'
            $at = if ($null -ne $preservedStart) {
                $preservedStart.Date.AddHours([int]$timeParts[0]).AddMinutes([int]$timeParts[1])
            }
            else {
                Get-NextDailyRunTime `
                    -Hour ([int]$timeParts[0]) `
                    -Minute ([int]$timeParts[1])
            }
            return New-ScheduledTaskTrigger `
                -Daily `
                -DaysInterval $Definition.schedule.daysInterval `
                -At $at
        }
        'weekly' {
            $timeParts = $Definition.schedule.time -split ':'
            $at = if ($null -ne $preservedStart) {
                $preservedStart.Date.AddHours([int]$timeParts[0]).AddMinutes([int]$timeParts[1])
            }
            else {
                Get-NextWeeklyRunTime `
                    -DayOfWeek ([DayOfWeek]$Definition.schedule.dayOfWeek) `
                    -Hour ([int]$timeParts[0]) `
                    -Minute ([int]$timeParts[1])
            }
            return New-ScheduledTaskTrigger `
                -Weekly `
                -WeeksInterval 1 `
                -DaysOfWeek ([DayOfWeek]$Definition.schedule.dayOfWeek) `
                -At $at
        }
        'logon' {
            $trigger = New-ScheduledTaskTrigger -AtLogOn -User $TaskUser
            $trigger.Delay = "PT$($Definition.schedule.delayMinutes)M"
            return $trigger
        }
        default {
            throw "Unsupported task trigger '$($Definition.schedule.kind)'."
        }
    }
}

function Register-InstallationTask {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory)][object]$PreparedTask
    )

    if ($PSCmdlet.ShouldProcess(
            "scheduled task '$($PreparedTask.TaskName)'",
            'Register or update')) {
        Register-ScheduledTask `
            -TaskName $PreparedTask.TaskName `
            -InputObject $PreparedTask.Task `
            -Force | Out-Null
        Write-InstallerLog "Scheduled task '$($PreparedTask.TaskName)' registered."
    }
}

function Start-InstallationTaskNow {
    param(
        [Parameter(Mandatory)][string]$TaskName,
        [Parameter(Mandatory)][string]$Reason,
        [switch]$WaitForCompletion,
        [int]$CompletionTimeoutSeconds = 3600
    )

    if ($WhatIfPreference) {
        Write-InstallerLog "WhatIf: would start scheduled task '$TaskName' immediately: $Reason"
        return
    }

    $requestedAt = Get-Date
    $beforeTask = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    $beforeInfo = Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction SilentlyContinue
    $beforeState = if ($null -ne $beforeTask) { [string]$beforeTask.State } else { $null }
    $beforeLastRun = if ($null -ne $beforeInfo) { $beforeInfo.LastRunTime } else { [datetime]::MinValue }
    $alreadyRunning = $beforeState -in @('Running', 'Queued')

    if (-not $alreadyRunning) {
        Start-ScheduledTask -TaskName $TaskName
    }

    for ($attempt = 0; $attempt -lt 40; $attempt++) {
        $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        $info = Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction SilentlyContinue
        $currentState = if ($null -ne $task) { [string]$task.State } else { $null }
        $hasNewRun = $null -ne $info -and
            $info.LastRunTime -gt $beforeLastRun -and
            $info.LastRunTime -ge $requestedAt.AddSeconds(-2)
        $startedThisCall = -not $alreadyRunning -and
            ($currentState -in @('Running', 'Queued') -or $hasNewRun)

        if ($alreadyRunning -or $startedThisCall) {
            if ($alreadyRunning) {
                Write-InstallerLog "Scheduled task '$TaskName' is already running; immediate start skipped: $Reason"
            }
            else {
                Write-InstallerLog "Started scheduled task '$TaskName' immediately: $Reason"
            }

            if ($WaitForCompletion) {
                $completionDeadline = (Get-Date).AddSeconds($CompletionTimeoutSeconds)
                while ((Get-Date) -lt $completionDeadline) {
                    $currentTask = Get-ScheduledTask `
                        -TaskName $TaskName `
                        -ErrorAction SilentlyContinue
                    $currentInfo = Get-ScheduledTaskInfo `
                        -TaskName $TaskName `
                        -ErrorAction SilentlyContinue
                    $currentLastRun = if ($null -ne $currentInfo) {
                        $currentInfo.LastRunTime
                    }
                    else {
                        [datetime]::MinValue
                    }
                    if ($null -ne $currentTask -and
                        $currentTask.State -notin @('Running', 'Queued') -and
                        $currentLastRun -gt $beforeLastRun -and
                        $currentLastRun -ge $requestedAt.AddSeconds(-2)) {
                        Write-InstallerLog "Scheduled task '$TaskName' completed with result $($currentInfo.LastTaskResult)."
                        return [pscustomobject]@{
                            TaskName         = $TaskName
                            Status            = if ($alreadyRunning) { 'AlreadyRunning' } else { 'Started' }
                            LastTaskResult   = $currentInfo.LastTaskResult
                            LastRunTime      = $currentInfo.LastRunTime
                        }
                    }
                    Start-Sleep -Seconds $TaskCompletionPollIntervalSeconds
                }

                throw "Scheduled task '$TaskName' did not complete within $CompletionTimeoutSeconds seconds."
            }
            return [pscustomobject]@{
                TaskName = $TaskName
                Status   = if ($alreadyRunning) { 'AlreadyRunning' } else { 'Started' }
            }
        }

        Start-Sleep -Milliseconds 250
    }

    throw "Scheduled task '$TaskName' did not start within 10 seconds."
}

function Ensure-InstallationTasks {
    param([Parameter(Mandatory)][string]$UvExecutable)

    Write-Step 'Configuring scheduled tasks'

    if ($SkipScheduledTasks) {
        Write-InstallerLog 'Scheduled task configuration skipped by request.'
        return
    }

    $currentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name

    try {
        $null = (New-Object System.Security.Principal.NTAccount($currentUser)).Translate(
            [System.Security.Principal.SecurityIdentifier]
        )
    }
    catch {
        throw "Current task user '$currentUser' could not be resolved."
    }

    $principal = New-ScheduledTaskPrincipal `
        -UserId $currentUser `
        -LogonType Interactive `
        -RunLevel Limited

    $wklerValidation = Test-UvToolCommand `
        -UvExecutable $UvExecutable `
        -ToolName 'wkler'
    $bserexpValidation = Test-UvToolCommand `
        -UvExecutable $UvExecutable `
        -ToolName 'bserexp-wins'
    $celValidation = Test-UvToolCommand `
        -UvExecutable $UvExecutable `
        -ToolName 'cel'

    $commandMap = @{
        'uv'           = $UvExecutable
        'wkler'        = $wklerValidation.ShimPath
        'cel'          = $celValidation.ShimPath
        'bserexp-wins' = $bserexpValidation.ShimPath
    }

    $launchers = @(Get-InstallationLaunchers -CommandPlaceholders $commandMap)
    $launcherByName = @{}
    foreach ($launcher in $launchers) {
        $launcherByName[$launcher.name] = $launcher
    }

    $definitions = @(Get-InstallationTaskDefinitions)
    $eligibleDefinitions = [Collections.Generic.List[object]]::new()
    foreach ($definition in $definitions) {
        $validation = switch ($definition.validation) {
            'uv' { $null -ne (Get-ApplicationPath 'uv.exe') }
            'wkler' { $wklerValidation.Success }
            'cel' { $celValidation.Success }
            'bserexp-wins' { $bserexpValidation.Success }
            default { $false }
        }

        if (-not $validation) {
            $message = if ($definition.validation -eq 'wkler') {
                $wklerValidation.Message
            }
            elseif ($definition.validation -eq 'cel') {
                $celValidation.Message
            }
            elseif ($definition.validation -eq 'bserexp-wins') {
                $bserexpValidation.Message
            }
            else {
                'The required command is unavailable.'
            }
            Write-InstallerWarning "Skipping $($definition.name): $message"
            continue
        }

        $eligibleDefinitions.Add($definition)
    }

    $preparedTasks = [Collections.Generic.List[object]]::new()
    foreach ($definition in $eligibleDefinitions) {
        $existingTask = Get-ExistingInstallationTask -TaskName $definition.name
        if ($null -ne $existingTask -and
            -not $OverwriteExistingTasks -and
            -not (Test-ManagedInstallationTask -Task $existingTask)) {
            throw "Scheduled task '$($definition.name)' already exists and is not managed by this script. Use -OverwriteExistingTasks to replace it."
        }

        $launcher = $launcherByName[$definition.name]
        $action = New-HiddenPowerShellTaskAction -LauncherPath $launcher.path
        $trigger = New-InstallationTaskTrigger `
            -Definition $definition `
            -TaskUser $currentUser `
            -ExistingTask $existingTask
        $schedulerTimeoutMinutes = if ($null -ne $definition.schedulerTimeoutMinutes) {
            [int]$definition.schedulerTimeoutMinutes
        }
        elseif ($null -ne $definition.timeoutMinutes) {
            [int]$definition.timeoutMinutes
        }
        else {
            60
        }
        $settings = New-InstallTaskSettings `
            -Persistent $definition.persistent `
            -TimeoutMinutes $schedulerTimeoutMinutes
        $description = "[install-wins.ps1] $($definition.description)"
        $task = New-ScheduledTask `
            -Action $action `
            -Trigger $trigger `
            -Settings $settings `
            -Principal $principal `
            -Description $description
        $backupXml = if ($null -ne $existingTask) {
            Export-ScheduledTask -TaskName $definition.name
        }
        else {
            $null
        }

        $preparedTasks.Add([pscustomobject]@{
            TaskName  = $definition.name
            Definition = $definition
            Task      = $task
            BackupXml = $backupXml
        })
    }

    if (-not $WhatIfPreference -and $preparedTasks.Count -gt 0) {
        Protect-PrivateDirectory -Directory $InstallationLogRoot
        Protect-PrivateDirectory -Directory $InstallationQueueRoot
    }

    $launcherBackups = @{}
    $registeredNames = [Collections.Generic.List[string]]::new()
    try {
        if (-not $WhatIfPreference) {
            foreach ($definition in $eligibleDefinitions) {
                $launcher = $launcherByName[$definition.name]
                $launcherBackups[$launcher.path] = if (
                    [IO.File]::Exists($launcher.path)
                ) {
                    [IO.File]::ReadAllBytes($launcher.path)
                }
                else {
                    $null
                }

                $parent = Split-Path -Parent $launcher.path
                New-Item -ItemType Directory -Path $parent -Force | Out-Null
                Write-ValidatedAtomicPowerShellFile `
                    -Path $launcher.path `
                    -Content $launcher.script
            }
        }

        foreach ($prepared in $preparedTasks) {
            Register-InstallationTask -PreparedTask $prepared -WhatIf:$WhatIfPreference
            $registeredNames.Add($prepared.TaskName)
        }
    }
    catch {
        $setupFailure = $_.Exception.Message
        $rollbackErrors = [Collections.Generic.List[string]]::new()
        foreach ($prepared in $preparedTasks) {
            if ($prepared.TaskName -notin $registeredNames) {
                continue
            }

            try {
                if (-not [string]::IsNullOrWhiteSpace([string]$prepared.BackupXml)) {
                    Register-ScheduledTask `
                        -TaskName $prepared.TaskName `
                        -Xml $prepared.BackupXml `
                        -Force | Out-Null
                }
                else {
                    Unregister-ScheduledTask `
                        -TaskName $prepared.TaskName `
                        -Confirm:$false
                }
            }
            catch {
                $rollbackErrors.Add(
                    "task $($prepared.TaskName): $($_.Exception.Message)"
                )
            }
        }

        foreach ($launcherPath in $launcherBackups.Keys) {
            try {
                $backup = $launcherBackups[$launcherPath]
                if ($null -ne $backup) {
                    $parent = Split-Path -Parent $launcherPath
                    [IO.Directory]::CreateDirectory($parent) | Out-Null
                    [IO.File]::WriteAllBytes($launcherPath, [byte[]]$backup)
                }
                else {
                    Remove-Item -LiteralPath $launcherPath -Force -ErrorAction Stop
                }
            }
            catch {
                $rollbackErrors.Add(
                    "launcher ${launcherPath}: $($_.Exception.Message)"
                )
            }
        }

        $rollbackSummary = if ($rollbackErrors.Count -eq 0) {
            'All rollback steps completed.'
        }
        else {
            "Rollback errors: $($rollbackErrors -join '; ')"
        }
        throw "Scheduled task setup failed; previous tasks were restored where possible. Setup: $setupFailure. $rollbackSummary"
    }

    if (-not $NoImmediateRun -and -not $WhatIfPreference) {
        $startFailures = [Collections.Generic.List[string]]::new()
        foreach ($prepared in $preparedTasks) {
            if ($prepared.Definition.immediate) {
                try {
                    $completionTimeoutSeconds = $ImmediateTaskWaitSeconds
                    if ($null -ne $prepared.Definition.schedulerTimeoutMinutes) {
                        $completionTimeoutSeconds = [Math]::Max(
                            $completionTimeoutSeconds,
                            [int]$prepared.Definition.schedulerTimeoutMinutes * 60
                        )
                    }
                    $null = Start-InstallationTaskNow `
                        -TaskName $prepared.TaskName `
                        -Reason "$($prepared.Definition.name) registration" `
                        -WaitForCompletion:(
                            $WaitForImmediateTasks -and -not $prepared.Definition.persistent
                        ) `
                        -CompletionTimeoutSeconds $completionTimeoutSeconds
                }
                catch {
                    $startFailures.Add("$($prepared.TaskName): $($_.Exception.Message)")
                }
            }
        }

        if ($startFailures.Count -gt 0) {
            throw "Scheduled tasks were registered, but immediate starts failed: $($startFailures -join '; ')"
        }
    }
}

function Get-InstallationTaskDefinitions {
    return @(
        [pscustomobject]@{
            name                    = 'upgrade2'
            description             = 'Run uv tool upgrade --all every 18 days at 20:00.'
            validation              = 'uv'
            schedule                = [pscustomobject]@{
                kind         = 'daily'
                daysInterval = 18
                time         = '20:00'
            }
            timeoutMinutes          = [int]$OneShotTaskTimeout.TotalMinutes
            schedulerTimeoutMinutes = [int]$OneShotTaskTimeout.TotalMinutes
            persistent              = $false
            immediate               = $false
            launcherName            = 'upgrade2'
            queue                   = $null
        },
        [pscustomobject]@{
            name                    = 'wkler2'
            description             = 'Supervise wkler after user logon with exact-shim deduplication.'
            validation              = 'wkler'
            schedule                = [pscustomobject]@{
                kind         = 'logon'
                delayMinutes = 15
            }
            timeoutMinutes          = $null
            schedulerTimeoutMinutes = $null
            persistent              = $true
            immediate               = $true
            launcherName            = 'wkler2'
            queue                   = $null
        },
        [pscustomobject]@{
            name                    = 'bserexp2'
            description             = 'Run bserexp-wins every Sunday at 17:30.'
            validation              = 'bserexp-wins'
            schedule                = [pscustomobject]@{
                kind      = 'weekly'
                dayOfWeek = 'Sunday'
                time      = '17:30'
            }
            timeoutMinutes          = [int]$OneShotTaskTimeout.TotalMinutes
            schedulerTimeoutMinutes = 120
            persistent              = $false
            immediate               = $true
            launcherName            = 'bserexp2'
            queue                   = [pscustomobject]@{
                name         = 'profile-data'
                priority     = 0
                graceSeconds = 0
            }
        },
        [pscustomobject]@{
            name                    = 'cel2'
            description             = 'Run cel install every 10 days at 19:30 after bserexp2.'
            validation              = 'cel'
            schedule                = [pscustomobject]@{
                kind         = 'daily'
                daysInterval = 10
                time         = '19:30'
            }
            timeoutMinutes          = [int]$OneShotTaskTimeout.TotalMinutes
            schedulerTimeoutMinutes = 120
            persistent              = $false
            immediate               = $true
            launcherName            = 'cel2'
            queue                   = [pscustomobject]@{
                name         = 'profile-data'
                priority     = 10
                graceSeconds = 5
            }
        }
    )
}

function New-TaskLogPreamble {
    param([Parameter(Mandatory)][string]$LogPath)

    $logLiteral = ConvertTo-PowerShellSingleQuotedString -Value $LogPath
    return @"
`$logPath = $logLiteral
`$maxLogBytes = if (`$env:INSTALLEXT_LOG_MAX_BYTES -match '^\d+$') {
    [int64]`$env:INSTALLEXT_LOG_MAX_BYTES
}
else {
    [int64]5MB
}
New-Item -ItemType Directory -Path (Split-Path -Parent `$logPath) -Force | Out-Null

function Write-TaskLog([string]`$Message) {
    if (Test-Path -LiteralPath `$logPath) {
        `$logFile = Get-Item -LiteralPath `$logPath
        if (`$logFile.Length -ge `$maxLogBytes) {
            Move-Item -LiteralPath `$logPath -Destination "`$logPath.1" -Force
        }
    }

    `$sanitized = [regex]::Replace(
        `$Message,
        '(?i)\b(token|password|passwd|secret|api[_-]?key)\s*=\s*([^\s&]+)',
        '`$1=<redacted>'
    )
    `$sanitized = [regex]::Replace(
        `$sanitized,
        '(?i)\bBearer\s+[A-Za-z0-9._~+/\-=]+',
        'Bearer <redacted>'
    )
    `$sanitized = [regex]::Replace(
        `$sanitized,
        '("(?:token|password|passwd|secret|api[_-]?key)"\s*:\s*")[^"]+(")',
        '`$1<redacted>`$2'
    )
    `$sanitized = [regex]::Replace(
        `$sanitized,
        '(?i)\bAuthorization:\s*(?:Basic|Bearer)\s+\S+',
        'Authorization: <redacted>'
    )
    `$sanitized = [regex]::Replace(
        `$sanitized,
        '(?i)\bCookie:\s*[^\r\n]+',
        'Cookie: <redacted>'
    )
    "[`$(Get-Date -Format o)] [`$PID] `$sanitized" |
        Add-Content -LiteralPath `$logPath -Encoding UTF8
}
"@
}

function New-OneShotQueueControl {
    param(
        [Parameter(Mandatory)][string]$TaskName,
        [Parameter(Mandatory)][string]$QueueDirectory,
        [Parameter(Mandatory)][string]$QueueName,
        [int]$QueuePriority = 0,
        [int]$PriorityGraceSeconds = 0
    )

    $queueRootLiteral = ConvertTo-PowerShellSingleQuotedString -Value $QueueDirectory
    $queueNameLiteral = ConvertTo-PowerShellSingleQuotedString -Value $QueueName
    $taskNameLiteral = ConvertTo-PowerShellSingleQuotedString -Value $TaskName

    $acquire = @"
`$queueRoot = $queueRootLiteral
`$queueName = $queueNameLiteral
`$queueTaskName = $taskNameLiteral
`$queuePriority = $QueuePriority
`$queuePriorityGraceSeconds = $PriorityGraceSeconds
`$queueDirectory = Join-Path `$queueRoot `$queueName
New-Item -ItemType Directory -Path `$queueDirectory -Force | Out-Null
`$queueLockPath = Join-Path `$queueDirectory 'queue.lock'
`$queueRequestedAt = [DateTime]::UtcNow
`$queueTicketName = '{0}-{1}-{2}.json' -f `$queuePriority, `$queueRequestedAt.Ticks, `$PID
`$queueTicketPath = Join-Path `$queueDirectory `$queueTicketName
`$queueTicketTempPath = `$queueTicketPath + '.tmp'
`$queueRequest = [pscustomobject]@{
    task = `$queueTaskName
    priority = `$queuePriority
    requestedTicks = `$queueRequestedAt.Ticks
    pid = `$PID
    processStartTicks = (Get-Process -Id `$PID).StartTime.ToUniversalTime().Ticks
}
[IO.File]::WriteAllText(
    `$queueTicketTempPath,
    (`$queueRequest | ConvertTo-Json -Compress),
    [Text.UTF8Encoding]::new(`$false)
)
[IO.File]::Move(`$queueTicketTempPath, `$queueTicketPath)
if (`$queuePriorityGraceSeconds -gt 0) {
    Write-TaskLog "Waiting `$queuePriorityGraceSeconds seconds for higher-priority `$queueName queue requests."
    Start-Sleep -Seconds `$queuePriorityGraceSeconds
}

while (-not `$queueTicketOwned) {
    try {
        `$queueLock = [IO.File]::Open(
            `$queueLockPath,
            [IO.FileMode]::OpenOrCreate,
            [IO.FileAccess]::ReadWrite,
            [IO.FileShare]::None
        )
    }
    catch {
        Start-Sleep -Milliseconds 250
        continue
    }

    `$queueEntries = [Collections.Generic.List[object]]::new()
    foreach (`$queueFile in @(Get-ChildItem -LiteralPath `$queueDirectory -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
        try {
            `$queueTicket = Get-Content -LiteralPath `$queueFile.FullName -Raw -ErrorAction Stop | ConvertFrom-Json
            `$queueProcess = Get-Process -Id ([int]`$queueTicket.pid) -ErrorAction SilentlyContinue
            `$queueProcessAlive = `$null -ne `$queueProcess -and
                ([long]`$queueTicket.processStartTicks) -eq
                    `$queueProcess.StartTime.ToUniversalTime().Ticks
            if (-not `$queueProcessAlive) {
                Remove-Item -LiteralPath `$queueFile.FullName -Force -ErrorAction SilentlyContinue
                continue
            }
            `$queueEntries.Add([pscustomobject]@{
                Path = `$queueFile.FullName
                Priority = [int]`$queueTicket.priority
                RequestedTicks = [long]`$queueTicket.requestedTicks
                TaskName = [string]`$queueTicket.task
            })
        }
        catch {
            Remove-Item -LiteralPath `$queueFile.FullName -Force -ErrorAction SilentlyContinue
        }
    }

    `$queueWinner = @(
        `$queueEntries |
            Sort-Object Priority, RequestedTicks, TaskName |
            Select-Object -First 1
    )
    if (`$queueWinner.Count -gt 0 -and
        [string]::Equals(
            [string]`$queueWinner[0].Path,
            `$queueTicketPath,
            [StringComparison]::OrdinalIgnoreCase
        )) {
        `$queueTicketOwned = `$true
        Write-TaskLog "Acquired `$queueName queue as `$queueTaskName."
        break
    }

    `$queueLock.Dispose()
    `$queueLock = `$null
    Start-Sleep -Milliseconds 250
}
"@

    $release = @"
if (`$null -ne `$queueLock) {
    `$queueLock.Dispose()
    `$queueLock = `$null
}
if (-not [string]::IsNullOrWhiteSpace([string]`$queueTicketPath)) {
    Remove-Item -LiteralPath `$queueTicketPath -Force -ErrorAction SilentlyContinue
}
if (-not [string]::IsNullOrWhiteSpace([string]`$queueTicketTempPath)) {
    Remove-Item -LiteralPath `$queueTicketTempPath -Force -ErrorAction SilentlyContinue
}
"@

    return [pscustomobject]@{
        Acquire = $acquire
        Release = $release
    }
}

function New-OneShotLauncherContent {
    param(
        [Parameter(Mandatory)][string]$TaskName,
        [Parameter(Mandatory)][string]$Executable,
        [string[]]$CommandArguments = @(),
        [Parameter(Mandatory)][string]$LogPath,
        [int]$TimeoutSeconds = 3600,
        [string]$QueueDirectory,
        [string]$QueueName,
        [int]$QueuePriority = 0,
        [int]$PriorityGraceSeconds = 0
    )

    $executableLiteral = ConvertTo-PowerShellSingleQuotedString -Value $Executable
    $argumentLiterals = @(
        $CommandArguments | ForEach-Object {
            ConvertTo-PowerShellSingleQuotedString -Value $_
        }
    )
    $argumentArray = $argumentLiterals -join ', '
    $cmdArgumentLine = ConvertTo-NativeArgumentString -Arguments $CommandArguments
    $cmdArgumentLineLiteral = if ([string]::IsNullOrEmpty($cmdArgumentLine)) {
        "''"
    }
    else {
        ConvertTo-PowerShellSingleQuotedString -Value $cmdArgumentLine
    }
    $displayCommand = ConvertTo-NativeArgumentString `
        -Arguments (@($Executable) + $CommandArguments)
    $logPreamble = New-TaskLogPreamble -LogPath $LogPath
    $watchdogTimeoutSeconds = [Math]::Max(1, $TimeoutSeconds - 5)
    $queueControl = if (-not [string]::IsNullOrWhiteSpace($QueueName)) {
        New-OneShotQueueControl `
            -TaskName $TaskName `
            -QueueDirectory $QueueDirectory `
            -QueueName $QueueName `
            -QueuePriority $QueuePriority `
            -PriorityGraceSeconds $PriorityGraceSeconds
    }
    else {
        [pscustomobject]@{
            Acquire = ''
            Release = ''
        }
    }

    return @"
`$ErrorActionPreference = 'Stop'
$logPreamble

`$queueLock = `$null
`$queueTicketPath = `$null
`$queueTicketTempPath = `$null
`$queueTicketOwned = `$false
`$watchdog = `$null
Write-TaskLog 'Starting ${TaskName}: $displayCommand'
try {
$($queueControl.Acquire)
`$parentStartTicks = (Get-Process -Id `$PID).StartTime.ToUniversalTime().Ticks
`$watchdog = Start-Job -ScriptBlock {
    param(`$ParentPid, `$ParentStartTicks, `$DeadlineSeconds, `$LogPath)
    `$deadline = [DateTime]::UtcNow.AddSeconds(`$DeadlineSeconds)
    while ([DateTime]::UtcNow -lt `$deadline) {
        `$parent = Get-Process -Id `$ParentPid -ErrorAction SilentlyContinue
        if (`$null -eq `$parent -or
            `$parent.StartTime.ToUniversalTime().Ticks -ne `$ParentStartTicks) {
            exit 0
        }
        Start-Sleep -Seconds 5
    }

    `$taskKill = Join-Path `$env:SystemRoot 'System32\taskkill.exe'
    "[`$(Get-Date -Format o)] [`$ParentPid] Watchdog timeout; taskkillExit=requested" |
        Add-Content -LiteralPath `$LogPath -Encoding UTF8
    if (Test-Path -LiteralPath `$taskKill) {
        & `$taskKill /PID `$ParentPid /T /F | Out-Null
    }
} -ArgumentList `$PID, `$parentStartTicks, $watchdogTimeoutSeconds, `$logPath
    `$toolPath = $executableLiteral
    `$arguments = @($argumentArray)
    `$nativeErrorActionPreference = `$ErrorActionPreference
    `$ErrorActionPreference = 'Continue'
    try {
        if ([IO.Path]::GetExtension(`$toolPath) -eq '.ps1') {
            & `$toolPath @arguments 2>&1 | ForEach-Object {
                Write-TaskLog ([string]`$_)
            }
        }
        else {
            # Merge stderr inside cmd so normal native progress output is logged
            # instead of being promoted to a terminating PowerShell error.
            # Do not append a closing outer quote; cmd would pass an extra empty argument.
            `$commandLine = '/d /s /c ""' + `$toolPath + '" ' + $cmdArgumentLineLiteral + ' 2>&1'
            & `$env:ComSpec `$commandLine | ForEach-Object {
                Write-TaskLog ([string]`$_)
            }
        }
        `$exitCode = `$LASTEXITCODE
    }
    finally {
        `$ErrorActionPreference = `$nativeErrorActionPreference
    }
    Write-TaskLog "Exited with code `$exitCode"
    exit `$exitCode
}
catch {
    Write-TaskLog "Failed: `$(`$_.Exception.Message)"
    exit 1
}
finally {
    $($queueControl.Release)
    if (`$null -ne `$watchdog) {
        Stop-Job -Job `$watchdog -ErrorAction SilentlyContinue
        Remove-Job -Job `$watchdog -Force -ErrorAction SilentlyContinue
    }
}
"@
}
function New-WklerSupervisorLauncherContent {
    param(
        [Parameter(Mandatory)][string]$ShimPath,
        [Parameter(Mandatory)][string]$LogPath
    )

    $shimLiteral = ConvertTo-PowerShellSingleQuotedString `
        -Value ([IO.Path]::GetFullPath($ShimPath))
    $logPreamble = New-TaskLogPreamble -LogPath $LogPath
    $mutexHash = [BitConverter]::ToString(
        [Security.Cryptography.SHA256]::Create().ComputeHash(
            [Text.Encoding]::UTF8.GetBytes($ShimPath.ToLowerInvariant())
        )
    ).Replace('-', '').Substring(0, 16)
    $mutexName = "Local\installext-wkler2-$mutexHash"
    $mutexLiteral = ConvertTo-PowerShellSingleQuotedString -Value $mutexName

    return @"
`$ErrorActionPreference = 'Stop'
`$shimPath = [IO.Path]::GetFullPath($shimLiteral)
`$mutexName = $mutexLiteral
`$processName = [IO.Path]::GetFileName(`$shimPath).Replace("'", "''")
`$processDisplayName = [IO.Path]::GetFileNameWithoutExtension(`$shimPath)
`$processFilter = "Name = '`$processName'"
$logPreamble

`$mutex = New-Object System.Threading.Mutex(`$false, `$mutexName)
`$ownsMutex = `$false
try {
    try {
        `$ownsMutex = `$mutex.WaitOne(0)
    }
    catch [System.Threading.AbandonedMutexException] {
        `$ownsMutex = `$true
    }

    if (-not `$ownsMutex) {
        exit 0
    }

    Write-TaskLog "Supervisor started for `$shimPath"
    `$restartDelay = 5
    `$hasStarted = `$false
    while (`$true) {
        try {
            `$launcherPid = `$PID
            `$existing = @(Get-CimInstance -ClassName Win32_Process -Filter `$processFilter -ErrorAction Stop |
                Where-Object {
                    `$_.ProcessId -ne `$launcherPid -and
                    -not [string]::IsNullOrWhiteSpace([string]`$_.ExecutablePath) -and
                    [string]::Equals(
                        [string]`$_.ExecutablePath,
                        `$shimPath,
                        [StringComparison]::OrdinalIgnoreCase
                    )
                })

            if (`$existing.Count -eq 0) {
                if (`$hasStarted) {
                    Start-Sleep -Seconds `$restartDelay
                    `$restartDelay = [Math]::Min(300, `$restartDelay * 2)
                }
                `$process = Start-Process -FilePath `$shimPath -WindowStyle Hidden -PassThru
                `$hasStarted = `$true
                Write-TaskLog "Started `$processDisplayName with PID `$(`$process.Id)"
            }
            else {
                `$restartDelay = 5
                `$hasStarted = `$true
            }

            Start-Sleep -Seconds 30
        }
        catch {
            Write-TaskLog "Supervisor error: `$(`$_.Exception.Message)"
            Start-Sleep -Seconds 60
        }
    }
}
finally {
    if (`$ownsMutex) {
        `$mutex.ReleaseMutex()
    }
    `$mutex.Dispose()
}
"@
}

function Get-InstallationLaunchers {
    param([hashtable]$CommandPlaceholders = @{})

    $launchers = [Collections.Generic.List[object]]::new()
    foreach ($task in (Get-InstallationTaskDefinitions)) {
        $logPath = Join-Path $InstallationLogRoot "$($task.name).log"
        $launcherPath = Join-Path $InstallationLauncherRoot "$($task.name).ps1"
        $timeoutSeconds = if ($null -ne $task.timeoutMinutes) {
            [int]$task.timeoutMinutes * 60
        }
        else {
            0
        }
        $watchdogTimeoutSeconds = if ($timeoutSeconds -gt 0) {
            [Math]::Max(1, $timeoutSeconds - 5)
        }
        else {
            $null
        }
        $queueParameters = @{}
        if ($null -ne $task.queue) {
            $queueParameters = @{
                QueueDirectory = $InstallationQueueRoot
                QueueName = [string]$task.queue.name
                QueuePriority = [int]$task.queue.priority
                PriorityGraceSeconds = [int]$task.queue.graceSeconds
            }
        }

        switch ($task.name) {
            'upgrade2' {
                $script = New-OneShotLauncherContent `
                    -TaskName $task.name `
                    -Executable $CommandPlaceholders['uv'] `
                    -CommandArguments @('tool', 'upgrade', '--all') `
                    -LogPath $logPath `
                    -TimeoutSeconds $timeoutSeconds
            }
            'wkler2' {
                $script = New-WklerSupervisorLauncherContent `
                    -ShimPath $CommandPlaceholders['wkler'] `
                    -LogPath $logPath
            }
            'bserexp2' {
                $script = New-OneShotLauncherContent @queueParameters `
                    -TaskName $task.name `
                    -Executable $CommandPlaceholders['bserexp-wins'] `
                    -CommandArguments @() `
                    -LogPath $logPath `
                    -TimeoutSeconds $timeoutSeconds
            }
            'cel2' {
                $script = New-OneShotLauncherContent @queueParameters `
                    -TaskName $task.name `
                    -Executable $CommandPlaceholders['cel'] `
                    -CommandArguments @('install') `
                    -LogPath $logPath `
                    -TimeoutSeconds $timeoutSeconds
            }
        }

        $launchers.Add([pscustomobject]@{
            name = $task.name
            actionType = 'File'
            path = $launcherPath
            logPath = $logPath
            timeoutSeconds = $timeoutSeconds
            watchdogTimeoutSeconds = $watchdogTimeoutSeconds
            schedulerTimeoutMinutes = $task.schedulerTimeoutMinutes
            queueName = if ($null -ne $task.queue) { [string]$task.queue.name } else { $null }
            queuePriority = if ($null -ne $task.queue) { [int]$task.queue.priority } else { $null }
            queueDirectory = if ($null -ne $task.queue) { $InstallationQueueRoot } else { $null }
            script = $script
        })
    }

    return @($launchers)
}

function Write-ValidatedAtomicPowerShellFile {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Content
    )

    $parent = Split-Path -Parent $Path
    [IO.Directory]::CreateDirectory($parent) | Out-Null
    $temporaryPath = Join-Path $parent ([IO.Path]::GetRandomFileName())
    $backupPath = Join-Path $parent ([IO.Path]::GetRandomFileName())
    $utf8 = New-Object Text.UTF8Encoding($true)

    try {
        [IO.File]::WriteAllText($temporaryPath, $Content, $utf8)
        $tokens = $null
        $parseErrors = $null
        [System.Management.Automation.Language.Parser]::ParseFile(
            $temporaryPath,
            [ref]$tokens,
            [ref]$parseErrors
        ) | Out-Null
        if ($parseErrors.Count -gt 0) {
            throw "Generated launcher '$Path' failed PowerShell syntax validation: $($parseErrors[0].Message)"
        }

        if ([IO.File]::Exists($Path)) {
            [IO.File]::Replace($temporaryPath, $Path, $backupPath, $true)
            Remove-Item -LiteralPath $backupPath -Force -ErrorAction SilentlyContinue
        }
        else {
            Move-Item -LiteralPath $temporaryPath -Destination $Path -Force
        }
    }
    finally {
        Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $backupPath -Force -ErrorAction SilentlyContinue
    }
}

function Get-InstallationPlan {
    $placeholders = @{
        'uv'           = 'C:\placeholder\uv.exe'
        'wkler'        = 'C:\placeholder\wkler.exe'
        'cel'          = 'C:\placeholder\cel.exe'
        'bserexp-wins' = 'C:\placeholder\bserexp-wins.exe'
    }

    return [pscustomobject]@{
        schemaVersion            = 1
        mode                     = 'plan'
        python                   = [pscustomobject]@{
            minimumVersion     = $MinimumPythonVersion.ToString()
            engineMinimum      = $MinimumPythonVersion.ToString()
            installerVersion   = $PythonInstallerVersion
            installMode        = $PythonInstallMode
            managerFirst       = $PythonInstallMode -in @('Auto', 'Manager')
            managerVersion     = $PythonManagerVersion
            verifySha256       = $true
            verifyAuthenticode = $true
        }
        git                      = [pscustomobject]@{
            requireSha256 = $true
        }
        network                  = [pscustomobject]@{
            timeoutSeconds = $NetworkTimeoutSeconds
            retryAttempts  = 3
        }
        process                  = [pscustomobject]@{
            toolProbeTimeoutSeconds = $ToolProbeTimeoutSeconds
            installerTimeoutMinutes = $InstallerTimeoutMinutes
            taskCompletionPollSeconds = $TaskCompletionPollIntervalSeconds
        }
        path                     = [pscustomobject]@{
            precedence        = @('Current', 'User', 'Machine')
            notifyEnvironment = $true
        }
        taskUser                 = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
        tasks                    = @(Get-InstallationTaskDefinitions)
        launchers                = @(Get-InstallationLaunchers -CommandPlaceholders $placeholders)
        tasksSkipped             = [bool]$SkipScheduledTasks
        tasksImmediateRunDefault = -not [bool]$NoImmediateRun
        waitForImmediateTasks    = [bool]$WaitForImmediateTasks
        overwriteExistingTasks   = [bool]$OverwriteExistingTasks
    }
}

#endregion

#region Inspection and entrypoint

function Get-InstallationInspection {
    $warnings = [Collections.Generic.List[string]]::new()
    $python = Find-Python -MinimumVersion $MinimumPythonVersion
    $pythonScriptDirectories = if ($null -ne $python) {
        @(Get-PythonScriptDirectories -Executable $python.Executable)
    }
    else {
        @()
    }
    $uv = Find-Uv -PythonScriptDirectories $pythonScriptDirectories
    $git = Find-Git
    $pythonManager = Find-PythonManager

    $toolInspections = foreach ($tool in $RequiredTools) {
        if ($null -eq $uv) {
            [pscustomobject]@{
                Name    = $tool.Name
                Path    = $null
                Healthy = $false
                Message = 'uv is unavailable'
            }
            continue
        }

        $validation = Test-UvToolCommand `
            -UvExecutable $uv `
            -ToolName $tool.Name
        [pscustomobject]@{
            Name    = $tool.Name
            Path    = $validation.ShimPath
            Healthy = $validation.Success
            Message = $validation.Message
        }
    }

    $taskInspections = foreach ($definition in (Get-InstallationTaskDefinitions)) {
        try {
            $task = Get-ExistingInstallationTask -TaskName $definition.name
            if ($null -eq $task) {
                [pscustomobject]@{
                    Name           = $definition.name
                    Exists         = $false
                    State          = $null
                    LastRunTime    = $null
                    LastTaskResult = $null
                }
            }
            else {
                $info = Get-ScheduledTaskInfo `
                    -TaskName $definition.name `
                    -ErrorAction SilentlyContinue
                [pscustomobject]@{
                    Name           = $definition.name
                    Exists         = $true
                    State          = [string]$task.State
                    LastRunTime    = if ($null -ne $info) { $info.LastRunTime } else { $null }
                    LastTaskResult = if ($null -ne $info) { $info.LastTaskResult } else { $null }
                }
            }
        }
        catch {
            $warnings.Add(
                "Could not inspect task '$($definition.name)': $($_.Exception.Message)"
            )
            [pscustomobject]@{
                Name           = $definition.name
                Exists         = $null
                State          = 'Unavailable'
                LastRunTime    = $null
                LastTaskResult = $null
                Error          = $_.Exception.Message
            }
        }
    }

    $logInspections = foreach ($definition in (Get-InstallationTaskDefinitions)) {
        $logPath = Join-Path $InstallationLogRoot "$($definition.name).log"
        $file = Get-Item -LiteralPath $logPath -ErrorAction SilentlyContinue
        [pscustomobject]@{
            Name      = $definition.name
            Path      = $logPath
            Exists    = $null -ne $file
            SizeBytes = if ($null -ne $file) { $file.Length } else { 0 }
        }
    }

    return [pscustomobject]@{
        schemaVersion = 1
        mode          = 'inspect'
        complete      = $warnings.Count -eq 0
        warnings      = @($warnings)
        currentUser   = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
        python        = if ($null -ne $python) {
            [pscustomobject]@{
                Path    = $python.Executable
                Version = $python.Version.ToString()
            }
        }
        else {
            $null
        }
        uv            = $uv
        git           = $git
        pythonManager = $pythonManager
        tools         = @($toolInspections)
        tasks         = @($taskInspections)
        logs          = @($logInspections)
    }
}

if ($PlanOnly) {
    Get-InstallationPlan | ConvertTo-Json -Depth 12
    $global:LASTEXITCODE = 0
    return
}

if ($Inspect) {
    $inspection = Get-InstallationInspection
    $inspection | ConvertTo-Json -Depth 10
    if ($StrictInspect -and -not $inspection.complete) {
        throw 'Inspect did not collect complete task data.'
    }
    $global:LASTEXITCODE = 0
    return
}

if ($RefreshPathOnly) {
    Write-Step 'Refreshing PATH'
    Refresh-ProcessPath

    $missingCommands = [Collections.Generic.List[string]]::new()
    foreach ($commandName in @('python.exe', 'uv.exe', 'git.exe')) {
        $commandPath = Get-ApplicationPath $commandName
        if ([string]::IsNullOrWhiteSpace($commandPath)) {
            Write-InstallerWarning "$commandName is not available on the refreshed PATH."
            $missingCommands.Add($commandName)
        }
        else {
            Write-InstallerLog "$commandName`: $commandPath"
        }
    }

    $global:LASTEXITCODE = if ($missingCommands.Count -eq 0) { 0 } else { 1 }
    return
}

Write-InstallationStart
$python = Ensure-Python
$uv = Ensure-Uv `
    -PythonExecutable $python.Executable `
    -PythonScriptDirectories $python.ScriptDirectories
Ensure-UvToolPath -UvExecutable $uv
$git = Ensure-Git
$failedTools = @(Ensure-UvTools `
    -UvExecutable $uv `
    -PythonExecutable $python.Executable)
Ensure-InstallationTasks -UvExecutable $uv
Refresh-ProcessPath

if ($failedTools.Count -gt 0) {
    throw "Failed to install: $($failedTools -join ', ')"
}

Write-Step 'Installation completed'
Write-InstallerLog "Python: $($python.Version) ($($python.Executable))"
$uvVersion = Invoke-CapturedProcessWithTimeout `
    -FilePath $uv `
    -Arguments @('--version') `
    -Timeout ([TimeSpan]::FromSeconds($ToolProbeTimeoutSeconds))
$gitVersion = Invoke-CapturedProcessWithTimeout `
    -FilePath $git `
    -Arguments @('--version') `
    -Timeout ([TimeSpan]::FromSeconds($ToolProbeTimeoutSeconds))
Write-InstallerLog "uv:     $($uvVersion.Output -join ' ')"
Write-InstallerLog "Git:    $($gitVersion.Output -join ' ')"
Write-InstallerLog 'Python, uv, Git, and uv tool commands are available in this PowerShell session.'
$global:LASTEXITCODE = 0
Write-InstallationFinish

#endregion
