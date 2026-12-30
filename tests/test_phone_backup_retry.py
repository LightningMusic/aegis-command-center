"""
Tests for the file-retry change in core/phone_backup_manager.py.

Run from the repo root:   .venv\\Scripts\\python.exe -m unittest tests.test_phone_backup_retry -v

The bug: a file that failed on its own ("FILE_ERR ... will retry next attempt")
was never retried, because backup_phone_until_complete() only went round again
when the whole phone stalled or dropped. The run ended "Backup complete" with
the file still missing. These tests drive the real loop and the real
backup_phone() against a fake phone: only the MTP copy step is stubbed, and
everything is written to a scratch folder. No phone, no PowerShell, and the
real backup folders are never touched.
"""

from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
if str(REPO) not in sys.path:
    sys.path.insert(0, str(REPO))

import core.phone_backup_manager as pbm  # noqa: E402
from core.phone_backup_manager import PhoneBackupManager, PhoneDevice  # noqa: E402


def _copy_result(copied=0, failed=(), stalled=False, connection_failed=False):
    """What _copy_mtp() hands back, reduced to the fields the loop reads."""
    return {
        "copied": copied, "copied_locally": 0, "copied_empty": 0,
        "skipped": 0, "skipped_manifest": 0, "skipped_elsewhere": 0,
        "skipped_excluded": 0, "refetch_missing": 0, "skipped_partial": 0,
        "errors": [f"{k}: didn't complete this pass, will retry next attempt" for k in failed],
        "failed_keys": list(failed),
        "stalled": stalled,
        "connection_failed": connection_failed,
        "folder_sigs": {},
        "empty_source_keys": [],
    }


class ScriptedManager(PhoneBackupManager):
    """A manager whose phone answers from a script, one entry per pass."""

    FILE_RETRY_PAUSE_SECONDS = 0

    def __init__(self, backup_root, script):
        super().__init__(backup_root)
        self.script = list(script)
        self.passes = 0

    def _copy_mtp(self, **kwargs):
        self.passes += 1
        # Past the end of the script the phone keeps giving the last answer.
        index = min(self.passes, len(self.script)) - 1
        return dict(self.script[index])

    def _check_for_threats(self, *args, **kwargs):
        return {"checked": False, "reason": "test", "new": [], "present": [],
                "summary": "", "realtime_protection": None}

    def _reacquire_device(self, device):
        return device


class FileRetryTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name)
        self.device = PhoneDevice(name="Test Phone", access_type="mtp", shell_path="::test")
        self.messages = []

    def _run(self, script, **kwargs):
        mgr = ScriptedManager(self.root, script)
        result = mgr.backup_phone_until_complete(
            self.device,
            progress_callback=lambda pct, msg: self.messages.append((pct, msg)),
            **kwargs,
        )
        return mgr, result

    # -- the bug ---------------------------------------------------------

    def test_failed_file_is_retried_and_run_ends_complete(self):
        mgr, result = self._run([
            _copy_result(copied=5, failed=["Pictures\\a.jpg"]),
            _copy_result(copied=1),
        ])
        self.assertEqual(mgr.passes, 2, "the leftover file must get a second pass")
        self.assertEqual(result["files_not_copied"], [])
        self.assertEqual(result["file_retry_passes"], 1)
        self.assertEqual(result["run_totals"]["copied"], 6, "totals cover both passes")
        self.assertFalse(
            [e for e in result["errors"] if "still would not copy" in e],
            "a file that landed on the retry is not an error",
        )

    def test_complete_is_announced_only_once_nothing_is_left_behind(self):
        _, result = self._run([
            _copy_result(copied=5, failed=["Pictures\\a.jpg"]),
            _copy_result(copied=1),
        ])
        complete = [i for i, (pct, msg) in enumerate(self.messages) if msg == "Backup complete."]
        left = [i for i, (_, msg) in enumerate(self.messages) if "didn't copy" in msg]
        self.assertEqual(len(complete), 1, self.messages)
        self.assertTrue(left, "the failing pass should say files were left behind")
        self.assertLess(left[0], complete[0], "the retry comes before 'Backup complete.'")

    def test_failed_file_that_keeps_failing_is_reported_not_called_complete(self):
        mgr, result = self._run([_copy_result(copied=0, failed=["Movies\\b.mp4"])])
        self.assertEqual(mgr.passes, 1 + pbm.MAX_FILE_RETRY_PASSES)
        self.assertEqual(result["files_not_copied"], ["Movies\\b.mp4"])
        self.assertIn("still would not copy", result["errors"][0])
        self.assertIn(f"{pbm.MAX_FILE_RETRY_PASSES} extra pass", result["errors"][0])
        self.assertFalse(
            [m for _, m in self.messages if m == "Backup complete."],
            "never announce 'Backup complete.' with a file still missing",
        )

    # -- the loop stays bounded and well-behaved -------------------------

    def test_clean_pass_is_not_repeated(self):
        mgr, result = self._run([_copy_result(copied=3)])
        self.assertEqual(mgr.passes, 1)
        self.assertEqual(result["file_retry_passes"], 0)
        self.assertEqual(result["files_not_copied"], [])

    def test_stop_request_prevents_the_extra_pass(self):
        # should_stop is read after the first pass, so flip it from the
        # progress callback the first time a pass reports leftovers.
        stop = {"now": False}

        def progress(pct, msg):
            self.messages.append((pct, msg))
            if "didn't copy" in msg:
                stop["now"] = True

        mgr = ScriptedManager(self.root, [_copy_result(copied=0, failed=["x.bin"])])
        result = mgr.backup_phone_until_complete(
            self.device, progress_callback=progress, should_stop=lambda: stop["now"],
        )
        self.assertEqual(mgr.passes, 1)
        self.assertEqual(result["files_not_copied"], ["x.bin"])

    def test_no_extra_pass_once_the_time_budget_is_spent(self):
        mgr, result = self._run(
            [_copy_result(copied=0, failed=["x.bin"])], max_total_seconds=-1,
        )
        self.assertEqual(mgr.passes, 1)
        self.assertEqual(result["files_not_copied"], ["x.bin"])

    def test_a_dropped_phone_still_takes_the_old_retry_path(self):
        mgr, result = self._run([
            _copy_result(copied=4, stalled=True),
            _copy_result(copied=2),
        ])
        self.assertEqual(mgr.passes, 2)
        self.assertEqual(result["interruption_count"], 1)
        self.assertEqual(result["file_retry_passes"], 0, "a stall is not a file retry")

    # -- bookkeeping -----------------------------------------------------

    def test_each_failed_pass_is_recorded_against_the_file(self):
        mgr, _ = self._run([_copy_result(copied=0, failed=["Movies\\b.mp4"])])
        manifest = mgr._load_manifest(mgr._device_dir(self.device), self.device.display_name)
        entry = manifest["files"]["Movies\\b.mp4"]
        self.assertEqual(entry["status"], "failed")
        self.assertEqual(entry["fail_count"], 1 + pbm.MAX_FILE_RETRY_PASSES)


if __name__ == "__main__":
    unittest.main()
