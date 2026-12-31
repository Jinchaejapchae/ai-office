import datetime as dt
import json

import usage_meter as um

KST = dt.timezone(dt.timedelta(hours=9))


def _stream(*events):
    return "\n".join(json.dumps(e) for e in events) + "\n"


def test_split_claude_stream_returns_result_line_and_limits():
    result = {"type": "result", "result": "안녕하세요", "session_id": "s1",
              "usage": {"input_tokens": 10, "cache_read_input_tokens": 90, "output_tokens": 7}}
    out = _stream(
        {"type": "system", "subtype": "init"},
        {"type": "rate_limit_event", "rate_limit_info": {"status": "allowed", "rateLimitType": "five_hour",
                                                         "utilization": 0.38, "resetsAt": 1798700000}},
        {"type": "rate_limit_event", "rate_limit_info": {"status": "allowed_warning", "rateLimitType": "seven_day",
                                                         "utilization": 81, "resetsAt": "2027-01-04T00:00:00Z"}},
        result,
    )
    line, limits = um.split_claude_stream(out)
    assert json.loads(line)["result"] == "안녕하세요"
    by = {lim["window"]: lim for lim in limits}
    assert by["five_hour"]["used_percent"] == 38.0
    assert by["five_hour"]["resets_at"].startswith("2026-12-31")
    assert by["seven_day"]["used_percent"] == 81.0
    assert um.claude_tokens(line) == (100, 7)


def test_split_claude_stream_keeps_plain_json_and_text():
    plain = json.dumps({"result": "hi", "session_id": "s"})
    assert um.split_claude_stream(plain) == (plain, [])
    assert um.split_claude_stream("그냥 글") == ("그냥 글", [])


def test_rejected_without_utilization_counts_as_full():
    limits = um.claude_rate_limits([json.dumps(
        {"type": "rate_limit_event", "rate_limit_info": {"status": "rejected", "rateLimitType": "five_hour"}})])
    assert limits == [{"window": "five_hour", "used_percent": 100.0, "resets_at": None}]


def test_record_and_snapshot_roll_over_days_and_drop_past_limits(tmp_path):
    path = tmp_path / "usage.json"
    day1 = dt.datetime(2026, 12, 31, 10, 0, tzinfo=KST)
    um.record("claude", input_tokens=100, output_tokens=20, path=path, now=day1,
              limits=[{"window": "five_hour", "used_percent": 40.0, "resets_at": "2026-12-31T03:00:00+00:00"}])
    um.record("claude", input_tokens=50, output_tokens=5, path=path, now=day1)
    um.record("gemini_api", input_tokens=7, output_tokens=3, path=path, now=day1)
    um.record("unknown", path=path, now=day1)
    snap = um.snapshot(path=path, now=day1)
    assert snap["claude"]["today"] == {"calls": 2, "input_tokens": 150, "output_tokens": 25}
    assert snap["claude"]["limits"][0]["used_percent"] == 40.0
    assert snap["gemini"]["this_month"]["calls"] == 1
    assert set(snap) == {"claude", "gemini"}

    later = dt.datetime(2027, 1, 1, 9, 0, tzinfo=KST)
    snap2 = um.snapshot(path=path, now=later)
    assert snap2["claude"]["today"]["calls"] == 0
    assert snap2["claude"]["this_month"]["calls"] == 0
    assert snap2["claude"]["limits"] == [{"window": "five_hour", "used_percent": 0.0, "resets_at": None}]


def test_report_filters_sources_and_swallows_errors(tmp_path):
    path = tmp_path / "usage.json"
    um.record("claude", path=path)
    um.record("agy", path=path)
    sent = []

    def post(payload):
        if payload["source"] == "antigravity":
            raise RuntimeError("relay down")
        sent.append(payload)

    assert um.report(post, ["claude", "antigravity"], path=path) == 1
    assert sent[0]["source"] == "claude" and sent[0]["today"]["calls"] == 1
    sent.clear()
    assert um.report(post, ["gpt"], path=path) == 1  # a model with no answers yet still gets a zero row
    assert sent == [{"source": "gpt", "today": {"calls": 0, "input_tokens": 0, "output_tokens": 0},
                     "this_month": {"calls": 0, "input_tokens": 0, "output_tokens": 0}, "limits": [], "limits_at": None}]


def test_meter_can_be_turned_off(tmp_path, monkeypatch):
    path = tmp_path / "usage.json"
    monkeypatch.setenv("AI_OFFICE_USAGE_METER", "0")
    um.record("claude", path=path)
    assert not path.exists()


def test_gemini_tokens_reads_usage_metadata():
    data = {"usageMetadata": {"promptTokenCount": 12, "candidatesTokenCount": 30, "thoughtsTokenCount": 5}}
    assert um.gemini_tokens(data) == (12, 35)
    assert um.gemini_tokens({}) == (0, 0)


def test_unified_windows_from_real_cli_output():
    line = (
        '{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","resetsAt":1798720200,'
        '"rateLimitType":"five_hour","overageStatus":"rejected","isUsingOverage":false,'
        '"unifiedWindows":{"five_hour":{"utilization":0.02,"resetsAt":1798720200,"status":"allowed"},'
        '"seven_day":{"utilization":0.01,"resetsAt":1799262000,"status":"allowed"}},"usageScopes":{"others":{}}}}'
    )
    by = {lim["window"]: lim for lim in um.claude_rate_limits([line])}
    assert by["five_hour"]["used_percent"] == 2.0
    assert by["seven_day"]["used_percent"] == 1.0
    assert by["seven_day"]["resets_at"].startswith("2027-01-0")


def test_note_limits_stores_without_counting_and_clears(tmp_path):
    path = tmp_path / "usage.json"
    um.note_limits("gemini_api", [{"window": "monthly", "used_percent": 100.0, "resets_at": None}], path=path)
    snap = um.snapshot(path=path)
    assert snap["gemini"]["today"]["calls"] == 0
    assert snap["gemini"]["limits"][0]["used_percent"] == 100.0
    um.note_limits("gemini_api", [], path=path)
    assert um.snapshot(path=path)["gemini"]["limits"] == []
    um.record("muse", path=path)
    assert um.snapshot(path=path)["muse"]["today"]["calls"] == 1


AGY_USAGE = """Quota:
Gemini Models          Weekly Limit Remaining     14%   2027-01-03 23:43 UTC
Gemini Models          Five Hour Limit Remaining  100%  2026-12-31 13:56 UTC
Claude and GPT models  Weekly Limit Remaining     100%
Claude and GPT models  Five Hour Limit Remaining  100%
"""


def test_agy_quota_limits_reads_the_model_group():
    gem = um.agy_quota_limits(AGY_USAGE, "gemini-4-neon")
    assert gem == [
        {"window": "seven_day", "used_percent": 86.0, "resets_at": "2027-01-03T23:43:00+00:00"},
        {"window": "five_hour", "used_percent": 0.0, "resets_at": "2026-12-31T13:56:00+00:00"},
    ]
    other = um.agy_quota_limits(AGY_USAGE, "claude-sonnet")
    assert [lim["resets_at"] for lim in other] == [None, None]
    assert um.agy_quota_limits("no quota here") == []
    tabbed = ("Gemini Models\tWeekly Limit Remaining\t14%\t2027-01-03T23:43:34Z\n"
              "Gemini Models\tFive Hour Limit Remaining\t100%\t2026-12-31T14:18:43Z\n"
              "Claude and GPT models\tWeekly Limit Remaining\t100%\t\n")
    assert um.agy_quota_limits(tabbed, "gemini-4-neon") == [
        {"window": "seven_day", "used_percent": 86.0, "resets_at": "2027-01-03T23:43:34+00:00"},
        {"window": "five_hour", "used_percent": 0.0, "resets_at": "2026-12-31T14:18:43+00:00"},
    ]


def test_refresh_agy_limits_stores_limits(monkeypatch, tmp_path):
    import subprocess
    import shutil
    path = tmp_path / "usage.json"
    seen = {}
    monkeypatch.setattr(shutil, "which", lambda name, path=None: seen.update(path=path) or "/bin/agy")
    monkeypatch.delenv("SSH_CONNECTION", raising=False)
    monkeypatch.setattr(subprocess, "run",
                        lambda *a, **k: seen.update(env=k["env"]) or subprocess.CompletedProcess(a, 0, AGY_USAGE, ""))
    assert um.refresh_agy_limits("gemini-4-neon", path=path) == "ok"
    assert seen["env"]["SSH_CONNECTION"]
    assert ".antigravity" in seen["path"]
    assert um.snapshot(path=path)["antigravity"]["limits"][0]["used_percent"] == 86.0


def test_codex_session_limits_reads_and_deletes_only_this_run(tmp_path):
    import json as _json
    import time as _time
    work = tmp_path / "ai-office-x1"  # already removed, like a finished run's temp folder
    day = tmp_path / "home" / "sessions" / "2026" / "12" / "31"
    day.mkdir(parents=True)
    rl = {"limit_id": "codex", "primary": {"used_percent": 7.0, "window_minutes": 43200, "resets_at": 1799806203},
          "secondary": None, "plan_type": "free"}
    ours = day / "rollout-a.jsonl"
    ours.write_text("\n".join([
        _json.dumps({"type": "session_meta", "payload": {"id": "a", "cwd": str(work)}}),
        _json.dumps({"type": "event_msg", "payload": {"type": "token_count", "rate_limits": rl}}),
    ]))
    other = day / "rollout-b.jsonl"
    other.write_text(_json.dumps({"type": "session_meta", "payload": {"id": "b", "cwd": "/elsewhere"}}))
    running = tmp_path / "ai-office-x2"
    running.mkdir()
    live = day / "rollout-c.jsonl"
    live.write_text(_json.dumps({"type": "session_meta", "payload": {"id": "c", "cwd": str(running)}}))
    limits = um.codex_session_limits(_time.time() - 1, home=tmp_path / "home")
    assert limits == [{"window": "monthly", "used_percent": 7.0, "resets_at": "2027-01-13T02:10:03+00:00"}]
    assert not ours.exists() and other.exists() and live.exists()


def test_muse_row_shows_the_limits_of_the_model_it_answered_with(tmp_path, monkeypatch):
    path = tmp_path / "usage.json"
    monkeypatch.delenv("AI_OFFICE_MUSE_BACKEND", raising=False)
    lim = [{"window": "five_hour", "used_percent": 3.0, "resets_at": None}]
    um.record("claude", limits=lim, path=path)
    um.note_limits("agy", [{"window": "seven_day", "used_percent": 86.0, "resets_at": None}], path=path)
    sent = []
    um.report(sent.append, ["muse"], path=path)  # no muse answer yet: default path is Claude
    assert sent[0]["via"] == "claude" and sent[0]["limits"] == lim and sent[0]["today"]["calls"] == 0
    um.record("muse", via="agy", path=path)
    muse = um.snapshot(path=path)["muse"]
    assert muse["via"] == "antigravity" and muse["limits"][0]["used_percent"] == 86.0
    assert muse["today"]["calls"] == 1
