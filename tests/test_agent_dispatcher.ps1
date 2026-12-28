<#
  Tests for tools\laptop_agent\aegis_agent.ps1 (the restricted command script that runs on the laptop).
  Run under Windows PowerShell 5.1, because that is what the laptop has:
      powershell.exe -NoProfile -ExecutionPolicy Bypass -File tests\test_agent_dispatcher.ps1
  Everything happens in a scratch folder. It never sends anything and never touches C:\ProgramData\AegisAgent.
  Commands go in through SSH_ORIGINAL_COMMAND, exactly as sshd delivers them.
#>
$ErrorActionPreference = 'Stop'
$agent = Join-Path $PSScriptRoot '..\tools\laptop_agent\aegis_agent.ps1' | Resolve-Path | Select-Object -ExpandProperty Path
$root = Join-Path ([IO.Path]::GetTempPath()) ('aegis_agent_test_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$home_ = Join-Path $root 'home'
$data = Join-Path $root 'data'
New-Item -ItemType Directory -Force -Path $home_, (Join-Path $data 'sub dir') | Out-Null
Set-Content -LiteralPath (Join-Path $data 'a.txt') -Value 'hello' -Encoding ASCII
Set-Content -LiteralPath (Join-Path $data 'sub dir\b file.txt') -Value 'second' -Encoding ASCII
Set-Content -LiteralPath (Join-Path $data 'Login Data') -Value 'secret' -Encoding ASCII
# a junction that points at a folder: must be refused
cmd /c mklink /J "$data\link" "$data\sub dir" | Out-Null

# stub inventory script + its hash file, like the setup script would install
$stub = Join-Path $home_ 'aegis_inventory.ps1'
Set-Content -LiteralPath $stub -Encoding ASCII -Value @'
param([string]$OutDir, [string]$SendTo = '')
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
Set-Content -LiteralPath ($OutDir + '.zip') -Value ('stub send=' + $SendTo) -Encoding ASCII
Write-Host ('stub inventory wrote ' + $OutDir)
'@
$hash = (Get-FileHash -LiteralPath $stub -Algorithm SHA256).Hash
Set-Content -LiteralPath (Join-Path $home_ 'hashes.json') -Value ('{"inventory_sha256":"' + $hash + '"}') -Encoding ASCII

$env:AEGIS_AGENT_HOME = $home_
$script:fail = 0
$script:pass = 0

function Q([string]$p) { return '"' + $p + '"' }

function Run-Agent([string]$cmd) {
    if ($cmd -eq '') { Remove-Item Env:\SSH_ORIGINAL_COMMAND -ErrorAction SilentlyContinue } else { $env:SSH_ORIGINAL_COMMAND = $cmd }
    $out = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $agent 2>&1 | ForEach-Object { "$_" }
    $code = $LASTEXITCODE
    Remove-Item Env:\SSH_ORIGINAL_COMMAND -ErrorAction SilentlyContinue
    return [pscustomobject]@{ Code = $code; Out = ($out -join "`n") }
}

function Check([string]$name, [string]$cmd, [int]$code, [string]$contains = '', [string]$notContains = '') {
    $r = Run-Agent $cmd
    $ok = ($r.Code -eq $code)
    if ($ok -and $contains) { $ok = $r.Out.Contains($contains) }
    if ($ok -and $notContains) { $ok = -not $r.Out.Contains($notContains) }
    if ($ok) { $script:pass++; Write-Host ('  ok    ' + $name) }
    else { $script:fail++; Write-Host ('  FAIL  ' + $name + '  (exit ' + $r.Code + ', wanted ' + $code + ')'); Write-Host ('        ' + ($r.Out -replace "`n", ' | ')) }
}

Write-Host 'allowed verbs'
Check 'ping' 'ping' 0 'ok agent=2'
Check 'help' 'help' 0 'verbs:'
Check 'status' 'status' 0 'disk C:'
Check 'ls a folder' ('ls ' + (Q $data)) 0 'a.txt'
Check 'ls a folder with a space in its name' ('ls ' + (Q (Join-Path $data 'sub dir'))) 0 'b file.txt'
Check 'ls with a max' ('ls ' + (Q $data) + ' 1') 0
Check 'hash a file' ('hash ' + (Q (Join-Path $data 'a.txt'))) 0 ((Get-FileHash -LiteralPath (Join-Path $data 'a.txt') -Algorithm SHA256).Hash.ToLower())
Check 'inventory (stub)' 'inventory' 0 'inventory done'
Check 'inventory send (stub)' 'inventory send' 0 'inventory done'
Check 'log' 'log 5' 0 'verb=inventory'

Write-Host 'the local -Run entry (used only by the nightly task)'
$r = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $agent -Run 'ping' 2>&1 | ForEach-Object { "$_" }
if ($LASTEXITCODE -eq 0 -and ($r -join '').Contains('ok agent=2')) { $script:pass++; Write-Host '  ok    -Run ping' } else { $script:fail++; Write-Host ('  FAIL  -Run ping: ' + ($r -join ' | ')) }

Write-Host 'the stdin fallback (only inside an SSH session)'
function Run-Stdin([string]$line, [bool]$inSsh) {
    Remove-Item Env:\SSH_ORIGINAL_COMMAND -ErrorAction SilentlyContinue
    if ($inSsh) { $env:SSH_CLIENT = '127.0.0.1 50000 22' } else { Remove-Item Env:\SSH_CLIENT -ErrorAction SilentlyContinue }
    $out = $line | & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $agent 2>&1 | ForEach-Object { "$_" }
    $code = $LASTEXITCODE
    Remove-Item Env:\SSH_CLIENT -ErrorAction SilentlyContinue
    return [pscustomobject]@{ Code = $code; Out = ($out -join "`n") }
}
$r = Run-Stdin 'ping' $true
if ($r.Code -eq 0 -and $r.Out.Contains('ok agent=2')) { $script:pass++; Write-Host '  ok    ping on stdin inside an SSH session' } else { $script:fail++; Write-Host ('  FAIL  ping on stdin: ' + $r.Out) }
$r = Run-Stdin 'whoami' $true
if ($r.Code -eq 3) { $script:pass++; Write-Host '  ok    an unknown verb on stdin is refused' } else { $script:fail++; Write-Host ('  FAIL  whoami on stdin: [' + $r.Code + '] ' + $r.Out) }
$r = Run-Stdin ('ls ' + (Q (Join-Path $data 'sub dir'))) $true
if ($r.Code -eq 0 -and $r.Out.Contains('b file.txt')) { $script:pass++; Write-Host '  ok    quoted path on stdin' } else { $script:fail++; Write-Host ('  FAIL  ls on stdin: ' + $r.Out) }
$r = Run-Stdin 'ping' $false
if ($r.Code -eq 2 -and $r.Out.Contains('no command given')) { $script:pass++; Write-Host '  ok    stdin is ignored outside an SSH session' } else { $script:fail++; Write-Host ('  FAIL  stdin outside ssh: [' + $r.Code + '] ' + $r.Out) }

Write-Host 'refused: shape of the command'
Check 'no command' '' 2
Check 'unknown verb' ('delete ' + (Q $data)) 3 'unknown verb'
Check 'rm' 'rm C:\x' 3
Check 'powershell' 'powershell -c calc' 3
Check 'verb with a semicolon' 'ping; calc' 3
Check 'ping with extra text' 'ping & whoami' 3 'no arguments'
Check 'newline in command' ("ping`nwhoami") 3 'control characters'
Check 'unbalanced quote' 'ls "C:\x' 3 'unbalanced'
Check 'text after a quote' 'ls "C:\x"y' 3
Check 'stray quote' 'ls C:\x"y' 3
Check 'too long' ('ls ' + ('a' * 1100)) 3 'too long'
Check 'inventory with a bad argument' 'inventory bogus' 3
Check 'ls max not a number' ('ls ' + (Q $data) + ' abc') 3
Check 'ls max too large' ('ls ' + (Q $data) + ' 99999') 3
Check 'command substitution is not evaluated' ('ls ' + (Q '$(calc)')) 3 'absolute'
Check 'variables are not expanded' ('hash ' + (Q 'C:\$USERNAME\x')) 3 'not a file'
Check 'a colon after the drive is refused' ('hash ' + (Q 'C:\$env:USERNAME\x')) 3 'streams'

Write-Host 'refused: paths'
Check 'relative path' 'ls data' 3 'absolute'
Check 'dot dot' 'ls C:\Users\x\..\y' 3 'dot segments'
Check 'wildcard' 'ls C:\Users\*' 3 'wildcards'
Check 'question mark' 'ls C:\Users\?' 3
Check 'alternate data stream' ('hash ' + (Q ($data + '\a.txt:evil'))) 3 'streams'
Check 'UNC path' 'ls \\server\share' 3
Check 'device path' 'ls \\.\C:\' 3
Check 'trailing dot segment' 'ls C:\Users\x.\y' 3
Check 'ssh folder (deny list)' 'ls C:\Users\someone\.ssh' 3 'deny list'
Check 'chrome profile (deny list)' ('ls ' + (Q 'C:\Users\someone\AppData\Local\Google\Chrome\User Data')) 3 'deny list'
Check 'file name on the deny list' ('hash ' + (Q (Join-Path $data 'Login Data'))) 3 'deny list'
Check 'send a deny-listed file' ('send ' + (Q (Join-Path $data 'Login Data'))) 3 'deny list'
Check 'link in the way' ('ls ' + (Q (Join-Path $data 'link'))) 3 'link is in the way'
Check 'hash a folder' ('hash ' + (Q $data)) 3 'not a file'
Check 'send a missing file' ('send ' + (Q (Join-Path $data 'nope.txt'))) 3 'not a file'
Check 'ls a file' ('ls ' + (Q (Join-Path $data 'a.txt'))) 3 'not a folder'

Write-Host 'integrity'
Add-Content -LiteralPath $stub -Value '# tampered' -Encoding ASCII
Check 'tampered inventory script is refused' 'inventory' 4 'changed after setup'
Remove-Item -LiteralPath (Join-Path $home_ 'hashes.json') -Force
Check 'missing hashes.json is refused' 'inventory' 4 'cannot be trusted'

Write-Host ''
Write-Host ('{0} passed, {1} failed' -f $script:pass, $script:fail)
cmd /c rmdir "$data\link" | Out-Null
Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
if ($script:fail -gt 0) { exit 1 }
