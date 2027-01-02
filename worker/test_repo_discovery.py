"""브리지의 저장소 목록은 캐시 없이 부를 때마다 새로 훑는다는 것을 지키는 테스트.

python3 -m unittest discover -s worker -p test_repo_discovery.py
"""

from __future__ import annotations

import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import claude_bridge as bridge


class RepoDiscoveryRefreshTest(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()

    def _make_repo(self, *parts: str) -> Path:
        repo = self.root.joinpath(*parts)
        (repo / ".git").mkdir(parents=True)
        return repo

    def test_added_repo_shows_on_next_call(self) -> None:
        self._make_repo("first")
        self.assertEqual(set(bridge.discover_repos([self.root])), {"first"})
        self._make_repo("second")
        self.assertEqual(set(bridge.discover_repos([self.root])), {"first", "second"})

    def test_removed_repo_disappears_on_next_call(self) -> None:
        repo = self._make_repo("gone")
        self.assertIn("gone", bridge.discover_repos([self.root]))
        (repo / ".git").rmdir()
        self.assertNotIn("gone", bridge.discover_repos([self.root]))

    def test_search_roots_setting_is_read_on_each_call(self) -> None:
        self._make_repo("a", "in-a")
        self._make_repo("b", "in-b")
        for folder, name in (("a", "in-a"), ("b", "in-b")):
            with mock.patch.dict(os.environ, {"AI_OFFICE_REPOS_DIR": str(self.root / folder)}):
                self.assertEqual(set(bridge.discover_repos()), {name})

    def test_added_repo_shows_without_passing_roots(self) -> None:
        # 실제 호출 경로: 검색 위치를 넘기지 않고, 설정도 그대로다.
        self._make_repo("first")
        with mock.patch.dict(os.environ, {"AI_OFFICE_REPOS_DIR": str(self.root)}):
            self.assertEqual(set(bridge.discover_repos()), {"first"})
            self._make_repo("second")
            self.assertEqual(set(bridge.discover_repos()), {"first", "second"})


if __name__ == "__main__":
    unittest.main()
