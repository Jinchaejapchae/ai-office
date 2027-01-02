"""맥 앱 업데이트와 되돌리기 스크립트(AppUpdater.swift)가 지금 앱을 잃지 않는지 확인한다."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import textwrap
from pathlib import Path

import pytest

UPDATER = Path(__file__).resolve().parents[1] / "Sources" / "AppUpdater.swift"


def _update_code():
    """performAppUpdate only; the rollback code above it has its own script and its own terminate()."""
    return UPDATER.read_text(encoding="utf-8").split("func performAppUpdate()", 1)[1]


def test_updater_checks_signature_before_touching_the_current_app():
    src = _update_code()
    assert src.index('"--verify", "--deep", "--strict", extractedApp.path') < src.index("NSApp.terminate(nil)")
    assert 'newInfo?["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier' in src


def _fake_app(tmp_path, app, version, body, boot_ok=None):
    """An app that is one small program. With boot_ok it also writes the heartbeat a started app writes."""
    exe = app / "Contents" / "MacOS" / "AIOffice"
    exe.parent.mkdir(parents=True)
    heartbeat = f'fclose(fopen("{boot_ok}", "w"));' if boot_ok else ""
    (tmp_path / "m.c").write_text("#include <stdio.h>\n#include <unistd.h>\nint main(){%s %s return 1;}" % (heartbeat, body))
    subprocess.run(["cc", str(tmp_path / "m.c"), "-o", str(exe)], check=True)
    (app / "version").write_text(version)


def _fill(tmp_path, script, values, answer="ROLLBACK"):
    """Fill in the Swift values, start the programs directly instead of the real app, and never show a real dialog."""
    opened, stub, dialog = tmp_path / "opened", tmp_path / "open", tmp_path / "osascript"
    stub.write_text(f'#!/bin/sh\ncat "$1/version" >> "{opened}"\n"$1/Contents/MacOS/AIOffice" >/dev/null 2>&1 &\n')
    dialog.write_text(f"#!/bin/sh\ncat >/dev/null\necho asked >> '{tmp_path}/asked'\necho {answer}\n")
    for program in (stub, dialog):
        program.chmod(0o755)
    for name, value in values.items():
        script = script.replace(f"\\({name})", value if name == "pid" else f"'{value}'")
    assert "\\(" not in script
    # Swift removes the indentation of a multi-line string; the here-document in the script needs that too.
    script = textwrap.dedent(script).replace("\\\\n", "\\n")
    for old, new in (("/usr/bin/open", f"'{stub}'"), ("/usr/bin/osascript", f"'{dialog}'"), ("sleep 0.5", "sleep 0.05"),
                     ("sleep 1\n", "sleep 0.1\n"), ("sleep 0.25", "sleep 0.01")):
        assert old in script or old in ("/usr/bin/osascript", "sleep 0.5", "sleep 1\n")
        script = script.replace(old, new)
    return script, lambda: opened.read_text() if opened.exists() else ""


mac_only = pytest.mark.skipif(sys.platform != "darwin" or not shutil.which("cc"), reason="맥 전용")


@mac_only
@pytest.mark.parametrize("new_app,old_quits,answer,version,opened", [
    ("ok", True, "ROLLBACK", "new", "new"),
    ("quits", True, "ROLLBACK", "old", "newold"),
    ("no heartbeat", True, "ROLLBACK", "old", "newold"),
    ("no heartbeat", True, "KEEP", "new", "newnew"),
    ("quits", False, "ROLLBACK", "old", ""),
])
def test_updater_keeps_the_old_app_when_the_new_one_does_not_stay_open(tmp_path, new_app, old_quits, answer, version, opened):
    target, work, state = tmp_path / "AI 비서실.app", tmp_path / "work", tmp_path / "state"
    new, boot_ok, pending = work / "AI 비서실.app", state / "boot_ok.json", state / "pending_check.json"
    state.mkdir()
    pending.write_text("{}")
    _fake_app(tmp_path, target, "old", "sleep(40);")
    _fake_app(tmp_path, new, "new", "" if new_app == "quits" else "sleep(40);", boot_ok if new_app == "ok" else None)
    script, seen = _fill(tmp_path, _update_code().split('let script = """', 1)[1].split('"""', 1)[0], {
        "pid": "999999" if old_quits else str(os.getpid()),
        "Self.shQuote(targetPath)": target, "Self.shQuote(extractedApp.path)": new,
        "Self.shQuote(tempSwapBackup)": f"{target}.ota-backup", "Self.shQuote(rollbackApp.path)": state / "Previous.app",
        "Self.shQuote(Self.bootHeartbeatURL.path)": boot_ok, "Self.shQuote(Self.pendingUpdateCheckURL.path)": pending,
        "Self.shQuote(Self.rolledBackNoticeURL.path)": state / "notice.json", "Self.shQuote(targetVer)": "2026.12.29-2",
        "Self.shQuote(prevVerForBackup)": "2026.12.29-1", "Self.shQuote(workRoot.path)": work,
    }, answer)
    try:
        assert subprocess.run(["/bin/sh", "-c", script], timeout=30).returncode == (0 if old_quits else 1)
        assert (target / "version").read_text() == version
        assert seen() == opened
        assert (tmp_path / "asked").exists() == (old_quits and new_app != "ok")
        assert not work.exists() and not Path(f"{target}.ota-backup").exists()
        assert pending.exists() == (new_app == "ok")  # the new app clears it once the feed loads
        if version == "old" and old_quits:
            assert json.loads((state / "notice.json").read_text())["failed_version"] == "2026.12.29-2"
    finally:
        subprocess.run(["pkill", "-f", str(tmp_path)], check=False)


@mac_only
@pytest.mark.parametrize("backup_ok", [True, False])
def test_rollback_restores_the_backup_or_leaves_the_app_alone(tmp_path, backup_ok):
    target, backup, work = tmp_path / "AI 비서실.app", tmp_path / "Previous.app", tmp_path / "work"
    work.mkdir()
    _fake_app(tmp_path, target, "new", "sleep(40);")
    if backup_ok:
        _fake_app(tmp_path, backup, "old", "sleep(40);")
    source = UPDATER.read_text(encoding="utf-8").split("func performRollbackToPreviousVersion()", 1)[1]
    script, seen = _fill(tmp_path, source.split('let script = """', 1)[1].split('"""', 1)[0], {
        "pid": "999999", "Self.shQuote(currentBundle.path)": target,
        "Self.shQuote(backupApp.path)": backup, "Self.shQuote(workRoot.path)": work})
    try:
        subprocess.run(["/bin/sh", "-c", script], timeout=30)
        assert (target / "version").read_text() == seen() == ("old" if backup_ok else "new")
        assert not work.exists()
    finally:
        subprocess.run(["pkill", "-f", str(tmp_path)], check=False)
