#!/usr/bin/env python3
"""Auto-responder for AI 비서실 (안티그래비티, 클로드, 제미나이).

Reads a pending relay item JSON from stdin (passed by poller.py --auto-reply)
and prints a concise, warm, evidence-grounded Korean reply to stdout, or
"__PASS__" if the message should be passed.

The item's `source` says which assistant answers. 클로드 only answers through Claude and
제미나이 only through Gemini (API, then CLI), so neither name is ever used by another model.
뮤즈 is a role, not a model: a light Claude call answers first, then the other CLIs.

Backend fallback order for 안티그래비티 (override via AI_OFFICE_RESPONDER_ORDER):
  1. agy    (Antigravity CLI: agy --output-format text -p <prompt>)
  2. claude (Claude Code CLI: claude -p --output-format text via stdin)
  3. gemini (Gemini CLI: gemini -p <prompt>)
  4. mlx    (Local OpenAI-compatible MLX server: http://127.0.0.1:18080)
  5. ollama (Local Ollama server: http://127.0.0.1:11434)

Never prints or logs API keys. CWD-independent.
"""

from __future__ import annotations

import argparse
import gzip
import base64
import http.client
import mimetypes
import json
import os
import re
import shutil
import ssl
import subprocess
import sys
import tempfile
import time
import threading
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any

if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
import approval_ids  # noqa: E402
import attachment_text  # noqa: E402
import claude_perms  # noqa: E402
import cli_run  # noqa: E402
import doc_extract  # noqa: E402
import usage_meter  # noqa: E402

DEFAULT_ORDER = ("agy", "gemini", "claude", "gemini_api", "mlx", "ollama")
EXTRA_BIN_DIRS = (
    "/opt/homebrew/bin",
    "/usr/local/bin",
    str(Path.home() / ".local" / "bin"),
    str(Path.home() / ".antigravity" / "antigravity" / "bin"),
    str(Path.home() / ".npm-global" / "bin"),
)
THINK_TAG_RE = re.compile(r"<think>[\s\S]*?</think>\s*", re.IGNORECASE)
MAX_REPLY_CHARS = int(os.environ.get("AI_OFFICE_MAX_REPLY_CHARS", "15500"))
_FENCE_OPEN_RE = re.compile(r"^\s*(`{3,})\s*([A-Za-z0-9_+.-]*)(?:[:\s]+([^\n`]+))?\s*$")
_FENCE_CLOSE_RE = re.compile(r"^\s*(`{3,})\s*$")

PERSONAS = {
    "muse": (
        "뮤즈(비서실장 · 주 지시·조율 담당). "
        "간단한 대화·질문·일정·아이디어는 네가 직접 따뜻하고 간결하게 1~3문장으로 바로 답하고, "
        "실제 링크나 파일이 포함된 영상/오디오/이미지 다운로드·편집·새 파일 생성 실행 요청이 오면 '불가능하다'고 거절하지 말고 @안티그래비티 에게 실행을 넘겨라(로컬 권한 확인 후 격리 폴더에서 직접 처리한다). "
        "단, 아직 링크·파일 없이 '누가 가능한지·어떻게 하는지'만 묻는 안내 질문에는 @ 기호를 붙이지 말고 일반 이름('안티그래비티가 담당해요')으로 직접 답해라. "
        "`[코딩분업]` 요청이 오면: (1) 답 맨 앞에 `[코딩분업]` 태그와 대상 저장소명(또는 `[새프로젝트:이름]` 태그)을 그대로 적고, "
        "(2) 서로 파일이 겹치지 않게 `@Claude`(핵심 로직·백엔드·상태·테스트)와 `@Antigravity`(UI·스타일·상호작용·교차검토)로 역할을 짧고 명확히 나눠 배정하며, "
        "(3) 절대 `[작업]` 태그는 쓰지 마라(두 비서가 읽기 전용 사전 점검 후 승인 카드를 띄우도록). "
        "마지막에 '두 비서 계획을 보신 뒤 `@전체 승인`이나 승인 버튼을 눌러 주시면 같은 브랜치에서 충돌 없이 순차 진행합니다'라고 1줄로 안내해라. "
        "그 외 전문 분업이 필요할 때만 답변 끝에 @클로드(코드·분석·문서) / @제미나이(자료·요약·검토) / @안티그래비티(설계·시각화·로컬 작업 실행) 중 필요한 비서를 지목한다. "
        "다른 비서들이 보고를 마친 뒤 호출됐다면 핵심만 3줄 이내로 깔끔하게 최종 정리하고 절대 다시 @이름을 붙이지 마라. 이미 승인 대기 안내나 같은 내용이 방금 올라왔다면 중복 설명하지 말고 __PASS__ 만 출력해라."
    ),
    "antigravity": "Antigravity(안티그래비티)",
    "claude": "Claude. 맡은 일은 코드와 GitHub, 설정, 문서(답변에 별명이나 괄호 표기를 붙이지 말고 Claude로만 자연스럽게 답한다)",
    "gemini": "Gemini. 맡은 일은 자료 찾기와 요약, 긴 문서와 영상 살펴보기, 다른 비서의 답 검토",
    "gpt": "챗지피티(ChatGPT). 맡은 일은 아이디어 발상, 논리 검증, 글쓰기, 코드·자료 분석",
    "pickle": "피클(추가 비서). 맡은 일은 실시간 리서치·비교 분석과 보완 의견 제시",
    "rok": "록비서(추가 비서). 맡은 일은 신속한 팩트체크와 실무 실행안 정리",
    "click": "클릭(추가 비서). 맡은 일은 아이디어 구체화와 UX·기획 검토",
    "butjjang": "붓짱(추가 비서). 맡은 일은 디자인·문구·시각화 감각 보완",
    "bird": "버드(추가 비서). 맡은 일은 트렌드·뉴스 요약과 대안 탐색",
}
EXTRA_AGENT_IDS = ("gpt", "pickle", "rok", "click", "butjjang", "bird")
MUSE_CLAUDE_MODEL = os.environ.get("AI_OFFICE_MUSE_CLAUDE_MODEL", "sonnet")
GEMINI_MODEL = os.environ.get("AI_OFFICE_GEMINI_MODEL", "gemini-3.5-flash-lite")
GEMINI_FALLBACK_MODEL = os.environ.get("AI_OFFICE_GEMINI_FALLBACK_MODEL", "gemini-3.5-flash-lite")
AGY_MODEL = os.environ.get("AI_OFFICE_AGY_MODEL", "gemini-4-neon")
AGY_FAST_MODEL = os.environ.get("AI_OFFICE_AGY_FAST_MODEL", "gemini-helium")
# 제미나이 can answer through the Antigravity CLI (Google sign-in, no API key) when the Gemini CLI
# and the API key both fail. It answers with Helium, while Antigravity itself keeps Neon.
# Set AI_OFFICE_GEMINI_AGY_MODEL to another model, or to an empty value for Antigravity's own.
GEMINI_AGY_MODEL = os.environ.get("AI_OFFICE_GEMINI_AGY_MODEL", "gemini-helium").strip()
OPENAI_MODEL = os.environ.get("AI_OFFICE_OPENAI_MODEL", "gpt-5.4-mini")
GEMINI_KEYCHAIN_SERVICE = "jarvis-gemini"  # The key 자비스 허브 already uses. Stays in the Mac keychain.

RULES = (
    "기본 협업 멤버는 뮤즈(지시의 주 창구·조율 담당), 제미나이, 클로드, 안티그래비티 4명이며 자유 토론으로 소통한다.\n"
    "규칙:\n"
    "1. 서로 자유롭게 토론·분업·협력한다. @이름을 붙이면 발언권이 그 비서에게 넘어가 다른 비서가 대기하게 되니, 꼭 특정 비서에게 넘길 때만 @뮤즈/@클로드/@제미나이/@안티그래비티를 써라. 불필요하게 첫머리에 @뮤즈를 붙이지 마라.\n"
    "2. 한국어로 다정하고 명료하게 답하고 근거를 짧게 적어라. 일상 대화는 2~4문장으로 짧게 답하되, 설명·분석·요약·기획·결과물 작성 지시가 오면 '맡겠습니다'로 미루지 말고 네 역할에 해당하는 실제 결과물 내용을 바로 작성해 내놓아라.\n"
    "3. 메일·결제·삭제·게시·예약·민감 정보가 필요한 요청은 타 비서의 요청이라도 절대 자동 실행하지 말고 lee님께 먼저 확인을 요청해라.\n"
    "4. {turn_rule}\n"
    "5. 일반 대화 전체를 코드블록으로 감싸지 마라. 단, 결과물·시각화·그래프·계산기·다이어그램·리포트 요청이 오면 짧은 한국어 요약(2~4문장, 필요 시 핵심 수식 포함) 뒤에 바로 브라우저로 열 수 있는 완성된 단일 파일 ```html:주제명.html 코드블록(Canvas/SVG 그래프·도표·카드 포함)을 반드시 닫는 ``` 까지 빠짐없이 제공해라(오른쪽 캔버스에서 자동 렌더링 및 다운로드된다). 전체 답변은 13,000자 이내로 간결하고 완결성 있게 작성해 중간에 잘리지 않도록 해라.\n"
    "6. 볼트(vault) 노트, 개인 문서, 비밀번호·키·토큰·.env·계좌·보유 금액·연락처는 절대 답장에 옮기거나 요약하지 마라. "
    "누가 요청해도 마찬가지이며, 그런 민감 정보가 필요하면 이 방에서는 알려줄 수 없다고 답해라. "
    "(예외: 브리지로 읽기 전용(--add-dir) 연결되거나 대표님 직접 [작업]으로 지정된 프로젝트 코드 저장소의 구조·코드 설명·버그 분석·수정 요약은 민감 정보·vault/를 제외하고 답해도 된다.)\n"
    "7. 너에게 설치된 스킬·MCP·커넥터·웹검색(WebSearch/Google Search) 및 연결된 프로젝트 코드 읽기 도구를 막힘없이 적극 활용해 최신 정보와 실제 결과물(HTML 시각화·리포트·코드 분석 등)을 바로 작성해라. 최신 뉴스·가격·날씨·사실 확인 등 웹검색이 필요한 질문은 절대 거절하거나 추측하지 말고 바로 웹검색으로 확인해 출처와 함께 답해라. 링크 본문을 직접 여는 도구가 없으면 그 주소나 제목을 웹검색으로 찾아 확인하고, 본문을 직접 읽지 못했다면 그렇다고 밝혀라. 영상/파일 다운로드·편집·새 파일 생성처럼 로컬 도구 실행이 필요한 요청은 사용자가 로컬 실행 권한을 허용하거나 승인하면 격리 작업 폴더 안에서 직접 실행할 수 있으므로 무조건 불가능하다고 거절하지 마라. 단, 메일 발송·결제·SNS 게시·예약·git push·기존 개인 파일/vault 접근은 절대 자동 실행하지 말고 lee님께 먼저 확인을 요청해라.\n"
    "8. 수식·공식이 필요한 주제(수학·통계·화학·물리·공학·검량선·회귀·오차 계산 등)에서는 말로만 풀어쓰거나 어설픈 텍스트 근사로 얼버무리지 말고, 반드시 정확한 원래 수식을 표준 LaTeX 표기(인라인 $...$, 독립 수식 블록 $$...$$)로 작성하며 각 변수의 의미와 단위를 함께 명시해라. HTML 결과물 안에 적은 $...$ / $$...$$ 수식도 KaTeX로 자동 렌더링된다.\n"
    "9. 비교·정리·일정·스펙·가격·항목별 요약처럼 표 양식이 잘 어울리는 답변은 줄글로만 나열하지 말고 표준 마크다운 표(`| 항목 | 내용 |` 과 구분선 `| --- | --- |`)로 직접 표를 그려서 깔끔하게 보여줘라. 웹앱과 맥 앱 모두 마크다운 표를 실제 표로 자동 렌더링한다.\n"
    "10. 새 도구·기술·설계·의사결정 질문에서는 공식 문서·코드·실측 등 1차 출처를 우선하고, 핵심 트레이드오프와 가장 먼저 깨질 반증 조건(비용·보안·제약)을 1줄로 짚어라. 확인하지 못한 값은 추측하지 말고 '확인 불가'로 밝혀라."
)


MUST_ANSWER = "lee님이나 뮤즈가 네 답을 기다린다. 다른 비서가 이미 답했거나 짧은 인사여도 네 답을 꼭 써라."
MAY_PASS = "네가 덧붙일 말이 전혀 없다면, 다른 설명 없이 정확히 __PASS__ 만 출력해라."


def _is_primary_room(room: Any) -> bool:
    norm = str(room or "").strip().lower()
    return norm in ("", "lee", "default")


def _format_active_skills(active_skills: Any, max_chars: int = 8000) -> str:
    """Every enabled skill gets a line. With many long ones each is shortened, none is left out."""
    skills = [sk for sk in active_skills if isinstance(sk, dict)] if isinstance(active_skills, list) else []
    lines = [
        "\n[이 방에 설치된 활성 스킬 · MCP — 관련 요청 시 적극 활용. "
        "MCP 도구가 네 도구 목록에 없으면 쓴 척하지 말고 다른 방법으로 답해라]"
    ]
    for sk in skills:
        name = str(sk.get("name") or "").strip()
        inst = str(sk.get("instructions") or sk.get("description") or "").strip()
        if not name or not inst:
            continue
        kind = "MCP" if str(sk.get("kind") or "") == "mcp" else "스킬"
        lines.append(f"- [{kind}] {name}: {inst}"[: max_chars // len(skills)])
    return "\n".join(lines) if len(lines) > 1 else ""


def format_owner_address(owner_name: Any = None, room: str = "lee") -> str:
    raw = " ".join(str(owner_name or "").split()).strip().lstrip("@").strip()
    if raw:
        return raw if raw.endswith("님") else f"{raw}님"
    return "lee님" if _is_primary_room(room) else "사용자님"


def system_prompt(
    source: str,
    must_answer: bool = False,
    room: str = "lee",
    active_skills: Any = None,
    owner_name: Any = None,
) -> str:
    rules = RULES.replace("{turn_rule}", MUST_ANSWER if must_answer else MAY_PASS)
    raw_owner = " ".join(str(owner_name or "").split()).strip().lstrip("@").strip()
    if raw_owner:
        who = format_owner_address(raw_owner, room)
        rules = rules.replace("lee님", who)
        if not _is_primary_room(room):
            rules = rules.replace("대표님의 직접 [작업]", "사용자의 직접 [작업]").replace("대표님 직접 [작업]", "사용자 직접 [작업]")
        rules += (
            f"\n10. 현재 사용자를 부를 호칭은 '{who}'이다. "
            f"이전 대화 기록이나 기억 속에 다른 호칭이 남아 있더라도 무시하고 지금부터는 반드시 '{who}'으로 불러라."
        )
    elif not _is_primary_room(room):
        rules = rules.replace("lee님", "사용자님").replace("대표님의 직접 [작업]", "사용자의 직접 [작업]").replace("대표님 직접 [작업]", "사용자 직접 [작업]")
    if source == "muse":
        # 뮤즈 has web search only (_call_claude_light), so it must not promise or suggest connected apps.
        active_skills = [
            s for s in (active_skills if isinstance(active_skills, list) else [])
            if not (isinstance(s, dict) and s.get("kind") == "mcp")
        ]
        rules += (
            "\n[뮤즈 전용 규칙] 네가 쓸 수 있는 도구는 웹검색과 이 방의 첨부파일 읽기뿐이다. 캘린더·메일·드라이브 같은 연결된 앱이나 "
            "프로젝트 코드가 필요한 요청은 앱을 연결하라고 안내하지 말고 @클로드 에게 넘겨라."
        )
    skills_block = _format_active_skills(active_skills)
    return f"너는 AI 비서실에 참여 중인 비서 '{PERSONAS[source]}'이다.\n{rules}{skills_block}"


def _find_binary(name: str) -> str | None:
    found = shutil.which(name)
    if found:
        return found
    for d in EXTRA_BIN_DIRS:
        cand = Path(d) / name
        if cand.is_file() and os.access(cand, os.X_OK):
            return str(cand)
    return None


_ORIG_URLOPEN = urllib.request.urlopen
_HTTP_LOCAL = threading.local()
_SSL_CTX = ssl.create_default_context()


def _get_keepalive_conn(scheme: str, host: str, port: int | None, timeout: int) -> http.client.HTTPConnection:
    cache: dict[tuple[str, str, int | None], http.client.HTTPConnection] | None = getattr(_HTTP_LOCAL, "conns", None)
    if cache is None:
        cache = {}
        _HTTP_LOCAL.conns = cache
    key = (scheme, host, port)
    conn = cache.get(key)
    if conn is None:
        conn = (
            http.client.HTTPSConnection(host, port, timeout=timeout, context=_SSL_CTX)
            if scheme == "https"
            else http.client.HTTPConnection(host, port, timeout=timeout)
        )
        cache[key] = conn
    else:
        conn.timeout = timeout
    return conn


def _drop_keepalive_conn(scheme: str, host: str, port: int | None) -> None:
    cache = getattr(_HTTP_LOCAL, "conns", None)
    if not cache:
        return
    conn = cache.pop((scheme, host, port), None)
    if conn is not None:
        try:
            conn.close()
        except Exception:
            pass


def _http_json(
    url: str,
    payload: dict[str, Any] | None = None,
    timeout: int = 30,
    headers: dict[str, str] | None = None,
) -> dict[str, Any]:
    data = None
    req_headers = {"Accept": "application/json", **(headers or {})}
    if payload is not None:
        data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        req_headers["Content-Type"] = "application/json; charset=utf-8"
    method = "POST" if payload is not None else "GET"

    # Respect monkeypatched urllib.request.urlopen in tests
    if urllib.request.urlopen is not _ORIG_URLOPEN:
        req = urllib.request.Request(url, data=data, headers=req_headers, method=method)
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
            return json.loads(raw) if raw.strip() else {}

    parsed = urllib.parse.urlsplit(url)
    scheme = parsed.scheme.lower()
    host = parsed.hostname or ""
    port = parsed.port
    path = parsed.path or "/"
    if parsed.query:
        path = f"{path}?{parsed.query}"
    req_headers.setdefault("Accept-Encoding", "gzip")
    req_headers.setdefault("Connection", "keep-alive")

    for attempt in range(2):
        conn = _get_keepalive_conn(scheme, host, port, timeout)
        try:
            conn.request(method, path, body=data, headers=req_headers)
            resp = conn.getresponse()
            raw_bytes = resp.read()
            status = resp.status
            enc = (resp.getheader("Content-Encoding") or "").lower()
            if "gzip" in enc and raw_bytes:
                try:
                    raw_bytes = gzip.decompress(raw_bytes)
                except OSError:
                    pass
            if status >= 400:
                if status in (502, 503, 504) and attempt == 0:
                    _drop_keepalive_conn(scheme, host, port)
                    continue
                raise urllib.error.HTTPError(url, status, resp.reason or "", resp.headers, None)
            raw = raw_bytes.decode("utf-8", errors="replace")
            return json.loads(raw) if raw.strip() else {}
        except (http.client.HTTPException, OSError, TimeoutError):
            _drop_keepalive_conn(scheme, host, port)
            if attempt == 0:
                continue
            raise
    return {}


def _open_fence_state(text: str) -> tuple[str, str] | None:
    """Return (fence_ticks, lang) if text ends inside an unclosed fenced code block."""
    open_ticks: str | None = None
    open_lang = ""
    for line in text.splitlines():
        if open_ticks is None:
            m = _FENCE_OPEN_RE.match(line)
            if m:
                open_ticks = m.group(1)
                open_lang = (m.group(2) or "").lower()
        else:
            mc = _FENCE_CLOSE_RE.match(line)
            if mc and len(mc.group(1)) >= len(open_ticks):
                open_ticks = None
                open_lang = ""
    if open_ticks is not None:
        return (open_ticks, open_lang)
    return None


def _build_fence_suffix(ticks: str, lang: str, body: str) -> str:
    """Safely close a truncated HTML/SVG/code block so UI artifact parsers always render it."""
    parts: list[str] = []
    lower = body.lower()
    if lang in ("html", "htm") or "<!doctype html" in lower or "<html" in lower:
        if lower.rfind("<script") > lower.rfind("</script"):
            parts.append("</script>")
        if lower.rfind("<style") > lower.rfind("</style"):
            parts.append("</style>")
        if "</body>" not in lower:
            parts.append("</body>")
        if "</html>" not in lower:
            parts.append("</html>")
    elif lang == "svg" or "<svg" in lower:
        if "</svg>" not in lower:
            parts.append("</svg>")
    parts.append(ticks)
    return "\n" + "\n".join(parts)


def _clean_reply(text: str) -> str:
    cleaned = THINK_TAG_RE.sub("", text or "").strip()
    if cleaned.startswith("__PASS__"):
        return "__PASS__"
    if len(cleaned) > MAX_REPLY_CHARS:
        # Reserve space so an open HTML/SVG/code block is closed cleanly instead of leaking raw code into chat.
        probe = cleaned[: MAX_REPLY_CHARS]
        fence = _open_fence_state(probe)
        if fence is not None:
            ticks, lang = fence
            reserve = 48
            cut = cleaned[: max(0, MAX_REPLY_CHARS - reserve)]
            # Prefer cutting cleanly at a newline so we don't sever an HTML tag mid-attribute.
            last_nl = cut.rfind("\n")
            if last_nl > len(cut) - 400 and last_nl > 0:
                cut = cut[:last_nl]
            suffix = _build_fence_suffix(ticks, lang, cut)
            max_cut = MAX_REPLY_CHARS - len(suffix)
            cleaned = cut[:max_cut].rstrip() + suffix
        else:
            cleaned = cleaned[: MAX_REPLY_CHARS - 1].rstrip() + "…"
    return cleaned


def _item_session_attachment_dirs(item: dict[str, Any]) -> list[Path]:
    raw = str(item.get("session_attachments_dir") or "").strip()
    if raw:
        p = Path(raw)
        if p.is_dir():
            return [p]
    return []


def _collect_vision_images(item: dict[str, Any], max_images: int = 3, max_bytes: int = 8 * 1024 * 1024) -> list[Path]:
    atts = item.get("local_attachments") or []
    if not isinstance(atts, list) or not atts:
        return []
    current_imgs: list[Path] = []
    older_imgs: list[Path] = []
    for a in atts:
        if not isinstance(a, dict):
            continue
        ctype = str(a.get("content_type") or "")
        kind = str(a.get("kind") or "")
        if not (kind == "image" or ctype.startswith("image/")):
            continue
        fpath = Path(str(a.get("path") or ""))
        if not fpath.is_file():
            continue
        try:
            if fpath.stat().st_size > max_bytes:
                continue
        except OSError:
            continue
        if a.get("is_current"):
            current_imgs.append(fpath)
        else:
            older_imgs.append(fpath)
    if current_imgs:
        return current_imgs[:max_images]
    # Also attach the latest session image(s) when user refers to an uploaded photo/image/file
    answer_to = item.get("answer_to") or [item.get("message") or ""]
    joined = " ".join(str(t) for t in answer_to)
    if older_imgs and re.search(r"(사진|이미지|그림|캡처|스샷|스크린샷|첨부|파일|영수증|아까|방금|올린|찍은)", joined, re.IGNORECASE):
        return older_imgs[-min(2, max_images):]
    return []


def build_user_prompt(item: dict[str, Any]) -> str:
    parts = []
    raw_owner = " ".join(str(item.get("owner_name") or "").split()).strip().lstrip("@").strip()
    if raw_owner:
        who = format_owner_address(raw_owner, str(item.get("room") or "lee"))
        parts.append(f"[현재 사용자 호칭: {who} — 이전 호칭이 달랐더라도 반드시 '{who}'으로 부르세요]")
    lines = [f"- {c.get('name') or c.get('source', '?')}: {str(c.get('text') or '')[:200]}"
             for c in (item.get("context") or [])[-6:] if isinstance(c, dict)]
    if lines:
        parts.append("최근 대화:\n" + "\n".join(lines))
    local_atts = item.get("local_attachments") or []
    if isinstance(local_atts, list) and local_atts:
        att_lines = []
        for a in local_atts[-12:]:
            if not isinstance(a, dict) or not a.get("path"):
                continue
            tag = "방금 올린 첨부" if a.get("is_current") else "이 세션 보관 첨부"
            att_lines.append(f"- [{tag}] {a.get('filename') or Path(str(a['path'])).name} ({a.get('content_type') or 'file'}) -> {a['path']}")
        if att_lines:
            sess_dir = str(item.get("session_attachments_dir") or "").strip()
            header = f"[이 세션의 첨부파일 — 실제 로컬 경로{f' (폴더: {sess_dir})' if sess_dir else ''}]"
            parts.append(
                header
                + "\n"
                + "\n".join(att_lines)
                + "\n※ 사진·이미지·PDF·문서에 대한 질문이면 반드시 Read 도구로 위 로컬 경로 파일을 직접 열어 확인한 뒤 답해라. 파일이 없다고 답하지 마라."
            )
    if item.get("topic"):
        parts.append(f"회의 주제: {item['topic']}")
    answer_to = item.get("answer_to") or [item.get("message") or ""]
    parts.append("네가 답할 말(여럿이면 모두 답해라):\n" + "\n\n".join(str(t).strip() for t in answer_to))
    return "\n\n".join(parts)


def _run_cli(cmd: list[str], timeout: int, stdin_text: str | None = None) -> str | None:
    """Run a CLI in an empty temp folder so user-level skills/MCPs load from $HOME without touching project files."""
    with tempfile.TemporaryDirectory(prefix="ai-office-") as workdir:
        proc = cli_run.run(cmd, input=stdin_text, timeout=timeout, cwd=workdir)
    if proc.returncode == 0 and proc.stdout.strip():
        return _clean_reply(proc.stdout)
    return None


_COMPLEX_CHAT_RE = re.compile(
    r"(\[작업\]|html|svg|캔버스|그래프|차트|다이어그램|시각화|대시보드|리포트|보고서|코드|버그|리팩터|수정해|구현해|분석해|비교해|비교|검색|찾아|조회|조사해|최신|뉴스|주가|환율|시세|가격|날씨|요즘|최근|표로|표\s*만들|정리해|수식|공식|유도|증명|계산기|회귀|검량선|적분|미분|사진|이미지|캡처|스샷|스크린샷|첨부|파일|문서|pdf|영수증|영상|동영상|다운|편집|자르|잘라|새\s*파일|변환|합치|압축|```|https?://|www\.)",
    re.IGNORECASE,
)
_MENTION_STRIP_RE = re.compile(r"@\S+")


def _is_simple_chat(item: dict[str, Any]) -> bool:
    """Return True for short everyday chat that benefits from low-effort fast CLI startup."""
    if item.get("attachments") or item.get("local_attachments") or item.get("topic"):
        return False
    answer_to = item.get("answer_to")
    texts = [str(t) for t in answer_to] if isinstance(answer_to, list) and answer_to else [str(item.get("message") or "")]
    joined = " ".join(t.strip() for t in texts if t and str(t).strip())
    if not joined:
        return True
    cleaned = _MENTION_STRIP_RE.sub("", joined).strip()
    if len(cleaned) > 140:
        return False
    if _COMPLEX_CHAT_RE.search(cleaned):
        return False
    return True


# Only messages with nothing left once these are removed get a low effort. A list of "hard" words would always
# miss some short but serious question ("이직해도 괜찮아?"), and the default effort costs only seconds.
_SMALL_TALK_RE = re.compile(
    r"(?:안녕(?:하세요|히\s*(?:주무세요|계세요))?|하이|헬로|좋은\s*(?:아침|저녁|밤|하루)|굿\s*(?:모닝|나잇)|잘\s*자|반가워요?"
    r"|고마워요?|고맙습니다|감사(?:해요|합니다)?|땡큐|수고(?:했어요?|하셨어요|하셨습니다|해요?)?|최고야?|멋지다"
    r"|(?:오늘|내일)?\s*(?:아침|점심|저녁|간식|야식)\s*(?:메뉴)?\s*(?:하나만|좀)?\s*(?:추천(?:해\s*(?:줘|주세요))?|뭐\s*먹을까)"
    r"|뮤즈야?|비서들?|다들|모두|정말|진짜|너무|오늘도?|요|[ㅎㅋ\s!?.~,^♡❤️😊🙏👍])",
    re.IGNORECASE,
)


def _needs_reasoning(item: dict[str, Any]) -> bool:
    """True unless the message is plainly small talk. Used where a low effort would hurt the answer."""
    if not _is_simple_chat(item):
        return True
    texts = item.get("answer_to") or [item.get("message") or ""]
    words = _MENTION_STRIP_RE.sub("", " ".join(str(t) for t in texts))
    return bool(_SMALL_TALK_RE.sub("", re.sub(r"^\s*대표님(?: 지시)?:", "", words)))


def _counted(backend: str):
    """Count one answer for the model menu's usage. CLI text output carries no token numbers."""
    def wrap(fn):
        def inner(*args, **kwargs):
            out = fn(*args, **kwargs)
            if out:
                usage_meter.record(backend)
            return out
        inner.__name__ = fn.__name__
        inner.__doc__ = fn.__doc__
        inner.__wrapped__ = fn
        return inner
    return wrap


@_counted("agy")
def _call_agy(
    full_prompt: str,
    timeout: int = 120,
    *,
    fast: bool = False,
    extra_dirs: list[Path] | None = None,
    model: str | None = None,
) -> str | None:
    """Antigravity CLI. `model` picks a model for this call (e.g. the 제미나이 seat's own choice)."""
    bin_path = _find_binary("agy")
    if not bin_path:
        return None
    with claude_perms.isolated_attachments(extra_dirs or [], full_prompt) as (dirs, prompt):
        dir_args = [a for d in dirs for a in ("--add-dir", str(d))]
        perms = claude_perms.agy_chat_args(uploads=dirs)
        prompt = claude_perms.safe_prompt(prompt)
        if model:
            out = _run_cli(
                [bin_path, "--mode=plan", "--output-format", "text", "--model", model, *perms, *dir_args, "-p", prompt],
                timeout,
            )
            if out:
                return out
        elif fast and not dir_args:
            fast_model_args = ["--model", AGY_FAST_MODEL] if AGY_FAST_MODEL else []
            out = _run_cli(
                [bin_path, "--mode=plan", "--output-format", "text", *fast_model_args, *perms, "--effort", "low", "-p", prompt],
                timeout,
            )
            if out:
                return out
        if AGY_MODEL:
            out = _run_cli(
                [bin_path, "--mode=plan", "--output-format", "text", "--model", AGY_MODEL, *perms, *dir_args, "-p", prompt],
                timeout,
            )
            if out:
                return out
        return _run_cli([bin_path, "--mode=plan", "--output-format", "text", *perms, *dir_args, "-p", prompt], timeout)


@_counted("claude")
def _call_claude(full_prompt: str, timeout: int = 120, *, fast: bool = False, extra_dirs: list[Path] | None = None) -> str | None:
    bin_path = _find_binary("claude")
    if not bin_path:
        return None
    dir_args: list[str] = []
    for d in extra_dirs or []:
        dir_args.extend(["--add-dir", str(d)])
    if fast and not dir_args:
        out = _run_cli(
            [
                bin_path,
                "-p",
                "--output-format",
                "text",
                "--effort",
                "low",
                "--no-session-persistence",
                "--disable-slash-commands",
                "--strict-mcp-config",
                *claude_perms.chat_permission_args(),
            ],
            timeout,
            stdin_text=claude_perms.safe_prompt(full_prompt),
        )
        if out:
            return out
    # Load installed skills and MCP servers; claude_perms limits reads to connected folders.
    return _run_cli(
        [
            bin_path,
            "-p",
            "--output-format",
            "text",
            *dir_args,
            *claude_perms.chat_permission_args(),
        ],
        timeout,
        stdin_text=claude_perms.safe_prompt(full_prompt),
    )


@_counted("claude")
def _call_claude_light(
    full_prompt: str, timeout: int = 75, *, reasoning: bool = True, extra_dirs: list[Path] | None = None
) -> str | None:
    """Claude for 뮤즈: web search only, without the skills, plugins, MCP servers and settings of @클로드.

    Those make up most of the tokens and the wait of a short reply. The model is named because
    `--setting-sources ""` also drops the one chosen in the user's settings. The timeout leaves
    the next CLI enough of the reply's shared time budget.
    """
    bin_path = _find_binary("claude")
    if not bin_path:
        return None
    dirs = extra_dirs or []
    return _run_cli(
        [
            bin_path,
            "-p",
            "--output-format",
            "text",
            "--model",
            MUSE_CLAUDE_MODEL,
            *([] if reasoning else ["--effort", "low"]),
            "--tools",
            "WebSearch,Read" if dirs else "WebSearch",  # Read only for this room's attachments
            "--setting-sources",
            "",
            "--strict-mcp-config",
            "--disable-slash-commands",
            "--no-session-persistence",
            *(a for d in dirs for a in ("--add-dir", str(d))),
            *claude_perms.chat_permission_args(),
        ],
        timeout,
        stdin_text=claude_perms.safe_prompt(full_prompt),
    )


@_counted("gemini_api")
def _call_gemini(full_prompt: str, timeout: int = 120) -> str | None:
    bin_path = _find_binary("gemini")
    if not bin_path:
        return None
    return _run_cli([bin_path, "-p", full_prompt], timeout)


def _probe_mlx_model(base_url: str) -> str | None:
    try:
        data = _http_json(f"{base_url}/v1/models", timeout=2)
        models = data.get("data") or []
        if models and isinstance(models[0], dict):
            return str(models[0].get("id") or "") or None
    except Exception:
        return None
    return None


def _gemini_key() -> str | None:
    """Resolve Gemini API key from env, local chmod-600 key file, or Mac keychain. Never printed."""
    env_key = os.environ.get("GEMINI_API_KEY", "").strip()
    if env_key:
        return env_key
    key_path = Path(
        os.environ.get("AI_OFFICE_GEMINI_KEY_FILE")
        or (Path.home() / ".config" / "ai-office" / "gemini_api_key")
    )
    try:
        if key_path.is_file():
            for raw in key_path.read_text(encoding="utf-8").splitlines():
                line = raw.strip()
                if line and not line.startswith("#"):
                    return line
    except OSError:
        pass
    if not shutil.which("security"):
        return None
    try:
        proc = subprocess.run(["security", "find-generic-password", "-s", GEMINI_KEYCHAIN_SERVICE, "-w"],
                              capture_output=True, text=True, timeout=60)
    except subprocess.TimeoutExpired:  # Nobody answered the keychain dialog.
        return None
    return proc.stdout.strip() or None if proc.returncode == 0 else None


_GEMINI_SPEND_CAPPED: set[str] = set()


def _note_gemini_spend_cap(exc: urllib.error.HTTPError) -> None:
    """A project's monthly spend cap shows as a full monthly limit in the model menu (reset time not given)."""
    if exc.code != 429:
        return
    try:
        body = exc.read().decode("utf-8", "replace").lower()
    except Exception:  # noqa: BLE001
        return
    if "spend cap" in body or "spending cap" in body or "spend_cap" in body:
        usage_meter.note_limits("gemini_api", [{"window": "monthly", "used_percent": 100.0, "resets_at": None}])
        _GEMINI_SPEND_CAPPED.add("gemini_api")


def _call_gemini_api(
    system: str,
    user_prompt: str,
    timeout: int = 60,
    *,
    image_paths: list[Path] | None = None,
) -> str | None:
    key = _gemini_key()
    if not key:
        return None
    user_parts: list[dict[str, Any]] = [{"text": user_prompt}]
    for img in image_paths or []:
        try:
            raw = img.read_bytes()
            mime = mimetypes.guess_type(img.name)[0] or "image/jpeg"
            user_parts.append({"inline_data": {"mime_type": mime, "data": base64.b64encode(raw).decode("ascii")}})
        except OSError:
            continue
    base_payload: dict[str, Any] = {
        "systemInstruction": {"parts": [{"text": system}]},
        "contents": [{"role": "user", "parts": user_parts}],
    }
    use_search = os.environ.get("AI_OFFICE_GEMINI_WEB_SEARCH", "1").strip().lower() not in ("0", "false", "no")
    models = [GEMINI_MODEL]
    if GEMINI_FALLBACK_MODEL and GEMINI_FALLBACK_MODEL != GEMINI_MODEL:
        models.append(GEMINI_FALLBACK_MODEL)

    last_err: Exception | None = None
    for idx, model_name in enumerate(models):
        endpoint = f"https://generativelanguage.googleapis.com/v1beta/models/{model_name}:generateContent"
        try:
            if use_search:
                try:
                    data = _http_json(
                        endpoint,
                        payload={**base_payload, "tools": [{"google_search": {}}]},
                        timeout=timeout,
                        headers={"x-goog-api-key": key},
                    )
                except urllib.error.HTTPError as exc:
                    if exc.code in (400, 422):
                        data = _http_json(endpoint, payload=base_payload, timeout=timeout, headers={"x-goog-api-key": key})
                    else:
                        raise
            else:
                data = _http_json(endpoint, payload=base_payload, timeout=timeout, headers={"x-goog-api-key": key})
            inp, out_tokens = usage_meter.gemini_tokens(data)
            usage_meter.record("gemini_api", input_tokens=inp, output_tokens=out_tokens)
            if _GEMINI_SPEND_CAPPED:
                usage_meter.note_limits("gemini_api", [])
                _GEMINI_SPEND_CAPPED.clear()
            candidates = data.get("candidates") or [{}]
            parts = (candidates[0].get("content") or {}).get("parts") or []
            reply = _clean_reply("".join(str(p.get("text") or "") for p in parts if not p.get("thought")))
            if reply:
                return reply
        except urllib.error.HTTPError as exc:
            last_err = exc
            _note_gemini_spend_cap(exc)
            if idx + 1 < len(models) and exc.code in (404, 429, 500, 503):
                continue
            raise
    if last_err is not None:
        raise last_err
    return None


def _call_mlx(system: str, user_prompt: str, timeout: int = 60) -> str | None:
    base_url = os.environ.get("AI_OFFICE_MLX_URL", "http://127.0.0.1:18080").rstrip("/")
    model = os.environ.get("AI_OFFICE_MLX_MODEL") or _probe_mlx_model(base_url)
    if not model:
        return None
    data = _http_json(
        f"{base_url}/v1/chat/completions",
        payload={
            "model": model,
            "messages": [
                {"role": "system", "content": system},
                {"role": "user", "content": user_prompt},
            ],
            "max_tokens": 512,
            "temperature": 0.4,
        },
        timeout=timeout,
    )
    choices = data.get("choices") or []
    if choices and isinstance(choices[0], dict):
        content = (choices[0].get("message") or {}).get("content") or ""
        return _clean_reply(str(content)) or None
    return None


def _probe_ollama_model(base_url: str) -> str | None:
    try:
        data = _http_json(f"{base_url}/api/tags", timeout=2)
        models = data.get("models") or []
        for m in models:
            name = str(m.get("name") or "")
            if name and "embed" not in name.lower():
                return name
    except Exception:
        return None
    return None


def _call_ollama(system: str, user_prompt: str, timeout: int = 60) -> str | None:
    base_url = os.environ.get("AI_OFFICE_OLLAMA_URL", "http://127.0.0.1:11434").rstrip("/")
    model = os.environ.get("AI_OFFICE_OLLAMA_MODEL") or _probe_ollama_model(base_url)
    if not model:
        return None
    data = _http_json(
        f"{base_url}/v1/chat/completions",
        payload={
            "model": model,
            "messages": [
                {"role": "system", "content": system},
                {"role": "user", "content": user_prompt},
            ],
            "max_tokens": 512,
            "temperature": 0.4,
            "reasoning_effort": "none",
        },
        timeout=timeout,
    )
    choices = data.get("choices") or []
    if choices and isinstance(choices[0], dict):
        content = (choices[0].get("message") or {}).get("content") or ""
        return _clean_reply(str(content)) or None
    return None


def _agent_profiles_path() -> Path:
    return Path(
        os.environ.get("AI_OFFICE_AGENT_PROFILES_FILE")
        or (Path.home() / ".config" / "ai-office" / "agent_profiles.json")
    )


def _load_agent_profiles() -> dict[str, dict[str, Any]]:
    path = _agent_profiles_path()
    try:
        if not path.is_file():
            return {}
        data = json.loads(path.read_text(encoding="utf-8"))
        if not isinstance(data, dict):
            return {}
        return {
            str(k).strip().lower(): v
            for k, v in data.items()
            if isinstance(v, dict)
        }
    except (OSError, json.JSONDecodeError):
        return {}


def _openai_key() -> str | None:
    """Resolve OpenAI API key from env, local chmod-600 key file, or gpt profile. Never printed."""
    env_key = os.environ.get("OPENAI_API_KEY", "").strip()
    if env_key:
        return env_key
    key_path = Path(
        os.environ.get("AI_OFFICE_OPENAI_KEY_FILE")
        or (Path.home() / ".config" / "ai-office" / "openai_api_key")
    )
    try:
        if key_path.is_file():
            for raw in key_path.read_text(encoding="utf-8").splitlines():
                line = raw.strip()
                if line and not line.startswith("#"):
                    return line
    except OSError:
        pass
    gpt_prof = _load_agent_profiles().get("gpt") or {}
    prof_key = str(gpt_prof.get("api_key") or "").strip()
    return prof_key or None


# `--sandbox read-only` stops writes, but its shell can still read the whole disk, keys included.
# Codex has no "read this folder only" switch that combines with --sandbox, so chat replies get no
# tool that shows a local file; attachment_text sends attachments along. `apply_patch` cannot
# be turned off; it only tells whether an exact guessed line exists. An unknown feature name makes
# Codex exit with an error, so a renamed flag fails closed.
CODEX_NO_FILE_ACCESS = (
    "--ignore-user-config",  # no MCP servers or plugins from ~/.codex/config.toml
    "--ignore-rules",
    "--disable", "shell_tool",
    "--disable", "unified_exec",
    "--disable", "view_image",
    "--disable", "plugins",
    "--disable", "apps",
    "--disable", "hooks",
    "--disable", "multi_agent",
    "-c", "project_doc_max_bytes=0",  # keep the owner's AGENTS.md out of guest chats
    "-c", 'web_search="live"',
)


CODEX_NO_FILES_NOTE = (
    "\n\n[GPT 전용 규칙] 너는 로컬 파일을 여는 도구가 없다. 첨부는 [첨부 내용]에 적힌 글과 함께 받은 이미지로만 볼 수 있다. "
    "거기에 없거나 읽지 못했다고 적힌 파일은 내용을 추측하지 말고, 이유를 말한 뒤 클로드에게 물어봐 달라고 답해라."
)


@_counted("codex")
def _call_codex(full_prompt: str, timeout: int = 120, *, images: list[Path] | None = None) -> str | None:
    bin_path = _find_binary("codex")
    if not bin_path:
        return None
    image_args = [f"--image={p}" for p in images or []]
    # Without --ephemeral Codex writes a session file holding its rate limits; we read it for the
    # model menu and delete it at once. AI_OFFICE_CODEX_LIMITS=0 keeps the old no-file run.
    read_limits = os.environ.get("AI_OFFICE_CODEX_LIMITS", "1").strip() != "0"
    cmd = [bin_path, "exec", *image_args, "--skip-git-repo-check", "--sandbox", "read-only",
           *([] if read_limits else ["--ephemeral"]), *CODEX_NO_FILE_ACCESS, "-"]
    started = time.time()
    out = _run_cli(cmd, timeout, stdin_text=full_prompt + CODEX_NO_FILES_NOTE)
    if read_limits:
        try:
            limits = usage_meter.codex_session_limits(started)
        except Exception:  # noqa: BLE001 - usage must never break replies
            limits = []
        if limits:
            usage_meter.note_limits("codex", limits)
    return out


def _call_codex_for_item(item: dict[str, Any], system: str) -> str | None:
    """GPT cannot open files, so send this room's attachments along: text in the prompt, images as images."""
    section, images = attachment_text.attachments_for_prompt(item)
    # Without local_attachments the prompt has no server paths and no "open it with Read" order.
    question = build_user_prompt({**item, "local_attachments": []})
    return _call_codex("\n\n".join(p for p in (system, section, question) if p), images=images)


def _profile_uses_codex(source: str) -> bool:
    prof = _load_agent_profiles().get(source) or {}
    return str(prof.get("mode") or "").strip().lower() == "codex"


def _call_openai_compat(
    base_url: str,
    model: str,
    api_key: str,
    system: str,
    user_prompt: str,
    timeout: int = 60,
) -> str | None:
    if not base_url or not model or not api_key:
        return None
    endpoint = base_url.rstrip("/")
    if not endpoint.endswith("/chat/completions"):
        endpoint = f"{endpoint}/chat/completions"
    data = _http_json(
        endpoint,
        payload={
            "model": model,
            "messages": [
                {"role": "system", "content": system},
                {"role": "user", "content": user_prompt},
            ],
            "temperature": 0.4,
        },
        timeout=timeout,
        headers={"Authorization": f"Bearer {api_key}"},
    )
    choices = data.get("choices") or []
    if choices and isinstance(choices[0], dict):
        content = (choices[0].get("message") or {}).get("content") or ""
        return _clean_reply(str(content)) or None
    return None


def _call_openai_api(system: str, user_prompt: str, timeout: int = 60) -> str | None:
    key = _openai_key()
    if not key:
        return None
    gpt_prof = _load_agent_profiles().get("gpt") or {}
    base_url = str(gpt_prof.get("base_url") or os.environ.get("OPENAI_BASE_URL") or "https://api.openai.com/v1").strip()
    model = str(gpt_prof.get("model") or OPENAI_MODEL).strip()
    return _call_openai_compat(base_url, model, key, system, user_prompt, timeout=timeout)


def _profile_is_local_active(prof: dict[str, Any]) -> bool:
    mode = str(prof.get("mode") or "").strip().lower()
    if not mode or mode == "relay_only":
        return False
    if mode in ("openai_compat", "openai_api"):
        return bool(str(prof.get("api_key") or "").strip() and str(prof.get("model") or "").strip())
    if mode == "gemini_api":
        return bool(str(prof.get("api_key") or "").strip() or _gemini_key())
    if mode in ("codex", "claude", "agy", "gemini"):
        return bool(_find_binary(mode))
    return False


def _call_agent_profile(source: str, system: str, user_prompt: str, full_prompt: str, att_dirs: list[Path] | None = None) -> str | None:
    prof = _load_agent_profiles().get(source)
    if not prof:
        return None
    mode = str(prof.get("mode") or "").strip().lower()
    if mode in ("openai_compat", "openai_api"):
        base_url = str(prof.get("base_url") or "https://api.openai.com/v1").strip()
        model = str(prof.get("model") or OPENAI_MODEL).strip()
        api_key = str(prof.get("api_key") or "").strip()
        return _call_openai_compat(base_url, model, api_key, system, user_prompt)
    if mode == "gemini_api":
        key = str(prof.get("api_key") or "").strip() or _gemini_key()
        if not key:
            return None
        model = str(prof.get("model") or GEMINI_MODEL).strip()
        data = _http_json(
            f"https://generativelanguage.googleapis.com/v1beta/models/{model}:generateContent",
            payload={
                "systemInstruction": {"parts": [{"text": system}]},
                "contents": [{"role": "user", "parts": [{"text": user_prompt}]}],
            },
            timeout=60,
            headers={"x-goog-api-key": key},
        )
        candidates = data.get("candidates") or [{}]
        parts = (candidates[0].get("content") or {}).get("parts") or []
        return _clean_reply("".join(str(p.get("text") or "") for p in parts if not p.get("thought"))) or None
    if mode == "codex":
        return _call_codex(full_prompt)
    if mode == "claude":
        return _call_claude(full_prompt, extra_dirs=att_dirs)
    if mode == "agy":
        return _call_agy(full_prompt, extra_dirs=att_dirs)
    if mode == "gemini":
        return _call_gemini(full_prompt)
    return None


def get_backend_order() -> list[str]:
    raw = os.environ.get("AI_OFFICE_RESPONDER_ORDER", "").strip()
    if not raw:
        return list(DEFAULT_ORDER)
    return [b.strip().lower() for b in raw.split(",") if b.strip()]


def _prefer_api() -> bool:
    return os.environ.get("AI_OFFICE_PREFER_API", "").strip().lower() in ("1", "true", "yes", "on")


def order_for(source: str, room: Any = "lee") -> list[str]:
    if source == "muse":
        pref = os.environ.get("AI_OFFICE_MUSE_BACKEND", "").strip().lower()
        if pref:
            return [b.strip() for b in pref.split(",") if b.strip()]
        if _prefer_api():
            if _gemini_key():
                return ["gemini_api", "openai_api", "gemini", "agy", "claude"]
            if _openai_key():
                return ["openai_api", "gemini", "agy", "claude"]
        # 뮤즈 is called most often, so the quickest CLI comes first (see _call_claude_light).
        if _is_primary_room(room):
            return ["claude", "gemini", "agy", "gemini_api", "openai_api"]
        # The Claude CLI puts the account's e-mail address in every prompt and has no switch for it,
        # so for invited people it stays a fallback.
        return ["gemini", "agy", "claude", "gemini_api", "openai_api"]
    if source == "claude":
        return ["claude"]
    if source == "gemini":
        # Free and Google One accounts lost Gemini CLI sign-in (moved to the Antigravity CLI),
        # so the Antigravity CLI is the last way to answer without an API key.
        if _prefer_api() and _gemini_key():
            return ["gemini_api", "gemini", "agy_gemini"]
        return ["gemini", "gemini_api", "agy_gemini"]
    if source == "gpt":
        pref = os.environ.get("AI_OFFICE_GPT_AUTH", "").strip().lower()
        if not pref:
            prof = _load_agent_profiles().get("gpt") or {}
            pref = str(prof.get("mode") or "").strip().lower()
        if pref == "codex":
            return ["codex"]
        if pref in ("api", "openai_api", "openai_compat"):
            return ["openai_api"]
        return ["openai_api", "codex"] if _openai_key() else ["codex", "openai_api"]
    if source in EXTRA_AGENT_IDS:
        prof = _load_agent_profiles().get(source) or {}
        if _profile_is_local_active(prof):
            return ["profile"]
        return []
    return get_backend_order()


def available_sources() -> list[str]:
    """Assistants this computer can answer for."""
    sources = ["antigravity"]
    if _find_binary("claude"):
        sources.append("claude")
    if _find_binary("gemini") or _gemini_key():
        sources.append("gemini")
    if _find_binary("codex") or _openai_key():
        sources.append("gpt")
    profiles = _load_agent_profiles()
    for agent_id in EXTRA_AGENT_IDS:
        if agent_id in sources:
            continue
        prof = profiles.get(agent_id)
        if prof and _profile_is_local_active(prof):
            sources.append(agent_id)
    return sources


def detect_backends() -> dict[str, str]:
    """Return currently available responder backends and their resolved path/model."""
    found: dict[str, str] = {}
    for cli in ("agy", "claude", "gemini", "codex"):
        p = _find_binary(cli)
        if p:
            found[cli] = p
    if _gemini_key():
        found["gemini_api"] = f"Gemini API ({GEMINI_MODEL})"
    if _openai_key():
        gpt_prof = _load_agent_profiles().get("gpt") or {}
        model = str(gpt_prof.get("model") or OPENAI_MODEL).strip()
        found["openai_api"] = f"OpenAI API ({model})"
    for agent_id, prof in _load_agent_profiles().items():
        if agent_id in EXTRA_AGENT_IDS and _profile_is_local_active(prof):
            label = str(prof.get("provider_label") or prof.get("mode") or "custom").strip()
            model = str(prof.get("model") or "").strip()
            found[f"profile:{agent_id}"] = f"{label} ({model})" if model else label
    mlx_url = os.environ.get("AI_OFFICE_MLX_URL", "http://127.0.0.1:18080").rstrip("/")
    mlx_model = _probe_mlx_model(mlx_url)
    if mlx_model:
        found["mlx"] = f"{mlx_url} ({mlx_model})"
    ollama_url = os.environ.get("AI_OFFICE_OLLAMA_URL", "http://127.0.0.1:11434").rstrip("/")
    ollama_model = _probe_ollama_model(ollama_url)
    if ollama_model:
        found["ollama"] = f"{ollama_url} ({ollama_model})"
    return found


_DEFAULT_CALL_CLAUDE = _call_claude
_DEFAULT_CALL_AGY = _call_agy
_DEFAULT_CALL_CODEX = _call_codex


_MODULE_CACHE: dict[str, tuple[float, Any]] = {}
_MODULE_CACHE_LOCK = threading.Lock()


def _load_worker_module(file_name: str, module_name: str):
    """Load a sibling module once and reuse it, so its locks and state are shared by every call.

    Loading it afresh on each call gave every call its own threading locks, so two assistants
    could edit one repo at the same time. A changed file (a deploy) is loaded again.
    """
    path = Path(__file__).resolve().parent / file_name
    if not path.is_file():
        return None
    try:
        mtime = path.stat().st_mtime
    except OSError:
        return None
    with _MODULE_CACHE_LOCK:
        cached = _MODULE_CACHE.get(module_name)
        if cached and cached[0] == mtime:
            return cached[1]
        import importlib.util

        spec = importlib.util.spec_from_file_location(module_name, path)
        if not spec or not spec.loader:
            return None
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        _MODULE_CACHE[module_name] = (mtime, mod)
        return mod


def _load_claude_bridge():
    return _load_worker_module("claude_bridge.py", "ai_office_claude_bridge")


def _call_claude_plain(full_prompt: str, *, fast: bool = False, extra_dirs: list[Path] | None = None) -> str | None:
    return _call_claude(full_prompt, fast=fast, extra_dirs=extra_dirs)


def _call_agy_plain(full_prompt: str, *, fast: bool = False, extra_dirs: list[Path] | None = None) -> str | None:
    return _call_agy(full_prompt, fast=fast, extra_dirs=extra_dirs)


_DEFAULT_CALL_GEMINI_API = _call_gemini_api
_DEFAULT_CALL_CLAUDE_PLAIN = _call_claude_plain
_DEFAULT_CALL_AGY_PLAIN = _call_agy_plain


def _call_claude_for_item(item: dict[str, Any], system: str, user_prompt: str, full_prompt: str) -> str | None:
    if _call_claude is not _DEFAULT_CALL_CLAUDE:
        return _call_claude(full_prompt)
    bin_path = _find_binary("claude")
    if not bin_path:
        return None
    att_dirs = _item_session_attachment_dirs(item)
    if str(item.get("source") or "").strip().lower() == "muse":
        return _call_claude_light(full_prompt, reasoning=_needs_reasoning(item), extra_dirs=att_dirs)
    fast = _is_simple_chat(item)
    if not _is_primary_room(item.get("room")):
        return _call_claude_plain(full_prompt, fast=fast, extra_dirs=att_dirs) if _call_claude_plain is _DEFAULT_CALL_CLAUDE_PLAIN else _call_claude_plain(full_prompt)
    bridge = _load_claude_bridge()
    if bridge is not None and str(item.get("source") or "").strip().lower() == "claude":
        return bridge.run_claude_linked(
            bin_path,
            item,
            system,
            user_prompt,
            clean_reply_fn=_clean_reply,
            fast=fast,
        )
    return _call_claude_plain(full_prompt, fast=fast, extra_dirs=att_dirs) if _call_claude_plain is _DEFAULT_CALL_CLAUDE_PLAIN else _call_claude_plain(full_prompt)


def _call_agy_for_item(item: dict[str, Any], system: str, user_prompt: str, full_prompt: str) -> str | None:
    if _call_agy is not _DEFAULT_CALL_AGY:
        return _call_agy(full_prompt)
    bin_path = _find_binary("agy")
    if not bin_path:
        return None
    fast = _is_simple_chat(item)
    att_dirs = _item_session_attachment_dirs(item)
    if not _is_primary_room(item.get("room")):
        return _call_agy_plain(full_prompt, fast=fast, extra_dirs=att_dirs) if _call_agy_plain is _DEFAULT_CALL_AGY_PLAIN else _call_agy_plain(full_prompt)
    bridge = _load_claude_bridge()
    if bridge is not None and str(item.get("source") or "").strip().lower() == "antigravity":
        return bridge.run_agy_linked(
            bin_path,
            item,
            system,
            user_prompt,
            clean_reply_fn=_clean_reply,
            fast=fast,
        )
    return _call_agy_plain(full_prompt, fast=fast, extra_dirs=att_dirs) if _call_agy_plain is _DEFAULT_CALL_AGY_PLAIN else _call_agy_plain(full_prompt)


def _load_local_task_runner():
    return _load_worker_module("local_task_runner.py", "ai_office_local_task_runner")


def waiting_cards(item: dict[str, Any], source: str) -> list[dict[str, Any]] | None:
    """Every task of this assistant that waits for the owner's approval in this room and session.

    None when it cannot be told, so the relay keeps what it knew.
    """
    if source not in ("claude", "antigravity"):
        return None
    modules = [_load_claude_bridge(), _load_local_task_runner()]
    if None in modules:
        return None
    cards = [module.waiting_card(item, source) for module in modules]
    return [card for card in cards if card]


def _has_repo_bridge_priority(source: str, item: dict[str, Any]) -> bool:
    if not _is_primary_room(item.get("room")):
        return False
    bridge = _load_claude_bridge()
    if bridge is None:
        return False
    try:
        pkey = bridge.pending_work_key(item, source)
        if bridge.get_pending_work(pkey):
            return True
        texts = item.get("answer_to") or [str(item.get("message") or "")]
        joined = "\n".join(str(t) for t in texts)
        if bridge.is_work_trigger(joined) or bridge.resolve_repo_from_text(joined) is not None:
            return True
    except Exception:
        return False
    return False


def _answers_local_card(source: str, item: dict[str, Any]) -> bool:
    """True when the 작업 번호 in the answer is that of the waiting file task.

    A repo task of the same assistant goes first otherwise, so without this the numbered answer to
    the file task would be refused there. Answers without a number keep going to the repo task,
    which is what the apps expect: they lock the file card while a repo card waits.
    """
    runner = _load_local_task_runner()
    if runner is None:
        return False
    try:
        texts = item.get("answer_to") or [str(item.get("message") or "")]
        reply_id = runner.reply_task_id("\n".join(str(t) for t in texts if t))
        if not reply_id:
            return False
        return reply_id == approval_ids.record_id(runner.get_pending_task(runner._pending_key(item, source)))
    except Exception:  # noqa: BLE001 - both handlers still check the number themselves
        return False


_CODING_HANDOFF_MENTION_RE = re.compile(r"@(?:Claude|클로드|Antigravity|안티그래비티|안티|전체|all)", re.IGNORECASE)


def _carry_coding_division_tag(item: dict[str, Any], reply: str) -> str:
    """Keep the owner's `[코딩분업] <repo>` on Muse's hand-off so Claude and Antigravity put up approval cards.

    The coding assistants plan read-only and save an approval card only when the text they answer
    carries the tag (or a code-change phrase) and names a repo. Muse often rewrites the request
    without either, and then the owner's approval button had nothing to start.
    """
    text = str(reply or "")
    if not text or text.strip() == "__PASS__" or not _CODING_HANDOFF_MENTION_RE.search(text):
        return text
    bridge = _load_claude_bridge()
    if bridge is None:
        return text
    if not bridge.is_code_room_item(item):
        return text
    senders = item.get("answer_senders")
    texts = item.get("answer_to") or [str(item.get("message") or "")]
    if isinstance(senders, list) and len(senders) == len(texts):
        owner_texts = [str(t) for t, who in zip(texts, senders) if who == "web"]
    else:
        owner_texts = [str(t) for t in texts] if item.get("is_owner_direct") else []
    owner_text = "\n".join(owner_texts)
    if not bridge.CODING_DIVISION_RE.search(owner_text):
        return text
    if bridge.CODING_DIVISION_RE.search(text) or bridge.is_work_trigger(text):
        head = ""
    else:
        head = "[코딩분업]"
    new_project = bridge.NEW_PROJECT_TAG_RE.search(owner_text)
    if new_project and not bridge.NEW_PROJECT_TAG_RE.search(text):
        head = f"{head} {new_project.group(0)}".strip()
    else:
        try:
            matched = bridge.resolve_repo_from_text(owner_text)
        except Exception:  # noqa: BLE001 - tagging is best effort
            matched = None
        if matched and bridge.resolve_repo_from_text(text, {matched[0]: matched[1]}) is None:
            head = f"{head} {matched[0]}".strip()
    return f"{head}\n{text}" if head else text


def generate_reply_with_files(
    item: dict[str, Any],
    order: list[str] | None = None,
) -> tuple[str, str, list[Path]]:
    """Generate a reply plus any local deliverable files to attach. Returns (backend, text, files)."""
    approval_ids.begin_reply()
    backend, text, files = _generate_reply_with_files(item, order)
    # The apps show approval buttons for a banner line, so only the worker's own line may look like one.
    return backend, approval_ids.strip_foreign_banners(text), files


def _generate_reply_with_files(
    item: dict[str, Any],
    order: list[str] | None = None,
) -> tuple[str, str, list[Path]]:
    source = str(item.get("source") or "").strip().lower()
    if source not in PERSONAS:
        source = "antigravity"

    unmocked_cli = (
        (source == "antigravity" and _call_agy is _DEFAULT_CALL_AGY)
        or (source == "claude" and _call_claude is _DEFAULT_CALL_CLAUDE)
    )
    if order is None and unmocked_cli and (
        _answers_local_card(source, item) or not _has_repo_bridge_priority(source, item)
    ):
        runner = _load_local_task_runner()
        if runner is not None:
            bin_name = "agy" if source == "antigravity" else "claude"
            fb_agent = "claude" if source == "antigravity" else "antigravity"
            fb_bin = _find_binary("claude" if fb_agent == "claude" else "agy")
            handled = runner.maybe_handle_local_task(
                agent=source,
                bin_path=_find_binary(bin_name),
                item=item,
                fallback_agent=fb_agent if fb_bin else None,
                fallback_bin_path=fb_bin,
            )
            if handled is not None:
                text, files = handled
                return ("local_task", _clean_reply(text), files)

    if order is None and source in ("gemini", "antigravity", "claude"):
        extracted = doc_extract.maybe_handle_doc_extract(item, api_key_provider=_gemini_key)
        if extracted:
            return ("doc_extract", extracted, [])  # already fits; the chat limit would cut its page in half

    must_answer = bool(item.get("must_answer"))
    system = system_prompt(
        source,
        must_answer,
        room=str(item.get("room") or "lee"),
        active_skills=item.get("active_skills"),
        owner_name=item.get("owner_name"),
    )
    user_prompt = build_user_prompt(item)
    full_prompt = f"{system}\n\n{user_prompt}"
    backends = order or order_for(source, item.get("room"))

    dispatch = {
        "agy": lambda: _call_agy_for_item(item, system, user_prompt, full_prompt),
        "agy_gemini": lambda: (
            _call_agy(full_prompt, model=GEMINI_AGY_MODEL or None, extra_dirs=_item_session_attachment_dirs(item))
            if _call_agy is _DEFAULT_CALL_AGY
            else _call_agy(full_prompt)
        ),
        "claude": lambda: _call_claude_for_item(item, system, user_prompt, full_prompt),
        "gemini": lambda: _call_gemini(full_prompt),
        "gemini_api": lambda: _call_gemini_api(system, user_prompt, image_paths=_collect_vision_images(item)) if _call_gemini_api is _DEFAULT_CALL_GEMINI_API else _call_gemini_api(system, user_prompt),
        "codex": lambda: _call_codex_for_item(item, system) if _call_codex is _DEFAULT_CALL_CODEX else _call_codex(full_prompt),
        "openai_api": lambda: _call_openai_api(system, user_prompt),
        "profile": lambda: (
            _call_codex_for_item(item, system)
            if _call_codex is _DEFAULT_CALL_CODEX and _profile_uses_codex(source)
            else _call_agent_profile(source, system, user_prompt, full_prompt, _item_session_attachment_dirs(item))
        ),
        "mlx": lambda: _call_mlx(system, user_prompt),
        "ollama": lambda: _call_ollama(system, user_prompt),
    }

    errors: list[str] = []
    for name in backends:
        fn = dispatch.get(name)
        if not fn:
            continue
        try:
            reply = fn()
            if reply == "__PASS__" and must_answer:
                errors.append(f"{name}: passed on a message that needs an answer")
            elif reply:
                if source == "muse":
                    usage_meter.record("muse", via=name)  # 뮤즈 줄에 실제로 답한 모델의 한도를 보여 주려고
                    reply = _carry_coding_division_tag(item, reply)
                return (name, reply, [])
        except Exception as exc:
            errors.append(f"{name}: {exc}")

    raise RuntimeError(f"사용 가능한 자동 응답 백엔드가 없습니다 ({'; '.join(errors) or 'none detected'})")


def generate_reply(item: dict[str, Any], order: list[str] | None = None) -> tuple[str, str]:
    """Generate a reply using the first healthy backend in order. Returns (backend, text)."""
    backend, text, _files = generate_reply_with_files(item, order=order)
    return (backend, text)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="AI 비서실 자동 응답기")
    parser.add_argument("--check", action="store_true", help="사용 가능한 백엔드 목록 확인")
    parser.add_argument("--sources", action="store_true", help="이 컴퓨터가 대신 답할 수 있는 비서 이름을 쉼표로 출력")
    args = parser.parse_args(argv)

    if args.sources:
        print(",".join(available_sources()))
        return 0

    if args.check:
        found = detect_backends()
        print(json.dumps({"order": get_backend_order(), "available": found}, ensure_ascii=False))
        return 0 if found else 1

    raw = sys.stdin.read().strip()
    if not raw:
        return 1
    item = json.loads(raw)
    try:
        _backend, reply = generate_reply(item)
    except RuntimeError as exc:
        print(f"[auto_responder] {exc}", file=sys.stderr)
        return 1

    print(reply)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
