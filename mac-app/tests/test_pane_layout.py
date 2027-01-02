"""좁은 창에서 패널을 줄이고 숨기는 규칙(PaneLayout.swift)을 확인한다. macOS의 swiftc가 있을 때만 돌아간다."""

from __future__ import annotations

import json
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

SOURCES = Path(__file__).resolve().parents[1] / "Sources"

# 한 줄에 경우 하나: [창 폭, 세션 켬, 작업 패널 켬, 방금 연 패널(0 없음, 1 세션, 2 작업), 세션 폭, 작업 폭]
DRIVER = """
import Foundation

@main struct Driver {
    static func main() {
        while let line = readLine() {
            let c = try! JSONDecoder().decode([Double].self, from: Data(line.utf8))
            let front: PaneLayout.Pane? = c[3] == 1 ? .sessions : (c[3] == 2 ? .workspace : nil)
            let v = PaneLayout.visible(PaneLayout.room(c[0]), sessions: c[1] == 1, workspace: c[2] == 1, front: front)
            let w = PaneLayout.widths(window: c[0], visible: v, sessions: c[4], workspace: c[5])
            print("[\\(v.sessions ? 1 : 0),\\(v.workspace ? 1 : 0),\\(v.workspaceCovers ? 1 : 0),\\(w.sessions),\\(w.chat),\\(w.workspace)]")
        }
    }
}
"""


@pytest.fixture(scope="module")
def run(tmp_path_factory):
    if sys.platform != "darwin" or not shutil.which("swiftc"):
        pytest.skip("macOS의 swiftc가 필요하다")
    d = tmp_path_factory.mktemp("pane")
    (d / "Driver.swift").write_text(DRIVER, encoding="utf-8")
    subprocess.run(["swiftc", "-parse-as-library", str(SOURCES / "PaneLayout.swift"), str(d / "Driver.swift"),
                    "-o", str(d / "driver")], check=True)

    def go(cases):
        out = subprocess.run([str(d / "driver")], input="\n".join(map(json.dumps, cases)) + "\n",
                             capture_output=True, text=True, check=True).stdout
        return [json.loads(line) for line in out.splitlines()]

    return go


def test_narrow_window_keeps_chat_and_sessions(run):
    # (창 폭, 방금 연 패널) -> [세션, 작업 패널, 덮기, 세션 폭, 대화 폭, 작업 폭]
    cases = {
        (1180, 0): [1, 1, 0, 225, 503, 440],  # 넓으면 예전 그대로
        (1000, 0): [1, 1, 0, 225, 380, 383],  # 작업 패널부터 줄인다
        (902, 0): [1, 1, 0, 190, 380, 320],
        (901, 0): [1, 0, 0, 225, 670, 0],  # 다 못 들어가면 작업 패널을 숨긴다
        (853, 2): [0, 1, 0, 0, 407, 440],  # 직접 열면 세션 목록 대신 보인다
        (705, 2): [1, 0, 1, 225, 474, 0],  # 더 좁으면 대화 위에 덮는다
        (520, 0): [1, 0, 0, 194, 320, 0],
    }
    out = run([[w, 1, 1, front, 225, 440] for w, front in cases])
    assert out == list(cases.values())


def test_columns_always_fill_the_window_exactly(run):
    cases = [[w, s, k, f, sw, ww]
             for w in range(520, 1700, 7) for s in (0, 1) for k in (0, 1) for f in (0, 1, 2)
             for sw, ww in ((190, 320), (225, 440), (320, 720))]
    for case, (s, k, _, sess, chat, work) in zip(cases, run(cases), strict=True):
        total = chat + (sess + 6 if s else 0) + (work + 6 if k else 0)
        assert total == case[0], case
        assert chat >= (380 if k else 320), case
