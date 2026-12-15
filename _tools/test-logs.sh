#!/usr/bin/env bash
# test-logs.sh: tests for bin/afc-logs (chat log ingestion, redaction, SQLite locking/journal mode,
# search/show/handoff/summary, and boundary/failure paths). Touches nothing of yours: its own fake
# HOME, cache, project folder and synthetic Claude/Codex/Gemini chat files under one temp folder.
#
#   bash _tools/test-logs.sh              test bin/afc-logs of this folder
#   bash _tools/test-logs.sh --keep       leave the temp folder for inspection
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
LOGS="$HERE/bin/afc-logs"
KEEP=0
while (( $# )); do
  case "$1" in
    --keep) KEEP=1 ;;
    *) sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
  esac
  shift
done

T=$(mktemp -d /tmp/acf-test-logs.XXXXXX)
trap '(( KEEP )) && echo "kept: $T" || rm -rf "$T"' EXIT

H="$T/home"
PROJ="$T/proj"
CACHE="$T/cache"
LIST="$T/log-projects"
mkdir -p "$H/.config/agents" "$H/.claude/projects/testproj" \
         "$H/.codex/sessions/2026/11/25" \
         "$H/.gemini/tmp/projhash/chats" \
         "$PROJ" "$CACHE"

# Synthetic project marker
printf 'proj\n' > "$PROJ/CLAUDE.md"
printf '%s\n' "$PROJ" > "$H/.gemini/tmp/projhash/.project_root"

# Synthetic Claude JSONL with secrets + one malformed line
CLAUDE_SRC="$H/.claude/projects/testproj/11111111-1111-1111-1111-111111111111.jsonl"
cat > "$CLAUDE_SRC" <<EOF
{"type":"user","timestamp":"2026-11-25T10:00:00Z","cwd":"$PROJ","message":{"role":"user","content":"Fix token sk-ant-1234567890abcdefghij and API_KEY=supersecretvalue99 and https://alice:hunter2@db.local/app"}}
not valid json at all {{{
{"type":"assistant","timestamp":"2026-11-25T10:00:05Z","cwd":"$PROJ","message":{"role":"assistant","model":"claude-opus-4-7","content":[{"type":"text","text":"Checked ghp_ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 and fixed the parser."}]}}
EOF

# Synthetic Codex JSONL
CODEX_SRC="$H/.codex/sessions/2026/11/25/rollout-2026-11-25T10-01-00-22222222-2222-2222-2222-222222222222.jsonl"
cat > "$CODEX_SRC" <<EOF
{"timestamp":"2026-11-25T10:01:00Z","type":"session_meta","payload":{"id":"22222222-2222-2222-2222-222222222222","cwd":"$PROJ"}}
{"timestamp":"2026-11-25T10:01:02Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Audit codex migration path"}]}}
{"timestamp":"2026-11-25T10:01:06Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Verified codex rollout ingestion."}]}}
EOF

# Synthetic Gemini JSONL
GEMINI_SRC="$H/.gemini/tmp/projhash/chats/session-2026-11-25T10-02-33333333.jsonl"
cat > "$GEMINI_SRC" <<EOF
{"sessionId":"33333333-3333-3333-3333-333333333333","startTime":"2026-11-25T10:02:00.000Z"}
{"id":"m1","type":"user","timestamp":"2026-11-25T10:02:01.000Z","content":"Check gemini effort limits"}
{"id":"m2","type":"gemini","timestamp":"2026-11-25T10:02:04.000Z","model":"gemini-4-neon","content":"Gemini effort is verified."}
EOF

run_logs() {
  env -u AFC_LOGS_CACHE -u AFC_LOGS_LIST -u AFC_LOGS_HOME \
    HOME="$H" AFC_LOGS_CACHE="$CACHE" AFC_LOGS_LIST="$LIST" AFC_LOGS_HOME="$PROJ" \
    python3 "$LOGS" "$@"
}

pass=0; fail=0
ok()  { echo "  ok:   $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL: $1${2:+ ($2)}"; fail=$((fail + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1" "${3:-}"; fi; }

echo "1. Dry-run and initial ingestion"
dry_out=$(run_logs run --dry-run --force 2>&1)
check "dry-run reports changed files without creating acf.db" \
  '[[ "$dry_out" == *"DRY RUN:"* && ! -e "$PROJ/logs/acf/acf.db" ]]' "$dry_out"

run_out=$(run_logs run --force 2>&1)
DB="$PROJ/logs/acf/acf.db"
check "run --force creates acf.db and ingests Claude, Codex, Gemini" \
  '[[ -f "$DB" && "$run_out" == *"claude"* && "$run_out" == *"codex"* && "$run_out" == *"gemini"* ]]' "$run_out"

echo "2. SQLite safety, journal mode, permissions, and concurrent RO reader"
py_check=$(python3 - "$DB" <<'PY'
import os, sqlite3, sys
db_path = sys.argv[1]
mode = os.stat(db_path).st_mode & 0o777
con = sqlite3.connect(db_path, timeout=10)
jm = con.execute("PRAGMA journal_mode").fetchone()[0].lower()
threads = dict(con.execute("SELECT tool, count(*) FROM threads GROUP BY tool").fetchall())
texts = [r[0] for r in con.execute("SELECT text FROM entries").fetchall()]
# Concurrent read-only connection while writer connection is open
ro = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=5)
ro_count = ro.execute("SELECT count(*) FROM entries").fetchone()[0]
ro.close()
con.close()
joined = "\n".join(texts)
print(f"mode={oct(mode)} jm={jm} tools={sorted(threads.items())} ro={ro_count}")
assert mode == 0o600, f"expected 0600, got {oct(mode)}"
assert jm == "delete", f"expected delete journal mode for NTFS safety, got {jm}"
assert threads.get("claude") == 1 and threads.get("codex") == 1 and threads.get("gemini") == 1, threads
assert ro_count >= 6, f"expected >=6 entries, got {ro_count}"
# Secret redaction checks
for leak in ("sk-ant-1234567890abcdefghij", "supersecretvalue99", "hunter2", "ghp_ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"):
    assert leak not in joined, f"secret leaked into acf.db: {leak}"
assert "[redacted]" in joined, "expected [redacted] marker"
assert "fixed the parser" in joined and "Verified codex rollout ingestion" in joined and "Gemini effort is verified" in joined
PY
)
rc=$?
check "acf.db is 0600, DELETE journal mode, concurrent RO safe, and redacts all secrets" '[[ $rc -eq 0 ]]' "$py_check"

echo "3. Incremental append and file truncation re-read"
cat >> "$CLAUDE_SRC" <<EOF
{"type":"user","timestamp":"2026-11-25T10:05:00Z","cwd":"$PROJ","message":{"role":"user","content":"Follow-up incremental marker alpha99"}}
EOF
inc_out=$(run_logs run --force 2>&1)
check "incremental run appends only the new entry" \
  '[[ "$inc_out" == *"1 changed source file(s), added 1 entries"* ]]' "$inc_out"

# Truncate/rewrite smaller file: offset must reset to 0
cat > "$CLAUDE_SRC" <<EOF
{"type":"user","timestamp":"2026-11-25T10:06:00Z","cwd":"$PROJ","message":{"role":"user","content":"Rewritten shorter file marker beta77"}}
EOF
trunc_out=$(run_logs run --force 2>&1)
srch_beta=$(cd "$PROJ" && run_logs search beta77 2>&1)
check "truncated source file re-reads from byte 0" \
  '[[ "$srch_beta" == *"beta77"* ]]' "$trunc_out | $srch_beta"

echo "4. CLI query commands (status, threads, search, show, handoff, summary, prune-md)"
st_out=$(cd "$PROJ" && run_logs status 2>&1)
check "status reports threads and entries" '[[ "$st_out" == *"threads"* ]]' "$st_out"

th_out=$(cd "$PROJ" && run_logs threads 2>&1)
check "threads lists all 3 providers" '[[ "$th_out" == *"claude"* && "$th_out" == *"codex"* && "$th_out" == *"gemini"* ]]' "$th_out"

sh_out=$(cd "$PROJ" && run_logs show 11111111 2>&1)
check "show prints thread by prefix id" '[[ "$sh_out" == *"fixed the parser"* ]]' "$sh_out"

ho_out=$(cd "$PROJ" && run_logs handoff 11111111 --stdout 2>&1)
check "handoff --stdout emits pickup brief" '[[ "$ho_out" == *"acf.db"* && "$ho_out" == *"fixed the parser"* ]]' "$ho_out"

sum_out=$(cd "$PROJ" && run_logs summary "$PROJ" --stdout 2>&1)
sum_lines=$(printf '%s\n' "$sum_out" | wc -l)
check "summary --stdout is capped at <=50 lines" '[[ -n "$sum_out" && $sum_lines -le 50 ]]' "lines=$sum_lines"

pr_out=$(cd "$PROJ" && run_logs prune-md --dry-run 2>&1)
check "prune-md --dry-run succeeds cleanly" '[[ "$pr_out" == *"DRY RUN:"* ]]' "$pr_out"

echo "5. Boundary and failure cases"
(cd "$PROJ" && run_logs show nonexistent-id-9999 >/dev/null 2>&1); bad_rc=$?
check "show unknown thread exits non-zero" '[[ $bad_rc -ne 0 ]]' "rc=$bad_rc"

lock_out=$(python3 - "$CACHE/run.lock" "$LOGS" "$H" "$CACHE" "$LIST" "$PROJ" <<'PY'
import fcntl, os, subprocess, sys
lock_path, logs_bin, home, cache, lst, proj = sys.argv[1:]
with open(lock_path, "w") as lf:
    fcntl.flock(lf, fcntl.LOCK_EX | fcntl.LOCK_NB)
    env = dict(os.environ, HOME=home, AFC_LOGS_CACHE=cache, AFC_LOGS_LIST=lst, AFC_LOGS_HOME=proj)
    r = subprocess.run(["python3", logs_bin, "run", "--force"], env=env, capture_output=True, text=True, timeout=10)
    print(f"rc={r.returncode} out={r.stdout.strip()}")
PY
)
check "held run.lock skips cleanly with exit 0 instead of blocking or failing" \
  '[[ "$lock_out" == *"rc=0"* && "$lock_out" == *"another afc-logs run is going"* ]]' "$lock_out"

echo "6. Audit-safe project memory reset (epochs, Claude memory archive, undo)"
SLUG=$(python3 -c 'import os,re,sys; print(re.sub(r"[^A-Za-z0-9-]","-",os.path.abspath(sys.argv[1])))' "$PROJ")
CMEM="$H/.claude/projects/$SLUG/memory"
mkdir -p "$CMEM"
printf '# Memory\nold fact\n' > "$CMEM/MEMORY.md"
printf 'stale note\n' > "$CMEM/stale.md"

dry_rst=$(run_logs reset "$PROJ" --dry-run 2>&1)
check "reset --dry-run leaves Claude memory and epochs untouched" \
  '[[ "$dry_rst" == *"DRY RUN:"* && -f "$CMEM/MEMORY.md" && -f "$CMEM/stale.md" ]]' "$dry_rst"

rst_out=$(run_logs reset "$PROJ" --label "v2 pivot" --note "Fresh start" 2>&1)
sum_after=$(cat "$PROJ/logs/acf/SUMMARY.md" 2>/dev/null || true)
check "reset creates Epoch #1, archives Claude memory, and clears SUMMARY.md orientation" \
  '[[ "$rst_out" == *"Started Epoch #1"* && ! -e "$CMEM/MEMORY.md" && ! -e "$CMEM/stale.md" && "$sum_after" == *"Active Epoch:** #1"* && "$sum_after" == *"v2 pivot"* && "$sum_after" == *"Fresh start"* && "$sum_after" != *"Audit codex migration"* && -f "$PROJ/CLAUDE.md" ]]' \
  "$rst_out"

# Audit log untouched + deleting SUMMARY.md rebuilds clean (still respects epoch)
rm -f "$PROJ/logs/acf/SUMMARY.md"
reb_out=$(run_logs summary "$PROJ" --stdout 2>&1)
audit_cnt=$(python3 -c 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); print(c.execute("SELECT count(*) FROM threads").fetchone()[0])' "$DB")
check "audit DB keeps all threads and rebuilt SUMMARY.md stays clean after deletion" \
  '[[ "$audit_cnt" == "3" && "$reb_out" == *"Active Epoch:** #1"* && "$reb_out" != *"Audit codex migration"* ]]' \
  "cnt=$audit_cnt"

# New post-epoch session appears in SUMMARY.md while old stays hidden from orientation
NEW_SRC="$H/.codex/sessions/2026/11/25/rollout-2099-01-01T00-00-00-44444444-4444-4444-4444-444444444444.jsonl"
cat > "$NEW_SRC" <<EOF
{"timestamp":"2099-01-01T00:00:00Z","type":"session_meta","payload":{"id":"44444444-4444-4444-4444-444444444444","cwd":"$PROJ"}}
{"timestamp":"2099-01-01T00:00:02Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Post-epoch clean feature"}]}}
{"timestamp":"2099-01-01T00:00:04Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Done in epoch 1."}]}}
EOF
run_logs run --force >/dev/null 2>&1
post_sum=$(run_logs summary "$PROJ" --stdout 2>&1)
old_srch=$(cd "$PROJ" && run_logs search "codex migration" 2>&1)
check "post-epoch session shows in SUMMARY.md while pre-epoch stays searchable for audits" \
  '[[ "$post_sum" == *"Post-epoch clean feature"* && "$post_sum" != *"Audit codex migration"* && "$old_srch" == *"codex migration"* ]]' \
  "$post_sum"

ep_out=$(run_logs epochs "$PROJ" 2>&1)
check "epochs command lists active Epoch #1" \
  '[[ "$ep_out" == *"#1"* && "$ep_out" == *"ACTIVE"* && "$ep_out" == *"v2 pivot"* ]]' "$ep_out"

undo_out=$(run_logs reset "$PROJ" --undo 2>&1)
undo_sum=$(run_logs summary "$PROJ" --stdout 2>&1)
check "reset --undo restores Claude memory and full SUMMARY.md history" \
  '[[ "$undo_out" == *"Undid Epoch #1"* && -f "$CMEM/MEMORY.md" && -f "$CMEM/stale.md" && "$undo_sum" == *"Audit codex migration"* ]]' \
  "$undo_out"

(run_logs reset "$PROJ" --undo >/dev/null 2>&1); undo_rc=$?
check "reset --undo with no active epoch fails cleanly (non-zero)" '[[ $undo_rc -ne 0 ]]' "rc=$undo_rc"

echo "7. Adversarial reset hardening (flags, missing DIR, manifest collision, containment, corrupt DB, # path, ghosts, resumed thread)"
help_out=$(run_logs reset --help 2>&1); help_rc=$?
bad_flag_out=$(run_logs reset "$PROJ" --dryrun 2>&1); bad_flag_rc=$?
check "reset --help prints usage and unknown --dryrun exits 2 without creating an epoch" \
  '[[ $help_rc -eq 0 && "$help_out" == *"Usage: afc-logs reset"* && $bad_flag_rc -eq 2 && "$bad_flag_out" == *"unknown option"* && "$(run_logs epochs "$PROJ" 2>&1)" != *"ACTIVE"* ]]' \
  "help_rc=$help_rc bad_rc=$bad_flag_rc"

miss_out=$(run_logs reset "$T/does-not-exist" 2>&1); miss_rc=$?
check "missing explicit DIR fails non-zero and never resets HOME log" \
  '[[ $miss_rc -ne 0 && "$miss_out" == *"no such project folder"* && ! -e "$H/logs/acf/acf.db" ]]' \
  "rc=$miss_rc out=$miss_out"

# Source file named manifest.json + undo --dry-run + restore conflict keeps epoch active + retry succeeds
printf '{"user_mem":1}\n' > "$CMEM/manifest.json"
chmod 600 "$CMEM/manifest.json"
run_logs reset "$PROJ" --label "collision-test" >/dev/null 2>&1
udry_out=$(run_logs reset "$PROJ" --undo --dry-run 2>&1); udry_rc=$?
cdry_out=$(run_logs reset "$PROJ" --clear --dry-run 2>&1); cdry_rc=$?
check "undo --dry-run and clear --dry-run leave active epoch and archived files untouched" \
  '[[ $udry_rc -eq 0 && "$udry_out" == *"DRY RUN: would undo"* && $cdry_rc -eq 0 && "$cdry_out" == *"DRY RUN: would clear"* && ! -e "$CMEM/manifest.json" && "$(run_logs epochs "$PROJ" 2>&1)" == *"ACTIVE"* ]]' \
  "udry=$udry_out cdry=$cdry_out"

# Unrecoverable symlink conflict on MEMORY.md must refuse undo and keep epoch active; clearing it lets retry restore
ln -s "$T/outside-target.md" "$CMEM/MEMORY.md"
conf_out=$(run_logs reset "$PROJ" --undo 2>&1); conf_rc=$?
check "symlink conflict refuses undo and keeps epoch active" \
  '[[ $conf_rc -ne 0 && "$conf_out" == *"restore conflict"* && "$(run_logs epochs "$PROJ" 2>&1)" == *"ACTIVE"* ]]' \
  "rc=$conf_rc out=$conf_out"
rm -f "$CMEM/MEMORY.md"
# Live normal post-reset MEMORY.md is safely parked (zero loss) while archived MEMORY.md + user manifest.json restore
printf 'live post-reset note\n' > "$CMEM/MEMORY.md"
retry_out=$(run_logs reset "$PROJ" --undo 2>&1); retry_rc=$?
check "undo safely parks live post-reset MEMORY.md and restores archived MEMORY.md + manifest.json" \
  '[[ $retry_rc -eq 0 && "$retry_out" == *"parked 1 live file(s)"* && "$(cat "$CMEM/manifest.json" 2>/dev/null)" == *"user_mem"* && "$(cat "$CMEM/MEMORY.md" 2>/dev/null)" != *"live post-reset note"* ]]' \
  "rc=$retry_rc out=$retry_out"

# Corrupt acf.db fails BEFORE moving Claude memory
CORR="$T/corrupt-proj"; mkdir -p "$CORR/logs/acf"
CSLUG=$(python3 -c 'import os,re,sys; print(re.sub(r"[^A-Za-z0-9-]","-",os.path.abspath(sys.argv[1])))' "$CORR")
CCMEM="$H/.claude/projects/$CSLUG/memory"; mkdir -p "$CCMEM"
printf 'keep me\n' > "$CCMEM/MEMORY.md"
printf 'not a sqlite db' > "$CORR/logs/acf/acf.db"
corr_out=$(run_logs reset "$CORR" 2>&1); corr_rc=$?
check "corrupt acf.db fails cleanly without archiving Claude memory" \
  '[[ $corr_rc -ne 0 && -f "$CCMEM/MEMORY.md" ]]' "rc=$corr_rc out=$corr_out"

# Path containing '#' works with SQLite URI open_db + summary refresh + EXDEV mode preservation + manifest containment + ghosts/resumed thread
HASHPROJ="$T/proj#sharp"; mkdir -p "$HASHPROJ"
hash_out=$(run_logs reset "$HASHPROJ" --label "hash-ok" 2>&1); hash_rc=$?
check "project path with '#' resets and refreshes SUMMARY.md cleanly" \
  '[[ $hash_rc -eq 0 && -f "$HASHPROJ/logs/acf/SUMMARY.md" && "$(cat "$HASHPROJ/logs/acf/SUMMARY.md")" == *"hash-ok"* ]]' \
  "rc=$hash_rc out=$hash_out"

adv_py=$(python3 - "$LOGS" "$H" "$PROJ" "$T" <<'PY'
import importlib.machinery, importlib.util, json, os, sqlite3, stat, sys
logs_bin, home, proj, tmp = sys.argv[1:]
os.environ["HOME"] = home
loader = importlib.machinery.SourceFileLoader("afc_logs_adv", logs_bin)
spec = importlib.util.spec_from_loader("afc_logs_adv", loader)
m = importlib.util.module_from_spec(spec)
loader.exec_module(m)

# 1. Tampered manifest containment check
arch = os.path.join(proj, "logs", "acf", "memory-archive", "tampered")
os.makedirs(os.path.join(arch, "files"), exist_ok=True)
evil_src = os.path.join(arch, "files", "pwn.md")
open(evil_src, "w").write("x")
escape_tgt = os.path.join(tmp, "escaped.md")
with open(os.path.join(arch, "manifest.json"), "w") as f:
    json.dump({"moved": [{"src": escape_tgt, "dst": evil_src}]}, f)
r_cnt, r_conf = m.restore_claude_memory(proj, arch, dry=False)
assert r_cnt == 0 and r_conf and not os.path.exists(escape_tgt), (r_cnt, r_conf)

# 2. EXDEV fallback preserves 0600 permissions
sec_src = os.path.join(tmp, "secret600.md")
sec_dst = os.path.join(tmp, "secret600-moved.md")
open(sec_src, "w").write("topsecret")
os.chmod(sec_src, 0o600)
orig_replace = m.os.replace
def fail_exdev(a, b): raise OSError(18, "EXDEV")
m.os.replace = fail_exdev
try:
    m._move_file_safe(sec_src, sec_dst)
finally:
    m.os.replace = orig_replace
assert (os.stat(sec_dst).st_mode & 0o777) == 0o600, oct(os.stat(sec_dst).st_mode)

# 3. 40 ghost rows cannot hide valid sessions + resumed pre-epoch thread shows post-epoch title & counts
gproj = os.path.join(tmp, "ghost-proj")
os.makedirs(gproj, exist_ok=True)
st = m.Store(gproj).open()
# Pre-epoch thread resumed post-epoch
st.db.execute("INSERT INTO threads (id, tool, account, title, first_ts, last_ts) VALUES (?,?,?,?,?,?)",
              ("claude:resumed", "claude", "nick", "OLD PRE-EPOCH TITLE", "2026-11-01T00:00:00Z", "2026-12-02T00:00:00Z"))
st.db.execute("INSERT INTO entries (thread, ts, kind, who, text) VALUES (?,?,?,?,?)",
              ("claude:resumed", "2026-11-01T00:00:01Z", "user", "user", "old prompt"))
st.db.execute("INSERT INTO entries (thread, ts, kind, who, text) VALUES (?,?,?,?,?)",
              ("claude:resumed", "2026-12-02T00:00:00Z", "user", "user", "NEW POST-EPOCH PROMPT"))
# 40 empty ghost rows newer than the valid thread
for i in range(40):
    gid = f"claude:ghost-{i:02d}"
    st.db.execute("INSERT INTO threads (id, tool, account, title, first_ts, last_ts) VALUES (?,?,?,?,?,?)",
                  (gid, "claude", "nick", gid, "2026-12-03T00:00:00Z", f"2026-12-03T00:00:{i:02d}Z"))
st.db.execute("INSERT INTO epochs (ts, label, note, archive_dir, active) VALUES (?,?,?,?,1)",
              ("2026-12-01T00:00:00Z", "clean-ep", "", ""))
st.db.commit(); st.db.close()
m.refresh_project_summary(gproj, max_lines=25)
stxt = open(os.path.join(gproj, "logs", "acf", "SUMMARY.md")).read()
assert "NEW POST-EPOCH PROMPT" in stxt and "(1u/0t)" in stxt, stxt
assert "OLD PRE-EPOCH TITLE" not in stxt and "claude:ghost-" not in stxt, stxt
# 4. Partial archive failure (OSError on 2nd file) rolls back 1st file cleanly and creates zero epochs
pproj = os.path.join(tmp, "partial-arch-proj")
os.makedirs(pproj, exist_ok=True)
pslug = m._claude_project_slug(os.path.abspath(pproj))
pmem = os.path.join(home, ".claude", "projects", pslug, "memory")
os.makedirs(pmem, exist_ok=True)
f1 = os.path.join(pmem, "a_first.md")
f2 = os.path.join(pmem, "b_second.md")
open(f1, "w").write("first-data")
open(f2, "w").write("second-data")
orig_move = m._move_file_safe
calls = [0]
def fail_on_second(s, d):
    calls[0] += 1
    if calls[0] == 2:
        raise OSError(28, "No space left on device")
    return orig_move(s, d)
m._move_file_safe = fail_on_second
try:
    raised = False
    try:
        m.reset_project_memory(pproj, label="should-rollback")
    except OSError:
        raised = True
finally:
    m._move_file_safe = orig_move
assert raised, "expected OSError on 2nd archive move"
assert os.path.isfile(f1) and open(f1).read() == "first-data", "1st file must roll back to Claude memory"
assert os.path.isfile(f2) and open(f2).read() == "second-data", "2nd file must remain in Claude memory"
pdb = m.open_db(pproj)
assert pdb is None or len(m.list_epochs(pdb)) == 0, "must leave zero epochs on partial archive failure"
if pdb: pdb.close()
print("OK")
PY
)
check "manifest containment, EXDEV 0600 mode, SQL ghost filter, resumed thread, and partial-archive rollback all hold" \
  '[[ "$adv_py" == "OK" ]]' "$adv_py"

# --label followed by another flag (--dry-run) must exit 2 and never create an epoch
ep_count() { python3 -c 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); print(c.execute("SELECT count(*) FROM epochs").fetchone()[0])' "$1"; }
ep_before=$(ep_count "$PROJ/logs/acf/acf.db")
lblflag_out=$(run_logs reset "$PROJ" --label --dry-run 2>&1); lblflag_rc=$?
ep_after=$(ep_count "$PROJ/logs/acf/acf.db")
eq_out=$(run_logs reset "$PROJ" --label=-v2 --dry-run 2>&1); eq_rc=$?
ep_after_eq=$(ep_count "$PROJ/logs/acf/acf.db")
check "reset --label --dry-run exits 2 without mutating; --label=-v2 --dry-run parses cleanly" \
  '[[ $lblflag_rc -eq 2 && "$ep_before" =~ ^[0-9]+$ && "$ep_after" == "$ep_before" && $eq_rc -eq 0 && "$ep_after_eq" == "$ep_before" ]]' \
  "rc1=$lblflag_rc rc2=$eq_rc ep=$ep_before/$ep_after/$ep_after_eq out=$lblflag_out"

echo "8. Multi-epoch 5x reset + isolated restore (#2, #5, #0) + immutable archive swap"
M5="$T/proj-5x"; mkdir -p "$M5/.git"
M5_SLUG=$(python3 -c 'import os,re,sys; print(re.sub(r"[^A-Za-z0-9-]","-",os.path.abspath(sys.argv[1])))' "$M5")
M5_MEM="$H/.claude/projects/$M5_SLUG/memory"; mkdir -p "$M5_MEM"

m5_py=$(python3 - "$LOGS" "$H" "$M5" "$M5_MEM" <<'PY'
import importlib.machinery, importlib.util, os, sqlite3, subprocess, sys
logs_bin, home, proj, cmem = sys.argv[1:]
os.environ["HOME"] = home
loader = importlib.machinery.SourceFileLoader("afc_logs_5x", logs_bin)
spec = importlib.util.spec_from_loader("afc_logs_5x", loader)
m = importlib.util.module_from_spec(spec)
loader.exec_module(m)

def add_log(tid, ts, title):
    st = m.Store(proj).open()
    st.db.execute("INSERT INTO threads (id, tool, account, title, first_ts, last_ts) VALUES (?,?,?,?,?,?)",
                  (tid, "claude", "nick", title, ts, ts))
    st.db.execute("INSERT INTO entries (thread, ts, kind, who, text) VALUES (?,?,?,?,?)",
                  (tid, ts, "user", "user", title))
    st.db.commit(); st.db.close()

# Baseline #0 + 5 resets with distinct logs (L0..L5) and Claude memory (M0..M5)
add_log("claude:L0", "2026-12-01T01:00:00Z", "BATCH_L0_BASELINE")
open(os.path.join(cmem, "MEMORY.md"), "w").write("MEM_M0_BASELINE\n")
for k in range(1, 6):
    r = m.reset_project_memory(proj, label=f"ep-{k}")
    assert r["epoch_id"] == k, r
    add_log(f"claude:L{k}", f"2099-01-0{k}T00:00:05Z", f"BATCH_L{k}_WORK")
    open(os.path.join(cmem, "MEMORY.md"), "w").write(f"MEM_M{k}_STATE\n")

# Dry-run restore #2 mutates nothing
dres = m.restore_project_epoch(proj, 2, dry=True)
assert dres["ok"] and dres["dry"] and dres["parked_count"] == 1 and dres["restored_count"] == 1, dres
assert open(os.path.join(cmem, "MEMORY.md")).read() == "MEM_M5_STATE\n"

# Restore #2: live memory becomes M2, M5 safely parked, SUMMARY shows ONLY L2 (not L3..L5)
r2 = m.restore_project_epoch(proj, 2)
assert r2["ok"] and r2["epoch_id"] == 6 and r2["parked_count"] == 1 and r2["restored_count"] == 1, r2
assert open(os.path.join(cmem, "MEMORY.md")).read() == "MEM_M2_STATE\n"
assert os.path.isfile(os.path.join(r2["archive_dir"], "files", "MEMORY.md"))
assert open(os.path.join(r2["archive_dir"], "files", "MEMORY.md")).read() == "MEM_M5_STATE\n"
s2 = open(os.path.join(proj, "logs", "acf", "SUMMARY.md")).read()
assert "BATCH_L2_WORK" in s2, s2
for hidden in ("BATCH_L0_BASELINE", "BATCH_L1_WORK", "BATCH_L3_WORK", "BATCH_L4_WORK", "BATCH_L5_WORK"):
    assert hidden not in s2, f"{hidden} leaked into isolated E2 SUMMARY:\n{s2}"

# New post-restore work L6 joins L2 while L3..L5 stay hidden, and acf.db keeps all 7 batches
add_log("claude:L6", "2099-01-09T00:00:05Z", "BATCH_L6_AFTER_RESTORE2")
m.refresh_project_summary(proj)
s2_plus = open(os.path.join(proj, "logs", "acf", "SUMMARY.md")).read()
assert "BATCH_L2_WORK" in s2_plus and "BATCH_L6_AFTER_RESTORE2" in s2_plus, s2_plus
assert "BATCH_L5_WORK" not in s2_plus and "BATCH_L3_WORK" not in s2_plus, s2_plus
db = m.open_db(proj)
assert db.execute("SELECT count(*) FROM threads").fetchone()[0] == 7
db.close()

# Jump forward back to #5 using M5 archived during restore #2
r5 = m.restore_project_epoch(proj, 5)
assert r5["ok"] and open(os.path.join(cmem, "MEMORY.md")).read() == "MEM_M5_STATE\n", r5
s5 = open(os.path.join(proj, "logs", "acf", "SUMMARY.md")).read()
assert "BATCH_L5_WORK" in s5 and "BATCH_L2_WORK" not in s5, s5

# Restore baseline #0 -> M0 + L0 isolated
r0 = m.restore_project_epoch(proj, 0)
assert r0["ok"] and open(os.path.join(cmem, "MEMORY.md")).read() == "MEM_M0_BASELINE\n", r0
s0 = open(os.path.join(proj, "logs", "acf", "SUMMARY.md")).read()
assert "BATCH_L0_BASELINE" in s0 and "BATCH_L5_WORK" not in s0, s0

# Restore #2 a SECOND time -> proves immutable archive stays reusable
r2_again = m.restore_project_epoch(proj, 2)
assert r2_again["ok"] and open(os.path.join(cmem, "MEMORY.md")).read() == "MEM_M2_STATE\n", r2_again

# Restore #2 with --merge -> includes L2..L6 merged forward
r2m = m.restore_project_epoch(proj, 2, merge=True)
assert r2m["ok"], r2m
sm = open(os.path.join(proj, "logs", "acf", "SUMMARY.md")).read()
assert "BATCH_L2_WORK" in sm and "BATCH_L5_WORK" in sm and "BATCH_L6_AFTER_RESTORE2" in sm, sm
assert "BATCH_L0_BASELINE" not in sm and "BATCH_L1_WORK" not in sm, sm

# Undo parks extra post-reset files AND keeps undone epoch restorable (logs + memory)
open(os.path.join(cmem, "MEMORY.md"), "w").write("MEM_UNDO_TEST\n")
open(os.path.join(cmem, "extra_post.md"), "w").write("EXTRA_UNDO_FILE\n")
add_log("claude:L7", "2099-01-10T00:00:05Z", "BATCH_L7_BEFORE_UNDO")
u10 = m.undo_project_reset(proj)
assert u10["ok"] and u10["undone_id"] == 10 and u10["parked"] == 2, u10
assert not os.path.exists(os.path.join(cmem, "extra_post.md")), "undo must park extra post-reset files"
assert open(os.path.join(cmem, "MEMORY.md")).read() == "MEM_M2_STATE\n"
# Restoring undone #10 recovers both BATCH_L7_BEFORE_UNDO and extra_post.md
r10 = m.restore_project_epoch(proj, 10)
assert r10["ok"] and os.path.isfile(os.path.join(cmem, "extra_post.md")), r10
assert open(os.path.join(cmem, "MEMORY.md")).read() == "MEM_UNDO_TEST\n"
s10 = open(os.path.join(proj, "logs", "acf", "SUMMARY.md")).read()
assert "BATCH_L7_BEFORE_UNDO" in s10 and "BATCH_L2_WORK" in s10, s10

# Clear all epochs, then restore latest unclosed epoch (#11): keeps live memory & open_from logs
add_log("claude:L8", "2099-01-11T00:00:05Z", "BATCH_L8_AFTER_R10")
open(os.path.join(cmem, "MEMORY.md"), "w").write("MEM_LIVE_LATEST\n")
clr = m.undo_project_reset(proj, clear_all=True)
assert clr["ok"], clr
r11 = m.restore_project_epoch(proj, 11)
assert r11["ok"] and r11.get("memory_live") and open(os.path.join(cmem, "MEMORY.md")).read() == "MEM_LIVE_LATEST\n", r11
s11 = open(os.path.join(proj, "logs", "acf", "SUMMARY.md")).read()
assert "BATCH_L8_AFTER_R10" in s11 and "BATCH_L0_BASELINE" not in s11, s11

# --restore <active_id> --merge keeps live memory in place while merging forward
r12m = m.restore_project_epoch(proj, 12, merge=True)
assert r12m["ok"] and r12m.get("memory_live") and open(os.path.join(cmem, "MEMORY.md")).read() == "MEM_LIVE_LATEST\n", r12m
print("OK")
PY
)
check "5x resets + isolated --restore (#2, #5, #0, repeat #2) + --merge + undo/clear recovery all hold with 0 audit loss" \
  '[[ "$m5_py" == "OK" ]]' "$m5_py"

ep5_out=$(run_logs epochs "$M5" 2>&1)
t2_out=$(run_logs threads "$M5" --epoch 2 2>&1)
t0_out=$(run_logs threads "$M5" --epoch=0 2>&1)
bad_t=$(run_logs threads "$M5" --epoch 2>&1); rc_t=$?
bad_r1=$(run_logs reset "$M5" --restore --dry-run 2>&1); rc_r1=$?
bad_r2=$(run_logs reset "$M5" --restore 999 2>&1); rc_r2=$?
bad_r3=$(run_logs reset "$M5" --merge 2>&1); rc_r3=$?
check "epochs lists #0 baseline + chunks, threads --epoch slices #2/#0 only, and invalid flags fail cleanly" \
  '[[ "$ep5_out" == *"#0   baseline"* && "$t2_out" == *"BATCH_L2_WORK"* && "$t2_out" != *"BATCH_L5_WORK"* && "$t0_out" == *"BATCH_L0_BASELINE"* && "$t0_out" != *"BATCH_L2_WORK"* && $rc_t -eq 2 && $rc_r1 -eq 2 && $rc_r2 -eq 1 && $rc_r3 -eq 2 ]]' \
  "rc=$rc_t/$rc_r1/$rc_r2/$rc_r3 ep=$ep5_out t2=$t2_out t0=$t0_out"

echo "9. Gemini JSON and Agy database: a failed read keeps the last valid archive (#81)"
H9="$T/home9"; PROJ9="$T/proj9"; CACHE9="$T/cache9"; LIST9="$T/log-projects9"
G9_DIR="$H9/.gemini/tmp/ph9/chats"
G9_SRC="$G9_DIR/session-2026-12-01T10-00-55555555.json"
A9_DIR="$H9/.gemini/antigravity-cli/conversations"
A9_SRC="$A9_DIR/66666666-6666-6666-6666-666666666666.db"
mkdir -p "$H9/.config/agents" "$G9_DIR" "$A9_DIR" "$PROJ9" "$CACHE9"
printf 'proj9\n' > "$PROJ9/CLAUDE.md"
printf '%s\n' "$PROJ9" > "$H9/.gemini/tmp/ph9/.project_root"
printf 'log-md on\n' > "$H9/.config/agents/settings"

run_logs9() {
  env -u AFC_LOGS_CACHE -u AFC_LOGS_LIST -u AFC_LOGS_HOME -u AGENTS_SETTINGS \
    HOME="$H9" AFC_LOGS_CACHE="$CACHE9" AFC_LOGS_LIST="$LIST9" AFC_LOGS_HOME="$PROJ9" \
    AGENTS_SETTINGS="$H9/.config/agents/settings" python3 "$LOGS" "$@"
}

# write_g9 MARKER: a valid Gemini JSON chat whose reply carries MARKER
write_g9() {
  cat > "$G9_SRC" <<EOF
{"sessionId":"55555555-5555-5555-5555-555555555555","startTime":"2026-12-01T10:00:00.000Z",
 "lastUpdated":"2026-12-01T10:00:09.000Z","messages":[
 {"id":"g1","type":"user","timestamp":"2026-12-01T10:00:01.000Z","content":"Gemini json prompt kappa41"},
 {"id":"g2","type":"gemini","timestamp":"2026-12-01T10:00:05.000Z","model":"gemini-x","content":"Gemini reply $1",
  "tokens":{"input":120,"output":30}}]}
EOF
}

# write_a9 MARKER: a valid Agy conversation database (steps 14 = prompt, 15 = reply; usage in gen_metadata)
write_a9() {
  python3 - "$A9_SRC" "$1" <<'PY'
import os, sqlite3, sys
path, marker = sys.argv[1:]
def vint(n):
    out = b""
    while True:
        b = n & 127; n >>= 7
        if n: out += bytes([b | 128])
        else: return out + bytes([b])
def fld(num, val):
    if isinstance(val, int):
        return vint(num << 3) + vint(val)
    val = val.encode() if isinstance(val, str) else val
    return vint((num << 3) | 2) + vint(len(val)) + val
if os.path.exists(path):
    os.remove(path)
db = sqlite3.connect(path)
db.execute("CREATE TABLE steps (idx INTEGER, step_type INTEGER, step_payload BLOB, metadata BLOB)")
db.execute("CREATE TABLE gen_metadata (idx INTEGER, data BLOB)")
meta = lambda t: fld(1, fld(1, t))
db.execute("INSERT INTO steps VALUES (0, 14, ?, ?)", (fld(19, fld(2, "Agy prompt omega63")), meta(1764583200)))
db.execute("INSERT INTO steps VALUES (1, 15, ?, ?)", (fld(20, fld(1, f"Agy reply {marker}")), meta(1764583205)))
db.execute("INSERT INTO gen_metadata VALUES (0, ?)", (fld(1, fld(21, "agy-model") + fld(4, fld(2, 200) + fld(3, 40))),))
db.commit(); db.close()
PY
}

# snap9: everything a failed read must leave alone, as one comparable text
snap9() {
  python3 - "$PROJ9/logs/acf" "$CACHE9/state.json" "$G9_SRC" "$A9_SRC" <<'PY'
import hashlib, json, os, sqlite3, sys
d, state_file, gsrc, asrc = sys.argv[1:]
db = sqlite3.connect(os.path.join(d, "acf.db"))
out = []
for tid in ("gemini:session-2026-12-01T10-00-55555555", "agy:66666666-6666-6666-6666-666666666666"):
    t = db.execute("SELECT tokens_in, tokens_out, md_file FROM threads WHERE id=?", (tid,)).fetchone()
    n = db.execute("SELECT count(*) FROM entries WHERE thread=?", (tid,)).fetchone()[0]
    md = os.path.join(d, t[2]) if t and t[2] else ""
    mdh = hashlib.sha1(open(md, "rb").read()).hexdigest()[:12] if md and os.path.isfile(md) else "no-md"
    out.append(f"{tid} entries={n} tok={t[0] if t else None}/{t[1] if t else None} md={mdh}")
for w in ("kappa41", "omega63", "lambda52", "sigma74"):
    out.append(f"fts {w}={db.execute('SELECT count(*) FROM entries_fts WHERE entries_fts MATCH ?', (w,)).fetchone()[0]}")
for p in (gsrc, asrc):
    out.append(f"src {os.path.basename(p)}={db.execute('SELECT offset, size, mtime FROM sources WHERE path=?', (p,)).fetchone()}")
st = json.load(open(state_file))
for p in (gsrc, asrc):
    out.append(f"state {os.path.basename(p)}={st.get(p, {}).get('size')}")
print("\n".join(out))
PY
}

write_g9 lambda52; write_a9 lambda52
v_out=$(run_logs9 run --force 2>&1); v_rc=$?
v_snap=$(snap9 2>&1)
check "valid Gemini JSON and Agy database import with entries, tokens, search rows and Markdown" \
  '[[ $v_rc -eq 0 && "$v_snap" == *"gemini:session-2026-12-01T10-00-55555555 entries=2 tok=120/30 md="* && "$v_snap" == *"agy:66666666-6666-6666-6666-666666666666 entries=2 tok=200/40 md="* && "$v_snap" != *"no-md"* && "$v_snap" == *"fts kappa41=1"* && "$v_snap" == *"fts omega63=1"* && "$v_snap" == *"fts lambda52=2"* ]]' \
  "rc=$v_rc out=$v_out snap=$v_snap"

# Break both sources: cut the Gemini JSON in half, replace the Agy database with unreadable bytes
head -c 150 "$G9_SRC" > "$G9_SRC.cut" && mv "$G9_SRC.cut" "$G9_SRC"
printf 'this is not a sqlite database, just junk bytes for the test\n' > "$A9_SRC"
f_out=$(run_logs9 run --force 2>&1); f_rc=$?
f_snap=$(snap9 2>&1)
check "truncated Gemini JSON keeps the saved thread and reports the file (non-zero exit)" \
  '[[ $f_rc -ne 0 && "$f_out" == *"$G9_SRC"* && "$f_snap" == *"gemini:session-2026-12-01T10-00-55555555 entries=2 tok=120/30"* && "$f_snap" == *"fts kappa41=1"* ]]' \
  "rc=$f_rc out=$f_out snap=$f_snap"
check "unreadable Agy database keeps the saved thread and reports the file (non-zero exit)" \
  '[[ $f_rc -ne 0 && "$f_out" == *"$A9_SRC"* && "$f_snap" == *"agy:66666666-6666-6666-6666-666666666666 entries=2 tok=200/40"* && "$f_snap" == *"fts omega63=1"* ]]' \
  "rc=$f_rc out=$f_out snap=$f_snap"
check "failed reads leave entries, tokens, search rows, Markdown, sources and state.json unchanged" \
  '[[ "$f_snap" == "$v_snap" ]]' "before=$v_snap after=$f_snap"

r_out=$(run_logs9 run --force 2>&1); r_rc=$?
r_snap=$(snap9 2>&1)
check "unchanged broken inputs are retried next run (checkpoint not advanced) and still reported" \
  '[[ $r_rc -ne 0 && "$r_out" == *"$G9_SRC"* && "$r_out" == *"$A9_SRC"* && "$r_out" == *"2 source file(s) failed to read"* && "$r_snap" == "$v_snap" ]]' \
  "rc=$r_rc out=$r_out snap=$r_snap"

write_g9 sigma74; write_a9 sigma74
ok_out=$(run_logs9 run --force 2>&1); ok_rc=$?
ok_snap=$(snap9 2>&1)
check "valid data afterwards imports normally and replaces the kept archive" \
  '[[ $ok_rc -eq 0 && "$ok_out" != *"failed"* && "$ok_snap" == *"fts sigma74=2"* && "$ok_snap" == *"fts lambda52=0"* && "$ok_snap" == *"entries=2 tok=120/30"* && "$ok_snap" == *"entries=2 tok=200/40"* && "$ok_snap" != *"no-md"* && "$ok_snap" != "$v_snap" ]]' \
  "rc=$ok_rc out=$ok_out snap=$ok_snap"

# snap82 DIR STATE SRC...: one comparable text of what an import keeps per source
# (entries, search rows, Markdown bytes, source offset, state.json size) plus leftover files
snap82() {
  python3 - "$@" <<'PY'
import glob, hashlib, json, os, sqlite3, sys
d, state_file, srcs = sys.argv[1], sys.argv[2], sys.argv[3:]
db = sqlite3.connect(os.path.join(d, "acf.db"))
try:
    st = json.load(open(state_file))
except (OSError, ValueError):
    st = {}
out = []
for p in srcs:
    base = os.path.basename(p)
    tid = ("claude:" if p.endswith(".jsonl") else "gemini:") + base.rsplit(".", 1)[0]
    t = db.execute("SELECT md_file, cost_usd FROM threads WHERE id=?", (tid,)).fetchone()
    n = db.execute("SELECT count(*) FROM entries WHERE thread=?", (tid,)).fetchone()[0]
    md = os.path.join(d, t[0]) if t and t[0] else ""
    mdh = hashlib.sha1(open(md, "rb").read()).hexdigest()[:12] if md and os.path.isfile(md) else "no-md"
    src = db.execute("SELECT offset, size FROM sources WHERE path=?", (p,)).fetchone()
    out.append(f"{base} entries={n} cost={t[1] if t else None} md={mdh} src={src} state={st.get(p, {}).get('size')}")
mds = [f for f in glob.glob(os.path.join(d, "*.md")) if not f.endswith("SUMMARY.md")]
text = "".join(open(f, encoding="utf-8").read() for f in mds)
out.append(f"md-files={len(mds)} undo-files={len(glob.glob(os.path.join(d, '*.undo')))}")
for w in os.environ.get("SNAP_WORDS", "").split():
    fts = db.execute("SELECT count(*) FROM entries_fts WHERE entries_fts MATCH ?", (w,)).fetchone()[0]
    out.append(f"{w} fts={fts} md={text.count(w)}")
print("\n".join(out))
PY
}

echo "10. A nonnumeric totalCostUSD is unknown: the message imports once over three runs (#82)"
for md10 in off on; do
  H10="$T/home10$md10"; PROJ10="$T/proj10$md10"; CACHE10="$T/cache10$md10"
  C10_DIR="$H10/.claude/projects/p10"
  A10="$C10_DIR/a0a0a0a0-1111-1111-1111-111111111111.jsonl"
  B10="$C10_DIR/b0b0b0b0-2222-2222-2222-222222222222.jsonl"
  mkdir -p "$H10/.config/agents" "$C10_DIR" "$PROJ10" "$CACHE10"
  printf 'proj10\n' > "$PROJ10/CLAUDE.md"
  printf 'log-md %s\n' "$md10" > "$H10/.config/agents/settings"
  run_logs10() {
    env -u AFC_LOGS_CACHE -u AFC_LOGS_LIST -u AFC_LOGS_HOME -u AGENTS_SETTINGS \
      HOME="$H10" AFC_LOGS_CACHE="$CACHE10" AFC_LOGS_LIST="$T/log-projects10$md10" AFC_LOGS_HOME="$PROJ10" \
      AGENTS_SETTINGS="$H10/.config/agents/settings" python3 "$LOGS" run --force
  }
  # the ticket's repro: a valid user message, then a cost-state record whose total is not a number
  cat > "$A10" <<EOF
{"type":"user","timestamp":"2026-12-02T10:00:00Z","cwd":"$PROJ10","message":{"role":"user","content":"Ticket repro prompt nu17"}}
{"type":"cost-state","timestamp":"2026-12-02T10:00:01Z","totalCostUSD":"not-a-number"}
EOF
  cat > "$B10" <<EOF
{"type":"user","timestamp":"2026-12-02T10:01:00Z","cwd":"$PROJ10","message":{"role":"user","content":"Unaffected thread prompt xi29"}}
EOF
  outs10=""; rcs10=""
  for i in 1 2 3; do
    o=$(run_logs10 2>&1); rcs10+="$? "; outs10+="[$i] $o "
  done
  s10=$(SNAP_WORDS="nu17 xi29" snap82 "$PROJ10/logs/acf" "$CACHE10/state.json" "$A10" "$B10" 2>&1)
  check "(log-md $md10) bad totalCostUSD: message appears once over 3 runs, cost unknown, exit 0" \
    '[[ "$rcs10" == "0 0 0 " && "$s10" == *"$(basename "$A10") entries=1 cost=None"* && "$s10" == *"nu17 fts=1"* && "$outs10" != *"could not read"* ]]' \
    "rcs=$rcs10 out=$outs10 snap=$s10"
  check "(log-md $md10) retries add nothing: runs 2 and 3 report zero changed files" \
    '[[ "$outs10" == *"[2] 0 changed source file(s), added 0 entries"* && "$outs10" == *"[3] 0 changed source file(s), added 0 entries"* ]]' \
    "out=$outs10"
  check "(log-md $md10) the second thread imports once beside it" \
    '[[ "$s10" == *"$(basename "$B10") entries=1"* && "$s10" == *"xi29 fts=1"* ]]' "snap=$s10"
  if [[ $md10 == on ]]; then
    check "(log-md on) Markdown holds the message once and no extra or leftover file" \
      '[[ "$s10" == *"nu17 fts=1 md=2"* && "$s10" == *"xi29 fts=1 md=2"* && "$s10" == *"md-files=2 undo-files=0"* ]]' "snap=$s10"
  else
    check "(log-md off) no Markdown file is written" '[[ "$s10" == *"md-files=0 undo-files=0"* ]]' "snap=$s10"
  fi
  # a later valid cost record (the repair) sets the cost; the message still appears once
  printf '{"type":"cost-state","timestamp":"2026-12-02T10:02:00Z","totalCostUSD":1.25}\n' >> "$A10"
  o=$(run_logs10 2>&1); rc=$?
  s10b=$(SNAP_WORDS="nu17 xi29" snap82 "$PROJ10/logs/acf" "$CACHE10/state.json" "$A10" "$B10" 2>&1)
  check "(log-md $md10) a later valid cost record sets the cost; message still once" \
    '[[ $rc -eq 0 && "$s10b" == *"$(basename "$A10") entries=1 cost=1.25"* && "$s10b" == *"nu17 fts=1"* && "$s10b" == *"xi29 fts=1"* ]]' \
    "rc=$rc out=$o snap=$s10b"
done

echo "11. A source whose import fails part-way is rolled back whole and retried (#82)"
# afc-logs run with a fault: any entry whose text holds BOOM raises after earlier rows (and
# Markdown lines) of the same source were written. "ok" runs the real code unchanged.
cat > "$T/run82.py" <<'PY'
import importlib.machinery, importlib.util, sys
logs_bin, mode = sys.argv[1:]
loader = importlib.machinery.SourceFileLoader("afc_logs_82", logs_bin)
spec = importlib.util.spec_from_loader("afc_logs_82", loader)
m = importlib.util.module_from_spec(spec)
loader.exec_module(m)
if mode == "boom":
    real_add = m.Store.add
    def add(self, tid, ts, kind, who, model, text, dedupe=False):
        if text and "BOOM" in text:
            raise RuntimeError("injected fault after rows were written")
        return real_add(self, tid, ts, kind, who, model, text, dedupe)
    m.Store.add = add
sys.exit(m.main(["run", "--force"]))
PY
for md11 in off on; do
  H11="$T/home11$md11"; PROJ11="$T/proj11$md11"; CACHE11="$T/cache11$md11"
  C11_DIR="$H11/.claude/projects/p11"
  G11_DIR="$H11/.gemini/tmp/ph11/chats"
  A11="$C11_DIR/a1a1a1a1-1111-1111-1111-111111111111.jsonl"
  D11="$C11_DIR/d1d1d1d1-4444-4444-4444-444444444444.jsonl"
  G11="$G11_DIR/session-2026-12-03T10-00-77777777.json"
  mkdir -p "$H11/.config/agents" "$C11_DIR" "$G11_DIR" "$PROJ11" "$CACHE11"
  printf 'proj11\n' > "$PROJ11/CLAUDE.md"
  printf '%s\n' "$PROJ11" > "$H11/.gemini/tmp/ph11/.project_root"
  printf 'log-md %s\n' "$md11" > "$H11/.config/agents/settings"
  run82() {
    env -u AFC_LOGS_CACHE -u AFC_LOGS_LIST -u AFC_LOGS_HOME -u AGENTS_SETTINGS \
      HOME="$H11" AFC_LOGS_CACHE="$CACHE11" AFC_LOGS_LIST="$T/log-projects11$md11" AFC_LOGS_HOME="$PROJ11" \
      AGENTS_SETTINGS="$H11/.config/agents/settings" python3 "$T/run82.py" "$LOGS" "$1"
  }
  write_g11() {
    cat > "$G11" <<EOF
{"sessionId":"77777777-7777-7777-7777-777777777777","startTime":"2026-12-03T10:00:00.000Z","messages":[
 {"id":"g1","type":"user","timestamp":"2026-12-03T10:00:01.000Z","content":"$1"},
 {"id":"g2","type":"gemini","timestamp":"2026-12-03T10:00:05.000Z","model":"gemini-x","content":"$2"}]}
EOF
  }
  snap11() { SNAP_WORDS="tau11 phi44 psi55 chi33 omega88 upsilon66" snap82 "$PROJ11/logs/acf" "$CACHE11/state.json" "$A11" "$G11" "$D11"; }
  # without the second thread's lines: what a failed import must leave exactly as it was
  keep11() { grep -v -e upsilon66 -e "^$(basename "$D11")" -e "^md-files=" <<<"$1"; }
  # 1. a clean first import of an append-only Claude file and a rewritten Gemini file
  cat > "$A11" <<EOF
{"type":"user","timestamp":"2026-12-03T09:00:00Z","cwd":"$PROJ11","message":{"role":"user","content":"Seed prompt tau11"}}
EOF
  write_g11 "Gemini seed chi33" "Gemini seed reply"
  o=$(run82 ok 2>&1); rc=$?
  s0=$(snap11 2>&1)
  check "(log-md $md11) clean first import of the Claude and Gemini sources" \
    '[[ $rc -eq 0 && "$s0" == *"tau11 fts=1"* && "$s0" == *"chi33 fts=1"* && "$s0" == *"psi55 fts=0"* ]]' "rc=$rc out=$o snap=$s0"
  # 2. new lines in both, each ending in a record that fails after rows were written; a new thread beside them
  cat >> "$A11" <<EOF
{"type":"user","timestamp":"2026-12-03T09:01:00Z","cwd":"$PROJ11","message":{"role":"user","content":"Appended prompt phi44"}}
{"type":"assistant","timestamp":"2026-12-03T09:01:05Z","cwd":"$PROJ11","message":{"role":"assistant","model":"claude-x","content":[{"type":"text","text":"BOOM reply psi55"}]}}
EOF
  write_g11 "Gemini new prompt omega88" "BOOM gemini reply"
  cat > "$D11" <<EOF
{"type":"user","timestamp":"2026-12-03T09:02:00Z","cwd":"$PROJ11","message":{"role":"user","content":"Second thread prompt upsilon66"}}
EOF
  outs=""; rcs=""; same=1
  for i in 1 2; do
    o=$(run82 boom 2>&1); rcs+="$? "; outs+="[$i] $o "
    s=$(snap11 2>&1)
    [[ "$(keep11 "$s")" == "$(keep11 "$s0")" ]] || same=0
  done
  check "(log-md $md11) two failed retries exit non-zero and name both files with the error" \
    '[[ "$rcs" == "1 1 " && "$outs" == *"could not read $A11: RuntimeError"* && "$outs" == *"could not read $G11: RuntimeError"* && "$outs" == *"[2]"*"2 source file(s) failed to read"* ]]' \
    "rcs=$rcs out=$outs"
  check "(log-md $md11) failed sources keep rows, search rows, Markdown bytes, offset and state.json unchanged" \
    '[[ $same -eq 1 && "$s" == *"phi44 fts=0 md=0"* && "$s" == *"omega88 fts=0 md=0"* && "$s" == *"undo-files=0"* ]]' \
    "before=$s0 after=$s"
  check "(log-md $md11) the unaffected second thread imports once despite the failures" \
    '[[ "$s" == *"$(basename "$D11") entries=1"* && "$s" == *"upsilon66 fts=1"* ]]' "snap=$s"
  # 3. the fault is gone (the repair): everything imports exactly once
  o=$(run82 ok 2>&1); rc=$?
  s=$(snap11 2>&1)
  check "(log-md $md11) after the repair each message appears once" \
    '[[ $rc -eq 0 && "$s" == *"$(basename "$A11") entries=3"* && "$s" == *"tau11 fts=1"* && "$s" == *"phi44 fts=1"* && "$s" == *"psi55 fts=1"* && "$s" == *"omega88 fts=1"* && "$s" == *"chi33 fts=0"* && "$s" == *"upsilon66 fts=1"* && "$s" == *"undo-files=0"* ]]' \
    "rc=$rc out=$o snap=$s"
  if [[ $md11 == on ]]; then
    # md counts: a first prompt is also the file's title line (tau11, upsilon66: 2); a rewritten
    # Gemini chat keeps its first title, so chi33 stays in the head line only
    check "(log-md on) Markdown holds each line once after the repair, one file per thread" \
      '[[ "$s" == *"tau11 fts=1 md=2"* && "$s" == *"phi44 fts=1 md=1"* && "$s" == *"psi55 fts=1 md=1"* && "$s" == *"omega88 fts=1 md=1"* && "$s" == *"chi33 fts=0 md=1"* && "$s" == *"upsilon66 fts=1 md=2"* && "$s" == *"md-files=3 undo-files=0"* ]]' \
      "snap=$s"
  else
    check "(log-md off) no Markdown file is written" '[[ "$s" == *"md-files=0 undo-files=0"* ]]' "snap=$s"
  fi
done

echo "12. Each chat gets its own handover and handoff file, also for matching ID prefixes (#83)"
H12="$T/home12"; PROJ12="$T/proj12"; CACHE12="$T/cache12"; LIST12="$T/log-projects12"
G12_DIR="$H12/.gemini/tmp/ph12/chats"
G12_A="$G12_DIR/session-2026-11-30T09-00-aaaaaaaa.json"
G12_B="$G12_DIR/session-2026-12-01T09-00-bbbbbbbb.json"
TID_A="gemini:session-2026-11-30T09-00-aaaaaaaa"; TID_B="gemini:session-2026-12-01T09-00-bbbbbbbb"
D12="$PROJ12/logs/acf"
mkdir -p "$H12/.config/agents" "$G12_DIR" "$PROJ12" "$CACHE12"
printf 'proj12\n' > "$PROJ12/CLAUDE.md"
printf '%s\n' "$PROJ12" > "$H12/.gemini/tmp/ph12/.project_root"
printf 'log-md off\n' > "$H12/.config/agents/settings"
run_logs12() {
  env -u AFC_LOGS_CACHE -u AFC_LOGS_LIST -u AFC_LOGS_HOME -u AGENTS_SETTINGS \
    HOME="$H12" AFC_LOGS_CACHE="$CACHE12" AFC_LOGS_LIST="$LIST12" AFC_LOGS_HOME="$PROJ12" \
    AGENTS_SETTINGS="$H12/.config/agents/settings" python3 "$LOGS" "$@"
}
# write_g12 FILE ID MARKER: a valid Gemini JSON chat whose prompt and reply carry MARKER
write_g12() {
  cat > "$1" <<EOF
{"sessionId":"$2","startTime":"2026-12-01T09:00:00.000Z","lastUpdated":"2026-12-01T09:00:09.000Z","messages":[
 {"id":"q1","type":"user","timestamp":"2026-12-01T09:00:01.000Z","content":"Prompt $3"},
 {"id":"q2","type":"gemini","timestamp":"2026-12-01T09:00:05.000Z","model":"gemini-x","content":"Reply $3"}]}
EOF
}
# same12 FILE REF: FILE holds exactly what the serial reference export REF holds
same12() { [[ -f "$1" ]] && cmp -s "$1" "$2"; }
# ref12 TID DIR: the expected handover (show) and handoff (--stdout) text of one chat
ref12() {
  (cd "$PROJ12" && run_logs12 show "$1") > "$2/show" 2>&1
  (cd "$PROJ12" && run_logs12 handoff "$1" --stdout) > "$2/brief" 2>&1
}
leftover12() { find "$D12" -name '*.tmp' | wc -l; }

write_g12 "$G12_A" aaaaaaaa-0000 alpha12; write_g12 "$G12_B" bbbbbbbb-0000 bravo12
i_out=$(run_logs12 run --force 2>&1); i_rc=$?
mkdir -p "$T/ref12a" "$T/ref12b"; ref12 "$TID_A" "$T/ref12a"; ref12 "$TID_B" "$T/ref12b"
fa=$(cd "$PROJ12" && run_logs12 file "$TID_A" 2>&1); fb=$(cd "$PROJ12" && run_logs12 file "$TID_B" 2>&1)
ha=$(cd "$PROJ12" && run_logs12 handoff "$TID_A" 2>&1); hb=$(cd "$PROJ12" && run_logs12 handoff "$TID_B" 2>&1)
check "two Gemini chats with matching prefixes import and the references hold their own chat" \
  '[[ $i_rc -eq 0 && "$(cat "$T/ref12a/show")" == *alpha12* && "$(cat "$T/ref12a/show")" != *bravo12* && "$(cat "$T/ref12b/brief")" == *bravo12* && "$(cat "$T/ref12b/brief")" != *alpha12* ]]' \
  "rc=$i_rc out=$i_out"
check "matching prefixes: two different handover files, each holding its own chat" \
  '[[ "$fa" != "$fb" && "$fa" == "$D12"/handover-*.md && "$fb" == "$D12"/handover-*.md ]] && same12 "$fa" "$T/ref12a/show" && same12 "$fb" "$T/ref12b/show"' \
  "a=$fa b=$fb"
check "matching prefixes: two different handoff briefs, each holding its own chat" \
  '[[ "$ha" != "$hb" && "$ha" == "$D12"/handoff-*.md && "$hb" == "$D12"/handoff-*.md ]] && same12 "$ha" "$T/ref12a/brief" && same12 "$hb" "$T/ref12b/brief"' \
  "a=$ha b=$hb"

# repeat export: same chat, same path; after the chat grows the file holds the current text
write_g12 "$G12_A" aaaaaaaa-0000 charlie12
run_logs12 run --force >/dev/null 2>&1
ref12 "$TID_A" "$T/ref12a"
fa2=$(cd "$PROJ12" && run_logs12 file "$TID_A" 2>&1); ha2=$(cd "$PROJ12" && run_logs12 handoff "$TID_A" 2>&1)
check "repeat export reuses the same handover and handoff path with the current chat" \
  '[[ "$fa2" == "$fa" && "$ha2" == "$ha" && "$(cat "$fa2")" == *charlie12* && "$(cat "$ha2")" == *charlie12* ]] && same12 "$fa2" "$T/ref12a/show" && same12 "$ha2" "$T/ref12a/brief" && same12 "$fb" "$T/ref12b/show"' \
  "a=$fa2 ha=$ha2"
n12=$(find "$D12" -name 'handover-*.md' -o -name 'handoff-*.md' | wc -l)
check "repeat export leaves one file per chat and command (4) and no temp files" \
  '[[ $n12 -eq 4 && $(leftover12) -eq 0 ]]' "files=$n12 tmp=$(leftover12) ls=$(ls -A "$D12")"

# simultaneous exports: 4 rounds of file + handoff for both chats at once (16 writers)
mkdir -p "$T/par12"; pids=()
for r in 1 2 3 4; do
  for c in a b; do
    tid=$TID_A; [[ $c == b ]] && tid=$TID_B
    (cd "$PROJ12" && run_logs12 file "$tid" > "$T/par12/file-$c-$r" 2>&1; echo $? >> "$T/par12/file-$c-$r") &
    pids+=($!)
    (cd "$PROJ12" && run_logs12 handoff "$tid" > "$T/par12/brief-$c-$r" 2>&1; echo $? >> "$T/par12/brief-$c-$r") &
    pids+=($!)
  done
done
wait "${pids[@]}"
par_bad=""
for r in 1 2 3 4; do
  for c in a b; do
    want_f=$fa; want_h=$ha; [[ $c == b ]] && { want_f=$fb; want_h=$hb; }
    [[ "$(cat "$T/par12/file-$c-$r")" == "$want_f"$'\n'0 ]] || par_bad+=" file-$c-$r=$(tr '\n' ' ' < "$T/par12/file-$c-$r")"
    [[ "$(cat "$T/par12/brief-$c-$r")" == "$want_h"$'\n'0 ]] || par_bad+=" brief-$c-$r=$(tr '\n' ' ' < "$T/par12/brief-$c-$r")"
  done
done
check "16 simultaneous exports all succeed and print their own chat's path" '[[ -z "$par_bad" ]]' "$par_bad"
check "after simultaneous exports each file is complete with its own chat and no temp file is left" \
  'same12 "$fa" "$T/ref12a/show" && same12 "$fb" "$T/ref12b/show" && same12 "$ha" "$T/ref12a/brief" && same12 "$hb" "$T/ref12b/brief" && [[ $(leftover12) -eq 0 ]]' \
  "tmp=$(leftover12) ls=$(ls -A "$D12")"

# a writer that fails part-way leaves the old file whole, removes its temp file and raises
fail_out=$(HOME="$H12" AGENTS_SETTINGS="$H12/.config/agents/settings" python3 - "$LOGS" "$D12" <<'PY' 2>&1
import importlib.machinery, importlib.util, os, sys
logs, d = sys.argv[1:]
spec = importlib.util.spec_from_loader("afc_logs", importlib.machinery.SourceFileLoader("afc_logs", logs))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
name = m.chat_file_name("handover", "gemini:session-2026-11-30T09-00-aaaaaaaa")
assert name == m.chat_file_name("handover", "gemini:session-2026-11-30T09-00-aaaaaaaa"), "not stable"
assert name != m.chat_file_name("handover", "gemini:session-2026-12-01T09-00-bbbbbbbb"), "collides"
assert name != m.chat_file_name("handover", "claude:session-2026-11-30T09-00-aaaaaaaa"), "provider ignored"
assert m.chat_file_name("handoff", ":::").startswith("handoff-thread-"), "empty id"
path = os.path.join(d, name)
before = open(path, "rb").read()
def boom(f):
    f.write("half a file")
    raise RuntimeError("disk gone")
try:
    m.write_whole(path, boom)
    print("no error raised")
except RuntimeError as e:
    left = [f for f in os.listdir(d) if f.endswith(".tmp")]
    print(f"raised={e} same={open(path, 'rb').read() == before} tmp={len(left)} name={name}")
PY
)
check "chat_file_name is stable and unique; a failed write raises, keeps the old file, leaves no temp" \
  '[[ "$fail_out" == "raised=disk gone same=True tmp=0 name=handover-session20261-"*.md ]]' "$fail_out"

# a run still removes handover/handoff files (and stray temp files) older than a day, and keeps new ones
stale_tmp="$D12/.handover-x.md.stale.tmp"; : > "$stale_tmp"
touch -d '2 days ago' "$fa" "$hb" "$stale_tmp"
run_logs12 run --force >/dev/null 2>&1
check "a run prunes day-old handover, handoff and temp files and keeps the fresh ones" \
  '[[ ! -e "$fa" && ! -e "$hb" && ! -e "$stale_tmp" && -f "$fb" && -f "$ha" ]]' "ls=$(ls -A "$D12")"

echo
echo "$pass passed, $fail failed"
(( fail == 0 ))
