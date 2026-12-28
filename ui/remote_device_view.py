"""
ui/remote_device_view.py
========================
"Other Computers" tab of the Devices page: shows another computer (the laptop)
from an imported, read-only inventory. See core/device_inventory.py.

Nothing on this page changes the other computer or deletes anything. It shows
free space, the biggest folders, big files with a backup check against this
PC's file index, code/developer folders and installed programs.
"""

from __future__ import annotations

from datetime import datetime
from pathlib import Path
from typing import Dict, List, Optional

from PyQt6.QtCore import QObject, Qt, QThread, pyqtSignal
from PyQt6.QtGui import QColor
from PyQt6.QtWidgets import (
    QAbstractItemView,
    QCheckBox,
    QComboBox,
    QFileDialog,
    QHBoxLayout,
    QLabel,
    QMessageBox,
    QProgressBar,
    QPushButton,
    QTableWidget,
    QTableWidgetItem,
    QTabWidget,
    QVBoxLayout,
    QWidget,
)

from core.device_inventory import (
    GIB,
    USER_DATA_KINDS,
    DeviceInventoryStore,
    InventoryData,
    InventoryError,
    check_backups,
    uncovered_summary,
)
from core.util import human_bytes
from ui.thread_utils import stop_thread

_WARN = QColor("#d9822b")


class _NumItem(QTableWidgetItem):
    """Table item that sorts by a number kept in UserRole instead of its text."""

    def __lt__(self, other):
        a = self.data(Qt.ItemDataRole.UserRole)
        b = other.data(Qt.ItemDataRole.UserRole)
        try:
            return a < b
        except TypeError:
            return super().__lt__(other)


class _LoadWorker(QObject):
    """Parses the newest inventory and runs the backup check off the GUI thread
    (the check queries the large file index)."""

    finished = pyqtSignal(dict)

    def __init__(self, store: DeviceInventoryStore, db, device_id: str):
        super().__init__()
        self.store = store
        self.db = db
        self.device_id = device_id

    def run(self):
        try:
            data = self.store.load(self.device_id)
            rows = check_backups(data, self.db)
            self.finished.emit({"device_id": self.device_id, "data": data, "rows": rows, "error": ""})
        except Exception as exc:  # shown in the UI, never raised into Qt
            self.finished.emit({"device_id": self.device_id, "data": None, "rows": [], "error": str(exc)})


def _status_text(row: Dict) -> str:
    if row["status"] == "on_pc":
        return "Copy found on this PC"
    if row["status"] == "renamed_on_pc":
        return "Same size on this PC, other name"
    if row["kind"] in USER_DATA_KINDS:
        return "NO COPY FOUND"
    return "Not checked (system, app, cache or code)"


class RemoteDeviceView(QWidget):
    imported = pyqtSignal(str)  # device_id, so the Devices page can refresh its list

    def __init__(self, device_manager, store: Optional[DeviceInventoryStore] = None):
        super().__init__()
        self.device_manager = device_manager
        self.store = store or DeviceInventoryStore(device_manager)
        self._thread: Optional[QThread] = None
        self._worker: Optional[_LoadWorker] = None
        self._reload_wanted = False
        self._pending_select: Optional[str] = None
        self._data: Optional[InventoryData] = None
        self._rows: List[Dict] = []
        self._build()

    # ── layout ───────────────────────────────────────────────────────────
    def _build(self):
        root = QVBoxLayout(self)
        root.setContentsMargins(14, 14, 14, 14)

        title = QLabel("💻 Other Computers (read-only inventories)")
        title.setStyleSheet("font-size: 16px; font-weight: bold; margin-bottom: 6px;")
        root.addWidget(title)

        bar = QHBoxLayout()
        self.device_combo = QComboBox()
        self.device_combo.setMinimumWidth(180)
        self.device_combo.currentIndexChanged.connect(self._on_combo_changed)
        bar.addWidget(QLabel("Computer:"))
        bar.addWidget(self.device_combo)
        self.import_zip_btn = QPushButton("Import inventory (.zip)…")
        self.import_zip_btn.clicked.connect(self.import_zip)
        bar.addWidget(self.import_zip_btn)
        self.import_dir_btn = QPushButton("Import folder…")
        self.import_dir_btn.clicked.connect(self.import_folder)
        bar.addWidget(self.import_dir_btn)
        self.reload_btn = QPushButton("🔄 Reload")
        self.reload_btn.clicked.connect(self.load_selected)
        bar.addWidget(self.reload_btn)
        bar.addStretch(1)
        root.addLayout(bar)

        self.status_label = QLabel("")
        self.status_label.setWordWrap(True)
        root.addWidget(self.status_label)

        self.tabs = QTabWidget()
        root.addWidget(self.tabs, 1)

        # Overview
        self.overview = QWidget()
        ov = QVBoxLayout(self.overview)
        self.summary_label = QLabel("")
        self.summary_label.setTextFormat(Qt.TextFormat.RichText)
        self.summary_label.setWordWrap(True)
        self.summary_label.setAlignment(Qt.AlignmentFlag.AlignTop | Qt.AlignmentFlag.AlignLeft)
        ov.addWidget(self.summary_label)
        self.volumes_box = QVBoxLayout()
        ov.addLayout(self.volumes_box)
        self.detail_label = QLabel("")
        self.detail_label.setTextFormat(Qt.TextFormat.RichText)
        self.detail_label.setWordWrap(True)
        self.detail_label.setAlignment(Qt.AlignmentFlag.AlignTop | Qt.AlignmentFlag.AlignLeft)
        ov.addWidget(self.detail_label)
        ov.addStretch(1)
        self.tabs.addTab(self.overview, "Overview")

        # Folders
        folders = QWidget()
        fl = QVBoxLayout(folders)
        row = QHBoxLayout()
        row.addWidget(QLabel("Show folders down to level:"))
        self.depth_combo = QComboBox()
        for d in (1, 2, 3, 4, 5):
            self.depth_combo.addItem(str(d), d)
        self.depth_combo.setCurrentIndex(2)
        self.depth_combo.currentIndexChanged.connect(self._fill_folders)
        row.addWidget(self.depth_combo)
        row.addStretch(1)
        fl.addLayout(row)
        self.folders_table = self._make_table(["Size", "Level", "Folder"])
        fl.addWidget(self.folders_table)
        self.tabs.addTab(folders, "Biggest folders")

        # Big files
        big = QWidget()
        bl = QVBoxLayout(big)
        self.only_missing = QCheckBox("Only files with no copy found (video, VM disks, other data)")
        self.only_missing.toggled.connect(self._fill_big_files)
        bl.addWidget(self.only_missing)
        self.big_table = self._make_table(["Size", "Backup check", "Kind", "Modified", "File", "Found at"])
        bl.addWidget(self.big_table)
        self.tabs.addTab(big, "Big files")

        # Code
        self.dev_table = self._make_table(["Size", "Kind", "Folder"])
        self.tabs.addTab(self.dev_table, "Code folders")

        # Programs
        self.programs_table = self._make_table(["Size", "Program", "Publisher", "Version"])
        self.tabs.addTab(self.programs_table, "Programs")

        self._show_empty("No other computers yet.")

    @staticmethod
    def _make_table(headers: List[str]) -> QTableWidget:
        t = QTableWidget()
        t.setColumnCount(len(headers))
        t.setHorizontalHeaderLabels(headers)
        t.setEditTriggers(QAbstractItemView.EditTrigger.NoEditTriggers)
        t.setSelectionBehavior(QAbstractItemView.SelectionBehavior.SelectRows)
        t.setSortingEnabled(True)
        header = t.horizontalHeader()
        if header is not None:
            header.setStretchLastSection(True)
        return t

    # ── devices list ─────────────────────────────────────────────────────
    def set_devices(self, devices: List[Dict]):
        """Called by the Devices page with the registered remote computers."""
        previous = self.current_device_id()
        just_imported = self._pending_select is not None
        wanted = self._pending_select or previous
        self._pending_select = None
        self.device_combo.blockSignals(True)
        self.device_combo.clear()
        for dev in devices:
            self.device_combo.addItem(dev.get("device_name", "?"), dev.get("device_id"))
        index = self.device_combo.findData(wanted) if wanted else -1
        self.device_combo.setCurrentIndex(index if index >= 0 else (0 if devices else -1))
        self.device_combo.blockSignals(False)

        if not devices:
            self._data = None
            self._show_empty("No other computers yet.")
            return
        # Reload only when something changed: the page refreshes its device list
        # often, and each load runs the backup check against the large file index.
        busy = self._thread is not None
        if just_imported or self.current_device_id() != previous or (self._data is None and not busy):
            self.load_selected()

    def current_device_id(self) -> Optional[str]:
        return self.device_combo.currentData()

    def select_device(self, device_id: str):
        index = self.device_combo.findData(device_id)
        if index >= 0:
            self.device_combo.setCurrentIndex(index)

    def _on_combo_changed(self, _index: int):
        self.load_selected()

    def _show_empty(self, headline: str):
        self.summary_label.setText(
            f"<b>{headline}</b><br><br>"
            "To add the laptop: run <code>tools\\laptop_inventory.ps1</code> on it (read-only), "
            "then choose <b>Import inventory (.zip)…</b> and pick the zip it produces."
        )
        self.detail_label.setText("")
        self._clear_volumes()
        for table in (self.folders_table, self.big_table, self.dev_table, self.programs_table):
            table.setRowCount(0)

    # ── import ───────────────────────────────────────────────────────────
    def import_zip(self):
        start = str(Path.home() / "Downloads")
        path, _ = QFileDialog.getOpenFileName(self, "Choose an inventory zip", start, "Inventory zip (*.zip)")
        if path:
            self._do_import(path)

    def import_folder(self):
        start = str(Path.home() / "Downloads")
        path = QFileDialog.getExistingDirectory(self, "Choose an unzipped inventory folder", start)
        if path:
            self._do_import(path)

    def _do_import(self, source: str):
        try:
            device_id = self.store.import_inventory(source)
        except InventoryError as exc:
            QMessageBox.warning(self, "Import", str(exc))
            return
        except Exception as exc:
            QMessageBox.critical(self, "Import failed", str(exc))
            return
        self.status_label.setText("Imported. Nothing was changed on the other computer.")
        self._pending_select = device_id
        self.imported.emit(device_id)

    # ── loading ──────────────────────────────────────────────────────────
    def load_selected(self):
        device_id = self.current_device_id()
        if not device_id:
            return
        if self._thread is not None:
            try:
                if self._thread.isRunning():
                    self._reload_wanted = True
                    return
            except RuntimeError:
                self._thread = None
        self.status_label.setText("Reading the inventory and checking this PC's file index…")
        self._thread = QThread()
        self._worker = _LoadWorker(self.store, self.device_manager.db, device_id)
        self._worker.moveToThread(self._thread)
        self._thread.started.connect(self._worker.run)
        self._worker.finished.connect(self._on_loaded)
        self._worker.finished.connect(self._thread.quit)
        self._worker.finished.connect(self._worker.deleteLater)
        self._thread.finished.connect(self._cleanup_thread)
        self._thread.finished.connect(self._thread.deleteLater)
        self._thread.start()

    def _cleanup_thread(self):
        self._thread = None
        self._worker = None
        if self._reload_wanted:
            self._reload_wanted = False
            self.load_selected()

    def _on_loaded(self, payload: Dict):
        if payload.get("device_id") != self.current_device_id():
            return  # the user switched computers while this was loading
        if payload.get("error"):
            self._data = None
            self.status_label.setText("")
            self._show_empty("Could not read this inventory.")
            self.detail_label.setText(f"<span style='color:#c0392b'>{payload['error']}</span>")
            return
        self._data = payload["data"]
        self._rows = payload["rows"]
        self.status_label.setText("")
        self._render_overview()
        self._fill_folders()
        self._fill_big_files()
        self._fill_dev()
        self._fill_programs()

    # ── rendering ────────────────────────────────────────────────────────
    def _clear_volumes(self):
        while self.volumes_box.count():
            item = self.volumes_box.takeAt(0)
            widget = item.widget() if item is not None else None
            if widget is not None:
                widget.deleteLater()

    @staticmethod
    def _age_text(scanned: str) -> str:
        try:
            days = (datetime.now() - datetime.fromisoformat(scanned)).days
        except ValueError:
            return scanned or "unknown date"
        when = scanned.replace("T", " ")[:16]
        return f"{when} ({days} day{'s' if days != 1 else ''} ago)" if days > 0 else f"{when} (today)"

    def _render_overview(self):
        d = self._data
        if d is None:
            return
        ram = f"{d.ram_bytes / GIB:.1f} GiB RAM" if d.ram_bytes else ""
        self.summary_label.setText(
            f"<b>{d.hostname}</b> &nbsp; {d.model} &nbsp; {ram}<br>{d.os}<br>"
            f"Inventory taken: {self._age_text(d.scanned)} — a snapshot; it does not update by itself."
        )

        self._clear_volumes()
        for vol in d.volumes:
            size = int(vol.get("size_bytes") or 0)
            free = int(vol.get("free_bytes") or 0)
            used_pct = int(round(100 * (size - free) / size)) if size else 0
            label = QLabel(
                f"{vol.get('letter', '?')} {vol.get('label', '')}: "
                f"<b>{human_bytes(free, 1)} free</b> of {human_bytes(size, 1)} ({used_pct}% used)"
            )
            label.setTextFormat(Qt.TextFormat.RichText)
            bar = QProgressBar()
            bar.setRange(0, 100)
            bar.setValue(used_pct)
            bar.setFormat(f"{used_pct}% used")
            self.volumes_box.addWidget(label)
            self.volumes_box.addWidget(bar)

        lines = []
        lines.append(
            f"Scanned {d.files:,} files, {human_bytes(d.bytes_counted, 1)}; videos {human_bytes(d.video_bytes, 1)} "
            f"in {d.video_files:,} files. {d.links_skipped:,} cloud/linked items were not counted "
            f"(OneDrive online-only files take no space); {d.errors:,} folders could not be read."
        )
        summary = uncovered_summary(self._rows)
        if summary["checked"]:
            if summary["files"]:
                lines.append(
                    f"<b style='color:#d9822b'>Backup check:</b> {summary['files']} of {summary['checked']} big "
                    f"video / VM / data files ({human_bytes(summary['bytes'], 1)}) have no copy on any drive this PC's "
                    "index covers. Treat those as the only copy until you have checked. See the Big files tab."
                )
            else:
                lines.append(f"Backup check: all {summary['checked']} big video / VM / data files have a copy on this PC.")
            lines.append(
                "<i>The check matches by file name and size against Aegis's file index, so it only knows about drives "
                "Aegis has scanned (drives not yet scanned, such as a new backup drive, count as 'no copy').</i>"
            )
        if d.dev_groups:
            parts = ", ".join(f"{g['kind']} {g['count']} folders {human_bytes(g['bytes'], 1)}" for g in d.dev_groups)
            lines.append(f"Code and developer folders: {parts}.")
        if d.ext_top:
            parts = ", ".join(f"{e['ext']} {human_bytes(e['bytes'], 1)}" for e in d.ext_top[:8])
            lines.append(f"Largest file types: {parts}.")
        self.detail_label.setText("<br><br>".join(lines))

    def _fill_folders(self):
        d = self._data
        t = self.folders_table
        t.setSortingEnabled(False)
        t.setRowCount(0)
        if d is not None:
            limit = self.depth_combo.currentData() or 3
            rows = [r for r in d.folders if 1 <= r["depth"] <= limit][:1500]
            t.setRowCount(len(rows))
            for i, r in enumerate(rows):
                size_item = _NumItem(human_bytes(r["gib"] * GIB, 1))
                size_item.setData(Qt.ItemDataRole.UserRole, r["gib"])
                level_item = _NumItem(str(r["depth"]))
                level_item.setData(Qt.ItemDataRole.UserRole, r["depth"])
                t.setItem(i, 0, size_item)
                t.setItem(i, 1, level_item)
                t.setItem(i, 2, QTableWidgetItem(r["path"]))
        t.setSortingEnabled(True)
        t.sortItems(0, Qt.SortOrder.DescendingOrder)
        t.resizeColumnsToContents()

    def _fill_big_files(self):
        t = self.big_table
        t.setSortingEnabled(False)
        t.setRowCount(0)
        rows = self._rows
        if self.only_missing.isChecked():
            rows = [r for r in rows if r["status"] == "not_found" and r["kind"] in USER_DATA_KINDS]
        rows = rows[:3000]
        t.setRowCount(len(rows))
        for i, r in enumerate(rows):
            size_item = _NumItem(human_bytes(r["bytes"], 2))
            size_item.setData(Qt.ItemDataRole.UserRole, r["bytes"])
            status = QTableWidgetItem(_status_text(r))
            if r["status"] == "not_found" and r["kind"] in USER_DATA_KINDS:
                status.setForeground(_WARN)
            t.setItem(i, 0, size_item)
            t.setItem(i, 1, status)
            t.setItem(i, 2, QTableWidgetItem(r["kind"]))
            t.setItem(i, 3, QTableWidgetItem(r["modified"]))
            t.setItem(i, 4, QTableWidgetItem(r["path"]))
            t.setItem(i, 5, QTableWidgetItem(r["found_at"]))
        t.setSortingEnabled(True)
        t.sortItems(0, Qt.SortOrder.DescendingOrder)
        t.resizeColumnsToContents()

    def _fill_dev(self):
        d = self._data
        t = self.dev_table
        t.setSortingEnabled(False)
        t.setRowCount(0)
        if d is not None:
            rows = d.dev_folders[:2000]
            t.setRowCount(len(rows))
            for i, r in enumerate(rows):
                size_item = _NumItem(human_bytes(r["gib"] * GIB, 2))
                size_item.setData(Qt.ItemDataRole.UserRole, r["gib"])
                t.setItem(i, 0, size_item)
                t.setItem(i, 1, QTableWidgetItem(r["kind"]))
                t.setItem(i, 2, QTableWidgetItem(r["path"]))
        t.setSortingEnabled(True)
        t.sortItems(0, Qt.SortOrder.DescendingOrder)
        t.resizeColumnsToContents()

    def _fill_programs(self):
        d = self._data
        t = self.programs_table
        t.setSortingEnabled(False)
        t.setRowCount(0)
        if d is not None:
            rows = d.programs
            t.setRowCount(len(rows))
            for i, r in enumerate(rows):
                size_item = _NumItem(f"{r['size_mb']:,} MB" if r["size_mb"] else "")
                size_item.setData(Qt.ItemDataRole.UserRole, r["size_mb"])
                t.setItem(i, 0, size_item)
                t.setItem(i, 1, QTableWidgetItem(r["name"]))
                t.setItem(i, 2, QTableWidgetItem(r["publisher"]))
                t.setItem(i, 3, QTableWidgetItem(r["version"]))
        t.setSortingEnabled(True)
        t.sortItems(0, Qt.SortOrder.DescendingOrder)
        t.resizeColumnsToContents()

    # ── teardown ─────────────────────────────────────────────────────────
    def shutdown(self):
        stop_thread(self._thread, self._worker)
