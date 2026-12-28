<#
  aegis_agent.ps1 - the ONLY command the Aegis desktop's SSH key can run on this computer.

  How it is reached: sshd is configured (ForceCommand) so that the desktop's key always runs this script. The text the
  desktop sent arrives in $env:SSH_ORIGINAL_COMMAND (or, as a fallback, as one line on stdin). It is split into a verb and
  arguments and checked here. It is never
  handed to a shell, never evaluated, and never used to build a command line, so there is nothing to "inject" into.

  What it can do (version 1): ping, status, ls <folder>, hash <file>, send <file>, inventory [send], log [n], help.
  Everything is READ-ONLY on your files. The only things it writes are its own log and its own inventory output under
  C:\ProgramData\AegisAgent. There is deliberately no verb that deletes, moves, renames or edits your files.

  Refused on purpose: relative paths, "..", wildcards, alternate data streams, links, OneDrive online-only placeholders
  (reading them would download them), and a deny list of credential and browser-profile locations.

  Every call is appended to C:\ProgramData\AegisAgent\logs\agent.log (time, who from, verb, arguments, result).

  Local use only (the nightly task): -Run "inventory send". SSH cannot pass parameters; it can only set the command text.
#>
param([string]$Run = '')

Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch {}

$AgentVersion = '1'
# the folder this script lives in (C:\ProgramData\AegisAgent once installed); AEGIS_AGENT_HOME overrides it for tests
$AgentHome = if ($env:AEGIS_AGENT_HOME) { $env:AEGIS_AGENT_HOME } else { $PSScriptRoot }
$LogFile = Join-Path $AgentHome 'logs\agent.log'
$OutRoot = Join-Path $AgentHome 'out'
$LockFile = Join-Path $OutRoot 'inventory.lock'
$InventoryScript = Join-Path $AgentHome 'aegis_inventory.ps1'
$HashesFile = Join-Path $AgentHome 'hashes.json'
$TailscaleExe = 'C:\Program Files\Tailscale\tailscale.exe'
$MaxCommandChars = 1000
$LsDefault = 500
$LsMax = 3000
$KeepDays = 8

# ---- config (written by the setup script) ----
$DesktopName = 'desktop-u6qag2s'
$cfgPath = Join-Path $AgentHome 'config.json'
if (Test-Path -LiteralPath $cfgPath) {
    try {
        $cfg = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
        if ($cfg.desktop_name -and ([string]$cfg.desktop_name) -match '^[A-Za-z0-9.-]{1,80}$') { $DesktopName = [string]$cfg.desktop_name }
    } catch {}
}

$Source = 'unknown'
if ($Run) { $Source = 'local' }
elseif ($env:SSH_CLIENT) { $Source = ($env:SSH_CLIENT -split ' ')[0] }

# ---- deny list: places an SSH key must never reach (lower case, backslash form) ----
$DenyFragments = @(
    '\.ssh', '\.gnupg', '\.aws', '\.azure', '\.kube', '\.docker\config', '\.config\gh', '\.git-credentials', '\_netrc',
    '\appdata\local\google\chrome\user data', '\appdata\local\microsoft\edge\user data', '\appdata\local\bravesoftware',
    '\appdata\roaming\mozilla', '\appdata\roaming\opera', '\appdata\local\vivaldi',
    '\appdata\roaming\microsoft\credentials', '\appdata\local\microsoft\credentials', '\appdata\roaming\microsoft\protect',
    '\appdata\roaming\microsoft\windows\powershell\psreadline',
    '\windows\system32\config', '\windows\system32\winevt\logs\security',
    '\programdata\ssh', '\programdata\aegisagent\authorized_keys', '\programdata\microsoft\crypto',
    '\appdata\roaming\discord', '\appdata\roaming\signal', '\appdata\roaming\telegram desktop'
)
$DenyNamePattern = '^(login data|cookies|web data|local state|logins\.json|key[34]\.db|id_rsa|id_ed25519|id_ecdsa|.*\.(kdbx|pfx|p12|pem|ppk))$'

function Write-AgentLog([string]$text) {
    try {
        $dir = Split-Path -Parent $LogFile
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        if ((Test-Path -LiteralPath $LogFile) -and ((Get-Item -LiteralPath $LogFile).Length -gt 5MB)) {
            Move-Item -LiteralPath $LogFile -Destination ($LogFile + '.1') -Force
        }
        $clean = $text -replace '[\x00-\x1f]', '?'
        Add-Content -LiteralPath $LogFile -Value ((Get-Date -Format 's') + ' ' + $clean) -Encoding ASCII
    } catch {}
}

function Refuse([string]$why) { throw ('REFUSED: ' + $why) }

# Split "verb arg "quoted arg"" into tokens. Quotes only group; there are no escapes and nothing is expanded.
function Split-AgentCommand([string]$text) {
    $tokens = New-Object System.Collections.Generic.List[string]
    $i = 0
    $n = $text.Length
    while ($i -lt $n) {
        $c = $text[$i]
        if ($c -eq ' ') { $i++; continue }
        if ($c -eq '"') {
            $j = $text.IndexOf('"', $i + 1)
            if ($j -lt 0) { Refuse 'unbalanced quote' }
            $tokens.Add($text.Substring($i + 1, $j - $i - 1))
            $i = $j + 1
            if ($i -lt $n -and $text[$i] -ne ' ') { Refuse 'text right after a closing quote' }
        } else {
            $j = $text.IndexOf(' ', $i)
            if ($j -lt 0) { $j = $n }
            $t = $text.Substring($i, $j - $i)
            if ($t.Contains('"')) { Refuse 'stray quote' }
            $tokens.Add($t)
            $i = $j
        }
    }
    return , $tokens.ToArray()
}

# Validate and normalise a path argument. Returns the full path. Throws REFUSED on anything unusual.
function Resolve-AgentPath([string]$p) {
    if ([string]::IsNullOrWhiteSpace($p)) { Refuse 'a path is required' }
    if ($p.Length -gt 400) { Refuse 'path too long' }
    if ($p -notmatch '^[A-Za-z]:\\') { Refuse 'the path must be absolute, like C:\Users\...' }
    if ($p -match '[\*\?<>\|"]') { Refuse 'wildcards and special characters are not allowed' }
    if ($p.Substring(2).Contains(':')) { Refuse 'alternate data streams are not allowed' }
    foreach ($seg in $p.Substring(3).Split('\')) {
        if ($seg -eq '..' -or $seg -eq '.') { Refuse 'dot segments are not allowed' }
        if ($seg -ne $seg.TrimEnd(' ', '.')) { Refuse 'segments ending in a dot or space are not allowed' }
    }
    $full = [System.IO.Path]::GetFullPath($p).TrimEnd('\')
    if ($full.Length -lt 3) { $full = $full + '\' }
    $low = $full.ToLowerInvariant()
    foreach ($frag in $DenyFragments) {
        if ($low.Contains($frag)) { Refuse 'that location is on the deny list' }
    }
    if ([System.IO.Path]::GetFileName($low) -match $DenyNamePattern) { Refuse 'that file name is on the deny list' }
    # no links anywhere on the way to it (a link could point into the deny list)
    $parts = $full.Substring(3).Split('\') | Where-Object { $_ }
    $walk = $full.Substring(0, 3)
    foreach ($part in $parts) {
        $walk = Join-Path $walk $part
        if (Test-Path -LiteralPath $walk) {
            $attr = [int](Get-Item -LiteralPath $walk -Force).Attributes
            if ($attr -band 0x400) { Refuse ('a link is in the way: ' + $walk) }
        }
    }
    return $full
}

function Get-RegularFile([string]$p) {
    $full = Resolve-AgentPath $p
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { Refuse 'not a file' }
    $item = Get-Item -LiteralPath $full -Force
    $attr = [int]$item.Attributes
    if ($attr -band 0x400) { Refuse 'links are not followed' }
    if ($attr -band (0x400000 -bor 0x40000 -bor 0x1000)) { Refuse 'online-only placeholder: reading it would download it' }
    return $item
}

function Send-ToDesktop([string]$fullPath) {
    if (-not (Test-Path -LiteralPath $TailscaleExe)) { throw 'tailscale is not installed here' }
    # Windows PowerShell turns a native program's stderr into errors; with 'Stop' that would abort a successful run.
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $TailscaleExe file cp $fullPath ($DesktopName + ':') 2>&1 | ForEach-Object { "$_" }
        $rc = $LASTEXITCODE
    } finally { $ErrorActionPreference = $prev }
    if ($rc -ne 0) { throw ('tailscale file cp failed: ' + ($out -join ' ')) }
    return ($out -join ' ')
}

function Invoke-Verb([string]$verb, [string[]]$a) {
    switch ($verb) {
        'ping' {
            if ($a.Count -gt 0) { Refuse 'ping takes no arguments' }
            'ok agent={0} host={1} user={2} time={3}' -f $AgentVersion, $env:COMPUTERNAME, $env:USERNAME, (Get-Date -Format 's')
        }
        'help' {
            if ($a.Count -gt 0) { Refuse 'help takes no arguments' }
            'aegis agent v' + $AgentVersion + '. verbs: ping | status | ls <folder> [max] | hash <file> | send <file> | inventory [send] | log [n] | help'
            'read-only on your files; paths must be absolute; no wildcards, links or deny-listed locations'
        }
        'status' {
            if ($a.Count -gt 0) { Refuse 'status takes no arguments' }
            Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | ForEach-Object { 'disk {0} free_bytes={1} size_bytes={2}' -f $_.DeviceID, $_.FreeSpace, $_.Size }
            $os = Get-CimInstance Win32_OperatingSystem
            'uptime_hours={0:N1}' -f ((Get-Date) - $os.LastBootUpTime).TotalHours
            $bat = @(Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue)
            if ($bat.Count -gt 0) { 'battery_percent={0} status_code={1}' -f $bat[0].EstimatedChargeRemaining, $bat[0].BatteryStatus } else { 'battery=none' }
            $newest = $null
            if (Test-Path -LiteralPath $OutRoot) { $newest = Get-ChildItem -LiteralPath $OutRoot -Filter '*.zip' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1 }
            if ($newest) { 'last_inventory={0} size_bytes={1}' -f $newest.LastWriteTime.ToString('s'), $newest.Length } else { 'last_inventory=none' }
            'agent_version=' + $AgentVersion
        }
        'ls' {
            if ($a.Count -lt 1 -or $a.Count -gt 2) { Refuse 'usage: ls <folder> [max]' }
            $max = $LsDefault
            if ($a.Count -eq 2) {
                if ($a[1] -notmatch '^\d{1,4}$') { Refuse 'max must be a number' }
                $max = [int]$a[1]
                if ($max -lt 1 -or $max -gt $LsMax) { Refuse ('max must be 1..' + $LsMax) }
            }
            $full = Resolve-AgentPath $a[0]
            if (-not (Test-Path -LiteralPath $full -PathType Container)) { Refuse 'not a folder' }
            Get-ChildItem -LiteralPath $full -Force -ErrorAction SilentlyContinue | Select-Object -First $max | ForEach-Object {
                $attr = [int]$_.Attributes
                $kind = 'f'
                if ($_.PSIsContainer) { $kind = 'd' }
                if ($attr -band 0x400) { $kind = 'l' }
                $size = ''
                if (-not $_.PSIsContainer) { $size = $_.Length }
                '{0}{1}{2}{1}{3}{1}{4}' -f $kind, "`t", $size, $_.LastWriteTime.ToString('s'), $_.Name
            }
        }
        'hash' {
            if ($a.Count -ne 1) { Refuse 'usage: hash <file>' }
            $item = Get-RegularFile $a[0]
            $h = Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256
            '{0}  {1}  {2}' -f $h.Hash.ToLowerInvariant(), $item.Length, $item.FullName
        }
        'send' {
            if ($a.Count -ne 1) { Refuse 'usage: send <file>' }
            $item = Get-RegularFile $a[0]
            $msg = Send-ToDesktop $item.FullName
            'sent {0} ({1} bytes) to {2} {3}' -f $item.FullName, $item.Length, $DesktopName, $msg
        }
        'inventory' {
            $send = $false
            if ($a.Count -gt 1) { Refuse 'usage: inventory [send]' }
            if ($a.Count -eq 1) { if ($a[0] -eq 'send') { $send = $true } else { Refuse 'usage: inventory [send]' } }
            if (-not (Test-Path -LiteralPath $InventoryScript)) { throw 'the inventory script is missing from the agent folder' }
            # the script that is about to run must be exactly the one the setup installed
            $expected = $null
            if (Test-Path -LiteralPath $HashesFile) { try { $expected = [string](Get-Content -LiteralPath $HashesFile -Raw | ConvertFrom-Json).inventory_sha256 } catch {} }
            if (-not $expected) { throw 'hashes.json is missing, so the inventory script cannot be trusted' }
            $actual = (Get-FileHash -LiteralPath $InventoryScript -Algorithm SHA256).Hash
            if ($actual -ne $expected.ToUpperInvariant()) { throw 'the inventory script was changed after setup; refusing to run it' }
            if (-not (Test-Path -LiteralPath $OutRoot)) { New-Item -ItemType Directory -Force -Path $OutRoot | Out-Null }
            $lock = $null
            try { $lock = [System.IO.File]::Open($LockFile, 'OpenOrCreate', 'ReadWrite', 'None') } catch { Refuse 'an inventory is already running' }
            try {
                $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
                $dir = Join-Path $OutRoot ('laptop-inventory-' + $stamp)
                $argList = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $InventoryScript, '-OutDir', $dir)
                if ($send) { $argList += @('-SendTo', $DesktopName) }
                $prev = $ErrorActionPreference
                $ErrorActionPreference = 'Continue'
                try {
                    & powershell.exe @argList 2>&1 | ForEach-Object { "$_" }
                    $rc = $LASTEXITCODE
                } finally { $ErrorActionPreference = $prev }
                if ($rc -ne 0) { throw ('inventory script exited with ' + $rc) }
                # keep only recent output, and only inside our own folder
                $cut = (Get-Date).AddDays(-$KeepDays)
                Get-ChildItem -LiteralPath $OutRoot -Force -ErrorAction SilentlyContinue |
                    Where-Object { $_.Name -like 'laptop-inventory-*' -and $_.LastWriteTime -lt $cut } |
                    ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }
                'inventory done: ' + $dir + '.zip'
            } finally {
                if ($lock) { $lock.Dispose() }
            }
        }
        'log' {
            $n = 50
            if ($a.Count -gt 1) { Refuse 'usage: log [n]' }
            if ($a.Count -eq 1) {
                if ($a[0] -notmatch '^\d{1,3}$') { Refuse 'n must be a number' }
                $n = [int]$a[0]
                if ($n -lt 1 -or $n -gt 500) { Refuse 'n must be 1..500' }
            }
            if (Test-Path -LiteralPath $LogFile) { Get-Content -LiteralPath $LogFile -Tail $n } else { '(no log yet)' }
        }
        default { Refuse ('unknown verb; try: help') }
    }
}

# ---------------------------------------------------------------- main
$cmdText = $Run
if (-not $cmdText) { $cmdText = [string]$env:SSH_ORIGINAL_COMMAND }
if (-not $cmdText -and $env:SSH_CLIENT) {
    # Fallback for an SSH session where sshd did not pass the command in the environment: the desktop can send the
    # same one-line command on stdin instead. It goes through exactly the same checks. Only read in an SSH session
    # (SSH_CLIENT is set by sshd), so running this script by hand never waits for input.
    try {
        $pending = [Console]::In.ReadLineAsync()
        if ($pending.Wait(8000)) { $cmdText = [string]$pending.Result }
    } catch {}
}
$code = 0
$verb = '(none)'
$argText = ''
try {
    if ([string]::IsNullOrWhiteSpace($cmdText)) {
        Write-AgentLog ('src=' + $Source + ' verb=(none)')
        'aegis agent v' + $AgentVersion + ': no command given. Try: help'
        exit 2
    }
    if ($cmdText.Length -gt $MaxCommandChars) { Refuse 'command too long' }
    if ($cmdText -match '[\x00-\x1f]') { Refuse 'control characters are not allowed' }
    $tokens = Split-AgentCommand $cmdText
    if ($tokens.Count -eq 0) { Refuse 'empty command' }
    $verb = $tokens[0].ToLowerInvariant()
    if ($verb -notmatch '^[a-z]{2,12}$') { Refuse 'bad verb' }
    $rest = @()
    if ($tokens.Count -gt 1) { $rest = @($tokens[1..($tokens.Count - 1)]) }
    $argText = ($rest -join ' ')
    if ($argText.Length -gt 300) { $argText = $argText.Substring(0, 300) + '...' }
    Write-AgentLog ('src=' + $Source + ' verb=' + $verb + ' args=[' + $argText + '] start')
    Invoke-Verb $verb $rest
    Write-AgentLog ('src=' + $Source + ' verb=' + $verb + ' result=ok')
} catch {
    $msg = $_.Exception.Message
    if ($msg.StartsWith('REFUSED:')) { $code = 3 } else { $code = 4; $msg = 'ERROR: ' + $msg }
    $msg
    Write-AgentLog ('src=' + $Source + ' verb=' + $verb + ' args=[' + $argText + '] result=' + $code + ' ' + $msg)
}
exit $code
