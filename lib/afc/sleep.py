"""sleep: put idle fleet agents to sleep and wake them on their own chat.

A sleeping pane keeps its split, its @name and its chat. The agent's process is gone, so its
memory is free. `agents --pane asleep ...` runs in the pane instead: it waits for Enter, then
starts the same tool, account, chat and mode again (`agents --pane restore`).

  sleep_pane  refuses a pane that works, waits on you, has unsent text, runs background agents,
              is a council pane, or whose chat ID is not exact; else respawns it as the sleeper
  wake_pane   presses Enter in a pane that is verifiably asleep (collab.asleep_spec)
  tick        auto-sleep: a pane whose state and screen stay unchanged for `auto-sleep` hours
              (settings; default 4, off or 0 = never) goes to sleep. A tab on screen is left alone.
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

SLEEP_TOOLS = ("claude",)       # the tools whose chat ID the fleet knows exactly
TOOL_LABEL = "Claude"           # collab.agent_tool's name for them
MODES = ("plan", "bypass", "-")
DEFAULT_HOURS = 4.0
MAX_HOURS = 720.0
SPEC_TIMEOUT = 15
MAX_PANES = 500
SCREEN_LINES = 35

_FIELDS = ("pane", "agent", "window", "pid", "busy", "in_mode", "state", "since",
           "c_chat", "c_member", "asleep")
_FMT = "\t".join((
    "#{pane_id}", "#{@agent}", "#{window_id}", "#{pane_pid}", "#{@busy}", "#{pane_in_mode}",
    "#{@state}", "#{@since}", "#{@council_chat}", "#{@council_member}", "#{@asleep}",
))
class SleepError(Exception):
    """A refusal or failure with a message meant for the user."""


# ---- panes ----------------------------------------------------------------------------------------
def list_sleep_panes():
    """Pane dicts for every tmux pane, with the flags the sleep checks need."""
    out = collab.tmx("list-panes", "-a", "-F", _FMT)
    if out is None:
        return []
    panes = []
    for line in out.splitlines()[:MAX_PANES]:
        parts = line.split("\t")
        if len(parts) == len(_FIELDS):
            panes.append(dict(zip(_FIELDS, parts)))
    return panes


def _who(pane):
    return f"@{pane['agent']}" if pane.get("agent") else pane["pane"]


def resolve(spec, panes):
    """The pane a target names (%id or @name); SleepError when there is none."""
    if spec.startswith("%"):
        hit = next((p for p in panes if p["pane"] == spec), None)
        if not hit:
            raise SleepError(f"no pane {spec}")
        return hit
    try:
        name = collab.check_name(spec)
    except collab.CollabError as e:
        raise SleepError(str(e))
    hit = next((p for p in panes if p.get("agent") == name), None)
    if not hit:
        raise SleepError(f"no agent @{name}")
    return hit


def shown_windows():
    """The tabs that a fleet window shows right now."""
    out = collab.tmx("list-clients", "-F", "#{window_id}")
    return set((out or "").split())


# ---- the screen -----------------------------------------------------------------------------------
def _capture(pane_id):
    """The bottom of a pane's screen, colour and attribute changes included."""
    out = collab.tmx("capture-pane", "-p", "-e", "-J", "-t", pane_id, "-S", f"-{SCREEN_LINES}")
    return out or ""


# The dim-text reading is collab's, so that collab, resume and sleep agree on what was typed.
split_dim = collab.split_dim
_dim_after = collab._dim_after


def blocker(pane, raw_screen, force=False):
    """Why this pane must not go to sleep now; '' when it may."""
    if pane.get("c_chat") or pane.get("c_member"):
        return "is a council pane"
    if pane.get("busy") == "1":
        return "is working"
    if pane.get("state") == "wait":
        return "is waiting for your answer"
    if pane.get("in_mode") == "1":
        return "is in copy mode"
    plain, nodim = split_dim(raw_screen)
    has_prompt, has_modal, draft, _ = collab._inspect_prompt_box(plain)
    if has_modal:
        return "shows a permission or confirmation prompt"
    if collab.WAITING_BG_RE.search(plain):
        return "waits for background agents"
    if draft and collab._inspect_prompt_box(nodim)[2]:
        return "has unsent text in its input box"
    if not has_prompt and not force:
        return "shows no open prompt box (pass --force if it is idle)"
    return ""


# ---- what the pane restarts as --------------------------------------------------------------------
def _agents_bin():
    return os.path.join(afc_state.HOME, ".local", "bin", "agents")


def read_spec(pane_id):
    """(tool, account, chat, mode, folder) from `agents --spec`; None when no agent runs there."""
    try:
        r = subprocess.run([_agents_bin(), "--spec", pane_id], capture_output=True, text=True,
                           timeout=SPEC_TIMEOUT)
    except (OSError, subprocess.SubprocessError):
        return None
    parts = r.stdout.rstrip("\n").split("\t")
    if r.returncode != 0 or len(parts) != 5:
        return None
    return tuple(parts)


def spec_problem(tool, acct, chat, mode, cwd):
    """Why a pane with this spec could not wake as it is; '' when it could."""
    if tool not in SLEEP_TOOLS:
        return f"runs {tool}: only {', '.join(SLEEP_TOOLS)} panes can sleep (their chat ID is exact)"
    if chat in ("last", "-") or not collab.CHAT_ID_SAFE_RE.match(chat):
        return "has no exact chat ID yet, so it could not wake on the same chat"
    if not collab.CHAT_ID_SAFE_RE.match(acct) or mode not in MODES:
        return f"has an account or mode the fleet cannot restart ({acct!r}, {mode!r})"
    if not os.path.isdir(cwd):
        return f"works in a folder that is gone ({cwd})"
    return ""


# ---- sleep and wake -------------------------------------------------------------------------------
def _respawn_asleep(pane, spec):
    """Replace the pane's agent with the sleeper, unless the agent began to work meanwhile."""
    pane_id, who = pane["pane"], _who(pane)
    tool, acct, chat, mode, cwd = spec
    out = collab.tmx("display-message", "-p", "-t", pane_id, "#{pane_pid}\t#{@busy}\t#{@state}")
    cur = (out or "").rstrip("\n").split("\t")
    if len(cur) != 3 or cur[0] != pane.get("pid") or cur[1] == "1" or cur[2] == "wait":
        raise SleepError(f"{who} began to work meanwhile; left alone")
    cmd = " ".join(shlex.quote(x) for x in (_agents_bin(), "--pane", "asleep", "0", tool, acct, chat, mode))
    if collab.tmx("set-option", "-p", "-t", pane_id, "@busy", "0") is None:
        raise SleepError(f"could not prepare {who}")
    if collab.tmx("respawn-pane", "-k", "-t", pane_id, "-c", cwd, cmd) is None:
        raise SleepError(f"could not put {who} to sleep")


def sleep_pane(pane, force=False, dry_run=False):
    """Put one pane to sleep. Returns what was done; SleepError when the pane is refused."""
    pane_id, who = pane["pane"], _who(pane)
    if collab.asleep_spec(pane.get("pid", "")):
        raise SleepError(f"{who} is already asleep")
    if collab.agent_tool(pane.get("pid", "")) == "agent":
        raise SleepError(f"{who} runs no agent")
    why = blocker(pane, _capture(pane_id), force=force)
    if why:
        raise SleepError(f"{who} {why}")
    spec = read_spec(pane_id)
    if spec is None:
        raise SleepError(f"{who}: the fleet could not read its agent, or its folder is gone")
    why = spec_problem(*spec)
    if why:
        raise SleepError(f"{who} {why}")
    what = f"{spec[0]}, chat {spec[2][:12]}"
    if dry_run:
        return f"would put {who} to sleep ({what})"
    _respawn_asleep(pane, spec)
    return f"{who} is asleep ({what}). Enter in its split wakes it, or: agents --wake {who}"


def sleep_all(dry_run=False):
    """Put every Claude pane that may sleep now to sleep. One line per Claude pane."""
    lines = []
    for pane in list_sleep_panes():
        if collab.agent_tool(pane.get("pid", "")) != TOOL_LABEL:
            continue
        try:
            lines.append(sleep_pane(pane, dry_run=dry_run))
        except SleepError as e:
            lines.append(f"left alone: {e}")
    return lines


def wake_pane(pane, dry_run=False):
    """Wake one sleeping pane on its own chat. SleepError when it is not asleep."""
    pane_id, who = pane["pane"], _who(pane)
    if not collab.asleep_spec(pane.get("pid", "")):
        raise SleepError(f"{who} is not asleep")
    if dry_run:
        return f"would wake {who}"
    if pane.get("in_mode") == "1":      # in copy mode Enter would go to the scrollback, not the sleeper
        collab.tmx("send-keys", "-t", pane_id, "-X", "cancel")
    if collab.tmx("send-keys", "-t", pane_id, "Enter") is None:
        raise SleepError(f"could not wake {who}")
    return f"{who} is waking on its own chat"


# ---- auto-sleep -----------------------------------------------------------------------------------
def idle_seconds():
    """The auto-sleep wait from the settings, in seconds; None when auto-sleep is off."""
    raw = afc_state.setting("auto-sleep", str(DEFAULT_HOURS))
    if raw.lower() == "off":
        return None
    try:
        hours = float(raw)
    except ValueError:
        hours = DEFAULT_HOURS
    if not 0 <= hours <= MAX_HOURS:     # also catches NaN
        hours = DEFAULT_HOURS
    return hours * 3600 if hours > 0 else None


def _sock_tag():
    raw = os.environ.get("AGENTS_SOCK") or os.path.basename((os.environ.get("TMUX") or "").split(",")[0]) or "agents"
    return re.sub(r"[^A-Za-z0-9_.-]", "_", raw)


def _runtime_file(suffix):
    base = os.environ.get("XDG_RUNTIME_DIR") or os.environ.get("TMPDIR") or "/tmp"
    d = os.path.join(base, "afc-panes")
    os.makedirs(d, exist_ok=True)
    return os.path.join(d, f"sleep-{_sock_tag()}.{suffix}")


def _load_timers():
    try:
        with open(_runtime_file("json"), "r", encoding="utf-8") as f:
            data = json.load(f)
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def _save_timers(timers):
    path = _runtime_file("json")
    tmp = f"{path}.{os.getpid()}.tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(timers, f, sort_keys=True)
    os.replace(tmp, path)


def idle_sig(pane, raw_screen):
    """What must stay the same for a pane to count as at rest: its turn marks and its screen."""
    text = "\x1f".join((pane.get("since", ""), pane.get("state", ""), pane.get("busy", ""), raw_screen))
    return hashlib.sha1(text.encode("utf-8", "replace")).hexdigest()[:16]


def rest_start(pane, raw_screen, prev, shown, now):
    """(start, sig): when this pane's unbroken rest began.

    The rest starts again at `now` when the pane works or is otherwise blocked, when its tab is on
    screen, or when its process, turn marks or screen changed since the last look (`prev`).
    """
    sig = idle_sig(pane, raw_screen)
    prev = prev if isinstance(prev, dict) else {}
    moved = prev.get("pid") != pane.get("pid") or prev.get("sig") != sig
    if moved or pane.get("window") in shown or blocker(pane, raw_screen):
        return now, sig
    try:
        return min(float(prev.get("first_seen")), now), sig
    except (TypeError, ValueError):
        return now, sig


def tick(dry_run=False, now=None):
    """One auto-sleep look at every Claude pane. Returns [(pane id, slept | would-sleep | refused: why)]."""
    wait = idle_seconds()
    if wait is None:
        return []
    now = time.time() if now is None else float(now)
    results = []
    with open(_runtime_file("lock"), "w", encoding="utf-8") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return []
        timers, shown, kept = _load_timers(), shown_windows(), {}
        for pane in list_sleep_panes():
            if collab.agent_tool(pane.get("pid", "")) != TOOL_LABEL:
                continue                # a terminal, a sleeper, or a tool that cannot sleep
            pane_id = pane["pane"]
            start, sig = rest_start(pane, _capture(pane_id), timers.get(pane_id), shown, now)
            kept[pane_id] = {"pid": pane.get("pid", ""), "sig": sig, "first_seen": start}
            if now - start < wait:
                continue
            if dry_run:
                results.append((pane_id, "would-sleep"))
                continue
            try:
                sleep_pane(pane)
                del kept[pane_id]
                results.append((pane_id, "slept"))
            except SleepError as e:
                kept[pane_id]["first_seen"] = now       # a full wait before the next try
                results.append((pane_id, f"refused: {e}"))
        if not dry_run:
            _save_timers(kept)
    return results


def status_rows(now=None):
    """Sleeping panes, and Claude panes at rest with how long they have been so."""
    now = time.time() if now is None else float(now)
    timers, rows = _load_timers(), []
    for pane in list_sleep_panes():
        spec = collab.asleep_spec(pane.get("pid", ""))
        if spec:
            rows.append({"pane": pane["pane"], "who": _who(pane), "asleep": True, "tool": spec[0],
                         "chat": spec[2], "since": pane.get("asleep", "")})
        elif pane["pane"] in timers:
            try:
                rest = max(0.0, now - float(timers[pane["pane"]].get("first_seen")))
            except (AttributeError, TypeError, ValueError):
                continue
            rows.append({"pane": pane["pane"], "who": _who(pane), "asleep": False, "rest": rest})
    return rows
