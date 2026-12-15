"""tickets: durable SQLite ticket state machine for Agentic CLI Fleet (Slice 1a).

Stores tickets, project config (on/off toggle, Lead assignment + handoff, fail-closed gate
command), and append-only audit events in a durable ext4 SQLite DB (WAL + BEGIN IMMEDIATE)
shared across all CLI providers and Antigravity multi-home panes.
"""
import fnmatch
import hashlib
import json
import os
import pwd
import re
import shutil
import signal
import sqlite3
import subprocess
import time

SCHEMA_VERSION = 7

VALID_SIZES = ("trivial", "normal", "risky")
VALID_LANES = ("ui", "auto")
VALID_SEVERITIES = ("critical", "high", "medium", "low")   # most severe first; '' on a ticket means unset
SEVERITY_ALIASES = {"p0": "critical", "p1": "high", "p2": "medium", "p3": "low"}
SEVERITY_UNSET_ALIASES = frozenset(("unset", "none", "-"))
VALID_STATUSES = ("ready", "doing", "qa", "passed", "wait_user", "blocked", "done", "cancelled")
STATUS_ALIASES = {
    "open": "ready",
    "todo": "ready",
    "unblock": "ready",
    "in_progress": "doing",
    "in-progress": "doing",
    "inprog": "doing",
    "progress": "doing",
    "for_qa": "qa",
    "for-qa": "qa",
    "review": "qa",
    "wait": "wait_user",
    "wait-user": "wait_user",
    "waiting": "wait_user",
    "block": "blocked",
    "hold": "blocked",
    "complete": "done",
    "completed": "done",
    "cancel": "cancelled",
    "canceled": "cancelled",
}


def _normalize_status(status):
    s = (status or "").strip().lower()
    s = STATUS_ALIASES.get(s, s)
    if s not in VALID_STATUSES:
        raise TicketError(f"invalid status '{status}' (valid: {', '.join(VALID_STATUSES)})")
    return s
VALID_ROLES = ("lead", "swe", "qa", "user")
VALID_PANE_ROLES = ("lead", "swe", "qa")
VALID_SPAWN_TOOLS = ("claude", "codex", "agy", "gemini", "copilot", "opencode", "devin")
DEFAULT_ROLE_MODELS = {"lead": "agy:neon", "swe": "claude:opus", "qa": "claude:opus"}
DEFAULT_ROLE_EFFORTS = {"lead": "xhigh", "swe": "high", "qa": "high"}
VALID_EFFORTS = ("default", "low", "medium", "high", "xhigh", "max")
ROLE_MODEL_FIELDS = {"lead": "lead-model", "swe": "swe-model", "qa": "qa-model"}
ROLE_EFFORT_FIELDS = {"lead": "lead-effort", "swe": "swe-effort", "qa": "qa-effort"}
_MODEL_ID_RE = re.compile(r"^[A-Za-z0-9._:/-]+$")
_SPAWN_SUFFIXES = ("-bypass", "-plan")
_AGY_EFFORT_SUFFIX_RE = re.compile(r"-(minimal|low|medium|high|xhigh|max)$")
_AGY_NO_XHIGH_RE = re.compile(r"(?:^|-)(?:carbon|opus|sonnet)-", re.I)

# Claude Code supports native server-side rolling aliases (`--model opus` always selects Anthropic's latest Opus).
_CLAUDE_ROLLING_ALIASES = frozenset(("opus", "sonnet", "fable", "haiku"))

# Canonical provider:family specs (plus legacy bare/versioned aliases) -> (agents --pane <what>, family_key, canonical_spec, fallback_model)
# Non-pinned families ALWAYS resolve dynamically to the latest version from live provider catalogs (or rolling CLI alias).
ROLE_MODEL_FAMILIES = {
    # Antigravity (agy) — live from `agy models` / ~/.cache/afc-council/models.json["agy"]
    "agy:neon": ("agy-bypass", "agy", "neon", "agy:neon", "gemini-4-neon-high"),
    "agy:carbon": ("agy-bypass", "agy", "carbon", "agy:carbon", "gemini-4-carbon-high"),
    "agy:hydrogen": ("agy-bypass", "agy", "hydrogen", "agy:hydrogen", "gemini-4-hydrogen-high"),
    "agy:opus": ("agy-bypass", "agy", "opus", "agy:opus", "claude-opus-5-5-high"),
    "agy:sonnet": ("agy-bypass", "agy", "sonnet", "agy:sonnet", "claude-sonnet-5-5-high"),
    # Claude Code (claude) — rolling CLI alias (`opus`/`sonnet`/`fable`/`haiku`) + live latest ID from ~/.claude.json
    "claude:opus": ("bypass", "claude", "opus", "claude:opus", "claude-opus-5-5"),
    "claude:sonnet": ("bypass", "claude", "sonnet", "claude:sonnet", "claude-sonnet-5-5"),
    "claude:fable": ("bypass", "claude", "fable", "claude:fable", "claude-fable-5-2"),
    "claude:haiku": ("bypass", "claude", "haiku", "claude:haiku", "claude-haiku-5-5"),
    # Codex (codex) — live from ~/.codex/models_cache.json
    "codex:sol": ("codex-bypass", "codex", "sol", "codex:sol", "gpt-6.2-sol"),
    "codex:astra": ("codex-bypass", "codex", "astra", "codex:astra", "gpt-6.2-astra"),
    "codex:terra": ("codex-bypass", "codex", "terra", "codex:terra", "gpt-6.1-terra"),
    "codex:luna": ("codex-bypass", "codex", "luna", "codex:luna", "gpt-6-luna"),
    # Gemini CLI (gemini) — live from gemini bundle / ~/.cache/afc-council/models.json["gemini"]
    "gemini:neon": ("gemini-bypass", "gemini", "neon", "gemini:neon", "gemini-4-neon"),
    "gemini:carbon": ("gemini-bypass", "gemini", "carbon", "gemini:carbon", "gemini-4-carbon"),
    "gemini:argon": ("gemini-bypass", "gemini", "argon", "gemini:argon", "gemini-4-argon"),
    "gemini:hydrogen": ("gemini-bypass", "gemini", "hydrogen", "gemini:hydrogen", "gemini-4-hydrogen"),
    "gemini:flash": ("gemini-bypass", "gemini", "flash", "gemini:flash", "gemini-3.8-flash"),
    "gemini:pro": ("gemini-bypass", "gemini", "pro", "gemini:pro", "gemini-3.1-pro"),
    # GitHub Copilot (copilot / gh) — live from `copilot help config` + ~/.copilot/config.json
    "copilot:opus": ("copilot-bypass", "copilot", "opus", "copilot:opus", "claude-opus-5.5"),
    "copilot:sonnet": ("copilot-bypass", "copilot", "sonnet", "copilot:sonnet", "claude-sonnet-5.5"),
    "copilot:fable": ("copilot-bypass", "copilot", "fable", "copilot:fable", "claude-fable-5.2"),
    "copilot:haiku": ("copilot-bypass", "copilot", "haiku", "copilot:haiku", "claude-haiku-5.5"),
    "copilot:astra": ("copilot-bypass", "copilot", "astra", "copilot:astra", "gpt-6.2-astra"),
    "copilot:sol": ("copilot-bypass", "copilot", "sol", "copilot:sol", "gpt-6.2-sol"),
    "copilot:neon": ("copilot-bypass", "copilot", "neon", "copilot:neon", "gemini-4-neon"),
    "copilot:carbon": ("copilot-bypass", "copilot", "carbon", "copilot:carbon", "gemini-4-carbon"),
    "copilot:grok": ("copilot-bypass", "copilot", "grok", "copilot:grok", "grok-4.7"),
    # OpenCode & Devin
    "opencode:default": ("opencode-bypass", "opencode", "default", "opencode:default", ""),
    "devin:default": ("devin-bypass", "devin", "default", "devin:default", ""),
}

# Short/legacy/provider-shorthand aliases -> canonical family key in ROLE_MODEL_FAMILIES
ROLE_MODEL_SHORTCUTS = {
    "neon": "agy:neon",
    "neon-xhigh": "agy:neon",
    "carbon": "agy:carbon",
    "carbon-med": "agy:carbon",
    "hydrogen": "agy:hydrogen",
    "agy-opus": "agy:opus",
    "agy-sonnet": "agy:sonnet",
    "opus": "claude:opus",
    "sonnet": "claude:sonnet",
    "fable": "claude:fable",
    "haiku": "claude:haiku",
    "sol": "codex:sol",
    "astra": "codex:astra",
    "terra": "codex:terra",
    "luna": "codex:luna",
    "codex:6.2-sol": "codex:sol",
    "codex:6.2-astra": "codex:astra",
    "codex:6-astra": "codex:astra",
    "argon": "gemini:argon",
    "flash": "gemini:flash",
    "gh:opus": "copilot:opus",
    "gh:sonnet": "copilot:sonnet",
    "gh:fable": "copilot:fable",
    "gh:haiku": "copilot:haiku",
    "gh:astra": "copilot:astra",
    "gh:sol": "copilot:sol",
    "gh:neon": "copilot:neon",
    "gh:carbon": "copilot:carbon",
    "gh:grok": "copilot:grok",
    "github:opus": "copilot:opus",
    "github:sonnet": "copilot:sonnet",
    "github:astra": "copilot:astra",
    "github:neon": "copilot:neon",
}

# Explicit pinned legacy specs that bypass latest-family resolution when named verbatim
ROLE_MODEL_PINNED = {
    "claude:opus-4.8": ("bypass", "claude-opus-4-8", "claude:opus-4.8"),
    "opus-4.8": ("bypass", "claude-opus-4-8", "claude:opus-4.8"),
    "claude-opus-4-8": ("bypass", "claude-opus-4-8", "claude:opus-4.8"),
    "gpt-6.2-sol": ("codex-bypass", "gpt-6.2-sol", "codex:gpt-6.2-sol"),
    "gpt-6.2-astra": ("codex-bypass", "gpt-6.2-astra", "codex:gpt-6.2-astra"),
    "gpt-6-astra": ("codex-bypass", "gpt-6-astra", "codex:gpt-6-astra"),
}

# Back-compat export: maps every canonical spec + shortcut to its fallback tuple
ROLE_MODEL_ALIASES = {
    k: (pw, fb, canon)
    for k, (pw, _prov, _fam, canon, fb) in ROLE_MODEL_FAMILIES.items()
}
for _alias, _target in ROLE_MODEL_SHORTCUTS.items():
    ROLE_MODEL_ALIASES[_alias] = ROLE_MODEL_ALIASES[_target]
ROLE_MODEL_ALIASES.update(ROLE_MODEL_PINNED)

ACTIVE_UI_STATUSES = ("doing", "qa", "wait_user")
TERMINAL_STATUSES = ("done", "cancelled")

MAX_BOUNCES = 2
MAX_GATE_RUNS = 3
MAX_INLINE_FILES = 1
BRIEF_MAX = 1500        # one collab message: collab.MSG_MAX, measured after collab joins lines with " ⏎ "
BRIEF_TRIM_KEEP = 40    # a trimmed Accept/Repro/Note line keeps at least this many characters
MAX_INLINE_LINES = 10
DEFAULT_GATE_TIMEOUT = 180
GATE_STOP_GRACE = 2.0      # seconds per step (SIGTERM, then SIGKILL) to stop a timed-out gate's processes

RISKY_PATH_RE = re.compile(
    r"(^|/)("
    r"auth|login|oauth|token|secret|credential|password|"
    r"payment|billing|stripe|checkout|invoice|"
    r"migration|migrations|schema|"
    r"deploy|docker|dockerfile|ufw|firewall|nginx|caddy|systemd|"
    r"\.github/workflows|ci|infra|terraform|k8s|helm"
    r")([/._-]|$)",
    re.I,
)

TEST_FILE_RE = re.compile(
    r"(^|/)("
    r"(?:tests?|__tests__|specs?)/.+|"
    r"test[-_][^/]+|"
    r"[^/]+[._-](?:tests?|specs?)\.[^/]+"
    r")$",
    re.I,
)
TEST_FILE_CAMEL_RE = re.compile(r"(^|/)[^/]+(?:Tests?|Specs?)\.[^/]+$")
MAX_BASELINE_TEST_FILES = 500


class TicketError(ValueError):
    """Explicit domain/validation error raised on invalid ticket transitions or inputs."""


def real_home():
    """Resolve the user's real login home (handles Antigravity HOME=~/.agy-homes/*)."""
    try:
        pw = pwd.getpwuid(os.getuid()).pw_dir
        if pw:
            return pw
    except KeyError:
        pass
    return os.path.expanduser("~")


def db_path(explicit=None):
    """Resolve durable ext4 tickets.db path, shared across providers and Agy multi-homes."""
    if explicit:
        return os.path.expanduser(explicit)
    env_db = (os.environ.get("AFC_TICKETS_DB") or "").strip()
    if env_db:
        return os.path.expanduser(env_db)
    xdg = (os.environ.get("XDG_STATE_HOME") or "").strip()
    if xdg:
        return os.path.join(os.path.expanduser(xdg), "agents", "tickets.db")
    return os.path.join(real_home(), ".local", "state", "agents", "tickets.db")


def _worktree_main(git_file):
    """Resolve main repo root from a git worktree `.git` file (`gitdir: .../.git/worktrees/<name>`)."""
    try:
        with open(git_file, "r", encoding="utf-8", errors="replace") as f:
            first = f.readline().strip()
    except OSError:
        return ""
    if not first.startswith("gitdir:"):
        return ""
    gdir = first.split(":", 1)[1].strip()
    if not os.path.isabs(gdir):
        gdir = os.path.normpath(os.path.join(os.path.dirname(git_file), gdir))
    gdir = os.path.realpath(gdir)
    # Typical worktree gitdir: <repo>/.git/worktrees/<name>
    parts = gdir.split(os.sep)
    for idx in range(len(parts) - 2, 0, -1):
        if parts[idx] == "worktrees" and parts[idx - 1] == ".git":
            return os.sep.join(parts[: idx - 1]) or os.sep
    return ""


def _projects_list_path():
    """Path to the fleet projects list (AGENTS_LIST override or ~/.config/agents/projects)."""
    env_p = (os.environ.get("AGENTS_LIST") or "").strip()
    if env_p:
        return os.path.expanduser(env_p)
    return os.path.join(real_home(), ".config", "agents", "projects")


def _fleet_project_dirs(projects_file=None):
    """Canonical realpath set of active fleet project folders from ~/.config/agents/projects."""
    path = projects_file or _projects_list_path()
    home = os.path.realpath(real_home())
    dirs = set()
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            for raw in f:
                line = raw.strip()
                if not line or line.startswith("#"):
                    continue
                parts = line.split(None, 1)
                if len(parts) < 2:
                    continue
                folder = parts[1].strip().replace("\\$", "$")
                if folder == "~":
                    folder = home
                elif folder.startswith("~/"):
                    folder = os.path.join(home, folder[2:])
                try:
                    rp = os.path.realpath(folder)
                except (OSError, ValueError):
                    continue
                if rp and rp not in (os.sep, home):
                    dirs.add(rp)
    except OSError:
        return set()
    return dirs


def _match_fleet_ancestor(path, fleet_dirs, stop_at=""):
    """Walk up from path (max 64 levels, optionally stopping at stop_at) to find a fleet project dir."""
    if not fleet_dirs:
        return ""
    cur = path
    for _ in range(64):
        if cur in fleet_dirs:
            return cur
        if stop_at and cur == stop_at:
            break
        up = os.path.dirname(cur)
        if up == cur:
            break
        cur = up
    return ""


def project_root(cwd):
    """Canonical project root: registered fleet project folder, else main git repo (worktrees mapped), else realpath(cwd)."""
    if not cwd:
        raise TicketError("cwd is required")
    try:
        d = os.path.realpath(os.path.expanduser(cwd))
    except (OSError, ValueError) as e:
        raise TicketError(f"invalid cwd {cwd}: {e}") from e
    fleet_dirs = _fleet_project_dirs()
    cur = d
    for _ in range(64):
        if cur in fleet_dirs:
            return cur
        g = os.path.join(cur, ".git")
        if os.path.isdir(g):
            return cur
        if os.path.isfile(g):
            main = _worktree_main(g)
            if main:
                if d != cur:
                    rel = os.path.relpath(d, cur)
                    mapped = os.path.realpath(os.path.join(main, rel))
                    hit = _match_fleet_ancestor(mapped, fleet_dirs, stop_at=main)
                    if hit:
                        return hit
                return main
            return cur
        up = os.path.dirname(cur)
        if up == cur:
            break
        cur = up
    return d


def _connect(path=None):
    p = db_path(path)
    parent = os.path.dirname(p)
    if parent:
        os.makedirs(parent, exist_ok=True)
    conn = sqlite3.connect(p, timeout=5.0, isolation_level=None)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("PRAGMA synchronous=NORMAL")
    conn.execute("PRAGMA busy_timeout=5000")
    conn.execute("PRAGMA foreign_keys=ON")
    _init_schema(conn)
    return conn


_SCHEMA_STMTS = (
    """
    CREATE TABLE IF NOT EXISTS project_config (
        project TEXT PRIMARY KEY,
        enabled INTEGER NOT NULL DEFAULT 1,
        lead_agent TEXT NOT NULL DEFAULT '',
        lead_pane TEXT NOT NULL DEFAULT '',
        lead_assigned_at REAL NOT NULL DEFAULT 0,
        lead_handoff_note TEXT NOT NULL DEFAULT '',
        gate_cmd TEXT NOT NULL DEFAULT '',
        sec_targets TEXT NOT NULL DEFAULT '[]',
        auto_approve INTEGER NOT NULL DEFAULT 0,
        devs TEXT NOT NULL DEFAULT '[]',
        updated_at REAL NOT NULL
    )
    """,
    """
    CREATE TABLE IF NOT EXISTS tickets (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        project TEXT NOT NULL,
        title TEXT NOT NULL,
        size TEXT NOT NULL,
        lane TEXT NOT NULL,
        status TEXT NOT NULL,
        accept TEXT NOT NULL DEFAULT '',
        depends_on TEXT NOT NULL DEFAULT '[]',
        owner TEXT NOT NULL DEFAULT '',
        owner_pane TEXT NOT NULL DEFAULT '',
        claimed_at REAL NOT NULL DEFAULT 0,
        bounces INTEGER NOT NULL DEFAULT 0,
        gate_runs INTEGER NOT NULL DEFAULT 0,
        commit_sha TEXT NOT NULL DEFAULT '',
        tree_fp TEXT NOT NULL DEFAULT '',
        repro TEXT NOT NULL DEFAULT '',
        sec_checked INTEGER NOT NULL DEFAULT 0,
        sec_notes TEXT NOT NULL DEFAULT '',
        assignee TEXT NOT NULL DEFAULT '',
        group_name TEXT NOT NULL DEFAULT '',
        severity TEXT NOT NULL DEFAULT '',
        test_baseline TEXT NOT NULL DEFAULT '',
        created_by TEXT NOT NULL DEFAULT '',
        created_at REAL NOT NULL,
        updated_at REAL NOT NULL
    )
    """,
    "CREATE INDEX IF NOT EXISTS idx_tickets_proj_status ON tickets(project, status)",
    "CREATE INDEX IF NOT EXISTS idx_tickets_proj_group ON tickets(project, group_name)",
    """
    CREATE TABLE IF NOT EXISTS ticket_events (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        project TEXT NOT NULL,
        ticket_id INTEGER,
        event TEXT NOT NULL,
        from_status TEXT NOT NULL DEFAULT '',
        to_status TEXT NOT NULL DEFAULT '',
        actor TEXT NOT NULL DEFAULT '',
        role TEXT NOT NULL DEFAULT '',
        detail TEXT NOT NULL DEFAULT '',
        created_at REAL NOT NULL
    )
    """,
    "CREATE INDEX IF NOT EXISTS idx_events_proj_ticket ON ticket_events(project, ticket_id, id)",
)


def _init_schema(conn):
    ver = conn.execute("PRAGMA user_version").fetchone()[0]
    if ver == SCHEMA_VERSION:
        return
    if ver > SCHEMA_VERSION:
        raise TicketError(f"tickets.db schema version {ver} is newer than supported {SCHEMA_VERSION}")
    conn.execute("BEGIN IMMEDIATE")
    try:
        ver = conn.execute("PRAGMA user_version").fetchone()[0]
        if ver == 0:
            for stmt in _SCHEMA_STMTS:
                conn.execute(stmt)
            conn.execute(f"PRAGMA user_version = {SCHEMA_VERSION}")
        else:
            if ver < 2:
                conn.execute("ALTER TABLE project_config ADD COLUMN sec_targets TEXT NOT NULL DEFAULT '[]'")
                conn.execute("ALTER TABLE tickets ADD COLUMN sec_checked INTEGER NOT NULL DEFAULT 0")
                conn.execute("ALTER TABLE tickets ADD COLUMN sec_notes TEXT NOT NULL DEFAULT ''")
            if ver < 3:
                conn.execute("ALTER TABLE project_config ADD COLUMN auto_approve INTEGER NOT NULL DEFAULT 0")
            if ver < 4:
                conn.execute("ALTER TABLE project_config ADD COLUMN devs TEXT NOT NULL DEFAULT '[]'")
                conn.execute("ALTER TABLE tickets ADD COLUMN assignee TEXT NOT NULL DEFAULT ''")
            if ver < 5:
                conn.execute("ALTER TABLE tickets ADD COLUMN test_baseline TEXT NOT NULL DEFAULT ''")
            if ver < 6:
                conn.execute("ALTER TABLE tickets ADD COLUMN group_name TEXT NOT NULL DEFAULT ''")
                conn.execute("CREATE INDEX IF NOT EXISTS idx_tickets_proj_group ON tickets(project, group_name)")
            if ver < 7:
                conn.execute("ALTER TABLE tickets ADD COLUMN severity TEXT NOT NULL DEFAULT ''")
            conn.execute(f"PRAGMA user_version = {SCHEMA_VERSION}")
        conn.execute("COMMIT")
    except Exception:
        if conn.in_transaction:
            conn.execute("ROLLBACK")
        raise


def _global_auto_approve():
    """Global fallback from ~/.config/agents/settings (`ticket-auto-approve on|off`, default off)."""
    try:
        import state as afc_state  # noqa: PLC0415
        val = (afc_state.load_settings().get("ticket-auto-approve") or "").strip().lower()
        return val in ("on", "1", "true", "yes")
    except (ImportError, OSError):
        return False


def _effective_auto_approve(cfg_row):
    """Resolve tri-state auto_approve: 1=on, 0=off, -1=inherit global ticket-auto-approve."""
    raw = cfg_row["auto_approve"]
    if isinstance(raw, bool):
        return raw
    val = int(raw)
    if val == 1:
        return True
    if val == 0:
        return False
    return _global_auto_approve()


def _row_dict(row):
    if row is None:
        return None
    d = dict(row)
    for jkey in ("depends_on", "sec_targets", "devs"):
        if jkey in d and isinstance(d[jkey], str):
            try:
                d[jkey] = json.loads(d[jkey])
            except ValueError:
                d[jkey] = []
    for bkey in ("enabled", "sec_checked"):
        if bkey in d:
            d[bkey] = bool(d[bkey])
    if "auto_approve" in d:
        raw_aa = d["auto_approve"]
        d["auto_approve"] = _effective_auto_approve(d)
        d["auto_approve_source"] = "project" if (isinstance(raw_aa, bool) or int(raw_aa) in (0, 1)) else "global"
    return d


def _ensure_project_row(conn, proj, now):
    row = conn.execute("SELECT * FROM project_config WHERE project = ?", (proj,)).fetchone()
    if row is None:
        conn.execute(
            "INSERT INTO project_config (project, enabled, auto_approve, updated_at) VALUES (?, 1, -1, ?)",
            (proj, now),
        )
        row = conn.execute("SELECT * FROM project_config WHERE project = ?", (proj,)).fetchone()
    return row


def _log_event(conn, proj, ticket_id, event, from_status="", to_status="", actor="", role="", detail="", now=None):
    ts = time.time() if now is None else now
    conn.execute(
        """
        INSERT INTO ticket_events (project, ticket_id, event, from_status, to_status, actor, role, detail, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
        (proj, ticket_id, event, from_status, to_status, actor or "", role or "", detail or "", ts),
    )


def _require_enabled(cfg):
    if not bool(cfg["enabled"]):
        raise TicketError("ticket workflow is OFF for this project (run 'afc-ticket on' to enable)")


def _require_role(role, allowed):
    r = (role or "").strip().lower()
    if r not in VALID_ROLES:
        raise TicketError(f"invalid role '{role}' (valid: {', '.join(VALID_ROLES)})")
    if r not in allowed:
        raise TicketError(f"role '{r}' is not allowed for this action (allowed: {', '.join(allowed)})")
    return r


def _require_lead_authority(cfg, role, actor):
    """When role is 'lead' and project has an assigned lead_agent, enforce actor matches it."""
    if role != "lead":
        return
    assigned = (cfg["lead_agent"] or "").strip()
    if not assigned:
        return
    act = (actor or "").strip()
    if not act:
        raise TicketError(f"lead action requires --actor matching current Lead '{assigned}'")
    if act.lstrip("@") != assigned.lstrip("@"):
        raise TicketError(f"actor '{act}' is not the current Lead (assigned Lead is '{assigned}')")


# ---- Git & Gate helpers -------------------------------------------------------------------------

def _git(cwd, args, text=True, timeout=15):
    try:
        r = subprocess.run(
            ["git", "-C", cwd] + list(args),
            capture_output=True,
            text=text,
            timeout=timeout,
        )
    except (OSError, subprocess.SubprocessError) as e:
        raise TicketError(f"git {' '.join(args)} failed: {e}") from e
    if r.returncode != 0:
        err = r.stderr if text else r.stderr.decode("utf-8", errors="replace")
        raise TicketError(f"git {' '.join(args)} failed: {err.strip() or f'exit {r.returncode}'}")
    return r.stdout


VOLATILE_ARTIFACT_NAMES = frozenset((
    "next-env.d.ts", "nuxt.d.ts", ".DS_Store", "Thumbs.db",
    ".eslintcache", ".stylelintcache",
))
VOLATILE_ARTIFACT_SUFFIXES = (".tsbuildinfo", ".pyc", ".pyo", ".log", ".pid", ".lcov")
VOLATILE_ARTIFACT_DIRS = frozenset((
    ".next", ".nuxt", ".svelte-kit", ".turbo", ".vite", ".parcel-cache",
    ".cache", "__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache",
    ".phpunit.cache", ".playwright-report", "playwright-report",
    "test-results", "coverage", ".nyc_output",
))
VOLATILE_ARTIFACT_SUBPATHS = (
    ("storage", "logs"),
    ("storage", "framework", "cache"),
    ("storage", "framework", "sessions"),
    ("storage", "framework", "views"),
    ("bootstrap", "cache"),
)
MAX_FPIGNORE_PATTERNS = 100


def _load_fpignore_patterns(cwd):
    """Load optional bounded glob patterns from .afc-fpignore in cwd or project_root(cwd)."""
    patterns = []
    seen = set()
    roots = [os.path.realpath(os.path.expanduser(cwd))]
    try:
        pr = project_root(cwd)
        if pr and pr not in roots:
            roots.append(pr)
    except TicketError:
        pass
    for root in roots:
        fp = os.path.join(root, ".afc-fpignore")
        if not os.path.isfile(fp):
            continue
        try:
            with open(fp, "r", encoding="utf-8", errors="replace") as f:
                for raw in f:
                    line = raw.strip()
                    if not line or line.startswith("#") or line in seen:
                        continue
                    seen.add(line)
                    patterns.append(line)
                    if len(patterns) >= MAX_FPIGNORE_PATTERNS:
                        return tuple(patterns)
        except OSError:
            continue
    return tuple(patterns)


def _matches_subpath(dir_parts, subpath):
    n = len(subpath)
    if len(dir_parts) < n:
        return False
    for i in range(len(dir_parts) - n + 1):
        if tuple(dir_parts[i : i + n]) == subpath:
            return True
    return False


def _is_volatile_artifact(rel_path, extra_patterns=()):
    """True for auto-generated build/typegen/cache/runtime artifacts rewritten by QA without source edits."""
    norm = (rel_path or "").replace("\\", "/").strip("/")
    if not norm:
        return False
    parts = norm.split("/")
    dir_parts = parts[:-1]
    if any(seg in VOLATILE_ARTIFACT_DIRS for seg in dir_parts):
        return True
    if any(_matches_subpath(dir_parts, sp) for sp in VOLATILE_ARTIFACT_SUBPATHS):
        return True
    base = parts[-1]
    if base in VOLATILE_ARTIFACT_NAMES or base in VOLATILE_ARTIFACT_DIRS:
        return True
    if base.endswith(VOLATILE_ARTIFACT_SUFFIXES):
        return True
    for pat in extra_patterns:
        p = pat.replace("\\", "/").lstrip("/")
        if p.endswith("/"):
            pref = p.rstrip("/")
            if norm == pref or norm.startswith(pref + "/") or f"/{pref}/" in f"/{norm}":
                return True
        elif fnmatch.fnmatch(norm, p) or fnmatch.fnmatch(base, p):
            return True
    return False


def compute_tree_fingerprint(cwd):
    """Deterministic sha256 of scoped `git diff HEAD --binary` plus sorted untracked non-ignored files,
    excluding volatile build/typegen/runtime artifacts and optional .afc-fpignore globs."""
    h = hashlib.sha256()
    extra = _load_fpignore_patterns(cwd)
    raw_tracked = _git(cwd, ["diff", "HEAD", "--name-only", "--no-renames", "--relative", "-z", "--", "."], text=False)
    tracked_paths = sorted(
        p.decode("utf-8", errors="surrogateescape")
        for p in raw_tracked.split(b"\0")
        if p and not _is_volatile_artifact(p.decode("utf-8", errors="surrogateescape"), extra)
    )
    h.update(b"DIFF\0")
    for i in range(0, len(tracked_paths), 200):
        chunk = tracked_paths[i : i + 200]
        diff_bytes = _git(cwd, ["diff", "HEAD", "--binary", "--no-renames", "--relative", "--"] + chunk, text=False)
        h.update(diff_bytes)
    h.update(b"\0UNTRACKED\0")
    raw_untracked = _git(cwd, ["ls-files", "--others", "--exclude-standard", "-z", "--", "."], text=False)
    paths = sorted(
        p for p in raw_untracked.split(b"\0")
        if p and not _is_volatile_artifact(p.decode("utf-8", errors="surrogateescape"), extra)
    )
    for rel_b in paths:
        rel = rel_b.decode("utf-8", errors="surrogateescape")
        full = os.path.join(cwd, rel)
        h.update(rel_b)
        h.update(b"\0")
        if os.path.islink(full):
            h.update(b"LNK\0")
            h.update(os.readlink(full).encode("utf-8", errors="surrogateescape"))
        elif os.path.isfile(full):
            h.update(b"FILE\0")
            fh = hashlib.sha256()
            with open(full, "rb") as f:
                while True:
                    chunk = f.read(65536)
                    if not chunk:
                        break
                    fh.update(chunk)
            h.update(fh.digest())
        h.update(b"\0")
    return h.hexdigest()


def _git_status_entries(cwd):
    out = _git(cwd, ["status", "--porcelain=v1", "-z"], text=False)
    return [e.decode("utf-8", errors="replace") for e in out.split(b"\0") if e]


def _git_head_sha(cwd):
    return _git(cwd, ["rev-parse", "HEAD"]).strip()


def _git_head_changed_files(cwd):
    out = _git(cwd, ["diff-tree", "--no-commit-id", "--name-only", "-r", "--root", "HEAD"])
    return [line.strip() for line in out.splitlines() if line.strip()]


def _is_test_file(path):
    norm = (path or "").replace("\\", "/")
    return bool(TEST_FILE_RE.search(norm) or TEST_FILE_CAMEL_RE.search(norm))


def _has_test_file(files):
    return any(_is_test_file(f) for f in files)


def _working_tree_changed_files(cwd):
    """Return sorted tracked-vs-HEAD + untracked paths scoped to cwd, excluding volatile/fpignore artifacts."""
    extra = _load_fpignore_patterns(cwd)
    files = set()
    raw_tracked = _git(cwd, ["diff", "HEAD", "--name-only", "--no-renames", "--relative", "-z", "--", "."], text=False)
    for p in raw_tracked.split(b"\0"):
        if p:
            rel = p.decode("utf-8", errors="surrogateescape")
            if not _is_volatile_artifact(rel, extra):
                files.add(rel)
    raw_untracked = _git(cwd, ["ls-files", "--others", "--exclude-standard", "-z", "--", "."], text=False)
    for p in raw_untracked.split(b"\0"):
        if p:
            rel = p.decode("utf-8", errors="surrogateescape")
            if not _is_volatile_artifact(rel, extra):
                files.add(rel)
    return sorted(files)


def _hash_file_entry(cwd, rel):
    """Deterministic sha256 tag for a single path relative to cwd (handles file, symlink, deleted)."""
    full = os.path.join(cwd, rel)
    if os.path.islink(full):
        return "lnk:" + hashlib.sha256(os.readlink(full).encode("utf-8", errors="surrogateescape")).hexdigest()
    if not os.path.isfile(full):
        return "deleted"
    fh = hashlib.sha256()
    with open(full, "rb") as f:
        while True:
            chunk = f.read(65536)
            if not chunk:
                break
            fh.update(chunk)
    return fh.hexdigest()


def _capture_ui_test_baseline(cwd):
    """Snapshot pre-existing HEAD and dirty test-file hashes at first UI claim (bounded, fail-safe)."""
    scope = os.path.realpath(os.path.expanduser(cwd))
    try:
        top = _git(scope, ["rev-parse", "--show-toplevel"]).strip()
        if not top:
            return ""
        head = _git_head_sha(scope)
        changed = _working_tree_changed_files(scope)
    except TicketError:
        return ""
    tests = {}
    for rel in changed:
        if not _is_test_file(rel):
            continue
        if len(tests) >= MAX_BASELINE_TEST_FILES:
            break
        try:
            tests[rel] = _hash_file_entry(scope, rel)
        except OSError:
            continue
    return json.dumps({"scope": scope, "head": head, "tests": tests}, separators=(",", ":"))


def _git_commit_changed_files(cwd, base_head=""):
    """Return files changed in commits since base_head (if ancestor of HEAD), else in HEAD commit."""
    cur_head = _git_head_sha(cwd)
    if base_head:
        if cur_head == base_head:
            return []
        try:
            _git(cwd, ["merge-base", "--is-ancestor", base_head, "HEAD"])
            out = _git(cwd, ["diff", "--name-only", "--diff-filter=ACMR", "--no-renames", "--relative", f"{base_head}..HEAD", "--", "."])
            return [line.strip() for line in out.splitlines() if line.strip()]
        except TicketError:
            pass
    return _git_head_changed_files(cwd)


def _parse_ui_baseline(wdir, baseline_raw):
    """Parse stored UI baseline JSON; return (same_scope, base_head, base_tests)."""
    if not baseline_raw:
        return False, "", {}
    try:
        parsed = json.loads(baseline_raw)
    except (ValueError, TypeError):
        return False, "", {}
    if not isinstance(parsed, dict):
        return False, "", {}
    same = bool(parsed.get("scope")) and os.path.realpath(wdir) == parsed.get("scope")
    if not same:
        return False, "", {}
    tests = parsed.get("tests") if isinstance(parsed.get("tests"), dict) else {}
    return True, str(parsed.get("head") or ""), tests


def _fresh_working_test_files(wdir, test_files, base_tests):
    """Return test files that are new or whose content hash changed since baseline."""
    fresh = []
    for tf in test_files:
        try:
            cur_h = _hash_file_entry(wdir, tf)
        except OSError:
            cur_h = ""
        if cur_h != "deleted" and (tf not in base_tests or cur_h != base_tests[tf]):
            fresh.append(tf)
    return fresh


def _verify_ui_unit_test(wdir, size, baseline_raw=""):
    """Verify UI-lane normal/risky ticket added or updated a unit test file (working tree or commit)."""
    same_scope, base_head, base_tests = _parse_ui_baseline(wdir, baseline_raw)
    changed = _working_tree_changed_files(wdir)
    if changed:
        test_files = [f for f in changed if _is_test_file(f) and os.path.lexists(os.path.join(wdir, f))]
        if same_scope and base_tests:
            if _fresh_working_test_files(wdir, test_files, base_tests):
                return
            if base_head and _has_test_file(_git_commit_changed_files(wdir, base_head=base_head)):
                return
            raise TicketError(
                f"ui lane {size} ticket requires a new or changed unit test file before QA "
                f"(only pre-existing dirty test files unchanged since claim: {', '.join(test_files[:8]) or 'none'})"
            )
        if test_files:
            return
        if base_head and _has_test_file(_git_commit_changed_files(wdir, base_head=base_head)):
            return
        raise TicketError(
            f"ui lane {size} ticket requires a new or changed unit test file before QA "
            f"(changed: {', '.join(changed[:8]) or 'none'})"
        )

    committed = _git_commit_changed_files(wdir, base_head=base_head)
    if _has_test_file(committed):
        return
    if same_scope and base_head and _git_head_sha(wdir) == base_head:
        raise TicketError(
            f"ui lane {size} ticket requires a new or changed unit test file before QA "
            f"(working tree clean and HEAD unchanged since claim)"
        )
    raise TicketError(
        f"ui lane {size} ticket requires a new or changed unit test file before QA "
        f"(changed: {', '.join(committed[:8]) or 'none'})"
    )


def _working_tree_diff_stats(cwd):
    """Return (changed_files_set, total_changed_lines) across tracked diff vs HEAD + untracked files."""
    files = set()
    total_lines = 0
    numstat = _git(cwd, ["diff", "HEAD", "--numstat"])
    for line in numstat.splitlines():
        parts = line.split("\t", 2)
        if len(parts) != 3:
            continue
        add_s, del_s, path = parts
        files.add(path)
        if add_s == "-" or del_s == "-":
            # Binary file counts as exceeding line cap to stay fail-closed
            total_lines += MAX_INLINE_LINES + 1
        else:
            total_lines += int(add_s) + int(del_s)

    raw_untracked = _git(cwd, ["ls-files", "--others", "--exclude-standard", "-z"], text=False)
    for rel_b in (p for p in raw_untracked.split(b"\0") if p):
        rel = rel_b.decode("utf-8", errors="replace")
        files.add(rel)
        full = os.path.join(cwd, rel)
        if os.path.isfile(full):
            try:
                with open(full, "rb") as f:
                    data = f.read()
                if b"\0" in data:
                    total_lines += MAX_INLINE_LINES + 1
                else:
                    total_lines += len(data.splitlines())
            except OSError:
                total_lines += MAX_INLINE_LINES + 1
    return sorted(files), total_lines


def _group_gone(pgid, proc, grace):
    """Poll (bounded by grace seconds) until no process is left in group pgid; reap the leader meanwhile."""
    deadline = time.monotonic() + grace
    while True:
        proc.poll()
        try:
            os.killpg(pgid, 0)
        except ProcessLookupError:
            return True
        except PermissionError:
            pass
        if time.monotonic() >= deadline:
            return False
        time.sleep(0.05)


def _stop_gate_group(proc, grace=GATE_STOP_GRACE):
    """Stop every process of a timed-out gate: SIGTERM its own group, then SIGKILL. Returns a note or ''."""
    pgid = proc.pid
    try:
        if os.getpgid(pgid) != pgid or pgid == os.getpgrp():
            proc.kill()     # not a group of its own: never signal anyone else's group
            proc.wait(timeout=grace)
            return " (gate was not in its own process group; only its shell was stopped)"
    except ProcessLookupError:
        return ""
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(pgid, sig)
        except ProcessLookupError:
            break
        if _group_gone(pgid, proc, grace):
            break
    else:
        return f" (process group {pgid} still has members after SIGKILL)"
    try:
        proc.wait(timeout=grace)
    except subprocess.TimeoutExpired:
        return f" (gate shell {pgid} not reaped)"
    return ""


def _close_gate_pipes(proc):
    """Drain what is left on the pipes for a moment, then close them: a process outside the group may hold them."""
    try:
        proc.communicate(timeout=1)
    except (subprocess.TimeoutExpired, ValueError, OSError):
        for f in (proc.stdout, proc.stderr):
            try:
                if f:
                    f.close()
            except OSError:
                pass


def run_gate(gate_cmd, cwd, timeout=DEFAULT_GATE_TIMEOUT):
    """Execute configured gate command in cwd with bounded timeout. Returns (rc, tail_output).

    The gate runs in its own process group. On timeout the whole group is stopped (SIGTERM, then
    SIGKILL, each bounded by GATE_STOP_GRACE) and reaped before 124 is returned, so no gate child
    keeps running after the call.
    """
    cmd = (gate_cmd or "").strip()
    if not cmd:
        raise TicketError("fail-closed: no gate command configured (run 'afc-ticket set-gate \"<cmd>\"')")
    try:
        proc = subprocess.Popen(
            ["bash", "-lc", cmd], cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, start_new_session=True,
        )
    except OSError as e:
        return 127, f"gate execution error: {e}"
    try:
        stdout, stderr = proc.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        note = _stop_gate_group(proc)
        _close_gate_pipes(proc)
        return 124, f"gate timed out after {timeout}s{note}"
    out = ((stdout or "") + ("\n" + stderr if stderr else "")).strip()
    tail = "\n".join(out.splitlines()[-12:])[-800:]
    return proc.returncode, tail


def _list_live_panes():
    """Return set of live tmux pane IDs, or None if tmux cannot be queried. Honors AFC_LIVE_PANES."""
    override = os.environ.get("AFC_LIVE_PANES")
    if override is not None:
        return {p.strip() for p in override.split(",") if p.strip()}
    sock_env = (os.environ.get("TMUX") or "").split(",")[0]
    cmd = ["tmux", "-S", sock_env] if sock_env else ["tmux", "-L", os.environ.get("AGENTS_SOCK") or "agents"]
    try:
        r = subprocess.run(cmd + ["list-panes", "-a", "-F", "#{pane_id}"], capture_output=True, text=True, timeout=3)
        if r.returncode != 0:
            return None
        return {line.strip() for line in r.stdout.splitlines() if line.strip()}
    except (OSError, subprocess.SubprocessError):
        return None


def default_is_pane_alive(pane_id):
    """Check whether tmux pane_id currently exists. Supports AFC_LIVE_PANES override for tests."""
    if not pane_id:
        return False
    live = _list_live_panes()
    return pane_id in live if live is not None else False


# ---- Project Controls (on/off, gate, Lead assign & handoff) -------------------------------------

def set_enabled(cwd, enabled, actor="", db=None):
    proj = project_root(cwd)
    now = time.time()
    val = 1 if enabled else 0
    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            cfg = _ensure_project_row(conn, proj, now)
            prev = bool(cfg["enabled"])
            conn.execute(
                "UPDATE project_config SET enabled = ?, updated_at = ? WHERE project = ?",
                (val, now, proj),
            )
            _log_event(
                conn, proj, None, "enable" if val else "disable",
                from_status="on" if prev else "off",
                to_status="on" if val else "off",
                actor=actor, role="user", now=now,
            )
            row = conn.execute("SELECT * FROM project_config WHERE project = ?", (proj,)).fetchone()
            conn.execute("COMMIT")
            return _row_dict(row)
        except Exception:
            conn.execute("ROLLBACK")
            raise


def set_auto_approve(cwd, enabled, actor="user", db=None, global_scope=False):
    """Enable/disable/inherit auto-approve after QA pass (still enforces QA + risky sec-check).

    enabled: True (on), False (off), or None / 'inherit' (inherit global ticket-auto-approve).
    global_scope=True writes `ticket-auto-approve on|off` to ~/.config/agents/settings.
    """
    is_inherit = enabled is None or (isinstance(enabled, str) and enabled.strip().lower() == "inherit")
    if global_scope:
        if is_inherit:
            raise TicketError("--global auto-approve requires 'on' or 'off' (not 'inherit')")
        want = bool(enabled)
        try:
            import state as afc_state  # noqa: PLC0415
            afc_state.save_setting("ticket-auto-approve", "on" if want else "off")
        except (ImportError, OSError) as e:
            raise TicketError(f"failed to save global ticket-auto-approve setting: {e}") from e
        return {"scope": "global", "auto_approve": want, "auto_approve_source": "global"}

    proj = project_root(cwd)
    now = time.time()
    val = -1 if is_inherit else (1 if enabled else 0)
    to_lbl = "inherit" if val == -1 else ("on" if val == 1 else "off")
    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            cfg = _ensure_project_row(conn, proj, now)
            prev_raw = int(cfg["auto_approve"])
            prev_lbl = "inherit" if prev_raw not in (0, 1) else ("on" if prev_raw == 1 else "off")
            conn.execute(
                "UPDATE project_config SET auto_approve = ?, updated_at = ? WHERE project = ?",
                (val, now, proj),
            )
            _log_event(
                conn, proj, None, "set_auto_approve",
                from_status=prev_lbl,
                to_status=to_lbl,
                actor=actor, role="user", now=now,
            )
            row = conn.execute("SELECT * FROM project_config WHERE project = ?", (proj,)).fetchone()
            conn.execute("COMMIT")
            return _row_dict(row)
        except Exception:
            conn.execute("ROLLBACK")
            raise


def _clean_dev_name(raw, required=False):
    """Sanitize a developer/assignee label (single-line, bounded <=40 chars)."""
    val = re.sub(r"[\r\n\t]+", " ", str(raw or "")).strip()
    if len(val) > 40:
        val = val[:40].strip()
    if required and not val:
        raise TicketError("assignee/dev name cannot be empty")
    return val


_INDIVIDUAL_GROUP_ALIASES = frozenset(("individual", "ungrouped", "standalone", "none", "-"))


def _clean_group_name(raw, required=False):
    """Sanitize a ticket group/epic label (single-line, bounded <=40 chars; rejects filter aliases)."""
    val = re.sub(r"[\r\n\t]+", " ", str(raw or "")).strip()
    if len(val) > 40:
        val = val[:40].strip()
    if val and val.lower() in _INDIVIDUAL_GROUP_ALIASES:
        raise TicketError(
            f"invalid group name '{val}' (reserved for standalone individual tickets; omit --group or use --clear)"
        )
    if required and not val:
        raise TicketError("group name cannot be empty")
    return val


def _clean_severity(raw, required=False):
    """Normalize a ticket severity (critical|high|medium|low, or alias P0-P3); '' means unset."""
    val = str(raw or "").strip().lower()
    val = SEVERITY_ALIASES.get(val, val)
    if val in VALID_SEVERITIES:
        return val
    valid_lbl = f"valid: {', '.join(VALID_SEVERITIES)}; aliases: P0-P3"
    if not val:
        if required:
            raise TicketError(f"severity is required ({valid_lbl})")
        return ""
    raise TicketError(f"invalid severity '{raw}' ({valid_lbl})")


def set_devs(cwd, devs=None, clear=False, actor="", role="lead", db=None):
    """Configure per-project dev roster (1 dev = solo auto-assign; multi-dev = explicit card assignees)."""
    proj = project_root(cwd)
    r = _require_role(role, ("lead", "user"))
    if clear:
        cleaned = []
    else:
        cleaned = []
        seen_lower = set()
        for item in (devs or []):
            for part in str(item).split(","):
                name = _clean_dev_name(part, required=False)
                if not name:
                    continue
                low = name.lower()
                if low not in seen_lower:
                    seen_lower.add(low)
                    cleaned.append(name)
        if not cleaned:
            raise TicketError("provide at least one dev name or pass --clear")
    now = time.time()
    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            cfg = _ensure_project_row(conn, proj, now)
            _require_lead_authority(cfg, r, actor)
            conn.execute(
                "UPDATE project_config SET devs = ?, updated_at = ? WHERE project = ?",
                (json.dumps(cleaned), now, proj),
            )
            if not cleaned:
                detail = "(cleared)"
            elif len(cleaned) == 1:
                detail = f"solo: {cleaned[0]}"
            else:
                detail = f"{len(cleaned)} devs: {', '.join(cleaned)}"
            _log_event(
                conn, proj, None, "set_devs", actor=actor or r, role=r,
                detail=detail, now=now,
            )
            row = conn.execute("SELECT * FROM project_config WHERE project = ?", (proj,)).fetchone()
            conn.execute("COMMIT")
            return _row_dict(row)
        except Exception:
            conn.execute("ROLLBACK")
            raise


def set_gate(cwd, gate_cmd, actor="", db=None):
    proj = project_root(cwd)
    cmd = (gate_cmd or "").strip()
    now = time.time()
    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            _ensure_project_row(conn, proj, now)
            conn.execute(
                "UPDATE project_config SET gate_cmd = ?, updated_at = ? WHERE project = ?",
                (cmd, now, proj),
            )
            _log_event(
                conn, proj, None, "set_gate", actor=actor, role="user",
                detail=cmd or "(cleared)", now=now,
            )
            row = conn.execute("SELECT * FROM project_config WHERE project = ?", (proj,)).fetchone()
            conn.execute("COMMIT")
            return _row_dict(row)
        except Exception:
            conn.execute("ROLLBACK")
            raise


def get_project_config(cwd, db=None):
    proj = project_root(cwd)
    now = time.time()
    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            row = _ensure_project_row(conn, proj, now)
            conn.execute("COMMIT")
            return _row_dict(row)
        except Exception:
            conn.execute("ROLLBACK")
            raise


def assign_lead(cwd, new_lead, pane="", note="", actor="", transfer_tickets=True, db=None):
    """Assign Lead to any agent at any time and generate a structured handoff packet from previous Lead."""
    proj = project_root(cwd)
    target = (new_lead or "").strip()
    if not target:
        raise TicketError("new Lead agent name is required")
    now = time.time()
    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            cfg = _ensure_project_row(conn, proj, now)
            prev_lead = (cfg["lead_agent"] or "").strip()
            prev_pane = (cfg["lead_pane"] or "").strip()

            transferred_ids = []
            if transfer_tickets and prev_lead and prev_lead != target:
                rows = conn.execute(
                    "SELECT id FROM tickets WHERE project = ? AND owner = ? AND status NOT IN ('done', 'cancelled')",
                    (proj, prev_lead),
                ).fetchall()
                for r in rows:
                    tid = r["id"]
                    conn.execute(
                        "UPDATE tickets SET owner = ?, owner_pane = ?, updated_at = ? WHERE id = ?",
                        (target, pane or "", now, tid),
                    )
                    _log_event(
                        conn, proj, tid, "lead_ticket_transfer",
                        actor=actor or prev_lead, role="lead",
                        detail=f"{prev_lead} -> {target}", now=now,
                    )
                    transferred_ids.append(tid)

            open_rows = conn.execute(
                """
                SELECT id, title, size, lane, status, owner, bounces, repro
                FROM tickets
                WHERE project = ? AND status NOT IN ('done', 'cancelled')
                ORDER BY id ASC
                """,
                (proj,),
            ).fetchall()
            open_tickets = [dict(r) for r in open_rows]

            conn.execute(
                """
                UPDATE project_config
                SET lead_agent = ?, lead_pane = ?, lead_assigned_at = ?,
                    lead_handoff_note = ?, updated_at = ?
                WHERE project = ?
                """,
                (target, pane or "", now, (note or "").strip(), now, proj),
            )

            ev_name = "lead_handoff" if prev_lead and prev_lead != target else "lead_assign"
            detail = f"{prev_lead or '(none)'} -> {target}"
            if note:
                detail += f" | {note.strip()}"
            _log_event(
                conn, proj, None, ev_name,
                from_status=prev_lead, to_status=target,
                actor=actor or prev_lead or "user", role="user",
                detail=detail, now=now,
            )
            updated_cfg = _row_dict(
                conn.execute("SELECT * FROM project_config WHERE project = ?", (proj,)).fetchone()
            )
            conn.execute("COMMIT")
            return {
                "project": proj,
                "previous_lead": prev_lead,
                "previous_pane": prev_pane,
                "new_lead": target,
                "new_pane": pane or "",
                "note": (note or "").strip(),
                "transferred_tickets": transferred_ids,
                "open_tickets": open_tickets,
                "config": updated_cfg,
            }
        except Exception:
            conn.execute("ROLLBACK")
            raise


def handoff_lead(cwd, to_agent, pane="", note="", actor="", db=None):
    """Explicit previous-Lead -> new-Lead handoff: enforces current Lead (or user) initiates it."""
    proj = project_root(cwd)
    cfg = get_project_config(cwd, db=db)
    cur_lead = (cfg["lead_agent"] or "").strip()
    if cur_lead and actor and actor != cur_lead and actor != "user":
        raise TicketError(f"only current Lead '{cur_lead}' or 'user' can hand off Lead (got '{actor}')")
    if cur_lead and to_agent.strip() == cur_lead:
        raise TicketError(f"'{cur_lead}' is already the assigned Lead")
    return assign_lead(
        cwd, to_agent, pane=pane, note=note,
        actor=actor or cur_lead or "user", transfer_tickets=True, db=db,
    )


# ---- Ticket CRUD & State Transitions ------------------------------------------------------------

def add_ticket(cwd, title, size="normal", lane="auto", accept="", depends_on=None, assignee="", group="",
               severity="", actor="", role="lead", db=None):
    proj = project_root(cwd)
    clean_title = (title or "").strip()
    if not clean_title:
        raise TicketError("ticket title is required")
    sz = (size or "").strip().lower()
    if sz not in VALID_SIZES:
        raise TicketError(f"invalid size '{size}' (valid: {', '.join(VALID_SIZES)})")
    ln = (lane or "").strip().lower()
    if ln not in VALID_LANES:
        raise TicketError(f"invalid lane '{lane}' (valid: {', '.join(VALID_LANES)})")
    acc = (accept or "").strip()
    if sz in ("normal", "risky") and not acc:
        raise TicketError(f"--accept criteria is required for {sz} tickets")
    clean_assignee = _clean_dev_name(assignee, required=False)
    clean_group = _clean_group_name(group, required=False)
    clean_sev = _clean_severity(severity, required=False)
    r = _require_role(role, ("lead", "user"))

    deps = []
    for d in (depends_on or []):
        try:
            did = int(d)
        except (TypeError, ValueError) as e:
            raise TicketError(f"invalid depends_on ticket id: {d}") from e
        if did <= 0:
            raise TicketError(f"invalid depends_on ticket id: {did}")
        if did not in deps:
            deps.append(did)

    now = time.time()
    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            cfg = _ensure_project_row(conn, proj, now)
            _require_enabled(cfg)
            _require_lead_authority(cfg, r, actor)
            cfg_devs = _row_dict(cfg).get("devs") or []
            if len(cfg_devs) == 1:
                if not clean_assignee:
                    clean_assignee = cfg_devs[0]
            elif len(cfg_devs) > 1 and r == "lead" and not clean_assignee:
                raise TicketError(
                    f"multi-dev project ({', '.join(cfg_devs)}) requires --assignee <dev> on every ticket card"
                )
            for did in deps:
                exists = conn.execute(
                    "SELECT id FROM tickets WHERE id = ? AND project = ?", (did, proj)
                ).fetchone()
                if exists is None:
                    raise TicketError(f"depends_on ticket #{did} not found in this project")
            cur = conn.execute(
                """
                INSERT INTO tickets (
                    project, title, size, lane, status, accept, depends_on,
                    assignee, group_name, severity, created_by, created_at, updated_at
                ) VALUES (?, ?, ?, ?, 'ready', ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    proj, clean_title, sz, ln, acc, json.dumps(deps), clean_assignee, clean_group, clean_sev,
                    actor or "", now, now,
                ),
            )
            tid = cur.lastrowid
            ev_detail = (
                f"size={sz} lane={ln}"
                + (f" severity={clean_sev}" if clean_sev else "")
                + (f" group={clean_group}" if clean_group else "")
                + (f" assignee={clean_assignee}" if clean_assignee else "")
            )
            _log_event(
                conn, proj, tid, "add", from_status="", to_status="ready",
                actor=actor, role=r, detail=ev_detail, now=now,
            )
            row = conn.execute("SELECT * FROM tickets WHERE id = ?", (tid,)).fetchone()
            conn.execute("COMMIT")
            return _row_dict(row)
        except Exception:
            conn.execute("ROLLBACK")
            raise


def set_ticket_group(cwd, ticket_id, group="", actor="", role="lead", db=None):
    """Set or clear the group/epic label on a ticket (empty string = standalone individual ticket; swe/qa refused)."""
    proj = project_root(cwd)
    r = _require_role(role, ("lead", "user"))
    clean_group = _clean_group_name(group, required=False)
    now = time.time()
    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            cfg = _ensure_project_row(conn, proj, now)
            _require_enabled(cfg)
            _require_lead_authority(cfg, r, actor)
            row = conn.execute(
                "SELECT * FROM tickets WHERE id = ? AND project = ?", (int(ticket_id), proj)
            ).fetchone()
            if row is None:
                raise TicketError(f"ticket #{ticket_id} not found")
            prev_grp = row["group_name"] or ""
            conn.execute(
                "UPDATE tickets SET group_name = ?, updated_at = ? WHERE id = ? AND project = ?",
                (clean_group, now, int(ticket_id), proj),
            )
            _log_event(
                conn, proj, int(ticket_id), "group",
                from_status=prev_grp, to_status=clean_group,
                actor=actor, role=r,
                detail=f"group={clean_group or '(individual)'}", now=now,
            )
            updated = conn.execute("SELECT * FROM tickets WHERE id = ?", (int(ticket_id),)).fetchone()
            conn.execute("COMMIT")
            return _row_dict(updated)
        except Exception:
            conn.execute("ROLLBACK")
            raise


def set_ticket_severity(cwd, ticket_id, severity="", actor="", role="lead", db=None):
    """Set or clear ('' = unset) the severity of a ticket (lead or user; swe/qa refused)."""
    proj = project_root(cwd)
    r = _require_role(role, ("lead", "user"))
    clean_sev = _clean_severity(severity, required=False)
    now = time.time()
    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            cfg = _ensure_project_row(conn, proj, now)
            _require_enabled(cfg)
            _require_lead_authority(cfg, r, actor)
            row = conn.execute(
                "SELECT * FROM tickets WHERE id = ? AND project = ?", (int(ticket_id), proj)
            ).fetchone()
            if row is None:
                raise TicketError(f"ticket #{ticket_id} not found")
            prev_sev = row["severity"] or ""
            conn.execute(
                "UPDATE tickets SET severity = ?, updated_at = ? WHERE id = ? AND project = ?",
                (clean_sev, now, int(ticket_id), proj),
            )
            _log_event(
                conn, proj, int(ticket_id), "severity",
                from_status=prev_sev, to_status=clean_sev,
                actor=actor, role=r,
                detail=f"severity={clean_sev or '(unset)'}", now=now,
            )
            updated = conn.execute("SELECT * FROM tickets WHERE id = ?", (int(ticket_id),)).fetchone()
            conn.execute("COMMIT")
            return _row_dict(updated)
        except Exception:
            conn.execute("ROLLBACK")
            raise


def assign_ticket(cwd, ticket_id, assignee="", actor="", role="lead", db=None):
    """Set or clear the developer/owner assignee label on any ticket card (lead or user; swe/qa refused)."""
    proj = project_root(cwd)
    r = _require_role(role, ("lead", "user"))
    clean_assignee = _clean_dev_name(assignee, required=False)
    now = time.time()
    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            cfg = _ensure_project_row(conn, proj, now)
            _require_enabled(cfg)
            _require_lead_authority(cfg, r, actor)
            row = conn.execute(
                "SELECT * FROM tickets WHERE id = ? AND project = ?", (int(ticket_id), proj)
            ).fetchone()
            if row is None:
                raise TicketError(f"ticket #{ticket_id} not found")
            prev_asg = row["assignee"] or ""
            conn.execute(
                "UPDATE tickets SET assignee = ?, updated_at = ? WHERE id = ? AND project = ?",
                (clean_assignee, now, int(ticket_id), proj),
            )
            _log_event(
                conn, proj, int(ticket_id), "assign",
                from_status=prev_asg, to_status=clean_assignee,
                actor=actor, role=r,
                detail=f"assignee={clean_assignee or '(unassigned)'}", now=now,
            )
            updated = conn.execute("SELECT * FROM tickets WHERE id = ?", (int(ticket_id),)).fetchone()
            conn.execute("COMMIT")
            return _row_dict(updated)
        except Exception:
            conn.execute("ROLLBACK")
            raise


def list_tickets(cwd, status=None, assignee=None, group=None, individual=False, severity=None, db=None):
    proj = project_root(cwd)
    where = ["project = ?"]
    params = [proj]
    if severity is not None and str(severity).strip() != "":
        sev_raw = str(severity).strip()
        where.append("severity = ?")
        params.append("" if sev_raw.lower() in SEVERITY_UNSET_ALIASES else _clean_severity(sev_raw, required=True))
    if status:
        st = _normalize_status(status)
        where.append("status = ?")
        params.append(st)
    if assignee is not None and str(assignee).strip() != "":
        asg_raw = str(assignee).strip()
        if asg_raw.lower() in ("unassigned", "none", "-"):
            where.append("assignee = ''")
        else:
            where.append("LOWER(assignee) = LOWER(?)")
            params.append(asg_raw)
    if individual:
        where.append("group_name = ''")
    elif group is not None and str(group).strip() != "":
        grp_raw = str(group).strip()
        if grp_raw.lower() in _INDIVIDUAL_GROUP_ALIASES:
            where.append("group_name = ''")
        else:
            where.append("LOWER(group_name) = LOWER(?)")
            params.append(grp_raw)
    sql = f"SELECT * FROM tickets WHERE {' AND '.join(where)} ORDER BY id ASC"
    with _connect(db) as conn:
        rows = conn.execute(sql, tuple(params)).fetchall()
        return [_row_dict(r) for r in rows]


def _summarize_group_rows(rows, include_cancelled=False):
    """Aggregate group progress (done/total/open/by-status) plus standalone individual summary."""
    by_low = {}
    order = []
    indiv = {
        "name": "", "total": 0, "done": 0, "open": 0, "cancelled": 0,
        "counts": {s: 0 for s in VALID_STATUSES}, "ticket_ids": [],
    }
    for r in rows:
        st = r["status"]
        if st == "cancelled" and not include_cancelled:
            continue
        raw_g = (r["group_name"] or "").strip()
        if not raw_g:
            bucket = indiv
        else:
            low = raw_g.lower()
            bucket = by_low.get(low)
            if bucket is None:
                bucket = {
                    "name": raw_g, "total": 0, "done": 0, "open": 0, "cancelled": 0,
                    "counts": {s: 0 for s in VALID_STATUSES}, "ticket_ids": [],
                }
                by_low[low] = bucket
                order.append(low)
        bucket["total"] += 1
        bucket["counts"][st] = bucket["counts"].get(st, 0) + 1
        if st == "done":
            bucket["done"] += 1
        elif st == "cancelled":
            bucket["cancelled"] += 1
        else:
            bucket["open"] += 1
        bucket["ticket_ids"].append(int(r["id"]))
    groups = [by_low[k] for k in order]
    groups.sort(key=lambda g: (0 if g["open"] > 0 else 1, g["name"].lower()))
    return {"groups": groups, "individual": indiv}


def list_groups(cwd, include_cancelled=False, db=None):
    """Return progress summary for all named ticket groups plus standalone individual tickets."""
    proj = project_root(cwd)
    with _connect(db) as conn:
        rows = conn.execute(
            "SELECT id, status, group_name FROM tickets WHERE project = ? ORDER BY id ASC",
            (proj,),
        ).fetchall()
    res = _summarize_group_rows(rows, include_cancelled=include_cancelled)
    res["project"] = proj
    return res


def resolve_group_ticket_ids(cwd, group_name, statuses=None, exclude_terminal=True, db=None):
    """Resolve ordered ticket IDs in a named group (or standalone individual tickets); raises if empty."""
    raw = str(group_name or "").strip()
    if not raw:
        raise TicketError("group name is required")
    is_indiv = raw.lower() in _INDIVIDUAL_GROUP_ALIASES
    rows = list_tickets(cwd, group=None if is_indiv else raw, individual=is_indiv, db=db)
    allowed = {_normalize_status(s) for s in statuses} if statuses else None
    tids = []
    for t in rows:
        if allowed is not None:
            if t["status"] not in allowed:
                continue
        elif exclude_terminal and t["status"] in TERMINAL_STATUSES:
            continue
        tids.append(int(t["id"]))
    if not tids:
        lbl = "individual tickets" if is_indiv else f"group '{raw}'"
        if allowed is not None:
            st_lbl = ",".join(sorted(allowed))
            raise TicketError(f"no {st_lbl} tickets found in {lbl}")
        raise TicketError(f"no active tickets found in {lbl}")
    return tids


def get_ticket(cwd, ticket_id, db=None):
    proj = project_root(cwd)
    with _connect(db) as conn:
        row = conn.execute(
            "SELECT * FROM tickets WHERE id = ? AND project = ?", (int(ticket_id), proj)
        ).fetchone()
        if row is None:
            raise TicketError(f"ticket #{ticket_id} not found")
        return _row_dict(row)


def list_events(cwd, ticket_id=None, limit=50, db=None):
    proj = project_root(cwd)
    cap = max(1, min(int(limit), 500))
    with _connect(db) as conn:
        if ticket_id is not None:
            rows = conn.execute(
                "SELECT * FROM ticket_events WHERE project = ? AND ticket_id = ? ORDER BY id ASC LIMIT ?",
                (proj, int(ticket_id), cap),
            ).fetchall()
        else:
            rows = conn.execute(
                "SELECT * FROM ticket_events WHERE project = ? ORDER BY id DESC LIMIT ?",
                (proj, cap),
            ).fetchall()
        return [dict(r) for r in rows]


def status_summary(cwd, db=None):
    proj = project_root(cwd)
    cfg = get_project_config(cwd, db=db)
    counts = {s: 0 for s in VALID_STATUSES}
    with _connect(db) as conn:
        rows = conn.execute(
            "SELECT id, status, group_name FROM tickets WHERE project = ? ORDER BY id ASC",
            (proj,),
        ).fetchall()
        for r in rows:
            counts[r["status"]] = counts.get(r["status"], 0) + 1
    gs = _summarize_group_rows(rows, include_cancelled=False)
    return {
        "project": proj,
        "enabled": cfg["enabled"],
        "lead_agent": cfg["lead_agent"],
        "lead_pane": cfg["lead_pane"],
        "gate_cmd": cfg["gate_cmd"],
        "sec_targets": cfg.get("sec_targets") or [],
        "auto_approve": bool(cfg.get("auto_approve")),
        "auto_approve_source": cfg.get("auto_approve_source") or "project",
        "devs": cfg.get("devs") or [],
        "groups": [
            {"name": g["name"], "done": g["done"], "total": g["total"], "open": g["open"]}
            for g in gs["groups"]
        ],
        "individual": {
            "done": gs["individual"]["done"],
            "total": gs["individual"]["total"],
            "open": gs["individual"]["open"],
        },
        "counts": counts,
    }


def claim_ticket(cwd, ticket_id, owner, pane="", role="swe", db=None):
    """Atomically claim a ready ticket (checks deps + <=1 active UI ticket per project)."""
    proj = project_root(cwd)
    own = (owner or "").strip()
    if not own:
        raise TicketError("claim requires --owner (agent name)")
    r = _require_role(role, ("swe", "lead"))
    now = time.time()
    need_ui_baseline = False
    with _connect(db) as conn:
        pre = conn.execute(
            "SELECT lane, size, status, test_baseline FROM tickets WHERE id = ? AND project = ?",
            (int(ticket_id), proj),
        ).fetchone()
        if (
            pre is not None
            and pre["status"] == "ready"
            and pre["lane"] == "ui"
            and pre["size"] in ("normal", "risky")
            and not pre["test_baseline"]
        ):
            need_ui_baseline = True
    ui_baseline = _capture_ui_test_baseline(cwd) if need_ui_baseline else ""
    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            cfg = _ensure_project_row(conn, proj, now)
            _require_enabled(cfg)
            _require_lead_authority(cfg, r, own)
            row = conn.execute(
                "SELECT * FROM tickets WHERE id = ? AND project = ?", (int(ticket_id), proj)
            ).fetchone()
            if row is None:
                raise TicketError(f"ticket #{ticket_id} not found")
            if row["status"] != "ready":
                raise TicketError(f"ticket #{ticket_id} cannot be claimed from status '{row['status']}'")

            deps = json.loads(row["depends_on"] or "[]")
            for did in deps:
                dep = conn.execute(
                    "SELECT id, status FROM tickets WHERE id = ? AND project = ?", (did, proj)
                ).fetchone()
                if dep is None or dep["status"] != "done":
                    st = dep["status"] if dep else "missing"
                    raise TicketError(f"ticket #{ticket_id} blocked by unfinished dependency #{did} ({st})")

            if row["lane"] == "ui":
                active_ui = conn.execute(
                    """
                    SELECT id, status, owner FROM tickets
                    WHERE project = ? AND lane = 'ui' AND id != ?
                      AND status IN ('doing', 'qa', 'wait_user')
                    LIMIT 1
                    """,
                    (proj, int(ticket_id)),
                ).fetchone()
                if active_ui is not None:
                    raise TicketError(
                        f"UI lane busy: ticket #{active_ui['id']} ({active_ui['status']}, owner={active_ui['owner']}) holds the main tree"
                    )

            cur = conn.execute(
                """
                UPDATE tickets
                SET status = 'doing', owner = ?, owner_pane = ?, claimed_at = ?,
                    test_baseline = CASE WHEN test_baseline = '' THEN ? ELSE test_baseline END,
                    updated_at = ?
                WHERE id = ? AND project = ? AND status = 'ready'
                """,
                (own, pane or "", now, ui_baseline, now, int(ticket_id), proj),
            )
            if cur.rowcount != 1:
                raise TicketError(f"ticket #{ticket_id} was claimed concurrently")

            _log_event(
                conn, proj, int(ticket_id), "claim",
                from_status="ready", to_status="doing",
                actor=own, role=r, detail=f"pane={pane}" if pane else "", now=now,
            )
            updated = conn.execute("SELECT * FROM tickets WHERE id = ?", (int(ticket_id),)).fetchone()
            conn.execute("COMMIT")
            res = _row_dict(updated)
        except Exception:
            conn.execute("ROLLBACK")
            raise
    if pane or os.environ.get("TMUX_PANE"):
        _set_qa_wait_status(
            pane or os.environ.get("TMUX_PANE"),
            f"waiting for SWE #{int(ticket_id)}",
            proj=proj,
        )
    return res


def release_ticket(cwd, ticket_id, actor="", role="swe", reason="", db=None):
    proj = project_root(cwd)
    r = _require_role(role, ("swe", "lead", "user"))
    now = time.time()
    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            cfg = _ensure_project_row(conn, proj, now)
            _require_enabled(cfg)
            _require_lead_authority(cfg, r, actor)
            row = conn.execute(
                "SELECT * FROM tickets WHERE id = ? AND project = ?", (int(ticket_id), proj)
            ).fetchone()
            if row is None:
                raise TicketError(f"ticket #{ticket_id} not found")
            if row["status"] != "doing":
                raise TicketError(f"ticket #{ticket_id} cannot be released from status '{row['status']}'")
            if r == "swe" and actor and row["owner"] and actor != row["owner"]:
                raise TicketError(f"SWE '{actor}' cannot release ticket owned by '{row['owner']}'")
            conn.execute(
                """
                UPDATE tickets
                SET status = 'ready', owner = '', owner_pane = '', claimed_at = 0, updated_at = ?
                WHERE id = ? AND project = ?
                """,
                (now, int(ticket_id), proj),
            )
            _log_event(
                conn, proj, int(ticket_id), "release",
                from_status="doing", to_status="ready",
                actor=actor, role=r, detail=reason or "", now=now,
            )
            updated = conn.execute("SELECT * FROM tickets WHERE id = ?", (int(ticket_id),)).fetchone()
            conn.execute("COMMIT")
            return _row_dict(updated)
        except Exception:
            conn.execute("ROLLBACK")
            raise


def reclaim_ticket(cwd, ticket_id, actor="", role="lead", is_pane_alive=None, db=None):
    """Reclaim a doing ticket whose owner_pane is confirmed dead."""
    proj = project_root(cwd)
    r = _require_role(role, ("lead", "user"))
    checker = is_pane_alive or default_is_pane_alive
    now = time.time()
    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            cfg = _ensure_project_row(conn, proj, now)
            _require_enabled(cfg)
            _require_lead_authority(cfg, r, actor)
            row = conn.execute(
                "SELECT * FROM tickets WHERE id = ? AND project = ?", (int(ticket_id), proj)
            ).fetchone()
            if row is None:
                raise TicketError(f"ticket #{ticket_id} not found")
            if row["status"] != "doing":
                raise TicketError(f"ticket #{ticket_id} is '{row['status']}', not 'doing'")
            pane = (row["owner_pane"] or "").strip()
            if not pane:
                raise TicketError(f"ticket #{ticket_id} has no owner_pane recorded; use release instead")
            if checker(pane):
                raise TicketError(f"owner pane {pane} ({row['owner']}) is still alive; cannot reclaim")
            prev_owner = row["owner"]
            conn.execute(
                """
                UPDATE tickets
                SET status = 'ready', owner = '', owner_pane = '', claimed_at = 0, updated_at = ?
                WHERE id = ? AND project = ?
                """,
                (now, int(ticket_id), proj),
            )
            _log_event(
                conn, proj, int(ticket_id), "reclaim",
                from_status="doing", to_status="ready",
                actor=actor, role=r, detail=f"dead pane {pane} (was {prev_owner})", now=now,
            )
            updated = conn.execute("SELECT * FROM tickets WHERE id = ?", (int(ticket_id),)).fetchone()
            conn.execute("COMMIT")
            return _row_dict(updated)
        except Exception:
            conn.execute("ROLLBACK")
            raise


def _next_status_after_gate(size, lane, auto_approve=False):
    """Single routing table (S6): trivial skips QA; ui/risky route via wait_user unless auto_approve is on."""
    if size == "trivial":
        return "done" if (lane != "ui" or auto_approve) else "wait_user"
    return "qa"


def _next_status_after_qa_pass(size, lane, auto_approve=False):
    """Single routing table (S6) for qa-pass; auto_approve completes directly to done after QA + sec-check."""
    if auto_approve:
        return "done"
    if lane == "ui" or size == "risky":
        return "wait_user"
    return "passed"


def ready_qa(cwd, ticket_id, actor="", role="swe", workdir=None, gate_runner=None, db=None):
    """Run fail-closed gate, enforce lane invariants, and advance ticket out of doing."""
    proj = project_root(cwd)
    wdir = os.path.realpath(os.path.expanduser(workdir or cwd))
    r = _require_role(role, ("swe", "lead"))
    runner = gate_runner or run_gate
    now = time.time()

    # Phase 1: Validate preconditions before executing external gate command
    with _connect(db) as conn:
        cfg = _ensure_project_row(conn, proj, now)
        _require_enabled(cfg)
        _require_lead_authority(cfg, r, actor)
        gate_cmd = (cfg["gate_cmd"] or "").strip()
        if not gate_cmd:
            raise TicketError("fail-closed: no gate command configured (run 'afc-ticket set-gate \"<cmd>\"')")
        row = conn.execute(
            "SELECT * FROM tickets WHERE id = ? AND project = ?", (int(ticket_id), proj)
        ).fetchone()
        if row is None:
            raise TicketError(f"ticket #{ticket_id} not found")
        if row["status"] != "doing":
            raise TicketError(f"ticket #{ticket_id} must be 'doing' for ready-qa (is '{row['status']}')")
        if r == "swe" and actor and row["owner"] and actor != row["owner"]:
            raise TicketError(f"SWE '{actor}' does not own ticket #{ticket_id} (owner='{row['owner']}')")
        if row["gate_runs"] >= MAX_GATE_RUNS:
            raise TicketError(f"ticket #{ticket_id} already exhausted {MAX_GATE_RUNS} gate runs")
        lane = row["lane"]
        size = row["size"]
        test_baseline = row["test_baseline"] or ""

    # Lane invariants checked before committing state change
    commit_sha = ""
    tree_fp = ""
    if lane == "ui":
        tree_fp = compute_tree_fingerprint(wdir)
        if size in ("normal", "risky"):
            _verify_ui_unit_test(wdir, size, baseline_raw=test_baseline)
    else:
        dirty = _git_status_entries(wdir)
        if dirty:
            raise TicketError("auto lane requires a clean working tree (commit changes before ready-qa)")
        commit_sha = _git_head_sha(wdir)
        if size in ("normal", "risky"):
            changed = _git_head_changed_files(wdir)
            if not _has_test_file(changed):
                raise TicketError(
                    f"auto lane {size} ticket requires a test file in HEAD commit diff (files: {', '.join(changed[:8]) or 'none'})"
                )

    # Phase 2: Execute gate command outside DB lock
    rc, tail = runner(gate_cmd, wdir)
    now2 = time.time()

    # Phase 3: Record gate run & transition atomically
    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            row = conn.execute(
                "SELECT * FROM tickets WHERE id = ? AND project = ?", (int(ticket_id), proj)
            ).fetchone()
            if row is None or row["status"] != "doing":
                raise TicketError(f"ticket #{ticket_id} state changed during gate run")
            new_runs = int(row["gate_runs"]) + 1
            if rc != 0:
                if new_runs >= MAX_GATE_RUNS:
                    conn.execute(
                        """
                        UPDATE tickets
                        SET status = 'blocked', gate_runs = ?, repro = ?, updated_at = ?
                        WHERE id = ? AND project = ?
                        """,
                        (new_runs, f"gate failed ({new_runs}/{MAX_GATE_RUNS}): {tail}", now2, int(ticket_id), proj),
                    )
                    _log_event(
                        conn, proj, int(ticket_id), "gate_fail_blocked",
                        from_status="doing", to_status="blocked",
                        actor=actor, role=r, detail=f"rc={rc} run={new_runs}/{MAX_GATE_RUNS}: {tail}", now=now2,
                    )
                    conn.execute("COMMIT")
                    raise TicketError(f"gate failed {new_runs}/{MAX_GATE_RUNS} (rc={rc}); ticket #{ticket_id} moved to blocked")
                conn.execute(
                    "UPDATE tickets SET gate_runs = ?, updated_at = ? WHERE id = ? AND project = ?",
                    (new_runs, now2, int(ticket_id), proj),
                )
                _log_event(
                    conn, proj, int(ticket_id), "gate_fail",
                    from_status="doing", to_status="doing",
                    actor=actor, role=r, detail=f"rc={rc} run={new_runs}/{MAX_GATE_RUNS}: {tail}", now=now2,
                )
                conn.execute("COMMIT")
                raise TicketError(f"gate failed (rc={rc}, attempt {new_runs}/{MAX_GATE_RUNS}): {tail}")

            cfg_now = _ensure_project_row(conn, proj, now2)
            auto_app = _effective_auto_approve(cfg_now)
            target_status = _next_status_after_gate(size, lane, auto_approve=auto_app)
            # A newly gated revision needs its own security review: an earlier one covered other code.
            conn.execute(
                """
                UPDATE tickets
                SET status = ?, gate_runs = ?, commit_sha = ?, tree_fp = ?,
                    sec_checked = 0, sec_notes = '', updated_at = ?
                WHERE id = ? AND project = ?
                """,
                (target_status, new_runs, commit_sha, tree_fp, now2, int(ticket_id), proj),
            )
            _log_event(
                conn, proj, int(ticket_id), "ready_qa",
                from_status="doing", to_status=target_status,
                actor=actor, role=r,
                detail=f"gate=pass run={new_runs}/{MAX_GATE_RUNS} fp={tree_fp[:12] if tree_fp else commit_sha[:12]}"
                       + _review_cleared_note(row),
                now=now2,
            )
            if target_status == "done" and lane == "ui" and auto_app:
                _log_event(
                    conn, proj, int(ticket_id), "auto_approve",
                    from_status="doing", to_status="done",
                    actor="auto", role="lead", detail="auto-approved trivial UI fix after gate", now=now2,
                )
            updated = conn.execute("SELECT * FROM tickets WHERE id = ?", (int(ticket_id),)).fetchone()
            conn.execute("COMMIT")
            res = _row_dict(updated)
        except Exception:
            if conn.in_transaction:
                conn.execute("ROLLBACK")
            raise
    if res["status"] == "qa":
        _auto_handoff_notify(cwd, res, _qa_handoff_target(), note=f"gate passed by {actor or 'swe'}", db=db)
    elif res["status"] == "wait_user":
        _auto_handoff_notify(cwd, res, "lead", note="trivial UI fix gated; ready for user preview", db=db)
    elif res["status"] == "done":
        _auto_handoff_notify(cwd, res, "lead", note=f"trivial ticket auto-approved after gate by {actor or 'swe'}", db=db)
    return res


def inline_fix(cwd, ticket_id, actor="", role="lead", workdir=None, gate_runner=None, db=None):
    """Bounded Lead inline fix (E2a): trivial only, <=1 file, <=10 lines, non-risky path, gate exit 0."""
    proj = project_root(cwd)
    wdir = os.path.realpath(os.path.expanduser(workdir or cwd))
    r = _require_role(role, ("lead",))
    runner = gate_runner or run_gate
    now = time.time()

    with _connect(db) as conn:
        cfg = _ensure_project_row(conn, proj, now)
        _require_enabled(cfg)
        _require_lead_authority(cfg, r, actor)
        gate_cmd = (cfg["gate_cmd"] or "").strip()
        if not gate_cmd:
            raise TicketError("fail-closed: no gate command configured (run 'afc-ticket set-gate \"<cmd>\"')")
        row = conn.execute(
            "SELECT * FROM tickets WHERE id = ? AND project = ?", (int(ticket_id), proj)
        ).fetchone()
        if row is None:
            raise TicketError(f"ticket #{ticket_id} not found")
        if row["status"] not in ("ready", "doing"):
            raise TicketError(f"inline-fix requires status ready/doing (is '{row['status']}')")
        if row["size"] != "trivial":
            raise TicketError("Lead inline-fix refused: only 'trivial' tickets allowed; route to SWE")
        lane = row["lane"]
        auto_app = _effective_auto_approve(cfg)

    files, total_lines = _working_tree_diff_stats(wdir)
    if not files:
        raise TicketError("Lead inline-fix refused: no diff found in working tree")
    if len(files) > MAX_INLINE_FILES:
        raise TicketError(
            f"Lead inline-fix refused: {len(files)} files changed (limit <= {MAX_INLINE_FILES}); route to SWE"
        )
    if total_lines > MAX_INLINE_LINES:
        raise TicketError(
            f"Lead inline-fix refused: {total_lines} lines changed (limit <= {MAX_INLINE_LINES}); route to SWE"
        )
    if RISKY_PATH_RE.search(files[0]):
        raise TicketError(f"Lead inline-fix refused: risky path '{files[0]}'; route to SWE")

    rc, tail = runner(gate_cmd, wdir)
    if rc != 0:
        raise TicketError(f"Lead inline-fix refused: gate failed (rc={rc}): {tail}")

    tree_fp = compute_tree_fingerprint(wdir) if lane == "ui" else ""
    target_status = "done" if (lane != "ui" or auto_app) else "wait_user"
    now2 = time.time()

    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            row = conn.execute(
                "SELECT * FROM tickets WHERE id = ? AND project = ?", (int(ticket_id), proj)
            ).fetchone()
            if row is None or row["status"] not in ("ready", "doing"):
                raise TicketError(f"ticket #{ticket_id} state changed during inline-fix")
            if lane == "ui":
                active_ui = conn.execute(
                    """
                    SELECT id FROM tickets
                    WHERE project = ? AND lane = 'ui' AND id != ?
                      AND status IN ('doing', 'qa', 'wait_user')
                    LIMIT 1
                    """,
                    (proj, int(ticket_id)),
                ).fetchone()
                if active_ui is not None:
                    raise TicketError(f"UI lane busy: ticket #{active_ui['id']} holds the main tree")
            prev_st = row["status"]
            conn.execute(
                """
                UPDATE tickets
                SET status = ?, owner = ?, gate_runs = gate_runs + 1, tree_fp = ?, updated_at = ?
                WHERE id = ? AND project = ?
                """,
                (target_status, actor or row["owner"], tree_fp, now2, int(ticket_id), proj),
            )
            _log_event(
                conn, proj, int(ticket_id), "inline_fix",
                from_status=prev_st, to_status=target_status,
                actor=actor, role=r, detail=f"file={files[0]} lines={total_lines}", now=now2,
            )
            updated = conn.execute("SELECT * FROM tickets WHERE id = ?", (int(ticket_id),)).fetchone()
            conn.execute("COMMIT")
            return _row_dict(updated)
        except Exception:
            conn.execute("ROLLBACK")
            raise


def _normalize_target_host(raw):
    """Extract normalized lowercase host from a URL, host:port, or bare host/IP."""
    s = (raw or "").strip().lower()
    if not s:
        return ""
    if "://" in s:
        s = s.split("://", 1)[1]
    s = s.split("/", 1)[0].split("?", 1)[0].split("#", 1)[0]
    if "@" in s:
        s = s.rsplit("@", 1)[1]
    if s.startswith("["):
        return s.split("]", 1)[0].lstrip("[")
    return s.split(":", 1)[0]


def _validate_target(raw):
    t = (raw or "").strip()
    if not t or "*" in t or any(c.isspace() for c in t):
        raise TicketError(f"invalid security target '{raw}' (no spaces or wildcards allowed)")
    host = _normalize_target_host(t)
    if not host or not re.match(r"^[a-z0-9._:-]+$", host):
        raise TicketError(f"invalid security target host in '{raw}'")
    return t


def is_target_allowed(target, allowed_targets):
    """Allow local/localhost/127.0.0.1/::1 or hosts explicitly listed in project sec_targets."""
    host = _normalize_target_host(target)
    if not host:
        return False
    if host in ("local", "localhost", "127.0.0.1", "::1"):
        return True
    allowed_hosts = {_normalize_target_host(a) for a in (allowed_targets or [])}
    return host in allowed_hosts


def set_sec_targets(cwd, targets, clear=False, actor="user", db=None):
    """Configure per-project allowlisted owned domains/IPs for QA White-Hat security probes."""
    proj = project_root(cwd)
    if clear:
        cleaned = []
    else:
        cleaned = []
        for raw in (targets or []):
            t = _validate_target(raw)
            if t not in cleaned:
                cleaned.append(t)
        if not cleaned:
            raise TicketError("provide at least one target or pass --clear")
    now = time.time()
    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            _ensure_project_row(conn, proj, now)
            conn.execute(
                "UPDATE project_config SET sec_targets = ?, updated_at = ? WHERE project = ?",
                (json.dumps(cleaned), now, proj),
            )
            _log_event(
                conn, proj, None, "set_targets", actor=actor, role="user",
                detail=", ".join(cleaned) if cleaned else "(cleared)", now=now,
            )
            row = conn.execute("SELECT * FROM project_config WHERE project = ?", (proj,)).fetchone()
            conn.execute("COMMIT")
            return _row_dict(row)
        except Exception:
            conn.execute("ROLLBACK")
            raise


def _review_cleared_note(row):
    """Event text that keeps a cleared security review in the history ('' when there was none)."""
    if not row["sec_checked"]:
        return ""
    return f" | previous security review cleared: {row['sec_notes'] or '(no note)'}"


def sec_check(cwd, ticket_id, target, note, actor="", role="lead", db=None):
    """Record a White-Hat security check by Lead (or legacy QA) against an explicitly allowlisted owned target."""
    proj = project_root(cwd)
    r = _require_role(role, ("lead", "qa"))
    tgt = _validate_target(target)
    clean_note = (note or "").strip()
    if not clean_note:
        raise TicketError("sec-check requires --note summarizing verified security checks")
    now = time.time()
    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            cfg = _ensure_project_row(conn, proj, now)
            _require_enabled(cfg)
            _require_lead_authority(cfg, r, actor)
            allowed = json.loads(cfg["sec_targets"] or "[]")
            if not is_target_allowed(tgt, allowed):
                raise TicketError(
                    f"target '{tgt}' is NOT in project sec_targets allowlist (run 'afc-ticket set-targets <host>')"
                )
            row = conn.execute(
                "SELECT * FROM tickets WHERE id = ? AND project = ?", (int(ticket_id), proj)
            ).fetchone()
            if row is None:
                raise TicketError(f"ticket #{ticket_id} not found")
            if row["status"] != "qa":
                raise TicketError(f"ticket #{ticket_id} must be 'qa' for sec-check (is '{row['status']}')")
            conn.execute(
                "UPDATE tickets SET sec_checked = 1, sec_notes = ?, updated_at = ? WHERE id = ? AND project = ?",
                (f"[{tgt}] {clean_note}", now, int(ticket_id), proj),
            )
            _log_event(
                conn, proj, int(ticket_id), "sec_check",
                from_status="qa", to_status="qa",
                actor=actor, role=r, detail=f"target={tgt}: {clean_note}", now=now,
            )
            updated = conn.execute("SELECT * FROM tickets WHERE id = ?", (int(ticket_id),)).fetchone()
            conn.execute("COMMIT")
            return _row_dict(updated)
        except Exception:
            conn.execute("ROLLBACK")
            raise


def qa_pass(cwd, ticket_id, actor="", role="lead", workdir=None, note="", sec_target="", sec_note="", db=None):
    proj = project_root(cwd)
    wdir = os.path.realpath(os.path.expanduser(workdir or cwd))
    r = _require_role(role, ("lead", "qa"))
    now = time.time()

    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            cfg = _ensure_project_row(conn, proj, now)
            _require_enabled(cfg)
            _require_lead_authority(cfg, r, actor)
            row = conn.execute(
                "SELECT * FROM tickets WHERE id = ? AND project = ?", (int(ticket_id), proj)
            ).fetchone()
            if row is None:
                raise TicketError(f"ticket #{ticket_id} not found")
            if row["status"] != "qa":
                raise TicketError(f"ticket #{ticket_id} must be 'qa' for qa-pass (is '{row['status']}')")
            norm_actor = (actor or "").strip().lstrip("@").lower()
            norm_owner = (row["owner"] or "").strip().lstrip("@").lower()
            cur_pane = (os.environ.get("TMUX_PANE") or "").strip()
            owner_pane = (row["owner_pane"] or "").strip()
            if (norm_actor and norm_owner and norm_actor == norm_owner) or (
                not norm_actor and cur_pane and owner_pane and cur_pane == owner_pane
            ):
                who_lbl = actor or cur_pane
                raise TicketError(
                    f"self-QA refused: '{who_lbl}' owns ticket #{ticket_id} (cannot qa-pass own work)"
                )
            if row["lane"] == "ui":
                live_fp = compute_tree_fingerprint(wdir)
                if not row["tree_fp"] or live_fp != row["tree_fp"]:
                    raise TicketError(
                        f"UI tree fingerprint drifted since ready-qa (pinned={row['tree_fp'][:12]}, live={live_fp[:12]}); re-gate required"
                    )
            sec_done = bool(row["sec_checked"])
            sec_notes = row["sec_notes"] or ""
            if (sec_note or "").strip():
                tgt = _validate_target(sec_target)
                allowed = json.loads(cfg["sec_targets"] or "[]")
                if not is_target_allowed(tgt, allowed):
                    raise TicketError(
                        f"target '{tgt}' is NOT in project sec_targets allowlist (run 'afc-ticket set-targets <host>')"
                    )
                sec_done = True
                sec_notes = f"[{tgt}] {sec_note.strip()}"
            if row["size"] == "risky" and not sec_done:
                raise TicketError(
                    f"risky ticket #{ticket_id} requires White-Hat security check first (run 'afc-ticket sec-check {ticket_id} --target <host> --note \"...\"')"
                )
            auto_app = _effective_auto_approve(cfg)
            target = _next_status_after_qa_pass(row["size"], row["lane"], auto_approve=auto_app)
            conn.execute(
                "UPDATE tickets SET status = ?, sec_checked = ?, sec_notes = ?, updated_at = ? WHERE id = ? AND project = ?",
                (target, 1 if sec_done else 0, sec_notes, now, int(ticket_id), proj),
            )
            _log_event(
                conn, proj, int(ticket_id), "qa_pass",
                from_status="qa", to_status=target,
                actor=actor, role=r, detail=note or (sec_notes if sec_done else ""), now=now,
            )
            if auto_app and target == "done":
                _log_event(
                    conn, proj, int(ticket_id), "auto_approve",
                    from_status="qa", to_status="done",
                    actor="auto", role="lead", detail="auto-approved after QA pass", now=now,
                )
            ready_ids = [
                int(x["id"]) for x in conn.execute(
                    "SELECT id FROM tickets WHERE project = ? AND status = 'ready' ORDER BY id ASC LIMIT 8",
                    (proj,),
                ).fetchall()
            ]
            updated = conn.execute("SELECT * FROM tickets WHERE id = ?", (int(ticket_id),)).fetchone()
            conn.execute("COMMIT")
            res = _row_dict(updated)
        except Exception:
            conn.execute("ROLLBACK")
            raise
    _set_qa_wait_status(os.environ.get("TMUX_PANE") or "", "", proj=proj)
    lead_note = note or (sec_notes if sec_done else "QA passed")
    if res["status"] == "done" and ready_ids:
        lead_note = f"{lead_note} | Ready queue: {', '.join('#' + str(i) for i in ready_ids)}"
    if r == "qa":
        _auto_handoff_notify(cwd, res, "lead", note=lead_note, db=db)
    return res


def qa_fail(cwd, ticket_id, repro, actor="", role="lead", is_sec=False, db=None):
    proj = project_root(cwd)
    r = _require_role(role, ("lead", "qa"))
    rep = (repro or "").strip()
    if not rep:
        raise TicketError("qa-fail requires --repro (no repro, no bounce)")
    stored_rep = f"[SEC] {rep}" if is_sec else rep
    now = time.time()

    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            cfg = _ensure_project_row(conn, proj, now)
            _require_enabled(cfg)
            _require_lead_authority(cfg, r, actor)
            row = conn.execute(
                "SELECT * FROM tickets WHERE id = ? AND project = ?", (int(ticket_id), proj)
            ).fetchone()
            if row is None:
                raise TicketError(f"ticket #{ticket_id} not found")
            if row["status"] != "qa":
                raise TicketError(f"ticket #{ticket_id} must be 'qa' for qa-fail (is '{row['status']}')")
            new_bounces = int(row["bounces"]) + 1
            if new_bounces > MAX_BOUNCES:
                target = "blocked"
                ev = "qa_sec_fail_blocked" if is_sec else "qa_fail_blocked"
            else:
                target = "ready"
                ev = "qa_sec_fail" if is_sec else "qa_fail"
            conn.execute(
                """
                UPDATE tickets
                SET status = ?, bounces = ?, gate_runs = 0, owner = '', owner_pane = '',
                    claimed_at = 0, repro = ?, sec_checked = 0, sec_notes = '', updated_at = ?
                WHERE id = ? AND project = ?
                """,
                (target, new_bounces, stored_rep, now, int(ticket_id), proj),
            )
            _log_event(
                conn, proj, int(ticket_id), ev,
                from_status="qa", to_status=target,
                actor=actor, role=r, detail=f"bounce={new_bounces}/{MAX_BOUNCES}: {stored_rep}", now=now,
            )
            updated = conn.execute("SELECT * FROM tickets WHERE id = ?", (int(ticket_id),)).fetchone()
            conn.execute("COMMIT")
            res = _row_dict(updated)
        except Exception:
            conn.execute("ROLLBACK")
            raise
    _set_qa_wait_status(os.environ.get("TMUX_PANE") or "", "", proj=proj)
    if res["status"] == "blocked":
        if r == "qa":
            _auto_handoff_notify(cwd, res, "lead", note=f"QA bounce cap reached: {stored_rep}", db=db)
    else:
        _auto_handoff_notify(cwd, res, "swe", note=f"QA bounce {new_bounces}/{MAX_BOUNCES}: {stored_rep}", db=db)
    return res


def approve_ticket(cwd, ticket_id, actor="", role="lead", workdir=None, note="", db=None):
    """Approve a ticket in wait_user or passed (Option A: lead or user only; swe/qa refused)."""
    proj = project_root(cwd)
    wdir = os.path.realpath(os.path.expanduser(workdir or cwd))
    r = _require_role(role, ("lead", "user"))
    now = time.time()

    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            cfg = _ensure_project_row(conn, proj, now)
            _require_enabled(cfg)
            _require_lead_authority(cfg, r, actor)
            row = conn.execute(
                "SELECT * FROM tickets WHERE id = ? AND project = ?", (int(ticket_id), proj)
            ).fetchone()
            if row is None:
                raise TicketError(f"ticket #{ticket_id} not found")
            if row["status"] not in ("wait_user", "passed"):
                raise TicketError(
                    f"ticket #{ticket_id} must be 'wait_user' or 'passed' to approve (is '{row['status']}')"
                )
            if row["lane"] == "ui":
                live_fp = compute_tree_fingerprint(wdir)
                if not row["tree_fp"] or live_fp != row["tree_fp"]:
                    raise TicketError(
                        f"UI tree fingerprint drifted before approve (pinned={row['tree_fp'][:12]}, live={live_fp[:12]}); re-gate required"
                    )
            prev_st = row["status"]
            conn.execute(
                "UPDATE tickets SET status = 'done', updated_at = ? WHERE id = ? AND project = ?",
                (now, int(ticket_id), proj),
            )
            _log_event(
                conn, proj, int(ticket_id), "approve",
                from_status=prev_st, to_status="done",
                actor=actor, role=r, detail=note or "", now=now,
            )
            updated = conn.execute("SELECT * FROM tickets WHERE id = ?", (int(ticket_id),)).fetchone()
            conn.execute("COMMIT")
            return _row_dict(updated)
        except Exception:
            conn.execute("ROLLBACK")
            raise


def reject_ticket(cwd, ticket_id, note, actor="", role="lead", db=None):
    """Reject a ticket in wait_user -> ready with note, owner cleared, gate_runs reset, bounces unchanged."""
    proj = project_root(cwd)
    r = _require_role(role, ("lead", "user"))
    clean_note = (note or "").strip()
    if not clean_note:
        raise TicketError("reject requires --note explaining what to fix")
    now = time.time()

    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            cfg = _ensure_project_row(conn, proj, now)
            _require_enabled(cfg)
            _require_lead_authority(cfg, r, actor)
            row = conn.execute(
                "SELECT * FROM tickets WHERE id = ? AND project = ?", (int(ticket_id), proj)
            ).fetchone()
            if row is None:
                raise TicketError(f"ticket #{ticket_id} not found")
            if row["status"] != "wait_user":
                raise TicketError(f"ticket #{ticket_id} must be 'wait_user' to reject (is '{row['status']}')")
            conn.execute(
                """
                UPDATE tickets
                SET status = 'ready', owner = '', owner_pane = '', claimed_at = 0,
                    gate_runs = 0, repro = ?, sec_checked = 0, sec_notes = '', updated_at = ?
                WHERE id = ? AND project = ?
                """,
                (clean_note, now, int(ticket_id), proj),
            )
            _log_event(
                conn, proj, int(ticket_id), "reject",
                from_status="wait_user", to_status="ready",
                actor=actor, role=r, detail=clean_note + _review_cleared_note(row), now=now,
            )
            updated = conn.execute("SELECT * FROM tickets WHERE id = ?", (int(ticket_id),)).fetchone()
            conn.execute("COMMIT")
            return _row_dict(updated)
        except Exception:
            conn.execute("ROLLBACK")
            raise


def unblock_ticket(cwd, ticket_id, note="", actor="user", role="user", db=None):
    """Unblock a blocked ticket -> ready (lead or user; swe/qa refused; resets bounces & gate_runs)."""
    proj = project_root(cwd)
    r = _require_role(role, ("lead", "user"))
    now = time.time()
    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            cfg = _ensure_project_row(conn, proj, now)
            _require_enabled(cfg)
            _require_lead_authority(cfg, r, actor)
            row = conn.execute(
                "SELECT * FROM tickets WHERE id = ? AND project = ?", (int(ticket_id), proj)
            ).fetchone()
            if row is None:
                raise TicketError(f"ticket #{ticket_id} not found")
            if row["status"] != "blocked":
                raise TicketError(f"ticket #{ticket_id} is '{row['status']}', not 'blocked'")
            conn.execute(
                """
                UPDATE tickets
                SET status = 'ready', bounces = 0, gate_runs = 0, owner = '', owner_pane = '',
                    claimed_at = 0, updated_at = ?
                WHERE id = ? AND project = ?
                """,
                (now, int(ticket_id), proj),
            )
            _log_event(
                conn, proj, int(ticket_id), "unblock",
                from_status="blocked", to_status="ready",
                actor=actor, role=r, detail=note or "", now=now,
            )
            updated = conn.execute("SELECT * FROM tickets WHERE id = ?", (int(ticket_id),)).fetchone()
            conn.execute("COMMIT")
            return _row_dict(updated)
        except Exception:
            conn.execute("ROLLBACK")
            raise


def block_ticket(cwd, ticket_id, reason="", actor="", role="lead", db=None):
    """Move any ticket to 'blocked' on Lead or User command (no status-transition refusal; swe/qa refused)."""
    proj = project_root(cwd)
    r = _require_role(role, ("lead", "user"))
    clean_reason = (reason or "").strip()
    now = time.time()
    prev_st = ""
    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            cfg = _ensure_project_row(conn, proj, now)
            _require_enabled(cfg)
            _require_lead_authority(cfg, r, actor)
            row = conn.execute(
                "SELECT * FROM tickets WHERE id = ? AND project = ?", (int(ticket_id), proj)
            ).fetchone()
            if row is None:
                raise TicketError(f"ticket #{ticket_id} not found")
            prev_st = row["status"]
            new_repro = clean_reason if clean_reason else row["repro"]
            conn.execute(
                """
                UPDATE tickets
                SET status = 'blocked', owner = '', owner_pane = '', claimed_at = 0,
                    repro = ?, updated_at = ?
                WHERE id = ? AND project = ?
                """,
                (new_repro, now, int(ticket_id), proj),
            )
            _log_event(
                conn, proj, int(ticket_id), "block",
                from_status=prev_st, to_status="blocked",
                actor=actor, role=r, detail=clean_reason, now=now,
            )
            updated = conn.execute("SELECT * FROM tickets WHERE id = ?", (int(ticket_id),)).fetchone()
            conn.execute("COMMIT")
            res = _row_dict(updated)
        except Exception:
            conn.execute("ROLLBACK")
            raise
    if prev_st == "doing":
        _set_qa_wait_status(os.environ.get("TMUX_PANE") or "", "", proj=proj)
    return res


def move_ticket(cwd, ticket_id, to_status, note="", owner="", pane="", assignee=None, group=None, actor="", role="lead", db=None):
    """Move any ticket to any valid status on Lead or User command (no status/lock exceptions; swe/qa refused)."""
    proj = project_root(cwd)
    r = _require_role(role, ("lead", "user"))
    target = _normalize_status(to_status)
    clean_note = (note or "").strip()
    clean_owner = (owner or "").strip()
    clean_pane = (pane or "").strip()
    has_asg = assignee is not None
    clean_asg = _clean_dev_name(assignee, required=False) if has_asg else ""
    has_grp = group is not None
    clean_grp = _clean_group_name(group, required=False) if has_grp else ""
    now = time.time()
    prev_st = ""
    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            cfg = _ensure_project_row(conn, proj, now)
            _require_enabled(cfg)
            _require_lead_authority(cfg, r, actor)
            row = conn.execute(
                "SELECT * FROM tickets WHERE id = ? AND project = ?", (int(ticket_id), proj)
            ).fetchone()
            if row is None:
                raise TicketError(f"ticket #{ticket_id} not found")
            prev_st = row["status"]
            new_owner = row["owner"]
            new_pane = row["owner_pane"]
            new_claimed = row["claimed_at"]
            new_bounces = int(row["bounces"])
            new_gates = int(row["gate_runs"])
            new_repro = row["repro"]
            new_asg = clean_asg if has_asg else (row["assignee"] or "")
            new_grp = clean_grp if has_grp else (row["group_name"] or "")
            if target == "ready":
                new_owner, new_pane, new_claimed = "", "", 0
                new_bounces, new_gates = 0, 0
            elif target == "blocked":
                new_owner, new_pane, new_claimed = "", "", 0
                if clean_note:
                    new_repro = clean_note
            elif target == "cancelled":
                new_owner, new_pane, new_claimed = "", "", 0
            elif target == "doing":
                if clean_owner:
                    new_owner = clean_owner
                if clean_pane:
                    new_pane = clean_pane
                if not new_claimed:
                    new_claimed = now
            else:
                if clean_owner:
                    new_owner = clean_owner
                if clean_pane:
                    new_pane = clean_pane
            conn.execute(
                """
                UPDATE tickets
                SET status = ?, owner = ?, owner_pane = ?, claimed_at = ?,
                    bounces = ?, gate_runs = ?, repro = ?, assignee = ?, group_name = ?, updated_at = ?
                WHERE id = ? AND project = ?
                """,
                (
                    target, new_owner, new_pane, new_claimed,
                    new_bounces, new_gates, new_repro, new_asg, new_grp, now,
                    int(ticket_id), proj,
                ),
            )
            ev_detail = clean_note
            if has_asg:
                asg_tag = f"assignee={new_asg or '(unassigned)'}"
                ev_detail = f"{ev_detail} | {asg_tag}" if ev_detail else asg_tag
            if has_grp:
                grp_tag = f"group={new_grp or '(individual)'}"
                ev_detail = f"{ev_detail} | {grp_tag}" if ev_detail else grp_tag
            _log_event(
                conn, proj, int(ticket_id), "move",
                from_status=prev_st, to_status=target,
                actor=actor, role=r, detail=ev_detail, now=now,
            )
            updated = conn.execute("SELECT * FROM tickets WHERE id = ?", (int(ticket_id),)).fetchone()
            conn.execute("COMMIT")
            res = _row_dict(updated)
        except Exception:
            conn.execute("ROLLBACK")
            raise
    if target == "doing":
        _set_qa_wait_status(os.environ.get("TMUX_PANE") or "", f"waiting for SWE #{int(ticket_id)}", proj=proj)
    elif prev_st == "doing" and target != "doing":
        _set_qa_wait_status(os.environ.get("TMUX_PANE") or "", "", proj=proj)
    return res


def cancel_ticket(cwd, ticket_id, reason="", actor="", role="lead", db=None):
    proj = project_root(cwd)
    r = _require_role(role, ("lead", "user"))
    now = time.time()
    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            cfg = _ensure_project_row(conn, proj, now)
            _require_enabled(cfg)
            _require_lead_authority(cfg, r, actor)
            row = conn.execute(
                "SELECT * FROM tickets WHERE id = ? AND project = ?", (int(ticket_id), proj)
            ).fetchone()
            if row is None:
                raise TicketError(f"ticket #{ticket_id} not found")
            if row["status"] in TERMINAL_STATUSES:
                raise TicketError(f"ticket #{ticket_id} is already '{row['status']}'")
            prev_st = row["status"]
            conn.execute(
                """
                UPDATE tickets
                SET status = 'cancelled', owner = '', owner_pane = '', claimed_at = 0, updated_at = ?
                WHERE id = ? AND project = ?
                """,
                (now, int(ticket_id), proj),
            )
            _log_event(
                conn, proj, int(ticket_id), "cancel",
                from_status=prev_st, to_status="cancelled",
                actor=actor, role=r, detail=reason or "", now=now,
            )
            updated = conn.execute("SELECT * FROM tickets WHERE id = ?", (int(ticket_id),)).fetchone()
            conn.execute("COMMIT")
            return _row_dict(updated)
        except Exception:
            conn.execute("ROLLBACK")
            raise


# ---- Tmux Integration: Role Assignment, On-Demand 2-Split Spawner & Alt+R / Alt+B Menus ---------

def _tmux_base():
    sock_env = (os.environ.get("TMUX") or "").split(",")[0]
    if sock_env:
        return ["tmux", "-S", sock_env]
    return ["tmux", "-L", os.environ.get("AGENTS_SOCK") or "agents"]


def _default_tmux_run(args, timeout=5):
    try:
        r = subprocess.run(_tmux_base() + list(args), capture_output=True, text=True, timeout=timeout)
        return r.returncode, r.stdout.strip(), r.stderr.strip()
    except (OSError, subprocess.SubprocessError) as e:
        return 1, "", str(e)


def _list_window_panes(pane_id, tmux_runner=None):
    """Return list of dicts {pane_id, window_id, pid, role, agent, path} for pane_id's tmux window."""
    run = tmux_runner or _default_tmux_run
    rc, out, err = run([
        "list-panes", "-t", pane_id,
        "-F", "#{pane_id}\t#{window_id}\t#{pane_pid}\t#{@role}\t#{@agent}\t#{pane_current_path}",
    ])
    if rc != 0:
        raise TicketError(f"tmux list-panes failed for {pane_id}: {err or f'exit {rc}'}")
    panes = []
    for line in out.splitlines():
        if not line.strip():
            continue
        parts = line.split("\t")
        while len(parts) < 6:
            parts.append("")
        panes.append({
            "pane_id": parts[0].strip(),
            "window_id": parts[1].strip(),
            "pid": parts[2].strip(),
            "role": parts[3].strip().lower(),
            "agent": parts[4].strip(),
            "path": parts[5].strip(),
        })
    return panes


def clear_lead(cwd, pane_id="", actor="user", db=None):
    """Clear assigned Lead in tickets.db (when pane_id is set, only if it matches current lead_pane)."""
    proj = project_root(cwd)
    pid_filter = (pane_id or "").strip()
    now = time.time()
    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            cfg = _ensure_project_row(conn, proj, now)
            prev_lead = (cfg["lead_agent"] or "").strip()
            prev_pane = (cfg["lead_pane"] or "").strip()
            if not prev_lead and not prev_pane:
                conn.execute("COMMIT")
                return False
            if pid_filter and prev_pane and prev_pane != pid_filter:
                conn.execute("COMMIT")
                return False
            conn.execute(
                """
                UPDATE project_config
                SET lead_agent = '', lead_pane = '', lead_assigned_at = 0,
                    lead_handoff_note = '', updated_at = ?
                WHERE project = ?
                """,
                (now, proj),
            )
            _log_event(
                conn, proj, None, "lead_clear",
                from_status=prev_lead, to_status="",
                actor=actor or "user", role="user",
                detail=f"{prev_lead or '(none)'} -> (unassigned)", now=now,
            )
            conn.execute("COMMIT")
            return True
        except Exception:
            conn.execute("ROLLBACK")
            raise


def resolve_pane_cwd(pane_id="", pane_pid="", fallback_cwd="", tmux_runner=None):
    """Resolve pane working directory without shell expansion (safe for paths containing '$$' like $$AFocus)."""
    pid_str = (pane_id or "").strip()
    if pid_str:
        run = tmux_runner or _default_tmux_run
        rc, out, _ = run(["display-message", "-p", "-t", pid_str, "#{pane_current_path}"])
        if rc == 0 and out and os.path.isdir(out):
            return out
    ppid = str(pane_pid or "").strip()
    if ppid.isdigit():
        try:
            p = os.readlink(f"/proc/{ppid}/cwd")
            if p and os.path.isdir(p):
                return p
        except OSError:
            pass
    return fallback_cwd or os.getcwd()


def set_pane_role(cwd, pane_id, role_val, agent="", actor="", note="", tmux_runner=None, db=None):
    """Set or clear tmux @role on pane_id; when setting/clearing 'lead', syncs tickets.db."""
    rv = (role_val or "").strip().lower()
    if rv not in ("lead", "swe", "qa", "clear"):
        raise TicketError(f"invalid pane role '{role_val}' (valid: lead, swe, qa, clear)")
    pid_str = (pane_id or os.environ.get("TMUX_PANE") or "").strip()
    if not pid_str:
        raise TicketError("pane_id is required (pass --pane %ID or run inside tmux)")

    run = tmux_runner or _default_tmux_run
    cleared_panes = []
    handoff = None

    if rv == "clear":
        rc, _, err = run(["set", "-pu", "-t", pid_str, "@role"])
        if rc != 0:
            raise TicketError(f"failed to clear @role on {pid_str}: {err}")
        run(["set", "-pu", "-t", pid_str, "@qa_status"])
        cleared_lead = clear_lead(cwd, pane_id=pid_str, actor=actor or "user", db=db)
        return {"pane_id": pid_str, "role": "", "cleared_panes": [], "cleared_lead": cleared_lead, "handoff": None}

    resolved_agent = (agent or "").strip()
    panes = _list_window_panes(pid_str, tmux_runner=run)
    if rv == "lead":
        for p in panes:
            if p["pane_id"] == pid_str and not resolved_agent and p["agent"]:
                resolved_agent = f"@{p['agent']}" if not p["agent"].startswith("@") else p["agent"]
            elif p["pane_id"] != pid_str and p["role"] == "lead":
                run(["set", "-pu", "-t", p["pane_id"], "@role"])
                cleared_panes.append(p["pane_id"])

    rc, _, err = run(["set", "-p", "-t", pid_str, "@role", rv])
    if rc != 0:
        raise TicketError(f"failed to set @role={rv} on {pid_str}: {err}")
    if rv != "qa":
        run(["set", "-pu", "-t", pid_str, "@qa_status"])

    collab_on = False
    me_pane = next((p for p in panes if p["pane_id"] == pid_str), None)
    win = me_pane["window_id"] if me_pane else ""
    if win:
        eff_roles = set()
        for p in panes:
            if p["pane_id"] == pid_str:
                eff_roles.add(rv)
            elif p["pane_id"] in cleared_panes:
                continue
            elif p["role"]:
                eff_roles.add(p["role"])
        if "lead" in eff_roles and bool(eff_roles & {"swe", "qa"}):
            rc_c, _, _ = run(["set-option", "-w", "-t", win, "@collab", "on"])
            if rc_c == 0:
                run(["set-option", "-wu", "-t", win, "@collab_n"])
                run(["set-option", "-wu", "-t", win, "@collab_stopped"])
                collab_on = True

    if rv == "lead":
        handoff = assign_lead(
            cwd, resolved_agent or pid_str, pane=pid_str, note=note,
            actor=actor or "user", transfer_tickets=True, db=db,
        )
    return {
        "pane_id": pid_str,
        "role": rv,
        "agent": resolved_agent or pid_str,
        "cleared_panes": cleared_panes,
        "collab_enabled": collab_on,
        "handoff": handoff,
    }


def _model_cache_path():
    env_p = (os.environ.get("AFC_MODEL_CACHE") or "").strip()
    if env_p:
        return os.path.expanduser(env_p)
    xdg = (os.environ.get("XDG_CACHE_HOME") or "").strip()
    base = os.path.expanduser(xdg) if xdg else os.path.join(real_home(), ".cache")
    return os.path.join(base, "afc-council", "models.json")


def _read_json_safe(path):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            data = json.load(fh)
            return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def _write_json_atomic(path, data):
    parent = os.path.dirname(path)
    if parent:
        os.makedirs(parent, exist_ok=True)
    tmp = f"{path}.tmp.{os.getpid()}"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(data, fh)
    os.replace(tmp, path)


def _model_version_key(model_id):
    """Sort key placing the highest numeric version first (strips trailing -YYYYMMDD date stamps)."""
    cleaned = re.sub(r"-\d{8}$", "", str(model_id or ""))
    nums = [int(n) for n in re.findall(r"\d+", cleaned) if len(n) < 5]
    return [-n for n in nums] + [0] * max(0, 4 - len(nums))


def _copilot_recent_models():
    cfg_path = (os.environ.get("AFC_COPILOT_CONFIG") or "").strip()
    if cfg_path:
        paths = [os.path.expanduser(cfg_path)]
    else:
        paths = [os.path.join(real_home(), ".copilot", "config.json")]
    for p in paths:
        try:
            with open(p, "r", encoding="utf-8", errors="replace") as fh:
                raw = "".join(ln for ln in fh if not ln.lstrip().startswith("//"))
            data = json.loads(raw)
        except (OSError, ValueError):
            continue
        ids = data.get("recentModelIds") if isinstance(data, dict) else None
        if isinstance(ids, list):
            return [m for m in ids if isinstance(m, str) and m.strip()]
    return []


def _parse_copilot_help_models(text):
    out, inside = [], False
    for line in (text or "").splitlines():
        if re.match(r"\s*`model`:", line):
            inside = True
        elif inside and re.match(r"\s*`[\w.]+`:", line):
            break
        elif inside:
            m = re.match(r'\s*-\s*"([^"\s]+)"\s*$', line)
            if m and m.group(1) not in out:
                out.append(m.group(1))
    return out


def refresh_provider_models(providers=None, force=False, timeout=15):
    """Refresh stale provider model catalogs in ~/.cache/afc-council/models.json (bounded, atomic).

    Claude (~/.claude.json) and Codex (~/.codex/models_cache.json) are maintained live by their CLIs;
    Antigravity (`agy models`), Gemini (bundle scan), and Copilot (`copilot help config`) are cached
    by binary mtime/size (+ daily date for Copilot).
    """
    if os.environ.get("AFC_NO_MODEL_REFRESH") == "1" or os.environ.get("AFC_COUNCIL_NO_REFRESH") == "1":
        return {"refreshed": [], "skipped": True}
    targets = set(providers) if providers else {"agy", "gemini", "copilot"}
    cache_path = _model_cache_path()
    data = _read_json_safe(cache_path)
    changed = False
    refreshed = []
    cap_t = max(2, min(int(timeout or 15), 30))
    day = time.strftime("%Y-%m-%d")

    if "agy" in targets:
        agy_bin = shutil.which("agy") or os.path.join(real_home(), ".local", "bin", "agy")
        try:
            st = os.stat(os.path.realpath(agy_bin)) if agy_bin and os.path.exists(agy_bin) else None
            stamp = f"{st.st_mtime_ns}-{st.st_size}" if st else ""
        except OSError:
            stamp = ""
        if stamp and (force or data.get("agy_stamp") != stamp or not data.get("agy")):
            try:
                proc = subprocess.run(
                    [agy_bin, "models"],
                    capture_output=True, text=True, timeout=cap_t, stdin=subprocess.DEVNULL,
                )
                ids = [
                    ln.split("\t")[0].strip()
                    for ln in (proc.stdout or "").splitlines()
                    if "\t" in ln and ln.split("\t")[0].strip()
                ]
                if ids:
                    data["agy"], data["agy_stamp"], changed = ids, stamp, True
                    refreshed.append("agy")
            except (OSError, subprocess.TimeoutExpired):
                pass

    if "gemini" in targets:
        gem_bin = shutil.which("gemini")
        bundle = os.path.dirname(os.path.realpath(gem_bin)) if gem_bin else ""
        try:
            stamp = str(os.stat(os.path.join(bundle, "gemini.js")).st_mtime_ns) if bundle else ""
        except OSError:
            stamp = ""
        if stamp and (force or data.get("gemini_stamp") != stamp or not data.get("gemini")):
            names = set()
            try:
                for fn in os.listdir(bundle):
                    if fn.endswith(".js"):
                        with open(os.path.join(bundle, fn), "r", encoding="utf-8", errors="replace") as fh:
                            names |= set(
                                re.findall(
                                    r'"(gemini-\d+(?:\.\d+)?-(?:pro|flash|flash-lite|neon|carbon|argon|hydrogen)(?:-preview)?)"',
                                    fh.read(),
                                )
                            )
            except OSError:
                pass
            if names:
                data["gemini"], data["gemini_stamp"], changed = sorted(names), stamp, True
                refreshed.append("gemini")

    if "copilot" in targets:
        cop_bin = shutil.which("copilot")
        try:
            st = os.stat(os.path.realpath(cop_bin)) if cop_bin else None
            stamp = f"{st.st_mtime_ns}-{st.st_size}-{day}" if st else ""
        except OSError:
            stamp = ""
        if stamp and (force or data.get("copilot_stamp") != stamp or not data.get("copilot")):
            try:
                proc = subprocess.run(
                    [cop_bin, "help", "config"],
                    capture_output=True, text=True, timeout=cap_t, stdin=subprocess.DEVNULL,
                )
                ids = _parse_copilot_help_models(proc.stdout)
                if ids:
                    data["copilot"], data["copilot_stamp"], changed = ids, stamp, True
                    refreshed.append("copilot")
            except (OSError, subprocess.TimeoutExpired):
                pass

    if changed:
        try:
            _write_json_atomic(cache_path, data)
        except OSError:
            pass
    return {"refreshed": refreshed, "cache_path": cache_path}


def provider_model_catalog(provider, refresh=False):
    """Return available concrete model IDs for a provider from its live local catalog."""
    prov = (provider or "").strip().lower()
    if prov in ("gh", "github"):
        prov = "copilot"
    if refresh and prov in ("agy", "gemini", "copilot"):
        refresh_provider_models(providers=(prov,), force=False, timeout=8)

    if prov == "claude":
        cj = (os.environ.get("AFC_CLAUDE_JSON") or "").strip()
        path = os.path.expanduser(cj) if cj else os.path.join(real_home(), ".claude.json")
        costs = _read_json_safe(path).get("additionalModelCostsCache")
        if isinstance(costs, dict):
            return [k for k in costs if isinstance(k, str) and k.startswith("claude-") and "[" not in k]
        return []

    if prov == "codex":
        cx = (os.environ.get("AFC_CODEX_MODELS_CACHE") or "").strip()
        path = os.path.expanduser(cx) if cx else os.path.join(real_home(), ".codex", "models_cache.json")
        models = _read_json_safe(path).get("models")
        if isinstance(models, list):
            return [
                m["slug"] for m in models
                if isinstance(m, dict) and isinstance(m.get("slug"), str) and m.get("slug")
                and m.get("visibility", "list") == "list"
            ]
        return []

    cache = _read_json_safe(_model_cache_path())
    ids = [m for m in (cache.get(prov) or []) if isinstance(m, str) and m.strip()]
    if prov == "copilot":
        for m in _copilot_recent_models():
            if m not in ids:
                ids.append(m)
    return ids


def _family_pattern(provider, family):
    fam = re.escape((family or "").strip().lower())
    if not fam:
        return None
    if provider == "claude":
        return re.compile(rf"^claude-{fam}-\d+(?:[.-]\d+)*(?:-\d{{8}})?$", re.I)
    if provider == "agy":
        if fam in ("opus", "sonnet", "fable", "haiku"):
            return re.compile(rf"^claude-{fam}-\d+(?:[.-]\d+)*(?:-(?:minimal|low|medium|high|xhigh|max))?$", re.I)
        return re.compile(rf"^gemini-\d+(?:\.\d+)?-{fam}(?:-(?:minimal|low|medium|high|xhigh|max))?$", re.I)
    if provider == "codex":
        return re.compile(rf"^gpt-\d+(?:\.\d+)?-{fam}$", re.I)
    if provider == "gemini":
        return re.compile(rf"^gemini-\d+(?:\.\d+)?-{fam}(?:-preview)?$", re.I)
    if provider == "copilot":
        if fam in ("opus", "sonnet", "fable", "haiku"):
            return re.compile(rf"^claude-{fam}-\d+(?:\.\d+)?$", re.I)
        if fam in ("astra", "sol", "terra", "luna", "codex"):
            return re.compile(rf"^gpt-\d+(?:\.\d+)?-{fam}$", re.I)
        if fam in ("neon", "carbon", "argon", "hydrogen", "flash", "pro"):
            return re.compile(rf"^gemini-\d+(?:\.\d+)?-{fam}$", re.I)
        if fam == "grok":
            return re.compile(r"^grok-\d+(?:\.\d+)?$", re.I)
        return re.compile(rf"(?:^|-){fam}(?:$|-|\d)", re.I)
    return None


def latest_model_for_family(provider, family, fallback="", refresh=False):
    """Pick the newest concrete model ID matching (provider, family) from the provider's live catalog."""
    pat = _family_pattern(provider, family)
    if pat is None:
        return fallback
    catalog = provider_model_catalog(provider, refresh=refresh)
    matches = [m for m in catalog if pat.match(m)]
    if not matches:
        return fallback

    def rank(m):
        low = m.lower()
        date_pen = 1 if re.search(r"-\d{8}$", low) else 0
        preview_pen = 1 if ("-preview" in low or "-fast" in low or "-lite" in low) else 0
        effort_pen = 0 if (provider != "agy" or low.endswith("-high")) else (1 if low.endswith("-xhigh") else 2)
        return _model_version_key(m) + [preview_pen, date_pen, effort_pen, len(m), m]

    matches.sort(key=rank)
    return matches[0]


def describe_role_model_spec(spec, effort="default", refresh=False):
    """Resolve a provider:family or explicit model spec dynamically to its latest CLI model + effort.

    - Claude families (`claude:opus`, `claude:sonnet`, `claude:fable`, `claude:haiku`) pass Claude's
      native rolling alias (`--model opus`) so Anthropic's CLI always picks the newest release live,
      while `latest_id` reports the concrete latest version cached in ~/.claude.json.
    - Antigravity / Codex / Gemini / Copilot families resolve dynamically to the newest version in
      that provider's live catalog (sorted by numeric version descending).
    """
    raw = (spec or "").strip()
    if not raw:
        raw = DEFAULT_ROLE_MODELS["swe"]
    low = raw.lower()
    if low in ROLE_MODEL_SHORTCUTS:
        low = ROLE_MODEL_SHORTCUTS[low]

    if low in ROLE_MODEL_FAMILIES:
        pane_what, provider, family, canon, fallback = ROLE_MODEL_FAMILIES[low]
        latest_id = latest_model_for_family(provider, family, fallback=fallback, refresh=refresh) if family != "default" else ""
        rolling = provider == "claude" and family in _CLAUDE_ROLLING_ALIASES
        base_model = family if rolling else latest_id
        eff_model, cli_effort = apply_role_effort(pane_what, base_model, effort)
        eff_latest = latest_id
        if not rolling and eff_model:
            eff_latest = eff_model
        return {
            "spec": canon,
            "provider": provider,
            "family": family,
            "pane_what": pane_what,
            "base_model": base_model,
            "model": eff_model,
            "latest_id": eff_latest,
            "rolling_alias": rolling,
            "cli_effort": cli_effort,
        }

    if low in ROLE_MODEL_PINNED:
        pane_what, pinned_id, canon = ROLE_MODEL_PINNED[low]
        eff_model, cli_effort = apply_role_effort(pane_what, pinned_id, effort)
        return {
            "spec": canon,
            "provider": "claude" if pane_what in ("claude", "bypass", "plan") else pane_what.split("-", 1)[0],
            "family": "",
            "pane_what": pane_what,
            "base_model": pinned_id,
            "model": eff_model,
            "latest_id": eff_model,
            "rolling_alias": False,
            "cli_effort": cli_effort,
        }

    if ":" in raw:
        tool_part, model_part = raw.split(":", 1)
    else:
        tool_part, model_part = raw, ""
    tp = tool_part.strip().lower()
    if tp in ("gh", "github"):
        tp = "copilot"
    mp = model_part.strip()

    base_tool = tp
    suffix = ""
    for sfx in _SPAWN_SUFFIXES:
        if tp.endswith(sfx):
            base_tool = tp[: -len(sfx)]
            suffix = sfx
            break
    if base_tool not in VALID_SPAWN_TOOLS:
        known_models = "agy:neon, agy:carbon, claude:opus, claude:sonnet, codex:astra, codex:sol, gemini:argon, copilot:opus"
        raise TicketError(
            f"unknown role model '{raw}' (use <provider>:<model> like {known_models})"
        )
    if mp and not _MODEL_ID_RE.match(mp):
        raise TicketError(f"invalid model id '{mp}' (allowed: letters, digits, . _ : / -)")
    if suffix == "-plan":
        pane_what = "plan" if base_tool == "claude" else f"{base_tool}-plan"
    elif base_tool == "claude":
        pane_what = "bypass"
    else:
        pane_what = f"{base_tool}-bypass"
    canon = f"{base_tool}{suffix}:{mp}" if mp else f"{base_tool}{suffix}"
    rolling = base_tool == "claude" and mp.lower() in _CLAUDE_ROLLING_ALIASES
    latest_id = latest_model_for_family("claude", mp.lower(), fallback=mp, refresh=refresh) if rolling else mp
    eff_model, cli_effort = apply_role_effort(pane_what, mp, effort)
    return {
        "spec": canon,
        "provider": base_tool,
        "family": mp.lower() if rolling else "",
        "pane_what": pane_what,
        "base_model": mp,
        "model": eff_model,
        "latest_id": latest_id if rolling else eff_model,
        "rolling_alias": rolling,
        "cli_effort": cli_effort,
    }


def parse_role_model_spec(spec, refresh=False):
    """Parse a provider:family or explicit model spec -> (pane_what, model_id, canonical_spec).

    Examples:
      'agy:neon'       -> ('agy-bypass', '<latest gemini-*-neon-high>', 'agy:neon')
      'claude:opus'    -> ('bypass', 'opus', 'claude:opus')   # native Claude rolling latest alias
      'codex:astra'    -> ('codex-bypass', '<latest gpt-*-astra>', 'codex:astra')
      'copilot:opus'   -> ('copilot-bypass', '<latest claude-opus-*>', 'copilot:opus')
    """
    info = describe_role_model_spec(spec, effort="default", refresh=refresh)
    return info["pane_what"], info["base_model"], info["spec"]


def parse_role_effort(val):
    """Validate reasoning effort level ('default'|'low'|'medium'|'high'|'xhigh'|'max')."""
    ef = (val or "").strip().lower()
    if not ef or ef == "default":
        return "default"
    if ef not in VALID_EFFORTS:
        raise TicketError(f"invalid effort '{val}' (valid: {', '.join(VALID_EFFORTS)})")
    return ef


def _agy_supported_efforts(model_id):
    """Return effort suffixes actually supported by this Antigravity model from the live catalog."""
    base = _AGY_EFFORT_SUFFIX_RE.sub("", model_id or "")
    if not base:
        return set()
    prefix = f"{base}-"
    supported = set()
    for mid in provider_model_catalog("agy", refresh=False):
        if mid.startswith(prefix):
            sfx = mid[len(prefix):].lower()
            if sfx in ("minimal", "low", "medium", "high", "xhigh", "max"):
                supported.add(sfx)
    return supported


def apply_role_effort(pane_what, model_id, effort):
    """Apply effort to (pane_what, model_id) respecting provider rules.

    - Antigravity models carrying an effort suffix (e.g. gemini-4-neon-high) refuse --effort as well;
      swap their suffix using live catalog effort support (clamping unsupported xhigh/max to high) and emit cli_effort=''.
    - Codex clamps 'max' -> 'xhigh'.
    - Gemini CLI and GitHub Copilot have no per-pane --effort flag -> cli_effort=''.
    Returns (effective_model_id, cli_effort).
    """
    ef = parse_role_effort(effort)
    if ef == "default":
        return model_id, ""
    pw = (pane_what or "").lower()
    if pw.startswith("agy"):
        if model_id and _AGY_EFFORT_SUFFIX_RE.search(model_id):
            avail = _agy_supported_efforts(model_id)
            if avail:
                if ef in avail:
                    mapped = ef
                elif ef == "max" and "xhigh" in avail:
                    mapped = "xhigh"
                elif ef in ("xhigh", "max") and "high" in avail:
                    mapped = "high"
                elif "high" in avail:
                    mapped = "high"
                else:
                    mapped = sorted(avail)[0]
            else:
                mapped = "high" if (ef in ("xhigh", "max") and _AGY_NO_XHIGH_RE.search(model_id)) else ("xhigh" if ef == "max" else ef)
            return _AGY_EFFORT_SUFFIX_RE.sub(f"-{mapped}", model_id), ""
        return model_id, ef
    if pw.startswith("codex"):
        return model_id, ("xhigh" if ef == "max" else ef)
    if pw.startswith("gemini") or pw.startswith("copilot"):
        return model_id, ""
    return model_id, ef


def resolve_role_models(cwd, refresh=False):
    """Resolve effective default LEAD / SWE / QA/SEC tool+model+effort specs (project -> global -> default)."""
    proj = project_root(cwd)
    try:
        import state as afc_state  # noqa: PLC0415
        pm_all = afc_state.load_project_modes()
        pm = None
        if isinstance(pm_all, dict):
            pm = pm_all.get(proj) or pm_all.get(afc_state.project_key_for(cwd))
        g_settings = afc_state.load_settings()
    except Exception:
        pm, g_settings = None, {}

    out = {}
    for role, field in ROLE_MODEL_FIELDS.items():
        p_val = (pm.get(field) or "").strip() if isinstance(pm, dict) else ""
        g_val = (g_settings.get(field) or "").strip() if isinstance(g_settings, dict) else ""
        if p_val and p_val != "inherit":
            chosen, src = p_val, "project"
        elif g_val and g_val != "inherit":
            chosen, src = g_val, "global"
        else:
            chosen, src = DEFAULT_ROLE_MODELS[role], "default"

        ef_field = ROLE_EFFORT_FIELDS[role]
        p_ef = (pm.get(ef_field) or "").strip().lower() if isinstance(pm, dict) else ""
        g_ef = (g_settings.get(ef_field) or "").strip().lower() if isinstance(g_settings, dict) else ""
        if p_ef and p_ef != "inherit":
            ef_chosen, ef_src = p_ef, "project"
        elif g_ef and g_ef != "inherit":
            ef_chosen, ef_src = g_ef, "global"
        else:
            ef_chosen, ef_src = DEFAULT_ROLE_EFFORTS[role], "default"
        try:
            ef_canon = parse_role_effort(ef_chosen)
        except TicketError:
            ef_canon, ef_src = DEFAULT_ROLE_EFFORTS[role], "default"

        try:
            desc = describe_role_model_spec(chosen, effort=ef_canon, refresh=refresh)
        except TicketError:
            desc = describe_role_model_spec(DEFAULT_ROLE_MODELS[role], effort=ef_canon, refresh=refresh)
            src = "default"

        out[role] = {
            "spec": desc["spec"],
            "pane_what": desc["pane_what"],
            "model": desc["model"],
            "latest_id": desc["latest_id"],
            "rolling_alias": desc["rolling_alias"],
            "effort": ef_canon,
            "cli_effort": desc["cli_effort"],
            "source": src,
            "effort_source": ef_src,
            "project_raw": p_val or "inherit",
            "global_raw": g_val or DEFAULT_ROLE_MODELS[role],
            "effort_project_raw": p_ef or "inherit",
            "effort_global_raw": g_ef or DEFAULT_ROLE_EFFORTS[role],
        }
    return out


def _qa_handoff_target(from_pane="", tmux_runner=None):
    """Return 'qa' if a dedicated @role=qa pane exists in this window, else 'lead' (2-pane Pair default)."""
    fp = (from_pane or os.environ.get("TMUX_PANE") or "").strip()
    if not fp or (tmux_runner is None and not os.environ.get("TMUX")):
        return "lead"
    try:
        panes = _list_window_panes(fp, tmux_runner=tmux_runner or _default_tmux_run)
        if any(p["role"] == "qa" for p in panes):
            return "qa"
    except TicketError:
        pass
    return "lead"


def _build_ticket_brief(ticket, target_role, pane_id="", agent="", note=""):
    """Build concise, bounded dispatch brief for Sr. SWE, legacy QA/SEC, or LEAD pane."""
    tid = ticket["id"]
    who = f"@{agent}" if agent and not agent.startswith("@") else (agent or target_role)
    asg = (ticket.get("assignee") or "").strip()
    asg_line = f"Assigned to: {asg}" if asg else ""
    grp = (ticket.get("group_name") or "").strip()
    grp_line = f"Group: {grp}" if grp else ""
    sev = (ticket.get("severity") or "").strip()
    sev_line = f"Severity: {sev}" if sev else ""
    if target_role == "swe":
        lines = [
            f"[TICKET #{tid} · SR. SWE EXECUTE] ({ticket['lane']}/{ticket['size']}) {ticket['title']}",
        ]
        if sev_line:
            lines.append(sev_line)
        if grp_line:
            lines.append(grp_line)
        if asg_line:
            lines.append(asg_line)
        if ticket.get("accept"):
            lines.append(f"Accept: {ticket['accept'][:600]}")
        if ticket.get("repro"):
            lines.append(f"Repro/Fix: {ticket['repro'][:400]}")
        if note:
            lines.append(f"Lead note: {note[:300]}")
        pane_flag = f" --pane {pane_id}" if pane_id else ""
        lines.append(
            f"Run: `afc-ticket claim {tid} --owner {who}{pane_flag}` -> implement strictly to Accept "
            f"(use subagents/swarm in waves of 3-4 with disjoint files/worktrees if multi-part), "
            f"add/update unit tests and run them green -> `afc-ticket ready-qa {tid}`."
        )
        return "\n".join(lines)
    if target_role == "qa":
        lines = [
            f"[TICKET #{tid} · QA/SEC VERIFY] ({ticket['lane']}/{ticket['size']}) {ticket['title']}",
        ]
        if sev_line:
            lines.append(sev_line)
        if grp_line:
            lines.append(grp_line)
        if asg_line:
            lines.append(asg_line)
        if ticket.get("accept"):
            lines.append(f"Accept: {ticket['accept'][:600]}")
        if ticket["size"] == "risky":
            lines.append(f"RISKY: run White-Hat audit + `afc-ticket sec-check {tid} --target <host> --note \"...\"` before qa-pass.")
        if note:
            lines.append(f"Note: {note[:300]}")
        lines.append(f"Verify independently, then run `afc-ticket qa-pass {tid}` or `afc-ticket qa-fail {tid} --repro \"<steps>\"`.")
        return "\n".join(lines)
    lines = [
        f"[TICKET #{tid} · LEAD UPDATE] status={ticket['status']} ({ticket['lane']}/{ticket['size']}) {ticket['title']}",
    ]
    if sev_line:
        lines.append(sev_line)
    if grp_line:
        lines.append(grp_line)
    if asg_line:
        lines.append(asg_line)
    if note:
        lines.append(f"Note: {note[:400]}")
    if ticket["status"] == "qa":
        if ticket.get("accept"):
            lines.append(f"Accept: {ticket['accept'][:400]}")
        if ticket["size"] == "risky":
            lines.append(f"RISKY: run White-Hat audit + `afc-ticket sec-check {tid} --target <host> --note \"...\"` before qa-pass.")
        lines.append(
            f"Ready for Lead QA & SecOps. Audit diff + regressions + security/vulnerabilities + localhost, then run `afc-ticket qa-pass {tid}` or `afc-ticket qa-fail {tid} --repro \"<steps>\"`."
        )
    elif ticket["status"] == "wait_user":
        lines.append(f"Ready for PO localhost preview/approval. After PO confirms, run `afc-ticket approve {tid}` or `afc-ticket reject {tid} --note \"...\"`.")
    elif ticket["status"] == "done":
        lines.append("Auto-approved (done); lane lock released. Present verified localhost/summary to PO (or dispatch next planned batch).")
    elif ticket["status"] == "passed":
        lines.append(f"QA passed. Run `afc-ticket approve {tid}` and present localhost/summary to PO for commit/deploy decision.")
    elif ticket["status"] == "blocked":
        lines.append(f"Ticket blocked (cap reached). Escalate to PO for `afc-ticket unblock {tid}`.")
    return "\n".join(lines)


def _flat_len(text):
    """Length of text after collab._flat joins its non-empty stripped lines with ' ⏎ ' (3 characters)."""
    lines = [ln.strip() for ln in str(text).split("\n") if ln.strip()]
    return sum(len(ln) for ln in lines) + 3 * max(0, len(lines) - 1)


_BRIEF_TRIM_PREFIXES = ("Accept: ", "Repro/Fix: ", "Lead note: ", "Note: ")


def _fit_brief(text, tid, limit=BRIEF_MAX):
    """Trim a single-ticket brief to one collab message: longest Accept/Repro/Note line first, then the header."""
    lines = str(text).split("\n")
    tail = f" … (full: afc-ticket show {tid})"
    for _ in range(len(lines)):     # each pass trims one line to its floor or fits; bounded by the line count
        over = _flat_len("\n".join(lines)) - limit
        if over <= 0:
            break
        cands = [i for i, ln in enumerate(lines)
                 if ln.startswith(_BRIEF_TRIM_PREFIXES) and len(ln) > BRIEF_TRIM_KEEP + len(tail)]
        if not cands:
            break
        i = max(cands, key=lambda k: len(lines[k]))
        keep = max(BRIEF_TRIM_KEEP, len(lines[i]) - over - len(tail))
        lines[i] = lines[i][:keep].rstrip() + tail
    over = _flat_len("\n".join(lines)) - limit
    if over > 0 and len(lines[0]) - over - 1 >= BRIEF_TRIM_KEEP:     # a very long title: cut the header line
        lines[0] = lines[0][:len(lines[0]) - over - 1].rstrip() + "…"
    out = "\n".join(lines)
    if _flat_len(out) > limit:
        raise TicketError(f"brief for #{tid} is {_flat_len(out)} characters after trimming; the limit is {limit}")
    return out


def _batch_line(t, mixed_groups, compact):
    """One ticket row of a batch brief; compact drops Accept/Repro (the peer reads them with afc-ticket show)."""
    gn = (t.get("group_name") or "").strip()
    g_part = f" [{gn}]" if gn and mixed_groups else ""
    sv = (t.get("severity") or "").strip()
    s_part = f" sev={sv}" if sv else ""
    if compact:
        return f"- #{t['id']}{g_part} ({t['lane']}/{t['size']}){s_part} {t['title'][:70]}"
    acc = (t.get("accept") or "").strip().replace("\n", " ")[:180]
    acc_part = f" | Accept: {acc}" if acc else ""
    rep = (t.get("repro") or "").strip().replace("\n", " ")[:120]
    rep_part = f" | Repro: {rep}" if rep else ""
    return f"- #{t['id']}{g_part} ({t['lane']}/{t['size']}){s_part} {t['title'][:120]}{acc_part}{rep_part}"


def _batch_text(total, rows, grp_hdr, note, who, pane_id, compact, part=""):
    """Render one batch message from (ticket, row) pairs; part is '' or 'k/n'."""
    ids_lbl = ", ".join(f"#{t['id']}" for t, _ in rows)
    part_lbl = f" · PART {part}" if part else ""
    lines = [f"[BATCH {total} TICKETS · SR. SWE EXECUTE{part_lbl}]{grp_hdr} {ids_lbl}"]
    if note:
        lines.append(f"Lead note: {note[:300]}")
    lines.extend(row for _, row in rows)
    if compact:
        lines.append("Accept/Repro per ticket: run `afc-ticket show <id>`.")
    pane_flag = f" --pane {pane_id}" if pane_id else ""
    lines.append(
        f"Execute all {total} tickets fast: fan out independent tickets via subagents/swarm "
        f"(waves of 3-4, disjoint file locks or isolated worktrees), merge cleanly, add/update unit tests green. "
        f"For each ticket run `afc-ticket claim <id> --owner {who}{pane_flag}` and `afc-ticket ready-qa <id>` (hands back to Lead QA)."
    )
    return "\n".join(lines)


def _ticket_brief_parts(tickets_list, target_role="swe", pane_id="", agent="", note="", limit=BRIEF_MAX):
    """Briefs for 1..N tickets, each one collab message (<= limit after flattening).

    Order of preference: the full batch in one message; the compact batch (no Accept/Repro) in one
    message; the compact batch split at ticket boundaries into PART k/n. Every ID and group is kept.
    """
    if not tickets_list:
        raise TicketError("at least one ticket is required for a brief")
    if len(tickets_list) == 1:
        t = tickets_list[0]
        return [_fit_brief(_build_ticket_brief(t, target_role, pane_id=pane_id, agent=agent, note=note), t["id"], limit)]
    who = f"@{agent}" if agent and not agent.startswith("@") else (agent or target_role)
    uniq_groups = []
    for t in tickets_list:
        gn = (t.get("group_name") or "").strip()
        if gn and gn not in uniq_groups:
            uniq_groups.append(gn)
    mixed = len(uniq_groups) != 1
    grp_hdr = "" if mixed else f" [Group: {uniq_groups[0]}]"
    total = len(tickets_list)

    def render(rows, compact, first=True, part=""):
        return _batch_text(total, rows, grp_hdr, note if first else "", who, pane_id, compact, part)

    for compact in (False, True):
        rows = [(t, _batch_line(t, mixed, compact)) for t in tickets_list]
        one = render(rows, compact)
        if _flat_len(one) <= limit:
            return [one]
    # Split the compact rows at ticket boundaries; measure with the widest part label.
    probe = f"{total}/{total}"
    chunks, cur = [], []
    for row in rows:
        if cur and _flat_len(render(cur + [row], True, first=not chunks, part=probe)) > limit:
            chunks.append(cur)
            cur = []
        cur.append(row)
    chunks.append(cur)
    parts = [render(c, True, first=(k == 0), part=f"{k + 1}/{len(chunks)}") for k, c in enumerate(chunks)]
    for k, txt in enumerate(parts):
        if _flat_len(txt) > limit:
            raise TicketError(f"brief part {k + 1}/{len(parts)} is {_flat_len(txt)} characters; the limit is {limit}")
    return parts


def _build_batch_ticket_brief(tickets_list, target_role="swe", pane_id="", agent="", note=""):
    """All brief parts for display and tests, separated by a blank line (dispatch sends each part alone)."""
    return "\n\n".join(_ticket_brief_parts(tickets_list, target_role, pane_id=pane_id, agent=agent, note=note))


def _auto_handoff_notify(cwd, ticket, target_role, note="", from_pane="", db=None):
    """Best-effort collab handoff ping on ready-qa / qa-fail / qa-pass (never breaks transition if outside tmux)."""
    if os.environ.get("AFC_TICKETS_NO_NOTIFY") == "1":
        return None
    fp = (from_pane or os.environ.get("TMUX_PANE") or "").strip()
    if not fp or not os.environ.get("TMUX"):
        return None
    try:
        return dispatch_ticket(
            cwd, ticket["id"], target_role=target_role, from_pane=fp, note=note,
            auto_spawn=False, db=db,
        )
    except Exception:
        return None


def _wait_pane_prompt_ready(pane_id, timeout=15.0, poll=0.4, settle=0.35):
    """Wait (bounded) for a freshly spawned CLI pane to draw its interactive input prompt box.

    Prevents collab dispatch from typing into a raw TTY during CLI startup (where Enter gets dropped).
    Returns True if prompt became ready within timeout, else False.
    """
    if not pane_id:
        return False
    cap_t = max(0.5, min(float(timeout or 15.0), 25.0))
    step = max(0.1, min(float(poll or 0.4), 2.0))
    deadline = time.monotonic() + cap_t
    try:
        import collab as afc_collab  # noqa: PLC0415
    except (ImportError, OSError):
        time.sleep(min(2.0, cap_t))
        return False
    while time.monotonic() < deadline:
        try:
            scr = afc_collab._pane_tail(pane_id)
            has_prompt, has_modal, _draft, _lines = afc_collab._inspect_prompt_box(scr)
            if has_prompt and not has_modal:
                if settle > 0:
                    time.sleep(min(float(settle), 1.0))
                return True
        except (OSError, subprocess.SubprocessError, ValueError):
            time.sleep(step)
            continue
        time.sleep(step)
    return False


def _default_collab_send(from_pane, target_agent, text):
    import collab as afc_collab  # noqa: PLC0415
    afc_collab.assign_names()
    return afc_collab.send(from_pane, f"@{target_agent.lstrip('@')}", text, auto_on=True)


def _set_qa_wait_status(pane_ref, status_text, notify_msg="", proj="", tmux_runner=None):
    """Best-effort update of @qa_status banner on the window's QA pane (plus optional tmux toast)."""
    ref = (pane_ref or os.environ.get("TMUX_PANE") or "").strip()
    if not ref:
        return ""
    run = tmux_runner or _default_tmux_run
    try:
        panes = _list_window_panes(ref, tmux_runner=run)
    except TicketError:
        return ""
    qa_p = next((p for p in panes if p["role"] == "qa"), None)
    if not qa_p:
        return ""
    if proj and tmux_runner is None and qa_p.get("path") and os.path.isdir(qa_p["path"]):
        try:
            if project_root(qa_p["path"]) != proj:
                return ""
        except TicketError:
            return ""
    if status_text:
        run(["set", "-p", "-t", qa_p["pane_id"], "@qa_status", status_text])
        if notify_msg:
            qa_lbl = f"@{qa_p['agent']}" if qa_p.get("agent") else qa_p["pane_id"]
            run(["display-message", "-d", "5000", notify_msg.format(qa=qa_lbl)])
    else:
        run(["set", "-pu", "-t", qa_p["pane_id"], "@qa_status"])
    return qa_p["pane_id"]


def _normalize_ticket_ids(ticket_id):
    """Normalize a single ticket id or sequence of ticket ids into a unique positive int list."""
    raw = ticket_id if isinstance(ticket_id, (list, tuple)) else [ticket_id]
    ids = []
    seen = set()
    for item in raw:
        if item is None:
            continue
        for part in str(item).split(","):
            tok = part.strip().lstrip("#")
            if not tok:
                continue
            if not tok.isdigit() or int(tok) <= 0:
                raise TicketError(f"invalid ticket id '{part}'")
            tid = int(tok)
            if tid not in seen:
                seen.add(tid)
                ids.append(tid)
    if not ids:
        raise TicketError("at least one ticket id is required")
    return ids


def dispatch_ticket(
    cwd, ticket_id, target_role="swe", from_pane="", note="",
    auto_spawn=True, swe_tool="", qa_tool="", actor="", role="lead",
    tmux_runner=None, collab_sender=None, wait_ready_fn=None, just_spawned=False, db=None,
):
    """Deliver 1 or N ticket briefs to target role pane (swe|lead|qa) via collab; auto-spawns missing split if requested."""
    proj = project_root(cwd)
    tr = (target_role or "swe").strip().lower()
    if tr not in VALID_PANE_ROLES:
        raise TicketError(f"invalid dispatch target role '{target_role}' (valid: lead, swe, qa)")
    fp = (from_pane or os.environ.get("TMUX_PANE") or "").strip()
    if not fp:
        raise TicketError("dispatch requires a tmux pane id (pass --pane %ID or run inside tmux)")

    cfg = get_project_config(cwd, db=db)
    _require_enabled(cfg)
    tids = _normalize_ticket_ids(ticket_id)
    tickets_list = [get_ticket(cwd, tid, db=db) for tid in tids]
    ticket = tickets_list[0]

    run = tmux_runner or _default_tmux_run
    panes = _list_window_panes(fp, tmux_runner=run)
    target = next((p for p in panes if p["role"] == tr), None)
    spawned_info = None
    newly_spawned = bool(just_spawned)
    if target is None and auto_spawn and tr in ("swe", "qa"):
        spawned_info = spawn_workers(
            cwd, lead_pane=fp, swe_tool=swe_tool, qa_tool=qa_tool,
            with_qa=(tr == "qa"),
            actor=actor, role=role, dry_run=False, auto_collab=True,
            tmux_runner=tmux_runner, db=db,
        )
        newly_spawned = bool((spawned_info.get("spawned") or {}).get(tr))
        panes = _list_window_panes(fp, tmux_runner=run)
        target = next((p for p in panes if p["role"] == tr), None)
    if target is None:
        raise TicketError(f"no pane with @role={tr} in window (run 'afc-ticket spawn' first)")

    if newly_spawned:
        if wait_ready_fn is not None:
            wait_ready_fn(target["pane_id"])
        elif tmux_runner is None and collab_sender is None:
            _wait_pane_prompt_ready(target["pane_id"], timeout=15.0)

    # Ensure @agent names are assigned before sending via collab
    target_agent = target["agent"]
    if not target_agent and collab_sender is None:
        try:
            import collab as afc_collab  # noqa: PLC0415
            afc_collab.assign_names()
            panes = _list_window_panes(fp, tmux_runner=run)
            refreshed = next((p for p in panes if p["pane_id"] == target["pane_id"]), None)
            if refreshed and refreshed["agent"]:
                target_agent = refreshed["agent"]
        except Exception:
            pass
    if not target_agent:
        target_agent = target["pane_id"]

    parts = _ticket_brief_parts(tickets_list, tr, pane_id=target["pane_id"], agent=target_agent, note=note)
    sender = collab_sender or _default_collab_send
    ids_disp = ", ".join(f"#{i}" for i in tids)
    delivery = None
    for k, part in enumerate(parts):
        try:
            delivery = sender(fp, target_agent, part)
        except Exception as e:
            sent_lbl = f"; part {k + 1}/{len(parts)} failed after {k} delivered" if len(parts) > 1 else ""
            raise TicketError(
                f"failed to deliver ticket {ids_disp} to {tr} ({target_agent}){sent_lbl}: {e}. "
                f"Nothing was logged; re-run the same dispatch to send the brief again"
            ) from e

    # Show "waiting for SWE" badge + toast only if an explicit legacy QA split exists; clear once QA receives work.
    if tr == "swe":
        _set_qa_wait_status(
            fp,
            f"waiting for SWE {ids_disp}",
            notify_msg=f"QA/Sec ({{qa}}): waiting for SWE to finish {ids_disp}",
            proj=proj,
            tmux_runner=run,
        )
    elif tr == "qa":
        run(["set", "-pu", "-t", target["pane_id"], "@qa_status"])

    now = time.time()
    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            for t in tickets_list:
                _log_event(
                    conn, proj, int(t["id"]), "dispatch",
                    from_status=t["status"], to_status=tr,
                    actor=actor or cfg["lead_agent"] or fp, role=role or "lead",
                    detail=f"target={target['pane_id']}(@{target_agent.lstrip('@')}) {note or ''}".strip(),
                    now=now,
                )
            conn.execute("COMMIT")
        except Exception:
            if conn.in_transaction:
                conn.execute("ROLLBACK")
            raise

    return {
        "project": proj,
        "ticket_id": int(tids[0]),
        "ticket_ids": tids,
        "count": len(tids),
        "target_role": tr,
        "target_pane": target["pane_id"],
        "target_agent": f"@{target_agent.lstrip('@')}" if not target_agent.startswith("%") else target_agent,
        "spawned": spawned_info.get("spawned") if spawned_info else {},
        "delivery": str(delivery) if delivery is not None else "sent",
        "brief": "\n\n".join(parts),
        "parts": len(parts),
    }


def spawn_workers(
    cwd, lead_pane="", swe_tool="", qa_tool="", swe_effort="", qa_effort="",
    actor="", role="lead", dry_run=False, auto_collab=True,
    ticket_id=None, with_qa=False, tmux_runner=None, collab_sender=None, wait_ready_fn=None, db=None,
):
    """From Lead pane, spawn Sr. SWE split (2-pane Pair Mode default; pass with_qa=True for optional legacy QA split)."""
    proj = project_root(cwd)
    r = _require_role(role, ("lead", "user"))
    do_refresh = (not dry_run) and (tmux_runner is None)
    defaults = resolve_role_models(cwd, refresh=do_refresh)
    swe_raw = (swe_tool or "").strip() or defaults["swe"]["spec"]
    qa_raw = (qa_tool or "").strip() or defaults["qa"]["spec"]
    swe_ef = parse_role_effort(swe_effort) if (swe_effort or "").strip() else defaults["swe"]["effort"]
    qa_ef = parse_role_effort(qa_effort) if (qa_effort or "").strip() else defaults["qa"]["effort"]
    swe_desc = describe_role_model_spec(swe_raw, effort=swe_ef, refresh=do_refresh)
    qa_desc = describe_role_model_spec(qa_raw, effort=qa_ef, refresh=do_refresh)
    swe_what, swe_model, swe_cli_ef, swe_canon, swe_latest = (
        swe_desc["pane_what"], swe_desc["model"], swe_desc["cli_effort"], swe_desc["spec"], swe_desc["latest_id"]
    )
    qa_what, qa_model, qa_cli_ef, qa_canon, qa_latest = (
        qa_desc["pane_what"], qa_desc["model"], qa_desc["cli_effort"], qa_desc["spec"], qa_desc["latest_id"]
    )

    lp = (lead_pane or os.environ.get("TMUX_PANE") or "").strip()
    if not lp:
        raise TicketError("spawn requires a tmux pane id (pass --pane %ID or run inside tmux)")

    cfg = get_project_config(cwd, db=db)
    _require_enabled(cfg)
    _require_lead_authority(cfg, r, actor)

    run = tmux_runner or _default_tmux_run
    panes = _list_window_panes(lp, tmux_runner=run)
    me = next((p for p in panes if p["pane_id"] == lp), None)
    if me is None:
        raise TicketError(f"pane {lp} not found in tmux window")

    win = me["window_id"]
    lead_pid = me["pid"] or "0"
    swe_existing = next((p["pane_id"] for p in panes if p["role"] == "swe"), "")
    qa_existing = next((p["pane_id"] for p in panes if p["role"] == "qa"), "")
    want_qa = bool(with_qa or (qa_tool or "").strip() or (qa_effort or "").strip())

    to_spawn = []
    if not swe_existing:
        to_spawn.append(("swe", swe_what, swe_model, swe_cli_ef, swe_ef, swe_canon, swe_latest))
    if want_qa and not qa_existing:
        to_spawn.append(("qa", qa_what, qa_model, qa_cli_ef, qa_ef, qa_canon, qa_latest))

    if dry_run:
        reused = [rl for rl, ex in (("swe", swe_existing), ("qa", qa_existing if want_qa else "")) if ex]
        return {
            "project": proj,
            "window_id": win,
            "lead_pane": lp,
            "swe_pane": swe_existing,
            "qa_pane": qa_existing,
            "with_qa": want_qa,
            "lead_spec": defaults["lead"]["spec"],
            "lead_effort": defaults["lead"]["effort"],
            "swe_spec": swe_canon,
            "swe_effort": swe_ef,
            "qa_spec": qa_canon if want_qa else "",
            "qa_effort": qa_ef if want_qa else "",
            "would_spawn": [
                {"role": rl, "tool": pw, "model": md, "latest_id": lid, "effort": ef, "cli_effort": cef, "spec": sp}
                for rl, pw, md, cef, ef, sp, lid in to_spawn
            ],
            "reused": reused,
            "dry_run": True,
        }

    # Ensure Lead pane is tagged @role=lead and synced in tickets.db if unassigned
    if me["role"] != "lead":
        run(["set", "-p", "-t", lp, "@role", "lead"])
    if not cfg["lead_agent"]:
        lead_name = f"@{me['agent']}" if me["agent"] else (actor or lp)
        assign_lead(cwd, lead_name, pane=lp, actor=actor or lead_name, transfer_tickets=False, db=db)

    agents_bin = os.path.join(real_home(), ".local", "bin", "agents")
    even_bin = os.path.join(real_home(), ".local", "bin", "afc-even")
    spawned = {}
    last_target = lp
    tids = _normalize_ticket_ids(ticket_id) if ticket_id is not None else []

    for rl, pw, md, cef, ef, sp, _lid in to_spawn:
        env_parts = []
        if md:
            env_parts.append(f"AFC_PANE_MODEL={_sh_quote(md)}")
        if cef:
            env_parts.append(f"AFC_PANE_EFFORT={_sh_quote(cef)}")
        env_prefix = (" ".join(env_parts) + " ") if env_parts else ""
        pane_cmd = f"{env_prefix}'{agents_bin}' --pane {pw} {lead_pid}"
        rc, new_id, err = run(["split-window", "-h", "-P", "-F", "#{pane_id}", "-t", last_target, pane_cmd])
        if rc != 0 or not new_id:
            raise TicketError(f"failed to spawn {rl} split: {err or f'exit {rc}'}")
        run(["set", "-p", "-t", new_id, "@role", rl])
        if rl == "qa":
            wait_lbl = f"waiting for SWE {', '.join('#' + str(i) for i in tids)}" if tids else "waiting for SWE"
            run(["set", "-p", "-t", new_id, "@qa_status", wait_lbl])
            if not tids:
                run(["display-message", "-d", "5000", f"QA/Sec ({new_id}): {wait_lbl}"])
        spawned[rl] = new_id
        last_target = new_id

    collab_on = False
    if auto_collab and win:
        rc_c, _, _ = run(["set-option", "-w", "-t", win, "@collab", "on"])
        if rc_c == 0:
            run(["set-option", "-wu", "-t", win, "@collab_n"])
            run(["set-option", "-wu", "-t", win, "@collab_stopped"])
            collab_on = True

    if spawned and win:
        run(["run-shell", "-b", f"'{even_bin}' --window {win}"])

    now = time.time()
    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            _log_event(
                conn, proj, None, "spawn_workers",
                actor=actor or cfg["lead_agent"] or lp, role=r,
                detail=(
                    f"spawned={json.dumps(spawned)} swe={swe_canon}/{swe_ef}"
                    + (f" qa={qa_canon}/{qa_ef}" if want_qa else " mode=pair")
                    + f" reused_swe={swe_existing or '-'} reused_qa={qa_existing or '-'} collab={'on' if collab_on else 'off'}"
                ),
                now=now,
            )
            conn.execute("COMMIT")
        except Exception:
            if conn.in_transaction:
                conn.execute("ROLLBACK")
            raise

    dispatched = None
    if tids:
        dispatched = dispatch_ticket(
            cwd, tids if len(tids) > 1 else tids[0], target_role="swe", from_pane=lp,
            auto_spawn=False, actor=actor, role=r,
            tmux_runner=tmux_runner, collab_sender=collab_sender,
            wait_ready_fn=wait_ready_fn, just_spawned=bool(spawned.get("swe")), db=db,
        )

    reused = [rl for rl, ex in (("swe", swe_existing), ("qa", qa_existing if want_qa else "")) if ex]
    return {
        "project": proj,
        "window_id": win,
        "lead_pane": lp,
        "swe_pane": swe_existing or spawned.get("swe", ""),
        "qa_pane": qa_existing or spawned.get("qa", ""),
        "with_qa": want_qa,
        "lead_spec": defaults["lead"]["spec"],
        "lead_effort": defaults["lead"]["effort"],
        "swe_spec": swe_canon,
        "swe_effort": swe_ef,
        "qa_spec": qa_canon if want_qa else "",
        "qa_effort": qa_ef if want_qa else "",
        "collab_enabled": collab_on,
        "spawned": spawned,
        "reused": reused,
        "dispatched": dispatched,
        "dry_run": False,
    }


def _sh_quote(s):
    return "'" + str(s).replace("'", "'\"'\"'") + "'"


def _tmux_dq_escape(s):
    """Escape a shell command string for embedding inside tmux double-quoted run-shell -b \"...\"."""
    return (
        str(s)
        .replace("\\", "\\\\")
        .replace('"', '\\"')
        .replace("$", "\\$")
        .replace("#", "##")
    )


def _tmux_fmt_escape(s):
    """Escape '#' in tmux display-menu titles/labels so dynamic text cannot trigger tmux formats or #(...)."""
    return str(s).replace("#", "##")


def _menu_run_shell(sh_cmd):
    """Build a display-menu run-shell -b action that preserves literal $$ / # / quotes and suppresses stdout."""
    return f'run-shell -b "{_tmux_dq_escape(sh_cmd)} >/dev/null 2>&1"'


def build_role_menu_args(client, pane_id, cwd, current_role="", agent="", db=None):
    """Build tmux display-menu argv for Alt+R role picker & workflow toggle."""
    cfg = get_project_config(cwd, db=db)
    cur_r = (current_role or "").strip().lower() or "solo"
    lead_lbl = _tmux_fmt_escape(cfg["lead_agent"] or "none")
    wf_on = bool(cfg["enabled"])
    tk_bin = os.path.join(real_home(), ".local", "bin", "afc-ticket")
    db_flag = f" --db {_sh_quote(db)}" if db else ""
    base = f"{_sh_quote(tk_bin)} --notify --cwd {_sh_quote(cwd)}{db_flag}"
    ag_flag = f" --agent {_sh_quote(agent)}" if agent else ""

    title = f"#[align=centre] Role: {cur_r.upper()} · Lead: {lead_lbl} · Ticket: {'ON' if wf_on else 'OFF'} "
    toggle_cmd = "off" if wf_on else "on"
    toggle_lbl = "Turn ticket workflow OFF" if wf_on else "Turn ticket workflow ON"
    aa_on = bool(cfg.get("auto_approve"))
    aa_cmd = "auto-approve off" if aa_on else "auto-approve on"
    aa_lbl = "Auto-approve after QA: ON (turn OFF)" if aa_on else "Auto-approve after QA: OFF (turn ON)"
    rmodels = resolve_role_models(cwd)
    swe_lbl = _tmux_fmt_escape(f"{rmodels['swe']['spec']}/{rmodels['swe']['effort']}")
    qa_lbl = _tmux_fmt_escape(f"{rmodels['qa']['spec']}/{rmodels['qa']['effort']}")

    return [
        "display-menu", "-M", "-c", client, "-x", "C", "-y", "C", "-T", title,
        "Assign Lead (scope + code + QA)", "l",
        _menu_run_shell(f"{base} role-set {_sh_quote(pane_id)} lead{ag_flag}"),
        "Assign Sr. SWE (execute + swarm)", "s",
        _menu_run_shell(f"{base} role-set {_sh_quote(pane_id)} swe"),
        "Assign QA / SecOps (legacy 3rd pane)", "q",
        _menu_run_shell(f"{base} role-set {_sh_quote(pane_id)} qa"),
        "Clear role (solo agent)", "c",
        _menu_run_shell(f"{base} role-set {_sh_quote(pane_id)} clear"),
        "",
        f"Spawn Sr. SWE ({swe_lbl})", "w",
        _menu_run_shell(f"{base} spawn --pane {_sh_quote(pane_id)} --role user"),
        aa_lbl, "a",
        _menu_run_shell(f"{base} {aa_cmd}"),
        toggle_lbl, "t",
        _menu_run_shell(f"{base} {toggle_cmd}"),
    ]


_BOARD_STATUS_RANK = {
    "wait_user": 0,
    "blocked": 1,
    "doing": 2,
    "qa": 3,
    "passed": 4,
    "ready": 5,
}


_BOARD_SEV_TAG = {
    "critical": "#[fg=#f7768e,bold][CRIT]#[nobold,default]",
    "high":     "#[fg=#ff9e64][HIGH]#[default]",
    "medium":   "#[fg=#e0af68][MED]#[default]",
    "low":      "#[fg=#565f89][LOW]#[default]",
}


def _severity_rank(ticket):
    """Sort key: most severe first; a ticket without a severity sorts after 'low'."""
    sev = (ticket.get("severity") or "").strip()
    return VALID_SEVERITIES.index(sev) if sev in VALID_SEVERITIES else len(VALID_SEVERITIES)


_BOARD_SECTIONS = (
    (("wait_user", "blocked"), "WAITING / BLOCKED", "#bb9af7"),
    (("doing",), "IN PROGRESS", "#7aa2f7"),
    (("qa",), "FOR QA", "#e0af68"),
    (("passed",), "PASSED (APPROVE)", "#9ece6a"),
    (("ready",), "OPEN", "#a9b1d6"),
)

_BOARD_BADGE = {
    "wait_user": "#[fg=#bb9af7,bold]? WAIT YOU#[nobold,default]",
    "blocked":   "#[fg=#f7768e,bold]! BLOCKED #[nobold,default]",
    "doing":     "#[fg=#7aa2f7,bold]▶ IN PROG #[nobold,default]",
    "qa":        "#[fg=#e0af68,bold]◎ FOR QA  #[nobold,default]",
    "passed":    "#[fg=#9ece6a,bold]✓ PASSED  #[nobold,default]",
    "ready":     "#[fg=#a9b1d6]☐ OPEN    #[default]",
    "done":      "#[fg=#9ece6a]✓ DONE    #[default]",
}


def build_board_menu_args(client, pane_id, cwd, db=None, live_panes=None):
    """Build tmux display-menu argv for Alt+B ticket board grouped by status (In Progress, For QA, Open, Done)."""
    st = status_summary(cwd, db=db)
    c = st["counts"]
    tk_bin = os.path.join(real_home(), ".local", "bin", "afc-ticket")
    db_flag = f" --db {_sh_quote(db)}" if db else ""
    base = f"{_sh_quote(tk_bin)} --notify --cwd {_sh_quote(cwd)}{db_flag}"
    wf_on = bool(st["enabled"])
    live = live_panes if live_panes is not None else _list_live_panes()

    def _pick_pane(owner_pane, lead_pane, allow_lead=True):
        if owner_pane and (live is None or owner_pane in live):
            return owner_pane
        if allow_lead and lead_pane and (live is None or lead_pane in live):
            return lead_pane
        return owner_pane or (lead_pane if allow_lead else "")

    proj_name = _tmux_fmt_escape(os.path.basename(st["project"]) or st["project"])
    title = (
        f"#[align=centre] Board ({'ON' if wf_on else 'OFF'}) · {proj_name} · "
        f"▶{c['doing']} QA:{c['qa']} ?{c['wait_user']} !{c['blocked']} ☐{c['ready']} ✓{c['done']} "
    )
    args = ["display-menu", "-M", "-c", client, "-x", "C", "-y", "C", "-T", title, "--"]

    summary_lbl = (
        f"-#[nodim,fg=#7aa2f7,bold]InProg:{c['doing']}#[nobold,fg=#565f89] · "
        f"#[fg=#e0af68,bold]ForQA:{c['qa']}#[nobold,fg=#565f89] · "
        f"#[fg=#bb9af7,bold]WaitYou:{c['wait_user']}#[nobold,fg=#565f89] · "
        f"#[fg=#f7768e,bold]Blocked:{c['blocked']}#[nobold,fg=#565f89] · "
        f"#[fg=#a9b1d6]Open:{c['ready']}#[fg=#565f89] · "
        f"#[fg=#9ece6a,bold]Done:{c['done']}#[default]"
    )
    args += [summary_lbl, "", ""]
    proj_devs = st.get("devs") or []
    if proj_devs:
        if len(proj_devs) == 1:
            devs_txt = f"Devs: 1 (solo: {_tmux_fmt_escape(proj_devs[0])})"
        else:
            devs_txt = f"Devs: {len(proj_devs)} ({_tmux_fmt_escape(', '.join(proj_devs[:6]))})"
        args += [f"-#[nodim,fg=#7dcfff]{devs_txt}#[default]", "", ""]
    proj_groups = st.get("groups") or []
    indiv_info = st.get("individual") or {}
    if proj_groups:
        g_parts = [f"{_tmux_fmt_escape(g['name'][:16])} {g['done']}/{g['total']}" for g in proj_groups[:4]]
        if len(proj_groups) > 4:
            g_parts.append(f"+{len(proj_groups) - 4} more")
        if int(indiv_info.get("total") or 0) > 0:
            g_parts.append(f"Individual {indiv_info.get('done', 0)}/{indiv_info.get('total', 0)}")
        args += [f"-#[nodim,fg=#bb9af7]Groups: {' · '.join(g_parts)}#[default]", "", ""]
    args += [""]

    all_rows = list_tickets(cwd, db=db)
    open_rows = [t for t in all_rows if t["status"] not in TERMINAL_STATUSES]
    open_rows.sort(key=lambda t: (_BOARD_STATUS_RANK.get(t["status"], 9), _severity_rank(t), t["id"]))
    done_rows = sorted(
        [t for t in all_rows if t["status"] == "done"],
        key=lambda t: (float(t.get("updated_at") or 0), t["id"]),
        reverse=True,
    )

    def _asg_tag(ticket):
        asg = (ticket.get("assignee") or "").strip()
        if not asg:
            return ""
        return f" #[fg=#7dcfff][{_tmux_fmt_escape(asg[:14])}]#[default]"

    def _grp_tag(ticket):
        grp = (ticket.get("group_name") or "").strip()
        if not grp:
            return ""
        return f" #[fg=#bb9af7][{_tmux_fmt_escape(grp[:16])}]#[default]"

    def _sev_tag(ticket):
        tag = _BOARD_SEV_TAG.get((ticket.get("severity") or "").strip())
        return f" {tag}" if tag else ""

    waiting =[t for t in open_rows if t["status"] in ("wait_user", "blocked")]
    if waiting:
        w0 = waiting[0]
        jump_pane = _pick_pane(w0.get("owner_pane") or "", st.get("lead_pane") or "", allow_lead=True)
        if jump_pane:
            wtitle = _tmux_fmt_escape(w0["title"][:34])
            wgrp = f" [{_tmux_fmt_escape(w0['group_name'][:14])}]" if w0.get("group_name") else ""
            wasg = f" [{_tmux_fmt_escape(w0['assignee'][:14])}]" if w0.get("assignee") else ""
            args += [
                f"Jump to oldest waiting: ##{w0['id']} [{w0['status']}]{wgrp}{wasg} {wtitle}", "j",
                f"select-pane -t {_sh_quote(jump_pane)}",
                "",
            ]

    if not open_rows and not done_rows:
        args += ["-(no tickets yet)", "", ""]
    else:
        lead_pane = st.get("lead_pane") or ""
        qa_pane = ""
        if any(t["status"] == "qa" for t in open_rows) and pane_id:
            try:
                qa_hit = next((p for p in _list_window_panes(pane_id) if p["role"] == "qa"), None)
                if qa_hit:
                    qa_pane = qa_hit["pane_id"]
            except TicketError:
                pass

        open_cap = 10 if done_rows else 12
        shown_open = open_rows[:open_cap]
        key_num = 1
        for statuses, heading, color in _BOARD_SECTIONS:
            group = [t for t in shown_open if t["status"] in statuses]
            if not group:
                continue
            total_g = sum(1 for t in open_rows if t["status"] in statuses)
            args += [f"-#[nodim,fg={color},bold]── {heading} ({total_g}) ──#[default]", "", ""]
            for t in group:
                key = str(key_num) if key_num <= 9 else ""
                key_num += 1
                ttitle = _tmux_fmt_escape(t["title"][:32])
                badge = _BOARD_BADGE.get(t["status"], f"[{t['status']}]")
                lbl = (
                    f"{badge} ##{t['id']} [{t['status']}]{_sev_tag(t)}{_grp_tag(t)}{_asg_tag(t)} "
                    f"{t['lane']}/{t['size']} {ttitle}"
                )
                allow_lead = t["status"] in ("wait_user", "blocked")
                pref_owner = qa_pane if (t["status"] == "qa" and qa_pane) else (t.get("owner_pane") or "")
                tpane = _pick_pane(pref_owner, lead_pane, allow_lead=allow_lead)
                cmd = f"select-pane -t {_sh_quote(tpane)}" if tpane else _menu_run_shell(f"{base} show {int(t['id'])}")
                args += [lbl, key, cmd]

        if done_rows:
            args += [f"-#[nodim,fg=#9ece6a,bold]── DONE ({len(done_rows)}) ──#[default]", "", ""]
            for t in done_rows[:3]:
                ttitle = _tmux_fmt_escape(t["title"][:32])
                lbl = (
                    f"{_BOARD_BADGE['done']} ##{t['id']} [done]{_sev_tag(t)}{_grp_tag(t)}{_asg_tag(t)} "
                    f"{t['lane']}/{t['size']} {ttitle}"
                )
                args += [lbl, "", _menu_run_shell(f"{base} show {int(t['id'])}")]

    aa_on = bool(st.get("auto_approve"))
    aa_cmd = "auto-approve off" if aa_on else "auto-approve on"
    aa_lbl = "Auto-approve after QA: ON (turn OFF)" if aa_on else "Auto-approve after QA: OFF (turn ON)"
    toggle_cmd = "off" if wf_on else "on"
    toggle_lbl = "Turn ticket workflow OFF" if wf_on else "Turn ticket workflow ON"
    args += ["", aa_lbl, "a", _menu_run_shell(f"{base} {aa_cmd}"), toggle_lbl, "t", _menu_run_shell(f"{base} {toggle_cmd}")]
    return args
