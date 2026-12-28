"""Server side of YouTube downloads: YouTube refuses the server, so the owner's Mac fetches the video.

The Mac connects by SSH with a key that can only start this file (`--ssh`). It is told an 11-character
video id and nothing else from the chat, and it can only send back one file for a job it was given.
Everything is a small file in SPOOL, so the poller and the SSH sessions need no server between them.
"""

from __future__ import annotations

import contextlib
import json
import os
import re
import secrets
import select
import shutil
import sys
import time
from collections.abc import Callable
from pathlib import Path

SPOOL = Path(os.environ.get("AI_OFFICE_YOUTUBE_DIR") or Path.home() / ".local" / "state" / "ai-office-youtube")
AUTHORIZED_KEYS = Path.home() / ".ssh" / "authorized_keys"
KEY_NAME = "ai-office-youtube"

MAX_FILE_BYTES = 48 * 1024 * 1024  # the chat takes attachments up to 50 MB
MAX_VIDEOS_PER_TASK = 2
MAX_JOBS = 4
MIN_FREE_DISK_BYTES = 3 * 1024**3
HEARTBEAT_LOST_SEC = 25
ABANDONED_SEC = 30
START_TIMEOUT_SEC = 200  # behind someone else's video
FETCH_TIMEOUT_SEC = 330  # the Mac gives up first: 180 to download, 120 to send

VIDEO_ID_RE = re.compile(r"[A-Za-z0-9_-]{11}")
_JOB_ID_RE = re.compile(r"[0-9a-f]{16}")
_URL_RE = re.compile(
    r"(?:https?://|(?<![A-Za-z0-9_@./-]))((?:www\.|m\.|music\.)?youtube\.com|youtu\.be)/([^\s<>\"'()\[\]]+)", re.IGNORECASE
)
_ID_AT_START_RE = re.compile(r"([A-Za-z0-9_-]{11})(?![A-Za-z0-9_-])")  # "를 받아줘" may follow without a space
_BUSY = "지금 유튜브 내려받기를 기다리는 부탁이 많아요. 잠시 뒤에 다시 부탁해 주세요."

OFFLINE = "유튜브 영상은 비서실 주인의 맥북이 내려받는데, 지금 맥북이 꺼져 있거나 잠들어 있어요. 맥북이 켜진 뒤에 다시 부탁해 주세요. 영상 파일을 방에 직접 올려 주시면 지금 바로 할 수 있어요."
FAILURES = {
    "limits": "이 유튜브 영상은 30분보다 길거나 실시간 방송이라 내려받지 않았어요.",
    "size": "이 유튜브 영상은 48MB 안으로 받을 수 없어서 내려받지 못했어요. 더 짧은 영상으로 부탁해 주세요.",
    "unavailable": "이 유튜브 영상은 비공개이거나 삭제됐거나 로그인해야 볼 수 있어서 내려받지 못했어요.",
    "refused": "지금은 유튜브가 맥북의 내려받기도 막고 있어요. 영상 파일을 방에 직접 올려 주세요.",
    "failed": "유튜브 영상을 내려받지 못했어요. 잠시 뒤에 다시 부탁하거나, 영상 파일을 방에 직접 올려 주세요.",
}


class Unavailable(Exception):
    """The video did not come; the message is for the person in the room."""


# ── Poller side ──


def find_videos(text: str) -> list[str]:
    """Ids of the YouTube videos linked in a message, in order and without repeats."""
    found: list[str] = []
    for host, rest in _URL_RE.findall(text or ""):
        if host.lower() == "youtu.be":
            start = rest
        elif rest.startswith(("shorts/", "live/", "embed/")):
            start = rest.split("/", 1)[1]
        else:
            query = re.match(r"watch/?\?(?:[^#]*&)?v=(.*)", rest)
            start = query[1] if query else ""
        match = _ID_AT_START_RE.match(start)
        if match and match[1] not in found:
            found.append(match[1])
    return found


def helper_state() -> str:
    """"none": never set up. "online": the Mac is connected now. "offline": it is off or asleep."""
    try:
        seen = (SPOOL / "seen").stat().st_mtime
    except OSError:
        return "none"
    return "online" if abs(time.time() - seen) < HEARTBEAT_LOST_SEC else "offline"


def _job(job_id: str, state: str) -> Path:
    return SPOOL / f"{job_id}.{state}"


def _forget(job_id: str) -> None:
    for state in ("wait", "taken", "part", "done", "fail", "alive"):
        _job(job_id, state).unlink(missing_ok=True)


def _drop_abandoned() -> None:
    """Jobs nobody waits for any more: fetch() was cut off by a restart, so it could not clean up."""
    for job_id in {p.stem for p in SPOOL.iterdir() if _JOB_ID_RE.fullmatch(p.stem)}:
        try:
            waited_for = time.time() - _job(job_id, "alive").stat().st_mtime < ABANDONED_SEC
        except OSError:
            waited_for = False
        if not waited_for:
            _forget(job_id)


def fetch(video: str, dest: Path, check: Callable[[], None] = lambda: None, timeout: float = FETCH_TIMEOUT_SEC) -> Path:
    """Ask the Mac for one video and wait. Returns the file in `dest`; raises Unavailable."""
    if not VIDEO_ID_RE.fullmatch(video):
        raise ValueError("video id")
    if helper_state() != "online":
        raise Unavailable(OFFLINE)
    _drop_abandoned()
    if len([p for p in SPOOL.iterdir() if p.suffix in (".wait", ".taken")]) >= MAX_JOBS:
        raise Unavailable(_BUSY)
    job_id = secrets.token_hex(8)
    _job(job_id, "alive").touch()
    temp = _job(job_id, "part")
    temp.write_text(json.dumps({"id": job_id, "video": video}))
    temp.rename(_job(job_id, "wait"))
    started, deadline = False, time.monotonic() + START_TIMEOUT_SEC
    try:
        while time.monotonic() < deadline:
            check()
            _job(job_id, "alive").touch()
            if not started and not _job(job_id, "wait").exists():
                started, deadline = True, time.monotonic() + timeout
            if _job(job_id, "done").exists():
                target = dest / f"youtube-{video}.mp4"
                shutil.move(_job(job_id, "done"), target)
                return target
            if _job(job_id, "fail").exists():
                raise Unavailable(FAILURES.get(_job(job_id, "fail").read_text(), FAILURES["failed"]))
            if helper_state() != "online":
                raise Unavailable(OFFLINE)
            time.sleep(0.5)
        raise Unavailable(FAILURES["failed"] if started else _BUSY)
    finally:
        _forget(job_id)


# ── SSH side: one of `work`, `put <job> <size>`, `fail <job> <reason>` ──


def _work() -> int:
    """Hand jobs to the Mac, one at a time, for as long as it keeps sending lines."""
    for lost in SPOOL.glob("*.taken"):  # the connection dropped in the middle: start that job again
        if not lost.with_suffix(".done").exists() and not lost.with_suffix(".fail").exists():
            with contextlib.suppress(OSError):  # stopped at this moment
                lost.rename(lost.with_suffix(".wait"))
    last = time.monotonic()
    current: Path | None = None
    fd = sys.stdin.fileno()
    while time.monotonic() - last < HEARTBEAT_LOST_SEC - 5:
        if select.select([fd], [], [], 0.5)[0]:
            if not os.read(fd, 4096):
                return 0
            last = time.monotonic()
            (SPOOL / "seen").touch()
            _drop_abandoned()
        if current is not None:
            if current.exists():
                continue
            # Finished, or the person pressed stop: then the Mac must not go on with it.
            print(json.dumps({"stop": current.stem}), flush=True)
            current = None
        # Only to a Mac heard from just now: one that fell asleep would lose the job.
        if time.monotonic() - last > 6:
            continue
        try:
            waiting = sorted(SPOOL.glob("*.wait"), key=lambda p: p.stat().st_mtime)
        except OSError:  # one was stopped at this moment
            continue
        for path in waiting[:1]:
            taken = path.with_suffix(".taken")
            try:
                path.rename(taken)
                line = taken.read_text()
            except OSError:  # cancelled, or another session was faster
                continue
            print(line, flush=True)
            current = taken
    return 0


def _put(job_id: str, size: int) -> int:
    if not 0 < size <= MAX_FILE_BYTES or not _job(job_id, "taken").exists():
        return 1
    if shutil.disk_usage(SPOOL).free < MIN_FREE_DISK_BYTES:
        return 1
    part, left = _job(job_id, "part"), size
    fd = sys.stdin.fileno()
    try:
        with part.open("wb") as out:
            while left:
                if not select.select([fd], [], [], 30)[0]:
                    return 1
                chunk = os.read(fd, min(left, 1 << 16))
                if not chunk:
                    return 1
                out.write(chunk)
                left -= len(chunk)
        if not _job(job_id, "taken").exists():  # cancelled meanwhile
            return 1
        part.rename(_job(job_id, "done"))
        return 0
    finally:
        part.unlink(missing_ok=True)


def serve_ssh(command: str) -> int:
    os.umask(0o077)
    SPOOL.mkdir(parents=True, exist_ok=True)
    words = command.split(" ")
    if words == ["work"]:
        return _work()
    if len(words) == 3 and _JOB_ID_RE.fullmatch(words[1]):
        if words[0] == "put" and re.fullmatch(r"[0-9]{1,9}", words[2]):
            return _put(words[1], int(words[2]))
        if words[0] == "fail" and words[2] in FAILURES and _job(words[1], "taken").exists():
            _job(words[1], "fail").write_text(words[2])
            return 0
    print("not allowed", file=sys.stderr)
    return 1


# ── Set-up, run once by the owner through their own SSH key ──


def register(public_key: str | None) -> None:
    """Let one Mac key start this file and nothing else. None takes the permission away."""
    lines = AUTHORIZED_KEYS.read_text().splitlines() if AUTHORIZED_KEYS.exists() else []
    lines = [line for line in lines if not line.endswith(f" {KEY_NAME}")]
    if public_key is not None:
        match = re.fullmatch(r"(ssh-ed25519 [A-Za-z0-9+/]{60,80}={0,2})( .*)?", public_key.strip())
        if not match:
            raise SystemExit("ssh-ed25519 공개 키가 아닙니다")
        run = f"/usr/bin/python3 -B {Path(__file__).resolve()} --ssh"
        lines.append(f'restrict,command="{run}" {match[1]} {KEY_NAME}')
    else:
        (SPOOL / "seen").unlink(missing_ok=True)
    target = AUTHORIZED_KEYS.resolve()
    temp = target.with_name(f"{target.name}.{KEY_NAME}")
    temp.write_text("\n".join(lines) + "\n")
    temp.chmod(0o600)
    temp.replace(target)


if __name__ == "__main__":
    if sys.argv[1:] == ["--ssh"]:
        raise SystemExit(serve_ssh(os.environ.get("SSH_ORIGINAL_COMMAND", "")))
    if sys.argv[1:] == ["--register"]:
        register(sys.stdin.read())
    elif sys.argv[1:] == ["--unregister"]:
        register(None)
    else:
        raise SystemExit("--ssh, --register 또는 --unregister")
