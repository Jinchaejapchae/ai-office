"""Tests for per-room GitHub Skills & MCP store (catalog, GitHub SKILL.md fetch, toggle, delete, pending propagation)."""

from __future__ import annotations

import hashlib
import re
import sys
from pathlib import Path

from fastapi.testclient import TestClient

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import main  # noqa: E402


def _make_client(monkeypatch, tmp_path):
    monkeypatch.setenv("RELAY_SHARED_KEY", "test-admin-key-123456")
    monkeypatch.setenv("ALLOWED_EMAILS", "lee@gmail.com")
    monkeypatch.setenv("STATE_PATH", str(tmp_path / "state.json"))
    main.store.path = tmp_path / "state.json"
    main.store.state = main._ensure_state({})
    return TestClient(main.app)


def test_skills_catalog_install_toggle_delete_and_isolation(monkeypatch, tmp_path):
    client = _make_client(monkeypatch, tmp_path)
    admin_hdr = {"X-API-Key": "test-admin-key-123456"}

    # Create wife room to verify per-room isolation & agent-key blocking
    r_room = client.post("/api/admin/rooms", json={"owner_email": "wife@gmail.com"}, headers=admin_hdr)
    assert r_room.status_code == 200
    wife_owner = {"X-API-Key": r_room.json()["owner_api_key"]}
    wife_agent = {"X-API-Key": r_room.json()["agent_api_key"]}

    # Unauthenticated rejected
    assert client.get("/api/chat/skills").status_code == 401

    # Catalog lists curated skills & MCPs
    r0 = client.get("/api/chat/skills", headers=admin_hdr)
    assert r0.status_code == 200
    body0 = r0.json()
    assert len(body0["catalog"]) >= 8
    assert any(item["kind"] == "skill" for item in body0["catalog"])
    assert any(item["kind"] == "mcp" for item in body0["catalog"])
    assert body0["installed"] == []

    # Agent key cannot install skills
    assert client.post(
        "/api/chat/skills/install",
        json={"catalog_id": body0["catalog"][0]["id"]},
        headers=wife_agent,
    ).status_code == 403

    # Mock GitHub SKILL.md fetcher so tests run offline deterministically
    async def fake_fetch(url_or_repo: str) -> dict:
        if "evil.example" in url_or_repo:
            raise main.HTTPException(status_code=422, detail="GitHub 주소만 허용됩니다")
        return {
            "id": "gh-owner-cool-skill",
            "name": "Cool Research Skill",
            "description": "심층 리서치 요약 스킬",
            "instructions": "항상 3단계 근거와 출처를 정리해 답한다.",
            "source_url": "https://github.com/owner/cool-skill",
            "kind": "skill",
        }

    monkeypatch.setattr(main, "fetch_github_skill", fake_fetch)

    # Install curated skill in wife room
    curated_skill_id = next(item["id"] for item in body0["catalog"] if item["kind"] == "skill")
    r_cat = client.post(
        "/api/chat/skills/install",
        json={"catalog_id": curated_skill_id},
        headers=wife_owner,
    )
    assert r_cat.status_code == 200, r_cat.text
    assert r_cat.json()["skill"]["enabled"] is True

    # Install custom GitHub URL in wife room
    r_gh = client.post(
        "/api/chat/skills/install",
        json={"github_url": "https://github.com/owner/cool-skill"},
        headers=wife_owner,
    )
    assert r_gh.status_code == 200, r_gh.text
    assert r_gh.json()["skill"]["name"] == "Cool Research Skill"

    # Lee room stays isolated (still 0 installed)
    assert client.get("/api/chat/skills", headers=admin_hdr).json()["installed"] == []
    assert len(client.get("/api/chat/skills", headers=wife_owner).json()["installed"]) == 2

    # Pending items in wife room carry enabled skills
    send_r = client.post(
        "/api/chat/send",
        json={"message": "@안티그래비티 조사해줘", "participants": ["muse", "antigravity"], "mode": "free", "mention_only": True},
        headers=wife_owner,
    )
    assert send_r.status_code == 200
    pend = client.get("/api/chat/pending?source=antigravity", headers=admin_hdr)
    assert pend.status_code == 200
    items = pend.json()["items"]
    assert len(items) == 1
    active_names = [sk["name"] for sk in items[0].get("active_skills", [])]
    assert "Cool Research Skill" in active_names

    # Toggle off removes from active_skills
    r_tog = client.post(
        "/api/chat/skills/toggle",
        json={"id": "gh-owner-cool-skill", "enabled": False},
        headers=wife_owner,
    )
    assert r_tog.status_code == 200
    assert r_tog.json()["enabled"] is False
    pend2 = client.get("/api/chat/pending?source=antigravity", headers=admin_hdr)
    active_names2 = [sk["name"] for sk in pend2.json()["items"][0].get("active_skills", [])]
    assert "Cool Research Skill" not in active_names2

    # Delete removes from installed
    r_del = client.delete("/api/chat/skills/gh-owner-cool-skill", headers=wife_owner)
    assert r_del.status_code == 200
    assert len(client.get("/api/chat/skills", headers=wife_owner).json()["installed"]) == 1


def test_parse_github_skill_urls_rejects_non_github():
    urls = main._candidate_github_raw_urls("https://github.com/anthropics/skills/blob/main/skills/pdf/SKILL.md")
    assert urls[0] == "https://raw.githubusercontent.com/anthropics/skills/main/skills/pdf/SKILL.md"

    repo_urls = main._candidate_github_raw_urls("obra/superpowers")
    assert any("raw.githubusercontent.com/obra/superpowers/main/SKILL.md" in u for u in repo_urls)

    for bad in ("http://127.0.0.1:8000/secret", "https://evil.example.com/SKILL.md", "file:///etc/passwd"):
        try:
            main._candidate_github_raw_urls(bad)
            raise AssertionError(f"Should reject {bad}")
        except main.HTTPException as exc:
            assert exc.status_code == 422


def test_flow_nano_banana_curated_skill_and_prompt_budget(monkeypatch, tmp_path):
    client = _make_client(monkeypatch, tmp_path)
    admin_hdr = {"X-API-Key": "test-admin-key-123456"}

    catalog = client.get("/api/chat/skills", headers=admin_hdr).json()["catalog"]
    flow_skill = next((item for item in catalog if item["id"] == "skill-flow-nano-banana"), None)
    assert flow_skill is not None
    assert flow_skill["kind"] == "skill"
    assert len(flow_skill["instructions"]) <= 500
    assert "Nano Banana 3" in flow_skill["instructions"]
    assert "브라우저 봇" in flow_skill["instructions"]

    r_inst = client.post(
        "/api/chat/skills/install",
        json={"catalog_id": "skill-flow-nano-banana"},
        headers=admin_hdr,
    )
    assert r_inst.status_code == 200, r_inst.text
    assert r_inst.json()["skill"]["id"] == "skill-flow-nano-banana"

    send_r = client.post(
        "/api/chat/send",
        json={"message": "@안티그래비티 Flow 프롬프트 팩 만들어줘", "participants": ["antigravity"], "mode": "free", "mention_only": True},
        headers=admin_hdr,
    )
    assert send_r.status_code == 200
    pend = client.get("/api/chat/pending?source=antigravity", headers=admin_hdr).json()["items"]
    assert any(sk["id"] == "skill-flow-nano-banana" for sk in pend[0].get("active_skills", []))


def test_added_skills_are_pinned_and_fit_the_prompt():
    for skill_id in ("skill-creator", "skill-webapp-testing", "skill-systematic-debugging", "skill-web-design-guidelines"):
        item = main._CURATED_BY_ID[skill_id]
        assert re.search(r"/(tree|blob)/[0-9a-f]{40}/", item["source_url"]), skill_id
        assert len(item["instructions"]) <= 500, skill_id  # the worker cuts the rest
    assert sum("obra/superpowers" in item["source_url"] for item in main.CURATED_SKILLS_CATALOG) == 1


def test_web_design_rules_copy_matches_the_pinned_original():
    rules = Path(__file__).resolve().parents[2] / "skills" / "web-design-guidelines" / "command.md"
    assert hashlib.sha256(rules.read_bytes()).hexdigest() == (
        "d246b026f4f29b5823a9cc857f9edf3d2507002e055e32040cadeaf3b38e0234"
    )


def test_every_enabled_skill_is_active_and_curated_text_stays_current(monkeypatch, tmp_path):
    _make_client(monkeypatch, tmp_path)
    installed = [{**item, "enabled": True} for item in main.CURATED_SKILLS_CATALOG]
    for rec in installed:
        if rec["id"] == "skill-systematic-debugging":
            rec["instructions"] = "예전 지침"
    installed[0]["enabled"] = False
    installed.append({"id": "gh-mine", "name": "Mine", "instructions": "설치 당시 내용", "enabled": True})
    main.store.state["room_skills"]["lee"] = installed

    active = {sk["id"]: sk["instructions"] for sk in main.room_active_skills("lee")}
    assert len(active) == len(installed) - 1
    assert installed[0]["id"] not in active
    assert active["skill-systematic-debugging"] == main._CURATED_BY_ID["skill-systematic-debugging"]["instructions"]
    assert active["gh-mine"] == "설치 당시 내용"
