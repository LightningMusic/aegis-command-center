<#
  Checks that a package built and signed by push_update.ps1 with the REAL update-signing key is accepted by the agent's
  'update' verb, using a local scratch copy of the agent as the "laptop". Nothing is sent. Run with PowerShell 7:
      pwsh -NoProfile -File tests\test_push_package.ps1
#>
$ErrorActionPreference = 'Stop'
$tool = Join-Path $PSScriptRoot '..\tools\laptop_agent' | Resolve-Path | Select-Object -ExpandProperty Path
. (Join-Path $tool 'agent_lib.ps1')
$root = Join-Path ([IO.Path]::GetTempPath()) ('aegis_pushpkg_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$agentHome = Join-Path $root 'home'
$profile_ = Join-Path $root 'profile'
$dl = Join-Path $profile_ 'Downloads'
New-Item -ItemType Directory -Force -Path $agentHome, $dl | Out-Null
$script:pass = 0; $script:fail = 0
function Ok([string]$name, [bool]$cond, [string]$detail = '') { if ($cond) { $script:pass++; Write-Host ('  ok    ' + $name) } else { $script:fail++; Write-Host ('  FAIL  ' + $name + '  ' + $detail) } }

# the "installed" agent (version 2) and what setup would have put next to it
$installed = Join-Path $agentHome 'aegis_agent.ps1'
Copy-Item (Join-Path $tool 'aegis_agent.ps1') $installed
Set-Content (Join-Path $agentHome 'aegis_inventory.ps1') '# old inventory' -Encoding ASCII
$pub = (Get-Content (Join-Path $env:USERPROFILE '.ssh\aegis_update_signing_ed25519.pub') -Raw).Trim() -split ' '
Set-Content (Join-Path $agentHome 'allowed_signers') ('aegis-update namespaces="aegis-agent-update" ' + $pub[0] + ' ' + $pub[1]) -Encoding ASCII
(@{ agent_sha256 = (Get-FileHash $installed).Hash; inventory_sha256 = (Get-FileHash (Join-Path $agentHome 'aegis_inventory.ps1')).Hash } | ConvertTo-Json) | Set-Content (Join-Path $agentHome 'hashes.json') -Encoding ASCII

# a version-3 agent: the repo's script with the version bumped
$v3 = Join-Path $root 'agent_v3.ps1'
([IO.File]::ReadAllText((Join-Path $tool 'aegis_agent.ps1')) -replace "(?m)^\`$AgentVersion = '\d+'", "`$AgentVersion = '3'") | Set-Content $v3 -Encoding ASCII -NoNewline

Write-Host 'push_update.ps1 builds a package the agent accepts'
$out = Join-Path $root 'out'
$log = & pwsh -NoProfile -File (Join-Path $tool 'push_update.ps1') -Version 3 -NoSend -OutputDir $out -AgentSource $v3 2>&1 | ForEach-Object { "$_" }
Ok 'package built and verified against the public key' (($log -join ' ') -match 'package ok' -and (Test-Path (Join-Path $out 'aegis_update_v3.zip.sig'))) ($log -join ' | ')
Ok 'a version that the script does not declare is refused' ((& pwsh -NoProfile -File (Join-Path $tool 'push_update.ps1') -Version 9 -NoSend -OutputDir (Join-Path $root 'o9') -AgentSource $v3 2>&1 | Out-String) -match 'does not declare')

Copy-Item (Join-Path $out 'aegis_update_v3.zip') $dl
Copy-Item (Join-Path $out 'aegis_update_v3.zip.sig') $dl
Initialize-Agent -LocalAgent $installed -LocalEnv @{ USERPROFILE = $profile_ }
$r = Invoke-AgentText 'update 3'
Ok 'the agent installs the package built by push_update.ps1' ($r.Code -eq 0 -and $r.Out -match 'updated from version 2 to version 3') ($r.Out + ' ' + $r.Err)
$p = Invoke-AgentText 'ping'
Ok 'and now answers as version 3' ($p.Out -match 'ok agent=3 ') $p.Out
Ok 'the inventory script in the package replaced the old one' ((Get-Content (Join-Path $agentHome 'aegis_inventory.ps1') -Raw) -match 'laptop_inventory.ps1|param\(')

Write-Host ''
Write-Host ('{0} passed, {1} failed' -f $script:pass, $script:fail)
Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
if ($script:fail -gt 0) { exit 1 }
