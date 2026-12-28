<#
  laptop_inventory.ps1 - READ-ONLY storage inventory for a Windows laptop.
  It does not delete, move, change or install anything. It only reads file sizes and writes a few report files into one
  new folder (default: laptop-inventory-<date> on the Desktop), then zips that folder.

  Run:  right-click the file > Run with PowerShell   (or:  powershell -ExecutionPolicy Bypass -File .\laptop_inventory.ps1)
  Optional: add  -SendTo desktop-u6qag2s   to Taildrop the zip back to the main PC (Tailscale must be running).
  Takes roughly 5-20 minutes. It runs at low priority, so the laptop stays usable.
#>
param(
    [string[]]$Roots = @(),
    [string]$OutDir = (Join-Path ([Environment]::GetFolderPath('Desktop')) ('laptop-inventory-' + (Get-Date -Format 'yyyy-MM-dd'))),
    [int]$MaxDepth = 5,
    [double]$MinDirMB = 50,
    [double]$BigFileMB = 100,
    [string]$SendTo = ''
)
$ErrorActionPreference = 'Continue'
try { [System.Diagnostics.Process]::GetCurrentProcess().PriorityClass = 'BelowNormal' } catch {}
New-Item -ItemType Directory -Force $OutDir | Out-Null

$Roots = @($Roots | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim().Trim("'").Trim('"') } | Where-Object { $_ })
if ($Roots.Count -eq 0) {
    $Roots = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | ForEach-Object { $_.DeviceID + '\' })
}

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
public static class Inv {
    public static int MaxDepth = 5;
    public static long BigBytes = 100L * 1024 * 1024;
    public static long DirMin = 50L * 1024 * 1024;
    public static List<string[]> Dirs = new List<string[]>();
    public static List<string[]> Big = new List<string[]>();
    public static List<string[]> Dev = new List<string[]>();
    public static Dictionary<string, long[]> Ext = new Dictionary<string, long[]>(StringComparer.OrdinalIgnoreCase);
    public static long Files, Bytes, Errors, Skipped;
    static readonly HashSet<string> DevNames = new HashSet<string>(StringComparer.OrdinalIgnoreCase) {
        "node_modules", ".venv", "venv", "__pycache__", ".git", ".gradle", ".nuget", "site-packages" };

    public static long Walk(string dir, int depth, bool inDev) {
        long total = 0;
        IEnumerable<FileSystemInfo> items;
        try { items = new DirectoryInfo(dir).EnumerateFileSystemInfos(); }
        catch (Exception) { Errors++; return 0; }
        try {
            foreach (FileSystemInfo fi in items) {
                FileAttributes a;
                try { a = fi.Attributes; } catch (Exception) { Errors++; continue; }
                if ((a & FileAttributes.ReparsePoint) != 0) { Skipped++; continue; }
                if ((a & FileAttributes.Directory) != 0) {
                    bool dev = DevNames.Contains(fi.Name);
                    long sz = Walk(fi.FullName, depth + 1, inDev || dev);
                    total += sz;
                    if (dev && !inDev) Dev.Add(new string[] { fi.Name, fi.FullName, sz.ToString() });
                } else {
                    long len;
                    try { len = ((FileInfo)fi).Length; } catch (Exception) { Errors++; continue; }
                    total += len; Files++; Bytes += len;
                    string ext = Path.GetExtension(fi.Name);
                    if (string.IsNullOrEmpty(ext)) ext = "(none)";
                    long[] e;
                    if (!Ext.TryGetValue(ext, out e)) { e = new long[2]; Ext[ext] = e; }
                    e[0]++; e[1] += len;
                    if (len >= BigBytes) {
                        string mt = "";
                        try { mt = fi.LastWriteTime.ToString("yyyy-MM-dd"); } catch (Exception) { }
                        Big.Add(new string[] { fi.FullName, len.ToString(), mt });
                    }
                }
            }
        } catch (Exception) { Errors++; }
        if (depth <= MaxDepth && total >= DirMin) Dirs.Add(new string[] { dir, total.ToString(), depth.ToString() });
        return total;
    }
}
'@

[Inv]::MaxDepth = $MaxDepth
[Inv]::DirMin = [long]($MinDirMB * 1MB)
[Inv]::BigBytes = [long]($BigFileMB * 1MB)

$sw = [Diagnostics.Stopwatch]::StartNew()
foreach ($r in $Roots) {
    Write-Host ("Scanning {0} ..." -f $r)
    [void][Inv]::Walk($r, 0, $false)
}
Write-Host ("Scan done in {0:N0} s: {1:N0} files, {2:N1} GiB, {3} unreadable, {4} links skipped" -f $sw.Elapsed.TotalSeconds, [Inv]::Files, ([Inv]::Bytes / 1GB), [Inv]::Errors, [Inv]::Skipped)

# ---- CSV reports ----
[Inv]::Dirs | ForEach-Object { [pscustomobject]@{ GiB = [math]::Round([long]$_[1] / 1GB, 2); Depth = [int]$_[2]; Path = $_[0] } } |
    Sort-Object GiB -Descending | Export-Csv (Join-Path $OutDir '02_folders.csv') -NoTypeInformation -Encoding UTF8
[Inv]::Big | ForEach-Object { [pscustomobject]@{ GiB = [math]::Round([long]$_[1] / 1GB, 2); Bytes = [long]$_[1]; Modified = $_[2]; Path = $_[0] } } |
    Sort-Object GiB -Descending | Export-Csv (Join-Path $OutDir '03_big-files.csv') -NoTypeInformation -Encoding UTF8
$dev = [Inv]::Dev | ForEach-Object { [pscustomobject]@{ Kind = $_[0]; GiB = [math]::Round([long]$_[2] / 1GB, 3); Path = $_[1] } } | Sort-Object GiB -Descending
$dev | Export-Csv (Join-Path $OutDir '04_dev-folders.csv') -NoTypeInformation -Encoding UTF8
$keys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
Get-ItemProperty $keys -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName } |
    Select-Object DisplayName, DisplayVersion, Publisher, @{n = 'SizeMB'; e = { if ($_.EstimatedSize) { [math]::Round($_.EstimatedSize / 1024) } else { $null } } }, InstallDate, InstallLocation |
    Sort-Object SizeMB -Descending | Export-Csv (Join-Path $OutDir '05_programs.csv') -NoTypeInformation -Encoding UTF8

# ---- summary text ----
$cs = Get-CimInstance Win32_ComputerSystem
$os = Get-CimInstance Win32_OperatingSystem
$lines = New-Object System.Collections.Generic.List[string]
$lines.Add("Laptop inventory " + (Get-Date -Format 'yyyy-MM-dd HH:mm'))
$lines.Add("Computer: $($env:COMPUTERNAME)  Model: $($cs.Manufacturer) $($cs.Model)  RAM: $([math]::Round($cs.TotalPhysicalMemory/1GB,1)) GiB")
$lines.Add("OS: $($os.Caption) $($os.Version)")
$lines.Add("")
$lines.Add("DISKS")
try { Get-PhysicalDisk | ForEach-Object { $lines.Add(("  {0}  {1:N0} GB  {2}  {3}  health {4}" -f $_.FriendlyName, ($_.Size / 1GB), $_.MediaType, $_.BusType, $_.HealthStatus)) } } catch { $lines.Add("  (could not read physical disks)") }
$lines.Add("VOLUMES")
Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | ForEach-Object { $lines.Add(("  {0} {1}  size {2:N1} GiB  free {3:N1} GiB  ({4:N0}% used)" -f $_.DeviceID, $_.VolumeName, ($_.Size / 1GB), ($_.FreeSpace / 1GB), (100 * ($_.Size - $_.FreeSpace) / $_.Size))) }
foreach ($f in 'C:\hiberfil.sys', 'C:\pagefile.sys', 'C:\swapfile.sys') { $i = Get-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue; if ($i) { $lines.Add(("  {0}: {1:N1} GiB" -f $f, ($i.Length / 1GB))) } }
$lines.Add("")
$lines.Add(("SCAN: {0:N0} files, {1:N1} GiB counted, {2} unreadable folders/files, {3} links skipped (OneDrive placeholders are links and are not counted)" -f [Inv]::Files, ([Inv]::Bytes / 1GB), [Inv]::Errors, [Inv]::Skipped))
$lines.Add("")
$lines.Add("BY FILE TYPE (top 30 by size)")
[Inv]::Ext.GetEnumerator() | Sort-Object { $_.Value[1] } -Descending | Select-Object -First 30 | ForEach-Object { $lines.Add(("  {0,-10} {1,9:N1} GiB  {2,9:N0} files" -f $_.Key, ($_.Value[1] / 1GB), $_.Value[0])) }
$vidExt = '.mp4', '.mkv', '.avi', '.mov', '.wmv', '.webm', '.m4v', '.mpg', '.flv', '.ts'
$vid = 0L; $vc = 0L
foreach ($k in $vidExt) { if ([Inv]::Ext.ContainsKey($k)) { $vid += [Inv]::Ext[$k][1]; $vc += [Inv]::Ext[$k][0] } }
$lines.Add(("  VIDEO total: {0:N1} GiB in {1:N0} files" -f ($vid / 1GB), $vc))
$lines.Add("")
$lines.Add("CODE / DEV FOLDERS (outermost only)")
$dev | Group-Object Kind | ForEach-Object { $lines.Add(("  {0,-14} {1,4} folders  {2,8:N2} GiB" -f $_.Name, $_.Count, ($_.Group | Measure-Object GiB -Sum).Sum)) }
$lines.Add("")
$lines.Add("LARGEST FOLDERS (at most 25 shown; full list in 02_folders.csv)")
Import-Csv (Join-Path $OutDir '02_folders.csv') | Where-Object { [int]$_.Depth -ge 1 -and [int]$_.Depth -le 3 } | Select-Object -First 25 | ForEach-Object { $lines.Add(("  {0,8:N1} GiB  {1}" -f [double]$_.GiB, $_.Path)) }
$lines.Add("")
$lines.Add("LARGEST FILES (at most 20 shown; full list in 03_big-files.csv)")
Import-Csv (Join-Path $OutDir '03_big-files.csv') | Select-Object -First 20 | ForEach-Object { $lines.Add(("  {0,6:N1} GiB  {1}  {2}" -f [double]$_.GiB, $_.Modified, $_.Path)) }
$lines | Set-Content (Join-Path $OutDir '01_summary.txt') -Encoding UTF8

# ---- machine-readable summary for Aegis (00_meta.json) ----
$volMeta = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | ForEach-Object { [ordered]@{ letter = $_.DeviceID; label = $_.VolumeName; size_bytes = [long]$_.Size; free_bytes = [long]$_.FreeSpace } })
$diskMeta = @(); try { $diskMeta = @(Get-PhysicalDisk | ForEach-Object { [ordered]@{ name = $_.FriendlyName; size_bytes = [long]$_.Size; media = "$($_.MediaType)"; bus = "$($_.BusType)"; health = "$($_.HealthStatus)" } }) } catch {}
$extMeta = @([Inv]::Ext.GetEnumerator() | Sort-Object { $_.Value[1] } -Descending | Select-Object -First 40 | ForEach-Object { [ordered]@{ ext = $_.Key; files = [long]$_.Value[0]; bytes = [long]$_.Value[1] } })
$meta = [ordered]@{
    tool_version = 2
    hostname     = $env:COMPUTERNAME
    model        = "$($cs.Manufacturer) $($cs.Model)"
    ram_bytes    = [long]$cs.TotalPhysicalMemory
    os           = "$($os.Caption) $($os.Version)"
    scanned      = (Get-Date).ToString('s')
    volumes      = $volMeta
    disks        = $diskMeta
    files        = [long][Inv]::Files
    bytes        = [long][Inv]::Bytes
    errors       = [long][Inv]::Errors
    links_skipped = [long][Inv]::Skipped
    video_bytes  = [long]$vid
    video_files  = [long]$vc
    ext_top      = $extMeta
}
($meta | ConvertTo-Json -Depth 6) | Set-Content (Join-Path $OutDir '00_meta.json') -Encoding UTF8

$zip = $OutDir.TrimEnd('\') + '.zip'
if (Test-Path $zip) { Remove-Item $zip -Force }
Compress-Archive -Path (Join-Path $OutDir '*') -DestinationPath $zip -Force
Write-Host ("Done. Folder: {0}" -f $OutDir)
Write-Host ("Zip:    {0}" -f $zip)
if ($SendTo) {
    $ts = 'C:\Program Files\Tailscale\tailscale.exe'
    if (Test-Path $ts) { & $ts file cp $zip ("{0}:" -f $SendTo); Write-Host "Sent to $SendTo with Taildrop." } else { Write-Host "Tailscale not found; copy the zip over by hand." }
}
