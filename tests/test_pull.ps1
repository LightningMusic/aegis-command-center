<#
  Tests for tools\laptop_agent\pull_from_laptop.ps1, using a LOCAL copy of the agent as the "laptop" (same code path as over
  SSH except the transport). Run with PowerShell 7:   pwsh -NoProfile -File tests\test_pull.ps1
  Everything is in a scratch folder; nothing is sent anywhere.
#>
$ErrorActionPreference = 'Stop'
$tool = Join-Path $PSScriptRoot '..\tools\laptop_agent' | Resolve-Path | Select-Object -ExpandProperty Path
$agent = Join-Path $tool 'aegis_agent.ps1'
$root = Join-Path ([IO.Path]::GetTempPath()) ('aegis_pull_test_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$remote = Join-Path $root 'laptop folder'          # the "laptop" source (has a space in its name on purpose)
$agentHome = Join-Path $root 'agenthome'
$dest = Join-Path $root 'dest'
New-Item -ItemType Directory -Force -Path (Join-Path $remote 'Ep 1\Working files'), $agentHome, (Join-Path $remote 'Raw') | Out-Null
$script:pass = 0; $script:fail = 0
function Ok([string]$name, [bool]$cond, [string]$detail = '') { if ($cond) { $script:pass++; Write-Host ('  ok    ' + $name) } else { $script:fail++; Write-Host ('  FAIL  ' + $name + '  ' + $detail) } }

$rng = New-Object System.Random 7
function New-Blob([string]$path, [long]$bytes) { $b = New-Object byte[] $bytes; $rng.NextBytes($b); [IO.File]::WriteAllBytes($path, $b); return $b }
$big = New-Blob (Join-Path $remote 'Raw\session one.mp4') (40MB + 777)       # several 8 MB chunks plus a ragged end
$mid = New-Blob (Join-Path $remote 'Ep 1\final cut.mp4') (9MB)
[void](New-Blob (Join-Path $remote 'Ep 1\Working files\note.txt') 4321)
[IO.File]::WriteAllBytes((Join-Path $remote 'empty.bin'), [byte[]]@())
Set-Content (Join-Path $remote "README - what's where.txt") 'readme' -Encoding ASCII
Set-Content (Join-Path $remote 'Login Data') 'secret' -Encoding ASCII    # deny-listed name: must not be copied

$env:AEGIS_AGENT_HOME = $agentHome   # inherited by the pull process and the local agent it starts
function Run-Pull([switch]$ExpectFail) {
    $args2 = @('-NoProfile', '-File', (Join-Path $tool 'pull_from_laptop.ps1'), '-RemoteFolder', $remote, '-DestRoot', $dest, '-Name', 'test',
               '-ManifestPath', (Join-Path $root 'm\test.manifest.tsv'), '-LogPath', (Join-Path $root 'm\test.log'), '-ChunkMB', '8', '-LocalAgent', $agent)
    $out = & pwsh @args2 2>&1 | ForEach-Object { "$_" }
    return [pscustomobject]@{ Code = $LASTEXITCODE; Out = ($out -join "`n") }
}
function Same([string]$rel, [byte[]]$expected) {
    $p = Join-Path $dest $rel
    if (-not (Test-Path -LiteralPath $p)) { return $false }
    $b = [IO.File]::ReadAllBytes($p)
    return ($b.Length -eq $expected.Length) -and ((Get-FileHash $p -Algorithm SHA256).Hash -eq ([System.BitConverter]::ToString([System.Security.Cryptography.SHA256]::HashData($expected)) -replace '-', ''))
}

Write-Host 'first copy'
$r = Run-Pull
Ok 'the pull finishes with PASS' ($r.Code -eq 0 -and $r.Out -match 'RESULT: PASS') ($r.Out | Select-Object -Last 1)
Ok 'big multi-chunk file is byte-exact' (Same 'Raw\session one.mp4' $big)
Ok 'mid-size file is byte-exact' (Same 'Ep 1\final cut.mp4' $mid)
Ok 'nested file copied' (Test-Path (Join-Path $dest 'Ep 1\Working files\note.txt'))
Ok 'zero-byte file copied' ((Test-Path (Join-Path $dest 'empty.bin')) -and (Get-Item (Join-Path $dest 'empty.bin')).Length -eq 0)
Ok 'apostrophe in a name is fine' (Test-Path (Join-Path $dest "README - what's where.txt"))
Ok 'the deny-listed file was NOT copied' (-not (Test-Path (Join-Path $dest 'Login Data')))
Ok 'no .part files are left' (@(Get-ChildItem $dest -Recurse -Filter '*.part').Count -eq 0)
Ok 'modified times were kept' ([Math]::Abs(((Get-Item (Join-Path $dest 'Ep 1\final cut.mp4')).LastWriteTime - (Get-Item (Join-Path $remote 'Ep 1\final cut.mp4')).LastWriteTime).TotalSeconds) -lt 2)
$man = Get-Content (Join-Path $root 'm\test.manifest.tsv')
Ok 'manifest has a verified line per file' (@($man | Where-Object { $_ -like 'V*' }).Count -eq 5)
Ok 'the source on the laptop is untouched' ((Get-FileHash (Join-Path $remote 'Raw\session one.mp4')).Hash -eq ([System.BitConverter]::ToString([System.Security.Cryptography.SHA256]::HashData($big)) -replace '-', ''))

Write-Host 'second run skips what is done'
$r = Run-Pull
Ok 'nothing is copied again' ($r.Code -eq 0 -and $r.Out -match 'verified now 0; already verified earlier 5') ($r.Out | Select-Object -Last 3)

Write-Host 'resume and corruption'
Remove-Item (Join-Path $dest 'Raw\session one.mp4') -Force
Remove-Item (Join-Path $root 'm\test.manifest.tsv') -Force
# a correct 17 MB partial: the copy must continue from there
$partFile = Join-Path $dest 'Raw\session one.mp4.part'
$fs = [IO.File]::Create($partFile); $fs.Write($big, 0, 17MB); $fs.Dispose()
Remove-Item (Join-Path $dest 'Ep 1\final cut.mp4') -Force
# a partial whose first bytes are WRONG: the final hash must catch it and the file must be fetched again
$part2 = Join-Path $dest 'Ep 1\final cut.mp4.part'
$bad = $mid[0..(3MB - 1)]; $bad[100] = $bad[100] -bxor 0xFF
[IO.File]::WriteAllBytes($part2, [byte[]]$bad)
$r = Run-Pull
Ok 'the run still ends in PASS' ($r.Code -eq 0 -and $r.Out -match 'RESULT: PASS') ($r.Out | Select-Object -Last 4)
Ok 'resumed file is byte-exact' (Same 'Raw\session one.mp4' $big)
Ok 'the corrupted partial was detected and replaced' (($r.Out -match 'MISMATCH') -and (Same 'Ep 1\final cut.mp4' $mid)) ($r.Out)

Write-Host 'refusals'
$out = & pwsh -NoProfile -File (Join-Path $tool 'pull_from_laptop.ps1') -RemoteFolder 'C:\Users\someone\.ssh' -DestRoot $dest -Name t -ManifestPath (Join-Path $root 'm\t2.tsv') -LogPath (Join-Path $root 'm\t2.log') -LocalAgent $agent 2>&1 | ForEach-Object { "$_" }
Ok 'a deny-listed folder is refused by the laptop agent' (($out -join ' ') -match 'deny list')
$out = & pwsh -NoProfile -File (Join-Path $tool 'pull_from_laptop.ps1') -RemoteFolder $remote -DestRoot $dest -Name t -ManifestPath (Join-Path $root 'm\t3.tsv') -LogPath (Join-Path $root 'm\t3.log') -LocalAgent $agent -MinFreeGBAfter 99999999 2>&1 | ForEach-Object { "$_" }
Ok 'not enough free space stops it before copying' (($out -join ' ') -match 'Not enough room')

Write-Host ''
Write-Host ('{0} passed, {1} failed' -f $script:pass, $script:fail)
Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
if ($script:fail -gt 0) { exit 1 }
