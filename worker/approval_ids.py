"""작업 번호: ties an approval answer to the one card it was pressed on.

A card used to be answered with a bare "승인", so a button on an old card could start whatever
was waiting by then. Every pending record now has a short number, the card shows it
(`**로컬 작업 승인 대기** (`repo` · 작업 번호 `#k7q2m` …`), and an answer that carries a number only
works on the record with that number. A bare "승인" still answers the current card, as before.

The apps recognise a card by its banner text, so text written by a model must not be able to look
like one: `strip_foreign_banners` leaves only the banner lines made here for the same reply.
"""

from __future__ import annotations

import re
import secrets
import threading
from collections.abc import Iterable

_ALPHABET = "23456789abcdefghjkmnpqrstuvwxyz"  # no 0/o, 1/l/i
_ID_TAIL_RE = re.compile(rf"#([{_ALPHABET}]{{5}})$", re.IGNORECASE)
_LABEL_TAIL_RE = re.compile(r"(?:작업 ?)?번호$")
_MAX_ANSWER_CHARS = 120  # An answer is a word and a number; longer text is a message, so do not parse it.
# With Coding ON an app that does not know numbers turns `승인 #k7q2m` into `[작업] <repo> 승인 #k7q2m`.
_WORK_WRAP_RE = re.compile(r"^\[작업\] ?(?:\S+ )?(?=\S)")
# Same text as APPROVAL_BANNER_RE in the web app and ApprovalState.swift in the Mac app.
# JavaScript's \s also matches U+FEFF, Python's does not.
_BANNER_RE = re.compile(r"\*\*(로컬 작업 승인 대기|PR 올리기 대기|PR 머지 대기)\*\*(?=[\s\ufeff]*\(`)")

_reply = threading.local()  # the banner lines made for the reply this thread is writing


def begin_reply() -> None:
    """Forget earlier banner lines: a model that repeats an old card must not bring it back."""
    _reply.made = []


def new_id() -> str:
    return "".join(secrets.choice(_ALPHABET) for _ in range(5))


def split_id(text: str) -> tuple[str, str]:
    """`승인 #k7q2m` -> (`승인`, `k7q2m`). Without a number at the end: (text, "")."""
    body = (text or "").strip()
    if len(body) > _MAX_ANSWER_CHARS or "#" not in body:
        return body, ""
    core = body.rstrip(" \t\r\n)]`*!.~?")
    m = _ID_TAIL_RE.search(core)
    if not m:
        return body, ""
    word = _LABEL_TAIL_RE.sub("", core[: m.start()].rstrip(" \t\r\n([`*")).rstrip(" \t\r\n([`*")
    return (word, m.group(1).lower()) if word else (body, "")


def parse_answer(text: str, patterns: Iterable[re.Pattern[str]]) -> tuple[str, str]:
    """(answer word, number) when the text is one of `patterns` plus a number; else (text, "")."""
    body = (text or "").strip()
    word, task_id = split_id(body)
    if task_id:
        for candidate in (word, _WORK_WRAP_RE.sub("", " ".join(word.split()), count=1)):
            if any(p.match(candidate) for p in patterns):
                return candidate, task_id
    return body, ""


def record_id(record: dict | None) -> str:
    return str((record or {}).get("task_id") or "").lower()


def mismatch(reply_id: str, record: dict | None) -> bool:
    """True when the answer names a card other than the one waiting. No number in the answer: never."""
    return bool(reply_id) and reply_id != record_id(record)


def banner_head(title: str, scope: str, task_id: str, rest: str = "") -> str:
    """The first line of a card, remembered as written by us for this reply."""
    number = f" · 작업 번호 `#{task_id}`" if task_id else ""
    # A backtick or line break in the scope would end it early and hide the real one.
    clean_scope = re.sub(r"[`\r\n]+", " ", scope).strip() or "-"
    line = f"**{title}** (`{clean_scope}`{number}{rest})"
    if not hasattr(_reply, "made"):
        _reply.made = []
    _reply.made.append(line)
    return line


def strip_foreign_banners(text: str) -> str:
    """Take the card look (`**…**`) off any banner we did not write for this reply."""
    body = text or ""
    if "대기**" not in body:
        return body
    ours = tuple(getattr(_reply, "made", ()))

    def plain(m: re.Match[str]) -> str:
        return m.group(0) if ours and body.startswith(ours, m.start()) else m.group(1)

    return _BANNER_RE.sub(plain, body)


def stale_reply(reply_id: str, record: dict | None = None) -> str:
    current = record_id(record)
    if record:
        now = f"지금 기다리는 작업은 `#{current}`예요." if current else "지금은 다른 작업이 기다리고 있어요."
        return (
            f"`#{reply_id}` 작업은 이미 처리됐거나 새 요청으로 바뀌어서 아무것도 실행하지 않았어요. "
            f"{now} 가장 최근 카드의 버튼을 눌러 주세요."
        )
    return f"`#{reply_id}` 작업은 더 이상 기다리고 있지 않아서 아무것도 실행하지 않았어요. 필요하면 다시 요청해 주세요."
