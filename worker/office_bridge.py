#!/usr/bin/env python3
"""CWD-independent CLI for Claude Code to read/report with AI 비서실 and list linked sessions.

Usage:
  python3 worker/office_bridge.py sessions
  python3 worker/office_bridge.py feed [--session default] [--limit 15]
  python3 worker/office_bridge.py post "작업 완료 요약..." [--session default]

Never prints API keys and refuses to post messages containing secret/token patterns.
"""

from __future__ import annotations

import argparse
import importlib.util
import json
import re
import sys
import urllib.parse
from pathlib import Path
from typing import Any

SCRIPT_DIR = Path(__file__).resolve().parent

SECRET_PATTERNS = (
    ("OpenAI/Anthropic key", re.compile(r"\bsk-(?:ant-|proj-)?[A-Za-z0-9_-]{16,}")),
    ("GitHub token", re.compile(r"\b(?:ghp|gho|ghu|ghs|ghr|github_pat)_[A-Za-z0-9_]{16,}")),
    ("Google API key", re.compile(r"\bAIza[0-9A-Za-z_-]{20,}")),
    ("Private key block", re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----")),
    ("Slack token", re.compile(r"\bxox[baprs]-[0-9A-Za-z-]{10,}")),
)


def _load_sibling(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, SCRIPT_DIR / filename)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def contains_secret(text: str) -> str | None:
    for label, pat in SECRET_PATTERNS:
        if pat.search(text or ""):
            return label
    return None


def cmd_sessions(bridge_mod, args: argparse.Namespace) -> int:
    claude_records = bridge_mod.load_sessions(bridge_mod.SESSIONS_FILE)
    agy_records = bridge_mod.load_sessions(bridge_mod.AGY_SESSIONS_FILE)
    if args.json:
        print(json.dumps({"claude": claude_records, "antigravity": agy_records}, ensure_ascii=False, indent=2))
        return 0
    if not claude_records and not agy_records:
        print("저장된 AI 비서실 ↔ Claude Code / Antigravity CLI 연결 세션이 아직 없습니다.")
        return 0

    def _print_group(title: str, records: dict[str, dict[str, Any]], id_field: str, resume_prefix: str) -> None:
        if not records:
            return
        print(f"=== {title} ===")
        ordered = sorted(records.items(), key=lambda kv: str(kv[1].get("updated_at") or ""), reverse=True)
        for key, rec in ordered:
            sid = rec.get(id_field) or rec.get("claude_session_id") or rec.get("conversation_id") or ""
            mode = rec.get("mode", "chat")
            repo = rec.get("repo_name") or "-"
            branch = rec.get("branch") or "-"
            updated = rec.get("updated_at") or ""
            print(f"- [{key}] mode={mode} repo={repo} branch={branch} ({updated})")
            if sid:
                print(f"  이어하기: {resume_prefix} {sid}")

    _print_group("Claude Code", claude_records, "claude_session_id", "claude --resume")
    _print_group("Antigravity CLI (agy)", agy_records, "conversation_id", "agy --conversation")
    return 0


def cmd_feed(poller_mod, args: argparse.Namespace) -> int:
    api_key = poller_mod.load_api_key(Path(args.key_file))
    q = urllib.parse.urlencode({"session_id": args.session}) if args.session else ""
    url = f"{args.relay_url.rstrip('/')}/api/chat/agent-feed" + (f"?{q}" if q else "")
    data = poller_mod._request_json("GET", url, api_key)
    items = (data.get("items") or [])[-args.limit :]
    if args.json:
        cleaned = json.loads(poller_mod.FILE_TOKEN.sub("", json.dumps(items, ensure_ascii=False)))
        print(json.dumps(cleaned, ensure_ascii=False, indent=2))
        return 0
    if not items:
        print("(표시할 대화가 없습니다)")
        return 0
    for it in items:
        src = it.get("source") or "?"
        text = str(it.get("message") if src == "web" else it.get("reply") or "").strip()
        text = poller_mod.FILE_TOKEN.sub("", text)
        ts = str(it.get("replied_at") or it.get("created_at") or "")[:19]
        if not text:
            continue
        snippet = text if len(text) <= 400 else text[:399].rstrip() + "…"
        print(f"[{ts}] {src}: {snippet}")
    return 0


def cmd_post(poller_mod, args: argparse.Namespace) -> int:
    msg = (args.message or "").strip()
    if not msg:
        print("오류: 전송할 메시지가 비어 있습니다.", file=sys.stderr)
        return 2
    leaked = contains_secret(msg)
    if leaked:
        print(f"차단됨: 민감 정보({leaked})가 감지되어 AI 비서실 전송을 중단했습니다.", file=sys.stderr)
        return 3
    api_key = poller_mod.load_api_key(Path(args.key_file))
    payload: dict[str, Any] = {"source": args.source, "message": msg}
    if args.session:
        payload["session_id"] = args.session
    res = poller_mod._request_json(
        "POST",
        f"{args.relay_url.rstrip('/')}/api/chat/agent-message",
        api_key,
        payload,
    )
    if args.json:
        print(json.dumps(res, ensure_ascii=False))
    else:
        print(f"✓ AI 비서실({args.session or 'default'})에 {args.source} 이름으로 보고했습니다.")
    return 0


def main(argv: list[str] | None = None) -> int:
    poller_mod = _load_sibling("ai_office_poller_cli", "poller.py")
    bridge_mod = _load_sibling("ai_office_claude_bridge_cli", "claude_bridge.py")

    parser = argparse.ArgumentParser(description="Claude Code ↔ AI 비서실 브리지 CLI")
    parser.add_argument("--relay-url", default=poller_mod.DEFAULT_RELAY_URL)
    parser.add_argument("--key-file", default=str(poller_mod.DEFAULT_KEY_FILE))
    parser.add_argument("--json", action="store_true", help="JSON 형식으로 출력")

    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("sessions", help="연결된 AI 비서실 ↔ Claude Code 세션과 --resume 명령 조회")

    p_feed = sub.add_parser("feed", help="AI 비서실 최근 대화 읽기")
    p_feed.add_argument("--session", default="default", help="세션 ID (기본: default)")
    p_feed.add_argument("--limit", type=int, default=15, help="표시할 최근 메시지 수")

    p_post = sub.add_parser("post", help="Claude Code 작업 결과를 AI 비서실에 보고")
    p_post.add_argument("message", help="전송할 보고 메시지 (비밀값·볼트 내용 금지)")
    p_post.add_argument("--session", default="default", help="대상 세션 ID (기본: default)")
    p_post.add_argument("--source", default="claude", choices=["claude", "antigravity", "gemini"], help="발신 비서 이름")

    args = parser.parse_args(argv)
    if args.command == "sessions":
        return cmd_sessions(bridge_mod, args)
    if args.command == "feed":
        return cmd_feed(poller_mod, args)
    if args.command == "post":
        return cmd_post(poller_mod, args)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
