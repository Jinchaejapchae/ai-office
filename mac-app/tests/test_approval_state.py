"""맥 앱의 승인 카드 상태 판정(ApprovalState.swift)을 확인한다.

웹앱(ai-office-web/app.js)과 같은 규칙이어야 한다. macOS의 swiftc가 있을 때만 돌아간다.
"""

from __future__ import annotations

import json
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

SOURCES = Path(__file__).resolve().parents[1] / "Sources"

# 한 줄에 경우 하나: {"items": [...], "complete": bool, "now": ms, "presses": {id: {label, at, feed}}}
DRIVER = """
import Foundation

@main struct Driver {
    static func main() {
        while let line = readLine() {
            let c = try! JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
            let items = (c["items"] as! [[String: Any]]).map { i in
                ApprovalMessage(
                    id: i["id"] as! String, source: i["source"] as! String,
                    message: i["message"] as? String ?? "", reply: i["reply"] as? String ?? "",
                    status: i["status"] as? String ?? "", target: i["target"] as? String,
                    createdMs: i["created"] as! Int, repliedMs: i["replied"] as? Int ?? 0,
                    passed: i["passed"] as? Bool ?? false, cancelled: i["cancelled"] as? Bool ?? false,
                    hasExtras: i["extras"] as? Bool ?? false)
            }
            let presses = (c["presses"] as? [String: [String: Any]] ?? [:]).mapValues {
                ApprovalPress(label: $0["label"] as! String, atMs: $0["at"] as! Int, feedMs: $0["feed"] as! Int)
            }
            let views = ApprovalRules.views(
                items, presses: presses, historyComplete: c["complete"] as! Bool, nowMs: c["now"] as! Int)
            let out = Dictionary(uniqueKeysWithValues: views.map { ($0.itemID, "\\($0.kind.rawValue)|\\($0.label)") })
            print(String(data: try! JSONSerialization.data(withJSONObject: out), encoding: .utf8)!)
        }
    }
}
"""

REPO = "⚡ **로컬 작업 승인 대기** (`watchlist` · `ai-office/*` 전용 브랜치 · `push` 안 함)\n"
LOCAL = "⚡ **로컬 작업 승인 대기** (`격리 작업 폴더` · 결과 파일 채팅 첨부)\n"
PUBLISH = "🚀 **PR 올리기 대기** (`watchlist` · `ai-office/x`)\n"
MERGE = "🔀 **PR 머지 대기** (`watchlist` · `ai-office/x`)\n"


def numbered(text: str, number: str) -> str:
    """워커가 번호를 붙인 카드(worker/approval_ids.py banner_head)."""
    return text.replace("` · ", f"` · 작업 번호 `#{number}` · ", 1)


def build_driver(folder: Path) -> Path:
    driver, binary = folder / "Driver.swift", folder / "driver"
    driver.write_text(DRIVER, encoding="utf-8")
    subprocess.run(
        ["swiftc", "-parse-as-library", str(SOURCES / "ApprovalState.swift"), str(driver), "-o", str(binary)],
        check=True,
    )
    return binary


def card(text: str, at: int, id: str = "card", source: str = "claude") -> dict:
    return {"id": id, "source": source, "reply": text, "status": "done", "created": at - 500, "replied": at}


def say(text: str, at: int, **extra) -> dict:
    return {"id": f"say{at}", "source": "web", "message": text, "status": "done", "created": at, **extra}


def turn(reply: str, at: int, source: str = "claude", **extra) -> dict:
    """대표님 말(at)에 바로 만들어진 비서의 차례. 답은 5초 뒤."""
    return {"id": f"turn{at}", "source": source, "reply": reply, "created": at + 1,
            "status": "done" if reply else "pending", "replied": at + 5000 if reply else 0, **extra}


def case(*items: dict, complete: bool = True, now: int = 10**9, presses: dict | None = None) -> dict:
    return {"items": list(items), "complete": complete, "now": now, "presses": presses or {}}


T = 100_000
PRESS = {"card": {"label": "승인 · 바로 실행", "at": T, "feed": T}}
CASES = {
    "답이 없으면 버튼": (case(card(REPO, 1000)), {"card": "waiting|"}),
    "설명 글은 카드가 아님": (case(card("로컬 작업 승인 대기 버튼을 누르세요", 1000)), {}),
    "승인하고 워커가 답함": (case(card(REPO, 1000), say("@Claude 승인", T), turn("끝냈어요", T)), {"card": "done|승인"}),
    "워커가 아직 답하기 전": (case(card(REPO, 1000), say("@Claude 승인", T), turn("", T)), {"card": "sent|승인"}),
    "차례가 안 생긴 답": (case(card(REPO, 1000), say("@Claude 승인", T)), {"card": "waiting|"}),
    "다른 비서에게 한 답": (case(card(REPO, 1000), say("@Antigravity 승인", T), turn("네", T, "antigravity")), {"card": "waiting|"}),
    "답글로 한 승인": (case(card(REPO, 1000), say("@Claude 승인", T, extras=True), turn("네", T)), {"card": "waiting|"}),
    "취소된 차례": (case(card(REPO, 1000), say("@Claude 승인", T), turn("중지", T, cancelled=True)), {"card": "waiting|"}),
    "올려는 작업 승인이 아님": (case(card(REPO, 1000), say("@Claude 올려", T), turn("네", T)), {"card": "waiting|"}),
    "단계별 새 카드만 남음": (
        case(card(REPO, 1000), say("@Claude 승인", T), turn(PUBLISH, T), say("@Claude 올려", 2 * T), turn(MERGE, 2 * T)),
        {f"turn{2 * T}": "waiting|"},
    ),
    "비서별로 따로": (
        case(card(REPO, 1000), card(REPO, 2000, "agy", "antigravity"), say("@Claude 승인", T), turn("네", T)),
        {"card": "done|승인", "agy": "waiting|"},
    ),
    "코딩 작업이 먼저": (case(card(REPO, 1000), card(LOCAL, 2000, "local")), {"card": "waiting|", "local": "blocked|"}),
    "코딩 작업이 불확실하면 둘 다 잠금": (
        case(card(REPO, 1000), card(LOCAL, 2000, "local"), say("@Claude 승인", T)),
        {"card": "unclear|", "local": "unclear|"},
    ),
    "옛 대화를 다 보기 전": (case(card(LOCAL, 1000), complete=False), {"card": "checking|"}),
    "번호가 맞는 승인": (
        case(card(numbered(REPO, "k7q2m"), 1000), say("@Claude 승인 #K7Q2M", T), turn("끝냈어요", T)), {"card": "done|승인"}),
    "번호가 다른 승인": (
        case(card(numbered(REPO, "k7q2m"), 1000), say("@Claude 승인 #aaaaa", T), turn("실행하지 않았어요", T)), {"card": "waiting|"}),
    "번호 없는 카드에 번호로 한 답": (
        case(card(REPO, 1000), say("@Claude 승인 #aaaaa", T), turn("실행하지 않았어요", T)), {"card": "waiting|"}),
    "번호 카드에 번호 없이 한 답": (
        case(card(numbered(REPO, "k7q2m"), 1000), say("@Claude 승인", T), turn("끝냈어요", T)), {"card": "done|승인"}),
    "번호가 있으면 둘 다 누를 수 있음": (
        case(card(numbered(REPO, "k7q2m"), 1000), card(numbered(LOCAL, "aaaaa"), 2000, "local"),
             say("@Claude 승인 #aaaaa", T), turn("끝냈어요", T)),
        {"card": "waiting|", "local": "done|승인"}),
    "둘 다 번호가 있고 번호 없이 승인": (
        case(card(numbered(REPO, "k7q2m"), 1000), card(numbered(LOCAL, "aaaaa"), 2000, "local"),
             say("@Claude 승인", T), turn("끝냈어요", T)),
        {"card": "done|승인", "local": "waiting|"}),
    "한쪽을 처리하는 동안 다른 쪽은 잠금": (
        case(card(numbered(REPO, "k7q2m"), 1000), card(numbered(LOCAL, "aaaaa"), 2000, "local"),
             say("@Claude 승인 #k7q2m", T), turn("", T)),
        {"card": "sent|승인", "local": "busy|"}),
    "반대쪽도 잠금": (
        case(card(numbered(REPO, "k7q2m"), 1000), card(numbered(LOCAL, "aaaaa"), 2000, "local"),
             say("@Claude 승인 #aaaaa", T), turn("", T)),
        {"card": "busy|", "local": "sent|승인"}),
    "번호가 있으면 옛 대화를 기다리지 않음": (case(card(numbered(LOCAL, "aaaaa"), 1000), complete=False), {"card": "waiting|"}),
    "방금 누름": (case(card(REPO, 1000), now=T + 14_999, presses=PRESS), {"card": "sent|승인 · 바로 실행"}),
    "누른 답이 끝내 안 보임": (case(card(REPO, 1000), now=T + 15_000, presses=PRESS), {"card": "waiting|"}),
}


@pytest.mark.skipif(sys.platform != "darwin" or not shutil.which("swiftc"), reason="macOS swiftc 필요")
def test_approval_card_states(tmp_path):
    binary = build_driver(tmp_path)
    lines = "".join(json.dumps(c, ensure_ascii=False) + "\n" for c, _ in CASES.values())
    out = subprocess.run([str(binary)], input=lines, check=True, capture_output=True, text=True, timeout=60).stdout
    got = dict(zip(CASES, map(json.loads, out.splitlines()), strict=True))
    assert got == {name: want for name, (_, want) in CASES.items()}
