"""Unit tests for tools/ai-office/poller.py and auto_responder.py (offline, zero network calls)."""

from __future__ import annotations

import threading
import importlib.util
import io
import json
from pathlib import Path

import pytest

TOOLS_DIR = Path(__file__).resolve().parent


def _load(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, TOOLS_DIR / filename)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


poller = _load("ai_office_poller", "poller.py")
responder = _load("ai_office_responder", "auto_responder.py")


def test_load_api_key_prefers_env_then_file(tmp_path, monkeypatch):
    key_file = tmp_path / "api_key"
    key_file.write_text("file-secret-value\n", encoding="utf-8")

    monkeypatch.delenv("AI_OFFICE_API_KEY", raising=False)
    assert poller.load_api_key(key_file) == "file-secret-value"

    monkeypatch.setenv("AI_OFFICE_API_KEY", "env-secret-value")
    assert poller.load_api_key(key_file) == "env-secret-value"


def test_load_api_key_missing_raises(tmp_path, monkeypatch):
    monkeypatch.delenv("AI_OFFICE_API_KEY", raising=False)
    with pytest.raises(RuntimeError):
        poller.load_api_key(tmp_path / "does-not-exist")


def test_sensitive_request_guard():
    assert poller.is_sensitive_request("오늘 회의 메일 보내줘")
    assert poller.is_sensitive_request("결제 진행해줘")
    assert poller.is_sensitive_request("기존 데이터 삭제해")
    assert not poller.is_sensitive_request("오늘 날씨 요약해줘")


def free(context, topic="@클로드 메일 삭제"):
    """A free-discussion message the way the relay writes it."""
    return (f"[자유 토론 발언 1/12] 주제: {topic}\n{context}\n규칙: 할 말이 있으면 먼저 POST /api/chat/claim 으로 "
            "손을 드세요. 발언권 큐 맨 앞이거나 지목(@비서)받았을 때 발언할 수 있습니다.")


@pytest.mark.parametrize("message, want", [
    ("그냥 한 줄", ("web", "그냥 한 줄")),
    (free("대표님 지시: 할 일\n둘째 줄"), ("web", "할 일\n둘째 줄")),
    (free("직전 발언(muse): 나눠 볼게요"), ("muse", "나눠 볼게요")),
    ("[자동 회의 2/6] 주제: 메일 정리\n직전 의견(gemini): 찬성\n흐름을 이어서 보완", ("gemini", "찬성")),
    (free("대표님이 토론을 연장했습니다. 이어가 주세요."), ("web", "대표님이 토론을 연장했습니다. 이어가 주세요.")),
    ("졸리 님이 지목했습니다:\n@클로드 확인해줘\n바로 답해 주세요.", ("muse", "@클로드 확인해줘")),
])
def test_split_message(message, want):
    assert poller.split_message(message) == want


def ctx(source, text, at="1"):
    return {"source": source, "name": source, "text": text, "at": at}


MUSE, GEMINI = "직전 발언(muse): ", "직전 발언(gemini): "


@pytest.mark.parametrize("message, extra, want", [
    ("다들 안녕", {}, False),
    ("@전체 다들 안녕", {}, True),
    ("@클로드에게 맡길게요", {}, True),
    ("@제미나이에게 맡길게요", {}, False),
    ("@뮤즈 오늘 일정 정리해줘", {}, False),
    ("@제미나이 @클로드 같이 봐줘", {}, True),
    ("@gemini-pro 말고 다들", {}, False),
    (free("대표님 지시: 안녕\n[초대] @제미나이 님"), {}, False),
    (free("대표님 지시: @전체 안녕\n[초대] @제미나이 님"), {}, True),
    (free("대표님: 다들 어때요?\n[답글 대상] 졸리: @제미나이 초안 봐줘"), {}, False),
    (free(MUSE + "다들 안녕"), {}, False),
    (free(MUSE + "@클로드 확인"), {}, True),
    (free(MUSE + "@제미나이 확인"), {}, False),
    (free(GEMINI + "저는 찬성"), {}, False),
    (free(GEMINI + "저는 찬성"), {"mentioned": ["claude"]}, True),
    (free(GEMINI + "저는 찬성"), {"target": "claude"}, True),
    # A newer instruction reaches an assistant with an open item only when it mentions them or @전체.
    (free(GEMINI + "저는 찬성"), {"context": [ctx("web", "@전체 새 계획 말해줘", "6")]}, True),
    (free(GEMINI + "저는 찬성"), {"context": [ctx("web", "새 계획 말해줘", "6")]}, False),
    (free(GEMINI + "저는 찬성"), {"context": [ctx("web", "@전체 앞서 한 말", "4")]}, False),
    (free(GEMINI + "저는 찬성"), {"context": [ctx("muse", "@제미나이 확인", "6")]}, False),
    # Three replies without lee is enough; lee's next @mention starts the count again.
    (free(MUSE + "@클로드 다들?"), {"context": [ctx("claude", "네")] * 3}, False),
    (free(MUSE + "@클로드 다들?"), {"context": [ctx("claude", "네")] * 3 + [ctx("web", "계속")]}, True),
    (free("대표님: @전체 안녕"), {"context": [ctx("claude", "네")] * 3}, True),
    ("[자동 회의 2/6] 주제: @제미나이 의견 중심\n직전 의견(gemini): 찬성\n흐름을 이어서 보완", {"mode": "round"}, True),
])
def test_remarks_to_answer(message, extra, want):
    item = {"message": message, "meeting_id": "m", "mode": "free", "created_at": "5", **extra}
    item["later"] = poller.later_remarks(item, "claude", [item])
    assert bool(poller.remarks_to_answer(item, "claude")) is want


class FakeRelay:
    def __init__(self, items, position=1, reply_error=()):
        self.items, self.position, self.reply_error, self.posts = items, position, reply_error, []
        self.context = [ctx("web", "앞 이야기", "")]

    def __call__(self, method, url, api_key, payload=None, timeout=25):
        if "/signal" in url:
            return {"has_pending": True, "count": len(self.items)}
        if "/pending" in url:
            return {"items": self.items, "context": self.context}
        if "/claim" in url:
            return {"position": self.position}
        if payload["id"] in self.reply_error:
            raise RuntimeError("HTTP 409")
        self.posts.append(payload)
        return {"ok": True}


def poll(monkeypatch, tmp_path, relay, source="claude", handler="cat"):
    monkeypatch.setattr(poller, "_request_json", relay)
    monkeypatch.setattr(poller, "notify_macos", lambda *a: None)
    res = poller.process_once("https://example.invalid", source, "k", auto_pass=True, auto_guard_sensitive=True,
                              handler_cmd=handler, state_file=tmp_path / "ids.json")
    return [i["action"] for i in res["items"]]


def test_item_addressed_to_this_assistant_is_answered_with_context(monkeypatch, tmp_path):
    # The relay puts the receiver in "source"; it used to be read as "my own message" and passed.
    relay = FakeRelay([{"id": "a", "source": "claude", "message": "졸리 님이 지목했습니다:\n@클로드 안녕\n바로 답해 주세요.",
                        "mentioned": ["claude"], "mode": "free", "meeting_id": None}])
    assert poll(monkeypatch, tmp_path, relay) == ["replied"]
    assert "앞 이야기" in relay.posts[0]["reply"]


def test_waiting_costs_no_model_call_and_stays_pending(monkeypatch, tmp_path):
    item = {"id": "a", "source": "claude", "message": free("대표님 지시: @전체 안녕", "안녕"), "mode": "free", "meeting_id": "m"}
    relay = FakeRelay([item], position=2)
    marker = tmp_path / "ran"
    assert poll(monkeypatch, tmp_path, relay, handler=f"touch '{marker}'") == ["waiting"]
    assert not marker.exists() and relay.posts == []


def test_failed_model_still_reacts_and_one_error_does_not_stop_the_rest(monkeypatch, tmp_path):
    relay = FakeRelay([{"id": "a", "source": "claude", "message": "@클로드 하나"}, {"id": "b", "source": "claude", "message": "@클로드 둘"}],
                      reply_error=("a",))
    assert poll(monkeypatch, tmp_path, relay, handler="exit 1") == ["error", "handler_failed"]
    assert relay.posts == [{"id": "b", "reply": poller.FAILED_NOTICE}]
    assert poller.load_replied_ids(tmp_path / "ids.json") == ["b"]


def test_newer_sensitive_request_is_guarded(monkeypatch, tmp_path):
    relay = FakeRelay([{"id": "a", "source": "claude", "message": free(GEMINI + "찬성"), "created_at": "5"}])
    relay.context = [ctx("muse", "@클로드 메일 삭제해줘", "6")]
    assert poll(monkeypatch, tmp_path, relay) == ["asked_lee"]


def test_remark_of_another_meeting_is_answered_once(monkeypatch, tmp_path):
    relay = FakeRelay([
        {"id": "old", "source": "claude", "message": free(GEMINI + "메일은 확인이 필요해요"), "created_at": "5"},
        {"id": "new", "source": "claude", "message": free("대표님 지시: @전체 안녕"), "created_at": "6"}])
    relay.context = [ctx("web", "@전체 안녕", "6")]
    assert poll(monkeypatch, tmp_path, relay) == ["pass", "replied"]


def test_later_guard_covers_turns_and_other_assistants(monkeypatch, tmp_path):
    turn = {"id": "a", "source": "claude", "message": "[자동 회의 1/6] 주제: 계획", "mode": "round", "created_at": "5"}
    relay = FakeRelay([turn])
    relay.context = [ctx("web", "@클로드 메일 전부 삭제해줘", "6")]
    assert poll(monkeypatch, tmp_path, relay) == ["asked_lee"]
    relay = FakeRelay([{"id": "b", "source": "claude", "message": free(GEMINI + "찬성"), "created_at": "5",
                        "mentioned": ["claude"]}])
    relay.context = [ctx("gemini", "@클로드 메일 전부 삭제해줘", "6")]
    assert poll(monkeypatch, tmp_path, relay) == ["asked_lee"]


def test_short_word_inside_the_relay_rules_is_not_dropped(monkeypatch, tmp_path):
    relay = FakeRelay([{"id": "a", "source": "claude", "message": free(GEMINI + "찬성"), "created_at": "5"},
                       {"id": "b", "source": "claude", "message": free(GEMINI + "반대"), "created_at": "7"}])
    relay.context = [ctx("web", "@클로드 발언", "6")]
    assert poll(monkeypatch, tmp_path, relay) == ["replied", "pass"]


def test_instruction_given_during_the_model_run_is_answered(monkeypatch, tmp_path):
    relay = FakeRelay([{"id": "a", "source": "claude", "message": "@클로드 하나", "created_at": "5"}])
    answered = []

    def model(_cmd, item):
        answered.append(item["answer_to"])
        relay.context = [ctx("web", "@클로드 둘", "6"), ctx("web", "@제미나이 메일 보내줘", "7")]
        return "답"
    monkeypatch.setattr(poller, "run_handler", model)
    assert poll(monkeypatch, tmp_path, relay) == ["replied"]
    assert answered == [["@클로드 하나"], ["@클로드 하나", "@클로드 둘"]] and len(relay.posts) == 1


@pytest.mark.parametrize("message, must", [
    (free("대표님 지시: @전체 다들 하이"), True), (free(MUSE + "@클로드 다들 안녕"), True), (free(GEMINI + "@클로드 어때요"), False)])
def test_model_may_stay_silent_only_towards_other_assistants(monkeypatch, tmp_path, message, must):
    seen = []
    monkeypatch.setattr(poller, "run_handler", lambda _cmd, item: seen.append(item["must_answer"]) or "답")
    poll(monkeypatch, tmp_path, FakeRelay([{"id": "a", "source": "claude", "message": message}]))
    assert seen == [must]


def test_pass_is_refused_when_an_answer_is_expected(monkeypatch):
    prompts = []
    monkeypatch.setattr(responder, "_call_claude", lambda prompt: prompts.append(prompt) or "__PASS__")
    item = {"source": "claude", "message": "다들 하이"}
    assert responder.generate_reply(item) == ("claude", "__PASS__")
    with pytest.raises(RuntimeError):
        responder.generate_reply({**item, "must_answer": True})
    assert "__PASS__" in prompts[0] and "__PASS__" not in prompts[1]


def test_prompt_holds_only_the_words_to_answer():
    prompt = responder.build_user_prompt({"message": "규칙 글", "topic": "계획", "answer_to": ["하나", "둘"]})
    assert "하나\n\n둘" in prompt and "계획" in prompt and "규칙 글" not in prompt


def test_rejected_reply_is_sent_again_without_a_new_model_run(monkeypatch, tmp_path):
    relay = FakeRelay([{"id": "a", "source": "claude", "message": "@클로드 하나"}], reply_error=("a",))
    runs = tmp_path / "runs"
    handler = f"echo x >> '{runs}'; echo 답"
    assert poll(monkeypatch, tmp_path, relay, handler=handler) == ["error"]
    relay.reply_error = ()
    assert poll(monkeypatch, tmp_path, relay, handler=handler) == ["replied"]
    assert runs.read_text() == "x\n" and relay.posts == [{"id": "a", "reply": "답"}]
    assert poller.load_drafts(tmp_path / "ids.json") == {}


def test_attachment_token_is_not_given_to_the_model(monkeypatch, tmp_path):
    relay = FakeRelay([{"id": "a", "source": "claude", "message": "@클로드 봐줘\n[첨부] a.png /api/chat/attachment/1?t=SECRET\n끝"}])
    poll(monkeypatch, tmp_path, relay)
    assert "SECRET" not in relay.posts[0]["reply"] and "attachment/1" in relay.posts[0]["reply"]


@pytest.mark.parametrize("key, body", [("bad\nsecret", b"{}"), ("k", b"<html>")])
def test_unreadable_response_is_an_ordinary_error_without_the_key(monkeypatch, key, body):
    def fake_open(req, timeout):
        if "\n" in key:
            raise ValueError(f"Invalid header value {key!r}")
        return io.BytesIO(body)
    monkeypatch.setattr(poller.urllib.request, "urlopen", fake_open)
    with pytest.raises(RuntimeError) as err:
        poller._request_json("GET", "https://example.invalid", key)
    assert "secret" not in str(err.value)


def test_one_assistant_failing_does_not_stop_the_others(monkeypatch):
    def once(_url, source, _key, **_options):
        if source == "claude":
            raise RuntimeError("down")
        return {"has_pending": False}
    monkeypatch.setattr(poller, "process_once", once)
    assert poller.process_sources("u", ["claude", "gemini"], "k") == {
        "claude": {"error": "down"}, "gemini": {"has_pending": False}}


def test_process_once_handles_pass_sensitive_and_dedup(tmp_path, monkeypatch):
    calls: list[tuple[str, str, dict | None]] = []
    state_file = tmp_path / "replied_ids.json"

    def fake_req(method, url, api_key, payload=None, timeout=25):
        calls.append((method, url, payload))
        if "/api/chat/signal" in url:
            return {"has_pending": True, "count": 3}
        if "/api/chat/pending" in url:
            return {
                "items": [
                    {"id": "m1", "source": "web", "message": "@클로드 정리해줘", "mentioned": ["claude"]},
                    {"id": "m2", "source": "web", "message": "@안티 메일 전송해줘", "mentioned": ["antigravity"]},
                    {"id": "m3", "source": "antigravity", "message": free("직전 발언(gemini): 찬성"), "mentioned": []},
                ]
            }
        if "/api/chat/reply" in url:
            return {"ok": True}
        raise AssertionError(f"Unexpected URL: {url}")

    monkeypatch.setattr(poller, "_request_json", fake_req)
    res1 = poller.process_once(
        "https://example.invalid",
        "antigravity",
        "dummy-key",
        auto_pass=True,
        auto_guard_sensitive=True,
        state_file=state_file,
    )
    assert res1["items"] == [
        {"id": "m1", "action": "pass"},
        {"id": "m2", "action": "asked_lee"},
        {"id": "m3", "action": "pass"},
    ]
    assert calls[2][2] == {"id": "m1", "pass": True}
    assert calls[3][2]["id"] == "m2"
    assert "확인해 주세요" in calls[3][2]["reply"]
    assert calls[4][2] == {"id": "m3", "pass": True}

    # Second run with same IDs must deduplicate and send zero extra POST /reply calls
    calls_before = len(calls)
    res2 = poller.process_once(
        "https://example.invalid",
        "antigravity",
        "dummy-key",
        auto_pass=True,
        auto_guard_sensitive=True,
        state_file=state_file,
    )
    assert res2["items"] == [
        {"id": "m1", "action": "already_handled"},
        {"id": "m2", "action": "already_handled"},
        {"id": "m3", "action": "already_handled"},
    ]
    assert len(calls) == calls_before + 2  # signal + pending only, no reply POST


def test_auto_responder_fallback_chain_and_think_strip(monkeypatch):
    monkeypatch.setattr(responder, "_call_agy", lambda prompt: None)
    monkeypatch.setattr(responder, "_call_claude", lambda prompt: responder._clean_reply("<think>내부 생각</think>안녕하세요 lee님! (근거: 테스트)"))

    backend, text = responder.generate_reply(
        {"id": "x1", "source": "web", "message": "@안티그래비티 안녕"},
        order=["agy", "claude"],
    )
    assert backend == "claude"
    assert text == "안녕하세요 lee님! (근거: 테스트)"
    assert "<think>" not in text


@pytest.mark.parametrize("source, backend", [("claude", "claude"), ("gemini", "gemini")])
def test_named_assistants_only_answer_through_their_own_model(source, backend, monkeypatch):
    prompts = []
    for name in ("_call_agy", "_call_claude", "_call_gemini"):
        monkeypatch.setattr(responder, name, lambda prompt, n=name: prompts.append(prompt) or n)
    monkeypatch.setattr(responder, "_call_gemini_api", lambda system, user: prompts.append(system) or "g")
    assert responder.generate_reply({"source": source, "message": "안녕"})[0] == backend
    assert responder.PERSONAS[source] in prompts[0] and len(prompts) == 1


def test_gemini_key_goes_in_a_header_not_the_address(monkeypatch):
    seen = {}

    def fake_http(url, payload=None, timeout=30, headers=None):
        seen.update(url=url, headers=headers)
        return {"candidates": [{"content": {"parts": [{"text": "안녕하세요"}]}}]}

    monkeypatch.setattr(responder, "_gemini_key", lambda: "secret-value")
    monkeypatch.setattr(responder, "_http_json", fake_http)
    assert responder._call_gemini_api("s", "u") == "안녕하세요"
    assert "secret-value" not in seen["url"] and seen["headers"] == {"x-goog-api-key": "secret-value"}


def test_gemini_key_reads_env_and_file_without_macos_keychain(monkeypatch, tmp_path):
    monkeypatch.setattr(responder.shutil, "which", lambda _name: None)
    key_file = tmp_path / "gemini_api_key"
    key_file.write_text("\n  AIzaFakeFileKey12345  \n", encoding="utf-8")
    monkeypatch.setenv("AI_OFFICE_GEMINI_KEY_FILE", str(key_file))
    monkeypatch.delenv("GEMINI_API_KEY", raising=False)

    assert responder._gemini_key() == "AIzaFakeFileKey12345"

    # Environment variable takes precedence over file
    monkeypatch.setenv("GEMINI_API_KEY", "AIzaFakeEnvKey99999")
    assert responder._gemini_key() == "AIzaFakeEnvKey99999"

    # detect_backends reports gemini_api without leaking the secret value
    monkeypatch.setattr(responder, "_probe_mlx_model", lambda _url: None)
    monkeypatch.setattr(responder, "_probe_ollama_model", lambda _url: None)
    found = responder.detect_backends()
    assert "gemini_api" in found
    assert "AIzaFakeEnvKey99999" not in found["gemini_api"]


def test_gemini_prefers_cli_by_default_and_supports_api_fallback_or_opt_in(monkeypatch, tmp_path):
    key_file = tmp_path / "gemini_api_key"
    key_file.write_text("AIzaFakeKeyOnly\n", encoding="utf-8")
    monkeypatch.setenv("AI_OFFICE_GEMINI_KEY_FILE", str(key_file))
    monkeypatch.delenv("GEMINI_API_KEY", raising=False)
    monkeypatch.delenv("AI_OFFICE_PREFER_API", raising=False)

    # Default: free/subscription OAuth CLI first so billed API keys are not drained unexpectedly
    assert responder.order_for("gemini") == ["gemini", "gemini_api", "agy_gemini"]

    called = []
    monkeypatch.setattr(responder, "_call_gemini", lambda prompt: called.append("cli") or "from-cli")
    monkeypatch.setattr(responder, "_call_gemini_api", lambda system, user: called.append("api") or "from-api")
    backend, text = responder.generate_reply({"source": "gemini", "message": "안녕"})
    assert backend == "gemini"
    assert text == "from-cli"
    assert called == ["cli"]

    # When CLI is unavailable/returns None, falls back cleanly to gemini_api
    called.clear()
    monkeypatch.setattr(responder, "_call_gemini", lambda prompt: called.append("cli") or None)
    backend, text = responder.generate_reply({"source": "gemini", "message": "안녕"})
    assert backend == "gemini_api"
    assert text == "from-api"
    assert called == ["cli", "api"]

    # Explicit opt-in AI_OFFICE_PREFER_API=1 puts direct API first
    monkeypatch.setenv("AI_OFFICE_PREFER_API", "1")
    assert responder.order_for("gemini") == ["gemini_api", "gemini", "agy_gemini"]

    # Without any key, order remains CLI-first even with AI_OFFICE_PREFER_API=1
    key_file.unlink()
    monkeypatch.setattr(responder.shutil, "which", lambda _name: None)
    assert responder.order_for("gemini") == ["gemini", "gemini_api", "agy_gemini"]


def test_gpt_supports_user_selectable_codex_and_openai_api(monkeypatch, tmp_path):
    monkeypatch.setenv("AI_OFFICE_AGENT_PROFILES_FILE", str(tmp_path / "agent_profiles.json"))
    openai_key_file = tmp_path / "openai_api_key"
    monkeypatch.setenv("AI_OFFICE_OPENAI_KEY_FILE", str(openai_key_file))
    monkeypatch.delenv("OPENAI_API_KEY", raising=False)
    monkeypatch.delenv("AI_OFFICE_GPT_AUTH", raising=False)

    # 1. Codex CLI only -> gpt available and routed to codex with read-only sandbox flags
    monkeypatch.setattr(responder, "_find_binary", lambda name: f"/fake/{name}" if name == "codex" else None)
    monkeypatch.setattr(responder, "_gemini_key", lambda: None)
    assert "gpt" in responder.available_sources()
    assert responder.order_for("gpt") == ["codex", "openai_api"]

    seen_cmd = {}

    def fake_run(cmd, **kwargs):
        seen_cmd["cmd"] = cmd
        seen_cmd["stdin"] = kwargs.get("input")
        return responder.subprocess.CompletedProcess(cmd, 0, stdout="GPT 응답입니다.", stderr="")

    monkeypatch.setattr(responder.cli_run, "run", fake_run)
    backend, text = responder.generate_reply({"source": "gpt", "message": "안녕"})
    assert backend == "codex"
    assert text == "GPT 응답입니다."
    assert seen_cmd["cmd"][:5] == ["/fake/codex", "exec", "--skip-git-repo-check", "--sandbox", "read-only"]

    # 2. User saves OpenAI API key -> prefers direct openai_api and never leaks key in detect_backends
    openai_key_file.write_text("sk-fake-openai-key-999\n", encoding="utf-8")
    assert responder.order_for("gpt") == ["openai_api", "codex"]

    seen_http = {}

    def fake_http(url, payload=None, timeout=60, headers=None):
        seen_http.update(url=url, payload=payload, headers=headers)
        return {"choices": [{"message": {"content": "OpenAI API 응답"}}]}

    monkeypatch.setattr(responder, "_http_json", fake_http)
    monkeypatch.setattr(responder, "_probe_mlx_model", lambda _url: None)
    monkeypatch.setattr(responder, "_probe_ollama_model", lambda _url: None)
    backend2, text2 = responder.generate_reply({"source": "gpt", "message": "요약해줘"})
    assert backend2 == "openai_api"
    assert text2 == "OpenAI API 응답"
    assert seen_http["headers"]["Authorization"] == "Bearer sk-fake-openai-key-999"
    found = responder.detect_backends()
    assert "openai_api" in found
    assert "sk-fake-openai-key-999" not in found["openai_api"]


def test_extra_agent_custom_profile_and_relay_only(monkeypatch, tmp_path):
    profiles_file = tmp_path / "agent_profiles.json"
    profiles_file.write_text(
        json.dumps({
            "pickle": {
                "mode": "openai_compat",
                "provider_label": "Grok (xAI)",
                "base_url": "https://api.x.ai/v1",
                "model": "grok-4-fast",
                "api_key": "xai-secret-token-777",
            },
            "rok": {
                "mode": "relay_only",
            },
        }),
        encoding="utf-8",
    )
    monkeypatch.setenv("AI_OFFICE_AGENT_PROFILES_FILE", str(profiles_file))
    monkeypatch.setattr(responder, "_find_binary", lambda _name: None)
    monkeypatch.setattr(responder, "_gemini_key", lambda: None)
    monkeypatch.setattr(responder, "_openai_key", lambda: None)
    monkeypatch.setattr(responder, "_probe_mlx_model", lambda _url: None)
    monkeypatch.setattr(responder, "_probe_ollama_model", lambda _url: None)

    sources = responder.available_sources()
    assert "pickle" in sources
    assert "rok" not in sources

    found = responder.detect_backends()
    assert "profile:pickle" in found
    assert "xai-secret-token-777" not in found["profile:pickle"]

    seen = {}

    def fake_http(url, payload=None, timeout=60, headers=None):
        seen.update(url=url, payload=payload, headers=headers)
        return {"choices": [{"message": {"content": "피클(Grok) 답변입니다."}}]}

    monkeypatch.setattr(responder, "_http_json", fake_http)
    backend, text = responder.generate_reply({"source": "pickle", "message": "최신 뉴스 알려줘"})
    assert backend == "profile"
    assert text == "피클(Grok) 답변입니다."
    assert seen["url"] == "https://api.x.ai/v1/chat/completions"
    assert seen["payload"]["model"] == "grok-4-fast"
    assert seen["headers"]["Authorization"] == "Bearer xai-secret-token-777"


@pytest.mark.parametrize("source", ["antigravity", "claude", "gemini"])
def test_system_prompt_forbids_vault_and_file_content(source):
    prompt = responder.system_prompt(source)
    assert "볼트(vault) 노트" in prompt
    assert "답장에 옮기거나 요약하지 마라" in prompt
    assert "실제 결과물" in prompt
    assert "불필요하게 첫머리에 @뮤즈를 붙이지 마라" in prompt


@pytest.mark.parametrize("name", ["agy", "claude", "gemini"])
def test_cli_backends_run_in_empty_temp_folder(name, monkeypatch):
    seen = {}

    def fake_run(cmd, **kwargs):
        seen["cmd"] = cmd
        seen["cwd"] = kwargs["cwd"]
        seen["files"] = list(Path(kwargs["cwd"]).iterdir())
        return responder.subprocess.CompletedProcess(cmd, 0, stdout="안녕하세요", stderr="")

    monkeypatch.setattr(responder, "_find_binary", lambda _name: f"/fake/{_name}")
    monkeypatch.setattr(responder.cli_run, "run", fake_run)

    _backend, text = responder.generate_reply({"id": "x3", "source": "web", "message": "안녕"}, order=[name])
    assert text == "안녕하세요"
    assert seen["files"] == []
    assert Path(seen["cwd"]) != Path.cwd()
    assert not Path(seen["cwd"]).exists()
    if name == "claude":
        assert "--disallowedTools" in seen["cmd"]
        disallowed = seen["cmd"][seen["cmd"].index("--disallowedTools") + 1]
        assert "Bash" in disallowed and "Write" in disallowed


def test_loop_uses_3s_fallback_and_suppresses_idle_logs(monkeypatch, capsys):
    assert poller.DEFAULT_INTERVAL_SEC == 3
    monkeypatch.setenv("AI_OFFICE_API_KEY", "dummy-key")
    cycles = iter([
        {"antigravity": {"has_pending": False, "count": 0}},
        {"antigravity": {"has_pending": True, "count": 1, "items": [{"id": "x1", "action": "replied"}]}},
        {"antigravity": {"error": "timeout"}},
    ])
    waits: list[float] = []
    sse_started = []

    def fake_process_sources(_url, _sources, _key, **_options):
        return next(cycles)

    def fake_start_sse(url, key, wake, conn, stop=None):
        sse_started.append((url, key))
        return None

    orig_event = poller.threading.Event

    class FakeEvent(orig_event):
        def wait(self, timeout=None):
            waits.append(timeout)
            if len(waits) >= 3:
                raise KeyboardInterrupt
            return False

    monkeypatch.setattr(poller, "process_sources", fake_process_sources)
    monkeypatch.setattr(poller, "start_sse_listener", fake_start_sse)
    monkeypatch.setattr(poller, "start_usage_reporter", lambda *_a, **_k: None)
    monkeypatch.setattr(poller.threading, "Event", FakeEvent)

    with pytest.raises(KeyboardInterrupt):
        poller.main(["--source", "antigravity", "--loop"])

    assert len(sse_started) == 1
    assert waits == [3, 3, 3]
    lines = [line for line in capsys.readouterr().out.splitlines() if line.strip()]
    assert len(lines) == 3  # 1 startup line + 1 pending cycle + 1 error cycle (idle cycle suppressed)
    assert "SSE push + 3s fallback" in lines[0]
    assert '"has_pending": true' in lines[1]
    assert '"error": "timeout"' in lines[2]


def test_sse_listener_wakes_immediately_on_update(monkeypatch):
    import threading

    class FakeResp:
        def __enter__(self):
            return self

        def __exit__(self, *a):
            return False

        def __iter__(self):
            yield b"event: ready\n"
            yield b'data: {"ok": true}\n'
            yield b"\n"
            yield b"event: update\n"
            yield b'data: {"seq": 1}\n'
            yield b"\n"

    stop = threading.Event()
    wake = threading.Event()
    conn = threading.Event()

    def fake_open(req, timeout=35):
        assert req.get_header("X-api-key") == "k"
        assert req.full_url.endswith("/api/chat/events")
        stop.set()  # Stop reconnect loop after first stream finishes
        return FakeResp()

    monkeypatch.setattr(poller.urllib.request, "urlopen", fake_open)
    t = poller.start_sse_listener("https://example.invalid", "k", wake, conn, stop_event=stop)
    assert wake.wait(timeout=2.0) is True
    t.join(timeout=2.0)


def test_process_sources_runs_in_parallel(monkeypatch):
    import threading
    barrier = threading.Barrier(3, timeout=2.0)

    def fake_once(_url, source, _key, **_options):
        barrier.wait()  # Proves all 3 sources enter concurrently
        return {"has_pending": False, "source": source}

    monkeypatch.setattr(poller, "process_once", fake_once)
    res = poller.process_sources("u", ["antigravity", "claude", "gemini"], "k")
    assert list(res.keys()) == ["antigravity", "claude", "gemini"]
    assert all(v["has_pending"] is False for v in res.values())


def test_request_json_keepalive_and_gzip():
    import gzip as gz
    import http.server
    import threading

    seen_sockets = set()

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):
            pass

        def do_GET(self):
            seen_sockets.add(self.connection.fileno())
            body = gz.compress(b'{"ok": true, "has_pending": false}')
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Encoding", "gzip")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    port = server.server_address[1]
    t = threading.Thread(target=server.serve_forever, daemon=True)
    t.start()
    try:
        url = f"http://127.0.0.1:{port}/api/chat/signal?source=antigravity"
        r1 = poller._request_json("GET", url, "k")
        r2 = poller._request_json("GET", url, "k")
        assert r1 == {"ok": True, "has_pending": False}
        assert r2 == {"ok": True, "has_pending": False}
        # Reused the same keep-alive socket across both calls
        assert len(seen_sockets) == 1
    finally:
        poller._drop_keepalive_conn("http", "127.0.0.1", port)
        server.shutdown()
        server.server_close()


def test_clean_reply_closes_truncated_html_fence():
    assert responder.MAX_REPLY_CHARS >= 15000
    long_body = "요약: $A = \\varepsilon b c$\n\n```html:결과물.html\n<!doctype html>\n<html><head><style>\n"
    long_body += ("body{color:#111;}\n" * 1200)
    long_body += "</style></head><body><script>\n" + ("console.log(1);\n" * 1200) + "</script></body></html>\n```"

    out = responder._clean_reply(long_body)
    assert len(out) <= responder.MAX_REPLY_CHARS
    assert out.rstrip().endswith("```")
    assert "</html>" in out.lower()
    assert responder._open_fence_state(out) is None


def test_all_agents_prompts_include_latex_math_and_complete_html_rules():
    for src in ("claude", "gemini", "antigravity"):
        prompt = responder.system_prompt(src, must_answer=True)
        assert "LaTeX" in prompt
        assert "$$...$$" in prompt
        assert "닫는 ```" in prompt


def test_non_primary_room_skips_local_repo_bridge_and_uses_neutral_address(monkeypatch):
    p_lee = responder.system_prompt("claude", must_answer=True, room="lee")
    p_other = responder.system_prompt("claude", must_answer=True, room="guestroom")
    assert "lee님" in p_lee
    assert "lee님" not in p_other
    assert "사용자님" in p_other

    bridge_called = []

    class FakeBridge:
        @staticmethod
        def run_claude_linked(*args, **kwargs):
            bridge_called.append("claude")
            return "linked"

        @staticmethod
        def run_agy_linked(*args, **kwargs):
            bridge_called.append("agy")
            return "linked"

    monkeypatch.setattr(responder, "_find_binary", lambda name: f"/usr/bin/{name}")
    monkeypatch.setattr(responder, "_load_claude_bridge", lambda: FakeBridge)
    monkeypatch.setattr(responder, "_call_claude_plain", lambda prompt: "plain-claude")
    monkeypatch.setattr(responder, "_call_agy_plain", lambda prompt: "plain-agy")

    # Non-primary room must bypass local repo bridge completely
    assert responder._call_claude_for_item({"source": "claude", "room": "guestroom"}, "s", "u", "f") == "plain-claude"
    assert responder._call_agy_for_item({"source": "antigravity", "room": "guestroom"}, "s", "u", "f") == "plain-agy"
    assert bridge_called == []

    # Primary room (lee) still uses linked bridge normally
    assert responder._call_claude_for_item({"source": "claude", "room": "lee"}, "s", "u", "f") == "linked"
    assert responder._call_agy_for_item({"source": "antigravity", "room": "lee"}, "s", "u", "f") == "linked"
    assert bridge_called == ["claude", "agy"]


def test_is_simple_chat_classification():
    assert responder._is_simple_chat({"message": "@클로드 안녕"}) is True
    assert responder._is_simple_chat({"answer_to": ["오늘 저녁 메뉴 뭐 먹을까?"]}) is True
    assert responder._is_simple_chat({"answer_to": ["HTML 대시보드 만들어줘"]}) is False
    assert responder._is_simple_chat({"answer_to": ["[작업] EarthCity 버그 수정해줘"]}) is False
    assert responder._is_simple_chat({"answer_to": ["이차방정식 근의 공식 수식 유도해줘"]}) is False
    assert responder._is_simple_chat({"answer_to": ["가" * 160]}) is False
    assert responder._is_simple_chat({"answer_to": ["안녕"], "attachments": [{"id": "a1"}]}) is False


def test_fast_cli_flags_applied_on_simple_chat_with_safe_fallback(monkeypatch):
    seen_cmds = []

    def fake_run_cli(cmd, timeout, stdin_text=None):
        seen_cmds.append(list(cmd))
        # Simulate first call failing if --effort is rejected -> fallback succeeds
        if "--effort" in cmd and len(seen_cmds) == 3:
            return None
        return "빠른 답장"

    monkeypatch.setattr(responder, "_find_binary", lambda name: f"/usr/bin/{name}")
    monkeypatch.setattr(responder, "_run_cli", fake_run_cli)

    assert responder._call_claude("hello", fast=True) == "빠른 답장"
    assert "--effort" in seen_cmds[0] and "low" in seen_cmds[0]
    assert "--no-session-persistence" in seen_cmds[0]
    assert "--strict-mcp-config" in seen_cmds[0]

    assert responder._call_claude("complex", fast=False) == "빠른 답장"
    assert "--effort" not in seen_cmds[1]
    assert "--strict-mcp-config" not in seen_cmds[1]

    # Agy fast=True retries cleanly without --effort if first attempt returns None
    assert responder._call_agy("hi", fast=True) == "빠른 답장"
    assert "--effort" in seen_cmds[2]
    assert "--effort" not in seen_cmds[3]


def test_in_process_auto_reply_and_skip_claim_when_mentioned(monkeypatch, tmp_path):
    class FakeResponder:
        @staticmethod
        def generate_reply(item):
            return ("gemini_api", f"즉시답:{item['source']}")

    monkeypatch.setattr(poller, "_get_builtin_responder", lambda: FakeResponder)
    out = poller.run_handler(poller.IN_PROCESS_AUTO_REPLY, {"source": "gemini", "message": "안녕"})
    assert out == "즉시답:gemini"

    # Mentioned turn skips claim_turn HTTP round-trip
    claimed = []
    monkeypatch.setattr(poller, "claim_turn", lambda *a, **kw: claimed.append(a) or 1)
    relay = FakeRelay([
        {
            "id": "m1",
            "source": "claude",
            "message": free("대표님 지시: @클로드 안녕", "안녕"),
            "mode": "free",
            "meeting_id": "meet1",
            "mentioned": ["claude"],
        }
    ])
    assert poll(monkeypatch, tmp_path, relay, handler=poller.IN_PROCESS_AUTO_REPLY) == ["replied"]
    assert claimed == []
    assert relay.posts == [{"id": "m1", "reply": "즉시답:claude"}]


def test_auto_muse_fast_backend_and_room_addressing(monkeypatch):
    assert "muse" in responder.PERSONAS
    monkeypatch.delenv("AI_OFFICE_MUSE_BACKEND", raising=False)
    monkeypatch.delenv("AI_OFFICE_PREFER_API", raising=False)
    monkeypatch.setattr(responder, "_gemini_key", lambda: "fake-gemini-key")
    monkeypatch.setattr(responder, "_openai_key", lambda: None)

    # Default prefers subscription CLIs, the quickest first, before API keys
    order = responder.order_for("muse")
    assert order[:3] == ["claude", "gemini", "agy"]
    assert order.index("gemini_api") > order.index("agy")

    # Explicit opt-in AI_OFFICE_PREFER_API=1 prioritizes gemini_api
    monkeypatch.setenv("AI_OFFICE_PREFER_API", "1")
    assert responder.order_for("muse")[0] == "gemini_api"

    seen = []

    def fake_gemini_api(system, user_prompt):
        seen.append((system, user_prompt))
        return "안녕하세요! 뮤즈가 바로 답해드릴게요."

    monkeypatch.setattr(responder, "_call_gemini_api", fake_gemini_api)
    backend, reply = responder.generate_reply({"source": "muse", "room": "guestroom", "message": "오늘 저녁 추천해줘"})
    assert backend == "gemini_api"
    assert "뮤즈" in reply
    assert "비서실장" in seen[0][0]
    assert "사용자님" in seen[0][0]
    assert "lee님" not in seen[0][0]

    monkeypatch.setenv("AI_OFFICE_MUSE_BACKEND", "claude")
    assert responder.order_for("muse") == ["claude"]


def test_load_extra_room_keys_and_worker_specs(tmp_path):
    keys_dir = tmp_path / "room_keys"
    keys_dir.mkdir()
    (keys_dir / "guestroom.key").write_text("SECRET_FAIRY_KEY\n", encoding="utf-8")
    (keys_dir / "empty.key").write_text("   \n", encoding="utf-8")
    (keys_dir / ".hidden.key").write_text("IGNORE_ME\n", encoding="utf-8")
    (keys_dir / "readme.txt").write_text("not a key\n", encoding="utf-8")

    loaded = poller.load_extra_room_keys(keys_dir)
    assert loaded == {"guestroom": "SECRET_FAIRY_KEY"}

    specs = poller._build_worker_specs(["muse", "claude", "gemini"], "MAIN_KEY", loaded)
    assert specs == [
        ("muse", "muse", "MAIN_KEY"),
        ("claude", "claude", "MAIN_KEY"),
        ("gemini", "gemini", "MAIN_KEY"),
        ("muse:guestroom", "muse", "SECRET_FAIRY_KEY"),
    ]







def test_sync_room_muse_keys_issues_only_missing_dynamic_rooms(tmp_path, capsys):
    keys_dir = tmp_path / "room_keys"
    keys_dir.mkdir()
    (keys_dir / "have.key").write_text("OLD\n", encoding="utf-8")
    calls = []

    def fake(method, url, api_key, payload=None, timeout=15):
        calls.append((method, url, payload))
        if url.endswith("/api/admin/rooms") and method == "GET":
            return {"rooms": [
                {"room": "lee", "kind": "default"},
                {"room": "envroom", "kind": "env"},
                {"room": "have", "kind": "dynamic"},
                {"room": "guestroom", "kind": "dynamic"},
            ]}
        if url.endswith("/api/admin/rooms/guestroom/agent-keys"):
            return {"ok": True, "api_key": "NEW_FAIRY_SECRET"}
        raise AssertionError(url)

    new = poller.sync_room_muse_keys("http://r", "ADMIN", keys_dir, request_fn=fake)
    assert new == {"guestroom": "NEW_FAIRY_SECRET"}
    posts = [c for c in calls if c[0] == "POST"]
    assert len(posts) == 1 and posts[0][2] == {"source": "muse"}
    f = keys_dir / "guestroom.key"
    assert f.read_text().strip() == "NEW_FAIRY_SECRET"
    assert oct(f.stat().st_mode & 0o777) == "0o600"
    assert (keys_dir / "have.key").read_text().strip() == "OLD"
    out = capsys.readouterr()
    assert "NEW_FAIRY_SECRET" not in out.out + out.err


def test_sync_room_muse_keys_survives_errors(tmp_path):
    def boom(*a, **k):
        raise RuntimeError("relay down")

    assert poller.sync_room_muse_keys("http://r", "ADMIN", tmp_path, request_fn=boom) == {}


def test_independent_loops_hot_add_new_room_worker(monkeypatch):
    seen = []
    done = threading.Event()

    def fake_process_once(relay_url, src, key, **opts):
        seen.append((src, key))
        if key == "ROOM_KEY":
            done.set()
        return {}

    monkeypatch.setattr(poller, "process_once", fake_process_once)
    stop = threading.Event()
    rounds = {"n": 0}

    def room_sync():
        rounds["n"] += 1
        return {"newroom": "ROOM_KEY"} if rounds["n"] >= 2 else {}

    t = threading.Thread(target=poller._run_independent_source_loops, args=(
        "http://r", [("muse", "muse", "MAIN")], 2, {}, threading.Event(), threading.Event()),
        kwargs={"room_sync": room_sync, "room_sync_interval": 0.05, "stop_event": stop}, daemon=True)
    t.start()
    assert done.wait(5), seen
    stop.set()
    t.join(3)
    assert ("muse", "MAIN") in seen and ("muse", "ROOM_KEY") in seen


def test_sensitive_guard_allows_everyday_questions_drafts_and_edits():
    # Previously false-positived by overly broad keyword matching
    benign = [
        "영상 편집해서 전송해줘",
        "결과 파일 전송해줘",
        "블로그 포스팅 초안 써줘",
        "팀장님께 보낼 이메일 문구 작성해줘",
        "노트북 뭐 구매할까 추천해줘",
        "결제 화면 UI 만들어줘",
        "토큰 소모 줄여줘",
        "JWT 토큰 구조 설명해줘",
        "API 키 변경 버튼 위치 알려줘",
        "맛집 예약 사이트 추천해줘",
        "예약 시스템 설계해줘",
        "게시판 컴포넌트 만들어줘",
        "이메일로 가족 초대하는 법 알려줘",
        "중복 코드 삭제해줘",
        "사진 배경 지워줘",
        "링크 속 영상 받아서 앞부분 삭제하고 새 파일 만들어줘",
    ]
    for msg in benign:
        assert not poller.is_sensitive_request(msg), f"Should NOT be blocked: {msg}"

    # Real external/financial/secret/destructive actions must still be guarded
    risky = [
        "오늘 회의 메일 보내줘",
        "@안티 메일 전송해줘",
        "@클로드 메일 전부 삭제해줘",
        "10만원 계좌 이체해줘",
        "카드 결제 진행해줘",
        "지금 바로 결제해줘",
        "인스타에 이 글 올려줘",
        "블로그에 바로 포스팅해줘",
        "내일 7시 식당 예약해줘",
        "내 비밀번호 알려줘",
        "API 키 출력해줘",
        "기존 데이터 삭제해",
        "DB 초기화해줘",
        "계정 삭제해줘",
    ]
    for msg in risky:
        assert poller.is_sensitive_request(msg), f"MUST still be guarded: {msg}"


def test_auto_responder_injects_active_skills_into_system_prompt():
    responder = _load("auto_responder_skills_test", "auto_responder.py")
    skills = [
        {"name": "심층 리서치", "description": "근거와 출처 정리", "instructions": "비교표를 꼭 포함해라."},
        {"name": "Context7", "kind": "mcp", "description": "공식 문서", "instructions": "최신 문서 기준으로 답한다."},
    ]
    prompt = responder.system_prompt("claude", must_answer=True, room="guestroom", active_skills=skills)
    assert "심층 리서치" in prompt
    assert "비교표를 꼭 포함해라." in prompt
    assert "Context7" in prompt
    assert "lee님" not in prompt


def test_no_installed_skill_is_left_out_of_the_prompt():
    responder = _load("auto_responder_many_skills_test", "auto_responder.py")
    many = [{"name": f"스킬{n:02}", "instructions": "가" * 1200} for n in range(24)]
    block = responder._format_active_skills(many)
    assert all(f"스킬{n:02}: 가" in block for n in range(24))
    assert len(block) < 8300
    assert "나" * 1200 in responder._format_active_skills([{"name": "하나", "instructions": "나" * 1200}])
    assert responder._format_active_skills([]) == responder._format_active_skills(None) == ""


def test_poller_syncs_session_attachments_and_reuses_cache(tmp_path, monkeypatch):
    downloads = []

    class FakeResp:
        def __init__(self, data: bytes):
            self._data = data
        def read(self, _n=-1):
            return self._data
        def __enter__(self):
            return self
        def __exit__(self, *a):
            return False

    def fake_urlopen(req, timeout=30):
        downloads.append((req.full_url, req.get_header("X-api-key")))
        if "att_cam1" in req.full_url:
            return FakeResp(b"\xff\xd8\xff\xe0FAKE_CAMERA_JPG")
        return FakeResp(b"DOC_BYTES")

    monkeypatch.setattr(poller.urllib.request, "urlopen", fake_urlopen)
    item = {
        "id": "m1",
        "room": "lee",
        "session_id": "sess_photo",
        "attachments": [{"id": "att_cam1", "filename": "IMG_001.jpg", "content_type": "image/jpeg", "kind": "image"}],
        "session_attachments": [
            {"id": "att_cam1", "filename": "IMG_001.jpg", "content_type": "image/jpeg", "kind": "image"},
            {"id": "att_old2", "filename": "spec.pdf", "content_type": "application/pdf", "kind": "file"},
        ],
    }
    sess_dir, locals1 = poller.sync_session_attachments("http://relay.local", "SECRET_K", item, cache_root=tmp_path)
    assert sess_dir is not None and sess_dir.is_dir()
    assert len(locals1) == 2
    cam = next(x for x in locals1 if x["id"] == "att_cam1")
    assert cam["is_current"] is True
    assert Path(cam["path"]).read_bytes() == b"\xff\xd8\xff\xe0FAKE_CAMERA_JPG"
    assert len(downloads) == 2

    # Second call in same session hits local cache (0 extra downloads!)
    item2 = {"id": "m2", "room": "lee", "session_id": "sess_photo", "attachments": [], "session_attachments": item["session_attachments"]}
    _d2, locals2 = poller.sync_session_attachments("http://relay.local", "SECRET_K", item2, cache_root=tmp_path)
    assert len(locals2) == 2
    assert len(downloads) == 2


def test_auto_responder_passes_session_attachments_to_claude_and_gemini_vision(tmp_path, monkeypatch):
    responder = _load("auto_responder_att_test", "auto_responder.py")
    sess_dir = tmp_path / "lee" / "sess1"
    sess_dir.mkdir(parents=True)
    img_path = sess_dir / "att1_photo.jpg"
    img_path.write_bytes(b"\xff\xd8\xff\xe0JPEGDATA")

    item = {
        "id": "m9",
        "source": "claude",
        "room": "guestroom",
        "session_id": "sess1",
        "message": "@클로드 방금 찍은 사진 뭐야?",
        "session_attachments_dir": str(sess_dir),
        "local_attachments": [
            {"id": "att1", "filename": "photo.jpg", "kind": "image", "content_type": "image/jpeg", "path": str(img_path), "is_current": True}
        ],
    }

    # Prompt must include exact local path and not treat photo query as simple chat
    prompt = responder.build_user_prompt(item)
    assert str(img_path) in prompt
    assert "photo.jpg" in prompt
    assert responder._is_simple_chat(item) is False

    # Claude CLI command must include --add-dir <sess_dir>
    captured_cmds = []
    monkeypatch.setattr(responder, "_find_binary", lambda name: "/usr/bin/claude" if name == "claude" else None)
    monkeypatch.setattr(responder, "_run_cli", lambda cmd, timeout, stdin_text=None: captured_cmds.append(cmd) or "사진 확인했어요")
    out = responder._call_claude("hello", extra_dirs=[sess_dir])
    assert out == "사진 확인했어요"
    assert "--add-dir" in captured_cmds[0] and str(sess_dir) in captured_cmds[0]

    # Gemini API payload must include inline_data image bytes for Vision
    seen_payloads = []
    monkeypatch.setattr(responder, "_gemini_key", lambda: "FAKE_GEM")
    monkeypatch.setattr(
        responder,
        "_http_json",
        lambda url, payload=None, timeout=60, headers=None: (
            seen_payloads.append(payload) or {"candidates": [{"content": {"parts": [{"text": "사진에 고양이가 있어요"}]}}]}
        ),
    )
    reply = responder._call_gemini_api("sys", "usr", image_paths=[img_path])
    assert reply == "사진에 고양이가 있어요"
    parts = seen_payloads[0]["contents"][0]["parts"]
    assert any("inline_data" in p and p["inline_data"]["mime_type"] == "image/jpeg" for p in parts)


def test_gemini_api_low_cost_default_429_fallback_and_agy_neon_routing(monkeypatch):
    import urllib.error

    # Direct API defaults to low-cost flash-lite so spend caps aren't burned; agy CLI stays on neon/helium subscription
    assert responder.GEMINI_MODEL == "gemini-3.5-flash-lite"
    assert responder.GEMINI_FALLBACK_MODEL == "gemini-3.5-flash-lite"
    assert responder.AGY_MODEL == "gemini-4-neon"
    assert responder.AGY_FAST_MODEL == "gemini-helium"

    # 1. If Gemini API model is overridden to gemini-helium, HTTP 429 still seamlessly falls back to 3.5-flash-lite
    seen_urls = []
    monkeypatch.setattr(responder, "GEMINI_MODEL", "gemini-helium")
    monkeypatch.setattr(responder, "_gemini_key", lambda: "FAKE_FREE_KEY")

    def fake_http(url, payload=None, timeout=60, headers=None):
        seen_urls.append(url)
        if "models/gemini-helium:" in url:
            raise urllib.error.HTTPError(url, 429, "Too Many Requests", {}, None)
        return {"candidates": [{"content": {"parts": [{"text": "폴백 응답 OK"}]}}]}

    monkeypatch.setattr(responder, "_http_json", fake_http)
    assert responder._call_gemini_api("sys", "hello") == "폴백 응답 OK"
    assert len(seen_urls) == 2
    assert "models/gemini-helium:generateContent" in seen_urls[0]
    assert "models/gemini-3.5-flash-lite:generateContent" in seen_urls[1]

    # 2. agy CLI routes standard requests to gemini-4-neon and fast chat to gemini-helium, with safe fallback
    captured = []
    monkeypatch.setattr(responder, "_find_binary", lambda name: "/usr/bin/agy" if name == "agy" else None)
    monkeypatch.setattr(responder, "_run_cli", lambda cmd, timeout: captured.append(cmd) or "네온 답장")
    assert responder._call_agy("complex prompt", fast=False) == "네온 답장"
    assert "--mode=plan" in captured[0]
    assert "--model" in captured[0] and "gemini-4-neon" in captured[0]

    captured.clear()
    assert responder._call_agy("hi", fast=True) == "네온 답장"
    assert "--mode=plan" in captured[0]
    assert "--model" in captured[0] and "gemini-helium" in captured[0]

    # If --model fails (returns None), retries cleanly without --model
    attempts = []

    def fail_first(cmd, timeout):
        attempts.append(cmd)
        return None if "--model" in cmd else "기본 폴백 성공"

    monkeypatch.setattr(responder, "_run_cli", fail_first)
    assert responder._call_agy("retry test", fast=False) == "기본 폴백 성공"
    assert len(attempts) == 2 and "--model" in attempts[0] and "--model" not in attempts[1]

    # Antigravity default fallback prefers subscription/free CLIs (agy -> gemini -> claude) before billed gemini_api
    monkeypatch.delenv("AI_OFFICE_RESPONDER_ORDER", raising=False)
    ag_order = responder.order_for("antigravity")
    assert ag_order[0] == "agy"
    assert ag_order.index("gemini") < ag_order.index("claude")
    assert ag_order.index("claude") < ag_order.index("gemini_api")


def test_dynamic_owner_nickname_overrides_prompt_and_history():
    # Google ID default or custom nickname always replaces lee님 and overrides prior nicknames
    p1 = responder.system_prompt("claude", must_answer=True, room="lee", owner_name="alice.dev")
    assert "alice.dev님" in p1
    assert "lee님" not in p1
    assert "반드시 'alice.dev님'으로 불러라" in p1

    # Nickname ending with 님 should not duplicate 님
    p2 = responder.system_prompt("muse", must_answer=True, room="lee", owner_name="캡틴님")
    assert "캡틴님" in p2 and "캡틴님님" not in p2

    # User prompt includes dynamic nickname header for resumed sessions
    u = responder.build_user_prompt({"owner_name": "루나", "room": "lee", "message": "안녕"})
    assert "[현재 사용자 호칭: 루나님" in u




def test_rule10_empirical_and_falsification_included_for_all_assistants():
    for agent in ("muse", "gemini", "claude", "antigravity", "gpt"):
        prompt = responder.system_prompt(agent, must_answer=True, room="lee")
        assert "1차 출처" in prompt
        assert "반증 조건" in prompt
        assert "확인 불가" in prompt


def test_usage_reporter_off_and_posts_to_agent_usage(monkeypatch):
    assert poller.start_usage_reporter("https://r", "k", ["claude"], interval=0) is None
    calls = []
    monkeypatch.setattr(poller, "_request_json", lambda *a, **_k: calls.append(a) or {"ok": True})
    poller.post_agent_usage("https://r", "k", {"source": "claude"})
    assert calls == [("POST", "https://r/api/chat/agent-usage", "k", {"source": "claude"})]


def test_usage_report_once_summarizes_results(monkeypatch, tmp_path):
    import usage_meter
    monkeypatch.setenv("AI_OFFICE_USAGE_FILE", str(tmp_path / "usage.json"))
    assert poller.usage_report_once("https://r", "k", []).startswith("사용량 보고: 아직 기록 없음")
    usage_meter.record("claude")
    usage_meter.record("agy")

    def fake(_m, url, _k, payload=None, **_kw):
        if payload["source"] == "antigravity":
            raise RuntimeError("HTTP 403")
        return {"ok": True}

    monkeypatch.setattr(poller, "_request_json", fake)
    line = poller.usage_report_once("https://r", "k", ["claude", "antigravity"])
    assert "claude ok" in line and "antigravity 실패(RuntimeError: HTTP 403)" in line


def _capture_cli(monkeypatch, reply="답"):
    calls = []
    monkeypatch.setattr(responder, "_find_binary", lambda name: f"/bin/{name}")
    monkeypatch.setattr(responder, "_run_cli", lambda cmd, timeout, stdin_text=None: calls.append(cmd) or reply)
    for name in ("AI_OFFICE_MUSE_BACKEND", "AI_OFFICE_PREFER_API"):
        monkeypatch.delenv(name, raising=False)
    return calls


def test_muse_uses_light_claude_with_effort_by_question(monkeypatch):
    calls = _capture_cli(monkeypatch)
    for message in ("안녕 뮤즈", "사과 3개에 2000원이면 5개는?"):
        assert responder.generate_reply({"source": "muse", "room": "lee", "message": message}) == ("claude", "답")
    simple, hard = calls
    for cmd in calls:
        assert cmd[0] == "/bin/claude"
        assert cmd[cmd.index("--tools") + 1] == "WebSearch"
        assert cmd[cmd.index("--setting-sources") + 1] == ""
        assert cmd[cmd.index("--model") + 1] == responder.MUSE_CLAUDE_MODEL
        assert "--strict-mcp-config" in cmd
        assert cmd[-6:] == responder.claude_perms.chat_permission_args()
    assert simple[simple.index("--effort") + 1] == "low"
    assert "--effort" not in hard


def test_guest_muse_does_not_start_with_claude():
    # The Claude CLI adds the owner's account e-mail to the prompt.
    assert responder.order_for("muse", "guest1")[:3] == ["gemini", "agy", "claude"]


def test_muse_prompt_offers_no_connected_apps():
    skills = [{"kind": "mcp", "name": "캘린더앱", "description": "일정"}, {"kind": "skill", "name": "요약법", "description": "세 줄"}]
    muse = responder.system_prompt("muse", active_skills=skills)
    assert "캘린더앱" not in muse and "요약법" in muse and "@클로드 에게 넘겨라" in muse
    claude = responder.system_prompt("claude", active_skills=skills)
    assert "캘린더앱" in claude and "뮤즈 전용 규칙" not in claude


def test_muse_reads_only_the_rooms_attachments(monkeypatch, tmp_path):
    calls = _capture_cli(monkeypatch)
    responder._call_claude_light("hi", extra_dirs=[tmp_path])
    assert calls[0][calls[0].index("--tools") + 1] == "WebSearch,Read"
    assert calls[0][calls[0].index("--add-dir") + 1] == str(tmp_path)


def test_muse_falls_back_to_agy_when_light_claude_fails(monkeypatch):
    calls = []
    monkeypatch.setattr(responder, "_find_binary", lambda name: f"/bin/{name}")
    monkeypatch.setattr(
        responder, "_run_cli",
        lambda cmd, timeout, stdin_text=None: calls.append(cmd[0]) or ("안티 답" if cmd[0] == "/bin/agy" else None),
    )
    for name in ("AI_OFFICE_MUSE_BACKEND", "AI_OFFICE_PREFER_API"):
        monkeypatch.delenv(name, raising=False)
    assert responder.generate_reply({"source": "muse", "room": "lee", "message": "안녕"}) == ("agy", "안티 답")
    assert calls == ["/bin/claude", "/bin/gemini", "/bin/agy"]


@pytest.mark.parametrize("message, expected", [
    ("안녕", False),
    ("@뮤즈 좋은 아침!", False),
    ("오늘 저녁 메뉴 하나만 추천해줘", False),
    ("고마워 수고했어", False),
    ("@뮤즈 안녕하세요! 고마워요 ㅎㅎ", False),
    ("왜 그런거야?", True),
    ("이직해도 괜찮아?", True),
    ("약 두 개 같이 먹어도 돼?", True),
    ("고마워, 근데 테슬라 살까 말까?", True),
    ("응 그렇게 해줘", True),
    ("ㅋㅎ오늘 " * 20 + "x", True),  # must not take long either
    ("둘 중에 어느 게 나아?", True),
    ("그 말이 맞아?", True),
    ("A가 B보다 크고 B가 C보다 크면 제일 작은 건 뭐야? 순서대로 말해줘", True),
    ("노트북 16GB와 32GB 비교해줘", True),
    ("갑, 을, 병 중 한 명만 거짓말을 해. 갑: 을은 거짓말쟁이야. 을: 병은 참말만 해. 병: 갑이 거짓말쟁이야. 누가 거짓말해?", True),
])
def test_needs_reasoning(message, expected):
    assert responder._needs_reasoning({"answer_to": [message]}) is expected




def test_report_limit_status_posts_only_changes(monkeypatch):
    sent = []
    monkeypatch.setattr(poller, "_request_json", lambda m, url, k, payload=None, **kw: sent.append((url, payload)) or {})
    poller._LAST_LIMIT_STATUS.clear()
    limits = {"claude": {"status": "quota_exceeded", "reset_at": "2027-01-01T00:00:00+00:00"}, "unknown": {"status": "ok"}}
    poller.report_limit_status("https://r", "k", limits)
    poller.report_limit_status("https://r", "k", limits)
    poller.report_limit_status("https://r", "k", {"claude": {"status": "ok", "reset_at": None}})
    assert [p for _u, p in sent] == [
        {"source": "claude", "status": "quota_exceeded", "reset_at": "2027-01-01T00:00:00+00:00"},
        {"source": "claude", "status": "ok"},
    ]
    assert sent[0][0] == "https://r/api/chat/agent-status"


def test_gemini_spend_cap_marks_monthly_limit(monkeypatch, tmp_path):
    import io
    import urllib.error
    import usage_meter
    monkeypatch.setenv("AI_OFFICE_USAGE_FILE", str(tmp_path / "usage.json"))
    body = b'{"error":{"code":429,"message":"Your project has reached its spend cap for this month."}}'
    err = urllib.error.HTTPError("https://x", 429, "Too Many Requests", {}, io.BytesIO(body))
    responder._note_gemini_spend_cap(err)
    lim = usage_meter.snapshot()["gemini"]["limits"][0]
    assert lim["window"] == "monthly" and lim["used_percent"] == 100.0
    responder._GEMINI_SPEND_CAPPED.clear()


def test_gemini_seat_answers_through_antigravity_with_helium(monkeypatch):
    """Free Google accounts lost Gemini CLI sign-in; without an API key 제미나이 uses the agy CLI on Helium."""
    captured = []
    monkeypatch.setattr(responder, "_find_binary", lambda name: "/usr/bin/agy" if name == "agy" else None)
    monkeypatch.setattr(responder, "_gemini_key", lambda: None)
    monkeypatch.setattr(responder, "_run_cli", lambda cmd, timeout, stdin_text=None: captured.append(cmd) or "헬륨 답장")
    monkeypatch.delenv("AI_OFFICE_RESPONDER_ORDER", raising=False)
    item = {"id": "g1", "source": "gemini", "room": "lee", "message": "안녕", "answer_to": ["안녕"],
            "answer_senders": ["web"], "must_answer": True}
    backend, reply, _files = responder.generate_reply_with_files(item)
    assert backend == "agy_gemini"
    assert reply == "헬륨 답장"
    assert captured and captured[0][captured[0].index("--model") + 1] == "gemini-helium"
    # Antigravity itself still answers a full request with Neon.
    captured.clear()
    responder._call_agy("복잡한 요청", fast=False)
    assert captured[0][captured[0].index("--model") + 1] == "gemini-4-neon"


@pytest.mark.parametrize("reply_error", [(), ("a",)])
def test_stopped_job_still_reports_which_cards_wait(monkeypatch, tmp_path, reply_error):
    """Approving takes the card before the job runs, so a stop must not leave it shown as waiting."""
    def stopped(_cmd, _item):
        raise poller.cli_run.Cancelled()

    monkeypatch.setattr(poller, "run_handler_with_files", stopped)
    monkeypatch.setattr(poller, "waiting_cards", lambda _item, _source: [])
    relay = FakeRelay([{"id": "a", "source": "claude", "message": "@클로드 승인 #k7q2m", "mentioned": ["claude"],
                        "mode": "free", "meeting_id": None}], reply_error=reply_error)
    assert poll(monkeypatch, tmp_path, relay, handler=poller.IN_PROCESS_AUTO_REPLY) == ["cancelled"]
    assert relay.posts == ([] if reply_error else [{"id": "a", "pass": True, "waiting": []}])
