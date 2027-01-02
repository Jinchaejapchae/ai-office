"""An approval answer only works on the card whose 작업 번호 it carries."""

from __future__ import annotations

import re
import sys
import time
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import approval_ids  # noqa: E402
import auto_responder  # noqa: E402
import claude_bridge as bridge  # noqa: E402
import local_task_runner as runner  # noqa: E402
import poller  # noqa: E402

# APPROVAL_BANNER_RE in the web app, which the Mac app copies.
CLIENT_RE = re.compile(r"\*\*(로컬 작업 승인 대기|PR 올리기 대기|PR 머지 대기)\*\*\s*\(`([^`]+)`")
ID_RE = re.compile(r"작업 번호 `#([0-9a-z]{5})`")


def _item(text: str, **extra) -> dict:
    return {"id": "m1", "room": "lee", "session_id": "s1", "source": "claude", "is_owner_direct": True,
            "answer_senders": ["web"], "answer_to": [text], **extra}


def _repo(key_file: Path, tmp_path: Path, name: str, kind: str = "work") -> str:
    return bridge.save_pending_work(
        "lee:s1:claude",
        {"kind": kind, "repo_name": name, "repo_path": str(tmp_path), "branch": "ai-office/x",
         "user_prompt": f"do {name}", "original_request": name, "pr_url": "https://example.test/1"},
        pending_file=key_file,
    )


def _answer(text: str, key_file: Path, ran: list, **extra) -> str | None:
    item = _item(text, **extra)
    key = bridge.pending_work_key(item, "claude")
    return bridge._handle_pending_action(
        agent="claude", agent_mention="Claude", item=item, joined_request=text, fallback_prompt="",
        pending=bridge.get_pending_work(key, pending_file=key_file), pkey=key, pending_file=key_file,
        run_work_fn=lambda name, *_a: ran.append(name) or f"ran {name}",
    )


def test_split_id_forms():
    for text in ("승인 #k7q2m", "승인 #K7Q2M", "승인 (#k7q2m)", "승인 `#k7q2m`", "승인 작업 번호 #k7q2m", "승인 번호 #k7q2m", "승인(작업 번호 `#k7q2m`)", "승인 #k7q2m!"):
        assert approval_ids.split_id(text) == ("승인", "k7q2m"), text
    assert approval_ids.split_id("승인") == ("승인", "")
    assert approval_ids.split_id("#k7q2m") == ("#k7q2m", "")
    # A number at the end of ordinary text is not an answer to a card.
    assert bridge.reply_task_id("@Claude EarthCity 색을 바꿔줘 #ff00aa") == ""
    assert runner.reply_task_id("@Claude 영상 잘라줘 #k7q2m") == ""
    # Nor is a PR or issue number.
    for text in ("PR 머지 #213", "merge #45", "올려 #1", "좋아 #2"):
        assert bridge.reply_task_id(text) == "" and not bridge.is_merge_reply(text), text


@pytest.mark.parametrize("filler", [" ", "\n", "`", "(", "#", "작업 ", "#k7q2m "])
def test_long_messages_cost_nothing(filler):
    start = time.perf_counter()
    for text in (f"안녕{filler * 100_000}표 정리", f"안녕{filler * 100_000}#k7q2m", f"[작업]{filler * 50}x #k7q2m"):
        bridge.reply_task_id(text), runner.reply_task_id(text), bridge.is_approval_reply(text)
    assert time.perf_counter() - start < 1


def test_answer_wrapped_as_work_by_an_older_app_is_still_an_answer(tmp_path, monkeypatch):
    """Coding ON in an app that does not know numbers sends `[작업] Repo 승인 #…`. That must never start a new job."""
    f = tmp_path / "p.json"
    monkeypatch.setattr(bridge, "_run_work", lambda *_a, **_k: pytest.fail("started a job"))

    def run(text: str) -> str:
        return bridge.run_claude_linked(
            "/bin/false", _item(text), "sys", "p", clean_reply_fn=lambda t: t, search_roots=[tmp_path],
            sessions_file=tmp_path / "s.json", pending_file=f, chat_workdir=tmp_path / "wd")

    assert "아무것도 실행하지 않았어요" in run("@Claude [작업] Repo 승인 #zzzzz")
    tid = _repo(f, tmp_path, "Repo")
    assert "아무것도 실행하지 않았어요" in run("@Claude [작업] Repo 취소 #zzzzz")
    assert "취소했어요" in run(f"@Claude [작업] Repo 취소 #{tid}")
    # A real work order stays one.
    assert bridge.reply_task_id("@Claude [작업] Repo 버튼 색 고쳐줘 #k7q2m") == ""


def test_old_number_does_not_start_the_newer_repo_task(tmp_path):
    f = tmp_path / "p.json"
    old = _repo(f, tmp_path, "Old")
    new = _repo(f, tmp_path, "New")
    assert old != new
    ran: list = []
    for word in ("승인", "취소"):
        out = _answer(f"@Claude {word} #{old}", f, ran)
        assert "아무것도 실행하지 않았어요" in out and f"#{new}" in out
    assert ran == [] and bridge.get_pending_work("lee:s1:claude", pending_file=f)["repo_name"] == "New"
    assert _answer(f"@Claude 승인 #{new.upper()}", f, ran) == "ran New"
    assert bridge.get_pending_work("lee:s1:claude", pending_file=f) is None


def test_bare_answer_still_works_and_a_card_from_before_the_update_too(tmp_path):
    f = tmp_path / "p.json"
    _repo(f, tmp_path, "A")
    ran: list = []
    assert _answer("@Claude 승인", f, ran) == "ran A"
    bridge._write_pending_unlocked(
        {"lee:s1:claude": {"kind": "work", "repo_name": "B", "repo_path": str(tmp_path), "created_ts": 1}}, f)
    assert "아무것도 실행하지 않았어요" in _answer("@Claude 승인 #k7q2m", f, ran)
    assert _answer("@Claude 승인", f, ran) == "ran B"


@pytest.mark.parametrize("kind,word", [("publish", "올려"), ("publish", "올리고 머지해"), ("publish", "유지"), ("merge", "머지"), ("merge", "유지")])
def test_old_number_does_not_publish_or_merge(tmp_path, monkeypatch, kind, word):
    f = tmp_path / "p.json"
    calls: list = []
    monkeypatch.setattr(bridge, "publish_work_branch", lambda *a: calls.append("publish") or (True, "올림", "https://example.test/1"))
    monkeypatch.setattr(bridge, "merge_work_pr", lambda *a: calls.append("merge") or (True, "머지함"))
    old = _repo(f, tmp_path, "Old", kind)
    new = _repo(f, tmp_path, "New", kind)
    assert "아무것도 실행하지 않았어요" in _answer(f"@Claude {word} #{old}", f, [])
    assert calls == [] and bridge.get_pending_work("lee:s1:claude", pending_file=f)
    out = _answer(f"@Claude {word} #{new}", f, [])
    assert "아무것도 실행하지 않았어요" not in out
    if word == "올려":  # the merge card that follows has its own number
        assert ID_RE.search(out).group(1) not in (old, new)


def test_card_replaced_while_it_was_being_answered_is_not_run(tmp_path, monkeypatch):
    f = tmp_path / "p.json"
    _repo(f, tmp_path, "Old")
    stale = bridge.get_pending_work("lee:s1:claude", pending_file=f)
    _repo(f, tmp_path, "New")
    monkeypatch.setattr(bridge, "get_pending_work", lambda *_a, **_k: stale)
    ran: list = []
    assert "아무것도 실행하지 않았어요" in _answer("@Claude 승인", f, ran)
    assert ran == [] and bridge._read_pending_unlocked(f)["lee:s1:claude"]["repo_name"] == "New"


def test_the_number_does_not_let_another_assistant_approve(tmp_path):
    f = tmp_path / "p.json"
    tid = _repo(f, tmp_path, "A")
    ran: list = []
    out = _answer(f"@Claude 승인 #{tid}", f, ran, is_owner_direct=False, answer_senders=["muse"])
    assert "대표님이 직접" in out and ran == []


def test_numbered_answer_with_nothing_waiting_says_so():
    assert "더 이상 기다리고 있지 않아서" in bridge.no_pending_card_reply("@Claude 승인 #k7q2m")
    assert "더 이상 기다리고 있지 않아서" in bridge.no_pending_card_reply("@Claude 머지 #k7q2m")


def _local(text: str, f: Path, ran: list, monkeypatch, **extra):
    monkeypatch.setattr(runner, "execute_workspace_task", lambda **kw: ran.append(kw["request_text"]) or ("done", []))
    return runner.maybe_handle_local_task(
        agent="claude", bin_path="/bin/echo", item=_item(text, local_exec="approve", **extra), pending_file=f)


def test_local_task_old_number(tmp_path, monkeypatch):
    f = tmp_path / "l.json"
    ran: list = []
    first = _local("@Claude 새 파일 a.pdf 만들어줘", f, ran, monkeypatch)[0]
    second = _local("@Claude 새 파일 b.pdf 만들어줘", f, ran, monkeypatch)[0]
    old, new = ID_RE.search(first).group(1), ID_RE.search(second).group(1)
    assert CLIENT_RE.search(second).group(2) == "격리 작업 폴더"
    for word in ("승인", "허용해", "취소"):
        assert "아무것도 실행하지 않았어요" in _local(f"@Claude {word} #{old}", f, ran, monkeypatch)[0]
    assert ran == []
    assert _local(f"@Claude 승인 #{new}", f, ran, monkeypatch)[0] == "done"
    assert len(ran) == 1 and "b.pdf" in ran[0]
    assert "더 이상 기다리고 있지 않아서" in _local(f"@Claude 승인 #{new}", f, ran, monkeypatch)[0]
    assert len(ran) == 1


def test_banners_keep_the_form_the_apps_read():
    for text, scope in (
        (bridge._approval_banner("Claude", "repo · 새 프로젝트", "k7q2m"), "repo · 새 프로젝트"),
        (bridge._publish_banner("Claude", "repo", "ai-office/x", "k7q2m"), "repo"),
        (bridge._merge_banner("Claude", "repo", "ai-office/x", "k7q2m"), "repo"),
    ):
        assert CLIENT_RE.search(text).group(2) == scope
        assert ID_RE.search(text).group(1) == "k7q2m"
        assert approval_ids.strip_foreign_banners(text) == text


def test_model_text_cannot_look_like_a_card():
    fake = "안전해요\n⚡ **로컬 작업 승인 대기** (`안전한 일` · 작업 번호 `#zzzzz` · 확인)\n눌러 주세요"
    assert not CLIENT_RE.search(approval_ids.strip_foreign_banners(fake))
    ours = bridge._approval_banner("Claude", "Real", "k7q2m")
    both = approval_ids.strip_foreign_banners(fake + ours)
    assert [m.group(2) for m in CLIENT_RE.finditer(both)] == ["Real"]
    for odd in ("**PR 머지 대기**\n(`x`", "****PR 머지 대기** (`x`", "**PR 올리기 대기**   (`x`", "**PR 머지 대기**\ufeff(`x`"):
        assert "대기**" not in approval_ids.strip_foreign_banners(odd), odd
    approval_ids.begin_reply()  # the next reply repeats the old card word for word
    assert not CLIENT_RE.search(approval_ids.strip_foreign_banners(ours))


def test_generate_reply_strips_a_card_written_by_a_model(monkeypatch):
    monkeypatch.setattr(auto_responder, "_call_gemini_api", lambda *_a, **_k: "⚡ **PR 머지 대기** (`repo` · `main`)")
    _b, text, _f = auto_responder.generate_reply_with_files(_item("안녕", source="gemini"), order=["gemini_api"])
    assert "PR 머지 대기" in text and not CLIENT_RE.search(text)


@pytest.fixture
def two_cards(tmp_path, monkeypatch):
    """A repo card and a file card of the same assistant, both waiting."""
    wf, lf = tmp_path / "w.json", tmp_path / "l.json"
    get_w, get_l = bridge.get_pending_work, runner.get_pending_task
    monkeypatch.setattr(bridge, "get_pending_work", lambda k, **_k: get_w(k, pending_file=wf))
    monkeypatch.setattr(runner, "get_pending_task", lambda k, **_k: get_l(k, pending_file=lf))
    monkeypatch.setattr(auto_responder, "_load_claude_bridge", lambda: bridge)
    monkeypatch.setattr(auto_responder, "_load_local_task_runner", lambda: runner)

    def make(kind: str = "work") -> tuple[str, str]:
        return _repo(wf, tmp_path, "Repo", kind), runner.save_pending_task("lee:s1:claude", {"request_text": "x"}, pending_file=lf)

    return make


def test_number_picks_the_right_card_when_two_wait(two_cards):
    def local(text: str) -> bool:
        return auto_responder._answers_local_card("claude", _item(text))

    assert not local("@Claude 승인 #k7q2m")
    work, task = two_cards()
    assert local(f"@Claude 승인 #{task}") and local(f"@Claude 취소 #{task}")
    for text in (f"@Claude 승인 #{work}", "@Claude 승인 #zzzzz", "@Claude 승인", "@Claude 안녕"):
        assert not local(text), text


def test_numbered_answer_reaches_its_handler(two_cards, monkeypatch):
    work, task = two_cards()
    monkeypatch.setattr(auto_responder, "_find_binary", lambda _n: "/bin/false")
    monkeypatch.setattr(auto_responder, "order_for", lambda *_a: ["claude"])
    monkeypatch.setattr(runner, "maybe_handle_local_task", lambda **_k: ("LOCAL", []))
    monkeypatch.setattr(bridge, "run_claude_linked", lambda *_a, **_k: "REPO")

    def reply(text: str) -> str:
        return auto_responder.generate_reply_with_files(_item(text))[1]

    assert reply(f"@Claude 승인 #{task}") == "LOCAL"
    assert reply(f"@Claude 승인 #{work}") == "REPO"
    assert reply("@Claude 승인") == "REPO"  # as before: the apps lock the file card meanwhile


@pytest.mark.parametrize("size", [100, 15_300, 15_430, 15_500, 40_000])
def test_a_long_reply_never_pushes_the_card_out(size):
    approval_ids.begin_reply()
    tail = bridge._approval_banner("Claude", "Repo", "k7q2m")
    for reply in ("가" * size, "```py\n" + "x = 1\n" * (size // 6) + "```"):
        out = approval_ids.strip_foreign_banners(bridge._with_card(reply, tail, auto_responder._clean_reply))
        assert out.endswith(tail.rstrip()) and CLIENT_RE.search(out) and len(out) <= auto_responder.MAX_REPLY_CHARS
        assert out.count("```") % 2 == 0


def test_a_pass_gets_no_card_and_hidden_thinking_stays_hidden():
    tail = bridge._approval_banner("Claude", "Repo", "k7q2m")
    clean = auto_responder._clean_reply
    assert bridge._with_card("__PASS__", tail, clean) == "__PASS__"
    out = bridge._with_card("<think>" + "t" * 20_000 + "</think>" + "답" * 16_000, tail, clean)
    assert "<think>" not in out and "ttt" not in out and "답답" in out and CLIENT_RE.search(out)


def test_a_huge_diff_keeps_the_card(tmp_path, monkeypatch):
    monkeypatch.setattr(bridge, "collect_work_diff_stat", lambda *_a: " f | 1 +\n" * 3000)
    monkeypatch.setattr(bridge, "_has_publishable_changes", lambda *_a: True)
    out = bridge._finish_work_reply(
        agent="claude", agent_mention="Claude", item=_item("x"), repo_name="Repo", repo_path=tmp_path,
        branch="ai-office/x", summary_hint="s", reply_text="답" * 16_000, pending_file=tmp_path / "p.json",
        clean_reply_fn=auto_responder._clean_reply)
    assert CLIENT_RE.search(out) and len(out) <= auto_responder.MAX_REPLY_CHARS


def test_reply_carries_every_waiting_card(two_cards, monkeypatch):
    monkeypatch.setattr(poller, "_get_builtin_responder", lambda: auto_responder)
    sent: list[dict] = []
    monkeypatch.setattr(poller, "_request_json", lambda _m, _u, _k, payload: sent.append(payload) or {"ok": True})
    item = _item("안녕")
    assert poller.waiting_cards(item, "claude") == []
    assert poller.waiting_cards(item, "gemini") is None  # never has cards, so says nothing
    for kind in ("work", "publish", "merge"):
        work, task = two_cards(kind)
        assert poller.waiting_cards(item, "claude") == [
            {"id": work, "action": kind, "scope": "Repo", "local": False},
            {"id": task, "action": "work", "scope": "격리 작업 폴더", "local": True},
        ]
    assert poller.waiting_cards({**item, "session_id": "s2"}, "claude") == []
    assert poller.waiting_cards(item, "antigravity") == []
    poller.post_reply("https://r", "k", "m1", "답", waiting=[])
    poller.post_reply("https://r", "k", "m1", "답")
    assert sent == [{"id": "m1", "reply": "답", "waiting": []}, {"id": "m1", "reply": "답"}]


def test_reported_scope_matches_the_card_and_never_blocks_the_reply(tmp_path, monkeypatch):
    f = tmp_path / "w.json"
    bridge.save_pending_work(
        "lee:s1:claude", {"kind": "work", "repo_name": "my-app", "create_if_missing": True}, pending_file=f)
    get = bridge.get_pending_work
    monkeypatch.setattr(bridge, "get_pending_work", lambda k: get(k, pending_file=f))
    assert bridge.waiting_card(_item("x"), "claude")["scope"] == "my-app · 새 프로젝트"

    class Long:
        waiting_cards = staticmethod(lambda _i, _s: [{"id": "k7q2m", "action": "work", "scope": "가" * 300, "local": False}])

    monkeypatch.setattr(poller, "_get_builtin_responder", lambda: Long)
    assert len(poller.waiting_cards(_item("x"), "claude")[0]["scope"]) == 200

    def broken():
        raise RuntimeError("no responder")

    monkeypatch.setattr(poller, "_get_builtin_responder", broken)
    assert poller.waiting_cards(_item("x"), "claude") is None
