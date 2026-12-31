"""초대한 방으로 나가는 답과 파일에서 계정 이메일이 가려지는지 확인한다."""

from __future__ import annotations

import io
import json
import sys
import time
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import auto_responder  # noqa: E402
import poller  # noqa: E402
import private_email  # noqa: E402

OWNER = "own.er@example.com"


@pytest.fixture(autouse=True)
def _login(monkeypatch):
    monkeypatch.delenv("CLAUDE_CONFIG_DIR", raising=False)
    monkeypatch.delenv("AI_OFFICE_PRIVATE_EMAILS", raising=False)
    monkeypatch.delenv("AI_OFFICE_CLAUDE_EMAIL", raising=False)
    monkeypatch.setattr(private_email, "_last_good", "")
    monkeypatch.setattr(private_email, "_last_try", None)
    (Path.home() / ".claude.json").write_text(json.dumps({"oauthAccount": {"emailAddress": OWNER}}), encoding="utf-8")


@pytest.mark.parametrize("written", [
    OWNER, "Own.Er@Example.COM", "own.er @ example.com", "own.er(at)example.com", "own.er [at] example [dot] com",
    "own.er%40example.com", "own.er&#64;example.com", "own.er골뱅이example.com", "**own.er**@example.com", "own.er\u200b@example.com",
    "own dot er at example dot com", "own.er（at）example．com", "own.er [@] example.com", "own.er\\@example\\.com",
])
def test_masks_the_address_in_a_guest_room(written):
    assert private_email.mask_text(f"주소는 {written}입니다", "guest1") == f"주소는 {private_email.MASK}입니다".replace(
        private_email.MASK, ("**" if written.startswith("**") else "") + private_email.MASK
    )


@pytest.mark.parametrize("room", ["", "lee", "default", " LEE "])
def test_owner_room_is_left_alone(room):
    assert private_email.mask_text(OWNER, room) == OWNER
    assert private_email.mask_file(OWNER.encode(), room) == OWNER.encode()


def test_other_addresses_stay():
    text = (
        "guest@example.com, own.er@example.org, 회의는 own 과 er 가 합니다, hown.er@example.com, a.own.er@example.com, "
        "own.er@example.community, own.er@example.com-pany.kr"
    )
    assert private_email.mask_text(text, "guest1") == text


@pytest.mark.parametrize("text", [f'{{"a":"x\\n{OWNER}"}}', f"mailto%3A{OWNER}", f"주소...{OWNER}.", f"_{OWNER}_"])
def test_masks_next_to_other_characters(text):
    assert OWNER not in private_email.mask_text(text, "guest1")


def test_long_runs_of_spaces_stay_fast():
    gap = " " * 100_000
    text = f"own{gap}x own.er{gap}at{gap}x own.er@example{gap}dot{gap}x" + "a" * 100_000
    start = time.monotonic()
    assert private_email.mask_text(text, "guest1") == text
    assert time.monotonic() - start < 2


def test_extra_addresses_from_the_environment(monkeypatch):
    monkeypatch.setenv("AI_OFFICE_PRIVATE_EMAILS", "second@example.net, 주소아님")
    assert private_email.mask_text(f"{OWNER} second@example.net c@d.kr", "guest1") == f"{private_email.MASK} {private_email.MASK} c@d.kr"


@pytest.mark.parametrize("encoding", ["utf-8", "cp949", "utf-16"])
def test_text_files_are_masked(encoding):
    out = private_email.mask_file(f"담당자: {OWNER}\r\n".encode(encoding), "guest1")
    assert out.decode(encoding) == f"담당자: {private_email.MASK}\r\n"


def test_text_in_a_mixed_encoding_is_masked():
    assert private_email.mask_file(OWNER.encode() + b" \xff\xfe bad", "guest1") == b"(email) \xff\xfe bad"


@pytest.mark.parametrize("head", [b"\x89PNG\0", b"%PDF-1.7 ", b"\xff\xfe\0"])
@pytest.mark.parametrize("encoding", ["ascii", "utf-16-le", "utf-16-be", "utf-32-le"])
def test_plain_addresses_in_binary_files_keep_the_length(head, encoding):
    raw = head + b"\x01\0" + OWNER.upper().encode(encoding) + b"\0\x02tail"
    out = private_email.mask_file(raw, "guest1")
    assert OWNER.upper().encode(encoding) not in out
    assert len(out) == len(raw) and out.endswith(b"\0\x02tail")
    assert private_email.mask_file(raw, "lee") == raw
    clean = head + b"\x01\0nothing here\0"
    assert private_email.mask_file(clean, "guest1") == clean


def test_a_false_utf16_mark_does_not_hide_the_address():
    for tail in (b"", b"x"):
        assert OWNER.encode() not in private_email.mask_file(b"\xff\xfe" + OWNER.encode() + tail, "guest1")
    both = b"\xff\xfe" + OWNER.encode("utf-16-le") + b"\n\0" + OWNER.encode() + (b" " if len(OWNER) % 2 else b"")
    assert OWNER.encode() not in private_email.mask_file(both, "guest1")


def _cli(monkeypatch, status):
    (Path.home() / ".claude.json").write_text("{}", encoding="utf-8")
    calls = []

    def run(cmd, **_k):
        calls.append(cmd)
        if status is None:
            raise private_email.subprocess.TimeoutExpired(cmd, 15)
        return type("P", (), {"stdout": json.dumps(status)})()

    monkeypatch.setattr(auto_responder, "_find_binary", lambda _n: "/bin/claude")
    monkeypatch.setattr(private_email.subprocess, "run", run)
    return calls


def test_asks_the_cli_once_when_the_config_has_no_address(monkeypatch):
    calls = _cli(monkeypatch, {"loggedIn": True, "email": OWNER})
    for _ in range(2):
        assert private_email.mask_text(f"{OWNER} c@d.kr", "guest1") == f"{private_email.MASK} c@d.kr"
    assert calls == [["/bin/claude", "auth", "status"]]


@pytest.mark.parametrize("status", [None, {"loggedIn": True}])
def test_hides_every_address_when_the_login_address_is_unknown(monkeypatch, status):
    calls = _cli(monkeypatch, status)
    for _ in range(2):
        assert private_email.mask_text(f"{OWNER} c@d.kr", "guest1") == f"{private_email.MASK} {private_email.MASK}"
    assert len(calls) == 1


def test_a_listed_address_does_not_stand_in_for_an_unknown_login(monkeypatch):
    _cli(monkeypatch, None)
    monkeypatch.setenv("AI_OFFICE_PRIVATE_EMAILS", "second@example.net")
    assert OWNER not in private_email.mask_text(OWNER, "guest1")
    assert OWNER.encode() not in private_email.mask_file(b"\0" + OWNER.encode(), "guest1")


def test_the_login_address_can_be_declared(monkeypatch):
    calls = _cli(monkeypatch, None)
    monkeypatch.setenv("AI_OFFICE_CLAUDE_EMAIL", OWNER)
    assert private_email.mask_text(f"{OWNER} c@d.kr", "guest1") == f"{private_email.MASK} c@d.kr"
    assert not calls


@pytest.mark.parametrize("encoding", ["ascii", "utf-16-le", "utf-16-be"])
def test_binary_files_are_covered_while_the_login_is_unknown(monkeypatch, encoding):
    _cli(monkeypatch, None)
    raw = b"\x01\0\x02" + OWNER.encode(encoding) + b"\x03\0"
    out = private_email.mask_file(raw, "guest1")
    assert OWNER.encode(encoding) not in out and len(out) == len(raw)


def test_a_mistyped_login_address_counts_as_unknown(monkeypatch):
    _cli(monkeypatch, None)
    monkeypatch.setenv("AI_OFFICE_CLAUDE_EMAIL", "own.er@example")
    assert OWNER not in private_email.mask_text(OWNER, "guest1")


def test_a_wrong_declared_address_does_not_replace_the_real_login(monkeypatch):
    monkeypatch.setenv("AI_OFFICE_CLAUDE_EMAIL", "other@example.net")
    assert private_email.mask_text(f"{OWNER} other@example.net", "guest1") == f"{private_email.MASK} {private_email.MASK}"


def test_no_login_means_nothing_to_hide(monkeypatch):
    _cli(monkeypatch, {"loggedIn": False})
    assert private_email.mask_text("c@d.kr", "guest1") == "c@d.kr"


def test_keeps_the_last_known_address(monkeypatch):
    private_email.mask_text("x", "guest1")
    _cli(monkeypatch, None)
    assert private_email.mask_text(f"{OWNER} c@d.kr", "guest1") == f"{private_email.MASK} c@d.kr"


@pytest.mark.parametrize("room, hidden", [("guest1", True), ("lee", False)])
def test_poller_masks_reply_and_upload(monkeypatch, tmp_path, room, hidden):
    out_file = tmp_path / f"{OWNER}.html"
    out_file.write_text(f"<p>{OWNER}</p>", encoding="utf-8")
    item = {"id": "m1", "source": "claude", "room": room, "message": "대표님: @클로드 이메일", "mentioned": ["claude"], "target": "claude"}
    sent = []
    monkeypatch.setattr(poller, "check_signal", lambda *_a: {"has_pending": True, "count": 1})
    monkeypatch.setattr(poller, "fetch_pending", lambda *_a: [item])
    monkeypatch.setattr(poller, "sync_session_attachments", lambda *_a: (None, []))
    monkeypatch.setattr(poller, "run_handler_with_files", lambda *_a: (f"주소는 {OWNER}", [out_file]))
    monkeypatch.setattr(poller, "_request_json", lambda _m, _u, _k, payload=None: sent.append(json.dumps(payload, ensure_ascii=False)) or {})

    class Response(io.BytesIO):
        pass

    def urlopen(req, timeout=0):
        sent.append(req.data.decode("utf-8"))
        return Response(b'{"attachment": {"id": "a1"}}')

    monkeypatch.setattr(poller.urllib.request, "urlopen", urlopen)
    result = poller.process_once("http://relay", "claude", "k", auto_pass=True, handler_cmd="x", state_file=tmp_path / "s.json")
    assert [h["action"] for h in result["items"]] == ["replied"]
    assert len(sent) == 2
    for body in sent:
        assert (OWNER not in body) is hidden
        assert (private_email.MASK in body) is hidden
