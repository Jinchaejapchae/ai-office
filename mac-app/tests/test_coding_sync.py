"""기기 사이 Coding ON/OFF 맞추기(CodingSync.swift)를 가짜 릴레이로 확인한다. macOS의 swiftc가 있을 때만 돌아간다."""

from __future__ import annotations

import shutil
import subprocess
import sys
from pathlib import Path

import pytest

SOURCES = Path(__file__).resolve().parents[1] / "Sources"

DRIVER = """
import Foundation

@MainActor final class Relay {
    var mode = CodingMode(on: false, rev: 0)
    var failure: Error? = nil
    var beforeReply: () -> Void = {}
    var posts = 0
    var lostReply = false
    func set(_ m: CodingMode) -> CodingMode { var next = m; next.rev = (mode.rev ?? 0) + 1; mode = next; return next }
}

@MainActor final class Device {
    let sync = CodingSync()
    var mode = CodingMode(on: false, target: "muse_team", repo: "A")
    var notes: [String] = []
    var off: Int? = nil
    init(_ relay: Relay, _ id: String) {
        mode.device_id = id
        mode.platform = "mac"
        sync.retryNanoseconds = 120_000_000
        sync.current = { self.mode }
        sync.apply = { m in
            self.mode.on = m.on
            if let t = m.target { self.mode.target = t }
            if let r = m.repo { self.mode.repo = r }
        }
        sync.notify = { self.notes.append($0) }
        sync.savedOff = { self.off }
        sync.saveOff = { self.off = $0 }
        sync.post = { m in
            relay.posts += 1
            try Task.checkCancellation()  // URLSession처럼 취소된 Task에서는 보내지 못한다
            if relay.lostReply { relay.lostReply = false; _ = relay.set(m); throw URLError(.timedOut) }
            if let f = relay.failure { throw f }
            if m.base_rev != relay.mode.rev, m.on || (m.undo == true && m.device_id != relay.mode.device_id) { return CodingReply(ok: false, coding_mode: relay.mode) }
            let saved = relay.set(m)
            await Task.yield()
            relay.beforeReply()
            return CodingReply(ok: true, coding_mode: saved)
        }
    }
    func feed(_ m: CodingMode?) { sync.receive(m) { CodingMode(on: true) } }
    func turn(_ on: Bool) { mode.on = on; sync.changed() }
}

// 느린 GitHub 맥에서도 순서가 바뀌지 않게, 적힌 시간의 4배를 기다린다(재시도 간격도 30ms의 4배).
@MainActor func settle(_ ms: UInt64 = 20) async { try? await Task.sleep(nanoseconds: ms * 4_000_000) }
func check(_ name: String, _ ok: Bool) { print((ok ? "ok " : "FAIL ") + name) }

@main struct Driver {
    @MainActor static func main() async {
        let relay = Relay()
        let mac = Device(relay, "mac-1"), other = Device(relay, "mac-2")
        mac.feed(relay.mode); other.feed(relay.mode)
        mac.mode.repo = "B"; mac.turn(true); await settle()
        let stale = CodingMode(on: false, rev: 0)
        mac.feed(stale)
        check("늦게 온 옛 피드는 무시", mac.mode.on)
        other.feed(relay.mode)
        check("켜짐과 저장소가 함께 옮겨감", other.mode.on && other.mode.repo == "B" && relay.posts == 1)
        other.turn(false); await settle(); mac.feed(relay.mode)
        check("다른 기기에서 끄면 꺼지고 알림", !mac.mode.on && mac.notes == ["다른 맥에서 Coding을 껐습니다"])

        for i in 0..<7 { mac.turn(i % 2 == 0) }
        await settle()
        check("여러 번 눌러도 마지막 상태", mac.mode.on && relay.mode.on)

        // 보내는 동안 다른 기기가 바꾸고 그 피드가 먼저 온다
        relay.beforeReply = { relay.beforeReply = {}; mac.feed(relay.set(CodingMode(on: false, platform: "web"))) }
        mac.mode.target = "claude"; mac.turn(true); await settle()
        check("보내는 동안 온 변경을 따름", !mac.mode.on)

        relay.failure = URLError(.notConnectedToInternet)
        mac.turn(true); await settle()
        check("켜기를 못 전하면 되돌림", !mac.mode.on && !relay.mode.on)
        relay.failure = nil
        await settle(80)
        check("켜기는 나중에 다시 보내지 않음", !relay.mode.on && !mac.mode.on)

        relay.failure = URLError(.notConnectedToInternet)
        mac.turn(true); await settle(5)
        relay.failure = nil
        mac.feed(relay.set(CodingMode(on: true, device_id: "phone", platform: "iphone")))
        await settle(80)
        check("실패한 켜기를 되돌리다 다른 기기의 켜기를 끄지 않음", mac.mode.on && relay.mode.on)
        mac.turn(false); await settle()

        // 되돌리는 끄기가 나가기 전에 다른 기기가 켰는데, 그 피드를 아직 못 받았다
        relay.failure = URLError(.notConnectedToInternet)
        mac.turn(true); await settle(5)
        relay.failure = nil
        _ = relay.set(CodingMode(on: true, device_id: "phone", platform: "iphone"))
        await settle(80)
        check("피드를 못 받았어도 다른 기기의 켜기를 끄지 않음", mac.mode.on && relay.mode.on)

        // 못 전한 끄기 뒤에 켜기를 누르면 끄기는 잊는다
        relay.failure = URLError(.notConnectedToInternet)
        mac.turn(false); await settle(5); mac.turn(true); await settle(5)
        check("켜기를 누르면 못 전한 끄기는 잊음", mac.mode.on && mac.off == nil)
        relay.failure = nil

        // 저장소를 연달아 바꾸는 사이 다른 기기가 껐다
        _ = relay.set(CodingMode(on: false, device_id: "phone", platform: "iphone"))
        mac.mode.repo = "C"; mac.sync.changed(); await Task.yield(); mac.mode.repo = "D"; mac.sync.changed()
        await settle(80)
        check("연달아 바꿔도 다른 기기의 끄기를 덮지 않음", !relay.mode.on && !mac.mode.on)

        // 답을 잃은 켜기 뒤 바로 앱을 다시 켰다
        relay.lostReply = true
        mac.turn(true); await settle(5)
        let again = Device(relay, "mac-1")
        again.off = mac.off
        mac.sync.reset()
        again.feed(relay.mode); await settle()
        check("되돌린 켜기는 다시 켜도 꺼짐", !again.mode.on && !relay.mode.on)
        mac.feed(relay.mode)

        relay.lostReply = true
        mac.turn(true); await settle(5)
        check("답을 못 받은 켜기는 꺼진 것으로 봄", !mac.mode.on && relay.mode.on)
        await settle(80)
        check("서버에 켜졌어도 다시 끔", !relay.mode.on)

        _ = relay.set(CodingMode(on: false, target: "antigravity", platform: "web"))
        mac.turn(true); await settle()
        check("다른 기기가 먼저 바꿨으면 켜지 않고 따름", !mac.mode.on && mac.mode.target == "antigravity")

        mac.turn(true); await settle()
        relay.failure = URLError(.notConnectedToInternet)
        mac.turn(false); await settle(); mac.feed(relay.mode)
        check("끄기를 못 전해도 이 기기는 꺼짐", !mac.mode.on && relay.mode.on)
        let relaunched = Device(relay, "mac-1")
        relaunched.off = mac.off
        relaunched.feed(relay.mode)
        check("다시 켜도 못 전한 끄기를 지킴", !relaunched.mode.on)
        relaunched.sync.reset()
        relay.failure = nil
        await settle(80)
        check("연결되면 끄기를 전함", !relay.mode.on)

        mac.turn(true); await settle()
        relay.failure = URLError(.notConnectedToInternet)
        mac.turn(false); await settle()
        mac.feed(relay.set(CodingMode(on: false, platform: "web")))
        mac.turn(true); await settle()
        check("못 전하는 동안 다른 기기가 끈 것도 기억", !mac.mode.on)
        relay.failure = nil
        await settle(80)

        relay.failure = CodingSyncError(status: 422, detail: "x")
        mac.turn(false); await settle()
        let refused = relay.posts
        await settle(80)
        check("서버가 거절하면 그만 보냄", relay.posts == refused)
        relay.failure = nil

        mac.turn(true); await settle()
        mac.sync.reset()
        check("방을 바꾸면 꺼짐", !mac.mode.on && relay.mode.on)
        mac.feed(CodingMode(on: false, rev: 0))
        check("새 방에 번지지 않음", !mac.mode.on)

        // 앞 방에 보낸 요청의 답이 늦게 온다
        mac.sync.reset(); mac.feed(relay.mode)
        let family = CodingMode(on: false, rev: 0)
        relay.beforeReply = { relay.beforeReply = {}; mac.sync.reset(); mac.feed(family) }
        mac.turn(true); await settle()
        check("늦은 답이 새 방을 바꾸지 않음", !mac.mode.on && mac.sync.remote == family)

        let old = Device(relay, "mac-3"), before = relay.posts
        old.feed(nil)
        check("예전 릴레이면 저장해 둔 값", old.mode.on)
        let upgraded = Device(relay, "mac-4")
        upgraded.feed(nil); upgraded.feed(CodingMode(on: false, rev: 0))
        check("켜 둔 채 릴레이가 바뀌면 서버를 따름", !upgraded.mode.on)
        old.turn(false); old.feed(nil); await settle()
        check("예전 릴레이에는 보내지 않음", !old.mode.on && relay.posts == before)
    }
}
"""


@pytest.mark.skipif(sys.platform != "darwin" or not shutil.which("swiftc"), reason="macOS swiftc 필요")
def test_coding_sync(tmp_path):
    driver, binary = tmp_path / "Driver.swift", tmp_path / "driver"
    driver.write_text(DRIVER, encoding="utf-8")
    subprocess.run(
        ["swiftc", "-parse-as-library", str(SOURCES / "CodingSync.swift"), str(driver), "-o", str(binary)], check=True)
    lines = subprocess.run([str(binary)], check=True, capture_output=True, text=True, timeout=60).stdout.splitlines()
    assert len(lines) == 26 and all(line.startswith("ok ") for line in lines), "\n".join(lines)
