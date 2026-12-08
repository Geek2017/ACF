"""tickets: durable SQLite ticket state machine for Agentic CLI Fleet (Slice 1a).

Stores tickets, project config (on/off toggle, Lead assignment + handoff, fail-closed gate
command), and append-only audit events in a durable ext4 SQLite DB (WAL + BEGIN IMMEDIATE)
shared across all CLI providers and Antigravity multi-home panes.
"""
import hashlib
import json
import os
import pwd
import re
import sqlite3
import subprocess
import time

SCHEMA_VERSION = 2

VALID_SIZES = ("trivial", "normal", "risky")
VALID_LANES = ("ui", "auto")
VALID_STATUSES = ("ready", "doing", "qa", "passed", "wait_user", "blocked", "done", "cancelled")
VALID_ROLES = ("lead", "swe", "qa", "user")
VALID_PANE_ROLES = ("lead", "swe", "qa")
VALID_SPAWN_TOOLS = ("claude", "codex", "agy", "gemini", "copilot", "opencode", "devin")

ACTIVE_UI_STATUSES = ("doing", "qa", "wait_user")
TERMINAL_STATUSES = ("done", "cancelled")

MAX_BOUNCES = 2
MAX_GATE_RUNS = 3
MAX_INLINE_FILES = 1
MAX_INLINE_LINES = 10
DEFAULT_GATE_TIMEOUT = 180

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
    r"tests?/|__tests__/|spec/|specs/|"
    r"test[-_].+|.+[-_]test\.[^/]+|.+[._]spec\.[^/]+|.+Tests?\.[^/]+"
    r")$",
    re.I,
)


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


def project_root(cwd):
    """Canonical project root: main git repo (worktrees map to main repo), else realpath(cwd)."""
    if not cwd:
        raise TicketError("cwd is required")
    try:
        d = os.path.realpath(os.path.expanduser(cwd))
    except (OSError, ValueError) as e:
        raise TicketError(f"invalid cwd {cwd}: {e}") from e
    cur = d
    for _ in range(64):
        g = os.path.join(cur, ".git")
        if os.path.isdir(g):
            return cur
        if os.path.isfile(g):
            return _worktree_main(g) or cur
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
        created_by TEXT NOT NULL DEFAULT '',
        created_at REAL NOT NULL,
        updated_at REAL NOT NULL
    )
    """,
    "CREATE INDEX IF NOT EXISTS idx_tickets_proj_status ON tickets(project, status)",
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
        elif ver == 1:
            conn.execute("ALTER TABLE project_config ADD COLUMN sec_targets TEXT NOT NULL DEFAULT '[]'")
            conn.execute("ALTER TABLE tickets ADD COLUMN sec_checked INTEGER NOT NULL DEFAULT 0")
            conn.execute("ALTER TABLE tickets ADD COLUMN sec_notes TEXT NOT NULL DEFAULT ''")
            conn.execute(f"PRAGMA user_version = {SCHEMA_VERSION}")
        conn.execute("COMMIT")
    except Exception:
        if conn.in_transaction:
            conn.execute("ROLLBACK")
        raise


def _row_dict(row):
    if row is None:
        return None
    d = dict(row)
    for jkey in ("depends_on", "sec_targets"):
        if jkey in d and isinstance(d[jkey], str):
            try:
                d[jkey] = json.loads(d[jkey])
            except ValueError:
                d[jkey] = []
    for bkey in ("enabled", "sec_checked"):
        if bkey in d:
            d[bkey] = bool(d[bkey])
    return d


def _ensure_project_row(conn, proj, now):
    row = conn.execute("SELECT * FROM project_config WHERE project = ?", (proj,)).fetchone()
    if row is None:
        conn.execute(
            "INSERT INTO project_config (project, enabled, updated_at) VALUES (?, 1, ?)",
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
    if act != assigned:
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


def compute_tree_fingerprint(cwd):
    """Deterministic sha256 of `git diff HEAD --binary` plus sorted untracked non-ignored file hashes."""
    h = hashlib.sha256()
    diff_bytes = _git(cwd, ["diff", "HEAD", "--binary"], text=False)
    h.update(b"DIFF\0")
    h.update(diff_bytes)
    h.update(b"\0UNTRACKED\0")
    raw_untracked = _git(cwd, ["ls-files", "--others", "--exclude-standard", "-z"], text=False)
    paths = sorted(p for p in raw_untracked.split(b"\0") if p)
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


def _has_test_file(files):
    return any(TEST_FILE_RE.search(f) for f in files)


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


def run_gate(gate_cmd, cwd, timeout=DEFAULT_GATE_TIMEOUT):
    """Execute configured gate command in cwd with bounded timeout. Returns (rc, tail_output)."""
    cmd = (gate_cmd or "").strip()
    if not cmd:
        raise TicketError("fail-closed: no gate command configured (run 'afc-ticket set-gate \"<cmd>\"')")
    try:
        r = subprocess.run(
            ["bash", "-lc", cmd],
            cwd=cwd,
            capture_output=True,
            text=True,
            timeout=timeout,
        )
        out = ((r.stdout or "") + ("\n" + r.stderr if r.stderr else "")).strip()
        tail = "\n".join(out.splitlines()[-12:])[-800:]
        return r.returncode, tail
    except subprocess.TimeoutExpired:
        return 124, f"gate timed out after {timeout}s"
    except OSError as e:
        return 127, f"gate execution error: {e}"


def default_is_pane_alive(pane_id):
    """Check whether tmux pane_id currently exists. Supports AFC_LIVE_PANES override for tests."""
    if not pane_id:
        return False
    override = os.environ.get("AFC_LIVE_PANES")
    if override is not None:
        live = {p.strip() for p in override.split(",") if p.strip()}
        return pane_id in live
    sock_env = (os.environ.get("TMUX") or "").split(",")[0]
    cmd = ["tmux", "-S", sock_env] if sock_env else ["tmux", "-L", os.environ.get("AGENTS_SOCK") or "agents"]
    try:
        r = subprocess.run(cmd + ["list-panes", "-a", "-F", "#{pane_id}"], capture_output=True, text=True, timeout=3)
        if r.returncode != 0:
            return False
        return pane_id in {line.strip() for line in r.stdout.splitlines() if line.strip()}
    except (OSError, subprocess.SubprocessError):
        return False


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

def add_ticket(cwd, title, size="normal", lane="auto", accept="", depends_on=None, actor="", role="lead", db=None):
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
                    created_by, created_at, updated_at
                ) VALUES (?, ?, ?, ?, 'ready', ?, ?, ?, ?, ?)
                """,
                (proj, clean_title, sz, ln, acc, json.dumps(deps), actor or "", now, now),
            )
            tid = cur.lastrowid
            _log_event(
                conn, proj, tid, "add", from_status="", to_status="ready",
                actor=actor, role=r, detail=f"size={sz} lane={ln}", now=now,
            )
            row = conn.execute("SELECT * FROM tickets WHERE id = ?", (tid,)).fetchone()
            conn.execute("COMMIT")
            return _row_dict(row)
        except Exception:
            conn.execute("ROLLBACK")
            raise


def list_tickets(cwd, status=None, db=None):
    proj = project_root(cwd)
    with _connect(db) as conn:
        if status:
            st = status.strip().lower()
            if st not in VALID_STATUSES:
                raise TicketError(f"invalid status filter '{status}'")
            rows = conn.execute(
                "SELECT * FROM tickets WHERE project = ? AND status = ? ORDER BY id ASC",
                (proj, st),
            ).fetchall()
        else:
            rows = conn.execute(
                "SELECT * FROM tickets WHERE project = ? ORDER BY id ASC",
                (proj,),
            ).fetchall()
        return [_row_dict(r) for r in rows]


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
            "SELECT status, COUNT(*) AS n FROM tickets WHERE project = ? GROUP BY status",
            (proj,),
        ).fetchall()
        for r in rows:
            counts[r["status"]] = r["n"]
    return {
        "project": proj,
        "enabled": cfg["enabled"],
        "lead_agent": cfg["lead_agent"],
        "lead_pane": cfg["lead_pane"],
        "gate_cmd": cfg["gate_cmd"],
        "sec_targets": cfg.get("sec_targets") or [],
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
                SET status = 'doing', owner = ?, owner_pane = ?, claimed_at = ?, updated_at = ?
                WHERE id = ? AND project = ? AND status = 'ready'
                """,
                (own, pane or "", now, now, int(ticket_id), proj),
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
            return _row_dict(updated)
        except Exception:
            conn.execute("ROLLBACK")
            raise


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


def _next_status_after_gate(size, lane):
    """Single routing table (S6): trivial skips QA; ui or risky routes through wait_user."""
    if size == "trivial":
        return "wait_user" if lane == "ui" else "done"
    return "qa"


def _next_status_after_qa_pass(size, lane):
    """Single routing table (S6) for qa-pass."""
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

    # Lane invariants checked before committing state change
    commit_sha = ""
    tree_fp = ""
    if lane == "ui":
        tree_fp = compute_tree_fingerprint(wdir)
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

            target_status = _next_status_after_gate(size, lane)
            conn.execute(
                """
                UPDATE tickets
                SET status = ?, gate_runs = ?, commit_sha = ?, tree_fp = ?, updated_at = ?
                WHERE id = ? AND project = ?
                """,
                (target_status, new_runs, commit_sha, tree_fp, now2, int(ticket_id), proj),
            )
            _log_event(
                conn, proj, int(ticket_id), "ready_qa",
                from_status="doing", to_status=target_status,
                actor=actor, role=r,
                detail=f"gate=pass run={new_runs}/{MAX_GATE_RUNS} fp={tree_fp[:12] if tree_fp else commit_sha[:12]}",
                now=now2,
            )
            updated = conn.execute("SELECT * FROM tickets WHERE id = ?", (int(ticket_id),)).fetchone()
            conn.execute("COMMIT")
            return _row_dict(updated)
        except Exception:
            if conn.in_transaction:
                conn.execute("ROLLBACK")
            raise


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
    target_status = "wait_user" if lane == "ui" else "done"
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


def sec_check(cwd, ticket_id, target, note, actor="", role="qa", db=None):
    """Record a White-Hat security check by QA against an explicitly allowlisted owned target."""
    proj = project_root(cwd)
    r = _require_role(role, ("qa",))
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


def qa_pass(cwd, ticket_id, actor="", role="qa", workdir=None, note="", sec_target="", sec_note="", db=None):
    proj = project_root(cwd)
    wdir = os.path.realpath(os.path.expanduser(workdir or cwd))
    r = _require_role(role, ("qa",))
    now = time.time()

    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            cfg = _ensure_project_row(conn, proj, now)
            _require_enabled(cfg)
            row = conn.execute(
                "SELECT * FROM tickets WHERE id = ? AND project = ?", (int(ticket_id), proj)
            ).fetchone()
            if row is None:
                raise TicketError(f"ticket #{ticket_id} not found")
            if row["status"] != "qa":
                raise TicketError(f"ticket #{ticket_id} must be 'qa' for qa-pass (is '{row['status']}')")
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
            target = _next_status_after_qa_pass(row["size"], row["lane"])
            conn.execute(
                "UPDATE tickets SET status = ?, sec_checked = ?, sec_notes = ?, updated_at = ? WHERE id = ? AND project = ?",
                (target, 1 if sec_done else 0, sec_notes, now, int(ticket_id), proj),
            )
            _log_event(
                conn, proj, int(ticket_id), "qa_pass",
                from_status="qa", to_status=target,
                actor=actor, role=r, detail=note or (sec_notes if sec_done else ""), now=now,
            )
            updated = conn.execute("SELECT * FROM tickets WHERE id = ?", (int(ticket_id),)).fetchone()
            conn.execute("COMMIT")
            return _row_dict(updated)
        except Exception:
            conn.execute("ROLLBACK")
            raise


def qa_fail(cwd, ticket_id, repro, actor="", role="qa", is_sec=False, db=None):
    proj = project_root(cwd)
    r = _require_role(role, ("qa",))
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
            return _row_dict(updated)
        except Exception:
            conn.execute("ROLLBACK")
            raise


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
                    gate_runs = 0, repro = ?, updated_at = ?
                WHERE id = ? AND project = ?
                """,
                (clean_note, now, int(ticket_id), proj),
            )
            _log_event(
                conn, proj, int(ticket_id), "reject",
                from_status="wait_user", to_status="ready",
                actor=actor, role=r, detail=clean_note, now=now,
            )
            updated = conn.execute("SELECT * FROM tickets WHERE id = ?", (int(ticket_id),)).fetchone()
            conn.execute("COMMIT")
            return _row_dict(updated)
        except Exception:
            conn.execute("ROLLBACK")
            raise


def unblock_ticket(cwd, ticket_id, note="", actor="user", role="user", db=None):
    """Unblock a blocked ticket -> ready (user-only waiver; resets bounces & gate_runs)."""
    proj = project_root(cwd)
    r = _require_role(role, ("user",))
    now = time.time()
    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            cfg = _ensure_project_row(conn, proj, now)
            _require_enabled(cfg)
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
        cleared_lead = clear_lead(cwd, pane_id=pid_str, actor=actor or "user", db=db)
        return {"pane_id": pid_str, "role": "", "cleared_panes": [], "cleared_lead": cleared_lead, "handoff": None}

    resolved_agent = (agent or "").strip()
    if rv == "lead":
        panes = _list_window_panes(pid_str, tmux_runner=run)
        for p in panes:
            if p["pane_id"] == pid_str and not resolved_agent and p["agent"]:
                resolved_agent = f"@{p['agent']}" if not p["agent"].startswith("@") else p["agent"]
            elif p["pane_id"] != pid_str and p["role"] == "lead":
                run(["set", "-pu", "-t", p["pane_id"], "@role"])
                cleared_panes.append(p["pane_id"])

    rc, _, err = run(["set", "-p", "-t", pid_str, "@role", rv])
    if rc != 0:
        raise TicketError(f"failed to set @role={rv} on {pid_str}: {err}")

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
        "handoff": handoff,
    }


def spawn_workers(
    cwd, lead_pane="", swe_tool="claude", qa_tool="claude",
    actor="", role="lead", dry_run=False, tmux_runner=None, db=None,
):
    """From Lead pane (when 1 split is open), spawn up to 2 worker splits: SWE and QA/Sec (never duplicates)."""
    proj = project_root(cwd)
    r = _require_role(role, ("lead", "user"))
    st = (swe_tool or "claude").strip().lower()
    qt = (qa_tool or "claude").strip().lower()
    if st not in VALID_SPAWN_TOOLS:
        raise TicketError(f"invalid --swe-tool '{swe_tool}' (valid: {', '.join(VALID_SPAWN_TOOLS)})")
    if qt not in VALID_SPAWN_TOOLS:
        raise TicketError(f"invalid --qa-tool '{qa_tool}' (valid: {', '.join(VALID_SPAWN_TOOLS)})")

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

    to_spawn = []
    if not swe_existing:
        to_spawn.append(("swe", st))
    if not qa_existing:
        to_spawn.append(("qa", qt))

    if dry_run:
        return {
            "project": proj,
            "window_id": win,
            "lead_pane": lp,
            "swe_pane": swe_existing,
            "qa_pane": qa_existing,
            "would_spawn": [{"role": rl, "tool": tl} for rl, tl in to_spawn],
            "reused": [rl for rl, ex in (("swe", swe_existing), ("qa", qa_existing)) if ex],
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

    for rl, tl in to_spawn:
        pane_cmd = f"'{agents_bin}' --pane {tl} {lead_pid}"
        rc, new_id, err = run(["split-window", "-h", "-P", "-F", "#{pane_id}", "-t", last_target, pane_cmd])
        if rc != 0 or not new_id:
            raise TicketError(f"failed to spawn {rl} split: {err or f'exit {rc}'}")
        run(["set", "-p", "-t", new_id, "@role", rl])
        spawned[rl] = new_id
        last_target = new_id

    if spawned and win:
        run(["run-shell", "-b", f"'{even_bin}' --window {win}"])

    now = time.time()
    with _connect(db) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            _log_event(
                conn, proj, None, "spawn_workers",
                actor=actor or cfg["lead_agent"] or lp, role=r,
                detail=f"spawned={json.dumps(spawned)} reused_swe={swe_existing or '-'} reused_qa={qa_existing or '-'}",
                now=now,
            )
            conn.execute("COMMIT")
        except Exception:
            if conn.in_transaction:
                conn.execute("ROLLBACK")
            raise

    return {
        "project": proj,
        "window_id": win,
        "lead_pane": lp,
        "swe_pane": swe_existing or spawned.get("swe", ""),
        "qa_pane": qa_existing or spawned.get("qa", ""),
        "spawned": spawned,
        "reused": [rl for rl, ex in (("swe", swe_existing), ("qa", qa_existing)) if ex],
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

    return [
        "display-menu", "-c", client, "-x", "C", "-y", "C", "-T", title,
        "Assign Lead (auto-handoff from prev Lead)", "l",
        _menu_run_shell(f"{base} role-set {_sh_quote(pane_id)} lead{ag_flag}"),
        "Assign SWE (execution only — no re-plan)", "s",
        _menu_run_shell(f"{base} role-set {_sh_quote(pane_id)} swe"),
        "Assign QA / White-Hat SecOps", "q",
        _menu_run_shell(f"{base} role-set {_sh_quote(pane_id)} qa"),
        "Clear role (solo agent)", "c",
        _menu_run_shell(f"{base} role-set {_sh_quote(pane_id)} clear"),
        "",
        "Spawn SWE + QA/Sec splits (2 workers)", "w",
        _menu_run_shell(f"{base} spawn --pane {_sh_quote(pane_id)} --role user"),
        toggle_lbl, "t",
        _menu_run_shell(f"{base} {toggle_cmd}"),
    ]


def build_board_menu_args(client, pane_id, cwd, db=None):
    """Build tmux display-menu argv for Alt+B ticket board + jump to oldest waiting item."""
    st = status_summary(cwd, db=db)
    c = st["counts"]
    tk_bin = os.path.join(real_home(), ".local", "bin", "afc-ticket")
    db_flag = f" --db {_sh_quote(db)}" if db else ""
    base = f"{_sh_quote(tk_bin)} --notify --cwd {_sh_quote(cwd)}{db_flag}"
    wf_on = bool(st["enabled"])

    title = (
        f"#[align=centre] Board ({'ON' if wf_on else 'OFF'}) "
        f"▶{c['doing']} ?{c['wait_user']} !{c['blocked']} ☐{c['ready']} "
    )
    args = ["display-menu", "-c", client, "-x", "C", "-y", "C", "-T", title]

    open_rows = [
        t for t in list_tickets(cwd, db=db)
        if t["status"] not in TERMINAL_STATUSES
    ]
    waiting = [t for t in open_rows if t["status"] in ("wait_user", "blocked")]
    if waiting:
        w0 = waiting[0]
        jump_pane = w0.get("owner_pane") or st.get("lead_pane") or ""
        if jump_pane:
            wtitle = _tmux_fmt_escape(w0["title"][:34])
            args += [
                f"Jump to oldest waiting: ##{w0['id']} [{w0['status']}] {wtitle}", "j",
                f"select-pane -t {_sh_quote(jump_pane)}",
                "",
            ]

    if not open_rows:
        args += ["(no open tickets)", "", ""]
    else:
        for idx, t in enumerate(open_rows[:12]):
            key = str(idx + 1) if idx < 9 else ""
            ttitle = _tmux_fmt_escape(t["title"][:36])
            lbl = f"##{t['id']} [{t['status']}] {t['lane']}/{t['size']} {ttitle}"
            tpane = t.get("owner_pane") or (st.get("lead_pane") if t["status"] == "wait_user" else "")
            cmd = f"select-pane -t {_sh_quote(tpane)}" if tpane else ""
            args += [lbl, key, cmd]

    toggle_cmd = "off" if wf_on else "on"
    toggle_lbl = "Turn ticket workflow OFF" if wf_on else "Turn ticket workflow ON"
    args += ["", toggle_lbl, "t", _menu_run_shell(f"{base} {toggle_cmd}")]
    return args
