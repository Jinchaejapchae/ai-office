"""초대한 방으로 나가는 답과 파일에서 이 컴퓨터에 로그인한 클로드 계정의 이메일을 가린다.

Claude CLI puts the account's e-mail address in every prompt and has no switch to leave it out, so
the model in an invited person's room knows the owner's address. The prompt tells it not to say it;
this is the check that does not depend on the model. It cannot catch an address that is spelled out
in another way (letter by letter, encoded) or that is compressed or drawn, as in most PDFs, Office files,
zips and images.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import threading
import time
from pathlib import Path

MASK = "(이메일 가림)"
OWNER_ROOMS = frozenset({"", "lee", "default"})  # same rooms as auto_responder._is_primary_room
_EMAIL_RE = re.compile(r"(?<![A-Za-z0-9.+_-])[A-Za-z0-9.+_-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+")
# Bounded gaps: an open-ended one next to another space match takes hours on a long run of spaces.
_GAP = r"[\s*_`\\\u200b\u200c\u200d\u2060\ufeff]{0,4}"
_OPEN, _CLOSE = r"[(\[{（]\s?", r"\s?[)\]}）]"
_AT = rf"{_GAP}(?:@|＠|%40|&#0{{0,4}}64;|&#x0{{0,4}}40;|&commat;|{_OPEN}(?:at|@|골뱅이){_CLOSE}|(?<=\s)at(?=\s)|골뱅이){_GAP}"
_DOT = rf"{_GAP}(?:\.|．|%2e|&#0{{0,4}}46;|&#x0{{0,4}}2e;|&period;|{_OPEN}(?:dot|\.|점){_CLOSE}|(?<=\s)dot(?=\s)|점|닷){_GAP}"
# Not in the middle of someone else's address (hakim@ for kim@), but still after "\n" or "%3A" in a JSON or URL.
_START = r"(?:(?<![A-Za-z0-9])|(?<=\\[nrt])|(?<=%[0-9A-Fa-f]{2}))(?<![A-Za-z0-9][.+-])"
_END = r"(?!-?[A-Za-z0-9])"
_RETRY_SEC = 60
_LOCK = threading.Lock()
_last_good = ""
_last_try: tuple[float, bool] | None = None  # when the CLI was asked, and whether it may be logged in


def _email_from_config() -> str:
    folder = os.environ.get("CLAUDE_CONFIG_DIR", "").strip()
    path = (Path(folder) if folder else Path.home()) / ".claude.json"
    try:
        account = json.loads(path.read_text(encoding="utf-8")).get("oauthAccount") or {}
        return str(account.get("emailAddress") or "").strip()
    except (OSError, ValueError, AttributeError):
        return ""


def _ask_cli() -> tuple[str, bool]:
    """(address, may be logged in) for a login that left no address in the config file."""
    from auto_responder import _find_binary  # the lookup that decides whether Claude can answer at all

    binary = _find_binary("claude")
    if not binary:
        return "", False
    try:
        proc = subprocess.run([binary, "auth", "status"], capture_output=True, text=True, timeout=15, stdin=subprocess.DEVNULL)
        status = json.loads(proc.stdout)
        return str(status.get("email") or "").strip(), status.get("loggedIn") is not False
    except (OSError, ValueError, AttributeError, subprocess.SubprocessError):
        return "", True


def _valid(email: str) -> str:
    """The address, or "" for a typo, which must count as unknown and not as nothing to hide."""
    email = email.strip().lower()
    return email if _EMAIL_RE.fullmatch(email) else ""


def _login_email() -> tuple[str, bool]:
    """(address, known). Not known means a login whose address could not be read."""
    global _last_good, _last_try
    with _LOCK:
        email = _valid(_email_from_config()) or _valid(os.environ.get("AI_OFFICE_CLAUDE_EMAIL", ""))
        if not email and not _last_good:
            if _last_try is None or time.monotonic() - _last_try[0] >= _RETRY_SEC:
                email, may_be_logged_in = _ask_cli()
                email = _valid(email)
                _last_try = (time.monotonic(), may_be_logged_in)
                if may_be_logged_in and not email:
                    print(
                        "[ai-office] 클로드 계정 이메일을 알 수 없어 초대한 방에서는 모든 이메일 주소를 가립니다. "
                        "AI_OFFICE_CLAUDE_EMAIL에 그 계정의 주소를 적으면 그 주소만 가립니다.", file=sys.stderr)
            if not email:
                return "", not _last_try[1]
        _last_good = email or _last_good
        return _last_good, True


def _emails() -> list[str] | None:
    """The Claude login and AI_OFFICE_PRIVATE_EMAILS (comma separated), or None when the login's
    address is unknown, so every address has to be hidden."""
    login, known = _login_email()
    if not known:
        return None
    found = [login, os.environ.get("AI_OFFICE_CLAUDE_EMAIL", ""), *os.environ.get("AI_OFFICE_PRIVATE_EMAILS", "").split(",")]
    return [e for e in dict.fromkeys(map(_valid, found)) if e]


def _pattern() -> re.Pattern[str] | None:
    emails = _emails()
    if emails is None:
        return _EMAIL_RE
    if not emails:
        return None

    def loose(part: str) -> str:
        return _DOT.join(re.escape(p) for p in part.split("."))

    either = "|".join(_AT.join(loose(p) for p in e.split("@", 1)) for e in emails)
    return re.compile(f"{_START}(?:{either}){_END}", re.IGNORECASE)


def _mask_binary(raw: bytes) -> bytes:
    """Overwrite plainly stored addresses with as many x's, so offsets inside the file still fit."""
    pattern = _pattern()
    if pattern is None:
        return raw
    if pattern is _EMAIL_RE:
        # Long enough that compressed data practically never looks like one. \0 allows UTF-16 and UTF-32.
        wide = [rb"(?:[A-Za-z0-9.+_-]\0{0,3}){4,64}@\0{0,3}(?:[A-Za-z0-9-]\0{0,3}){4,63}(?:\.\0{0,3}(?:[A-Za-z0-9-]\0{0,3}){2,63}){1,4}"]
    else:
        raw = pattern.sub(lambda m: "x" * len(m.group()), raw.decode("latin-1")).encode("latin-1")
        encodings = ("ascii", "utf-16-le", "utf-16-be", "utf-32-le", "utf-32-be")
        wide = [re.escape(e.encode(enc)) for e in _emails() or [] for enc in encodings]
    for expression in wide:
        raw = re.sub(expression, lambda m: re.sub(rb"[^\0]", b"x", m.group()), raw, flags=re.IGNORECASE)
    return raw


def mask_text(text: str, room: str, mask: str = MASK) -> str:
    if room.strip().lower() in OWNER_ROOMS:
        return text
    pattern = _pattern()
    return pattern.sub(mask, text) if pattern else text


def mask_file(raw: bytes, room: str) -> bytes:
    if room.strip().lower() in OWNER_ROOMS:
        return raw
    if raw.startswith(b"%PDF"):
        return _mask_binary(raw)
    if raw[:2] in (b"\xff\xfe", b"\xfe\xff"):
        encodings = ["utf-16-le" if raw[:2] == b"\xff\xfe" else "utf-16-be"]  # the mark itself stays in the text
    elif b"\0" in raw:
        return _mask_binary(raw)
    else:
        encodings = ["utf-8", "cp949", "latin-1"]  # latin-1 keeps every byte of text in a mixed encoding
    for encoding in encodings:
        try:
            text = raw.decode(encoding)
        except UnicodeDecodeError:
            continue
        masked = mask_text(text, room, "(email)" if encoding == "latin-1" else MASK)
        out = masked.encode(encoding) if masked != text else raw
        return _mask_binary(out) if encoding.startswith("utf-16") else out  # the mark may be a false one
    return _mask_binary(raw)
