"""Run commands for a guest's file task on the shared server without showing them any key.

Each command runs as a throwaway user (systemd DynamicUser) that sees one work folder at /work and
the internet, and no home folder, relay data, internal address or sudo. The assistant CLI itself
stays outside, because it needs its own sign-in file, so it gets no tool that opens local files:
only `run`, served by this file as a small MCP server.
"""

from __future__ import annotations

import json
import os
import selectors
import shutil
import stat
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

COMMAND_TIMEOUT_SEC = 170  # agy gives a tool call three minutes
MAX_OUTPUT_BYTES = 40_000
MIN_FREE_DISK_BYTES = 3 * 1024**3  # a task that fills the disk would stop every room
UNIT_PREFIX = "ai-office-task-"
_PROPERTIES = (
    "DynamicUser=yes", "NoNewPrivileges=yes", "CapabilityBoundingSet=", "RestrictSUIDSGID=yes", "RestrictNamespaces=yes",
    "ProtectHome=yes", "ProtectSystem=strict", "PrivateTmp=yes", "PrivateDevices=yes", "PrivateIPC=yes",
    "ProtectProc=invisible", "ProtectKernelTunables=yes", "ProtectKernelModules=yes", "ProtectKernelLogs=yes", "ProtectControlGroups=yes",
    "InaccessiblePaths=-/opt -/srv -/root -/mnt -/media -/etc/systemd -/var/log -/var/lib -/var/backups -/var/www -/run/dbus -/run/user",
    "RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX",
    # No internal address at all: not the relay, not the cloud's metadata service. The local DNS helper
    # is on loopback, where the relay also listens, so names are looked up at public servers instead.
    "IPAddressDeny=127.0.0.0/8 ::1/128 169.254.0.0/16 fe80::/10 fc00::/7 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10",
    "MemoryMax=600M", "MemorySwapMax=1G", "TasksMax=128", "LimitFSIZE=2G", "UMask=0000", "KillSignal=SIGKILL", "WorkingDirectory=/work",
)


RESOLV_CONF = "nameserver 1.1.1.1\nnameserver 8.8.8.8\n"
_RESOLV_TARGET = "/run/systemd/resolve/stub-resolv.conf"  # what /etc/resolv.conf links to on Ubuntu
SANDBOX_PATH = "/usr/local/bin:/usr/bin:/bin"


def available() -> bool:
    """True where this can run: Linux with systemd-run and sudo that asks for no password."""
    if not sys.platform.startswith("linux") or not shutil.which("systemd-run") or not shutil.which("sudo"):
        return False
    try:
        return subprocess.run(["sudo", "-n", "true"], capture_output=True, timeout=10).returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return False


def _resolv_conf(workdir: Path) -> Path:
    return workdir.parent / f"{workdir.name}.resolv.conf"  # beside the work folder, where a task cannot change it


def mark(workdir: Path) -> None:
    """Write the sandbox's DNS file. It also marks the folder as one drop_leftovers() may delete."""
    resolv = _resolv_conf(workdir)
    resolv.write_text(RESOLV_CONF)
    resolv.chmod(0o644)


def command_args(workdir: Path, unit: str, timeout: int = COMMAND_TIMEOUT_SEC) -> list[str]:
    """The program that reads a shell script on stdin and runs it in the sandbox."""
    args = ["sudo", "-n", "systemd-run", "--quiet", "--pipe", "--wait", "--collect", "--expand-environment=no", f"--unit={unit}"]
    resolv = _resolv_conf(workdir)
    mark(workdir)
    binds = (f"BindPaths={workdir}:/work", f"BindReadOnlyPaths={resolv}:{_RESOLV_TARGET}")
    for prop in (*_PROPERTIES, *binds, f"RuntimeMaxSec={timeout}"):
        args += ["-p", prop]
    args += ["--setenv=HOME=/work", "--setenv=LANG=C.UTF-8", "--setenv=PYTHONPATH=/work/.lib", f"--setenv=PATH={SANDBOX_PATH}"]
    return [*args, "/bin/bash", "-c", 'script=$(cat); exec /bin/bash -c "$script" </dev/null']


def _disk_is_low(workdir: Path) -> bool:
    return shutil.disk_usage(workdir).free < MIN_FREE_DISK_BYTES


def _closed_mark(workdir: Path) -> Path:
    return workdir.parent / f"{workdir.name}.closed"


def run_command(workdir: Path, unit: str, script: str, timeout: int = COMMAND_TIMEOUT_SEC) -> str:
    """Output of the script. Only its start and end are kept: this process has no memory limit of its own."""
    if _closed_mark(workdir).exists():
        return "(작업이 이미 끝남)"
    if _disk_is_low(workdir):
        return "(서버 저장 공간이 부족해 실행하지 않음)"
    half = MAX_OUTPUT_BYTES // 2
    head, tail, size, problem = b"", b"", 0, ""
    deadline = time.monotonic() + timeout + 5
    proc = subprocess.Popen(command_args(workdir, unit, timeout), stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    try:
        proc.stdin.write(script.encode("utf-8", errors="replace"))
        proc.stdin.close()
    except OSError:  # it ended before reading the script; its output says why
        pass
    with selectors.DefaultSelector() as sel:
        sel.register(proc.stdout, selectors.EVENT_READ)
        while True:
            if not problem:
                if time.monotonic() > deadline:
                    problem = f"(시간 초과: {timeout}초)"
                elif _disk_is_low(workdir):
                    problem = "(서버 저장 공간이 부족해 중단함)"
                if problem:
                    deadline = time.monotonic() + 10
            elif time.monotonic() > deadline:
                break
            if problem:  # each round, because the first may come before systemd knows the unit
                stop(unit)
            if not sel.select(timeout=1):
                continue
            chunk = os.read(proc.stdout.fileno(), 65536)
            if not chunk:
                break
            size += len(chunk)
            if len(head) < half:
                take = half - len(head)
                head, chunk = head + chunk[:take], chunk[take:]
            tail = (tail + chunk)[-half:]
    try:
        code: Any = proc.wait(timeout=10)
    except subprocess.TimeoutExpired:
        code = "?"
    skipped = size - len(head) - len(tail)
    middle = f"\n…(가운데 {skipped:,}바이트 생략)…\n".encode() if skipped else b""
    return f"{(head + middle + tail).decode('utf-8', errors='replace')}{problem}\n(exit code {code})"


def _sudo(*args: str) -> None:
    try:
        subprocess.run(["sudo", "-n", *args], capture_output=True, timeout=60)
    except (OSError, subprocess.TimeoutExpired):
        pass


def _systemctl(*args: str) -> str:
    try:
        proc = subprocess.run(["sudo", "-n", "systemctl", *args], capture_output=True, timeout=20)
    except (OSError, subprocess.TimeoutExpired):
        return "?"
    return proc.stdout.decode(errors="replace") if proc.returncode == 0 else "?"


def stop(unit: str) -> None:
    _systemctl("stop", f"{unit}.service")


def finish(workdir: Path) -> bool:
    """End the task for good: commands outlive the CLI, because systemd owns them. False if one may still run."""
    _closed_mark(workdir).touch()
    pattern = f"{UNIT_PREFIX}{workdir.name}-*"
    quiet = 0
    for _ in range(12):
        # Look twice: a command launched just before the CLI ended may not be listed yet.
        if _systemctl("list-units", "--all", "--no-legend", "--plain", f"{pattern}.service").strip():
            quiet = 0
            stop(pattern)
        else:
            quiet += 1
            if quiet == 2:
                return True
        time.sleep(0.7)
    return False


def take_files(workdir: Path, dest: Path, keep: Any, max_files: int, max_bytes: int) -> list[Path]:
    """Copy finished files out of /work/output without following any link the task may have left."""
    # Some programs save with private permissions. No command runs any more, and find -P follows no link.
    _sudo("find", "-P", str(workdir / "output"), "-xdev", "(", "-type", "f", "-o", "-type", "d", ")", "-exec", "chmod", "a+rX", "{}", "+")
    dest.mkdir(mode=0o700)
    taken: list[Path] = []
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    try:
        root = os.open(workdir / "output", flags | os.O_DIRECTORY)
    except OSError:
        return []
    try:
        for _base, dirs, names, folder in os.fwalk(".", dir_fd=root, follow_symlinks=False):
            dirs.sort()
            for name in sorted(names):
                if len(taken) >= max_files:
                    return taken
                if not keep(name) or (dest / name).exists():
                    continue
                try:
                    fd = os.open(name, flags, dir_fd=folder)
                except OSError:
                    continue
                with os.fdopen(fd, "rb") as src:
                    info = os.fstat(src.fileno())
                    if stat.S_ISREG(info.st_mode) and 0 < info.st_size <= max_bytes:
                        try:
                            with (dest / name).open("wb") as out:
                                shutil.copyfileobj(src, out)
                        except OSError:
                            continue
                        taken.append(dest / name)
    finally:
        os.close(root)
    return taken


def remove(workdir: Path) -> None:
    """Delete the work folder. Its files belong to the throwaway user, so this needs sudo."""
    _sudo("rm", "-rf", "--one-file-system", "--", str(workdir), str(_closed_mark(workdir)), str(_resolv_conf(workdir)))


def drop_leftovers(room_dir: Path, older_than: float) -> None:
    """Work folders of tasks that a restart cut short. The resolv.conf beside them marks them as ours."""
    for mark in room_dir.glob("*.resolv.conf"):
        try:
            if mark.stat().st_mtime < older_than:
                remove(room_dir / mark.name.removesuffix(".resolv.conf"))
        except OSError:
            continue


def mcp_config(workdir: Path, task_id: str) -> dict[str, Any]:
    args = ["-B", str(Path(__file__).resolve()), str(workdir), task_id]
    return {"mcpServers": {"task": {"command": sys.executable, "args": args}}}


_TOOL = {
    "name": "run",
    "description": (
        "Run a bash script in the isolated work folder /work (the only folder that is kept between calls). "
        "It has internet access, python3, curl, ffmpeg and yt-dlp when installed. Use it to read, create, download and convert files. "
        f"Each call may take up to {COMMAND_TIMEOUT_SEC} seconds."
    ),
    "inputSchema": {"type": "object", "properties": {"script": {"type": "string"}}, "required": ["script"]},
}


def serve(workdir: Path, task_id: str) -> None:
    """MCP over stdio: one JSON-RPC message per line."""
    calls = 0
    for line in sys.stdin:
        try:
            msg = json.loads(line)
        except ValueError:
            continue
        if not isinstance(msg, dict) or "id" not in msg:
            continue
        method, params = msg.get("method"), msg.get("params") or {}
        reply: dict[str, Any] = {"jsonrpc": "2.0", "id": msg["id"]}
        if method == "initialize":
            reply["result"] = {
                "protocolVersion": params.get("protocolVersion") or "2025-06-18",
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "task", "version": "1"},
            }
        elif method == "tools/list":
            reply["result"] = {"tools": [_TOOL]}
        elif method == "tools/call" and params.get("name") == "run":
            calls += 1
            script = str((params.get("arguments") or {}).get("script") or "")
            try:
                text = run_command(workdir, f"{UNIT_PREFIX}{task_id}-{calls}", script)
            except OSError as exc:
                text = f"(실행하지 못함: {type(exc).__name__})"
            reply["result"] = {"content": [{"type": "text", "text": text}]}
        elif method == "ping":
            reply["result"] = {}
        else:
            reply["error"] = {"code": -32601, "message": "unknown method"}
        print(json.dumps(reply, ensure_ascii=False), flush=True)


if __name__ == "__main__":
    serve(Path(sys.argv[1]), sys.argv[2])
