"""WaktuKu for Windows: records the active app and window title, and shows where your time went.

Usage:
    python waktuku_recorder.py                starts it and opens the dashboard
    python waktuku_recorder.py run            starts it without opening the dashboard
    python waktuku_recorder.py startup on|off

To combine this computer with WaktuKu on a Mac (optional):
    python waktuku_recorder.py setup owner/WaktuKu-data
    python waktuku_recorder.py sync

See README.md in this folder.
"""

import base64
import ctypes
import getpass
import hashlib
import json
import logging
import logging.handlers
import os
import platform
import re
import sqlite3
import subprocess
import sys
import threading
import time
import unicodedata
import uuid
import webbrowser
import zlib
from datetime import datetime, timezone
from pathlib import Path
from typing import NamedTuple, Optional

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

from dashboard import Dashboard

POLL_SECONDS = 5
IDLE_SECONDS = 5 * 60
SYNC_SECONDS = 30 * 60
RETRY_SECONDS = 5 * 60
DAY = 86400
# Longer silences between two samples (sleep, a hung computer) are not counted.
MAX_GAP = 20
URL_FILE = "dashboard-url"
HEADER_FILE = "waktuku.json"

log = logging.getLogger("waktuku")


class RecorderError(Exception):
    """A problem to show to the user as it is."""


class Activity(NamedTuple):
    app_id: str
    app_name: str
    title: str


def data_folder() -> Path:
    if folder := os.environ.get("WAKTUKU_DIR"):
        return Path(folder)
    return Path(os.environ.get("LOCALAPPDATA") or Path.home()) / "WaktuKu"


# Storage


class Store:
    """Use from one thread. Several stores can have the same file open."""

    def __init__(self, path):
        self.db = sqlite3.connect(path, timeout=10, isolation_level=None)
        self.db.execute("PRAGMA journal_mode = WAL")
        self.db.execute(
            """
            CREATE TABLE IF NOT EXISTS segment (
                id INTEGER PRIMARY KEY, started_at REAL NOT NULL, ended_at REAL NOT NULL,
                app_id TEXT NOT NULL, app_name TEXT NOT NULL, title TEXT NOT NULL
            )
            """
        )
        self.db.execute("CREATE INDEX IF NOT EXISTS segment_started_at ON segment (started_at)")
        self.db.execute("CREATE TABLE IF NOT EXISTS setting (key TEXT PRIMARY KEY, value TEXT NOT NULL)")

    def close(self):
        self.db.close()

    def get(self, key: str) -> Optional[str]:
        row = self.db.execute("SELECT value FROM setting WHERE key = ?", (key,)).fetchone()
        return row[0] if row else None

    def set(self, key: str, value):
        self.db.execute("INSERT OR REPLACE INTO setting (key, value) VALUES (?, ?)", (key, str(value)))

    def device_id(self) -> str:
        self.db.execute("INSERT OR IGNORE INTO setting (key, value) VALUES ('device_id', ?)", (str(uuid.uuid4()).upper(),))
        return self.get("device_id")

    def insert(self, activity: Activity, start: float, end: float) -> int:
        return self.db.execute(
            "INSERT INTO segment (started_at, ended_at, app_id, app_name, title) VALUES (?, ?, ?, ?, ?)",
            (start, end, *activity),
        ).lastrowid

    def extend(self, segment: int, end: float):
        self.db.execute("UPDATE segment SET ended_at = ? WHERE id = ?", (end, segment))

    def discard(self, start: float, end: float):
        """Removes time that turned out to be idle."""
        self.db.execute("DELETE FROM segment WHERE started_at >= ? AND ended_at <= ?", (start, end))
        self.db.execute(
            "UPDATE segment SET ended_at = ? WHERE started_at < ? AND ended_at > ? AND ended_at <= ?",
            (start, start, start, end),
        )

    def first_start(self) -> Optional[float]:
        return self.db.execute("SELECT MIN(started_at) FROM segment").fetchone()[0]

    def rows(self, start: float, end: float):
        """Everything that overlaps the given time, oldest first. No segment is longer than a day."""
        return self.db.execute(
            """
            SELECT started_at, ended_at, app_id, app_name, title FROM segment
            WHERE started_at > ? AND started_at < ? AND ended_at > ? AND ended_at > started_at ORDER BY started_at
            """,
            (start - DAY - MAX_GAP, end, start),
        )

    def projects(self) -> list:
        return json.loads(self.get("projects") or "[]")

    def save_projects(self, projects: list):
        self.set("projects", json.dumps(projects))

    def days(self, first: int) -> set:
        rows = self.db.execute(
            "SELECT DISTINCT CAST(started_at / 86400 AS INTEGER) FROM segment WHERE started_at >= ?", (first * DAY,)
        )
        return {row[0] for row in rows}

    def segments(self, day: int) -> list:
        """In the form in which WaktuKu syncs them."""
        rows = self.db.execute(
            """
            SELECT started_at, ended_at, app_id, app_name, title FROM segment
            WHERE started_at >= ? AND started_at < ? AND ended_at > started_at ORDER BY started_at, id
            """,
            (day * DAY, (day + 1) * DAY),
        )
        return [{"s": s, "e": e, "b": app_id, "a": name, "t": title, "k": 0} for s, e, app_id, name, title in rows]


class Recorder:
    """Turns regular samples into stored segments, by the same rules as WaktuKu on the Mac."""

    def __init__(self, store: Store):
        self.store = store
        self.open = None  # (id, activity, start, end)
        self.is_away = False

    def active(self, activity: Activity, now: float):
        self.is_away = False
        if self.open and 0 <= now - self.open[3] <= MAX_GAP:
            segment, current, start, _ = self.open
            self.store.extend(segment, now)
            self.open = (segment, current, start, now)
            if current == activity and now - start + MAX_GAP <= DAY:
                return
        self.open = (self.store.insert(activity, now, now), activity, now, now)

    def away(self, since: float, now: float):
        self.open = None
        if not self.is_away:
            self.store.discard(since, now)
            self.is_away = True

    def interrupt(self, now: float):
        if self.open and 0 <= now - self.open[3] <= MAX_GAP:
            self.store.extend(self.open[0], now)
        self.open = None


# Sync


def derive_key(passphrase: str, salt: bytes, iterations: int) -> bytes:
    # The same accented letter can be typed in different ways.
    password = unicodedata.normalize("NFC", passphrase).encode()
    return hashlib.pbkdf2_hmac("sha256", password, salt, iterations, 32)


def seal(key: bytes, data: bytes, path: str) -> bytes:
    nonce = os.urandom(12)
    return nonce + AESGCM(key).encrypt(nonce, data, path.encode())


def unseal(key: bytes, data: bytes, path: str) -> bytes:
    try:
        return AESGCM(key).decrypt(data[:12], data[12:], path.encode())
    except (InvalidTag, ValueError):
        raise RecorderError(f"Could not decrypt {path}.") from None


def encode(key: bytes, value, path: str) -> bytes:
    # Compressed without a zlib header, as macOS does it.
    compressor = zlib.compressobj(wbits=-15)
    text = json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode()
    return seal(key, compressor.compress(text) + compressor.flush(), path)


def decode(key: bytes, data: bytes, path: str):
    return json.loads(zlib.decompress(unseal(key, data, path), wbits=-15))


def day_name(day: int) -> str:
    return datetime.fromtimestamp(day * DAY, timezone.utc).strftime("%Y-%m-%d")


def day_number(name: str) -> Optional[int]:
    try:
        return int(datetime.strptime(name, "%Y-%m-%d").replace(tzinfo=timezone.utc).timestamp()) // DAY
    except ValueError:
        return None


class Repository:
    """A working copy with only this computer's folder. It can be deleted at any time."""

    def __init__(self, folder: Path, url: str, device: str, interactive: bool = False):
        self.folder = folder
        self.url = url
        self.device = device
        self.interactive = interactive

    def git(self, *arguments: str) -> str:
        settings = [
            "user.name=WaktuKu", "user.email=waktuku@localhost", "commit.gpgsign=false", f"core.hooksPath={os.devnull}",
            "core.autocrlf=false", "http.lowSpeedLimit=1000", "http.lowSpeedTime=30",
            "gc.autoDetach=false", "maintenance.autoDetach=false",
        ]
        options = [part for setting in settings for part in ("-c", setting)]
        environment = {**os.environ, "GIT_TERMINAL_PROMPT": "0", "LC_ALL": "C"}
        if not self.interactive:
            # Fail in the background instead of opening a sign-in window.
            environment["GCM_INTERACTIVE"] = "never"
        try:
            result = subprocess.run(
                ["git", "-C", str(self.folder), *options, *arguments],
                env=environment, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                # Without this, a console window flashes up each time.
                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
            )
        except FileNotFoundError:
            raise RecorderError("Git is not installed. Get it from https://git-scm.com.") from None
        output = result.stdout.decode(errors="replace").strip()
        if result.returncode != 0:
            raise RecorderError(output or f"git {arguments[0]} failed ({result.returncode}).")
        return output

    def prepare(self):
        self.folder.mkdir(parents=True, exist_ok=True)
        if not (self.folder / ".git").exists():
            self.git("init", "-q", "-b", "main")
            self.git("remote", "add", "origin", self.url)
            self.git("sparse-checkout", "set", "--cone", f"devices/{self.device}")
        self.git("remote", "set-url", "origin", self.url)

    def check_out(self) -> bool:
        """Makes the folder equal to the remote. False if the remote is empty."""
        if "refs/heads/main" not in self.git("ls-remote", "--heads", "origin", "main"):
            return False
        # Leaves out the contents of the other devices' files.
        self.git("fetch", "-q", "--depth", "1", "--filter=blob:none", "origin", "main")
        self.git("reset", "-q", "--hard", "FETCH_HEAD")
        self.git("clean", "-q", "-fd")
        return True

    def commit(self) -> bool:
        self.git("add", "-A")
        if not self.git("status", "--porcelain"):
            return False
        self.git("commit", "-q", "-m", "Sync")
        return True

    def push(self) -> bool:
        """False if another device pushed first."""
        try:
            self.git("push", "-q", "origin", "HEAD:refs/heads/main")
            return True
        except RecorderError as error:
            if "[rejected]" in str(error) or "[remote rejected]" in str(error):
                return False
            raise


def github_url(name: str) -> str:
    match = re.fullmatch(r"([A-Za-z0-9][A-Za-z0-9-]*)/([A-Za-z0-9._-]+)", name.strip())
    if not match:
        raise RecorderError("Enter the repository as owner/name.")
    # The user name makes git sign in with the right account when there are several.
    return f"https://{match[1]}@github.com/{match[1]}/{match[2]}.git"


class Sync:
    """Writes only in devices/<id>, so it never changes a file of another device."""

    def __init__(self, folder: Path, interactive: bool = False):
        self.folder = folder
        self.store = Store(folder / "recorder.db")
        self.device = self.store.device_id()
        self.interactive = interactive

    @staticmethod
    def is_set_up(folder: Path) -> bool:
        return (folder / "sync.key").exists()

    def repository(self) -> Repository:
        url = self.store.get("remote")
        if not url:
            raise RecorderError("Sync is not set up yet. Run: python waktuku_recorder.py setup owner/name")
        repository = Repository(self.folder / "github-sync", url, self.device, self.interactive)
        repository.prepare()
        return repository

    def header(self, repository: Repository) -> dict:
        try:
            header = json.loads((repository.folder / HEADER_FILE).read_bytes())
            values = {name: base64.b64decode(header[name]) for name in ("salt", "check")}
            if header["version"] != 1 or not 600_000 <= header["iterations"] <= 10_000_000:
                raise ValueError
            return {**values, "iterations": header["iterations"]}
        except (OSError, ValueError, KeyError, TypeError):
            raise RecorderError("This is not a WaktuKu data repository.") from None

    def set_up(self, url: str, passphrase: str):
        self.store.set("remote", url)
        repository = self.repository()
        if not repository.check_out():
            raise RecorderError("This repository is empty. Set up sync in WaktuKu on your Mac first.")
        header = self.header(repository)
        key = derive_key(passphrase, header["salt"], header["iterations"])
        try:
            unseal(key, header["check"], HEADER_FILE)
        except RecorderError:
            raise RecorderError("That passphrase does not match the data in this repository.") from None
        self.store.db.execute("DELETE FROM setting WHERE key = 'exported_through'")
        write_private(self.folder / "sync.key", key)

    def sync(self, now: Optional[float] = None):
        now = time.time() if now is None else now
        if not self.is_set_up(self.folder):
            raise RecorderError("Sync is not set up yet. Run: python waktuku_recorder.py setup owner/name")
        key = (self.folder / "sync.key").read_bytes()
        repository = self.repository()
        for _ in range(3):
            if not repository.check_out():
                raise RecorderError("The data repository is empty.")
            try:
                unseal(key, self.header(repository)["check"], HEADER_FILE)
            except RecorderError:
                raise RecorderError("The data in the repository has changed. Run setup again.") from None
            self.export(repository, key)
            if not repository.commit() or repository.push():
                self.store.set("exported_through", now)
                return
        raise RecorderError("Other devices kept updating the repository. Try again.")

    def export(self, repository: Repository, key: bytes):
        self.write(repository, key, "info", {"name": platform.node() or "Windows"})
        # Only the last segment can still change. Two days leave room for a long one.
        first = int(max(0, float(self.store.get("exported_through") or 0) - 2 * DAY)) // DAY
        numbers = {day_number(path.name) for path in (repository.folder / "devices" / self.device).iterdir()}
        written = {day for day in numbers if day is not None and day >= first}
        for day in sorted(self.store.days(first) | written):
            self.write(repository, key, day_name(day), self.store.segments(day))

    def write(self, repository: Repository, key: bytes, name: str, value):
        """Leaves the file alone if its content is the same, because encrypting again would change it."""
        path = f"devices/{self.device}/{name}"
        file = repository.folder / path
        if file.exists() and decode(key, file.read_bytes(), path) == value:
            return
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_bytes(encode(key, value, path))


# Windows


class WindowsSampler:
    """Asks Windows what the user is doing right now."""

    # In front while the screen is locked.
    LOCK_SCREEN = {"lockapp.exe", "logonui.exe"}
    # Shows the windows of Store apps, which run in a process of their own.
    STORE_APP_HOST = "applicationframehost.exe"

    def __init__(self):
        from ctypes import wintypes

        self.wintypes = wintypes
        self.user32 = ctypes.WinDLL("user32")
        self.kernel32 = ctypes.WinDLL("kernel32")
        self.version = ctypes.WinDLL("version")
        self.names = {}

        class LastInput(ctypes.Structure):
            _fields_ = [("cbSize", wintypes.UINT), ("dwTime", wintypes.DWORD)]

        self.LastInput = LastInput
        self.EnumProc = ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)
        pointer, dword = ctypes.POINTER, wintypes.DWORD
        # Without these, 64-bit handles would be cut off.
        for function, result, arguments in [
            (self.user32.GetForegroundWindow, wintypes.HWND, []),
            (self.user32.GetWindowTextLengthW, ctypes.c_int, [wintypes.HWND]),
            (self.user32.GetWindowTextW, ctypes.c_int, [wintypes.HWND, wintypes.LPWSTR, ctypes.c_int]),
            (self.user32.GetWindowThreadProcessId, dword, [wintypes.HWND, pointer(dword)]),
            (self.user32.EnumChildWindows, wintypes.BOOL, [wintypes.HWND, self.EnumProc, wintypes.LPARAM]),
            (self.user32.GetLastInputInfo, wintypes.BOOL, [pointer(LastInput)]),
            (self.kernel32.GetTickCount, dword, []),
            (self.kernel32.OpenProcess, wintypes.HANDLE, [dword, wintypes.BOOL, dword]),
            (self.kernel32.CloseHandle, wintypes.BOOL, [wintypes.HANDLE]),
            (self.kernel32.QueryFullProcessImageNameW, wintypes.BOOL,
             [wintypes.HANDLE, dword, wintypes.LPWSTR, pointer(dword)]),
            (self.version.GetFileVersionInfoSizeW, dword, [wintypes.LPCWSTR, pointer(dword)]),
            (self.version.GetFileVersionInfoW, wintypes.BOOL, [wintypes.LPCWSTR, dword, dword, ctypes.c_void_p]),
            (self.version.VerQueryValueW, wintypes.BOOL,
             [ctypes.c_void_p, wintypes.LPCWSTR, pointer(ctypes.c_void_p), pointer(wintypes.UINT)]),
        ]:
            function.restype = result
            function.argtypes = arguments

    def idle_seconds(self) -> float:
        info = self.LastInput(cbSize=ctypes.sizeof(self.LastInput))
        if not self.user32.GetLastInputInfo(ctypes.byref(info)):
            return 0
        # Both counters start again at zero after 49.7 days.
        return ((self.kernel32.GetTickCount() - info.dwTime) & 0xFFFFFFFF) / 1000

    def activity(self) -> Optional[Activity]:
        """None on the lock screen."""
        window = self.user32.GetForegroundWindow()
        if not window:
            return None
        process = self.process_of(window)
        path = self.path_of(process)
        if os.path.basename(path).lower() == self.STORE_APP_HOST:
            path = self.path_of(self.store_app_process(window, process)) or path
        file = os.path.basename(path)
        if file.lower() in self.LOCK_SCREEN:
            return None
        text = ctypes.create_unicode_buffer(self.user32.GetWindowTextLengthW(window) + 1)
        self.user32.GetWindowTextW(window, text, len(text))
        if not file:
            return Activity("unknown", "Unknown", text.value)
        if path not in self.names:
            self.names[path] = self.description(path) or os.path.splitext(file)[0]
        return Activity(file.lower(), self.names[path], text.value)

    def process_of(self, window) -> int:
        process = self.wintypes.DWORD()
        self.user32.GetWindowThreadProcessId(window, ctypes.byref(process))
        return process.value

    def store_app_process(self, window, host: int) -> int:
        found = []

        def visit(child, _):
            process = self.process_of(child)
            if process != host:
                found.append(process)
            return not found

        self.user32.EnumChildWindows(window, self.EnumProc(visit), 0)
        return found[0] if found else host

    def path_of(self, process: int) -> str:
        query_limited_information = 0x1000
        handle = self.kernel32.OpenProcess(query_limited_information, False, process)
        if not handle:
            return ""
        try:
            path = ctypes.create_unicode_buffer(32768)
            size = self.wintypes.DWORD(len(path))
            found = self.kernel32.QueryFullProcessImageNameW(handle, 0, path, ctypes.byref(size))
            return path.value if found else ""
        finally:
            self.kernel32.CloseHandle(handle)

    def description(self, path: str) -> str:
        """The name of the program, such as "Google Chrome" for chrome.exe."""
        size = self.version.GetFileVersionInfoSizeW(path, None)
        info = ctypes.create_string_buffer(size or 1)
        if not size or not self.version.GetFileVersionInfoW(path, 0, size, info):
            return ""

        def value(name: str):
            address, length = ctypes.c_void_p(), self.wintypes.UINT()
            found = self.version.VerQueryValueW(info, name, ctypes.byref(address), ctypes.byref(length))
            return (address.value, length.value) if found and length.value else (None, 0)

        address, length = value("\\VarFileInfo\\Translation")
        if not address or length < 4:
            return ""
        language, codepage = (ctypes.c_ushort * 2).from_address(address)
        address, _ = value(f"\\StringFileInfo\\{language:04x}{codepage:04x}\\FileDescription")
        return ctypes.wstring_at(address).strip() if address else ""


class App:
    def __init__(self, folder: Path, sampler):
        self.folder = folder
        self.sampler = sampler
        self.stopping = threading.Event()
        self.sync_now = threading.Event()
        self.paused = False
        self.status = "Not synced yet"
        self.on_status = lambda: None
        self.icon = None
        self.dashboard = None

    def sample(self, recorder: Recorder, now: float):
        if self.paused:
            recorder.interrupt(now)
            return
        idle = self.sampler.idle_seconds()
        activity = self.sampler.activity() if idle < IDLE_SECONDS else None
        if activity:
            recorder.active(activity, now)
        else:
            recorder.away(now - idle, now)

    def record(self):
        store = Store(self.folder / "recorder.db")
        recorder = Recorder(store)
        while not self.stopping.wait(POLL_SECONDS):
            try:
                self.sample(recorder, time.time())
            except Exception:
                log.exception("Recording failed")
        recorder.interrupt(time.time())
        store.close()

    def keep_synced(self):
        if not Sync.is_set_up(self.folder):
            return
        while not self.stopping.is_set():
            self.sync_now.clear()
            self.set_status("Syncing…")
            wait = SYNC_SECONDS
            try:
                Sync(self.folder).sync()
                self.set_status(time.strftime("Synced at %H:%M"))
            except Exception as error:
                log.exception("Sync failed")
                self.set_status("Sync failed: " + str(error).splitlines()[0][:80] if str(error) else "Sync failed")
                wait = RETRY_SECONDS
            self.sync_now.wait(wait)

    def set_status(self, status: str):
        self.status = status
        self.on_status()

    def open_dashboard(self):
        webbrowser.open(self.dashboard.url)

    def run(self, opens_dashboard: bool = False):
        import pystray

        def toggle_pause():
            self.paused = not self.paused

        def toggle_startup():
            set_startup(not starts_with_windows())

        def is_synced(_):
            return Sync.is_set_up(self.folder)

        Store(self.folder / "recorder.db").close()  # Creates it, before several threads need it.
        self.dashboard = Dashboard(lambda: Store(self.folder / "recorder.db"), lambda: self.paused)
        # For a second start, which opens this dashboard.
        write_private(self.folder / URL_FILE, self.dashboard.url.encode())
        self.icon = pystray.Icon("WaktuKu", icon_image(), "WaktuKu", pystray.Menu(
            # Also what a double click on the icon does.
            pystray.MenuItem("Open Dashboard", self.open_dashboard, default=True),
            pystray.MenuItem("Pause", toggle_pause, checked=lambda _: self.paused),
            pystray.MenuItem("Start with Windows", toggle_startup, checked=lambda _: starts_with_windows()),
            pystray.MenuItem(lambda _: self.status, None, enabled=False, visible=is_synced),
            pystray.MenuItem("Sync Now", self.sync_now.set, visible=is_synced),
            pystray.MenuItem("Quit", self.quit),
        ))
        self.on_status = self.icon.update_menu
        recording = threading.Thread(target=self.record)
        recording.start()

        def ready(icon):
            icon.visible = True
            # A sync that is still running when the program ends is repeated at the next start.
            threading.Thread(target=self.keep_synced, daemon=True).start()
            if opens_dashboard:
                self.open_dashboard()

        try:
            self.icon.run(setup=ready)
        finally:
            self.stopping.set()
            self.dashboard.stop()
            recording.join()

    def quit(self):
        self.stopping.set()
        self.sync_now.set()
        self.icon.stop()


def icon_image():
    from PIL import Image, ImageDraw

    image = Image.new("RGBA", (256, 256))
    draw = ImageDraw.Draw(image)
    draw.ellipse((16, 16, 240, 240), fill="#257de0")
    draw.line((128, 64, 128, 128, 176, 160), fill="white", width=24, joint="curve")
    return image


def write_private(path: Path, data: bytes):
    # On Windows, only this user and administrators can read the folder.
    with open(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | getattr(os, "O_BINARY", 0), 0o600), "wb") as file:
        file.write(data)


def is_only_instance() -> bool:
    """Two recorders would count the same time twice."""
    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel32.CreateMutexW.restype = ctypes.c_void_p
    kernel32.CreateMutexW.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_wchar_p]
    # Stays open until the program ends.
    kernel32.CreateMutexW(None, False, "Local\\WaktuKuRecorder")
    already_exists = 183
    return ctypes.get_last_error() != already_exists


RUN_KEY = r"Software\Microsoft\Windows\CurrentVersion\Run"


def startup_command() -> str:
    if getattr(sys, "frozen", False):
        return f'"{sys.executable}" run'
    # pythonw has no console window.
    return f'"{Path(sys.executable).with_name("pythonw.exe")}" "{Path(__file__).resolve()}" run'


def starts_with_windows() -> bool:
    """False if the program has been moved since."""
    import winreg

    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, RUN_KEY) as key:
            return winreg.QueryValueEx(key, "WaktuKu")[0] == startup_command()
    except FileNotFoundError:
        return False


def set_startup(enabled: bool):
    import winreg

    with winreg.CreateKey(winreg.HKEY_CURRENT_USER, RUN_KEY) as key:
        if enabled:
            winreg.SetValueEx(key, "WaktuKu", 0, winreg.REG_SZ, startup_command())
        else:
            try:
                winreg.DeleteValue(key, "WaktuKu")
            except FileNotFoundError:
                pass


def main(arguments: list) -> int:
    folder = data_folder()
    folder.mkdir(parents=True, exist_ok=True)
    # Contains errors only, never window titles.
    handler = logging.handlers.RotatingFileHandler(folder / "recorder.log", maxBytes=200_000, backupCount=1, encoding="utf-8")
    handler.setFormatter(logging.Formatter("%(asctime)s %(message)s"))
    log.addHandler(handler)
    try:
        match arguments:
            case ["setup", name]:
                url = github_url(name)
                sync = Sync(folder, interactive=True)
                sync.set_up(url, getpass.getpass("WaktuKu passphrase (nothing appears while you type): "))
                sync.sync()
                print("Done. This computer now syncs with", name)
            case ["sync"]:
                Sync(folder, interactive=True).sync()
                print("Synced.")
            case ["startup", ("on" | "off") as choice]:
                set_startup(choice == "on")
                print("WaktuKu starts with Windows." if choice == "on" else "WaktuKu no longer starts with Windows.")
            case [] | ["run"]:
                if is_only_instance():
                    App(folder, WindowsSampler()).run(opens_dashboard=not arguments)
                elif not arguments and (folder / URL_FILE).exists():
                    webbrowser.open((folder / URL_FILE).read_text())
            case _:
                print(__doc__)
                return 2
    except RecorderError as error:
        log.error("%s", error)
        if sys.stderr:
            print(error, file=sys.stderr)
        return 1
    except Exception:
        log.exception("Stopped")
        raise
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
