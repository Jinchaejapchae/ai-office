"""테스트가 이 컴퓨터의 실제 홈(바탕화면, API 키, 설정)을 읽거나 쓰지 않게 임시 홈을 쓴다."""

from __future__ import annotations

import pytest


@pytest.fixture(autouse=True)
def _temporary_home(tmp_path_factory, monkeypatch):
    home = tmp_path_factory.mktemp("home")
    (home / "Desktop").mkdir()
    monkeypatch.setenv("HOME", str(home))
