r"""
Delete files from a phone over ADB. The reliable half of ``phone_purge``.

``phone_purge`` drives Shell.Application over MTP, which needs nothing
installed but talks to the phone one COM round trip at a time and depends on
localised shell verbs. ADB is strictly better when it is available: real
filesystem paths, ``rm`` instead of a verb guess, and the whole job in one
device-side loop rather than a few thousand round trips. It needs USB debugging
on the phone and Google's platform-tools on the PC.

How the work is shaped
----------------------
The purge lists hold paths relative to the device root *as MTP presents it*,
because that is how the backup mirrored them under ``latest/``. MTP storage
names are not filesystem paths, so the first segment has to be translated:
``Internal shared storage`` is ``/sdcard``, a memory card is
``/storage/XXXX-XXXX``, and a phone may expose further storages of its own.
``discover_prefixes`` resolves them by *probing the device* rather than
guessing, because the mapping differs per handset and a wrong guess silently
reports every file missing -- which looks exactly like success.

The file list is pushed to the device and walked by a shell script there, so
nothing depends on Windows-side quoting. Filenames in this library routinely
contain spaces, apostrophes, ampersands, commas, non-ASCII characters and a
leading ``.trashed-`` prefix; passing a few thousand of those as command
arguments is how a purge deletes the wrong thing or nothing at all. Reading
them from a file with ``IFS= read -r`` avoids every one of those hazards.

Each path is tested before deletion and reported individually, so the caller
always learns which files were not there -- that distinction matters here,
since many of these were deleted from the phone in earlier sessions and their
absence is expected rather than a fault.

Dry run by default.
"""
from __future__ import annotations

import os
import posixpath
import subprocess
import tempfile
from pathlib import Path
from typing import Any, Callable, Dict, Iterable, List, Tuple

__all__ = ["AdbError", "find_adb", "devices", "discover_prefixes",
           "purge_over_adb", "map_paths"]

_REMOTE_DIR = "/data/local/tmp"
_REMOTE_LIST = f"{_REMOTE_DIR}/aegis_purge_list.txt"
_REMOTE_SH = f"{_REMOTE_DIR}/aegis_purge.sh"


class AdbError(RuntimeError):
    pass


def find_adb(extra: str | Path | None = None) -> str:
    """Locate adb.exe: an explicit path, then PATH, then common install dirs."""
    import shutil

    if extra:
        p = Path(extra)
        if p.is_dir():
            for c in (p / "adb.exe", p / "platform-tools" / "adb.exe"):
                if c.is_file():
                    return str(c)
        elif p.is_file():
            return str(p)
    found = shutil.which("adb")
    if found:
        return found
    for c in (r"C:\platform-tools\adb.exe",
              os.path.expandvars(r"%LOCALAPPDATA%\Android\Sdk\platform-tools\adb.exe")):
        if Path(c).is_file():
            return c
    raise AdbError("adb.exe not found; pass its path explicitly")


def _run(adb: str, args: List[str], timeout: int = 120) -> Tuple[int, str]:
    p = subprocess.run([adb, *args], capture_output=True, text=True,
                       encoding="utf-8", errors="replace", timeout=timeout,
                       creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
    return p.returncode, (p.stdout or "") + (p.stderr or "")


def devices(adb: str) -> List[Tuple[str, str]]:
    """Return [(serial, state)]. State 'unauthorized' means tap Allow on the phone."""
    _, out = _run(adb, ["devices"])
    rows = []
    for line in out.splitlines()[1:]:
        line = line.strip()
        if not line or line.startswith("*"):
            continue
        parts = line.split()
        if len(parts) >= 2:
            rows.append((parts[0], parts[1]))
    return rows


def _shell(adb: str, serial: str, cmd: str, timeout: int = 300) -> Tuple[int, str]:
    return _run(adb, ["-s", serial, "shell", cmd], timeout=timeout)


def discover_prefixes(adb: str, serial: str,
                      wanted: Iterable[str]) -> Dict[str, str]:
    """
    Map each MTP storage name in *wanted* to a device filesystem path.

    Resolution order per name:
      1. 'internal shared storage' -> /sdcard (universal on Android)
      2. a directory of that name directly under /sdcard  (covers the
         app-exposed storages like 'Documents' or 'private_files')
      3. a volume under /storage whose name matches, or the single
         XXXX-XXXX style volume if the name looks like a memory card

    Anything unresolved is returned absent, and the caller must treat that as
    "do not touch these" rather than "they are gone".
    """
    _, storage = _shell(adb, serial, "ls -1 /storage 2>/dev/null")
    vols = [v.strip() for v in storage.splitlines() if v.strip()]
    # A removable card mounts as an 8-char uppercase hex pair.
    cards = [v for v in vols
             if len(v) == 9 and v[4] == "-" and v.replace("-", "").isalnum()
             and v.upper() == v]

    _, sdcard = _shell(adb, serial, "ls -1 /sdcard 2>/dev/null")
    top = {d.strip().lower(): d.strip()
           for d in sdcard.splitlines() if d.strip()}

    out: Dict[str, str] = {}
    for name in wanted:
        low = name.lower()
        if low in ("internal shared storage", "internal storage", "phone storage"):
            out[name] = "/sdcard"
            continue
        if low in top:
            out[name] = posixpath.join("/sdcard", top[low])
            continue
        match = next((v for v in vols if v.lower() == low), None)
        if match:
            out[name] = posixpath.join("/storage", match)
            continue
        if ("sd" in low or "card" in low) and len(cards) == 1:
            out[name] = posixpath.join("/storage", cards[0])
            continue
    return out


def map_paths(relative_paths: Iterable[str],
              prefixes: Dict[str, str]) -> Tuple[List[str], List[str]]:
    """
    Translate backup-relative paths to device paths.

    Returns ``(device_paths, unmapped)``. A path whose storage segment has no
    entry in *prefixes* lands in *unmapped* and is never deleted.
    """
    mapped: List[str] = []
    unmapped: List[str] = []
    lower = {k.lower(): v for k, v in prefixes.items()}
    for rel in relative_paths:
        rel = rel.strip().strip("\\/")
        if not rel:
            continue
        parts = [p for p in rel.replace("/", "\\").split("\\") if p]
        if not parts:
            continue
        base = lower.get(parts[0].lower())
        if base is None:
            unmapped.append(rel)
            continue
        mapped.append(posixpath.join(base, *parts[1:]))
    return mapped, unmapped


_SCRIPT = """#!/system/bin/sh
# Walk the pushed list. Read with IFS= and -r so spaces, backslashes and
# non-ASCII bytes in filenames survive intact.
while IFS= read -r f; do
  [ -z "$f" ] && continue
  if [ -e "$f" ]; then
    if [ "$1" = "exec" ]; then
      if rm -f "$f" 2>/dev/null; then
        if [ -e "$f" ]; then echo "FAIL:$f"; else echo "DEL:$f"; fi
      else
        echo "FAIL:$f"
      fi
    else
      echo "FOUND:$f"
    fi
  else
    echo "MISS:$f"
  fi
done < %LIST%
"""


def purge_over_adb(
    adb: str,
    serial: str,
    device_paths: List[str],
    *,
    dry_run: bool = True,
    timeout: int = 3600,
    on_progress: Callable[[str], None] | None = None,
) -> Dict[str, Any]:
    """
    Delete *device_paths* (absolute, POSIX) from the phone.

    Pushes the list and a shell walker, runs it once, parses per-file results,
    then removes both temp files from the device.
    """
    out: Dict[str, Any] = {
        "dry_run": dry_run, "requested": len(device_paths),
        "deleted": [], "found": [], "missing": [], "failed": [], "fatal": None,
    }
    if not device_paths:
        out["counts"] = {k: 0 for k in
                         ("requested", "deleted", "found", "missing", "failed")}
        return out

    tmp = Path(tempfile.mkdtemp(prefix="aegis_adb_"))
    list_local = tmp / "list.txt"
    sh_local = tmp / "purge.sh"
    # LF endings and UTF-8: the device shell will not parse CRLF, and a stray
    # \r becomes part of the filename, so every path would read as missing.
    with open(list_local, "w", encoding="utf-8", newline="\n") as fh:
        fh.write("\n".join(device_paths) + "\n")
    with open(sh_local, "w", encoding="utf-8", newline="\n") as fh:
        fh.write(_SCRIPT.replace("%LIST%", _REMOTE_LIST))

    try:
        for src, dst in ((list_local, _REMOTE_LIST), (sh_local, _REMOTE_SH)):
            rc, msg = _run(adb, ["-s", serial, "push", str(src), dst], timeout=300)
            if rc != 0:
                out["fatal"] = f"push failed: {msg.strip()[:200]}"
                return _finish(out)

        mode = "exec" if not dry_run else "dry"
        rc, msg = _shell(adb, serial, f"sh {_REMOTE_SH} {mode}", timeout=timeout)
        for line in msg.splitlines():
            line = line.strip()
            if line.startswith("DEL:"):
                out["deleted"].append(line[4:])
            elif line.startswith("FOUND:"):
                out["found"].append(line[6:])
            elif line.startswith("MISS:"):
                out["missing"].append(line[5:])
            elif line.startswith("FAIL:"):
                out["failed"].append(line[5:])
            if on_progress is not None:
                on_progress(line)
        seen = (len(out["deleted"]) + len(out["found"])
                + len(out["missing"]) + len(out["failed"]))
        if seen == 0:
            out["fatal"] = f"device returned nothing: {msg.strip()[:300]}"
    except subprocess.TimeoutExpired:
        out["fatal"] = f"timed out after {timeout}s"
    finally:
        _shell(adb, serial, f"rm -f {_REMOTE_LIST} {_REMOTE_SH}", timeout=60)

    return _finish(out)


def _finish(out: Dict[str, Any]) -> Dict[str, Any]:
    out["counts"] = {
        "requested": out["requested"],
        "deleted": len(out["deleted"]),
        "found": len(out["found"]),
        "missing": len(out["missing"]),
        "failed": len(out["failed"]),
    }
    return out


def _main(argv: List[str]) -> int:
    import argparse
    import sys

    ap = argparse.ArgumentParser(
        description="Delete files from a phone over ADB, from a "
                    "phone_delete-<device>.csv list.")
    ap.add_argument("csv")
    ap.add_argument("--execute", action="store_true",
                    help="actually delete (default is a dry run)")
    ap.add_argument("--adb", default="", help="path to adb.exe or its folder")
    ap.add_argument("--serial", default="", help="device serial, if several")
    args = ap.parse_args(argv)

    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from core.phone_purge import load_purge_list

    adb = find_adb(args.adb or None)
    print(f"adb    : {adb}")

    devs = devices(adb)
    if not devs:
        print("No device. Connect it, enable USB debugging, and check the "
              "cable supports data.")
        return 2
    for s, st in devs:
        print(f"device : {s}  [{st}]")
    live = [s for s, st in devs if st == "device"]
    unauth = [s for s, st in devs if st == "unauthorized"]
    if unauth and not live:
        print("\nThe phone has not authorised this computer. Unlock it and tap "
              "'Allow' on the 'Allow USB debugging?' prompt (tick 'Always "
              "allow from this computer'), then re-run.")
        return 3
    if args.serial:
        live = [s for s in live if s == args.serial]
    if len(live) != 1:
        print(f"\nExpected exactly one authorised device, got {len(live)}. "
              f"Use --serial.")
        return 2
    serial = live[0]

    rels = load_purge_list(args.csv)
    storages = sorted({r.replace("/", "\\").split("\\")[0] for r in rels})
    print(f"list   : {args.csv}  ({len(rels):,} paths)")
    print(f"mode   : {'DELETE' if args.execute else 'dry run'}\n")

    prefixes = discover_prefixes(adb, serial, storages)
    print("storage mapping:")
    for s in storages:
        print(f"   {s:<32} -> {prefixes.get(s, '** UNRESOLVED **')}")

    paths, unmapped = map_paths(rels, prefixes)
    print(f"\nmapped {len(paths):,} paths; {len(unmapped):,} unmapped")
    if unmapped:
        print("  UNMAPPED (left untouched):")
        for u in unmapped[:10]:
            print(f"     {u[:88]}")
        if len(unmapped) > 10:
            print(f"     ... {len(unmapped) - 10} more")

    res = purge_over_adb(adb, serial, paths, dry_run=not args.execute)
    c = res["counts"]
    print("\n" + "=" * 70)
    if res["fatal"]:
        print(f"  FATAL: {res['fatal']}")
    for k in ("requested", "deleted", "found", "missing", "failed"):
        print(f"  {k:<10} {c[k]:>6,}")
    if res["failed"]:
        print("\n  failed:")
        for x in res["failed"][:20]:
            print(f"     {x[:92]}")
    return 0


if __name__ == "__main__":
    import sys
    raise SystemExit(_main(sys.argv[1:]))
