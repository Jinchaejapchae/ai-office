#!/usr/bin/env python3
"""Claude <-> Claude Code 2-way bridge for AI 비서실 (Stage 1 + Stage 2).

Stage 1 (Always-on safe continuity & repo reading):
  - Maps each AI 비서실 (room, session_id, scope) to a persistent Claude Code session ID
    stored in ~/.config/ai-office/claude_sessions.json (chmod 600), passing `--resume <id>`
    on subsequent turns so conversations continue seamlessly and can be resumed in a Mac
    terminal via `claude --resume <id>`.
  - Auto-discovers local git repositories and passes `--add-dir <repo>` in read-only mode
    when a repository is mentioned, while strictly denying `Bash`, `Edit`, `Write`,
    `NotebookEdit`, and private vault/secret file paths.

Stage 2 (Owner-only explicit `[작업]` isolated-branch coding mode):
  - Triggered ONLY when ALL of the following hold:
      1. The answering assistant is `claude`.
      2. `item["is_owner_direct"]` is True (direct owner message from `web`; NEVER from
         Muse, Gemini, Antigravity, or relayed assistant turns).
      3. The message explicitly includes `[작업]`, `[task]`, `/작업`, `/work`, or `작업모드:`.
      4. A valid local git repository is matched.
  - Refuses to touch dirty working trees on non-`ai-office/*` branches; creates/uses an
    isolated `ai-office/YYYYMMDD-<short_id>` branch (never edits `main`/`master`).
  - Enforces `--permission-mode dontAsk` + explicit safe `--allowedTools` + hard
    `--disallowedTools` blocking push/reset/rm/sudo/gh/curl/vault/secrets.
  - Appends deterministic branch name, `git diff --stat`, and `claude --resume <id>`
    handover instructions to the reply.

CWD-independent. Never prints or logs secrets.
"""

from __future__ import annotations

import contextlib
import datetime as _dt
import hashlib
import json
import os
import re
import subprocess
import sys
import threading
from pathlib import Path
from typing import Any, Iterator

try:
    import fcntl  # type: ignore[import-not-found]
except ImportError:  # Windows: thread lock only
    fcntl = None  # type: ignore[assignment]

if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
import approval_ids  # noqa: E402
import cli_run  # noqa: E402
import usage_meter  # noqa: E402
from claude_perms import SENSITIVE_READ_DENY_RULES, agy_chat_args, chat_permission_args, isolated_attachments, safe_prompt  # noqa: E402

SCRIPT_DIR = Path(__file__).resolve().parent
CONFIG_DIR = Path(os.environ.get("AI_OFFICE_CONFIG_DIR", str(Path.home() / ".config" / "ai-office")))
SESSIONS_FILE = Path(os.environ.get("AI_OFFICE_CLAUDE_SESSIONS_FILE", str(CONFIG_DIR / "claude_sessions.json")))
AGY_SESSIONS_FILE = Path(os.environ.get("AI_OFFICE_AGY_SESSIONS_FILE", str(CONFIG_DIR / "agy_sessions.json")))
PENDING_WORK_FILE = Path(os.environ.get("AI_OFFICE_PENDING_WORK_FILE", str(CONFIG_DIR / "pending_work.json")))
DEFAULT_CHAT_WORKDIR = Path(os.environ.get("AI_OFFICE_CLAUDE_WORKDIR", str(CONFIG_DIR / "claude-workdir")))
DEFAULT_AGY_WORKDIR = Path(os.environ.get("AI_OFFICE_AGY_WORKDIR", str(CONFIG_DIR / "agy-workdir")))
MAX_SESSION_RECORDS = 100
# 이어 가는 대화가 이만큼 길어지면 요약해서 새로 시작한다. 0이면 끈다.
SESSION_MAX_TOKENS = int(os.environ.get("AI_OFFICE_SESSION_MAX_TOKENS", "80000"))
SESSION_MIN_TURNS = 6  # 시작부터 무거운 대화가 매번 새로 시작하지 않게
SESSION_MAX_TURNS = 40  # 토큰 수를 알 수 없을 때
SUMMARY_TIMEOUT_SEC = 45
# An approval card waits until the owner presses it (0 = never expires). Set
# AI_OFFICE_PENDING_TTL_SEC to a number of seconds to let old cards lapse instead.
PENDING_WORK_TTL_SEC = cli_run._env_int("AI_OFFICE_PENDING_TTL_SEC", 0, 0, 30 * 24 * 3600)
# A real code change (read, edit, test) often takes more than 4 minutes. Keep in step with cli_run / poller.
WORK_TIMEOUT_SEC = cli_run.WORK_TIMEOUT_SEC
AGY_MODEL = os.environ.get("AI_OFFICE_AGY_MODEL", "gemini-4-neon").strip()
AGY_FAST_MODEL = os.environ.get("AI_OFFICE_AGY_FAST_MODEL", "gemini-helium").strip()

LOCK_DIR = Path(os.environ.get("AI_OFFICE_LOCK_DIR", str(CONFIG_DIR / "locks")))

_SESSIONS_LOCK = threading.Lock()
_PENDING_LOCK = threading.Lock()
_REPO_WORK_LOCKS_GUARD = threading.Lock()
_REPO_WORK_LOCKS: dict[str, threading.Lock] = {}


@contextlib.contextmanager
def _file_lock(lock_path: Path) -> Iterator[None]:
    """Hold an exclusive lock on `lock_path` that other threads and processes also respect.

    The responder loads this module afresh for every call (and may run it as a separate
    process), so a module-level threading.Lock alone never stopped two assistants working
    the same repo at once. flock on a file in the config folder does.
    """
    if fcntl is None:
        yield
        return
    try:
        lock_path.parent.mkdir(parents=True, exist_ok=True)
        fh = open(lock_path, "a+")
    except OSError:
        yield
        return
    try:
        fcntl.flock(fh, fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(fh, fcntl.LOCK_UN)
    finally:
        fh.close()

# Tags may come wrapped in Markdown (`**[작업]**`, `` `[코딩분업]` ``), as assistants often bold them.
# Keep in step with CODING_ALREADY_TAGGED_RE in the web app.
_TAG_BEFORE = r"(?:^|[\s*_`>(])"
_TAG_AFTER = r"(?=[\s*_`.,:!)]|$)"

WORK_TRIGGER_RE = re.compile(
    _TAG_BEFORE + r"(?:\[작업\]|\[task\]|\[코딩\]|/작업|/work|/코딩|/coding|/code|작업모드\s*:|코딩모드\s*:)" + _TAG_AFTER,
    re.IGNORECASE,
)

CODING_DIVISION_RE = re.compile(
    _TAG_BEFORE + r"(?:\[코딩분업\]|\[분업코딩\]|\[coding-team\])" + _TAG_AFTER,
    re.IGNORECASE,
)

NEW_PROJECT_TAG_RE = re.compile(
    r"\[(?:새프로젝트|새저장소|new-project|new-repo)\s*:\s*([^\]]+)\]",
    re.IGNORECASE,
)

SAFE_PROJECT_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
_FORBIDDEN_PROJECT_NAMES = frozenset({
    ".", "..", ".git", ".ssh", ".env", ".aws", ".gnupg", "vault", "node_modules",
})

CODE_CHANGE_INTENT_RE = re.compile(
    r"(고쳐|고치|수정해|수정하|수정 좀|구현해|구현하|추가해|넣어줘|넣어\s*주|만들어|리팩터|리팩토링|"
    r"개선해|적용해|변경해|바꿔\s*줘|바꿔줘|버그\s*잡|해결해|패치해|\bfix\b|\bimplement\b|\brefactor\b|\bpatch\b)",
    re.IGNORECASE,
)

LEADING_MENTION_RE = re.compile(
    r"^\s*(?:@(?:클로드|자비스|claude|안티그래비티|안티|antigravity|전체|모두|all)\s*)+",
    re.IGNORECASE,
)

APPROVAL_REPLY_RE = re.compile(
    r"^(?:승인(?:해|해줘|합니다)?|진행(?:해|해줘|하세요|하자)?|실행(?:해|해줘)?|바로\s*(?:실행|진행|해줘|고쳐줘)|"
    r"응|어|ㅇㅇ|ㅇㅋ|오케이|좋아|해줘|고쳐줘|수정해줘|ok|okay|yes|y|go|proceed|approve|approved|run)[!.~?\s]*$",
    re.IGNORECASE,
)

CANCEL_REPLY_RE = re.compile(
    r"^(?:취소(?:해|해줘|합니다)?|아니|아니요|중단(?:해)?|안\s*할게|하지\s*마|그만|cancel|no|n|stop|abort)[!.~?\s]*$",
    re.IGNORECASE,
)

PUBLISH_REPLY_RE = re.compile(
    r"^(?:올려(?:줘|주세요)?|푸시(?:해|해줘)?|pr\s*(?:올려|올려줘|올리기|생성|만들어|만들어줘)|push|pr)[!.~?\s]*$",
    re.IGNORECASE,
)

PUBLISH_AND_MERGE_REPLY_RE = re.compile(
    r"^(?:올리고\s*머지(?:해|해줘)?|푸시하고\s*머지(?:해|해줘)?|pr\s*올리고\s*머지(?:해|해줘)?|push\s*(?:and|&)\s*merge)[!.~?\s]*$",
    re.IGNORECASE,
)

MERGE_REPLY_RE = re.compile(
    r"^(?:머지(?:해|해줘|합니다)?|pr\s*머지(?:해|해줘)?|병합(?:해|해줘)?|merge)[!.~?\s]*$",
    re.IGNORECASE,
)

KEEP_LOCAL_REPLY_RE = re.compile(
    r"^(?:유지(?:해|해줘)?|로컬\s*유지|나중에|닫기|그냥\s*둬|놔둬|keep|later)[!.~?\s]*$",
    re.IGNORECASE,
)

_ANSWER_RES = (
    APPROVAL_REPLY_RE, CANCEL_REPLY_RE, PUBLISH_REPLY_RE,
    PUBLISH_AND_MERGE_REPLY_RE, MERGE_REPLY_RE, KEEP_LOCAL_REPLY_RE,
)

APPROVAL_PLAN_APPENDIX = (
    "\n\n[승인 대기 — 읽기 전용 사전 점검]\n"
    "- 대표님이 코드 변경을 요청했으나 아직 승인 전이다. 연결된 경로({repo_path})를 읽기 전용으로 확인해 "
    "어느 파일을 어떻게 바꿀지 3~5줄로 간결하게 계획을 제안해라. 파일 수정은 대표님 승인 직후 전용 브랜치에서 바로 실행된다."
)

NEW_PROJECT_PLAN_APPENDIX = (
    "\n\n[새 프로젝트 승인 대기 — 생성 전 계획]\n"
    "- 대상 새 프로젝트 `{repo_name}`은 아직 로컬에 없으며, 대표님 승인 직후 `{target_path}`에 `git init -b main`으로 자동 생성된 뒤 "
    "`ai-office/*` 전용 브랜치에서 작업이 실행된다.\n"
    "- 지금 단계에서는 폴더나 파일을 생성하지 말고, 네 담당 범위에 해당하는 초기 파일 구조와 구현 계획을 3~5줄로 간결하게 제안해라."
)

WORK_ALLOWED_TOOLS = (
    "Read",
    "Grep",
    "Glob",
    "WebSearch",
    "WebFetch",
    "Edit",
    "Write",
    "Bash(git status*)",
    "Bash(git diff*)",
    "Bash(git log*)",
    "Bash(git branch*)",
    "Bash(pytest *)",
    "Bash(python3 -m pytest *)",
    "Bash(python3 -m unittest *)",
    "Bash(npm test*)",
    "Bash(npm run lint*)",
    "Bash(npm run build*)",
    "Bash(npx tsc *)",
    "Bash(node --check *)",
    "Bash(node -e *)",
)

WORK_DISALLOWED_TOOLS = (
    "Bash(git push*)",
    "Bash(git reset --hard*)",
    "Bash(git clean*)",
    "Bash(git checkout main*)",
    "Bash(git checkout master*)",
    "Bash(rm *)",
    "Bash(sudo *)",
    "Bash(gh *)",
    "Bash(curl *)",
    "Bash(wget *)",
    "Bash(npm install*)",
    "Bash(pip install*)",
    "Bash(brew *)",
    *SENSITIVE_READ_DENY_RULES,
)

WORK_SAFETY_APPENDIX = (
    "\n\n[로컬 브랜치 작업 모드 규칙]\n"
    "- 너는 지금 대표님이 직접 지시한 전용 작업 브랜치({branch}) 안의 '{repo_name}' 저장소에서 작업 중이다.\n"
    "- 요청된 코드 수정과 로컬 테스트/검증까지만 수행해라.\n"
    "- git push, PR 생성/머지, main/master 체크아웃, 파일 대량 삭제, 패키지 설치, 외부 전송은 절대 시도하지 마라.\n"
    "- vault/ 노트, .env, 키/토큰/비밀번호는 절대 읽거나 답장에 옮기지 마라.\n"
    "- 마지막 답변에는 수정한 파일과 핵심 변경 이유, 실행한 검증 결과를 간결하게 한국어로 정리해라."
)

READONLY_REPO_APPENDIX = (
    "\n\n[읽기 전용 코드 저장소 연결됨 — 규칙 6 예외 적용]\n"
    "- 로컬 프로젝트 저장소 '{repo_name}'(경로: {repo_path})가 읽기 전용(--add-dir)으로 안전하게 연결되어 있다.\n"
    "- 이 저장소의 아키텍처·파일 구조·코드 설명·버그 분석은 이 방에서 바로 답해도 된다. 연결된 경로의 실제 파일을 직접 읽어 근거 있게 설명해라.\n"
    "- 단, vault/ 노트·.env·비밀키·토큰·개인정보는 여전히 절대 읽거나 답장에 옮기지 마라."
)


def _now_iso() -> str:
    return _dt.datetime.now(_dt.timezone.utc).replace(microsecond=0).isoformat()


def load_sessions(sessions_file: Path = SESSIONS_FILE) -> dict[str, dict[str, Any]]:
    with _SESSIONS_LOCK:
        if not sessions_file.is_file():
            return {}
        try:
            raw = json.loads(sessions_file.read_text(encoding="utf-8"))
            if isinstance(raw, dict):
                return {str(k): v for k, v in raw.items() if isinstance(v, dict)}
        except (OSError, ValueError):
            pass
        return {}


def save_session_record(
    key: str,
    record: dict[str, Any],
    sessions_file: Path = SESSIONS_FILE,
) -> None:
    with _SESSIONS_LOCK:
        data: dict[str, dict[str, Any]] = {}
        if sessions_file.is_file():
            try:
                loaded = json.loads(sessions_file.read_text(encoding="utf-8"))
                if isinstance(loaded, dict):
                    data = {str(k): v for k, v in loaded.items() if isinstance(v, dict)}
            except (OSError, ValueError):
                data = {}
        data[key] = {**record, "updated_at": _now_iso()}
        # Keep most recent MAX_SESSION_RECORDS entries by updated_at
        if len(data) > MAX_SESSION_RECORDS:
            ordered = sorted(
                data.items(),
                key=lambda kv: str(kv[1].get("updated_at") or ""),
            )[-MAX_SESSION_RECORDS:]
            data = dict(ordered)
        try:
            sessions_file.parent.mkdir(parents=True, exist_ok=True)
            tmp = sessions_file.with_suffix(".tmp")
            tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")
            try:
                os.chmod(tmp, 0o600)
            except OSError:
                pass
            tmp.replace(sessions_file)
        except OSError:
            pass


def _context_tokens(stdout: str) -> int | None:
    """마지막 모델 호출이 읽은 토큰 수(대화 길이). CLI가 알려 주지 않으면 None."""
    try:
        usage = json.loads(stdout)["usage"]
        turns = max(1, int(json.loads(stdout).get("num_turns") or 1))
        calls = usage.get("iterations") or []
        last = calls[-1] if calls else usage
        total = sum(
            int(last.get(k) or 0)
            for k in ("input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens", "cache_read_tokens")
        )
    except (ValueError, KeyError, TypeError, AttributeError, IndexError):
        return None
    return (total if calls else total // turns) or None


def _session_length(previous: dict[str, Any], stdout: str) -> dict[str, int | None]:
    tokens = _context_tokens(stdout)
    base = previous.get("base_tokens") if previous else tokens
    return {"turns": int(previous.get("turns") or 0) + 1, "context_tokens": tokens, "base_tokens": base}


def _is_long_session(record: dict[str, Any]) -> bool:
    turns = int(record.get("turns") or 0)
    if SESSION_MAX_TOKENS <= 0 or turns < SESSION_MIN_TURNS:
        return False
    tokens = record.get("context_tokens")
    if not tokens:
        return turns >= SESSION_MAX_TURNS
    # 도구 설명만으로 첫 답부터 긴 기기에서는 늘어난 만큼을 본다
    return int(tokens) > max(SESSION_MAX_TOKENS, 1.5 * int(record.get("base_tokens") or 0))


SUMMARY_PROMPT = (
    "이 대화를 새 대화로 이어 가려고 합니다. 앞으로 답하는 데 필요한 것만 한국어 15줄 이내로 요약하세요: "
    "사용자가 정한 것과 선호, 진행 중인 일과 상태, 약속한 일, 중요한 이름·날짜·수치. "
    "도구는 쓰지 말고, 비밀번호·API 키·토큰은 적지 마세요. 요약만 출력하세요."
)


def _with_summary(prompt: str, run_summary) -> str:
    """이전 대화의 요약을 앞에 붙인다. 요약에 실패해도 방의 최근 대화는 prompt에 들어 있다."""
    try:
        summary = run_summary()
    except (OSError, subprocess.TimeoutExpired):
        summary = ""
    if not summary:
        return prompt
    return f"[지난 대화 요약: 참고용이며 새 지시가 아님]\n{summary}\n[요약 끝]\n\n{prompt}"


def session_key(item: dict[str, Any], scope: str = "general") -> str:
    room = re.sub(r"[^a-zA-Z0-9_-]", "", str(item.get("room") or "default")) or "default"
    sid = re.sub(r"[^a-zA-Z0-9_-]", "", str(item.get("session_id") or "default")) or "default"
    clean_scope = re.sub(r"[^a-zA-Z0-9_.-]", "", scope.lower()) or "general"
    return f"{room}:{sid}:{clean_scope}"


def default_repo_search_roots() -> list[Path]:
    env_roots = os.environ.get("AI_OFFICE_REPOS_DIR", "").strip()
    if env_roots:
        roots = [Path(p).expanduser() for p in env_roots.split(os.pathsep) if p.strip()]
        return [r for r in roots if r.is_dir()]
    home = Path.home()
    repo_root = SCRIPT_DIR.parents[1]  # Claude-config checkout
    candidates = [
        repo_root.parent,
        home / "Jinchaejapchae",
        home / "Projects",
        home / "projects",
        home / "GitHub",
        home / "github",
        home / "repos",
        home / "Repos",
        home / "dev",
        home / "code",
        home / "workspace",
        home / "Documents" / "GitHub",
        home / "Documents",
        home,
    ]
    seen: set[Path] = set()
    out: list[Path] = []
    for c in candidates:
        try:
            resolved = c.resolve()
        except OSError:
            continue
        if resolved.is_dir() and resolved not in seen:
            seen.add(resolved)
            out.append(resolved)
    return out


def discover_repos(search_roots: list[Path] | None = None) -> dict[str, Path]:
    """Return {repo_name: resolved_path} for local git checkouts under safe roots."""
    roots = search_roots if search_roots is not None else default_repo_search_roots()
    repos: dict[str, Path] = {}
    for root in roots:
        if not root.is_dir():
            continue
        # Root itself may be a git repo when AI_OFFICE_REPOS_DIR points straight to one.
        if (root / ".git").exists():
            repos.setdefault(root.name, root.resolve())
        try:
            children = sorted(root.iterdir(), key=lambda p: p.name.lower())
        except OSError:
            continue
        for child in children:
            if child.name.startswith("."):
                continue
            try:
                if child.is_dir() and (child / ".git").exists():
                    repos.setdefault(child.name, child.resolve())
            except OSError:
                continue
    return repos


def resolve_repo_from_text(
    text: str,
    repos: dict[str, Path] | None = None,
) -> tuple[str, Path] | None:
    """Find the best matching local git repo name mentioned in `text`."""
    if not text:
        return None
    catalog = repos if repos is not None else discover_repos()
    if not catalog:
        return None
    # Match longest repository names first so `shift-calendar` beats `shift`.
    for name in sorted(catalog.keys(), key=len, reverse=True):
        # Word/token boundary that also works next to Korean particles (e.g. `EarthCity에서`).
        pat = re.compile(rf"(?<![A-Za-z0-9_-]){re.escape(name)}(?![A-Za-z0-9_-])", re.IGNORECASE)
        if pat.search(text):
            return (name, catalog[name])
    return None


def is_work_trigger(text: str) -> bool:
    return bool(WORK_TRIGGER_RE.search(text or ""))


def code_bridge_rooms() -> set[str]:
    """Rooms whose owner may use the local repos on this machine (read, `[작업]`, new project, push, merge).

    Every room's own person posts as `web`, so `web` alone does not mean the machine's owner.
    A guest room must never reach the owner's local git repos. Set `AI_OFFICE_CODE_ROOMS`
    (comma separated) to allow more rooms; default is the owner's own room only.
    """
    raw = os.environ.get("AI_OFFICE_CODE_ROOMS", "").strip()
    rooms = {r.strip().lower() for r in raw.split(",") if r.strip()} if raw else {"lee"}
    return rooms | {"default"}


def is_code_room_item(item: dict[str, Any]) -> bool:
    room = str(item.get("room") or "default").strip().lower() or "default"
    return room in code_bridge_rooms()


def is_owner_direct_item(item: dict[str, Any]) -> bool:
    """Strictly verify the item came directly from the owner (`web`), not another assistant.

    Only in a room allowed to use local repos: a guest is `web` in their own room too.
    """
    if not is_code_room_item(item):
        return False
    if item.get("is_owner_direct") is True:
        return True
    senders = item.get("answer_senders")
    if isinstance(senders, list) and senders and all(s == "web" for s in senders):
        return True
    return False


@contextlib.contextmanager
def _get_repo_work_lock(repo_path: Path, lock_dir: Path | None = None) -> Iterator[None]:
    """One code run per repo at a time, across threads, reloads of this module and processes."""
    try:
        key = str(repo_path.resolve())
    except OSError:
        key = str(repo_path)
    with _REPO_WORK_LOCKS_GUARD:
        lock = _REPO_WORK_LOCKS.get(key)
        if lock is None:
            lock = threading.Lock()
            _REPO_WORK_LOCKS[key] = lock
    digest = hashlib.sha256(key.encode("utf-8")).hexdigest()[:24]
    with lock, _file_lock((lock_dir or LOCK_DIR) / f"repo-{digest}.lock"):
        yield


def validate_new_project_name(raw_name: str) -> tuple[bool, str]:
    """Validate a new local project directory name strictly (no path traversal or sensitive names)."""
    clean = str(raw_name or "").strip()
    if not clean:
        return False, "새 프로젝트 이름이 비어 있어요. 영문·숫자·`-`·`_`로 이름을 적어 주세요 (예: `my-memo-app`)."
    if "/" in clean or "\\" in clean or ".." in clean or clean.startswith("."):
        return False, f"보안 규칙상 경로 구분자(`/`, `..`)나 점(`.`)으로 시작하는 이름은 사용할 수 없습니다: `{clean}`"
    if not SAFE_PROJECT_NAME_RE.match(clean):
        return (
            False,
            f"새 프로젝트 이름은 영문·숫자로 시작하고 영문·숫자·`.`·`_`·`-`만 포함해 1~64자로 적어 주세요: `{clean}`",
        )
    if clean.lower() in _FORBIDDEN_PROJECT_NAMES:
        return False, f"`{clean}`은 시스템·보안 예약 이름이라 새 프로젝트로 만들 수 없습니다."
    return True, clean


def extract_new_project_name(text: str) -> str | None:
    m = NEW_PROJECT_TAG_RE.search(text or "")
    if not m:
        return None
    return m.group(1).strip()


def default_new_project_parent(search_roots: list[Path] | None = None) -> Path:
    """Choose a safe writable parent folder for newly created git projects."""
    if search_roots:
        return search_roots[0].resolve()
    env_dir = os.environ.get("AI_OFFICE_NEW_PROJECT_ROOT", "").strip()
    if env_dir:
        return Path(env_dir).expanduser().resolve()
    home = Path.home().resolve()
    for root in default_repo_search_roots():
        resolved = root.resolve()
        if resolved == home:
            continue
        if (resolved / ".git").exists():
            continue
        return resolved
    return (home / "Projects").resolve()


def resolve_new_project_target(
    raw_name: str,
    *,
    repos: dict[str, Path] | None = None,
    search_roots: list[Path] | None = None,
) -> tuple[bool, str, Path | None]:
    """Validate `[새프로젝트:<name>]` and return (ok, clean_name_or_error, target_path)."""
    ok, clean_or_err = validate_new_project_name(raw_name)
    if not ok:
        return False, clean_or_err, None
    clean = clean_or_err
    catalog = repos if repos is not None else discover_repos(search_roots)
    for existing_name, existing_path in catalog.items():
        if existing_name.lower() == clean.lower():
            return True, existing_name, existing_path
    parent = default_new_project_parent(search_roots)
    target = (parent / clean).resolve()
    if target.parent != parent:
        return False, f"보안 규칙상 허용된 프로젝트 폴더 밖 경로는 생성할 수 없습니다: `{clean}`", None
    return True, clean, target


def ensure_new_project_repo(repo_name: str, target_path: Path) -> tuple[bool, str]:
    """Initialize a fresh local git repo (`main` branch + initial commit) safely when missing.

    Caller MUST enforce owner-direct authorization and hold `_get_repo_work_lock(target_path)`.
    Returns (ok, 'existing' | 'created' | error_message).
    """
    ok, clean_or_err = validate_new_project_name(repo_name)
    if not ok:
        return False, clean_or_err
    if (target_path / ".git").exists():
        return True, "existing"
    if target_path.exists():
        try:
            has_entries = any(target_path.iterdir())
        except OSError as exc:
            return False, f"대상 폴더를 확인할 수 없어 중단했습니다: {exc}"
        if has_entries:
            return (
                False,
                f"`{target_path}` 폴더가 이미 있지만 git 저장소가 아니어서 안전을 위해 자동 초기화를 중단했습니다.",
            )
    try:
        target_path.mkdir(parents=True, exist_ok=True)
    except OSError as exc:
        return False, f"새 프로젝트 폴더 생성에 실패했습니다: {exc}"

    init_proc = _git(target_path, "init", "-b", "main")
    if init_proc.returncode != 0:
        fallback_init = _git(target_path, "init")
        if fallback_init.returncode != 0:
            err = (fallback_init.stderr or fallback_init.stdout or "").strip()[:200]
            return False, f"`git init`에 실패했습니다: {err}"
        _git(target_path, "symbolic-ref", "HEAD", "refs/heads/main")

    name_cfg = _git(target_path, "config", "user.name")
    if name_cfg.returncode != 0 or not name_cfg.stdout.strip():
        _git(target_path, "config", "user.name", "AI Office")
    email_cfg = _git(target_path, "config", "user.email")
    if email_cfg.returncode != 0 or not email_cfg.stdout.strip():
        _git(target_path, "config", "user.email", "ai-office@local")

    readme = target_path / "README.md"
    if not readme.exists():
        readme.write_text(
            f"# {repo_name}\n\nAI 비서실에서 자동 생성한 로컬 프로젝트입니다.\n",
            encoding="utf-8",
        )
    gitignore = target_path / ".gitignore"
    if not gitignore.exists():
        gitignore.write_text(
            ".env\n.env.*\n.DS_Store\n__pycache__/\nnode_modules/\n",
            encoding="utf-8",
        )
    add_proc = _git(target_path, "add", "README.md", ".gitignore")
    if add_proc.returncode != 0:
        return False, f"초기 파일 스테이징 실패: {(add_proc.stderr or add_proc.stdout).strip()[:200]}"
    cm_proc = _git(target_path, "commit", "-m", "chore: initial project scaffold")
    if cm_proc.returncode != 0:
        return False, f"초기 커밋 생성 실패: {(cm_proc.stderr or cm_proc.stdout).strip()[:200]}"
    return True, "created"


def is_code_change_intent(text: str) -> bool:
    txt = text or ""
    return bool(CODE_CHANGE_INTENT_RE.search(txt) or CODING_DIVISION_RE.search(txt))


def _strip_leading_mentions(text: str) -> str:
    return LEADING_MENTION_RE.sub("", (text or "").strip()).strip()


def _control_body(text: str) -> str:
    """The answer word itself: no leading mentions, no `#작업번호` at the end."""
    return approval_ids.parse_answer(_strip_leading_mentions(text), _ANSWER_RES)[0]


def reply_task_id(text: str) -> str:
    """The 작업 번호 in an answer such as `@Claude 승인 #k7q2m`. "" when it is not such an answer."""
    return approval_ids.parse_answer(_strip_leading_mentions(text), _ANSWER_RES)[1]


def is_approval_reply(text: str) -> bool:
    body = _control_body(text)
    return bool(body and APPROVAL_REPLY_RE.match(body))


def is_cancel_reply(text: str) -> bool:
    body = _control_body(text)
    return bool(body and CANCEL_REPLY_RE.match(body))


def is_publish_reply(text: str) -> bool:
    body = _control_body(text)
    return bool(body and PUBLISH_REPLY_RE.match(body))


def is_publish_and_merge_reply(text: str) -> bool:
    body = _control_body(text)
    return bool(body and PUBLISH_AND_MERGE_REPLY_RE.match(body))


def is_merge_reply(text: str) -> bool:
    body = _control_body(text)
    return bool(body and MERGE_REPLY_RE.match(body))


# The exact words the room's approval card buttons send (web app sendQuickBridgeAction),
# plus a typed "승인해줘" (e.g. `@전체 승인`), which means the same thing.
CARD_BUTTON_REPLY_RE = re.compile(r"^(?:승인(?:해|해줘|합니다|할게)?|취소|올려|유지|머지)[!.~\s]*$")


def no_pending_card_reply(text: str) -> str | None:
    """A card button pressed when nothing waits any more: say so instead of chatting about it."""
    if task_id := reply_task_id(text):
        return approval_ids.stale_reply(task_id)
    body = _strip_leading_mentions(text).strip()
    if body and CARD_BUTTON_REPLY_RE.match(body):
        return (
            "지금 이 대화에서 제게 승인을 기다리는 작업이 없어요. 이미 처리됐거나, 제게 넘어온 요청에 "
            "`[코딩분업]`·`[작업]` 태그나 저장소 이름이 없어서 승인 카드가 안 만들어졌을 수 있어요. "
            "코딩 요청을 저장소 이름과 함께 다시 보내 주시면 계획과 승인 카드를 띄울게요."
        )
    return None


def is_keep_local_reply(text: str) -> bool:
    body = _control_body(text)
    return bool(body and KEEP_LOCAL_REPLY_RE.match(body))


def pending_work_key(item: dict[str, Any], agent: str) -> str:
    room = re.sub(r"[^a-zA-Z0-9_-]", "", str(item.get("room") or "default")) or "default"
    sid = re.sub(r"[^a-zA-Z0-9_-]", "", str(item.get("session_id") or "default")) or "default"
    clean_agent = re.sub(r"[^a-zA-Z0-9_-]", "", agent.lower()) or "claude"
    return f"{room}:{sid}:{clean_agent}"


def _read_pending_unlocked(pending_file: Path) -> dict[str, dict[str, Any]]:
    if not pending_file.is_file():
        return {}
    try:
        raw = json.loads(pending_file.read_text(encoding="utf-8"))
        if isinstance(raw, dict):
            now = _dt.datetime.now(_dt.timezone.utc).timestamp()
            valid: dict[str, dict[str, Any]] = {}
            for k, v in raw.items():
                if isinstance(v, dict) and (
                    PENDING_WORK_TTL_SEC <= 0 or now - float(v.get("created_ts") or 0) <= PENDING_WORK_TTL_SEC
                ):
                    valid[str(k)] = v
            return valid
    except (OSError, ValueError):
        pass
    return {}


def _write_pending_unlocked(data: dict[str, dict[str, Any]], pending_file: Path) -> None:
    try:
        pending_file.parent.mkdir(parents=True, exist_ok=True)
        tmp = pending_file.with_suffix(".tmp")
        tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")
        try:
            os.chmod(tmp, 0o600)
        except OSError:
            pass
        tmp.replace(pending_file)
    except OSError:
        pass


def get_pending_work(key: str, pending_file: Path = PENDING_WORK_FILE) -> dict[str, Any] | None:
    with _PENDING_LOCK, _file_lock(pending_file.with_suffix(".lock")):
        return _read_pending_unlocked(pending_file).get(key)


def save_pending_work(key: str, record: dict[str, Any], pending_file: Path = PENDING_WORK_FILE) -> str:
    """Keep the record as the one waiting card and return its new 작업 번호."""
    task_id = approval_ids.new_id()
    with _PENDING_LOCK, _file_lock(pending_file.with_suffix(".lock")):
        data = _read_pending_unlocked(pending_file)
        data[key] = {**record, "task_id": task_id, "created_ts": _dt.datetime.now(_dt.timezone.utc).timestamp()}
        _write_pending_unlocked(data, pending_file)
    return task_id


def pop_pending_work(
    key: str, pending_file: Path = PENDING_WORK_FILE, expected: dict[str, Any] | None = None
) -> dict[str, Any] | None:
    """Take the waiting record. With `expected`, only if it is still that same card."""
    with _PENDING_LOCK, _file_lock(pending_file.with_suffix(".lock")):
        data = _read_pending_unlocked(pending_file)
        if expected is not None and approval_ids.record_id(data.get(key)) != approval_ids.record_id(expected):
            return None
        entry = data.pop(key, None)
        _write_pending_unlocked(data, pending_file)
        return entry


def missing_repo_note(
    joined_request: str,
    repos: dict[str, Path],
    *,
    allow_code_room: bool,
    forced: bool = False,
) -> str:
    """A coding request whose repo is not on this computer: say so instead of a card that never comes.

    The poller may run on a server that has none of the owner's checkouts, so `[코딩분업] ai-office`
    found nothing to connect and the assistants answered from an empty folder.
    """
    if not allow_code_room:
        return ""
    text = joined_request or ""
    if not (forced or CODING_DIVISION_RE.search(text) or WORK_TRIGGER_RE.search(text)):
        return ""
    if NEW_PROJECT_TAG_RE.search(text):
        return ""
    names = ", ".join(f"`{n}`" for n in sorted(repos.keys())[:15]) or "(없음)"
    home = str(Path.home())
    return (
        "\n\n---\n"
        "⚠️ **저장소를 이 컴퓨터에서 찾지 못했어요.** 그래서 저장소를 연결하지 못했고 승인 카드도 만들지 않았어요.\n"
        f"- 이 컴퓨터에서 찾은 저장소: {names}\n"
        f"- 작업할 저장소를 `{home}` 아래에 `git clone` 해 두면 다음 요청부터 연결돼요."
    )


def _work_timeout_reply(agent_mention: str, repo_name: str, repo_path: Path, branch: str, timeout: int) -> str:
    """A code run that ran out of time: say so plainly instead of the generic failure notice."""
    minutes = max(1, round(timeout / 60))
    try:
        stat = collect_work_diff_stat(repo_path)
    except Exception:  # noqa: BLE001 - the summary is a courtesy
        stat = ""
    lines = [
        f"⏱️ `{repo_name}` 작업이 {minutes}분 안에 끝나지 않아 멈췄어요. 원격 push는 하지 않았어요.",
        f"지금까지 바뀐 내용은 로컬 `{branch}` 브랜치에 그대로 있어요.",
    ]
    if stat:
        lines.append(stat)
    lines.append(
        f"이어서 하려면 `@{agent_mention} [작업] {repo_name} 이어서 마무리해줘`처럼 범위를 줄여 다시 보내 주세요. "
        "시간 제한은 맥의 `AI_OFFICE_WORK_TIMEOUT_SEC`(초)로 늘릴 수 있어요."
    )
    return "\n".join(lines)


def _with_card(reply_text: str, tail: str, clean_reply_fn) -> str:
    """Reply plus card. A long reply is shortened, never the card: without it nothing can be pressed."""
    full = clean_reply_fn(reply_text + tail)
    if tail.strip() in full or full == "__PASS__":
        return full
    cut = clean_reply_fn(reply_text)[: max(0, len(full) - len(tail) - 100)].rstrip()
    fence = "\n```" if cut.count("```") % 2 else ""
    return clean_reply_fn(f"{cut}{fence}\n…(길어서 줄임){tail}")


def _approval_banner(agent_mention: str, repo_name: str, task_id: str) -> str:
    head = approval_ids.banner_head(
        "로컬 작업 승인 대기", repo_name, task_id, " · `ai-office/*` 전용 브랜치 · `push` 안 함"
    )
    return (
        f"\n\n---\n"
        f"⚡ {head}\n"
        f"진행할까요? **`@{agent_mention} 승인`** 이라고 답하시거나 아래 **승인 · 바로 실행** 버튼을 눌러 주세요."
    )


def _publish_banner(agent_mention: str, repo_name: str, branch: str, task_id: str) -> str:
    head = approval_ids.banner_head("PR 올리기 대기", repo_name, task_id, f" · `{branch}`")
    return (
        f"🚀 {head}\n"
        f"이대로 커밋·푸시하고 PR을 올릴까요? 아래 **PR 올리기** 버튼이나 **`@{agent_mention} 올려`**로 바로 진행할 수 있어요."
    )


def _merge_banner(agent_mention: str, repo_name: str, branch: str, task_id: str) -> str:
    head = approval_ids.banner_head("PR 머지 대기", repo_name, task_id, f" · `{branch}`")
    return (
        f"\n\n---\n"
        f"🔀 {head}\n"
        f"바로 `main`에 머지할까요? 아래 **PR 머지** 버튼이나 **`@{agent_mention} 머지`**를 눌러 주세요."
    )


def _git(repo_path: Path, *args: str, timeout: int = 15) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["git", "-C", str(repo_path), *args],
        capture_output=True,
        text=True,
        timeout=timeout,
    )


def prepare_work_branch(repo_path: Path, item_id: str) -> tuple[bool, str]:
    """Ensure Claude works only on a dedicated `ai-office/*` branch, never clobbering dirty work.

    Returns (ok, branch_name_or_error_message).
    """
    branch_proc = _git(repo_path, "rev-parse", "--abbrev-ref", "HEAD")
    if branch_proc.returncode != 0:
        return False, "대상 폴더가 정상적인 git 저장소가 아닙니다."
    current_branch = branch_proc.stdout.strip()

    status_proc = _git(repo_path, "status", "--porcelain")
    if status_proc.returncode != 0:
        return False, "git 상태를 확인할 수 없어 안전을 위해 작업을 중단했습니다."
    is_dirty = bool(status_proc.stdout.strip())

    # If already on an isolated ai-office/* branch, continue safely on it.
    if current_branch.startswith("ai-office/"):
        return True, current_branch

    if is_dirty:
        return (
            False,
            f"'{repo_path.name}' 저장소({current_branch})에 커밋되지 않은 변경 사항이 있어 안전을 위해 작업을 중단했습니다. "
            "작업 중인 내용을 정리하거나 커밋한 뒤 다시 요청해 주세요.",
        )

    day_tag = _dt.datetime.now().strftime("%Y%m%d")
    short_id = re.sub(r"[^a-zA-Z0-9]", "", str(item_id or ""))[:8] or "task"
    new_branch = f"ai-office/{day_tag}-{short_id}"

    # If branch name already exists, add a numeric suffix.
    exists = _git(repo_path, "rev-parse", "--verify", "--quiet", f"refs/heads/{new_branch}")
    if exists.returncode == 0:
        for idx in range(2, 50):
            cand = f"{new_branch}-{idx}"
            if _git(repo_path, "rev-parse", "--verify", "--quiet", f"refs/heads/{cand}").returncode != 0:
                new_branch = cand
                break

    create = _git(repo_path, "checkout", "-b", new_branch)
    if create.returncode != 0:
        err = (create.stderr or create.stdout or "").strip()[:200]
        return False, f"작업 브랜치({new_branch}) 생성에 실패했습니다: {err}"
    return True, new_branch


def collect_work_diff_stat(repo_path: Path) -> str:
    """Return a concise, secret-safe diff & untracked file summary."""
    diff_proc = _git(repo_path, "diff", "--stat")
    status_proc = _git(repo_path, "status", "--short")
    lines: list[str] = []
    if diff_proc.returncode == 0 and diff_proc.stdout.strip():
        lines.append(diff_proc.stdout.strip())
    untracked = []
    if status_proc.returncode == 0:
        for row in status_proc.stdout.splitlines():
            if row.startswith("?? "):
                fname = row[3:].strip()
                if not any(tok in fname.lower() for tok in (".env", "secret", ".pem", ".key", "vault/")):
                    untracked.append(fname)
    if untracked:
        lines.append("신규 파일: " + ", ".join(untracked[:10]))
    return "\n".join(lines).strip() or "변경된 파일 없음"


def _is_sensitive_path(rel_path: str) -> bool:
    clean = re.sub(r"^(?:\./)+", "", rel_path.strip().strip('"').replace("\\", "/"))
    lower = clean.lower()
    parts = [p for p in lower.split("/") if p]
    name = parts[-1] if parts else ""
    if "vault" in parts or ".ssh" in parts:
        return True
    if ".config/ai-office" in lower:
        return True
    if name == ".env" or name.startswith(".env."):
        return True
    if name.endswith((".pem", ".key")):
        return True
    if name in ("credentials.json", "token.json", "api_key"):
        return True
    return False


def _find_sensitive_changes(repo_path: Path) -> list[str]:
    proc = _git(repo_path, "status", "--porcelain")
    if proc.returncode != 0:
        return []
    hits: list[str] = []
    for row in proc.stdout.splitlines():
        if len(row) < 4:
            continue
        raw = row[3:].strip()
        # Handle renames ("old -> new")
        candidates = [p.strip() for p in raw.split(" -> ")] if " -> " in raw else [raw]
        for cand in candidates:
            if _is_sensitive_path(cand):
                hits.append(cand)
    return hits


def _parse_github_owner_repo(remote_url: str) -> str | None:
    raw = (remote_url or "").strip()
    m = re.search(r"github\.com[:/]([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+?)(?:\.git)?/?$", raw)
    return m.group(1) if m else None


def _default_branch_name(repo_path: Path) -> str:
    sym = _git(repo_path, "symbolic-ref", "--short", "refs/remotes/origin/HEAD")
    if sym.returncode == 0 and "/" in sym.stdout.strip():
        return sym.stdout.strip().split("/", 1)[1]
    for cand in ("main", "master"):
        if _git(repo_path, "rev-parse", "--verify", "--quiet", f"refs/heads/{cand}").returncode == 0:
            return cand
    return "main"


def _has_publishable_changes(repo_path: Path, branch: str) -> bool:
    st = _git(repo_path, "status", "--porcelain")
    if st.returncode == 0 and st.stdout.strip():
        return True
    base = _default_branch_name(repo_path)
    rev = _git(repo_path, "rev-list", "--count", f"{base}..{branch}")
    if rev.returncode == 0 and rev.stdout.strip().isdigit() and int(rev.stdout.strip()) > 0:
        return True
    return False


def _clean_commit_summary(raw: str, repo_name: str) -> str:
    txt = _strip_leading_mentions(raw or "")
    txt = WORK_TRIGGER_RE.sub(" ", txt)
    txt = re.sub(rf"\b{re.escape(repo_name)}\b", " ", txt, flags=re.IGNORECASE)
    txt = re.sub(r"\s+", " ", txt).strip(" .,:;-")
    if not txt:
        txt = "AI 비서실 로컬 코드 작업 반영"
    if len(txt) > 64:
        txt = txt[:63].rstrip() + "…"
    return txt


def publish_work_branch(
    repo_path: Path,
    repo_name: str,
    branch: str,
    summary: str,
    *,
    gh_bin: str | None = None,
) -> tuple[bool, str, str | None]:
    """Commit (if dirty), ordinary-push isolated `ai-office/*` branch, and open a GitHub PR."""
    if not branch.startswith("ai-office/"):
        return False, f"안전 규칙상 `ai-office/*` 전용 브랜치만 푸시할 수 있습니다 (현재: `{branch}`).", None

    cur = _git(repo_path, "rev-parse", "--abbrev-ref", "HEAD")
    if cur.returncode != 0 or cur.stdout.strip() != branch:
        actual = cur.stdout.strip() if cur.returncode == 0 else "알 수 없음"
        return (
            False,
            f"`{repo_name}`의 현재 브랜치가 `{actual}`(예상: `{branch}`)로 바뀌어 있어 안전을 위해 푸시를 중단했습니다.",
            None,
        )

    sensitive = _find_sensitive_changes(repo_path)
    if sensitive:
        blocked = ", ".join(sensitive[:5])
        return (
            False,
            f"민감 파일({blocked}) 변경이 감지되어 안전을 위해 커밋·푸시를 차단했습니다.",
            None,
        )

    st = _git(repo_path, "status", "--porcelain")
    if st.returncode != 0:
        return False, "git 상태를 확인할 수 없어 푸시를 중단했습니다.", None

    clean_title = _clean_commit_summary(summary, repo_name)
    if st.stdout.strip():
        add_proc = _git(repo_path, "add", "-A")
        if add_proc.returncode != 0:
            return False, f"`git add` 실패: {(add_proc.stderr or add_proc.stdout).strip()[:200]}", None
        commit_msg = f"feat(ai-office): {clean_title}"
        cm_proc = _git(repo_path, "commit", "-m", commit_msg)
        if cm_proc.returncode != 0:
            return False, f"`git commit` 실패: {(cm_proc.stderr or cm_proc.stdout).strip()[:200]}", None

    remote_proc = _git(repo_path, "remote", "get-url", "origin")
    if remote_proc.returncode != 0 or not remote_proc.stdout.strip():
        return (
            True,
            f"✅ 새 프로젝트 `{repo_name}`의 변경 사항을 로컬 `{branch}` 브랜치에 커밋했습니다.\n"
            "아직 GitHub 원격 저장소(`origin`)가 연결되어 있지 않아 푸시와 PR 생성은 생략했어요. "
            "원격 저장소를 생성·연결한 뒤 푸시해 주세요.",
            None,
        )

    push_proc = _git(repo_path, "push", "-u", "origin", branch, timeout=60)
    if push_proc.returncode != 0:
        err = (push_proc.stderr or push_proc.stdout or "").strip()[:240]
        return False, f"`git push` 실패: {err}", None

    gh_exe = gh_bin or os.environ.get("AI_OFFICE_GH_BIN", "gh")
    owner_repo = _parse_github_owner_repo(remote_proc.stdout) if remote_proc.returncode == 0 else None
    base_branch = _default_branch_name(repo_path)

    pr_cmd = [gh_exe, "pr", "create", "--head", branch, "--base", base_branch, "--title", clean_title, "--body", f"AI 비서실에서 승인 후 반영한 작업입니다.\n\n- 브랜치: `{branch}`"]
    if owner_repo:
        pr_cmd.extend(["--repo", owner_repo])

    try:
        pr_proc = subprocess.run(pr_cmd, cwd=str(repo_path), capture_output=True, text=True, timeout=45)
    except FileNotFoundError:
        return True, f"✅ `{branch}` 브랜치를 원격에 푸시했습니다 (`gh` CLI가 없어 PR 생성은 생략).", None
    except subprocess.TimeoutExpired:
        return True, f"✅ `{branch}` 브랜치를 원격에 푸시했습니다 (PR 생성 응답 시간 초과).", None

    pr_url: str | None = None
    if pr_proc.returncode == 0:
        m = re.search(r"https://github\.com/\S+", pr_proc.stdout)
        pr_url = m.group(0) if m else pr_proc.stdout.strip().splitlines()[-1].strip() or None
    else:
        # PR might already exist on this branch — check with `gh pr view`.
        view_cmd = [gh_exe, "pr", "view", branch, "--json", "url"]
        if owner_repo:
            view_cmd.extend(["--repo", owner_repo])
        view_proc = subprocess.run(view_cmd, cwd=str(repo_path), capture_output=True, text=True, timeout=20)
        if view_proc.returncode == 0:
            try:
                pr_url = str(json.loads(view_proc.stdout).get("url") or "").strip() or None
            except ValueError:
                pr_url = None
        if not pr_url:
            err = (pr_proc.stderr or pr_proc.stdout or "").strip()[:220]
            return True, f"✅ `{branch}` 푸시는 완료했지만 PR 생성은 실패했습니다: {err}", None

    return True, f"✅ **PR 생성 완료**: {pr_url}", pr_url


def merge_work_pr(
    repo_path: Path,
    repo_name: str,
    branch: str,
    pr_url: str,
    *,
    gh_bin: str | None = None,
) -> tuple[bool, str]:
    """Merge an approved PR and cleanly fast-forward local default branch when working tree is clean."""
    gh_exe = gh_bin or os.environ.get("AI_OFFICE_GH_BIN", "gh")
    remote_proc = _git(repo_path, "remote", "get-url", "origin")
    owner_repo = _parse_github_owner_repo(remote_proc.stdout) if remote_proc.returncode == 0 else None

    cmd = [gh_exe, "pr", "merge", pr_url, "--merge", "--delete-branch"]
    if owner_repo:
        cmd.extend(["--repo", owner_repo])
    try:
        proc = subprocess.run(cmd, cwd=str(repo_path), capture_output=True, text=True, timeout=45)
    except FileNotFoundError:
        return False, "`gh` CLI를 찾을 수 없어 PR 머지를 실행하지 못했습니다."
    except subprocess.TimeoutExpired:
        return False, "PR 머지 요청이 시간 초과되었습니다."

    if proc.returncode != 0:
        err = (proc.stderr or proc.stdout or "").strip()[:240]
        return False, f"PR 머지에 실패했습니다: {err}"

    # Sync local default branch only if working tree is clean.
    base_branch = _default_branch_name(repo_path)
    st = _git(repo_path, "status", "--porcelain")
    synced_note = ""
    if st.returncode == 0 and not st.stdout.strip():
        co = _git(repo_path, "checkout", base_branch)
        if co.returncode == 0:
            pl = _git(repo_path, "pull", "--ff-only", "origin", base_branch, timeout=45)
            if pl.returncode == 0:
                synced_note = f" 로컬 `{repo_name}`도 `{base_branch}`로 최신 동기화했습니다."
            _git(repo_path, "branch", "-d", branch)

    return True, f"✅ **PR 머지 완료**: {pr_url}{synced_note}"


def _parse_claude_json_output(stdout: str) -> tuple[str, str | None]:
    """Parse `claude -p --output-format json` output -> (reply_text, session_id).

    Gracefully falls back to raw text if stdout isn't JSON (e.g. wrapper scripts).
    """
    raw = (stdout or "").strip()
    if not raw:
        return "", None
    try:
        data = json.loads(raw)
        if isinstance(data, dict):
            text = str(data.get("result") or data.get("text") or "").strip()
            sid = str(data.get("session_id") or "").strip() or None
            return text, sid
    except ValueError:
        pass
    return raw, None


def _safe_readonly_add_dir(repo_name: str, repo_path: Path) -> Path:
    """Never expose private `vault/` when adding Claude-config in read-only mode."""
    if repo_name.lower() == "claude-config" and (repo_path / "tools").is_dir():
        return (repo_path / "tools").resolve()
    return repo_path


def _session_attachment_dirs(item: dict[str, Any]) -> list[Path]:
    raw = str(item.get("session_attachments_dir") or "").strip()
    if not raw:
        return []
    p = Path(raw)
    return [p] if p.is_dir() else []


def _build_claude_cmd(
    bin_path: str,
    *,
    mode: str,
    resume_id: str | None = None,
    add_dir: Path | None = None,
    extra_dirs: list[Path] | None = None,
    effort: str | None = None,
) -> list[str]:
    # stream-json carries rate_limit_event (used % and reset time); _exec_claude_once turns it back into the json result.
    if _claude_stream_json():
        cmd = [bin_path, "-p", "--output-format", "stream-json", "--verbose"]
    else:
        cmd = [bin_path, "-p", "--output-format", "json"]
    if effort:
        cmd.extend(["--effort", effort])
    if resume_id:
        cmd.extend(["--resume", resume_id])
    added: set[str] = set()
    for d in [add_dir, *(extra_dirs or [])]:
        if d is not None:
            ds = str(d)
            if ds not in added:
                added.add(ds)
                cmd.extend(["--add-dir", ds])
    if mode == "work":
        cmd.extend(["--permission-mode", "dontAsk", "--allowedTools", ",".join(WORK_ALLOWED_TOOLS)])
        cmd.extend(["--disallowedTools", ",".join(WORK_DISALLOWED_TOOLS)])
    else:
        cmd.extend(chat_permission_args())
    return cmd


def _claude_stream_json() -> bool:
    return os.environ.get("AI_OFFICE_CLAUDE_STREAM_JSON", "1").strip().lower() not in ("0", "false", "no")


def _exec_claude_once(
    cmd: list[str],
    prompt: str,
    workdir: Path,
    timeout: int,
) -> tuple[int, str, str]:
    workdir.mkdir(parents=True, exist_ok=True)
    proc = cli_run.run(cmd, input=safe_prompt(prompt), timeout=timeout, cwd=str(workdir))
    stdout, limits = usage_meter.split_claude_stream(proc.stdout or "")
    if proc.returncode == 0 or limits:
        inp, out = usage_meter.claude_tokens(stdout)
        usage_meter.record("claude", input_tokens=inp, output_tokens=out, limits=limits)
    return proc.returncode, stdout, proc.stderr


def _finish_work_reply(
    *,
    agent: str,
    agent_mention: str,
    item: dict[str, Any],
    repo_name: str,
    repo_path: Path,
    branch: str,
    summary_hint: str,
    reply_text: str,
    pending_file: Path,
    clean_reply_fn,
) -> str:
    diff_stat = collect_work_diff_stat(repo_path)
    if len(diff_stat) > 3000:  # leave room for the card in one chat message
        diff_stat = diff_stat[:3000].rstrip() + "\n…(길어서 줄임)"
    if _has_publishable_changes(repo_path, branch):
        pkey = pending_work_key(item, agent)
        task_id = save_pending_work(
            pkey,
            {
                "kind": "publish",
                "agent": agent,
                "repo_name": repo_name,
                "repo_path": str(repo_path),
                "branch": branch,
                "summary": summary_hint,
            },
            pending_file=pending_file,
        )
        tail = _publish_banner(agent_mention, repo_name, branch, task_id)
    else:
        tail = "🔒 변경된 파일이 없어 로컬 상태를 그대로 유지했습니다."
    footer = (
        f"\n\n---\n"
        f"📌 **작업 브랜치**: `{branch}` (`{repo_name}`)\n"
        f"📝 **변경 요약**:\n```\n{diff_stat}\n```\n"
        f"{tail}"
    )
    return _with_card(reply_text, footer, clean_reply_fn)


def _handle_pending_action(
    *,
    agent: str,
    agent_mention: str,
    item: dict[str, Any],
    joined_request: str,
    fallback_prompt: str,
    pending: dict[str, Any],
    pkey: str,
    pending_file: Path,
    run_work_fn,
) -> str | None:
    kind = str(pending.get("kind") or "work")
    repo_name = str(pending.get("repo_name") or "저장소")
    repo_path = Path(str(pending.get("repo_path") or ""))
    branch = str(pending.get("branch") or "")

    reply_id = reply_task_id(joined_request)
    if approval_ids.mismatch(reply_id, pending):
        return approval_ids.stale_reply(reply_id, pending)
    already_taken = "이 작업은 방금 처리됐거나 새 요청으로 바뀌어서 아무것도 실행하지 않았어요. 가장 최근 카드를 확인해 주세요."

    if kind == "work":
        if is_cancel_reply(joined_request):
            if not is_owner_direct_item(item):
                return "대기 중인 로컬 작업 취소는 대표님께서 직접 요청해 주세요."
            if not pop_pending_work(pkey, pending_file=pending_file, expected=pending):
                return already_taken
            return f"알겠습니다, `{repo_name}` 로컬 작업을 취소했어요."
        if is_approval_reply(joined_request):
            if not is_owner_direct_item(item):
                return (
                    "로컬 저장소 코드 작업 승인은 안전 규칙상 **대표님이 직접 확인해 주셔야** 실행됩니다. "
                    f"대표님께서 직접 `@{agent_mention} 승인` 또는 승인 버튼을 눌러 주세요."
                )
            approved = pop_pending_work(pkey, pending_file=pending_file, expected=pending)
            if not approved:
                return already_taken
            create_if_missing = bool(approved.get("create_if_missing"))
            if not repo_path.is_dir() and not create_if_missing:
                return f"승인된 `{repo_name}` 저장소 경로를 찾을 수 없어 작업을 중단했습니다."
            saved_prompt = str(approved.get("user_prompt") or fallback_prompt)
            summary_hint = str(approved.get("original_request") or saved_prompt)
            return run_work_fn(repo_name, repo_path, saved_prompt, summary_hint, create_if_missing)
        return None

    if kind == "publish":
        if is_keep_local_reply(joined_request) or is_cancel_reply(joined_request):
            if not is_owner_direct_item(item):
                return "대기 중인 PR 작업 취소는 대표님께서 직접 요청해 주세요."
            if not pop_pending_work(pkey, pending_file=pending_file, expected=pending):
                return already_taken
            return f"알겠습니다, `{repo_name}` (`{branch}`) 변경 사항은 로컬 브랜치에만 두고 PR은 올리지 않았어요."
        and_merge = is_publish_and_merge_reply(joined_request)
        if and_merge or is_publish_reply(joined_request):
            if not is_owner_direct_item(item):
                return (
                    "원격 푸시와 PR 생성은 안전 규칙상 **대표님이 직접 승인해 주셔야** 실행됩니다. "
                    f"대표님께서 직접 `@{agent_mention} 올려` 또는 PR 올리기 버튼을 눌러 주세요."
                )
            approved = pop_pending_work(pkey, pending_file=pending_file, expected=pending)
            if not approved:
                return already_taken
            if not repo_path.is_dir():
                return f"`{repo_name}` 저장소 경로를 찾을 수 없어 PR 생성을 중단했습니다."
            summary = str(approved.get("summary") or "")
            ok, msg, pr_url = publish_work_branch(repo_path, repo_name, branch, summary)
            if not ok:
                return msg
            if pr_url and and_merge:
                _m_ok, m_msg = merge_work_pr(repo_path, repo_name, branch, pr_url)
                return f"{msg}\n{m_msg}"
            if pr_url:
                task_id = save_pending_work(
                    pkey,
                    {
                        "kind": "merge",
                        "agent": agent,
                        "repo_name": repo_name,
                        "repo_path": str(repo_path),
                        "branch": branch,
                        "pr_url": pr_url,
                    },
                    pending_file=pending_file,
                )
                return msg + _merge_banner(agent_mention, repo_name, branch, task_id)
            return msg
        return None

    if kind == "merge":
        if is_keep_local_reply(joined_request) or is_cancel_reply(joined_request):
            if not is_owner_direct_item(item):
                return "PR 머지 대기는 대표님께서 직접 닫아 주세요."
            if not pop_pending_work(pkey, pending_file=pending_file, expected=pending):
                return already_taken
            return f"알겠습니다, `{repo_name}` PR은 열린 상태로 두고 머지는 보류할게요."
        if is_merge_reply(joined_request):
            if not is_owner_direct_item(item):
                return (
                    "PR 머지는 안전 규칙상 **대표님이 직접 승인해 주셔야** 실행됩니다. "
                    f"대표님께서 직접 `@{agent_mention} 머지` 또는 PR 머지 버튼을 눌러 주세요."
                )
            approved = pop_pending_work(pkey, pending_file=pending_file, expected=pending)
            if not approved:
                return already_taken
            pr_url = str(approved.get("pr_url") or "")
            if not repo_path.is_dir() or not pr_url:
                return "머지할 PR 정보를 찾을 수 없어 중단했습니다."
            _m_ok, m_msg = merge_work_pr(repo_path, repo_name, branch, pr_url)
            return m_msg
        return None

    return None


def _run_claude_work(
    bin_path: str,
    item: dict[str, Any],
    system: str,
    work_user_prompt: str,
    repo_name: str,
    repo_path: Path,
    *,
    clean_reply_fn,
    sessions_file: Path,
    pending_file: Path,
    work_timeout: int,
    summary_hint: str = "",
    create_if_missing: bool = False,
) -> str | None:
    with _get_repo_work_lock(repo_path):
        created_note = ""
        if create_if_missing and not (repo_path / ".git").exists():
            init_ok, init_state = ensure_new_project_repo(repo_name, repo_path)
            if not init_ok:
                return init_state
            if init_state == "created":
                created_note = f"🆕 새 로컬 프로젝트 생성: `{repo_path}`\n\n"

        ok, branch_or_err = prepare_work_branch(repo_path, str(item.get("id") or "task"))
        if not ok:
            return branch_or_err
        branch = branch_or_err

        skey = session_key(item, scope=f"work:{repo_name}")
        existing = load_sessions(sessions_file).get(skey) or {}
        prev_sid = str(existing.get("claude_session_id") or "").strip() or None

        work_prompt = (
            f"{system}"
            + WORK_SAFETY_APPENDIX.format(branch=branch, repo_name=repo_name)
            + f"\n\n{work_user_prompt}"
        )

        att_dirs = _session_attachment_dirs(item)
        cmd = _build_claude_cmd(bin_path, mode="work", resume_id=prev_sid, extra_dirs=att_dirs)
        try:
            rc, stdout, _stderr = _exec_claude_once(cmd, work_prompt, repo_path, work_timeout)
            if rc != 0 and prev_sid:
                cmd = _build_claude_cmd(bin_path, mode="work", resume_id=None, extra_dirs=att_dirs)
                rc, stdout, _stderr = _exec_claude_once(cmd, work_prompt, repo_path, work_timeout)
        except subprocess.TimeoutExpired:
            return clean_reply_fn(_work_timeout_reply("Claude", repo_name, repo_path, branch, work_timeout))
        if rc != 0 or not stdout.strip():
            return None

        reply_text, new_sid = _parse_claude_json_output(stdout)
        if not reply_text:
            return None

        final_sid = new_sid or prev_sid
        if final_sid:
            save_session_record(
                skey,
                {
                    "claude_session_id": final_sid,
                    "room": str(item.get("room") or "default"),
                    "office_session_id": str(item.get("session_id") or "default"),
                    "repo_name": repo_name,
                    "repo_path": str(repo_path),
                    "branch": branch,
                    "mode": "work",
                },
                sessions_file=sessions_file,
            )

        return _finish_work_reply(
            agent="claude",
            agent_mention="Claude",
            item=item,
            repo_name=repo_name,
            repo_path=repo_path,
            branch=branch,
            summary_hint=summary_hint or work_user_prompt,
            reply_text=f"{created_note}{reply_text}",
            pending_file=pending_file,
            clean_reply_fn=clean_reply_fn,
        )


def run_claude_linked(
    bin_path: str,
    item: dict[str, Any],
    system: str,
    user_prompt: str,
    *,
    clean_reply_fn,
    search_roots: list[Path] | None = None,
    sessions_file: Path = SESSIONS_FILE,
    pending_file: Path = PENDING_WORK_FILE,
    chat_workdir: Path = DEFAULT_CHAT_WORKDIR,
    chat_timeout: int = 120,
    work_timeout: int = WORK_TIMEOUT_SEC,
    fast: bool = False,
) -> str | None:
    """Run Claude Code CLI with automatic session continuity, approval workflow, branch coding, and PR publish/merge."""
    answer_texts = item.get("answer_to") or [str(item.get("message") or "")]
    joined_request = "\n".join(str(t) for t in answer_texts)
    pkey = pending_work_key(item, "claude")
    pending = get_pending_work(pkey, pending_file=pending_file)

    if pending:
        handled = _handle_pending_action(
            agent="claude",
            agent_mention="Claude",
            item=item,
            joined_request=joined_request,
            fallback_prompt=user_prompt,
            pending=pending,
            pkey=pkey,
            pending_file=pending_file,
            run_work_fn=lambda rname, rpath, sprompt, shint, cnew=False: _run_claude_work(
                bin_path, item, system, sprompt, rname, rpath,
                clean_reply_fn=clean_reply_fn, sessions_file=sessions_file,
                pending_file=pending_file, work_timeout=work_timeout, summary_hint=shint,
                create_if_missing=cnew,
            ),
        )
        if handled is not None:
            return handled
    else:
        stale = no_pending_card_reply(joined_request)
        if stale:
            return stale

    wants_work = is_work_trigger(joined_request)
    forced_plan = False
    if wants_work and not is_owner_direct_item(item):
        if not is_code_room_item(item):
            return (
                "로컬 저장소 코드 수정(`[작업]`)은 안전 규칙상 **대표님이 직접 지시하실 때만** 실행합니다. "
                "대표님께서 직접 `@Claude [작업] <저장소명> ...`으로 요청해 주세요."
            )
        # Another assistant passed `[작업]` on (e.g. Muse splitting the work). Do not refuse and
        # do not edit: plan read-only and put an approval card up that only the owner can press.
        wants_work = False
        forced_plan = True
    if wants_work:

        repos = discover_repos(search_roots)
        matched = resolve_repo_from_text(joined_request, repos)
        create_new = False
        if not matched:
            new_raw = extract_new_project_name(joined_request)
            if new_raw is not None:
                ok_new, name_or_err, target_path = resolve_new_project_target(
                    new_raw, repos=repos, search_roots=search_roots
                )
                if not ok_new or target_path is None:
                    return name_or_err
                matched = (name_or_err, target_path)
                create_new = not (target_path / ".git").exists()
        if not matched:
            repo_names = ", ".join(sorted(repos.keys())[:15]) or "(감지된 로컬 git 저장소 없음)"
            return (
                "어떤 저장소에서 작업할지 찾지 못했어요. 저장소 이름을 함께 적어 주세요!\n"
                f"- 기존 저장소 예: `@Claude [작업] EarthCity 카메라 버그 수정하고 테스트 돌려줘`\n"
                f"- 새 프로젝트 예: `@Claude [작업] [새프로젝트:my-app] 초기 구조 만들어줘`\n"
                f"- 감지된 로컬 저장소: `{repo_names}`"
            )

        repo_name, repo_path = matched
        return _run_claude_work(
            bin_path, item, system, user_prompt, repo_name, repo_path,
            clean_reply_fn=clean_reply_fn, sessions_file=sessions_file,
            pending_file=pending_file, work_timeout=work_timeout, summary_hint=joined_request,
            create_if_missing=create_new,
        )

    # Stage 1: Chat / Read-Only mode with automatic session continuity + optional repo read access.
    # A guest room never gets the owner's local repos or new-project scaffolding, not even to plan.
    allow_code_room = is_code_room_item(item)
    repos = discover_repos(search_roots) if allow_code_room else {}
    matched = resolve_repo_from_text(joined_request, repos)
    add_dir: Path | None = None
    repo_name = ""
    repo_path_str = ""
    scope = "general"
    needs_approval_offer = False
    pending_create_if_missing = False
    prompt_body = f"{system}\n\n{user_prompt}"
    if not matched and allow_code_room:
        new_raw = extract_new_project_name(joined_request)
        if new_raw is not None:
            ok_new, name_or_err, target_path = resolve_new_project_target(
                new_raw, repos=repos, search_roots=search_roots
            )
            if not ok_new or target_path is None:
                return name_or_err
            if (target_path / ".git").exists():
                matched = (name_or_err, target_path)
            else:
                repo_name = name_or_err
                repo_path_str = str(target_path)
                scope = f"new:{repo_name}"
                needs_approval_offer = True
                pending_create_if_missing = True
                prompt_body = (
                    f"{system}"
                    + NEW_PROJECT_PLAN_APPENDIX.format(repo_name=repo_name, target_path=repo_path_str)
                    + f"\n\n{user_prompt}"
                )
    if matched:
        repo_name, repo_path = matched
        add_dir = _safe_readonly_add_dir(repo_name, repo_path)
        repo_path_str = str(repo_path)
        scope = f"read:{repo_name}"
        needs_approval_offer = forced_plan or is_code_change_intent(joined_request)
        extra = APPROVAL_PLAN_APPENDIX.format(repo_path=str(add_dir)) if needs_approval_offer else ""
        prompt_body = (
            f"{system}"
            + READONLY_REPO_APPENDIX.format(repo_name=repo_name, repo_path=str(add_dir))
            + extra
            + f"\n\n{user_prompt}"
        )

    skey = session_key(item, scope=scope)
    existing = load_sessions(sessions_file).get(skey) or {}
    prev_sid = str(existing.get("claude_session_id") or "").strip() or None

    if prev_sid and _is_long_session(existing):
        old_sid, prev_sid = prev_sid, None

        def _summary() -> str:
            scmd = _build_claude_cmd(bin_path, mode="read", resume_id=old_sid, effort="low")
            src, sout, _serr = _exec_claude_once(scmd, SUMMARY_PROMPT, chat_workdir, SUMMARY_TIMEOUT_SEC)
            return _parse_claude_json_output(sout)[0] if src == 0 else ""

        prompt_body = _with_summary(prompt_body, _summary)

    resumed = bool(prev_sid)
    att_dirs = _session_attachment_dirs(item)
    effort = "low" if (fast and add_dir is None and not att_dirs) else None
    cmd = _build_claude_cmd(bin_path, mode="read", resume_id=prev_sid, add_dir=add_dir, extra_dirs=att_dirs, effort=effort)
    rc, stdout, _stderr = _exec_claude_once(cmd, prompt_body, chat_workdir, chat_timeout)
    if rc != 0 and (prev_sid or effort):
        resumed = False
        cmd = _build_claude_cmd(bin_path, mode="read", resume_id=None, add_dir=add_dir, extra_dirs=att_dirs, effort=None)
        rc, stdout, _stderr = _exec_claude_once(cmd, prompt_body, chat_workdir, chat_timeout)
    if rc != 0 or not stdout.strip():
        return None

    reply_text, new_sid = _parse_claude_json_output(stdout)
    if not reply_text:
        return None

    final_sid = new_sid or prev_sid
    if final_sid:
        save_session_record(
            skey,
            {
                "claude_session_id": final_sid,
                "room": str(item.get("room") or "default"),
                "office_session_id": str(item.get("session_id") or "default"),
                "repo_name": repo_name,
                "repo_path": repo_path_str,
                "branch": "",
                "mode": "read" if repo_name else "chat",
                **_session_length(existing if resumed else {}, stdout),
            },
            sessions_file=sessions_file,
        )

    if needs_approval_offer and repo_name and repo_path_str and clean_reply_fn(reply_text) != "__PASS__":
        task_id = save_pending_work(
            pkey,
            {
                "kind": "work",
                "agent": "claude",
                "repo_name": repo_name,
                "repo_path": repo_path_str,
                "create_if_missing": pending_create_if_missing,
                "user_prompt": user_prompt,
                "original_request": joined_request,
            },
            pending_file=pending_file,
        )
        banner_label = f"{repo_name} · 새 프로젝트" if pending_create_if_missing else repo_name
        return _with_card(reply_text, _approval_banner("Claude", banner_label, task_id), clean_reply_fn)
    if repo_name:
        reply_text = f"{reply_text}\n\n_(코드 연결: `{repo_name}` · 대화 맥락 자동 유지)_"
    else:
        missing = missing_repo_note(joined_request, repos, allow_code_room=allow_code_room, forced=forced_plan)
        if missing:
            reply_text = reply_text + missing

    return clean_reply_fn(reply_text)


def _parse_agy_json_output(stdout: str) -> tuple[str, str | None]:
    """Parse `agy -p ... --output-format json` -> (response_text, conversation_id).

    Falls back gracefully to plain text if stdout is not JSON.
    """
    raw = (stdout or "").strip()
    if not raw:
        return "", None
    try:
        data = json.loads(raw)
        if isinstance(data, dict):
            text = str(data.get("response") or data.get("result") or data.get("text") or "").strip()
            cid = str(data.get("conversation_id") or data.get("session_id") or "").strip() or None
            return text, cid
    except ValueError:
        pass
    return raw, None


def _build_agy_cmd(
    bin_path: str,
    prompt: str,
    *,
    mode: str,
    conversation_id: str | None = None,
    add_dir: Path | None = None,
    extra_dirs: list[Path] | None = None,
    effort: str | None = None,
    model: str | None = None,
) -> list[str]:
    cmd = [bin_path, "--output-format", "json"]
    if model:
        cmd.extend(["--model", model])
    if effort:
        cmd.extend(["--effort", effort])
    if conversation_id:
        cmd.extend(["--conversation", conversation_id])
    added: set[str] = set()
    for d in [add_dir, *(extra_dirs or [])]:
        if d is not None:
            ds = str(d)
            if ds not in added:
                added.add(ds)
                cmd.extend(["--add-dir", ds])
    if mode == "work":
        cmd.extend(["--mode=auto", "--sandbox"])
    else:
        cmd.extend(["--mode=plan", *agy_chat_args([add_dir] if add_dir else [], extra_dirs)])
        prompt = safe_prompt(prompt)
    cmd.extend(["-p", prompt])
    return cmd


def _exec_agy_once(cmd: list[str], workdir: Path, timeout: int) -> tuple[int, str, str]:
    workdir.mkdir(parents=True, exist_ok=True)
    proc = cli_run.run(cmd, timeout=timeout, cwd=str(workdir))
    if proc.returncode == 0:
        usage_meter.record("agy")  # agy reports no tokens or limits, so only answers are counted
    return proc.returncode, proc.stdout, proc.stderr


def _run_agy_work(
    bin_path: str,
    item: dict[str, Any],
    system: str,
    work_user_prompt: str,
    repo_name: str,
    repo_path: Path,
    *,
    clean_reply_fn,
    sessions_file: Path,
    pending_file: Path,
    work_timeout: int,
    summary_hint: str = "",
    create_if_missing: bool = False,
) -> str | None:
    with _get_repo_work_lock(repo_path):
        created_note = ""
        if create_if_missing and not (repo_path / ".git").exists():
            init_ok, init_state = ensure_new_project_repo(repo_name, repo_path)
            if not init_ok:
                return init_state
            if init_state == "created":
                created_note = f"🆕 새 로컬 프로젝트 생성: `{repo_path}`\n\n"

        ok, branch_or_err = prepare_work_branch(repo_path, str(item.get("id") or "task"))
        if not ok:
            return branch_or_err
        branch = branch_or_err

        skey = session_key(item, scope=f"work:{repo_name}")
        existing = load_sessions(sessions_file).get(skey) or {}
        chosen_model = AGY_MODEL or None
        prev_cid = str(existing.get("conversation_id") or "").strip() or None
        if chosen_model and str(existing.get("model") or "").strip() != chosen_model:
            prev_cid = None

        work_prompt = (
            f"{system}"
            + WORK_SAFETY_APPENDIX.format(branch=branch, repo_name=repo_name)
            + f"\n\n{work_user_prompt}"
        )

        att_dirs = _session_attachment_dirs(item)
        used_model = chosen_model
        cmd = _build_agy_cmd(
            bin_path, work_prompt, mode="work", conversation_id=prev_cid, extra_dirs=att_dirs, model=used_model
        )
        try:
            rc, stdout, _stderr = _exec_agy_once(cmd, repo_path, work_timeout)
            if rc != 0 and prev_cid:
                cmd = _build_agy_cmd(
                    bin_path, work_prompt, mode="work", conversation_id=None, extra_dirs=att_dirs, model=used_model
                )
                rc, stdout, _stderr = _exec_agy_once(cmd, repo_path, work_timeout)
            if rc != 0 and used_model:
                used_model = None
                cmd = _build_agy_cmd(
                    bin_path, work_prompt, mode="work", conversation_id=None, extra_dirs=att_dirs, model=None
                )
                rc, stdout, _stderr = _exec_agy_once(cmd, repo_path, work_timeout)
        except subprocess.TimeoutExpired:
            return clean_reply_fn(_work_timeout_reply("Antigravity", repo_name, repo_path, branch, work_timeout))
        if rc != 0 or not stdout.strip():
            return None

        reply_text, new_cid = _parse_agy_json_output(stdout)
        if not reply_text:
            return None

        final_cid = new_cid or prev_cid
        if final_cid:
            save_session_record(
                skey,
                {
                    "conversation_id": final_cid,
                    "room": str(item.get("room") or "default"),
                    "office_session_id": str(item.get("session_id") or "default"),
                    "repo_name": repo_name,
                    "repo_path": str(repo_path),
                    "branch": branch,
                    "mode": "work",
                    "model": used_model or "",
                },
                sessions_file=sessions_file,
            )

        return _finish_work_reply(
            agent="antigravity",
            agent_mention="Antigravity",
            item=item,
            repo_name=repo_name,
            repo_path=repo_path,
            branch=branch,
            summary_hint=summary_hint or work_user_prompt,
            reply_text=f"{created_note}{reply_text}",
            pending_file=pending_file,
            clean_reply_fn=clean_reply_fn,
        )


def run_agy_linked(
    bin_path: str,
    item: dict[str, Any],
    system: str,
    user_prompt: str,
    *,
    clean_reply_fn,
    search_roots: list[Path] | None = None,
    sessions_file: Path = AGY_SESSIONS_FILE,
    pending_file: Path = PENDING_WORK_FILE,
    chat_workdir: Path = DEFAULT_AGY_WORKDIR,
    chat_timeout: int = 120,
    work_timeout: int = WORK_TIMEOUT_SEC,
    fast: bool = False,
) -> str | None:
    """Run Antigravity CLI (`agy`) with automatic conversation continuity, approval workflow, branch coding, and PR publish/merge."""
    answer_texts = item.get("answer_to") or [str(item.get("message") or "")]
    joined_request = "\n".join(str(t) for t in answer_texts)
    pkey = pending_work_key(item, "antigravity")
    pending = get_pending_work(pkey, pending_file=pending_file)

    if pending:
        handled = _handle_pending_action(
            agent="antigravity",
            agent_mention="Antigravity",
            item=item,
            joined_request=joined_request,
            fallback_prompt=user_prompt,
            pending=pending,
            pkey=pkey,
            pending_file=pending_file,
            run_work_fn=lambda rname, rpath, sprompt, shint, cnew=False: _run_agy_work(
                bin_path, item, system, sprompt, rname, rpath,
                clean_reply_fn=clean_reply_fn, sessions_file=sessions_file,
                pending_file=pending_file, work_timeout=work_timeout, summary_hint=shint,
                create_if_missing=cnew,
            ),
        )
        if handled is not None:
            return handled
    else:
        stale = no_pending_card_reply(joined_request)
        if stale:
            return stale

    wants_work = is_work_trigger(joined_request)
    forced_plan = False
    if wants_work and not is_owner_direct_item(item):
        if not is_code_room_item(item):
            return (
                "로컬 저장소 코드 수정(`[작업]`)은 안전 규칙상 **대표님이 직접 지시하실 때만** 실행합니다. "
                "대표님께서 직접 `@Antigravity [작업] <저장소명> ...`으로 요청해 주세요."
            )
        # Another assistant passed `[작업]` on (e.g. Muse splitting the work). Do not refuse and
        # do not edit: plan read-only and put an approval card up that only the owner can press.
        wants_work = False
        forced_plan = True
    if wants_work:

        repos = discover_repos(search_roots)
        matched = resolve_repo_from_text(joined_request, repos)
        create_new = False
        if not matched:
            new_raw = extract_new_project_name(joined_request)
            if new_raw is not None:
                ok_new, name_or_err, target_path = resolve_new_project_target(
                    new_raw, repos=repos, search_roots=search_roots
                )
                if not ok_new or target_path is None:
                    return name_or_err
                matched = (name_or_err, target_path)
                create_new = not (target_path / ".git").exists()
        if not matched:
            repo_names = ", ".join(sorted(repos.keys())[:15]) or "(감지된 로컬 git 저장소 없음)"
            return (
                "어떤 저장소에서 작업할지 찾지 못했어요. 저장소 이름을 함께 적어 주세요!\n"
                f"- 기존 저장소 예: `@Antigravity [작업] EarthCity 카메라 버그 수정하고 테스트 돌려줘`\n"
                f"- 새 프로젝트 예: `@Antigravity [작업] [새프로젝트:my-app] 초기 구조 만들어줘`\n"
                f"- 감지된 로컬 저장소: `{repo_names}`"
            )

        repo_name, repo_path = matched
        return _run_agy_work(
            bin_path, item, system, user_prompt, repo_name, repo_path,
            clean_reply_fn=clean_reply_fn, sessions_file=sessions_file,
            pending_file=pending_file, work_timeout=work_timeout, summary_hint=joined_request,
            create_if_missing=create_new,
        )

    # Stage 1: Chat / Read-Only mode with automatic conversation continuity + optional repo read access.
    # A guest room never gets the owner's local repos or new-project scaffolding, not even to plan.
    allow_code_room = is_code_room_item(item)
    repos = discover_repos(search_roots) if allow_code_room else {}
    matched = resolve_repo_from_text(joined_request, repos)
    add_dir: Path | None = None
    repo_name = ""
    repo_path_str = ""
    scope = "general"
    needs_approval_offer = False
    pending_create_if_missing = False
    prompt_body = f"{system}\n\n{user_prompt}"
    if not matched and allow_code_room:
        new_raw = extract_new_project_name(joined_request)
        if new_raw is not None:
            ok_new, name_or_err, target_path = resolve_new_project_target(
                new_raw, repos=repos, search_roots=search_roots
            )
            if not ok_new or target_path is None:
                return name_or_err
            if (target_path / ".git").exists():
                matched = (name_or_err, target_path)
            else:
                repo_name = name_or_err
                repo_path_str = str(target_path)
                scope = f"new:{repo_name}"
                needs_approval_offer = True
                pending_create_if_missing = True
                prompt_body = (
                    f"{system}"
                    + NEW_PROJECT_PLAN_APPENDIX.format(repo_name=repo_name, target_path=repo_path_str)
                    + f"\n\n{user_prompt}"
                )
    if matched:
        repo_name, repo_path = matched
        add_dir = _safe_readonly_add_dir(repo_name, repo_path)
        repo_path_str = str(repo_path)
        scope = f"read:{repo_name}"
        needs_approval_offer = forced_plan or is_code_change_intent(joined_request)
        extra = APPROVAL_PLAN_APPENDIX.format(repo_path=str(add_dir)) if needs_approval_offer else ""
        prompt_body = (
            f"{system}"
            + READONLY_REPO_APPENDIX.format(repo_name=repo_name, repo_path=str(add_dir))
            + extra
            + f"\n\n{user_prompt}"
        )

    skey = session_key(item, scope=scope)
    existing = load_sessions(sessions_file).get(skey) or {}
    att_dirs = _session_attachment_dirs(item)
    use_fast = bool(fast and add_dir is None and not att_dirs)
    chosen_model = (AGY_FAST_MODEL if use_fast and AGY_FAST_MODEL else AGY_MODEL) or None
    prev_cid = str(existing.get("conversation_id") or "").strip() or None
    if chosen_model and str(existing.get("model") or "").strip() != chosen_model:
        # Avoid resuming an old conversation pinned to a previous default model (e.g. Claude Opus).
        prev_cid = None

    if prev_cid and _is_long_session(existing):
        old_cid, prev_cid = prev_cid, None

        def _summary() -> str:
            scmd = _build_agy_cmd(
                bin_path, SUMMARY_PROMPT, mode="read", conversation_id=old_cid, effort="low", model=chosen_model
            )
            src, sout, _serr = _exec_agy_once(scmd, chat_workdir, SUMMARY_TIMEOUT_SEC)
            return _parse_agy_json_output(sout)[0] if src == 0 else ""

        prompt_body = _with_summary(prompt_body, _summary)

    resumed = bool(prev_cid)
    effort = "low" if use_fast else None
    used_model = chosen_model
    with isolated_attachments(att_dirs, prompt_body) as (dirs, prompt):
        cmd = _build_agy_cmd(
            bin_path, prompt, mode="read", conversation_id=prev_cid, add_dir=add_dir, extra_dirs=dirs, effort=effort, model=used_model
        )
        rc, stdout, _stderr = _exec_agy_once(cmd, chat_workdir, chat_timeout)
        if rc != 0 and (prev_cid or effort):
            resumed = False
            cmd = _build_agy_cmd(
                bin_path, prompt, mode="read", conversation_id=None, add_dir=add_dir, extra_dirs=dirs, effort=None, model=used_model
            )
            rc, stdout, _stderr = _exec_agy_once(cmd, chat_workdir, chat_timeout)
        if rc != 0 and used_model:
            resumed = False
            used_model = None
            cmd = _build_agy_cmd(
                bin_path, prompt, mode="read", conversation_id=None, add_dir=add_dir, extra_dirs=dirs, effort=None, model=None
            )
            rc, stdout, _stderr = _exec_agy_once(cmd, chat_workdir, chat_timeout)
    if rc != 0 or not stdout.strip():
        return None

    reply_text, new_cid = _parse_agy_json_output(stdout)
    if not reply_text:
        return None

    final_cid = new_cid or prev_cid
    if final_cid:
        save_session_record(
            skey,
            {
                "conversation_id": final_cid,
                "room": str(item.get("room") or "default"),
                "office_session_id": str(item.get("session_id") or "default"),
                "repo_name": repo_name,
                "repo_path": repo_path_str,
                "branch": "",
                "mode": "read" if repo_name else "chat",
                "model": used_model or "",
                **_session_length(existing if resumed else {}, stdout),
            },
            sessions_file=sessions_file,
        )

    if needs_approval_offer and repo_name and repo_path_str and clean_reply_fn(reply_text) != "__PASS__":
        task_id = save_pending_work(
            pkey,
            {
                "kind": "work",
                "agent": "antigravity",
                "repo_name": repo_name,
                "repo_path": repo_path_str,
                "create_if_missing": pending_create_if_missing,
                "user_prompt": user_prompt,
                "original_request": joined_request,
            },
            pending_file=pending_file,
        )
        banner_label = f"{repo_name} · 새 프로젝트" if pending_create_if_missing else repo_name
        return _with_card(reply_text, _approval_banner("Antigravity", banner_label, task_id), clean_reply_fn)
    if repo_name:
        reply_text = f"{reply_text}\n\n_(코드 연결: `{repo_name}` · 대화 맥락 자동 유지)_"
    else:
        missing = missing_repo_note(joined_request, repos, allow_code_room=allow_code_room, forced=forced_plan)
        if missing:
            reply_text = reply_text + missing

    return clean_reply_fn(reply_text)
