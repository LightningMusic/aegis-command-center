<#
  agent_lib.ps1 - shared by pull_from_laptop.ps1 and push_update.ps1 (dot-source it). PowerShell 7, run on the DESKTOP.

  Talks to the laptop agent over SSH with the dedicated key and the pinned host key, one command per connection. For tests,
  -LocalAgent <path to aegis_agent.ps1> runs the agent on this machine instead of over SSH, through the same code path
  (the command goes in SSH_ORIGINAL_COMMAND and the agent's stdout is read as raw bytes).
#>

function Initialize-Agent {
    param(
        [string]$HostName = '100.126.115.2',
        [string]$User = 'Elijah Duchene',
        [string]$Key = (Join-Path $env:USERPROFILE '.ssh\aegis_laptop_ed25519'),
        [string]$KnownHosts = (Join-Path $env:USERPROFILE '.ssh\aegis_laptop_known_hosts'),
        [string]$LocalAgent = '',
        [hashtable]$LocalEnv = @{}
    )
    $script:Ag = @{ Host = $HostName; User = $User; Key = $Key; KnownHosts = $KnownHosts; LocalAgent = $LocalAgent; LocalEnv = $LocalEnv }
    if (-not $LocalAgent) {
        if (-not (Test-Path -LiteralPath $KnownHosts)) { throw "No pinned host key yet ($KnownHosts). Run desktop_client.ps1 -Pin first." }
        if (-not (Test-Path -LiteralPath $Key)) { throw "The agent key is missing: $Key" }
    }
}

function New-AgentProcess([string]$command) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    $psi.CreateNoWindow = $true
    if ($script:Ag.LocalAgent) {
        $psi.FileName = 'powershell.exe'
        foreach ($x in @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $script:Ag.LocalAgent)) { [void]$psi.ArgumentList.Add($x) }
        # PowerShell 7's module path would break Windows PowerShell 5.1 (sshd starts the real agent with a clean environment)
        [void]$psi.Environment.Remove('PSModulePath')
        $psi.Environment['SSH_ORIGINAL_COMMAND'] = $command
        $psi.Environment['SSH_CLIENT'] = '127.0.0.1 50000 22'
        foreach ($k in $script:Ag.LocalEnv.Keys) { $psi.Environment[$k] = [string]$script:Ag.LocalEnv[$k] }
    } else {
        $psi.FileName = Join-Path $env:windir 'System32\OpenSSH\ssh.exe'
        $kh = $script:Ag.KnownHosts
        # ssh splits "-o Name=value" at spaces, so a path with a space is quoted inside the option
        if ($kh -match '\s') { $kh = '"' + $kh + '"' }
        foreach ($x in @('-i', $script:Ag.Key, '-o', 'IdentitiesOnly=yes', '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes', '-o', ('UserKnownHostsFile=' + $kh),
                         '-o', 'ConnectTimeout=20', '-o', 'ServerAliveInterval=15', '-o', 'ServerAliveCountMax=4', '-l', $script:Ag.User, $script:Ag.Host, $command)) { [void]$psi.ArgumentList.Add($x) }
    }
    $p = [System.Diagnostics.Process]::Start($psi)
    $p.StandardInput.Close()
    return $p
}

# One agent command whose answer is text. Retries only when the connection itself failed (ssh exit 255).
function Invoke-AgentText([string]$command, [int]$Retries = 3) {
    for ($try = 1; $try -le $Retries; $try++) {
        $p = New-AgentProcess $command
        $errTask = $p.StandardError.ReadToEndAsync()
        $out = $p.StandardOutput.ReadToEnd()
        $p.WaitForExit()
        $res = [pscustomobject]@{ Code = $p.ExitCode; Out = $out.TrimEnd(); Err = $errTask.Result.Trim() }
        if ($res.Code -ne 255 -or $try -eq $Retries -or $script:Ag.LocalAgent) { return $res }
        Start-Sleep -Seconds (5 * $try)
    }
}

# Streams `read <file> <offset> <length>` into $sink. Returns how many bytes arrived and the exit code. A connection that
# drops part-way still returns the bytes that did arrive (they are a valid prefix of the range).
function Copy-AgentRange([string]$remotePath, [long]$offset, [long]$length, [System.IO.Stream]$sink) {
    $p = New-AgentProcess ('read "' + $remotePath + '" ' + $offset + ' ' + $length)
    $errTask = $p.StandardError.ReadToEndAsync()
    $buf = New-Object byte[] 1048576
    $total = 0L
    $src = $p.StandardOutput.BaseStream
    while ($true) {
        $n = $src.Read($buf, 0, $buf.Length)
        if ($n -le 0) { break }
        $sink.Write($buf, 0, $n)
        $total += $n
    }
    $p.WaitForExit()
    return [pscustomobject]@{ Bytes = $total; Code = $p.ExitCode; Err = $errTask.Result.Trim() }
}
