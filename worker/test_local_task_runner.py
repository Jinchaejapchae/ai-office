#!/usr/bin/env python3
"""Tests for local_task_runner.py, media-edit guard refinement, and attachment upload in poller.py."""

from __future__ import annotations

import importlib.util
from pathlib import Path

import pytest

SCRIPT_DIR = Path(__file__).resolve().parent


def _load(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, SCRIPT_DIR / filename)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


runner = _load("test_ltr_runner", "local_task_runner.py")
poller = _load("test_ltr_poller", "poller.py")


def test_media_edit_not_false_positive_in_sensitive_guard():
    # User's exact scenario: download video from link, delete a segment, edit & create new file
    msg = "https://example.com/v 링크 속 영상을 받아서 앞 5초 삭제하고 편집해서 새 파일 만들어줘"
    assert poller.is_sensitive_request(msg) is False
    assert runner.is_local_task_request(msg) is True

    # Real dangerous requests stay strictly guarded
    assert poller.is_sensitive_request("기존 데이터 삭제해") is True
    assert poller.is_sensitive_request("메일 전부 삭제해줘") is True
    assert poller.is_sensitive_request("결제 진행해줘") is True
    assert runner.is_local_task_request("결제해서 파일 만들어줘") is False
    assert runner.is_local_task_request("vault/ 노트 파일 만들어줘") is False


def test_local_task_off_approve_and_allow_flows(tmp_path):
    pending_file = tmp_path / "pending_local.json"
    work_root = tmp_path / "work"
    runs = []

    def fake_run(agent, bin_path, prompt, workdir, timeout):
        runs.append((agent, workdir, prompt))
        out_dir = workdir / "output"
        (out_dir / "edited_clip.mp4").write_bytes(b"FAKE_EDITED_MP4")
        # Secret-like filenames must NEVER be collected
        (out_dir / ".env").write_text("SECRET=1", encoding="utf-8")
        (out_dir / "api_key.txt").write_text("SECRET=2", encoding="utf-8")
        return 0, "영상 앞 5초를 자르고 edited_clip.mp4를 생성했습니다.", ""

    req_text = "https://example.com/clip 링크 영상 받아서 앞 5초 삭제하고 새 파일 만들어줘"

    # 1. Policy OFF -> does not auto-execute, shows exact requested permissions + 1-time approval card
    res_off = runner.maybe_handle_local_task(
        agent="antigravity",
        bin_path="/usr/bin/agy",
        item={"room": "guestroom", "session_id": "s1", "local_exec": "off", "answer_to": [req_text]},
        pending_file=pending_file,
        work_root=work_root,
        run_fn=fake_run,
    )
    assert res_off is not None
    assert "대화 전용(꺼짐)" in res_off[0]
    assert "1회 권한 허용" in res_off[0]
    assert "링크 파일/영상 다운로드" in res_off[0]
    assert "영상·오디오 편집" in res_off[0]
    assert "⚡ **로컬 작업 승인 대기**" in res_off[0]
    assert res_off[1] == []
    assert runs == []

    # 2. Policy APPROVE -> returns approval card, rejects Muse self-approval, executes on owner '권한 줄게'
    res_plan = runner.maybe_handle_local_task(
        agent="antigravity",
        bin_path="/usr/bin/agy",
        item={"room": "guestroom", "session_id": "s1", "local_exec": "approve", "answer_to": [req_text], "is_owner_direct": True},
        pending_file=pending_file,
        work_root=work_root,
        run_fn=fake_run,
    )
    assert res_plan is not None
    assert "⚡ **로컬 작업 승인 대기**" in res_plan[0]
    assert "요청하는 권한" in res_plan[0]
    assert "@Antigravity 승인" in res_plan[0]
    assert runs == []

    # Non-owner (Muse) cannot approve
    res_non_owner = runner.maybe_handle_local_task(
        agent="antigravity",
        bin_path="/usr/bin/agy",
        item={"room": "guestroom", "session_id": "s1", "local_exec": "approve", "answer_to": ["@Antigravity 승인"], "is_owner_direct": False, "answer_senders": ["muse"]},
        pending_file=pending_file,
        work_root=work_root,
        run_fn=fake_run,
    )
    assert res_non_owner is not None and "대신할 수 없어요" in res_non_owner[0]
    assert runs == []

    # Owner grants permission naturally ('권한 줄게') -> executes inside isolated workspace
    res_exec = runner.maybe_handle_local_task(
        agent="antigravity",
        bin_path="/usr/bin/agy",
        item={"room": "guestroom", "session_id": "s1", "local_exec": "approve", "answer_to": ["@Antigravity 권한 줄게"], "is_owner_direct": True, "answer_senders": ["web"]},
        pending_file=pending_file,
        work_root=work_root,
        run_fn=fake_run,
    )
    assert res_exec is not None
    text, files = res_exec
    assert "edited_clip.mp4" in text
    assert [f.name for f in files] == ["edited_clip.mp4"]
    assert len(runs) == 1

    # 3. Policy ALLOW -> executes immediately without asking for approval
    res_allow = runner.maybe_handle_local_task(
        agent="claude",
        bin_path="/usr/bin/claude",
        item={"room": "lee", "session_id": "s2", "local_exec": "allow", "answer_to": [req_text], "is_owner_direct": True},
        pending_file=pending_file,
        work_root=work_root,
        run_fn=fake_run,
    )
    assert res_allow is not None
    assert [f.name for f in res_allow[1]] == ["edited_clip.mp4"]
    assert len(runs) == 2


def test_poller_uploads_output_files_and_attaches_to_reply(monkeypatch, tmp_path):
    out_file = tmp_path / "result.mp4"
    out_file.write_bytes(b"MP4_BYTES")

    uploaded = []
    posted = []

    monkeypatch.setattr(poller, "check_signal", lambda u, s, k: {"has_pending": True, "count": 1})
    monkeypatch.setattr(
        poller,
        "fetch_pending",
        lambda u, s, k: [
            {
                "id": "it1",
                "source": "antigravity",
                "room": "guestroom",
                "local_exec": "allow",
                "message": "대표님 지시: @안티그래비티 링크 영상 받아서 편집해서 새 파일 만들어줘",
                "mentioned": ["antigravity"],
                "context": [],
            }
        ],
    )
    monkeypatch.setattr(poller, "run_handler_with_files", lambda cmd, item: ("완성했어요!", [out_file]))
    monkeypatch.setattr(poller, "waiting_cards", lambda item, source: [])
    monkeypatch.setattr(
        poller,
        "upload_attachment",
        lambda u, k, fp, room="": uploaded.append((fp.name, room)) or "att-999",
    )
    monkeypatch.setattr(
        poller,
        "post_reply",
        lambda u, k, iid, reply, attachments=None, waiting=None: posted.append((iid, reply, attachments, waiting)) or {"ok": True},
    )

    res = poller.process_once(
        "http://127.0.0.1:8000",
        "antigravity",
        "test-key",
        auto_pass=True,
        auto_guard_sensitive=True,
        handler_cmd=poller.IN_PROCESS_AUTO_REPLY,
        state_file=tmp_path / "replied.json",
    )
    assert res["items"] == [{"id": "it1", "action": "replied"}]
    assert uploaded == [("result.mp4", "guestroom")]
    assert posted == [("it1", "완성했어요!", ["att-999"], [])]


@pytest.mark.parametrize("flags, extra, shared", [(["--auto-room-keys"], {}, True), ([], {"wife": "k"}, True), ([], {}, False)])
def test_only_a_poller_for_several_rooms_is_a_shared_server(tmp_path, monkeypatch, flags, extra, shared):
    import os

    monkeypatch.setenv(runner.SHARED_SERVER_ENV, "")
    monkeypatch.setattr(poller, "load_api_key", lambda _p: "k")
    monkeypatch.setattr(poller, "sync_room_muse_keys", lambda *a: None)
    monkeypatch.setattr(poller, "load_extra_room_keys", lambda _d: extra)
    monkeypatch.setattr(poller, "process_sources", lambda *a, **k: {"claude": {}})
    assert poller.main(["--once", "--source", "claude", *flags]) == 0
    assert (os.environ[runner.SHARED_SERVER_ENV] == "1") is shared


def test_owner_rooms_match_the_chat_rule():
    import auto_responder

    for room in (*runner.OWNER_ROOMS, " Lee ", "guest", "lee2"):
        assert auto_responder._is_primary_room(room) == (room.strip().lower() in runner.OWNER_ROOMS)


# ── Guest tasks on the shared server run in task_sandbox ──


@pytest.fixture
def shared_server(monkeypatch):
    monkeypatch.setenv(runner.SHARED_SERVER_ENV, "1")
    monkeypatch.setattr(runner.task_sandbox, "available", lambda: True)
    ended = []
    monkeypatch.setattr(runner.task_sandbox, "finish", lambda w: ended.append(("finish", w.name)) or True)
    monkeypatch.setattr(runner.task_sandbox, "_sudo", lambda *a: None)
    monkeypatch.setattr(runner.task_sandbox, "remove", lambda w: ended.append(("remove", w.name)))
    return ended


def _guest_item(tmp_path, room="guest"):
    att = tmp_path / "att"
    att.mkdir(exist_ok=True)
    (att / "a.csv").write_text("x")
    if not (att / "link").is_symlink():
        (att / "link").symlink_to("/etc/passwd")
    return {"room": room, "session_id": "s", "local_exec": "allow", "answer_to": ["이 파일 pdf로 변환해줘"], "is_owner_direct": True, "session_attachments_dir": str(att)}


@pytest.mark.parametrize("agent", ["antigravity", "claude"])
def test_guest_task_gets_only_the_sandbox_tool(tmp_path, monkeypatch, shared_server, agent):
    import json

    seen = {}

    def fake_run(cmd, timeout, cwd, input=None):
        work = next(p for p in (tmp_path / "work" / "guest").iterdir() if p.is_dir() and p.name != "old-files")
        (work / "output" / "a.pdf").write_text("pdf")
        config = Path(cwd) / ".agents" / "mcp_config.json"
        seen.update(cmd=cmd, prompt=input or cmd[-1], work=work, cwd=cwd, files=sorted(p.name for p in (work / "input").iterdir()))
        seen["config"] = json.loads(config.read_text() if config.exists() else cmd[cmd.index("--mcp-config") + 1])
        return type("P", (), {"returncode": 0, "stdout": "끝", "stderr": ""})()

    monkeypatch.setattr(runner.cli_run, "run", fake_run)
    old = tmp_path / "work" / "guest" / "old-files"
    old.mkdir(parents=True)
    import os

    os.utime(old, (0, 0))
    text, files = runner.maybe_handle_local_task(agent=agent, bin_path="/fake", item=_guest_item(tmp_path), work_root=tmp_path / "work")
    assert text.startswith("끝") and [f.name for f in files] == ["a.pdf"]
    assert seen["files"] == ["a.csv"] and "/work/input" in seen["prompt"] and str(tmp_path) not in seen["prompt"]
    assert seen["config"]["mcpServers"]["task"]["args"][-2:] == [str(seen["work"]), seen["work"].name]
    assert seen["work"].parent.stat().st_mode & 0o777 == 0o700
    assert not Path(seen["cwd"]).exists() and not old.exists()
    assert shared_server == [("finish", seen["work"].name), ("remove", seen["work"].name)]
    assert files[0].parent != seen["work"] / "output" and files[0].read_text() == "pdf"
    cmd = seen["cmd"]
    if agent == "claude":
        assert cmd[cmd.index("--tools") + 1] == "WebSearch" and cmd[cmd.index("--permission-mode") + 1] == "dontAsk"
        assert cmd[cmd.index("--setting-sources") + 1] == "" and "--strict-mcp-config" in cmd
    else:
        perms = json.loads(cmd[cmd.index("--settings") + 1])["permissions"]
        assert perms["allow"] == ["mcp(task/run)"] and "--mode=auto" not in cmd
        assert {"command(*)", "write_file(*)", "read_url(*)"} <= set(perms["deny"]) and "mcp(*)" not in perms["deny"]


def test_guest_task_is_refused_where_isolation_is_missing(tmp_path, monkeypatch, shared_server):
    monkeypatch.setattr(runner.task_sandbox, "available", lambda: False)
    ran = []
    text, files = runner.maybe_handle_local_task(
        agent="claude", bin_path="/fake", item=_guest_item(tmp_path), work_root=tmp_path / "work", run_fn=lambda *a: ran.append(a)
    )
    assert "안전하게 실행할 수 없어요" in text and files == [] and ran == []


@pytest.mark.parametrize("room, shared", [("lee", "1"), ("guest", "")])
def test_owner_room_and_personal_poller_are_unchanged(tmp_path, monkeypatch, shared_server, room, shared):
    monkeypatch.setenv(runner.SHARED_SERVER_ENV, shared)
    used = []
    monkeypatch.setattr(runner, "_run_agent_in_workspace", lambda *a: used.append(a) or (0, "ok", ""))
    monkeypatch.setattr(runner, "_run_agent_isolated", lambda *a: pytest.fail("isolated"))
    assert runner.maybe_handle_local_task(agent="claude", bin_path="/fake", item=_guest_item(tmp_path, room), work_root=tmp_path / "work")
    assert len(used) == 1


def test_task_results_are_copied_without_following_links(tmp_path, monkeypatch):
    import os

    monkeypatch.setattr(runner.task_sandbox, "_sudo", lambda *a: None)

    box, work = runner.task_sandbox, tmp_path / "w"
    out = work / "output"
    (out / "sub").mkdir(parents=True)
    (tmp_path / "secret").mkdir()
    (tmp_path / "secret" / "notes.txt").write_text("secret")
    (out / "sub" / "ok.txt").write_text("ok")
    (out / "big.txt").write_text("x" * 50)
    (out / ".env").write_text("x")
    (out / "link.txt").symlink_to(tmp_path / "secret" / "notes.txt")
    (out / "dir").symlink_to(tmp_path / "secret")
    os.mkfifo(out / "pipe.txt")
    (out / "locked").mkdir()
    (out / "locked" / "x.txt").write_text("x")
    (out / "locked").chmod(0o400)
    try:
        got = box.take_files(work, tmp_path / "got", runner._may_deliver, 5, 10)
    finally:
        (out / "locked").chmod(0o700)
    assert [(p.name, p.read_text()) for p in got] == [("ok.txt", "ok")]
    out.rename(work / "old")
    out.symlink_to(tmp_path / "secret")
    assert box.take_files(work, tmp_path / "got2", runner._may_deliver, 5, 10) == []


def _fake_sandbox(monkeypatch, script):
    box = runner.task_sandbox
    monkeypatch.setattr(box, "command_args", lambda *a: ["/bin/bash", "-c", script])
    stopped = []
    monkeypatch.setattr(box, "stop", stopped.append)
    return box, stopped


def test_sandbox_output_is_bounded(tmp_path, monkeypatch):
    box, _ = _fake_sandbox(monkeypatch, "echo start; head -c 30000000 /dev/zero; echo end; exit 3")
    import tracemalloc

    tracemalloc.start()
    text = box.run_command(tmp_path, "u", "")
    peak = tracemalloc.get_traced_memory()[1]
    tracemalloc.stop()
    assert text.startswith("start") and text.endswith("end\n\n(exit code 3)") and "생략" in text
    assert len(text) < box.MAX_OUTPUT_BYTES + 200 and peak < 3_000_000


def test_sandbox_stops_a_task_that_fills_the_disk(tmp_path, monkeypatch):
    box, stopped = _fake_sandbox(monkeypatch, "echo hi")
    monkeypatch.setattr(box.shutil, "disk_usage", lambda _p: type("U", (), {"free": 1})())
    assert "실행하지 않음" in box.run_command(tmp_path, "u", "") and stopped == []
    box, stopped = _fake_sandbox(monkeypatch, "sleep 4")
    low = iter([False])
    monkeypatch.setattr(box, "_disk_is_low", lambda _p: next(low, True))
    assert "저장 공간이 부족" in box.run_command(tmp_path, "u", "") and len(stopped) >= 2


def test_a_failed_systemctl_does_not_count_as_nothing_running(monkeypatch):
    box = runner.task_sandbox
    monkeypatch.setattr(box.subprocess, "run", lambda *a, **k: type("P", (), {"returncode": 1, "stdout": b""})())
    assert box._systemctl("list-units") == "?"


def test_only_old_leftovers_of_isolated_tasks_are_dropped(tmp_path, monkeypatch):
    import os

    box, gone = runner.task_sandbox, []
    monkeypatch.setattr(box, "remove", lambda w: gone.append(w.name))
    for name in ("old.resolv.conf", "new.resolv.conf"):
        (tmp_path / name).touch()
    (tmp_path / "before-isolation").mkdir()
    for name in ("old.resolv.conf", "before-isolation"):
        os.utime(tmp_path / name, (0, 0))
    box.drop_leftovers(tmp_path, 1000)
    assert gone == ["old"]


def test_finish_waits_for_late_commands_and_refuses_new_ones(tmp_path, monkeypatch):
    box, _ = _fake_sandbox(monkeypatch, "echo no")
    work = tmp_path / "w"
    work.mkdir()
    listings = ["", "ai-office-task-w-2.service", "", ""]
    monkeypatch.setattr(box, "_systemctl", lambda *a: listings.pop(0) if listings else "")
    monkeypatch.setattr(box.time, "sleep", lambda _s: None)
    assert box.finish(work) is True and listings == []
    assert "이미 끝남" in box.run_command(work, "u", "ls")
    monkeypatch.setattr(box, "_systemctl", lambda *a: "?")
    assert box.finish(work) is False


def test_sandbox_tool_server_speaks_mcp(tmp_path, monkeypatch, capsys):
    import io
    import json

    box = runner.task_sandbox
    calls = []
    monkeypatch.setattr(box, "run_command", lambda *a: calls.append(a) or "out")
    msgs = [
        {"id": 1, "method": "initialize", "params": {"protocolVersion": "v"}}, {"method": "notifications/initialized"},
        {"id": 2, "method": "tools/list"}, {"id": 3, "method": "tools/call", "params": {"name": "run", "arguments": {"script": "ls"}}},
        {"id": 4, "method": "nope"},
    ]
    monkeypatch.setattr(box.sys, "stdin", io.StringIO("bad\n" + "\n".join(json.dumps(m) for m in msgs)))
    box.serve(tmp_path, "t1")
    out = [json.loads(line) for line in capsys.readouterr().out.splitlines()]
    assert [m["id"] for m in out] == [1, 2, 3, 4] and out[1]["result"]["tools"][0]["name"] == "run" and "error" in out[3]
    assert calls == [(tmp_path, "ai-office-task-t1-1", "ls")]


def test_sandbox_command_hides_home_and_internal_addresses(tmp_path):
    args = runner.task_sandbox.command_args(tmp_path, "u")
    for prop in ("DynamicUser=yes", "ProtectHome=yes", "NoNewPrivileges=yes", f"BindPaths={tmp_path}:/work"):
        assert args[args.index(prop) - 1] == "-p"
    assert "--expand-environment=no" in args and any(a.startswith("IPAddressDeny=127.0.0.0/8 ") and "169.254.0.0/16" in a for a in args)


def test_capability_questions_and_muse_info_relays_do_not_trigger_approval_loop(tmp_path):
    # Real messages from the YouTube infinite-loop bug screenshot must NOT trigger local approval banners
    assert runner.is_local_task_request("유튜브 관련 가져올 수 있는 에이전트 누구야?") is False
    assert runner.is_local_task_request("유튜브 영상 다운로드 가능해?") is False
    assert runner.is_local_task_request(
        "뮤즈(비서실장) 지시: 유튜브 영상 다운로드와 처리는 @안티그래비티 가 로컬 실행 권한(lee님 승인) 하에 담당하며, "
        "자막·요약은 제미나이, 정보 검색은 클로드가 맡아 협력합니다. 원하시는 영상 링크와 함께 파일 저장, 오디오 추출, 내용 요약 중 어떤 작업이 필요한지 말씀해 주세요."
    ) is False
    assert runner.is_local_task_request(
        "뮤즈(비서실장) 지시: 유튜브 영상 다운로드와 처리는 @안티그래비티가 로컬 실행 권한을 통해 전담하며, "
        "원활한 진행을 위해 권한 승인이 필요합니다. 승인을 원하시면 @안티그래비티 승인 또는 권한 줄게라고 말씀해 주세요."
    ) is False

    # When a real pending approval ALREADY exists, another non-owner ping must pass silently (no duplicate banner)
    pending_file = tmp_path / "pending.json"
    work_root = tmp_path / "work"
    req_url = "https://example.com/v 링크 영상 다운로드해서 편집해줘"
    first = runner.maybe_handle_local_task(
        agent="antigravity",
        bin_path="/usr/bin/agy",
        item={"room": "lee", "session_id": "s9", "local_exec": "approve", "answer_to": [req_url], "is_owner_direct": True},
        pending_file=pending_file,
        work_root=work_root,
    )
    assert first is not None and "⚡ **로컬 작업 승인 대기**" in first[0]

    # Non-owner (Muse) echoes the request again while waiting -> must return __PASS__
    second = runner.maybe_handle_local_task(
        agent="antigravity",
        bin_path="/usr/bin/agy",
        item={
            "room": "lee",
            "session_id": "s9",
            "local_exec": "approve",
            "answer_to": [f"뮤즈(비서실장) 지시: {req_url}"],
            "is_owner_direct": False,
            "answer_senders": ["muse"],
        },
        pending_file=pending_file,
        work_root=work_root,
    )
    assert second == ("__PASS__", [])


def test_local_task_auth_failure_falls_back_to_secondary_cli_and_reuses_workspace(tmp_path):
    work_root = tmp_path / "work"
    calls = []

    def fake_run(agent, bin_path, prompt, workdir, timeout):
        calls.append((agent, bin_path, workdir))
        if agent == "antigravity":
            return 1, "", "Authentication required.\nerror: authentication failed or timed out."
        out_file = workdir / "output" / "clip.mp4"
        out_file.write_bytes(b"FALLBACK_MP4")
        return 0, "유튜브 영상을 편집했습니다.", ""

    text, files = runner.maybe_handle_local_task(
        agent="antigravity",
        bin_path="/usr/bin/agy",
        fallback_agent="claude",
        fallback_bin_path="/usr/bin/claude",
        item={
            "room": "lee",
            "session_id": "s-auth",
            "local_exec": "allow",
            "answer_to": ["https://youtu.be/dQw4w9WgXcQ 영상 앞 5초 잘라서 파일로 만들어줘"],
            "is_owner_direct": True,
        },
        work_root=work_root,
        run_fn=fake_run,
    )
    assert len(calls) == 2
    assert calls[0][0] == "antigravity" and calls[1][0] == "claude"
    assert calls[0][2] == calls[1][2]  # same workspace preserved
    assert [f.name for f in files] == ["clip.mp4"]
    assert "`agy` 로그인이 만료되어 `claude`로 자동 전환" in text


def test_local_task_auth_failure_without_fallback_returns_clear_korean_relogin_guide(tmp_path):
    work_root = tmp_path / "work"

    def fake_run(agent, bin_path, prompt, workdir, timeout):
        return 1, "", "error: authentication failed or timed out."

    text, files = runner.maybe_handle_local_task(
        agent="antigravity",
        bin_path="/usr/bin/agy",
        item={
            "room": "lee",
            "session_id": "s-auth-2",
            "local_exec": "allow",
            "answer_to": ["https://youtu.be/dQw4w9WgXcQ 영상 받아줘"],
            "is_owner_direct": True,
        },
        work_root=work_root,
        run_fn=fake_run,
    )
    assert files == []
    assert "`agy` 로그인이 필요합니다" in text
    assert "다시 로그인" in text
    assert "authentication failed or timed out" not in text


def test_isolated_auth_failure_clears_closed_mark_before_fallback(tmp_path, monkeypatch, shared_server):
    monkeypatch.setattr(runner.task_sandbox, "available", lambda: True)
    monkeypatch.setattr(runner.task_sandbox, "take_files", lambda *a: [])
    monkeypatch.setattr(runner.task_sandbox, "remove", lambda *a: None)

    seen_closed = []

    def fake_run(agent, bin_path, prompt, workdir, timeout):
        closed = runner.task_sandbox._closed_mark(workdir)
        seen_closed.append((agent, closed.exists()))
        if agent == "antigravity":
            closed.touch()  # simulates task_sandbox.finish(workdir) on failed first attempt
            return 1, "", "error: authentication failed or timed out."
        return 0, "격리 작업 폴백 성공", ""

    text, files = runner.maybe_handle_local_task(
        agent="antigravity",
        bin_path="/usr/bin/agy",
        fallback_agent="claude",
        fallback_bin_path="/usr/bin/claude",
        item={
            "room": "guest-room",
            "session_id": "s-iso",
            "local_exec": "allow",
            "answer_to": ["https://youtu.be/dQw4w9WgXcQ 영상 잘라줘"],
            "is_owner_direct": True,
        },
        work_root=tmp_path / "work",
        run_fn=fake_run,
    )
    assert seen_closed == [("antigravity", False), ("claude", False)]
    assert "격리 작업 폴백 성공" in text
    assert "`agy` 로그인이 만료되어 `claude`로 자동 전환" in text
    assert files == []



