<#
  Tests for tools\laptop_agent\aegis_agent_setup.ps1 that are safe to run on the desktop:
    - the pure helpers (user pattern, authorized_keys line, sshd_config merge) by dot-sourcing the script;
    - the merged config is checked by the real sshd.exe in test mode (-t / -T): it starts nothing and installs nothing;
    - a -DryRun of the whole script, with before/after snapshots proving that nothing on this PC changed.
  Run under Windows PowerShell 5.1:
      powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\test_agent_setup.ps1
#>
$ErrorActionPreference = 'Stop'
$repo = Join-Path $PSScriptRoot '..' | Resolve-Path | Select-Object -ExpandProperty Path
$tool = Join-Path $repo 'tools\laptop_agent'
$script:pass = 0
$script:fail = 0
function Ok([string]$name, [bool]$cond, [string]$detail = '') {
    if ($cond) { $script:pass++; Write-Host ('  ok    ' + $name) }
    else { $script:fail++; Write-Host ('  FAIL  ' + $name + '  ' + $detail) }
}
function Throws([scriptblock]$b) { try { & $b | Out-Null; return $false } catch { return $true } }

. (Join-Path $tool 'aegis_agent_setup.ps1')

Write-Host 'helpers'
Ok 'user pattern is lower case and turns a space into ?' ((ConvertTo-SshdUserPattern 'Elijah Duchene') -eq 'elijah?duchene')
Ok 'user pattern refuses config-injection characters' (Throws { ConvertTo-SshdUserPattern "a`nPermitRootLogin yes" })
Ok 'user pattern refuses a semicolon' (Throws { ConvertTo-SshdUserPattern 'a;b' })
$key = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIC0qPkWLznof8InQSeqfQbLmH1obd5ccehsKWv9p1pNZ aegis-desktop-agent@desktop-u6qag2s'
$ak = New-AuthorizedKeysText '100.118.134.115' $key
Ok 'authorized_keys line is restrict + from + key' ($ak -eq ('restrict,from="100.118.134.115" ' + $key + "`r`n"))
Ok 'authorized_keys refuses a bad address' (Throws { New-AuthorizedKeysText '100.118.134.115" ; command="x' $key })
Ok 'authorized_keys refuses a key with options in it' (Throws { New-AuthorizedKeysText '100.118.134.115' ('command="x" ' + $key) })
Ok 'the public key in the script matches the desktop key file' ($PublicKey -eq (Get-Content "$env:USERPROFILE\.ssh\aegis_laptop_ed25519.pub" -Raw).Trim())

$signPubFile = Join-Path $env:USERPROFILE '.ssh\aegis_update_signing_ed25519'
Ok 'the update-signing key in the script matches the desktop key file' ($SigningPublicKey -eq (Get-Content ($signPubFile + '.pub') -Raw).Trim())
$signers = New-AllowedSignersText $SigningPublicKey
Ok 'allowed_signers text: principal, namespace restriction, key' ($signers -match '^aegis-update namespaces="aegis-agent-update" ssh-ed25519 \S+\r\n$')
Ok 'allowed_signers refuses a key of another type' (Throws { New-AllowedSignersText 'ssh-rsa AAAAB3Nza x' })
Ok 'allowed_signers refuses options smuggled into the key' (Throws { New-AllowedSignersText ('command="x" ' + $SigningPublicKey) })

Write-Host 'signature round trip with the production signing key'
$sdir = Join-Path ([IO.Path]::GetTempPath()) ('aegis_sig_test_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $sdir | Out-Null
$kgen = Join-Path $env:windir 'System32\OpenSSH\ssh-keygen.exe'
$payload = Join-Path $sdir 'payload.bin'
[IO.File]::WriteAllBytes($payload, [byte[]](1..200))
$prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
& $kgen -Y sign -f $signPubFile -n aegis-agent-update $payload 2>&1 | Out-Null
$ErrorActionPreference = $prevEap
[IO.File]::WriteAllText((Join-Path $sdir 'allowed_signers'), $signers, (New-Object System.Text.UTF8Encoding($false)))
function Verify-Sig([string]$file, [string]$ns) {
    $p = Start-Process -FilePath $kgen -ArgumentList @('-Y', 'verify', '-f', ('"' + (Join-Path $sdir 'allowed_signers') + '"'), '-I', 'aegis-update', '-n', $ns, '-s', ('"' + $file + '.sig"')) -RedirectStandardInput $file -RedirectStandardOutput (Join-Path $sdir 'o.txt') -RedirectStandardError (Join-Path $sdir 'e.txt') -Wait -PassThru -NoNewWindow
    return $p.ExitCode
}
Ok 'a package signed with the production key verifies against the laptop signer list' ((Verify-Sig $payload 'aegis-agent-update') -eq 0)
Ok 'the same signature is rejected under another namespace' ((Verify-Sig $payload 'something-else') -ne 0)
$payload2 = Join-Path $sdir 'tampered.bin'
Copy-Item $payload $payload2; Copy-Item ($payload + '.sig') ($payload2 + '.sig')
$bb = [IO.File]::ReadAllBytes($payload2); $bb[10] = $bb[10] -bxor 1; [IO.File]::WriteAllBytes($payload2, $bb)
Ok 'a tampered file is rejected' ((Verify-Sig $payload2 'aegis-agent-update') -ne 0)
Remove-Item $sdir -Recurse -Force -ErrorAction SilentlyContinue

Write-Host 'setup history (what -Uninstall may switch off)'
$t0 = [datetime]'2026-12-27T22:00:00'; $t1 = [datetime]'2026-12-27T23:30:00'
$oldFalse = [pscustomobject]@{ sshd_existed_before = $false }
$oldTrue = [pscustomobject]@{ sshd_existed_before = $true }
Ok 'first run, sshd already there: it was not ours' ((Resolve-SshdExistedBefore $true $null $null $null) -eq $true)
Ok 'first run, no sshd: not there before' ((Resolve-SshdExistedBefore $false $null $null $null) -eq $false)
Ok 're-run keeps the first observation even though sshd exists now' ((Resolve-SshdExistedBefore $true $oldFalse $t0 $t1) -eq $false)
Ok 'old note says "was there" but OpenSSH was installed after the agent folder was made: it is ours' ((Resolve-SshdExistedBefore $true $oldTrue $t1 $t0) -eq $false)
Ok 'old note says "was there" and OpenSSH is older than the agent folder: it was the owner''s' ((Resolve-SshdExistedBefore $true $oldTrue $t0 $t1) -eq $true)

Write-Host 'sshd_config merge'
$bases = @{
    'Windows default' = [IO.File]::ReadAllText((Join-Path $env:windir 'System32\OpenSSH\sshd_config_default'))
    'a hardened existing config' = "PubkeyAuthentication yes`r`nPasswordAuthentication no`r`nSubsystem sftp sftp-server.exe`r`nMatch Group administrators`r`n       AuthorizedKeysFile __PROGRAMDATA__/ssh/administrators_authorized_keys`r`n"
    'the minimal fallback base (no Windows default file)' = $MinimalSshdConfig
    'no Match block at all' = "Port 22`r`nSubsystem sftp sftp-server.exe`r`n"
}
$pattern = ConvertTo-SshdUserPattern 'Elijah Duchene'
$tmpDir = Join-Path ([IO.Path]::GetTempPath()) ('aegis_setup_test_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null
$sshd = Join-Path $env:windir 'System32\OpenSSH\sshd.exe'
foreach ($name in $bases.Keys) {
    $orig = $bases[$name]
    $new = New-SshdConfigText $orig $pattern
    $again = New-SshdConfigText $new $pattern
    Ok ($name + ': merging twice gives the same file') ($new -eq $again)
    $back = (Remove-AegisBlocks $new).Trim()
    $origNorm = (($orig -split "`r?`n") -join "`r`n").Trim()
    Ok ($name + ': removing our blocks restores the original') ($back -eq $origNorm) ('[' + $back.Length + ' vs ' + $origNorm.Length + ']')
    $iGlobal = $new.IndexOf($G1); $iMatch = $new.IndexOf($M1); $iFirstOther = ([regex]::Match($new, '(?m)^\s*Match\s+Group')).Index
    Ok ($name + ': global block is first') ($iGlobal -eq 0)
    if ($orig -match '(?m)^\s*Match\s') { Ok ($name + ': our Match block comes before the existing Match block') ($iMatch -gt 0 -and $iMatch -lt $iFirstOther) }
    $cfg = Join-Path $tmpDir (($name -replace '\W', '_') + '.conf')
    [IO.File]::WriteAllText($cfg, $new, (New-Object System.Text.UTF8Encoding($false)))
    $t = & $sshd -t -f $cfg 2>&1
    Ok ($name + ': real sshd -t accepts it') ($LASTEXITCODE -eq 0) (($t | Out-String).Trim())
    $eff = (& $sshd -T -f $cfg -C 'user=elijah duchene,host=LX15PRO,addr=100.118.134.115' 2>&1 | Out-String).ToLowerInvariant()
    foreach ($need in 'passwordauthentication no', 'pubkeyauthentication yes', 'authenticationmethods publickey', 'permittty no', 'allowtcpforwarding no', 'x11forwarding no', 'aegis_agent.ps1', 'authorizedkeysfile c:/programdata/aegisagent/authorized_keys') {
        Ok ($name + ': effective setting "' + $need + '"') ($eff.Contains($need))
    }
    Ok ($name + ': allowusers is the one user') ($eff -match 'allowusers elijah\?duchene')
    # another user must NOT get the forced command / key file
    $effOther = (& $sshd -T -f $cfg -C 'user=someoneelse,host=LX15PRO,addr=100.118.134.115' 2>&1 | Out-String).ToLowerInvariant()
    Ok ($name + ': a different user is not given the agent key file') (-not $effOther.Contains('aegisagent/authorized_keys'))
}

Write-Host 'dry run changes nothing'
$pkg = Join-Path $tmpDir 'package'
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $tool 'build_package.ps1') -OutDir $pkg -AgentFileName aegis_agent_v2.ps1 | Out-Null
Ok 'package built with checksums filled in' ((Get-Content (Join-Path $pkg 'aegis_agent_setup.ps1') -Raw) -notmatch '@@AGENT_SHA256@@')

function Snapshot {
    [pscustomobject]@{
        Sshd = (Get-Service sshd -ErrorAction SilentlyContinue | ForEach-Object { "$($_.Status)/$($_.StartType)" })
        Rules = ((Get-NetFirewallRule | Sort-Object Name | ForEach-Object { $_.Name + ':' + $_.Enabled }) -join ';').GetHashCode()
        Tasks = ((Get-ScheduledTask | Sort-Object TaskPath, TaskName | ForEach-Object { $_.TaskPath + $_.TaskName }) -join ';').GetHashCode()   # names only: task STATES change on their own
        Config = (Get-FileHash 'C:\ProgramData\ssh\sshd_config').Hash
        Keys = (Get-FileHash 'C:\ProgramData\ssh\administrators_authorized_keys').Hash
        Home = (Test-Path 'C:\ProgramData\AegisAgent')
        SshFiles = (Get-ChildItem 'C:\ProgramData\ssh' -Force | Measure-Object).Count
    }
}
$before = Snapshot
$out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $pkg 'aegis_agent_setup.ps1') -DryRun 2>&1 | ForEach-Object { "$_" }
$dryExit = $LASTEXITCODE
$after = Snapshot
Ok 'dry run exits 0' ($dryExit -eq 0) (($out | Select-Object -Last 3) -join ' | ')
Ok 'dry run prints the plan' (($out -join "`n").Contains('The plan'))
Ok 'dry run says it changes nothing' (($out -join "`n").Contains('DRY RUN'))
Ok 'dry run installs OpenSSH first' (($out -join "`n") -match '(?s)1\. OpenSSH Server.*2\. Agent folder')
Ok 'dry run never asks for YES' (-not (($out -join "`n").Contains('Type YES')))
Ok 'sshd service unchanged' ($before.Sshd -eq $after.Sshd)
Ok 'firewall rules unchanged' ($before.Rules -eq $after.Rules)
Ok 'scheduled tasks unchanged' ($before.Tasks -eq $after.Tasks)
Ok 'sshd_config unchanged' ($before.Config -eq $after.Config)
Ok 'administrators_authorized_keys unchanged' ($before.Keys -eq $after.Keys)
Ok 'no ProgramData\ssh files added' ($before.SshFiles -eq $after.SshFiles)
Ok 'no C:\ProgramData\AegisAgent created' (-not $after.Home)
Write-Host '  --- dry run output (for reading) ---'
$out | ForEach-Object { Write-Host ('  | ' + $_) }

Write-Host 'checksum guard'
Add-Content -LiteralPath (Join-Path $pkg 'aegis_agent_v2.ps1') -Value '# tampered' -Encoding ASCII
$out2 = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $pkg 'aegis_agent_setup.ps1') -DryRun 2>&1 | ForEach-Object { "$_" }
Ok 'a modified agent file stops the setup' (($LASTEXITCODE -eq 1) -and (($out2 -join "`n") -match 'does not match the checksum'))
$out3 = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $tool 'aegis_agent_setup.ps1') -DryRun 2>&1 | ForEach-Object { "$_" }
Ok 'the unbuilt template refuses to run' (($LASTEXITCODE -eq 1) -and (($out3 -join "`n") -match 'no checksum'))

Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
Write-Host ''
Write-Host ('{0} passed, {1} failed' -f $script:pass, $script:fail)
if ($script:fail -gt 0) { exit 1 }
