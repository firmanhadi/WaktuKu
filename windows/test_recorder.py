"""Run with: python -m unittest. Git has to be installed. The Windows tests are skipped on other systems."""

import base64
import json
import os
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

import waktuku_recorder as w

EDITOR = w.Activity("editor.exe", "Editor", "a.txt")
BROWSER = w.Activity("browser.exe", "Browser", "News")
T0 = 1_800_000_000.0
PASSPHRASE = "correct horse battery"


class RecorderTests(unittest.TestCase):
    def setUp(self):
        self.store = w.Store(":memory:")
        self.recorder = w.Recorder(self.store)

    def tearDown(self):
        self.store.close()

    def seconds(self):
        return dict(self.store.db.execute("SELECT app_id, SUM(ended_at - started_at) FROM segment GROUP BY 1"))

    def test_switching_apps_splits_time(self):
        for offset, activity in [(0, EDITOR), (10, EDITOR), (15, BROWSER), (20, BROWSER)]:
            self.recorder.active(activity, T0 + offset)
        self.assertEqual(self.seconds(), {"editor.exe": 15, "browser.exe": 5})

    def test_long_gap_and_clock_change_are_not_counted(self):
        for offset in (0, 10, 1000, 1010, 500, 505):
            self.recorder.active(EDITOR, T0 + offset)
        self.assertEqual(self.seconds(), {"editor.exe": 25})

    def test_idle_time_is_taken_back(self):
        for offset in range(0, 301, 10):
            self.recorder.active(EDITOR if offset < 100 else BROWSER, T0 + offset)
        self.recorder.away(T0 + 50, T0 + 310)
        self.recorder.away(T0 + 50, T0 + 320)
        self.recorder.active(EDITOR, T0 + 330)
        self.recorder.active(EDITOR, T0 + 335)
        self.assertEqual(self.seconds(), {"editor.exe": 55})

    def test_no_segment_is_longer_than_a_day(self):
        for offset in range(0, 2 * w.DAY + 1, 20):
            self.recorder.active(EDITOR, T0 + offset)
        longest, total = self.store.db.execute(
            "SELECT MAX(ended_at - started_at), SUM(ended_at - started_at) FROM segment"
        ).fetchone()
        self.assertLessEqual(longest, w.DAY)
        self.assertEqual(total, 2 * w.DAY)


class AppTests(unittest.TestCase):
    class Sampler:
        idle, now = 0, EDITOR

        def idle_seconds(self):
            return self.idle

        def activity(self):
            return self.now

    def test_pause_idle_and_lock_screen(self):
        with tempfile.TemporaryDirectory() as folder:
            sampler = self.Sampler()
            app = w.App(Path(folder), sampler)
            store = w.Store(":memory:")
            recorder = w.Recorder(store)

            def sample(*offsets):
                for offset in offsets:
                    app.sample(recorder, T0 + offset)

            sample(0, 5, 10)
            app.paused = True
            sample(15, 20)
            app.paused = False
            sample(25, 30)
            sampler.now, sampler.idle = None, 2  # Locked two seconds before.
            sample(35, 40)
            total = store.db.execute("SELECT SUM(ended_at - started_at) FROM segment").fetchone()[0]
            self.assertEqual(total, 15 + 5)
            store.close()


class FormatTests(unittest.TestCase):
    def test_reads_what_the_mac_app_reads(self):
        # The same sample is in SyncTests.swift.
        key = w.derive_key("kopi susu é", b"0123456789abcdef", 1000)
        path = "devices/PC/2027-01-15"
        self.assertEqual(w.decode(key, base64.b64decode(SAMPLE), path), [
            {"s": 1800000000.25, "e": 1800000060.5, "b": "chrome.exe", "a": "Google Chrome", "t": "Ujian — é", "k": 0}
        ])
        self.assertEqual(w.derive_key("kopi susu e\u0301", b"0123456789abcdef", 1000), key)
        with self.assertRaises(w.RecorderError):
            w.decode(key, base64.b64decode(SAMPLE), "devices/PC/2027-01-16")

    def test_days(self):
        self.assertEqual(w.day_name(20833), "2027-01-15")
        self.assertEqual(w.day_number("2027-01-15"), 20833)
        self.assertIsNone(w.day_number("info"))

    def test_repository_names(self):
        self.assertEqual(w.github_url(" me/my.data "), "https://me@github.com/me/my.data.git")
        for name in ("me", "me/a/b", "https://github.com/me/a", "me/a b", "--x/a"):
            with self.assertRaises(w.RecorderError):
                w.github_url(name)


SAMPLE = (
    "AtkNQxwX8rVERFwi9nEvw3TemgtTD7FE5yYLnxQ19WjCLOl8clusPjmpO1eJZxbFH134WX80RgwLT2xj2OlwXgtKlF2HpBDvJeH9"
    "DvIqwFWZAxFUJMah7U4xqJ1DocjLcnUgJEcg/kzJA/v1"
)


class SyncTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(ignore_cleanup_errors=True)
        self.folder = Path(self.temporary.name)
        self.syncs = []
        self.remote = str(self.folder / "remote.git")
        self.git("init", "-q", "--bare", "-b", "main", self.remote)
        self.git("-C", self.remote, "config", "uploadpack.allowFilter", "true")

    def tearDown(self):
        for sync in self.syncs:
            sync.store.close()
        self.temporary.cleanup()

    def git(self, *arguments):
        return subprocess.run(["git", *arguments], check=True, capture_output=True).stdout

    def fill_remote(self):
        """What WaktuKu on the Mac creates."""
        salt = os.urandom(16)
        self.key = w.derive_key(PASSPHRASE, salt, 600_000)
        mac = self.folder / "mac"
        (mac / "devices/MAC").mkdir(parents=True)
        (mac / "devices/MAC/2027-01-15").write_bytes(b"from the Mac")
        (mac / w.HEADER_FILE).write_text(json.dumps({
            "version": 1, "iterations": 600_000, "salt": base64.b64encode(salt).decode(),
            "check": base64.b64encode(w.seal(self.key, b"WaktuKu", w.HEADER_FILE)).decode(),
        }))
        self.git("init", "-q", "-b", "main", str(mac))
        self.git("-C", str(mac), "add", "-A")
        self.git("-C", str(mac), "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "x")
        self.git("-C", str(mac), "push", "-q", self.remote, "main")

    def computer(self, name):
        folder = self.folder / name
        folder.mkdir()
        self.syncs.append(w.Sync(folder))
        return self.syncs[-1]

    def files(self):
        return self.git("-C", self.remote, "ls-tree", "-r", "--name-only", "main").decode().split()

    def content(self, sync, name):
        path = f"devices/{sync.device}/{name}"
        return w.decode(self.key, self.git("-C", self.remote, "show", f"main:{path}"), path)

    def commits(self):
        return int(self.git("-C", self.remote, "rev-list", "--count", "main"))

    def test_sync_adds_only_this_computers_folder(self):
        self.fill_remote()
        pc, other = self.computer("pc"), self.computer("other")
        pc.set_up(self.remote, PASSPHRASE)
        pc.store.insert(EDITOR, T0, T0 + 60)
        pc.sync(now=T0 + 100)
        self.assertEqual(self.content(pc, "2027-01-15"), [
            {"s": T0, "e": T0 + 60, "b": "editor.exe", "a": "Editor", "t": "a.txt", "k": 0}
        ])
        self.assertEqual(set(self.content(pc, "info")), {"name"})
        self.assertEqual(self.git("-C", self.remote, "show", "main:devices/MAC/2027-01-15"), b"from the Mac")
        # Other devices' data does not end up on this computer.
        self.assertFalse((pc.folder / "github-sync/devices/MAC").exists())

        commits = self.commits()
        pc.sync(now=T0 + 200)
        self.assertEqual(self.commits(), commits)

        other.set_up(self.remote, PASSPHRASE)
        other.store.insert(BROWSER, T0, T0 + 5)
        other.sync(now=T0 + 100)
        pc.store.insert(BROWSER, T0 + 3 * w.DAY, T0 + 3 * w.DAY + 5)
        pc.sync(now=T0 + 3 * w.DAY + 10)
        self.assertEqual(len(self.files()), 2 + 3 + 2)

    def test_push_that_comes_second_is_repeated(self):
        self.fill_remote()
        pc, other = self.computer("pc"), self.computer("other")
        for sync in (pc, other):
            sync.set_up(self.remote, PASSPHRASE)
            sync.store.insert(EDITOR, T0, T0 + 60)
        export, calls = pc.export, []

        def export_late(repository, key):
            export(repository, key)
            if not calls:
                other.sync(now=T0 + 100)
            calls.append(1)

        pc.export = export_late
        pc.sync(now=T0 + 100)
        self.assertEqual(len(calls), 2)
        self.assertEqual(len(self.files()), 2 + 2 + 2)

    def test_wrong_passphrase_and_wrong_repository(self):
        pc = self.computer("pc")
        with self.assertRaisesRegex(w.RecorderError, "empty"):
            pc.set_up(self.remote, PASSPHRASE)
        self.fill_remote()
        with self.assertRaisesRegex(w.RecorderError, "passphrase"):
            pc.set_up(self.remote, "something else")
        self.assertFalse(w.Sync.is_set_up(pc.folder))
        with self.assertRaisesRegex(w.RecorderError, "not set up"):
            pc.sync()


@unittest.skipUnless(sys.platform == "win32", "needs Windows")
class WindowsTests(unittest.TestCase):
    def test_sampler(self):
        sampler = w.WindowsSampler()
        self.assertGreaterEqual(sampler.idle_seconds(), 0)
        activity = sampler.activity()
        self.assertTrue(activity is None or activity.app_id)
        self.assertEqual(Path(sampler.path_of(os.getpid())).suffix.lower(), ".exe")
        explorer = os.path.join(os.environ["WINDIR"], "explorer.exe")
        self.assertTrue(sampler.description(explorer))

    def test_whole_app_starts_records_and_quits(self):
        with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as folder:
            app = w.App(Path(folder), AppTests.Sampler())
            threading.Timer(2.5 * w.POLL_SECONDS, app.quit).start()
            with self.assertNoLogs(w.log):
                app.run()
            store = w.Store(Path(folder) / "recorder.db")
            seconds = store.db.execute("SELECT SUM(ended_at - started_at) FROM segment").fetchone()[0]
            store.close()
            self.assertGreater(seconds, w.POLL_SECONDS)

    def test_startup_entry(self):
        import winreg

        def entry():
            with winreg.OpenKey(winreg.HKEY_CURRENT_USER, r"Software\Microsoft\Windows\CurrentVersion\Run") as key:
                return winreg.QueryValueEx(key, "WaktuKu")[0]

        try:
            before = entry()
        except FileNotFoundError:
            before = None
        if before:
            self.skipTest("WaktuKu already starts with this computer")
        w.set_startup(True)
        python = entry().split('"')[1]
        w.set_startup(False)
        self.assertTrue(os.path.exists(python), python)
        with self.assertRaises(FileNotFoundError):
            entry()

    def test_single_instance(self):
        self.assertTrue(w.is_only_instance())
        self.assertFalse(w.is_only_instance())


if __name__ == "__main__":
    unittest.main()
