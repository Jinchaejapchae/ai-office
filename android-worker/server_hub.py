#!/usr/bin/env python3
"""Zero-dependency home server web dashboard & personal NAS for Galaxy S23 Ultra (Termux).

Features:
- Real-time device telemetry: battery %, temperature, charging status (80% protection check),
  RAM, disk usage, uptime, and running background service status.
- Personal web NAS scoped strictly to `files_dir` (default: `~/server-files`):
  browse directories, upload files (streaming), download/preview files, create folders, delete.
- Token authentication (`~/.config/android-server/hub_token`, chmod 600) with HttpOnly cookie.
- Hard path-traversal & symlink escape protection.
"""

from __future__ import annotations

import argparse
import datetime as _dt
import hmac
import http.cookies
import json
import mimetypes
import os
import platform
import secrets
import shutil
import socket
import subprocess
import sys
import time
import urllib.parse
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

DEFAULT_PORT = 8080
MAX_UPLOAD_BYTES = 2 * 1024 * 1024 * 1024  # 2 GiB streaming cap
CHUNK_SIZE = 64 * 1024
COOKIE_NAME = "s23_hub_session"

HTML_PAGE = """<!doctype html>
<html lang="ko">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>S23 Ultra 홈서버</title>
<style>
:root{--bg:#0d1016;--card:#151a24;--border:#262e3d;--text:#edf1f7;--muted:#8f9bb3;--accent:#4c9aff;--danger:#f05252;--ok:#34d399;--warn:#fbbf24}
@media(prefers-color-scheme:light){:root{--bg:#f4f6fa;--card:#ffffff;--border:#e2e8f0;--text:#111827;--muted:#64748b;--accent:#2563eb;--danger:#dc2626;--ok:#059669;--warn:#d97706}}
*{box-sizing:border-box}
body{margin:0;font-family:-apple-system,BlinkMacSystemFont,"Pretendard","Apple SD Gothic Neo",sans-serif;background:var(--bg);color:var(--text);line-height:1.45}
header{position:sticky;top:0;z-index:10;display:flex;align-items:center;justify-content:space-between;gap:12px;padding:14px 18px;background:var(--card);border-bottom:1px solid var(--border)}
h1{margin:0;font-size:16px;font-weight:700;display:flex;align-items:center;gap:8px}
.tabs{display:flex;gap:6px}
.tab{border:1px solid var(--border);background:transparent;color:var(--muted);padding:6px 12px;border-radius:999px;font-size:13px;font-weight:600;cursor:pointer}
.tab.active{background:var(--accent);border-color:var(--accent);color:#fff}
main{max-width:960px;margin:0 auto;padding:18px}
.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(210px,1fr));gap:12px;margin-bottom:16px}
.card{background:var(--card);border:1px solid var(--border);border-radius:14px;padding:14px 16px}
.k{font-size:12px;color:var(--muted);margin-bottom:4px}
.v{font-size:22px;font-weight:700}
.sub{font-size:12px;color:var(--muted);margin-top:4px}
.pill{display:inline-flex;align-items:center;gap:5px;padding:3px 9px;border-radius:999px;font-size:12px;font-weight:600}
.pill.ok{background:rgba(52,211,153,.15);color:var(--ok)}
.pill.off{background:rgba(240,82,82,.15);color:var(--danger)}
.svc-row{display:flex;align-items:center;justify-content:space-between;padding:9px 0;border-bottom:1px solid var(--border)}
.svc-row:last-child{border-bottom:0}
.toolbar{display:flex;flex-wrap:wrap;align-items:center;gap:8px;margin-bottom:12px}
.crumb{font-size:13px;color:var(--muted);word-break:break-all;flex:1}
button.btn,label.btn{display:inline-flex;align-items:center;gap:6px;padding:7px 12px;border-radius:9px;border:1px solid var(--border);background:var(--card);color:var(--text);font-size:13px;font-weight:600;cursor:pointer;text-decoration:none}
button.btn.primary,label.btn.primary{background:var(--accent);border-color:var(--accent);color:#fff}
button.btn.danger{color:var(--danger);border-color:rgba(240,82,82,.4)}
.file-list{background:var(--card);border:1px solid var(--border);border-radius:14px;overflow:hidden}
.file-row{display:flex;align-items:center;gap:10px;padding:10px 14px;border-bottom:1px solid var(--border)}
.file-row:last-child{border-bottom:0}
.fname{flex:1;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;font-size:14px;font-weight:500;cursor:pointer}
.fmeta{font-size:12px;color:var(--muted);white-space:nowrap}
.auth-box{max-width:380px;margin:70px auto;background:var(--card);border:1px solid var(--border);border-radius:16px;padding:22px}
input[type=password],input[type=text]{width:100%;padding:10px 12px;border-radius:10px;border:1px solid var(--border);background:var(--bg);color:var(--text);font-size:14px;margin:10px 0}
.toast{position:fixed;bottom:18px;left:50%;transform:translateX(-50%);background:#111827;color:#fff;padding:9px 16px;border-radius:999px;font-size:13px;display:none;z-index:30}
.hidden{display:none!important}
pre.log{margin:8px 0 0;padding:10px;border-radius:10px;background:var(--bg);border:1px solid var(--border);font-size:11.5px;max-height:220px;overflow:auto;white-space:pre-wrap;word-break:break-all}
</style>
</head>
<body>
<header>
  <h1>📱 S23 Ultra 홈서버</h1>
  <div class="tabs">
    <button class="tab active" data-tab="dash">상태</button>
    <button class="tab" data-tab="nas">파일 NAS</button>
  </div>
</header>

<div id="auth-view" class="auth-box hidden">
  <h2 style="margin:0 0 6px;font-size:17px">접속 토큰 입력</h2>
  <p class="sub">Termux에서 <code>s23-status</code> 또는 <code>cat ~/.config/android-server/hub_token</code>으로 확인한 토큰을 입력하세요.</p>
  <input type="password" id="token-input" placeholder="홈서버 접속 토큰">
  <button class="btn primary" id="login-btn" style="width:100%;justify-content:center">로그인</button>
</div>

<main id="app-view" class="hidden">
  <section id="tab-dash">
    <div class="grid">
      <div class="card"><div class="k">배터리</div><div class="v" id="st-batt">-</div><div class="sub" id="st-batt-sub"></div></div>
      <div class="card"><div class="k">메모리 (RAM)</div><div class="v" id="st-ram">-</div><div class="sub" id="st-ram-sub"></div></div>
      <div class="card"><div class="k">저장공간</div><div class="v" id="st-disk">-</div><div class="sub" id="st-disk-sub"></div></div>
      <div class="card"><div class="k">가동 시간</div><div class="v" id="st-up">-</div><div class="sub" id="st-host"></div></div>
    </div>
    <div class="card" style="margin-bottom:14px">
      <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:6px">
        <strong>실행 서비스</strong>
        <button class="btn" id="refresh-btn">새로고침</button>
      </div>
      <div id="svc-list"></div>
    </div>
    <div class="card">
      <strong>YouTube 워커 최근 로그</strong>
      <pre class="log" id="yt-log">(로그 없음)</pre>
    </div>
  </section>

  <section id="tab-nas" class="hidden">
    <div class="toolbar">
      <button class="btn" id="up-dir-btn">⬆ 상위</button>
      <div class="crumb" id="cur-path">/</div>
      <button class="btn" id="mkdir-btn">📁 새 폴더</button>
      <label class="btn primary">📤 업로드<input type="file" id="upload-input" multiple style="display:none"></label>
    </div>
    <div class="file-list" id="file-list"></div>
  </section>
</main>
<div class="toast" id="toast"></div>

<script>
const $ = (s) => document.querySelector(s);
let curPath = "";
function toast(m){const t=$("#toast");t.textContent=m;t.style.display="block";clearTimeout(window._tt);window._tt=setTimeout(()=>t.style.display="none",2600);}
function fmtBytes(n){if(n==null)return"-";const u=["B","KB","MB","GB","TB"];let i=0,v=Number(n);while(v>=1024&&i<u.length-1){v/=1024;i++;}return v.toFixed(i?1:0)+" "+u[i];}
function fmtUptime(s){if(!s)return"-";const d=Math.floor(s/86400),h=Math.floor((s%86400)/3600),m=Math.floor((s%3600)/60);return (d?d+"일 ":"")+h+"시간 "+m+"분";}

async function api(url, opts={}){
  const res = await fetch(url, {credentials:"same-origin", ...opts});
  if(res.status===401){$("#auth-view").classList.remove("hidden");$("#app-view").classList.add("hidden");throw new Error("auth");}
  const data = await res.json();
  if(!res.ok) throw new Error(data.error || ("HTTP "+res.status));
  return data;
}

async function loadStatus(){
  const d = await api("/api/status");
  $("#auth-view").classList.add("hidden");
  $("#app-view").classList.remove("hidden");
  if(d.battery && d.battery.percentage != null){
    $("#st-batt").textContent = d.battery.percentage + "%";
    const temp = d.battery.temperature != null ? (Number(d.battery.temperature).toFixed(1) + "°C") : "";
    $("#st-batt-sub").textContent = [d.battery.status, d.battery.plugged, temp].filter(Boolean).join(" · ");
  } else {
    $("#st-batt").textContent = "확인 불가";
    $("#st-batt-sub").textContent = "Termux:API 설치 시 표시";
  }
  $("#st-ram").textContent = fmtBytes(d.memory.used) + " / " + fmtBytes(d.memory.total);
  $("#st-ram-sub").textContent = "여유 " + fmtBytes(d.memory.available);
  $("#st-disk").textContent = fmtBytes(d.disk.used) + " / " + fmtBytes(d.disk.total);
  $("#st-disk-sub").textContent = "여유 " + fmtBytes(d.disk.free);
  $("#st-up").textContent = fmtUptime(d.uptime_sec);
  $("#st-host").textContent = d.hostname + " · " + d.arch;
  const host = $("#svc-list"); host.innerHTML = "";
  for(const [name, on] of Object.entries(d.services || {})){
    const row = document.createElement("div"); row.className="svc-row";
    row.innerHTML = `<span>${name}</span><span class="pill ${on?'ok':'off'}">${on?'실행 중':'중지됨'}</span>`;
    host.appendChild(row);
  }
  $("#yt-log").textContent = d.youtube_log || "(아직 로그 없음)";
}

async function loadFiles(path=""){
  curPath = path;
  const d = await api("/api/files?path=" + encodeURIComponent(path));
  $("#cur-path").textContent = "/" + (d.path || "");
  $("#up-dir-btn").disabled = !d.path;
  const host = $("#file-list"); host.innerHTML = "";
  if(!d.entries.length){
    host.innerHTML = `<div class="file-row"><span class="sub">폴더가 비어 있습니다.</span></div>`;
    return;
  }
  for(const e of d.entries){
    const row = document.createElement("div"); row.className="file-row";
    const rel = d.path ? (d.path + "/" + e.name) : e.name;
    const nameEl = document.createElement("span"); nameEl.className="fname";
    nameEl.textContent = (e.is_dir ? "📁 " : "📄 ") + e.name;
    nameEl.onclick = () => {
      if(e.is_dir) loadFiles(rel);
      else window.open("/api/files/download?path=" + encodeURIComponent(rel), "_blank");
    };
    const meta = document.createElement("span"); meta.className="fmeta";
    meta.textContent = e.is_dir ? "폴더" : fmtBytes(e.size);
    const del = document.createElement("button"); del.className="btn danger"; del.textContent="삭제";
    del.onclick = async () => {
      if(!confirm(`'${e.name}'을(를) 삭제할까요?`)) return;
      await api("/api/files/delete", {method:"POST", headers:{"Content-Type":"application/json"}, body:JSON.stringify({path:rel})});
      toast("삭제했습니다."); loadFiles(curPath);
    };
    row.append(nameEl, meta, del);
    host.appendChild(row);
  }
}

document.querySelectorAll(".tab").forEach(btn => btn.onclick = () => {
  document.querySelectorAll(".tab").forEach(b => b.classList.toggle("active", b===btn));
  const t = btn.dataset.tab;
  $("#tab-dash").classList.toggle("hidden", t!=="dash");
  $("#tab-nas").classList.toggle("hidden", t!=="nas");
  if(t==="nas") loadFiles(curPath); else loadStatus();
});

$("#login-btn").onclick = async () => {
  const token = $("#token-input").value.trim();
  if(!token) return;
  try {
    await api("/api/login", {method:"POST", headers:{"Content-Type":"application/json"}, body:JSON.stringify({token})});
    $("#token-input").value = "";
    await loadStatus();
    toast("로그인 완료");
  } catch(e){ toast("토큰이 올바르지 않습니다."); }
};
$("#refresh-btn").onclick = () => loadStatus().then(()=>toast("갱신 완료"));
$("#up-dir-btn").onclick = () => {
  const parts = curPath.split("/").filter(Boolean); parts.pop(); loadFiles(parts.join("/"));
};
$("#mkdir-btn").onclick = async () => {
  const name = prompt("새 폴더 이름:");
  if(!name || !name.trim()) return;
  const rel = curPath ? (curPath + "/" + name.trim()) : name.trim();
  await api("/api/files/mkdir", {method:"POST", headers:{"Content-Type":"application/json"}, body:JSON.stringify({path:rel})});
  toast("폴더를 만들었습니다."); loadFiles(curPath);
};
$("#upload-input").onchange = async (ev) => {
  const files = [...(ev.target.files || [])];
  for(const f of files){
    const url = "/api/files/upload?path=" + encodeURIComponent(curPath) + "&name=" + encodeURIComponent(f.name);
    const res = await fetch(url, {method:"POST", credentials:"same-origin", body:f});
    if(!res.ok){ toast("업로드 실패: " + f.name); return; }
  }
  ev.target.value = "";
  toast(files.length + "개 업로드 완료");
  loadFiles(curPath);
};
loadStatus().catch(()=>{});
</script>
</body>
</html>
"""


def load_or_create_token(token_file: Path) -> str:
    env_tok = os.environ.get("ANDROID_SERVER_TOKEN", "").strip()
    if env_tok:
        return env_tok
    if token_file.is_file():
        existing = token_file.read_text(encoding="utf-8").strip()
        if existing:
            return existing
    token_file.parent.mkdir(parents=True, exist_ok=True)
    tok = secrets.token_urlsafe(24)
    token_file.write_text(tok + "\n", encoding="utf-8")
    try:
        os.chmod(token_file, 0o600)
    except OSError:
        pass
    return tok


def safe_resolve(root: Path, rel_path: str) -> Path:
    """Resolve `rel_path` strictly inside `root`, rejecting `..`, absolute paths, or symlink escapes."""
    root_real = root.resolve()
    cleaned = (rel_path or "").strip().lstrip("/")
    if "\x00" in cleaned:
        raise ValueError("invalid path")
    candidate = root_real
    for part in Path(cleaned).parts:
        if part in ("", "."):
            continue
        if part == "..":
            raise ValueError("path traversal denied")
        candidate = candidate / part
        if candidate.is_symlink():
            raise ValueError("symlink access denied")
    resolved = candidate.resolve()
    if resolved != root_real and not resolved.is_relative_to(root_real):
        raise ValueError("outside root")
    return resolved


def _read_meminfo() -> dict[str, int]:
    total = avail = 0
    try:
        for line in Path("/proc/meminfo").read_text(encoding="utf-8").splitlines():
            if line.startswith("MemTotal:"):
                total = int(line.split()[1]) * 1024
            elif line.startswith("MemAvailable:"):
                avail = int(line.split()[1]) * 1024
    except OSError:
        pass
    return {"total": total, "available": avail, "used": max(0, total - avail)}


def _read_uptime() -> float:
    try:
        return float(Path("/proc/uptime").read_text(encoding="utf-8").split()[0])
    except (OSError, ValueError, IndexError):
        return 0.0


def _read_battery() -> dict[str, Any]:
    if not shutil.which("termux-battery-status"):
        return {}
    try:
        proc = subprocess.run(
            ["termux-battery-status"],
            capture_output=True,
            text=True,
            timeout=3,
        )
        if proc.returncode == 0 and proc.stdout.strip():
            data = json.loads(proc.stdout)
            if isinstance(data, dict):
                return data
    except (OSError, ValueError, subprocess.TimeoutExpired):
        pass
    return {}


def _is_proc_running(pattern: str) -> bool:
    try:
        proc = subprocess.run(["pgrep", "-f", pattern], capture_output=True, timeout=2)
        return proc.returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return False


def _tail_file(path: Path, max_lines: int = 30) -> str:
    if not path.is_file():
        return ""
    try:
        lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
        return "\n".join(lines[-max_lines:])
    except OSError:
        return ""


def collect_status(files_dir: Path, log_dir: Path) -> dict[str, Any]:
    usage = shutil.disk_usage(files_dir)
    return {
        "hostname": socket.gethostname(),
        "arch": platform.machine(),
        "time": _dt.datetime.now(_dt.timezone.utc).isoformat(),
        "uptime_sec": _read_uptime(),
        "memory": _read_meminfo(),
        "disk": {"total": usage.total, "used": usage.used, "free": usage.free},
        "battery": _read_battery(),
        "services": {
            "OpenSSH (sshd :8022)": _is_proc_running("sshd"),
            "YouTube 24시간 워커": _is_proc_running("youtube_android_worker.py"),
            "홈서버 대시보드 & NAS": True,
        },
        "youtube_log": _tail_file(log_dir / "youtube_worker.log", 25),
    }


def make_handler(files_dir: Path, log_dir: Path, token: str):
    class HubHandler(BaseHTTPRequestHandler):
        def log_message(self, fmt: str, *args: Any) -> None:  # quiet by default
            pass

        def _send_json(self, status: int, payload: dict[str, Any], headers: dict[str, str] | None = None) -> None:
            raw = json.dumps(payload, ensure_ascii=False).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(raw)))
            self.send_header("Cache-Control", "no-store")
            if headers:
                for k, v in headers.items():
                    self.send_header(k, v)
            self.end_headers()
            self.wfile.write(raw)

        def _is_authed(self) -> bool:
            hdr = self.headers.get("X-Hub-Token", "").strip()
            if hdr and hmac.compare_digest(hdr, token):
                return True
            raw_cookie = self.headers.get("Cookie", "")
            if raw_cookie:
                c = http.cookies.SimpleCookie()
                try:
                    c.load(raw_cookie)
                except http.cookies.CookieError:
                    return False
                if COOKIE_NAME in c and hmac.compare_digest(c[COOKIE_NAME].value, token):
                    return True
            return False

        def _read_json(self) -> dict[str, Any]:
            length = int(self.headers.get("Content-Length") or "0")
            if length <= 0 or length > 1024 * 1024:
                return {}
            raw = self.rfile.read(length)
            try:
                data = json.loads(raw.decode("utf-8"))
                return data if isinstance(data, dict) else {}
            except ValueError:
                return {}

        def do_GET(self) -> None:
            parsed = urllib.parse.urlparse(self.path)
            route = parsed.path
            qs = urllib.parse.parse_qs(parsed.query)

            if route == "/health":
                self._send_json(HTTPStatus.OK, {"ok": True})
                return

            if route in ("/", "/index.html"):
                body = HTML_PAGE.encode("utf-8")
                self.send_response(HTTPStatus.OK)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return

            if not self._is_authed():
                self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "authentication required"})
                return

            if route == "/api/status":
                self._send_json(HTTPStatus.OK, collect_status(files_dir, log_dir))
                return

            if route == "/api/files":
                rel = (qs.get("path") or [""])[0]
                try:
                    target = safe_resolve(files_dir, rel)
                except ValueError as exc:
                    self._send_json(HTTPStatus.FORBIDDEN, {"error": str(exc)})
                    return
                if not target.is_dir():
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "directory not found"})
                    return
                entries = []
                for child in sorted(target.iterdir(), key=lambda p: (not p.is_dir(), p.name.lower())):
                    if child.is_symlink() or child.name.startswith("."):
                        continue
                    try:
                        st = child.stat()
                    except OSError:
                        continue
                    entries.append(
                        {
                            "name": child.name,
                            "is_dir": child.is_dir(),
                            "size": 0 if child.is_dir() else st.st_size,
                            "mtime": int(st.st_mtime),
                        }
                    )
                norm_rel = "" if target == files_dir.resolve() else target.relative_to(files_dir.resolve()).as_posix()
                self._send_json(HTTPStatus.OK, {"path": norm_rel, "entries": entries})
                return

            if route == "/api/files/download":
                rel = (qs.get("path") or [""])[0]
                try:
                    target = safe_resolve(files_dir, rel)
                except ValueError as exc:
                    self._send_json(HTTPStatus.FORBIDDEN, {"error": str(exc)})
                    return
                if not target.is_file():
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "file not found"})
                    return
                ctype = mimetypes.guess_type(target.name)[0] or "application/octet-stream"
                size = target.stat().st_size
                self.send_response(HTTPStatus.OK)
                self.send_header("Content-Type", ctype)
                self.send_header("Content-Length", str(size))
                encoded = urllib.parse.quote(target.name)
                self.send_header("Content-Disposition", f"inline; filename*=UTF-8''{encoded}")
                self.end_headers()
                with target.open("rb") as fh:
                    while True:
                        chunk = fh.read(CHUNK_SIZE)
                        if not chunk:
                            break
                        self.wfile.write(chunk)
                return

            self._send_json(HTTPStatus.NOT_FOUND, {"error": "not found"})

        def do_POST(self) -> None:
            parsed = urllib.parse.urlparse(self.path)
            route = parsed.path
            qs = urllib.parse.parse_qs(parsed.query)

            if route == "/api/login":
                data = self._read_json()
                cand = str(data.get("token") or "").strip()
                if not cand or not hmac.compare_digest(cand, token):
                    self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "invalid token"})
                    return
                cookie = f"{COOKIE_NAME}={token}; Path=/; HttpOnly; SameSite=Lax; Max-Age=2592000"
                self._send_json(HTTPStatus.OK, {"ok": True}, headers={"Set-Cookie": cookie})
                return

            if not self._is_authed():
                self._send_json(HTTPStatus.UNAUTHORIZED, {"error": "authentication required"})
                return

            if route == "/api/files/mkdir":
                data = self._read_json()
                rel = str(data.get("path") or "").strip()
                if not rel:
                    self._send_json(HTTPStatus.BAD_REQUEST, {"error": "path required"})
                    return
                try:
                    target = safe_resolve(files_dir, rel)
                except ValueError as exc:
                    self._send_json(HTTPStatus.FORBIDDEN, {"error": str(exc)})
                    return
                target.mkdir(parents=True, exist_ok=True)
                self._send_json(HTTPStatus.OK, {"ok": True})
                return

            if route == "/api/files/delete":
                data = self._read_json()
                rel = str(data.get("path") or "").strip()
                if not rel:
                    self._send_json(HTTPStatus.BAD_REQUEST, {"error": "path required"})
                    return
                try:
                    target = safe_resolve(files_dir, rel)
                except ValueError as exc:
                    self._send_json(HTTPStatus.FORBIDDEN, {"error": str(exc)})
                    return
                if target == files_dir.resolve() or not target.exists():
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "target not found"})
                    return
                if target.is_dir():
                    shutil.rmtree(target)
                else:
                    target.unlink()
                self._send_json(HTTPStatus.OK, {"ok": True})
                return

            if route == "/api/files/upload":
                rel_dir = (qs.get("path") or [""])[0]
                raw_name = (qs.get("name") or [""])[0]
                clean_name = Path(raw_name).name.strip()
                if not clean_name or clean_name in (".", "..") or clean_name.startswith("."):
                    self._send_json(HTTPStatus.BAD_REQUEST, {"error": "invalid filename"})
                    return
                try:
                    dest_dir = safe_resolve(files_dir, rel_dir)
                    dest = safe_resolve(files_dir, (f"{rel_dir}/{clean_name}" if rel_dir else clean_name))
                except ValueError as exc:
                    self._send_json(HTTPStatus.FORBIDDEN, {"error": str(exc)})
                    return
                if not dest_dir.is_dir():
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "destination directory not found"})
                    return
                length = int(self.headers.get("Content-Length") or "0")
                if length < 0 or length > MAX_UPLOAD_BYTES:
                    self._send_json(HTTPStatus.REQUEST_ENTITY_TOO_LARGE, {"error": "file too large"})
                    return
                tmp = dest.with_name(f".upload-{secrets.token_hex(6)}.tmp")
                remaining = length
                try:
                    with tmp.open("wb") as fh:
                        while remaining > 0:
                            chunk = self.rfile.read(min(CHUNK_SIZE, remaining))
                            if not chunk:
                                break
                            fh.write(chunk)
                            remaining -= len(chunk)
                    tmp.replace(dest)
                except OSError as exc:
                    tmp.unlink(missing_ok=True)
                    self._send_json(HTTPStatus.INTERNAL_SERVER_ERROR, {"error": str(exc)})
                    return
                self._send_json(HTTPStatus.OK, {"ok": True, "name": clean_name, "size": dest.stat().st_size})
                return

            self._send_json(HTTPStatus.NOT_FOUND, {"error": "not found"})

    return HubHandler


def build_server(host: str, port: int, files_dir: Path, log_dir: Path, token: str) -> ThreadingHTTPServer:
    files_dir.mkdir(parents=True, exist_ok=True)
    log_dir.mkdir(parents=True, exist_ok=True)
    handler = make_handler(files_dir, log_dir, token)
    return ThreadingHTTPServer((host, port), handler)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Galaxy S23 Ultra Home Server Dashboard & Personal NAS")
    parser.add_argument("--host", default=os.environ.get("ANDROID_SERVER_HOST", "0.0.0.0"))
    parser.add_argument("--port", type=int, default=int(os.environ.get("ANDROID_SERVER_PORT", str(DEFAULT_PORT))))
    parser.add_argument("--files-dir", default=os.environ.get("ANDROID_SERVER_FILES", str(Path.home() / "server-files")))
    parser.add_argument("--log-dir", default=os.environ.get("ANDROID_SERVER_LOGS", str(Path.home() / ".config" / "android-server" / "logs")))
    parser.add_argument("--token-file", default=os.environ.get("ANDROID_SERVER_TOKEN_FILE", str(Path.home() / ".config" / "android-server" / "hub_token")))
    args = parser.parse_args(argv)

    files_dir = Path(args.files_dir).expanduser().resolve()
    log_dir = Path(args.log_dir).expanduser().resolve()
    token_file = Path(args.token_file).expanduser().resolve()
    token = load_or_create_token(token_file)

    srv = build_server(args.host, args.port, files_dir, log_dir, token)
    print(f"[server_hub] listening on http://{args.host}:{args.port} (files={files_dir})", flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        srv.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
