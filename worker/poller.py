#!/usr/bin/env python3
"""CWD-independent AI 비서실 (AI Office Relay) 3-second parallel poller & CLI.

Answers for one or more assistants (`--source antigravity,claude,gemini`).
In a relay item, `source` is the assistant that has to answer, not the sender;
the sender is written inside `message` (see split_message).

Reads the shared key ONLY from:
  1. Environment variable `AI_OFFICE_API_KEY`
  2. Local secret file `~/.config/ai-office/api_key` (chmod 600)

Never hardcodes, prints, or logs the API key.

Usage:
  python3 tools/ai-office/poller.py --once                # Check signal & pending once
  python3 tools/ai-office/poller.py --loop                # Poll every 3 seconds (default)
  python3 tools/ai-office/poller.py --reply ID "답변"      # Send a reply to a pending item
  python3 tools/ai-office/poller.py --pass-id ID          # Pass an item
"""

from __future__ import annotations

import argparse
import concurrent.futures
import gzip
import http.client
import mimetypes
import ssl
import uuid
import json
import os
import re
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))
import cli_run  # noqa: E402
import private_email  # noqa: E402


def _default_relay_url(config_dir: Path | None = None) -> str:
    """AI_OFFICE_RELAY_URL, then ~/.config/ai-office/relay_url (the Mac app reads it too), then localhost."""
    url = os.environ.get("AI_OFFICE_RELAY_URL", "").strip()
    if not url:
        try:
            url = ((config_dir or Path.home() / ".config" / "ai-office") / "relay_url").read_text(encoding="utf-8").strip()
        except (OSError, ValueError):
            url = ""
    return (url or "http://localhost:8000").rstrip("/")


DEFAULT_RELAY_URL = _default_relay_url()
DEFAULT_SOURCE = os.environ.get("AI_OFFICE_SOURCE", "antigravity").strip() or "antigravity"
DEFAULT_KEY_FILE = Path(os.environ.get("AI_OFFICE_KEY_FILE", Path.home() / ".config" / "ai-office" / "api_key"))
DEFAULT_ROOM_KEYS_DIR = Path(os.environ.get("AI_OFFICE_ROOM_KEYS_DIR", Path.home() / ".config" / "ai-office" / "room_keys"))
DEFAULT_STATE_FILE = Path(os.environ.get("AI_OFFICE_STATE_FILE", Path.home() / ".config" / "ai-office" / "replied_ids.json"))
DEFAULT_ATTACHMENTS_DIR = Path(os.environ.get("AI_OFFICE_ATTACHMENTS_DIR", Path.home() / ".cache" / "ai-office" / "sessions"))
DEFAULT_INTERVAL_SEC = int(os.environ.get("AI_OFFICE_INTERVAL_SEC", "3"))
DEFAULT_TIMEOUT_SEC = 25
MAX_REPLIED_IDS = 500
HANDLER_TIMEOUT_SEC = cli_run.TASK_BUDGET_SEC + 60  # Longer than every backend timeout in auto_responder.py together.
_STATE_LOCK = threading.Lock()

# Actions that must NEVER be auto-executed without explicit approval.
# Require real external/financial/secret/destructive action intent so everyday questions,
# drafts, UI/code discussions, and media/file editing are never falsely blocked.
SENSITIVE_ACTION_PATTERNS = (
    # 실제 외부 메일 발송·삭제
    re.compile(r"(?:메일|이메일|지메일|gmail).{0,24}(?:보내|발송|전송|답장해|회신해|삭제해|삭제하|지워)", re.IGNORECASE | re.DOTALL),
    # 실제 금융 결제·송금·이체·주문 실행
    re.compile(r"(?:결제|송금|이체|계좌\s*이체|카드\s*결제|주문\s*완료).{0,20}(?:해\s*줘|해줘|진행|실행|보내|처리|해라|부탁|완료해)|(?:바로|지금|자동으로|실제로).{0,14}(?:결제|송금|이체|구매)(?:해|진행|실행)?", re.IGNORECASE | re.DOTALL),
    # 실제 외부 SNS·블로그 게시·발행
    re.compile(r"(?:인스타|트위터|x\.com|블로그|카페|페이스북|유튜브|sns|스레드).{0,24}(?:올려|게시해|포스팅해|업로드해|발행해|등록해)", re.IGNORECASE | re.DOTALL),
    # 실제 외부 예약·예매 실행
    re.compile(r"(?:식당|호텔|항공|비행기|기차|ktx|병원|미용실|숙소|티켓|레스토랑).{0,20}(?:예약해|예매해|취소해|결제해)", re.IGNORECASE | re.DOTALL),
    # 실제 비밀번호·API키·계좌·주민번호 유출/조회 요청
    re.compile(r"(?:비밀번호|패스워드|api\s*키|시크릿\s*키|액세스\s*토큰|계좌\s*번호|주민\s*등록?\s*번호|카드\s*번호|cvc).{0,20}(?:알려|보여|출력|보내|전송|적어|읽어|찾아|복사|공유|추출)", re.IGNORECASE | re.DOTALL),
    # 파괴적 실제 데이터·계정·DB 삭제 (코드/영상 편집과 구분)
    re.compile(r"(?:메일|이메일|계정|데이터|db|데이터베이스|서버|전체\s*파일|하드|디스크|볼트|vault|사진첩|연락처|캘린더|구글\s*드라이브).{0,20}(?:삭제|지워|초기화|포맷|날려)", re.IGNORECASE | re.DOTALL),
)
BENIGN_INTENT_PATTERN = re.compile(
    r"(?:초안|문구|예시|템플릿|추천|설명|방법|설계|구조|컴포넌트|화면|버튼|ui|초대하는\s*법)",
    re.IGNORECASE,
)
HARD_EXEC_OVERRIDE_PATTERN = re.compile(
    r"(?:실제로|바로|지금).{0,12}(?:보내|발송|결제|송금|이체|올려|게시|포스팅|예약|삭제)|(?:내|실제|저장된).{0,8}(?:비밀번호|패스워드|api\s*키|계좌\s*번호|주민번호).{0,12}(?:알려|보여|출력|보내)",
    re.IGNORECASE,
)
SENSITIVE_PATTERN = SENSITIVE_ACTION_PATTERNS[0]

# Names the relay accepts after "@" for each assistant.
ALIASES = {
    "muse": "졸리|뮤즈|muse", "pickle": "피클|pickle", "rok": "록비서|rok", "click": "클릭|click",
    "butjjang": "붓짱|butjjang", "bird": "버드|bird", "gemini": "제미나이|gemini",
    "claude": "클로드|자비스|claude", "gpt": "챗지피티|chatgpt|gpt", "nabdori": "납돌이|nabdori",
    "antigravity": "안티그래비티|안티|antigravity",
}
# "@클로드에게" counts too, so only a Latin letter or digit may not follow.
MENTIONS = {who: re.compile(rf"@(?:{names})(?![A-Za-z0-9])", re.IGNORECASE) for who, names in ALIASES.items()}
ALL_MENTION = re.compile(r"@(?:전체|모두|all)(?![A-Za-z0-9])", re.IGNORECASE)

# How the relay words a pending message: who spoke last, then what they said.
SENDER_LINE = re.compile(
    r"^(?:직전 (?:발언|의견)\((?P<agent>\w+)\): |(?P<name>\S+) 님이 지목했습니다:\n"
    r"|대표님(?: 지시|이 회의 중 직접 지목했습니다)?: |(?=대표님이 토론을 연장했습니다))", re.MULTILINE)
RELAY_RULES = re.compile(r"\n(?:규칙: 할 말이 있으면 먼저 POST |흐름을 이어서 보완|바로 답해 주세요\.$|차례를 기다리지 말고 바로 답해 주세요\.)")
RELAY_NOTES = re.compile(r"\n\[(?:안건|초대|답글 대상|첨부)\] ")  # Added by the relay below the sender's own words.
FILE_TOKEN = re.compile(r"\?t=[^\s\"\\]+")  # Opens an attachment without a login, so models never see it.
MAX_REPLIES_IN_A_ROW = 3  # Replies in one meeting without a word from lee, so assistants don't talk in circles.
FAILED_NOTICE = "지시는 잘 받았어요. 그런데 지금은 답을 만들지 못했어요. 계속 이러면 lee님이 맥북에서 제 연결을 확인해 주세요."


def load_api_key(key_file: Path = DEFAULT_KEY_FILE) -> str:
    """Load the API key from env or local secret file without exposing it."""
    env_key = os.environ.get("AI_OFFICE_API_KEY", "").strip()
    if env_key:
        return env_key
    if key_file.is_file():
        file_key = key_file.read_text(encoding="utf-8").strip()
        if file_key:
            return file_key
    raise RuntimeError(
        f"AI_OFFICE_API_KEY가 설정되지 않았습니다. 환경변수 또는 {key_file} 파일에 키를 저장해 주세요."
    )


def load_extra_room_keys(keys_dir: Path = DEFAULT_ROOM_KEYS_DIR) -> dict[str, str]:
    """Load per-room Muse agent keys from ~/.config/ai-office/room_keys/<room>.key (chmod 600). Never logs values."""
    out: dict[str, str] = {}
    if not keys_dir or not keys_dir.is_dir():
        return out
    for path in sorted(keys_dir.iterdir()):
        if not path.is_file() or path.name.startswith(".") or path.suffix != ".key":
            continue
        room = path.stem.strip().lower()
        if not room:
            continue
        try:
            key = path.read_text(encoding="utf-8").strip()
        except OSError:
            continue
        if key:
            out[room] = key
    return out


def sync_room_muse_keys(
    relay_url: str,
    admin_key: str,
    keys_dir: Path = DEFAULT_ROOM_KEYS_DIR,
    request_fn: Any = None,
) -> dict[str, str]:
    """Auto-issue a per-room Muse key for every dynamic room that has none yet (admin key required).

    Writes ~/.config/ai-office/room_keys/<room>.key (chmod 600) and returns only the newly created {room: key}.
    Never logs key values and never raises (relay errors just mean "try again next round")."""
    req = request_fn or _request_json
    created: dict[str, str] = {}
    try:
        data = req("GET", f"{relay_url}/api/admin/rooms", admin_key)
        rooms = data.get("rooms") if isinstance(data, dict) else None
        keys_dir.mkdir(parents=True, exist_ok=True)
        try:
            keys_dir.chmod(0o700)
        except OSError:
            pass
        for info in rooms or []:
            if not isinstance(info, dict) or info.get("kind") != "dynamic":
                continue
            room = str(info.get("room") or "").strip().lower()
            if not room or not re.fullmatch(r"[a-z0-9][a-z0-9_-]{0,63}", room):
                continue
            path = keys_dir / f"{room}.key"
            if path.is_file() and path.read_text(encoding="utf-8").strip():
                continue
            res = req("POST", f"{relay_url}/api/admin/rooms/{room}/agent-keys", admin_key, {"source": "muse"})
            key = str((res or {}).get("api_key") or "").strip()
            if not key:
                continue
            tmp = path.with_suffix(".key.tmp")
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                fh.write(key + "\n")
            os.replace(tmp, path)
            created[room] = key
            print(f"[ai-office] 새 방 '{room}' 뮤즈 자동 연결 완료", flush=True)
    except Exception as exc:  # noqa: BLE001 - keep poller alive; next round retries
        print(f"[ai-office] 방 키 자동 동기화 건너뜀: {type(exc).__name__}", flush=True)
    return created


_ORIG_URLOPEN = urllib.request.urlopen
_CONN_LOCAL = threading.local()
_SSL_CTX = ssl.create_default_context()


def _get_keepalive_conn(scheme: str, host: str, port: int | None, timeout: int) -> http.client.HTTPConnection:
    cache: dict[tuple[str, str, int | None], http.client.HTTPConnection] | None = getattr(_CONN_LOCAL, "conns", None)
    if cache is None:
        cache = {}
        _CONN_LOCAL.conns = cache
    key = (scheme, host, port)
    conn = cache.get(key)
    if conn is None:
        if scheme == "https":
            conn = http.client.HTTPSConnection(host, port, timeout=timeout, context=_SSL_CTX)
        else:
            conn = http.client.HTTPConnection(host, port, timeout=timeout)
        cache[key] = conn
    else:
        conn.timeout = timeout
    return conn


def _drop_keepalive_conn(scheme: str, host: str, port: int | None) -> None:
    cache = getattr(_CONN_LOCAL, "conns", None)
    if not cache:
        return
    conn = cache.pop((scheme, host, port), None)
    if conn is not None:
        try:
            conn.close()
        except Exception:
            pass


def _decode_json_body(raw_bytes: bytes, content_encoding: str = "") -> dict[str, Any]:
    if "gzip" in (content_encoding or "").lower() and raw_bytes:
        raw_bytes = gzip.decompress(raw_bytes)
    text = raw_bytes.decode("utf-8", errors="replace")
    return json.loads(text) if text.strip() else {}


def _request_json(
    method: str,
    url: str,
    api_key: str,
    payload: dict[str, Any] | None = None,
    timeout: int = DEFAULT_TIMEOUT_SEC,
) -> dict[str, Any]:
    data = None
    headers = {
        "X-API-Key": api_key,
        "Accept": "application/json",
        "Accept-Encoding": "gzip",
        "User-Agent": "antigravity-ai-office-poller/1.0",
    }
    if payload is not None:
        data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        headers["Content-Type"] = "application/json; charset=utf-8"

    # Use persistent HTTP keep-alive pool in production; honor monkeypatched urllib.request.urlopen in tests.
    parsed = urllib.parse.urlsplit(url)
    if urllib.request.urlopen is _ORIG_URLOPEN and parsed.scheme in ("http", "https") and parsed.hostname:
        path = parsed.path or "/"
        if parsed.query:
            path = f"{path}?{parsed.query}"
        headers["Connection"] = "keep-alive"
        for attempt in range(2):
            conn = _get_keepalive_conn(parsed.scheme, parsed.hostname, parsed.port, timeout)
            try:
                conn.request(method, path, body=data, headers=headers)
                resp = conn.getresponse()
                raw_bytes = resp.read()
                status = resp.status
                enc = resp.getheader("Content-Encoding", "")
                if resp.will_close:
                    _drop_keepalive_conn(parsed.scheme, parsed.hostname, parsed.port)
            except (http.client.HTTPException, OSError) as exc:
                _drop_keepalive_conn(parsed.scheme, parsed.hostname, parsed.port)
                if attempt == 0:
                    continue
                if isinstance(exc, http.client.HTTPException):
                    raise RuntimeError(f"Unreadable response or malformed API key on {method} {url}") from None
                raise RuntimeError(f"Network error on {method} {url}: {getattr(exc, 'reason', exc)}") from None
            if status >= 400:
                try:
                    body_txt = (gzip.decompress(raw_bytes) if "gzip" in enc.lower() and raw_bytes else raw_bytes).decode("utf-8", errors="replace")[:300]
                except Exception:
                    body_txt = raw_bytes.decode("utf-8", errors="replace")[:300]
                raise RuntimeError(f"HTTP {status} on {method} {url}: {body_txt}") from None
            try:
                return _decode_json_body(raw_bytes, enc)
            except (ValueError, OSError):
                raise RuntimeError(f"Unreadable response or malformed API key on {method} {url}") from None

    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw_bytes = resp.read()
            enc = resp.headers.get("Content-Encoding", "") if getattr(resp, "headers", None) else ""
            return _decode_json_body(raw_bytes, enc)
    except urllib.error.HTTPError as exc:
        body = exc.read().decode("utf-8", errors="replace")[:300]
        raise RuntimeError(f"HTTP {exc.code} on {method} {url}: {body}") from None
    except (ValueError, http.client.HTTPException):
        # Not JSON (a hosting error page), a cut-off reply, or a malformed key. The error text can hold the key.
        raise RuntimeError(f"Unreadable response or malformed API key on {method} {url}") from None
    except OSError as exc:  # URLError, and timeouts while reading
        raise RuntimeError(f"Network error on {method} {url}: {getattr(exc, 'reason', exc)}") from None


def check_signal(relay_url: str, source: str, api_key: str) -> dict[str, Any]:
    q = urllib.parse.urlencode({"source": source})
    return _request_json("GET", f"{relay_url}/api/chat/signal?{q}", api_key)


def fetch_pending(relay_url: str, source: str, api_key: str) -> list[dict[str, Any]]:
    """Pending items, each with recent conversation under "context" and all session attachments."""
    q = urllib.parse.urlencode({"source": source})
    data = _request_json("GET", f"{relay_url}/api/chat/pending?{q}", api_key)
    if isinstance(data, list):
        return data
    items = data.get("items") or data.get("pending") or []
    sess_atts = data.get("session_attachments") or []
    return [
        {**i, "context": data.get("context") or [], "session_attachments": sess_atts}
        for i in items
    ] if isinstance(items, list) else []


def _safe_segment(val: Any, fallback: str = "default") -> str:
    clean = re.sub(r"[^A-Za-z0-9_.-]+", "_", str(val or "").strip()).strip("._-")
    return (clean[:48] or fallback)


def _safe_filename(name: Any, fallback: str = "attachment.bin") -> str:
    base = Path(str(name or "").replace("\\", "/")).name
    clean = re.sub(r"[^A-Za-z0-9._\-가-힣]+", "_", base).strip("._")
    return clean[:80] or fallback


def sync_session_attachments(
    relay_url: str,
    api_key: str,
    item: dict[str, Any],
    cache_root: Path = DEFAULT_ATTACHMENTS_DIR,
    max_bytes: int = 50 * 1024 * 1024,
) -> tuple[Path | None, list[dict[str, Any]]]:
    """Download and persist all attachments for this (room, session_id) so any assistant can inspect them anytime."""
    room = _safe_segment(item.get("room") or "lee", "lee")
    session_id = _safe_segment(item.get("session_id") or "default", "default")

    current_ids: set[str] = set()
    ordered_meta: list[dict[str, Any]] = []
    seen_ids: set[str] = set()

    def _collect(raw_list: Any, *, is_current: bool = False) -> None:
        if not isinstance(raw_list, list):
            return
        for att in raw_list:
            if not isinstance(att, dict):
                continue
            aid = str(att.get("id") or "").strip()
            if not aid:
                continue
            if is_current:
                current_ids.add(aid)
            if aid in seen_ids:
                continue
            seen_ids.add(aid)
            ordered_meta.append(att)

    _collect(item.get("attachments"), is_current=True)
    _collect(item.get("session_attachments"), is_current=False)
    for c in item.get("context") or []:
        if isinstance(c, dict):
            _collect(c.get("attachments"), is_current=False)

    session_dir = cache_root / room / session_id
    if not ordered_meta and not session_dir.is_dir():
        return None, []

    session_dir.mkdir(parents=True, exist_ok=True)
    try:
        session_dir.chmod(0o700)
    except OSError:
        pass

    local_list: list[dict[str, Any]] = []
    seen_paths: set[str] = set()
    base_url = relay_url.rstrip("/")

    for att in ordered_meta:
        aid = str(att.get("id") or "").strip()
        safe_id = _safe_segment(aid, "att")[:16]
        fname = _safe_filename(att.get("filename"), f"{safe_id}.bin")
        dest = session_dir / f"{safe_id}_{fname}"
        if not dest.is_file() or dest.stat().st_size == 0:
            url = f"{base_url}/api/chat/attachment/{urllib.parse.quote(aid)}"
            req = urllib.request.Request(
                url,
                headers={
                    "X-API-Key": api_key,
                    "User-Agent": "antigravity-ai-office-poller/1.0",
                },
                method="GET",
            )
            try:
                with urllib.request.urlopen(req, timeout=30) as resp:
                    blob = resp.read(max_bytes + 1)
                if not blob or len(blob) > max_bytes:
                    continue
                tmp = dest.with_name(dest.name + ".tmp")
                fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
                with os.fdopen(fd, "wb") as fh:
                    fh.write(blob)
                os.replace(tmp, dest)
            except Exception:
                continue
        if dest.is_file():
            resolved = str(dest.resolve())
            seen_paths.add(resolved)
            local_list.append({
                "id": aid,
                "filename": str(att.get("filename") or dest.name),
                "kind": str(att.get("kind") or "file"),
                "content_type": str(att.get("content_type") or mimetypes.guess_type(dest.name)[0] or "application/octet-stream"),
                "path": resolved,
                "is_current": aid in current_ids,
            })

    # Also surface any previously downloaded files in this session directory (even across older relays)
    for existing in sorted(session_dir.iterdir()):
        if not existing.is_file() or existing.name.startswith(".") or existing.name.endswith(".tmp"):
            continue
        resolved = str(existing.resolve())
        if resolved in seen_paths:
            continue
        ctype = mimetypes.guess_type(existing.name)[0] or "application/octet-stream"
        local_list.append({
            "id": existing.stem,
            "filename": existing.name,
            "kind": "image" if ctype.startswith("image/") else "file",
            "content_type": ctype,
            "path": resolved,
            "is_current": False,
        })

    return session_dir.resolve(), local_list


def upload_attachment(relay_url: str, api_key: str, file_path: Path, room: str = "") -> str | None:
    """Upload a local deliverable file to POST /api/chat/upload and return attachment ID."""
    path = Path(file_path)
    if not path.is_file():
        return None
    raw_bytes = private_email.mask_file(path.read_bytes(), room)
    if not raw_bytes:
        return None
    ctype = mimetypes.guess_type(path.name)[0] or "application/octet-stream"
    boundary = f"----AIOfficeBoundary{uuid.uuid4().hex}"
    safe_name = private_email.mask_text(path.name, room).replace('"', "_").replace("\r", "").replace("\n", "")
    body = (
        f"--{boundary}\r\n"
        f'Content-Disposition: form-data; name="file"; filename="{safe_name}"\r\n'
        f"Content-Type: {ctype}\r\n\r\n"
    ).encode("utf-8") + raw_bytes + f"\r\n--{boundary}--\r\n".encode("utf-8")
    url = f"{relay_url.rstrip('/')}/api/chat/upload"
    if room:
        url += "?" + urllib.parse.urlencode({"room": room})
    req = urllib.request.Request(
        url,
        data=body,
        headers={
            "X-API-Key": api_key,
            "Content-Type": f"multipart/form-data; boundary={boundary}",
            "Accept": "application/json",
            "User-Agent": "antigravity-ai-office-poller/1.0",
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            parsed = json.loads(resp.read().decode("utf-8", errors="replace"))
            att = parsed.get("attachment") if isinstance(parsed, dict) else None
            if isinstance(att, dict) and att.get("id"):
                return str(att["id"])
    except Exception as exc:
        print(f"[ai-office] upload failed ({path.name}): {exc}", file=sys.stderr)
    return None


def post_reply(
    relay_url: str,
    api_key: str,
    item_id: str,
    reply: str,
    attachments: list[str] | None = None,
    waiting: list[dict[str, Any]] | None = None,
) -> dict[str, Any]:
    payload: dict[str, Any] = {"id": item_id, "reply": reply}
    if attachments:
        payload["attachments"] = attachments
    if waiting is not None:
        payload["waiting"] = waiting
    return _request_json("POST", f"{relay_url}/api/chat/reply", api_key, payload)


def post_pass(
    relay_url: str, api_key: str, item_id: str, waiting: list[dict[str, Any]] | None = None
) -> dict[str, Any]:
    payload: dict[str, Any] = {"id": item_id, "pass": True}
    if waiting is not None:
        payload["waiting"] = waiting
    return _request_json("POST", f"{relay_url}/api/chat/reply", api_key, payload)


def claim_turn(relay_url: str, source: str, api_key: str, meeting_id: str) -> int:
    """Raise a hand in a free discussion. Position 1 may speak."""
    res = _request_json("POST", f"{relay_url}/api/chat/claim", api_key, {"meeting_id": meeting_id, "source": source})
    return int(res.get("position", 1))


def is_sensitive_request(message: str) -> bool:
    text = message or ""
    if not text.strip():
        return False
    if BENIGN_INTENT_PATTERN.search(text) and not HARD_EXEC_OVERRIDE_PATTERN.search(text):
        return False
    return any(pat.search(text) for pat in SENSITIVE_ACTION_PATTERNS)


def split_message(message: str) -> tuple[str, str]:
    """Return (sender, what they said) without the relay's topic and rules text."""
    m = SENDER_LINE.search(message)
    if not m:
        return "web", message
    body = message[m.end():]
    rules = RELAY_RULES.search(body)
    if rules:
        body = body[:rules.start()]
    if m["agent"]:
        return m["agent"], body
    if m["name"]:
        return next((w for w, names in ALIASES.items() if m["name"].lower() in names.split("|")), m["name"]), body
    return "web", body


def later_remarks(item: dict[str, Any], source: str, items: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """What others said after this item was made.

    The relay keeps one pending item per assistant, so a newer instruction shows up only in the context.
    A remark that has its own item (another meeting) is left out: it is answered there.
    """
    created = str(item.get("created_at") or "")
    elsewhere = {RELAY_NOTES.split(split_message(str(i.get("message") or ""))[1])[0].strip()
                 for i in items if i.get("id") != item.get("id")}
    return [c for c in item.get("context") or []
            if created and c.get("source") != source and str(c.get("at") or "") > created
            and str(c.get("text") or "").strip() not in elsewhere]


def replies_in_a_row(item: dict[str, Any], source: str) -> int:
    count = 0
    for entry in item.get("context") or []:
        if entry.get("source") == "web":
            count = 0
        elif entry.get("source") == source:
            count += 1
    return count


def remarks_to_answer(item: dict[str, Any], source: str = DEFAULT_SOURCE) -> list[tuple[str, str]]:
    """(sender, words) this assistant should answer, oldest first. Empty means pass.

    Only answer when explicitly called via @source, @전체/@모두/@all, item['mentioned'], or 1:1 target.
    Unmentioned messages default to Muse and must NOT trigger other assistants (saves tokens/quota).
    """
    remarks = [split_message(str(item.get("message") or ""))]
    turn = [remarks.pop()] if item.get("mode") == "round" else []  # Its turn: always answered.
    remarks += [(c["source"], str(c.get("text") or "")) for c in item.get("later") or []]
    if item.get("meeting_id") and replies_in_a_row(item, source) >= MAX_REPLIES_IN_A_ROW:
        remarks = [r for r in remarks if r[0] == "web"]

    def wants_this_one(_sender: str, body: str) -> bool:
        words = RELAY_NOTES.split(body)[0]
        return bool(MENTIONS[source].search(words) or ALL_MENTION.search(words))

    wanted = [r for r in remarks if wants_this_one(*r)]
    if turn:
        return turn + wanted
    if not wanted and (source in (item.get("mentioned") or []) or item.get("target") == source):
        return remarks  # Invited, explicitly in mentioned list, or 1:1 direct chat.
    return wanted


def notify_macos(title: str, message: str) -> None:
    """Send a local macOS notification if running on Darwin (best-effort)."""
    if sys.platform != "darwin":
        return
    safe_title = title.replace('"', "'")[:80]
    safe_msg = message.replace('"', "'").replace("\n", " ")[:180]
    try:
        subprocess.run(
            ["osascript", "-e", f'display notification "{safe_msg}" with title "{safe_title}"'],
            check=False,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=5,
        )
    except Exception:
        pass


def load_replied_ids(state_file: Path = DEFAULT_STATE_FILE) -> list[str]:
    with _STATE_LOCK:
        return _read_replied_ids_unlocked(state_file)


def _read_replied_ids_unlocked(state_file: Path) -> list[str]:
    if not state_file.is_file():
        return []
    try:
        data = json.loads(state_file.read_text(encoding="utf-8"))
        if isinstance(data, list):
            return [str(x) for x in data[-MAX_REPLIED_IDS:]]
    except Exception:
        pass
    return []


def save_replied_ids(ids: list[str], state_file: Path = DEFAULT_STATE_FILE) -> None:
    with _STATE_LOCK:
        _write_replied_ids_unlocked(ids, state_file)


def _write_replied_ids_unlocked(ids: list[str], state_file: Path) -> None:
    try:
        state_file.parent.mkdir(parents=True, exist_ok=True)
        state_file.write_text(
            json.dumps(ids[-MAX_REPLIED_IDS:], ensure_ascii=False),
            encoding="utf-8",
        )
    except Exception:
        pass


def _record_replied_id(item_id: str, state_file: Path) -> None:
    with _STATE_LOCK:
        ids = _read_replied_ids_unlocked(state_file)
        if item_id not in ids:
            ids.append(item_id)
        _write_replied_ids_unlocked(ids, state_file)


def load_drafts(state_file: Path) -> dict[str, Any]:
    """Replies the relay did not take yet, so a retry does not run the model again."""
    with _STATE_LOCK:
        return _read_drafts_unlocked(state_file)


def _read_drafts_unlocked(state_file: Path) -> dict[str, Any]:
    try:
        data = json.loads(state_file.with_name("drafts.json").read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def save_drafts(drafts: dict[str, Any], state_file: Path) -> None:
    with _STATE_LOCK:
        _write_drafts_unlocked(drafts, state_file)


def _write_drafts_unlocked(drafts: dict[str, Any], state_file: Path) -> None:
    try:
        state_file.parent.mkdir(parents=True, exist_ok=True)
        recent = dict(list(drafts.items())[-20:])
        state_file.with_name("drafts.json").write_text(json.dumps(recent, ensure_ascii=False), encoding="utf-8")
    except OSError:
        pass


def _update_draft(item_id: str, entry: dict[str, Any] | None, state_file: Path) -> None:
    with _STATE_LOCK:
        drafts = _read_drafts_unlocked(state_file)
        if entry is None:
            if drafts.pop(item_id, None) is not None:
                _write_drafts_unlocked(drafts, state_file)
        else:
            drafts[item_id] = entry
            _write_drafts_unlocked(drafts, state_file)


IN_PROCESS_AUTO_REPLY = "__builtin_auto_responder__"
_RESPONDER_LOCK = threading.Lock()
_RESPONDER_MOD: Any = None
_HEAVY_CLI_SOURCES = frozenset({"claude", "antigravity", "gpt"})
_HEAVY_CLI_SEM_LOCK = threading.Lock()
_HEAVY_CLI_SEM: threading.Semaphore | None = None
_HEAVY_CLI_SEM_INIT = False


def _detect_low_ram_limit() -> int:
    raw = os.environ.get("AI_OFFICE_MAX_HEAVY_CLI", "").strip()
    if raw:
        try:
            return max(0, int(raw))
        except ValueError:
            return 0
    if sys.platform.startswith("linux"):
        try:
            for line in Path("/proc/meminfo").read_text(encoding="utf-8").splitlines():
                if line.startswith("MemTotal:"):
                    kb = int(line.split()[1])
                    if kb <= 1_650_000:  # <= ~1.6GB RAM (e.g. Oracle 1GB free VM): avoid simultaneous heavy CLI swap thrash
                        return 1
                    break
        except Exception:
            pass
    return 0


def _get_heavy_cli_sem() -> threading.Semaphore | None:
    global _HEAVY_CLI_SEM, _HEAVY_CLI_SEM_INIT
    if _HEAVY_CLI_SEM_INIT:
        return _HEAVY_CLI_SEM
    with _HEAVY_CLI_SEM_LOCK:
        if not _HEAVY_CLI_SEM_INIT:
            limit = _detect_low_ram_limit()
            _HEAVY_CLI_SEM = threading.Semaphore(limit) if limit > 0 else None
            _HEAVY_CLI_SEM_INIT = True
    return _HEAVY_CLI_SEM


def _get_builtin_responder() -> Any:
    global _RESPONDER_MOD
    if _RESPONDER_MOD is not None:
        return _RESPONDER_MOD
    with _RESPONDER_LOCK:
        if _RESPONDER_MOD is None:
            import importlib.util

            responder_path = SCRIPT_DIR / "auto_responder.py"
            spec = importlib.util.spec_from_file_location("ai_office_builtin_responder", responder_path)
            if not spec or not spec.loader:
                raise RuntimeError(f"auto_responder.py 로드 실패: {responder_path}")
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
            _RESPONDER_MOD = mod
    return _RESPONDER_MOD


def run_handler_with_files(handler_cmd: str, item: dict[str, Any]) -> tuple[str, list[Path]]:
    """Return (reply_text, output_file_paths). Preserves monkeypatched run_handler in tests."""
    if run_handler is not _DEFAULT_RUN_HANDLER:
        return run_handler(handler_cmd, item), []
    data = FILE_TOKEN.sub("", json.dumps(item, ensure_ascii=False))
    if handler_cmd == IN_PROCESS_AUTO_REPLY:
        source = str(item.get("source") or "").strip().lower()
        sem = _get_heavy_cli_sem() if source in _HEAVY_CLI_SOURCES else None
        with cli_run.slot(sem):
            try:
                clean_item = json.loads(data)
                responder = _get_builtin_responder()
                if hasattr(responder, "generate_reply_with_files"):
                    _backend, reply, files = responder.generate_reply_with_files(clean_item)
                    return str(reply or "").strip(), [Path(f) for f in (files or [])]
                _backend, reply = responder.generate_reply(clean_item)
                return str(reply or "").strip(), []
            except Exception as exc:
                print(f"[ai-office] {exc}", file=sys.stderr)
                return "", []
    try:
        proc = cli_run.run(handler_cmd, input=data, shell=True, timeout=HANDLER_TIMEOUT_SEC)
    except subprocess.TimeoutExpired:
        return "", []
    if proc.returncode != 0:
        print(f"[ai-office] {(proc.stderr or '').strip()[:300]}", file=sys.stderr)
        return "", []
    return (proc.stdout or "").strip(), []


def run_handler(handler_cmd: str, item: dict[str, Any]) -> str:
    """The handler's reply, "__PASS__", or "" when it could not answer."""
    reply, _files = run_handler_with_files(handler_cmd, item)
    return reply


_DEFAULT_RUN_HANDLER = run_handler


def default_auto_reply_cmd() -> str:
    return IN_PROCESS_AUTO_REPLY


def waiting_cards(item: dict[str, Any], source: str) -> list[dict[str, Any]] | None:
    """Tasks waiting for approval, sent along with a reply so the apps need not read them out of its text."""
    try:
        cards = _get_builtin_responder().waiting_cards(item, source)
    except Exception as exc:  # noqa: BLE001 - the reply matters more
        print(f"[ai-office] {source} waiting cards: {exc}", file=sys.stderr)
        return None
    room = str(item.get("room") or "").strip()
    # The relay ignores a list with a longer scope.
    return cards and [{**card, "scope": private_email.mask_text(card["scope"], room)[:200]} for card in cards]


def process_once(
    relay_url: str,
    source: str,
    api_key: str,
    *,
    auto_pass: bool = False,
    auto_guard_sensitive: bool = False,
    handler_cmd: str = "",
    state_file: Path = DEFAULT_STATE_FILE,
) -> dict[str, Any]:
    """Run one poll cycle: signal -> (if pending) pending -> optional safe handling."""
    sig = check_signal(relay_url, source, api_key)
    has_pending = bool(sig.get("has_pending"))
    count = int(sig.get("count", 0))
    if not has_pending:
        return {"has_pending": False, "count": 0, "items": []}

    items = fetch_pending(relay_url, source, api_key)
    replied_ids = load_replied_ids(state_file)
    drafts = load_drafts(state_file)
    handled: list[dict[str, Any]] = []

    def cards_now(item: dict[str, Any]) -> list[dict[str, Any]] | None:
        return waiting_cards(item, source) if handler_cmd == IN_PROCESS_AUTO_REPLY else None

    def finish(
        item: dict[str, Any],
        action: str,
        reply: str | None = None,
        output_files: list[Path] | None = None,
    ) -> None:
        """Send the reply (uploading any local output files first), or a pass, and remember it."""
        item_id = str(item["id"])
        if reply is None:
            post_pass(relay_url, api_key, item_id)
        else:
            att_ids: list[str] = []
            item_room_name = str(item.get("room") or "").strip()
            reply = private_email.mask_text(reply, item_room_name)
            for fpath in (output_files or []):
                att_id = upload_attachment(relay_url, api_key, fpath, room=item_room_name)
                if att_id:
                    att_ids.append(att_id)
            extra: dict[str, Any] = {"attachments": att_ids} if att_ids else {}
            waiting = cards_now(item)
            if waiting is not None:
                extra["waiting"] = waiting
            post_reply(relay_url, api_key, item_id, reply, **extra)
        if drafts.pop(item_id, None):
            _update_draft(item_id, None, state_file)
        replied_ids.append(item_id)
        _record_replied_id(item_id, state_file)
        handled.append({"id": item_id, "action": action})

    def with_later(item: dict[str, Any], pending: list[dict[str, Any]]) -> dict[str, Any]:
        return {**item, "later": later_remarks(item, source, pending)}

    def still_pending(item: dict[str, Any]) -> bool:
        """False once the user pressed stop: the relay then no longer lists the item as pending."""
        return any(i.get("id") == item["id"] for i in fetch_pending(relay_url, source, api_key))

    def handle(item: dict[str, Any], may_retry: bool = True) -> None:
        remarks = remarks_to_answer(item, source)
        said = [body for _sender, body in remarks]
        if auto_pass and not said:
            finish(item, "pass")
            return

        meeting_id = item.get("meeting_id")
        msg = said[-1] if said else str(item.get("message") or "")
        sensitive = auto_guard_sensitive and any(is_sensitive_request(text) for text in said)
        if not sensitive and not handler_cmd:
            notify_macos(f"AI 비서실 ({source})", f"새 지시 {count}건: {msg[:80]}")
            handled.append({"id": item["id"], "action": "notified", "preview": msg[:120]})
            return

        # Take the floor before running a model, so waiting costs no usage.
        # Mentioned or direct 1:1 items bypass the claim queue on the relay, saving 1 HTTP round-trip.
        is_priority = source in (item.get("mentioned") or []) or item.get("target") == source
        if meeting_id and item.get("mode") == "free" and not is_priority:
            position = claim_turn(relay_url, source, api_key, meeting_id)
            if position > 1:
                handled.append({"id": item["id"], "action": "waiting"})
                return

        if sensitive:
            raw_owner = " ".join(str(item.get("owner_name") or "").split()).strip().lstrip("@").strip()
            if raw_owner:
                who = raw_owner if raw_owner.endswith("님") else f"{raw_owner}님"
            else:
                who = "lee님" if str(item.get("room") or "lee").strip().lower() in ("", "lee", "default") else "사용자님"
            finish(item, "asked_lee", (
                f"{who}, 메일·결제·삭제·게시·예약이나 민감 정보가 포함된 요청은 바로 실행하지 않아요. "
                "진행해도 괜찮을지 한 번만 확인해 주세요! (근거: 비서실 안전 규칙 5번)"
            ))
            return

        draft = drafts.get(str(item["id"])) or {}
        out_files: list[Path] = []
        if draft.get("said") == said:
            out = draft["reply"]
        else:
            # The model may stay silent only when another assistant spoke to it.
            senders = [sender for sender, _body in remarks]
            is_owner_direct = bool(senders) and all(sender == "web" for sender in senders)
            must_answer = item.get("mode") == "round" or any(sender in ("web", "muse") for sender in senders)
            sess_att_dir, local_atts = sync_session_attachments(relay_url, api_key, item)
            request = {
                **item,
                "answer_to": said,
                "answer_senders": senders,
                "is_owner_direct": is_owner_direct,
                "must_answer": must_answer,
                "session_attachments_dir": str(sess_att_dir) if sess_att_dir else "",
                "local_attachments": local_atts,
            }
            with cli_run.job(lambda: not still_pending(item)) as run_job:
                try:
                    out, out_files = run_handler_with_files(handler_cmd, request)
                finally:
                    report_limit_status(relay_url, api_key, run_job.limits)
            if out and not out_files:
                entry = {"said": said, "reply": out}
                drafts[str(item["id"])] = entry
                _update_draft(str(item["id"]), entry, state_file)
        if may_retry and not out_files:
            # A model run takes a while. If someone added an instruction meanwhile, answer that too.
            pending = fetch_pending(relay_url, source, api_key)
            now = next((with_later(i, pending) for i in pending if i.get("id") == item["id"]), None)
            if now and remarks_to_answer(now, source) != remarks:
                handle(now, may_retry=False)
                return

        if out == "__PASS__":
            finish(item, "pass")
        elif out:
            finish(item, "replied", out, output_files=out_files)
        else:
            # Answer anyway: a silent failure would hold the floor and look like nobody heard.
            notify_macos(f"AI 비서실 ({source})", f"자동응답 실패 · 새 지시: {msg[:70]}")
            raw_owner = " ".join(str(item.get("owner_name") or "").split()).strip().lstrip("@").strip()
            fail_msg = FAILED_NOTICE
            if raw_owner:
                who = raw_owner if raw_owner.endswith("님") else f"{raw_owner}님"
                fail_msg = FAILED_NOTICE.replace("lee님", who)
            finish(item, "handler_failed", fail_msg)

    for item in items:
        item_id = str(item.get("id") or "")
        if not item_id:
            continue
        if item_id in replied_ids:
            handled.append({"id": item_id, "action": "already_handled"})
            continue
        try:
            handle(with_later(item, items))
        except cli_run.Cancelled:
            if drafts.pop(item_id, None):
                _update_draft(item_id, None, state_file)
            replied_ids.append(item_id)
            _record_replied_id(item_id, state_file)
            handled.append({"id": item_id, "action": "cancelled"})
            # A stopped job sends no reply, but the card that started it is used up.
            waiting = cards_now(item)
            if waiting is not None:
                try:
                    post_pass(relay_url, api_key, item_id, waiting=waiting)
                except RuntimeError as exc:
                    print(f"[ai-office] {source} {item_id}: {exc}", file=sys.stderr)
        except RuntimeError as exc:
            # Leave it pending: the next run tries again, and the other items still get their turn.
            print(f"[ai-office] {source} {item_id}: {exc}", file=sys.stderr)
            handled.append({"id": item_id, "action": "error"})

    return {"has_pending": True, "count": count, "items": handled}


def process_sources(relay_url: str, sources: list[str], api_key: str, **options: Any) -> dict[str, Any]:
    """One poll cycle per assistant in parallel. One assistant's error does not stop the others."""
    def _run_one(source: str) -> dict[str, Any]:
        try:
            return process_once(relay_url, source, api_key, **options)
        except RuntimeError as exc:
            return {"error": str(exc)}

    if len(sources) <= 1:
        return {s: _run_one(s) for s in sources}

    results: dict[str, Any] = {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(sources)) as pool:
        future_map = {s: pool.submit(_run_one, s) for s in sources}
        for s in sources:
            results[s] = future_map[s].result()
    return results


_DEFAULT_PROCESS_SOURCES = process_sources


def _build_worker_specs(
    sources: list[str],
    api_key: str,
    extra_room_keys: dict[str, str] | None = None,
) -> list[tuple[str, str, str]]:
    """Return list of (worker_label, source_name, api_key) covering primary sources and per-room auto-Muse keys."""
    specs: list[tuple[str, str, str]] = [(src, src, api_key) for src in sources]
    for room, rkey in sorted((extra_room_keys or {}).items()):
        if rkey:
            specs.append((f"muse:{room}", "muse", rkey))
    return specs


def _run_independent_source_loops(
    relay_url: str,
    worker_specs: list[tuple[str, str, str]],
    interval: int,
    options: dict[str, Any],
    wake_event: threading.Event,
    sse_connected: threading.Event,
    room_sync: Any = None,
    room_sync_interval: float = 60.0,
    stop_event: threading.Event | None = None,
) -> None:
    """Run an independent wakeable worker thread per assistant/room so fast agents never wait behind slow CLIs.

    room_sync (optional) is called every room_sync_interval seconds and returns newly created {room: muse_key};
    each new room gets its own worker without restarting the poller."""
    source_events = {label: threading.Event() for label, _src, _key in worker_specs}
    stop_event = stop_event or threading.Event()
    print_lock = threading.Lock()

    def _worker(label: str, src: str, key: str, ev: threading.Event) -> None:
        while not stop_event.is_set():
            ev.clear()
            try:
                res = process_once(relay_url, src, key, **options)
            except RuntimeError as exc:
                res = {"error": str(exc)}
            except Exception as exc:
                res = {"error": str(exc)}
            if res.get("has_pending") or "error" in res:
                stamp = time.strftime("[%Y-%m-%d %H:%M:%S] ")
                with print_lock:
                    print(stamp + json.dumps({label: res}, ensure_ascii=False), flush=True)
            # 방별 뮤즈 워커는 SSE(대표 방)로 안 깨워지므로 항상 짧은 주기로 확인
            wait_sec = interval if label.startswith("muse:") else (max(30, interval) if sse_connected.is_set() else interval)
            ev.wait(timeout=wait_sec)

    threads: list[threading.Thread] = []

    def _start(label: str, src: str, key: str) -> None:
        ev = threading.Event()
        source_events[label] = ev
        ev.set()
        t = threading.Thread(target=_worker, args=(label, src, key, ev), name=f"ai-office-{label}", daemon=True)
        t.start()
        threads.append(t)

    for label, src, key in worker_specs:
        _start(label, src, key)

    last_sync = 0.0
    try:
        while not stop_event.is_set():
            if room_sync and time.monotonic() - last_sync >= room_sync_interval:
                last_sync = time.monotonic()
                try:
                    for room, rkey in sorted((room_sync() or {}).items()):
                        label = f"muse:{room}"
                        if rkey and label not in source_events:
                            _start(label, "muse", rkey)
                except Exception:  # noqa: BLE001
                    pass
            if wake_event.wait(timeout=min(1.0, max(0.02, room_sync_interval))):
                wake_event.clear()
                for ev in list(source_events.values()):
                    ev.set()
    finally:
        stop_event.set()
        for ev in list(source_events.values()):
            ev.set()


def start_sse_listener(
    relay_url: str,
    api_key: str,
    wake_event: threading.Event,
    connected_event: threading.Event,
    stop_event: threading.Event | None = None,
) -> threading.Thread:
    """Subscribe to GET /api/chat/events (SSE) and wake the poller in <100ms on any update."""

    def _run() -> None:
        url = f"{relay_url}/api/chat/events"
        while not (stop_event and stop_event.is_set()):
            req = urllib.request.Request(
                url,
                headers={
                    "X-API-Key": api_key,
                    "Accept": "text/event-stream",
                    "Cache-Control": "no-cache",
                    "User-Agent": "antigravity-ai-office-poller/1.0",
                },
                method="GET",
            )
            retry_delay = 3.0
            try:
                with urllib.request.urlopen(req, timeout=35) as resp:
                    connected_event.set()
                    wake_event.set()
                    for raw_line in resp:
                        if stop_event and stop_event.is_set():
                            break
                        line = raw_line.decode("utf-8", errors="replace").strip()
                        if line.startswith("event: update") or line.startswith("event: ready"):
                            wake_event.set()
            except urllib.error.HTTPError as exc:
                if exc.code == 404:
                    retry_delay = 30.0  # Relay not yet updated with /api/chat/events; rely on polling fallback.
            except Exception:
                pass
            finally:
                connected_event.clear()
            if stop_event:
                stop_event.wait(retry_delay)
            else:
                time.sleep(retry_delay)

    thread = threading.Thread(target=_run, name="ai-office-sse", daemon=True)
    thread.start()
    return thread


# CLI 이름 → 화면의 비서 이름. 한도는 모델 쪽 것이라 어느 비서가 불렀든 그 모델 이름으로 알린다.
LIMIT_CLI_SOURCE = {"claude": "claude", "agy": "antigravity", "codex": "gpt", "gemini": "gemini"}
_LAST_LIMIT_STATUS: dict[tuple[str, str], tuple[str, str | None]] = {}
_LIMIT_STATUS_LOCK = threading.Lock()


def report_limit_status(relay_url: str, api_key: str, limits: dict[str, dict[str, Any]]) -> None:
    """CLI가 한도 소진을 알렸거나 다시 답하기 시작하면 릴레이 비서 상태를 바꾼다. 바뀔 때만 보낸다."""
    for cli, entry in (limits or {}).items():
        source = LIMIT_CLI_SOURCE.get(cli)
        if not source or not isinstance(entry, dict):
            continue
        status = str(entry.get("status") or "")
        reset_at = entry.get("reset_at") or None
        key = (relay_url, source)
        with _LIMIT_STATUS_LOCK:
            previous = _LAST_LIMIT_STATUS.get(key)
            if previous == (status, reset_at):  # 재시작 뒤 첫 정상은 한 번 보내 예전 한도 소진 표시를 지운다
                continue
            _LAST_LIMIT_STATUS[key] = (status, reset_at)
        payload: dict[str, Any] = {"source": source, "status": status}
        if reset_at:
            payload["reset_at"] = reset_at
        try:
            _request_json("POST", f"{relay_url}/api/chat/agent-status", api_key, payload)
            print(f"[ai-office] {source} 한도 상태: {status}" + (f" (초기화 {reset_at})" if reset_at else ""), flush=True)
        except Exception as exc:  # noqa: BLE001 - must never break replies
            with _LIMIT_STATUS_LOCK:
                _LAST_LIMIT_STATUS.pop(key, None)
            print(f"[ai-office] {source} 한도 상태 보고 실패: {type(exc).__name__}", flush=True)


USAGE_REPORT_SEC = int(os.environ.get("AI_OFFICE_USAGE_REPORT_SEC", "300") or 0)


def post_agent_usage(relay_url: str, api_key: str, payload: dict[str, Any]) -> dict[str, Any]:
    return _request_json("POST", f"{relay_url}/api/chat/agent-usage", api_key, payload)


def usage_report_once(relay_url: str, api_key: str, sources: list[str]) -> str:
    """Send usage once and return a one-line summary (no numbers, no keys) for the log."""
    import usage_meter  # local import keeps the poller CLI usable without it

    results: list[str] = []

    def post(payload: dict[str, Any]) -> None:
        try:
            post_agent_usage(relay_url, api_key, payload)
            results.append(f"{payload['source']} ok")
        except Exception as exc:  # noqa: BLE001 - logged, never breaks replies
            results.append(f"{payload['source']} 실패({type(exc).__name__}: {str(exc)[:80]})")
            raise

    agy = ""
    if "antigravity" in sources:
        try:
            agy = usage_meter.refresh_agy_limits(os.environ.get("AI_OFFICE_AGY_MODEL", "gemini-4-neon"))
        except Exception as exc:  # noqa: BLE001 - a quota read must never stop the report
            agy = f"오류({type(exc).__name__})"
    usage_meter.report(post, sources)
    tail = f" / agy 한도 {agy}" if agy else ""
    if not results:
        return f"사용량 보고: 아직 기록 없음 ({usage_meter.usage_file()}){tail}"
    return "사용량 보고: " + ", ".join(results) + tail


def start_usage_reporter(relay_url: str, api_key: str, sources: list[str], interval: int = USAGE_REPORT_SEC) -> threading.Thread | None:
    """Send this machine's model usage to the relay every few minutes, for the model menu. 0 turns it off.

    Logs a line only when the result changes, so the journal shows whether reports reach the relay.
    """
    if interval <= 0:
        return None

    def loop() -> None:
        last = ""
        while True:
            try:
                line = usage_report_once(relay_url, api_key, sources)
            except Exception as exc:  # noqa: BLE001
                line = f"사용량 보고 오류: {type(exc).__name__}"
            if line != last:
                print(f"[ai-office] {line}", flush=True)
                last = line
            time.sleep(max(60, interval))

    thread = threading.Thread(target=loop, name="ai-office-usage", daemon=True)
    thread.start()
    return thread


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="AI 비서실 실시간 SSE + 3초 병렬 폴러/CLI")
    parser.add_argument("--relay-url", default=DEFAULT_RELAY_URL)
    parser.add_argument("--source", "--sources", default=DEFAULT_SOURCE, help="답할 비서. 쉼표로 여럿 지정 (antigravity,claude,gemini)")
    parser.add_argument("--key-file", type=Path, default=DEFAULT_KEY_FILE)
    parser.add_argument("--room-keys-dir", type=Path, default=DEFAULT_ROOM_KEYS_DIR)
    parser.add_argument("--auto-room-keys", action="store_true", help="(Oracle 전용) 새 가족 방이 생기면 방별 뮤즈 키를 자동 발급해 바로 응답")
    parser.add_argument("--state-file", type=Path, default=DEFAULT_STATE_FILE)
    parser.add_argument("--once", action="store_true", help="1회 신호/대기 지시 확인")
    parser.add_argument("--loop", action="store_true", help="실시간 SSE 푸시 + 폴백 주기 확인 (기본 3초)")
    parser.add_argument("--interval", type=int, default=DEFAULT_INTERVAL_SEC)
    parser.add_argument("--auto-pass", action="store_true", help="다른 비서 전용 지시는 자동 pass")
    parser.add_argument("--auto-guard", action="store_true", help="민감 요청 자동 차단 및 lee 확인 요청")
    parser.add_argument("--auto-reply", action="store_true", help="내장 auto_responder.py로 자동 답변 전송")
    parser.add_argument("--handler-cmd", default=os.environ.get("AI_OFFICE_HANDLER_CMD", ""))
    parser.add_argument("--reply", nargs=2, metavar=("ID", "TEXT"), help="지시 ID에 답변 전송")
    parser.add_argument("--pass-id", metavar="ID", help="지시 ID를 pass 처리")
    args = parser.parse_args(argv)

    try:
        api_key = load_api_key(args.key_file)
    except RuntimeError as exc:
        print(f"[ai-office] {exc}", file=sys.stderr)
        return 2

    if args.reply:
        item_id, text = args.reply
        res = post_reply(args.relay_url, api_key, item_id, text)
        print(json.dumps(res, ensure_ascii=False))
        return 0

    if args.pass_id:
        res = post_pass(args.relay_url, api_key, args.pass_id)
        print(json.dumps(res, ensure_ascii=False))
        return 0

    handler_cmd = args.handler_cmd or (default_auto_reply_cmd() if args.auto_reply else "")

    sources = [x.strip() for x in args.source.split(",") if x.strip()]
    unknown = [x for x in sources if x not in ALIASES]
    if unknown or not sources:
        print(f"[ai-office] 모르는 비서 이름: {', '.join(unknown) or '(없음)'}", file=sys.stderr)
        return 2
    options = {
        "auto_pass": args.auto_pass,
        "auto_guard_sensitive": args.auto_guard,
        "handler_cmd": handler_cmd,
        "state_file": args.state_file,
    }

    if args.auto_room_keys:
        sync_room_muse_keys(args.relay_url, api_key, args.room_keys_dir)
    extra_room_keys = load_extra_room_keys(args.room_keys_dir)
    if args.auto_room_keys or extra_room_keys:
        os.environ["AI_OFFICE_SHARED_SERVER"] = "1"  # local_task_runner: isolate guest rooms' tasks
    worker_specs = _build_worker_specs(sources, api_key, extra_room_keys)
    labels = [label for label, _src, _key in worker_specs]

    interval = max(2, args.interval)
    wake_event = threading.Event()
    sse_connected = threading.Event()
    if args.loop:
        cli_run.exit_on_sigterm()
        print(
            f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] polling {','.join(labels)} (SSE push + {interval}s fallback)",
            flush=True,
        )
        start_sse_listener(args.relay_url, api_key, wake_event, sse_connected)
        start_usage_reporter(args.relay_url, api_key, sources)
        if ((len(worker_specs) > 1) or args.auto_room_keys) and process_sources is _DEFAULT_PROCESS_SOURCES:
            _run_independent_source_loops(
                args.relay_url, worker_specs, interval, options, wake_event, sse_connected,
                room_sync=(lambda: sync_room_muse_keys(args.relay_url, api_key, args.room_keys_dir))
                if args.auto_room_keys else None,
            )
            return 0

    while True:
        wake_event.clear()
        res = process_sources(args.relay_url, sources, api_key, **options)
        if not args.loop:
            print(json.dumps(res, ensure_ascii=False), flush=True)
            return 1 if all("error" in r for r in res.values()) else 0
        if any(r.get("has_pending") or "error" in r for r in res.values()):
            stamp = time.strftime("[%Y-%m-%d %H:%M:%S] ")
            print(stamp + json.dumps(res, ensure_ascii=False), flush=True)
        wait_sec = max(30, interval) if sse_connected.is_set() else interval
        wake_event.wait(timeout=wait_sec)


if __name__ == "__main__":
    raise SystemExit(main())
