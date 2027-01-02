"""Offline unit tests for Claude <-> Claude Code Stage 1 + Stage 2 bridge."""

from __future__ import annotations

import importlib.util
import json
import os
import stat
import re
import subprocess
import sys
from pathlib import Path

import pytest

TOOLS_DIR = Path(__file__).resolve().parent


def _load(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, TOOLS_DIR / filename)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


bridge = _load("test_claude_bridge_mod", "claude_bridge.py")
office_cli = _load("test_office_bridge_mod", "office_bridge.py")
poller = _load("test_poller_bridge_mod", "poller.py")
responder = _load("test_responder_bridge_mod", "auto_responder.py")


def _make_git_repo(root: Path, name: str) -> Path:
    repo = root / name
    repo.mkdir(parents=True)
    subprocess.run(["git", "-C", str(repo), "init", "-b", "main"], check=True, capture_output=True)
    subprocess.run(["git", "-C", str(repo), "config", "user.email", "test@example.com"], check=True)
    subprocess.run(["git", "-C", str(repo), "config", "user.name", "Test"], check=True)
    (repo / "README.md").write_text("# Demo\n", encoding="utf-8")
    subprocess.run(["git", "-C", str(repo), "add", "README.md"], check=True)
    subprocess.run(["git", "-C", str(repo), "commit", "-m", "init"], check=True, capture_output=True)
    return repo


def _make_fake_claude(tmp_path: Path, *, mode: str = "normal") -> tuple[Path, Path]:
    """Create an executable fake `claude` CLI that logs argv/cwd and emits JSON output."""
    log_file = tmp_path / "claude_calls.jsonl"
    script = tmp_path / "fake-claude"
    script.write_text(
        f"""#!{sys.executable}
import json, os, sys
from pathlib import Path

log = Path({str(log_file)!r})
args = sys.argv[1:]
prompt = sys.stdin.read()
entry = {{"args": args, "cwd": os.getcwd(), "prompt_len": len(prompt)}}
with log.open("a", encoding="utf-8") as fh:
    fh.write(json.dumps(entry, ensure_ascii=False) + "\\n")

mode = {mode!r}
if mode == "fail_resume_once" and "--resume" in args:
    sys.stderr.write("session not found\\n")
    sys.exit(1)

if mode == "edit_file":
    Path("README.md").write_text("# Demo\\nupdated by claude\\n", encoding="utf-8")

sid = "sess-resumed-2" if "--resume" in args else "sess-initial-1"
print(json.dumps({{"result": "클로드 응답 완료", "session_id": sid}}, ensure_ascii=False))
""",
        encoding="utf-8",
    )
    script.chmod(script.stat().st_mode | stat.S_IEXEC)
    return script, log_file


def test_stage1_session_continuity_and_resume_fallback(tmp_path):
    fake_claude, log_file = _make_fake_claude(tmp_path, mode="normal")
    sessions_file = tmp_path / "claude_sessions.json"
    workdir = tmp_path / "workdir"

    item = {"id": "m1", "source": "claude", "room": "lee", "session_id": "alpha", "answer_to": ["안녕 클로드"]}
    out1 = bridge.run_claude_linked(
        str(fake_claude), item, "SYS", "USER1",
        clean_reply_fn=responder._clean_reply,
        search_roots=[],
        sessions_file=sessions_file,
        chat_workdir=workdir,
    )
    assert out1 == "클로드 응답 완료"
    saved = bridge.load_sessions(sessions_file)
    assert saved["lee:alpha:general"]["claude_session_id"] == "sess-initial-1"

    # Second turn reuses --resume sess-initial-1 AND repeats --disallowedTools
    out2 = bridge.run_claude_linked(
        str(fake_claude), {**item, "id": "m2"}, "SYS", "USER2",
        clean_reply_fn=responder._clean_reply,
        search_roots=[],
        sessions_file=sessions_file,
        chat_workdir=workdir,
    )
    assert out2 == "클로드 응답 완료"
    calls = [json.loads(line) for line in log_file.read_text(encoding="utf-8").splitlines()]
    assert "--resume" not in calls[0]["args"]
    assert "--resume" in calls[1]["args"]
    assert "sess-initial-1" in calls[1]["args"]
    assert "--disallowedTools" in calls[1]["args"]
    assert "--permission-mode" in calls[1]["args"]

    # Stale resume failure transparently retries fresh
    retry_dir = tmp_path / "retry"
    retry_dir.mkdir(exist_ok=True)
    fake_fail, log_fail = _make_fake_claude(retry_dir, mode="fail_resume_once")
    out3 = bridge.run_claude_linked(
        str(fake_fail), {**item, "id": "m3"}, "SYS", "USER3",
        clean_reply_fn=responder._clean_reply,
        search_roots=[],
        sessions_file=sessions_file,
        chat_workdir=workdir,
    )
    assert out3 == "클로드 응답 완료"
    fail_calls = [json.loads(line) for line in log_fail.read_text(encoding="utf-8").splitlines()]
    assert len(fail_calls) == 2
    assert "--resume" in fail_calls[0]["args"]
    assert "--resume" not in fail_calls[1]["args"]


def test_stage1_readonly_repo_attaches_add_dir_and_protects_vault(tmp_path):
    repos_root = tmp_path / "repos"
    demo = _make_git_repo(repos_root, "EarthCity")
    cc = _make_git_repo(repos_root, "Claude-config")
    (cc / "tools").mkdir()
    (cc / "vault").mkdir()

    fake_claude, log_file = _make_fake_claude(tmp_path, mode="normal")
    sessions_file = tmp_path / "sessions.json"
    workdir = tmp_path / "workdir"

    item = {
        "id": "r1", "source": "claude", "room": "lee", "session_id": "dev",
        "answer_to": ["@클로드 EarthCity에서 카메라 코드 설명해줘"],
    }
    out = bridge.run_claude_linked(
        str(fake_claude), item, "SYS", "USER",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root],
        sessions_file=sessions_file,
        chat_workdir=workdir,
    )
    assert "EarthCity" in out
    assert "대화 맥락 자동 유지" in out
    assert "claude --resume" not in out

    # Claude-config read-only must expose only tools/, never vault/
    item_cc = {
        "id": "r2", "source": "claude", "room": "lee", "session_id": "dev",
        "answer_to": ["@클로드 Claude-config 구조 알려줘"],
    }
    bridge.run_claude_linked(
        str(fake_claude), item_cc, "SYS", "USER",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root],
        sessions_file=sessions_file,
        chat_workdir=workdir,
    )
    calls = [json.loads(line) for line in log_file.read_text(encoding="utf-8").splitlines()]
    assert str(demo.resolve()) in calls[0]["args"]
    assert str((cc / "tools").resolve()) in calls[1]["args"]
    disallowed_idx = calls[0]["args"].index("--disallowedTools") + 1
    disallowed = calls[0]["args"][disallowed_idx]
    assert "Bash" in disallowed and "Edit" in disallowed and "Read(//**/vault/**)" in disallowed


def test_stage2_work_mode_non_owner_gets_plan_and_owner_card_only(tmp_path):
    repos_root = tmp_path / "repos"
    demo = _make_git_repo(repos_root, "EarthCity")
    readme_before = (demo / "README.md").read_text(encoding="utf-8")
    fake_claude, log_file = _make_fake_claude(tmp_path, mode="edit_file")
    pending_file = tmp_path / "p.json"

    # Muse passing [작업] on: no edit, only a read-only plan and an approval card for the owner.
    item = {
        "id": "w-muse",
        "source": "claude",
        "room": "lee",
        "session_id": "default",
        "is_owner_direct": False,
        "answer_senders": ["muse"],
        "answer_to": ["@클로드 **[작업]** EarthCity 파일 수정해줘"],
    }
    out = bridge.run_claude_linked(
        str(fake_claude), item, "SYS", "USER",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root],
        sessions_file=tmp_path / "s.json",
        chat_workdir=tmp_path / "wd",
        pending_file=pending_file,
    )
    assert "로컬 작업 승인 대기" in out
    assert (demo / "README.md").read_text(encoding="utf-8") == readme_before
    branch = subprocess.check_output(["git", "-C", str(demo), "rev-parse", "--abbrev-ref", "HEAD"], text=True).strip()
    assert branch == "main"
    calls = [json.loads(line) for line in log_file.read_text(encoding="utf-8").splitlines()]
    assert len(calls) == 1 and "acceptEdits" not in " ".join(calls[0]["args"])

    # Muse "approving" is refused; the pending work stays for the owner.
    muse_ok = {**item, "id": "w-muse2", "answer_to": ["@클로드 승인"]}
    refused = bridge.run_claude_linked(
        str(fake_claude), muse_ok, "SYS", "USER",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root], sessions_file=tmp_path / "s.json",
        chat_workdir=tmp_path / "wd", pending_file=pending_file,
    )
    assert "대표님이 직접 확인해 주셔야" in refused
    assert bridge.get_pending_work(bridge.pending_work_key(item, "claude"), pending_file=pending_file)


def test_stage2_work_mode_blocks_dirty_main_and_runs_isolated_branch_when_clean(tmp_path):
    repos_root = tmp_path / "repos"
    demo = _make_git_repo(repos_root, "EarthCity")
    fake_claude, log_file = _make_fake_claude(tmp_path, mode="edit_file")
    sessions_file = tmp_path / "s.json"
    pending_file = tmp_path / "pending.json"

    # Dirty main -> hard refused without clobbering uncommitted edits
    (demo / "README.md").write_text("# Uncommitted user work\n", encoding="utf-8")
    owner_item = {
        "id": "w12345678",
        "source": "claude",
        "room": "lee",
        "session_id": "work1",
        "is_owner_direct": True,
        "answer_senders": ["web"],
        "answer_to": ["@클로드 [작업] EarthCity README 개선해줘"],
    }
    dirty_out = bridge.run_claude_linked(
        str(fake_claude), owner_item, "SYS", "USER",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root],
        sessions_file=sessions_file,
        pending_file=pending_file,
        chat_workdir=tmp_path / "wd",
    )
    assert "커밋되지 않은 변경 사항" in dirty_out
    assert not log_file.exists()

    # Clean main -> creates isolated ai-office/* branch, runs with dontAsk + allow/deny rules, offers PR publish
    subprocess.run(["git", "-C", str(demo), "checkout", "--", "README.md"], check=True)
    ok_out = bridge.run_claude_linked(
        str(fake_claude), owner_item, "SYS", "USER",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root],
        sessions_file=sessions_file,
        pending_file=pending_file,
        chat_workdir=tmp_path / "wd",
    )
    assert "📌 **작업 브랜치**: `ai-office/" in ok_out
    assert "README.md" in ok_out
    assert "🚀 **PR 올리기 대기**" in ok_out
    assert "claude --resume" not in ok_out

    branch = subprocess.check_output(["git", "-C", str(demo), "rev-parse", "--abbrev-ref", "HEAD"], text=True).strip()
    assert branch.startswith("ai-office/")
    calls = [json.loads(line) for line in log_file.read_text(encoding="utf-8").splitlines()]
    assert calls[0]["cwd"] == str(demo.resolve())
    assert "--allowedTools" in calls[0]["args"]
    disallowed = calls[0]["args"][calls[0]["args"].index("--disallowedTools") + 1]
    assert "Bash(git push*)" in disallowed and "Read(//**/vault/**)" in disallowed


def test_poller_sets_is_owner_direct_accurately(monkeypatch, tmp_path):
    captured: list[dict] = []

    def fake_handler(cmd, item):
        captured.append(item)
        return "확인했습니다"

    def fake_request(method, url, api_key, payload=None):
        if "/signal" in url:
            return {"has_pending": True, "count": 2}
        if "/pending" in url:
            return {
                "items": [
                    {"id": "owner1", "source": "claude", "message": "대표님 지시: @클로드 [작업] EarthCity 확인"},
                    {"id": "muse1", "source": "claude", "message": "뮤즈 님이 지목했습니다:\n@클로드 [작업] EarthCity 확인"},
                ],
                "context": [],
            }
        return {"ok": True}

    monkeypatch.setattr(poller, "_request_json", fake_request)
    monkeypatch.setattr(poller, "run_handler", fake_handler)

    poller.process_once(
        "https://relay.example", "claude", "k",
        auto_pass=True, auto_guard_sensitive=True,
        handler_cmd="dummy", state_file=tmp_path / "state.json",
    )
    by_id = {c["id"]: c for c in captured}
    assert by_id["owner1"]["is_owner_direct"] is True
    assert by_id["owner1"]["answer_senders"] == ["web"]
    assert by_id["muse1"]["is_owner_direct"] is False
    assert by_id["muse1"]["answer_senders"] == ["muse"]


def test_office_bridge_blocks_secret_post(capsys):
    assert office_cli.contains_secret("일반 작업 완료 보고입니다.") is None
    assert office_cli.contains_secret("키는 sk-ant-api03-abcdef1234567890abcd 입니다") is not None
    assert office_cli.contains_secret("토큰 ghp_" + "1234567890abcdef1234567890") is not None

    rc = office_cli.main(["post", "키 유출 테스트 sk-proj-1234567890abcdefghij"])
    assert rc == 3
    err = capsys.readouterr().err
    assert "차단됨" in err


def _make_fake_agy(tmp_path: Path, *, mode: str = "normal") -> tuple[Path, Path]:
    log_file = tmp_path / "agy_calls.jsonl"
    script = tmp_path / "fake-agy"
    script.write_text(
        f"""#!{sys.executable}
import json, os, sys
from pathlib import Path

log = Path({str(log_file)!r})
args = sys.argv[1:]
entry = {{"args": args, "cwd": os.getcwd()}}
with log.open("a", encoding="utf-8") as fh:
    fh.write(json.dumps(entry, ensure_ascii=False) + "\\n")

mode = {mode!r}
if mode == "fail_resume_once" and "--conversation" in args:
    sys.stderr.write("conversation not found\\n")
    sys.exit(1)

if mode == "edit_file":
    Path("README.md").write_text("# Demo\\nupdated by agy\\n", encoding="utf-8")

cid = "conv-resumed-2" if "--conversation" in args else "conv-initial-1"
print(json.dumps({{"response": "안티그래비티 응답 완료", "conversation_id": cid, "status": "completed"}}, ensure_ascii=False))
""",
        encoding="utf-8",
    )
    script.chmod(script.stat().st_mode | stat.S_IEXEC)
    return script, log_file


def test_agy_stage1_continuity_and_readonly_repo(tmp_path):
    repos_root = tmp_path / "repos"
    demo = _make_git_repo(repos_root, "EarthCity")
    cc = _make_git_repo(repos_root, "Claude-config")
    (cc / "tools").mkdir()
    (cc / "vault").mkdir()

    fake_agy, log_file = _make_fake_agy(tmp_path, mode="normal")
    sessions_file = tmp_path / "agy_sessions.json"
    workdir = tmp_path / "agy-workdir"

    # Turn 1: read-only repo attach
    item = {
        "id": "a1", "source": "antigravity", "room": "lee", "session_id": "main",
        "answer_to": ["@안티그래비티 EarthCity 구조 알려줘"],
    }
    out1 = bridge.run_agy_linked(
        str(fake_agy), item, "SYS", "USER1",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root],
        sessions_file=sessions_file,
        chat_workdir=workdir,
    )
    assert "안티그래비티 응답 완료" in out1
    assert "대화 맥락 자동 유지" in out1
    assert "agy --conversation" not in out1

    # Turn 2: resumes conversation_id silently and keeps --mode=default + --add-dir
    out2 = bridge.run_agy_linked(
        str(fake_agy), {**item, "id": "a2"}, "SYS", "USER2",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root],
        sessions_file=sessions_file,
        chat_workdir=workdir,
    )
    assert "대화 맥락 자동 유지" in out2
    assert "agy --conversation" not in out2

    # Claude-config read-only must expose tools/, never vault/
    item_cc = {
        "id": "a3", "source": "antigravity", "room": "lee", "session_id": "main",
        "answer_to": ["@안티그래비티 Claude-config 확인"],
    }
    bridge.run_agy_linked(
        str(fake_agy), item_cc, "SYS", "USER3",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root],
        sessions_file=sessions_file,
        chat_workdir=workdir,
    )
    calls = [json.loads(line) for line in log_file.read_text(encoding="utf-8").splitlines()]
    assert str(demo.resolve()) in calls[0]["args"]
    assert "--mode=plan" in calls[0]["args"]
    assert "--model" in calls[0]["args"] and bridge.AGY_MODEL in calls[0]["args"]
    assert "--conversation" in calls[1]["args"] and "conv-initial-1" in calls[1]["args"]
    assert str((cc / "tools").resolve()) in calls[2]["args"]


def test_agy_linked_resets_stale_model_session_and_uses_fast_model(tmp_path):
    fake_agy, log_file = _make_fake_agy(tmp_path, mode="normal")
    sessions_file = tmp_path / "agy_sessions.json"
    workdir = tmp_path / "agy-workdir"
    item = {"id": "m1", "source": "antigravity", "room": "lee", "session_id": "main", "answer_to": ["안녕 모델 확인"]}

    # Simulate legacy session saved without a model (e.g. old Claude Opus session)
    skey = bridge.session_key(item, scope="general")
    bridge.save_session_record(
        skey,
        {"conversation_id": "old-opus-conv", "room": "lee", "office_session_id": "main"},
        sessions_file=sessions_file,
    )

    out = bridge.run_agy_linked(
        str(fake_agy), item, "SYS", "USER",
        clean_reply_fn=responder._clean_reply,
        search_roots=[],
        sessions_file=sessions_file,
        chat_workdir=workdir,
        fast=True,
    )
    assert out is not None and "안티그래비티 응답 완료" in out
    calls = [json.loads(line) for line in log_file.read_text(encoding="utf-8").splitlines()]
    assert "--conversation" not in calls[0]["args"]
    assert "--model" in calls[0]["args"] and bridge.AGY_FAST_MODEL in calls[0]["args"]
    saved = bridge.load_sessions(sessions_file)[skey]
    assert saved["model"] == bridge.AGY_FAST_MODEL


def test_agy_stage2_owner_only_work_mode_and_isolated_branch(tmp_path):
    repos_root = tmp_path / "repos"
    demo = _make_git_repo(repos_root, "EarthCity")
    fake_agy, log_file = _make_fake_agy(tmp_path, mode="edit_file")
    sessions_file = tmp_path / "agy_sessions.json"
    pending_file = tmp_path / "pending.json"

    # Non-owner (Muse) must be blocked
    muse_item = {
        "id": "aw-muse", "source": "antigravity", "room": "lee", "session_id": "s1",
        "is_owner_direct": False, "answer_senders": ["muse"],
        "answer_to": ["@안티그래비티 [작업] EarthCity 고쳐줘"],
    }
    refused = bridge.run_agy_linked(
        str(fake_agy), muse_item, "SYS", "USER",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root],
        sessions_file=sessions_file,
        pending_file=pending_file,
        chat_workdir=tmp_path / "wd",
    )
    assert "로컬 작업 승인 대기" in refused
    assert (demo / "README.md").read_text(encoding="utf-8") == "# Demo\n" or "updated by agy" not in (demo / "README.md").read_text(encoding="utf-8")
    assert bridge.get_pending_work(bridge.pending_work_key(muse_item, "antigravity"), pending_file=pending_file)
    bridge.pop_pending_work(bridge.pending_work_key(muse_item, "antigravity"), pending_file=pending_file)
    log_file.unlink(missing_ok=True)

    # Owner direct -> creates ai-office/* branch, runs with --mode=auto --sandbox, offers PR publish
    owner_item = {
        "id": "aw987654", "source": "antigravity", "room": "lee", "session_id": "s1",
        "is_owner_direct": True, "answer_senders": ["web"],
        "answer_to": ["@안티그래비티 [작업] EarthCity README 고쳐줘"],
    }
    ok_out = bridge.run_agy_linked(
        str(fake_agy), owner_item, "SYS", "USER",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root],
        sessions_file=sessions_file,
        pending_file=pending_file,
        chat_workdir=tmp_path / "wd",
    )
    assert "📌 **작업 브랜치**: `ai-office/" in ok_out
    assert "README.md" in ok_out
    assert "🚀 **PR 올리기 대기**" in ok_out
    assert "agy --conversation" not in ok_out
    branch = subprocess.check_output(["git", "-C", str(demo), "rev-parse", "--abbrev-ref", "HEAD"], text=True).strip()
    assert branch.startswith("ai-office/")
    calls = [json.loads(line) for line in log_file.read_text(encoding="utf-8").splitlines()]
    assert "--mode=auto" in calls[0]["args"] and "--sandbox" in calls[0]["args"]
    assert calls[0]["cwd"] == str(demo.resolve())


def test_conversational_approval_flow_claude_and_agy(tmp_path):
    repos_root = tmp_path / "repos"
    demo = _make_git_repo(repos_root, "EarthCity")
    pending_file = tmp_path / "pending_work.json"

    # 1. Claude: natural code-change request (NO [작업] tag) -> read-only plan + approval banner, main untouched
    c_dir = tmp_path / "c"
    c_dir.mkdir(exist_ok=True)
    fake_claude, claude_log = _make_fake_claude(c_dir, mode="edit_file")
    c_sessions = tmp_path / "c_sessions.json"

    ask_item = {
        "id": "ap1", "source": "claude", "room": "lee", "session_id": "conv1",
        "is_owner_direct": True, "answer_senders": ["web"],
        "answer_to": ["@Claude EarthCity README 버그 고쳐줘"],
    }
    plan_reply = bridge.run_claude_linked(
        str(fake_claude), ask_item, "SYS", "ORIGINAL_USER_PROMPT",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root],
        sessions_file=c_sessions,
        pending_file=pending_file,
        chat_workdir=tmp_path / "c-wd",
    )
    assert "⚡ **로컬 작업 승인 대기**" in plan_reply
    assert "@Claude 승인" in plan_reply
    branch_before = subprocess.check_output(["git", "-C", str(demo), "rev-parse", "--abbrev-ref", "HEAD"], text=True).strip()
    assert branch_before == "main"

    # 2. Non-owner (Muse) trying to approve must be rejected and proposal kept
    muse_approve = {
        "id": "ap2", "source": "claude", "room": "lee", "session_id": "conv1",
        "is_owner_direct": False, "answer_senders": ["muse"],
        "answer_to": ["@Claude 승인"],
    }
    muse_out = bridge.run_claude_linked(
        str(fake_claude), muse_approve, "SYS", "MUSE_APPROVE",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root],
        sessions_file=c_sessions,
        pending_file=pending_file,
        chat_workdir=tmp_path / "c-wd",
    )
    assert "대표님이 직접 확인해 주셔야" in muse_out
    assert bridge.get_pending_work(bridge.pending_work_key(ask_item, "claude"), pending_file=pending_file) is not None

    # 3. Owner approves ("@Claude 승인") -> executes isolated branch work mode and offers PR publish!
    owner_approve = {
        "id": "ap3", "source": "claude", "room": "lee", "session_id": "conv1",
        "is_owner_direct": True, "answer_senders": ["web"],
        "answer_to": ["@Claude 승인"],
    }
    work_out = bridge.run_claude_linked(
        str(fake_claude), owner_approve, "SYS", "OWNER_APPROVE",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root],
        sessions_file=c_sessions,
        pending_file=pending_file,
        chat_workdir=tmp_path / "c-wd",
    )
    assert "📌 **작업 브랜치**: `ai-office/" in work_out
    assert "README.md" in work_out
    assert "🚀 **PR 올리기 대기**" in work_out
    pending_after_work = bridge.get_pending_work(bridge.pending_work_key(ask_item, "claude"), pending_file=pending_file)
    assert pending_after_work is not None and pending_after_work["kind"] == "publish"

    # 4. Antigravity: natural code-change request -> owner cancels cleanly
    agy_dir = tmp_path / "a"
    agy_dir.mkdir(exist_ok=True)
    fake_agy, _agy_log = _make_fake_agy(agy_dir, mode="normal")
    a_sessions = tmp_path / "a_sessions.json"
    agy_ask = {
        "id": "ap4", "source": "antigravity", "room": "lee", "session_id": "conv2",
        "is_owner_direct": True, "answer_senders": ["web"],
        "answer_to": ["@Antigravity EarthCity 코드 리팩토링해줘"],
    }
    agy_plan = bridge.run_agy_linked(
        str(fake_agy), agy_ask, "SYS", "AGY_REQ",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root],
        sessions_file=a_sessions,
        pending_file=pending_file,
        chat_workdir=tmp_path / "a-wd",
    )
    assert "⚡ **로컬 작업 승인 대기**" in agy_plan
    assert "@Antigravity 승인" in agy_plan

    agy_cancel = {
        "id": "ap5", "source": "antigravity", "room": "lee", "session_id": "conv2",
        "is_owner_direct": True, "answer_senders": ["web"],
        "answer_to": ["@Antigravity 취소"],
    }
    cancel_out = bridge.run_agy_linked(
        str(fake_agy), agy_cancel, "SYS", "CANCEL",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root],
        sessions_file=a_sessions,
        pending_file=pending_file,
        chat_workdir=tmp_path / "a-wd",
    )
    assert "취소했어요" in cancel_out
    assert bridge.get_pending_work(bridge.pending_work_key(agy_ask, "antigravity"), pending_file=pending_file) is None


def _make_fake_gh(tmp_path: Path) -> tuple[Path, Path]:
    log_file = tmp_path / "gh_calls.jsonl"
    script = tmp_path / "fake-gh"
    script.write_text(
        f"""#!{sys.executable}
import json, sys
from pathlib import Path

args = sys.argv[1:]
with Path({str(log_file)!r}).open("a", encoding="utf-8") as fh:
    fh.write(json.dumps(args, ensure_ascii=False) + "\\n")

if args[:2] == ["pr", "create"]:
    print("https://github.com/Jinchaejapchae/EarthCity/pull/99")
    sys.exit(0)
if args[:2] == ["pr", "merge"]:
    print("Merged pull request #99")
    sys.exit(0)
sys.exit(0)
""",
        encoding="utf-8",
    )
    script.chmod(script.stat().st_mode | stat.S_IEXEC)
    return script, log_file


def test_in_room_publish_and_merge_end_to_end_and_guards(monkeypatch, tmp_path):
    # Create bare remote + local repo with origin
    bare = tmp_path / "remote.git"
    subprocess.run(["git", "init", "--bare", "-b", "main", str(bare)], check=True, capture_output=True)
    repos_root = tmp_path / "repos"
    demo = _make_git_repo(repos_root, "EarthCity")
    subprocess.run(["git", "-C", str(demo), "remote", "add", "origin", str(bare)], check=True)
    subprocess.run(["git", "-C", str(demo), "push", "-u", "origin", "main"], check=True, capture_output=True)

    fake_claude, _ = _make_fake_claude(tmp_path, mode="edit_file")
    fake_gh, gh_log = _make_fake_gh(tmp_path)
    monkeypatch.setenv("AI_OFFICE_GH_BIN", str(fake_gh))

    sessions_file = tmp_path / "s.json"
    pending_file = tmp_path / "pending.json"

    # 1. Owner runs work -> edits README.md on ai-office/* -> pending becomes publish
    work_item = {
        "id": "pub1", "source": "claude", "room": "lee", "session_id": "s9",
        "is_owner_direct": True, "answer_senders": ["web"],
        "answer_to": ["@Claude [작업] EarthCity README 개선해줘"],
    }
    work_reply = bridge.run_claude_linked(
        str(fake_claude), work_item, "SYS", "USER",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root],
        sessions_file=sessions_file,
        pending_file=pending_file,
        chat_workdir=tmp_path / "wd",
    )
    assert "🚀 **PR 올리기 대기**" in work_reply
    branch = subprocess.check_output(["git", "-C", str(demo), "rev-parse", "--abbrev-ref", "HEAD"], text=True).strip()
    assert branch.startswith("ai-office/")

    # 2. Non-owner trying to publish must be hard blocked
    muse_pub = {
        "id": "pub2", "source": "claude", "room": "lee", "session_id": "s9",
        "is_owner_direct": False, "answer_senders": ["muse"],
        "answer_to": ["@Claude 올려"],
    }
    muse_refused = bridge.run_claude_linked(
        str(fake_claude), muse_pub, "SYS", "USER",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root],
        sessions_file=sessions_file,
        pending_file=pending_file,
        chat_workdir=tmp_path / "wd",
    )
    assert "대표님이 직접 승인해 주셔야" in muse_refused
    assert not gh_log.exists()

    # 3. Sensitive file guard blocks committing/pushing .env
    (demo / ".env").write_text("SECRET=123\n", encoding="utf-8")
    ok_sec, msg_sec, url_sec = bridge.publish_work_branch(demo, "EarthCity", branch, "test", gh_bin=str(fake_gh))
    assert not ok_sec and ".env" in msg_sec and url_sec is None
    (demo / ".env").unlink()

    # 4. Owner clicks "PR 올리기" ("@Claude 올려") -> commits, pushes to bare remote, opens PR, offers merge
    owner_pub = {
        "id": "pub3", "source": "claude", "room": "lee", "session_id": "s9",
        "is_owner_direct": True, "answer_senders": ["web"],
        "answer_to": ["@Claude 올려"],
    }
    pub_reply = bridge.run_claude_linked(
        str(fake_claude), owner_pub, "SYS", "USER",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root],
        sessions_file=sessions_file,
        pending_file=pending_file,
        chat_workdir=tmp_path / "wd",
    )
    assert "https://github.com/Jinchaejapchae/EarthCity/pull/99" in pub_reply
    assert "🔀 **PR 머지 대기**" in pub_reply
    remote_branches = subprocess.check_output(["git", "--git-dir", str(bare), "branch"], text=True)
    assert branch in remote_branches

    # 5. Non-owner trying to merge must be hard blocked
    muse_merge = {
        "id": "pub4", "source": "claude", "room": "lee", "session_id": "s9",
        "is_owner_direct": False, "answer_senders": ["muse"],
        "answer_to": ["@Claude 머지"],
    }
    merge_refused = bridge.run_claude_linked(
        str(fake_claude), muse_merge, "SYS", "USER",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root],
        sessions_file=sessions_file,
        pending_file=pending_file,
        chat_workdir=tmp_path / "wd",
    )
    assert "대표님이 직접 승인해 주셔야" in merge_refused

    # 6. Owner clicks "PR 머지" ("@Claude 머지") -> merges PR and checks out main cleanly
    owner_merge = {
        "id": "pub5", "source": "claude", "room": "lee", "session_id": "s9",
        "is_owner_direct": True, "answer_senders": ["web"],
        "answer_to": ["@Claude 머지"],
    }
    merge_reply = bridge.run_claude_linked(
        str(fake_claude), owner_merge, "SYS", "USER",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root],
        sessions_file=sessions_file,
        pending_file=pending_file,
        chat_workdir=tmp_path / "wd",
    )
    assert "✅ **PR 머지 완료**" in merge_reply
    final_branch = subprocess.check_output(["git", "-C", str(demo), "rev-parse", "--abbrev-ref", "HEAD"], text=True).strip()
    assert final_branch == "main"
    gh_calls = [json.loads(l) for l in gh_log.read_text(encoding="utf-8").splitlines()]
    assert gh_calls[0][:2] == ["pr", "create"]
    assert gh_calls[1][:2] == ["pr", "merge"]
    assert bridge.get_pending_work(bridge.pending_work_key(work_item, "claude"), pending_file=pending_file) is None





def test_run_claude_linked_attaches_session_attachments_dir(tmp_path, monkeypatch):
    sess_dir = tmp_path / "sess_atts"
    sess_dir.mkdir()
    (sess_dir / "a1_photo.jpg").write_bytes(b"JPG")
    captured = []

    def fake_exec(cmd, prompt, workdir, timeout):
        captured.append(cmd)
        return 0, json.dumps({"result": "사진을 직접 확인했습니다", "session_id": "cs1"}), ""

    monkeypatch.setattr(bridge, "_exec_claude_once", fake_exec)
    monkeypatch.setattr(bridge, "discover_repos", lambda roots=None: {})
    out = bridge.run_claude_linked(
        "/usr/bin/claude",
        {"id": "m1", "room": "lee", "session_id": "s1", "message": "@클로드 이 사진 봐줘", "session_attachments_dir": str(sess_dir)},
        "sys",
        "usr",
        clean_reply_fn=lambda x: x,
        sessions_file=tmp_path / "sess.json",
        pending_file=tmp_path / "pend.json",
        chat_workdir=tmp_path / "work",
    )
    assert out == "사진을 직접 확인했습니다"
    assert "--add-dir" in captured[0] and str(sess_dir) in captured[0]


def test_coding_shortcuts_trigger_work_mode():
    for msg in (
        "@클로드 /coding EarthCity 버그 고쳐줘",
        "@클로드 /코딩 EarthCity 버그 고쳐줘",
        "@안티그래비티 /code WatchList 시세 확인",
        "@클로드 [코딩] Aether 테스트 추가",
        "@안티그래비티 코딩모드: Claude-config 정리해줘",
    ):
        assert bridge.WORK_TRIGGER_RE.search(msg) is not None, msg


def test_guest_room_owner_cannot_touch_local_repos(tmp_path, monkeypatch):
    """A guest posts as `web` in their own room. That must not count as the Mac owner."""
    monkeypatch.delenv("AI_OFFICE_CODE_ROOMS", raising=False)
    repos_root = tmp_path / "repos"
    demo = _make_git_repo(repos_root, "EarthCity")
    fake_claude, log_file = _make_fake_claude(tmp_path, mode="edit_file")

    guest_work = {
        "id": "g-work", "source": "claude", "room": "friend", "session_id": "s1",
        "is_owner_direct": True, "answer_senders": ["web"],
        "answer_to": ["@클로드 [작업] EarthCity 파일 수정해줘"],
    }
    out = bridge.run_claude_linked(
        str(fake_claude), guest_work, "SYS", "USER",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root], sessions_file=tmp_path / "s.json",
        chat_workdir=tmp_path / "wd", pending_file=tmp_path / "p.json",
    )
    assert "대표님이 직접 지시하실 때만" in out
    assert not log_file.exists()
    branch = subprocess.check_output(["git", "-C", str(demo), "rev-parse", "--abbrev-ref", "HEAD"], text=True).strip()
    assert branch == "main"

    (tmp_path / "r").mkdir()
    fake_read, read_log = _make_fake_claude(tmp_path / "r", mode="normal")
    guest_read = {
        "id": "g-read", "source": "claude", "room": "friend", "session_id": "s1",
        "is_owner_direct": True, "answer_senders": ["web"],
        "answer_to": ["@클로드 EarthCity 코드 보여줘"],
    }
    bridge.run_claude_linked(
        str(fake_read), guest_read, "SYS", "USER",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root], sessions_file=tmp_path / "s2.json",
        chat_workdir=tmp_path / "wd2",
    )
    calls = [json.loads(line) for line in read_log.read_text(encoding="utf-8").splitlines()]
    assert all(str(demo.resolve()) not in c["args"] for c in calls)


def test_code_rooms_can_be_extended_by_env(monkeypatch):
    monkeypatch.setenv("AI_OFFICE_CODE_ROOMS", "lee, wife")
    assert bridge.is_owner_direct_item({"room": "wife", "is_owner_direct": True})
    assert not bridge.is_owner_direct_item({"room": "friend", "is_owner_direct": True})
    monkeypatch.delenv("AI_OFFICE_CODE_ROOMS")
    assert bridge.is_owner_direct_item({"is_owner_direct": True})
    assert bridge.is_owner_direct_item({"room": "lee", "answer_senders": ["web"]})
    assert not bridge.is_owner_direct_item({"room": "wife", "is_owner_direct": True})


def _client_short_control_pattern(client: str) -> re.Pattern:
    root = Path(__file__).resolve().parent.parent
    if client == "web":
        # 웹앱은 다른 저장소(ai-office-web)다. 옆 폴더에 받아 둔 것이 있을 때만 본다.
        # PR의 자동 시험은 AI_OFFICE_WEB_DIR로 정해 주므로, 파일이 없으면 건너뛰지 않고 실패한다.
        given = os.environ.get("AI_OFFICE_WEB_DIR")
        app_js = Path(given or root.parent / "ai-office-web") / "app.js"
        if not given and not app_js.is_file():
            pytest.skip("ai-office-web 폴더가 옆에 없음")
        # 화면 코드는 app.js 하나이거나 js/ 폴더에 나뉘어 있다
        code = "\n".join(p.read_text(encoding="utf-8") for p in [app_js, *sorted(app_js.parent.glob("js/*.js"))])
        src = re.search(r"const CODING_SHORT_CONTROL_RE = /(.+)/i;", code).group(1)
    else:
        swift = "\n".join(p.read_text(encoding="utf-8") for p in (root / "mac-app" / "Sources").glob("*.swift"))
        src = re.search(r'pattern: #"(\^\(\?:\(\?:@\\S\+\\s\+\)\*.+?)"#', swift).group(1)
    return re.compile(src, re.IGNORECASE)


@pytest.mark.parametrize("client", ["web", "mac"])
def test_coding_toggle_never_wraps_a_reply_the_bridge_understands(client):
    """With Coding ON the apps add `[작업] repo` to messages. A reply like `올리고 머지해`
    must reach the bridge as is, or it starts a new task instead of answering the pending one."""
    replies = [
        "승인", "승인해줘", "진행해", "바로 실행", "해줘", "고쳐줘", "수정해줘", "proceed", "y", "run",
        "취소", "아니", "아니요", "그만", "하지 마", "안 할게", "abort", "n",
        "올려", "푸시해", "pr 올려줘", "PR 만들어줘", "push",
        "올리고 머지해", "푸시하고 머지해줘", "pr 올리고 머지해", "push and merge",
        "머지", "PR 머지해줘", "병합해", "merge",
        "유지", "로컬 유지", "나중에", "닫기", "그냥 둬", "놔둬", "keep", "later",
        "허용해줘", "그렇게 해", "중지",
    ]
    bridge_res = [bridge.APPROVAL_REPLY_RE, bridge.CANCEL_REPLY_RE, bridge.PUBLISH_REPLY_RE,
                  bridge.PUBLISH_AND_MERGE_REPLY_RE, bridge.MERGE_REPLY_RE, bridge.KEEP_LOCAL_REPLY_RE]
    pat = _client_short_control_pattern(client)
    for r in replies:
        assert pat.match(r), r
        assert pat.match(f"@Claude {r}"), r
    assert not pat.match("EarthCity 버그 고쳐줘")
    # Every bridge reply word in the list is a real bridge reply (keeps the list honest).
    runner_words = {"허용해줘", "그렇게 해", "중지"}
    for r in replies:
        if r not in runner_words:
            assert any(p.match(r) for p in bridge_res), r


def test_new_project_name_validation_blocks_traversal_and_reserved():
    for bad in ("", "../pwn", "a/b", "a\\b", ".ssh", ".env", "vault", "node_modules", "-bad", "한글앱", "a b"):
        ok, _msg = bridge.validate_new_project_name(bad)
        assert not ok, f"should reject {bad!r}"
    for good in ("my-memo-app", "Demo_App2", "v1.2-tool"):
        ok, clean = bridge.validate_new_project_name(f"  {good}  ")
        assert ok and clean == good


def test_muse_coding_division_new_project_plan_and_owner_approval(tmp_path: Path):
    repos_root = tmp_path / "repos"
    repos_root.mkdir()
    pending_file = tmp_path / "pending.json"
    c_sessions = tmp_path / "c_sess.json"
    a_sessions = tmp_path / "a_sess.json"

    c_dir = tmp_path / "c_bin"
    a_dir = tmp_path / "a_bin"
    c_dir.mkdir()
    a_dir.mkdir()
    fake_claude, _ = _make_fake_claude(c_dir, mode="edit_file")
    fake_agy, _ = _make_fake_agy(a_dir, mode="edit_file")

    muse_to_claude = {
        "id": "div1", "source": "claude", "room": "default", "session_id": "s-div",
        "is_owner_direct": False, "answer_senders": ["muse"],
        "answer_to": ["@Claude [코딩분업] [새프로젝트:memo-app] 백엔드 API와 데이터 모델 담당해줘"],
    }
    muse_to_agy = {
        "id": "div2", "source": "antigravity", "room": "default", "session_id": "s-div",
        "is_owner_direct": False, "answer_senders": ["muse"],
        "answer_to": ["@Antigravity [코딩분업] [새프로젝트:memo-app] 프론트 UI와 스타일 담당해줘"],
    }

    c_plan = bridge.run_claude_linked(
        str(fake_claude), muse_to_claude, "SYS", "CLAUDE_PLAN_PROMPT",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root], sessions_file=c_sessions, pending_file=pending_file,
        chat_workdir=tmp_path / "c-wd",
    )
    a_plan = bridge.run_agy_linked(
        str(fake_agy), muse_to_agy, "SYS", "AGY_PLAN_PROMPT",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root], sessions_file=a_sessions, pending_file=pending_file,
        chat_workdir=tmp_path / "a-wd",
    )
    assert "⚡ **로컬 작업 승인 대기**" in c_plan and "새 프로젝트" in c_plan
    assert "⚡ **로컬 작업 승인 대기**" in a_plan and "새 프로젝트" in a_plan
    target_repo = repos_root / "memo-app"
    assert not target_repo.exists()

    muse_approve = {
        "id": "div3", "source": "claude", "room": "default", "session_id": "s-div",
        "is_owner_direct": False, "answer_senders": ["muse"],
        "answer_to": ["@전체 승인"],
    }
    blocked = bridge.run_claude_linked(
        str(fake_claude), muse_approve, "SYS", "NOPE",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root], sessions_file=c_sessions, pending_file=pending_file,
        chat_workdir=tmp_path / "c-wd",
    )
    assert "대표님이 직접 확인해 주셔야" in blocked
    assert not target_repo.exists()

    owner_approve_c = {
        "id": "div4c", "source": "claude", "room": "default", "session_id": "s-div",
        "is_owner_direct": True, "answer_senders": ["web"],
        "answer_to": ["@전체 승인"],
    }
    owner_approve_a = {
        "id": "div4a", "source": "antigravity", "room": "default", "session_id": "s-div",
        "is_owner_direct": True, "answer_senders": ["web"],
        "answer_to": ["@전체 승인"],
    }
    c_work = bridge.run_claude_linked(
        str(fake_claude), owner_approve_c, "SYS", "OK",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root], sessions_file=c_sessions, pending_file=pending_file,
        chat_workdir=tmp_path / "c-wd",
    )
    assert "🆕 새 로컬 프로젝트 생성" in c_work
    assert (target_repo / ".git").is_dir()
    branch_after_c = subprocess.check_output(
        ["git", "-C", str(target_repo), "rev-parse", "--abbrev-ref", "HEAD"], text=True
    ).strip()
    assert branch_after_c.startswith("ai-office/")

    a_work = bridge.run_agy_linked(
        str(fake_agy), owner_approve_a, "SYS", "OK",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root], sessions_file=a_sessions, pending_file=pending_file,
        chat_workdir=tmp_path / "a-wd",
    )
    assert "🚀 **PR 올리기 대기**" in a_work
    branch_after_a = subprocess.check_output(
        ["git", "-C", str(target_repo), "rev-parse", "--abbrev-ref", "HEAD"], text=True
    ).strip()
    assert branch_after_a == branch_after_c

    ok_pub, msg_pub, url_pub = bridge.publish_work_branch(target_repo, "memo-app", branch_after_a, "초기 구현")
    assert ok_pub is True
    assert url_pub is None
    assert "origin" in msg_pub and "커밋했습니다" in msg_pub


def test_direct_work_new_project_and_guest_room_block(tmp_path: Path):
    repos_root = tmp_path / "repos"
    repos_root.mkdir()
    c_dir = tmp_path / "c_bin"
    c_dir.mkdir()
    fake_claude, _ = _make_fake_claude(c_dir, mode="edit_file")
    pending_file = tmp_path / "p.json"

    occupied = repos_root / "occupied-dir"
    occupied.mkdir()
    (occupied / "important.txt").write_text("keep", encoding="utf-8")
    ok_occ, msg_occ = bridge.ensure_new_project_repo("occupied-dir", occupied)
    assert not ok_occ and "git 저장소가 아니어서" in msg_occ

    guest_plan = {
        "id": "gw1", "source": "claude", "room": "guest-room", "session_id": "s-g",
        "is_owner_direct": False, "answer_senders": ["muse"],
        "answer_to": ["@Claude [코딩분업] [새프로젝트:guest-app] 설계해줘"],
    }
    out_guest = bridge.run_claude_linked(
        str(fake_claude), guest_plan, "SYS", "GUEST_PLAN",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root], sessions_file=tmp_path / "gs.json",
        pending_file=pending_file, chat_workdir=tmp_path / "wd",
    )
    assert "로컬 작업 승인 대기" not in out_guest
    assert bridge.get_pending_work(bridge.pending_work_key(guest_plan, "claude"), pending_file=pending_file) is None
    assert not (repos_root / "guest-app").exists()

    item = {
        "id": "dir1", "source": "claude", "room": "default", "session_id": "s-dir",
        "is_owner_direct": True, "answer_senders": ["web"],
        "answer_to": ["@Claude [작업] [새프로젝트:fresh-tool] 기본 구조 만들어줘"],
    }
    out = bridge.run_claude_linked(
        str(fake_claude), item, "SYS", "MAKE_IT",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root],
        sessions_file=tmp_path / "s.json",
        pending_file=pending_file,
        chat_workdir=tmp_path / "wd",
    )
    assert "🆕 새 로컬 프로젝트 생성" in out
    assert (repos_root / "fresh-tool" / ".git").is_dir()


def test_muse_persona_includes_coding_division_protocol():
    muse = responder.PERSONAS["muse"]
    assert "[코딩분업]" in muse
    assert "@Claude" in muse and "@Antigravity" in muse
    assert "[새프로젝트:이름]" in muse
    assert "절대 `[작업]` 태그는 쓰지 마라" in muse


def test_work_timeout_gives_clear_reply_not_generic_failure(tmp_path):
    repos_root = tmp_path / "repos"
    demo = _make_git_repo(repos_root, "EarthCity")
    slow = tmp_path / "slow-claude"
    slow.write_text(f"#!{sys.executable}\nimport time\ntime.sleep(30)\n", encoding="utf-8")
    slow.chmod(slow.stat().st_mode | stat.S_IEXEC)
    owner_item = {
        "id": "w-slow", "source": "claude", "room": "lee", "session_id": "s1",
        "is_owner_direct": True, "answer_senders": ["web"],
        "answer_to": ["@클로드 [작업] EarthCity README 개선해줘"],
    }
    out = bridge.run_claude_linked(
        str(slow), owner_item, "SYS", "USER",
        clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root], sessions_file=tmp_path / "s.json",
        pending_file=tmp_path / "p.json", chat_workdir=tmp_path / "wd", work_timeout=2,
    )
    assert "끝나지 않아 멈췄어요" in out
    assert "ai-office/" in out
    assert demo.is_dir()


def test_work_timeout_default_is_longer_than_four_minutes():
    assert bridge.WORK_TIMEOUT_SEC >= 600
    assert bridge.cli_run.TASK_BUDGET_SEC > bridge.WORK_TIMEOUT_SEC


def test_approval_card_waits_until_owner_decides(tmp_path):
    pending_file = tmp_path / "p.json"
    bridge.save_pending_work("lee:s1:claude", {"kind": "work", "repo_name": "X"}, pending_file=pending_file)
    data = json.loads(pending_file.read_text(encoding="utf-8"))
    data["lee:s1:claude"]["created_ts"] -= 3 * 24 * 3600  # three days old
    pending_file.write_text(json.dumps(data), encoding="utf-8")
    assert bridge.get_pending_work("lee:s1:claude", pending_file=pending_file)


def test_card_button_with_nothing_pending_says_so(tmp_path):
    fake_claude, log_file = _make_fake_claude(tmp_path, mode="normal")
    item = {"id": "c1", "source": "claude", "room": "lee", "session_id": "s1",
            "is_owner_direct": True, "answer_senders": ["web"], "answer_to": ["@Claude 승인"]}
    out = bridge.run_claude_linked(
        str(fake_claude), item, "SYS", "USER",
        clean_reply_fn=responder._clean_reply, search_roots=[],
        sessions_file=tmp_path / "s.json", pending_file=tmp_path / "p.json",
        chat_workdir=tmp_path / "wd",
    )
    assert "승인을 기다리는 작업이 없어요" in out
    assert not log_file.exists()


def test_muse_handoff_without_tag_gets_tag_back_and_approval_starts_work(tmp_path, monkeypatch):
    """Muse rewrote `[코딩분업] demo-repo ...` without the tag, so Claude put up no card and the
    owner's approval started nothing. The responder now puts the owner's tag and repo back."""
    repos_root = tmp_path / "repos"
    repo = _make_git_repo(repos_root, "demo-repo")
    monkeypatch.setenv("AI_OFFICE_REPOS_DIR", str(repos_root))
    pending_file = tmp_path / "pending.json"
    sessions = tmp_path / "sess.json"
    fake_claude, _ = _make_fake_claude(tmp_path, mode="edit_file")

    untagged = "@Claude 로그인 흐름의 상태 관리 부분을 맡아 주세요."
    plain = {"id": "m0", "source": "claude", "room": "lee", "session_id": "s-m",
             "is_owner_direct": False, "answer_senders": ["muse"], "answer_to": [untagged]}
    out = bridge.run_claude_linked(
        str(fake_claude), plain, "SYS", "P", clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root], sessions_file=sessions, pending_file=pending_file,
        chat_workdir=tmp_path / "wd",
    )
    assert "로컬 작업 승인 대기" not in out  # the old failure: nothing for the button to start

    muse_item = {"id": "m1", "source": "muse", "room": "lee", "session_id": "s-m",
                 "is_owner_direct": True, "answer_senders": ["web"],
                 "answer_to": ["@뮤즈 [코딩분업] demo-repo 로그인 버그 고쳐줘"]}
    tagged = responder._carry_coding_division_tag(muse_item, untagged)
    assert tagged.startswith("[코딩분업] demo-repo\n")
    assert untagged in tagged

    handoff = {**plain, "id": "m2", "answer_to": [tagged]}
    plan = bridge.run_claude_linked(
        str(fake_claude), handoff, "SYS", "P", clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root], sessions_file=sessions, pending_file=pending_file,
        chat_workdir=tmp_path / "wd",
    )
    assert "로컬 작업 승인 대기" in plan

    approve = {"id": "m3", "source": "claude", "room": "lee", "session_id": "s-m",
               "is_owner_direct": True, "answer_senders": ["web"], "answer_to": ["@Claude 승인"]}
    work = bridge.run_claude_linked(
        str(fake_claude), approve, "SYS", "OK", clean_reply_fn=responder._clean_reply,
        search_roots=[repos_root], sessions_file=sessions, pending_file=pending_file,
        chat_workdir=tmp_path / "wd",
    )
    assert "작업 브랜치" in work
    branch = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "--abbrev-ref", "HEAD"], text=True).strip()
    assert branch.startswith("ai-office/")


def test_muse_tag_carry_leaves_other_replies_alone(tmp_path, monkeypatch):
    repos_root = tmp_path / "repos"
    _make_git_repo(repos_root, "demo-repo")
    monkeypatch.setenv("AI_OFFICE_REPOS_DIR", str(repos_root))
    owner = {"id": "x", "source": "muse", "room": "lee", "session_id": "s",
             "is_owner_direct": True, "answer_senders": ["web"],
             "answer_to": ["@뮤즈 [코딩분업] demo-repo 고쳐줘"]}
    # Already tagged with repo: unchanged.
    done = "[코딩분업] demo-repo\n@Claude 백엔드 맡아줘"
    assert responder._carry_coding_division_tag(owner, done) == done
    # No hand-off to a coding assistant: unchanged.
    assert responder._carry_coding_division_tag(owner, "네, 알겠어요.") == "네, 알겠어요."
    assert responder._carry_coding_division_tag(owner, "__PASS__") == "__PASS__"
    # The owner did not ask for coding division: unchanged.
    chat = {**owner, "answer_to": ["@뮤즈 demo-repo 어때?"]}
    assert responder._carry_coding_division_tag(chat, "@Claude 봐줘") == "@Claude 봐줘"
    # Another assistant's words are not the owner's request.
    relayed = {**owner, "is_owner_direct": False, "answer_senders": ["gemini"]}
    assert responder._carry_coding_division_tag(relayed, "@Claude 봐줘") == "@Claude 봐줘"
    # A guest room never gets the tag.
    guest = {**owner, "room": "guest"}
    assert responder._carry_coding_division_tag(guest, "@Claude 봐줘") == "@Claude 봐줘"
    # New project tag is carried as is.
    newp = {**owner, "answer_to": ["@뮤즈 [코딩분업] [새프로젝트:memo-app] 만들어줘"]}
    assert responder._carry_coding_division_tag(newp, "@Claude 백엔드") == "[코딩분업] [새프로젝트:memo-app]\n@Claude 백엔드"


def test_typed_approval_with_nothing_pending_explains_why(tmp_path):
    fake_claude, log_file = _make_fake_claude(tmp_path, mode="normal")
    item = {"id": "c2", "source": "claude", "room": "lee", "session_id": "s1",
            "is_owner_direct": True, "answer_senders": ["web"], "answer_to": ["@전체 승인해줘"]}
    out = bridge.run_claude_linked(
        str(fake_claude), item, "SYS", "USER",
        clean_reply_fn=responder._clean_reply, search_roots=[],
        sessions_file=tmp_path / "s.json", pending_file=tmp_path / "p.json",
        chat_workdir=tmp_path / "wd",
    )
    assert "[코딩분업]" in out and "저장소 이름" in out
    assert not log_file.exists()


def test_repo_work_lock_holds_across_separate_module_loads(tmp_path):
    """The responder used to load the bridge afresh per call, so each call had its own lock."""
    import threading
    import time

    other = _load("test_claude_bridge_mod_second", "claude_bridge.py")
    repo = tmp_path / "r"
    repo.mkdir()
    lock_dir = tmp_path / "locks"
    order: list[str] = []
    entered = threading.Event()

    def first():
        with bridge._get_repo_work_lock(repo, lock_dir=lock_dir):
            order.append("a-in")
            entered.set()
            time.sleep(0.3)
            order.append("a-out")

    t = threading.Thread(target=first)
    t.start()
    entered.wait(5)
    with other._get_repo_work_lock(repo, lock_dir=lock_dir):
        order.append("b-in")
    t.join()
    if bridge.fcntl is not None:
        assert order == ["a-in", "a-out", "b-in"]


def test_responder_reuses_one_bridge_module():
    assert responder._load_claude_bridge() is responder._load_claude_bridge()


def test_coding_request_for_repo_not_on_this_computer_says_so(tmp_path):
    repos_root = tmp_path / "repos"
    _make_git_repo(repos_root, "claude-config")
    (tmp_path / "c").mkdir()
    (tmp_path / "a").mkdir()
    fake_claude, _ = _make_fake_claude(tmp_path / "c", mode="normal")
    fake_agy, _ = _make_fake_agy(tmp_path / "a", mode="normal")
    text = "[코딩분업] ai-office\n@Claude @Antigravity 승인 흐름 봐줘"
    for runner, fake, source in (
        (bridge.run_claude_linked, fake_claude, "claude"),
        (bridge.run_agy_linked, fake_agy, "antigravity"),
    ):
        item = {"id": f"x-{source}", "source": source, "room": "lee", "session_id": "s",
                "is_owner_direct": False, "answer_senders": ["muse"], "answer_to": [text]}
        out = runner(
            str(fake), item, "SYS", "P", clean_reply_fn=responder._clean_reply,
            search_roots=[repos_root], sessions_file=tmp_path / f"{source}.json",
            pending_file=tmp_path / "p.json", chat_workdir=tmp_path / f"wd-{source}",
        )
        assert "저장소를 이 컴퓨터에서 찾지 못했어요" in out
        assert "`claude-config`" in out
        assert "로컬 작업 승인 대기" not in out
    # Plain chat gets no warning.
    assert bridge.missing_repo_note("오늘 날씨 어때", {}, allow_code_room=True) == ""
    # A guest room never hears about the owner's repos.
    assert bridge.missing_repo_note(text, {"claude-config": repos_root}, allow_code_room=False) == ""
