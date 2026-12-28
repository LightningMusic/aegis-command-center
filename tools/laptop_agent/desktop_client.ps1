<#
  desktop_client.ps1 - run on the DESKTOP: sends one command to the laptop agent and prints the answer.

      .\desktop_client.ps1 ping
      .\desktop_client.ps1 'ls "C:\Users\Me\Videos"'
      .\desktop_client.ps1 'hash "C:\Users\Me\Videos\clip.mp4"'
      .\desktop_client.ps1 -Pin C:\path\to\laptop_ssh_host_ed25519_key.pub     (once, after the laptop setup)

  Uses the dedicated agent key (never your other keys), only that key, and a pinned host key (StrictHostKeyChecking=yes), so
  it will not talk to anything that is not the laptop. If the laptop's sshd does not pass the command in the environment, it
  retries by sending the same one-line command on stdin.
#>
param(
    [Parameter(Position = 0)][string]$Command = 'ping',
    [string]$HostName = '100.126.115.2',
    [string]$User = 'Elijah Duchene',
    [string]$Key = (Join-Path $env:USERPROFILE '.ssh\aegis_laptop_ed25519'),
    [string]$KnownHosts = (Join-Path $env:USERPROFILE '.ssh\aegis_laptop_known_hosts'),
    [string]$Pin = '',
    [switch]$ShowCommand,
    [switch]$ViaStdin
)
$ErrorActionPreference = 'Stop'
$ssh = Join-Path $env:windir 'System32\OpenSSH\ssh.exe'

if ($Pin) {
    $line = (Get-Content -LiteralPath $Pin -Raw).Trim()
    if ($line -notmatch '^ssh-ed25519 [A-Za-z0-9+/=]{40,}( .*)?$') { throw 'That file is not an ssh-ed25519 public key.' }
    $parts = $line -split ' '
    [IO.File]::WriteAllText($KnownHosts, ($HostName + ' ' + $parts[0] + ' ' + $parts[1] + "`n"), (New-Object System.Text.UTF8Encoding($false)))
    Write-Host ('Pinned the laptop host key for ' + $HostName + ' in ' + $KnownHosts)
    & (Join-Path $env:windir 'System32\OpenSSH\ssh-keygen.exe') -lf $Pin
    return
}
if (-not (Test-Path -LiteralPath $KnownHosts)) { throw "No pinned host key yet ($KnownHosts). Run this once with -Pin <laptop_ssh_host_ed25519_key.pub> after the laptop setup." }
if (-not (Test-Path -LiteralPath $Key)) { throw "The agent key is missing: $Key" }

# ssh splits "-o Name=value" at spaces, so a path with a space (C:\Users\First Last\...) must be quoted inside the option
$khValue = $KnownHosts
if ($khValue -match '\s') { $khValue = '"' + $khValue + '"' }
$common = @('-i', $Key, '-o', 'IdentitiesOnly=yes', '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes', '-o', ('UserKnownHostsFile=' + $khValue),
            '-o', 'ConnectTimeout=15', '-o', 'ServerAliveInterval=15', '-l', $User)
if ($ShowCommand) { Write-Host ('ssh ' + (($common + @($HostName, $Command)) | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } }) -join ' '); return }

function Invoke-Ssh([string[]]$extra, [string]$stdin = '') {
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        if ($stdin) { $out = $stdin | & $ssh @common @extra 2>&1 | ForEach-Object { "$_" } } else { $out = & $ssh @common @extra 2>&1 | ForEach-Object { "$_" } }
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $prev }
    return [pscustomobject]@{ Code = $code; Out = @($out) }
}

if ($ViaStdin) { $r = Invoke-Ssh @('-T', $HostName) $Command }
else {
    $r = Invoke-Ssh @($HostName, $Command)
    if ($r.Code -eq 2 -and (($r.Out -join ' ') -match 'no command given')) { $r = Invoke-Ssh @('-T', $HostName) $Command }
}
$r.Out | ForEach-Object { Write-Output $_ }
exit $r.Code
