"""assistant_status 테스트. pytest 없이도 돌도록 unittest로 쓴다.

python3 -m unittest discover -s worker -p test_assistant_status.py
"""

from __future__ import annotations

import unittest
from unittest import mock

import assistant_status as status
import auto_responder

ORDERS = {
    "muse": ["claude", "gemini"],
    "claude": ["claude"],
    "gemini": ["gemini", "gemini_api"],
    "antigravity": ["agy", "claude"],
}


class ConnectionStatusTest(unittest.TestCase):
    def setUp(self) -> None:
        # 실제 키 파일·키체인·로컬 서버를 건드리지 않는다.
        self.order = mock.patch.object(auto_responder, "order_for", side_effect=lambda s, room="lee": ORDERS.get(s, []))
        self.order.start()
        self.addCleanup(self.order.stop)

    def test_installed_backend_alone_is_unknown(self) -> None:
        got = status.connection_statuses(available={"claude"})
        self.assertEqual(got, {"muse": "unknown", "gemini": "fail", "claude": "unknown", "antigravity": "unknown"})

    def test_successful_last_reply_is_ok(self) -> None:
        got = status.connection_statuses(["claude"], available={"claude"}, last_ok={"claude": True})
        self.assertEqual(got, {"claude": "ok"})

    def test_failed_last_reply_is_fail(self) -> None:
        got = status.connection_statuses(["claude"], available={"claude"}, last_ok={"claude": False})
        self.assertEqual(got, {"claude": "fail"})

    def test_missing_backend_wins_over_old_success(self) -> None:
        got = status.connection_statuses(["gemini"], available=set(), last_ok={"gemini": True})
        self.assertEqual(got, {"gemini": "fail"})

    def test_fallback_backend_counts(self) -> None:
        got = status.connection_statuses(["gemini"], available={"gemini_api"})
        self.assertEqual(got, {"gemini": "unknown"})

    def test_extra_agent_profile(self) -> None:
        agent = next(iter(auto_responder.EXTRA_AGENT_IDS))
        with mock.patch.dict(ORDERS, {agent: ["profile"]}):
            got = status.connection_statuses([agent], available={f"profile:{agent}"}, last_ok={agent: True})
        self.assertEqual(got, {agent: "ok"})

    def test_relay_only_agent_is_unknown(self) -> None:
        agent = next(iter(auto_responder.EXTRA_AGENT_IDS))
        got = status.connection_statuses([agent], available={"claude"}, last_ok={agent: True})
        self.assertEqual(got, {agent: "unknown"})

    def test_unknown_name_is_unknown(self) -> None:
        got = status.connection_statuses(["nobody"], available={"claude"}, last_ok={"nobody": True})
        self.assertEqual(got, {"nobody": "unknown"})

    def test_detection_error_is_unknown(self) -> None:
        with mock.patch.object(auto_responder, "detect_backends", side_effect=OSError("boom")):
            got = status.connection_statuses(["claude", "gemini"], last_ok={"gemini": False})
        self.assertEqual(got, {"claude": "unknown", "gemini": "fail"})

    def test_detects_backends_when_not_given(self) -> None:
        with mock.patch.object(auto_responder, "detect_backends", return_value={"claude": "/x/claude"}) as detect:
            got = status.connection_statuses(["claude", "gemini"])
        detect.assert_called_once_with()
        self.assertEqual(got, {"claude": "unknown", "gemini": "fail"})


if __name__ == "__main__":
    unittest.main()
