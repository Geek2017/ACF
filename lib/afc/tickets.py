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

SCHEMA_VERSION = 1

VALID_SIZES = ("trivial", "normal", "risky")
VALID_LANES = ("ui", "auto")
VALID_STATUSES = ("ready", "doing", "qa", "passed", "wait_user", "blocked", "done", "cancelled")
VALID_ROLES = ("lead", "swe", "qa", "user")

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
        conn.execute("COMMIT")
    except Exception:
        if conn.in_transaction:
            conn.execute("ROLLBACK")
        raise


def _row_dict(row):
    if row is None:
        return None
    d = dict(row)
    if "depends_on" in d and isinstance(d["depends_on"], str):
        try:
            d["depends_on"] = json.loads(d["depends_on"])
        except ValueError:
            d["depends_on"] = []
    if "enabled" in d:
        d["enabled"] = bool(d["enabled"])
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


def qa_pass(cwd, ticket_id, actor="", role="qa", workdir=None, note="", db=None):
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
            target = _next_status_after_qa_pass(row["size"], row["lane"])
            conn.execute(
                "UPDATE tickets SET status = ?, updated_at = ? WHERE id = ? AND project = ?",
                (target, now, int(ticket_id), proj),
            )
            _log_event(
                conn, proj, int(ticket_id), "qa_pass",
                from_status="qa", to_status=target,
                actor=actor, role=r, detail=note or "", now=now,
            )
            updated = conn.execute("SELECT * FROM tickets WHERE id = ?", (int(ticket_id),)).fetchone()
            conn.execute("COMMIT")
            return _row_dict(updated)
        except Exception:
            conn.execute("ROLLBACK")
            raise


def qa_fail(cwd, ticket_id, repro, actor="", role="qa", db=None):
    proj = project_root(cwd)
    r = _require_role(role, ("qa",))
    rep = (repro or "").strip()
    if not rep:
        raise TicketError("qa-fail requires --repro (no repro, no bounce)")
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
                ev = "qa_fail_blocked"
            else:
                target = "ready"
                ev = "qa_fail"
            conn.execute(
                """
                UPDATE tickets
                SET status = ?, bounces = ?, gate_runs = 0, owner = '', owner_pane = '',
                    claimed_at = 0, repro = ?, updated_at = ?
                WHERE id = ? AND project = ?
                """,
                (target, new_bounces, rep, now, int(ticket_id), proj),
            )
            _log_event(
                conn, proj, int(ticket_id), ev,
                from_status="qa", to_status=target,
                actor=actor, role=r, detail=f"bounce={new_bounces}/{MAX_BOUNCES}: {rep}", now=now,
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
