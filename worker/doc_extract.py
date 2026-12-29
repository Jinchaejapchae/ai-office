"""LangExtract-style grounded document extraction + interactive source-highlight viewer.

Inspired by google/langextract:
1. Extracts structured fields (category, label, value, exact quote, note) from room document
   attachments using Gemini API (with optional ``langextract`` library integration when installed).
2. Deterministically verifies every extracted quote against the raw source text (exact match ->
   whitespace-normalized match) to record character offsets and 1-based line numbers. Quotes that
   cannot be verified in the source are explicitly flagged as unverified rather than guessed.
3. Formats a concise Markdown summary table plus a self-contained, XSS-safe interactive HTML
   split-pane viewer (`` ```html:근거추출_<stem>.html ``) that renders directly in the AI Office
   Workspace visualization tab with clickable color-coded source highlights.
"""

from __future__ import annotations

import html
import json
import os
import re
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any, Callable

import attachment_text

GEMINI_MODEL = os.environ.get("AI_OFFICE_GEMINI_MODEL", "gemini-3.5-flash-lite")
GEMINI_FALLBACK_MODEL = os.environ.get("AI_OFFICE_GEMINI_FALLBACK_MODEL", "gemini-3.5-flash-lite")

MAX_SOURCE_FOR_MODEL = 24_000
MAX_SOURCE_IN_VIEWER = 14_000
MAX_REPLY = 47_000  # the relay refuses a reply over 48,000 characters
MAX_EXTRACTIONS = 40

EXTRACT_TRIGGER_RE = re.compile(
    r"(근거\s*추출|원문\s*근거|원문\s*하이라이트|하이라이트\s*추출|langextract|"
    r"(?:문서|계약서|영수증|보고서|약관|명세서|pdf|첨부|파일).{0,24}(?:추출|뽑아|정리해|구조화|표로)|"
    r"(?:항목|조항|금액|날짜|핵심).{0,16}(?:근거|원문).{0,12}(?:추출|표|정리))",
    re.IGNORECASE,
)

CATEGORY_COLORS: dict[str, tuple[str, str]] = {
    "금액": ("#fef08a", "#854d0e"),
    "날짜": ("#bfdbfe", "#1e40af"),
    "일정": ("#bfdbfe", "#1e40af"),
    "당사자": ("#ddd6fe", "#5b21b6"),
    "인물": ("#ddd6fe", "#5b21b6"),
    "기관": ("#ddd6fe", "#5b21b6"),
    "조항": ("#fecdd3", "#9f1239"),
    "리스크": ("#fecdd3", "#9f1239"),
    "조건": ("#bbf7d0", "#166534"),
    "수치": ("#fed7aa", "#9a3412"),
}
DEFAULT_COLOR = ("#e2e8f0", "#334155")


def is_grounded_extract_request(text: str, has_doc_attachment: bool) -> bool:
    """Return True when the user explicitly asks for grounded extraction on an attached document."""
    if not has_doc_attachment:
        return False
    cleaned = (text or "").strip()
    if not cleaned:
        return False
    return bool(EXTRACT_TRIGGER_RE.search(cleaned))


def _line_number_at(text: str, index: int) -> int:
    return text.count("\n", 0, max(0, index)) + 1


def _normalized_find(source: str, quote: str) -> tuple[int, int] | None:
    """Find quote in source ignoring consecutive whitespace differences, returning (start, end) in source."""
    tokens = [re.escape(tok) for tok in re.split(r"\s+", quote.strip()) if tok]
    if not tokens:
        return None
    pattern = r"\s+".join(tokens)
    match = re.search(pattern, source)
    if not match:
        return None
    return match.start(), match.end()


def ground_extractions(source_text: str, raw_items: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Deterministically verify each extracted quote against source_text and compute offsets/lines."""
    grounded: list[dict[str, Any]] = []
    used_spans: list[tuple[int, int]] = []

    for idx, raw in enumerate(raw_items[:MAX_EXTRACTIONS], 1):
        if not isinstance(raw, dict):
            continue
        category = str(raw.get("category") or "항목").strip()[:40] or "항목"
        label = str(raw.get("label") or f"항목 {idx}").strip()[:80]
        value = str(raw.get("value") or "").strip()[:300]
        quote = str(raw.get("quote") or "").strip()[:400]
        note = str(raw.get("note") or "").strip()[:240]

        start = -1
        end = -1
        verified = False
        match_mode = "unverified"

        if quote:
            # 1) Exact match (prefer first non-overlapping occurrence if repeated)
            pos = source_text.find(quote)
            while pos != -1 and any(not (pos + len(quote) <= s or pos >= e) for s, e in used_spans):
                nxt = source_text.find(quote, pos + 1)
                if nxt == -1:
                    break
                pos = nxt
            if pos != -1:
                start, end = pos, pos + len(quote)
                verified = True
                match_mode = "exact"
            else:
                # 2) Whitespace-normalized match
                norm = _normalized_find(source_text, quote)
                if norm is not None:
                    start, end = norm
                    verified = True
                    match_mode = "normalized"

        if verified:
            used_spans.append((start, end))
            line_start = _line_number_at(source_text, start)
            line_end = _line_number_at(source_text, max(start, end - 1))
            matched_text = source_text[start:end]
        else:
            line_start = 0
            line_end = 0
            matched_text = quote

        grounded.append({
            "id": f"ext-{idx}",
            "category": category,
            "label": label,
            "value": value or matched_text,
            "quote": matched_text,
            "note": note,
            "verified": verified,
            "match_mode": match_mode,
            "start": start,
            "end": end,
            "line_start": line_start,
            "line_end": line_end,
        })
    return grounded


def _color_for_category(category: str) -> tuple[str, str]:
    for key, pair in CATEGORY_COLORS.items():
        if key in category:
            return pair
    return DEFAULT_COLOR


def _render_highlighted_source(
    source_text: str, grounded: list[dict[str, Any]], limit: int = MAX_SOURCE_IN_VIEWER
) -> tuple[str, bool]:
    """Render XSS-safe HTML with non-overlapping <mark> tags for verified spans."""
    truncated = len(source_text) > limit
    view_text = source_text[:limit]

    spans = sorted(
        (g for g in grounded if g["verified"] and 0 <= g["start"] < g["end"] <= len(view_text)),
        key=lambda g: (g["start"], -(g["end"] - g["start"])),
    )

    non_overlap: list[dict[str, Any]] = []
    cursor = 0
    for sp in spans:
        if sp["start"] < cursor:
            continue
        non_overlap.append(sp)
        cursor = sp["end"]

    chunks: list[str] = []
    pos = 0
    for sp in non_overlap:
        if sp["start"] > pos:
            chunks.append(html.escape(view_text[pos:sp["start"]]))
        bg, fg = _color_for_category(sp["category"])
        eid = html.escape(sp["id"], quote=True)
        tip = html.escape(f"{sp['category']} · {sp['label']}", quote=True)
        seg = html.escape(view_text[sp["start"]:sp["end"]])
        chunks.append(
            f'<mark id="mark-{eid}" class="lx-mark" data-ext="{eid}" '
            f'style="background:{bg};color:{fg}" title="{tip}">{seg}</mark>'
        )
        pos = sp["end"]
    if pos < len(view_text):
        chunks.append(html.escape(view_text[pos:]))
    return "".join(chunks), truncated


def build_highlight_html(
    filename: str,
    source_text: str,
    grounded: list[dict[str, Any]],
    summary: str = "",
    limit: int = MAX_SOURCE_IN_VIEWER,
) -> str:
    """Build a self-contained split-pane HTML document with clickable source-grounding highlights."""
    safe_file = html.escape(filename)
    safe_summary = html.escape(summary or f"{filename}에서 핵심 항목 {len(grounded)}건을 추출해 원문 근거와 대조했습니다.")
    verified_cnt = sum(1 for g in grounded if g["verified"])
    unverified_cnt = len(grounded) - verified_cnt

    highlighted_doc, truncated = _render_highlighted_source(source_text, grounded, limit)
    trunc_notice = (
        f'<div class="lx-trunc">※ 원문이 길어 뷰어에는 앞부분 {limit:,}자만 표시했습니다.</div>'
        if truncated else ""
    )

    row_parts: list[str] = []
    for g in grounded:
        bg, fg = _color_for_category(g["category"])
        eid = html.escape(g["id"], quote=True)
        cat = html.escape(g["category"])
        lbl = html.escape(g["label"])
        val = html.escape(g["value"])
        quote_preview = html.escape(g["quote"][:140] + ("…" if len(g["quote"]) > 140 else ""))
        note_html = f'<div class="lx-note">{html.escape(g["note"])}</div>' if g["note"] else ""
        if g["verified"]:
            loc = f"L{g['line_start']}" if g["line_start"] == g["line_end"] else f"L{g['line_start']}-{g['line_end']}"
            badge = f'<span class="lx-badge ok">원문 검증 · {loc}</span>'
        else:
            badge = '<span class="lx-badge warn">원문 미확인</span>'
        row_parts.append(
            f'<div class="lx-card" data-ext="{eid}" tabindex="0">'
            f'<div class="lx-card-head">'
            f'<span class="lx-cat" style="background:{bg};color:{fg}">{cat}</span>'
            f'<span class="lx-label">{lbl}</span>{badge}'
            f'</div>'
            f'<div class="lx-val">{val}</div>'
            f'<div class="lx-quote">“{quote_preview}”</div>'
            f'{note_html}'
            f'</div>'
        )

    rows_html = "\n".join(row_parts) or '<div class="lx-empty">추출된 항목이 없습니다.</div>'

    return f"""<!DOCTYPE html>
<html lang="ko">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>원문 근거 추출 — {safe_file}</title>
<style>
  :root {{ --bg:#0f172a; --panel:#1e293b; --border:#334155; --text:#f1f5f9; --muted:#94a3b8; --accent:#38bdf8; }}
  @media (prefers-color-scheme: light) {{
    :root {{ --bg:#f8fafc; --panel:#ffffff; --border:#e2e8f0; --text:#0f172a; --muted:#475569; --accent:#0284c7; }}
  }}
  * {{ box-sizing:border-box; }}
  body {{ margin:0; font-family:-apple-system,BlinkMacSystemFont,"Apple SD Gothic Neo","Pretendard",sans-serif; background:var(--bg); color:var(--text); }}
  header {{ padding:14px 18px; border-bottom:1px solid var(--border); display:flex; flex-wrap:wrap; gap:10px; align-items:center; justify-content:space-between; background:var(--panel); }}
  header h1 {{ margin:0; font-size:15px; font-weight:700; }}
  .lx-meta {{ font-size:12px; color:var(--muted); display:flex; gap:10px; align-items:center; }}
  .lx-pill {{ padding:2px 8px; border-radius:999px; font-size:11px; font-weight:600; background:rgba(56,189,248,.16); color:var(--accent); }}
  .lx-summary {{ padding:10px 18px; font-size:13px; color:var(--muted); border-bottom:1px solid var(--border); }}
  .lx-grid {{ display:grid; grid-template-columns:minmax(280px,42%) 1fr; height:calc(100vh - 104px); min-height:420px; }}
  @media (max-width:760px) {{ .lx-grid {{ grid-template-columns:1fr; height:auto; }} }}
  .lx-list {{ overflow-y:auto; padding:12px; border-right:1px solid var(--border); display:flex; flex-direction:column; gap:8px; }}
  .lx-card {{ background:var(--panel); border:1px solid var(--border); border-radius:10px; padding:10px 12px; cursor:pointer; transition:border-color .15s, transform .12s; }}
  .lx-card:hover, .lx-card.active {{ border-color:var(--accent); transform:translateY(-1px); }}
  .lx-card-head {{ display:flex; align-items:center; gap:6px; flex-wrap:wrap; margin-bottom:5px; }}
  .lx-cat {{ font-size:11px; font-weight:700; padding:2px 7px; border-radius:6px; }}
  .lx-label {{ font-size:13px; font-weight:600; }}
  .lx-badge {{ margin-left:auto; font-size:11px; padding:2px 6px; border-radius:6px; font-weight:600; }}
  .lx-badge.ok {{ background:rgba(34,197,94,.18); color:#16a34a; }}
  .lx-badge.warn {{ background:rgba(245,158,11,.18); color:#d97706; }}
  .lx-val {{ font-size:13px; font-weight:600; margin-bottom:4px; word-break:break-word; }}
  .lx-quote {{ font-size:11.5px; color:var(--muted); line-height:1.45; }}
  .lx-note {{ font-size:11.5px; color:var(--accent); margin-top:4px; }}
  .lx-source {{ overflow-y:auto; padding:16px 20px; }}
  .lx-pre {{ margin:0; white-space:pre-wrap; word-break:break-word; font-family:ui-monospace,SFMono-Regular,Menlo,monospace; font-size:12.5px; line-height:1.7; }}
  .lx-mark {{ padding:1px 3px; border-radius:4px; cursor:pointer; transition:outline .15s; }}
  .lx-mark.active {{ outline:2.5px solid var(--accent); outline-offset:1px; }}
  .lx-trunc {{ margin-bottom:10px; font-size:12px; color:#d97706; }}
</style>
</head>
<body>
<header>
  <h1>원문 근거 추출 · {safe_file}</h1>
  <div class="lx-meta">
    <span class="lx-pill">총 {len(grounded)}건</span>
    <span>원문 검증 {verified_cnt}건</span>
    <span>미확인 {unverified_cnt}건</span>
  </div>
</header>
<div class="lx-summary">{safe_summary}</div>
<div class="lx-grid">
  <section class="lx-list" aria-label="추출 항목 목록">
    {rows_html}
  </section>
  <section class="lx-source" aria-label="원문 하이라이트">
    {trunc_notice}
    <pre class="lx-pre">{highlighted_doc}</pre>
  </section>
</div>
<script>
(function(){{
  function focusExt(id){{
    document.querySelectorAll('.lx-card.active,.lx-mark.active').forEach(el=>el.classList.remove('active'));
    const card=document.querySelector('.lx-card[data-ext="'+id+'"]');
    const mark=document.getElementById('mark-'+id);
    if(card) card.classList.add('active');
    if(mark){{ mark.classList.add('active'); mark.scrollIntoView({{behavior:'smooth',block:'center'}}); }}
  }}
  document.querySelectorAll('.lx-card').forEach(el=>{{
    el.addEventListener('click',()=>focusExt(el.dataset.ext));
    el.addEventListener('keydown',e=>{{ if(e.key==='Enter'||e.key===' '){{ e.preventDefault(); focusExt(el.dataset.ext); }} }});
  }});
  document.querySelectorAll('.lx-mark').forEach(el=>{{
    el.addEventListener('click',()=>{{
      const id=el.dataset.ext;
      focusExt(id);
      const card=document.querySelector('.lx-card[data-ext="'+id+'"]');
      if(card) card.scrollIntoView({{behavior:'smooth',block:'nearest'}});
    }});
  }});
}})();
</script>
</body>
</html>"""


def _parse_json_payload(raw_text: str) -> dict[str, Any] | None:
    cleaned = (raw_text or "").strip()
    if cleaned.startswith("```"):
        cleaned = re.sub(r"^```(?:json)?\s*|\s*```$", "", cleaned, flags=re.IGNORECASE | re.DOTALL).strip()
    try:
        parsed = json.loads(cleaned)
        return parsed if isinstance(parsed, dict) else None
    except json.JSONDecodeError:
        m = re.search(r"\{[\s\S]*\}", cleaned)
        if not m:
            return None
        try:
            parsed = json.loads(m.group(0))
            return parsed if isinstance(parsed, dict) else None
        except json.JSONDecodeError:
            return None


def _call_gemini_structured_extract(
    user_request: str,
    filename: str,
    source_text: str,
    api_key: str,
    timeout: int = 60,
) -> dict[str, Any] | None:
    """Call Gemini API in JSON mode (no thinking_budget) to extract source-grounded items."""
    system = (
        "너는 문서 근거 추출기(LangExtract 스타일)다. "
        "주어진 문서에서만 사실 항목을 추출해 반드시 JSON 객체로 답하라. "
        '형식: {"summary": "한국어 1~2문장 요약", "extractions": '
        '[{"category": "분류(금액/날짜/당사자/조항/조건/수치/리스크 등)", '
        '"label": "항목명", "value": "정규화된 값", '
        '"quote": "문서 원문에서 글자 하나 바꾸지 않고 그대로 복사한 근거 구절", '
        '"note": "짧은 보충 설명(없으면 빈 문자열)"}]}. '
        "규칙: (1) 원문에 없는 내용은 추측하지 마라. "
        "(2) quote는 반드시 원문 부분문자열을 그대로 복사하라. "
        "(3) 최대 25개 핵심 항목만 간결히 추출하라."
    )
    user_prompt = (
        f"[사용자 요청]\n{user_request.strip()}\n\n"
        f"[문서 파일명] {filename}\n"
        f"=== 원문 시작 ===\n{source_text[:MAX_SOURCE_FOR_MODEL]}\n=== 원문 끝 ==="
    )
    payload = {
        "systemInstruction": {"parts": [{"text": system}]},
        "contents": [{"role": "user", "parts": [{"text": user_prompt}]}],
        "generationConfig": {
            "responseMimeType": "application/json",
            "temperature": 0.1,
        },
    }

    models = [GEMINI_MODEL]
    if GEMINI_FALLBACK_MODEL and GEMINI_FALLBACK_MODEL != GEMINI_MODEL:
        models.append(GEMINI_FALLBACK_MODEL)

    for idx, model_name in enumerate(models):
        url = f"https://generativelanguage.googleapis.com/v1beta/models/{model_name}:generateContent"
        req = urllib.request.Request(
            url,
            data=json.dumps(payload, ensure_ascii=False).encode("utf-8"),
            headers={"Content-Type": "application/json", "x-goog-api-key": api_key},
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                data = json.loads(resp.read().decode("utf-8"))
            candidates = data.get("candidates") or [{}]
            parts = (candidates[0].get("content") or {}).get("parts") or []
            text = "".join(str(p.get("text") or "") for p in parts if not p.get("thought"))
            parsed = _parse_json_payload(text)
            if parsed and isinstance(parsed.get("extractions"), list):
                return parsed
        except urllib.error.HTTPError as exc:
            if idx + 1 < len(models) and exc.code in (404, 429, 500, 503):
                continue
            return None
        except Exception:
            return None
    return None


def _plain(text: str) -> str:
    """One line of chat text. The document and the model must not open a code block or tag of their own."""
    return " ".join(text.split()).replace("`", "'").replace("|", "/").replace("<", "＜")


def format_grounded_reply(
    filename: str,
    source_text: str,
    grounded: list[dict[str, Any]],
    summary: str = "",
) -> str:
    """Render Markdown summary table + embedded HTML highlight viewer for Workspace visualization."""
    verified_cnt = sum(1 for g in grounded if g["verified"])
    lines = [
        f"**원문 근거 추출 완료** — `{_plain(filename)}` (총 {len(grounded)}건 · 원문 검증 {verified_cnt}건)",
    ]
    if summary:
        lines.append(_plain(summary)[:1000])
    lines.append("")
    lines.append("| 분류 | 항목 | 값 | 원문 근거 |")
    lines.append("|---|---|---|---|")
    for g in grounded[:25]:
        cat, lbl, val = _plain(g["category"]), _plain(g["label"]), _plain(g["value"])
        if g["verified"]:
            loc = f"L{g['line_start']}" if g["line_start"] == g["line_end"] else f"L{g['line_start']}-{g['line_end']}"
            q = _plain(g["quote"])
            if len(q) > 70:
                q = q[:69] + "…"
            ev = f"`{loc}` \"{q}\""
        else:
            ev = "원문 미확인"
        lines.append(f"| {cat} | {lbl} | {val} | {ev} |")

    stem = re.sub(r"[^0-9A-Za-z가-힣_-]+", "_", Path(filename).stem).strip("_")[:32] or "문서"
    table = "\n".join(lines)
    # A viewer cut in the middle loses its script, so show less of the source until the whole page fits.
    for limit in (MAX_SOURCE_IN_VIEWER, 9_000, 5_000, 2_000):
        viewer_html = build_highlight_html(filename, source_text, grounded, summary=summary, limit=limit)
        # 원문에 ``` 가 있으면(마크다운 문서 등) 아래 코드 블록이 중간에 끝나 화면이 깨진다
        viewer_html = viewer_html.replace("`", "&#96;")
        reply = f"{table}\n\n```html:근거추출_{stem}.html\n{viewer_html}\n```"
        if len(reply) <= MAX_REPLY:
            return reply
    return table[:MAX_REPLY]


def _select_target_document(item: dict[str, Any]) -> dict[str, Any] | None:
    """Pick the most relevant non-image document attachment in this room session."""
    atts = attachment_text.room_attachments(item)
    docs = [a for a in atts if not attachment_text.is_image(a)]
    if not docs:
        return None
    current_docs = [a for a in docs if a.get("is_current")]
    return current_docs[-1] if current_docs else docs[-1]


def maybe_handle_doc_extract(
    item: dict[str, Any],
    *,
    api_key_provider: Callable[[], str | None],
    extractor: Callable[[str, str, str, str], dict[str, Any] | None] | None = None,
) -> str | None:
    """If item requests grounded document extraction on a readable attachment, return formatted reply."""
    doc = _select_target_document(item)
    if doc is None:
        return None
    user_msg = str(item.get("message") or "").strip()
    if not is_grounded_extract_request(user_msg, has_doc_attachment=True):
        return None

    path = Path(str(doc["path"]))
    filename = str(doc.get("filename") or path.name)
    try:
        source_text, _size = attachment_text.read_attachment(path, str(doc.get("content_type") or ""))
    except (attachment_text.Unreadable, OSError, ValueError):
        return None
    if not source_text.strip():
        return None

    api_key = (api_key_provider() or "").strip()
    if extractor is None and not api_key:
        return None

    extract_fn = extractor or _call_gemini_structured_extract
    raw_result = extract_fn(user_msg, filename, source_text, api_key)
    if not raw_result:
        return None
    raw_items = raw_result.get("extractions")
    if not isinstance(raw_items, list) or not raw_items:
        return None

    grounded = ground_extractions(source_text, raw_items)
    if not grounded:
        return None
    summary = str(raw_result.get("summary") or "").strip()
    return format_grounded_reply(filename, source_text, grounded, summary=summary)
