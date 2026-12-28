"""
Tests for core/device_inventory.py and the Other Computers tab.

Run from the repo root:   .venv\\Scripts\\python.exe -m unittest tests.test_device_inventory -v

Everything runs against a scratch database and scratch folders: the real aegis.db
and device_inventories/ are never touched.
"""

from __future__ import annotations

import io
import json
import os
import sqlite3
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
if str(REPO) not in sys.path:
    sys.path.insert(0, str(REPO))

import core.database as database  # noqa: E402

SUMMARY_TEXT = """Laptop inventory 2026-12-27 22:19
Computer: TESTPC  Model: Acme X1  RAM: 15.4 GiB
OS: Microsoft Windows 11 Pro 10.0.26300

DISKS
  KY3100-512GB  477 GB  SSD  NVMe  health Healthy
VOLUMES
  C: Local Disk  size 475.8 GiB  free 72.1 GiB  (85% used)

SCAN: 899,244 files, 426.2 GiB counted, 30 unreadable folders/files, 53334 links skipped (OneDrive placeholders are links)

BY FILE TYPE (top 30 by size)
  .mp4           165.5 GiB      1,319 files
  .dll            50.1 GiB     46,871 files
  VIDEO total: 169.1 GiB in 48,445 files

CODE / DEV FOLDERS (outermost only)
  .git             10 folders      4.51 GiB

LARGEST FOLDERS (at most 25 shown; full list in 02_folders.csv)
     160.9 GiB  C:\\Users\\Me\\Videos
"""

FOLDERS_CSV = (
    '"GiB","Depth","Path"\n'
    '"160.9","3","C:\\Users\\Me\\Videos"\n'
    '"150.5","4","C:\\Users\\Me\\Videos\\Wii Recordings"\n'
    '"39.8","1","C:\\Windows"\n'
)
BIG_CSV_OLD = (  # inventories made before the Bytes column existed
    '"GiB","Modified","Path"\n'
    '"19.00","2026-10-30","C:\\Users\\Me\\Videos\\Wii Recordings\\Raw\\session 1.mp4"\n'
    '"18.00","2026-12-21","C:\\pagefile.sys"\n'
    '"4.11","2026-06-28","C:\\aegis\\.git\\objects\\pack\\pack-1.pack"\n'
)
BIG_CSV_NEW = (
    '"GiB","Bytes","Modified","Path"\n'
    '"19.00","20401094656","2026-10-30","C:\\Users\\Me\\Videos\\Wii Recordings\\Raw\\session 1.mp4"\n'
    '"1.00","1073741824","2026-10-31","C:\\Users\\Me\\Videos\\clip.mkv"\n'
)
DEV_CSV = (
    '"Kind","GiB","Path"\n'
    '".git","4.42","C:\\aegis\\.git"\n'
    '"node_modules","1.39","C:\\Users\\Me\\.openclaw\\npm\\node_modules"\n'
    '"node_modules","1.13","C:\\Users\\Me\\AppData\\Roaming\\npm\\node_modules"\n'
)
PROGRAMS_CSV = (
    '"DisplayName","DisplayVersion","Publisher","SizeMB","InstallDate","InstallLocation"\n'
    '"Microsoft Edge","1.0","Microsoft","4878","",""\n'
    '"Tiny Tool","2.0","Me","","",""\n'
)
META = {
    "tool_version": 2,
    "hostname": "TESTPC",
    "model": "Acme X1",
    "ram_bytes": 16538060800,
    "os": "Windows 11",
    "scanned": "2026-12-28T09:30:00",
    "volumes": [{"letter": "C:", "label": "OS", "size_bytes": 510_000_000_000, "free_bytes": 77_000_000_000}],
    "disks": [],
    "files": 1000,
    "bytes": 2_000_000_000,
    "errors": 0,
    "links_skipped": 5,
    "video_bytes": 1_000_000_000,
    "video_files": 3,
    "ext_top": [{"ext": ".mp4", "files": 3, "bytes": 1_000_000_000}],
}


def make_zip(path: Path, files: dict[str, str], extra: dict[str, str] | None = None) -> Path:
    with zipfile.ZipFile(path, "w") as zf:
        for name, text in files.items():
            zf.writestr(name, text)
        for name, text in (extra or {}).items():
            zf.writestr(name, text)
    return path


LEGACY = {
    "01_summary.txt": SUMMARY_TEXT,
    "02_folders.csv": FOLDERS_CSV,
    "03_big-files.csv": BIG_CSV_OLD,
    "04_dev-folders.csv": DEV_CSV,
    "05_programs.csv": PROGRAMS_CSV,
}
MODERN = dict(LEGACY, **{"00_meta.json": json.dumps(META), "03_big-files.csv": BIG_CSV_NEW})


class FakeDb:
    """Stands in for the file index: rows of (name, size_bytes, absolute_path)."""

    def __init__(self, rows):
        self.rows = rows

    def fetchall(self, query, params=()):
        lo, hi = params
        return [(n, p) for n, s, p in self.rows if lo <= s <= hi]


class InventoryTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(ignore_cleanup_errors=True)
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        # a scratch database, never the real aegis.db
        self._old_db_path = database.DB_PATH
        database.DB_PATH = self.root / "scratch.db"
        self.addCleanup(setattr, database, "DB_PATH", self._old_db_path)
        from core.device_manager import DeviceManager
        from core.device_inventory import DeviceInventoryStore

        self.db = database.Database()
        self.addCleanup(self.db.conn.close)  # runs before the folder is removed
        self.dm = DeviceManager(self.db)
        self.store = DeviceInventoryStore(self.dm, root=self.root / "inventories")

    # -- parsing -----------------------------------------------------
    def test_legacy_text_inventory_parses(self):
        from core.device_inventory import parse_inventory, GIB

        files = {k: v.encode() for k, v in LEGACY.items()}
        d = parse_inventory(files)
        self.assertEqual(d.hostname, "TESTPC")
        self.assertEqual(d.scanned, "2026-12-27T22:19:00")
        self.assertEqual(len(d.volumes), 1)
        self.assertAlmostEqual(d.volumes[0]["free_bytes"] / GIB, 72.1, places=1)
        self.assertAlmostEqual(d.volumes[0]["size_bytes"] / GIB, 475.8, places=1)
        self.assertEqual(d.files, 899244)
        self.assertEqual(d.links_skipped, 53334)
        self.assertEqual(d.video_files, 48445)
        self.assertEqual(d.ext_top[0]["ext"], ".mp4")
        self.assertEqual(d.folders[0]["path"], "C:\\Users\\Me\\Videos")  # sorted by size
        self.assertFalse(d.big_files[0]["exact"])
        groups = {g["kind"]: g for g in d.dev_groups}
        self.assertEqual(groups["node_modules"]["count"], 2)
        self.assertEqual([p["name"] for p in d.programs], ["Microsoft Edge", "Tiny Tool"])
        self.assertEqual(d.programs[1]["size_mb"], 0)

    def test_json_meta_wins_and_exact_bytes(self):
        from core.device_inventory import parse_inventory

        d = parse_inventory({k: v.encode() for k, v in MODERN.items()})
        self.assertEqual(d.scanned, "2026-12-28T09:30:00")
        self.assertEqual(d.volumes[0]["free_bytes"], 77_000_000_000)
        self.assertTrue(d.big_files[0]["exact"])
        self.assertEqual(d.big_files[0]["bytes"], 20401094656)

    def test_missing_required_file_is_rejected(self):
        from core.device_inventory import parse_inventory, InventoryError

        with self.assertRaises(InventoryError):
            parse_inventory({"01_summary.txt": SUMMARY_TEXT.encode()})

    def test_classify_path(self):
        from core.device_inventory import classify_path

        cases = {
            "C:\\pagefile.sys": "system",
            "C:\\Windows\\WinSxS\\x.dll": "system",
            "C:\\Users\\Me\\AppData\\Local\\Temp\\fw\\blob": "cache",
            "C:\\Users\\Me\\Videos\\a.MP4": "video",
            "C:\\VM\\disk.vmdk": "vm",
            "C:\\aegis\\.git\\objects\\pack\\p.pack": "code",
            "C:\\Program Files (x86)\\Steam\\steamapps\\common\\g\\a.assets": "game",
            "C:\\Program Files\\App\\a.dll": "app",
            "C:\\Users\\Me\\Downloads\\takeout.zip": "data",
            "C:\\Users\\Me\\.ollama\\models\\blobs\\sha256-abc": "cache",
            "C:\\Users\\Me\\AppData\\Local\\Claude-Data\\x\\rootfs.vhdx": "cache",  # path rule beats the .vhdx rule
        }
        for path, kind in cases.items():
            self.assertEqual(classify_path(path), kind, path)

    # -- import ------------------------------------------------------
    def test_import_registers_device_once_and_keeps_history(self):
        z1 = make_zip(self.root / "a.zip", LEGACY)
        z2 = make_zip(self.root / "b.zip", MODERN)
        id1 = self.store.import_inventory(z1)
        id2 = self.store.import_inventory(z2)
        self.assertEqual(id1, id2, "same hostname must reuse the device")
        devices = self.store.list_remote_devices()
        self.assertEqual(len(devices), 1)
        self.assertEqual(devices[0]["device_type"], "remote_pc")
        meta = self.dm.get_metadata(id1)
        self.assertEqual(meta["hostname"], "TESTPC")
        self.assertEqual(meta["latest"], "2026-12-28_0930")
        self.assertEqual(meta["free_bytes"], 77_000_000_000)
        base = self.root / "inventories" / id1
        self.assertEqual(sorted(p.name for p in base.iterdir()), ["2026-12-27_2219", "2026-12-28_0930"])
        self.assertEqual(self.store.load(id1).scanned, "2026-12-28T09:30:00")

    def test_import_from_unzipped_folder_with_nesting(self):
        outer = self.root / "unzipped"
        inner = outer / "laptop-inventory-2026-12-27"
        inner.mkdir(parents=True)
        for name, text in LEGACY.items():
            (inner / name).write_text(text, encoding="utf-8")
        device_id = self.store.import_inventory(outer)
        self.assertEqual(self.store.load(device_id).hostname, "TESTPC")

    def test_zip_slip_and_foreign_members_are_ignored(self):
        z = make_zip(
            self.root / "evil.zip",
            LEGACY,
            extra={"../../escape.txt": "x", "sub/dir/01_summary.txt": SUMMARY_TEXT, "payload.exe": "MZ"},
        )
        device_id = self.store.import_inventory(z)
        written = {p.name for p in (self.root / "inventories" / device_id).rglob("*") if p.is_file()}
        self.assertTrue(written <= set(__import__("core.device_inventory", fromlist=["x"]).INVENTORY_FILES))
        self.assertFalse((self.root.parent / "escape.txt").exists())

    def test_non_inventory_is_rejected(self):
        from core.device_inventory import InventoryError

        bad = self.root / "bad.zip"
        make_zip(bad, {"readme.txt": "hi"})
        with self.assertRaises(InventoryError):
            self.store.import_inventory(bad)
        notzip = self.root / "x.txt"
        notzip.write_text("hello")
        with self.assertRaises(InventoryError):
            self.store.import_inventory(notzip)
        self.assertEqual(self.store.list_remote_devices(), [])

    # -- backup check ------------------------------------------------
    def test_backup_check_old_rounded_sizes(self):
        from core.device_inventory import check_backups, uncovered_summary, parse_inventory, GIB

        d = parse_inventory({k: v.encode() for k, v in LEGACY.items()})
        size = int(19.00 * GIB) + 1_000_000  # within the 0.0051 GiB rounding window
        db = FakeDb([("SESSION 1.MP4", size, "D:\\Videos\\session 1.mp4")])
        rows = {r["name"]: r for r in check_backups(d, db)}
        self.assertEqual(rows["session 1.mp4"]["status"], "on_pc")
        self.assertEqual(rows["session 1.mp4"]["found_at"], "D:\\Videos\\session 1.mp4")
        self.assertEqual(rows["pagefile.sys"]["status"], "not_found")
        self.assertEqual(rows["pagefile.sys"]["kind"], "system")
        # system files are not counted as "no copy" user data
        self.assertEqual(uncovered_summary(list(rows.values()))["files"], 0)

    def test_backup_check_exact_sizes_and_renamed_copy(self):
        from core.device_inventory import check_backups, uncovered_summary, parse_inventory

        d = parse_inventory({k: v.encode() for k, v in MODERN.items()})
        db = FakeDb([("other name.mp4", 20401094656, "E:\\x\\other name.mp4")])
        rows = {r["name"]: r for r in check_backups(d, db)}
        self.assertEqual(rows["session 1.mp4"]["status"], "renamed_on_pc")
        self.assertEqual(rows["clip.mkv"]["status"], "not_found")
        s = uncovered_summary(list(rows.values()))
        self.assertEqual((s["files"], s["checked"]), (1, 2))

    def test_size_only_match_is_not_enough_for_rounded_sizes(self):
        from core.device_inventory import check_backups, parse_inventory, GIB

        d = parse_inventory({k: v.encode() for k, v in LEGACY.items()})
        db = FakeDb([("different.mp4", int(19.00 * GIB), "D:\\different.mp4")])
        rows = {r["name"]: r for r in check_backups(d, db)}
        self.assertEqual(rows["session 1.mp4"]["status"], "not_found")


@unittest.skipUnless(os.environ.get("QT_QPA_PLATFORM") == "offscreen", "set QT_QPA_PLATFORM=offscreen to run UI tests")
class ViewTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(ignore_cleanup_errors=True)
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self._old_db_path = database.DB_PATH
        database.DB_PATH = self.root / "scratch.db"
        self.addCleanup(setattr, database, "DB_PATH", self._old_db_path)
        from PyQt6.QtWidgets import QApplication
        from core.device_manager import DeviceManager
        from core.device_inventory import DeviceInventoryStore

        self.app = QApplication.instance() or QApplication([])
        self.db = database.Database()
        self.addCleanup(self.db.conn.close)
        self.dm = DeviceManager(self.db)
        self.store = DeviceInventoryStore(self.dm, root=self.root / "inventories")

    def _wait(self, view, ms=8000):
        from PyQt6.QtCore import QEventLoop, QTimer

        loop = QEventLoop()
        timer = QTimer()
        timer.setInterval(50)

        def check():
            if view._thread is None and view._data is not None:
                loop.quit()

        timer.timeout.connect(check)
        timer.start()
        QTimer.singleShot(ms, loop.quit)
        loop.exec()
        timer.stop()

    def test_view_fills_from_an_imported_inventory(self):
        from ui.remote_device_view import RemoteDeviceView

        device_id = self.store.import_inventory(make_zip(self.root / "m.zip", MODERN))
        view = RemoteDeviceView(self.dm, self.store)
        view.set_devices(self.store.list_remote_devices())
        self._wait(view)
        self.assertIsNotNone(view._data)
        self.assertEqual(view.device_combo.currentData(), device_id)
        self.assertEqual(view.big_table.rowCount(), 2)
        self.assertEqual(view.dev_table.rowCount(), 3)
        self.assertEqual(view.programs_table.rowCount(), 2)
        text = view.summary_label.text() + view.detail_label.text()
        self.assertIn("TESTPC", text)
        self.assertIn("no copy", text)  # nothing in the (empty) scratch index matches
        view.only_missing.setChecked(True)
        self.assertEqual(view.big_table.rowCount(), 2)  # both are video and uncovered
        view.shutdown()

    def test_empty_state_has_instructions(self):
        from ui.remote_device_view import RemoteDeviceView

        view = RemoteDeviceView(self.dm, self.store)
        view.set_devices([])
        self.assertIn("laptop_inventory.ps1", view.summary_label.text())
        view.shutdown()


if __name__ == "__main__":
    unittest.main()
