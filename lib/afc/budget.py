"""budget: watch live fleet panes for runaway token/runtime burn and nudge them safely.

Detects two real waste patterns without false-triggering on chat prose:
  1. Background/dynamic workflow status bars below the prompt box:
     e.g. `◯ qa-emu-work  ▰▰▰▰▱▱  2h22m · ↓ 1.6m`
  2. Active turns (`@busy=1`) burning >= `token-guard` output tokens (default 250k)
     on a live spinner line, or running continuously >= 20 minutes (`@since`).

When a pane crosses the limit:
  - Always alerts the user (tmux display-message + notify-send, 3s timeout).
  - Nudges the agent in-pane with a concise `[ACF budget]` prompt when safe
    (open prompt box, no modal, no unsent user draft, not in copy/alt/wait/council mode).
  - Bounded: max 2 nudges per run (1x limit, then 2x limit after 10m cooldown).
"""
import fcntl
import json
import os
import re
import subprocess
import time

import collab
import state as afc_state

DEFAULT_TOKENS = 250_000
MIN_TOKENS = 10_000
MAX_TOKENS = 10_000_000
DEFAULT_MINUTES = 20
WORKFLOW_MIN_TOKENS_FOR_DUR = 50_000
COOLDOWN_SECONDS = 600
MAX_NUDGES = 2
MAX_PANES = 500
SCREEN_LINES = 35

_FIELDS = (
    "pane", "agent", "window", "project", "pid", "busy", "bgshell",
    "in_mode", "alt", "state", "since", "c_chat", "c_member", "asleep",
)
_FMT = "\t".join((
    "#{pane_id}", "#{@agent}", "#{window_id}", "#{@project}", "#{pane_pid}", "#{@busy}", "#{@bgshell}",
    "#{pane_in_mode}", "#{alternate_on}", "#{@state}", "#{@since}",
    "#{@council_chat}", "#{@council_member}", "#{@asleep}",
))

# Live working hint for non-Claude CLIs that don't print ↓ tokens on a spinner
ACTIVE_WORK_RE = re.compile(r"(?:esc\s+to\s+(?:interrupt|cancel)|(?:Working|Thinking|Composing|Running)…)", re.I)

# Claude workflow bar below the prompt box: `◯ qa-emu-work  ▰▰...  2h22m · ↓ 1.6m`
WORKFLOW_BAR_RE = re.compile(
    r"^\s*◯\s+([A-Za-z0-9_.:/-]{1,48})\b[^\n]*?"
    r"(?:(\d+h\s*\d+m|\d+h|\d+m(?:\s*\d+s)?|\d+s)\s*[·,]\s*)?"
    r"↓\s*(\d+(?:\.\d+)?)\s*([kKmM]?)\b"
)

# Active CLI spinner line with live token counter: `✶ Composing… (18m 4s · ↓ 310k tokens)`
SPINNER_LINE_RE = re.compile(
    r"^\s*[✢✶✽✻✳·*⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏●○]\s+[^\n]*?"
    r"\((?:(\d+h\s*\d+m|\d+h|\d+m(?:\s*\d+s)?|\d+s)\s*[·,]\s*)?"
    r"[^\n)]*↓\s*(\d+(?:\.\d+)?)\s*([kKmM]?)\b"
)

_DUR_PART_RE = re.compile(r"(\d+)\s*([hms])", re.I)
_TOK_VAL_RE = re.compile(r"^\s*(\d+(?:\.\d+)?)\s*([kKmM]?)\s*$")


class BudgetError(Exception):
    """Actionable failure during manual or automatic budget checks."""


def parse_tokens(raw, default=DEFAULT_TOKENS):
    """Parse token threshold string ('250k', '1.5m', 'off', '0') into int (0 = off)."""
    s = str(raw if raw is not None else "").strip().lower()
    if s in ("off", "0", "none", "false"):
        return 0
    m = _TOK_VAL_RE.match(s)
    if not m:
        return default
    val = float(m.group(1))
    unit = m.group(2).lower()
    mult = 1_000_000 if unit == "m" else (1_000 if unit == "k" else 1)
    n = int(round(val * mult))
    if n <= 0:
        return 0
    return max(MIN_TOKENS, min(MAX_TOKENS, n))


def parse_duration(raw):
    """Parse compact CLI durations ('2h22m', '18m 4s', '56s') into integer seconds."""
    if not raw:
        return 0
    total = 0
    for num, unit in _DUR_PART_RE.findall(str(raw)):
        u = unit.lower()
        total += int(num) * (3600 if u == "h" else (60 if u == "m" else 1))
    return total


def fmt_tokens(n):
    n = int(n or 0)
    if n >= 1_000_000:
        return f"{n / 1_000_000:.1f}M"
    if n >= 1_000:
        return f"{n / 1_000:.0f}k"
    return str(n)


def fmt_duration(sec):
    sec = max(0, int(sec or 0))
    if sec >= 3600:
        return f"{sec // 3600}h{(sec % 3600) // 60:02d}m"
    if sec >= 60:
        return f"{sec // 60}m"
    return f"{sec}s"


def token_limit():
    raw = os.environ.get("AFC_TOKEN_GUARD")
    if raw is None:
        raw = afc_state.setting("token-guard", "250k")
    return parse_tokens(raw, default=DEFAULT_TOKENS)


def runtime_limit_sec():
    raw = os.environ.get("AFC_BUDGET_MINUTES")
    if raw is None:
        return DEFAULT_MINUTES * 60
    s = raw.strip().lower()
    if s in ("off", "0"):
        return 0
    try:
        mins = max(1, min(720, int(s)))
    except ValueError:
        mins = DEFAULT_MINUTES
    return mins * 60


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
    return os.path.join(_panes_runtime_dir(), f"budget-{_sock_tag()}-{safe}.json")


def _load_state(pane_id):
    try:
        with open(_state_path(pane_id), "r", encoding="utf-8") as f:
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


def list_budget_panes():
    """Return pane dicts for all tmux panes needed by token-guard checks."""
    out = collab.tmx("list-panes", "-a", "-F", _FMT)
    if out is None:
        return []
    panes = []
    for line in out.splitlines()[:MAX_PANES]:
        parts = line.split("\t")
        if len(parts) == len(_FIELDS):
            panes.append(dict(zip(_FIELDS, parts)))
    return panes


def _capture(pane_id):
    out = collab.tmx("capture-pane", "-p", "-e", "-J", "-t", pane_id, "-S", f"-{SCREEN_LINES}")
    return out or ""


def _parse_num_unit(num_s, unit_s):
    val = float(num_s)
    u = (unit_s or "").lower()
    mult = 1_000_000 if u == "m" else (1_000 if u == "k" else 1)
    return int(round(val * mult))


def inspect_burn(plain_screen, pane, now):
    """Detect runaway workflow or active turn telemetry from footer/status lines only (never chat prose)."""
    lines = [ln.rstrip() for ln in (plain_screen or "").splitlines() if ln.strip()]
    tail = lines[-12:]

    # 1. Background/dynamic workflow bar at bottom of pane (works even when main turn is idle)
    for ln in reversed(tail[-6:]):
        m = WORKFLOW_BAR_RE.match(ln)
        if m:
            name = m.group(1)
            dur = parse_duration(m.group(2))
            tok = _parse_num_unit(m.group(3), m.group(4))
            return {
                "kind": "workflow",
                "name": name,
                "tokens": tok,
                "elapsed": dur,
                "sig": f"wf:{pane.get('pid', '')}:{name}",
            }

    # 2. Active working turn (`@busy=1`, not merely a background shell): spinner token burn or live runaway duration
    if pane.get("busy") != "1" or pane.get("bgshell"):
        return None
    since_raw = str(pane.get("since") or "").strip()
    since_ts = int(since_raw) if since_raw.isdigit() else 0
    elapsed = max(0, int(now - since_ts)) if since_ts > 0 and now >= since_ts else 0
    tokens = 0
    has_token_meter = False
    for ln in reversed(tail):
        m = SPINNER_LINE_RE.match(ln)
        if m:
            spin_dur = parse_duration(m.group(1))
            tokens = _parse_num_unit(m.group(2), m.group(3))
            has_token_meter = True
            if spin_dur > elapsed:
                elapsed = spin_dur
            break
    has_active_work = has_token_meter or any(ACTIVE_WORK_RE.search(ln) for ln in tail)
    if not has_active_work:
        return None
    if not tokens and not elapsed:
        return None
    return {
        "kind": "turn",
        "name": "",
        "tokens": tokens,
        "elapsed": elapsed,
        "has_token_meter": has_token_meter,
        "sig": f"turn:{pane.get('pid', '')}:{since_ts or 'live'}",
    }


def build_nudge_text(burn, level=1):
    """Build concise, actionable [ACF budget] nudge message for the agent."""
    tok_s = f"{fmt_tokens(burn['tokens'])} output tokens" if burn["tokens"] else ""
    dur_s = fmt_duration(burn["elapsed"]) if burn["elapsed"] else ""
    metric = " / ".join(x for x in (tok_s, dur_s) if x)
    prefix = "[ACF budget FINAL]" if level >= 2 else "[ACF budget]"
    if burn["kind"] == "workflow":
        return (
            f"{prefix} Workflow \"{burn['name']}\" has burned {metric}. "
            "Cancel it now if stale or low-value and summarize what is known; "
            "otherwise state why continuing is necessary in 1 line."
        )
    return (
        f"{prefix} Current turn has burned {metric}. "
        "Stop looping or expanding scope, summarize verified findings now, "
        "and ask before spending more tokens."
    )


def _notify_user(pane, burn, nudged, reason=""):
    who = f"@{pane['agent']}" if pane.get("agent") else pane["pane"]
    tok_s = fmt_tokens(burn["tokens"]) if burn["tokens"] else ""
    dur_s = fmt_duration(burn["elapsed"]) if burn["elapsed"] else ""
    metric = " / ".join(x for x in (tok_s, dur_s) if x)
    what = f"workflow {burn['name']}" if burn["kind"] == "workflow" else "active turn"
    tail = "nudged" if nudged else f"alert only ({reason})"
    msg = f"{who} burned {metric} on {what} — {tail}"
    collab.tmx("display-message", "-d", "7000", f"ACF budget: {msg}")
    try:
        subprocess.run(
            ["notify-send", "-a", "ACF", "Token budget warning", msg],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=3,
        )
    except (OSError, subprocess.SubprocessError):
        pass


def _deliver_nudge(pane, plain_screen, text):
    collab._type_into(pane, text, draft="", box_lines=1, screen=plain_screen)


def evaluate_pane(pane, raw_screen, now=None, tok_lim=None, dur_lim=None,
                  dry_run=False, deliver_fn=None, notify_fn=None):
    """Evaluate one pane and return (action, burn_or_None).

    Actions: 'none', 'ok', 'nudged', 'alert-only', 'cooldown', 'capped', 'would-nudge', 'would-alert'.
    """
    now = time.time() if now is None else float(now)
    tok_lim = token_limit() if tok_lim is None else int(tok_lim)
    dur_lim = runtime_limit_sec() if dur_lim is None else int(dur_lim)
    pane_id = pane["pane"]

    if not tok_lim and not dur_lim:
        return "none", None
    if pane.get("c_chat") or pane.get("c_member") or pane.get("asleep"):
        return "none", None
    if pane.get("in_mode") == "1" or pane.get("alt") == "1" or pane.get("state") == "wait":
        return "none", None
    if collab.agent_tool(pane.get("pid", "")) == "agent":
        _clear_state(pane_id)
        return "none", None

    plain, nodim = collab.split_dim(raw_screen or "")
    burn = inspect_burn(plain, pane, now)
    if not burn:
        _clear_state(pane_id)
        return "none", None

    st = _load_state(pane_id)
    if st.get("sig") != burn["sig"]:
        st = {"sig": burn["sig"], "nudges": 0, "last_at": 0.0, "kind": burn["kind"], "name": burn["name"]}

    nudges = int(st.get("nudges") or 0)
    mult = 2 if nudges >= 1 else 1
    over_tok = bool(tok_lim and burn["tokens"] >= tok_lim * mult)
    if burn["kind"] == "workflow":
        over_dur = bool(dur_lim and burn["elapsed"] >= dur_lim * mult and burn["tokens"] >= WORKFLOW_MIN_TOKENS_FOR_DUR)
    elif burn.get("has_token_meter"):
        # When the CLI shows live token burn, trust the token meter (don't nudge a 13k-token turn just for taking time)
        over_dur = False
    else:
        over_dur = bool(dur_lim and burn["elapsed"] >= dur_lim * mult)
    if not (over_tok or over_dur):
        return ("ok" if nudges == 0 else "cooldown"), burn

    if nudges >= MAX_NUDGES:
        return "capped", burn
    last_at = float(st.get("last_at") or 0.0)
    if nudges >= 1 and (now - last_at) < COOLDOWN_SECONDS:
        return "cooldown", burn

    # Safe-input check: never clobber user draft or permission modal
    has_prompt, has_modal, _draft, _ = collab._inspect_prompt_box(plain)
    _, _, user_draft, _ = collab._inspect_prompt_box(nodim)
    block_reason = ""
    if has_modal:
        block_reason = "modal open"
    elif user_draft:
        block_reason = "unsent draft"
    elif not has_prompt:
        block_reason = "no prompt box"

    level = nudges + 1
    nudge_text = build_nudge_text(burn, level=level)

    if dry_run:
        return ("would-alert" if block_reason else "would-nudge"), burn

    nudged = False
    if not block_reason:
        try:
            (deliver_fn or _deliver_nudge)(pane, plain, nudge_text)
            nudged = True
        except (collab.CollabError, OSError) as e:
            block_reason = str(e)

    (notify_fn or _notify_user)(pane, burn, nudged, block_reason)

    st["nudges"] = level
    st["last_at"] = now
    st["last_tokens"] = burn["tokens"]
    st["last_elapsed"] = burn["elapsed"]
    st["last_action"] = "nudged" if nudged else f"alert-only:{block_reason}"
    _save_state(pane_id, st)
    return ("nudged" if nudged else "alert-only"), burn


def tick(dry_run=False):
    """Scan all fleet panes once under a non-blocking lock. Returns [(pane_id, action, burn)]."""
    tok_lim = token_limit()
    if not tok_lim:
        return []
    dur_lim = runtime_limit_sec()
    lock_path = os.path.join(_panes_runtime_dir(), f"budget-{_sock_tag()}.lock")
    with open(lock_path, "w", encoding="utf-8") as lf:
        try:
            fcntl.flock(lf, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            return []
        panes = list_budget_panes()
        results = []
        now = time.time()
        for p in panes:
            if p.get("c_chat") or p.get("c_member") or p.get("asleep"):
                continue
            raw = _capture(p["pane"])
            act, burn = evaluate_pane(p, raw, now=now, tok_lim=tok_lim, dur_lim=dur_lim, dry_run=dry_run)
            if act not in ("none", "ok", "cooldown"):
                results.append((p["pane"], act, burn))
        return results


def status_rows():
    """Return current live burn + nudge status across fleet panes."""
    panes = list_budget_panes()
    now = time.time()
    rows = []
    for p in panes:
        if p.get("c_chat") or p.get("c_member") or p.get("asleep"):
            continue
        raw = _capture(p["pane"])
        plain, _ = collab.split_dim(raw)
        burn = inspect_burn(plain, p, now)
        st = _load_state(p["pane"])
        if burn or st.get("nudges"):
            rows.append({
                "pane": p["pane"],
                "agent": p.get("agent") or p["pane"],
                "kind": (burn or {}).get("kind") or st.get("kind") or "-",
                "name": (burn or {}).get("name") or st.get("name") or "-",
                "tokens": (burn or {}).get("tokens", st.get("last_tokens", 0)),
                "elapsed": (burn or {}).get("elapsed", st.get("last_elapsed", 0)),
                "nudges": int(st.get("nudges") or 0),
                "last_action": st.get("last_action") or "-",
            })
    return rows
