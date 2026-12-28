"""
core/device_inventory.py
========================
Read-only inventories of OTHER computers (e.g. the laptop) for the Devices page.

A remote computer is scanned by ``tools/laptop_inventory.ps1`` (read-only: it only
reads file sizes). That script produces a small zip. This module imports the zip
(or the unzipped folder) into ``device_inventories/<device_id>/<timestamp>/``,
registers the computer as a device of type ``remote_pc`` and parses the files for
the UI. Nothing here touches the remote computer, and nothing is ever deleted,
moved or run from an inventory: its file paths are only displayed.

Backup check: every large file in the inventory is looked up in this PC's own
file index (the ``files`` table) by name and size, so the UI can show which big
files have no copy on any drive Aegis has indexed.
"""

from __future__ import annotations

import csv
import io
import json
import re
import zipfile
from dataclasses import dataclass, field
from datetime import datetime
from pathlib import Path, PureWindowsPath
from typing import Any, Dict, List, Optional

from core.database import BASE_DIR

REMOTE_DEVICE_TYPE = "remote_pc"
INVENTORY_DIR = BASE_DIR / "device_inventories"

GIB = 1024 ** 3
INVENTORY_FILES = (
    "00_meta.json",
    "01_summary.txt",
    "02_folders.csv",
    "03_big-files.csv",
    "04_dev-folders.csv",
    "05_programs.csv",
)
REQUIRED_FILES = ("01_summary.txt", "02_folders.csv", "03_big-files.csv")
_MAX_MEMBER_BYTES = 64 * 1024 * 1024  # an inventory file this big is not one of ours

# Kinds of big file whose loss would be a real loss (as opposed to caches or
# things that reinstall themselves).
USER_DATA_KINDS = ("video", "vm", "data")

_VIDEO_EXT = {".mp4", ".mkv", ".avi", ".mov", ".wmv", ".webm", ".m4v", ".mpg", ".flv", ".ts"}
_VM_EXT = {".vmdk", ".vhdx", ".vhd", ".vmrs", ".vdi", ".qcow2", ".vmem"}


class InventoryError(Exception):
    """The source is not a usable inventory."""


# ── data ────────────────────────────────────────────────────────────────────
@dataclass
class InventoryData:
    device_id: str = ""
    folder: str = ""
    hostname: str = ""
    model: str = ""
    os: str = ""
    ram_bytes: int = 0
    scanned: str = ""  # ISO, local time of the other computer
    volumes: List[Dict[str, Any]] = field(default_factory=list)  # letter,label,size_bytes,free_bytes
    disks: List[Dict[str, Any]] = field(default_factory=list)
    files: int = 0
    bytes_counted: int = 0
    errors: int = 0
    links_skipped: int = 0
    video_bytes: int = 0
    video_files: int = 0
    ext_top: List[Dict[str, Any]] = field(default_factory=list)  # ext,files,bytes
    folders: List[Dict[str, Any]] = field(default_factory=list)  # path,gib,depth
    big_files: List[Dict[str, Any]] = field(default_factory=list)  # path,bytes,gib,modified,exact
    dev_groups: List[Dict[str, Any]] = field(default_factory=list)  # kind,count,bytes
    dev_folders: List[Dict[str, Any]] = field(default_factory=list)  # kind,path,gib
    programs: List[Dict[str, Any]] = field(default_factory=list)  # name,version,publisher,size_mb


# ── small helpers ───────────────────────────────────────────────────────────
def _num(text: str) -> float:
    return float(str(text).replace(",", "").strip() or 0)


def _csv_rows(raw: Optional[bytes]) -> List[Dict[str, str]]:
    if not raw:
        return []
    text = raw.decode("utf-8-sig", errors="replace")
    return list(csv.DictReader(io.StringIO(text)))


def classify_path(path: str) -> str:
    """Rough kind of a file on a Windows computer, from its path alone."""
    p = path.replace("/", "\\").lower()
    name = PureWindowsPath(p).name
    ext = PureWindowsPath(p).suffix
    if name in ("pagefile.sys", "hiberfil.sys", "swapfile.sys"):
        return "system"
    if re.match(r"^[a-z]:\\(windows|\$winreagent|recovery|\$recycle\.bin|windows\.old)(\\|$)", p):
        return "system"
    if "\\programdata\\microsoft\\windows\\" in p:
        return "system"
    for marker in (
        "\\appdata\\local\\temp\\",
        "\\deliveryoptimization\\",
        "\\optguideondevicemodel\\",
        "\\npm-cache\\",
        "\\.cache\\",
        "\\inetcache\\",
        "\\code cache\\",
        "\\gpucache\\",
        "\\logioptionsplus\\cache\\",
        # re-downloadable or regenerated: model files, app data, installer backups
        "\\.ollama\\",
        "\\appdata\\local\\ollama\\",
        "\\appdata\\local\\claude-data\\",
        "\\appdata\\local\\google\\chrome\\",
        "\\appdata\\local\\bravesoftware\\",
        "\\appdata\\local\\microsoft\\",
        "\\appxbackups\\",
    ):
        if marker in p:
            return "cache"
    if ext in _VM_EXT:
        return "vm"
    if ext in _VIDEO_EXT:
        return "video"
    for marker in ("\\.git\\", "\\node_modules\\", "\\.venv\\", "\\site-packages\\", "\\coding\\"):
        if marker in p:
            return "code"
    for marker in ("\\steamapps\\", "\\xboxgames\\", "\\epic games\\", "\\ubisoft\\"):
        if marker in p:
            return "game"
    if re.match(r"^[a-z]:\\program files( \(x86\))?\\", p) or "\\appdata\\local\\programs\\" in p:
        return "app"
    return "data"


# ── parsing ─────────────────────────────────────────────────────────────────
def _parse_summary_text(text: str) -> Dict[str, Any]:
    """Fallback for inventories made before 00_meta.json existed."""
    out: Dict[str, Any] = {"volumes": [], "disks": [], "ext_top": []}
    section = ""
    for line in text.splitlines():
        if line.startswith("Laptop inventory "):
            m = re.match(r"Laptop inventory (\d{4}-\d{2}-\d{2}) (\d{2}:\d{2})", line)
            if m:
                out["scanned"] = f"{m.group(1)}T{m.group(2)}:00"
            continue
        m = re.match(r"Computer: (\S+)\s+Model: (.*?)\s+RAM: ([\d.,]+) GiB", line)
        if m:
            out["hostname"] = m.group(1)
            out["model"] = m.group(2).strip()
            out["ram_bytes"] = int(_num(m.group(3)) * GIB)
            continue
        if line.startswith("OS: "):
            out["os"] = line[4:].strip()
            continue
        if line.strip() in ("DISKS", "VOLUMES"):
            section = line.strip()
            continue
        if line.startswith("SCAN:"):
            section = ""
            m = re.match(r"SCAN: ([\d,]+) files, ([\d,\.]+) GiB counted, (\d+) unreadable[^,]*, (\d+) links skipped", line)
            if m:
                out["files"] = int(_num(m.group(1)))
                out["bytes"] = int(_num(m.group(2)) * GIB)
                out["errors"] = int(m.group(3))
                out["links_skipped"] = int(m.group(4))
            continue
        if line.startswith("BY FILE TYPE"):
            section = "TYPES"
            continue
        if line.startswith(("CODE / DEV", "LARGEST")):
            section = ""
            continue
        if section == "DISKS":
            m = re.match(r"^\s{2}(.+?)\s{2}([\d,]+) GB\s{2}(\S+)\s{2}(\S+)\s{2}health (\S+)", line)
            if m:
                out["disks"].append({
                    "name": m.group(1).strip(),
                    "size_bytes": int(_num(m.group(2)) * 1_000_000_000),
                    "media": m.group(3),
                    "bus": m.group(4),
                    "health": m.group(5),
                })
        elif section == "VOLUMES":
            m = re.match(r"^\s+([A-Z]:)\s*(.*?)\s+size\s+([\d,\.]+) GiB\s+free\s+([\d,\.]+) GiB", line)
            if m:
                out["volumes"].append({
                    "letter": m.group(1),
                    "label": m.group(2).strip(),
                    "size_bytes": int(_num(m.group(3)) * GIB),
                    "free_bytes": int(_num(m.group(4)) * GIB),
                })
        elif section == "TYPES":
            m = re.match(r"^\s+VIDEO total: ([\d,\.]+) GiB in ([\d,]+) files", line)
            if m:
                out["video_bytes"] = int(_num(m.group(1)) * GIB)
                out["video_files"] = int(_num(m.group(2)))
                continue
            m = re.match(r"^\s+(\S+)\s+([\d,\.]+) GiB\s+([\d,]+) files\s*$", line)
            if m:
                out["ext_top"].append({
                    "ext": m.group(1),
                    "files": int(_num(m.group(3))),
                    "bytes": int(_num(m.group(2)) * GIB),
                })
    return out


def parse_inventory(files: Dict[str, bytes]) -> InventoryData:
    """Build an InventoryData from {file name: bytes} of an inventory."""
    missing = [n for n in REQUIRED_FILES if n not in files]
    if missing:
        raise InventoryError("Not an Aegis inventory: missing " + ", ".join(missing))

    meta: Dict[str, Any] = {}
    if "00_meta.json" in files:
        try:
            meta = json.loads(files["00_meta.json"].decode("utf-8-sig"))
        except (ValueError, UnicodeDecodeError) as exc:
            raise InventoryError(f"00_meta.json is not valid JSON: {exc}") from exc
    if not meta:
        meta = _parse_summary_text(files["01_summary.txt"].decode("utf-8-sig", errors="replace"))
    if not meta.get("hostname"):
        raise InventoryError("The inventory does not say which computer it came from.")

    data = InventoryData(
        hostname=str(meta.get("hostname", "")),
        model=str(meta.get("model", "")),
        os=str(meta.get("os", "")),
        ram_bytes=int(meta.get("ram_bytes") or 0),
        scanned=str(meta.get("scanned", "")),
        volumes=list(meta.get("volumes") or []),
        disks=list(meta.get("disks") or []),
        files=int(meta.get("files") or 0),
        bytes_counted=int(meta.get("bytes") or 0),
        errors=int(meta.get("errors") or 0),
        links_skipped=int(meta.get("links_skipped") or 0),
        video_bytes=int(meta.get("video_bytes") or 0),
        video_files=int(meta.get("video_files") or 0),
        ext_top=list(meta.get("ext_top") or []),
    )

    for r in _csv_rows(files.get("02_folders.csv")):
        try:
            data.folders.append({"path": r["Path"], "gib": _num(r["GiB"]), "depth": int(r["Depth"])})
        except (KeyError, ValueError):
            continue
    data.folders.sort(key=lambda r: -r["gib"])

    for r in _csv_rows(files.get("03_big-files.csv")):
        try:
            gib = _num(r["GiB"])
            exact = r.get("Bytes") not in (None, "")
            size = int(_num(r["Bytes"])) if exact else int(gib * GIB)
            data.big_files.append({
                "path": r["Path"],
                "bytes": size,
                "gib": size / GIB if exact else gib,
                "modified": r.get("Modified", ""),
                "exact": exact,
            })
        except (KeyError, ValueError):
            continue
    data.big_files.sort(key=lambda r: -r["bytes"])

    groups: Dict[str, List[float]] = {}
    for r in _csv_rows(files.get("04_dev-folders.csv")):
        try:
            gib = _num(r["GiB"])
            kind = r["Kind"]
        except (KeyError, ValueError):
            continue
        data.dev_folders.append({"kind": kind, "path": r["Path"], "gib": gib})
        g = groups.setdefault(kind, [0, 0.0])
        g[0] += 1
        g[1] += gib
    data.dev_groups = [
        {"kind": k, "count": int(v[0]), "bytes": int(v[1] * GIB)}
        for k, v in sorted(groups.items(), key=lambda kv: -kv[1][1])
    ]
    data.dev_folders.sort(key=lambda r: -r["gib"])

    for r in _csv_rows(files.get("05_programs.csv")):
        name = r.get("DisplayName") or ""
        if not name:
            continue
        size_mb = r.get("SizeMB") or ""
        data.programs.append({
            "name": name,
            "version": r.get("DisplayVersion") or "",
            "publisher": r.get("Publisher") or "",
            "size_mb": int(_num(size_mb)) if size_mb else 0,
        })
    data.programs.sort(key=lambda r: -r["size_mb"])
    return data


def _read_source(source: Path) -> Dict[str, bytes]:
    """Read the known inventory files from a zip or folder, by base name only.

    Anything else in the source is ignored, so a crafted zip cannot place files
    anywhere (nothing is extracted to disk by name) or smuggle in other content.
    """
    found: Dict[str, bytes] = {}
    if source.is_dir():
        # accept the folder itself, or one level of nesting
        candidates = [source] + [p for p in source.iterdir() if p.is_dir()]
        for base in candidates:
            if (base / "01_summary.txt").is_file():
                for name in INVENTORY_FILES:
                    f = base / name
                    if f.is_file():
                        if f.stat().st_size > _MAX_MEMBER_BYTES:
                            raise InventoryError(f"{name} is too large to be an inventory file.")
                        found[name] = f.read_bytes()
                break
    elif zipfile.is_zipfile(source):
        with zipfile.ZipFile(source) as zf:
            for info in zf.infolist():
                base_name = PureWindowsPath(info.filename.replace("/", "\\")).name
                if base_name in INVENTORY_FILES and not info.is_dir():
                    if info.file_size > _MAX_MEMBER_BYTES:
                        raise InventoryError(f"{base_name} is too large to be an inventory file.")
                    found[base_name] = zf.read(info)
    else:
        raise InventoryError("Choose an inventory .zip or its unzipped folder.")
    return found


# ── store ───────────────────────────────────────────────────────────────────
class DeviceInventoryStore:
    """Imports and loads inventories for devices of type ``remote_pc``."""

    def __init__(self, device_manager, root: Path = INVENTORY_DIR):
        self.dm = device_manager
        self.root = Path(root)

    # -- devices --------------------------------------------------------
    def list_remote_devices(self) -> List[Dict]:
        return self.dm.get_devices_by_type(REMOTE_DEVICE_TYPE)

    def _find_device(self, hostname: str) -> Optional[Dict]:
        want = hostname.strip().lower()
        for dev in self.list_remote_devices():
            if str(self.dm.get_metadata(dev["device_id"]).get("hostname", "")).lower() == want:
                return dev
            if str(dev.get("device_name", "")).strip().lower() == want:
                return dev
        return None

    # -- import ---------------------------------------------------------
    def import_inventory(self, source, device_name: Optional[str] = None) -> str:
        """Import a zip or folder; returns the device_id. Keeps older imports."""
        files = _read_source(Path(source))
        data = parse_inventory(files)

        device = self._find_device(data.hostname)
        if device:
            device_id = device["device_id"]
        else:
            device_id = self.dm.register_device(device_name or data.hostname, REMOTE_DEVICE_TYPE)

        stamp = self._stamp(data.scanned)
        dest = self.root / device_id / stamp
        dest.mkdir(parents=True, exist_ok=True)
        for name, raw in files.items():
            (dest / name).write_bytes(raw)

        total = sum(int(v.get("size_bytes") or 0) for v in data.volumes)
        free = sum(int(v.get("free_bytes") or 0) for v in data.volumes)
        self.dm.set_metadata(device_id, {
            "kind": "inventory",
            "hostname": data.hostname,
            "model": data.model,
            "latest": stamp,
            "scanned": data.scanned,
            "total_bytes": total,
            "free_bytes": free,
            "files": data.files,
            "bytes": data.bytes_counted,
        })
        return device_id

    @staticmethod
    def _stamp(scanned: str) -> str:
        try:
            return datetime.fromisoformat(scanned).strftime("%Y-%m-%d_%H%M")
        except ValueError:
            return datetime.now().strftime("%Y-%m-%d_%H%M")

    # -- load -----------------------------------------------------------
    def latest_dir(self, device_id: str) -> Optional[Path]:
        latest = self.dm.get_metadata(device_id).get("latest")
        if latest and (self.root / device_id / latest).is_dir():
            return self.root / device_id / latest
        base = self.root / device_id
        if base.is_dir():
            dirs = sorted(p for p in base.iterdir() if p.is_dir())
            if dirs:
                return dirs[-1]
        return None

    def load(self, device_id: str) -> InventoryData:
        folder = self.latest_dir(device_id)
        if folder is None:
            raise InventoryError("No inventory has been imported for this computer yet.")
        files = {n: (folder / n).read_bytes() for n in INVENTORY_FILES if (folder / n).is_file()}
        data = parse_inventory(files)
        data.device_id = device_id
        data.folder = str(folder)
        return data


# ── backup check ────────────────────────────────────────────────────────────
def check_backups(data: InventoryData, db, min_bytes: int = 100 * 1024 * 1024) -> List[Dict[str, Any]]:
    """For each big file, is there a copy in this PC's file index?

    Match: same file name (case-insensitive) and same size. With exact byte sizes
    a same-size file under another name is reported as a probable renamed copy;
    with sizes rounded to 0.01 GiB (older inventories) the size window is +/- 6 MB
    and only same-name files count.
    """
    rows: List[Dict[str, Any]] = []
    for f in data.big_files:
        if f["bytes"] < min_bytes:
            continue
        name = PureWindowsPath(f["path"]).name
        if f["exact"]:
            lo = hi = f["bytes"]
        else:
            slack = int(0.0051 * GIB)
            lo, hi = f["bytes"] - slack, f["bytes"] + slack
        hits = db.fetchall(
            "SELECT name, absolute_path FROM files WHERE size_bytes BETWEEN ? AND ? AND is_directory = 0 LIMIT 50",
            (lo, hi),
        )
        same_name = [h[1] for h in hits if (h[0] or "").lower() == name.lower()]
        status, found_at = "not_found", ""
        if same_name:
            status, found_at = "on_pc", same_name[0]
        elif f["exact"] and hits:
            status, found_at = "renamed_on_pc", hits[0][1]
        rows.append({
            **f,
            "name": name,
            "kind": classify_path(f["path"]),
            "status": status,
            "found_at": found_at,
        })
    return rows


def uncovered_summary(rows: List[Dict[str, Any]]) -> Dict[str, Any]:
    """Totals for user-data files (video, VM disks, other data) with no copy found."""
    lost = [r for r in rows if r["status"] == "not_found" and r["kind"] in USER_DATA_KINDS]
    return {
        "files": len(lost),
        "bytes": sum(r["bytes"] for r in lost),
        "checked": len([r for r in rows if r["kind"] in USER_DATA_KINDS]),
    }
