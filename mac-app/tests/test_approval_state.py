"""맥 앱의 승인 카드 상태 판정(ApprovalState.swift)을 확인한다. macOS의 swiftc가 있을 때만 돌아간다."""

from __future__ import annotations

import json
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

SOURCES = Path(__file__).resolve().parents[1] / "Sources"

# 한 줄에 경우 하나: {"approvals": [...릴레이가 보내는 그대로], "presses": {작업 번호: 누른 때}}. 지금은 100_000.
DRIVER = """
import Foundation

struct Case: Codable { let approvals: [Approval]; let presses: [String: Int]; let texts: [String]? }
@main struct Driver {
    static func main() {
        while let line = readLine() {
            let c = try! JSONDecoder().decode(Case.self, from: Data(line.utf8))
            if let texts = c.texts {
                print(String(data: try! JSONEncoder().encode(texts.map(ApprovalRules.withoutTaskID)), encoding: .utf8)!)
                continue
            }
            var presses = c.presses.mapValues { ApprovalPress(label: "승인", atMs: $0) }
            let views = ApprovalRules.views(c.approvals, presses: &presses, nowMs: 100_000)
            let out = views.map { [$0.approval.id, $0.kind.rawValue, $0.label, $0.action.command(accept: true), $0.action.command(accept: false)] }
            print(String(data: try! JSONEncoder().encode([out, [presses.keys.sorted()]]), encoding: .utf8)!)
        }
    }
}
"""


def task(id: str = "k7q2m", action: str = "work", busy: bool = False, source: str = "claude") -> dict:
    return {"id": id, "item_id": f"item-{id}", "session_id": "default", "source": source, "action": action,
            "scope": "Repo", "local": False, "busy": busy}


NOW = 100_000
# 이름: (approvals, presses, 기대하는 화면, 남는 누름)
CASES = {
    "없음": ([], {}, [], []),
    "기다림": ([task()], {}, [["k7q2m", "waiting", "", "승인", "취소"]], []),
    "단계별 명령": ([task("aaaaa", "publish"), task("bbbbb", "merge")], {},
               [["aaaaa", "waiting", "", "올려", "유지"], ["bbbbb", "waiting", "", "머지", "유지"]], []),
    "다른 말에 답하는 중": ([task(busy=True)], {}, [["k7q2m", "busy", "", "승인", "취소"]], []),
    "방금 누름": ([task()], {"k7q2m": NOW - 14_999}, [["k7q2m", "sent", "승인", "승인", "취소"]], ["k7q2m"]),
    "누른 답을 오래 처리하는 중": ([task(busy=True)], {"k7q2m": 0}, [["k7q2m", "sent", "승인", "승인", "취소"]], ["k7q2m"]),
    "답이 끝났는데 아직 기다림": ([task()], {"k7q2m": NOW - 15_000}, [["k7q2m", "waiting", "", "승인", "취소"]], []),
    "한쪽을 누르면 다른 쪽은 잠금": ([task(busy=True), task("aaaaa", busy=True)], {"k7q2m": NOW},
                        [["k7q2m", "sent", "승인", "승인", "취소"], ["aaaaa", "busy", "", "승인", "취소"]], ["k7q2m"]),
    "릴레이가 알려 주기 전에도 같은 비서만 잠금": (
        [task(), task("aaaaa"), task("bbbbb", source="antigravity")], {"k7q2m": NOW},
        [["k7q2m", "sent", "승인", "승인", "취소"], ["aaaaa", "busy", "", "승인", "취소"],
         ["bbbbb", "waiting", "", "승인", "취소"]], ["k7q2m"]),
    "모르는 종류는 보이지 않음": ([task(action="deploy"), task("aaaaa")], {}, [["aaaaa", "waiting", "", "승인", "취소"]], []),
}


# worker/test_approval_ids.py test_split_id_forms와 같은 글
WORDS = {"승인 #k7q2m": "승인", "승인 #K7Q2M": "승인", "승인 (#k7q2m)": "승인", "승인 `#k7q2m`": "승인", "승인 작업 번호 #k7q2m": "승인",
         "승인(작업 번호 `#k7q2m`)": "승인", "승인 #k7q2m!": "승인", "승인": "승인", "#k7q2m": "#k7q2m", "PR 머지 #213": "PR 머지 #213"}


@pytest.mark.skipif(sys.platform != "darwin" or not shutil.which("swiftc"), reason="macOS swiftc 필요")
def test_approval_card_states(tmp_path):
    driver, binary = tmp_path / "Driver.swift", tmp_path / "driver"
    driver.write_text(DRIVER, encoding="utf-8")
    subprocess.run(
        ["swiftc", "-parse-as-library", str(SOURCES / "ApprovalState.swift"), str(driver), "-o", str(binary)], check=True)
    lines = "".join(json.dumps({"approvals": a, "presses": p}) + "\n" for a, p, _, _ in CASES.values())
    lines += json.dumps({"approvals": [], "presses": {}, "texts": list(WORDS)}) + "\n"
    out = subprocess.run([str(binary)], input=lines, check=True, capture_output=True, text=True, timeout=60).stdout
    *states, words = map(json.loads, out.splitlines())
    got = dict(zip(CASES, states, strict=True))
    assert got == {name: [views, [left]] for name, (_, _, views, left) in CASES.items()}
    assert dict(zip(WORDS, words, strict=True)) == WORDS
