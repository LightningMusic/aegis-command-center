<#
  build_package.ps1 - assembles the laptop package.

  Copies aegis_agent.ps1 and the inventory script (as aegis_inventory.ps1) into a new folder, computes their SHA-256, and
  writes aegis_agent_setup.ps1 with those two checksums filled in. The setup script refuses to run if a file next to it
  does not match, so a swapped or edited copy is caught on the laptop.

      powershell -File tools\laptop_agent\build_package.ps1 -OutDir D:\Reports\laptop-inventory\agent-package
#>
param(
    [Parameter(Mandatory)][string]$OutDir,
    [string]$AgentFileName = 'aegis_agent.ps1'   # the name the agent travels under, e.g. aegis_agent_v2.ps1
)
$ErrorActionPreference = 'Stop'
$src = $PSScriptRoot
$inv = Join-Path $src '..\laptop_inventory.ps1' | Resolve-Path | Select-Object -ExpandProperty Path
if (Test-Path -LiteralPath $OutDir) {
    if (Get-ChildItem -LiteralPath $OutDir -Force | Select-Object -First 1) { throw "OutDir $OutDir is not empty; choose a new folder." }
} else { New-Item -ItemType Directory -Force -Path $OutDir | Out-Null }

Copy-Item -LiteralPath (Join-Path $src 'aegis_agent.ps1') -Destination (Join-Path $OutDir $AgentFileName)
Copy-Item -LiteralPath $inv -Destination (Join-Path $OutDir 'aegis_inventory.ps1')
$ha = (Get-FileHash -LiteralPath (Join-Path $OutDir $AgentFileName) -Algorithm SHA256).Hash
$hi = (Get-FileHash -LiteralPath (Join-Path $OutDir 'aegis_inventory.ps1') -Algorithm SHA256).Hash

$setup = [IO.File]::ReadAllText((Join-Path $src 'aegis_agent_setup.ps1'))
if (-not $setup.Contains('@@AGENT_FILE@@') -or -not $setup.Contains('@@AGENT_SHA256@@') -or -not $setup.Contains('@@INVENTORY_SHA256@@')) { throw 'The setup template has no checksum placeholders.' }
$setup = $setup.Replace('@@AGENT_FILE@@', $AgentFileName).Replace('@@AGENT_SHA256@@', $ha).Replace('@@INVENTORY_SHA256@@', $hi)
[IO.File]::WriteAllText((Join-Path $OutDir 'aegis_agent_setup.ps1'), $setup, (New-Object System.Text.UTF8Encoding($false)))
$hs = (Get-FileHash -LiteralPath (Join-Path $OutDir 'aegis_agent_setup.ps1') -Algorithm SHA256).Hash

foreach ($f in Get-ChildItem -LiteralPath $OutDir -File) {
    $bytes = [IO.File]::ReadAllBytes($f.FullName)
    if (($bytes | Where-Object { $_ -gt 127 } | Select-Object -First 1) -ne $null) { throw ($f.Name + ' contains non-ASCII characters; Windows PowerShell 5.1 could misread it.') }
}
Write-Host ('package: ' + $OutDir)
Write-Host ('aegis_agent_setup.ps1  ' + $hs)
Write-Host ($AgentFileName.PadRight(22) + ' ' + $ha)
Write-Host ('aegis_inventory.ps1    ' + $hi)
