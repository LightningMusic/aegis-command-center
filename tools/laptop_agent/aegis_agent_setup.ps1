<#
  aegis_agent_setup.ps1 - ONE-TIME setup, run on the LAPTOP, as Administrator.

  WHAT THIS DOES (read it all before you run it; "-DryRun" shows each step and changes nothing):
    1. Copies two scripts into C:\ProgramData\AegisAgent (the agent and the inventory script, which must sit next to this
       file) after checking their SHA-256 against the values written inside this file.
    2. Installs the Windows "OpenSSH Server" feature if it is missing, and turns on the sshd service (starts with Windows).
    3. Authorises ONE key, the Aegis desktop's, and nothing else:
         - key only (passwords are turned off), only for your user, only from the desktop's Tailscale address;
         - whatever the desktop types, sshd always runs C:\ProgramData\AegisAgent\aegis_agent.ps1 instead
           (ForceCommand). That script only knows: ping, status, ls, tree, stat, hash, read, send, inventory, scan, update,
           log, help. It cannot delete, move or change any of your files. No shell, no terminal, no port forwarding, no
           file-transfer subsystem.
         - 'update' can replace the agent's own two scripts, but only from a package signed by a SEPARATE key that only the
           desktop holds (its public half is written to C:\ProgramData\AegisAgent\allowed_signers by this script). The
           package may contain only those two scripts and a manifest; they must be plain text that parses, and the new
           agent must answer a test ping or the old one is put back. Updates cannot change sshd, the firewall, the
           authorised key, the task or this setup. Those only change by running a setup script again.
    4. Firewall: opens port 22 ONLY to the desktop's Tailscale address (Windows' own wide-open OpenSSH rule is switched off).
       Nothing is exposed to your Wi-Fi or the internet.
    5. Adds a scheduled task "Aegis nightly inventory" (03:30, runs as you, low priority) that scans file sizes and sends the
       small result zip to the desktop with Tailscale file sharing.
    6. Runs a login test on this laptop itself: for a few seconds a one-off test key (allowed only from this laptop) is added,
       the script logs in through the new sshd, checks that "ping" is answered and "whoami" is refused, and removes the key.
       (Run it again any time with  .\aegis_agent_setup.ps1 -SelfTest .)
    7. Sends a short report and the laptop's SSH host key to the desktop (so the desktop can pin it).

  TO UNDO EVERYTHING:   .\aegis_agent_setup.ps1 -Uninstall      (add -RemoveOpenSSH to remove the Windows feature too)
  EMERGENCY OFF:        Stop-Service sshd; Set-Service sshd -StartupType Disabled

  Writes to your files: none. It changes: the sshd config (backed up first), one firewall rule, one service, one scheduled
  task and the folder C:\ProgramData\AegisAgent.

  Run:   right-click PowerShell > Run as administrator, then
         cd to the folder that holds the three files, and run   .\aegis_agent_setup.ps1 -DryRun   first.
#>
[CmdletBinding()]
param(
    [switch]$DryRun,
    [switch]$Uninstall,
    [switch]$RemoveOpenSSH,
    [switch]$NoTask,
    [switch]$SelfTest,
    [string]$DesktopName = 'desktop-u6qag2s',
    [string]$DesktopIp = '100.118.134.115',
    [string]$SshUser = ''
)

$SetupVersion = '2'
# the desktop's agent key (public half; safe to read). Fingerprint: SHA256:PTG1PkfLqrcEzfss/C0JkLtlEMWD7jytFedF8Oq55Yw
$PublicKey = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIC0qPkWLznof8InQSeqfQbLmH1obd5ccehsKWv9p1pNZ aegis-desktop-agent@desktop-u6qag2s'
# the agent arrives under a versioned file name (so an older copy in the same folder cannot be mistaken for it) and is installed
# as aegis_agent.ps1
$AgentSourceName = '@@AGENT_FILE@@'
$ExpectedHashes = @{}
$ExpectedHashes[$AgentSourceName] = '@@AGENT_SHA256@@'
$ExpectedHashes['aegis_inventory.ps1'] = '@@INVENTORY_SHA256@@'
# the desktop's SEPARATE update-signing key (public half). Fingerprint: SHA256:NvQK2gL3DS3UQ8Bwz51gXWm72rSvTC8RZ5b1Uq3LTOw
$SigningPublicKey = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFnJiLJNw6wjfpjGBPzHnDt0R5zo+S1MEj904tRBnmrF aegis-update-signing@desktop-u6qag2s'

$AgentHome = 'C:\ProgramData\AegisAgent'
$SshDir = Join-Path $env:ProgramData 'ssh'
$SshdConfig = Join-Path $SshDir 'sshd_config'
$SshdExe = Join-Path $env:windir 'System32\OpenSSH\sshd.exe'
$SshKeygenExe = Join-Path $env:windir 'System32\OpenSSH\ssh-keygen.exe'
$TailscaleExe = 'C:\Program Files\Tailscale\tailscale.exe'
$TaskName = 'Aegis nightly inventory'
$RuleName = 'AegisAgentSSH'
$DefaultRuleName = 'OpenSSH-Server-In-TCP'
$AuthorizedKeys = Join-Path $AgentHome 'authorized_keys'
$SignersFile = Join-Path $AgentHome 'allowed_signers'
$StatePath = Join-Path $AgentHome 'state.json'

$G1 = '# BEGIN AEGIS AGENT GLOBAL (managed by aegis_agent_setup.ps1; remove with -Uninstall)'
$G2 = '# END AEGIS AGENT GLOBAL'
$M1 = '# BEGIN AEGIS AGENT MATCH (managed by aegis_agent_setup.ps1; remove with -Uninstall)'
$M2 = '# END AEGIS AGENT MATCH'

# ---------------------------------------------------------------- pure helpers (tested from the desktop)
function ConvertTo-SshdUserPattern([string]$name) {
    if ($name -notmatch '^[A-Za-z0-9 ._-]{1,64}$') { throw "The user name '$name' has characters this script will not put into the SSH config." }
    # '?' matches one character, so a space in the name needs no quoting. sshd on Windows lower-cases both this pattern and
    # the name it is given, so the pattern is written in lower case.
    return ($name.ToLowerInvariant() -replace ' ', '?')
}

function Remove-AegisBlocks([string]$text) {
    $out = New-Object System.Collections.Generic.List[string]
    $skip = $false
    foreach ($line in ($text -split "`r?`n")) {
        if ($line -eq $G1 -or $line -eq $M1) { $skip = $true; continue }
        if ($line -eq $G2 -or $line -eq $M2) { $skip = $false; continue }
        if (-not $skip) { $out.Add($line) }
    }
    # a begin marker with no end marker would have swallowed the rest of the file: never do that silently
    if ($skip) { throw 'sshd_config has an Aegis BEGIN marker without its END marker. Fix it by hand (or restore a .before-aegis backup) and run again.' }
    return ($out -join "`r`n")
}

function New-SshdConfigText([string]$original, [string]$userPattern) {
    $clean = Remove-AegisBlocks $original
    $globalLines = @(
        $G1,
        'PasswordAuthentication no',
        'KbdInteractiveAuthentication no',
        'PubkeyAuthentication yes',
        'AuthenticationMethods publickey',
        ('AllowUsers ' + $userPattern),
        'MaxAuthTries 3',
        'LoginGraceTime 20',
        '',
        $G2
    )
    $matchLines = @(
        $M1,
        '',
        ('Match User ' + $userPattern),
        '    AuthorizedKeysFile C:/ProgramData/AegisAgent/authorized_keys',
        '    ForceCommand powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File C:\ProgramData\AegisAgent\aegis_agent.ps1',
        '    PermitTTY no',
        '    AllowTcpForwarding no',
        '    AllowAgentForwarding no',
        '    X11Forwarding no',
        '    PermitTunnel no',
        '',
        $M2
    )
    $lines = @($clean -split "`r?`n")
    while ($lines.Count -gt 0 -and $lines[$lines.Count - 1] -eq '') { $lines = @($lines | Select-Object -First ($lines.Count - 1)) }   # no trailing blank lines, so merging twice is stable
    # global settings go first (sshd uses the first value it sees); our Match block goes before any existing Match block
    $firstMatch = -1
    for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^\s*Match\s') { $firstMatch = $i; break } }
    $result = New-Object System.Collections.Generic.List[string]
    foreach ($l in $globalLines) { $result.Add($l) }
    if ($firstMatch -ge 0) {
        for ($i = 0; $i -lt $firstMatch; $i++) { $result.Add($lines[$i]) }
        foreach ($l in $matchLines) { $result.Add($l) }
        for ($i = $firstMatch; $i -lt $lines.Count; $i++) { $result.Add($lines[$i]) }
    } else {
        foreach ($l in $lines) { $result.Add($l) }
        foreach ($l in $matchLines) { $result.Add($l) }
    }
    return (($result -join "`r`n").TrimEnd() + "`r`n")
}

# Used only if Windows did not provide sshd_config_default: no sftp subsystem, nothing but comments, so the Aegis blocks
# added after it are the whole effective policy.
$MinimalSshdConfig = @(
    '# Minimal base written by aegis_agent_setup.ps1 because Windows had no sshd_config_default.',
    '# No sftp subsystem is defined. Everything that matters is in the AEGIS AGENT blocks below.',
    ''
) -join "`r`n"

function New-AllowedSignersText([string]$key) {
    if ($key -notmatch '^ssh-ed25519 [A-Za-z0-9+/=]+( [A-Za-z0-9@._-]+)?$') { throw 'The update-signing public key is not in the expected form.' }
    $parts = $key -split ' '
    return ('aegis-update namespaces="aegis-agent-update" ' + $parts[0] + ' ' + $parts[1] + "`r`n")
}

# Was sshd on this computer BEFORE the Aegis setup began? Decides what -Uninstall may switch off. The first observation is kept
# on later runs (a re-run must not overwrite "it was not here" with "it is here"), and an OpenSSH install that is NEWER than the
# agent folder happened during this setup chain (for example the Windows feature finishing after a restart), so it is ours.
function Resolve-SshdExistedBefore([bool]$existsNow, $oldState, $sshdExeUtc, $homeUtc) {
    $v = $existsNow
    if ($oldState -and $null -ne $oldState.sshd_existed_before) { $v = [bool]$oldState.sshd_existed_before }
    if ($v -and $homeUtc -and $sshdExeUtc -and $sshdExeUtc -gt $homeUtc) { $v = $false }
    return $v
}

function New-AuthorizedKeysText([string]$ip, [string]$key) {
    if ($ip -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { throw "Not an IPv4 address: $ip" }
    if ($key -notmatch '^ssh-ed25519 [A-Za-z0-9+/=]+( [A-Za-z0-9@._-]+)?$') { throw 'The public key is not in the expected form.' }
    return ('restrict,from="' + $ip + '" ' + $key + "`r`n")
}


# ---------------------------------------------------------------- output helpers
function Say([string]$t) { Write-Host $t }
function Head([string]$t) { Write-Host ''; Write-Host ('== ' + $t) -ForegroundColor Cyan }
function Act([string]$desc, [scriptblock]$block) {
    if ($DryRun) { Write-Host ('  [dry run] would: ' + $desc) -ForegroundColor Yellow; return }
    Write-Host ('  ' + $desc)
    & $block
}

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-TargetUser {
    if ($SshUser) { return $SshUser }
    $u = (Get-CimInstance Win32_ComputerSystem).UserName
    if ($u) { return ($u -split '\\')[-1] }
    return ''
}

function Invoke-Native([string]$exe, [string[]]$argList, [string]$inputText = '') {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        if ($inputText) { $out = $inputText | & $exe @argList 2>&1 | ForEach-Object { "$_" } }
        else { $out = & $exe @argList 2>&1 | ForEach-Object { "$_" } }
        $rc = $LASTEXITCODE
    } finally { $ErrorActionPreference = $prev }
    return [pscustomobject]@{ Code = $rc; Out = @($out) }
}

function Test-OpenSSHFiles { return ((Test-Path -LiteralPath $SshdExe) -and (Test-Path -LiteralPath $SshKeygenExe)) }

# Installs the OpenSSH Server Windows feature and proves the program files are really there afterwards.
function Install-OpenSSHServer {
    if (Test-OpenSSHFiles) { return }
    $result = Add-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0'
    if (Test-OpenSSHFiles) { return }
    $cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' | Select-Object -First 1
    $restart = $false
    try { $restart = [bool]$result.RestartNeeded } catch {}
    $state = 'unknown'
    if ($cap) { $state = [string]$cap.State }
    if ($restart -or $state -ne 'Installed') {
        throw ('RESTART: Windows has not finished installing OpenSSH Server (feature state: ' + $state + ', restart needed: ' + $restart + '). Restart the laptop, then run this script again. Nothing else has been changed.')
    }
    throw ('Windows says OpenSSH Server is installed, but sshd.exe is not in ' + (Split-Path -Parent $SshdExe) + '. A report with details was made.')
}

# Facts for troubleshooting, written to a text file (and sent to the desktop when possible). No secrets in it.
function Write-ErrorReport([string]$message, [string]$stack) {
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('Aegis agent setup ERROR report')
    $lines.Add('time: ' + (Get-Date -Format 's') + '   setup version: ' + $SetupVersion)
    $lines.Add('computer: ' + $env:COMPUTERNAME + '   windows: ' + [Environment]::OSVersion.VersionString)
    $lines.Add('error: ' + $message)
    $lines.Add('where: ' + ($stack -replace '\s+', ' '))
    try { Get-WindowsCapability -Online -Name 'OpenSSH*' -ErrorAction Stop | ForEach-Object { $lines.Add('feature: ' + $_.Name + ' = ' + $_.State) } } catch { $lines.Add('feature query failed: ' + $_.Exception.Message) }
    $dir = Split-Path -Parent $SshdExe
    if (Test-Path -LiteralPath $dir) { $lines.Add('files in ' + $dir + ': ' + ((Get-ChildItem -LiteralPath $dir -Force | ForEach-Object { $_.Name }) -join ', ')) } else { $lines.Add($dir + ' does not exist') }
    $svc = Get-Service sshd -ErrorAction SilentlyContinue
    if ($svc) { $lines.Add('sshd service: ' + $svc.Status + ' / ' + $svc.StartType) } else { $lines.Add('sshd service: not present') }
    $lines.Add('pending restart flags: CBS=' + (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') + ' WU=' + (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'))
    $dism = Join-Path $env:windir 'Logs\DISM\dism.log'
    if (Test-Path -LiteralPath $dism) { $lines.Add('--- last lines of dism.log ---'); Get-Content -LiteralPath $dism -Tail 25 -ErrorAction SilentlyContinue | ForEach-Object { $lines.Add($_) } }
    $outDir = Join-Path $AgentHome 'out'
    if (-not (Test-Path -LiteralPath $outDir)) { $outDir = $env:TEMP }
    $path = Join-Path $outDir 'setup-error-report.txt'
    $lines | Set-Content -LiteralPath $path -Encoding ASCII
    Write-Host ('A report with details was written to ' + $path) -ForegroundColor Yellow
    if (Test-Path -LiteralPath $TailscaleExe) {
        $s = Invoke-Native $TailscaleExe @('file', 'cp', $path, ($DesktopName + ':'))
        if ($s.Code -eq 0) { Write-Host ('and sent to ' + $DesktopName + ' with Tailscale.') -ForegroundColor Yellow }
    }
    return $path
}

# A real login test through the live sshd on this computer. A one-off test key, allowed only from 127.0.0.1, is added to the
# authorised-keys file for a few seconds and removed again. Checks: the forced command answers ping, refuses whoami, and the
# stdin fallback works. Returns @{ Ok = $true/$false; Lines = @(...) }.
function Test-AgentLogin([string]$user) {
    $lines = New-Object System.Collections.Generic.List[string]
    $ok = $true
    $sshExe = Join-Path $env:windir 'System32\OpenSSH\ssh.exe'
    $keyPath = Join-Path $AgentHome 'out\selftest_key'
    $akBackup = [IO.File]::ReadAllText($AuthorizedKeys)
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    try {
        Remove-Item -LiteralPath $keyPath, ($keyPath + '.pub') -Force -ErrorAction SilentlyContinue
        $kg = Invoke-Native $SshKeygenExe @('-q', '-t', 'ed25519', '-N', '""', '-f', $keyPath, '-C', 'aegis-selftest')
        if ($kg.Code -ne 0) { throw ('could not make a test key: ' + ($kg.Out -join ' ')) }
        $pub = (Get-Content -LiteralPath ($keyPath + '.pub') -Raw).Trim()
        [IO.File]::WriteAllText($AuthorizedKeys, ($akBackup.TrimEnd() + "`r`n" + (New-AuthorizedKeysText '127.0.0.1' $pub)), $utf8)
        $common = @('-i', $keyPath, '-o', 'BatchMode=yes', '-o', 'IdentitiesOnly=yes', '-o', 'StrictHostKeyChecking=no', '-o', 'UserKnownHostsFile=NUL', '-o', 'ConnectTimeout=10', '-l', $user)
        $r = Invoke-Native $sshExe ($common + @('127.0.0.1', 'ping'))
        if ($r.Code -eq 0 -and (($r.Out -join ' ') -match 'ok agent=')) { $lines.Add('login test: ping answered by the agent: PASS') }
        else { $ok = $false; $lines.Add('login test: ping FAILED [' + $r.Code + '] ' + ($r.Out -join ' ')) }
        $r = Invoke-Native $sshExe ($common + @('127.0.0.1', 'whoami'))
        if ($r.Code -eq 3 -and (($r.Out -join ' ') -match 'REFUSED')) { $lines.Add('login test: a shell command (whoami) is refused: PASS') }
        else { $ok = $false; $lines.Add('login test: whoami was NOT refused as expected [' + $r.Code + '] ' + ($r.Out -join ' ')) }
        $r = Invoke-Native $sshExe ($common + @('-T', '127.0.0.1')) 'ping'
        if ($r.Code -eq 0 -and (($r.Out -join ' ') -match 'ok agent=')) { $lines.Add('login test: command on stdin (fallback): PASS') }
        else { $lines.Add('login test: command on stdin did not work [' + $r.Code + '] (only matters if the normal way fails) ' + ($r.Out -join ' ')) }
    } catch {
        $ok = $false
        $lines.Add('login test could not run: ' + $_.Exception.Message)
    } finally {
        [IO.File]::WriteAllText($AuthorizedKeys, $akBackup, $utf8)   # the test key is gone again
        Remove-Item -LiteralPath $keyPath, ($keyPath + '.pub') -Force -ErrorAction SilentlyContinue
    }
    if (-not $ok) {
        try {
            $ev = Get-WinEvent -LogName 'OpenSSH/Operational' -MaxEvents 12 -ErrorAction Stop | ForEach-Object { ($_.TimeCreated.ToString('s') + ' ' + ($_.Message -replace '\s+', ' ')) }
            $lines.Add('recent sshd log lines:')
            $ev | ForEach-Object { $lines.Add('  ' + $_) }
        } catch {}
    }
    return @{ Ok = $ok; Lines = @($lines) }
}

# ---------------------------------------------------------------- uninstall
function Invoke-Uninstall {
    Head 'Removing the Aegis agent'
    $state = $null
    if (Test-Path -LiteralPath $StatePath) { try { $state = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json } catch {} }
    Act "remove the scheduled task '$TaskName'" { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue }
    Act "remove the firewall rule '$RuleName'" { Remove-NetFirewallRule -Name $RuleName -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $SshdConfig) {
        Act 'remove the Aegis blocks from sshd_config (the rest is kept)' {
            $text = [IO.File]::ReadAllText($SshdConfig)
            $backup = $SshdConfig + '.before-uninstall-' + (Get-Date -Format 'yyyyMMdd-HHmmss')
            Copy-Item -LiteralPath $SshdConfig -Destination $backup
            [IO.File]::WriteAllText($SshdConfig, ((Remove-AegisBlocks $text).TrimEnd() + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
            Say ('  backup of the previous file: ' + $backup)
        }
    }
    $sshdWasOurs = $true
    $defaultRuleWasOn = $false
    if ($state) {
        $sshdWasOurs = -not [bool]$state.sshd_existed_before
        $defaultRuleWasOn = [bool]$state.default_rule_was_enabled -and [bool]$state.sshd_existed_before
    }
    if ($sshdWasOurs) {
        Act 'stop sshd and set it to Disabled (OpenSSH Server was not here before this setup)' {
            Stop-Service sshd -Force -ErrorAction SilentlyContinue
            Set-Service sshd -StartupType Disabled -ErrorAction SilentlyContinue
        }
        if ($RemoveOpenSSH) {
            Act 'remove the OpenSSH Server Windows feature' { Remove-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0' | Out-Null }
        }
    } else {
        Act 'restart sshd without the Aegis settings (it was here before this setup)' { Restart-Service sshd -ErrorAction SilentlyContinue }
        if ($defaultRuleWasOn) { Act "turn Windows' own OpenSSH firewall rule back on (it was on before)" { Enable-NetFirewallRule -Name $DefaultRuleName -ErrorAction SilentlyContinue } }
    }
    Act "delete everything in $AgentHome except the logs folder" {
        Get-ChildItem -LiteralPath $AgentHome -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'logs' } |
            ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }
    }
    Say ''
    Say ('Done. The desktop can no longer log in here. The log of what it did is kept in ' + (Join-Path $AgentHome 'logs'))
}

# ---------------------------------------------------------------- install
function Invoke-Install {
    Head 'Checks (nothing is changed yet)'
    $problems = New-Object System.Collections.Generic.List[string]

    if (-not (Test-IsAdmin)) {
        if ($DryRun) { Say '  (not running as Administrator: fine for a dry run, required for the real run)' }
        else { $problems.Add('Run this from a PowerShell window opened with "Run as administrator".') }
    }
    $os = [Environment]::OSVersion.Version
    if ($os.Major -lt 10 -or ($os.Major -eq 10 -and $os.Build -lt 17763)) { $problems.Add('Windows 10 version 1809 or newer is required for the OpenSSH Server feature.') }

    $here = $PSScriptRoot
    foreach ($name in $ExpectedHashes.Keys) {
        $path = Join-Path $here $name
        $want = [string]$ExpectedHashes[$name]
        if ($want -like '@@*') { $problems.Add("This copy of the setup script has no checksum for $name (it was not built by the packaging step).") ; continue }
        if (-not (Test-Path -LiteralPath $path)) { $problems.Add("$name must be in the same folder as this script ($here)."); continue }
        $got = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
        if ($got -ne $want.ToUpperInvariant()) { $problems.Add("$name does not match the checksum inside this script (got $got). Do not run it; ask for a fresh copy.") }
        else { Say ('  checksum ok: ' + $name + '  ' + $got) }
    }

    $user = Get-TargetUser
    if (-not $user) { $problems.Add('Could not tell which Windows user is signed in. Re-run with -SshUser "<your user name>".') }
    $pattern = ''
    if ($user) { try { $pattern = ConvertTo-SshdUserPattern $user; Say ('  SSH will be allowed for exactly one user: ' + $user) } catch { $problems.Add($_.Exception.Message) } }

    if (-not (Test-Path -LiteralPath $TailscaleExe)) { $problems.Add('Tailscale is not installed here (expected ' + $TailscaleExe + ').') }
    else {
        $st = Invoke-Native $TailscaleExe @('status')
        if ($st.Code -ne 0) { $problems.Add('Tailscale is not running or not signed in.') }
        else {
            $line = $st.Out | Where-Object { $_ -match ('^\s*' + [regex]::Escape($DesktopIp) + '\s+' + [regex]::Escape($DesktopName) + '\s') } | Select-Object -First 1
            if ($line) { Say ('  Tailscale sees the desktop: ' + $DesktopIp + ' = ' + $DesktopName) }
            else { $problems.Add("Tailscale does not list $DesktopName at $DesktopIp. Refusing to guess which machine to trust.") }
        }
    }

    $sshdSvc = Get-Service sshd -ErrorAction SilentlyContinue
    # "installed" means the program files are really there, not just that Windows says so
    $installed = Test-OpenSSHFiles
    if ($sshdSvc) { Say ('  OpenSSH Server is already here (service: ' + $sshdSvc.Status + ', start: ' + $sshdSvc.StartType + ')') }
    if ($sshdSvc -and $sshdSvc.Status -eq 'Running') {
        Say '  NOTE: sshd is already running. This setup will restrict it to key-only login for one user and move it behind a'
        Say '        firewall rule for the desktop only. Anything else that logs in over SSH here will stop working.'
    }
    $listener = Get-NetTCPConnection -LocalPort 22 -State Listen -ErrorAction SilentlyContinue | Where-Object { $_.OwningProcess -ne 0 }
    if ($listener -and -not $sshdSvc) { $problems.Add('Something other than sshd is already listening on port 22.') }

    if ($problems.Count -gt 0) {
        Say ''
        Write-Host 'Cannot continue:' -ForegroundColor Red
        $problems | ForEach-Object { Write-Host ('  - ' + $_) -ForegroundColor Red }
        exit 1
    }

    Head 'The plan'
    Say ('  agent folder:   ' + $AgentHome)
    Say ('  allowed user:   ' + $user + '   (key-only, from ' + $DesktopIp + ' only)')
    Say ('  firewall:       TCP 22 allowed only from ' + $DesktopIp + "; Windows' open OpenSSH rule switched off")
    Say ('  OpenSSH Server: ' + $(if ($installed) { 'already installed' } else { 'will be installed first (needs internet, about 1 minute; Windows may ask for a restart, and if so this script stops before changing anything else)' }))
    Say '  updates:        the desktop can install new versions of the agent only from a package signed by its separate update key'
    $isAdmin = $false
    try { $isAdmin = [bool](Get-LocalGroupMember -Group 'Administrators' -ErrorAction Stop | Where-Object { $_.Name -like ('*\' + $user) }) } catch {}
    if (-not $isAdmin) { Say '  NOTE: this user is not an administrator, so signed updates will not be able to write the agent files (the other features work).' }
    Say ('  nightly task:   ' + $(if ($NoTask) { 'skipped (-NoTask)' } else { '03:30 daily as ' + $user + ', low priority, sends a small zip to ' + $DesktopName }))
    if ($DryRun) { Say ''; Say '  This is a DRY RUN: the lines below show each step and nothing is changed.' }
    else {
        Say ''
        $answer = Read-Host 'Type YES (capitals) to apply these changes, anything else to stop'
        if ($answer -cne 'YES') { Say 'Stopped. Nothing was changed.'; exit 0 }
    }

    $state = [ordered]@{
        version = $SetupVersion
        installed_at = (Get-Date).ToString('s')
        user = $user
        sshd_existed_before = [bool]$sshdSvc
        sshd_was_running = [bool]($sshdSvc -and $sshdSvc.Status -eq 'Running')
        default_rule_was_enabled = $false
    }
    $defaultRule = Get-NetFirewallRule -Name $DefaultRuleName -ErrorAction SilentlyContinue
    if ($defaultRule -and $defaultRule.Enabled -eq 'True') { $state.default_rule_was_enabled = $true }
    $oldState = $null
    if (Test-Path -LiteralPath $StatePath) { try { $oldState = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json } catch {} }
    $exeUtc = $null; $homeUtc = $null
    if (Test-Path -LiteralPath $SshdExe) { $exeUtc = (Get-Item -LiteralPath $SshdExe).CreationTimeUtc }
    if (Test-Path -LiteralPath $AgentHome) { $homeUtc = (Get-Item -LiteralPath $AgentHome).CreationTimeUtc }
    $state.sshd_existed_before = Resolve-SshdExistedBefore ([bool]$sshdSvc) $oldState $exeUtc $homeUtc
    if ($oldState -and $null -ne $oldState.default_rule_was_enabled) { $state.default_rule_was_enabled = [bool]$oldState.default_rule_was_enabled }
    if ($oldState -and $null -ne $oldState.sshd_was_running) { $state.sshd_was_running = [bool]$oldState.sshd_was_running }
    if (-not $state.sshd_existed_before) { $state.default_rule_was_enabled = $false; $state.sshd_was_running = $false }

    Head '1. OpenSSH Server (first: if Windows needs a restart for it, nothing else has been changed yet)'
    if ($installed) { Say '  already installed' }
    else { Act 'install the OpenSSH Server Windows feature and check that sshd.exe is really there' { Install-OpenSSHServer } }

    Head '2. Agent folder'
    Act "create $AgentHome and copy the two scripts in" {
        New-Item -ItemType Directory -Force -Path $AgentHome, (Join-Path $AgentHome 'logs'), (Join-Path $AgentHome 'out') | Out-Null
        Copy-Item -LiteralPath (Join-Path $here $AgentSourceName) -Destination (Join-Path $AgentHome 'aegis_agent.ps1') -Force
        Copy-Item -LiteralPath (Join-Path $here 'aegis_inventory.ps1') -Destination (Join-Path $AgentHome 'aegis_inventory.ps1') -Force
    }
    Act 'write config.json, hashes.json and state.json' {
        (@{ desktop_name = $DesktopName; desktop_ip = $DesktopIp } | ConvertTo-Json) | Set-Content -LiteralPath (Join-Path $AgentHome 'config.json') -Encoding ASCII
        (@{ agent_sha256 = $ExpectedHashes[$AgentSourceName]; inventory_sha256 = $ExpectedHashes['aegis_inventory.ps1'] } | ConvertTo-Json) | Set-Content -LiteralPath (Join-Path $AgentHome 'hashes.json') -Encoding ASCII
        ($state | ConvertTo-Json) | Set-Content -LiteralPath $StatePath -Encoding ASCII
    }
    Act 'write allowed_signers (the desktop update-signing public key, namespace aegis-agent-update only) and make the staging and backup folders' {
        [IO.File]::WriteAllText($SignersFile, (New-AllowedSignersText $SigningPublicKey), (New-Object System.Text.UTF8Encoding($false)))
        New-Item -ItemType Directory -Force -Path (Join-Path $AgentHome 'staging'), (Join-Path $AgentHome 'backup') | Out-Null
    }
    Act 'lock the folder: SYSTEM and Administrators full control, you read-only (write only in logs and out)' {
        & icacls.exe $AgentHome /inheritance:r /grant:r 'SYSTEM:(OI)(CI)F' 'Administrators:(OI)(CI)F' ($user + ':(OI)(CI)RX') | Out-Null
        & icacls.exe (Join-Path $AgentHome 'logs') /grant ($user + ':(OI)(CI)M') | Out-Null
        & icacls.exe (Join-Path $AgentHome 'out') /grant ($user + ':(OI)(CI)M') | Out-Null
    }

    Head '3. Firewall (done before sshd is started, so it is never open to the whole network)'
    Act "switch off Windows' own wide-open rule '$DefaultRuleName'" { Disable-NetFirewallRule -Name $DefaultRuleName -ErrorAction SilentlyContinue }
    Act "allow TCP 22 only from $DesktopIp (rule '$RuleName')" {
        Remove-NetFirewallRule -Name $RuleName -ErrorAction SilentlyContinue
        New-NetFirewallRule -Name $RuleName -DisplayName 'Aegis agent SSH (desktop only, via Tailscale)' -Direction Inbound -Action Allow -Protocol TCP -LocalPort 22 -RemoteAddress $DesktopIp -Profile Any | Out-Null
    }

    Head '4. Key and sshd settings'
    Act 'write the authorised-keys file (one key, restrict + from=desktop) and lock its permissions' {
        [IO.File]::WriteAllText($AuthorizedKeys, (New-AuthorizedKeysText $DesktopIp $PublicKey), (New-Object System.Text.UTF8Encoding($false)))
        & icacls.exe $AuthorizedKeys /inheritance:r /grant:r 'SYSTEM:F' 'Administrators:F' ($user + ':R') | Out-Null
    }
    Act 'create sshd_config and the host keys if this is a first install' {
        if (-not (Test-Path -LiteralPath $SshdConfig)) {
            New-Item -ItemType Directory -Force -Path $SshDir | Out-Null
            $default = Join-Path $env:windir 'System32\OpenSSH\sshd_config_default'
            if (Test-Path -LiteralPath $default) { Copy-Item -LiteralPath $default -Destination $SshdConfig }
            else {
                [IO.File]::WriteAllText($SshdConfig, $MinimalSshdConfig, (New-Object System.Text.UTF8Encoding($false)))
                Say '  (Windows has no sshd_config_default on this computer, so a minimal base config was written instead)'
            }
        }
        if (-not (Test-Path -LiteralPath (Join-Path $SshDir 'ssh_host_ed25519_key'))) {
            Start-Service sshd          # the first start creates the host keys; the firewall is already closed to everyone else
            Start-Sleep -Seconds 3
            Stop-Service sshd -Force
            if (-not (Test-Path -LiteralPath (Join-Path $SshDir 'ssh_host_ed25519_key'))) { throw 'sshd did not create its host keys on first start.' }
        }
    }
    Act 'merge the Aegis settings into sshd_config, test the result with sshd -t, then swap it in (the old file is backed up)' {
        $orig = [IO.File]::ReadAllText($SshdConfig)
        $new = New-SshdConfigText $orig $pattern
        $tmp = $SshdConfig + '.aegis-new'
        [IO.File]::WriteAllText($tmp, $new, (New-Object System.Text.UTF8Encoding($false)))
        $t = Invoke-Native $SshdExe @('-t', '-f', $tmp)
        if ($t.Code -ne 0) { Remove-Item -LiteralPath $tmp -Force; throw ('sshd rejected the new config, nothing was changed: ' + ($t.Out -join ' ')) }
        $eff = Invoke-Native $SshdExe @('-T', '-f', $tmp, '-C', ('user=' + $user.ToLowerInvariant() + ',host=' + $env:COMPUTERNAME + ',addr=' + $DesktopIp))
        $effText = ($eff.Out -join "`n").ToLowerInvariant()
        foreach ($need in @('passwordauthentication no', 'pubkeyauthentication yes', 'authenticationmethods publickey', 'permittty no', 'allowtcpforwarding no', 'aegis_agent.ps1', 'c:/programdata/aegisagent/authorized_keys')) {
            if (-not $effText.Contains($need)) { Remove-Item -LiteralPath $tmp -Force; throw ("the effective sshd settings for the desktop are missing: '" + $need + "'. Nothing was changed.") }
        }
        Copy-Item -LiteralPath $SshdConfig -Destination ($SshdConfig + '.before-aegis-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
        Move-Item -LiteralPath $tmp -Destination $SshdConfig -Force
        Say '  sshd_config is valid and the effective settings for the desktop were checked.'
    }

    Head '5. Service'
    Act 'set sshd to start automatically, restart it on failure, and start it' {
        Set-Service sshd -StartupType Automatic
        & sc.exe failure sshd reset= 86400 actions= restart/60000/restart/60000/restart/60000 | Out-Null
        Restart-Service sshd
    }

    if (-not $NoTask) {
        Head '6. Nightly inventory'
        Act "register the scheduled task '$TaskName' (03:30, runs as $user, low priority)" {
            $argText = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + (Join-Path $AgentHome 'aegis_agent.ps1') + '" -Run "inventory send"'
            $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $argText
            $trigger = New-ScheduledTaskTrigger -Daily -At '03:30'
            $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 2) -MultipleInstances IgnoreNew
            $principal = New-ScheduledTaskPrincipal -UserId ($env:COMPUTERNAME + '\' + $user) -LogonType Interactive -RunLevel Limited
            Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Description 'Reads file sizes only and sends a small summary zip to the Aegis desktop.' -Force | Out-Null
        }
    }

    Head '7. Verify and report'
    if (-not $DryRun) {
        $listening = Get-NetTCPConnection -LocalPort 22 -State Listen -ErrorAction SilentlyContinue
        $svc = Get-Service sshd
        $rule = Get-NetFirewallRule -Name $RuleName -ErrorAction SilentlyContinue
        $ping = Invoke-Native 'powershell.exe' @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $AgentHome 'aegis_agent.ps1'), '-Run', 'ping')
        Start-Sleep -Seconds 2   # let sshd finish starting before the login test
        $login = Test-AgentLogin $user
        $login.Lines | ForEach-Object { Say ('  ' + $_) }
        if ($login.Ok) { Write-Host '  LOGIN TEST PASSED: the desktop key reaches only the agent.' -ForegroundColor Green }
        else { Write-Host '  LOGIN TEST FAILED: the desktop will not be able to use this yet. Nothing is exposed (key-only, one address); send the report back or run -Uninstall.' -ForegroundColor Red }
        $fp = ''
        $hostPub = Join-Path $SshDir 'ssh_host_ed25519_key.pub'
        if (Test-Path -LiteralPath $hostPub) { $fp = (Invoke-Native $SshKeygenExe @('-lf', $hostPub)).Out -join ' ' }
        $report = @(
            'Aegis agent setup report',
            ('time: ' + (Get-Date -Format 's')),
            ('computer: ' + $env:COMPUTERNAME + '  user: ' + $user),
            ('sshd service: ' + $svc.Status + ' / ' + $svc.StartType),
            ('listening on 22: ' + [bool]$listening),
            ('firewall rule ' + $RuleName + ': ' + $(if ($rule) { $rule.Enabled } else { 'missing' })),
            ('agent self-test (ping): ' + ($ping.Out -join ' ')),
            ('login test through sshd: ' + $(if ($login.Ok) { 'PASS' } else { 'FAIL' })),
            ($login.Lines | ForEach-Object { '   ' + $_ }),
            ('host key: ' + $fp),
            ('agent sha256: ' + $ExpectedHashes[$AgentSourceName]),
            ('inventory sha256: ' + $ExpectedHashes['aegis_inventory.ps1']),
            ('setup version: ' + $SetupVersion)
        )
        $report | ForEach-Object { Say ('  ' + $_) }
        $reportPath = Join-Path $AgentHome 'out\setup-report.txt'
        $report | Set-Content -LiteralPath $reportPath -Encoding ASCII
        if (Test-Path -LiteralPath $hostPub) {
            $hostCopy = Join-Path $AgentHome 'out\laptop_ssh_host_ed25519_key.pub'
            Copy-Item -LiteralPath $hostPub -Destination $hostCopy -Force
            $s1 = Invoke-Native $TailscaleExe @('file', 'cp', $reportPath, $hostCopy, ($DesktopName + ':'))
            if ($s1.Code -eq 0) { Say ('  sent the report and the host key to ' + $DesktopName + ' with Tailscale') }
            else { Say ('  could not send them automatically (' + ($s1.Out -join ' ') + '); the files are in ' + (Join-Path $AgentHome 'out')) }
        }
    } else {
        Say '  [dry run] would: check the service, port and firewall rule, run the agent self-test, and send the report + host key'
    }

    Say ''
    Say 'Finished.'
    Say 'To undo:   .\aegis_agent_setup.ps1 -Uninstall'
    Say 'Emergency: Stop-Service sshd; Set-Service sshd -StartupType Disabled'
    Say 'Also worth doing once, on the Tailscale admin page (login.tailscale.com > Machines > this laptop): turn off key expiry,'
    Say 'otherwise this laptop silently drops off the tailnet when its key expires and the desktop cannot reach it.'
}

if ($MyInvocation.InvocationName -eq '.') { return }   # dot-sourced by the tests: stop after the definitions
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------- main
try {
    if ($SelfTest) {
        if (-not (Test-IsAdmin)) { Write-Host 'Run this from a PowerShell window opened with "Run as administrator".' -ForegroundColor Red; exit 1 }
        $u = Get-TargetUser
        if (-not $u) { Write-Host 'Could not tell which user is signed in; use -SshUser.' -ForegroundColor Red; exit 1 }
        $res = Test-AgentLogin $u
        $res.Lines | ForEach-Object { Say $_ }
        if ($res.Ok) { Write-Host 'LOGIN TEST PASSED' -ForegroundColor Green; exit 0 } else { Write-Host 'LOGIN TEST FAILED' -ForegroundColor Red; exit 1 }
    }
    if ($Uninstall) {
        if (-not (Test-IsAdmin) -and -not $DryRun) { Write-Host 'Run this from a PowerShell window opened with "Run as administrator".' -ForegroundColor Red; exit 1 }
        if (-not $DryRun) {
            $a = Read-Host 'Type YES (capitals) to remove the Aegis agent from this laptop'
            if ($a -cne 'YES') { Say 'Stopped. Nothing was changed.'; exit 0 }
        }
        Invoke-Uninstall
    } else {
        Invoke-Install
    }
} catch {
    $msg = $_.Exception.Message
    Write-Host ''
    if ($msg.StartsWith('RESTART:')) {
        Write-Host $msg.Substring(8).Trim() -ForegroundColor Yellow
        [void](Write-ErrorReport $msg ([string]$_.ScriptStackTrace))
        exit 3
    }
    Write-Host ('Stopped with an error: ' + $msg) -ForegroundColor Red
    [void](Write-ErrorReport $msg ([string]$_.ScriptStackTrace))
    Write-Host 'Some steps may already have been applied. You can run this script again (it is safe to repeat),' -ForegroundColor Red
    Write-Host 'or run  .\aegis_agent_setup.ps1 -Uninstall  to put everything back.' -ForegroundColor Red
    exit 1
}
