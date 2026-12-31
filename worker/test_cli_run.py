"""중지 버튼, 전체 시간 제한, 긴 대화 새로 시작, 맥 앱 교체 스크립트."""

import json
import os
import shutil
import subprocess
import sys
import threading
import time
from pathlib import Path

import pytest

import claude_bridge as bridge
import cli_run
import poller


def _alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True).stdout[:1] not in ("", "Z")


def _wait(check, sec=8):
    end = time.monotonic() + sec
    while time.monotonic() < end:
        if check():
            return True
        time.sleep(0.05)
    return False


def test_run_matches_subprocess_run(tmp_path):
    big = "가" * 300_000
    r = cli_run.run(["cat"], input=big, timeout=10, cwd=str(tmp_path))
    assert (r.returncode, r.stdout) == (0, big)
    # 1초 넘게 걸리고 입력을 늦게 읽는 CLI (실제 비서 CLI처럼)
    r = cli_run.run(["sh", "-c", "sleep 1.5; cat; sleep 1"], input=big, timeout=10)
    assert (r.returncode, r.stdout) == (0, big)
    assert cli_run.run(["sh", "-c", "read x || echo 입력 없음"], timeout=5).stdout == "입력 없음\n"
    assert cli_run.run(["sh", "-c", "echo e >&2; exit 3"], timeout=10).returncode == 3
    with pytest.raises(FileNotFoundError):
        cli_run.run(["/no/such/cli"], timeout=1)


def test_timeout_kills_the_children_too(tmp_path):
    pid_file = tmp_path / "pid"
    with pytest.raises(subprocess.TimeoutExpired):
        cli_run.run(["sh", "-c", f"sleep 60 & echo $! > {pid_file}; wait"], timeout=1)
    assert _wait(lambda: not _alive(int(pid_file.read_text())))


def test_programs_left_behind_are_stopped_too(tmp_path):
    pid_file = tmp_path / "pid"
    r = cli_run.run(["sh", "-c", f"trap '' TERM; sleep 60 & echo $! > {pid_file}; echo 답"], timeout=10)
    assert r.stdout == "답\n"
    assert _wait(lambda: not _alive(int(pid_file.read_text())))


def test_stopping_the_poller_stops_its_cli(tmp_path):
    pid_file = tmp_path / "pid"
    code = ("import cli_run, threading; cli_run.exit_on_sigterm(); "
            f"t = threading.Thread(target=lambda: cli_run.run(['sh', '-c', 'echo $$ > {pid_file}; exec sleep 60'], timeout=60)); "
            "t.start(); t.join()")
    proc = subprocess.Popen([sys.executable, "-c", code], cwd=Path(cli_run.__file__).parent)
    assert _wait(lambda: pid_file.exists() and pid_file.read_text().strip())
    proc.terminate()
    assert proc.wait(timeout=5) == 0
    assert _wait(lambda: not _alive(int(pid_file.read_text())))


def test_chat_budget_is_shared_but_tasks_keep_their_own_limit(monkeypatch):
    clock = [1000.0]
    monkeypatch.setattr(cli_run.time, "monotonic", lambda: clock[0])
    with cli_run.job(lambda: False) as job:
        clock[0] += 500  # 차례를 기다린 시간은 세지 않는다
        assert job.remaining(120) == 120
        clock[0] += 120
        assert job.remaining(120) == 60  # 다음 비서는 남은 시간만
        assert job.remaining(240) == 240  # 코드 작업은 대화 제한을 받지 않는다
        clock[0] += 60
        with pytest.raises(subprocess.TimeoutExpired):
            cli_run.run(["true"], timeout=120)


@pytest.mark.parametrize("sigterm", ["", "trap '' TERM; "])
def test_stop_button_kills_the_program_and_sends_no_reply(monkeypatch, tmp_path, sigterm):
    monkeypatch.setattr(cli_run, "CANCEL_CHECK_SEC", 0.1)
    monkeypatch.setattr(cli_run, "KILL_GRACE_SEC", 0.5)
    pid_file = tmp_path / "pid"
    item = {"id": "a1", "source": "claude", "message": "긴 작업", "target": "claude"}
    pending, posts = [item], []

    def relay(method, url, key, payload=None, **_kw):
        if method == "POST":
            posts.append(url)
            return {"ok": True}
        return {"has_pending": True, "count": 1} if "signal" in url else {"items": list(pending)}

    monkeypatch.setattr(poller, "_request_json", relay)
    threading.Thread(target=lambda: _wait(pid_file.exists) and pending.clear(), daemon=True).start()
    started = time.monotonic()
    res = poller.process_once("http://r", "claude", "k", state_file=tmp_path / "s.json",
                              handler_cmd=f"{sigterm}echo $$ > {pid_file}; sleep 60; echo 답")
    assert time.monotonic() - started < 15
    assert res["items"] == [{"id": "a1", "action": "cancelled"}] and posts == []
    assert _wait(lambda: not _alive(int(pid_file.read_text())))


def test_stop_does_not_fall_through_to_the_next_assistant(monkeypatch):
    responder = poller._get_builtin_responder()
    called = []

    def cancelled(_prompt):
        raise cli_run.Cancelled

    monkeypatch.setattr(responder, "_call_agy", cancelled)
    monkeypatch.setattr(responder, "_call_claude", lambda _p: called.append(1) or "답")
    with pytest.raises(cli_run.Cancelled):
        responder.generate_reply({"source": "antigravity", "message": "안녕"}, order=["agy", "claude"])
    assert called == []


@pytest.mark.parametrize("stop", [True, False])
def test_output_cut_inside_a_korean_letter_keeps_the_real_reason(monkeypatch, stop):
    monkeypatch.setattr(cli_run, "CANCEL_CHECK_SEC", 0.1)
    with pytest.raises(cli_run.Cancelled if stop else subprocess.TimeoutExpired):
        with cli_run.job(lambda: stop):
            cli_run.run(["sh", "-c", r"printf '\352\260'; sleep 30"], timeout=2)


def test_slow_relay_check_does_not_delay_or_lose_the_answer(monkeypatch):
    monkeypatch.setattr(cli_run, "CANCEL_CHECK_SEC", 0.1)
    started = time.monotonic()
    with cli_run.job(lambda: time.sleep(6) or False):
        assert cli_run.run(["sh", "-c", "sleep 1; echo 답"], timeout=3).stdout == "답\n"
        with pytest.raises(subprocess.TimeoutExpired):
            cli_run.run(["sleep", "30"], timeout=1)
    assert time.monotonic() - started < 5


def test_stop_while_waiting_for_a_slot(monkeypatch):
    monkeypatch.setattr(cli_run, "CANCEL_CHECK_SEC", 0.1)
    sem = threading.Semaphore(0)
    with pytest.raises(cli_run.Cancelled):
        with cli_run.job(lambda: True), cli_run.slot(sem):
            raise AssertionError("시작하면 안 된다")
    assert not sem.acquire(blocking=False)


def test_unreachable_relay_does_not_stop_the_answer(monkeypatch):
    monkeypatch.setattr(cli_run, "CANCEL_CHECK_SEC", 0.1)

    def broken():
        raise RuntimeError("HTTP 502")

    with cli_run.job(broken):
        assert cli_run.run(["sh", "-c", "sleep 0.5; echo ok"], timeout=5).stdout == "ok\n"


# ---- 긴 대화 ----

def _fake_cli(tmp_path, tokens, kind):
    """받은 인자와 질문을 기록하고, 정해진 길이의 대화라고 답하는 CLI."""
    log = tmp_path / f"{kind}.log"
    cli = tmp_path / kind
    key = "session_id" if kind == "claude" else "conversation_id"
    text = "result" if kind == "claude" else "response"
    cli.write_text(f"""#!{sys.executable}
import json, sys
args = sys.argv[1:]
prompt = sys.stdin.read() if {kind == 'claude'!r} else args[args.index("-p") + 1]
flag = "--resume" if {kind == 'claude'!r} else "--conversation"
sid = args[args.index(flag) + 1] if flag in args else None
open({str(log)!r}, "a").write(json.dumps({{"sid": sid, "prompt": prompt}}) + "\\n")
summary = "이 대화를 새 대화로" in prompt
print(json.dumps({{{text!r}: "요약: 회의는 금요일" if summary else "답", {key!r}: sid or "new-%d" % len(open({str(log)!r}).readlines()),
                  "num_turns": 1, "usage": {{"input_tokens": 2, "cache_read_input_tokens": {tokens}}}}}))
""", encoding="utf-8")
    cli.chmod(0o755)
    return cli, lambda: [json.loads(line) for line in log.read_text().splitlines()]


def _talk(kind, cli, tmp_path, n):
    run = bridge.run_claude_linked if kind == "claude" else bridge.run_agy_linked
    for _ in range(n):
        assert run(str(cli), {"id": "x", "room": "lee", "message": "안녕"}, "규칙", "안녕",
                   clean_reply_fn=lambda t: t, search_roots=[], sessions_file=tmp_path / "s.json",
                   pending_file=tmp_path / "p.json", chat_workdir=tmp_path / "w") == "답"


@pytest.mark.parametrize("kind", ["claude", "agy"])
def test_long_conversation_restarts_with_a_summary(tmp_path, kind):
    cli, calls = _fake_cli(tmp_path, 49_000, kind)
    _talk(kind, cli, tmp_path, 1)
    cli.write_text(cli.read_text().replace("49000", "98000"))
    _talk(kind, cli, tmp_path, 6)
    seen = calls()
    assert [c["sid"] for c in seen] == [None] + ["new-1"] * 5 + ["new-1", None]  # 6번 답한 뒤 요약, 새 대화
    assert "요약: 회의는 금요일" in seen[-1]["prompt"] and seen[-1]["prompt"].endswith("안녕")
    _talk(kind, cli, tmp_path, 1)
    assert calls()[-1]["sid"] == "new-8" and "회의는 금요일" not in calls()[-1]["prompt"]


def test_short_conversation_is_never_restarted(tmp_path):
    cli, calls = _fake_cli(tmp_path, 49_000, "claude")
    _talk("claude", cli, tmp_path, 9)
    assert [c["sid"] for c in calls()] == [None] + ["new-1"] * 8


def test_context_length_uses_the_last_call():
    out = json.dumps({"num_turns": 3, "usage": {"input_tokens": 9, "cache_read_input_tokens": 300_000, "iterations": [
        {"input_tokens": 1, "cache_read_input_tokens": 90}, {"input_tokens": 2, "cache_creation_input_tokens": 100}]}})
    assert bridge._context_tokens(out) == 102
    assert bridge._context_tokens("plain text") is None
    assert bridge._context_tokens("[]") is None
    assert not bridge._is_long_session({"claude_session_id": "예전 기록"})
    assert not bridge._is_long_session({"turns": 9, "context_tokens": 100_000, "base_tokens": 76_000})
    assert bridge._is_long_session({"turns": 9, "context_tokens": 120_000, "base_tokens": 76_000})


# ---- 맥 앱 교체 ----

UPDATER = Path(__file__).resolve().parent.parent / "mac-app" / "Sources" / "AppUpdater.swift"


def test_updater_checks_signature_before_touching_the_current_app():
    src = UPDATER.read_text(encoding="utf-8")
    # The rollback function above also quits the app (after checking the backup), so look inside the update itself.
    update = src[src.index("func performAppUpdate()"):]
    assert update.index('"--verify", "--deep", "--strict", extractedApp.path') < update.index("NSApp.terminate(nil)")
    assert 'newInfo?["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier' in src


@pytest.mark.skipif(sys.platform != "darwin" or not shutil.which("cc"), reason="맥 전용")
@pytest.mark.parametrize("new_app_runs,old_quits", [(True, True), (False, True), (False, False)])
def test_updater_keeps_the_old_app_when_the_new_one_does_not_stay_open(tmp_path, new_app_runs, old_quits):
    script = UPDATER.read_text(encoding="utf-8").split('let script = """', 1)[1].split('"""', 1)[0]
    target, new, work = tmp_path / "AI 비서실.app", tmp_path / "work" / "AI 비서실.app", tmp_path / "work"
    opened = tmp_path / "opened"
    for app, version, body in ((target, "old", "sleep(40);"), (new, "new", "sleep(40);" if new_app_runs else "")):
        exe = app / "Contents" / "MacOS" / "AIOffice"
        exe.parent.mkdir(parents=True)
        (tmp_path / "m.c").write_text("#include <unistd.h>\nint main(){%s return 1;}" % body)
        subprocess.run(["cc", str(tmp_path / "m.c"), "-o", str(exe)], check=True)
        (app / "version").write_text(version)
    stub = tmp_path / "open"  # 실제 앱 대신 실행 파일만 띄운다
    stub.write_text(f'#!/bin/sh\ncat "$1/version" >> "{opened}"\n"$1/Contents/MacOS/AIOffice" >/dev/null 2>&1 &\n')
    stub.chmod(0o755)
    for name, value in (("pid", "999999" if old_quits else str(os.getpid())), ("Self.shQuote(targetPath)", f"'{target}'"),
                        ("Self.shQuote(extractedApp.path)", f"'{new}'"),
                        ("Self.shQuote(backupPath)", f"'{target}.ota-backup'"), ("Self.shQuote(workRoot.path)", f"'{work}'")):
        script = script.replace(f"\\({name})", value)
    assert "\\(" not in script
    script = script.replace("/usr/bin/open", f"'{stub}'").replace("sleep 0.5", "sleep 0.05").replace("sleep 1;", "sleep 0.1;").replace("sleep 0.25", "sleep 0.01")
    try:
        assert subprocess.run(["/bin/sh", "-c", script], timeout=30).returncode == (0 if old_quits else 1)
        assert (target / "version").read_text() == ("new" if new_app_runs else "old")
        assert (opened.read_text() if opened.exists() else "") == (
            ("new" if new_app_runs else "newold") if old_quits else "")
        assert not work.exists() and not Path(f"{target}.ota-backup").exists()
    finally:
        subprocess.run(["pkill", "-f", str(tmp_path)], check=False)


def test_limit_message_and_reset_time():
    import datetime as dt
    msg = "Claude AI usage limit reached|1798700000"
    assert cli_run._limit_message(1, "", msg) == msg
    assert cli_run._limit_reset_at(msg).startswith("2026-12-31")
    now = dt.datetime(2026, 12, 31, 10, 0, tzinfo=dt.timezone.utc)
    at = cli_run._limit_reset_at("You've hit your limit · resets 3pm (Asia/Seoul)", now)
    assert at == "2026-12-31T15:00:00+09:00" or at.startswith("2027-01-01T15:00:00+09:00")
    assert cli_run._limit_message(0, "답변 중 You've hit your limit 이라는 말을 인용", "") is None
    assert cli_run._limit_message(0, '{"is_error": true, "result": "Claude AI usage limit reached"}', "")
    assert cli_run._limit_reset_at("no time here") is None


def test_run_notes_limit_per_cli(tmp_path):
    script = tmp_path / "claude"
    script.write_text("#!/bin/sh\necho \"Claude AI usage limit reached|1798700000\" >&2\nexit 1\n")
    script.chmod(0o755)
    ok = tmp_path / "agy"
    ok.write_text("#!/bin/sh\necho hi\n")
    ok.chmod(0o755)
    with cli_run.job(lambda: False) as j:
        cli_run.run([str(script)], timeout=10)
        cli_run.run([str(ok)], timeout=10)
    assert j.limits["claude"]["status"] == "quota_exceeded" and j.limits["claude"]["reset_at"]
    assert j.limits["agy"] == {"status": "ok", "reset_at": None}


def test_gemini_spending_cap_counts_as_limit():
    text = "TerminalQuotaError: Your project has exceeded its monthly spending cap. Please go to AI Studio"
    assert cli_run.LIMIT_RE.search(text)
