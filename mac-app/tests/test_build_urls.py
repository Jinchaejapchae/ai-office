"""빌드한 앱에 릴레이·웹 주소가 들어가는지, 주소가 다른 앱은 배포를 거절하는지 확인한다.

swiftc와 codesign은 가짜로 바꿔 빠르게 돌린다.
"""

from __future__ import annotations

import os
import plistlib
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
pytestmark = pytest.mark.skipif(sys.platform != "darwin", reason="맥 전용")


def _env(tmp_path, **extra):
    fakes = tmp_path / "bin"
    fakes.mkdir(exist_ok=True)
    (fakes / "swiftc").write_text('#!/bin/sh\nwhile [ $# -gt 1 ]; do shift; done\necho x > "$1"\n')
    for name in ("codesign", "curl", "open", "pkill"):
        (fakes / name).write_text("#!/bin/sh\nexit 1\n" if name == "curl" else "#!/bin/sh\nexit 0\n")
    for f in fakes.iterdir():
        f.chmod(0o755)
    env = {k: v for k, v in os.environ.items() if not k.startswith("AI_OFFICE_")}
    return {**env, "PATH": f"{fakes}:{env['PATH']}", "AI_OFFICE_CONFIG_DIR": str(tmp_path / "config"),
            "AI_OFFICE_APP_DIR": str(tmp_path / "Test.app"), "AI_OFFICE_ROLLBACK_DIR": str(tmp_path / "rollback"), **extra}


def _run(script, env, *args):
    return subprocess.run(["bash", str(ROOT / script), *args], env=env, capture_output=True, text=True, timeout=60)


def _plist(tmp_path):
    return plistlib.loads((tmp_path / "Test.app/Contents/Info.plist").read_bytes())


def test_addresses_come_from_env_then_files_then_localhost(tmp_path):
    env = _env(tmp_path)
    assert _run("build_app.sh", env).returncode == 0
    assert (_plist(tmp_path)["AIOfficeRelayURL"], _plist(tmp_path)["AIOfficeWebURL"]) == (
        "http://localhost:8000", "http://localhost:8080/")

    (tmp_path / "config").mkdir()
    (tmp_path / "config/relay_url").write_text("https://relay.example.com/\n")
    (tmp_path / "config/web_url").write_text("https://web.example.com/office/\n")
    assert _run("build_app.sh", env).returncode == 0
    assert (_plist(tmp_path)["AIOfficeRelayURL"], _plist(tmp_path)["AIOfficeWebURL"]) == (
        "https://relay.example.com", "https://web.example.com/office/")

    assert _run("build_app.sh", {**env, "AI_OFFICE_RELAY_URL": "https://other.example.com"}).returncode == 0
    assert _plist(tmp_path)["AIOfficeRelayURL"] == "https://other.example.com"


def test_bad_address_stops_the_build(tmp_path):
    r = _run("build_app.sh", _env(tmp_path, AI_OFFICE_RELAY_URL="https://a.example.com/<x>"))
    assert r.returncode != 0 and "주소 형식" in r.stderr
    assert not (tmp_path / "Test.app").exists()


def test_publish_refuses_an_app_built_for_another_relay(tmp_path):
    env = _env(tmp_path, AI_OFFICE_API_KEY="test-key", AI_OFFICE_NO_OPEN="1")
    assert _run("build_app.sh", env).returncode == 0
    r = _run("publish_to_relay.sh", {**env, "AI_OFFICE_RELAY_URL": "https://relay.example.com"}, "--skip-build")
    assert r.returncode == 1 and "릴레이 주소" in r.stderr and "업로드 중" not in r.stdout


def test_publish_refuses_a_shared_app_without_a_web_address(tmp_path):
    env = _env(tmp_path, AI_OFFICE_API_KEY="test-key", AI_OFFICE_NO_OPEN="1", AI_OFFICE_RELAY_URL="https://relay.example.com")
    r = _run("publish_to_relay.sh", env)
    assert r.returncode == 1 and "웹앱 주소" in r.stderr
    assert not (tmp_path / "Test.app").exists()  # checked before the current app is replaced
    r = _run("publish_to_relay.sh", {**env, "AI_OFFICE_WEB_URL": "https://web.example.com/",
                                     "AI_OFFICE_RELAY_URL": "https://relay.example.com//"})
    assert "업로드 중" in r.stdout  # the fake curl then fails, so nothing leaves this computer


def test_local_scripts_get_the_relay_of_this_app():
    src = (ROOT / "Sources/OfficeStore+LocalTools.swift").read_text(encoding="utf-8")
    body = src.split("func runLocalPython(", 1)[1].split("proc.run()", 1)[0]
    assert "let relay = relayURL" in body and 'env["AI_OFFICE_RELAY_URL"] = relay' in body
