"""모델별 사용량 기록: 답한 횟수, 토큰, CLI가 알려 준 한도(남은 %·초기화 시각).

CLI와 API 답에 같이 오는 숫자만 모은다. 계정 비밀번호나 로그인 세션은 쓰지 않는다.
기록은 ~/.config/ai-office/usage.json(chmod 600)에 두고, 폴러가 주기적으로 릴레이
/api/chat/agent-usage에 보내 모델 메뉴 옆에 보이게 한다.

백엔드(claude, agy, codex, gemini_api)를 기준으로 센다. 같은 CLI를 뮤즈가 써도 한도는
같이 줄어들기 때문이다. 화면의 비서 이름으로는 BACKEND_SOURCE로 바꾼다.
"""
from __future__ import annotations

import contextlib
import datetime as _dt
import json
import os
import re
import threading
from pathlib import Path
from typing import Any, Iterable

try:
    import fcntl  # type: ignore[import-not-found]
except ImportError:  # Windows
    fcntl = None  # type: ignore[assignment]



def usage_file() -> Path:
    """Read at call time, so a test's temporary HOME is used."""
    if os.environ.get("AI_OFFICE_USAGE_FILE"):
        return Path(os.environ["AI_OFFICE_USAGE_FILE"])
    config = os.environ.get("AI_OFFICE_CONFIG_DIR") or str(Path.home() / ".config" / "ai-office")
    return Path(config) / "usage.json"


# gemini_api counts the Gemini CLI too: both show as one Gemini row. muse counts 뮤즈's own answers.
BACKEND_SOURCE = {"claude": "claude", "agy": "antigravity", "codex": "gpt", "gemini_api": "gemini", "muse": "muse"}
WINDOW_NAMES = {"five_hour", "seven_day", "seven_day_opus", "seven_day_sonnet", "primary", "secondary", "daily", "monthly"}
MAX_LIMITS = 4

_LOCK = threading.Lock()


def _now() -> _dt.datetime:
    return _dt.datetime.now(_dt.timezone.utc).astimezone()


def _empty_counts() -> dict[str, int]:
    return {"calls": 0, "input_tokens": 0, "output_tokens": 0}


def _to_int(value: Any) -> int:
    try:
        return max(0, int(value or 0))
    except (TypeError, ValueError):
        return 0


def _iso_from_any(value: Any) -> str | None:
    """unix 초나 ISO 문자열을 UTC ISO로. 모르면 None (추측하지 않는다)."""
    if value in (None, ""):
        return None
    try:
        if isinstance(value, (int, float)) or (isinstance(value, str) and value.strip().replace(".", "", 1).isdigit()):
            ts = float(value)
            if ts > 1e12:  # 밀리초
                ts /= 1000.0
            return _dt.datetime.fromtimestamp(ts, _dt.timezone.utc).isoformat()
        parsed = _dt.datetime.fromisoformat(str(value).replace("Z", "+00:00"))
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=_dt.timezone.utc)
        return parsed.astimezone(_dt.timezone.utc).isoformat()
    except (TypeError, ValueError, OverflowError, OSError):
        return None


def _percent(value: Any) -> float | None:
    try:
        pct = float(value)
    except (TypeError, ValueError):
        return None
    if pct != pct:  # NaN
        return None
    if 0.0 <= pct <= 1.0:
        pct *= 100.0
    return round(min(100.0, max(0.0, pct)), 1)


def normalize_limit(window: Any, used_percent: Any, resets_at: Any = None) -> dict[str, Any] | None:
    name = str(window or "").strip().lower()
    if name not in WINDOW_NAMES:
        name = "other"
    pct = _percent(used_percent)
    if pct is None:
        return None
    return {"window": name, "used_percent": pct, "resets_at": _iso_from_any(resets_at)}


def claude_rate_limits(lines: Iterable[str]) -> list[dict[str, Any]]:
    """`claude -p --output-format stream-json --verbose`의 rate_limit_event에서 한도를 뽑는다."""
    found: dict[str, dict[str, Any]] = {}
    for line in lines:
        line = line.strip()
        if not line.startswith("{") or "rate_limit" not in line:
            continue
        try:
            event = json.loads(line)
        except ValueError:
            continue
        if not isinstance(event, dict) or event.get("type") != "rate_limit_event":
            continue
        info = event.get("rate_limit_info") or {}
        if not isinstance(info, dict):
            continue
        # Newer CLIs put each window's use under unifiedWindows; the top level only names the binding one.
        windows = info.get("unifiedWindows") or info.get("unified_windows")
        if isinstance(windows, dict) and windows:
            for name, win in windows.items():
                if not isinstance(win, dict):
                    continue
                used = win.get("utilization")
                if used is None and str(win.get("status") or "") == "rejected":
                    used = 100
                limit = normalize_limit(name, used, win.get("resetsAt") or win.get("resets_at"))
                if limit:
                    found[limit["window"]] = limit
            continue
        window = info.get("rateLimitType") or info.get("rate_limit_type") or info.get("type")
        used = info.get("utilization")
        if used is None and str(info.get("status") or "") == "rejected":
            used = 100
        limit = normalize_limit(window, used, info.get("resetsAt") or info.get("resets_at"))
        if limit:
            found[limit["window"]] = limit
    return list(found.values())[:MAX_LIMITS]


def split_claude_stream(stdout: str) -> tuple[str, list[dict[str, Any]]]:
    """stream-json 출력을 예전 json 출력(마지막 result 한 줄)과 한도 목록으로 나눈다.

    stream-json이 아니면 그대로 돌려준다.
    """
    raw = stdout or ""
    lines = raw.splitlines()
    if len(lines) < 2 and '"type":"result"' not in raw.replace(" ", ""):
        return raw, []
    result_line = None
    for line in reversed(lines):
        s = line.strip()
        if not s.startswith("{"):
            continue
        try:
            obj = json.loads(s)
        except ValueError:
            continue
        if isinstance(obj, dict) and obj.get("type") == "result":
            result_line = s
            break
    if result_line is None:
        return raw, []
    return result_line, claude_rate_limits(lines)


def claude_tokens(result_json: str) -> tuple[int, int]:
    try:
        usage = json.loads(result_json).get("usage") or {}
    except (ValueError, AttributeError):
        return 0, 0
    if not isinstance(usage, dict):
        return 0, 0
    inp = sum(_to_int(usage.get(k)) for k in ("input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"))
    return inp, _to_int(usage.get("output_tokens"))


def gemini_tokens(data: Any) -> tuple[int, int]:
    meta = data.get("usageMetadata") if isinstance(data, dict) else None
    if not isinstance(meta, dict):
        return 0, 0
    out = _to_int(meta.get("candidatesTokenCount")) + _to_int(meta.get("thoughtsTokenCount"))
    return _to_int(meta.get("promptTokenCount")), out


@contextlib.contextmanager
def _locked_file(path: Path):
    path.parent.mkdir(parents=True, exist_ok=True)
    lock_path = path.with_suffix(path.suffix + ".lock")
    with _LOCK, open(lock_path, "a+") as fh:
        if fcntl is not None:
            fcntl.flock(fh, fcntl.LOCK_EX)
        try:
            yield
        finally:
            if fcntl is not None:
                fcntl.flock(fh, fcntl.LOCK_UN)


def _load(path: Path) -> dict[str, Any]:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def _save(path: Path, data: dict[str, Any]) -> None:
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")
    with contextlib.suppress(OSError):
        os.chmod(tmp, 0o600)
    tmp.replace(path)


def _rolled(entry: dict[str, Any], now: _dt.datetime) -> dict[str, Any]:
    day, month = now.strftime("%Y-%m-%d"), now.strftime("%Y-%m")
    if entry.get("day") != day:
        entry["day"], entry["today"] = day, _empty_counts()
    if entry.get("month") != month:
        entry["month"], entry["this_month"] = month, _empty_counts()
    return entry


def record(
    backend: str,
    *,
    input_tokens: int = 0,
    output_tokens: int = 0,
    limits: list[dict[str, Any]] | None = None,
    via: str | None = None,
    path: Path | None = None,
    now: _dt.datetime | None = None,
) -> None:
    """답 한 번을 기록한다. 실패해도 답을 막지 않는다. via는 뮤즈가 실제로 쓴 모델(auto_responder 백엔드 이름)."""
    if backend not in BACKEND_SOURCE or os.environ.get("AI_OFFICE_USAGE_METER", "1").strip() == "0":
        return
    path = path or usage_file()
    now = now or _now()
    try:
        with _locked_file(path):
            data = _load(path)
            entry = _rolled(dict(data.get(backend) or {}), now)
            for key in ("today", "this_month"):
                counts = {**_empty_counts(), **(entry.get(key) or {})}
                counts["calls"] += 1
                counts["input_tokens"] += _to_int(input_tokens)
                counts["output_tokens"] += _to_int(output_tokens)
                entry[key] = counts
            if limits:
                entry["limits"] = [lim for lim in limits if isinstance(lim, dict)][:MAX_LIMITS]
                entry["limits_at"] = now.astimezone(_dt.timezone.utc).isoformat()
            if via:
                entry["via"] = str(via)[:20]
            data[backend] = entry
            _save(path, data)
    except OSError:
        return


def note_limits(
    backend: str,
    limits: list[dict[str, Any]],
    *,
    path: Path | None = None,
    now: _dt.datetime | None = None,
) -> None:
    """Store limits without counting an answer (a refused call, e.g. a spend cap). [] clears them."""
    if backend not in BACKEND_SOURCE or os.environ.get("AI_OFFICE_USAGE_METER", "1").strip() == "0":
        return
    path = path or usage_file()
    now = now or _now()
    try:
        with _locked_file(path):
            data = _load(path)
            entry = _rolled(dict(data.get(backend) or {}), now)
            entry["limits"] = [lim for lim in limits if isinstance(lim, dict)][:MAX_LIMITS]
            entry["limits_at"] = now.astimezone(_dt.timezone.utc).isoformat()
            data[backend] = entry
            _save(path, data)
    except OSError:
        return


_AGY_QUOTA_RE = re.compile(
    r"^[ \t]*(?P<group>[^\t\n]+?)(?:\t+|[ ]{2,})(?P<window>Weekly|Five Hour) Limit Remaining[ \t]+(?P<left>\d{1,3})%"
    r"(?:[ \t]+(?P<reset>\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}(?::\d{2})?)Z?(?: UTC)?)?",
    re.IGNORECASE | re.MULTILINE,
)
_AGY_WINDOW = {"weekly": "seven_day", "five hour": "five_hour"}


def agy_quota_limits(text: str, model: str = "") -> list[dict[str, Any]]:
    """`agy usage` 출력에서 지금 쓰는 모델 묶음(Gemini 또는 Claude·GPT)의 한도만 읽는다."""
    want_other = any(k in (model or "").lower() for k in ("claude", "gpt"))
    limits = []
    for m in _AGY_QUOTA_RE.finditer(text or ""):
        group = m["group"].lower()
        if ("gemini" in group) == want_other:
            continue
        reset = None
        if m["reset"]:
            try:
                stamp = m["reset"].replace("T", " ")
                fmt = "%Y-%m-%d %H:%M:%S" if stamp.count(":") == 2 else "%Y-%m-%d %H:%M"
                reset = _dt.datetime.strptime(stamp, fmt).replace(tzinfo=_dt.timezone.utc).isoformat()
            except ValueError:
                reset = None
        left = min(100, int(m["left"]))
        limits.append({"window": _AGY_WINDOW[m["window"].lower()], "used_percent": float(100 - left), "resets_at": reset})
    return limits[:MAX_LIMITS]


AGY_BIN_DIRS = (
    Path.home() / ".antigravity" / "antigravity" / "bin",
    Path.home() / ".local" / "bin",
    Path.home() / ".npm-global" / "bin",
    Path("/usr/local/bin"),
    Path("/opt/homebrew/bin"),
)


def refresh_agy_limits(model: str = "", *, path: Path | None = None, timeout: int = 20) -> str:
    """모델을 부르지 않고 `agy usage`로 Antigravity 남은 한도를 읽어 둔다. 결과를 짧게 돌려준다(로그용)."""
    if os.environ.get("AI_OFFICE_AGY_USAGE", "1").strip() == "0":
        return "꺼짐"
    import shutil
    import subprocess

    dirs = [str(d) for d in AGY_BIN_DIRS]
    search = os.pathsep.join([os.environ.get("PATH", ""), *dirs])
    binary = shutil.which("agy", path=search)
    if not binary:
        return "agy 없음"
    env = {**os.environ, "PATH": search}  # systemd의 좁은 PATH에서도 agy가 node 등을 찾게
    # 서버의 agy는 ssh로 로그인해 둔 계정을 SSH_CONNECTION이 있을 때만 찾는다(12-31 서버에서 확인).
    # systemd 폴러엔 이 값이 없어 "Please sign in"이 나오므로, 없으면 자리용 값을 넣는다.
    env.setdefault("SSH_CONNECTION", "127.0.0.1 0 127.0.0.1 22")
    try:
        proc = subprocess.run([binary, "usage"], capture_output=True, text=True, timeout=timeout,
                              stdin=subprocess.DEVNULL, env=env)
    except (OSError, subprocess.SubprocessError) as exc:
        return f"실행 실패({type(exc).__name__})"
    limits = agy_quota_limits(proc.stdout, model)
    if not limits:
        tail = (proc.stderr or proc.stdout or "").strip().splitlines()[-1:] or [""]
        return f"읽지 못함(rc={proc.returncode} {tail[0][:80]})"
    note_limits("agy", limits, path=path)
    return "ok"


_CODEX_WINDOWS = {300: "five_hour", 1440: "daily", 10080: "seven_day", 43200: "monthly"}


def codex_rate_limits(rate_limits: Any) -> list[dict[str, Any]]:
    """Codex 세션 기록의 rate_limits(primary·secondary)를 메뉴 한도로 바꾼다."""
    if not isinstance(rate_limits, dict):
        return []
    limits = []
    for key in ("primary", "secondary"):
        lim = rate_limits.get(key)
        if not isinstance(lim, dict) or lim.get("used_percent") is None:
            continue
        try:
            used = float(lim["used_percent"])
            minutes = int(lim.get("window_minutes") or 0)
        except (TypeError, ValueError):
            continue
        # Codex already gives 0–100, so 0.5 means half a percent (no 0–1 guess here).
        limits.append({"window": _CODEX_WINDOWS.get(minutes, key),
                       "used_percent": round(min(100.0, max(0.0, used)), 1),
                       "resets_at": _iso_from_any(lim.get("resets_at"))})
    return limits[:MAX_LIMITS]


def codex_session_limits(since: float, *, home: Path | None = None) -> list[dict[str, Any]]:
    """비서실이 끝낸 Codex 실행의 세션 기록에서 한도를 읽고 그 기록 파일은 지운다.

    비서실 실행은 임시 폴더 ai-office-*에서 돌고 끝나면 그 폴더가 지워진다. cwd가 그런 폴더이고
    이미 없어진 기록만 건드리므로, 사용자의 다른 Codex 기록이나 아직 도는 실행은 그대로 둔다.
    """
    root = home or Path(os.environ.get("CODEX_HOME") or Path.home() / ".codex")
    sessions = root / "sessions"
    if not sessions.is_dir():
        return []
    limits: list[dict[str, Any]] = []
    for f in sessions.glob("*/*/*/rollout-*.jsonl"):
        try:
            if f.stat().st_mtime < since - 5:
                continue
            lines = f.read_text(encoding="utf-8", errors="replace").splitlines()
        except OSError:
            continue
        try:
            meta = json.loads(lines[0]) if lines else {}
        except ValueError:
            continue
        cwd = ((meta.get("payload") or {}).get("cwd") if isinstance(meta, dict) else None) or ""
        if not cwd or not Path(cwd).name.startswith("ai-office-") or Path(cwd).exists():
            continue
        for line in reversed(lines):
            if "rate_limits" not in line:
                continue
            try:
                obj = json.loads(line)
            except ValueError:
                continue
            found = _find_key(obj, "rate_limits")
            if found is not None:
                limits = codex_rate_limits(found)
                break
        try:
            f.unlink()
        except OSError:
            pass
    return limits


def _find_key(obj: Any, key: str) -> Any:
    if isinstance(obj, dict):
        if key in obj:
            return obj[key]
        for v in obj.values():
            got = _find_key(v, key)
            if got is not None:
                return got
    elif isinstance(obj, list):
        for v in obj:
            got = _find_key(v, key)
            if got is not None:
                return got
    return None


def snapshot(*, path: Path | None = None, now: _dt.datetime | None = None) -> dict[str, dict[str, Any]]:
    """비서 이름별 보고용 사용량. 지난 한도(초기화 시각이 지난 것)는 뺀다."""
    path = path or usage_file()
    now = now or _now()
    out: dict[str, dict[str, Any]] = {}
    for backend, raw in _load(path).items():
        source = BACKEND_SOURCE.get(backend)
        if not source or not isinstance(raw, dict):
            continue
        entry = _rolled(dict(raw), now)
        limits = []
        for lim in entry.get("limits") or []:
            if not isinstance(lim, dict):
                continue
            reset = lim.get("resets_at")
            if reset:
                try:
                    passed = _dt.datetime.fromisoformat(reset) <= now
                except ValueError:
                    continue
                if passed:
                    # The window started over and nothing has used it since: show it empty until the next answer.
                    lim = {**lim, "used_percent": 0.0, "resets_at": None}
            limits.append(lim)
        out[source] = {
            "today": entry.get("today") or _empty_counts(),
            "this_month": entry.get("this_month") or _empty_counts(),
            "limits": limits[:MAX_LIMITS],
            "limits_at": entry.get("limits_at") if limits else None,
        }
        if source == "muse":
            out[source]["via"] = entry.get("via")
    _fill_muse(out)
    return out


# 뮤즈가 답한 백엔드 이름 → 그 모델의 사용량 줄(source)
MUSE_VIA_SOURCE = {"claude": "claude", "gemini": "gemini", "gemini_api": "gemini", "agy": "antigravity",
                   "codex": "gpt", "openai_api": "gpt"}


def _muse_default_via() -> str:
    pref = os.environ.get("AI_OFFICE_MUSE_BACKEND", "").split(",")[0].strip().lower()
    return pref or "claude"  # 기본 순서에서 뮤즈는 가벼운 Claude로 먼저 답한다


def _fill_muse(out: dict[str, dict[str, Any]]) -> None:
    """뮤즈는 따로 한도가 없어서, 실제로 답한 모델의 한도를 뮤즈 줄에 같이 싣는다(via에 그 모델 이름)."""
    muse = out.get("muse")
    if muse is None:
        return
    via = MUSE_VIA_SOURCE.get(str(muse.get("via") or _muse_default_via()))
    muse["via"] = via
    if via and not muse.get("limits"):
        borrowed = out.get(via) or {}
        muse["limits"] = list(borrowed.get("limits") or [])
        muse["limits_at"] = borrowed.get("limits_at")


def report(post_fn, sources: Iterable[str] | None = None, *, path: Path | None = None) -> int:
    """post_fn(payload)로 비서마다 보낸다. 보낸 개수를 돌려준다. 오류는 삼킨다."""
    wanted = set(sources) if sources else None
    sent = 0
    snap = snapshot(path=path)
    # Models that have not answered yet still get a row (today 0) from the moment the app opens.
    for source in sorted((wanted or set()) & set(BACKEND_SOURCE.values())):
        snap.setdefault(source, {"today": _empty_counts(), "this_month": _empty_counts(), "limits": [], "limits_at": None})
    if "muse" in snap and "via" not in snap["muse"]:
        snap["muse"]["via"] = None
        _fill_muse(snap)
    for source, usage in snap.items():
        if wanted is not None and source not in wanted:
            continue
        try:
            post_fn({"source": source, **usage})
            sent += 1
        except Exception:  # noqa: BLE001 - usage must never break replies
            continue
    return sent
