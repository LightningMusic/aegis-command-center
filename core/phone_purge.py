r"""
Delete files from a phone itself, over MTP.

``PhoneBackupManager.purge_from_backup`` removes a file from the *backup* and
marks its manifest entry excluded so the next run does not fetch it again. That
is deliberately only half the job: the original is still on the handset, and the
exclusion is what stops the backup quietly re-creating the copy. When the point
is to be rid of a file entirely, the phone copy has to go too, and nothing here
could do that.

This module is that missing half. It drives the same mechanism the backup
already uses for reading phones -- Shell.Application's COM namespace under
Windows PowerShell -- because it needs no extra software on the PC and no
developer-mode toggle on the phone.

Shape of the work
-----------------
Paths arrive relative to the device root exactly as the backup mirrors them
under ``latest/``, e.g. ``Internal shared storage\Download\x.mp4``. The first
segment is the phone's storage name as MTP presents it, so the mapping is
direct and no translation table is needed.

Resolution is grouped by parent folder. Walking the namespace segment by
segment for each of a few thousand files would re-resolve the same directory
hundreds of times, and every MTP round trip is slow; resolving each folder once
and then only looking up leaf names inside it turns an unusable runtime into a
tolerable one.

Deletion uses the item's own shell verb rather than a file API, because MTP
objects are not files and have no path to unlink. The verb is matched
case-insensitively against its label with accelerator ampersands stripped,
since the label is localised.

Every delete is verified by re-reading the parent folder afterwards. An MTP
delete can be accepted and then not happen -- reporting success on the strength
of the call returning is how a purge silently does nothing.

Nothing here is destructive unless ``dry_run=False``.
"""
from __future__ import annotations

import json
import os
import subprocess
import tempfile
from pathlib import Path
from typing import Any, Callable, Dict, Iterable, List

__all__ = ["purge_on_device", "load_purge_list"]

# Verb labels that mean "remove this object", in the order we prefer them.
# "Permanently delete" first: on a device there is no recycle bin to fall back
# to, and if a phone offers both we want the one that does not leave a copy in
# an Android trash folder the next backup would then pick up.
_VERB_PATTERNS = ("permanently delete", "delete")

_PS_TEMPLATE = r"""
$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'

$listPath  = '{list_path}'
$shellPath = '{shell_path}'
$execute   = ${execute}

$plan = Get-Content -LiteralPath $listPath -Raw -Encoding UTF8 | ConvertFrom-Json

$shell = New-Object -ComObject Shell.Application
$root  = $shell.NameSpace($shellPath)
if ($null -eq $root) {{
    Write-Host "FATAL:could not open device namespace"
    exit 1
}}

function Resolve-Folder($startFolder, $segments) {{
    # Walk down one segment at a time. ParseName is the only lookup MTP
    # reliably supports; Items() enumeration on a large phone folder can hang
    # for minutes, so it is avoided entirely.
    $cur = $startFolder
    foreach ($seg in $segments) {{
        if ([string]::IsNullOrEmpty($seg)) {{ continue }}
        $next = $null
        try {{ $next = $cur.ParseName($seg) }} catch {{ $next = $null }}
        if ($null -eq $next) {{ return $null }}
        try {{ $cur = $next.GetFolder() }} catch {{ return $null }}
        if ($null -eq $cur) {{ return $null }}
    }}
    return $cur
}}

function Remove-ShellItem($item) {{
    $labels = @({verb_list})
    foreach ($want in $labels) {{
        foreach ($v in $item.Verbs()) {{
            $name = ($v.Name -replace '&', '').Trim().ToLower()
            if ($name -eq $want) {{
                try {{ $v.DoIt(); return $true }} catch {{ }}
            }}
        }}
    }}
    # Fall back to the documented verb name if no label matched.
    try {{ $item.InvokeVerb('delete'); return $true }} catch {{ }}
    return $false
}}

$total = 0
foreach ($group in $plan) {{ $total += $group.names.Count }}
Write-Host "TOTAL:$total"

$done = 0
foreach ($group in $plan) {{
    $segments = $group.folder
    $folder = Resolve-Folder $root $segments
    $label  = ($segments -join '\')
    if ($null -eq $folder) {{
        foreach ($n in $group.names) {{
            Write-Host ("NOFOLDER:" + $label + "\" + $n)
            $done++
        }}
        [Console]::Out.Flush()
        continue
    }}

    foreach ($n in $group.names) {{
        $done++
        $item = $null
        try {{ $item = $folder.ParseName($n) }} catch {{ $item = $null }}
        if ($null -eq $item) {{
            Write-Host ("MISSING:" + $label + "\" + $n)
            continue
        }}

        if (-not $execute) {{
            Write-Host ("FOUND:" + $label + "\" + $n)
            continue
        }}

        $ok = Remove-ShellItem $item
        if (-not $ok) {{
            Write-Host ("FAIL:no delete verb:" + $label + "\" + $n)
            continue
        }}

        # Verify. An accepted delete that did not happen is the failure mode
        # that matters, and it is invisible without re-reading the folder.
        $gone = $false
        for ($t = 0; $t -lt 8; $t++) {{
            Start-Sleep -Milliseconds 250
            $check = $null
            try {{ $check = $folder.ParseName($n) }} catch {{ $check = $null }}
            if ($null -eq $check) {{ $gone = $true; break }}
        }}
        if ($gone) {{
            Write-Host ("DELETED:" + $label + "\" + $n)
        }} else {{
            Write-Host ("FAIL:still present after delete:" + $label + "\" + $n)
        }}
        if (($done % 25) -eq 0) {{ [Console]::Out.Flush() }}
    }}
    [Console]::Out.Flush()
}}
Write-Host "DONE:$done"
"""


def load_purge_list(csv_path: str | Path) -> List[str]:
    """
    Read relative paths out of a ``phone_delete-<device>.csv``.

    Column 0 is the path; a header row is tolerated. Blank rows are dropped.
    """
    import csv as _csv

    out: List[str] = []
    with open(csv_path, encoding="utf-8", newline="") as fh:
        for i, row in enumerate(_csv.reader(fh)):
            if not row or not row[0].strip():
                continue
            if i == 0 and row[0].strip().lower() in ("relative_path", "path"):
                continue
            out.append(row[0].strip())
    return out


def _group_by_folder(relative_paths: Iterable[str]) -> List[Dict[str, Any]]:
    """
    Collapse paths into one entry per parent folder.

    Returns ``[{"folder": [segment, ...], "names": [leaf, ...]}, ...]``.
    """
    groups: Dict[tuple, List[str]] = {}
    for rel in relative_paths:
        rel = rel.strip().strip("\\/")
        if not rel:
            continue
        parts = [p for p in rel.replace("/", "\\").split("\\") if p]
        if len(parts) < 2:
            # A file sitting at the device root has no folder to resolve.
            groups.setdefault((), []).append(parts[-1] if parts else rel)
            continue
        groups.setdefault(tuple(parts[:-1]), []).append(parts[-1])
    return [{"folder": list(k), "names": v} for k, v in groups.items()]


def purge_on_device(
    shell_path: str,
    relative_paths: Iterable[str],
    *,
    dry_run: bool = True,
    timeout: int = 7200,
    on_progress: Callable[[str], None] | None = None,
) -> Dict[str, Any]:
    """
    Delete *relative_paths* from the phone at MTP *shell_path*.

    *shell_path* is ``PhoneDevice.shell_path`` -- the same value the backup
    uses as a CopyHere source.

    Returns counts plus the per-file outcome lists. With ``dry_run=True``
    (the default) nothing is deleted and ``found`` reports what would be.
    """
    groups = _group_by_folder(relative_paths)
    requested = sum(len(g["names"]) for g in groups)

    tmp_dir = Path(tempfile.mkdtemp(prefix="aegis_purge_"))
    list_path = tmp_dir / "plan.json"
    list_path.write_text(json.dumps(groups), encoding="utf-8")

    body = _PS_TEMPLATE.format(
        list_path=str(list_path).replace("'", "''"),
        shell_path=shell_path.replace("'", "''"),
        execute="true" if not dry_run else "false",
        verb_list=", ".join(f"'{v}'" for v in _VERB_PATTERNS),
    )
    # utf-8-sig: Windows PowerShell 5.1 only reads a script as UTF-8 when a BOM
    # is present, and these paths routinely contain non-ASCII characters.
    script = tmp_dir / "purge.ps1"
    script.write_text(body, encoding="utf-8-sig")

    out: Dict[str, Any] = {
        "dry_run": dry_run, "requested": requested,
        "deleted": [], "found": [], "missing": [], "nofolder": [],
        "failed": [], "fatal": None,
    }

    proc = subprocess.Popen(
        ["powershell.exe", "-NoProfile", "-NonInteractive", "-File", str(script)],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        text=True, encoding="utf-8", errors="replace", bufsize=1,
        creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
    )
    try:
        assert proc.stdout is not None
        for line in proc.stdout:
            line = line.rstrip("\r\n")
            if not line:
                continue
            if line.startswith("DELETED:"):
                out["deleted"].append(line[8:])
            elif line.startswith("FOUND:"):
                out["found"].append(line[6:])
            elif line.startswith("MISSING:"):
                out["missing"].append(line[8:])
            elif line.startswith("NOFOLDER:"):
                out["nofolder"].append(line[9:])
            elif line.startswith("FAIL:"):
                out["failed"].append(line[5:])
            elif line.startswith("FATAL:"):
                out["fatal"] = line[6:]
            if on_progress is not None:
                on_progress(line)
        proc.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        subprocess.run(["taskkill", "/PID", str(proc.pid), "/T", "/F"],
                       capture_output=True)
        out["fatal"] = f"timed out after {timeout}s"

    out["counts"] = {
        "requested": requested,
        "deleted": len(out["deleted"]),
        "found": len(out["found"]),
        "missing": len(out["missing"]),
        "nofolder": len(out["nofolder"]),
        "failed": len(out["failed"]),
    }
    return out


def _main(argv: List[str]) -> int:
    import argparse

    ap = argparse.ArgumentParser(
        description="Delete files from a phone over MTP, from a "
                    "phone_delete-<device>.csv list.")
    ap.add_argument("csv", help="phone_delete-<device>.csv")
    ap.add_argument("--execute", action="store_true",
                    help="actually delete (default is a dry run)")
    ap.add_argument("--device", default="",
                    help="substring of the phone name, if several are attached")
    args = ap.parse_args(argv)

    import sys
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from core.phone_backup_manager import PhoneBackupManager

    mgr = PhoneBackupManager(backup_root="D:\\")
    phones = mgr.detect_phones()
    if args.device:
        phones = [p for p in phones if args.device.lower() in p.name.lower()]
    if not phones:
        print("No phone detected. Connect it, unlock it, and set the USB "
              "connection to File transfer / MTP.")
        return 2
    if len(phones) > 1:
        print("Several phones attached; narrow it with --device:")
        for p in phones:
            print(f"   {p.name}")
        return 2

    phone = phones[0]
    rels = load_purge_list(args.csv)
    print(f"device : {phone.name}")
    print(f"list   : {args.csv}  ({len(rels):,} paths)")
    print(f"mode   : {'DELETE' if args.execute else 'dry run'}\n")

    seen = [0]

    def progress(line: str) -> None:
        if line.startswith("TOTAL:"):
            print(f"  resolving {line[6:]} files ...")
            return
        seen[0] += 1
        if seen[0] % 50 == 0:
            print(f"    {seen[0]:,} processed ...", flush=True)

    res = purge_on_device(phone.shell_path, rels,
                          dry_run=not args.execute, on_progress=progress)

    c = res["counts"]
    print("\n" + "=" * 70)
    if res["fatal"]:
        print(f"  FATAL: {res['fatal']}")
    for k in ("requested", "deleted", "found", "missing", "nofolder", "failed"):
        print(f"  {k:<10} {c[k]:>6,}")
    for label in ("failed", "nofolder"):
        if res[label]:
            print(f"\n  {label}:")
            for x in res[label][:20]:
                print(f"     {x[:96]}")
            if len(res[label]) > 20:
                print(f"     ... {len(res[label]) - 20} more")
    return 0


if __name__ == "__main__":
    import sys
    raise SystemExit(_main(sys.argv[1:]))
