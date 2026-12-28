"""CLI permissions for AI 비서실 chat replies, shared by auto_responder and claude_bridge.

Chat replies can be steered by text in web pages and attachments, so they must not be able to
read local keys and send them out:
  - Read/Grep/Glob are NOT pre-approved. The CLI still allows them inside its working folder and
    every --add-dir folder, and `dontAsk` refuses them anywhere else.
  - WebFetch is off (it can send data to any address). WebSearch stays on.
  - `@path` in a prompt makes the CLI paste that file in by itself, without a Read call, so
    `safe_prompt` must be applied to everything sent to the CLI.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import tempfile
import unicodedata
from collections.abc import Iterator
from contextlib import contextmanager, suppress
from pathlib import Path

# "@" followed by a quote, "/", "~" or ".", or by any word that contains a slash. Mentions such as
# "@클로드" and e-mail addresses are left alone.
_FILE_REF_RE = re.compile(r"""@(?=["'`~./\\]|\S*[/\\])""")

# The leading `//` means "from the filesystem root". A plain `**/x` only matches under the CLI's
# working folder, so it did not protect ~/.config or ~/.ssh.
SENSITIVE_READ_DENY_RULES = (
    "Read(//**/vault/**)",
    "Read(//**/.env)",
    "Read(//**/.env.*)",
    "Read(//**/*.pem)",
    "Read(//**/*.key)",
    "Read(//**/.config/ai-office/**)",
    "Read(//**/.config/gh/**)",
    "Read(//**/.ssh/**)",
    "Read(//**/.aws/**)",
    "Read(//**/.netrc)",
    "Read(//**/.claude.json)",
    "Read(//**/.gemini/**)",
    "Read(//**/.antigravity/**)",
    "Read(//**/*credentials*)",
    "Read(//**/*creds*)",
    # Not `*secret*`: that also hides files such as "secretary.txt".
    "Read(//**/*secrets*)",
    "Read(//**/*client_secret*)",
    "Read(//**/secret.*)",
    "Read(//**/*.secret)",
    "Read(//**/api_key)",
    "Read(//**/api_key.txt)",
    "Read(//**/api_token)",
    "Read(//**/api_token.txt)",
    "Read(//**/.git/config)",
    "Read(//**/.npmrc)",
    "Read(//**/.codex/**)",
    "Read(//**/*.p12)",
    "Read(//**/*.pfx)",
    "Read(//**/*.env)",
    "Read(//**/.pgpass)",
    "Read(//**/id_rsa*)",
    "Read(//**/id_ed25519*)",
    "Read(//**/auth.json)",
)

CHAT_ALLOWED_TOOLS = ("WebSearch",)

CHAT_DISALLOWED_TOOLS = (
    "Bash",
    "Edit",
    "Write",
    "NotebookEdit",
    "WebFetch",
    *SENSITIVE_READ_DENY_RULES,
)


def safe_prompt(text: str) -> str:
    """Break `@path` references so the CLI does not attach local files named in a chat message."""
    return _FILE_REF_RE.sub("@ ", text)


def chat_permission_args() -> list[str]:
    """CLI flags for a chat reply: read connected folders only, search the web, change nothing."""
    return [
        "--permission-mode",
        "dontAsk",
        "--allowedTools",
        ",".join(CHAT_ALLOWED_TOOLS),
        "--disallowedTools",
        ",".join(CHAT_DISALLOWED_TOOLS),
    ]


# Antigravity (agy) reads any path without asking, and its deny rules beat its allow rules, so
# "only these folders" has to be written as a deny rule for everything beside them. The list is made
# when the reply starts, so a folder that appears later is not on it. isolated_attachments() keeps
# that harmless: the room's files are copied out of the home folder, and all of home is denied by
# one rule. A Mac also ignores upper and lower case in paths and agy does not, so there these rules
# can be bypassed; invited rooms are answered by the Linux server.
# URL actions are off for the same reason as WebFetch; its web search is a separate tool.
AGY_DENIED_ACTIONS = (
    "command(*)", "write_file(*)", "mcp(*)", "read_url(*)", "execute_url(*)", "download_url(*)",
)
_SENSITIVE_NAME_RE = re.compile(
    r".*\.env|\.env\..*|vault|\.git|\.ssh|\.aws|\.config|\.claude\.json|\.gemini|\.antigravity|\.codex"
    r"|\.netrc|\.npmrc|\.pgpass|\.?kubeconfig|id_(rsa|dsa|ecdsa|ed25519).*"
    r"|.*\.(pem|key|p12|pfx|secret)|.*(credentials|creds|secrets|client_secret|service[-_]account).*"
    r"|secret\..*|(auth|token)\.json|api_(key|token)(\.txt)?",
    re.IGNORECASE,
)
_SKIP_DIRS = frozenset({"node_modules", ".venv", "venv"})  # too big to scan, so denied whole


def _sensitive_inside(folder: Path) -> list[str]:
    """agy rules are plain paths, not patterns, so list the sensitive files a connected folder has."""
    found: list[str] = []
    for base, dirs, files in os.walk(folder):
        blocked = {d for d in dirs if d in _SKIP_DIRS or _SENSITIVE_NAME_RE.fullmatch(d)}
        hits = [os.path.join(base, n) for n in [*sorted(blocked), *files] if n in blocked or _SENSITIVE_NAME_RE.fullmatch(n)]
        # A link such as .env -> settings.txt is as secret as its target.
        found.extend([*hits, *(os.path.realpath(p) for p in hits if os.path.islink(p))])
        # __pycache__ holds no secrets, and one rule for each would outgrow the argument limit.
        dirs[:] = [d for d in dirs if d not in blocked and d != "__pycache__"]
    return found


def _leads_to(link: Path, keep: set[Path], parents: set[Path]) -> bool:
    try:
        target = link.resolve()
    except (OSError, RuntimeError):  # a link that points at itself
        return False
    return target in keep or target in parents or any(p in keep for p in target.parents)


def _deny_everything_beside(allowed: list[Path], uploads: list[Path], root: Path = Path("/")) -> list[str]:
    """Paths to deny so that only `allowed` and `uploads` stay readable: siblings at every level down to them."""
    own = {p for d in uploads for p in (Path(os.path.abspath(d)), Path(d).resolve())}
    keep = {p for d in [*allowed, *uploads] for p in (Path(os.path.abspath(d)), Path(d).resolve())}
    parents = {q for p in keep for q in p.parents}
    denied: list[str] = []
    todo = [root]
    while todo:
        folder = todo.pop()
        try:
            children = sorted(folder.iterdir())
        except OSError:
            denied.append(str(folder))
            continue
        for child in children:
            if child in own:  # the room's own uploads, whatever they are called
                continue
            if child in keep:
                denied.extend(_sensitive_inside(child))
            elif child in parents:
                todo.append(child)
            elif child.is_symlink() and _leads_to(child, keep, parents):
                # agy resolves links first (/tmp is /private/tmp on a Mac): denying this name would
                # deny the connected folder too. The real path's own rules still apply.
                continue
            else:
                denied.append(str(child))
    # A Mac finds the same Korean name in both spellings, but agy compares them as written.
    return list(dict.fromkeys(unicodedata.normalize(form, p) if form else p for p in denied for form in ("", "NFC", "NFD")))


def agy_chat_args(connected_dirs: list[Path] | None = None, uploads: list[Path] | None = None, mcp_tool: str = "") -> list[str]:
    """`agy` flags for a chat reply: read connected folders and the room's uploads only, run and change nothing.

    With `mcp_tool` ("server/tool") the reply may also use that one tool, from an mcp_config.json in its folder.
    """
    actions = [a for a in AGY_DENIED_ACTIONS if not (mcp_tool and a == "mcp(*)")]
    deny = [*actions, *(f"read_file({p})" for p in _deny_everything_beside(connected_dirs or [], uploads or []))]
    permissions = {"deny": deny, **({"allow": [f"mcp({mcp_tool})"]} if mcp_tool else {})}
    return ["--settings", json.dumps({"allowNonWorkspaceAccess": False, "permissions": permissions}, ensure_ascii=False)]


@contextmanager
def isolated_attachments(folders: list[Path], prompt: str) -> Iterator[tuple[list[Path], str]]:
    """Copies of this room's attachment folders outside the home folder, and the prompt pointing at them."""
    if not folders:
        yield [], prompt
        return
    with tempfile.TemporaryDirectory(prefix="ai-office-att-") as tmp:
        copies = []
        for n, folder in enumerate(folders):
            copy = Path(tmp).resolve() / str(n)
            copy.mkdir()
            for f in folder.iterdir():
                if f.is_file() and not f.is_symlink() and not f.name.endswith(".tmp"):
                    try:
                        os.link(f, copy / f.name)
                    except OSError:  # another disk
                        with suppress(FileNotFoundError):  # removed since it was listed
                            shutil.copyfile(f, copy / f.name)
            copies.append(copy)
            for old in sorted({str(folder), str(folder.resolve())}, key=len, reverse=True):
                prompt = prompt.replace(old, str(copy))
        yield copies, prompt
