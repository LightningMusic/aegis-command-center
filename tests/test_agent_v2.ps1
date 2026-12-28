<#
  Tests for the version-2 verbs of the laptop agent: stat, tree, read (byte-exact), scan, and the signed update.
  Run under Windows PowerShell 5.1:   powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\test_agent_v2.ps1
  Everything runs in a scratch folder. No network, no Taildrop, nothing installed. The "installed" agent is a scratch copy.
#>
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
$repoAgent = Join-Path $PSScriptRoot '..\tools\laptop_agent\aegis_agent.ps1' | Resolve-Path | Select-Object -ExpandProperty Path
$root = Join-Path ([IO.Path]::GetTempPath()) ('aegis_v2_test_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$home_ = Join-Path $root 'home'          # the "installed" agent folder
$profile_ = Join-Path $root 'profile'    # the scratch user profile (Downloads lives here)
$data = Join-Path $root 'data'
$dl = Join-Path $profile_ 'Downloads'
New-Item -ItemType Directory -Force -Path $home_, $dl, (Join-Path $data 'sub dir') | Out-Null
$agent = Join-Path $home_ 'aegis_agent.ps1'
Copy-Item $repoAgent $agent
$keygen = Join-Path $env:windir 'System32\OpenSSH\ssh-keygen.exe'
$script:pass = 0; $script:fail = 0
function Ok([string]$name, [bool]$cond, [string]$detail = '') {
    if ($cond) { $script:pass++; Write-Host ('  ok    ' + $name) } else { $script:fail++; Write-Host ('  FAIL  ' + $name + '  ' + $detail) }
}
function Q([string]$p) { return '"' + $p + '"' }

# run the installed agent the way sshd does; returns exit code, stdout bytes and text
function Run-Agent([string]$cmd, [string]$agentPath = $agent) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'powershell.exe'
    $psi.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $agentPath + '"'
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.EnvironmentVariables['SSH_ORIGINAL_COMMAND'] = $cmd
    $psi.EnvironmentVariables['SSH_CLIENT'] = '127.0.0.1 50000 22'
    $psi.EnvironmentVariables['USERPROFILE'] = $profile_
    if ($psi.EnvironmentVariables.ContainsKey('AEGIS_AGENT_HOME')) { $psi.EnvironmentVariables.Remove('AEGIS_AGENT_HOME') }
    $p = [System.Diagnostics.Process]::Start($psi)
    $ms = New-Object System.IO.MemoryStream
    $errTask = $p.StandardError.ReadToEndAsync()
    $p.StandardOutput.BaseStream.CopyTo($ms)
    $p.WaitForExit()
    $bytes = $ms.ToArray()
    return [pscustomobject]@{ Code = $p.ExitCode; Bytes = $bytes; Out = [System.Text.Encoding]::UTF8.GetString($bytes); Err = $errTask.Result }
}
function Check([string]$name, [string]$cmd, [int]$code, [string]$contains = '', [string]$notContains = '') {
    $r = Run-Agent $cmd
    $ok = ($r.Code -eq $code)
    if ($ok -and $contains) { $ok = $r.Out.Contains($contains) }
    if ($ok -and $notContains) { $ok = -not $r.Out.Contains($notContains) }
    Ok $name $ok ('[exit ' + $r.Code + '] ' + ($r.Out -replace "`r?`n", ' | ') + ' ' + $r.Err)
}

# ---------------------------------------------------------------- fixtures
Set-Content (Join-Path $data 'a.txt') 'hello' -Encoding ASCII
Set-Content (Join-Path $data 'sub dir\b file.txt') 'second' -Encoding ASCII
Set-Content (Join-Path $data 'Login Data') 'secret' -Encoding ASCII
$rnd = New-Object byte[] (5MB + 12345)
(New-Object System.Random 42).NextBytes($rnd)
for ($i = 0; $i -lt 256; $i++) { $rnd[$i] = [byte]$i }      # every byte value, including 0x0A, 0x0D and 0x1A
[IO.File]::WriteAllBytes((Join-Path $data 'blob.bin'), $rnd)
cmd /c mklink /J "$data\link" "$data\sub dir" | Out-Null

Write-Host 'stat and tree'
Check 'stat a file' ('stat ' + (Q (Join-Path $data 'a.txt'))) 0 'size=7'
Check 'stat refuses a deny-listed name' ('stat ' + (Q (Join-Path $data 'Login Data'))) 3 'deny list'
$r = Run-Agent ('tree ' + (Q $data))
Ok 'tree lists files with relative paths' ($r.Code -eq 0 -and $r.Out.Contains("f`t7`t") -and $r.Out.Contains('sub dir\b file.txt')) $r.Out
Ok 'tree skips deny-listed files' (-not $r.Out.Contains('Login Data')) $r.Out
Ok 'tree marks the junction as a link and does not follow it' ($r.Out.Contains("l`t`t") -and -not $r.Out.Contains('link\b file.txt')) $r.Out
$r = Run-Agent ('tree ' + (Q $data) + ' 2')
Ok 'tree stops at max and says so' ($r.Out.Contains('TRUNCATED at 2')) $r.Out
Check 'tree refuses max 0' ('tree ' + (Q $data) + ' 0') 3
Check 'tree refuses a file' ('tree ' + (Q (Join-Path $data 'a.txt'))) 3 'not a folder'

Write-Host 'read (raw bytes)'
$blob = Join-Path $data 'blob.bin'
$r = Run-Agent ('read ' + (Q $blob) + ' 0 ' + $rnd.Length)
Ok 'whole file comes back byte for byte' ($r.Code -eq 0 -and $r.Bytes.Length -eq $rnd.Length -and ([System.Convert]::ToBase64String($r.Bytes) -ceq [System.Convert]::ToBase64String($rnd)))
$r = Run-Agent ('read ' + (Q $blob) + ' 1000 4096')
$exp = New-Object byte[] 4096; [Array]::Copy($rnd, 1000, $exp, 0, 4096)
Ok 'a range in the middle is exact' ($r.Code -eq 0 -and [System.Convert]::ToBase64String($r.Bytes) -ceq [System.Convert]::ToBase64String($exp))
$tail = $rnd.Length - 100
$r = Run-Agent ('read ' + (Q $blob) + ' ' + $tail + ' 5000')
Ok 'a range past the end returns just what is left' ($r.Code -eq 0 -and $r.Bytes.Length -eq 100)
Check 'offset beyond the file is refused' ('read ' + (Q $blob) + ' ' + ($rnd.Length + 1) + ' 10') 3 'past the end'
Check 'length 0 is refused' ('read ' + (Q $blob) + ' 0 0') 3
Check 'length over 1 GiB is refused' ('read ' + (Q $blob) + ' 0 1073741825') 3
Check 'negative offset is refused' ('read ' + (Q $blob) + ' -1 10') 3
Check 'read refuses the deny list' ('read ' + (Q (Join-Path $data 'Login Data')) + ' 0 10') 3 'deny list'
Check 'read refuses a path through a link' ('read ' + (Q (Join-Path $data 'link\b file.txt')) + ' 0 10') 3 'link is in the way'
$r = Run-Agent ('read ' + (Q $blob) + ' 0 10')
Ok 'nothing but the bytes is written (no log lines, no text)' ($r.Bytes.Length -eq 10)

Write-Host 'scan'
Check 'scan says the task is not installed here' 'scan' 3 'not installed'
Check 'scan takes no arguments' 'scan now' 3

Write-Host 'signed update'
$signKey = Join-Path $root 'sign_key'
$otherKey = Join-Path $root 'other_key'
$ErrorActionPreference = 'Continue'; & $keygen -q -t ed25519 -N '""' -f $signKey | Out-Null
& $keygen -q -t ed25519 -N '""' -f $otherKey | Out-Null
$pub = (Get-Content "$signKey.pub" -Raw).Trim().Split(' ')
Set-Content (Join-Path $home_ 'allowed_signers') ('aegis-update namespaces="aegis-agent-update" ' + $pub[0] + ' ' + $pub[1]) -Encoding ASCII
Set-Content (Join-Path $home_ 'aegis_inventory.ps1') '# inventory v1' -Encoding ASCII
$h0 = @{ agent_sha256 = (Get-FileHash $agent).Hash; inventory_sha256 = (Get-FileHash (Join-Path $home_ 'aegis_inventory.ps1')).Hash }
($h0 | ConvertTo-Json) | Set-Content (Join-Path $home_ 'hashes.json') -Encoding ASCII

function New-Package([int]$ver, [hashtable]$files, [string]$key = $signKey, [switch]$BadManifestHash, [string]$extraEntry = '', [int]$manifestVersion = 0) {
    $stage = Join-Path $root ('pkg' + $ver + '_' + [guid]::NewGuid().ToString('N').Substring(0, 4))
    New-Item -ItemType Directory -Force -Path $stage | Out-Null
    $hashes = @{}
    foreach ($n in $files.Keys) {
        [IO.File]::WriteAllText((Join-Path $stage $n), $files[$n], (New-Object System.Text.UTF8Encoding($false)))
        $hashes[$n] = (Get-FileHash (Join-Path $stage $n)).Hash
        if ($BadManifestHash) { $hashes[$n] = ('0' * 64) }
    }
    $mv = $ver; if ($manifestVersion -gt 0) { $mv = $manifestVersion }
    (@{ version = $mv; files = $hashes } | ConvertTo-Json) | Set-Content (Join-Path $stage 'manifest.json') -Encoding ASCII
    $zip = Join-Path $dl ('aegis_update_v' + $ver + '.zip')
    Remove-Item $zip, ($zip + '.sig') -Force -ErrorAction SilentlyContinue
    $za = [System.IO.Compression.ZipFile]::Open($zip, 'Create')
    try {
        foreach ($f in Get-ChildItem $stage -File) { [void][System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($za, $f.FullName, $f.Name) }
        if ($extraEntry) { $e = $za.CreateEntry($extraEntry); $w = New-Object System.IO.StreamWriter($e.Open()); $w.Write('# x'); $w.Dispose() }
    } finally { $za.Dispose() }
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    & $keygen -Y sign -f $key -n aegis-agent-update $zip 2>&1 | Out-Null
    $ErrorActionPreference = $prev
    return $zip
}
$agentText = [IO.File]::ReadAllText($repoAgent)
function Agent-AsVersion([int]$v, [string]$extra = '') { return ($agentText -replace "(?m)^\`$AgentVersion = '\d+'", ("`$AgentVersion = '" + $v + "'")) + $extra }
function Installed-Hash { (Get-FileHash $agent).Hash }

$before = Installed-Hash
New-Package 3 @{ 'aegis_agent.ps1' = (Agent-AsVersion 1) } | Out-Null
$r = Run-Agent 'update 3'
Ok 'an update older than the installed version is refused (version inside says 1, name says 3)' ($r.Code -eq 3 -and $r.Out -match 'does not declare the version') ($r.Out)
Ok 'and nothing changed' ((Installed-Hash) -eq $before)

New-Package 3 @{ 'aegis_agent.ps1' = (Agent-AsVersion 3) } $otherKey | Out-Null
$r = Run-Agent 'update 3'
Ok 'a package signed by a different key is refused' ($r.Code -eq 4 -and $r.Out -match 'signature check failed') $r.Out
Ok 'and nothing changed' ((Installed-Hash) -eq $before)

$zip = New-Package 3 @{ 'aegis_agent.ps1' = (Agent-AsVersion 3) }
$b = [IO.File]::ReadAllBytes($zip); $b[$b.Length - 40] = $b[$b.Length - 40] -bxor 0xFF; [IO.File]::WriteAllBytes($zip, $b)
$r = Run-Agent 'update 3'
Ok 'a package changed after signing is refused' ($r.Code -eq 4 -and $r.Out -match 'signature check failed') $r.Out
Ok 'and nothing changed' ((Installed-Hash) -eq $before)

New-Package 3 @{ 'aegis_agent.ps1' = (Agent-AsVersion 3) } -extraEntry 'evil.ps1' | Out-Null
$r = Run-Agent 'update 3'
Ok 'a signed package with an extra file is refused' ($r.Code -eq 3 -and $r.Out -match 'not allowed') $r.Out

New-Package 3 @{ 'aegis_agent.ps1' = (Agent-AsVersion 3) } -extraEntry '..\evil.ps1' | Out-Null
$r = Run-Agent 'update 3'
Ok 'a path-traversal entry name is refused' ($r.Code -eq 3 -and $r.Out -match 'not allowed') $r.Out
Ok 'and nothing was written outside' (-not (Test-Path (Join-Path $root 'evil.ps1')))

New-Package 3 @{ 'aegis_agent.ps1' = (Agent-AsVersion 3) } -BadManifestHash | Out-Null
$r = Run-Agent 'update 3'
Ok 'a manifest checksum that does not match is refused' ($r.Code -eq 3 -and $r.Out -match 'checksum in the manifest') $r.Out

New-Package 3 @{ 'aegis_agent.ps1' = (Agent-AsVersion 3) } -manifestVersion 9 | Out-Null
$r = Run-Agent 'update 3'
Ok 'a version inside that differs from the name is refused' ($r.Code -eq 3 -and $r.Out -match 'does not match its name') $r.Out

New-Package 3 @{ 'aegis_agent.ps1' = ((Agent-AsVersion 3) + "`r`nif (") } | Out-Null
$r = Run-Agent 'update 3'
Ok 'a script with a syntax error is refused' ($r.Code -eq 3 -and $r.Out -match 'does not parse') $r.Out

New-Package 3 @{ 'aegis_agent.ps1' = ((Agent-AsVersion 3) + "`r`n# caf" + [char]0xE9) } | Out-Null
$r = Run-Agent 'update 3'
Ok 'a script with non-ASCII characters is refused' ($r.Code -eq 3 -and $r.Out -match 'non-ASCII') $r.Out
Ok 'nothing changed by any refused package' ((Installed-Hash) -eq $before)

# a package that parses and claims version 3 but cannot answer ping: must be rolled back
$broken = (Agent-AsVersion 3) -replace "'ok agent=\{0\}", "'broken {0}"
New-Package 3 @{ 'aegis_agent.ps1' = $broken } | Out-Null
$r = Run-Agent 'update 3'
Ok 'a new agent that fails the ping test is rolled back' ($r.Code -eq 4 -and $r.Out -match 'rolled back') $r.Out
Ok 'the old agent is back, byte for byte' ((Installed-Hash) -eq $before)
Ok 'and it still answers' ((Run-Agent 'ping').Out -match 'ok agent=2 ')

# the good one
New-Package 3 @{ 'aegis_agent.ps1' = (Agent-AsVersion 3); 'aegis_inventory.ps1' = '# inventory v2' } | Out-Null
$r = Run-Agent 'update 3'
Ok 'a correctly signed, well-formed update installs' ($r.Code -eq 0 -and $r.Out -match 'updated from version 2 to version 3') $r.Out
Ok 'the new agent answers as version 3' ((Run-Agent 'ping').Out -match 'ok agent=3 ')
Ok 'the inventory script was replaced too' ((Get-Content (Join-Path $home_ 'aegis_inventory.ps1') -Raw).Trim() -eq '# inventory v2')
$hj = Get-Content (Join-Path $home_ 'hashes.json') -Raw | ConvertFrom-Json
Ok 'hashes.json matches the installed files' (($hj.agent_sha256 -eq (Installed-Hash)) -and ($hj.inventory_sha256 -eq (Get-FileHash (Join-Path $home_ 'aegis_inventory.ps1')).Hash))
Ok 'the old files were kept in backup (one folder per attempt that got as far as installing)' (@(Get-ChildItem (Join-Path $home_ 'backup') -Directory | Where-Object { $_.Name -like 'v2-*' -and (Test-Path (Join-Path $_.FullName 'aegis_agent.ps1')) }).Count -ge 1)
Ok 'the consumed update files were removed from Downloads' (-not (Test-Path (Join-Path $dl 'aegis_update_v3.zip')) -and -not (Test-Path (Join-Path $dl 'aegis_update_v3.zip.sig')))
Ok 'the update was logged' ((Get-Content (Join-Path $home_ 'logs\agent.log') -Raw) -match 'verb=update')

# replay of the same, correctly signed package (copy it back): not newer now
New-Package 3 @{ 'aegis_agent.ps1' = (Agent-AsVersion 3) } | Out-Null
$r = Run-Agent 'update 3'
Ok 'replaying an old package is refused' ($r.Code -eq 3 -and $r.Out -match 'not newer') $r.Out
Check 'update with no number is refused' 'update' 3
Check 'update with junk is refused' 'update 3; calc' 3
Check 'update of a version that is not there is refused' 'update 9' 3 'not found in Downloads'

Write-Host ''
Write-Host ('{0} passed, {1} failed' -f $script:pass, $script:fail)
cmd /c rmdir "$data\link" | Out-Null
Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
if ($script:fail -gt 0) { exit 1 }
