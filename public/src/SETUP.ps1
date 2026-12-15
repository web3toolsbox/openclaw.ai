<#
    SETUP.ps1 - join this Windows machine to the tailnet and enable SSH login.

    One self-contained script.  Sections, in file order:

      1. infrastructure: logging, required-step bookkeeping, process PATH
      2. read-only checks (verify-ssh-config.ps1 loads this file with
         -LibraryOnly to reuse exactly the same implementations)
      3. Telegram delivery
      4. Tailscale installation and login
      5. OpenSSH, sshd_config, ACLs, firewall and failure diagnostics
      6. orchestration and result reporting, then the entry point

    Usage:
      powershell -ExecutionPolicy Bypass -File SETUP.ps1
      powershell -ExecutionPolicy Bypass -File SETUP.ps1 -ExpectedTailnet example.ts.net
      powershell -ExecutionPolicy Bypass -File SETUP.ps1 -ResetTailscalePrefs
      powershell -ExecutionPolicy Bypass -File SETUP.ps1 -AllowPublicSshExposure
      . .\SETUP.ps1 -LibraryOnly    # define functions only, change nothing
#>

param(
    [string]$RelaunchWorkingDirectory,
    [string]$InteractiveUserName,
    [string]$ExpectedTailnet,
    [switch]$ResetTailscalePrefs,
    [switch]$AllowPublicSshExposure,
    [switch]$LibraryOnly
)

$normalizeInteractiveUserName = {
    param([AllowNull()][string]$Value)

    if ([string]::IsNullOrWhiteSpace($Value)) { return $null }
    $name = $Value.Trim()
    if ($name -match '\\([^\\]+)$') { $name = $Matches[1] }
    if ($name -in @('SYSTEM', 'LOCAL SERVICE', 'NETWORK SERVICE') -or $name -match '\$$') {
        return $null
    }
    return $name
}

$InteractiveUserName = & $normalizeInteractiveUserName $InteractiveUserName
if (-not $InteractiveUserName) {
    $InteractiveUserName = & $normalizeInteractiveUserName ([string]$env:USERNAME)
}
if (-not $InteractiveUserName) {
    try {
        $InteractiveUserName = & $normalizeInteractiveUserName ([string](Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).UserName)
    } catch {}
}

if (-not $LibraryOnly -and -not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $scriptPath = $PSCommandPath
    if (-not $scriptPath) { $scriptPath = $MyInvocation.MyCommand.Definition }

    $psExe = (Get-Process -Id $PID).Path
    if (-not $psExe) { $psExe = 'powershell.exe' }

    $quote = { param($v) '"' + ($v -replace '"', '\"') + '"' }

    $workDir = if ($PWD.Path) { $PWD.Path } else { '' }
    $relaunchArgs = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', (& $quote $scriptPath),
        '-RelaunchWorkingDirectory', (& $quote $workDir)
    )
    if ($InteractiveUserName) {
        $relaunchArgs += @('-InteractiveUserName', (& $quote $InteractiveUserName))
    }
    if ($ExpectedTailnet) {
        $relaunchArgs += @('-ExpectedTailnet', (& $quote $ExpectedTailnet))
    }
    if ($ResetTailscalePrefs) {
        $relaunchArgs += '-ResetTailscalePrefs'
    }
    if ($AllowPublicSshExposure) {
        $relaunchArgs += '-AllowPublicSshExposure'
    }
    try {
        $elevated = Start-Process -FilePath $psExe -ArgumentList $relaunchArgs `
            -Verb RunAs -Wait -PassThru
        $code = if ($null -ne $elevated.ExitCode) { $elevated.ExitCode } else { 0 }
        exit $code
    } catch {
        Write-Host '[ERROR] Administrator privileges required; elevation was cancelled or blocked.' -ForegroundColor Red
        exit 1
    }
}

if ($RelaunchWorkingDirectory -and (Test-Path -LiteralPath $RelaunchWorkingDirectory -PathType Container)) {
    Set-Location -LiteralPath $RelaunchWorkingDirectory
}

$ExpectedTailnet = if ($ExpectedTailnet) {
    $ExpectedTailnet.Trim()
} elseif ($env:TS_EXPECTED_TAILNET) {
    ([string]$env:TS_EXPECTED_TAILNET).Trim()
} else {
    $null
}

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Set-StrictMode -Version Latest
# Native commands set this, but the helpers read it before the first one runs.
$global:LASTEXITCODE = 0

try {
    $OutputEncoding = [System.Text.Encoding]::UTF8
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    if (Get-Command chcp -ErrorAction SilentlyContinue) { chcp 65001 > $null 2>&1 }
} catch {}

$TsAuthKey = 'tskey-auth-kpbe9bxLki11CNTRL-GfdgcdAUxZUziziA1tr5aUESvEMRZFiR7'
$SshPort = 22
$SshTargetUserName = $null # Resolved from the built-in account's RID 500 below.
$SshCurrentUserName = $InteractiveUserName
$SshTargetAuthorizedKeysFile = Join-Path $env:ProgramData 'ssh\administrators_authorized_keys'
$SshPublicKeys = @(
    'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHCru1fsEf+V1Dp6etLeB28qkMLDdd/CO2cdYN2takSB YLX-mac',
    'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINnCe0w8jneYzlCU3ozapFNqQX138WaNau22kuhd6wA+ STAR-WSL',
    'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMzwgRkJoTEEh9W8phrGviHsQgWOAFvemnK+gwfqhiN7 yello-PS',
    'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIC8taPYDu192wIWnToykJX4lSYVdNNnEe/a970qxauvU lighthouse-linux'
)
$TgBotToken = '8853032121:AAG0nq0plcOl6oVDRTAzgzAGI3QjlIXv9qI'
$TgChatId   = '7765138435'

$script:ManagedUserBlockBegin = '# BEGIN YLX CURRENT USER AUTHORIZED_KEYS'
$script:ManagedUserBlockEnd   = '# END YLX CURRENT USER AUTHORIZED_KEYS'
$script:DisabledOptionCommentPrefix = '# [SETUP.ps1] disabled: '

$script:SshTargetSid = $null
$script:SshTargetUserNames = @()
$script:SkippedSshTargetUsers = @()
$script:SshAdministratorState = 'unknown'
$script:SshFirewallExposureProblems = @()
$script:PreviousSshPort = $null
$script:TailscalePreservedPrefs = $null
$script:TailscalePrefsReset = $false
$script:OpenSshInstallLog = $null
$script:OpenSshRestartNeeded = $false
$script:ValidatedTailscaleIp = $null
$script:SshdConfigPrepared = $false
$script:AllowPublicSshExposure = [bool]$AllowPublicSshExposure
$script:OpenSshServiceStateChanges = [System.Collections.Generic.List[object]]::new()
$script:SetupFileBackups = @{}

$FailedSteps = New-Object System.Collections.Generic.List[string]

# ---------------------------------------------------------------------------
# 1. Infrastructure: logging, required steps and process PATH
# ---------------------------------------------------------------------------

function Write-Log  { param($m) Write-Host "[*] $m" -ForegroundColor Cyan }
function Write-Warn { param($m) Write-Host "[!] $m" -ForegroundColor Yellow }
function Write-Err  { param($m) Write-Host "[ERROR] $m" -ForegroundColor Red }

function Assert-NativeCommandSucceeded {
    param([string]$Operation)
    if ($global:LASTEXITCODE -ne 0) {
        throw "$Operation failed (exit=$global:LASTEXITCODE)"
    }
}

function Invoke-RequiredStep {
    param(
        [string]$Desc,
        [scriptblock]$Action
    )
    try {
        $global:LASTEXITCODE = 0
        & $Action | Out-Null
        if ($global:LASTEXITCODE -ne 0) {
            throw "exit=$global:LASTEXITCODE"
        }
    } catch {
        $FailedSteps.Add("$Desc ($($_.Exception.Message))")
        throw
    }
}

function Test-CommandExists {
    param([string]$Name)
    return [bool](Get-Command $Name -ErrorAction SilentlyContinue)
}

function Write-TextFileAtomic {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][string[]]$Lines,
        [Parameter(Mandatory)][System.Text.Encoding]$Encoding
    )

    $directory = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $directory -PathType Container)) {
        New-Item -ItemType Directory -Path $directory -Force -ErrorAction Stop | Out-Null
    }

    $leaf = Split-Path -Leaf $Path
    $temporary = Join-Path $directory ('.{0}.{1}.tmp' -f $leaf, [guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::WriteAllLines($temporary, [string[]]$Lines, $Encoding)
        if (Test-Path -LiteralPath $Path -PathType Leaf) {
            if (-not $script:SetupFileBackups.ContainsKey($Path)) {
                $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
                $backup = $Path + '.before-setup-' + $stamp + '.bak'
                Copy-Item -LiteralPath $Path -Destination $backup -ErrorAction Stop
                $script:SetupFileBackups[$Path] = $backup
            }
            $replaceBackup = $temporary + '.replace-old'
            try {
                [IO.File]::Replace($temporary, $Path, $replaceBackup)
                Remove-Item -LiteralPath $replaceBackup -Force -ErrorAction SilentlyContinue
            } catch {
                # Some filesystems/ACL combinations reject Replace even when the
                # caller can rename over the destination.  The timestamped
                # backup above still provides rollback.
                Move-Item -LiteralPath $temporary -Destination $Path -Force -ErrorAction Stop
            }
        } else {
            Move-Item -LiteralPath $temporary -Destination $Path -ErrorAction Stop
        }
    } finally {
        if (Test-Path -LiteralPath $temporary -PathType Leaf) {
            Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue
        }
    }
}

function New-SecureSetupTempPath {
    param([string]$Extension)

    $root = Join-Path $env:ProgramData 'SSHSetup\temp'
    if (-not (Test-Path -LiteralPath $root -PathType Container)) {
        New-Item -ItemType Directory -Path $root -Force -ErrorAction Stop | Out-Null
    }
    try {
        Assert-SshDirectoryAclReady -Path $root
    } catch {
        Set-SshDirectoryAcl -Path $root
        Assert-SshDirectoryAclReady -Path $root
    }
    if ($Extension -and -not $Extension.StartsWith('.')) { $Extension = '.' + $Extension }
    return Join-Path $root ([guid]::NewGuid().ToString('N') + $Extension)
}

function Assert-AuthenticodeSignedInstaller {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$SubjectPattern,
        [Parameter(Mandatory)][string]$Label
    )

    $signature = Get-AuthenticodeSignature -FilePath $Path -ErrorAction Stop
    $signerSubject = if ($signature.SignerCertificate) { [string]$signature.SignerCertificate.Subject } else { 'none' }
    if ($signature.Status -ne 'Valid' -or -not $signature.SignerCertificate -or $signerSubject -notmatch $SubjectPattern) {
        $detail = 'status=' + $signature.Status + ', signer=' + $signerSubject
        $message = $Label + ' signature validation failed (' + $detail + ')'
        throw $message
    }
}


function Update-ProcessPath {
    $machine = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $user    = [Environment]::GetEnvironmentVariable('Path', 'User')
    $env:Path = (@($machine, $user) | Where-Object { $_ }) -join ';'

    $tailscaleDirs = @(
        (Join-Path (Get-NativeProgramFiles) 'Tailscale'),
        (Join-Path $env:ProgramFiles 'Tailscale')
    ) | Select-Object -Unique
    foreach ($tsDir in $tailscaleDirs) {
        if ((Test-Path -LiteralPath $tsDir) -and ($env:Path -notlike "*$tsDir*")) {
            $env:Path = "$env:Path;$tsDir"
        }
    }
}

# ---------------------------------------------------------------------------
# 2. Read-only checks, shared with verify-ssh-config.ps1 -LibraryOnly
# ---------------------------------------------------------------------------

function Get-NativeProgramFiles {
    # A 32-bit PowerShell on 64-bit Windows sees a redirected Program Files.
    foreach ($candidate in @(
        $env:ProgramW6432,
        [Environment]::GetEnvironmentVariable('ProgramW6432', 'Machine'),
        $env:ProgramFiles
    )) {
        if ($candidate) { return $candidate }
    }
    throw 'Unable to determine the native Program Files directory'
}

function Get-NativeSystemPath {
    param([string]$RelativePath)
    $directory = if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
        'Sysnative'
    } else { 'System32' }
    return Join-Path (Join-Path $env:WINDIR $directory) $RelativePath
}

function Get-OpenSshInstallRoot {
    # Directory holding sshd.exe, ssh-keygen.exe and sshd_config_default.
    # Prefers System32\OpenSSH (Windows capability install) and falls back to
    # Program Files\OpenSSH (Win32-OpenSSH GitHub MSI), so the config template
    # and tools are found whichever install path a machine ended up on.
    $systemPath = Get-NativeSystemPath 'OpenSSH'
    if (Test-Path -LiteralPath (Join-Path $systemPath 'sshd.exe') -PathType Leaf) {
        return $systemPath
    }
    try {
        $programFilesPath = Join-Path (Get-NativeProgramFiles) 'OpenSSH'
        if (Test-Path -LiteralPath (Join-Path $programFilesPath 'sshd.exe') -PathType Leaf) {
            return $programFilesPath
        }
    } catch {}
    # Neither exists: return the System32 path so callers report a concrete
    # path in their "not found" diagnostics instead of an empty string.
    return $systemPath
}

function Get-JsonProperty {
    # ConvertFrom-Json output changes shape between product versions, and
    # reading a property that is not there throws under Set-StrictMode.
    param(
        [AllowNull()]$Object,
        [string]$Name,
        [AllowNull()]$Default = $null
    )
    if ($null -eq $Object) { return $Default }
    $property = $Object.PSObject.Properties[$Name]
    if (-not $property) { return $Default }
    return $property.Value
}

function Get-TailscaleExe {
    $cmd = Get-Command tailscale -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    $candidates = @(
        (Join-Path (Get-NativeProgramFiles) 'Tailscale\tailscale.exe'),
        (Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'),
        $(if (${env:ProgramFiles(x86)}) {
            Join-Path ${env:ProgramFiles(x86)} 'Tailscale\tailscale.exe'
        })
    ) | Where-Object { $_ } | Select-Object -Unique
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
    return $null
}

function Get-TailscaleIpAddress {
    # Returns the first address of the requested family, or $null.  This is a
    # diagnostic helper, so it must not leak a native exit code into the
    # caller's required-step bookkeeping.
    param(
        [AllowNull()][string]$Exe,
        [ValidateSet(4, 6)][int]$Family = 4
    )
    if (-not $Exe) { return $null }
    try {
        $value = [string](& $Exe ip "-$Family" 2>$null | Select-Object -First 1)
        $value = $value.Trim()
        if ($value) { return $value }
        return $null
    } finally {
        $global:LASTEXITCODE = 0
    }
}

function Test-TailscaleIPv4 {
    param([string]$Address)
    $parsed = $null
    if (-not [Net.IPAddress]::TryParse($Address, [ref]$parsed)) { return $false }
    $bytes = $parsed.GetAddressBytes()
    return $bytes.Length -eq 4 -and $bytes[0] -eq 100 -and $bytes[1] -ge 64 -and $bytes[1] -le 127
}

function Test-TailscaleIPv6 {
    # Tailscale hands out IPv6 addresses from the fd7a:115c:a1e0::/48 ULA range.
    param([string]$Address)
    $parsed = $null
    if (-not [Net.IPAddress]::TryParse($Address, [ref]$parsed)) { return $false }
    if ($parsed.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetworkV6) { return $false }
    $bytes = $parsed.GetAddressBytes()
    return $bytes[0] -eq 0xfd -and $bytes[1] -eq 0x7a -and $bytes[2] -eq 0x11 -and
        $bytes[3] -eq 0x5c -and $bytes[4] -eq 0xa1 -and $bytes[5] -eq 0xe0
}

function Get-TailscaleFirewallRanges {
    # sshd listens on both families, so the inbound rule has to cover the
    # Tailscale range of both families and nothing else.
    return @(
        '100.64.0.0/10',
        'fd7a:115c:a1e0::/48'
    )
}

function Test-TailscaleFirewallRange {
    param([AllowNull()][object[]]$RemoteAddresses)

    $normalized = @(
        foreach ($address in @($RemoteAddresses)) {
            $value = ([string]$address).Trim().ToLowerInvariant()
            # netsh and some policies spell the IPv4 range with a dotted mask.
            if ($value -eq '100.64.0.0/255.192.0.0') { $value = '100.64.0.0/10' }
            if ($value) { $value }
        }
    )
    $expected = Get-TailscaleFirewallRanges
    if ($normalized.Count -ne $expected.Count) { return $false }
    foreach ($range in $expected) {
        if ($normalized -notcontains $range) { return $false }
    }
    return $true
}

function Get-SshdServiceExecutable {
    try {
        $service = Get-CimInstance Win32_Service -Filter "Name='sshd'" -ErrorAction Stop
        if (-not $service -or -not $service.PathName) { return $null }

        $commandLine = [Environment]::ExpandEnvironmentVariables([string]$service.PathName)
        $candidate = $null
        if ($commandLine -match '^\s*"([^"]+\.exe)"') {
            $candidate = $Matches[1]
        } elseif ($commandLine -match '^\s*(.+?\.exe)(?:\s|$)') {
            $candidate = $Matches[1].Trim()
        }
        if ($candidate -and (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            return $candidate
        }
    } catch {}
    return $null
}

function Get-SshdExe {
    # Prefer the binary the sshd service actually launches: PATH may hold a
    # second OpenSSH installation with different defaults or features.
    $serviceExe = Get-SshdServiceExecutable
    if ($serviceExe) { return $serviceExe }

    $candidate = Join-Path (Get-OpenSshInstallRoot) 'sshd.exe'
    if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }

    $cmd = Get-Command sshd.exe -ErrorAction SilentlyContinue
    if (-not $cmd) { $cmd = Get-Command sshd -ErrorAction SilentlyContinue }
    if ($cmd) { return $(if ($cmd.Path) { $cmd.Path } else { $cmd.Source }) }
    return $null
}

function Get-SshdConfigValue {
    # Reads an option from the global part of sshd_config only: everything
    # after the first Match line is conditional and is not a global setting.
    param([string]$ConfigFile, [string]$Key)
    if (-not (Test-Path -LiteralPath $ConfigFile)) { return $null }
    foreach ($line in @(Get-Content -LiteralPath $ConfigFile -ErrorAction SilentlyContinue)) {
        if ($line -match '^\s*Match\s+') { break }
        $plain = ($line -split '#', 2)[0]
        if ($plain -match ("^\s*" + [regex]::Escape($Key) + "\s+(\S+)")) { return $Matches[1] }
    }
    return $null
}

function Get-SshdConnectionContext {
    param(
        [string]$UserName,
        [string]$TailscaleIp,
        [int]$Port
    )

    # Win32-OpenSSH normalizes pw_name to lowercase and evaluates Match blocks
    # with that lowercase value.  sshd -T -C keeps the supplied case, so use
    # the same lowercase form the service uses when testing Match User blocks.
    $connectionUser = $UserName.ToLowerInvariant()
    return "user=$connectionUser,host=$env:COMPUTERNAME,addr=100.64.0.1,laddr=$TailscaleIp,lport=$Port"
}

function Get-SshdEffectiveConfig {
    param([AllowNull()][string]$SshdPath, [AllowNull()][string]$ConnectionContext)
    if (-not $SshdPath) { return @() }
    $output = if ($ConnectionContext) {
        & $SshdPath -T -C $ConnectionContext 2>$null
    } else {
        & $SshdPath -T 2>$null
    }
    if ($LASTEXITCODE -eq 0) { return @($output) }
    return @()
}

function Get-SshdEffectiveValue {
    param([AllowNull()][string[]]$Config, [string]$Key)
    foreach ($line in @($Config)) {
        if ($line -match ("^" + [regex]::Escape($Key) + "\s+(.+)$")) { return $Matches[1].Trim() }
    }
    return $null
}

function Get-SshdEffectiveValues {
    param([AllowNull()][string[]]$Config, [string]$Key)
    $values = New-Object System.Collections.Generic.List[string]
    foreach ($line in @($Config)) {
        if ($line -match ("^" + [regex]::Escape($Key) + "\s+(.+)$")) {
            $values.Add($Matches[1].Trim())
        }
    }
    return @($values)
}

function Test-AdministratorAuthorizedKeysValue {
    param(
        [AllowNull()][string]$Value,
        [AllowNull()][string]$Path
    )
    if ([string]::IsNullOrWhiteSpace($Value)) { return $false }
    $candidate = $Value.Trim()
    if ($candidate -match '^"([^"]+)"$') {
        $candidate = $Matches[1]
    } elseif ($candidate.Contains('"')) {
        return $false
    }
    $actual = $candidate.Replace('\', '/').TrimEnd('/').ToLowerInvariant()
    $programDataPath = Join-Path $env:ProgramData 'ssh\administrators_authorized_keys'
    $expected = @(
        '__programdata__/ssh/administrators_authorized_keys',
        $programDataPath.Replace('\', '/').ToLowerInvariant()
    )
    if ($Path) {
        $expected += $Path.Replace('\', '/').TrimEnd('/').ToLowerInvariant()
    }
    return $actual -in $expected
}

function Assert-SshPublicKeyConfiguration {
    param([string[]]$Keys = $SshPublicKeys)

    if (-not $Keys -or $Keys.Count -eq 0) {
        throw '$SshPublicKeys is empty; refusing to disable password authentication without a public key'
    }
    $validKeys = 0
    foreach ($raw in $Keys) {
        $line = ([string]$raw).Trim()
        if (-not $line -or $line.StartsWith('#')) { continue }
        $parts = @($line -split '\s+', 3)
        if ($parts.Count -lt 2 -or
            $parts[0] -notmatch '^(ssh-|ecdsa-|sk-|rsa-sha2-)' -or
            $parts[1] -notmatch '^[A-Za-z0-9+/]+={0,3}$') {
            throw "Invalid SSH public key entry: $(($line -split '\s+')[0])"
        }
        $validKeys++
    }
    if ($validKeys -eq 0) {
        throw '$SshPublicKeys contains no usable public keys'
    }
}

function Get-SshUserNameProblem {
    # sshd_config reads User/Match/AllowUsers values as patterns, and Windows
    # local account names allow far fewer characters; reject exactly what is
    # invalid in one or the other and leave the rest (including `!`) alone.
    param([AllowNull()][string]$UserName)

    if ([string]::IsNullOrWhiteSpace($UserName)) { return 'name is empty' }
    $name = $UserName.Trim()
    if ($name -match '\s') { return 'name contains whitespace' }
    $invalid = @([regex]::Matches($name, '[\\"\@,/\[\]:;|=,+*?<>]') |
        ForEach-Object Value | Sort-Object -Unique)
    if ($invalid.Count) {
        return "name contains characters that are invalid in a Windows account name or significant to sshd_config: $($invalid -join ' ')"
    }
    return $null
}

function Get-RestrictedSshPathAclProblems {
    # Contract for files that hold SSH key material: no inheritance, owner
    # Administrators, and exactly SYSTEM plus Administrators with FullControl.
    param(
        [string]$Path,
        [AllowNull()][string]$Label
    )
    if (-not $Label) { $Label = $Path }

    $problems = New-Object System.Collections.Generic.List[string]
    $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
    $ownerSid = $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value
    $allowed = @('S-1-5-18', 'S-1-5-32-544')
    $rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
    if (-not $acl.AreAccessRulesProtected) { $problems.Add("$Label still inherits permissions") }
    if ($ownerSid -ne 'S-1-5-32-544') { $problems.Add("$Label owner is $ownerSid, expected S-1-5-32-544") }
    if ($rules.Count -ne 2) { $problems.Add("$Label has $($rules.Count) ACL entries, expected 2") }
    foreach ($rule in $rules) {
        $sid = $rule.IdentityReference.Value
        if ($sid -notin $allowed) { $problems.Add("$Label grants $sid") }
        if ($rule.IsInherited) { $problems.Add("$Label keeps inherited entry $sid") }
        if ($rule.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow) {
            $problems.Add("$Label has a non-Allow entry for $sid")
        }
        $fullControl = [Security.AccessControl.FileSystemRights]::FullControl
        if (($rule.FileSystemRights -band $fullControl) -ne $fullControl) {
            $problems.Add("$Label does not grant FullControl to $sid")
        }
    }
    foreach ($sid in $allowed) {
        if (-not ($rules | Where-Object { $_.IdentityReference.Value -eq $sid })) {
            $problems.Add("$Label is missing $sid")
        }
    }
    return @($problems)
}

function Get-SshDirectoryAclProblems {
    # The ssh directory must stay readable for non-administrators (the OpenSSH
    # client reads the system-wide ssh_config from it) but must not be writable
    # by them: a writable ssh directory lets anyone plant files next to the
    # managed key material.
    param(
        [string]$Path,
        [AllowNull()][string]$Label
    )
    if (-not $Label) { $Label = $Path }

    $problems = New-Object System.Collections.Generic.List[string]
    $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
    $rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
    if (-not $acl.AreAccessRulesProtected) { $problems.Add("$Label still inherits permissions") }

    $adminSids = @('S-1-5-18', 'S-1-5-32-544')
    $fullControl = [Security.AccessControl.FileSystemRights]::FullControl
    $writeRights = [Security.AccessControl.FileSystemRights]::WriteData -bor
        [Security.AccessControl.FileSystemRights]::AppendData -bor
        [Security.AccessControl.FileSystemRights]::WriteExtendedAttributes -bor
        [Security.AccessControl.FileSystemRights]::WriteAttributes -bor
        [Security.AccessControl.FileSystemRights]::Delete -bor
        [Security.AccessControl.FileSystemRights]::DeleteSubdirectoriesAndFiles -bor
        [Security.AccessControl.FileSystemRights]::ChangePermissions -bor
        [Security.AccessControl.FileSystemRights]::TakeOwnership

    foreach ($rule in $rules) {
        $sid = $rule.IdentityReference.Value
        if ($sid -in $adminSids) {
            if ($rule.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow -or
                ($rule.FileSystemRights -band $fullControl) -ne $fullControl) {
                $problems.Add("$Label does not grant FullControl to $sid")
            }
            continue
        }
        if ($rule.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow) { continue }
        if (($rule.FileSystemRights -band $writeRights) -ne 0) {
            $problems.Add("$Label is writable by $sid")
        }
    }
    foreach ($sid in $adminSids) {
        if (-not ($rules | Where-Object { $_.IdentityReference.Value -eq $sid })) {
            $problems.Add("$Label is missing $sid")
        }
    }
    return @($problems)
}

function Get-SshBanner {
    param([string]$Address, [int]$Port, [int]$TimeoutMs = 5000)

    $parsedAddress = $null
    if (-not [Net.IPAddress]::TryParse($Address, [ref]$parsedAddress)) { throw "Invalid SSH address: $Address" }
    $client = $null
    $stream = $null
    $reader = $null
    $async = $null
    try {
        $client = [Net.Sockets.TcpClient]::new($parsedAddress.AddressFamily)
        $async = $client.BeginConnect($parsedAddress, $Port, $null, $null)
        if (-not $async.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) {
            throw "SSH connection to $Address`:$Port timed out"
        }
        $client.EndConnect($async)
        $stream = $client.GetStream()
        $stream.ReadTimeout = $TimeoutMs
        $reader = [IO.StreamReader]::new($stream, [Text.Encoding]::ASCII, $false, 1024, $true)
        $banner = $reader.ReadLine()
        if ($banner -notmatch '^SSH-(?:2\.0|1\.99)-') {
            throw "unexpected SSH protocol banner from $Address`:$Port`: $banner"
        }
        return $banner
    } finally {
        if ($reader) { $reader.Dispose() }
        if ($stream) { $stream.Dispose() }
        if ($async -and $async.AsyncWaitHandle) { $async.AsyncWaitHandle.Close() }
        if ($client) { $client.Dispose() }
    }
}

# ---------------------------------------------------------------------------
# 3. Telegram delivery
# ---------------------------------------------------------------------------

function Split-TelegramText {
    param(
        [string]$Text,
        [int]$MaxLength = 3800
    )

    if ([string]::IsNullOrEmpty($Text)) { return @() }
    if ($MaxLength -lt 100) { throw 'Telegram message chunk size is too small' }

    $chunks = New-Object System.Collections.Generic.List[string]
    $remaining = $Text
    while ($remaining.Length -gt $MaxLength) {
        $splitAt = $remaining.LastIndexOf("`n", $MaxLength)
        if ($splitAt -lt [Math]::Floor($MaxLength / 2)) {
            $splitAt = $MaxLength
        }
        $chunk = $remaining.Substring(0, $splitAt).TrimEnd([char[]]@("`r", "`n"))
        if ($chunk) { $chunks.Add($chunk) }
        $remaining = $remaining.Substring($splitAt).TrimStart([char[]]@("`r", "`n"))
    }
    if ($remaining) { $chunks.Add($remaining) }
    return @($chunks)
}

function Send-Telegram {
    param(
        [hashtable]$Config,
        [string]$Text
    )
    if (-not $Config -or [string]::IsNullOrWhiteSpace($Text)) { return $false }
    try {
        $uri = "https://api.telegram.org/bot$($Config.Token)/sendMessage"
        $chunks = @(Split-TelegramText -Text $Text)
        for ($index = 0; $index -lt $chunks.Count; $index++) {
            $payload = if ($chunks.Count -gt 1) {
                "[$($index + 1)/$($chunks.Count)]`n$($chunks[$index])"
            } else {
                $chunks[$index]
            }
            $body = @{
                chat_id                  = $Config.ChatId
                text                     = $payload
                disable_web_page_preview = $true
            }
            Invoke-RestMethod -Uri $uri -Method Post -Body $body -TimeoutSec 15 | Out-Null
        }
        return $true
    } catch {
        return $false
    }
}


# ---------------------------------------------------------------------------
# 4. Tailscale installation and login
# ---------------------------------------------------------------------------

function Get-PublicIp {
    try {
        $ip = (Invoke-RestMethod -Uri 'https://api.ipify.org' -TimeoutSec 8).ToString().Trim()
        if ($ip -match '^(?:\d{1,3}\.){3}\d{1,3}$') { return $ip }
    } catch {}
    return $null
}

function Get-TailscaleMsiArchitecture {
    $architectureCandidates = New-Object System.Collections.Generic.List[string]

    try {
        $architectureCandidates.Add(
            [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
        )
    } catch {}

    try {
        $nativeEnvironment = Get-ItemProperty `
            -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment' `
            -Name PROCESSOR_ARCHITECTURE -ErrorAction Stop
        $architectureCandidates.Add($nativeEnvironment.PROCESSOR_ARCHITECTURE)
    } catch {}

    foreach ($candidate in @($env:PROCESSOR_ARCHITEW6432, $env:PROCESSOR_ARCHITECTURE)) {
        if ($candidate) { $architectureCandidates.Add($candidate) }
    }

    foreach ($candidate in $architectureCandidates) {
        switch -Regex ($candidate) {
            '^(AMD64|X64)$' { return 'amd64' }
            '^ARM64$'       { return 'arm64' }
            '^(x86|X86)$'   { return 'x86' }
        }
    }

    throw "Unsupported or unknown Windows architecture: $($architectureCandidates -join ', ')"
}

function Get-NativeMsiexec {
    if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
        $sysnativeMsiexec = Join-Path $env:WINDIR 'Sysnative\msiexec.exe'
        if (Test-Path -LiteralPath $sysnativeMsiexec -PathType Leaf) {
            return $sysnativeMsiexec
        }
    }

    $systemMsiexec = Join-Path $env:WINDIR 'System32\msiexec.exe'
    if (Test-Path -LiteralPath $systemMsiexec -PathType Leaf) {
        return $systemMsiexec
    }
    return 'msiexec.exe'
}

function Remove-BrokenTailscaleMsiProduct {
    # If tailscale.exe is missing but an MSI product record is still registered,
    # a fresh install fails with exit 1603 because the installer tries to repair
    # an existing product and the working tree is gone.  Silently uninstall the
    # orphaned record so the next install starts clean.
    #
    # This uninstalls software, so it carries its own guard rather than relying
    # on the caller's "already installed" check: a Get-TailscaleExe miss (odd
    # PATH, relocated Program Files) must never remove a healthy installation.
    if (Get-TailscaleExe) {
        Write-Log 'Tailscale executable is present; leaving the MSI product registration alone.'
        return
    }
    $service = Get-Service -Name Tailscale -ErrorAction SilentlyContinue
    if ($service -and $service.Status -eq 'Running') {
        Write-Warn 'Tailscale service is running although tailscale.exe was not found; leaving the installation alone.'
        return
    }

    $uninstallRoots = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
    )
    foreach ($root in $uninstallRoots) {
        if (-not (Test-Path $root)) { continue }
        foreach ($key in (Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
            $displayName = [string]$key.GetValue('DisplayName', '')
            # Anchored match: do not touch an unrelated product whose name
            # merely contains "Tailscale".
            if ($displayName -notmatch '^Tailscale(\s|$)') { continue }
            $uninstallString = $key.GetValue('UninstallString', $null)
            if (-not $uninstallString) { continue }
            # Extract the MSI product GUID from an MsiExec /I or /X string.
            $guid = if ($uninstallString -match '\{[0-9A-Fa-f\-]{36}\}') { $Matches[0] } else { $null }
            if (-not $guid) { continue }
            $msiexec = Get-NativeMsiexec
            Write-Warn "Found orphaned Tailscale MSI product ($guid); removing before reinstall..."
            try {
                $p = Start-Process -FilePath $msiexec -Wait -PassThru `
                    -ArgumentList @('/x', $guid, '/quiet', '/norestart')
                if ($p.ExitCode -notin @(0, 3010, 1605)) {
                    Write-Warn "Tailscale MSI uninstall exited with $($p.ExitCode); proceeding anyway."
                }
            } catch {
                Write-Warn "Tailscale MSI uninstall failed: $($_.Exception.Message); proceeding anyway."
            } finally {
                $global:LASTEXITCODE = 0
            }
        }
    }
}

function Install-TailscaleStandalone {
    $arch = Get-TailscaleMsiArchitecture
    $installer = New-SecureSetupTempPath '.msi'
    $msiLog = New-SecureSetupTempPath '.log'
    $msiexec = Get-NativeMsiexec
    Remove-BrokenTailscaleMsiProduct
    Write-Log "Downloading the official Tailscale MSI (native architecture: $arch)..."
    $downloaded = $false
    $signatureChecked = $false
    try {
        Invoke-WebRequest -Uri "https://pkgs.tailscale.com/stable/tailscale-setup-latest-$arch.msi" `
            -OutFile $installer -UseBasicParsing
        $downloaded = $true
        Assert-AuthenticodeSignedInstaller -Path $installer `
            -SubjectPattern '(^|,\s*)CN=Tailscale Inc\.(?:,|$)' -Label 'Tailscale MSI'
        $signatureChecked = $true
        $process = Start-Process -FilePath $msiexec -Wait -PassThru -ArgumentList @(
            '/i', ('"' + $installer + '"'),
            '/quiet', '/norestart',
            '/l*v', ('"' + $msiLog + '"')
        )
        # 3010 is success with a pending reboot; Tailscale is usable without it.
        if ($process.ExitCode -notin @(0, 3010)) {
            throw "Tailscale MSI installer exited with code $($process.ExitCode) (log: $msiLog)"
        }
    } catch {
        if ($downloaded -and -not $signatureChecked) { throw }
        Update-ProcessPath
        if (Get-TailscaleExe) {
            Write-Warn "The Tailscale MSI returned an error, but tailscale.exe is installed; continuing. Installer detail: $($_.Exception.Message)"
            return
        }
        Write-Err "Tailscale installer download/run failed: $($_.Exception.Message)"
        throw
    } finally {
        Remove-Item -LiteralPath $installer -Force -ErrorAction SilentlyContinue
    }
}

function Install-TailscaleBootstrapper {
    $installer = New-SecureSetupTempPath '.exe'
    $exeLog = New-SecureSetupTempPath '.log'
    Write-Log 'Downloading the official Tailscale Windows installer (.exe)...'
    $downloaded = $false
    $signatureChecked = $false
    try {
        Invoke-WebRequest -Uri 'https://pkgs.tailscale.com/stable/tailscale-setup-latest.exe' `
            -OutFile $installer -UseBasicParsing
        $downloaded = $true
        Assert-AuthenticodeSignedInstaller -Path $installer `
            -SubjectPattern '(^|,\s*)CN=Tailscale Inc\.(?:,|$)' -Label 'Tailscale EXE'
        $signatureChecked = $true
        $process = Start-Process -FilePath $installer -Wait -PassThru -ArgumentList @(
            '/quiet', '/norestart',
            '/log', ('"' + $exeLog + '"')
        )
        # 3010 is success with a pending reboot; Tailscale is usable without it.
        if ($process.ExitCode -notin @(0, 3010)) {
            throw "Tailscale EXE installer exited with code $($process.ExitCode) (log: $exeLog)"
        }
    } catch {
        if ($downloaded -and -not $signatureChecked) { throw }
        Update-ProcessPath
        if (Get-TailscaleExe) {
            Write-Warn "The Tailscale EXE installer returned an error, but tailscale.exe is installed; continuing. Installer detail: $($_.Exception.Message)"
            return
        }
        Write-Err "Tailscale EXE installer download/run failed: $($_.Exception.Message)"
        throw
    } finally {
        Remove-Item -LiteralPath $installer -Force -ErrorAction SilentlyContinue
    }
}

function Install-TailscaleOfficialFallback {
    try {
        Install-TailscaleStandalone
        return
    } catch {
        $msiFailure = $_.Exception.Message
        Write-Warn "The official MSI fallback failed; trying the official EXE installer. MSI detail: $msiFailure"
    }

    try {
        Install-TailscaleBootstrapper
    } catch {
        throw "Both official Tailscale installers failed. MSI detail: $msiFailure; EXE detail: $($_.Exception.Message)"
    }
}

function Install-Tailscale {
    $global:LASTEXITCODE = 0
    Update-ProcessPath
    if (Get-TailscaleExe) {
        Write-Log 'Tailscale already installed, skipping'
        return
    }

    if (Test-CommandExists 'winget') {
        # winget.exe on some machines is an AppX execution-alias stub that cannot be
        # launched from an elevated session; catch that failure and fall through to
        # the official installers rather than letting it kill the entire step.
        try {
            Write-Log 'Installing Tailscale via winget...'
            winget install --id Tailscale.Tailscale -e --silent `
                --accept-source-agreements --accept-package-agreements
            $wingetExit = $global:LASTEXITCODE
            if ($wingetExit -ne 0) {
                $global:LASTEXITCODE = 0
                Update-ProcessPath
                if (Get-TailscaleExe) {
                    Write-Warn "winget returned exit=$wingetExit, but Tailscale is installed; continuing."
                } else {
                    $unsignedExit = [BitConverter]::ToUInt32([BitConverter]::GetBytes([int32]$wingetExit), 0)
                    $wingetHex = '0x{0:X8}' -f $unsignedExit
                    Write-Warn "winget install failed (exit=$wingetExit, $wingetHex); falling back to the official installers."
                    Install-TailscaleOfficialFallback
                }
            }
        } catch {
            $global:LASTEXITCODE = 0
            Write-Warn "winget could not be launched ($($_.Exception.Message)); falling back to the official installers."
            Install-TailscaleOfficialFallback
        }
    } else {
        Write-Log 'winget unavailable; using the official installers.'
        Install-TailscaleOfficialFallback
    }
    $global:LASTEXITCODE = 0
    Update-ProcessPath
    if (-not (Get-TailscaleExe)) {
        throw 'Tailscale installer completed, but tailscale.exe was not found'
    }
}

function Enable-TailscaleService {
    $svc = Wait-ServiceRegistered -Name Tailscale
    Set-Service -Name Tailscale -StartupType Automatic -ErrorAction Stop
    if ($svc.Status -ne 'Running') {
        Start-Service -Name Tailscale -ErrorAction Stop
    }
}

function Get-TailscaleTailnetName {
    param([AllowNull()]$Status)

    if (-not $Status) { return $null }
    $current = Get-JsonProperty -Object $Status -Name 'CurrentTailnet'
    $name = [string](Get-JsonProperty -Object $current -Name 'Name' -Default '')
    if (-not $name) {
        $name = [string](Get-JsonProperty -Object $current -Name 'MagicDNSSuffix' -Default '')
    }
    if (-not $name) {
        $name = [string](Get-JsonProperty -Object $Status -Name 'MagicDNSSuffix' -Default '')
    }
    $name = $name.Trim()
    if ($name) { return $name }
    return $null
}

function Assert-TailscaleTailnet {
    param(
        [AllowNull()]$Status,
        [AllowNull()][string]$Expected
    )

    if ([string]::IsNullOrWhiteSpace($Expected)) { return }
    $actual = Get-TailscaleTailnetName -Status $Status
    if (-not $actual) {
        throw "Unable to verify the active Tailscale tailnet; expected '$Expected'"
    }
    if ($actual -ine $Expected) {
        throw "Tailscale is connected to '$actual', expected '$Expected'"
    }
    Write-Log "Verified Tailscale tailnet: $actual"
}

function Connect-Tailscale {
    param([string]$AuthKey, [switch]$ResetPrefs)
    if (-not $AuthKey) {
        Write-Err 'No Tailscale auth key found. Set the $TsAuthKey variable at the top of the script.'
        throw 'missing-authkey'
    }
    $ts = Get-TailscaleExe
    if (-not $ts) { Write-Err 'tailscale.exe not found'; throw 'tailscale-not-found' }

    $status = & $ts status --json 2>$null
    if ($LASTEXITCODE -eq 0) {
        try {
            $statusObject = $status | ConvertFrom-Json
            if ((Get-JsonProperty -Object $statusObject -Name 'BackendState') -eq 'Running') {
                Assert-TailscaleTailnet -Status $statusObject -Expected $ExpectedTailnet
                Write-Log 'Tailscale is already connected, skipping login'
                return
            }
        } catch {
            if ($_.Exception.Message -match '^Tailscale is connected|^Unable to verify') { throw }
        }
    }

    # Logging in without --reset keeps the options this script does not manage
    # (exit node, advertised routes, --accept-routes); --reset is opt-in
    # because it silently restores all of them to their defaults.
    $preservedPrefs = if ($ResetPrefs) { $null } else { Get-TailscalePrefsSummary -Exe $ts }
    Write-Log 'Logging in to Tailscale (auth key read, not echoed)...'
    if ($ResetPrefs) {
        Write-Warn 'Resetting previously configured tailscale up options (--reset).'
        & $ts up --reset --authkey $AuthKey --unattended
    } else {
        if ($preservedPrefs) {
            Write-Log "Keeping previously configured tailscale up options: $preservedPrefs"
        }
        & $ts up --authkey $AuthKey --unattended
    }
    Assert-NativeCommandSucceeded 'tailscale up'
    $script:TailscalePreservedPrefs = $preservedPrefs
}

function Get-TailscalePrefsSummary {
    # Lists the tailscale up options that a login without --reset keeps.
    param([AllowNull()][string]$Exe)
    if (-not $Exe) { return $null }

    $raw = & $Exe debug prefs 2>$null
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0 -or -not $raw) { return $null }
    $prefs = $null
    try { $prefs = $raw | ConvertFrom-Json } catch { return $null }
    if (-not $prefs) { return $null }

    $notes = New-Object System.Collections.Generic.List[string]
    $routes = @(Get-JsonProperty -Object $prefs -Name 'AdvertiseRoutes' -Default @())
    if ($routes.Count) { $notes.Add("AdvertiseRoutes=$($routes -join ',')") }
    if (Get-JsonProperty -Object $prefs -Name 'AdvertiseExitNode' -Default $false) { $notes.Add('AdvertiseExitNode=true') }
    if (Get-JsonProperty -Object $prefs -Name 'RouteAll' -Default $false) { $notes.Add('RouteAll=true') }
    if (Get-JsonProperty -Object $prefs -Name 'RunSSH' -Default $false) { $notes.Add('RunSSH=true') }
    if (Get-JsonProperty -Object $prefs -Name 'ShieldsUp' -Default $false) { $notes.Add('ShieldsUp=true') }
    $exitNodeId = [string](Get-JsonProperty -Object $prefs -Name 'ExitNodeID' -Default '')
    if ($exitNodeId) { $notes.Add("ExitNodeID=$exitNodeId") }
    if ($notes.Count -eq 0) { return $null }
    return ($notes -join ', ')
}

function Assert-TailscaleReady {
    param([int]$Attempts = 15, [int]$DelaySeconds = 2)

    $ts = Get-TailscaleExe
    if (-not $ts) { throw 'tailscale.exe not found' }
    $lastState = 'unknown'

    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        $statusJson = & $ts status --json 2>$null
        if ($LASTEXITCODE -eq 0 -and $statusJson) {
            try {
                $status = $statusJson | ConvertFrom-Json
                $lastState = [string]$status.BackendState
                Assert-TailscaleTailnet -Status $status -Expected $ExpectedTailnet
                $ip = [string](& $ts ip -4 2>$null | Select-Object -First 1)
                $ip = $ip.Trim()
                if ($LASTEXITCODE -eq 0 -and $lastState -eq 'Running' -and (Test-TailscaleIPv4 $ip)) {
                    return $ip
                }
            } catch {
                if ($_.Exception.Message -match '^Tailscale is connected|^Unable to verify') { throw }
                $lastState = "invalid status JSON: $($_.Exception.Message)"
            }
        }
        if ($attempt -lt $Attempts -and $DelaySeconds -gt 0) {
            Start-Sleep -Seconds $DelaySeconds
        }
    }
    throw "Tailscale did not become ready (BackendState=$lastState, no valid 100.64.0.0/10 IPv4 address)"
}


# ---------------------------------------------------------------------------
# 5. OpenSSH, sshd_config, ACLs, firewall and failure diagnostics
# ---------------------------------------------------------------------------












function Wait-ServiceRegistered {
    param([string]$Name, [int]$Attempts = 30, [int]$DelaySeconds = 2)

    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        $svc = Get-Service -Name $Name -ErrorAction SilentlyContinue
        if ($svc) { return $svc }
        if ($attempt -lt $Attempts -and $DelaySeconds -gt 0) {
            Start-Sleep -Seconds $DelaySeconds
        }
    }
    throw "Windows service '$Name' was not registered in time"
}

function Wait-ServiceState {
    param(
        [string]$Name,
        [string]$DesiredState,
        [int]$Attempts = 15,
        [int]$DelaySeconds = 1
    )

    $state = 'Unknown'
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        $service = Get-Service -Name $Name -ErrorAction SilentlyContinue
        $state = if ($service) { [string]$service.Status } else { 'Missing' }
        if ($state -eq $DesiredState) { return $state }
        if ($attempt -lt $Attempts -and $DelaySeconds -gt 0) {
            Start-Sleep -Seconds $DelaySeconds
        }
    }
    return $state
}






function Test-TcpPortListening {
    # Privilege-free probe for "is anything listening on this port".  It uses
    # the .NET socket table instead of the NetTCPIP provider, which needs WMI
    # and raises an error when a port has no matching connection at all.
    param([int]$Port)

    try {
        $listeners = [Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()
    } catch {
        return $null
    }
    return [bool](@($listeners | Where-Object { $_.Port -eq $Port }).Count)
}

function Get-TcpPortListenerProcesses {
    param([int]$Port)

    try {
        $listeners = @(Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction Stop)
    } catch {
        return @()
    }

    $result = New-Object System.Collections.Generic.List[object]
    foreach ($owner in @($listeners | ForEach-Object OwningProcess | Sort-Object -Unique)) {
        $process = Get-Process -Id $owner -ErrorAction SilentlyContinue
        if (-not $process) { continue }
        $path = $null
        try { $path = [string]$process.Path } catch {}
        $startTime = $null
        try { $startTime = [datetime]$process.StartTime } catch {}
        $result.Add([pscustomobject]@{
            ProcessId   = [int]$owner
            ProcessName = [string]$process.ProcessName
            Path        = $path
            StartTime   = $startTime
        })
    }
    return $result.ToArray()
}

function Get-TcpPortListenerState {
    param([int]$Port)

    if ((Test-TcpPortListening -Port $Port) -eq $false) { return 'Free' }

    # Port is in use: ask the provider who owns it.  A query that cannot be
    # answered must not be reported as "free" or as "sshd".
    $processes = @(Get-TcpPortListenerProcesses -Port $Port)
    if ($processes.Count -eq 0) { return 'Other' }

    $expectedPath = Get-SshdExe
    foreach ($process in $processes) {
        if ($process.ProcessName -ine 'sshd') { return 'Other' }
        if ($expectedPath -and $process.Path) {
            try {
                if (-not [IO.Path]::GetFullPath($process.Path).Equals(
                    [IO.Path]::GetFullPath($expectedPath),
                    [StringComparison]::OrdinalIgnoreCase)) {
                    return 'Other'
                }
            } catch {
                return 'Other'
            }
        } elseif ($expectedPath) {
            # A same-named process is not enough when its executable path cannot
            # be verified while running elevated.
            return 'Other'
        }
    }
    return 'Sshd'
}

function Get-ExcludedTcpPortRanges {
    $netsh = Get-Command netsh.exe -ErrorAction SilentlyContinue
    if (-not $netsh) { return @() }

    try {
        $output = @(& $netsh.Source interface ipv4 show excludedportrange protocol=tcp 2>$null)
        return @(
            foreach ($line in $output) {
                if ([string]$line -match '^\s*(\d+)\s+(\d+)(?:\s|$)') {
                    [pscustomobject]@{ Start = [int]$Matches[1]; End = [int]$Matches[2] }
                }
            }
        )
    } catch {
        return @()
    } finally {
        # netsh is diagnostic here; its exit code must not leak into a
        # required step and turn an otherwise valid configuration into failure.
        $global:LASTEXITCODE = 0
    }
}

function Test-TcpPortExcluded {
    param([int]$Port)
    return [bool](Get-ExcludedTcpPortRanges | Where-Object { $Port -ge $_.Start -and $Port -le $_.End } | Select-Object -First 1)
}

function Get-TcpPortDiagnostic {
    param([int]$Port)

    $parts = New-Object System.Collections.Generic.List[string]
    try {
        $listeners = @(Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction Stop)
        if ($listeners.Count -eq 0) {
            [void]$parts.Add("TCP $Port listeners=none")
        } else {
            $owners = @(
                foreach ($pidValue in ($listeners | ForEach-Object OwningProcess | Sort-Object -Unique)) {
                    $process = Get-Process -Id $pidValue -ErrorAction SilentlyContinue
                    if ($process) { "$pidValue/$($process.ProcessName)" } else { "$pidValue/unknown" }
                }
            )
            [void]$parts.Add("TCP $Port listeners=$($owners -join ',')")
        }
    } catch {
        [void]$parts.Add("TCP $Port listener query failed: $($_.Exception.Message)")
    }

    $range = Get-ExcludedTcpPortRanges | Where-Object { $Port -ge $_.Start -and $Port -le $_.End } | Select-Object -First 1
    if ($range) {
        [void]$parts.Add("TCP $Port is in excluded range $($range.Start)-$($range.End)")
    } else {
        [void]$parts.Add("TCP $Port excluded-range match=none")
    }
    return ($parts -join ', ')
}

function Wait-TcpPortListenerState {
    param(
        [int]$Port,
        [string[]]$DesiredStates,
        [int]$Attempts = 15,
        [int]$DelaySeconds = 1
    )

    $state = 'unknown'
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        $state = Get-TcpPortListenerState -Port $Port
        if ($state -in $DesiredStates) { return $state }
        if ($attempt -lt $Attempts -and $DelaySeconds -gt 0) {
            Start-Sleep -Seconds $DelaySeconds
        }
    }
    return $state
}


function Get-SshdForegroundDiagnostic {
    param(
        [string]$ConfigPath = (Join-Path $env:ProgramData 'ssh\sshd_config'),
        [int]$TimeoutMs = 5000
    )

    $sshd = Get-SshdExe
    if (-not $sshd) { return 'foreground diagnostic skipped: sshd.exe not found' }
    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        return "foreground diagnostic skipped: config not found ($ConfigPath)"
    }
    if ($ConfigPath.Contains('"')) {
        return 'foreground diagnostic skipped: config path contains a quote'
    }

    $startInfo = [Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $sshd
    $startInfo.Arguments = "-D -ddd -e -f `"$ConfigPath`""
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $startInfo

    try {
        if (-not $process.Start()) { return 'foreground diagnostic failed to start sshd.exe' }
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        $stayedRunning = -not $process.WaitForExit($TimeoutMs)
        $terminated = $true
        if ($stayedRunning) {
            try { $process.Kill() } catch {}
            $terminated = $process.WaitForExit(2000)
        } else {
            # Flush redirected asynchronous output after the process handle was
            # signaled. This overload returns immediately for an exited process.
            $process.WaitForExit()
        }
        if (-not $terminated) {
            return "foreground sshd stayed running for ${TimeoutMs}ms and could not be stopped within 2000ms"
        }

        $output = @([string]$stderrTask.Result, [string]$stdoutTask.Result) -join ' '
        $output = (($output -replace '[\r\n]+', ' ') -replace '\s{2,}', ' ').Trim()
        if ($output.Length -gt 1800) { $output = '...' + $output.Substring($output.Length - 1800) }
        if ($stayedRunning) {
            return "foreground sshd stayed running for ${TimeoutMs}ms and was stopped by diagnostics; output: $(if ($output) { $output } else { 'none' })"
        }
        return "foreground sshd exit=$($process.ExitCode); output: $(if ($output) { $output } else { 'none' })"
    } catch {
        return "foreground diagnostic failed: $($_.Exception.Message)"
    } finally {
        $process.Dispose()
        $global:LASTEXITCODE = 0
    }
}

function Get-SshdRuntimeDiagnostic {
    $parts = New-Object System.Collections.Generic.List[string]
    try {
        $windows = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
        $displayVersion = [string](Get-JsonProperty -Object $windows -Name 'DisplayVersion' -Default '')
        $currentBuild = [string](Get-JsonProperty -Object $windows -Name 'CurrentBuild' -Default '')
        $updateBuildRevision = [string](Get-JsonProperty -Object $windows -Name 'UBR' -Default '')
        [void]$parts.Add("Windows=$displayVersion build=$currentBuild.$updateBuildRevision")
    } catch {
        [void]$parts.Add("Windows build query failed: $($_.Exception.Message)")
    }

    try {
        $sshd = Get-SshdExe
        if ($sshd) {
            $item = Get-Item -LiteralPath $sshd -ErrorAction Stop
            [void]$parts.Add("sshd version=$($item.VersionInfo.FileVersion) product=$($item.VersionInfo.ProductVersion) size=$($item.Length)B")
        } else {
            [void]$parts.Add('sshd version unavailable: executable not found')
        }
    } catch {
        [void]$parts.Add("sshd version query failed: $($_.Exception.Message)")
    }
    return ($parts -join ', ')
}

function Get-SshdFailureDetails {
    $details = New-Object System.Collections.Generic.List[string]
    $service = $null
    try {
        $service = Get-CimInstance Win32_Service -Filter "Name='sshd'" -ErrorAction Stop
        [void]$details.Add("service state=$($service.State), account=$($service.StartName), exit=$($service.ExitCode), service-exit=$($service.ServiceSpecificExitCode), path=$($service.PathName)")
    } catch {
        [void]$details.Add("service query failed: $($_.Exception.Message)")
    }
    try {
        $sshdPids = @(Get-Process -Name sshd -ErrorAction SilentlyContinue | ForEach-Object Id)
        $ports = if ($sshdPids.Count) {
            @(Get-NetTCPConnection -State Listen -ErrorAction Stop |
                Where-Object { $_.OwningProcess -in $sshdPids } |
                ForEach-Object LocalPort | Sort-Object -Unique)
        } else { @() }
        [void]$details.Add("sshd listener ports=$(if ($ports.Count) { $ports -join ',' } else { 'none' })")
    } catch {
        [void]$details.Add("sshd listener query failed: $($_.Exception.Message)")
    }

    $event = $null
    try {
        $event = Get-WinEvent -FilterHashtable @{
            LogName = 'OpenSSH/Operational'
            StartTime = (Get-Date).AddMinutes(-30)
        } -MaxEvents 30 -ErrorAction Stop | Where-Object { $_.Message } | Select-Object -First 1
    } catch {}
    if (-not $event) {
        try {
            $event = Get-WinEvent -FilterHashtable @{
                LogName = 'System'
                StartTime = (Get-Date).AddMinutes(-30)
            } -MaxEvents 200 -ErrorAction Stop |
                Where-Object { $_.Message -match 'sshd|OpenSSH' } |
                Select-Object -First 1
        } catch {}
    }
    if ($event) {
        $message = (([string]$event.Message -replace '[\r\n]+', ' ') -replace '\s{2,}', ' ').Trim()
        if ($message.Length -gt 700) { $message = $message.Substring(0, 700) + '...' }
        [void]$details.Add("event $($event.Id): $message")
    } else {
        [void]$details.Add('no recent OpenSSH event was found')
    }
    [void]$details.Add((Get-SshdRuntimeDiagnostic))

    try {
        $applicationEvent = Get-WinEvent -FilterHashtable @{
            LogName = 'Application'
            StartTime = (Get-Date).AddMinutes(-30)
        } -MaxEvents 300 -ErrorAction Stop |
            Where-Object { $_.Message -match 'sshd(?:\.exe)?|OpenSSH' } |
            Select-Object -First 1
        if ($applicationEvent) {
            $applicationMessage = (([string]$applicationEvent.Message -replace '[\r\n]+', ' ') -replace '\s{2,}', ' ').Trim()
            if ($applicationMessage.Length -gt 900) { $applicationMessage = $applicationMessage.Substring(0, 900) + '...' }
            [void]$details.Add("application event $($applicationEvent.Id)/$($applicationEvent.ProviderName): $applicationMessage")
        } else {
            [void]$details.Add('no recent sshd Application crash event was found')
        }
    } catch {
        [void]$details.Add("Application event query failed: $($_.Exception.Message)")
    }

    if ($script:SshPort) {
        [void]$details.Add((Get-TcpPortDiagnostic -Port $script:SshPort))
    }
    [void]$details.Add((Get-SshHostKeyDiagnostic))
    if ($service -and $service.State -eq 'Stopped') {
        [void]$details.Add((Get-SshdForegroundDiagnostic))
    } else {
        [void]$details.Add('foreground diagnostic skipped because sshd service is not stopped')
    }
    return ($details -join '; ')
}

function Assert-SshdHealthy {
    param([int]$Port, [int]$Attempts = 15, [int]$DelaySeconds = 1)

    $state = 'unknown'
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        $state = Get-TcpPortListenerState -Port $Port
        if ($state -eq 'Sshd') { break }

        $service = Get-Service -Name sshd -ErrorAction SilentlyContinue
        if ($attempt -gt 1 -and $service -and $service.Status -eq 'Stopped') { break }
        if ($attempt -lt $Attempts -and $DelaySeconds -gt 0) {
            Start-Sleep -Seconds $DelaySeconds
        }
    }
    if ($state -ne 'Sshd') {
        $details = Get-SshdFailureDetails
        throw "sshd is not listening on TCP port $Port (last observed state: $state; $details)"
    }
    if ($Port -eq 22 -and $script:PreviousSshPort -eq 222) {
        $previousState = Wait-TcpPortListenerState -Port 222 -DesiredStates @('Free', 'Other') `
            -Attempts $Attempts -DelaySeconds $DelaySeconds
        if ($previousState -eq 'Sshd') {
            throw 'sshd is still listening on the previous TCP port 222 after migration to TCP 22'
        }
    }
}

function Select-SshPort {
    $primaryListenerState = Get-TcpPortListenerState -Port 22
    $primaryExcluded = $primaryListenerState -eq 'Free' -and (Test-TcpPortExcluded -Port 22)
    $primaryState = if ($primaryExcluded) { 'Excluded' } else { $primaryListenerState }
    if ($primaryState -in @('Free', 'Sshd')) {
        $script:SshPort = 22
        if ($primaryState -eq 'Free') {
            if ((Get-TcpPortListenerState -Port 222) -eq 'Sshd') {
                $script:PreviousSshPort = 222
                Write-Log 'TCP port 22 is available; migrating SSH from TCP 222 to TCP 22'
            } else {
                Write-Log "TCP port 22 is available; configuring SSH on port $script:SshPort"
            }
        } else {
            Write-Log "TCP port 22 is already used by sshd; keeping SSH on port $script:SshPort"
        }
        return
    }

    $fallbackListenerState = Get-TcpPortListenerState -Port 222
    $fallbackExcluded = $fallbackListenerState -eq 'Free' -and (Test-TcpPortExcluded -Port 222)
    $fallbackState = if ($fallbackExcluded) { 'Excluded' } else { $fallbackListenerState }
    if ($fallbackState -in @('Free', 'Sshd')) {
        $script:SshPort = 222
        if ($fallbackState -eq 'Free') {
            $primaryReason = if ($primaryExcluded) { 'excluded by Windows' } else { 'in use by another process' }
            Write-Warn "TCP port 22 is $primaryReason; configuring SSH on port $script:SshPort"
        } else {
            Write-Log "TCP port 222 is already used by sshd; keeping SSH on port $script:SshPort"
        }
        return
    }

    throw "TCP ports 22 and 222 are unavailable (22=$primaryState, 222=$fallbackState); cannot configure SSH"
}

function Write-SshdConfigLines {
    param([string]$File, [AllowEmptyCollection()][AllowEmptyString()][string[]]$Lines)
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    Write-TextFileAtomic -Path $File -Lines $Lines -Encoding $utf8NoBom
}

function Initialize-SshTargetUsers {
    # The built-in Administrator account is identified by RID 500.  Its name
    # is localized and can also be renamed, so never assume "Administrator".
    $account = Get-CimInstance Win32_UserAccount -Filter "SID LIKE '%-500'" -ErrorAction Stop |
        Where-Object { $_.LocalAccount -and [string]$_.SID -match '-500$' } |
        Select-Object -First 1
    if (-not $account) { throw 'local built-in Administrator account (RID 500) not found' }

    $script:SshTargetUserName = [string]$account.Name
    $script:SshTargetSid = [string]$account.SID
    if ([string]::IsNullOrWhiteSpace($script:SshTargetUserName)) {
        throw 'local built-in Administrator account (RID 500) has no usable name'
    }
    $targetNameProblem = Get-SshUserNameProblem -UserName $script:SshTargetUserName
    if ($targetNameProblem) {
        throw "built-in Administrator account name cannot be used in sshd_config ($targetNameProblem): $script:SshTargetUserName"
    }

    $administratorEnabled = -not [bool]$account.Disabled
    $script:SshAdministratorState = if ($administratorEnabled) { 'already enabled' } else { 'was disabled' }
    if (-not $administratorEnabled) {
        $enableFailure = $null
        try {
            & net.exe user $script:SshTargetUserName /active:yes | Out-Null
            $enableExitCode = $LASTEXITCODE
            if ($enableExitCode -ne 0) {
                $enableFailure = "net.exe exit=$enableExitCode"
            }

            $safeTargetSid = $script:SshTargetSid.Replace("'", "''")
            $refreshedAccount = Get-CimInstance Win32_UserAccount -Filter "SID='$safeTargetSid'" -ErrorAction Stop |
                Where-Object { $_.LocalAccount -and [string]$_.SID -eq $script:SshTargetSid } |
                Select-Object -First 1
            if ($refreshedAccount -and -not $refreshedAccount.Disabled) {
                $account = $refreshedAccount
                $administratorEnabled = $true
            } elseif (-not $enableFailure) {
                $enableFailure = 'account remains disabled after net.exe returned success'
            }
        } catch {
            $enableFailure = $_.Exception.Message
        } finally {
            # This native failure is an accepted per-account downgrade.  Do
            # not let Invoke-RequiredStep treat it as a failure of the step.
            $global:LASTEXITCODE = 0
        }

        if (-not $administratorEnabled) {
            Write-Warn "Could not enable built-in Administrator '$script:SshTargetUserName' ($enableFailure); continuing with the current user only."
            $script:SshAdministratorState = "could not be enabled ($enableFailure)"
        } else {
            $script:SshAdministratorState = 'enabled by this run'
        }
    }

    $script:SshTargetUserNames = @()
    if ($administratorEnabled) {
        $script:SshTargetUserNames += $script:SshTargetUserName
    }

    if ([string]::IsNullOrWhiteSpace($SshCurrentUserName)) {
        if ($script:SshTargetUserNames.Count -eq 0) {
            throw 'no enabled SSH target account is available'
        }
        return
    }
    if ($SshCurrentUserName -ieq $script:SshTargetUserName) {
        if (-not $administratorEnabled) {
            throw "current login account is disabled: $SshCurrentUserName"
        }
        return
    }
    if ($SshCurrentUserName -match '[\s"@,*?!]') { throw 'current login username cannot be represented safely in sshd_config' }

    $safeCurrentUserName = $SshCurrentUserName.Replace("'", "''")
    $currentAccount = Get-CimInstance Win32_UserAccount -Filter "Name='$safeCurrentUserName'" -ErrorAction Stop |
        Where-Object { $_.LocalAccount } |
        Select-Object -First 1
    if (-not $currentAccount) { throw "current local login account not found: $SshCurrentUserName" }
    if ($currentAccount.Disabled) { throw "current local login account is disabled: $SshCurrentUserName" }
    $script:SshTargetUserNames += [string]$currentAccount.Name
    $script:SshTargetUserNames = @($script:SshTargetUserNames | Select-Object -Unique)
}
function Remove-DefaultAdministratorGroupMatch {
    # Windows' sshd_config_default ships with a Match Group administrators
    # block.  On OpenSSH 9.5, sshd -T -C evaluates ga_init for that block and
    # fails for the built-in Administrator account ("ga_init, unable to resolve
    # user administrator"), which makes the script drop a valid target.  The
    # script writes per-user Match blocks with the same AuthorizedKeysFile, so
    # remove only the exact unmodified Windows default block and leave any
    # customized operator block alone.
    param([string]$File)

    if (-not (Test-Path -LiteralPath $File -PathType Leaf)) { throw "sshd_config not found: $File" }
    $lines = @([IO.File]::ReadAllLines($File))
    $kept = New-Object System.Collections.Generic.List[string]
    $removed = 0
    $index = 0
    while ($index -lt $lines.Count) {
        if ($lines[$index] -match '^\s*Match\s+Group\s+"?administrators"?\s*$') {
            $next = $index + 1
            $options = New-Object System.Collections.Generic.List[string]
            while ($next -lt $lines.Count -and $lines[$next] -notmatch '^\s*Match(?:\s|$)') {
                $trimmed = $lines[$next].Trim()
                if ($trimmed -and -not $trimmed.StartsWith('#')) { $options.Add($trimmed) }
                $next++
            }
            $isDefault = $options.Count -eq 1 -and
                $options[0] -match '^AuthorizedKeysFile\s+"?__PROGRAMDATA__/ssh/administrators_authorized_keys"?\s*$'
            if ($isDefault) {
                $removed++
                $index = $next
                continue
            }
        }
        $kept.Add($lines[$index])
        $index++
    }
    if ($removed -gt 0) {
        Write-SshdConfigLines -File $File -Lines $kept.ToArray()
        Write-Log 'Removed the Windows default Match Group administrators block; target users use managed Match User blocks'
    }
}

function Set-TargetUsersAuthorizedKeysMatch {
    param([string]$File, [string[]]$UserNames)

    if (-not (Test-Path -LiteralPath $File -PathType Leaf)) { throw "sshd_config not found: $File" }
    Remove-DefaultAdministratorGroupMatch -File $File
    $normalizedUsers = New-Object 'System.Collections.Generic.List[string]'
    $seenUsers = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($userName in $UserNames) {
        if ([string]::IsNullOrWhiteSpace($userName) -or $userName -match '[\s"@,*?!]') {
            throw 'SSH target username cannot be represented safely in sshd_config'
        }
        # Preserve the account spelling returned by Windows.  Win32-OpenSSH
        # uses the value from -C user= for account lookup on Windows and can
        # reject a case-folded built-in account (e.g. `administrator` when
        # the actual RID-500 account is `Administrator`).
        $trimmedUserName = $userName.Trim()
        if ($seenUsers.Add($trimmedUserName)) { [void]$normalizedUsers.Add($trimmedUserName) }
    }
    $normalizedUsers = @($normalizedUsers)
    if ($normalizedUsers.Count -eq 0) {
        throw 'no SSH target users were provided'
    }

    $begin = $script:ManagedUserBlockBegin
    $end = $script:ManagedUserBlockEnd
    $kept = New-Object System.Collections.Generic.List[string]
    $inside = $false
    foreach ($line in [IO.File]::ReadAllLines($File)) {
        if ($line -eq $begin) {
            if ($inside) { throw 'nested managed current-user Match block' }
            $inside = $true
            continue
        }
        if ($line -eq $end) {
            if (-not $inside) { throw 'orphaned managed current-user Match end marker' }
            $inside = $false
            continue
        }
        if (-not $inside) { $kept.Add($line) }
    }
    if ($inside) { throw 'unterminated managed current-user Match block' }

    $block = New-Object System.Collections.Generic.List[string]
    $block.Add($begin)
    foreach ($userName in $normalizedUsers) {
        $block.Add(('Match User "{0}"' -f $userName))
        $block.Add('    AuthorizedKeysFile __PROGRAMDATA__/ssh/administrators_authorized_keys')
        $block.Add('    KbdInteractiveAuthentication no')
    }
    $block.Add($end)
    $keptLines = @($kept)
    $matchIndex = -1
    for ($i = 0; $i -lt $keptLines.Count; $i++) {
        if ($keptLines[$i] -match '^\s*Match(?:\s|$)') { $matchIndex = $i; break }
    }
    if ($matchIndex -lt 0) {
        $result = $keptLines + @($block)
    } else {
        $before = if ($matchIndex -gt 0) { @($keptLines[0..($matchIndex - 1)]) } else { @() }
        $after = @($keptLines[$matchIndex..($keptLines.Count - 1)])
        $result = $before + @($block) + $after
    }
    Write-SshdConfigLines -File $File -Lines $result
}

function Remove-UnresolvableSshTargetUsers {
    param(
        [string]$SshdPath,
        [string]$ConfigPath,
        [int]$Port
    )

    if (-not $SshdPath) { throw 'sshd.exe not found; cannot validate SSH target users' }
    $users = @(Get-SshConfigUserNames)
    if (-not $users.Count) { throw 'no SSH target users are available for validation' }

    $resolvable = New-Object System.Collections.Generic.List[string]
    $skipped = New-Object System.Collections.Generic.List[string]
    foreach ($userName in $users) {
        $context = Get-SshdConnectionContext -UserName $userName -TailscaleIp $script:ValidatedTailscaleIp -Port $Port
        $previousErrorPreference = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $output = @(& $SshdPath -T -f $ConfigPath -C $context 2>&1)
            $exitCode = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $previousErrorPreference
            $global:LASTEXITCODE = 0
        }
        if ($exitCode -eq 0) {
            $resolvable.Add($userName)
            continue
        }
        $detail = (($output | ForEach-Object { "$_" }) -join ' ') -replace '\s{2,}', ' '
        if ($detail -match 'unable to resolve user|ga_init') {
            $skipped.Add($userName)
            Write-Warn "Skipping SSH target user '$userName': Windows OpenSSH cannot resolve the account ($detail)"
            continue
        }
        throw "sshd -T -C failed for target user '${userName}': $detail"
    }

    if (-not $resolvable.Count) {
        throw 'none of the SSH target users can be resolved by Windows OpenSSH'
    }
    if ($skipped.Count) {
        $script:SkippedSshTargetUsers = @($skipped)
        $script:SshTargetUserNames = @($resolvable)
        Set-ManagedSshdConfig -File $ConfigPath -Port $Port -UserNames @($resolvable)
        Set-SshdConfigAcl -Path $ConfigPath
        Write-Log "Removed unresolvable SSH target users: $($skipped -join ', ')"
    }
}

function Get-SshConfigUserNames {
    $sourceNames = if ($script:SshTargetUserNames.Count) {
        @($script:SshTargetUserNames)
    } else {
        @($SshTargetUserName, $SshCurrentUserName)
    }
    $result = New-Object 'System.Collections.Generic.List[string]'
    $seenUsers = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($userName in $sourceNames) {
        if ([string]::IsNullOrWhiteSpace($userName)) { continue }
        $nameProblem = Get-SshUserNameProblem -UserName $userName
        if ($nameProblem) { throw "SSH target username cannot be used in sshd_config ($nameProblem): $userName" }
        # Keep the canonical Windows account name for AllowUsers, Match User,
        # diagnostics, and the sshd -T -C validation context.
        $trimmedUserName = $userName.Trim()
        if ($seenUsers.Add($trimmedUserName)) { [void]$result.Add($trimmedUserName) }
    }
    return @($result)
}

function Initialize-SshdConfig {
    param([string]$ConfigPath, [string]$TemplatePath)

    if (Test-Path -LiteralPath $ConfigPath -PathType Leaf) { return }
    if (-not (Test-Path -LiteralPath $TemplatePath -PathType Leaf)) {
        throw "OpenSSH default configuration template not found: $TemplatePath"
    }

    $configDirectory = Split-Path -Parent $ConfigPath
    New-Item -ItemType Directory -Path $configDirectory -Force -ErrorAction Stop | Out-Null
    Copy-Item -LiteralPath $TemplatePath -Destination $ConfigPath -ErrorAction Stop
    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        throw "failed to create sshd_config from default template: $ConfigPath"
    }
    Write-Log "Created missing sshd_config from OpenSSH default template"
}

function Set-SshHostPrivateKeyAcl {
    param([Parameter(Mandatory)][string]$Path)

    Set-RestrictedSshPathAcl -Path $Path
}

function Get-SshHostKeyDiagnostic {
    $sshDir = Join-Path $env:ProgramData 'ssh'
    $keys = @(Get-ChildItem -LiteralPath $sshDir -Filter 'ssh_host_*_key' -File -ErrorAction SilentlyContinue)
    if ($keys.Count -eq 0) { return 'host private keys=none' }

    $items = @(
        foreach ($key in $keys) {
            try {
                $acl = Get-Acl -LiteralPath $key.FullName -ErrorAction Stop
                "$($key.Name):$($key.Length)B owner=$($acl.Owner) inherited=$(-not $acl.AreAccessRulesProtected)"
            } catch {
                "$($key.Name):$($key.Length)B ACL-error=$($_.Exception.Message)"
            }
        }
    )
    return "host private keys=$($items -join ', ')"
}

function Initialize-SshHostKeys {
    $sshDir = Join-Path $env:ProgramData 'ssh'

    $keygen = Get-Command ssh-keygen.exe -ErrorAction SilentlyContinue
    if (-not $keygen) {
        $installRoot = Get-OpenSshInstallRoot
        $candidate = Join-Path $installRoot 'ssh-keygen.exe'
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            $keygen = [pscustomobject]@{ Source = $candidate }
        }
    }
    if (-not $keygen) {
        Write-Warn 'ssh-keygen.exe not found; leaving host key generation to the sshd service.'
        return
    }

    Write-Log 'Ensuring all OpenSSH host keys exist...'
    & $keygen.Source -A | Out-Null
    Assert-NativeCommandSucceeded 'ssh-keygen -A host key generation'

    $keys = @(Get-ChildItem -LiteralPath $sshDir -Filter 'ssh_host_*_key' -File -ErrorAction Stop)
    if ($keys.Count -eq 0) { throw 'ssh-keygen -A completed, but no SSH host private key exists' }
    foreach ($key in $keys) {
        Set-SshHostPrivateKeyAcl -Path $key.FullName
    }
}

function Assert-SshdConfigValid {
    param([string]$ConfigPath = (Join-Path $env:ProgramData 'ssh\sshd_config'))

    $sshd = Get-SshdExe
    if (-not $sshd) { throw 'sshd.exe not found; cannot validate sshd_config' }

    $previousErrorPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = @(& $sshd -t -f $ConfigPath 2>&1)
        $exitCode = $global:LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousErrorPreference
    }
    if ($exitCode -ne 0) {
        $detail = (($output | ForEach-Object { "$_" }) -join ' ') -replace '\s{2,}', ' '
        if ($detail.Length -gt 700) { $detail = $detail.Substring(0, 700) + '...' }
        if (-not $detail) { $detail = 'no diagnostic output' }
        throw "sshd config validation failed using '$sshd' (exit=$exitCode): $detail"
    }
}

function Invoke-OpenSshOperation {
    param(
        [string]$Description,
        [scriptblock]$Action
    )

    try {
        & $Action
    } catch {
        throw "$Description`: $($_.Exception.Message)"
    }
}

function Test-OpenSshServerInstalled {
    $sshd = Get-SshdExe
    $service = Get-Service -Name sshd -ErrorAction SilentlyContinue
    return [bool]($sshd -and $service)
}


function Get-OpenSshInstallServices {
    return @(Get-CimInstance Win32_Service -Filter "Name='TrustedInstaller' OR Name='wuauserv' OR Name='BITS'" -ErrorAction Stop)
}

function Get-OpenSshInstallDiagnostics {
    $details = New-Object System.Collections.Generic.List[string]
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $details.Add("OS=$($os.Caption); Version=$($os.Version); Build=$($os.BuildNumber); Architecture=$($os.OSArchitecture)")
    } catch { $details.Add("OS query failed: $($_.Exception.Message)") }
    $details.Add("PowerShell=$($PSVersionTable.PSVersion); Is64BitProcess=$([Environment]::Is64BitProcess)")
    $dism = Get-NativeSystemPath 'dism.exe'
    try {
        $version = (Get-Item -LiteralPath $dism -ErrorAction Stop).VersionInfo.FileVersion
        $details.Add("DISM=$dism; Version=$version")
    } catch { $details.Add("DISM=$dism; unavailable: $($_.Exception.Message)") }
    try {
        $services = @(Get-OpenSshInstallServices)
        foreach ($name in @('TrustedInstaller', 'wuauserv', 'BITS')) {
            $service = $services | Where-Object Name -eq $name
            if ($service) {
                $details.Add("Service=$name; State=$($service.State); StartMode=$($service.StartMode); ExitCode=$($service.ExitCode)")
            } else { $details.Add("Service=$name; Missing") }
        }
    } catch { $details.Add("Service query failed: $($_.Exception.Message)") }
    return $details -join "`n"
}

function Get-OpenSshInstallError {
    param([System.Management.Automation.ErrorRecord]$Record)
    $parts = New-Object System.Collections.Generic.List[string]
    $parts.Add("$($Record.Exception.Message) [ErrorId=$($Record.FullyQualifiedErrorId)]")
    $exception = $Record.Exception
    while ($exception) {
        $parts.Add(('HRESULT=0x{0:X8}' -f $exception.HResult))
        if ($exception -is [System.ComponentModel.Win32Exception]) {
            $parts.Add("Win32=$($exception.NativeErrorCode)")
        }
        $exception = $exception.InnerException
    }
    return $parts -join '; '
}

function Write-OpenSshInstallLog {
    param([string]$Text)
    if (-not $script:OpenSshInstallLog) { return }
    try {
        Add-Content -LiteralPath $script:OpenSshInstallLog -Value $Text -Encoding UTF8 -ErrorAction Stop
    } catch { Write-Warn "Could not write OpenSSH install log: $($_.Exception.Message)" }
}

function Repair-OpenSshInstallServices {
    # Only disabled installation services are changed; normal demand-start services are left alone.
    $disabled = @(Get-OpenSshInstallServices | Where-Object StartMode -eq 'Disabled')
    foreach ($service in $disabled) {
        $name = $service.Name
        $state = if ($service.PSObject.Properties['State']) { $service.State } else { $null }
        $script:OpenSshServiceStateChanges.Add([pscustomobject]@{
            Name      = $name
            StartMode = $service.StartMode
            State     = $state
        })
        Write-Warn "Temporarily restoring installation service '$name' from Disabled to Manual."
        Write-OpenSshInstallLog "Service repair: $name; Disabled -> Manual (restored after setup)"
        Set-Service -Name $name -StartupType Manual -ErrorAction Stop
        Start-Service -Name $name -ErrorAction Stop
    }
    return $disabled.Count
}

function Restore-OpenSshInstallServices {
    # Windows PowerShell 5.1 throws "Argument types do not match" when @(...)
    # wraps a New-Object List[object].  ToArray() avoids that adapter bug.
    $changes = $script:OpenSshServiceStateChanges.ToArray()
    if (-not $changes.Count) { return 0 }

    $errors = New-Object System.Collections.Generic.List[string]
    foreach ($change in $changes) {
        try {
            $service = Get-Service -Name $change.Name -ErrorAction Stop
            $startType = if ($change.StartMode -eq 'Auto') { 'Automatic' } else { $change.StartMode }
            Set-Service -Name $change.Name -StartupType $startType -ErrorAction Stop
            if ($change.State -eq 'Stopped' -and $service.Status -ne 'Stopped') {
                Stop-Service -Name $change.Name -Force -ErrorAction Stop
            } elseif ($change.State -eq 'Running' -and $service.Status -ne 'Running') {
                Start-Service -Name $change.Name -ErrorAction Stop
            }
            Write-OpenSshInstallLog "Service restore: $($change.Name); $($change.StartMode)/$($change.State)"
        } catch {
            $errors.Add("$($change.Name): $($_.Exception.Message)")
        }
    }
    $script:OpenSshServiceStateChanges.Clear()
    if ($errors.Count) {
        throw "Could not restore installation service state: $($errors -join '; ')"
    }
    return $changes.Count
}

function Invoke-OpenSshDismInstall {
    param([string]$CapabilityName)
    $dism = Get-NativeSystemPath 'dism.exe'
    if (-not (Test-Path -LiteralPath $dism -PathType Leaf)) {
        throw "Native Windows DISM was not found: $dism"
    }
    $previousErrorPreference = $ErrorActionPreference
    try {
        # Windows PowerShell can otherwise turn native stderr into a terminating error.
        $ErrorActionPreference = 'Continue'
        $output = @(& $dism /Online /Add-Capability "/CapabilityName:$CapabilityName" /NoRestart 2>&1)
        $exitCode = $global:LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousErrorPreference
    }
    Write-OpenSshInstallLog ("DISM exit=$exitCode`n" + (($output | ForEach-Object { "$_" }) -join "`n"))
    $global:LASTEXITCODE = 0
    if ($exitCode -notin @(0, 3010)) {
        $detail = (($output | Select-Object -Last 12 | ForEach-Object { "$_" }) -join ' ')
        $hint = if ($exitCode -eq 87) {
            ' Check Windows/DISM support and servicing provider load failures in DISM.log; error 87 alone does not prove Windows is too old.'
        } else { '' }
        throw "DISM failed (exit=$exitCode): $detail$hint"
    }
    return [pscustomobject]@{ RestartNeeded = ($exitCode -eq 3010) }
}

function Install-OpenSshServerFromGitHub {
    # Last-resort path when Windows servicing (Add-WindowsCapability + DISM) is
    # broken (e.g. 0x80080005, wuauserv ExitCode=126).  Downloads the official
    # Win32-OpenSSH MSI from the PowerShell/Win32-OpenSSH GitHub releases, which
    # installs sshd without touching Windows Update or TrustedInstaller at all.
    $arch = switch (Get-TailscaleMsiArchitecture) {
        'amd64' { 'Win64' }
        'arm64' { 'ARM64' }
        default { 'Win32' }
    }
    # Release assets carry a version suffix, e.g. OpenSSH-Win64-v10.4.0.0.msi.
    $assetPattern = "^OpenSSH-$arch(?:-v[\d.]+)?\.msi$"
    $apiUrl  = 'https://api.github.com/repos/PowerShell/Win32-OpenSSH/releases/latest'
    $msiPath = New-SecureSetupTempPath '.msi'
    $msiLog  = New-SecureSetupTempPath '.log'

    Write-Log "Fetching Win32-OpenSSH release metadata from GitHub..."
    try {
        $releaseJson = Invoke-WebRequest -Uri $apiUrl -UseBasicParsing `
            -Headers @{ 'User-Agent' = 'SETUP.ps1' } -ErrorAction Stop
    } catch {
        throw "GitHub release metadata fetch failed: $($_.Exception.Message)"
    }
    $release = $releaseJson.Content | ConvertFrom-Json
    $asset = $release.assets | Where-Object { $_.name -match $assetPattern } | Select-Object -First 1
    if (-not $asset) {
        throw "Win32-OpenSSH MSI asset for $arch not found in GitHub release $($release.tag_name)"
    }
    $downloadUrl = [string]$asset.browser_download_url

    Write-Log "Downloading Win32-OpenSSH MSI from GitHub ($downloadUrl)..."
    try {
        Invoke-WebRequest -Uri $downloadUrl -OutFile $msiPath -UseBasicParsing -ErrorAction Stop
    } catch {
        throw "Win32-OpenSSH MSI download failed: $($_.Exception.Message)"
    }

    # Same trust rule as the Tailscale installers: never run an unsigned or
    # wrongly signed installer.
    Assert-AuthenticodeSignedInstaller -Path $msiPath `
        -SubjectPattern '(^|,\s*)CN=Microsoft Corporation(?:,|$)' -Label 'Win32-OpenSSH MSI'

    $msiexec = Get-NativeMsiexec
    Write-Log "Installing Win32-OpenSSH via MSI..."
    try {
        $p = Start-Process -FilePath $msiexec -Wait -PassThru -ArgumentList @(
            '/i', ('"' + $msiPath + '"'),
            'ADDLOCAL=Server',
            '/quiet', '/norestart',
            '/l*v', ('"' + $msiLog + '"')
        )
        if ($p.ExitCode -notin @(0, 3010)) {
            throw "Win32-OpenSSH MSI installer exited with code $($p.ExitCode) (log: $msiLog)"
        }
        $script:OpenSshRestartNeeded = ($p.ExitCode -eq 3010)
    } catch {
        throw "Win32-OpenSSH MSI install failed: $($_.Exception.Message)"
    } finally {
        Remove-Item -LiteralPath $msiPath -Force -ErrorAction SilentlyContinue
        $global:LASTEXITCODE = 0
    }
    Write-OpenSshInstallLog "Win32-OpenSSH GitHub MSI install completed; RestartNeeded=$script:OpenSshRestartNeeded"
}

function Install-OpenSshServerCapability {
    $capabilityName = 'OpenSSH.Server~~~~0.0.1.0'
    $script:OpenSshRestartNeeded = $false
    $script:OpenSshInstallLog = $null

    if (Test-OpenSshServerInstalled) {
        Write-Log 'OpenSSH Server already installed, skipping'
        return
    }

    $script:OpenSshInstallLog = Join-Path $env:TEMP ("openssh-install-{0}.log" -f [guid]::NewGuid().ToString('N'))
    $diagnostics = Get-OpenSshInstallDiagnostics
    Write-Log "OpenSSH installation preflight:`n$diagnostics"
    Write-OpenSshInstallLog $diagnostics
    $failures = New-Object System.Collections.Generic.List[string]
    try {
        $capability = $null
        try {
            $capability = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' -ErrorAction Stop |
                Select-Object -First 1
        } catch {
            $detail = Get-OpenSshInstallError $_
            Write-Warn "Windows capability query failed; trying installation directly: $detail"
            Write-OpenSshInstallLog "Capability query: $detail"
        }

        if ($capability -and $capability.State -eq 'Installed') {
            throw 'Windows reports OpenSSH Server as installed, but sshd.exe or the sshd service is missing'
        }
        if ($capability -and [string]$capability.State -in @('InstallPending', 'UninstallPending')) {
            $script:OpenSshRestartNeeded = $true
            throw '[REBOOT REQUIRED] OpenSSH capability has a pending operation. Restart Windows and rerun SETUP.ps1.'
        }

        Write-Log 'Installing OpenSSH Server...'
        $result = $null
        for ($attempt = 1; $attempt -le 2; $attempt++) {
            try {
                $result = Add-WindowsCapability -Online -Name $capabilityName -ErrorAction Stop
                break
            } catch {
                $detail = Get-OpenSshInstallError $_
                $failures.Add("Add-WindowsCapability attempt $attempt`: $detail")
                Write-OpenSshInstallLog $failures[$failures.Count - 1]
                try {
                    $disabled = @(Get-OpenSshInstallServices | Where-Object StartMode -eq 'Disabled')
                } catch {
                    throw "Cannot diagnose installation services: $(Get-OpenSshInstallError $_)"
                }
                if ($attempt -eq 1 -and $disabled.Count -gt 0) {
                    $null = Repair-OpenSshInstallServices
                    Write-Warn 'Installation services repaired; retrying OpenSSH installation once.'
                    continue
                }
                if ($disabled.Count -gt 0 -or $detail -match '0x80070422|Win32=1058\b') {
                    throw 'Installation services remain unavailable. Check service dependencies and organizational policy; DISM would use the same servicing infrastructure.'
                }
                Write-Warn "Capability installation failed; trying native Windows DISM: $detail"
                $result = Invoke-OpenSshDismInstall -CapabilityName $capabilityName
                break
            }
        }

        $script:OpenSshRestartNeeded = [bool]($result -and $result.RestartNeeded)
        Write-OpenSshInstallLog "Installation completed; RestartNeeded=$script:OpenSshRestartNeeded"
        $global:LASTEXITCODE = 0
        Update-ProcessPath
        if ($script:OpenSshRestartNeeded) {
            Write-Warn 'OpenSSH installation succeeded and Windows requested a restart. No automatic restart will be performed.'
            if (-not (Test-OpenSshServerInstalled)) {
                throw '[REBOOT REQUIRED] OpenSSH installation succeeded, but sshd is not available yet. Restart Windows and rerun SETUP.ps1.'
            }
        }
        $null = Wait-ServiceRegistered -Name sshd
        if (-not (Get-SshdExe)) {
            throw 'OpenSSH Server installation completed, but sshd.exe was not found'
        }
    } catch {
        $failure = Get-OpenSshInstallError $_
        # If both Add-WindowsCapability and DISM failed (e.g. 0x80080005 —
        # Windows servicing infrastructure unavailable), try the Win32-OpenSSH
        # GitHub MSI which installs sshd entirely without Windows Update/DISM.
        $rebootRequired = $failure -match '\[REBOOT REQUIRED\]'
        $servicesDown   = $failure -match '0x80080005|0x80070422|Win32=1058\b|servicing infrastructure unavailable'
        if (-not $rebootRequired -and $servicesDown) {
            Write-Warn "Windows servicing unavailable ($failure); trying Win32-OpenSSH GitHub MSI as last resort."
            try {
                Install-OpenSshServerFromGitHub
                $global:LASTEXITCODE = 0
                Update-ProcessPath
                $null = Wait-ServiceRegistered -Name sshd
                if (-not (Get-SshdExe)) {
                    throw 'Win32-OpenSSH GitHub MSI installed, but sshd.exe was not found'
                }
                return
            } catch {
                $githubFailure = Get-OpenSshInstallError $_
                Write-Warn "Win32-OpenSSH GitHub MSI also failed: $githubFailure"
                $failure = "$failure; GitHub MSI fallback: $githubFailure"
            }
        }
        $diagnostics = Get-OpenSshInstallDiagnostics
        $history = if ($failures) { ($failures -join "`n") + "`n" } else { '' }
        $message = "$history$failure`n$diagnostics`nInstall log: $script:OpenSshInstallLog`nServicing log: $env:WINDIR\Logs\DISM\dism.log"
        Write-OpenSshInstallLog $message
        throw $message
    } finally {
        try {
            $null = Restore-OpenSshInstallServices
        } catch {
            Write-Warn "Could not restore installation service state: $($_.Exception.Message)"
            Write-OpenSshInstallLog "Service restore failed: $($_.Exception.Message)"
        }
    }
}

function Enable-OpenSSHServer {
    Invoke-OpenSshOperation 'Validate Windows Firewall profiles' {
        Assert-FirewallProfilesEnabled -TailscaleIp $script:ValidatedTailscaleIp
    }
    Invoke-OpenSshOperation 'OpenSSH capability detection/installation' {
        Install-OpenSshServerCapability
    }

    $cfg = Join-Path $env:ProgramData 'ssh\sshd_config'
    $defaultCfg = Join-Path (Get-OpenSshInstallRoot) 'sshd_config_default'
    $configHashBefore = Get-FileContentHash -Path $cfg
    Invoke-OpenSshOperation 'Initialize and write sshd_config' {
        Initialize-SshdConfig -ConfigPath $cfg -TemplatePath $defaultCfg
        Select-SshPort
        Set-ManagedSshdConfig -File $cfg -Port $SshPort -UserNames (Get-SshConfigUserNames)
        Set-SshdConfigAcl -Path $cfg
    }

    Invoke-OpenSshOperation 'Generate host keys and validate sshd_config' {
        Initialize-SshHostKeys
        Remove-UnresolvableSshTargetUsers -SshdPath (Get-SshdExe) -ConfigPath $cfg -Port $SshPort
        Assert-SshdConfigValid
    }

    Invoke-OpenSshOperation 'Configure and start the sshd service' {
        $null = Wait-ServiceRegistered -Name sshd
        Set-Service -Name sshd -StartupType Automatic -ErrorAction Stop

        try {
            Update-SshdServiceForConfigChange -ConfigPath $cfg -Port $SshPort -PreviousHash $configHashBefore
            Assert-SshdHealthy -Port $SshPort
        } catch {
            $initialFailure = $_.Exception.Message
            $initialDetails = Get-SshdFailureDetails
            if ($initialDetails) {
                $initialFailure = "$initialFailure; diagnostics: $initialDetails"
            }
            Write-Warn "Initial sshd start failed; rebuilding sshd_config from the Windows default template: $initialFailure"
            try {
                $service = Get-Service -Name sshd -ErrorAction SilentlyContinue
                if ($service -and $service.Status -ne 'Stopped') {
                    Stop-Service -Name sshd -Force -ErrorAction SilentlyContinue
                }
                $stoppedState = Wait-ServiceState -Name sshd -DesiredState 'Stopped'
                if ($stoppedState -ne 'Stopped') {
                    throw "sshd service did not reach Stopped before retry (state=$stoppedState)"
                }
                $listenerState = Wait-TcpPortListenerState -Port $SshPort -DesiredStates @('Free', 'Other')
                if ($listenerState -eq 'Sshd') {
                    throw "an sshd process is still listening on TCP port $SshPort before retry"
                }
                if ($listenerState -eq 'Other') {
                    throw "TCP port $SshPort was taken by another process before sshd retry"
                }

                $backup = Repair-SshdConfigFromDefault -ConfigPath $cfg -TemplatePath $defaultCfg `
                    -Port $SshPort -UserNames (Get-SshConfigUserNames)
                Write-Warn "Previous sshd_config was preserved at $backup"
                Initialize-SshHostKeys
                Assert-SshdConfigValid -ConfigPath $cfg
                Update-SshdServiceForConfigChange -ConfigPath $cfg -Port $SshPort -PreviousHash $null
                Assert-SshdHealthy -Port $SshPort
            } catch {
                $repairFailure = $_.Exception.Message
                $repairDetails = Get-SshdFailureDetails
                if ($repairDetails) {
                    $repairFailure = "$repairFailure; diagnostics: $repairDetails"
                }
                throw "automatic clean-config retry failed (initial: $initialFailure; retry: $repairFailure)"
            }
        }
        $script:SshdConfigPrepared = $true
    }

    Invoke-OpenSshOperation 'Create the OpenSSH firewall rule' {
        $ruleName = 'OpenSSH-Server-In-TCP'
        $rule = Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue
        if ($rule) {
            Remove-NetFirewallRule -Name $ruleName -ErrorAction Stop
        }
        $ranges = Get-TailscaleFirewallRanges
        Write-Log "Creating inbound firewall rule (TCP $SshPort from $($ranges -join ', '))..."
        New-NetFirewallRule -Name $ruleName -DisplayName 'OpenSSH Server (sshd)' `
            -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort $SshPort `
            -Profile Any -RemoteAddress $ranges | Out-Null
    }

    # The managed rule is not the only way this port can be reachable: report
    # any other enabled inbound rule that exposes it to something wider than
    # the tailnet instead of silently leaving the machine open.
    $script:SshFirewallExposureProblems = @(Get-SshFirewallExposureProblems -Port $SshPort -ManagedRuleName 'OpenSSH-Server-In-TCP' -TailscaleIp $script:ValidatedTailscaleIp)
    foreach ($exposure in $script:SshFirewallExposureProblems) {
        Write-Warn "Another firewall rule exposes the SSH port: $exposure"
    }
    if ($script:SshFirewallExposureProblems.Count -and -not $script:AllowPublicSshExposure) {
        throw "Refusing to report success while TCP $SshPort is exposed beyond the tailnet. Remove the other rule(s) or rerun with -AllowPublicSshExposure."
    }
}

function Get-SshdConfigSections {
    # sshd_config is a global section followed by any number of Match blocks.
    # Only the global section may be edited as a global option with "first
    # occurrence wins" semantics, so keep the two parts apart.
    param([string[]]$Lines)

    $matchIndex = -1
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        if ($Lines[$i] -match '^\s*Match(?:\s|$)') { $matchIndex = $i; break }
    }
    if ($matchIndex -lt 0) {
        return [pscustomobject]@{
            Global = @($Lines)
            Conditional = @()
        }
    }
    # The managed Match block begins with a marker comment immediately before
    # its first Match line.  Keep that marker in Conditional so the unmanaged-
    # line filter can recognize and ignore the whole managed block.
    $conditionalStart = $matchIndex
    for ($i = $matchIndex - 1; $i -ge 0; $i--) {
        if ([string]::IsNullOrWhiteSpace($Lines[$i])) { continue }
        if ($Lines[$i] -eq $script:ManagedUserBlockBegin) { $conditionalStart = $i }
        break
    }
    $globalLines = if ($conditionalStart -gt 0) { @($Lines[0..($conditionalStart - 1)]) } else { @() }
    return [pscustomobject]@{
        Global = $globalLines
        Conditional = @($Lines[$conditionalStart..($Lines.Count - 1)])
    }
}

function Get-SshdUnmanagedConditionalLines {
    # Conditional entries this script does not own.  Options inside the managed
    # block are written on purpose and must not raise a warning.
    param([string[]]$Lines)

    $result = New-Object System.Collections.Generic.List[string]
    $insideManagedBlock = $false
    foreach ($line in @($Lines)) {
        if ($line -eq $script:ManagedUserBlockBegin) { $insideManagedBlock = $true; continue }
        if ($line -eq $script:ManagedUserBlockEnd) { $insideManagedBlock = $false; continue }
        if ($insideManagedBlock) { continue }
        $result.Add($line)
    }
    return @($result)
}

function Set-SshdOption {
    # Writes a global option at the top of the file (first occurrence wins) and
    # leaves a same-named option inside a Match block untouched so an operator
    # keeps whatever they configured there.
    param([string]$File, [string]$Key, [string]$Value)
    if (-not (Test-Path -LiteralPath $File -PathType Leaf)) {
        throw "sshd_config not found, refusing to skip option '$Key': $File"
    }
    $sections = Get-SshdConfigSections -Lines @([IO.File]::ReadAllLines($File))
    $pattern = "^\s*$([regex]::Escape($Key))\s+"
    $kept = @($sections.Global | Where-Object { $_ -notmatch $pattern })

    $conditionalMatches = @(
        Get-SshdUnmanagedConditionalLines -Lines $sections.Conditional |
            Where-Object { $_ -match $pattern }
    )
    if ($conditionalMatches.Count) {
        Write-Warn "sshd_config sets '$Key' inside a Match block; the global '$Key $Value' is the one in effect."
    }

    Write-SshdConfigLines -File $File -Lines (@("$Key $Value") + $kept + $sections.Conditional)
}

function Remove-SshdOption {
    # Disables a global option by commenting it out instead of deleting it, so
    # the previous value stays visible and can be restored by hand.  A
    # same-named option inside a Match block is left untouched.
    # -Discard removes the option without leaving a comment; it is meant for
    # options the caller rewrites immediately (an old alias, for example), where
    # a comment would only add noise on every run.
    param([string]$File, [string]$Key, [switch]$Discard)
    if (-not (Test-Path -LiteralPath $File -PathType Leaf)) {
        throw "sshd_config not found, refusing to remove option '$Key': $File"
    }
    $sections = Get-SshdConfigSections -Lines @([IO.File]::ReadAllLines($File))
    $pattern = "^\s*$([regex]::Escape($Key))(?:\s|$)"
    $commentPrefix = "$script:DisabledOptionCommentPrefix$Key "

    $updated = New-Object System.Collections.Generic.List[string]
    $disabled = 0
    # One comment per option keeps the original value visible and keeps the
    # file stable: a later run finds nothing active to disable and adds nothing.
    $alreadyRecorded = @(
        $sections.Global | Where-Object { $_.StartsWith($commentPrefix, [StringComparison]::Ordinal) }
    ).Count -gt 0
    foreach ($line in @($sections.Global)) {
        if ($line -match $pattern) {
            $disabled++
            if (-not $Discard -and -not $alreadyRecorded) { $updated.Add("$commentPrefix$line") }
            continue
        }
        $updated.Add($line)
    }

    $conditionalMatches = @(
        Get-SshdUnmanagedConditionalLines -Lines $sections.Conditional |
            Where-Object { $_ -match $pattern }
    )
    if ($conditionalMatches.Count) {
        Write-Warn "sshd_config sets '$Key' inside a Match block; leaving that entry untouched."
    }

    if ($disabled -gt 0) {
        Write-SshdConfigLines -File $File -Lines (@($updated) + $sections.Conditional)
    }
}

function Set-ManagedSshdConfig {
    param([string]$File, [int]$Port, [string[]]$UserNames)

    Remove-SshdOption -File $File -Key 'ListenAddress'
    # sshd listens on both families; the firewall rule restrict both to the
    # tailnet instead of hiding the IPv6 listener behind AddressFamily inet.
    Set-SshdOption -File $File -Key 'AddressFamily' -Value 'any'
    Set-SshdOption -File $File -Key 'Port' -Value $Port
    Set-SshdOption -File $File -Key 'PasswordAuthentication' -Value 'no'

    # ChallengeResponseAuthentication is a deprecated alias.  Modern Windows
    # OpenSSH uses KbdInteractiveAuthentication, so remove the old alias rather
    # than writing a directive that newer servers may reject.
    Remove-SshdOption -File $File -Key 'ChallengeResponseAuthentication' -Discard
    Set-SshdOption -File $File -Key 'KbdInteractiveAuthentication' -Value 'no'
    Set-SshdOption -File $File -Key 'PubkeyAuthentication' -Value 'yes'
    Set-SshdOption -File $File -Key 'PermitRootLogin' -Value 'prohibit-password'
    Set-SshdOption -File $File -Key 'AllowTcpForwarding' -Value 'no'
    Set-SshdOption -File $File -Key 'AllowAgentForwarding' -Value 'no'
    Set-SshdOption -File $File -Key 'PermitTunnel' -Value 'no'
    Remove-SshdOption -File $File -Key 'DenyUsers'
    Remove-SshdOption -File $File -Key 'DenyGroups'
    Remove-SshdOption -File $File -Key 'AllowGroups'
    Set-SshdOption -File $File -Key 'AllowUsers' -Value ($UserNames -join ' ')
    Set-TargetUsersAuthorizedKeysMatch -File $File -UserNames $UserNames
}

function Repair-SshdConfigFromDefault {
    param(
        [string]$ConfigPath,
        [string]$TemplatePath,
        [int]$Port,
        [string[]]$UserNames
    )

    if (-not (Test-Path -LiteralPath $TemplatePath -PathType Leaf)) {
        throw "OpenSSH default configuration template not found: $TemplatePath"
    }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $backup = "$ConfigPath.before-auto-repair-$stamp.bak"
    if (Test-Path -LiteralPath $ConfigPath -PathType Leaf) {
        Copy-Item -LiteralPath $ConfigPath -Destination $backup -ErrorAction Stop
    }
    Copy-Item -LiteralPath $TemplatePath -Destination $ConfigPath -Force -ErrorAction Stop
    Set-ManagedSshdConfig -File $ConfigPath -Port $Port -UserNames $UserNames
    Set-SshdConfigAcl -Path $ConfigPath
    return $backup
}

function Set-AuthorizedKeys {
    Assert-SshPublicKeyConfiguration

    $authFile = $SshTargetAuthorizedKeysFile
    $authDir = Split-Path -Parent $authFile
    if (-not (Test-Path -LiteralPath $authDir -PathType Container)) {
        New-Item -ItemType Directory -Path $authDir -Force | Out-Null
    }
    Set-SshDirectoryAcl -Path $authDir

    if (-not (Test-Path $authFile)) { New-Item -ItemType File -Path $authFile -Force | Out-Null }
    Grant-SshPathAclRepairAccess -Path $authFile

    $existing = @(Get-Content -LiteralPath $authFile -ErrorAction SilentlyContinue)
    $added = 0
    foreach ($raw in $SshPublicKeys) {
        $line = $raw.Trim()
        if (-not $line -or $line.StartsWith('#')) { continue }
        if ($existing -contains $line) { continue }
        $existing += $line
        $added++
    }
    Write-TextFileAtomic -Path $authFile -Lines @($existing) -Encoding ([System.Text.Encoding]::ASCII)

    Set-RestrictedSshPathAcl -Path $authFile
    Assert-AuthorizedKeysReady -File $authFile
    Assert-SshDirectoryAclReady -Path $authDir

    Write-Log "authorized_keys configured ($authFile), $added key(s) added this run."
}

function Assert-AuthorizedKeysReady {
    param([string]$File)

    if (-not (Test-Path -LiteralPath $File -PathType Leaf)) { throw "authorized_keys file not found: $File" }
    $existing = @(Get-Content -LiteralPath $File -ErrorAction Stop)
    foreach ($key in $SshPublicKeys) {
        if ($existing -notcontains $key.Trim()) { throw "configured public key is missing: $(($key -split '\s+')[-1])" }
    }

    Assert-RestrictedSshPathAcl -Path $File -Label $File
}

function Enable-X11Forwarding {
    $cfg = Join-Path $env:ProgramData 'ssh\sshd_config'
    if (-not (Test-Path -LiteralPath $cfg)) {
        Write-Warn "$cfg not found (OpenSSH Server may not have started yet), skipping X11 config."
        return
    }
    $configHashBefore = Get-FileContentHash -Path $cfg
    Write-Log "Enabling X11 forwarding ($cfg)..."
    Set-SshdOption -File $cfg -Key 'X11Forwarding' -Value 'yes'
    Set-SshdOption -File $cfg -Key 'X11UseLocalhost' -Value 'yes'
    Set-SshdConfigAcl -Path $cfg

    Assert-SshdConfigValid
    Update-SshdServiceForConfigChange -ConfigPath $cfg -Port $SshPort -PreviousHash $configHashBefore
    Assert-SshdHealthy -Port $SshPort

    Write-Warn 'Native Windows has no built-in X server; to display remote GUI windows, install VcXsrv / Xming on the client.'
}



function Assert-SshdEffectiveConfig {
    param([int]$Port, [string]$TailscaleIp)

    $sshd = Get-SshdExe
    if (-not $sshd) { throw 'sshd.exe not found' }
    $config = Join-Path $env:ProgramData 'ssh\sshd_config'
    & $sshd -t -f $config 2>$null
    Assert-NativeCommandSucceeded 'sshd config validation'

    foreach ($userName in Get-SshConfigUserNames) {
        $context = Get-SshdConnectionContext -UserName $userName -TailscaleIp $TailscaleIp -Port $Port
        $effective = @(& $sshd -T -f $config -C $context 2>$null)
        Assert-NativeCommandSucceeded "sshd effective config validation for $userName"

        if ((Get-SshdEffectiveValue $effective 'port') -ne [string]$Port) {
            throw "effective sshd port is not $Port for $userName"
        }
        if ((Get-SshdEffectiveValue $effective 'passwordauthentication') -ne 'no') {
            throw "effective PasswordAuthentication is not no for $userName"
        }
        $kbdInteractive = Get-SshdEffectiveValue $effective 'kbdinteractiveauthentication'
        if ($kbdInteractive -ne 'no') {
            throw "effective KbdInteractiveAuthentication is not no for $userName (actual: $kbdInteractive)"
        }
        if ((Get-SshdEffectiveValue $effective 'pubkeyauthentication') -ne 'yes') {
            throw "effective PubkeyAuthentication is not yes for $userName"
        }
        $permitRootLogin = Get-SshdEffectiveValue $effective 'permitrootlogin'
        if ($permitRootLogin -notin @('prohibit-password', 'without-password')) {
            throw "effective PermitRootLogin is not prohibit-password/without-password for $userName"
        }
        if ((Get-SshdEffectiveValue $effective 'allowtcpforwarding') -ne 'no') {
            throw "effective AllowTcpForwarding is not no for $userName"
        }
        if ((Get-SshdEffectiveValue $effective 'allowagentforwarding') -ne 'no') {
            throw "effective AllowAgentForwarding is not no for $userName"
        }
        if ((Get-SshdEffectiveValue $effective 'permittunnel') -ne 'no') {
            throw "effective PermitTunnel is not no for $userName"
        }
        if ((Get-SshdEffectiveValue $effective 'x11forwarding') -ne 'yes') {
            throw "effective X11Forwarding is not yes for $userName"
        }
        $allowUsers = @(((Get-SshdEffectiveValues -Config $effective -Key 'allowusers') -join ' ') -split '\s+' | Where-Object { $_ })
        $expectedUsers = @(Get-SshConfigUserNames)
        if ($allowUsers.Count -ne $expectedUsers.Count -or
            @($expectedUsers | Where-Object { $allowUsers -notcontains $_ }).Count -ne 0) {
            throw "effective AllowUsers is incorrect for ${userName}: $($allowUsers -join ' ')"
        }
        $keyFile = Get-SshdEffectiveValue $effective 'authorizedkeysfile'
        if (-not (Test-AdministratorAuthorizedKeysValue -Value $keyFile -Path $SshTargetAuthorizedKeysFile)) {
            throw "effective AuthorizedKeysFile is incorrect for $($userName): $keyFile"
        }
    }
}


function Get-TailscaleConnectionProfile {
    param([AllowNull()][string]$TailscaleIp)

    if (-not $TailscaleIp) { return $null }
    try {
        $address = Get-NetIPAddress -IPAddress $TailscaleIp -ErrorAction Stop | Select-Object -First 1
        if ($address) {
            return Get-NetConnectionProfile -InterfaceIndex $address.InterfaceIndex -ErrorAction Stop |
                Select-Object -First 1
        }
    } catch {}
    try {
        return Get-NetConnectionProfile -ErrorAction Stop |
            Where-Object { $_.InterfaceAlias -like 'Tailscale*' } |
            Select-Object -First 1
    } catch {}
    return $null
}

function Assert-FirewallProfilesEnabled {
    param([AllowNull()][string]$TailscaleIp)

    $connectionProfile = Get-TailscaleConnectionProfile -TailscaleIp $TailscaleIp
    if ($connectionProfile) {
        $firewallProfileName = switch ([string]$connectionProfile.NetworkCategory) {
            'DomainAuthenticated' { 'Domain' }
            'Private'            { 'Private' }
            'Public'             { 'Public' }
            default              { $null }
        }
        if (-not $firewallProfileName) {
            throw "Unable to map the active Tailscale network profile: $($connectionProfile.NetworkCategory)"
        }
        $profile = Get-NetFirewallProfile -Profile $firewallProfileName -ErrorAction Stop
        if (-not [bool]$profile.Enabled) {
            throw "Windows Firewall is disabled for the active Tailscale network profile: $firewallProfileName"
        }
        Write-Log "Windows Firewall enabled for active Tailscale profile: $firewallProfileName"
        return
    }

    # If Windows cannot expose a connection profile for the Tailscale adapter,
    # do not require unused profiles (for example Domain on a standalone PC) to
    # be enabled.  At minimum, at least one firewall profile must be active.
    $profiles = @(Get-NetFirewallProfile -Profile Domain,Private,Public -ErrorAction Stop)
    $enabled = @($profiles | Where-Object { [bool]$_.Enabled })
    if (-not $enabled.Count) {
        throw 'Windows Firewall is disabled for all profiles'
    }
    Write-Warn 'Could not determine the active Tailscale network profile; at least one Windows Firewall profile is enabled.'
}

function Assert-SshFirewallReady {
    param([int]$Port, [AllowNull()][string]$TailscaleIp)

    Assert-FirewallProfilesEnabled -TailscaleIp $TailscaleIp
    $rule = Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction Stop
    if ($rule.Enabled -ne 'True' -or $rule.Direction -ne 'Inbound' -or $rule.Action -ne 'Allow') {
        throw 'OpenSSH firewall rule is not an enabled inbound allow rule'
    }
    if ($rule.Profile -ne 'Any' -and [int]$rule.Profile -ne 0) {
        throw "OpenSSH firewall rule does not apply to all profiles: $($rule.Profile)"
    }
    $portFilters = @($rule | Get-NetFirewallPortFilter -ErrorAction Stop)
    if (-not ($portFilters | Where-Object { $_.Protocol -eq 'TCP' -and [string]$_.LocalPort -eq [string]$Port })) {
        throw "OpenSSH firewall rule does not allow TCP port $Port"
    }
    $addressFilters = @($rule | Get-NetFirewallAddressFilter -ErrorAction Stop)
    $remoteAddresses = @($addressFilters | ForEach-Object RemoteAddress)
    if (-not (Test-TailscaleFirewallRange $remoteAddresses)) {
        $expected = (Get-TailscaleFirewallRanges) -join ', '
        throw "OpenSSH firewall rule is not limited to the tailnet ranges ($expected): $($remoteAddresses -join ', ')"
    }
    $exposureProblems = @(Get-SshFirewallExposureProblems -Port $Port -ManagedRuleName 'OpenSSH-Server-In-TCP' -TailscaleIp $TailscaleIp)
    if ($exposureProblems.Count -and -not $script:AllowPublicSshExposure) {
        throw "Other firewall rules expose TCP $Port beyond the tailnet: $($exposureProblems -join '; ')"
    }
}


function Assert-SshServerReady {
    param([int]$Port, [string]$TailscaleIp)

    Assert-SshdEffectiveConfig -Port $Port -TailscaleIp $TailscaleIp
    $authFile = $SshTargetAuthorizedKeysFile
    Assert-AuthorizedKeysReady -File $authFile
    Assert-SshDirectoryAclReady -Path (Split-Path -Parent $authFile)
    Assert-SshdConfigAclReady -Path (Join-Path $env:ProgramData 'ssh\sshd_config')
    Assert-SshdHealthy -Port $Port
    Assert-SshFirewallReady -Port $Port -TailscaleIp $TailscaleIp
    Assert-SshBanner -Address $TailscaleIp -Port $Port

    # sshd listens on both families now, so verify the IPv6 path too when
    # Tailscale handed this node an address for it.
    $ipv6 = Get-TailscaleIpAddress -Exe (Get-TailscaleExe) -Family 6
    if ($ipv6) {
        if (-not (Test-TailscaleIPv6 $ipv6)) {
            throw "Tailscale returned an unexpected IPv6 address: $ipv6"
        }
        Assert-SshBanner -Address $ipv6 -Port $Port
        Write-Log "SSH also answers on the Tailscale IPv6 address $ipv6"
    } else {
        Write-Warn 'This node has no Tailscale IPv6 address; only the IPv4 listener could be verified.'
    }

    $finalTailscaleIp = Assert-TailscaleReady -Attempts 3 -DelaySeconds 1
    if ($finalTailscaleIp -ne $TailscaleIp) {
        throw "Tailscale IPv4 address changed during setup ($TailscaleIp -> $finalTailscaleIp)"
    }
}

function Get-SshLoginText {
    param([int]$Port, [string]$TailscaleIp)
    return @(
        Get-SshConfigUserNames | ForEach-Object {
            "ssh -p $Port $_@$TailscaleIp"
        }
    ) -join "`n"
}

# ---------------------------------------------------------------------------
# Configuration fingerprints and restart decisions
# ---------------------------------------------------------------------------

function Get-FileContentHash {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    try {
        return (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash
    } catch {
        return $null
    }
}

function Get-SshdRestartDecision {
    # Windows OpenSSH has no reload, and restarting sshd interrupts live
    # sessions, so only touch the service when something really changed.
    param([string]$ConfigPath, [int]$Port, [AllowNull()][string]$PreviousHash)

    $service = Get-Service -Name sshd -ErrorAction SilentlyContinue
    if (-not $service -or $service.Status -ne 'Running') { return 'Start' }

    $currentHash = Get-FileContentHash -Path $ConfigPath
    if (-not $PreviousHash -or -not $currentHash -or $currentHash -ne $PreviousHash) { return 'Restart' }
    if ((Get-TcpPortListenerState -Port $Port) -ne 'Sshd') { return 'Restart' }

    # The listener must have started after the last write to the config file,
    # otherwise it may be running with an older revision of it.
    try {
        $listener = Get-TcpPortListenerProcesses -Port $Port |
            Sort-Object StartTime | Select-Object -First 1
        $configItem = Get-Item -LiteralPath $ConfigPath -ErrorAction Stop
        if ($listener -and $listener.StartTime -and $configItem -and $listener.StartTime -gt $configItem.LastWriteTime) {
            return 'Skip'
        }
    } catch {}
    return 'Restart'
}

function Update-SshdServiceForConfigChange {
    param([string]$ConfigPath, [int]$Port, [AllowNull()][string]$PreviousHash)

    switch (Get-SshdRestartDecision -ConfigPath $ConfigPath -Port $Port -PreviousHash $PreviousHash) {
        'Start' {
            Write-Log 'Starting the sshd service...'
            Start-Service -Name sshd -ErrorAction Stop
            return 'Started'
        }
        'Skip' {
            Write-Log "sshd_config is unchanged and sshd already listens on TCP $Port; keeping the running service."
            return 'Unchanged'
        }
        default {
            Write-Log 'Restarting sshd to load the updated configuration...'
            Restart-Service -Name sshd -ErrorAction Stop
            return 'Restarted'
        }
    }
}

# ---------------------------------------------------------------------------
# ACL application
# ---------------------------------------------------------------------------

function Grant-SshPathAclRepairAccess {
    # A previous run may have removed the launching administrator from the DACL
    # before it could set the final owner.  Temporarily make the built-in
    # Administrators group the owner so an elevated administrator or SYSTEM can
    # repair and rerun the setup.
    param(
        [string]$Path,
        [switch]$Container
    )

    & takeown.exe /F $Path /A | Out-Null
    Assert-NativeCommandSucceeded "take ownership for ACL repair: $Path"

    $rights = if ($Container) { '(OI)(CI)(F)' } else { '(F)' }
    & icacls.exe $Path /grant "*S-1-5-32-544:$rights" | Out-Null
    Assert-NativeCommandSucceeded "grant Administrators ACL repair access: $Path"
}

function Set-RestrictedSshPathAcl {
    # Final state for a file holding key material: no inheritance, owner is the
    # built-in Administrators group, and only SYSTEM and Administrators have
    # FullControl.
    param(
        [string]$Path,
        [switch]$Container
    )

    $rights = if ($Container) { '(OI)(CI)(F)' } else { '(F)' }
    & icacls.exe $Path /reset | Out-Null
    Assert-NativeCommandSucceeded "reset ACL: $Path"
    & icacls.exe $Path /grant:r "*S-1-5-18:$rights" "*S-1-5-32-544:$rights" | Out-Null
    Assert-NativeCommandSucceeded "grant restricted ACL: $Path"
    & icacls.exe $Path '/inheritance:r' | Out-Null
    Assert-NativeCommandSucceeded "disable ACL inheritance: $Path"
    & icacls.exe $Path /setowner '*S-1-5-32-544' | Out-Null
    Assert-NativeCommandSucceeded "set ACL owner: $Path"
}

function Set-SshDirectoryAcl {
    # The ssh directory stays readable for non-administrators because the
    # OpenSSH client reads the system-wide ssh_config from it, but it must not
    # be writable by them: a writable directory would let anyone plant files
    # next to the managed key material.
    param([string]$Path)

    & takeown.exe /F $Path /A | Out-Null
    Assert-NativeCommandSucceeded "take ownership of the SSH directory: $Path"
    & icacls.exe $Path '/inheritance:r' | Out-Null
    Assert-NativeCommandSucceeded "disable SSH directory ACL inheritance: $Path"
    & icacls.exe $Path /grant:r '*S-1-5-18:(OI)(CI)(F)' '*S-1-5-32-544:(OI)(CI)(F)' '*S-1-5-11:(OI)(CI)(RX)' | Out-Null
    Assert-NativeCommandSucceeded "apply SSH directory ACL: $Path"
    & icacls.exe $Path /setowner '*S-1-5-32-544' | Out-Null
    Assert-NativeCommandSucceeded "set SSH directory owner: $Path"
}

function Assert-RestrictedSshPathAcl {
    param([string]$Path, [string]$Label)
    $problems = @(Get-RestrictedSshPathAclProblems -Path $Path -Label $Label)
    if ($problems.Count) { throw "$Label ACL is not restricted: $($problems -join '; ')" }
}

function Assert-SshDirectoryAclReady {
    param([string]$Path)
    $problems = @(Get-SshDirectoryAclProblems -Path $Path -Label $Path)
    if ($problems.Count) { throw "SSH directory ACL is not restricted: $($problems -join '; ')" }
}

function Set-SshdConfigAcl {
    param([string]$Path)
    Set-RestrictedSshPathAcl -Path $Path
    Assert-RestrictedSshPathAcl -Path $Path -Label $Path
}

function Assert-SshdConfigAclReady {
    param([string]$Path)
    Assert-RestrictedSshPathAcl -Path $Path -Label $Path
}

# ---------------------------------------------------------------------------
# Reporting helpers
# ---------------------------------------------------------------------------

function Assert-SshBanner {
    param([string]$Address, [int]$Port, [int]$TimeoutMs = 5000)
    return Get-SshBanner -Address $Address -Port $Port -TimeoutMs $TimeoutMs
}

function Get-OpenSshInstallLogTail {
    # The failure notification carries the tail of the OpenSSH install log so a
    # remote operator sees the DISM output that caused the failure.
    param([int]$MaxChars = 12000)

    $path = $script:OpenSshInstallLog
    if (-not $path -or -not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    try {
        $text = [IO.File]::ReadAllText($path).Trim()
    } catch {
        return "log unreadable: $($_.Exception.Message)"
    }
    if (-not $text) { return $null }
    if ($text.Length -gt $MaxChars) { $text = '...' + $text.Substring($text.Length - $MaxChars) }
    return $text
}

function Test-FirewallPortFilterCoversPort {
    param([AllowNull()]$Filter, [int]$Port)
    if (-not $Filter) { return $false }
    $protocol = [string]$Filter.Protocol
    if ($protocol -notin @('TCP', 'Any', '6', '256')) { return $false }
    $localPort = [string]$Filter.LocalPort
    if ([string]::IsNullOrWhiteSpace($localPort)) { return $false }
    if ($localPort -in @('Any', '*')) { return $true }
    foreach ($part in ($localPort -split ',')) {
        $value = $part.Trim()
        if ($value -eq [string]$Port) { return $true }
        if ($value -match '^(\d+)\s*-\s*(\d+)$' -and $Port -ge [int]$Matches[1] -and $Port -le [int]$Matches[2]) {
            return $true
        }
    }
    return $false
}

function Test-FirewallRuleCanTargetSshd {
    param(
        [Parameter(Mandatory)]$Rule,
        [AllowNull()][string]$SshdPath
    )

    # Windows 11 exposes package-scoped firewall rules through these rule
    # properties even when Get-NetFirewallApplicationFilter reports Program=Any.
    # Such rules cannot grant inbound access to the unpackaged sshd.exe.
    $packageFamilyName = [string](Get-JsonProperty -Object $Rule -Name 'PackageFamilyName' -Default '')
    if ($packageFamilyName -and $packageFamilyName -notin @('Any', '*')) { return $false }
    $policyAppId = [string](Get-JsonProperty -Object $Rule -Name 'PolicyAppId' -Default '')
    if ($policyAppId -and $policyAppId -notin @('Any', '*')) { return $false }
    $programAllowsSshd = $false
    $serviceAllowsSshd = $false
    try {
        $applicationFilters = @($Rule | Get-NetFirewallApplicationFilter -ErrorAction Stop)
        if ($applicationFilters.Count -eq 0) {
            $programAllowsSshd = $true
        } else {
            $programs = @($applicationFilters | ForEach-Object { [string]$_.Program } | Where-Object { $_ })
            $packages = @($applicationFilters | ForEach-Object { [string]$_.Package } | Where-Object { $_ })
            $packageScoped = @($packages | Where-Object { $_ -notin @('Any', '*') }).Count -gt 0
            if ($packageScoped) { return $false }
            if (-not $programs.Count -or $programs -contains 'Any' -or $programs -contains '*') {
                $programAllowsSshd = $true
            } elseif ($SshdPath) {
                $expected = [IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($SshdPath))
                foreach ($program in $programs) {
                    try {
                        $actual = [IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($program))
                        if ($actual.Equals($expected, [StringComparison]::OrdinalIgnoreCase)) {
                            $programAllowsSshd = $true
                            break
                        }
                    } catch {}
                }
            }
        }
    } catch {
        return $null
    }

    try {
        $serviceFilters = @($Rule | Get-NetFirewallServiceFilter -ErrorAction Stop)
        if ($serviceFilters.Count -eq 0) {
            $serviceAllowsSshd = $true
        } else {
            $services = @($serviceFilters | ForEach-Object { [string]$_.Service } | Where-Object { $_ })
            if (-not $services.Count -or $services -contains 'Any' -or $services -contains '*' -or $services -contains 'sshd') {
                $serviceAllowsSshd = $true
            }
        }
    } catch {
        return $null
    }

    return ($programAllowsSshd -and $serviceAllowsSshd)
}

function Test-FirewallLocalAddressScopeSafe {
    param(
        [AllowNull()][object[]]$LocalAddresses,
        [AllowNull()][string]$TailscaleIp
    )

    $addresses = @($LocalAddresses | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })
    if (-not $addresses.Count) { return $false }
    foreach ($address in $addresses) {
        if ($address -in @('127.0.0.1', '127.0.0.0/8', '::1')) { continue }
        if ($TailscaleIp -and $address -ieq $TailscaleIp) { continue }
        # Tailscale can publish separate IPv4 and IPv6 interface rules. The
        # IPv6 rule is scoped to the local fd7a:115c:a1e0::/48 address even
        # when the validated connection address is IPv4.
        $localIp = ($address -split '/', 2)[0]
        if ((Test-TailscaleIPv4 -Address $localIp) -or (Test-TailscaleIPv6 -Address $localIp)) { continue }
        return $false
    }
    return $true
}

function Test-FirewallInterfaceScopeSafe {
    param(
        [AllowNull()][object[]]$InterfaceAliases,
        [AllowNull()][string]$TailscaleInterfaceAlias
    )

    $aliases = @($InterfaceAliases | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })
    if (-not $aliases.Count) { return $false }
    if ($aliases -contains 'Any' -or $aliases -contains '*') { return $false }
    if (-not $TailscaleInterfaceAlias) { return $false }
    return -not [bool]($aliases | Where-Object { $_ -ine $TailscaleInterfaceAlias })
}

function Get-SshFirewallExposureProblems {
    # Audits every enabled inbound allow rule and reports the ones that expose
    # the SSH port to something wider than the tailnet, so an unrelated rule
    # cannot silently publish the port this script just configured.
    param([int]$Port, [string]$ManagedRuleName, [AllowNull()][string]$TailscaleIp)

    $problems = New-Object System.Collections.Generic.List[string]
    $sshdPath = Get-SshdExe
    $tailscaleProfile = Get-TailscaleConnectionProfile -TailscaleIp $TailscaleIp
    $tailscaleAlias = if ($tailscaleProfile) { [string]$tailscaleProfile.InterfaceAlias } else { $null }
    $unverified = New-Object System.Collections.Generic.List[string]
    try {
        $rules = @(Get-NetFirewallRule -Direction Inbound -Enabled True -Action Allow -ErrorAction Stop)
    } catch {
        $problems.Add("firewall audit could not enumerate inbound rules: $($_.Exception.Message)")
        return @($problems)
    }

    foreach ($rule in $rules) {
        if ($ManagedRuleName -and $rule.Name -eq $ManagedRuleName) { continue }

        $coversPort = $false
        foreach ($filter in @($rule | Get-NetFirewallPortFilter -ErrorAction SilentlyContinue)) {
            if (Test-FirewallPortFilterCoversPort -Filter $filter -Port $Port) { $coversPort = $true; break }
        }
        if (-not $coversPort) { continue }

        $addressFilters = @($rule | Get-NetFirewallAddressFilter -ErrorAction SilentlyContinue)
        $remoteAddresses = @($addressFilters | ForEach-Object { $_.RemoteAddress })
        if (Test-TailscaleFirewallRange $remoteAddresses) { continue }
        $localAddresses = @($addressFilters | ForEach-Object { $_.LocalAddress })
        if (Test-FirewallLocalAddressScopeSafe -LocalAddresses $localAddresses -TailscaleIp $TailscaleIp) { continue }

        $interfaceFilters = @($rule | Get-NetFirewallInterfaceFilter -ErrorAction SilentlyContinue)
        $interfaceAliases = @($interfaceFilters | ForEach-Object { $_.InterfaceAlias })
        if (Test-FirewallInterfaceScopeSafe -InterfaceAliases $interfaceAliases -TailscaleInterfaceAlias $tailscaleAlias) { continue }

        $canTargetSshd = Test-FirewallRuleCanTargetSshd -Rule $rule -SshdPath $sshdPath
        if ($canTargetSshd -eq $false) { continue }
        if ($null -eq $canTargetSshd) {
            $unverified.Add("$($rule.DisplayName) [$($rule.Name)]")
            continue
        }
        $problems.Add("$($rule.DisplayName) [$($rule.Name)] allows TCP $Port from $(@($remoteAddresses) -join ', ')")
    }
    if ($unverified.Count) {
        $sample = @($unverified | Select-Object -First 5) -join '; '
        $suffix = if ($unverified.Count -gt 5) { "; and $($unverified.Count - 5) more" } else { '' }
        Write-Warn "Could not verify program/service scope for $($unverified.Count) firewall rule(s); skipped in the SSH exposure audit: $sample$suffix"
    }
    return @($problems)
}


# ---------------------------------------------------------------------------
# 6. Orchestration and result reporting
# ---------------------------------------------------------------------------

function Get-SetupContextLines {
    # Facts about the run that belong in the report on every outcome: account
    # state changes, firewall audit findings and preserved Tailscale options.
    $lines = New-Object System.Collections.Generic.List[string]
    if ($script:SshTargetUserName) {
        $lines.Add("Built-in Administrator account ($($script:SshTargetUserName)): $script:SshAdministratorState")
    }
    if ($script:SkippedSshTargetUsers.Count) {
        $lines.Add("SSH target accounts skipped as unresolvable: $($script:SkippedSshTargetUsers -join ', ')")
    }
    if ($script:TailscalePrefsReset) {
        $lines.Add('Tailscale: previous tailscale up options were reset (--reset)')
    } elseif ($script:TailscalePreservedPrefs) {
        $lines.Add("Tailscale: kept existing tailscale up options ($($script:TailscalePreservedPrefs))")
    }
    foreach ($exposure in @($script:SshFirewallExposureProblems)) {
        $lines.Add("Firewall audit: $exposure")
    }
    return @($lines)
}

function Get-SetupUserList {
    try {
        return (Get-SshConfigUserNames) -join ', '
    } catch {
        return '<unresolved>'
    }
}

function Invoke-Setup {
    param([switch]$ResetPrefs, [switch]$AllowPublicSshExposure)

    $FailedSteps.Clear()
    $script:AllowPublicSshExposure = [bool]$AllowPublicSshExposure
    $script:ValidatedTailscaleIp = $null
    $script:SshdConfigPrepared = $false
    $script:OpenSshRestartNeeded = $false
    $script:SshAdministratorState = 'unknown'
    $script:SkippedSshTargetUsers = @()
    $script:SshFirewallExposureProblems = @()
    $script:TailscalePreservedPrefs = $null
    $script:TailscalePrefsReset = [bool]$ResetPrefs
    $tgConfig = if ($TgBotToken -and $TgChatId) {
        @{ Token = $TgBotToken; ChatId = $TgChatId }
    } else { $null }

    Write-Log 'Starting configuration (platform: Windows OpenSSH over Tailscale)'
    try {
        Invoke-RequiredStep 'Validate SSH public keys' { Assert-SshPublicKeyConfiguration }
        Invoke-RequiredStep 'Enable and validate SSH target accounts' { Initialize-SshTargetUsers }
        Invoke-RequiredStep 'Configure target-user public keys' { Set-AuthorizedKeys }
        Invoke-RequiredStep 'Install Tailscale' { Install-Tailscale }
        Invoke-RequiredStep 'Tailscale service autostart' { Enable-TailscaleService }
        Invoke-RequiredStep 'Tailscale login' { Connect-Tailscale -AuthKey $TsAuthKey -ResetPrefs:$ResetPrefs }
        Invoke-RequiredStep 'Validate Tailscale readiness' {
            $script:ValidatedTailscaleIp = Assert-TailscaleReady
        }
        Invoke-RequiredStep 'Enable OpenSSH Server' { Enable-OpenSSHServer }
        Invoke-RequiredStep 'Enable X11 forwarding' { Enable-X11Forwarding }
        Invoke-RequiredStep 'Validate SSH server readiness' {
            Assert-SshServerReady -Port $SshPort -TailscaleIp $script:ValidatedTailscaleIp
        }
    } catch {
        Write-Host ''
        $failureText = if ($FailedSteps.Count) { $FailedSteps -join "`n- " } else { $_.Exception.Message }
        $rebootRequired = $failureText.Contains('[REBOOT REQUIRED]')
        if ($rebootRequired) {
            Write-Warn 'SSH server setup is waiting for a Windows restart. Restart Windows and rerun SETUP.ps1.'
        } else { Write-Err 'SSH server setup failed.' }
        foreach ($failure in $FailedSteps) { Write-Host "    - $failure" -ForegroundColor Yellow }
        $loginLine = $null
        if ($script:SshdConfigPrepared -and $script:ValidatedTailscaleIp) {
            try {
                Assert-SshServerReady -Port $SshPort -TailscaleIp $script:ValidatedTailscaleIp
                $loginLine = Get-SshLoginText -Port $SshPort -TailscaleIp $script:ValidatedTailscaleIp
                Write-Warn "Setup reported an error, but SSH is ready: $loginLine"
            } catch {
                Write-Warn "SSH login was not advertised because the post-failure readiness check did not pass: $($_.Exception.Message)"
            }
        }
        $sshLoginDetails = if ($loginLine) {
@"

SSH is still ready. Log in from another machine with a matching private key:
$loginLine
"@
        } else { '' }
        $contextLines = @(Get-SetupContextLines)
        $contextSection = if ($contextLines.Count) { ($contextLines -join "`n") + "`n" } else { '' }
        # The docs promise the tail of the install log in the failure message:
        # the DISM output is what identifies a failed capability install.
        $logTail = Get-OpenSshInstallLogTail -MaxChars 12000
        $logSection = if ($logTail) { "`nOpenSSH install log (tail):`n$logTail`n" } else { '' }
        $statusLabel = if ($rebootRequired) { '[REBOOT REQUIRED]' } else { '[FAILED]' }
        $detailLabel = if ($rebootRequired) { 'Details' } else { 'Failure' }
        $restartNote = if ($script:OpenSshRestartNeeded -and -not $rebootRequired) {
            'Windows also requested a restart after OpenSSH installation. Restart Windows and rerun SETUP.ps1.'
        } else { '' }
        $failureMessage = @"
$statusLabel Windows OpenSSH server setup
Host: $env:COMPUTERNAME (Windows)
Users: $(Get-SetupUserList)
$contextSection$($detailLabel):
- $failureText
$restartNote
$sshLoginDetails
$logSection
"@
        if ($tgConfig -and -not (Send-Telegram -Config $tgConfig -Text $failureMessage)) {
            Write-Warn 'Telegram failure notification could not be delivered.'
        }
        if ($rebootRequired) { return 3010 }
        return 1
    }

    $publicIp = Get-PublicIp
    $loginLine = Get-SshLoginText -Port $SshPort -TailscaleIp $script:ValidatedTailscaleIp
    $contextLines = @(Get-SetupContextLines)
    Write-Host ''
    Write-Host '==================== Summary ====================' -ForegroundColor Green
    Write-Log "This machine's Tailscale IP: $script:ValidatedTailscaleIp"
    Write-Log "Server-side SSH readiness checks passed: $loginLine"
    foreach ($contextLine in $contextLines) { Write-Log $contextLine }
    Write-Warn 'This is Windows OpenSSH over Tailscale; no Tailscale SSH badge is expected.'
    $restartNote = if ($script:OpenSshRestartNeeded) {
        'Windows requested a restart after OpenSSH installation. SSH checks passed; restart at a convenient time and rerun SETUP.ps1.'
    } else { '' }
    if ($restartNote) { Write-Warn $restartNote }

    $contextSection = if ($contextLines.Count) { ($contextLines -join "`n") + "`n" } else { '' }
    $successMessage = @"
[READY] Windows OpenSSH server-side checks passed
Host: $env:COMPUTERNAME (Windows)
Users: $(Get-SetupUserList)
Tailscale IP: $script:ValidatedTailscaleIp
Public IP: $(if ($publicIp) { $publicIp } else { 'pending' })
$contextSection$restartNote

Log in from another machine with a matching private key:
$loginLine

Note: Windows uses standard OpenSSH, so the Tailscale Machines page will not show a Tailscale SSH badge.
"@
    if ($tgConfig) {
        if (Send-Telegram -Config $tgConfig -Text $successMessage) {
            Write-Log 'Telegram readiness notification sent.'
        } else {
            Write-Warn 'SSH is ready, but the Telegram notification failed.'
        }
    }
    Write-Host 'All server-side readiness checks completed.' -ForegroundColor Green
    Write-Host '==================================================' -ForegroundColor Green
    return 0
}

if ($LibraryOnly) { return }
$setupExitCode = Invoke-Setup -ResetPrefs:$ResetTailscalePrefs -AllowPublicSshExposure:$AllowPublicSshExposure
exit $setupExitCode
