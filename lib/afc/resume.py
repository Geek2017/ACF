"""resume: detect mid-response drops/stalls in fleet panes and recover cleanly.

Supports:
  - Bounded auto-resume (`tick`): waits SETTLE_SECONDS (~10s) on unchanged
    transient API/network drop banners above a live prompt box, then either
    submits a safe pending draft (Enter) or sends `continue` (max 3 tries).
  - Never triggers on quota/rate-limit banners, permission modals, copy mode,
    alternate screens, hook-bounced drafts, or slash commands.
  - Manual resume (`resume_pane`): budges a stalled live agent or respawns an
    exited agent from the saved fleet layout (`agents --pane restore`).
"""
import fcntl
import hashlib
import json
import os
import re
import shlex
import subprocess
import time

import collab
import state as afc_state

SETTLE_SECONDS = 10
BACKOFF_SECONDS = (10, 15, 20)
MAX_ATTEMPTS = 3
SHELL_CMDS = frozenset({"bash", "zsh", "sh", "fish"})

TRANSIENT_ERR_RE = re.compile(
    r"(?:"
    r"API Error:\s*(?:Connection lost mid-response|Connection error|Request timed out|"
    r"[^\n]*(?:ECONNRESET|ETIMEDOUT|ECONNREFUSED|ENOTFOUND|EAI_AGAIN|"
    r"socket hang up|terminated|fetch failed|overloaded|internal server error|"
    r"service unavailable|\b(?:500|502|503|529)\b))|"
    r"The response above may be incomplete\.|"
    r"stream disconnected[^\n]*|"
    r"Connection lost mid-response|"
    r"Connection reset by peer|"
    r"\b(?:ECONNRESET|ETIMEDOUT|ECONNREFUSED)\b|"
    r"socket hang up|"
    r"fetch failed|"
    r"502 Bad Gateway|503 Service Unavailable|529 Overloaded"
    r")",
    re.I,
)
_VOLATILE_RE = re.compile(r"\b\d+(?:\.\d+)?\s*(?:ms|s|m|h)\b|\b\d{1,2}:\d{2}(?::\d{2})?\b")
_RESUME_FIELDS = (
    "pane", "agent", "window", "project", "pid", "path", "busy",
    "in_mode", "alt", "state", "since", "cmd", "c_chat", "c_member",
)
_RESUME_FMT = "\t".join((
    "#{pane_id}", "#{@agent}", "#{window_id}", "#{@project}", "#{pane_pid}",
    "#{pane_current_path}", "#{@busy}", "#{pane_in_mode}", "#{alternate_on}",
    "#{@state}", "#{@since}", "#{pane_current_command}",
    "#{@council_chat}", "#{@council_member}",
))


class ResumeError(Exception):
    """Actionable failure during manual or automatic pane resume."""


def _panes_runtime_dir():
    base = os.environ.get("XDG_RUNTIME_DIR") or os.environ.get("TMPDIR") or "/tmp"
    d = os.path.join(base, "afc-panes")
    os.makedirs(d, exist_ok=True)
    return d


def _sock_tag():
    raw = os.environ.get("AGENTS_SOCK") or os.path.basename((os.environ.get("TMUX") or "").split(",")[0]) or "agents"
    return re.sub(r"[^A-Za-z0-9_.-]", "_", raw)


def _state_path(pane_id):
    num = str(pane_id or "").lstrip("%") or "0"
    safe = re.sub(r"[^A-Za-z0-9_.-]", "_", num)
    return os.path.join(_panes_runtime_dir(), f"res-{_sock_tag()}-{safe}.json")


def _load_state(pane_id):
    p = _state_path(pane_id)
    try:
        with open(p, "r", encoding="utf-8") as f:
            data = json.load(f)
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def _save_state(pane_id, data):
    p = _state_path(pane_id)
    tmp = f"{p}.{os.getpid()}.tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f, sort_keys=True)
    os.replace(tmp, p)


def _clear_state(pane_id):
    try:
        os.remove(_state_path(pane_id))
    except OSError:
        pass


def list_resume_panes():
    """Return pane dicts for all tmux panes with runtime flags needed by resume checks."""
    out = collab.tmx("list-panes", "-a", "-F", _RESUME_FMT)
    if out is None:
        return []
    panes = []
    for line in out.splitlines()[:500]:
        parts = line.split("\t")
        if len(parts) == len(_RESUME_FIELDS):
            panes.append(dict(zip(_RESUME_FIELDS, parts)))
    return panes


def _above_prompt_lines(screen, limit=12):
    """Return up to `limit` non-empty lines directly above the active prompt box."""
    raw = [r.rstrip() for r in (screen or "").splitlines()]
    while raw and not raw[-1].strip():
        raw.pop()
    tail = raw[-30:]
    prompt_idx = None
    for i in range(len(tail) - 1, -1, -1):
        line = tail[i]
        if not line.strip():
            continue
        if collab._prompt_match(tail, i):
            prompt_idx = i
            break
    if prompt_idx is None:
        above = tail
    else:
        cut = prompt_idx
        if cut > 0 and collab.RULE_LINE_RE.match(tail[cut - 1]):
            cut -= 1
        above = tail[:cut]
    nonempty = [ln.strip() for ln in above if ln.strip()]
    return nonempty[-limit:]


def error_signature(screen):
    """Return (matched_error, stable_sig) for a transient drop above the prompt, or ('', '')."""
    if collab._rate_limit_reason(screen):
        return "", ""
    lines = _above_prompt_lines(screen, limit=12)
    if not lines:
        return "", ""
    hit_idx = None
    hit_text = ""
    for idx in range(len(lines) - 1, -1, -1):
        m = TRANSIENT_ERR_RE.search(lines[idx])
        if m:
            hit_idx = idx
            hit_text = m.group(0).strip()
            break
    if hit_idx is None:
        return "", ""
    window = lines[max(0, hit_idx - 2) : hit_idx + 1]
    norm = "\n".join(_VOLATILE_RE.sub("", ln).strip() for ln in window)
    sig = hashlib.sha1(norm.encode("utf-8", "replace")).hexdigest()[:12]
    return hit_text, sig


def _is_safe_draft(draft, screen):
    """True when an unsent draft in the box is safe to submit with Enter on auto-resume."""
    if not draft:
        return False
    s = draft.strip()
    if not s or s.startswith("/"):
        return False
    if collab.FROM_ANY_RE.search(s) or collab._was_hook_bounced(s, screen):
        return False
    return True


def _submit_resume(pane_id, draft):
    """Deliver either Enter (to submit existing draft) or `continue` + Enter."""
    if draft:
        if collab.tmx("send-keys", "-t", pane_id, "Enter") is None:
            raise ResumeError(f"could not press Enter in pane {pane_id}")
        return "enter-draft"
    if collab.tmx("send-keys", "-t", pane_id, "-l", "continue") is None:
        raise ResumeError(f"could not type continue into pane {pane_id}")
    time.sleep(0.08)
    if collab.tmx("send-keys", "-t", pane_id, "Enter") is None:
        raise ResumeError(f"could not submit continue in pane {pane_id}")
    return "sent-continue"


def _notify_stalled(pane, err_text):
    """Warn the user once when a pane stays stalled after MAX_ATTEMPTS auto-resumes."""
    who = f"@{pane['agent']}" if pane.get("agent") else pane["pane"]
    msg = f"{who} stalled after {MAX_ATTEMPTS} auto-resume tries ({err_text})"
    collab.tmx("display-message", "-d", "6000", msg)
    try:
        subprocess.run(
            ["notify-send", "-a", "ACF", "Agent stalled", msg],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=3,
        )
    except (OSError, subprocess.SubprocessError):
        pass


def evaluate_pane(pane, screen, now=None, dry_run=False, submit_fn=None, notify_fn=None):
    """Inspect one pane and return action taken ('none', 'wait', 'enter-draft', 'sent-continue', 'capped')."""
    now = time.time() if now is None else float(now)
    pane_id = pane["pane"]
    if pane.get("c_chat") or pane.get("c_member"):
        return "none"
    if pane.get("in_mode") == "1" or pane.get("alt") == "1" or pane.get("state") == "wait":
        return "none"
    if collab.agent_tool(pane.get("pid", "")) == "agent":
        _clear_state(pane_id)
        return "none"

    has_prompt, has_modal, draft, _ = collab._inspect_prompt_box(screen)
    err_text, sig = error_signature(screen)
    if has_modal or not has_prompt or not sig:
        _clear_state(pane_id)
        return "none"

    st = _load_state(pane_id)
    pid_str = str(pane.get("pid", ""))
    if st.get("pane_pid") != pid_str:
        st = {"pane_pid": pid_str, "attempts": 0}

    attempts = int(st.get("attempts") or 0)
    if attempts >= MAX_ATTEMPTS:
        if not st.get("notified"):
            st["notified"] = True
            if not dry_run:
                _save_state(pane_id, st)
                (notify_fn or _notify_stalled)(pane, err_text)
        return "capped"

    # Reset settle timer if the error or user draft changed (user may be actively typing).
    if st.get("sig") != sig or st.get("draft") != draft:
        st.update({
            "pane_pid": pid_str,
            "sig": sig,
            "draft": draft,
            "first_seen": now,
            "attempts": attempts,
            "notified": False,
        })
        if not dry_run:
            _save_state(pane_id, st)
        return "wait"

    if draft and not _is_safe_draft(draft, screen):
        return "wait"

    first_seen = float(st.get("first_seen") or now)
    last_attempt = float(st.get("last_attempt") or 0.0)
    backoff = BACKOFF_SECONDS[min(attempts, len(BACKOFF_SECONDS) - 1)]
    if (now - first_seen) < SETTLE_SECONDS or (last_attempt > 0 and (now - last_attempt) < backoff):
        return "wait"

    if dry_run:
        return "enter-draft" if draft else "sent-continue"

    action = (submit_fn or _submit_resume)(pane_id, draft)
    st["attempts"] = attempts + 1
    st["last_attempt"] = now
    st["first_seen"] = now
    _save_state(pane_id, st)
    return action


def tick(dry_run=False, now=None):
    """Run one bounded auto-resume scan across all live fleet panes. Returns list of (pane_id, action)."""
    if afc_state.setting("auto-resume", "on") == "off":
        return []
    lock_path = os.path.join(_panes_runtime_dir(), f"resume-{_sock_tag()}.lock")
    results = []
    with open(lock_path, "w", encoding="utf-8") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return []
        for pane in list_resume_panes():
            if pane.get("c_chat") or pane.get("c_member"):
                continue
            if pane.get("in_mode") == "1" or pane.get("alt") == "1" or pane.get("state") == "wait":
                continue
            if collab.agent_tool(pane.get("pid", "")) == "agent":
                _clear_state(pane["pane"])
                continue
            screen = collab._pane_tail(pane["pane"], lines=35)
            act = evaluate_pane(pane, screen, now=now, dry_run=dry_run)
            if act not in ("none", "wait"):
                results.append((pane["pane"], act))
    return results


def _layout_path():
    return os.environ.get("AGENTS_LAYOUT") or os.path.join(
        os.environ.get("XDG_STATE_HOME") or os.path.join(afc_state.HOME, ".local", "state"),
        "afc", "layout",
    )


def _find_saved_spec(cwd, layout_file=None):
    """Find the best non-term saved pane spec (tool, acct, chat, mode, cwd) for `cwd`."""
    path = layout_file or _layout_path()
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            lines = f.read().splitlines()[:600]
    except OSError:
        return None
    norm_cwd = os.path.realpath(cwd) if cwd and os.path.isdir(cwd) else (cwd or "")
    best = None
    for raw in lines:
        parts = raw.split("\t")
        if len(parts) < 6 or parts[0] != "P":
            continue
        _, tool, acct, chat, flag, pcwd = parts[:6]
        if tool == "term":
            continue
        p_norm = os.path.realpath(pcwd) if pcwd and os.path.isdir(pcwd) else pcwd
        if p_norm == norm_cwd:
            mode = "plan" if "p" in flag else "-"
            best = (tool, acct or "-", chat or "-", mode, pcwd or cwd)
            if chat and chat != "-":
                return best
    return best


def _resolve_target(spec=None):
    panes = list_resume_panes()
    if not panes:
        raise ResumeError("no tmux panes found")
    if not spec:
        cur = os.environ.get("TMUX_PANE", "")
        hit = next((p for p in panes if p["pane"] == cur), None)
        if not hit:
            raise ResumeError("specify a pane (%id or @name) or run inside a fleet pane")
        return hit
    if spec.startswith("%"):
        hit = next((p for p in panes if p["pane"] == spec), None)
        if not hit:
            raise ResumeError(f"no pane {spec}")
        return hit
    name = collab.check_name(spec)
    hit = next((p for p in panes if p.get("agent") == name), None)
    if not hit:
        raise ResumeError(f"no agent @{name}")
    return hit


def resume_pane(spec=None, force=False, dry_run=False, layout_file=None):
    """Manually budge a stalled live agent or respawn an exited one from saved layout."""
    pane = _resolve_target(spec)
    pane_id = pane["pane"]
    who = f"@{pane['agent']}" if pane.get("agent") else pane_id

    if pane.get("in_mode") == "1":
        collab.tmx("send-keys", "-t", pane_id, "-X", "cancel")
    if pane.get("alt") == "1":
        raise ResumeError(f"{who} is in a full-screen program; close it first")

    tool = collab.agent_tool(pane.get("pid", ""))
    if tool == "agent":
        if collab.asleep_spec(pane.get("pid", "")):
            # A sleeping pane (agents --sleep) holds its own exact chat: Enter wakes it on that one.
            if dry_run:
                return f"would wake {who}"
            if collab.tmx("send-keys", "-t", pane_id, "Enter") is None:
                raise ResumeError(f"failed to wake {who}")
            return f"woke {who} on its own chat"
        if pane.get("cmd") not in SHELL_CMDS:
            raise ResumeError(f"{who} is running '{pane.get('cmd')}', not an exited agent shell")
        cwd = pane.get("path") or afc_state.HOME
        saved = _find_saved_spec(cwd, layout_file=layout_file)
        if saved:
            rtool, racct, rchat, rmode, rcwd = saved
        else:
            rtool, racct, rchat, rmode, rcwd = "claude", "-", "last", "-", cwd
        agents_bin = os.path.join(afc_state.HOME, ".local", "bin", "agents")
        cmd = " ".join(shlex.quote(x) for x in (
            agents_bin, "--pane", "restore", "0", rtool, racct, rchat, rmode, "0",
        ))
        if dry_run:
            return f"would respawn {rtool} ({rchat}) in {who}"
        if collab.tmx("set-option", "-p", "-t", pane_id, "@busy", "0") is None:
            raise ResumeError(f"failed to prepare {who}")
        if collab.tmx("respawn-pane", "-k", "-t", pane_id, "-c", rcwd, cmd) is None:
            raise ResumeError(f"failed to respawn {rtool} in {who}")
        _clear_state(pane_id)
        return f"respawned {rtool} (chat {rchat[:12]}) in {who}"

    screen = collab._pane_tail(pane_id, lines=35)
    rl = collab._rate_limit_reason(screen)
    if rl:
        raise ResumeError(f"{who} hit quota ({rl}); press Alt+G to switch accounts or run /collab takeover {who}")
    has_prompt, has_modal, draft, _ = collab._inspect_prompt_box(screen)
    if has_modal or pane.get("state") == "wait":
        raise ResumeError(f"{who} is waiting on a permission/confirmation prompt")
    if not has_prompt and not force:
        raise ResumeError(f"{who} has no open prompt box (still working, or pass --force)")
    if draft and not _is_safe_draft(draft, screen) and not force:
        raise ResumeError(f"{who} has a command/bounced draft in its input box; check it before submitting")
    if dry_run:
        return f"would {'submit draft' if draft else 'send continue'} to {who}"
    act = _submit_resume(pane_id, draft)
    _clear_state(pane_id)
    return f"{'submitted queued draft' if act == 'enter-draft' else 'sent continue'} to {who}"


def status_rows():
    """Return concise status dicts for panes currently tracked or showing transient errors."""
    rows = []
    for pane in list_resume_panes():
        if pane.get("c_chat") or pane.get("c_member"):
            continue
        if collab.agent_tool(pane.get("pid", "")) == "agent":
            continue
        screen = collab._pane_tail(pane["pane"], lines=35)
        err_text, sig = error_signature(screen)
        st = _load_state(pane["pane"])
        if err_text or st.get("attempts"):
            rows.append({
                "pane": pane["pane"],
                "agent": pane.get("agent") or "-",
                "error": err_text or "(cleared)",
                "attempts": int(st.get("attempts") or 0),
                "capped": int(st.get("attempts") or 0) >= MAX_ATTEMPTS,
                "sig": sig,
            })
    return rows
