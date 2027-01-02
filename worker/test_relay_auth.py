"""중계 서버용 API 키가 다른 서버로 나가지 않는지 확인한다.

RelayAuth.swift를 실제 URLSession으로 돌려, 로컬 서버 두 개(중계 서버 역할과 외부 사이트 역할)가
받은 헤더를 비교한다. macOS의 swiftc가 있을 때만 돌아간다.
"""

from __future__ import annotations

import re
import shutil
import subprocess
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import pytest

SOURCES = Path(__file__).resolve().parent.parent / "mac-app" / "Sources"
KEY = "test-key-not-real"

DRIVER = """
import Foundation

@main struct Driver {
    static func main() async {
        let args = CommandLine.arguments
        let auth = RelayAuth(relayURL: args[1])
        let session = auth.makeSession()
        for raw in args.dropFirst(3) {
            var req = URLRequest(url: URL(string: raw)!, timeoutInterval: 10)
            auth.authorize(&req, apiKey: args[2])
            do {
                _ = try await session.data(for: req)
                // 실시간 수신(SSE)이 쓰는 방식
                for try await _ in try await session.bytes(for: req).0 {}
            } catch { print("ERR \\(raw) \\(error)"); exit(1) }
        }
    }
}
"""


def test_app_sends_key_only_through_relay_auth():
    sources = [p for p in SOURCES.glob("*.swift") if p.name != "RelayAuth.swift"]
    assert any(p.name == "OfficeStore+Relay.swift" for p in sources)
    for source in sources:
        code = source.read_text(encoding="utf-8")
        assert "URLSession.shared" not in code, source.name
        assert not re.search(r"forHTTPHeaderField:\s*\"X-API-Key\"", code), source.name


class _Server(ThreadingHTTPServer):
    def __init__(self):
        super().__init__(("127.0.0.1", 0), _Handler)
        self.seen: dict[str, list[str | None]] = {}
        self.redirects: dict[str, str] = {}
        threading.Thread(target=self.serve_forever, daemon=True).start()

    @property
    def base(self) -> str:
        return f"http://127.0.0.1:{self.server_port}"


class _Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        self.server.seen.setdefault(self.path, []).append(self.headers.get("X-API-Key"))
        target = self.server.redirects.get(self.path)
        self.send_response(302 if target else 200)
        if target:
            self.send_header("Location", target)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def log_message(self, *args):
        pass


@pytest.mark.skipif(
    sys.platform != "darwin" or not shutil.which("swiftc"), reason="macOS swiftc 필요"
)
def test_key_reaches_only_the_relay(tmp_path):
    driver = tmp_path / "Driver.swift"
    driver.write_text(DRIVER, encoding="utf-8")
    binary = tmp_path / "driver"
    subprocess.run(
        ["swiftc", "-parse-as-library", str(SOURCES / "RelayAuth.swift"), str(driver), "-o", str(binary)],
        check=True,
    )
    relay, outside = _Server(), _Server()
    try:
        relay.redirects = {"/to-outside": f"{outside.base}/redirected", "/to-self": f"{relay.base}/moved"}
        subprocess.run(
            [
                str(binary),
                relay.base,
                KEY,
                f"{relay.base}/file",
                f"{relay.base}/to-self",
                f"{relay.base}/to-outside",
                f"{outside.base}/direct",
                # 앱은 중계 서버 주소 뒤에 경로를 이어 붙인다. "@"로 시작하는 경로면 실제 host가 바뀐다.
                f"http://127.0.0.1@127.0.0.1:{outside.server_port}/userinfo",
            ],
            check=True,
            timeout=60,
        )
    finally:
        relay.shutdown()
        outside.shutdown()
    assert relay.seen == {p: [KEY, KEY] for p in ("/file", "/to-self", "/moved", "/to-outside")}
    assert outside.seen == {p: [None, None] for p in ("/redirected", "/direct", "/userinfo")}


def test_default_relay_comes_from_env_then_file_then_localhost(monkeypatch, tmp_path):
    import poller

    monkeypatch.delenv("AI_OFFICE_RELAY_URL", raising=False)
    assert poller._default_relay_url(tmp_path) == "http://localhost:8000"
    (tmp_path / "relay_url").write_text("https://relay.example.com/\n", encoding="utf-8")
    assert poller._default_relay_url(tmp_path) == "https://relay.example.com"
    monkeypatch.setenv("AI_OFFICE_RELAY_URL", "https://other.example.com/")
    assert poller._default_relay_url(tmp_path) == "https://other.example.com"
