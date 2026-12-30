import importlib.machinery
import importlib.util
import io
import tarfile
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
_loader = importlib.machinery.SourceFileLoader("poller_deploy", str(HERE / "ai-office-poller-deploy"))
_spec = importlib.util.spec_from_loader("poller_deploy", _loader)
deploy = importlib.util.module_from_spec(_spec)
_loader.exec_module(deploy)


def bundle(entries):
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as tar:
        for name, body in entries.items():
            info = tarfile.TarInfo(name)
            if body is None:
                info.type = tarfile.SYMTYPE
                info.linkname = "/etc/passwd"
                tar.addfile(info)
                continue
            info.size = len(body)
            tar.addfile(info, io.BytesIO(body))
    buf.seek(0)
    return buf


@pytest.fixture
def env(tmp_path, monkeypatch):
    tools = tmp_path / "ai-office-tools"
    tools.mkdir()
    (tools / "poller.py").write_text("OLD = 1\n")
    (tools / "keep.json").write_text("{}")
    monkeypatch.setattr(deploy, "TOOLS", tools)
    monkeypatch.setattr(deploy, "STATE", tmp_path / "state")
    calls = []
    monkeypatch.setattr(deploy, "restart", lambda: calls.append("restart"))
    return tools, calls


@pytest.mark.parametrize("entries", [
    {"../poller.py": b"x=1\n"},
    {"sub/poller.py": b"x=1\n"},
    {"poller.py": b"x=1\n", "test_poller.py": b"x=1\n"},
    {"poller.py": b"x=1\n", "conftest.py": b"x=1\n"},
    {"poller.py": b"x=1\n", "run.sh": b"echo\n"},
    {"poller.py": None},
    {"other.py": b"x=1\n"},
    {"poller.py": b"def broken(:\n"},
])
def test_bad_bundles_are_refused(entries):
    with pytest.raises(deploy.Refused):
        deploy.read_bundle(bundle(entries))


def test_unknown_commands_are_refused(env):
    assert deploy.main("rm -rf /", io.BytesIO()) == 2
    assert deploy.main("deploy not-a-sha", io.BytesIO()) == 2


def test_good_deploy_copies_and_keeps_backup(env, monkeypatch):
    tools, calls = env
    monkeypatch.setattr(deploy, "stays_up", lambda: True)
    code = deploy.main("deploy abc1234", bundle({"poller.py": b"NEW = 1\n", "extra.py": b"E = 1\n"}))
    assert code == 0
    assert (tools / "poller.py").read_text() == "NEW = 1\n"
    assert (tools / "extra.py").read_text() == "E = 1\n"
    assert (tools / "keep.json").exists()
    backups = list(tools.parent.glob("ai-office-tools.bak-deploy-*"))
    assert len(backups) == 1 and (backups[0] / "poller.py").read_text() == "OLD = 1\n"
    assert (deploy.STATE / "current").read_text().strip() == "abc1234"
    assert calls == ["restart"]


def test_failed_start_rolls_back(env, monkeypatch):
    tools, calls = env
    results = iter([False, True])
    monkeypatch.setattr(deploy, "stays_up", lambda: next(results))
    monkeypatch.setattr(deploy, "show_journal", lambda: None)
    code = deploy.main("deploy abc1234", bundle({"poller.py": b"NEW = 1\n", "extra.py": b"E = 1\n"}))
    assert code == 1
    assert (tools / "poller.py").read_text() == "OLD = 1\n"
    assert not (tools / "extra.py").exists()
    assert not (deploy.STATE / "current").exists()
    assert calls == ["restart", "restart"]


def test_old_backups_are_pruned(env, monkeypatch):
    tools, _ = env
    for i in range(7):
        (tools.parent / f"ai-office-tools.bak-deploy-2026010{i}-000000-aaaaaaa").mkdir()
    (tools.parent / "ai-office-tools.bak-1230-0803").mkdir()
    monkeypatch.setattr(deploy, "stays_up", lambda: True)
    assert deploy.main("deploy abc1234", bundle({"poller.py": b"NEW = 1\n"})) == 0
    assert len(list(tools.parent.glob("ai-office-tools.bak-deploy-*"))) == deploy.KEEP_BACKUPS
    assert (tools.parent / "ai-office-tools.bak-1230-0803").exists()
