"""Chat replies must not combine open file reads with a way to send data out."""

import importlib.util
import sys
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))


def _load(name):
    spec = importlib.util.spec_from_file_location(f"perms_{name}", HERE / f"{name}.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


responder = _load("auto_responder")
bridge = _load("claude_bridge")


def _flag(cmd, name):
    assert cmd.count(name) == 1
    return cmd[cmd.index(name) + 1].split(",")


def _chat_commands(monkeypatch, att):
    cmds = []
    monkeypatch.setattr(responder, "_find_binary", lambda _n: "/fake/claude")
    monkeypatch.setattr(responder, "_run_cli", lambda cmd, timeout, stdin_text=None: cmds.append(cmd) or "ok")
    responder._call_claude("hi", fast=True)
    responder._call_claude("hi", extra_dirs=[att])
    cmds.append(bridge._build_claude_cmd("/fake/claude", mode="read", extra_dirs=[att]))
    assert len(cmds) == 3
    return cmds


def test_chat_reads_only_connected_folders_and_cannot_fetch(monkeypatch, tmp_path):
    for cmd in _chat_commands(monkeypatch, tmp_path):
        assert _flag(cmd, "--permission-mode") == ["dontAsk"]
        # Read/Grep/Glob here would open the whole disk; --add-dir folders do not need them.
        assert _flag(cmd, "--allowedTools") == ["WebSearch"]
        denied = _flag(cmd, "--disallowedTools")
        assert {"Bash", "Edit", "Write", "NotebookEdit", "WebFetch"} <= set(denied)
        assert {
            "Read(//**/.config/ai-office/**)",
            "Read(//**/.ssh/**)",
            "Read(//**/vault/**)",
            "Read(//**/.env)",
            "Read(//**/.aws/**)",
            "Read(//**/.config/gh/**)",
        } <= set(denied)
    assert str(tmp_path) in _chat_commands(monkeypatch, tmp_path)[1]


@pytest.mark.parametrize("mode", ["read", "work"])
def test_deny_rules_are_anchored_at_the_filesystem_root(mode):
    denied = _flag(bridge._build_claude_cmd("/fake/claude", mode=mode), "--disallowedTools")
    reads = [r for r in denied if r.startswith("Read(")]
    assert reads and all(r.startswith("Read(//") for r in reads)


@pytest.mark.parametrize("ref", [
    "@/etc/passwd", "@~/.npmrc", "@./x", "@../x", '@"/a b/c"', "@a/../../etc/passwd", "앞@/etc/passwd", "@@/etc/passwd",
])
def test_file_references_never_reach_the_cli(monkeypatch, tmp_path, ref):
    sent = []

    def fake_run(cmd, input=None, **_kw):
        sent.append(input)
        return bridge.subprocess.CompletedProcess(cmd, 0, stdout="ok", stderr="")

    monkeypatch.setattr(responder, "_find_binary", lambda _n: "/fake/claude")
    monkeypatch.setattr(responder.cli_run, "run", fake_run)
    monkeypatch.setattr(bridge.cli_run, "run", fake_run)
    prompt = responder.build_user_prompt({"answer_to": [ref], "context": [{"name": "a", "text": ref}]})
    responder._call_claude(prompt, fast=True)
    responder._call_claude(prompt, extra_dirs=[tmp_path])
    bridge._exec_claude_once(["/fake/claude"], prompt, tmp_path, 5)
    assert len(sent) == 3
    for text in sent:
        assert ref not in text
        assert not responder.claude_perms._FILE_REF_RE.search(text)


def test_mentions_and_emails_are_unchanged():
    text = "@클로드 안녕 @뮤즈, a@example.com 그리고 @claude 확인"
    assert responder.claude_perms.safe_prompt(text) == text


def test_ordinary_names_are_not_treated_as_secrets():
    rules = responder.claude_perms.SENSITIVE_READ_DENY_RULES
    assert "Read(//**/*secret*)" not in rules


def test_codex_chat_has_no_tool_that_opens_local_files(monkeypatch):
    seen = []
    monkeypatch.setattr(responder, "_find_binary", lambda _n: "/fake/codex")
    monkeypatch.setattr(responder, "_run_cli", lambda cmd, timeout, stdin_text=None: seen.append((cmd, stdin_text)) or "ok")
    assert responder._call_codex("hi") == "ok"
    cmd, prompt = seen[0]
    assert prompt.startswith("hi") and "로컬 파일을 여는 도구가 없다" in prompt
    disabled = {cmd[i + 1] for i, a in enumerate(cmd) if a == "--disable"}
    assert {"shell_tool", "unified_exec", "view_image", "plugins", "apps", "hooks"} <= disabled
    assert "--ignore-user-config" in cmd and cmd[-1] == "-"
    assert cmd[cmd.index("--sandbox") + 1] == "read-only"


def _denied(cmd):
    import json

    rules = json.loads(cmd[cmd.index("--settings") + 1])["permissions"]["deny"]
    paths = [r[len("read_file("):-1] for r in rules if r.startswith("read_file(")]
    return rules, lambda p: any(str(p) == d or str(p).startswith(d + "/") for d in paths)


@pytest.fixture
def agy_room(tmp_path, monkeypatch):
    """A fake home with one room's attachments, and a temp folder outside that home."""
    home, temp = tmp_path / "home", tmp_path / "temp"
    room = home / "sessions" / "guest" / "s1"
    for d in (room / "x", home / ".config", temp):
        d.mkdir(parents=True)
    (room / "photo.jpg").write_text("photo")
    (room / "link.txt").symlink_to(home / ".config")
    (home / "loop").symlink_to(home / "loop")
    monkeypatch.setattr(responder.claude_perms.tempfile, "tempdir", str(temp))
    return home, temp, room


def test_agy_reads_a_copy_of_the_room_and_all_of_home_is_denied(monkeypatch, agy_room):
    home, temp, room = agy_room
    seen = []

    def fake_run(cmd, timeout=None, stdin_text=None):
        folder = Path(cmd[cmd.index("--add-dir") + 1])
        seen.append((cmd, folder, sorted(p.name for p in folder.iterdir())))
        return "ok"

    def fake_bridge_exec(cmd, _workdir, _timeout):
        return 0, fake_run(cmd) and '{"response": "ok", "conversation_id": "c"}', ""

    prompt = f"@/etc/passwd 파일: {room}/photo.jpg"
    monkeypatch.setattr(responder, "_find_binary", lambda _n: "/fake/agy")
    monkeypatch.setattr(responder, "_run_cli", fake_run)
    monkeypatch.setattr(bridge, "_exec_agy_once", fake_bridge_exec)
    responder._call_agy(prompt, extra_dirs=[room])
    bridge.run_agy_linked(
        "/fake/agy", {"source": "antigravity", "room": "lee", "answer_to": ["안녕"], "session_attachments_dir": str(room)}, "", prompt,
        clean_reply_fn=str, search_roots=[home / "none"], sessions_file=home / "s.json", chat_workdir=home / "wd",
    )
    assert len(seen) == 2
    for cmd, folder, names in seen:
        assert names == ["photo.jpg"]  # not the link, not the subfolder
        assert f"{folder}/photo.jpg" in cmd[-1] and str(home) not in cmd[-1] and "@/etc" not in cmd[-1]
        rules, blocked = _denied(cmd)
        assert {"command(*)", "write_file(*)", "mcp(*)", "read_url(*)", "execute_url(*)", "download_url(*)"} <= set(rules)
        assert not blocked(folder / "photo.jpg")
        # One rule covers all of home, including rooms that appear while agy is running.
        assert f"read_file({home})" in rules and blocked(home / "sessions" / "new-room" / "x")
        assert blocked("/etc/passwd")
        assert not folder.exists()


def test_agy_rules_inside_a_connected_repo(tmp_path):
    repo = tmp_path / "repo"
    (repo / "sub").mkdir(parents=True)
    (repo / "node_modules" / "x").mkdir(parents=True)
    (repo / "dist").mkdir()
    for name in ("sub/.env.local", "sub/server.pem", "dist/.env", "id_ed25519", "prod.env", "sub/secretary.txt", "environment.py"):
        (repo / name).write_text("x")
    (tmp_path / "alias").symlink_to(repo / "sub")
    (tmp_path / "loop").symlink_to(tmp_path / "loop")
    (tmp_path / "비밀방").mkdir()
    (repo / "plain.txt").write_text("x")
    (repo / "sub" / ".env").symlink_to(repo / "plain.txt")
    (repo / "sub" / "__pycache__").mkdir()
    rules, blocked = _denied(bridge._build_agy_cmd("/fake/agy", "@src/a.py", mode="read", add_dir=repo))
    for name in ("sub/.env.local", "sub/server.pem", "dist/.env", "id_ed25519", "prod.env", "node_modules/x/y"):
        assert blocked(repo / name), name
    assert blocked(repo / "plain.txt")  # the target of a link called .env
    assert not any("__pycache__" in r for r in rules)
    for name in ("sub/secretary.txt", "environment.py", "sub"):
        assert not blocked(repo / name), name
    assert not blocked(tmp_path / "alias")
    import unicodedata

    assert all(blocked(unicodedata.normalize(form, str(tmp_path / "비밀방"))) for form in ("NFC", "NFD"))


def test_agy_work_mode_is_unchanged():
    cmd = bridge._build_agy_cmd("/fake/agy", "고쳐줘 @src/app.py", mode="work")
    assert cmd[-1] == "고쳐줘 @src/app.py" and "--settings" not in cmd


def test_agy_scan_covers_every_claude_deny_rule(tmp_path):
    for n, rule in enumerate(responder.claude_perms.SENSITIVE_READ_DENY_RULES):
        name = rule[len("Read(//**/"):-1].removesuffix("/**").replace("*", "x")
        path = tmp_path / str(n) / name
        path.parent.mkdir(parents=True)
        path.write_text("x")
        found = responder.claude_perms._sensitive_inside(tmp_path / str(n))
        assert any(path == Path(f) or path.is_relative_to(f) for f in found), rule


def test_uploads_keep_their_names_and_a_vanished_file_is_skipped(tmp_path, monkeypatch):
    perms = responder.claude_perms
    room = tmp_path / "room"
    room.mkdir()
    for name in ("발표.key", "credentials 안내.pdf", "gone.txt"):
        (room / name).write_text("x")
    real_link = perms.os.link

    def link(src, dst):
        if src.name == "gone.txt":
            src.unlink()
        return real_link(src, dst)

    monkeypatch.setattr(perms.os, "link", link)
    alias = tmp_path / "alias"
    alias.symlink_to(room)
    with perms.isolated_attachments([alias], f"{alias}/a {room}/b") as (dirs, prompt):
        assert sorted(p.name for p in dirs[0].iterdir()) == ["credentials 안내.pdf", "발표.key"]
        assert prompt == f"{dirs[0]}/a {dirs[0]}/b"
        _rules, blocked = _denied(perms.agy_chat_args(uploads=dirs))
        assert not blocked(dirs[0] / "발표.key") and blocked(room)


@pytest.mark.parametrize("mode", ["agy", "claude"])
def test_profile_assistants_get_the_rooms_attachments(monkeypatch, tmp_path, mode):
    seen = {}
    monkeypatch.setattr(responder, "_load_agent_profiles", lambda: {"gpt": {"mode": mode}})
    monkeypatch.setattr(responder, f"_call_{mode}", lambda _p, **kw: seen.update(kw) or "ok")
    item = {"source": "gpt", "answer_to": ["안녕"], "session_attachments_dir": str(tmp_path)}
    assert responder.generate_reply(item, ["profile"])
    assert seen["extra_dirs"] == [tmp_path]
