<#
  pull_from_laptop.ps1 - run on the DESKTOP (PowerShell 7). Copies a folder from the laptop, through the laptop agent, to a
  local destination with end-to-end verification. It is a BACKUP COPY: nothing on the laptop is changed or deleted.

    .\pull_from_laptop.ps1 -RemoteFolder 'C:\Users\Elijah Duchene\Videos\Wii Recordings' `
        -DestRoot 'F:\Backups\Laptop-LX15PRO-2026-12-28\Videos\Wii Recordings' -Name laptop-wii `
        -ManifestPath 'F:\Backups\Laptop-LX15PRO-2026-12-28\_manifests\laptop-wii.manifest.tsv' -LogPath .\laptop-wii.log `
        -DestSerial NT3FWHC3

  For every file: stat -> read in chunks (resumes a .part file) -> stat again (did the file change while copying?) ->
  the laptop hashes the whole file (SHA-256) -> this PC re-reads the finished copy WITHOUT the Windows cache and hashes it ->
  the two must be equal before the copy gets its real name. Safe to stop and run again: finished files are skipped.
#>
param(
    [Parameter(Mandatory)][string]$RemoteFolder,
    [Parameter(Mandatory)][string]$DestRoot,
    [Parameter(Mandatory)][string]$Name,
    [Parameter(Mandatory)][string]$ManifestPath,
    [Parameter(Mandatory)][string]$LogPath,
    [string]$DestSerial = '',
    [int]$ChunkMB = 256,
    [double]$MinFreeGBAfter = 20,
    [int]$MaxStallMinutes = 30,
    [string]$LocalAgent = '',
    [hashtable]$LocalEnv = @{},
    [switch]$ListOnly
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'agent_lib.ps1')
try { [System.Diagnostics.Process]::GetCurrentProcess().PriorityClass = 'BelowNormal' } catch {}

Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using Microsoft.Win32.SafeHandles;
public static class Uncached {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sec, uint disp, uint flags, IntPtr tmpl);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool ReadFile(SafeFileHandle h, IntPtr buf, uint n, out uint got, IntPtr ov);
    // SHA-256 of a file read with FILE_FLAG_NO_BUFFERING, so Windows' cache cannot hide a bad write
    public static string Hash(string path, out long total, out string err) {
        const int CH = 8 << 20;
        total = 0; err = null;
        string lp = path.StartsWith("\\\\?\\") ? path : "\\\\?\\" + path;
        IntPtr raw = Marshal.AllocHGlobal(CH + 4096);
        IntPtr abuf = new IntPtr((raw.ToInt64() + 4095) & ~4095L);
        byte[] mbuf = new byte[CH];
        try {
            using (var h = CreateFileW(lp, 0x80000000u, 3u, IntPtr.Zero, 3u, 0x20000000u | 0x08000000u, IntPtr.Zero)) {
                if (h.IsInvalid) { err = "open error " + Marshal.GetLastWin32Error(); return null; }
                using (var ih = IncrementalHash.CreateHash(HashAlgorithmName.SHA256)) {
                    while (true) {
                        uint got;
                        if (!ReadFile(h, abuf, (uint)CH, out got, IntPtr.Zero)) { err = "read error " + Marshal.GetLastWin32Error() + " after " + total + " bytes"; return null; }
                        if (got == 0) break;
                        Marshal.Copy(abuf, mbuf, 0, (int)got); ih.AppendData(mbuf, 0, (int)got); total += got;
                        if (got < CH) break;
                    }
                    return BitConverter.ToString(ih.GetHashAndReset()).Replace("-", "").ToLowerInvariant();
                }
            }
        } finally { Marshal.FreeHGlobal(raw); }
    }
}
'@

function Log([string]$m) {
    $line = (Get-Date -Format 's') + '  ' + $m
    Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8
    Write-Host $line
}

# ---- guards ----
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $LogPath), (Split-Path -Parent $ManifestPath) | Out-Null
Initialize-Agent -LocalAgent $LocalAgent -LocalEnv $LocalEnv
$destDrive = $DestRoot.Substring(0, 1)
if ($DestSerial) {
    $disk = Get-Partition -DriveLetter $destDrive | Get-Disk
    if ($disk.SerialNumber -notlike "*$DestSerial*") { throw "Destination ${destDrive}: is disk $($disk.Number) serial '$($disk.SerialNumber)', expected '$DestSerial'. Aborting." }
    Log ("identity ok: destination ${destDrive}: = disk $($disk.Number) serial $($disk.SerialNumber.Trim())")
}
$ping = Invoke-AgentText 'ping'
if ($ping.Code -ne 0) { throw ('The laptop agent does not answer: ' + $ping.Out + ' ' + $ping.Err) }
Log ('laptop agent: ' + $ping.Out)

# ---- plan: ask the laptop for the folder tree ----
$treeRes = Invoke-AgentText ('tree "' + $RemoteFolder + '" 50000')
if ($treeRes.Code -ne 0) { throw ('tree failed: ' + $treeRes.Out + ' ' + $treeRes.Err) }
if ($treeRes.Out -match 'TRUNCATED') { throw 'The folder has more than 50,000 entries; copy it in parts.' }
$files = New-Object System.Collections.Generic.List[object]
$skipped = New-Object System.Collections.Generic.List[string]
foreach ($line in ($treeRes.Out -split "`r?`n")) {
    if (-not $line) { continue }
    $p = $line -split "`t", 4
    if ($p.Count -ne 4) { continue }
    switch ($p[0]) {
        'f' { $files.Add([pscustomobject]@{ Rel = $p[3]; Size = [long]$p[1]; MTime = $p[2] }) }
        'o' { $skipped.Add('online-only placeholder: ' + $p[3]) }
        'l' { $skipped.Add('link (not followed): ' + $p[3]) }
    }
}
$totalBytes = [long]($files | Measure-Object Size -Sum).Sum
Log ('plan: {0} files, {1:N2} GiB from {2}; skipped {3}' -f $files.Count, ($totalBytes / 1GB), $RemoteFolder, $skipped.Count)
$skipped | ForEach-Object { Log ('  skipped ' + $_) }
New-Item -ItemType Directory -Force -Path $DestRoot | Out-Null
$free = (Get-PSDrive -Name $destDrive).Free
if ($free - $totalBytes -lt ($MinFreeGBAfter * 1GB)) { throw ('Not enough room: {0:N1} GiB free, {1:N1} GiB to copy, {2:N0} GiB must stay free.' -f ($free / 1GB), ($totalBytes / 1GB), $MinFreeGBAfter) }
if ($ListOnly) { Log 'ListOnly: nothing copied.'; return }

# ---- manifest (resume) ----
$done = @{}
if (Test-Path -LiteralPath $ManifestPath) {
    foreach ($m in (Get-Content -LiteralPath $ManifestPath)) {
        $q = $m -split "`t", 5
        if ($q.Count -eq 5 -and $q[0] -eq 'V') { $done[$q[4]] = @{ Size = [long]$q[1]; MTime = $q[2]; Sha = $q[3] } }
    }
}
function Write-Manifest([string]$state, $f, [string]$sha) { Add-Content -LiteralPath $ManifestPath -Value ($state + "`t" + $f.Size + "`t" + $f.MTime + "`t" + $sha + "`t" + $f.Rel) -Encoding UTF8 }

$script:copiedBytes = 0L
$script:startedAt = Get-Date
$script:lastLog = Get-Date
$failed = 0
$verified = 0
$skippedDone = 0

function Wait-LaptopFit {
    # do not run the laptop's battery flat: wait while it is discharging below 25%
    $s = Invoke-AgentText 'status' 1
    if ($s.Code -ne 0) { return }
    $pct = $null; $code = $null
    if ($s.Out -match 'battery_percent=(\d+) status_code=(\d+)') { $pct = [int]$Matches[1]; $code = [int]$Matches[2] }
    while ($null -ne $pct -and $code -eq 1 -and $pct -lt 25) {
        Log ("laptop battery {0}% and discharging: pausing 2 minutes" -f $pct)
        Start-Sleep -Seconds 120
        $s = Invoke-AgentText 'status' 1
        if ($s.Out -match 'battery_percent=(\d+) status_code=(\d+)') { $pct = [int]$Matches[1]; $code = [int]$Matches[2] } else { break }
    }
}

function Copy-OneFile($f) {
    $remote = $RemoteFolder.TrimEnd('\') + '\' + $f.Rel
    $local = Join-Path $DestRoot $f.Rel
    $part = $local + '.part'
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $local) | Out-Null
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $s0 = Invoke-AgentText ('stat "' + $remote + '"')
        if ($s0.Code -ne 0) { throw ('stat failed: ' + $s0.Out + ' ' + $s0.Err) }
        if ($s0.Out -notmatch 'size=(\d+) mtime=(\S+) utc_ticks=(\d+)') { throw ('unexpected stat answer: ' + $s0.Out) }
        $size = [long]$Matches[1]; $mtime = $Matches[2]; $ticks0 = $Matches[3]
        $have = 0L
        if (Test-Path -LiteralPath $part) { $have = (Get-Item -LiteralPath $part).Length; if ($have -gt $size) { Remove-Item -LiteralPath $part -Force; $have = 0 } }
        $stallStart = $null
        while ($have -lt $size) {
            $len = [Math]::Min([long]$ChunkMB * 1MB, $size - $have)
            $fs = New-Object System.IO.FileStream($part, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read, 1048576, [System.IO.FileOptions]::None)
            try {
                [void]$fs.Seek($have, [System.IO.SeekOrigin]::Begin)
                $r = Copy-AgentRange $remote $have $len $fs
                $fs.Flush()
            } finally { $fs.Dispose() }
            $have += $r.Bytes
            $script:copiedBytes += $r.Bytes
            if ($r.Bytes -gt 0) { $stallStart = $null }
            if ($r.Bytes -lt $len) {
                if ($r.Code -eq 3) { throw ('the laptop refused: ' + $r.Err) }
                if (-not $stallStart) { $stallStart = Get-Date }
                if (((Get-Date) - $stallStart).TotalMinutes -gt $MaxStallMinutes) { throw ("no progress for $MaxStallMinutes minutes on " + $f.Rel + ' (run again to resume)') }
                Log ('  connection interrupted at {0:N1} of {1:N1} GiB of {2} (exit {3}); retrying in 20 s' -f ($have / 1GB), ($size / 1GB), $f.Rel, $r.Code)
                Start-Sleep -Seconds 20
            }
            if (((Get-Date) - $script:lastLog).TotalSeconds -ge 60) {
                $el = ((Get-Date) - $script:startedAt).TotalSeconds
                $mbps = $script:copiedBytes / 1MB / [Math]::Max($el, 1)
                $eta = if ($mbps -gt 0) { [TimeSpan]::FromSeconds(([Math]::Max($totalBytes - $script:copiedBytes, 0)) / 1MB / $mbps) } else { [TimeSpan]::Zero }
                Log ('[copy] {0:N1}/{1:N1} GiB overall | {2:N1} MB/s | ~{3:hh\:mm} left | now {4} ({5:N1}/{6:N1} GiB)' -f ($script:copiedBytes / 1GB), ($totalBytes / 1GB), $mbps, $eta, $f.Rel, ($have / 1GB), ($size / 1GB))
                $script:lastLog = Get-Date
            }
        }
        if (-not (Test-Path -LiteralPath $part)) { [System.IO.File]::Create($part).Dispose() }   # a zero-byte file never enters the loop
        # did the file change while we were copying it?
        $s1 = Invoke-AgentText ('stat "' + $remote + '"')
        if ($s1.Out -notmatch 'size=(\d+) mtime=(\S+) utc_ticks=(\d+)' -or [long]$Matches[1] -ne $size -or $Matches[3] -ne $ticks0) {
            Log ('  the file changed on the laptop while it was being copied: ' + $f.Rel + ' (attempt ' + $attempt + ')')
            Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue
            continue
        }
        $rh = Invoke-AgentText ('hash "' + $remote + '"') 2
        if ($rh.Code -ne 0 -or $rh.Out -notmatch '^([0-9a-f]{64})\s') { throw ('laptop hash failed: ' + $rh.Out + ' ' + $rh.Err) }
        $remoteSha = $Matches[1]
        $total = 0L; $err = $null
        $localSha = [Uncached]::Hash($part, [ref]$total, [ref]$err)
        if ($err -or $localSha -ne $remoteSha -or $total -ne $size) {
            Log ('  MISMATCH ' + $f.Rel + ': laptop ' + $remoteSha.Substring(0, 12) + ' copy ' + $(if ($localSha) { $localSha.Substring(0, 12) } else { '?' }) + ' ' + $err + ' (attempt ' + $attempt + '): starting this file again')
            Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue
            continue
        }
        if (Test-Path -LiteralPath $local) { Remove-Item -LiteralPath $local -Force }
        Move-Item -LiteralPath $part -Destination $local
        try { (Get-Item -LiteralPath $local).LastWriteTime = [datetime]::ParseExact($mtime, 's', $null) } catch {}
        return @{ Sha = $remoteSha; Size = $size; MTime = $mtime }
    }
    throw ('could not get a verified copy of ' + $f.Rel + ' after 3 attempts')
}

Log ('START ' + $Name + ' ' + $RemoteFolder + ' -> ' + $DestRoot)
foreach ($f in ($files | Sort-Object Size)) {
    if ($done.ContainsKey($f.Rel) -and $done[$f.Rel].Size -eq $f.Size -and $done[$f.Rel].MTime -eq $f.MTime -and (Test-Path -LiteralPath (Join-Path $DestRoot $f.Rel))) { $skippedDone++; continue }
    try {
        Wait-LaptopFit
        $res = Copy-OneFile $f
        $f.Size = $res.Size; $f.MTime = $res.MTime
        Write-Manifest 'V' $f $res.Sha
        $verified++
    } catch {
        $failed++
        Log ('FAILED ' + $f.Rel + ' :: ' + $_.Exception.Message)
        Write-Manifest 'X' $f ''
        if ($_.Exception.Message -match 'no progress') { break }
    }
}
$allOk = ($failed -eq 0)
Log ('---- SUMMARY ' + $Name + ' ----')
Log ('files listed {0}; verified now {1}; already verified earlier {2}; FAILED {3}; skipped by the laptop agent {4}' -f $files.Count, $verified, $skippedDone, $failed, $skipped.Count)
if ($allOk) { Log 'RESULT: PASS - every copied file was hashed on the laptop and again on this PC (uncached re-read) and the two SHA-256 values are equal.' }
else { Log 'RESULT: NOT CLEAN - see FAILED lines; run again to resume.' }
if (-not $allOk) { exit 1 }
