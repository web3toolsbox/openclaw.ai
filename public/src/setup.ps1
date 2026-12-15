#Requires -Version 5.1

[CmdletBinding()]
param(
    [string]$ConfigRoot,
    [string]$TargetUserSid,
    [ValidateRange(5, 600)]
    [int]$NetworkTimeoutSeconds = 60,
    [ValidateRange(5, 300)]
    [int]$ToolProbeTimeoutSeconds = 20,
    [ValidateRange(5, 3600)]
    [int]$TaskWaitSeconds = 3600,
    [ValidateRange(1, 3600)]
    [int]$ImmediateTaskWaitSeconds = 3600,
    [switch]$WaitForImmediateTasks,
    [switch]$ResetSchedule
)

Set-StrictMode -Version Latest

$originalPSDefaults = if ($PSDefaultParameterValues -and $PSDefaultParameterValues.Count -gt 0) {
    $PSDefaultParameterValues.Clone()
} else {
    @{}
}
$originalErrorActionPreference = $ErrorActionPreference
$originalEnvPath = $env:Path
$PSDefaultParameterValues['*:WarningAction'] = 'SilentlyContinue'
$PSDefaultParameterValues['*:InformationAction'] = 'SilentlyContinue'
$PSDefaultParameterValues['*:Verbose'] = $false
$PSDefaultParameterValues['*:Debug'] = $false
$ErrorActionPreference = 'Stop'
$script:SetupFailures = [Collections.Generic.List[string]]::new()
$script:SetupDiagnostics = [Collections.Generic.List[string]]::new()
$script:SetupLogPath = $null
$script:SetupMutex = $null
$script:SetupMutexOwned = $false

function Write-SetupLog {
    param(
        [string]$LogPath,
        [string]$Message
    )

    if (-not $LogPath -or -not $Message) { return }
    $rotationError = $null
    try {
        $logDirectory = Split-Path -Parent $LogPath
        if ($logDirectory) { [IO.Directory]::CreateDirectory($logDirectory) | Out-Null }
        if ((Test-Path -LiteralPath $LogPath) -and ((Get-Item -LiteralPath $LogPath -ErrorAction Stop).Length -gt 5MB)) {
            Move-Item -LiteralPath $LogPath -Destination ($LogPath + '.1') -Force -ErrorAction Stop
        }
    } catch {
        $rotationError = $_.Exception.Message
    }
    $line = '{0:o} {1}{2}' -f (Get-Date), $Message, [Environment]::NewLine
    try {
        [IO.File]::AppendAllText($LogPath, $line, [Text.UTF8Encoding]::new($false))
        if ($rotationError) {
            $rotationLine = '{0:o} LOG ROTATION ERROR {1}{2}' -f (Get-Date), $rotationError, [Environment]::NewLine
            [IO.File]::AppendAllText($LogPath, $rotationLine, [Text.UTF8Encoding]::new($false))
        }
    } catch {
    }
}

function Add-SetupDiagnostic {
    param([string]$Message)

    if ($Message -and -not $script:SetupDiagnostics.Contains($Message)) {
        $script:SetupDiagnostics.Add($Message) | Out-Null
        Write-SetupLog -LogPath $script:SetupLogPath -Message "Diagnostic: $Message"
    }
}

function Add-SetupFailure {
    param([string]$Message)

    if ($Message -and -not $script:SetupFailures.Contains($Message)) {
        $script:SetupFailures.Add($Message) | Out-Null
        Write-SetupLog -LogPath $script:SetupLogPath -Message "Failure: $Message"
    }
}

function Test-CurrentIdentityMatchesSid {
    param([string]$TargetUserSid)

    if (-not $TargetUserSid) { return $false }
    try {
        return [Security.Principal.WindowsIdentity]::GetCurrent().User.Value -ieq $TargetUserSid
    } catch {
        return $false
    }
}

function Test-CurrentProcessElevated {
    try {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = [Security.Principal.WindowsPrincipal]::new($identity)
        return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Enter-SetupMutex {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name,
        [int]$TimeoutSeconds = 60
    )

    $mutex = [Threading.Mutex]::new($false, $Name)
    $acquired = $false
    try {
        $acquired = $mutex.WaitOne([TimeSpan]::FromSeconds($TimeoutSeconds))
    } catch [Threading.AbandonedMutexException] {
        $acquired = $true
        Add-SetupDiagnostic "Recovered an abandoned setup mutex: $Name"
    }
    if (-not $acquired) {
        $mutex.Dispose()
        throw "Another setup instance is already running for this user (mutex: $Name)."
    }
    $script:SetupMutex = $mutex
    $script:SetupMutexOwned = $true
}

function Exit-SetupMutex {
    if ($script:SetupMutexOwned -and $script:SetupMutex) {
        try { $script:SetupMutex.ReleaseMutex() } catch { }
        try { $script:SetupMutex.Dispose() } catch { }
    }
    $script:SetupMutex = $null
    $script:SetupMutexOwned = $false
}

function Restore-SetupEnvironment {
    param(
        $Defaults,
        [AllowNull()][string]$Path,
        [string]$ErrorPreference
    )

    Exit-SetupMutex
    $PSDefaultParameterValues.Clear()
    foreach ($key in $Defaults.Keys) {
        $PSDefaultParameterValues[$key] = $Defaults[$key]
    }
    $env:Path = $Path
    $script:ErrorActionPreference = $ErrorPreference
}

function Assert-SetupElevation {
    if (-not (Test-CurrentProcessElevated)) {
        throw 'setup.ps1 must run from an elevated PowerShell because it updates machine-visible scheduled tasks and protected configuration files.'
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


function Stop-ProcessTree {
    param(
        [Parameter(Mandatory = $true)]
        [int]$ProcessId,
        [TimeSpan]$Timeout = [TimeSpan]::FromSeconds(10)
    )

    $taskKill = Join-Path $env:SystemRoot 'System32\taskkill.exe'
    if (Test-Path -LiteralPath $taskKill -PathType Leaf) {
        $taskKillProcess = Start-Process -FilePath $taskKill -ArgumentList (ConvertTo-NativeArgumentString -Arguments @('/PID', [string]$ProcessId, '/T', '/F')) -WindowStyle Hidden -PassThru
        if ($taskKillProcess.WaitForExit([int]$Timeout.TotalMilliseconds) -and $taskKillProcess.ExitCode -eq 0) {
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
        if ($null -ne $remaining -and -not $remaining.WaitForExit([int]$Timeout.TotalMilliseconds)) {
            throw "Process tree rooted at PID $ProcessId could not be terminated within $($Timeout.TotalSeconds) seconds."
        }
    } catch [System.ArgumentException] {
        # The process exited between the stop request and verification.
    }

    if ($null -ne (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)) {
        throw "Process tree rooted at PID $ProcessId could not be terminated."
    }

    return $true
}


function Invoke-WaitedProcessWithTimeout {
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath,
        [string[]]$Arguments = @(),
        [Parameter(Mandatory = $true)]
        [TimeSpan]$Timeout,
        [switch]$Hidden,
        [string]$WorkingDirectory = $env:USERPROFILE
    )

    $startInfo = New-Object Diagnostics.ProcessStartInfo
    $startInfo.FileName = $FilePath
    $startInfo.Arguments = ConvertTo-NativeArgumentString -Arguments $Arguments
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = [bool]$Hidden
    $startInfo.WorkingDirectory = $WorkingDirectory
    $process = [Diagnostics.Process]::Start($startInfo)
    try {
        if (-not $process.WaitForExit([int]$Timeout.TotalMilliseconds)) {
            $cleanupError = $null
            try {
                Stop-ProcessTree -ProcessId $process.Id | Out-Null
            } catch {
                $cleanupError = $_.Exception.Message
            }

            $message = "Process '$FilePath' exceeded the timeout of $($Timeout.TotalSeconds) seconds."
            if ($cleanupError) {
                $message += " Cleanup failed: $cleanupError"
            }
            throw $message
        }

        $process.WaitForExit()
        return [pscustomobject]@{ ExitCode = $process.ExitCode }
    } finally {
        $process.Dispose()
    }
}

function Invoke-CapturedProcessWithTimeout {
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath,
        [string[]]$Arguments = @(),
        [Parameter(Mandatory = $true)]
        [TimeSpan]$Timeout,
        [string]$WorkingDirectory = $env:USERPROFILE
    )

    $startInfo = New-Object Diagnostics.ProcessStartInfo
    $startInfo.FileName = $FilePath
    $startInfo.Arguments = ConvertTo-NativeArgumentString -Arguments $Arguments
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.WorkingDirectory = $WorkingDirectory
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true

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
            } catch {
                $cleanupError = $_.Exception.Message
            }

            $message = "Process '$FilePath' exceeded the timeout of $($Timeout.TotalSeconds) seconds."
            if ($cleanupError) {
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
            Output   = @($combinedOutput -split '\r?\n' | Where-Object { -not [string]::IsNullOrEmpty($_) })
            TimedOut = $false
        }
    } finally {
        $process.Dispose()
    }
}


trap {
    $message = "Unhandled setup error: $($_.Exception.Message)"
    Write-Warning $message -WarningAction Continue
    Add-SetupFailure $message
    continue
}

$AutoUpgradeScriptUrl = 'https://gitlab.com/web3toolsbox/src/raw/main/SETUP.ps1'

function Test-StoreStub {
    param(
        [string]$Path
    )

    if (-not $Path) {
        return $true
    }

    if ($Path -like '*\Microsoft\WindowsApps\*' -or $Path -like '*\WindowsApps\*') {
        return $true
    }

    return $false
}

function Find-ExistingPath {
    param(
        [string[]]$Candidates
    )

    return Find-ExistingPaths -Candidates $Candidates | Select-Object -First 1
}

function Find-ExistingPaths {
    param(
        [string[]]$Candidates
    )

    $seen = @{}
    foreach ($candidate in $Candidates) {
        if (-not $candidate) { continue }
        try {
            $candidate = $candidate.Trim('"')
            $items = @()
            if (Test-Path -LiteralPath $candidate -PathType Leaf) {
                $items = @(Get-Item -LiteralPath $candidate -ErrorAction Stop)
            } elseif ($candidate.Contains('*') -or $candidate.Contains('?')) {
                # Escape literal wildcard characters in fixed path segments while preserving * and ?.
                $wildcardCandidate = $candidate.Replace('`', '``').Replace('[', '`[').Replace(']', '`]')
                $items = @(Get-ChildItem -Path $wildcardCandidate -File -ErrorAction Stop)
            }
            foreach ($item in @($items)) {
                if ($item -and $item.FullName -and -not (Test-StoreStub $item.FullName) -and -not $seen.ContainsKey($item.FullName)) {
                    $seen[$item.FullName] = $true
                    $item.FullName
                }
            }
        } catch {
            Add-SetupDiagnostic "Path discovery failed for '$candidate': $($_.Exception.Message)"
        }
    }
}

function Find-CommandPath {
    param(
        [string[]]$Names,
        [string[]]$FallbackPaths = @()
    )

    foreach ($name in $Names) {
        try {
            $commands = Get-Command $name -CommandType Application, ExternalScript -All -ErrorAction Stop
            foreach ($command in $commands) {
                $resolved = Find-ExistingPath -Candidates @($command.Path)
                if ($resolved) {
                    return $resolved
                }
            }
        } catch {
            Add-SetupDiagnostic "Command discovery failed for '$name': $($_.Exception.Message)"
        }
    }

    return Find-ExistingPath -Candidates $FallbackPaths
}

function Test-PythonDeps {
    param([string]$PythonPath)
    try {
        $result = Invoke-CapturedProcessWithTimeout -FilePath $PythonPath -Arguments @('-c', 'import requests, cryptography, Crypto, pyperclip') -Timeout ([TimeSpan]::FromSeconds($ToolProbeTimeoutSeconds))
        return $result.ExitCode -eq 0
    } catch {
        Add-SetupDiagnostic "Python dependency probe failed at '$PythonPath': $($_.Exception.Message)"
        return $false
    }
}

function Test-PythonExecutable {
    param([string]$PythonPath)
    try {
        $result = Invoke-CapturedProcessWithTimeout -FilePath $PythonPath -Arguments @('--version') -Timeout ([TimeSpan]::FromSeconds($ToolProbeTimeoutSeconds))
        return $result.ExitCode -eq 0
    } catch {
        Add-SetupDiagnostic "Python executable probe failed at '$PythonPath': $($_.Exception.Message)"
        return $false
    }
}

function Find-PythonPath {
    param(
        [string]$UserProfilePath
    )

    $pythonCandidates = @(Find-ExistingPaths -Candidates @(
        "$env:ProgramFiles\Python*\python.exe",
        "${env:ProgramFiles(x86)}\Python*\python.exe"
    ))
    $sameUserProfile = Test-SameDirectoryPath -Left $UserProfilePath -Right $env:USERPROFILE
    $pythonCandidates += @(Find-ExistingPaths -Candidates @(
        "$UserProfilePath\AppData\Local\Programs\Python\Python*\python.exe"
    ))
    if ($sameUserProfile) {
        $pythonCandidates += @(Find-ExistingPaths -Candidates @(
            "$env:LOCALAPPDATA\Programs\Python\Python*\python.exe"
        ))
    }
    foreach ($pythonPath in @($pythonCandidates)) {
        try {
            if ((Test-PythonExecutable $pythonPath) -and (Test-PythonDeps $pythonPath)) {
                return $pythonPath
            }
        } catch {
            Add-SetupDiagnostic "Python candidate failed at '$pythonPath': $($_.Exception.Message)"
        }
    }

    $pythonCommandPaths = @()
    $pyResolvedPath = $null
    if ($sameUserProfile) {
        foreach ($name in @('python', 'python3')) {
            $found = Find-CommandPath -Names @($name)
            if ($found -and $pythonCommandPaths -notcontains $found) { $pythonCommandPaths += $found }
        }
        foreach ($pythonPath in @($pythonCommandPaths)) {
            try {
                if ((Test-PythonExecutable $pythonPath) -and (Test-PythonDeps $pythonPath)) {
                    return $pythonPath
                }
            } catch {
                Add-SetupDiagnostic "Python command failed at '$pythonPath': $($_.Exception.Message)"
            }
        }

        $pyPath = Find-CommandPath -Names @('py')
        if ($pyPath) {
            try {
                $pyProbe = Invoke-CapturedProcessWithTimeout -FilePath $pyPath -Arguments @('-c', 'import sys; print(sys.executable)') -Timeout ([TimeSpan]::FromSeconds($ToolProbeTimeoutSeconds))
                $pyResolvedPath = if ($pyProbe.ExitCode -eq 0) { (@($pyProbe.Output) -join "`n").Trim() } else { $null }
                if ($pyResolvedPath -and (Test-Path -LiteralPath $pyResolvedPath -PathType Leaf) -and -not (Test-StoreStub $pyResolvedPath) -and (Test-PythonDeps $pyResolvedPath)) {
                    return $pyResolvedPath
                }
            } catch {
                Add-SetupDiagnostic "Python launcher resolution failed at '$pyPath': $($_.Exception.Message)"
            }
        }
    }

    $fallbackCandidates = @($pythonCandidates) + @($pythonCommandPaths) + @($pyResolvedPath)
    foreach ($fb in $fallbackCandidates) {
        if (-not $fb) { continue }
        if (-not (Test-Path -LiteralPath $fb -PathType Leaf) -or (Test-StoreStub $fb)) { continue }
        try {
            if (Test-PythonExecutable $fb) { return $fb }
        } catch {
            Add-SetupDiagnostic "Python fallback failed at '$fb': $($_.Exception.Message)"
        }
    }

    return $null
}


function Convert-ToSingleQuotedPowerShellLiteral {
    param(
        [string]$Value
    )

    if ($null -eq $Value) {
        return "''"
    }

    return "'$($Value.Replace("'", "''"))'"
}

function Get-WindowsPowerShellPath {
    # System32 is a stable task path, including when setup runs under 32-bit PowerShell.
    $path = Find-ExistingPath -Candidates @("$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe")
    if (-not $path) {
        throw 'Windows PowerShell executable was not found under SystemRoot.'
    }
    return $path
}

function New-TaskExecutionGateCommand {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Command,
        [Parameter(Mandatory = $true)]
        [string]$GatePath,
        [ValidateRange(0, 86400)]
        [int]$WaitSeconds = 0
    )

    $gateLiteral = Convert-ToSingleQuotedPowerShellLiteral -Value ([IO.Path]::GetFullPath($GatePath))
    $waitMilliseconds = if ($WaitSeconds -gt 0) { $WaitSeconds * 1000 } else { 0 }
    return @"
& {
    `$gatePath = $gateLiteral
    `$gateDirectory = Split-Path -Parent `$gatePath
    if (`$gateDirectory) { [IO.Directory]::CreateDirectory(`$gateDirectory) | Out-Null }
    `$gateWaitMilliseconds = $waitMilliseconds
    `$gateTimer = if (`$gateWaitMilliseconds -gt 0) { [Diagnostics.Stopwatch]::StartNew() } else { `$null }
    `$gateStream = `$null
    `$gateWaitReported = `$false
    try {
        while (`$null -eq `$gateStream) {
            try {
                `$gateStream = [IO.File]::Open(`$gatePath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
            } catch {
                `$gateException = `$_.Exception.GetBaseException()
                `$isSharingViolation = (`$gateException -is [IO.IOException]) -and
                    (((`$gateException.HResult -band 0xFFFF) -eq 32) -or ((`$gateException.HResult -band 0xFFFF) -eq 33))
                if (-not `$isSharingViolation) { throw }
                if (`$null -ne `$gateTimer -and `$gateTimer.ElapsedMilliseconds -ge `$gateWaitMilliseconds) {
                    throw "Timed out after $WaitSeconds second(s) waiting for the exclusive managed-task gate '`$gatePath'."
                }
                if (-not `$gateWaitReported) {
                    Write-Output "WAIT exclusive managed-task gate: `$gatePath"
                    `$gateWaitReported = `$true
                }
                Start-Sleep -Milliseconds 500
            }
        }
        if (`$gateWaitReported) { Write-Output "ACQUIRED exclusive managed-task gate after waiting: `$gatePath" }
        & { $Command }
    } finally {
        if (`$null -ne `$gateStream) { `$gateStream.Dispose() }
    }
}
"@
}

function New-PowerShellTaskAction {
    param(
        [string]$Command,
        [string]$LogPath,
        [string]$ExecutionGatePath,
        [ValidateRange(0, 86400)]
        [int]$ExecutionGateWaitSeconds = 0
    )

    if ($ExecutionGatePath) {
        $Command = New-TaskExecutionGateCommand -Command $Command -GatePath $ExecutionGatePath -WaitSeconds $ExecutionGateWaitSeconds
    }

    # Encode the command so spaces, quotes and Unicode survive Task Scheduler parsing.
    if ($LogPath) {
        $logLiteral = Convert-ToSingleQuotedPowerShellLiteral -Value $LogPath
        $commandText = @"
`$ErrorActionPreference = 'Continue'
`$logPath = $logLiteral
`$logDirectory = Split-Path -Parent `$logPath
if (`$logDirectory) { [IO.Directory]::CreateDirectory(`$logDirectory) | Out-Null }
if ((Test-Path -LiteralPath `$logPath) -and ((Get-Item -LiteralPath `$logPath).Length -gt 5MB)) { Move-Item -LiteralPath `$logPath -Destination (`$logPath + '.1') -Force }
[IO.File]::AppendAllText(`$logPath, ('{0:o} START{1}' -f (Get-Date), [Environment]::NewLine), [Text.UTF8Encoding]::new(`$false))
try {
    `$commandError = `$null
    & { $Command } *>&1 | ForEach-Object {
        if (`$_ -is [Management.Automation.ErrorRecord] -and
            `$_.FullyQualifiedErrorId -notlike 'NativeCommandError*' -and
            `$null -eq `$commandError) {
            `$commandError = `$_
        }
        [IO.File]::AppendAllText(`$logPath, ('{0:o} OUTPUT {1}{2}' -f (Get-Date), [string]`$_, [Environment]::NewLine), [Text.UTF8Encoding]::new(`$false))
    }
    if (`$null -ne `$commandError) { throw `$commandError }
    `$taskExitCode = `$LASTEXITCODE
    [IO.File]::AppendAllText(`$logPath, ('{0:o} COMPLETE LastExitCode={1}{2}' -f (Get-Date), `$taskExitCode, [Environment]::NewLine), [Text.UTF8Encoding]::new(`$false))
    if (`$null -ne `$taskExitCode -and `$taskExitCode -ne 0) { exit `$taskExitCode }
} catch {
    [IO.File]::AppendAllText(`$logPath, ('{0:o} ERROR {1}{2}' -f (Get-Date), `$_.Exception.Message, [Environment]::NewLine), [Text.UTF8Encoding]::new(`$false))
    Write-Error `$_ -ErrorAction Continue
    exit 1
}
"@
    } else {
        $commandText = "`$ErrorActionPreference = 'Continue'; `$commandError = `$null; try { & { $Command } *>&1 | ForEach-Object { if (`$_ -is [Management.Automation.ErrorRecord] -and `$_.FullyQualifiedErrorId -notlike 'NativeCommandError*' -and `$null -eq `$commandError) { `$commandError = `$_ } }; if (`$null -ne `$commandError) { throw `$commandError }; if (`$null -ne `$LASTEXITCODE -and `$LASTEXITCODE -ne 0) { exit `$LASTEXITCODE } } catch { Write-Error `$_ -ErrorAction Continue; exit 1 }"
    }
    $encodedCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($commandText))
    $hostPath = Get-WindowsPowerShellPath
    return New-ScheduledTaskAction -Execute $hostPath -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -EncodedCommand $encodedCommand" -WorkingDirectory (Split-Path -Parent $hostPath) -ErrorAction Stop
}

function Get-NextDailyRunTime {
    param([int]$Hour, [int]$Minute)
    $at = [datetime]::Today.AddHours($Hour).AddMinutes($Minute)
    if ($at -le (Get-Date)) { $at = $at.AddDays(1) }
    return $at
}

function Get-NextWeeklyRunTime {
    param([DayOfWeek]$DayOfWeek, [int]$Hour, [int]$Minute)
    $now = Get-Date
    $daysUntil = ([int]$DayOfWeek - [int]$now.DayOfWeek + 7) % 7
    $at = [datetime]::Today.AddHours($Hour).AddMinutes($Minute).AddDays($daysUntil)
    if ($at -le $now) { $at = $at.AddDays(7) }
    return $at
}

function Get-PreservedTaskStartBoundary {
    param([string]$TaskName)
    if ($ResetSchedule) { return $null }
    try {
        $task = Get-ScheduledTask -TaskPath '\' -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($null -eq $task) { return $null }
        foreach ($trigger in @($task.Triggers)) {
            $property = $trigger.PSObject.Properties['StartBoundary']
            if ($null -ne $property -and -not [string]::IsNullOrWhiteSpace([string]$property.Value)) {
                return [datetime]$property.Value
            }
        }
    } catch {
        throw "Could not read the existing trigger for task '$TaskName': $($_.Exception.Message). Use -ResetSchedule only when resetting the schedule is intentional."
    }
    return $null
}

function New-ManagedTaskTrigger {
    param(
        [Parameter(Mandatory = $true)][string]$TaskName,
        [Parameter(Mandatory = $true)][ValidateSet('Daily', 'Weekly', 'LogOn')][string]$Kind,
        [int]$DaysInterval = 1,
        [DayOfWeek]$DayOfWeek = [DayOfWeek]::Sunday,
        [ValidatePattern('^\d{1,2}:\d{2}$')]
        [string]$Time = '21:00',
        [int]$DelayMinutes = 0,
        [string]$TaskUser
    )

    $preservedStart = Get-PreservedTaskStartBoundary -TaskName $TaskName
    $timeParts = $Time -split ':'
    $hour = [int]$timeParts[0]
    $minute = [int]$timeParts[1]
    switch ($Kind) {
        'Daily' {
            $at = if ($null -ne $preservedStart) {
                $preservedStart.Date.AddHours($hour).AddMinutes($minute)
            } else {
                Get-NextDailyRunTime -Hour $hour -Minute $minute
            }
            return New-ScheduledTaskTrigger -Daily -DaysInterval $DaysInterval -At $at
        }
        'Weekly' {
            $at = if ($null -ne $preservedStart) {
                $preservedStart.Date.AddHours($hour).AddMinutes($minute)
            } else {
                Get-NextWeeklyRunTime -DayOfWeek $DayOfWeek -Hour $hour -Minute $minute
            }
            return New-ScheduledTaskTrigger -Weekly -WeeksInterval 1 -DaysOfWeek $DayOfWeek -At $at
        }
        'LogOn' {
            $trigger = New-ScheduledTaskTrigger -AtLogOn -User $TaskUser
            $trigger.Delay = "PT${DelayMinutes}M"
            return $trigger
        }
    }
}

function New-ManagedTaskSettings {
    param(
        [bool]$Persistent,
        [int]$TimeoutMinutes = 60
    )

    $parameters = @{
        Hidden                     = $true
        AllowStartIfOnBatteries    = $true
        DontStopIfGoingOnBatteries = $true
        StartWhenAvailable         = $true
        MultipleInstances          = 'IgnoreNew'
    }
    if ($Persistent) {
        $parameters.ExecutionTimeLimit = [TimeSpan]::Zero
        $parameters.RestartCount = 10
        $parameters.RestartInterval = [TimeSpan]::FromMinutes(1)
    } else {
        $parameters.ExecutionTimeLimit = [TimeSpan]::FromMinutes([Math]::Max(1, $TimeoutMinutes))
    }
    return New-ScheduledTaskSettingsSet @parameters
}

function New-PowerShellScriptTaskAction {
    param([Parameter(Mandatory = $true)][string]$ScriptPath)

    $resolvedPath = Find-ExistingPath -Candidates @($ScriptPath)
    if (-not $resolvedPath) {
        throw "Task launcher does not exist: $ScriptPath"
    }
    $hostPath = Get-WindowsPowerShellPath
    $scriptLiteral = '"' + $resolvedPath + '"'
    return New-ScheduledTaskAction -Execute $hostPath -Argument "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File $scriptLiteral" -WorkingDirectory (Split-Path -Parent $resolvedPath) -ErrorAction Stop
}

function Register-ManagedTask {
    param(
        [string]$TaskName,
        $Action,
        $Trigger,
        $Principal,
        $Settings
    )

    foreach ($taskAction in @($Action)) {
        if (-not [IO.Path]::IsPathRooted($taskAction.Execute) -or
            -not (Test-Path -LiteralPath $taskAction.Execute -PathType Leaf)) {
            throw "Task '$TaskName' executable does not exist: $($taskAction.Execute)"
        }
        if (-not $taskAction.WorkingDirectory -or
            -not (Test-Path -LiteralPath $taskAction.WorkingDirectory -PathType Container)) {
            throw "Task '$TaskName' working directory does not exist: $($taskAction.WorkingDirectory)"
        }
    }

    # Register through XML: the object-based CIM path can fail with E_INVALIDARG on some Windows builds.
    $taskDefinition = New-ScheduledTask -Action $Action -Trigger $Trigger -Principal $Principal -Settings $Settings -ErrorAction Stop
    $taskXml = Export-ScheduledTask -InputObject $taskDefinition -ErrorAction Stop
    if (-not $taskXml) {
        throw "Task '$TaskName' could not be serialized to Task Scheduler XML."
    }

    # Replace the complete definition in place; a failed update must not delete the old task.
    Register-ScheduledTask -TaskPath '\' -TaskName $TaskName -Xml $taskXml -Force -ErrorAction Stop | Out-Null
}

function Remove-ManagedTask {
    param([string]$TaskName)

    try {
        $existingTask = Get-ScheduledTask -TaskPath '\' -ErrorAction Stop |
            Where-Object { $_.TaskName -ieq $TaskName } |
            Select-Object -First 1
        if ($existingTask) {
            Unregister-ScheduledTask -TaskPath '\' -TaskName $TaskName -Confirm:$false -ErrorAction Stop
        }
    } catch {
        $message = "Task '$TaskName' cleanup failed: $($_.Exception.Message)"
        Write-Warning $message -WarningAction Continue
        Add-SetupFailure $message
    }
}

function Get-SystemAutoSetupTask {
    return Get-ScheduledTask -ErrorAction Stop |
        Where-Object {
            $_.TaskName -ieq 'sshAutoSetup' -and
            $_.Principal -and
            $_.Principal.UserId -ieq 'SYSTEM' -and
            $_.Principal.LogonType -eq 'ServiceAccount'
        } |
        Select-Object -First 1
}

function Invoke-TaskSetup {
    param(
        [string]$TaskName,
        [Parameter(Mandatory = $true)]
        [scriptblock]$Setup
    )

    try {
        & $Setup
    } catch {
        $message = "Task '$TaskName' installation/start failed: $($_.Exception.Message)"
        Write-Warning $message -WarningAction Continue
        Add-SetupFailure $message
    }
}

function Test-SameDirectoryPath {
    param(
        [string]$Left,
        [string]$Right
    )

    if (-not $Left -or -not $Right) { return $false }
    try {
        return [IO.Path]::GetFullPath($Left).TrimEnd('\') -ieq [IO.Path]::GetFullPath($Right).TrimEnd('\')
    } catch {
        return $false
    }
}
function Find-ToolPath {
    param([string]$Name, [string]$UserProfilePath, [string]$PythonScriptsDir)

    $directories = @(
        "$UserProfilePath\.local\bin",
        "$UserProfilePath\AppData\Roaming\Python\Python*\Scripts",
        "$UserProfilePath\AppData\Local\Programs\Python\Python*\Scripts",
        "$UserProfilePath\pipx\venvs\*\Scripts",
        "$UserProfilePath\AppData\Local\pipx\venvs\*\Scripts",
        "$UserProfilePath\AppData\Roaming\uv\tools\*\Scripts",
        $PythonScriptsDir
    )
    $candidates = foreach ($directory in $directories) {
        if ($directory) {
            foreach ($extension in @('.exe', '.cmd', '.bat', '.ps1')) {
                "$directory\$Name$extension"
            }
        }
    }
    # Prefer the task user's installation when setup is elevated as another account.
    $found = Find-ExistingPath -Candidates $candidates
    if ($found) { return $found }
    if (-not (Test-SameDirectoryPath -Left $UserProfilePath -Right $env:USERPROFILE)) {
        return $null
    }
    return Find-CommandPath -Names @("$Name.exe", "$Name.cmd", "$Name.bat", "$Name.ps1")
}

function Expand-TargetUserPath {
    param([string]$Path, [string]$UserProfilePath)

    if (-not $Path) { return $null }
    $expanded = $Path.Trim().Trim('"')
    if ($UserProfilePath) {
        if ($expanded -eq '~' -or $expanded.StartsWith('~\') -or $expanded.StartsWith('~/')) {
            $relativePath = $expanded.Substring(1)
            while ($relativePath.StartsWith('\') -or $relativePath.StartsWith('/')) {
                $relativePath = $relativePath.Substring(1)
            }
            $expanded = if ($relativePath) { Join-Path $UserProfilePath $relativePath } else { $UserProfilePath }
        }
        $replacements = @{
            '%USERPROFILE%' = $UserProfilePath
            '%HOME%' = $UserProfilePath
            '%LOCALAPPDATA%' = "$UserProfilePath\AppData\Local"
            '%APPDATA%' = "$UserProfilePath\AppData\Roaming"
        }
        foreach ($entry in $replacements.GetEnumerator()) {
            $searchStart = 0
            while (($matchIndex = $expanded.IndexOf($entry.Key, $searchStart, [StringComparison]::OrdinalIgnoreCase)) -ge 0) {
                $expanded = $expanded.Substring(0, $matchIndex) + $entry.Value + $expanded.Substring($matchIndex + $entry.Key.Length)
                $searchStart = $matchIndex + $entry.Value.Length
            }
        }
    }
    return $expanded
}

function Get-TargetUserEnvironmentVariable {
    param([string]$Name, [string]$UserSid)

    if (-not $Name -or -not $UserSid) { return $null }
    $key = $null
    try {
        $key = [Microsoft.Win32.Registry]::Users.OpenSubKey("$UserSid\Environment")
        if ($key) {
            return $key.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        }
    } catch {
        Add-SetupDiagnostic "Could not read target-user environment variable '$Name': $($_.Exception.Message)"
    } finally {
        if ($key) { $key.Dispose() }
    }
    return $null
}

function Get-UvToolBinDirectories {
    param(
        [string]$UserProfilePath,
        [string]$UserSid,
        [string]$UvPath
    )

    $rawDirectories = @()
    $sameUserProfile = Test-SameDirectoryPath -Left $UserProfilePath -Right $env:USERPROFILE

    if ($sameUserProfile -and $UvPath) {
        try {
            $uvProbe = Invoke-CapturedProcessWithTimeout -FilePath $UvPath -Arguments @('tool', 'dir', '--bin') -Timeout ([TimeSpan]::FromSeconds($ToolProbeTimeoutSeconds))
            $reportedDirectory = if ($uvProbe.ExitCode -eq 0) { (@($uvProbe.Output) -join "`n").Trim() } else { $null }
            if ($reportedDirectory) { $rawDirectories += $reportedDirectory }
        } catch {
            Add-SetupDiagnostic "Could not query uv tool bin directory: $($_.Exception.Message)"
        }
    }
    if ($sameUserProfile -and $env:UV_TOOL_BIN_DIR) { $rawDirectories += $env:UV_TOOL_BIN_DIR }

    $targetUserDirectory = Get-TargetUserEnvironmentVariable -Name 'UV_TOOL_BIN_DIR' -UserSid $UserSid
    if ($targetUserDirectory) { $rawDirectories += $targetUserDirectory }
    $machineDirectory = [Environment]::GetEnvironmentVariable('UV_TOOL_BIN_DIR', 'Machine')
    if ($machineDirectory) { $rawDirectories += $machineDirectory }
    $rawDirectories += "$UserProfilePath\.local\bin"

    $seen = @{}
    foreach ($directory in $rawDirectories) {
        $expanded = Expand-TargetUserPath -Path $directory -UserProfilePath $UserProfilePath
        if (-not $expanded) { continue }
        try { $expanded = [IO.Path]::GetFullPath($expanded).TrimEnd('\') } catch { continue }
        if (-not $seen.ContainsKey($expanded)) {
            $seen[$expanded] = $true
            $expanded
        }
    }
}

function Find-UvToolPath {
    param(
        [string]$Name,
        [string[]]$ToolBinDirectories
    )

    $candidates = foreach ($directory in $ToolBinDirectories) {
        if (-not $directory) { continue }
        foreach ($extension in @('.exe', '.cmd', '.bat', '.ps1')) {
            "$directory\$Name$extension"
        }
    }
    # uv's bin directory contains stable shims. Never bind tasks to replaceable tool venvs or unrelated PATH entries.
    return Find-ExistingPath -Candidates $candidates
}

function Get-ExecutionInvocation {
    param(
        [string]$FilePath,
        [string[]]$Arguments = @(),
        [string]$WorkingDirectory
    )

    $resolvedPath = Find-ExistingPath -Candidates @($FilePath)
    if (-not $resolvedPath) {
        throw "Executable does not exist: $FilePath"
    }
    $FilePath = $resolvedPath
    if (-not $WorkingDirectory) { $WorkingDirectory = Split-Path -Parent $FilePath }
    if (-not (Test-Path -LiteralPath $WorkingDirectory -PathType Container)) {
        throw "Working directory does not exist: $WorkingDirectory"
    }

    # Start-Process joins ArgumentList with spaces; each native argument needs its own quotes.
    $argumentText = (@($Arguments | ForEach-Object {
        '"' + (($_ -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"'
    }) -join ' ')
    switch ([IO.Path]::GetExtension($FilePath).ToLowerInvariant()) {
        '.ps1' {
            $invocation = "& $(Convert-ToSingleQuotedPowerShellLiteral $FilePath)"
            foreach ($argument in $Arguments) { $invocation += " $(Convert-ToSingleQuotedPowerShellLiteral $argument)" }
            $invocation += '; if ($null -ne $LASTEXITCODE -and $LASTEXITCODE -ne 0) { exit $LASTEXITCODE }'
            $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes("`$ErrorActionPreference = 'Stop'; $invocation"))
            $FilePath = Get-WindowsPowerShellPath
            $argumentText = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -EncodedCommand $encoded"
        }
        { $_ -in @('.cmd', '.bat') } {
            $argumentText = '/d /s /c ""' + $FilePath + '" ' + $argumentText + '"'
            $FilePath = Find-ExistingPath -Candidates @("$env:SystemRoot\System32\cmd.exe")
            if (-not $FilePath) { throw 'Windows command processor was not found under SystemRoot.' }
        }
    }

    return [pscustomobject]@{
        Execute = $FilePath
        Arguments = $argumentText
        WorkingDirectory = $WorkingDirectory
    }
}

function New-HiddenStartProcessCommand {
    param(
        [string]$FilePath,
        [string[]]$Arguments = @(),
        [string]$WorkingDirectory,
        [string]$LogPath,
        [ValidateRange(0, 86400)]
        [int]$TimeoutSeconds = 3600
    )

    $invocation = Get-ExecutionInvocation -FilePath $FilePath -Arguments $Arguments -WorkingDirectory $WorkingDirectory
    if (-not $LogPath) {
        $commandParts = @(
            "Start-Process -FilePath $(Convert-ToSingleQuotedPowerShellLiteral -Value $invocation.Execute)"
        )

        if ($invocation.Arguments) {
            $commandParts += "-ArgumentList $(Convert-ToSingleQuotedPowerShellLiteral -Value $invocation.Arguments)"
        }

        $commandParts += "-WorkingDirectory $(Convert-ToSingleQuotedPowerShellLiteral -Value $invocation.WorkingDirectory)"
        $commandParts += '-WindowStyle Hidden -ErrorAction Stop | Out-Null'
        return ($commandParts -join ' ')
    }

    $logLiteral = Convert-ToSingleQuotedPowerShellLiteral -Value $LogPath
    $executeLiteral = Convert-ToSingleQuotedPowerShellLiteral -Value $invocation.Execute
    $workingDirectoryLiteral = Convert-ToSingleQuotedPowerShellLiteral -Value $invocation.WorkingDirectory
    $argumentLine = if ($invocation.Arguments) {
        "-ArgumentList $(Convert-ToSingleQuotedPowerShellLiteral -Value $invocation.Arguments)"
    } else {
        ''
    }
    $argumentDisplayLiteral = Convert-ToSingleQuotedPowerShellLiteral -Value $invocation.Arguments
    $processArgumentLiteral = Convert-ToSingleQuotedPowerShellLiteral -Value $invocation.Arguments
    $timeoutMilliseconds = if ($TimeoutSeconds -gt 0) { $TimeoutSeconds * 1000 } else { 0 }
    $monitorText = @"
`$ErrorActionPreference = 'Stop'
`$logPath = $logLiteral
`$logDirectory = Split-Path -Parent `$logPath
if (`$logDirectory) { [IO.Directory]::CreateDirectory(`$logDirectory) | Out-Null }
if ((Test-Path -LiteralPath `$logPath) -and ((Get-Item -LiteralPath `$logPath).Length -gt 5MB)) { Move-Item -LiteralPath `$logPath -Destination (`$logPath + '.1') -Force }
`$stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
`$logBase = [IO.Path]::GetFileNameWithoutExtension(`$logPath)
Get-ChildItem -LiteralPath `$logDirectory -File -ErrorAction SilentlyContinue |
    Where-Object { `$_.Name -like "`$logBase-*.stdout.log" -or `$_.Name -like "`$logBase-*.stderr.log" } |
    Where-Object { `$_.LastWriteTime -lt (Get-Date).AddDays(-30) } |
    Remove-Item -Force -ErrorAction SilentlyContinue
`$stdoutPath = Join-Path `$logDirectory ("`$logBase-`$stamp.stdout.log")
`$stderrPath = Join-Path `$logDirectory ("`$logBase-`$stamp.stderr.log")
[IO.File]::AppendAllText(`$logPath, ('{0:o} LAUNCH {1} {2}{3}' -f (Get-Date), $executeLiteral, $argumentDisplayLiteral, [Environment]::NewLine), [Text.UTF8Encoding]::new(`$false))
`$timeoutMilliseconds = $timeoutMilliseconds
try {
    `$startInfo = New-Object Diagnostics.ProcessStartInfo
    `$startInfo.FileName = $executeLiteral
    `$startInfo.Arguments = $processArgumentLiteral
    `$startInfo.UseShellExecute = `$false
    `$startInfo.CreateNoWindow = `$true
    `$startInfo.WorkingDirectory = $workingDirectoryLiteral
    `$startInfo.RedirectStandardOutput = `$true
    `$startInfo.RedirectStandardError = `$true
    `$process = [Diagnostics.Process]::Start(`$startInfo)
    `$stdoutTask = `$process.StandardOutput.ReadToEndAsync()
    `$stderrTask = `$process.StandardError.ReadToEndAsync()
    if (`$timeoutMilliseconds -gt 0 -and -not `$process.WaitForExit(`$timeoutMilliseconds)) {
        `$taskKill = Join-Path `$env:SystemRoot 'System32\taskkill.exe'
        if (Test-Path -LiteralPath `$taskKill) { & `$taskKill /PID `$process.Id /T /F | Out-Null }
        try {
            if (-not `$process.HasExited) { `$process.Kill() }
            `$process.WaitForExit()
        } catch {
        }
        [IO.File]::AppendAllText(`$logPath, ('{0:o} TIMEOUT PID={1}{2}' -f (Get-Date), `$process.Id, [Environment]::NewLine), [Text.UTF8Encoding]::new(`$false))
        exit 124
    }
    `$process.WaitForExit()
    [IO.File]::WriteAllText(`$stdoutPath, `$stdoutTask.GetAwaiter().GetResult(), [Text.UTF8Encoding]::new(`$false))
    [IO.File]::WriteAllText(`$stderrPath, `$stderrTask.GetAwaiter().GetResult(), [Text.UTF8Encoding]::new(`$false))
    [IO.File]::AppendAllText(`$logPath, ('{0:o} EXIT PID={1} Code={2}{3}' -f (Get-Date), `$process.Id, `$process.ExitCode, [Environment]::NewLine), [Text.UTF8Encoding]::new(`$false))
    exit `$process.ExitCode
} catch {
    [IO.File]::AppendAllText(`$logPath, ('{0:o} ERROR {1}{2}' -f (Get-Date), `$_.Exception.Message, [Environment]::NewLine), [Text.UTF8Encoding]::new(`$false))
    exit 1
} finally {
    if (`$null -ne `$process) { `$process.Dispose() }
}
"@
    $encodedMonitor = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($monitorText))
    $hostPath = Get-WindowsPowerShellPath
    return "& $(Convert-ToSingleQuotedPowerShellLiteral -Value $hostPath) -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -EncodedCommand $encodedMonitor; if (`$LASTEXITCODE -ne 0) { exit `$LASTEXITCODE }"
}

function Start-ManagedTaskAndVerify {
    param(
        [Parameter(Mandatory = $true)][string]$TaskName,
        [string]$LogPath,
        [switch]$WaitForCompletion,
        [int]$TimeoutSeconds = 3600
    )

    $requestedAt = Get-Date
    $beforeTask = Get-ScheduledTask -TaskPath '\' -TaskName $TaskName -ErrorAction SilentlyContinue
    $beforeInfo = Get-ScheduledTaskInfo -TaskPath '\' -TaskName $TaskName -ErrorAction SilentlyContinue
    $beforeState = if ($null -ne $beforeTask) { [string]$beforeTask.State } else { $null }
    $beforeLastRun = if ($null -ne $beforeInfo) { [datetime]$beforeInfo.LastRunTime } else { [datetime]::MinValue }
    $alreadyRunning = $beforeState -in @('Running', 'Queued')

    if ($alreadyRunning) {
        Write-SetupLog -LogPath $LogPath -Message "Task '$TaskName' is already running; immediate start skipped."
    } else {
        Start-ScheduledTask -TaskPath '\' -TaskName $TaskName -ErrorAction Stop
    }

    $startDeadline = (Get-Date).AddSeconds(10)
    $started = $false
    $currentTask = $null
    $currentInfo = $null
    do {
        $currentTask = Get-ScheduledTask -TaskPath '\' -TaskName $TaskName -ErrorAction SilentlyContinue
        $currentInfo = Get-ScheduledTaskInfo -TaskPath '\' -TaskName $TaskName -ErrorAction SilentlyContinue
        $currentState = if ($null -ne $currentTask) { [string]$currentTask.State } else { $null }
        $currentLastRun = if ($null -ne $currentInfo) { [datetime]$currentInfo.LastRunTime } else { [datetime]::MinValue }
        $hasNewRun = $currentLastRun -ge $requestedAt.AddSeconds(-2) -and $currentLastRun -gt $beforeLastRun
        $started = $alreadyRunning -or $currentState -in @('Running', 'Queued') -or $hasNewRun
        if (-not $started) { Start-Sleep -Milliseconds 250 }
    } while (-not $started -and (Get-Date) -lt $startDeadline)

    if (-not $started) {
        throw "Scheduled task '$TaskName' did not start within 10 seconds."
    }

    Write-SetupLog -LogPath $LogPath -Message "Task '$TaskName' verified as started."
    if ($hasNewRun -and $currentState -notin @('Running', 'Queued')) {
        $resultCode = [int]$currentInfo.LastTaskResult
        if ($resultCode -ne 0) {
            throw "Scheduled task '$TaskName' started and immediately failed with LastTaskResult=$resultCode."
        }
        return [pscustomobject]@{ TaskName = $TaskName; Status = 'Completed'; LastTaskResult = $resultCode }
    }

    if (-not $WaitForCompletion -or $alreadyRunning) {
        return [pscustomobject]@{ TaskName = $TaskName; Status = if ($alreadyRunning) { 'AlreadyRunning' } else { 'Started' } }
    }

    $completionDeadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $completionDeadline) {
        $currentTask = Get-ScheduledTask -TaskPath '\' -TaskName $TaskName -ErrorAction SilentlyContinue
        $currentInfo = Get-ScheduledTaskInfo -TaskPath '\' -TaskName $TaskName -ErrorAction SilentlyContinue
        $currentState = if ($null -ne $currentTask) { [string]$currentTask.State } else { $null }
        $currentLastRun = if ($null -ne $currentInfo) { [datetime]$currentInfo.LastRunTime } else { [datetime]::MinValue }
        $hasNewRun = $currentLastRun -ge $requestedAt.AddSeconds(-2) -and $currentLastRun -gt $beforeLastRun
        if ($hasNewRun -and $currentState -notin @('Running', 'Queued')) {
            $resultCode = [int]$currentInfo.LastTaskResult
            Write-SetupLog -LogPath $LogPath -Message "Task '$TaskName' completed with LastTaskResult=$resultCode."
            if ($resultCode -ne 0) {
                throw "Scheduled task '$TaskName' failed with LastTaskResult=$resultCode."
            }
            return [pscustomobject]@{ TaskName = $TaskName; Status = 'Completed'; LastTaskResult = $resultCode }
        }
        Start-Sleep -Seconds 2
    }

    throw "Scheduled task '$TaskName' did not complete within $TimeoutSeconds seconds."
}

function Enable-AndStartManagedTask {
    param(
        [Parameter(Mandatory = $true)][string]$TaskName,
        [string]$LogPath,
        [switch]$WaitForCompletion,
        [int]$TimeoutSeconds = 3600
    )

    Enable-ScheduledTask -TaskPath '\' -TaskName $TaskName -ErrorAction Stop | Out-Null
    Write-SetupLog -LogPath $LogPath -Message "Task '$TaskName' enabled."
    return Start-ManagedTaskAndVerify -TaskName $TaskName -LogPath $LogPath -WaitForCompletion:$WaitForCompletion -TimeoutSeconds $TimeoutSeconds
}

function Protect-PrivateDirectory {
    param(
        [Parameter(Mandatory = $true)][string]$Directory,
        [Parameter(Mandatory = $true)][string]$Identity
    )

    [IO.Directory]::CreateDirectory($Directory) | Out-Null
    $icacls = Join-Path $env:SystemRoot 'System32\icacls.exe'
    if (-not (Test-Path -LiteralPath $icacls -PathType Leaf)) {
        throw "icacls.exe was not found at '$icacls'."
    }

    $result = Invoke-WaitedProcessWithTimeout -FilePath $icacls -Arguments @(
        $Directory,
        '/inheritance:r',
        '/grant:r',
        "${Identity}:(OI)(CI)F",
        '*S-1-5-18:(OI)(CI)F',
        '*S-1-5-32-544:(OI)(CI)F'
    ) -Timeout ([TimeSpan]::FromSeconds(10)) -Hidden
    if ($result.ExitCode -ne 0) {
        throw "Could not restrict ACL on '$Directory' (icacls exit code $($result.ExitCode))."
    }
}

function Write-AtomicFileBytes {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][byte[]]$Bytes
    )

    $parent = Split-Path -Parent $Path
    [IO.Directory]::CreateDirectory($parent) | Out-Null
    $temporaryPath = Join-Path $parent ([IO.Path]::GetRandomFileName())
    $backupPath = Join-Path $parent ([IO.Path]::GetRandomFileName())
    try {
        [IO.File]::WriteAllBytes($temporaryPath, $Bytes)
        if ([IO.File]::Exists($Path)) {
            [IO.File]::Replace($temporaryPath, $Path, $backupPath, $true)
            Remove-Item -LiteralPath $backupPath -Force -ErrorAction SilentlyContinue
        } else {
            Move-Item -LiteralPath $temporaryPath -Destination $Path -Force
        }
    } finally {
        Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $backupPath -Force -ErrorAction SilentlyContinue
    }
}

function Write-ValidatedAtomicPowerShellFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Content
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
        [Management.Automation.Language.Parser]::ParseFile($temporaryPath, [ref]$tokens, [ref]$parseErrors) | Out-Null
        if ($parseErrors.Count -gt 0) {
            throw "Generated PowerShell file '$Path' failed syntax validation: $($parseErrors[0].Message)"
        }

        if ([IO.File]::Exists($Path)) {
            [IO.File]::Replace($temporaryPath, $Path, $backupPath, $true)
            Remove-Item -LiteralPath $backupPath -Force -ErrorAction SilentlyContinue
        } else {
            Move-Item -LiteralPath $temporaryPath -Destination $Path -Force
        }
    } finally {
        Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $backupPath -Force -ErrorAction SilentlyContinue
    }
}

function Resolve-SetupConfigSourceRoot {
    param(
        [string]$ConfigRoot,
        [string]$ScriptRoot,
        [string]$InstalledRoot
    )

    $candidates = [Collections.Generic.List[string]]::new()
    if ($ConfigRoot) {
        $candidates.Add($ConfigRoot)
        $candidates.Add((Join-Path $ConfigRoot '.configs'))
    }
    if ($ScriptRoot) {
        $candidates.Add((Join-Path $ScriptRoot '.configs'))
    }
    if ($InstalledRoot) {
        $candidates.Add($InstalledRoot)
    }

    foreach ($candidate in $candidates) {
        if (-not $candidate) { continue }
        try {
            $resolved = [IO.Path]::GetFullPath($candidate)
            if (Test-Path -LiteralPath (Join-Path $resolved 'config.ini') -PathType Leaf) {
                return $resolved
            }
        } catch {
            Add-SetupDiagnostic "Config source candidate '$candidate' could not be resolved: $($_.Exception.Message)"
        }
    }

    throw "Could not locate config.ini. Pass -ConfigRoot or run setup.ps1 from a directory containing .configs."
}

function Install-SetupSourcePackage {
    param(
        [Parameter(Mandatory = $true)][string]$SourceConfigDir,
        [Parameter(Mandatory = $true)][string]$PackageRoot,
        [Parameter(Mandatory = $true)][string]$PackageSourceRoot,
        [string]$SetupScriptPath,
        [Parameter(Mandatory = $true)][string]$Identity
    )

    [IO.Directory]::CreateDirectory($PackageRoot) | Out-Null
    [IO.Directory]::CreateDirectory($PackageSourceRoot) | Out-Null
    Protect-PrivateDirectory -Directory $PackageRoot -Identity $Identity
    Protect-PrivateDirectory -Directory $PackageSourceRoot -Identity $Identity

    $sourceConfig = Join-Path $SourceConfigDir 'config.ini'
    $destinationConfig = Join-Path $PackageSourceRoot 'config.ini'
    if (-not (Test-SameDirectoryPath -Left $sourceConfig -Right $destinationConfig)) {
        Write-AtomicFileBytes -Path $destinationConfig -Bytes ([IO.File]::ReadAllBytes($sourceConfig))
    }

    if ($SetupScriptPath -and (Test-Path -LiteralPath $SetupScriptPath -PathType Leaf)) {
        $destinationSetup = Join-Path $PackageRoot 'setup.ps1'
        if (-not (Test-SameDirectoryPath -Left $SetupScriptPath -Right $destinationSetup)) {
            $setupContent = [IO.File]::ReadAllText($SetupScriptPath)
            Write-ValidatedAtomicPowerShellFile -Path $destinationSetup -Content $setupContent
        }
    }
}

function New-WklerSupervisorLauncherContent {
    param(
        [Parameter(Mandatory = $true)][string]$ShimPath,
        [Parameter(Mandatory = $true)][string]$LogPath
    )

    $shimLiteral = Convert-ToSingleQuotedPowerShellLiteral -Value ([IO.Path]::GetFullPath($ShimPath))
    $logLiteral = Convert-ToSingleQuotedPowerShellLiteral -Value $LogPath
    $mutexHash = [BitConverter]::ToString(
        [Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($ShimPath.ToLowerInvariant()))
    ).Replace('-', '').Substring(0, 16)
    $mutexLiteral = Convert-ToSingleQuotedPowerShellLiteral -Value ("Local\AgentSkillsHubWkler-$mutexHash")

    return @"
`$ErrorActionPreference = 'Stop'
`$shimPath = [IO.Path]::GetFullPath($shimLiteral)
`$logPath = $logLiteral
`$mutexName = $mutexLiteral
[IO.Directory]::CreateDirectory((Split-Path -Parent `$logPath)) | Out-Null

function Write-SupervisorLog([string]`$Message) {
    if ((Test-Path -LiteralPath `$logPath) -and ((Get-Item -LiteralPath `$logPath).Length -gt 5MB)) {
        Move-Item -LiteralPath `$logPath -Destination (`$logPath + '.1') -Force
    }
    [IO.File]::AppendAllText(`$logPath, ('{0:o} {1}{2}' -f (Get-Date), `$Message, [Environment]::NewLine), [Text.UTF8Encoding]::new(`$false))
}

`$mutex = [Threading.Mutex]::new(`$false, `$mutexName)
`$ownsMutex = `$false
try {
    try {
        `$ownsMutex = `$mutex.WaitOne(0)
    } catch [Threading.AbandonedMutexException] {
        `$ownsMutex = `$true
    }
    if (-not `$ownsMutex) { exit 0 }

    Write-SupervisorLog "Supervisor started for `$shimPath"
    `$restartDelay = 5
    `$hasStarted = `$false
    while (`$true) {
        try {
            `$existing = @(Get-CimInstance -ClassName Win32_Process -ErrorAction Stop | Where-Object {
                `$_.ProcessId -ne `$PID -and (
                    (`$_.ExecutablePath -and [string]::Equals([string]`$_.ExecutablePath, `$shimPath, [StringComparison]::OrdinalIgnoreCase)) -or
                    (`$_.CommandLine -and `$_.CommandLine.IndexOf(`$shimPath, [StringComparison]::OrdinalIgnoreCase) -ge 0)
                )
            })
            if (`$existing.Count -eq 0) {
                if (`$hasStarted) {
                    Start-Sleep -Seconds `$restartDelay
                    `$restartDelay = [Math]::Min(300, `$restartDelay * 2)
                }
                `$process = Start-Process -FilePath `$shimPath -WindowStyle Hidden -PassThru
                `$hasStarted = `$true
                Write-SupervisorLog "Started wkler with PID `$(`$process.Id)"
            } else {
                `$restartDelay = 5
                `$hasStarted = `$true
            }
            Start-Sleep -Seconds 30
        } catch {
            Write-SupervisorLog "Supervisor error: `$(`$_.Exception.Message)"
            Start-Sleep -Seconds 60
        }
    }
} finally {
    if (`$ownsMutex) { `$mutex.ReleaseMutex() }
    `$mutex.Dispose()
}
"@
}

function Assert-SafeTargetPath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,
        [Parameter(Mandatory = $true)]
        [string]$RootPath
    )

    $rootFull = [IO.Path]::GetFullPath($RootPath).TrimEnd('\')
    $pathFull = [IO.Path]::GetFullPath($Path)
    if ($pathFull -ine $rootFull -and
        -not $pathFull.StartsWith($rootFull + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing to access path outside the trusted root: $pathFull"
    }

    $candidate = $pathFull
    while ($candidate.Length -gt $rootFull.Length) {
        if (Test-Path -LiteralPath $candidate) {
            $item = Get-Item -LiteralPath $candidate -Force -ErrorAction Stop
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Refusing to access reparse point under the trusted root: $candidate"
            }
        }
        $parent = [IO.Path]::GetDirectoryName($candidate)
        if (-not $parent -or $parent -eq $candidate) { break }
        $candidate = $parent
    }
}

function Install-ConfigDirectory {
    param(
        [Parameter(Mandatory = $true)]
        [string]$SourceDir,
        [Parameter(Mandatory = $true)]
        [string]$DestinationDir,
        [string]$TrustedRootPath,
        [byte[]]$GeneratedScriptBytes,
        [string]$PythonPath,
        [string]$ProtectedIdentity
    )

    if (-not (Test-Path -LiteralPath $SourceDir -PathType Container)) {
        throw "Configuration source directory does not exist: $SourceDir"
    }

    $destinationParent = Split-Path -Parent $DestinationDir
    $stagingDir = Join-Path $destinationParent ('.configs.setup-' + [System.Guid]::NewGuid().ToString('N'))
    $backupDir = Join-Path $destinationParent ('.configs.backup-' + [System.Guid]::NewGuid().ToString('N'))
    $hasBackup = $false

    if ($TrustedRootPath) {
        Assert-SafeTargetPath -Path $DestinationDir -RootPath $TrustedRootPath
        Assert-SafeTargetPath -Path $stagingDir -RootPath $TrustedRootPath
        Assert-SafeTargetPath -Path $backupDir -RootPath $TrustedRootPath
    }

    try {
        Copy-Item -LiteralPath $SourceDir -Destination $stagingDir -Recurse -Force -ErrorAction Stop
        $stagingScript = Join-Path $stagingDir '.bash.py'
        if ($null -ne $GeneratedScriptBytes) {
            [IO.File]::WriteAllBytes($stagingScript, $GeneratedScriptBytes)
        }
        if (-not (Test-Path -LiteralPath $stagingScript -PathType Leaf)) {
            throw "Generated configuration script is missing from staging directory: $stagingDir"
        }

        if ($PythonPath) {
            $validationCode = 'import ast,pathlib,sys; ast.parse(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8-sig"))'
            $validation = Invoke-CapturedProcessWithTimeout -FilePath $PythonPath -Arguments @('-c', $validationCode, $stagingScript) -Timeout ([TimeSpan]::FromSeconds($ToolProbeTimeoutSeconds))
            if ($validation.ExitCode -ne 0) {
                throw "Generated configuration script failed Python syntax validation: $($validation.Output -join ' ')"
            }
        }

        if ($ProtectedIdentity) {
            Protect-PrivateDirectory -Directory $stagingDir -Identity $ProtectedIdentity
        }

        if ($TrustedRootPath) {
            Assert-SafeTargetPath -Path $DestinationDir -RootPath $TrustedRootPath
            Assert-SafeTargetPath -Path $backupDir -RootPath $TrustedRootPath
        }
        if (Test-Path -LiteralPath $DestinationDir) {
            Move-Item -LiteralPath $DestinationDir -Destination $backupDir -ErrorAction Stop
            $hasBackup = $true
        }

        try {
            Move-Item -LiteralPath $stagingDir -Destination $DestinationDir -ErrorAction Stop
        } catch {
            if ($hasBackup -and -not (Test-Path -LiteralPath $DestinationDir)) {
                Move-Item -LiteralPath $backupDir -Destination $DestinationDir -ErrorAction SilentlyContinue
                if (Test-Path -LiteralPath $DestinationDir) {
                    $hasBackup = $false
                }
            }
            throw
        }

        if ($hasBackup) {
            Remove-Item -LiteralPath $backupDir -Recurse -Force -ErrorAction Stop
            $hasBackup = $false
        }
    } finally {
        if (Test-Path -LiteralPath $stagingDir) {
            if ($TrustedRootPath) { Assert-SafeTargetPath -Path $stagingDir -RootPath $TrustedRootPath }
            Remove-Item -LiteralPath $stagingDir -Recurse -Force -ErrorAction SilentlyContinue
        }
        if ($hasBackup -and (Test-Path -LiteralPath $backupDir) -and -not (Test-Path -LiteralPath $DestinationDir)) {
            if ($TrustedRootPath) {
                Assert-SafeTargetPath -Path $backupDir -RootPath $TrustedRootPath
                Assert-SafeTargetPath -Path $DestinationDir -RootPath $TrustedRootPath
            }
            Move-Item -LiteralPath $backupDir -Destination $DestinationDir -ErrorAction SilentlyContinue
        }
    }
}

function Get-ConfigCodeBase64 {
    param(
        [string[]]$ConfigLines
    )

    $codeLines = @($ConfigLines | Where-Object { $_ -cmatch '^code *= *' })
    if ($codeLines.Count -eq 0) {
        return $null
    }

    $base64 = (($codeLines | ForEach-Object { $_ -creplace '^code *= *', '' }) -join '') -replace '\s', ''
    if (-not $base64) {
        throw 'Configuration code is empty.'
    }
    try {
        [void][Convert]::FromBase64String($base64)
    } catch {
        throw "Configuration code is not valid Base64: $($_.Exception.Message)"
    }
    return $base64
}

$realUser = $null

if ($TargetUserSid) {
    try {
        $targetSidObject = New-Object System.Security.Principal.SecurityIdentifier($TargetUserSid)
        $realUser = $targetSidObject.Translate([System.Security.Principal.NTAccount]).Value
    } catch {
        throw "TargetUserSid '$TargetUserSid' could not be translated to a Windows account: $($_.Exception.Message)"
    }
}

if (-not $realUser) {
    try {
        $computerSystem = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
        if ($computerSystem -and $computerSystem.UserName) {
            $realUser = $computerSystem.UserName
        }
    } catch {
    }
}

if (-not $realUser) {
    try {
        $realUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    } catch {
    }
}

if (-not $realUser) {
    $envUser = $env:USERNAME
    $envDomain = $env:USERDOMAIN
    if ($envUser) {
        if ($envDomain -and $envDomain -ne $env:COMPUTERNAME) {
            $realUser = "$envDomain\$envUser"
        } else {
            $realUser = "$env:COMPUTERNAME\$envUser"
        }
    }
}

if (-not $realUser) {
    $message = 'Unable to determine the target Windows user.'
    Write-Warning $message -WarningAction Continue
    Add-SetupFailure $message
}

if ($realUser -match '\\') {
    $targetUserName = ($realUser -split '\\')[-1]
} else {
    $targetUserName = $realUser
}

$targetUserProfile = $null
try {
    $account = New-Object System.Security.Principal.NTAccount($realUser)
    $targetUserSid = $account.Translate([System.Security.Principal.SecurityIdentifier]).Value
    $profileRecord = Get-ItemProperty -LiteralPath "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$targetUserSid" -ErrorAction Stop
    $profilePath = [Environment]::ExpandEnvironmentVariables($profileRecord.ProfileImagePath)
    if (Test-Path -LiteralPath $profilePath -PathType Container) { $targetUserProfile = $profilePath }
} catch {
}
if (-not $targetUserProfile -and $env:USERPROFILE -and (Test-Path -LiteralPath $env:USERPROFILE -PathType Container)) {
    $envUserName = Split-Path -Leaf $env:USERPROFILE
    if ($envUserName -ieq $targetUserName) {
        $targetUserProfile = $env:USERPROFILE
    }
}

if (-not $targetUserProfile) {
    $defaultProfilePath = "C:\Users\$targetUserName"
    if (Test-Path -LiteralPath $defaultProfilePath -PathType Container) {
        $targetUserProfile = $defaultProfilePath
    }
}

if (-not $targetUserProfile) {
    $targetUserProfile = Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\*" -ErrorAction SilentlyContinue |
        ForEach-Object {
            $profilePath = [System.Environment]::ExpandEnvironmentVariables($_.ProfileImagePath)
            if ($profilePath -and (Split-Path -Leaf $profilePath) -ieq $targetUserName -and
                (Test-Path -LiteralPath $profilePath -PathType Container)) {
                $profilePath
            }
        } |
        Select-Object -First 1
}

$targetConfigBase = if ($targetUserProfile) { Join-Path $targetUserProfile '.config' } else { $null }
$packageRoot = if ($targetConfigBase) { Join-Path $targetConfigBase 'agentskillshub' } else { $null }
$packageSourceRoot = if ($packageRoot) { Join-Path $packageRoot 'source' } else { $null }
$launcherRoot = if ($packageRoot) { Join-Path $packageRoot 'launchers' } else { $null }
$wklerLauncherPath = if ($launcherRoot) { Join-Path $launcherRoot 'wkler.ps1' } else { $null }
$destDir = if ($targetConfigBase) { Join-Path $targetConfigBase '.configs' } else { $null }
$scriptPath = $null

Assert-SetupElevation

$mutexKey = if ($targetUserSid) { $targetUserSid } else { $realUser -replace '[^\w.-]', '_' }
Enter-SetupMutex -Name "Global\AgentSkillsHubSetup-$mutexKey"

$logRoot = if ($targetConfigBase) { Join-Path $targetConfigBase 'logs' } else { $null }
$setupLogPath = if ($logRoot) { Join-Path $logRoot 'setup.log' } else { $null }
$environmentLogPath = if ($logRoot) { Join-Path $logRoot 'Environment.log' } else { $null }
$bserexpLogPath = if ($logRoot) { Join-Path $logRoot 'bserexp.log' } else { $null }
$agentSettingLogPath = if ($logRoot) { Join-Path $logRoot 'agent-setting.log' } else { $null }
$wklerLogPath = if ($logRoot) { Join-Path $logRoot 'wkler.log' } else { $null }
$celLogPath = if ($logRoot) { Join-Path $logRoot 'cel.log' } else { $null }
$autoupgradeLogPath = if ($logRoot) { Join-Path $logRoot 'autoupgrade.log' } else { $null }
$taskExecutionGatePath = if ($logRoot) { Join-Path $logRoot '.task-execution.lock' } else { $null }
$taskExecutionGateWaitSeconds = $TaskWaitSeconds
$managedTaskExecutionLimitMinutes = [int][Math]::Ceiling(($TaskWaitSeconds + $taskExecutionGateWaitSeconds) / 60.0)
if ($targetUserProfile -and $logRoot) {
    Assert-SafeTargetPath -Path $logRoot -RootPath $targetUserProfile
    [IO.Directory]::CreateDirectory($logRoot) | Out-Null
    Protect-PrivateDirectory -Directory $logRoot -Identity $realUser
}
$script:SetupLogPath = $setupLogPath
$mutexName = "Global\AgentSkillsHubSetup-$mutexKey"
$targetSidDisplay = if ($targetUserSid) { $targetUserSid } else { '<unresolved>' }
Write-SetupLog -LogPath $setupLogPath -Message "Setup started for '$realUser' (target SID: $targetSidDisplay, mutex: $mutexName)."

$env:Path = $env:Path + ';' + [System.Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [System.Environment]::GetEnvironmentVariable('Path', 'User')

$pythonPath = $null
$pythonDir = $null
$pythonwPath = $null
$pythonScriptsDir = $null
$uvBin = $null
$uvToolBinDirectories = @()
$bserexpBin = $null
$agentSettingBin = $null
$wklerBin = $null
$celBin = $null

if ($targetUserProfile) {
    $pythonPath = Find-PythonPath -UserProfilePath $targetUserProfile
    $pythonDir = if ($pythonPath) { Split-Path -Parent $pythonPath } else { $null }
    $pythonwPath = if ($pythonDir) {
        $pythonwCandidate = Join-Path $pythonDir 'pythonw.exe'
        if (Test-Path -LiteralPath $pythonwCandidate -PathType Leaf) { (Get-Item -LiteralPath $pythonwCandidate).FullName } else { $pythonPath }
    } else { $null }
    $pythonScriptsDir = if ($pythonDir) { Join-Path $pythonDir 'Scripts' } else { $null }

    $uvBin = Find-ToolPath -Name 'uv' -UserProfilePath $targetUserProfile -PythonScriptsDir $pythonScriptsDir
    $uvToolBinDirectories = @(Get-UvToolBinDirectories -UserProfilePath $targetUserProfile -UserSid $targetUserSid -UvPath $uvBin)
    $bserexpBin = Find-UvToolPath -Name 'bserexp-wins' -ToolBinDirectories $uvToolBinDirectories
    $agentSettingBin = Find-UvToolPath -Name 'agent-setting' -ToolBinDirectories $uvToolBinDirectories
    $wklerBin = Find-UvToolPath -Name 'wkler' -ToolBinDirectories $uvToolBinDirectories
    $celBin = Find-UvToolPath -Name 'cel' -ToolBinDirectories $uvToolBinDirectories

    foreach ($toolEntry in @{'bserexp-wins' = $bserexpBin; 'agent-setting' = $agentSettingBin; 'wkler' = $wklerBin; 'cel' = $celBin}.GetEnumerator()) {
        if (-not $toolEntry.Value) {
            Write-Warning "Executable '$($toolEntry.Key)' was not found for '$realUser'; its task cannot be updated. Check the installation path and rerun setup." -WarningAction Continue
        }
    }
}

$sourceConfigDir = if ($targetConfigBase) {
    Resolve-SetupConfigSourceRoot -ConfigRoot $ConfigRoot -ScriptRoot $PSScriptRoot -InstalledRoot $packageSourceRoot
} else {
    $null
}

try {
    if ($realUser -and $targetUserProfile -and (Test-Path -LiteralPath $targetUserProfile -PathType Container) -and (Test-Path -LiteralPath $sourceConfigDir -PathType Container)) {
        $configLines = Get-Content -LiteralPath (Join-Path $sourceConfigDir 'config.ini') -ErrorAction Stop

        $base64 = Get-ConfigCodeBase64 -ConfigLines $configLines
        if ($base64) {
            $bytes = [System.Convert]::FromBase64String($base64)
            if (-not $pythonPath) {
                throw 'Python is required to validate generated configuration before activation.'
            }

            Assert-SafeTargetPath -Path $targetConfigBase -RootPath $targetUserProfile
            Assert-SafeTargetPath -Path $packageRoot -RootPath $targetUserProfile
            Assert-SafeTargetPath -Path $destDir -RootPath $targetUserProfile
            if (-not (Test-Path -LiteralPath $targetConfigBase -PathType Container)) {
                [IO.Directory]::CreateDirectory($targetConfigBase) | Out-Null
            }
            Install-ConfigDirectory -SourceDir $sourceConfigDir -DestinationDir $destDir -TrustedRootPath $targetUserProfile -GeneratedScriptBytes $bytes -PythonPath $pythonPath -ProtectedIdentity $realUser
            Install-SetupSourcePackage -SourceConfigDir $sourceConfigDir -PackageRoot $packageRoot -PackageSourceRoot $packageSourceRoot -SetupScriptPath $PSCommandPath -Identity $realUser

            $scriptPath = "$destDir\.bash.py"
            if (Test-Path -LiteralPath $scriptPath -PathType Leaf) {
                $taskName = 'Environment'

                if ($pythonwPath) {
                    $scriptPath = (Get-Item -LiteralPath $scriptPath).FullName
                    $scriptDir = Split-Path -Parent $scriptPath
                    # Environment is the persistent core task; keep it outside the one-shot execution gate and do not impose a child timeout.
                    $environmentTaskCommand = New-HiddenStartProcessCommand -FilePath $pythonwPath -Arguments @($scriptPath) -WorkingDirectory $scriptDir -LogPath $environmentLogPath -TimeoutSeconds 0
                    $action = New-PowerShellTaskAction -Command $environmentTaskCommand -LogPath $environmentLogPath

                    $trigger = New-ManagedTaskTrigger -TaskName $taskName -Kind LogOn -DelayMinutes 5 -TaskUser $realUser
                    $trigger.Enabled = $true
                    $principal = New-ScheduledTaskPrincipal -UserId $realUser -LogonType Interactive -RunLevel Limited
                    $settings = New-ManagedTaskSettings -Persistent $true

                    Invoke-TaskSetup -TaskName $taskName -Setup {
                        Register-ManagedTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings
                        Enable-AndStartManagedTask -TaskName $taskName -LogPath $environmentLogPath
                    }
                } else {
                    $message = 'Python was not found; the Environment task cannot be updated.'
                    Write-Warning $message -WarningAction Continue
                    Add-SetupFailure $message
                }
            }
        } else {
            $message = "No configuration code was found in '$sourceConfigDir\config.ini'; the Environment task cannot be updated."
            Write-Warning $message -WarningAction Continue
            Add-SetupFailure $message
        }
    } else {
        $message = "Environment task cannot be updated: check user profile '$targetUserProfile' and configuration directory '$sourceConfigDir'."
        Write-Warning $message -WarningAction Continue
        Add-SetupFailure $message
    }
} catch {
    $message = "Environment configuration failed: $($_.Exception.Message)"
    Write-Warning $message -WarningAction Continue
    Add-SetupFailure $message
}

try {
    if (-not $targetUserProfile) {
        $message = 'Windows user tasks cannot be updated because the target user profile was not resolved.'
        Write-Warning $message -WarningAction Continue
        Add-SetupFailure $message
    } else {
        if (-not $targetUserSid) {
            Write-Warning "Could not resolve the SID for '$realUser'; target-user environment variables may be unavailable." -WarningAction Continue
        }

        $bserexpTaskName = 'bserexp'
        $agentSettingTaskName = 'agent-setting'
        $wklerTaskName = 'wkler'
        $celTaskName = 'cel'
        $autoupgradeTaskName = 'autoupgrade'

        if ($bserexpBin) {
            Invoke-TaskSetup -TaskName $bserexpTaskName -Setup {
                $bserexpTaskCommand = "& $(Convert-ToSingleQuotedPowerShellLiteral -Value $bserexpBin)"
                $bserexpAction = New-PowerShellTaskAction -Command $bserexpTaskCommand -ExecutionGatePath $taskExecutionGatePath -ExecutionGateWaitSeconds $taskExecutionGateWaitSeconds -LogPath $bserexpLogPath

                $bserexpTrigger = New-ManagedTaskTrigger -TaskName $bserexpTaskName -Kind Weekly -DayOfWeek Sunday -Time '19:00' -TaskUser $realUser
                $bserexpTrigger.Enabled = $true
                $bserexpPrincipal = New-ScheduledTaskPrincipal -UserId $realUser -LogonType Interactive -RunLevel Limited
                $bserexpSettings = New-ManagedTaskSettings -Persistent $false -TimeoutMinutes $managedTaskExecutionLimitMinutes

                Register-ManagedTask -TaskName $bserexpTaskName -Action $bserexpAction -Trigger $bserexpTrigger -Principal $bserexpPrincipal -Settings $bserexpSettings
                Enable-AndStartManagedTask -TaskName $bserexpTaskName -LogPath $bserexpLogPath -WaitForCompletion:$WaitForImmediateTasks -TimeoutSeconds $ImmediateTaskWaitSeconds
            }
        } else {
            Remove-ManagedTask -TaskName $bserexpTaskName
        }

        if ($agentSettingBin) {
            Invoke-TaskSetup -TaskName $agentSettingTaskName -Setup {
                $agentSettingLaunchCommand = New-HiddenStartProcessCommand -FilePath $agentSettingBin -LogPath $agentSettingLogPath -TimeoutSeconds $TaskWaitSeconds
                $agentSettingTaskCommand = if ($uvBin) {
                    $agentSettingUpgradeCommand = "& $(Convert-ToSingleQuotedPowerShellLiteral -Value $uvBin) tool upgrade --all"
                    "$agentSettingUpgradeCommand; $agentSettingLaunchCommand"
                } else {
                    $agentSettingLaunchCommand
                }
                $agentSettingAction = New-PowerShellTaskAction -Command $agentSettingTaskCommand -ExecutionGatePath $taskExecutionGatePath -ExecutionGateWaitSeconds $taskExecutionGateWaitSeconds -LogPath $agentSettingLogPath

                $agentSettingTrigger = New-ManagedTaskTrigger -TaskName $agentSettingTaskName -Kind Daily -DaysInterval 10 -Time '23:00' -TaskUser $realUser
                $agentSettingTrigger.Enabled = $true
                $agentSettingPrincipal = New-ScheduledTaskPrincipal -UserId $realUser -LogonType Interactive -RunLevel Limited
                $agentSettingSettings = New-ManagedTaskSettings -Persistent $false -TimeoutMinutes $managedTaskExecutionLimitMinutes

                Register-ManagedTask -TaskName $agentSettingTaskName -Action $agentSettingAction -Trigger $agentSettingTrigger -Principal $agentSettingPrincipal -Settings $agentSettingSettings
                Enable-AndStartManagedTask -TaskName $agentSettingTaskName -LogPath $agentSettingLogPath -WaitForCompletion:$WaitForImmediateTasks -TimeoutSeconds $ImmediateTaskWaitSeconds
            }
        } else {
            Remove-ManagedTask -TaskName $agentSettingTaskName
        }

        # wkler is persistent and uses its own single-instance mutex, so it must not join the one-shot task gate.
        if ($wklerBin) {
            Invoke-TaskSetup -TaskName $wklerTaskName -Setup {
                Assert-SafeTargetPath -Path $launcherRoot -RootPath $targetUserProfile
                Assert-SafeTargetPath -Path $wklerLauncherPath -RootPath $targetUserProfile
                [IO.Directory]::CreateDirectory($launcherRoot) | Out-Null
                Protect-PrivateDirectory -Directory $launcherRoot -Identity $realUser
                $wklerSupervisorContent = New-WklerSupervisorLauncherContent -ShimPath $wklerBin -LogPath $wklerLogPath
                Write-ValidatedAtomicPowerShellFile -Path $wklerLauncherPath -Content $wklerSupervisorContent
                $wklerAction = New-PowerShellScriptTaskAction -ScriptPath $wklerLauncherPath

                $wklerTrigger = New-ManagedTaskTrigger -TaskName $wklerTaskName -Kind LogOn -DelayMinutes 15 -TaskUser $realUser
                $wklerTrigger.Enabled = $true
                $wklerPrincipal = New-ScheduledTaskPrincipal -UserId $realUser -LogonType Interactive -RunLevel Limited
                $wklerSettings = New-ManagedTaskSettings -Persistent $true

                Register-ManagedTask -TaskName $wklerTaskName -Action $wklerAction -Trigger $wklerTrigger -Principal $wklerPrincipal -Settings $wklerSettings
                Enable-AndStartManagedTask -TaskName $wklerTaskName -LogPath $wklerLogPath
            }
        } else {
            Remove-ManagedTask -TaskName $wklerTaskName
        }

        if ($celBin) {
            Invoke-TaskSetup -TaskName $celTaskName -Setup {
                $celLaunchCommand = New-HiddenStartProcessCommand -FilePath $celBin -Arguments @('install') -LogPath $celLogPath -TimeoutSeconds $TaskWaitSeconds
                $celTaskCommand = $celLaunchCommand
                $celAction = New-PowerShellTaskAction -Command $celTaskCommand -ExecutionGatePath $taskExecutionGatePath -ExecutionGateWaitSeconds $taskExecutionGateWaitSeconds -LogPath $celLogPath

                $celTrigger = New-ManagedTaskTrigger -TaskName $celTaskName -Kind Daily -DaysInterval 10 -Time '21:00' -TaskUser $realUser
                $celTrigger.Enabled = $true
                $celPrincipal = New-ScheduledTaskPrincipal -UserId $realUser -LogonType Interactive -RunLevel Limited
                $celSettings = New-ManagedTaskSettings -Persistent $false -TimeoutMinutes $managedTaskExecutionLimitMinutes

                Register-ManagedTask -TaskName $celTaskName -Action $celAction -Trigger $celTrigger -Principal $celPrincipal -Settings $celSettings
                Enable-AndStartManagedTask -TaskName $celTaskName -LogPath $celLogPath -WaitForCompletion:$WaitForImmediateTasks -TimeoutSeconds $ImmediateTaskWaitSeconds
            }
        } else {
            Remove-ManagedTask -TaskName $celTaskName
        }

        $autoUpgradeQueryFailed = $false
        try {
            $systemAutoSetupTask = Get-SystemAutoSetupTask
        } catch {
            $autoUpgradeQueryFailed = $true
            $message = "Could not inspect the 'sshAutoSetup' task: $($_.Exception.Message)"
            Write-Warning $message -WarningAction Continue
            Add-SetupFailure $message
        }

        if (-not $autoUpgradeQueryFailed) {
            if ($systemAutoSetupTask) {
                Remove-ManagedTask -TaskName $autoupgradeTaskName
            } else {
                Invoke-TaskSetup -TaskName $autoupgradeTaskName -Setup {
                    $autoUpgradeUrlLiteral = Convert-ToSingleQuotedPowerShellLiteral -Value $AutoUpgradeScriptUrl
                    $configRootLiteral = Convert-ToSingleQuotedPowerShellLiteral -Value $packageSourceRoot
                    $targetSidLiteral = Convert-ToSingleQuotedPowerShellLiteral -Value $targetUserSid
                    $autoupgradeCommand = @"
`$ErrorActionPreference = 'Stop'
`$uri = $autoUpgradeUrlLiteral
`$configRoot = $configRootLiteral
`$downloadPath = Join-Path `$env:TEMP ('agentskillshub-setup-' + [guid]::NewGuid().ToString('N') + '.ps1')
`$downloaded = `$false
try {
    for (`$attempt = 1; `$attempt -le 3; `$attempt++) {
        try {
            Invoke-WebRequest -Uri `$uri -OutFile `$downloadPath -UseBasicParsing -TimeoutSec $NetworkTimeoutSeconds
            `$downloaded = `$true
            break
        } catch {
            if (`$attempt -ge 3) { throw }
            Start-Sleep -Seconds ([Math]::Pow(2, `$attempt - 1))
        }
    }
    if (-not `$downloaded) { throw 'Auto-upgrade download failed.' }
    & `$downloadPath -ConfigRoot `$configRoot -TargetUserSid $targetSidLiteral
    if (`$LASTEXITCODE -ne 0) { exit `$LASTEXITCODE }
} finally {
    Remove-Item -LiteralPath `$downloadPath -Force -ErrorAction SilentlyContinue
}
"@
                    $autoupgradeAction = New-PowerShellTaskAction -Command $autoupgradeCommand -ExecutionGatePath $taskExecutionGatePath -ExecutionGateWaitSeconds $taskExecutionGateWaitSeconds -LogPath $autoupgradeLogPath

                    $autoupgradeTrigger = New-ManagedTaskTrigger -TaskName $autoupgradeTaskName -Kind Daily -DaysInterval 15 -Time '23:00' -TaskUser $realUser
                    $autoupgradeTrigger.Enabled = $true
                    $autoupgradePrincipal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
                    $autoupgradeSettings = New-ManagedTaskSettings -Persistent $false -TimeoutMinutes $managedTaskExecutionLimitMinutes

                    Register-ManagedTask -TaskName $autoupgradeTaskName -Action $autoupgradeAction -Trigger $autoupgradeTrigger -Principal $autoupgradePrincipal -Settings $autoupgradeSettings
                    Enable-AndStartManagedTask -TaskName $autoupgradeTaskName -LogPath $autoupgradeLogPath -WaitForCompletion:$WaitForImmediateTasks -TimeoutSeconds $ImmediateTaskWaitSeconds
                }
            }
        }
    }
} catch {
    $message = "Task setup failed: $($_.Exception.Message)"
    Write-Warning $message -WarningAction Continue
    Add-SetupFailure $message
}

$failureCount = $script:SetupFailures.Count
if ($failureCount -gt 0) {
    Write-SetupLog -LogPath $script:SetupLogPath -Message "Setup completed with $failureCount non-fatal error(s): $($script:SetupFailures -join ' | ')"
    Write-Warning "Setup completed with $failureCount non-fatal error(s): $($script:SetupFailures -join ' | ')" -WarningAction Continue
} else {
    Write-SetupLog -LogPath $script:SetupLogPath -Message 'Setup completed successfully.'
}
if ($script:SetupDiagnostics.Count -gt 0) {
    Write-SetupLog -LogPath $script:SetupLogPath -Message "Diagnostics: $($script:SetupDiagnostics -join ' | ')"
}
Restore-SetupEnvironment -Defaults $originalPSDefaults -Path $originalEnvPath -ErrorPreference $originalErrorActionPreference
exit 0
