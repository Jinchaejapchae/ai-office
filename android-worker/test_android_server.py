#!/usr/bin/env python3
"""Deterministic tests for Galaxy S23 Ultra home server kit (`tools/android-server/`)."""

from __future__ import annotations

import importlib.util
import json
import subprocess
import threading
import urllib.error
import urllib.request
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent


def _load(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, ROOT / filename)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


hub = _load("test_s23_hub", "server_hub.py")
yt = _load("test_s23_yt", "youtube_android_worker.py")


def test_shell_scripts_syntax_and_no_secrets():
    for name in ("setup_termux.sh", "connect_oracle_youtube.sh"):
        script = ROOT / name
        r = subprocess.run(["bash", "-n", str(script)], capture_output=True, text=True)
        assert r.returncode == 0, f"{name}: {r.stderr}"
        txt = script.read_text(encoding="utf-8")
        assert "AIza" not in txt and "sk-" not in txt


def test_youtube_android_worker_validation_and_protocol(tmp_path):
    assert yt.parse(b'{"id": "0123456789abcdef", "video": "jNQXAC9IVRw"}\n') == ("job", "0123456789abcdef", "jNQXAC9IVRw")
    assert yt.parse(b'{"stop": "0123456789abcdef"}\n') == ("stop", "0123456789abcdef", "")
    assert yt.parse(b'{"id": "bad", "video": "jNQXAC9IVRw"}\n') == ("", "", "")
    assert yt.parse(b'not-json\n') == ("", "", "")

    with pytest.raises(ValueError):
        yt.download_args("../etc/passwd", tmp_path)

    args = yt.download_args("jNQXAC9IVRw", tmp_path, yt_dlp_bin="/usr/bin/yt-dlp")
    assert args[0] == "/usr/bin/yt-dlp"
    assert "--ignore-config" in args
    assert "--no-cookies" in args
    assert "--no-plugin-dirs" in args
    assert args[-1] == "https://www.youtube.com/watch?v=jNQXAC9IVRw"

    assert yt.failure_reason("Sign in to confirm you're not a bot") == "refused"
    assert yt.failure_reason("Video unavailable") == "unavailable"
    assert yt.failure_reason("File is larger than max-filesize") == "size"
    assert yt.failure_reason("Video does not pass filter") == "limits"

    cfg_dir = tmp_path / "yt"
    cfg_dir.mkdir()
    (cfg_dir / "config.json").write_text(json.dumps({"host": "ubuntu@example.org"}), encoding="utf-8")
    srv = yt.Server(cfg_dir, ssh_bin="/data/data/com.termux/files/usr/bin/ssh")
    assert srv.base[0] == "/data/data/com.termux/files/usr/bin/ssh"
    assert "StrictHostKeyChecking=yes" in srv.base
    assert srv.base[-1] == "ubuntu@example.org"


def test_server_hub_safe_resolve_blocks_traversal_and_symlinks(tmp_path):
    root = tmp_path / "files"
    root.mkdir()
    secret = tmp_path / "secret.txt"
    secret.write_text("TOP_SECRET", encoding="utf-8")
    (root / "escape").symlink_to(secret)

    assert hub.safe_resolve(root, "sub/a.txt") == (root / "sub" / "a.txt").resolve()
    with pytest.raises(ValueError):
        hub.safe_resolve(root, "../secret.txt")
    with pytest.raises(ValueError):
        hub.safe_resolve(root, "a/../../secret.txt")
    with pytest.raises(ValueError):
        hub.safe_resolve(root, "escape")


def test_server_hub_end_to_end_auth_status_and_nas(tmp_path):
    files_dir = tmp_path / "files"
    log_dir = tmp_path / "logs"
    token = "test-s23-token-12345"

    srv = hub.build_server("127.0.0.1", 0, files_dir, log_dir, token)
    port = srv.server_address[1]
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    base = f"http://127.0.0.1:{port}"

    try:
        # 1. Health & HTML page open cleanly
        with urllib.request.urlopen(f"{base}/health") as r:
            assert r.status == 200 and json.loads(r.read())["ok"] is True

        # 2. Protected endpoints reject unauthenticated requests
        with pytest.raises(urllib.error.HTTPError) as exc:
            urllib.request.urlopen(f"{base}/api/status")
        assert exc.value.code == 401

        # 3. Login returns HttpOnly cookie, and X-Hub-Token header works
        req = urllib.request.Request(
            f"{base}/api/login",
            data=json.dumps({"token": token}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(req) as r:
            assert r.status == 200
            cookie = r.headers.get("Set-Cookie", "")
            assert "HttpOnly" in cookie and token in cookie

        hdr = {"X-Hub-Token": token}
        with urllib.request.urlopen(urllib.request.Request(f"{base}/api/status", headers=hdr)) as r:
            st = json.loads(r.read())
            assert st["disk"]["total"] > 0
            assert "홈서버 대시보드 & NAS" in st["services"]

        # 4. mkdir -> upload -> list -> download -> delete
        def post_json(path, payload):
            q = urllib.request.Request(
                f"{base}{path}",
                data=json.dumps(payload).encode("utf-8"),
                headers={**hdr, "Content-Type": "application/json"},
                method="POST",
            )
            with urllib.request.urlopen(q) as resp:
                return json.loads(resp.read())

        assert post_json("/api/files/mkdir", {"path": "docs"})["ok"] is True

        up_req = urllib.request.Request(
            f"{base}/api/files/upload?path=docs&name=hello.txt",
            data=b"hello s23 ultra",
            headers={**hdr, "Content-Length": "15"},
            method="POST",
        )
        with urllib.request.urlopen(up_req) as r:
            up = json.loads(r.read())
            assert up["ok"] is True and up["size"] == 15

        with urllib.request.urlopen(urllib.request.Request(f"{base}/api/files?path=docs", headers=hdr)) as r:
            listing = json.loads(r.read())
            assert [e["name"] for e in listing["entries"]] == ["hello.txt"]

        with urllib.request.urlopen(urllib.request.Request(f"{base}/api/files/download?path=docs/hello.txt", headers=hdr)) as r:
            assert r.read() == b"hello s23 ultra"

        # Path traversal over HTTP must fail with 403
        with pytest.raises(urllib.error.HTTPError) as trav:
            urllib.request.urlopen(urllib.request.Request(f"{base}/api/files/download?path=../secret", headers=hdr))
        assert trav.value.code == 403

        assert post_json("/api/files/delete", {"path": "docs/hello.txt"})["ok"] is True
        assert not (files_dir / "docs" / "hello.txt").exists()
    finally:
        srv.shutdown()
        srv.server_close()
