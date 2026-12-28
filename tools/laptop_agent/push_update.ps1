<#
  push_update.ps1 - run on the DESKTOP (PowerShell 7). Installs a new version of the laptop agent without anyone touching the
  laptop:

      .\push_update.ps1 -Version 3

  1. checks that tools\laptop_agent\aegis_agent.ps1 declares the version you name, and that the laptop is older
  2. builds aegis_update_v3.zip (manifest.json + aegis_agent.ps1 + aegis_inventory.ps1) and signs it with the SEPARATE update
     key (~\.ssh\aegis_update_signing_ed25519, namespace aegis-agent-update)
  3. sends the zip and its .sig to the laptop with Taildrop (they land in the laptop user's Downloads)
  4. waits for both to arrive, then runs  update 3  on the agent, which verifies the signature against the public key it was
     given at setup, checks the contents, installs, tests itself with a ping and rolls back if that fails
  5. pings the laptop and confirms the new version answers.

  The agent can only replace its own two scripts this way. sshd, the firewall, the authorised key and the nightly task never
  change except by running a setup script on the laptop.
#>
param(
    [Parameter(Mandatory)][int]$Version,
    [switch]$NoSend,                    # build, sign and self-check the package only
    [string]$OutputDir = '',            # keep the package here (default: a temp folder that is deleted afterwards)
    [string]$AgentSource = '',          # default: the repo's aegis_agent.ps1
    [string]$SigningKey = (Join-Path $env:USERPROFILE '.ssh\aegis_update_signing_ed25519'),
    [string]$LaptopTailscaleName = 'lx15pro',
    [string]$LaptopDownloads = 'C:\Users\Elijah Duchene\Downloads'
)
$ErrorActionPreference = 'Stop'
$tool = $PSScriptRoot
if (-not $AgentSource) { $AgentSource = Join-Path $tool 'aegis_agent.ps1' }
$invSource = Join-Path $tool '..\laptop_inventory.ps1' | Resolve-Path | Select-Object -ExpandProperty Path
$kg = Join-Path $env:windir 'System32\OpenSSH\ssh-keygen.exe'
$ts = 'C:\Program Files\Tailscale\tailscale.exe'

$text = [IO.File]::ReadAllText($AgentSource)
if ($text -notmatch ("(?m)^\`$AgentVersion = '" + $Version + "'\s*$")) { throw "The agent script does not declare `$AgentVersion = '$Version'. Edit it first." }
foreach ($f in @($AgentSource, $invSource)) {
    if (@([IO.File]::ReadAllBytes($f) | Where-Object { $_ -gt 127 }).Count -gt 0) { throw ((Split-Path -Leaf $f) + ' has non-ASCII characters; Windows PowerShell 5.1 could misread it.') }
}
if (-not (Test-Path -LiteralPath $SigningKey)) { throw "The signing key is missing: $SigningKey" }

if (-not $NoSend) {
    . (Join-Path $tool 'agent_lib.ps1')
    Initialize-Agent
    $ping = Invoke-AgentText 'ping'
    if ($ping.Code -ne 0 -or $ping.Out -notmatch 'ok agent=(\d+) ') { throw ('The laptop agent does not answer: ' + $ping.Out + ' ' + $ping.Err) }
    $current = [int]$Matches[1]
    if ($Version -le $current) { throw "The laptop already runs version $current; build a version above it." }
    Write-Host "laptop agent is at version $current; pushing version $Version"
}

$stage = if ($OutputDir) { $OutputDir } else { Join-Path ([IO.Path]::GetTempPath()) ('aegis_push_' + [guid]::NewGuid().ToString('N').Substring(0, 8)) }
New-Item -ItemType Directory -Force -Path $stage | Out-Null
$work = Join-Path $stage 'content'
New-Item -ItemType Directory -Force -Path $work | Out-Null
try {
    Copy-Item -LiteralPath $AgentSource -Destination (Join-Path $work 'aegis_agent.ps1')
    Copy-Item -LiteralPath $invSource -Destination (Join-Path $work 'aegis_inventory.ps1')
    $files = [ordered]@{}
    foreach ($n in 'aegis_agent.ps1', 'aegis_inventory.ps1') { $files[$n] = (Get-FileHash -LiteralPath (Join-Path $work $n) -Algorithm SHA256).Hash }
    ([ordered]@{ version = $Version; built = (Get-Date -Format 's'); files = $files } | ConvertTo-Json) | Set-Content -LiteralPath (Join-Path $work 'manifest.json') -Encoding ASCII

    $zip = Join-Path $stage ('aegis_update_v' + $Version + '.zip')
    Remove-Item -LiteralPath $zip, ($zip + '.sig') -Force -ErrorAction SilentlyContinue
    Compress-Archive -Path (Join-Path $work '*') -DestinationPath $zip -CompressionLevel Optimal
    & $kg -Y sign -f $SigningKey -n aegis-agent-update $zip 2>&1 | Out-Null
    if (-not (Test-Path -LiteralPath ($zip + '.sig'))) { throw 'Signing failed (no .sig was produced).' }

    # self-check with the public half, exactly as the laptop will do it
    $pubParts = (Get-Content -LiteralPath ($SigningKey + '.pub') -Raw).Trim() -split ' '
    $signers = Join-Path $stage 'allowed_signers'
    ('aegis-update namespaces="aegis-agent-update" ' + $pubParts[0] + ' ' + $pubParts[1]) | Set-Content -LiteralPath $signers -Encoding ASCII
    $chk = Start-Process -FilePath $kg -ArgumentList @('-Y', 'verify', '-f', ('"' + $signers + '"'), '-I', 'aegis-update', '-n', 'aegis-agent-update', '-s', ('"' + $zip + '.sig"')) `
        -RedirectStandardInput $zip -RedirectStandardOutput (Join-Path $stage 'v.out') -RedirectStandardError (Join-Path $stage 'v.err') -Wait -PassThru -NoNewWindow
    if ($chk.ExitCode -ne 0) { throw 'The package does not verify against the public signing key.' }
    Write-Host ('package ok: {0} ({1:N0} bytes), signature verifies' -f (Split-Path -Leaf $zip), (Get-Item $zip).Length)
    if ($NoSend) { Write-Host ('not sent (-NoSend). Files are in ' + $stage); return }

    & $ts file cp $zip ($zip + '.sig') ($LaptopTailscaleName + ':')
    if ($LASTEXITCODE -ne 0) { throw 'Taildrop send failed.' }
    Write-Host 'sent to the laptop with Taildrop; waiting for it to arrive'
    $want = @(('aegis_update_v' + $Version + '.zip'), ('aegis_update_v' + $Version + '.zip.sig'))
    $arrived = $false
    for ($i = 0; $i -lt 40 -and -not $arrived; $i++) {
        Start-Sleep -Seconds 5
        $ls = Invoke-AgentText ('ls "' + $LaptopDownloads + '" 3000') 1
        if ($ls.Code -eq 0) { $arrived = (@($want | Where-Object { $ls.Out -match [regex]::Escape($_) }).Count -eq 2) }
    }
    if (-not $arrived) { throw 'The update files did not appear in the laptop Downloads within 3 minutes (is the laptop awake and on Tailscale?).' }
    $up = Invoke-AgentText ('update ' + $Version) 1
    Write-Host $up.Out
    if ($up.Code -ne 0) { throw ('update failed (exit ' + $up.Code + '): ' + $up.Err) }
    $after = Invoke-AgentText 'ping'
    Write-Host ('laptop now says: ' + $after.Out)
    if ($after.Out -notmatch ('ok agent=' + $Version + ' ')) { throw 'The laptop did not report the new version after the update.' }
} finally {
    if (-not $OutputDir) { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue }
}
