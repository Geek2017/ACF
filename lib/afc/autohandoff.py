"""autohandoff: move an agent's session on before its plan credits run out (afc-handoff).

Trigger, on a fleet pane whose turn has ended:
  - its Claude account has used `auto-handoff` percent (default 95) of the 5-hour session limit or
    the weekly limit (the pane's own status line, else claude-usage), or
  - the tool's own out-of-credits notice is the latest news above its open prompt (any tool).
Action, the first that fits:
  1. switch  Claude: the pane restarts on the Claude account with the most room, in the same chat
             (`agents --switch`, as Alt+G does). After a real cut-off it then types "continue" once
             the chat is back, so the cut turn goes on.
  2. peer    cut off, and no account has room (or not Claude): the work goes to an idle agent of the
             same project with room, as `/collab takeover` does (collab.handoff).
  3. alert   neither: the user is told (tmux message and desktop notification).
Close to a limit but not cut off, it never wakes a peer: the turn may be finished, and a peer would
redo it. Codex, Gemini and Antigravity chats do not move between accounts, so those act on a cut-off only.
Antigravity can put its feedback question where its input box was. A pane that is cut off is only read,
so the question does not hold its work back; nothing is typed into a pane that shows it.

Safe and bounded: a restart happens only when nothing would be lost (turn ended, no background shell
or workflow, no question or dialog open, no unsent draft, not in copy mode, not asleep, not a council
pane). A target account must be ROOM_MARGIN points below the limit, so two accounts never swap back
and forth. One action per pane per COOLDOWN_SEC, MAX_ACTIONS per run, every outside call under a timeout.
"""
import fcntl
import json
import os
import re
import subprocess
import time

import budget
import collab
import state as afc_state

DEFAULT_PCT = 95
MIN_PCT, MAX_PCT = 50, 99
ROOM_MARGIN = 10        # a target account must be this many points below the limit
FRESH_SEC = 1800        # a status-line figure older than this is not trusted
COOLDOWN_SEC = 1800     # one move per pane, and one alert per account or cut-off pane, in this time
RECHECK_SEC = 300       # a pane nothing could be done for is looked at again after this time
CONTINUE_SEC = 180      # after a cut-off move, "continue" is typed within this time or not at all
MAX_ACTIONS = 3         # actions per run
MAX_PANES = 200
SCREEN_LINES = 40
CALL_TIMEOUT = 8
SWITCH_TIMEOUT = 25
NUDGE = "continue"
AGENT_TOOLS = ("Claude", "Codex", "Gemini", "Antigravity", "Copilot", "OpenCode")
ACTED = ("switch", "continue", "peer", "alert", "failed")
NOTE = "auto-handoff: a plan limit cut the source agent off; go on with its unfinished work"

_FIELDS = ("pane", "agent", "window", "project", "pid", "path", "busy", "bgshell",
           "in_mode", "alt", "state", "c_chat", "c_member")
_FMT = "\t".join(("#{pane_id}", "#{@agent}", "#{window_id}", "#{@project}", "#{pane_pid}",
                  "#{pane_current_path}", "#{@busy}", "#{@bgshell}", "#{pane_in_mode}",
                  "#{alternate_on}", "#{@state}", "#{@council_chat}", "#{@council_member}"))
_USE_TOK_RE = re.compile(r"^[SW](\d{1,3})%!?$")
PANE_RE = re.compile(r"^%\d{1,6}$")
# Antigravity's feedback question, the last rows above its footer (a narrow pane wraps it)
FEEDBACK_RE = re.compile(r"How's\s+the\s+CLI\s+experience\s+so\s+far\?[^\[]{0,60}"
                         r"\[1\]\s*Good\s+\[2\]\s*Fine\s+\[3\]\s*Bad\s+\[0\]\s*Skip\s*$")
FEEDBACK_ROWS = 4
_memo = {}              # who / api_top answers within one run


# ---- settings and figures ------------------------------------------------------------------------
def threshold():
    """The auto-handoff setting as a percent (50-99); 0 = off. Unreadable values give the default."""
    raw = os.environ.get("AFC_AUTO_HANDOFF")
    if raw is None:
        raw = afc_state.setting("auto-handoff", str(DEFAULT_PCT))
    s = str(raw).strip().lower()
    if s in ("off", "0", "none", "false"):
        return 0
    if not s.isdigit():
        return DEFAULT_PCT
    return max(MIN_PCT, min(MAX_PCT, int(s)))


def parse_top(text):
    """'S12% W30%! O5%' -> 30: the higher of session and week; None when there is no figure.

    Model-scoped caps (O5%) are left out, as the fleet's limit warning does.
    """
    vals = []
    for tok in (text or "").split()[:2]:
        m = _USE_TOK_RE.match(tok)
        if not m:
            break
        vals.append(int(m.group(1)))
    return max(vals) if vals else None


def _max_known(*vals):
    known = [v for v in vals if v is not None]
    return max(known) if known else None


def _runtime_dir():
    return os.environ.get("XDG_RUNTIME_DIR") or os.environ.get("TMPDIR") or "/tmp"


def status_top(pane_id, now):
    """The plan use afc-statusline saved for this Claude pane, at most FRESH_SEC old; else None."""
    path = os.path.join(_runtime_dir(), "afc-panes", pane_id.lstrip("%"))
    try:
        if now - os.path.getmtime(path) > FRESH_SEC:
            return None
        with open(path, encoding="utf-8", errors="replace") as f:
            line = f.readline(1024)
    except OSError:
        return None
    parts = line.strip().split("|")
    return parse_top(parts[2]) if len(parts) >= 3 else None


def _bin(name):
    return os.path.join(os.path.expanduser("~"), ".local", "bin", name)


def _run(cmd, timeout):
    """(exit code, stdout) of a command; (-1, '') when it could not run or timed out."""
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.SubprocessError):
        return -1, ""
    return r.returncode, r.stdout


def who(pid):
    """('claude', 'others'), ('codex', 'acct1'), ('agy', '') ... from `agents --who`; ('', '') if none."""
    if ("who", pid) in _memo:
        return _memo[("who", pid)]
    _memo[("who", pid)] = _who(pid)
    return _memo[("who", pid)]


def _who(pid):
    rc, out = _run([_bin("agents"), "--who", str(pid)], CALL_TIMEOUT)
    words = out.split() if rc == 0 else []
    if not words:
        return "", ""
    return words[0], (words[1] if len(words) > 1 else "")


def api_top(acct):
    """A Claude account's plan use from claude-usage (its cache: a few minutes old at most), else None."""
    if ("api", acct) not in _memo:
        rc, out = _run([_bin("claude-usage"), "--short", f"claude {acct}"], CALL_TIMEOUT)
        _memo[("api", acct)] = parse_top(out) if rc == 0 else None
    return _memo[("api", acct)]


def claude_accounts():
    """The fleet's Claude account names, in the order of ~/.config/agents/accounts."""
    path = os.environ.get("AGENTS_ACCOUNTS") or os.path.join(os.path.expanduser("~"), ".config", "agents", "accounts")
    names = []
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                parts = line.split()
                if len(parts) >= 2 and not parts[0].startswith("#"):
                    names.append(parts[0])
    except OSError:
        return []
    return names[:20]


def claude_rooms(panes, now, skip):
    """{account: plan use %} for each Claude account but `skip` whose use is known: the higher of
    claude-usage and the fresh status lines of the panes that run on it."""
    names = [n for n in claude_accounts() if n != skip]
    use = {}
    for p in panes[:MAX_PANES]:
        s = status_top(p["pane"], now)
        if s is None:
            continue
        tool, acct = who(p["pid"])
        if tool == "claude" and acct in names:
            use[acct] = max(use.get(acct, 0), s)
    for n in names:
        a = api_top(n)
        if a is not None:
            use[n] = max(use.get(n, 0), a)
    return use


def best_room(rooms, thr):
    """The account with the most room when it is ROOM_MARGIN points below the limit, else ''."""
    ok = sorted((v, n) for n, v in rooms.items() if v < thr - ROOM_MARGIN)
    return ok[0][1] if ok else ""


# ---- the pane ------------------------------------------------------------------------------------
def list_panes():
    out = collab.tmx("list-panes", "-a", "-F", _FMT)
    panes = []
    for line in (out or "").splitlines()[:MAX_PANES]:
        parts = line.split("\t")
        if len(parts) == len(_FIELDS):
            panes.append(dict(zip(_FIELDS, parts)))
    return panes


def capture(pane_id):
    return collab.tmx("capture-pane", "-p", "-e", "-J", "-t", pane_id, "-S", f"-{SCREEN_LINES}") or ""


def _proc_read(pid, name):
    try:
        with open(f"/proc/{pid}/{name}", "rb") as f:
            return f.read(4096).replace(b"\0", b" ").decode("utf-8", "replace").strip()
    except OSError:
        return ""


def bg_shell(pane_pid):
    """True when a Claude under the pane runs a background shell of its own: a restart would kill it.

    The same test as `agents --mark done` (its shells run from ~/.claude/shell-snapshots/). Without
    /proc (a Mac) it says False, and the pane's @bgshell mark is all there is to go on.
    """
    todo, seen = [(str(pane_pid), 0)], 0
    while todo and seen < 60:
        pid, depth = todo.pop(0)
        seen += 1
        kids = collab._children(pid)
        if _proc_read(pid, "comm") == "claude":
            return any("shell-snapshots" in _proc_read(k, "cmdline") for k in kids[:64])
        if depth < 4:
            todo += [(k, depth + 1) for k in kids[:32]]
    return False


def feedback_question(rows):
    """True when Antigravity's feedback question stands where its input box was.

    rows has no blank rows. Only the last rows above the footer count: the same words in an agent's
    answer stand above an input box. With the question open there is no box, so the last prompt on
    the screen is one that was sent, not a draft.
    """
    body = list(rows[-(FEEDBACK_ROWS + 2):])
    for _ in range(2):
        if body and collab.FOOTER_RE.match(body[-1]):
            body.pop()
    return bool(FEEDBACK_RE.search(" ".join(r.strip() for r in body[-FEEDBACK_ROWS:])))


def idle_reason(p, raw, cut_off=False):
    """'' when a restart or a typed prompt loses nothing in this pane, else why not.

    cut_off: the screen shows a limit notice above an open prompt, so the turn is over even when the
    fleet's busy mark says otherwise (a turn that a limit cuts may end without its Stop hook).
    """
    if p.get("c_chat") or p.get("c_member"):
        return "council pane"
    if not cut_off and p.get("busy") == "1":
        return "working"
    if p.get("bgshell"):
        return "background shell running"
    if p.get("state") == "wait":
        return "asking you something"
    if p.get("in_mode") == "1" or p.get("alt") == "1":
        return "copy mode or full screen"
    if collab.asleep_spec(p["pid"]):
        return "asleep"
    plain, nodim = collab.split_dim(raw or "")
    rows = [ln for ln in plain.splitlines() if ln.strip()]
    if any(budget.WORKFLOW_BAR_RE.match(ln) for ln in rows[-6:]):
        return "background workflow running"
    has_prompt, has_modal, _, _ = collab._inspect_prompt_box(plain)
    if has_modal:
        return "dialog open"
    if feedback_question(rows):
        # A pane that is cut off is only read: its work goes to a peer. Nothing can be typed into this one.
        return "" if cut_off else "feedback question open"
    if collab._inspect_prompt_box(nodim)[2]:
        return "unsent draft"
    if not has_prompt:
        return "no open prompt"
    return ""


# ---- state, alerts -------------------------------------------------------------------------------
def _state_path(key):
    safe = re.sub(r"[^A-Za-z0-9_.-]", "_", str(key).lstrip("%"))
    return os.path.join(budget._panes_runtime_dir(), f"handoff-{budget._sock_tag()}-{safe}.json")


def _load(key):
    try:
        with open(_state_path(key), encoding="utf-8") as f:
            data = json.load(f)
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def _save(key, data):
    path = _state_path(key)
    tmp = f"{path}.{os.getpid()}.tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f, sort_keys=True)
    os.replace(tmp, path)


def notify(msg):
    """Tell the user: a tmux message on the fleet's screens and a desktop notification (3 s cap)."""
    collab.tmx("display-message", "-d", "8000", f"ACF handoff: {msg}")
    try:
        subprocess.run(["notify-send", "-a", "ACF", "-t", "30000", "Auto-handoff", msg],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=3)
    except (OSError, subprocess.SubprocessError):
        pass


def _record(p, now, action, **extra):
    data = {"at": now, "action": action, "pid": p["pid"]}
    data.update(extra)
    _save(p["pane"], data)


# ---- actions -------------------------------------------------------------------------------------
def pane_pid(pane_id):
    return (collab.tmx("display-message", "-p", "-t", pane_id, "#{pane_pid}") or "").strip()


def run_switch(acct, p):
    """`agents --switch <acct>`, Alt+G's own path. (True, '') once the pane runs a new process."""
    rc, out = _run([_bin("agents"), "--switch", acct, p["pane"], p["pid"]], SWITCH_TIMEOUT)
    after = pane_pid(p["pane"])
    if rc == 0 and after and after != p["pid"]:
        return True, ""
    return False, (out.strip() or f"agents --switch exit {rc}, pane not restarted")[:160]


def pick_peer(me, panes, now, thr, src_acct):
    """The idle agent of me's project with the most room; None when there is none.

    A Claude peer on the source's own account shares its limit, so it never counts.
    """
    best, best_rank = None, None
    for q in collab.peers_of(me, panes):
        label = collab.agent_tool(q["pid"])
        if label not in AGENT_TOOLS:
            continue
        raw = capture(q["pane"])
        if idle_reason(q, raw) or collab._rate_limit_reason(collab.typed_screen(raw)):
            continue
        use = None
        if label == "Claude":
            tool, acct = who(q["pid"])
            if src_acct and acct == src_acct:
                continue
            use = _max_known(status_top(q["pane"], now), api_top(acct) if tool == "claude" and acct else None)
            if use is not None and use >= thr - ROOM_MARGIN:
                continue
        rank = (use is None, use or 0, q["pane"])
        if best_rank is None or rank < best_rank:
            best, best_rank = q, rank
    return best


def _continue(p, st, now, dry_run):
    """After a move forced by a cut-off: type "continue" once the chat is back on the new account."""
    who_s = f"@{p['agent']}" if p.get("agent") else p["pane"]
    if now > float(st.get("cont_until") or 0):
        if not dry_run:
            st["cont_until"] = 0
            _save(p["pane"], st)
            notify(f"{who_s} moved to Claude {st.get('to')}, but its chat was not back in time: type continue in it")
        return "alert", "continue timed out"
    raw = capture(p["pane"])
    why = idle_reason(p, raw)
    if why:
        return "wait", f"continue waits: {why}"
    tool, acct = who(p["pid"])
    if tool != "claude" or acct != st.get("to"):
        if not dry_run:
            st["cont_until"] = 0
            _save(p["pane"], st)
        return "none", f"pane is not on Claude {st.get('to')} now ({tool} {acct}); continue dropped"
    if dry_run:
        return "would-continue", f"on Claude {acct}"
    st["cont_until"] = 0
    _save(p["pane"], st)
    try:
        collab._type_into(p, NUDGE, draft="", box_lines=1, screen=collab.typed_screen(raw))
    except collab.CollabError as e:
        notify(f"{who_s} moved to Claude {acct}, but typing continue failed ({e}): type it yourself")
        return "failed", str(e)
    notify(f"{who_s} goes on with its cut turn on Claude {acct}")
    return "continue", f"on Claude {acct}"


def _alert(p, now, key, msg, dry_run):
    if dry_run:
        return "would-alert", msg
    _record(p, now, "alert")
    st = _load(key)
    if now - float(st.get("at") or 0) < COOLDOWN_SEC:
        return "cooldown", f"already said: {msg}"
    _save(key, {"at": now})
    notify(msg)
    return "alert", msg


def evaluate(p, panes, now, thr, dry_run=False, deep=False):
    """Look at one pane and act on it. Returns (action, why).

    action: none, skip, cooldown, wait, switch, continue, peer, alert or failed ("would-..." in a dry run).
    deep: also ask claude-usage when the pane's status line has no fresh figure (the turn-end look).
    The 30-second round does not: a pane without a reply for FRESH_SEC gets its look when its next turn ends.
    """
    if not str(p.get("pid", "")).isdigit():
        return "none", "no process"
    st = _load(p["pane"])
    if st.get("cont_until"):
        return _continue(p, st, now, dry_run)
    label = collab.agent_tool(p["pid"])
    if label not in AGENT_TOOLS:
        return "none", "no agent"
    raw = capture(p["pane"])
    hit = collab._rate_limit_reason(collab.typed_screen(raw))
    s = status_top(p["pane"], now) if label == "Claude" else None
    if not hit:
        if label != "Claude":
            return "none", f"{label}: not cut off"
        if s is not None and s < thr:
            return "none", f"{s}% used, limit {thr}%"
        if s is None and not deep:
            return "none", "no fresh status-line figure"
    wait = RECHECK_SEC if st.get("action") == "alert" else COOLDOWN_SEC
    if now - float(st.get("at") or 0) < wait:
        return "cooldown", f"{st.get('action')} {int(now - float(st['at']))}s ago"
    why = idle_reason(p, raw, cut_off=bool(hit))
    if why:
        return "skip", why
    tool, acct, use = "", "", None
    if label == "Claude":
        tool, acct = who(p["pid"])
        use = _max_known(s, api_top(acct) if tool == "claude" and acct else None)
    if not hit and (use is None or use < thr):
        return "none", f"{use}% used, limit {thr}%" if use is not None else "no plan figure"
    who_s = f"@{p['agent']}" if p.get("agent") else p["pane"]
    what = f"cut off ({hit})" if hit else f"Claude {acct} has used {use}% of a plan limit"

    if tool == "claude" and acct:
        rooms = claude_rooms(panes, now, skip=acct)
        to = best_room(rooms, thr)
        if to and bg_shell(p["pid"]):
            return "skip", "background shell running"
        if to:
            if dry_run:
                return "would-switch", f"{what}; to Claude {to} ({rooms[to]}% used)"
            ok, err = run_switch(to, p)
            if not ok:
                _record(p, now, "failed", to=to)
                notify(f"{who_s}: {what}; the move to Claude {to} failed ({err}). Alt+G moves it by hand")
                return "failed", err
            _record(p, now, "switch", **{"from": acct, "to": to, "cont_until": now + CONTINUE_SEC if hit else 0})
            tail = " It goes on with the cut turn once the chat is back." if hit else ""
            notify(f"{who_s}: {what}. Moved to Claude {to} ({rooms[to]}% used), same chat.{tail}")
            return "switch", f"{acct} -> {to}"

    if hit:
        peer = pick_peer(p, panes, now, thr, acct) if p.get("agent") else None
        if peer:
            if dry_run:
                return "would-peer", f"{what}; to @{peer['agent']}"
            try:
                res = collab.handoff(p["pane"], "@" + p["agent"], "@" + peer["agent"], note=NOTE,
                                     deliver=True, one_shot=True)
            except collab.CollabError as e:
                _record(p, now, "failed", to=peer["agent"])
                notify(f"{who_s}: {what}; handing its work to @{peer['agent']} failed ({e})")
                return "failed", str(e)
            _record(p, now, "peer", to=peer["agent"])
            brief = f" Brief: {res.get('brief_path')}" if res.get("brief_path") else ""
            notify(f"{who_s}: {what}. Its work went to @{peer['agent']}.{brief}")
            return "peer", f"to @{peer['agent']}"
        return _alert(p, now, p["pane"] + "-alert",
                      f"{who_s}: {what}. No account and no idle agent of its project has room: "
                      f"Alt+G, or /collab takeover {who_s} in a live pane", dry_run)
    return _alert(p, now, f"acct-{acct}",
                  f"{who_s}: {what}, and no other Claude account has room. Alt+G shows them all", dry_run)


def run(dry_run=False, only=None):
    """Look at every fleet pane (or only one) under a lock no second run waits for.

    Returns [(pane, action, why)], or None when another run holds the lock or the setting is off.
    """
    thr = threshold()
    if not thr:
        return None
    lock_path = os.path.join(budget._panes_runtime_dir(), f"handoff-{budget._sock_tag()}.lock")
    with open(lock_path, "w", encoding="utf-8") as lf:
        try:
            fcntl.flock(lf, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            return None
        _memo.clear()
        panes = list_panes()
        now = time.time()
        results, acted = [], 0
        for p in panes:
            if only and p["pane"] != only:
                continue
            if acted >= MAX_ACTIONS:
                break
            try:
                act, why = evaluate(p, panes, now, thr, dry_run=dry_run, deep=bool(only))
            except (collab.CollabError, OSError, ValueError) as e:
                act, why = "failed", f"{type(e).__name__}: {e}"
            results.append((p, act, why))
            if act in ACTED or act.startswith("would-"):
                acted += 1
        return results
