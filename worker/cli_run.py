"""비서 CLI 실행: 중지 버튼을 누르면 프로그램도 끝내고, 한 답변에 쓰는 전체 시간을 제한한다.

poller.py가 답변마다 job()을 열고, auto_responder·claude_bridge·local_task_runner는
subprocess.run 대신 run()을 쓴다. job() 밖에서는 시간 제한만 있는 subprocess.run과 같다.
"""

from __future__ import annotations

import contextlib
import datetime as dt
import json
import os
import re
import signal
import subprocess
import tempfile
import threading
import time
from collections.abc import Callable, Iterator
from typing import Any
from zoneinfo import ZoneInfo

CHAT_TIMEOUT_SEC = 120  # 이 이하로 부르면 일반 대화, 넘으면 코드·로컬 작업
CHAT_BUDGET_SEC = 180  # 대화 답변 하나: 재시도와 다른 비서로 넘어가는 시간까지 합쳐서
def _env_int(name: str, default: int, low: int, high: int) -> int:
    try:
        value = int(os.environ.get(name, "").strip() or default)
    except ValueError:
        value = default
    return max(low, min(high, value))


# 코드 작업(읽기·수정·테스트) 한 번에 주는 시간. 4분이면 실제 수정이 자주 중간에 끊겼다.
WORK_TIMEOUT_SEC = _env_int("AI_OFFICE_WORK_TIMEOUT_SEC", 900, 120, 3600)
TASK_BUDGET_SEC = max(400, WORK_TIMEOUT_SEC + 120)
CANCEL_CHECK_SEC = 3.0
KILL_GRACE_SEC = 3.0


class Cancelled(BaseException):
    """사용자가 중지함. 다음 비서로 넘기는 `except Exception`에 잡히지 않도록 BaseException이다."""


# CLI가 '지금은 더 답할 수 없다'고 알리는 문구. 잠깐 뒤 풀리는 서버 제한(429, temporarily limiting)은 넣지 않는다.
LIMIT_RE = re.compile(
    r"You['’]ve hit your [^\n·\"]{0,40}?(?:limit|budget)"
    r"|Claude AI usage limit reached"
    r"|Credit balance (?:is )?too low"
    r"|exhausted your daily quota"
    r"|exceeded your current quota"
    r"|exceeded its monthly spending cap",
    re.IGNORECASE,
)
_LIMIT_TAIL = 2000  # 앞쪽에는 CLI가 되풀이해 찍은 지시 내용이 섞일 수 있어 끝부분만 본다
_WEEKDAYS = ("mon", "tue", "wed", "thu", "fri", "sat", "sun")
# 한도를 보고하는 CLI 이름(실행 파일 이름).
LIMIT_CLIS = frozenset({"claude", "agy", "codex", "gemini"})


def _limit_reset_at(text: str, now: dt.datetime | None = None) -> str | None:
    """한도 문구에 적힌 초기화 시각(ISO-8601). 읽을 수 없으면 추측하지 않고 None."""
    epoch = re.search(r"usage limit reached\|(\d{10})\b", text, re.IGNORECASE)
    if epoch:
        return dt.datetime.fromtimestamp(int(epoch[1]), dt.timezone.utc).isoformat()
    m = re.search(
        r"\bresets (?:(mon|tue|wed|thu|fri|sat|sun) )?(\d{1,2})(?::(\d{2}))?\s?([ap]m)\b(?:\s*\(([A-Za-z_+\-/]+)\))?",
        text, re.IGNORECASE,
    )
    if not m or not 1 <= int(m[2]) <= 12 or int(m[3] or 0) > 59:
        return None
    day, hour, minute, half, zone = m.groups()
    try:
        tz = ZoneInfo(zone) if zone else None
    except (ValueError, KeyError, OSError):
        return None
    local = (now or dt.datetime.now(dt.timezone.utc)).astimezone(tz)  # 시간대 표시가 없으면 이 컴퓨터 시간
    at = local.replace(hour=int(hour) % 12 + (12 if half.lower() == "pm" else 0),
                       minute=int(minute or 0), second=0, microsecond=0)
    if day:
        at += dt.timedelta(days=(_WEEKDAYS.index(day.lower()) - at.weekday()) % 7)
    if at <= local:
        at += dt.timedelta(days=7 if day else 1)
    return at.isoformat()


def _limit_message(proc_returncode: int, stdout: str, stderr: str) -> str | None:
    """CLI 결과가 사용량 한도 때문에 실패한 것이면 그 문구. 성공한 답 속의 같은 말은 세지 않는다."""
    if proc_returncode != 0:
        for text in (stdout[-_LIMIT_TAIL:], stderr[-_LIMIT_TAIL:]):
            if LIMIT_RE.search(text):
                return text
        return None
    # 일부 버전은 한도 안내를 정상 종료로 낸다: JSON의 is_error이거나, 출력 전체가 그 안내 한 줄이다.
    text = stdout.strip()
    try:
        data = json.loads(text)
    except ValueError:
        data = None
    if isinstance(data, dict):
        result = str(data.get("result") or "")
        return result if data.get("is_error") is True and LIMIT_RE.search(result) else None
    return text if len(text) < 200 and "\n" not in text and LIMIT_RE.match(text) else None


def _cli_name(cmd: Any) -> str:
    first = cmd[0] if isinstance(cmd, (list, tuple)) and cmd else cmd
    return os.path.basename(str(first or "")).lower()


class Job:
    def __init__(self, is_cancelled: Callable[[], bool]) -> None:
        self._is_cancelled = is_cancelled
        self._cancelled = threading.Event()
        self._closed = threading.Event()
        self._started: float | None = None
        # 이 답변에서 CLI별로 마지막에 본 한도 상태 {cli: {"status": "quota_exceeded"|"ok", "reset_at": str | None}}.
        self.limits: dict[str, dict[str, str | None]] = {}

    def watch(self) -> None:
        """릴레이 응답이 늦어도 실행과 시간 제한이 밀리지 않게 별도 스레드에서 확인한다."""
        while not self._closed.wait(CANCEL_CHECK_SEC):
            try:
                if self._is_cancelled():
                    self._cancelled.set()
                    return
            except Exception:  # 확인하지 못했으면 계속한다
                pass

    def close(self) -> None:
        self._closed.set()

    def check(self) -> None:
        if self._cancelled.is_set():
            raise Cancelled

    def remaining(self, timeout: float) -> float:
        """차례를 기다린 시간은 빼고, 첫 실행부터 잰다."""
        now = time.monotonic()
        if self._started is None:
            self._started = now
        budget = CHAT_BUDGET_SEC if timeout <= CHAT_TIMEOUT_SEC else TASK_BUDGET_SEC
        return min(timeout, self._started + budget - now)


_LOCAL = threading.local()
_RUNNING: set[int] = set()  # 실행 중인 CLI의 프로세스 그룹


@contextlib.contextmanager
def job(is_cancelled: Callable[[], bool]) -> Iterator[Job]:
    previous = getattr(_LOCAL, "job", None)
    current = _LOCAL.job = Job(is_cancelled)
    threading.Thread(target=current.watch, name="ai-office-stop", daemon=True).start()
    try:
        yield current
    finally:
        current.close()
        _LOCAL.job = previous


def check_cancelled() -> None:
    """CLI 없이 기다리는 동안에도 중지 버튼이 듣게 한다."""
    current: Job | None = getattr(_LOCAL, "job", None)
    if current:
        current.check()


@contextlib.contextmanager
def slot(sem: threading.Semaphore | None) -> Iterator[None]:
    """무거운 CLI의 차례를 기다린다. 기다리는 동안 중지하면 시작하지 않는다."""
    if sem is None:
        yield
        return
    current: Job | None = getattr(_LOCAL, "job", None)
    while not sem.acquire(timeout=0.5):
        if current:
            current.check()
    _LOCAL.slot = sem
    try:
        yield
    finally:
        held, _LOCAL.slot = getattr(_LOCAL, "slot", None), None
        if held is not None:
            held.release()


@contextlib.contextmanager
def without_slot() -> Iterator[None]:
    """CLI 없이 오래 기다리는 동안 차례를 다른 답변에 내주고, 끝나면 다시 받는다."""
    sem: threading.Semaphore | None = getattr(_LOCAL, "slot", None)
    if sem is None:
        yield
        return
    _LOCAL.slot = None
    sem.release()
    yield
    while not sem.acquire(timeout=0.5):  # 여기서 중지하면 차례를 갖지 않은 채로 끝난다
        check_cancelled()
    _LOCAL.slot = sem


def _stop(proc: subprocess.Popen[bytes]) -> None:
    """CLI가 띄운 프로그램(ffmpeg 등)까지 프로세스 그룹째 끝낸다."""
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except OSError:  # 남은 프로그램이 없다
        return
    deadline = time.monotonic() + KILL_GRACE_SEC
    while time.monotonic() < deadline:
        proc.poll()
        try:
            os.killpg(proc.pid, 0)
        except OSError:
            return
        time.sleep(0.05)
    with contextlib.suppress(OSError):
        os.killpg(proc.pid, signal.SIGKILL)
    with contextlib.suppress(subprocess.TimeoutExpired):
        proc.wait(timeout=KILL_GRACE_SEC)


def exit_on_sigterm() -> None:
    """폴러가 종료 신호를 받으면 따로 도는 CLI도 끝내고 바로 나간다. 맥의 launchd는 이 CLI들을 끝내 주지 않는다."""

    def _exit(_signum: int, _frame: Any) -> None:
        for pgid in list(_RUNNING):
            with contextlib.suppress(OSError):
                os.killpg(pgid, signal.SIGTERM)
        os._exit(0)  # 다른 스레드가 다음 비서로 넘어가거나 실패 답을 올리기 전에 끝낸다

    signal.signal(signal.SIGTERM, _exit)


def run(cmd: Any, *, timeout: float, input: str | None = None, **popen_args: Any) -> subprocess.CompletedProcess[str]:
    current: Job | None = getattr(_LOCAL, "job", None)
    if current:
        current.check()
        limit = current.remaining(timeout)
        if limit <= 1:
            raise subprocess.TimeoutExpired(cmd, timeout)
    else:
        limit = timeout
    deadline = time.monotonic() + limit
    # 파이프 대신 임시 파일을 쓴다. 긴 입력을 늦게 읽는 CLI에도 막히지 않고, 끊긴 한글도 오류 없이 읽는다.
    with tempfile.TemporaryFile() as stdin, tempfile.TemporaryFile() as out, tempfile.TemporaryFile() as err:
        stdin.write((input or "").encode("utf-8", "replace"))
        stdin.seek(0)
        proc = subprocess.Popen(cmd, stdin=stdin, stdout=out, stderr=err, start_new_session=True, **popen_args)
        _RUNNING.add(proc.pid)
        try:
            while True:
                try:
                    proc.wait(timeout=max(0.0, min(0.5, deadline - time.monotonic())))
                    break
                except subprocess.TimeoutExpired:
                    if current:
                        current.check()
                    if time.monotonic() >= deadline:
                        raise subprocess.TimeoutExpired(cmd, limit) from None
        finally:
            _stop(proc)  # 정상으로 끝나도 뒤에 남긴 프로그램이 있으면 함께 끝낸다
            _RUNNING.discard(proc.pid)
        texts = []
        for stream in (out, err):
            stream.seek(0)
            texts.append(stream.read().decode("utf-8", "replace"))
    if current:
        _note_limit(current, cmd, proc.returncode, texts[0], texts[1])
    return subprocess.CompletedProcess(cmd, proc.returncode, *texts)


def _note_limit(current: Job, cmd: Any, returncode: int, stdout: str, stderr: str) -> None:
    name = _cli_name(cmd)
    if name not in LIMIT_CLIS:
        return
    msg = _limit_message(returncode, stdout, stderr)
    if msg:
        current.limits[name] = {"status": "quota_exceeded", "reset_at": _limit_reset_at(msg)}
    elif returncode == 0:
        current.limits[name] = {"status": "ok", "reset_at": None}
