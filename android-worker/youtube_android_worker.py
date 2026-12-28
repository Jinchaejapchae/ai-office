#!/usr/bin/env python3
"""24/7 YouTube download worker for AI 비서실 on an Android (Termux) home server.

Uses the exact same restricted SSH protocol as `tools/ai-office/youtube_mac_worker.py`:
- Connects to Oracle relay host with a dedicated restricted SSH key (`work`, `put`, `fail` only).
- Validates 11-character YouTube video IDs strictly.
- Runs `yt-dlp` inside a temporary folder with `--ignore-config --no-cookies --no-plugin-dirs`.
- Works 24/7 on home residential Wi-Fi even when the MacBook is asleep or away.
"""

from __future__ import annotations

import json
import os
import queue
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

MAX_FILE_BYTES = 48 * 1024 * 1024
MAX_SECONDS = 30 * 60
DOWNLOAD_TIMEOUT_SEC = 180
UPLOAD_TIMEOUT_SEC = 120
MAX_LOG_BYTES = 1024 * 1024
HEARTBEAT_SEC = 4
RECONNECT_SEC = 10

JOB_ID_RE = re.compile(r"[0-9a-f]{16}")
VIDEO_ID_RE = re.compile(r"[A-Za-z0-9_-]{11}")


def _tool_path() -> str:
    parts = []
    prefix = os.environ.get("PREFIX", "").strip()
    if prefix:
        parts.append(f"{prefix}/bin")
    for p in (
        "/data/data/com.termux/files/usr/bin",
        str(Path.home() / ".local" / "bin"),
        "/opt/homebrew/bin",
        "/usr/local/bin",
        "/usr/bin",
        "/bin",
    ):
        if p not in parts:
            parts.append(p)
    cur = os.environ.get("PATH", "")
    for p in cur.split(os.pathsep):
        if p and p not in parts:
            parts.append(p)
    return os.pathsep.join(parts)


def log(text: str) -> None:
    try:
        if os.fstat(1).st_size > MAX_LOG_BYTES:
            os.ftruncate(1, 0)
    except OSError:
        pass
    print(time.strftime("[%Y-%m-%d %H:%M:%S]"), text, flush=True)


def _format() -> str:
    """H.264 first so every phone/browser plays it cleanly within the 48MB limit."""
    picks = [
        f"bv*[vcodec^=avc1][height<={h}][filesize_approx<38M]+ba[ext=m4a][filesize_approx<9M]"
        for h in (720, 480, 360, 240)
    ]
    return "/".join([*picks, "b[ext=mp4][height<=480][filesize_approx<47M]", "b[ext=mp4][height<=360]"])


def download_args(video: str, folder: Path, *, yt_dlp_bin: str | None = None) -> list[str]:
    if not VIDEO_ID_RE.fullmatch(video):
        raise ValueError("invalid video id")
    exe = yt_dlp_bin or shutil.which("yt-dlp", path=_tool_path()) or "yt-dlp"
    return [
        exe,
        "--ignore-config",
        "--no-cookies",
        "--no-cookies-from-browser",
        "--no-plugin-dirs",
        "--no-cache-dir",
        "--use-extractors",
        "youtube",
        "--no-playlist",
        "--no-progress",
        "--socket-timeout",
        "20",
        "--retries",
        "2",
        "--match-filters",
        f"duration<={MAX_SECONDS} & !is_live",
        "--max-filesize",
        str(MAX_FILE_BYTES),
        "-f",
        _format(),
        "--merge-output-format",
        "mp4",
        "-o",
        str(folder / "video.%(ext)s"),
        "--",
        f"https://www.youtube.com/watch?v={video}",
    ]


def failure_reason(output: str) -> str:
    text = output.lower()
    if "does not pass filter" in text:
        return "limits"
    if "larger than max-filesize" in text or "requested format is not available" in text:
        return "size"
    if "not a bot" in text or "http error 403" in text or "http error 429" in text:
        return "refused"
    if any(
        w in text
        for w in (
            "private video",
            "is unavailable",
            "video unavailable",
            "sign in",
            "members-only",
            "not available",
            "been removed",
        )
    ):
        return "unavailable"
    return "failed"


def wait(proc: subprocess.Popen, timeout: float, stopped: threading.Event) -> None:
    deadline = time.monotonic() + timeout
    try:
        while proc.poll() is None and time.monotonic() < deadline and not stopped.wait(0.3):
            pass
    finally:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except OSError:
            pass
        proc.wait()


def download(video: str, folder: Path, stopped: threading.Event) -> tuple[Path | None, str]:
    env = {
        "PATH": _tool_path(),
        "HOME": str(folder),
        "TMPDIR": str(folder),
        "LANG": "en_US.UTF-8",
    }
    if os.environ.get("PREFIX"):
        env["PREFIX"] = os.environ["PREFIX"]
    if os.environ.get("LD_LIBRARY_PATH"):
        env["LD_LIBRARY_PATH"] = os.environ["LD_LIBRARY_PATH"]

    with (folder / "log.txt").open("w+", errors="replace") as out:
        proc = subprocess.Popen(
            download_args(video, folder),
            cwd=folder,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=out,
            stderr=out,
            start_new_session=True,
        )
        wait(proc, DOWNLOAD_TIMEOUT_SEC, stopped)
        out.seek(0)
        text = out.read()

    path = folder / "video.mp4"
    if proc.returncode == 0 and path.is_file() and not path.is_symlink():
        size = path.stat().st_size
        return (path, "") if 0 < size <= MAX_FILE_BYTES else (None, "size")
    reason = failure_reason(text)
    log(f"실패({reason}): " + (text.strip().splitlines() or ["출력 없음"])[-1][:200])
    return None, reason


def parse(line: bytes) -> tuple[str, str, str]:
    try:
        data = json.loads(line)
    except ValueError:
        return "", "", ""
    if isinstance(data, dict):
        stop, job_id, video = str(data.get("stop")), str(data.get("id")), str(data.get("video"))
        if JOB_ID_RE.fullmatch(stop):
            return "stop", stop, ""
        if JOB_ID_RE.fullmatch(job_id) and VIDEO_ID_RE.fullmatch(video):
            return "job", job_id, video
    return "", "", ""


class Server:
    def __init__(self, folder: Path, *, ssh_bin: str | None = None) -> None:
        config = json.loads((folder / "config.json").read_text(encoding="utf-8"))
        exe = ssh_bin or shutil.which("ssh", path=_tool_path()) or "ssh"
        self.base = [
            exe,
            "-F",
            "/dev/null",
            "-T",
            "-i",
            str(folder / "key"),
            "-o",
            f'UserKnownHostsFile="{folder / "known_hosts"}"',
            "-o",
            "StrictHostKeyChecking=yes",
            "-o",
            "IdentitiesOnly=yes",
            "-o",
            "BatchMode=yes",
            "-o",
            "ConnectTimeout=15",
            "-o",
            "ServerAliveInterval=10",
            "-o",
            "ServerAliveCountMax=2",
            "--",
            config["host"],
        ]

    def work(self) -> None:
        proc = subprocess.Popen([*self.base, "work"], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        closed = threading.Event()
        jobs: queue.Queue = queue.Queue()
        running: dict[str, threading.Event] = {}

        def beat() -> None:
            while not closed.is_set():
                try:
                    assert proc.stdin is not None
                    proc.stdin.write(b"\n")
                    proc.stdin.flush()
                except (OSError, ValueError):
                    return
                closed.wait(HEARTBEAT_SEC)

        def listen() -> None:
            assert proc.stdout is not None
            while True:
                line = proc.stdout.readline(500)
                if not line:
                    break
                kind, job_id, video = parse(line)
                if kind == "job":
                    running[job_id] = threading.Event()
                    jobs.put((job_id, video, running[job_id]))
                elif kind == "stop" and job_id in running:
                    running.pop(job_id).set()
            for stopped in list(running.values()):
                stopped.set()
            jobs.put(None)

        for target in (beat, listen):
            threading.Thread(target=target, daemon=True).start()
        try:
            while True:
                job = jobs.get()
                if job is None:
                    return
                self.do(*job)
        finally:
            closed.set()
            proc.kill()
            proc.wait()

    def do(self, job_id: str, video: str, stopped: threading.Event) -> None:
        if stopped.is_set():
            return
        log(f"내려받기 {video}")
        with tempfile.TemporaryDirectory(prefix="ai-office-yt-android-") as tmp:
            try:
                path, reason = download(video, Path(tmp).resolve(), stopped)
                if path is not None and not stopped.is_set():
                    with path.open("rb") as fh:
                        put = subprocess.Popen(
                            [*self.base, f"put {job_id} {path.stat().st_size}"],
                            stdin=fh,
                            start_new_session=True,
                        )
                        wait(put, UPLOAD_TIMEOUT_SEC, stopped)
                    reason = "" if put.returncode == 0 else "failed"
            except OSError as exc:
                log(f"실행하지 못함: {exc}")
                reason = "failed"
            if stopped.is_set():
                log("중지됨")
                return
            log("올림" if not reason else f"못 보냄({reason})")
            if reason:
                try:
                    subprocess.run([*self.base, f"fail {job_id} {reason}"], stdin=subprocess.DEVNULL, timeout=30)
                except (OSError, subprocess.TimeoutExpired) as exc:
                    log(f"서버에 알리지 못함: {type(exc).__name__}")


def default_config_dir() -> Path:
    return Path(os.environ.get("ANDROID_YT_DIR", Path.home() / ".config" / "android-server" / "youtube"))


def main(argv: list[str] | None = None) -> int:
    args = sys.argv[1:] if argv is None else argv
    if args[:1] == ["--try"] and len(args) == 2:
        with tempfile.TemporaryDirectory(prefix="ai-office-yt-android-") as tmp_dir:
            got, why = download(args[1], Path(tmp_dir).resolve(), threading.Event())
            print(f"됨: {got.stat().st_size:,}바이트" if got else f"안 됨: {why}")
            return 0 if got else 1

    cfg_dir = Path(args[0]).expanduser().resolve() if args else default_config_dir()
    if not (cfg_dir / "config.json").is_file():
        log(f"설정 파일 없음({cfg_dir / 'config.json'}) — connect_oracle_youtube.sh 로 연결해 주세요.")
        return 1

    server = Server(cfg_dir)
    log(f"시작 (Galaxy S23 Ultra YouTube 워커 · {cfg_dir})")
    pause = RECONNECT_SEC
    while True:
        began = time.monotonic()
        try:
            server.work()
        except OSError as exc:
            log(f"연결 오류: {exc}")
        pause = RECONNECT_SEC if time.monotonic() - began > 60 else min(pause * 2, 60)
        time.sleep(pause)


if __name__ == "__main__":
    raise SystemExit(main())
