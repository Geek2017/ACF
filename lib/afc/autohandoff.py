"""autohandoff: move an agent's session on before its plan credits run out (afc-handoff).

Trigger, on a fleet pane whose turn has ended:
  - its Claude account has used `auto-handoff` percent (default 95) of the 5-hour session limit or
    the weekly limit (the pane's own status line, else claude-usage),
  - its Antigravity account has used `auto-handoff` percent (default 95) of its active model group's
    session or weekly quota (llm-usage "agy <acct>"), or
  - the tool's own out-of-credits notice is the latest news above its open prompt (any tool).
Action, the first that fits:
  1. switch  Claude: the pane restarts on the Claude account with the most room, in the same chat
             (`agents --switch`, as Alt+G does). After a real cut-off it then types "continue" once
             the chat is back, so the cut turn goes on.
             Antigravity: the pane passes to the next Antigravity account with room
             (`agents --switch agy:<next> ... handoff[-continue]`, preserving bypass mode). If a
             background task is running and it was cut off, falls back to an idle spare-account Agy
             peer without killing the pane.
  2. ask     Antigravity with no other Agy account that has room: opens a mouse-clickable tmux menu
             (empty hotkeys, so typing elsewhere never triggers it) asking where to pass the work
             (idle peers with room, or switch with handoff to Claude/Codex/Gemini).
  3. peer    cut off (non-Agy tools, or Claude with no spare Claude account): the work goes to an
             idle agent of the same project with room (collab.handoff), never picking a peer on the
             same spent account or an exhausted Claude/Agy account.
  4. alert   no option left (or no attached tmux client for ask): the user is told via tmux message
             and desktop notification.
Antigravity can put its feedback question where its input box was. A pane that is cut off is only read,
so the question does not hold its work back; nothing is typed into a pane that shows it.

Safe and bounded: a restart happens only when nothing would be lost (turn ended, no background shell,
background task, or workflow, no question or dialog open, no unsent draft, not in copy mode, not asleep,
not a council pane). A target account must be ROOM_MARGIN points below the limit, so two accounts never
swap back and forth. Handled cut-offs and asks are fingerprinted so the same dead error never repeats
every COOLDOWN_SEC. MAX_ACTIONS per run, every outside call under a timeout.
"""
import fcntl
import hashlib
import json
import os
import re
import shlex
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
WARM_WAIT_SEC = 90      # max seconds to wait for a cold llm-usage agy cache ("checking") before asking
MAX_ACTIONS = 3         # actions per run
MAX_PANES = 200
SCREEN_LINES = 40
CALL_TIMEOUT = 8
SWITCH_TIMEOUT = 25
NUDGE = "continue"
AGENT_TOOLS = ("Claude", "Codex", "Gemini", "Antigravity", "Copilot", "OpenCode")
ACTED = ("switch", "continue", "peer", "ask", "alert", "failed")
NOTE = "auto-handoff: a plan limit cut the source agent off; go on with its unfinished work"

_FIELDS = ("pane", "agent", "window", "project", "pid", "path", "busy", "bgshell",
           "in_mode", "alt", "state", "c_chat", "c_member")
_FMT = "\t".join(("#{pane_id}", "#{@agent}", "#{window_id}", "#{@project}", "#{pane_pid}",
                  "#{pane_current_path}", "#{@busy}", "#{@bgshell}", "#{pane_in_mode}",
                  "#{alternate_on}", "#{@state}", "#{@council_chat}", "#{@council_member}"))
_USE_TOK_RE = re.compile(r"^[SW](\d{1,3})%!?$")
_AGY_TOK_RE = re.compile(r"^[SW](\d{1,3}(?:\.\d+)?)%!?$")
_AGY_TASK_RE = re.compile(r"\b[1-9]\d*\s+task\(s\)")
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


def parse_agy_used(text, group="G"):
    """'left G:S86.02% W96.43% C:S100.00%' -> max percent USED (0-100) for group ('G'|'C'|'A'), else None."""
    s = (text or "").strip()
    if not s.startswith("left "):
        return None
    grp = (group or "G").upper()
    cur, used = "", []
    for tok in s.split()[1:]:
        if len(tok) >= 2 and tok[0].isalpha() and tok[1] == ":":
            cur = tok[0].upper()
            tok = tok[2:]
        if cur != grp:
            continue
        m = _AGY_TOK_RE.match(tok)
        if not m:
            continue
        left = max(0.0, min(100.0, float(m.group(1))))
        used.append(int(100.0 - left + 0.5))
    return max(used) if used else None


def agy_model_group(pane_pid, raw="", now=None):
    """Quota group ('G' Gemini, 'C' Claude/GPT, 'A' Argon) for an Antigravity pane."""
    model = ""
    if pane_pid:
        path = os.path.join(_runtime_dir(), "afc-panes", f"x{pane_pid}")
        try:
            t_now = time.time() if now is None else now
            if t_now - os.path.getmtime(path) <= FRESH_SEC:
                with open(path, encoding="utf-8", errors="replace") as f:
                    model = f.readline(512).strip().split("|", 1)[0]
        except OSError:
            pass
    if not model and raw:
        plain, _ = collab.split_dim(raw)
        rows = [ln.strip() for ln in plain.splitlines() if ln.strip()]
        model = " ".join(rows[-4:])
    low = model.lower()
    if "argon" in low:
        return "A"
    if "claude" in low or "gpt" in low:
        return "C"
    return "G"


def agy_raw_usage(acct):
    """Raw llm-usage line for an Antigravity account (memoized per run), or ''."""
    if not acct:
        return ""
    key = ("agy_raw", acct)
    if key not in _memo:
        rc, out = _run([_bin("llm-usage"), f"agy {acct}"], CALL_TIMEOUT)
        _memo[key] = (out or "").strip() if rc == 0 else ""
    return _memo[key]


def agy_api_top(acct, group="G"):
    """An Antigravity account's plan use (0-100) for `group` from llm-usage, else None."""
    if not acct:
        return None
    return parse_agy_used(agy_raw_usage(acct), group=group)


def _read_accounts(env_var, filename):
    """Read active account names in file order from ~/.config/agents/<filename> (capped at 20)."""
    path = os.environ.get(env_var) or os.path.join(os.path.expanduser("~"), ".config", "agents", filename)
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


def claude_accounts():
    """The fleet's Claude account names, in the order of ~/.config/agents/accounts."""
    return _read_accounts("AGENTS_ACCOUNTS", "accounts")


def agy_accounts():
    """The fleet's Antigravity account names, in the order of ~/.config/agents/accounts-agy."""
    return _read_accounts("AGENTS_ACCOUNTS_AGY", "accounts-agy")


def codex_accounts():
    """The fleet's Codex account names, in the order of ~/.config/agents/accounts-codex."""
    return _read_accounts("AGENTS_ACCOUNTS_CODEX", "accounts-codex")


def gemini_accounts():
    """The fleet's Gemini account names, in the order of ~/.config/agents/accounts-gemini."""
    return _read_accounts("AGENTS_ACCOUNTS_GEMINI", "accounts-gemini")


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


def agy_rooms_status(skip, group="G"):
    """Return ({account: plan use %}, [warming accounts]) across Antigravity accounts other than `skip`."""
    use, warming = {}, []
    for n in agy_accounts():
        if n == skip:
            continue
        u = agy_api_top(n, group=group)
        if u is not None:
            use[n] = u
        elif _memo.get(("agy_raw", n), "").strip().lower() == "checking":
            warming.append(n)
    return use, warming


def agy_rooms(skip, group="G"):
    """{account: plan use %} for each Antigravity account but `skip` whose group quota is known."""
    return agy_rooms_status(skip, group=group)[0]


def best_room(rooms, thr):
    """The account with the most room when it is ROOM_MARGIN points below the limit, else ''."""
    ok = sorted((v, n) for n, v in rooms.items() if v < thr - ROOM_MARGIN)
    return ok[0][1] if ok else ""


def next_agy_account(cur_acct, rooms, thr):
    """Next Antigravity account with room (< thr - ROOM_MARGIN): lowest use %, tie-broken by cyclic order."""
    accts = agy_accounts()
    if cur_acct in accts:
        idx = accts.index(cur_acct)
        order = accts[idx + 1:] + accts[:idx]
    else:
        order = list(accts)
    pos = {name: i for i, name in enumerate(order)}
    ok = [(v, pos.get(n, 999), n) for n, v in rooms.items() if n != cur_acct and v < thr - ROOM_MARGIN]
    if not ok:
        return ""
    ok.sort()
    return ok[0][2]


def agy_bg_task(raw):
    """True when Antigravity's footer reports active background tasks (e.g. '1 task(s) · /tasks')."""
    if not raw:
        return False
    plain, _ = collab.split_dim(raw)
    rows = [ln.strip() for ln in plain.splitlines() if ln.strip()]
    return any(_AGY_TASK_RE.search(ln) for ln in rows[-4:])


def _episode_fp(raw, hit, acct, grp=""):
    """Short fingerprint of the current cut-off screen or proactive low-quota episode (dedups repeats)."""
    if hit:
        screen = collab.typed_screen(raw or "")
        tail = "\n".join(ln.strip() for ln in screen.splitlines() if ln.strip())[-800:]
        return "hit:" + hashlib.sha256(tail.encode("utf-8", errors="replace")).hexdigest()[:12]
    return f"low:{acct}:{grp}"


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


def run_handoff_switch(spec, p, how="handoff"):
    """`agents --switch <spec> <pane> <pid> <how>` for non-Claude account/tool handoff switches."""
    rc, out = _run([_bin("agents"), "--switch", spec, p["pane"], p["pid"], how], SWITCH_TIMEOUT)
    after = pane_pid(p["pane"])
    if rc == 0 and after and after != p["pid"]:
        return True, ""
    return False, (out.strip() or f"agents --switch {spec} exit {rc}, pane not restarted")[:160]


def _tmux_fmt_escape(s):
    return str(s).replace("#", "##")


def _menu_run_shell(cmd_parts):
    sh = " ".join(shlex.quote(str(x)) for x in cmd_parts) + " >/dev/null 2>&1"
    esc = sh.replace("\\", "\\\\").replace('"', '\\"').replace("$", "\\$").replace("#", "##")
    return f'run-shell -b "{esc}"'


def _active_client():
    """Most recently active attached tmux client name, or '' if headless."""
    out = collab.tmx("list-clients", "-F", "#{client_activity}\t#{client_name}")
    best_ts, best_name = -1, ""
    for line in (out or "").splitlines():
        parts = line.split("\t", 1)
        if len(parts) != 2 or not parts[1].strip():
            continue
        try:
            ts = int(parts[0])
        except ValueError:
            ts = 0
        if ts >= best_ts:
            best_ts, best_name = ts, parts[1].strip()
    return best_name


def eligible_peers(me, panes, now, thr, src_acct, src_tool="", tool_filter=None):
    """Idle peers of me's project with room, ranked by lowest known use %.

    Never picks a peer on the same spent account (Claude or Antigravity) or a peer whose Claude
    or Antigravity group quota is already >= thr - ROOM_MARGIN.
    Returns [(rank, peer_dict, label, acct, use)].
    """
    out = []
    for q in collab.peers_of(me, panes):
        label = collab.agent_tool(q["pid"])
        if label not in AGENT_TOOLS:
            continue
        if tool_filter and label != tool_filter:
            continue
        raw = capture(q["pane"])
        if idle_reason(q, raw) or collab._rate_limit_reason(collab.typed_screen(raw)):
            continue
        use, acct = None, ""
        if label == "Claude":
            tool, acct = who(q["pid"])
            if src_acct and acct == src_acct and (not src_tool or src_tool == "claude"):
                continue
            use = _max_known(status_top(q["pane"], now), api_top(acct) if tool == "claude" and acct else None)
            if use is not None and use >= thr - ROOM_MARGIN:
                continue
        elif label == "Antigravity":
            tool, acct = who(q["pid"])
            if src_acct and acct == src_acct and (not src_tool or src_tool == "agy"):
                continue
            if tool == "agy" and acct:
                grp = agy_model_group(q["pid"], raw, now=now)
                use = agy_api_top(acct, group=grp)
                if use is not None and use >= thr - ROOM_MARGIN:
                    continue
        rank = (use is None, use or 0, q["pane"])
        out.append((rank, q, label, acct, use))
    out.sort(key=lambda item: item[0])
    return out


def pick_peer(me, panes, now, thr, src_acct, src_tool="", tool_filter=None):
    """The idle agent of me's project with the most room; None when there is none."""
    peers = eligible_peers(me, panes, now, thr, src_acct, src_tool=src_tool, tool_filter=tool_filter)
    return peers[0][1] if peers else None


def build_ask_menu_args(client, p, panes, now, thr, what, acct, grp, hit=False):
    """Build tmux display-menu -M argv asking the user where to pass an exhausted Antigravity pane.

    Every entry uses an empty hotkey ('') so typing in another pane cannot trigger an unintended choice.
    """
    who_s = f"@{p['agent']}" if p.get("agent") else p["pane"]
    status_s = "cut off" if hit else "low quota"
    title = _tmux_fmt_escape(f"{who_s} (agy/{acct or '?'} {status_s}) — pass work where?")
    args = ["display-menu", "-M", "-c", client, "-x", "C", "-y", "C", "-T", f"#[align=centre] {title} "]
    how = "handoff-continue" if hit else "handoff"
    added = 0

    if p.get("agent"):
        peers = eligible_peers(p, panes, now, thr, acct, src_tool="agy")
        for _, q, label, qacct, quse in peers[:5]:
            meta = f"{label}/{qacct}" if qacct else label
            if quse is not None:
                meta += f" {quse}% used"
            lbl = _tmux_fmt_escape(f"Peer: @{q['agent']} ({meta})")
            cmd = _menu_run_shell([_bin("afc-handoff"), "send", p["pane"], q["pane"]])
            args += [lbl, "", cmd]
            added += 1

    c_rooms = claude_rooms(panes, now, skip="")
    c_opts = sorted((u, n) for n, u in c_rooms.items() if u < thr - ROOM_MARGIN)
    if added and (c_opts or codex_accounts() or gemini_accounts()):
        args += [""]

    for u, ca in c_opts[:4]:
        lbl = _tmux_fmt_escape(f"Switch pane -> Claude {ca} ({u}% used, handoff)")
        cmd = _menu_run_shell([_bin("agents"), "--switch", ca, p["pane"], p["pid"], how])
        args += [lbl, "", cmd]
        added += 1

    for xa in codex_accounts()[:3]:
        lbl = _tmux_fmt_escape(f"Switch pane -> Codex {xa} (handoff)")
        cmd = _menu_run_shell([_bin("agents"), "--switch", f"codex:{xa}", p["pane"], p["pid"], how])
        args += [lbl, "", cmd]
        added += 1

    for ga in gemini_accounts()[:3]:
        lbl = _tmux_fmt_escape(f"Switch pane -> Gemini {ga} (handoff)")
        cmd = _menu_run_shell([_bin("agents"), "--switch", f"gemini:{ga}", p["pane"], p["pid"], how])
        args += [lbl, "", cmd]
        added += 1

    if added == 0:
        args += ["(no peer or alternate account with room)", "", ""]
    args += ["", "Leave it here (dismiss)", "", ""]
    return args, added


def ask_where(p, panes, now, thr, what, acct, grp, hit, fp, dry_run):
    """Ask the user where to pass an Antigravity pane when no other Agy account has room."""
    who_s = f"@{p['agent']}" if p.get("agent") else p["pane"]
    client = _active_client()
    menu_args, n_opts = build_ask_menu_args(client or "client", p, panes, now, thr, what, acct, grp, hit=hit)
    msg = (f"{who_s}: {what}, and no other Antigravity account has room. "
           f"Pick where to pass it ({n_opts} option(s)), or use Alt+G")
    if dry_run:
        return "would-ask", f"{what}; no spare agy account ({n_opts} option(s))"
    _record(p, now, "ask", fp=fp, acct=acct)
    if client:
        collab.tmx(*menu_args)
    notify(msg)
    return "ask", f"no spare agy account ({n_opts} option(s))"


def transfer_pane(src_pane, dst_pane):
    """Hand off work from src_pane to dst_pane (invoked by `afc-handoff send` from the ask menu)."""
    panes = list_panes()
    src = next((x for x in panes if x["pane"] == src_pane), None)
    dst = next((x for x in panes if x["pane"] == dst_pane), None)
    if not src or not src.get("agent"):
        msg = f"source pane {src_pane} is gone or unnamed"
        notify(msg)
        return False, msg
    if not dst or not dst.get("agent"):
        msg = f"target pane {dst_pane} is gone or unnamed"
        notify(msg)
        return False, msg
    try:
        res = collab.handoff(src["pane"], "@" + src["agent"], "@" + dst["agent"],
                             note=NOTE, deliver=True, one_shot=True)
    except collab.CollabError as e:
        msg = f"handing @{src['agent']} to @{dst['agent']} failed ({e})"
        notify(msg)
        return False, str(e)
    brief = f" Brief: {res.get('brief_path')}" if res.get("brief_path") else ""
    msg = f"@{src['agent']} work passed to @{dst['agent']}.{brief}"
    notify(msg)
    return True, msg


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
    tool, acct, use, grp = "", "", None, ""
    if label == "Antigravity":
        tool, acct = who(p["pid"])
        grp = agy_model_group(p["pid"], raw, now=now)
        if not hit and tool == "agy" and acct:
            use = agy_api_top(acct, group=grp)
            if use is None or use < thr:
                return "none", f"agy {acct}: {use}% used, limit {thr}%" if use is not None else f"agy {acct}: no quota figure"
        elif not hit:
            return "none", "Antigravity: not cut off"
    elif not hit:
        if label != "Claude":
            return "none", f"{label}: not cut off"
        if s is not None and s < thr:
            return "none", f"{s}% used, limit {thr}%"
        if s is None and not deep:
            return "none", "no fresh status-line figure"

    fp = _episode_fp(raw, hit, acct, grp)
    if st.get("action") in ("peer", "ask") and st.get("pid") == p["pid"] and st.get("fp") == fp:
        return "cooldown", f"already handled ({st.get('action')})"
    wait = RECHECK_SEC if st.get("action") == "alert" else COOLDOWN_SEC
    proactive_ask_only = bool(hit) and st.get("action") == "ask" and str(st.get("fp") or "").startswith("low:")
    if not proactive_ask_only and now - float(st.get("at") or 0) < wait:
        return "cooldown", f"{st.get('action')} {int(now - float(st['at']))}s ago"
    why = idle_reason(p, raw, cut_off=bool(hit))
    if why:
        return "skip", why
    if label == "Claude":
        tool, acct = who(p["pid"])
        use = _max_known(s, api_top(acct) if tool == "claude" and acct else None)
        if not hit and (use is None or use < thr):
            return "none", f"{use}% used, limit {thr}%" if use is not None else "no plan figure"
    who_s = f"@{p['agent']}" if p.get("agent") else p["pane"]
    if hit:
        what = f"cut off ({hit})"
    elif label == "Antigravity":
        what = f"Antigravity {acct} ({grp}) has used {use}% of a plan limit"
    else:
        what = f"Claude {acct} has used {use}% of a plan limit"

    if label == "Antigravity":
        rooms, warming = agy_rooms_status(skip=acct, group=grp)
        to = next_agy_account(acct, rooms, thr)
        if not to and warming:
            ws = float(st.get("warm_since") or 0) if st.get("fp") == fp and st.get("pid") == p["pid"] else 0.0
            if not ws or (now - ws) < WARM_WAIT_SEC:
                if not dry_run and not ws:
                    _save(p["pane"], {"at": 0, "action": "warm", "pid": p["pid"], "fp": fp, "warm_since": now})
                return "wait", f"agy quota warming ({','.join(warming)})"
        if to:
            if agy_bg_task(raw):
                if not hit:
                    return "skip", "background task running"
                peer = pick_peer(p, panes, now, thr, acct, src_tool="agy", tool_filter="Antigravity") if p.get("agent") else None
                if peer:
                    if dry_run:
                        return "would-peer", f"{what}; bg task active, to @{peer['agent']}"
                    try:
                        res = collab.handoff(p["pane"], "@" + p["agent"], "@" + peer["agent"], note=NOTE,
                                             deliver=True, one_shot=True)
                    except collab.CollabError as e:
                        _record(p, now, "failed", to=peer["agent"], fp=fp)
                        notify(f"{who_s}: {what}; handing its work to @{peer['agent']} failed ({e})")
                        return "failed", str(e)
                    _record(p, now, "peer", to=peer["agent"], fp=fp)
                    brief = f" Brief: {res.get('brief_path')}" if res.get("brief_path") else ""
                    notify(f"{who_s}: {what} (bg task kept live). Work went to @{peer['agent']}.{brief}")
                    return "peer", f"to @{peer['agent']}"
                return ask_where(p, panes, now, thr, what, acct, grp, bool(hit), fp, dry_run)
            how = "handoff-continue" if hit else "handoff"
            if dry_run:
                return "would-switch", f"{what}; to agy {to} ({rooms[to]}% used, {how})"
            ok, err = run_handoff_switch(f"agy:{to}", p, how=how)
            if not ok:
                _record(p, now, "failed", to=f"agy:{to}", fp=fp)
                notify(f"{who_s}: {what}; passing to agy {to} failed ({err}). Alt+G moves it by hand")
                return "failed", err
            _record(p, now, "switch", **{"from": acct, "to": f"agy:{to}", "fp": fp})
            tail = " Continuing its cut turn." if hit else " Ready on its handoff brief."
            notify(f"{who_s}: {what}. Passed to Antigravity {to} ({rooms[to]}% used).{tail}")
            return "switch", f"agy:{acct} -> agy:{to}"
        return ask_where(p, panes, now, thr, what, acct, grp, bool(hit), fp, dry_run)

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
        peer = pick_peer(p, panes, now, thr, acct, src_tool=tool) if p.get("agent") else None
        if peer:
            if dry_run:
                return "would-peer", f"{what}; to @{peer['agent']}"
            try:
                res = collab.handoff(p["pane"], "@" + p["agent"], "@" + peer["agent"], note=NOTE,
                                     deliver=True, one_shot=True)
            except collab.CollabError as e:
                _record(p, now, "failed", to=peer["agent"], fp=fp)
                notify(f"{who_s}: {what}; handing its work to @{peer['agent']} failed ({e})")
                return "failed", str(e)
            _record(p, now, "peer", to=peer["agent"], fp=fp)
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
