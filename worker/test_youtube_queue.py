"""YouTube downloads through the owner's Mac: the queue, the SSH door, and what reaches the room."""

from __future__ import annotations

import json
import subprocess
import sys
import threading
import time
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import local_task_runner as runner  # noqa: E402
import youtube_mac_worker as mac  # noqa: E402
import youtube_queue as queue  # noqa: E402

V = "jNQXAC9IVRw"


@pytest.fixture
def spool(tmp_path, monkeypatch):
    folder = tmp_path / "spool"
    folder.mkdir()
    monkeypatch.setattr(queue, "SPOOL", folder)
    return folder


def _ssh(spool, command, data=b""):
    env = {"AI_OFFICE_YOUTUBE_DIR": str(spool), "SSH_ORIGINAL_COMMAND": command, "PATH": "/usr/bin:/bin"}
    return subprocess.run([sys.executable, "-B", str(HERE / "youtube_queue.py"), "--ssh"], input=data, env=env, capture_output=True, timeout=20)


@pytest.mark.parametrize("text, ids", [
    (f"https://www.youtube.com/watch?v={V}&t=3s 받아줘", [V]),
    (f"https://youtu.be/{V}?si=abc 랑 https://m.youtube.com/shorts/{V}", [V]),
    (f"(https://youtube.com/live/{V})잘라줘", [V]),
    (f"https://youtu.be/{V}를 받아줘", [V]),
    (f"https://www.youtube.com/watch?v={V}를 받아줘", [V]),
    (f"https://www.youtube.com/watch?app=desktop&v={V}, 받아줘", [V]),
    (f"링크:https://youtu.be/{V} 받아줘", [V]),
    (f"이영상https://www.youtube.com/watch?v={V}를받아줘", [V]),
    (f"youtu.be/{V} 이랑 www.youtube.com/watch?v={V}. 받아줘", [V]),
    (f"https://youtu.be/{V}x https://x.com/youtu.be/{V} https://youtube.com/watch?x=v={V}", []),
    (f"https://evil.com/watch?v={V} https://youtube.com.evil.com/watch?v={V} https://evil@x.com/youtu.be/{V}", []),
    ("https://www.youtube.com/watch?v=--exec=rm%20-rf https://youtu.be/$(id) https://youtube.com/@channel", []),
    ("https://[bad", []),
])
def test_only_real_youtube_ids_are_found(text, ids):
    assert queue.find_videos(text) == ids


def test_a_video_goes_to_the_mac_and_back(spool, tmp_path):
    worker = subprocess.Popen(
        [sys.executable, "-B", str(HERE / "youtube_queue.py"), "--ssh"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        env={"AI_OFFICE_YOUTUBE_DIR": str(spool), "SSH_ORIGINAL_COMMAND": "work", "PATH": "/usr/bin:/bin"},
    )
    sent = {}

    def play_mac():
        job = json.loads(worker.stdout.readline())
        sent.update(job)
        assert _ssh(spool, f"put {job['id']} 5", b"video").returncode == 0

    try:
        assert queue.helper_state() == "none"
        worker.stdin.write(b"\n")
        worker.stdin.flush()
        while queue.helper_state() != "online":
            time.sleep(0.05)
        player = threading.Thread(target=play_mac)
        player.start()
        got = queue.fetch(V, tmp_path, timeout=15)
        player.join()
    finally:
        worker.stdin.close()
        assert worker.wait(timeout=5) == 0
    assert got.name == f"youtube-{V}.mp4" and got.read_bytes() == b"video"
    assert set(sent) == {"id", "video"} and sent["video"] == V  # nothing from the chat
    assert [p.name for p in spool.iterdir()] == ["seen"]


def test_the_mac_key_can_do_nothing_else(spool):
    job = "0123456789abcdef"
    for command in ("", "ls", "work; id", "put", f"put {job} 5", f"put ../../etc/x 5", f"put {job} 5 x", f"fail {job} failed", "bash -i"):
        assert _ssh(spool, command, b"video").returncode == 1, command
    (spool / f"{job}.taken").touch()
    assert _ssh(spool, f"put {job} {queue.MAX_FILE_BYTES + 1}", b"video").returncode == 1
    assert _ssh(spool, f"put {job} 50", b"short").returncode == 1
    assert _ssh(spool, f"fail {job} ../x").returncode == 1
    assert sorted(p.name for p in spool.iterdir()) == [f"{job}.taken"]
    assert _ssh(spool, f"fail {job} limits").returncode == 0


def test_offline_refused_and_cancelled(spool, tmp_path):
    with pytest.raises(queue.Unavailable, match="꺼져 있거나"):
        queue.fetch(V, tmp_path)
    (spool / "seen").touch()
    calls = []

    def fail_it():
        calls.append(1)
        for p in spool.glob("*.wait"):
            p.with_suffix(".fail").write_text("limits")

    with pytest.raises(queue.Unavailable, match="30분보다"):
        queue.fetch(V, tmp_path, check=fail_it, timeout=5)

    class Stop(BaseException):
        pass

    def stop():
        raise Stop

    with pytest.raises(Stop):
        queue.fetch(V, tmp_path, check=stop)
    assert [p.name for p in spool.iterdir()] == ["seen"]


def _job(spool, job_id, state="wait"):
    (spool / f"{job_id}.alive").touch()
    (spool / f"{job_id}.{state}").write_text(json.dumps({"id": job_id, "video": V}))


def _work_session(spool):
    return subprocess.Popen(
        [sys.executable, "-B", str(HERE / "youtube_queue.py"), "--ssh"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        env={"AI_OFFICE_YOUTUBE_DIR": str(spool), "SSH_ORIGINAL_COMMAND": "work", "PATH": "/usr/bin:/bin"},
    )


def test_one_job_at_a_time_a_limit_and_stop(spool, tmp_path):
    (spool / "seen").touch()
    lost = "f" * 16
    _job(spool, lost, "taken")  # the last connection dropped
    worker = _work_session(spool)
    try:
        worker.stdin.write(b"\n")
        worker.stdin.flush()
        assert json.loads(worker.stdout.readline())["id"] == lost
        for n in range(queue.MAX_JOBS - 1):
            _job(spool, f"{n:016x}")
        time.sleep(1.5)
        assert len(list(spool.glob("*.wait"))) == queue.MAX_JOBS - 1  # not handed out while one is running
        with pytest.raises(queue.Unavailable, match="많아요"):
            queue.fetch(V, tmp_path)
        queue._forget(lost)  # the person pressed stop
        assert json.loads(worker.stdout.readline()) == {"stop": lost}
        worker.stdin.write(b"\n")
        worker.stdin.flush()
        assert "video" in json.loads(worker.stdout.readline())
    finally:
        worker.stdin.close()
        worker.wait(timeout=5)


@pytest.mark.parametrize("finished", [True, False])
def test_a_restart_during_a_download_does_not_block_the_queue(spool, finished):
    import os

    old, new = "a" * 16, "b" * 16
    _job(spool, old)
    worker = _work_session(spool)
    try:
        worker.stdin.write(b"\n")
        worker.stdin.flush()
        assert json.loads(worker.stdout.readline())["id"] == old
        _job(spool, new)
        if finished:
            assert _ssh(spool, f"put {old} 5", b"video").returncode == 0
        os.utime(spool / f"{old}.alive", (0, 0))  # its fetch() died with the poller
        worker.stdin.write(b"\n")
        worker.stdin.flush()
        assert json.loads(worker.stdout.readline()) == {"stop": old}
        assert json.loads(worker.stdout.readline())["id"] == new
        assert not list(spool.glob(f"{old}.*"))
    finally:
        worker.stdin.close()
        worker.wait(timeout=5)


def test_waiting_for_the_mac_gives_the_slot_to_others():
    import cli_run

    sem = threading.Semaphore(1)
    with cli_run.slot(sem):
        assert not sem.acquire(blocking=False)
        with cli_run.without_slot():
            assert sem.acquire(blocking=False)
            sem.release()
        assert not sem.acquire(blocking=False)
    assert sem.acquire(blocking=False)
    sem.release()
    with pytest.raises(ValueError), cli_run.slot(sem), cli_run.without_slot():
        raise ValueError
    assert sem.acquire(blocking=False) and not sem.acquire(blocking=False)


def test_register_allows_one_restricted_key(tmp_path, monkeypatch, spool):
    keys = tmp_path / "authorized_keys"
    keys.write_text("ssh-rsa AAAA admin\n")
    monkeypatch.setattr(queue, "AUTHORIZED_KEYS", keys)
    new = "ssh-ed25519 " + "A" * 68
    queue.register(new + " someone@mac\n")
    queue.register(new.replace("AAAA", "BBBB", 1))
    lines = keys.read_text().splitlines()
    assert len(lines) == 2 and lines[0] == "ssh-rsa AAAA admin"
    assert lines[1].startswith('restrict,command="/usr/bin/python3 -B ') and "--ssh\" ssh-ed25519 BBBB" in lines[1]
    assert keys.stat().st_mode & 0o777 == 0o600
    for bad in ("", "ssh-rsa AAAA", new + '\nssh-rsa AAAA evil', 'command="x" ' + new):
        with pytest.raises(SystemExit):
            queue.register(bad)
    queue.register(None)
    assert keys.read_text() == "ssh-rsa AAAA admin\n"


@pytest.fixture
def server(monkeypatch, spool):
    monkeypatch.setenv(runner.SHARED_SERVER_ENV, "1")
    monkeypatch.setattr(runner.task_sandbox, "available", lambda: True)
    monkeypatch.setattr(runner.task_sandbox, "remove", lambda w: None)
    monkeypatch.setattr(runner.task_sandbox, "_sudo", lambda *a: None)
    return spool


def _ask(tmp_path, room, text, policy="allow", ran=None):
    def run(agent, bin_path, prompt, workdir, timeout):
        ran.append((prompt, sorted(p.name for p in (workdir / "input").iterdir()) if (workdir / "input").exists() else []))
        return 0, "끝", ""

    return runner.maybe_handle_local_task(
        agent="claude", bin_path="/fake", run_fn=run, work_root=tmp_path / "work", pending_file=tmp_path / "pending.json",
        item={"room": room, "session_id": "s", "answer_to": [text], "answer_senders": ["web"], "is_owner_direct": True, "local_exec": policy},
    )


@pytest.mark.parametrize("room, shown", [("guest", "/work/input/"), ("lee", "/input/")])
def test_the_task_gets_the_video_as_a_file(tmp_path, monkeypatch, server, room, shown):
    (server / "seen").touch()

    def fetch(video, dest, check):
        (dest / f"youtube-{video}.mp4").write_text("v")
        return dest / f"youtube-{video}.mp4"

    monkeypatch.setattr(queue, "fetch", fetch)
    assert runner._videos_for_mac(f"https://youtu.be/{V}를받아줘") == [V]
    ran = []
    assert _ask(tmp_path, room, f"https://youtu.be/{V} 앞 5초 잘라줘", ran=ran)[0].startswith("끝")
    assert ran[0][1] == [f"youtube-{V}.mp4"] and f"{shown}youtube-{V}.mp4" in ran[0][0]


def test_a_sleeping_mac_is_explained_and_the_approval_is_kept(tmp_path, monkeypatch, server):
    ran, ask = [], f"https://youtu.be/{V} 받아줘"
    seen = server / "seen"
    seen.touch()
    assert "승인" in _ask(tmp_path, "guest", ask, "approve", ran)[0]
    import os

    os.utime(seen, (0, 0))
    assert _ask(tmp_path, "guest", "승인", "approve", ran) == (queue.OFFLINE, [])
    assert _ask(tmp_path, "other", ask, "approve", ran) == (queue.OFFLINE, [])
    seen.touch()
    monkeypatch.setattr(queue, "fetch", lambda *a: (_ for _ in ()).throw(queue.Unavailable("사유")))
    assert _ask(tmp_path, "guest", "승인", "approve", ran) == ("사유", [])
    assert "2개까지" in _ask(tmp_path, "guest", " ".join(f"https://youtu.be/{i:011d}" for i in range(3)) + " 받아줘", ran=ran)[0]
    assert ran == []


def test_without_the_helper_nothing_changes(tmp_path, monkeypatch, spool):
    monkeypatch.setenv(runner.SHARED_SERVER_ENV, "1")
    ran = []
    _ask(tmp_path, "lee", f"https://youtu.be/{V} 받아줘", ran=ran)
    (spool / "seen").touch()
    monkeypatch.setenv(runner.SHARED_SERVER_ENV, "")
    _ask(tmp_path, "lee", f"https://youtu.be/{V} 받아줘", ran=ran)
    monkeypatch.setenv(runner.SHARED_SERVER_ENV, "1")
    _ask(tmp_path, "lee", f"https://youtu.be/{V} 이 링크로 큐알 코드 png 파일 만들어줘", ran=ran)
    assert len(ran) == 3 and all("[유튜브 영상]" not in p for p, _ in ran)


def test_mac_download_command_takes_only_an_id(tmp_path):
    args = mac.download_args(V, tmp_path)
    assert args[-2:] == ["--", f"https://www.youtube.com/watch?v={V}"]
    for flag in ("--ignore-config", "--no-cookies", "--no-cookies-from-browser", "--no-playlist", "--max-filesize"):
        assert flag in args
    for bad in ("", "--exec=xxxxx", V + "\n", V + " ", "a/../b/../c"):
        if mac.VIDEO_ID_RE.fullmatch(bad):
            assert mac.download_args(bad, tmp_path)[-2] == "--"  # looks like an option, but comes after `--`
        else:
            with pytest.raises(ValueError):
                mac.download_args(bad, tmp_path)


def test_mac_ignores_anything_but_a_job():
    for line in (b"hello\n", b"[]\n", b"{}\n", b'{"id":"0123456789abcdef","video":"x; rm -rf ~"}\n', f'{{"id":"$(id)","video":"{V}"}}\n'.encode(), b'{"stop":"x"}'):
        assert mac.parse(line) == ("", "", "")
    assert mac.parse(f'{{"id":"0123456789abcdef","video":"{V}"}}'.encode()) == ("job", "0123456789abcdef", V)


def test_mac_stops_a_download(tmp_path, monkeypatch):
    monkeypatch.setattr(mac, "download_args", lambda *a: ["/bin/sleep", "30"])
    stopped = threading.Event()
    threading.Timer(0.5, stopped.set).start()
    began = time.monotonic()
    assert mac.download(V, tmp_path, stopped)[0] is None and time.monotonic() - began < 5


def test_mac_reports_why_a_download_failed():
    for text, reason in {
        "video does not pass filter (duration<=1800 & !is_live), skipping ..": "limits", "File is larger than max-filesize": "size",
        "Sign in to confirm you’re not a bot": "refused", "ERROR: Private video. Sign in": "unavailable", "boom": "failed",
    }.items():
        assert mac.failure_reason(text) == reason and reason in queue.FAILURES
    assert mac.MAX_FILE_BYTES == queue.MAX_FILE_BYTES
