"""비서별 연결 상태(ok / fail / unknown)를 읽기 전용으로 알려 준다.

모델을 부르지 않는다. 그래서 CLI나 키가 있다는 것만으로는 "ok"라고 하지 않는다:
로그인이 풀렸거나 한도를 다 쓴 경우를 알 수 없기 때문이다.

- fail: 이 컴퓨터에 그 비서가 쓸 백엔드가 하나도 없거나, 마지막 답변이 실패했다.
- ok: 백엔드가 있고, 호출한 쪽이 알려 준 마지막 답변이 성공이다.
- unknown: 판단할 근거가 없다. 이 컴퓨터가 대신 답하지 않는 비서(릴레이 전용 등)도 여기에 든다.
"""

from __future__ import annotations

from collections.abc import Collection, Iterable, Mapping

import auto_responder

OK = "ok"
FAIL = "fail"
UNKNOWN = "unknown"

DEFAULT_SOURCES = ("muse", "gemini", "claude", "antigravity")


def connection_statuses(
    sources: Iterable[str] = DEFAULT_SOURCES,
    *,
    last_ok: Mapping[str, bool] | None = None,
    available: Collection[str] | None = None,
) -> dict[str, str]:
    """{비서 이름: "ok" | "fail" | "unknown"}.

    last_ok는 비서별 마지막 답변의 성공 여부, available은 쓸 수 있는 백엔드 이름이다.
    available을 생략하면 auto_responder.detect_backends()로 확인한다.
    이때 로컬 서버와 키체인을 확인하느라 몇 초 이상 걸릴 수 있으니 화면 스레드에서 부르지 않는다.
    """
    if available is None:
        try:
            available = auto_responder.detect_backends()
        except Exception:
            available = None
    results = last_ok or {}
    known = {*DEFAULT_SOURCES, *auto_responder.EXTRA_AGENT_IDS}
    return {s: _status(s, results.get(s), available) if s in known else UNKNOWN for s in sources}


def _status(source: str, last: bool | None, available: Collection[str] | None) -> str:
    if last is False:
        return FAIL
    if available is None:
        return UNKNOWN
    try:
        order = auto_responder.order_for(source)
    except Exception:
        return UNKNOWN
    if not order:
        return UNKNOWN
    # order_for의 "profile"은 detect_backends에서는 "profile:<비서>"로 나온다.
    if not any((f"profile:{source}" if name == "profile" else name) in available for name in order):
        return FAIL
    return OK if last is True else UNKNOWN
