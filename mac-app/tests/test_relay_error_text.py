"""맥 앱이 인증서 오류를 쉬운 문구로 바꿔 보여 주는지 확인한다.

RelayErrorText.swift를 실제 URLSession으로 돌린다. 연결을 가로채는 Wi-Fi 대신 로컬 서버가
믿을 수 없는(자체 서명) 인증서를 내민다. macOS의 swiftc가 있을 때만 돌아간다.
"""

from __future__ import annotations

import shutil
import socket
import ssl
import subprocess
import sys
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

import pytest

SOURCES = Path(__file__).resolve().parents[1] / "Sources"

DRIVER = """
import Foundation

@main struct Driver {
    static func main() async {
        for raw in CommandLine.arguments.dropFirst() {
            do {
                _ = try await URLSession.shared.data(for: URLRequest(url: URL(string: raw)!, timeoutInterval: 10))
                print("OK")
            } catch {
                let text = RelayErrorText.message(for: error)
                print(text == RelayErrorText.blockedNetwork ? "BLOCKED"
                      : text == error.localizedDescription ? "SYSTEM" : "OTHER")
            }
        }
    }
}
"""


@pytest.mark.skipif(
    sys.platform != "darwin" or not shutil.which("swiftc") or not shutil.which("openssl"),
    reason="macOS swiftc와 openssl 필요",
)
def test_only_certificate_errors_get_the_network_hint(tmp_path):
    driver = tmp_path / "Driver.swift"
    driver.write_text(DRIVER, encoding="utf-8")
    binary = tmp_path / "driver"
    subprocess.run(
        ["swiftc", "-parse-as-library", str(SOURCES / "RelayErrorText.swift"), str(driver), "-o", str(binary)],
        check=True,
    )
    cert, key = tmp_path / "cert.pem", tmp_path / "key.pem"
    subprocess.run(
        ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=gateway.invalid",
         "-keyout", str(key), "-out", str(cert)],
        check=True, capture_output=True,
    )
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(cert, key)
    server = HTTPServer(("127.0.0.1", 0), BaseHTTPRequestHandler)
    server.socket = ctx.wrap_socket(server.socket, server_side=True)
    server.handle_error = lambda *args: None
    threading.Thread(target=server.serve_forever, daemon=True).start()
    with socket.socket() as closed:  # 묶어만 두고 듣지 않는 포트: 연결 거부
        closed.bind(("127.0.0.1", 0))
        try:
            out = subprocess.run(
                [str(binary), f"https://127.0.0.1:{server.server_port}/", f"http://127.0.0.1:{closed.getsockname()[1]}/"],
                check=True, capture_output=True, text=True, timeout=60,
            ).stdout.split()
        finally:
            server.shutdown()
    assert out == ["BLOCKED", "SYSTEM"]
