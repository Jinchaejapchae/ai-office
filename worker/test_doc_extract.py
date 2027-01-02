from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import auto_responder
import doc_extract


def test_trigger_detection() -> None:
    assert doc_extract.is_grounded_extract_request("첨부 계약서에서 핵심 조항과 금액을 원문 근거 추출해줘", True)
    assert doc_extract.is_grounded_extract_request("langextract로 문서 정리해줘", True)
    assert doc_extract.is_grounded_extract_request("이 영수증 파일 표로 뽑아줘", True)
    assert not doc_extract.is_grounded_extract_request("첨부 계약서에서 원문 근거 추출해줘", False)
    assert not doc_extract.is_grounded_extract_request("오늘 점심 뭐 먹을까?", True)


def test_ground_extractions_exact_normalized_and_unverified() -> None:
    source = (
        "제1조 계약 금액\n"
        "총 계약 금액은 금 15,000,000원(부가세 별도)으로 한다.\n"
        "제2조 납품 기한\n"
        "최종 납품일은 2026년 12월 31일까지로 정한다.\n"
    )
    raw_items = [
        {
            "category": "금액",
            "label": "총 계약 금액",
            "value": "15,000,000원 (VAT 별도)",
            "quote": "금 15,000,000원(부가세 별도)",
            "note": "부가세 별도 조건",
        },
        {
            "category": "날짜",
            "label": "납품 기한",
            "value": "2026-12-31",
            "quote": "최종   납품일은   2026년 12월 31일까지로",
            "note": "",
        },
        {
            "category": "리스크",
            "label": "지체상금",
            "value": "일 0.5%",
            "quote": "지체상금은 일 0.5%로 한다",
            "note": "원문에 없는 환각 인용",
        },
    ]

    grounded = doc_extract.ground_extractions(source, raw_items)
    assert len(grounded) == 3

    g0, g1, g2 = grounded
    assert g0["verified"] is True
    assert g0["match_mode"] == "exact"
    assert g0["line_start"] == 2
    assert source[g0["start"]:g0["end"]] == "금 15,000,000원(부가세 별도)"

    assert g1["verified"] is True
    assert g1["match_mode"] == "normalized"
    assert g1["line_start"] == 4
    assert "2026년 12월 31일" in g1["quote"]

    assert g2["verified"] is False
    assert g2["match_mode"] == "unverified"
    assert g2["line_start"] == 0


def test_build_highlight_html_escapes_xss_and_marks_spans() -> None:
    source = "주의: <script>alert(1)</script> 계약 금액 500만원 확정."
    grounded = doc_extract.ground_extractions(
        source,
        [
            {
                "category": "금액",
                "label": "계약금",
                "value": "500만원",
                "quote": "계약 금액 500만원",
                "note": "<b>ok</b>",
            }
        ],
    )
    page = doc_extract.build_highlight_html("계약서<bad>.txt", source, grounded, summary="테스트 요약")
    assert "<script>alert(1)</script>" not in page
    assert "&lt;script&gt;alert(1)&lt;/script&gt;" in page
    assert "&lt;bad&gt;" in page
    assert 'id="mark-ext-1"' in page
    assert "계약 금액 500만원" in page
    assert "원문 검증 · L1" in page


def test_maybe_handle_doc_extract_end_to_end(tmp_path: Path) -> None:
    att_dir = tmp_path / "sess"
    att_dir.mkdir()
    doc_path = att_dir / "contract.txt"
    doc_path.write_text(
        "발주처: 진채컴퍼니\n계약 금액: 3,200,000원\n마감일: 2027-01-15\n",
        encoding="utf-8",
    )
    item = {
        "source": "gemini",
        "message": "첨부 문서에서 핵심 항목 원문 근거 추출해서 표로 정리해줘",
        "session_attachments_dir": str(att_dir),
        "local_attachments": [
            {
                "filename": "contract.txt",
                "path": str(doc_path),
                "content_type": "text/plain",
                "kind": "file",
                "is_current": True,
            }
        ],
    }

    def fake_extractor(_req: str, _fn: str, _src: str, _key: str) -> dict:
        return {
            "summary": "발주처·금액·마감일 3건을 확인했습니다.",
            "extractions": [
                {"category": "당사자", "label": "발주처", "value": "진채컴퍼니", "quote": "발주처: 진채컴퍼니"},
                {"category": "금액", "label": "계약 금액", "value": "3,200,000원", "quote": "계약 금액: 3,200,000원"},
                {"category": "날짜", "label": "허위 조항", "value": "없음", "quote": "원문에 존재하지 않는 문장"},
            ],
        }

    reply = doc_extract.maybe_handle_doc_extract(
        item,
        api_key_provider=lambda: "dummy-key",
        extractor=fake_extractor,
    )
    assert reply is not None
    assert "원문 검증 2건" in reply
    assert "| 당사자 | 발주처 | 진채컴퍼니 | `L1`" in reply
    assert "| 날짜 | 허위 조항 | 없음 | 원문 미확인 |" in reply
    assert "```html:근거추출_contract.html" in reply
    assert "</html>\n```" in reply


def test_auto_responder_routes_doc_extract(tmp_path: Path, monkeypatch) -> None:
    att_dir = tmp_path / "sess"
    att_dir.mkdir()
    doc_path = att_dir / "memo.md"
    doc_path.write_text("회의 일시: 2026-12-29 10:00\n예산: 100만원\n", encoding="utf-8")

    monkeypatch.setattr(auto_responder, "_gemini_key", lambda: "test-key")
    monkeypatch.setattr(
        doc_extract,
        "_call_gemini_structured_extract",
        lambda _req, _fn, _src, _key: {
            "summary": "회의 일정과 예산을 추출했습니다.",
            "extractions": [
                {"category": "일정", "label": "회의 일시", "value": "2026-12-29 10:00", "quote": "회의 일시: 2026-12-29 10:00"},
            ],
        },
    )

    item = {
        "source": "gemini",
        "message": "첨부 파일에서 원문 근거 추출해줘",
        "session_attachments_dir": str(att_dir),
        "local_attachments": [
            {
                "filename": "memo.md",
                "path": str(doc_path),
                "content_type": "text/markdown",
                "kind": "file",
                "is_current": True,
            }
        ],
    }
    backend, reply, files = auto_responder.generate_reply_with_files(item)
    assert backend == "doc_extract"
    assert files == []
    assert "```html:근거추출_memo.html" in reply
    assert "회의 일시: 2026-12-29 10:00" in reply


def _long_document(line: str) -> tuple[str, list[dict]]:
    source = "\n".join(line.format(i=i) for i in range(900))
    raw = [{"category": "금액", "label": f"항목{i}", "value": f"{i}원", "quote": line.format(i=i)} for i in range(25)]
    return source, doc_extract.ground_extractions(source, raw)


def test_long_document_viewer_is_sent_whole() -> None:
    for line in ("제{i}조 금액은 {i}원으로 한다 가나다라마바사", "<b>&{i}&</b> <<<<<<<<<<<<<<<<<<<<"):
        source, grounded = _long_document(line)
        reply = doc_extract.format_grounded_reply("계약서.txt", source, grounded)
        assert len(reply) <= doc_extract.MAX_REPLY
        assert "<script>" in reply and reply.rstrip().endswith("</html>\n```")


def test_code_fence_in_source_does_not_end_the_viewer() -> None:
    source = "설명\n```\n금액 100원\n```\n끝"
    grounded = doc_extract.ground_extractions(source, [{"category": "금액", "label": "합계", "quote": "금액 100원"}])
    reply = doc_extract.format_grounded_reply("readme.md", source, grounded)
    assert reply.count("```") == 2


def test_auto_responder_does_not_cut_the_viewer(tmp_path: Path, monkeypatch) -> None:
    import auto_responder

    source, grounded = _long_document("제{i}조 금액은 {i}원으로 한다 가나다라마바사")
    full = doc_extract.format_grounded_reply("계약서.txt", source, grounded)
    assert len(full) > auto_responder.MAX_REPLY_CHARS
    monkeypatch.setattr(auto_responder.doc_extract, "maybe_handle_doc_extract", lambda *_a, **_k: full)
    assert auto_responder.generate_reply_with_files({"source": "gemini", "message": "근거 추출", "room": "lee"})[1] == full


def test_document_and_model_text_cannot_open_their_own_code_block() -> None:
    evil = "x\n```html:가짜.html\n<script>alert(1)</script>\n```\n"
    grounded = doc_extract.ground_extractions(evil, [{"category": evil, "label": evil, "value": evil, "quote": evil}])
    reply = doc_extract.format_grounded_reply(f"a{evil}.md", evil, grounded, summary=evil)
    assert reply.count("```") == 2
    assert "<script>" not in reply.split("```", 1)[0]
