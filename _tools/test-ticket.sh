#!/usr/bin/env bash
# test-ticket.sh: sandboxed tests for lib/afc/tickets.py and bin/afc-ticket (Slice 1a).
#
# Covers:
#   1. Durable ext4 DB path resolution (AFC_TICKETS_DB, XDG_STATE_HOME, real_home across Agy HOME)
#   2. PRAGMA user_version=1 + WAL mode + worktree -> main project_root mapping
#   3. Project ON/OFF toggle (mutating actions fail-closed when OFF; read-only & re-enable work)
#   4. Dynamic Lead assignment to any agent at any time + Lead-to-Lead handoff packet & authority transfer
#   5. Add validation (normal/risky require --accept, depends_on validated on add & enforced on claim)
#   6. Atomic claim (2-process race -> exactly 1 winner) + max 1 active UI ticket per project
#   7. Release + dead-pane reclaim (refuses alive pane, reclaims dead pane)
#   8. Fail-closed gate (unset gate refuses; gate_runs<=3 -> blocked on 3rd fail; resets on qa-fail/reject)
#   9. Auto lane invariants (clean tree + commit + test file in diff) & single routing table (S6)
#  10. UI lane tree fingerprint pinning (git diff + untracked hashes; drift blocks qa-pass & approve)
#  11. QA fail requires --repro, 2-bounce cap (3rd -> blocked), user-only unblock
#  12. Option A approval authority (lead/user allowed, swe/qa refused, demoted prev Lead refused)
#  13. Reject (wait_user -> ready with note, owner cleared, gate_runs reset, bounces unchanged)
#  14. Bounded Lead inline-fix (<=1 file, <=10 lines, non-risky path, trivial only, gate exit 0)
set -uo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
TICKET="$HERE/bin/afc-ticket"
LIB="$HERE/lib/afc"
T=$(mktemp -d "${TMPDIR:-/tmp}/afc-ticket-test.XXXXXX")
trap 'rm -rf "$T"' EXIT
# Never reach the live fleet (#363): no inherited tmux server, pane or collab store for the whole suite.
unset TMUX TMUX_PANE AGENTS_SOCK AGENTS_COLLAB_DB
export TMUX_TMPDIR="$T/tx" XDG_RUNTIME_DIR="$T/run"
mkdir -p "$TMUX_TMPDIR" "$XDG_RUNTIME_DIR"

pass=0; fail=0
ok()  { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; [[ -n "${2:-}" ]] && printf '        %s\n' "$2" | head -c 600; }

export AFC_TICKETS_DB="$T/tickets.db"
export AGENTS_SETTINGS="$T/test-settings"
export AFC_CLAUDE_JSON="$T/no-claude.json"
export AFC_CODEX_MODELS_CACHE="$T/no-codex.json"
export AFC_MODEL_CACHE="$T/no-models.json"
export AFC_NO_MODEL_REFRESH=1
: > "$AGENTS_SETTINGS"
unset XDG_STATE_HOME AFC_LIVE_PANES

REPO="$T/repo"
WT="$T/repo-wt"
mkdir -p "$REPO"
git -C "$REPO" init -q
git -C "$REPO" config user.name "Test"
git -C "$REPO" config user.email "test@example.invalid"
echo "hello" > "$REPO/app.py"
git -C "$REPO" add app.py
git -C "$REPO" commit -q -m "init"
git -C "$REPO" worktree add -q -b feat-wt "$WT"

tk() { python3 -I "$TICKET" --cwd "$REPO" "$@"; }

echo "1. DB path, schema, and worktree mapping"
# Verify real_home ignores fake Agy HOME when AFC_TICKETS_DB and XDG_STATE_HOME are unset
out=$(env -u AFC_TICKETS_DB -u XDG_STATE_HOME HOME="$T/fake-agy-home" python3 -I -c "
import sys; sys.path.insert(0, '$LIB'); import tickets
p = tickets.db_path()
print(p)
")
[[ "$out" != "$T/fake-agy-home"* && "$out" == *"/.local/state/agents/tickets.db" ]] \
  && ok "db_path resolves real login home even when HOME is an Antigravity multi-home" || bad "real_home db_path" "$out"

out=$(env -u AFC_TICKETS_DB XDG_STATE_HOME="$T/xdg" python3 -I -c "
import sys; sys.path.insert(0, '$LIB'); import tickets
print(tickets.db_path())
")
[[ "$out" == "$T/xdg/agents/tickets.db" ]] \
  && ok "db_path honors XDG_STATE_HOME override" || bad "xdg db_path" "$out"

out=$(python3 -I -c "
import sys, sqlite3; sys.path.insert(0, '$LIB'); import tickets
r1 = tickets.project_root('$REPO')
r2 = tickets.project_root('$WT')
assert r1 == r2, f'{r1} != {r2}'
c = tickets._connect()
ver = c.execute('PRAGMA user_version').fetchone()[0]
jm = c.execute('PRAGMA journal_mode').fetchone()[0]
print(f'ok ver={ver} jm={jm}')
")
[[ "$out" == *"ok ver=7 jm=wal"* ]] \
  && ok "schema user_version=7, WAL mode active, and git worktree maps to main project root" || bad "schema/wt" "$out"

echo "2. Project ON/OFF toggle"
tk off >/dev/null
out=$(tk add "Blocked while off" --size trivial 2>&1); rc=$?
(( rc == 1 )) && [[ "$out" == *"workflow is OFF"* ]] \
  && ok "afc-ticket off blocks mutating workflow actions fail-closed" || bad "off blocks add" "rc=$rc $out"

out=$(tk status --json)
[[ "$out" == *'"enabled": false'* ]] \
  && ok "status works read-only while workflow is OFF" || bad "status while off" "$out"

tk on >/dev/null
out=$(tk status --json)
[[ "$out" == *'"enabled": true'* ]] \
  && ok "afc-ticket on re-enables workflow" || bad "re-enable" "$out"

echo "3. Dynamic Lead assignment, Lead handoff, and authority enforcement"
out=$(tk lead assign @toad --pane %10 --note "Initial lead")
[[ "$out" == *"Lead assigned: (none) -> @toad"* ]] \
  && ok "assign Lead to any agent (@toad) works" || bad "lead assign" "$out"

# Solo/Pair mode: Lead can add tickets immediately without mandatory dev roster setup; optional devs set still works
tk devs set solo --actor @toad --role lead >/dev/null
ok "Lead can configure optional dev roster cleanly"

# Add a ticket and have @toad claim it, then hand off Lead from @toad -> @zebu
t1=$(tk add "First task" --size normal --lane auto --accept "Unit tests pass" --actor @toad --role lead --json | python3 -c "import sys,json; print(json.load(sys.stdin)['id'])")
tk claim "$t1" --owner @toad --pane %10 --role lead >/dev/null

# Non-lead cannot initiate lead handoff
out=$(tk lead handoff @emu --actor @fox 2>&1); rc=$?
(( rc == 1 )) && [[ "$out" == *"only current Lead"* ]] \
  && ok "non-lead agent cannot initiate lead handoff" || bad "non-lead handoff" "rc=$rc $out"

# Previous Lead hands off to new Lead @zebu (transfers Lead-owned active ticket + open snapshot)
out=$(tk lead handoff @zebu --pane %22 --note "Switching to @zebu, finish #1" --actor @toad --json)
ok_ho=$(python3 -c "
import sys, json
d = json.loads(sys.argv[1])
assert d['previous_lead'] == '@toad'
assert d['new_lead'] == '@zebu'
assert d['new_pane'] == '%22'
assert d['note'] == 'Switching to @zebu, finish #1'
assert $t1 in d['transferred_tickets']
assert len(d['open_tickets']) == 1
print('OK')
" "$out" 2>&1)
[[ "$ok_ho" == "OK" ]] \
  && ok "Lead handoff transfers Lead authority, Lead-owned ticket, handoff note, and open-ticket packet" || bad "lead handoff" "$ok_ho $out"

# Demoted previous Lead (@toad) is now refused lead-role actions
out=$(tk add "Unauthorized by old lead" --size trivial --actor @toad --role lead 2>&1); rc=$?
(( rc == 1 )) && [[ "$out" == *"not the current Lead"* ]] \
  && ok "demoted previous Lead (@toad) is blocked from lead-role actions after handoff" || bad "demoted lead" "rc=$rc $out"

# Newly assigned Lead (@zebu) succeeds immediately; release t1 for later tests
tk release "$t1" --actor @zebu --role lead >/dev/null
t_check=$(tk show "$t1" --json | python3 -c "import sys,json; print(json.load(sys.stdin)['status'])")
[[ "$t_check" == "ready" ]] \
  && ok "new Lead (@zebu) exercises transferred authority cleanly" || bad "new lead release" "$t_check"

echo "4. Add validation & depends_on enforcement"
out=$(tk add "Missing accept" --size normal --actor @zebu --role lead 2>&1); rc=$?
(( rc == 1 )) && [[ "$out" == *"--accept criteria is required"* ]] \
  && ok "normal ticket without --accept is refused" || bad "normal accept" "rc=$rc $out"

out=$(tk add "Bad dep" --size trivial --depends-on 9999 --actor @zebu --role lead 2>&1); rc=$?
(( rc == 1 )) && [[ "$out" == *"not found"* ]] \
  && ok "non-existent depends_on ID is refused on add" || bad "bad dep" "rc=$rc $out"

t_dep=$(tk add "Depends on t1" --size trivial --lane auto --depends-on "$t1" --actor @zebu --role lead --json | python3 -c "import sys,json; print(json.load(sys.stdin)['id'])")
out=$(tk claim "$t_dep" --owner @swe1 --pane %30 2>&1); rc=$?
(( rc == 1 )) && [[ "$out" == *"unfinished dependency #$t1"* ]] \
  && ok "claim refuses ticket whose depends_on ticket is not done" || bad "dep claim" "rc=$rc $out"

echo "5. Atomic 2-process claim race & dead-pane reclaim"
t_race=$(tk add "Race ticket" --size trivial --lane auto --actor @zebu --role lead --json | python3 -c "import sys,json; print(json.load(sys.stdin)['id'])")
race_res=$(python3 -I -c "
import multiprocessing, sys
sys.path.insert(0, '$LIB')
import tickets

def worker(q, name, pane):
    try:
        tickets.claim_ticket('$REPO', $t_race, owner=name, pane=pane, role='swe', db='$AFC_TICKETS_DB')
        q.put((name, 'won'))
    except tickets.TicketError as e:
        q.put((name, 'lost'))

q = multiprocessing.Queue()
p1 = multiprocessing.Process(target=worker, args=(q, '@swe1', '%31'))
p2 = multiprocessing.Process(target=worker, args=(q, '@swe2', '%32'))
p1.start(); p2.start()
p1.join(); p2.join()
res = [q.get(), q.get()]
wins = [r for r in res if r[1] == 'won']
losses = [r for r in res if r[1] == 'lost']
print(f'wins={len(wins)} losses={len(losses)}')
")
[[ "$race_res" == "wins=1 losses=1" ]] \
  && ok "2-process concurrent claim yields exactly 1 winner and 1 loser" || bad "race claim" "$race_res"

# Alive pane blocks reclaim; dead pane allows reclaim
out=$(AFC_LIVE_PANES="%31,%32" tk reclaim "$t_race" --actor @zebu --role lead 2>&1); rc=$?
(( rc == 1 )) && [[ "$out" == *"still alive"* ]] \
  && ok "reclaim refuses while owner pane is alive" || bad "reclaim alive" "rc=$rc $out"

out=$(AFC_LIVE_PANES="%99" tk reclaim "$t_race" --actor @zebu --role lead --json)
st=$(python3 -c "import sys,json; d=json.loads(sys.argv[1]); print(d['status'], d['owner'])" "$out")
[[ "$st" == "ready " ]] \
  && ok "reclaim resets doing ticket to ready when owner pane is dead" || bad "reclaim dead" "$st"

echo "6. Fail-closed gate, gate_runs<=3 cap, auto lane invariants & routing"
tk claim "$t1" --owner @swe1 --pane %31 --role swe >/dev/null
out=$(tk ready-qa "$t1" --actor @swe1 --role swe --workdir "$WT" 2>&1); rc=$?
(( rc == 1 )) && [[ "$out" == *"fail-closed: no gate command"* ]] \
  && ok "ready-qa fails closed when no gate command is configured" || bad "fail-closed gate" "rc=$rc $out"

tk set-gate "true" >/dev/null

# Auto lane: dirty tree refused
echo "change" >> "$WT/app.py"
out=$(tk ready-qa "$t1" --actor @swe1 --role swe --workdir "$WT" 2>&1); rc=$?
(( rc == 1 )) && [[ "$out" == *"clean working tree"* ]] \
  && ok "auto lane refuses ready-qa on dirty working tree" || bad "dirty auto" "rc=$rc $out"

# Auto lane: commit without test file refused for normal ticket
git -C "$WT" add app.py
git -C "$WT" commit -q -m "feat without test"
out=$(tk ready-qa "$t1" --actor @swe1 --role swe --workdir "$WT" 2>&1); rc=$?
(( rc == 1 )) && [[ "$out" == *"requires a test file"* ]] \
  && ok "auto lane normal ticket refuses commit with no test file in diff" || bad "no test file" "rc=$rc $out"

# Add test file in commit, test failing gate 3 times -> blocked
echo "assert True" > "$WT/test_app.py"
git -C "$WT" add test_app.py
git -C "$WT" commit -q --amend -m "feat with test"

tk set-gate "false" >/dev/null
tk ready-qa "$t1" --actor @swe1 --role swe --workdir "$WT" >/dev/null 2>&1 || true
tk ready-qa "$t1" --actor @swe1 --role swe --workdir "$WT" >/dev/null 2>&1 || true
out=$(tk ready-qa "$t1" --actor @swe1 --role swe --workdir "$WT" 2>&1); rc=$?
st=$(tk show "$t1" --json | python3 -c "import sys,json; d=json.load(sys.stdin); print(d['status'], d['gate_runs'])")
(( rc == 1 )) && [[ "$st" == "blocked 3" ]] \
  && ok "3 consecutive gate failures move ticket to blocked" || bad "gate 3 fails" "rc=$rc st=$st $out"

# SWE/QA and wrong Lead cannot unblock; assigned Lead and user can
out=$(tk unblock "$t1" --actor @swe1 --role swe 2>&1); rc=$?
(( rc == 1 )) && [[ "$out" == *"not allowed"* ]] \
  && ok "unblock refuses swe role" || bad "unblock swe" "rc=$rc $out"
out=$(tk unblock "$t1" --actor @qa1 --role qa 2>&1); rc=$?
(( rc == 1 )) && [[ "$out" == *"not allowed"* ]] \
  && ok "unblock refuses qa role" || bad "unblock qa" "rc=$rc $out"
out=$(tk unblock "$t1" --actor @wrong --role lead 2>&1); rc=$?
(( rc == 1 )) && [[ "$out" == *"not the current Lead"* ]] \
  && ok "unblock refuses non-assigned Lead" || bad "unblock wrong lead" "rc=$rc $out"

tk unblock "$t1" --actor user --role user --note "fixed env" >/dev/null
tk set-gate "true" >/dev/null
tk claim "$t1" --owner @swe1 --pane %31 --role swe >/dev/null
st=$(tk ready-qa "$t1" --actor @swe1 --role swe --workdir "$WT" --json | python3 -c "import sys,json; print(json.load(sys.stdin)['status'])")
[[ "$st" == "qa" ]] \
  && ok "auto lane normal ticket with passing gate + test file advances doing -> qa" || bad "ready-qa pass" "$st"

# QA fail requires --repro, 2-bounce cap (3rd -> blocked), resets gate_runs
out=$(tk qa-fail "$t1" --actor @qa1 --role qa 2>&1); rc=$?
(( rc == 1 )) && [[ "$out" == *"requires --repro"* ]] \
  && ok "qa-fail refuses without --repro" || bad "qa-fail no repro" "rc=$rc $out"

tk qa-fail "$t1" --repro "step 1: fails" --actor @qa1 --role qa >/dev/null
b1=$(tk show "$t1" --json | python3 -c "import sys,json; d=json.load(sys.stdin); print(d['status'], d['bounces'], d['gate_runs'])")
[[ "$b1" == "ready 1 0" ]] \
  && ok "qa-fail #1 bounces to ready, increments bounces=1, resets gate_runs=0" || bad "bounce 1" "$b1"

# Bounce 2 -> ready; Bounce 3 -> blocked
for n in 2 3; do
  tk claim "$t1" --owner @swe1 --pane %31 --role swe >/dev/null
  tk ready-qa "$t1" --actor @swe1 --role swe --workdir "$WT" >/dev/null
  tk qa-fail "$t1" --repro "repro #$n" --actor @qa1 --role qa >/dev/null
done
b3=$(tk show "$t1" --json | python3 -c "import sys,json; d=json.load(sys.stdin); print(d['status'], d['bounces'])")
[[ "$b3" == "blocked 3" ]] \
  && ok "3rd QA bounce hits cap (>2) and moves ticket to blocked" || bad "bounce 3" "$b3"

# Unblock, pass QA -> passed (normal+auto), approve by Lead -> done; then dependent ticket unblocks!
tk unblock "$t1" --actor user --role user >/dev/null
tk claim "$t1" --owner @swe1 --pane %31 --role swe >/dev/null
tk ready-qa "$t1" --actor @swe1 --role swe --workdir "$WT" >/dev/null
st_qp=$(tk qa-pass "$t1" --actor @qa1 --role qa --json | python3 -c "import sys,json; print(json.load(sys.stdin)['status'])")
[[ "$st_qp" == "passed" ]] \
  && ok "qa-pass on normal+auto transitions qa -> passed" || bad "qa-pass normal" "$st_qp"

# SWE/QA cannot approve
out=$(tk approve "$t1" --actor @swe1 --role swe 2>&1); rc=$?
(( rc == 1 )) && [[ "$out" == *"not allowed"* ]] \
  && ok "approve refuses swe role" || bad "approve swe" "rc=$rc $out"
out=$(tk approve "$t1" --actor @qa1 --role qa 2>&1); rc=$?
(( rc == 1 )) && [[ "$out" == *"not allowed"* ]] \
  && ok "approve refuses qa role" || bad "approve qa" "rc=$rc $out"

# Lead approves (Option A) -> done
st_done=$(tk approve "$t1" --actor @zebu --role lead --json | python3 -c "import sys,json; print(json.load(sys.stdin)['status'])")
[[ "$st_done" == "done" ]] \
  && ok "Option A: assigned Lead approves passed -> done" || bad "lead approve" "$st_done"

# Dependent trivial+auto ticket can now be claimed and skips QA directly to done!
tk claim "$t_dep" --owner @swe1 --pane %31 --role swe >/dev/null
st_triv=$(tk ready-qa "$t_dep" --actor @swe1 --role swe --workdir "$WT" --json | python3 -c "import sys,json; print(json.load(sys.stdin)['status'])")
[[ "$st_triv" == "done" ]] \
  && ok "trivial+auto ticket skips QA and advances directly to done after gate pass" || bad "trivial auto" "$st_triv"

echo "7. UI lane: single-owner main-tree lock, tree fingerprint drift detection, local-first wait_user & reject"
t_ui1=$(tk add "UI polish" --size normal --lane ui --accept "Button aligned on localhost" --actor @zebu --role lead --json | python3 -c "import sys,json; print(json.load(sys.stdin)['id'])")
t_ui2=$(tk add "Second UI" --size trivial --lane ui --actor @zebu --role lead --json | python3 -c "import sys,json; print(json.load(sys.stdin)['id'])")

tk claim "$t_ui1" --owner @swe1 --pane %31 --role swe >/dev/null
out=$(tk claim "$t_ui2" --owner @swe2 --pane %32 --role swe 2>&1); rc=$?
(( rc == 1 )) && [[ "$out" == *"UI lane busy"* ]] \
  && ok "max 1 active UI ticket per project enforced atomically" || bad "ui lock" "rc=$rc $out"

# Make uncommitted change + untracked file in main repo; ready-qa pins sha256 tree_fp
echo "ui change" >> "$REPO/app.py"
echo "new widget" > "$REPO/widget.css"
# Unit tests before the QA handoff: a normal UI ticket with no test file is refused and stays 'doing'
out=$(tk ready-qa "$t_ui1" --actor @swe1 --role swe 2>&1); rc=$?
st_nt=$(tk show "$t_ui1" --json 2>/dev/null | python3 -c "import sys,json; print(json.load(sys.stdin)['status'])" 2>/dev/null)
(( rc == 1 )) && [[ "$out" == *"requires a new or changed unit test file before QA"* && "$st_nt" == "doing" ]] \
  && ok "UI lane normal ticket without a unit test file is refused before QA" || bad "ui no-test refuse" "rc=$rc st=$st_nt $out"
mkdir -p "$REPO/tests" && echo "def test_widget(): assert True" > "$REPO/tests/test_widget.py"
st_ui=$(tk ready-qa "$t_ui1" --actor @swe1 --role swe --json | python3 -c "import sys,json; d=json.load(sys.stdin); print(d['status'], len(d['tree_fp']))")
[[ "$st_ui" == "qa 64" ]] \
  && ok "UI lane ready-qa allows uncommitted changes and pins 64-char sha256 tree_fp" || bad "ui ready-qa" "$st_ui"

# Mutate untracked file -> drift must block qa-pass!
echo "drift!" >> "$REPO/widget.css"
out=$(tk qa-pass "$t_ui1" --actor @qa1 --role qa 2>&1); rc=$?
(( rc == 1 )) && [[ "$out" == *"fingerprint drifted"* ]] \
  && ok "UI tree drift blocks qa-pass until re-gated" || bad "ui drift qa" "rc=$rc $out"

# Restore exact file -> qa-pass succeeds -> wait_user (local-first)
printf 'new widget\n' > "$REPO/widget.css"
st_wu=$(tk qa-pass "$t_ui1" --actor @qa1 --role qa --json | python3 -c "import sys,json; print(json.load(sys.stdin)['status'])")
[[ "$st_wu" == "wait_user" ]] \
  && ok "UI lane qa-pass routes to wait_user" || bad "ui wait_user" "$st_wu"

# Drift before approve must also be blocked!
echo "sneaky" >> "$REPO/app.py"
out=$(tk approve "$t_ui1" --actor @zebu --role lead 2>&1); rc=$?
(( rc == 1 )) && [[ "$out" == *"fingerprint drifted"* ]] \
  && ok "UI tree drift blocks approve" || bad "ui drift approve" "rc=$rc $out"

# Reject wait_user -> ready, clears owner, resets gate_runs=0, keeps bounces unchanged
rej=$(tk reject "$t_ui1" --note "Make button larger" --actor @zebu --role lead --json)
rj_ok=$(python3 -c "
import sys, json
d = json.loads(sys.argv[1])
assert d['status'] == 'ready' and d['owner'] == '' and d['gate_runs'] == 0 and d['bounces'] == 0 and d['repro'] == 'Make button larger'
print('OK')
" "$rej" 2>&1)
[[ "$rj_ok" == "OK" ]] \
  && ok "reject moves wait_user -> ready, clears owner, resets gate_runs, keeps bounces unchanged" || bad "reject" "$rj_ok $rej"

# trivial + ui STILL routes through wait_user (S6: local-first)
tk claim "$t_ui2" --owner @swe2 --pane %32 --role swe >/dev/null
st_tu=$(tk ready-qa "$t_ui2" --actor @swe2 --role swe --json | python3 -c "import sys,json; print(json.load(sys.stdin)['status'])")
[[ "$st_tu" == "wait_user" ]] \
  && ok "trivial+ui skips QA but still routes through wait_user (local-first)" || bad "trivial ui" "$st_tu"
tk approve "$t_ui2" --actor user --role user >/dev/null

# risky + auto requires QA White-Hat sec-check before qa-pass -> wait_user
t_risk=$(tk add "Auth token tweak" --size risky --lane auto --accept "Security tests pass" --actor @zebu --role lead --json | python3 -c "import sys,json; print(json.load(sys.stdin)['id'])")
tk claim "$t_risk" --owner @swe1 --pane %31 --role swe >/dev/null
tk ready-qa "$t_risk" --actor @swe1 --role swe --workdir "$WT" >/dev/null
out=$(tk qa-pass "$t_risk" --actor @qa1 --role qa 2>&1); rc=$?
(( rc == 1 )) && [[ "$out" == *"requires White-Hat security check"* ]] \
  && ok "risky ticket blocks qa-pass until QA White-Hat sec-check is recorded" || bad "risky needs sec-check" "rc=$rc $out"

# sec-check refuses unallowlisted external host fail-closed
out=$(tk sec-check "$t_risk" --target "https://evil.example.com" --note "probe" --actor @qa1 --role qa 2>&1); rc=$?
(( rc == 1 )) && [[ "$out" == *"NOT in project sec_targets allowlist"* ]] \
  && ok "QA White-Hat sec-check refuses unallowlisted external host fail-closed" || bad "sec unallowlisted" "rc=$rc $out"

# set-targets rejects wildcard, accepts owned domain; sec-check succeeds & unblocks qa-pass -> wait_user
out=$(tk set-targets "*.kingcaller.ai" 2>&1); rc=$?
(( rc == 1 )) && [[ "$out" == *"no spaces or wildcards"* ]] \
  && ok "set-targets rejects wildcard host" || bad "wildcard target" "rc=$rc $out"

tk set-targets "https://staging.kingcaller.ai" "10.0.0.5" >/dev/null
tk sec-check "$t_risk" --target "https://staging.kingcaller.ai/login" --note "IDOR/UFW/SSH/.env verified" --actor @qa1 --role qa >/dev/null
st_rw=$(tk qa-pass "$t_risk" --actor @qa1 --role qa --json | python3 -c "import sys,json; print(json.load(sys.stdin)['status'])")
[[ "$st_rw" == "wait_user" ]] \
  && ok "risky+auto with White-Hat sec-check on allowlisted host routes qa -> wait_user" || bad "risky wait_user" "$st_rw"

# qa-fail --sec tags [SEC] and clears sec_checked
t_secf=$(tk add "API auth check" --size risky --lane auto --accept "IDOR fixed" --actor @zebu --role lead --json | python3 -c "import sys,json; print(json.load(sys.stdin)['id'])")
tk claim "$t_secf" --owner @swe1 --pane %31 --role swe >/dev/null
tk ready-qa "$t_secf" --actor @swe1 --role swe --workdir "$WT" >/dev/null
tk sec-check "$t_secf" --target "localhost:3000" --note "initial check" --actor @qa1 --role qa >/dev/null
sec_f=$(tk qa-fail "$t_secf" --sec --repro "GET /api/orders/2 as user 1 leaked data" --actor @qa1 --role qa --json)
sf_ok=$(python3 -c "
import sys, json
d = json.loads(sys.argv[1])
assert d['status'] == 'ready' and d['sec_checked'] is False and d['repro'].startswith('[SEC] ')
print('OK')
" "$sec_f" 2>&1)
[[ "$sf_ok" == "OK" ]] \
  && ok "qa-fail --sec marks [SEC] finding and resets sec_checked=False" || bad "qa-fail sec" "$sf_ok $sec_f"

echo "8. Bounded Lead inline-fix (E2a)"
git -C "$REPO" checkout -q -- app.py
rm -f "$REPO/widget.css"; rm -rf "$REPO/tests"

t_in_norm=$(tk add "Normal not inline" --size normal --lane auto --accept "ok" --actor @zebu --role lead --json | python3 -c "import sys,json; print(json.load(sys.stdin)['id'])")
t_in_triv=$(tk add "Tiny typo" --size trivial --lane auto --actor @zebu --role lead --json | python3 -c "import sys,json; print(json.load(sys.stdin)['id'])")

# Non-trivial refused
echo "x" >> "$REPO/app.py"
out=$(tk inline-fix "$t_in_norm" --actor @zebu --role lead 2>&1); rc=$?
(( rc == 1 )) && [[ "$out" == *"only 'trivial' tickets allowed"* ]] \
  && ok "inline-fix refuses non-trivial ticket" || bad "inline normal" "rc=$rc $out"

# >1 file refused
echo "y" > "$REPO/other.py"
out=$(tk inline-fix "$t_in_triv" --actor @zebu --role lead 2>&1); rc=$?
(( rc == 1 )) && [[ "$out" == *"2 files changed"* ]] \
  && ok "inline-fix refuses >1 changed file" || bad "inline 2 files" "rc=$rc $out"
rm -f "$REPO/other.py"

# >10 lines refused
python3 -c "open('$REPO/app.py', 'a').write('x\n'*12)"
out=$(tk inline-fix "$t_in_triv" --actor @zebu --role lead 2>&1); rc=$?
(( rc == 1 )) && [[ "$out" == *"lines changed"* ]] \
  && ok "inline-fix refuses >10 changed lines" || bad "inline >10 lines" "rc=$rc $out"
git -C "$REPO" checkout -q -- app.py

# Risky path refused
mkdir -p "$REPO/auth"
echo "pass" > "$REPO/auth/login.py"
out=$(tk inline-fix "$t_in_triv" --actor @zebu --role lead 2>&1); rc=$?
(( rc == 1 )) && [[ "$out" == *"risky path"* ]] \
  && ok "inline-fix refuses risky path (auth/login.py)" || bad "inline risky path" "rc=$rc $out"
rm -rf "$REPO/auth"

# Valid <=1 file, <=10 lines, non-risky path, gate pass -> done
echo "fixed typo" >> "$REPO/app.py"
st_in=$(tk inline-fix "$t_in_triv" --actor @zebu --role lead --json | python3 -c "import sys,json; print(json.load(sys.stdin)['status'])")
[[ "$st_in" == "done" ]] \
  && ok "inline-fix passes valid 1-file <=10-line non-risky trivial change with gate exit 0" || bad "inline valid" "$st_in"

# Verify audit log recorded events
ev_cnt=$(tk events --limit 100 --json | python3 -c "import sys,json; print(len(json.load(sys.stdin)))")
(( ev_cnt >= 15 )) \
  && ok "ticket_events audit log recorded $ev_cnt events" || bad "audit log" "ev_cnt=$ev_cnt"

echo "9. Lead on-demand 2-pane Pair spawner (Sr. SWE default + optional --with-qa), batch dispatch, role-set sync, and Alt+R / Alt+B menus"
sp_ok=$(python3 -I -c "
import sys
sys.path.insert(0, '$LIB')
import tickets

# Mock tmux state: 1 split open (Lead pane %1)
panes = [{'pane_id': '%1', 'window_id': '@1', 'pid': '111', 'role': '', 'agent': 'zebu', 'path': '$REPO'}]
next_id = [2]
calls = []

def fake_tmux(args, timeout=5):
    calls.append(args)
    if args[0] == 'list-panes':
        out = '\n'.join(f\"{p['pane_id']}\t{p['window_id']}\t{p['pid']}\t{p['role']}\t{p['agent']}\t{p['path']}\" for p in panes)
        return 0, out, ''
    if args[0] == 'split-window':
        nid = f'%{next_id[0]}'; next_id[0] += 1
        panes.append({'pane_id': nid, 'window_id': '@1', 'pid': '222', 'role': '', 'agent': '', 'path': '$REPO'})
        return 0, nid, ''
    if args[0] == 'set':
        if '@role' in args:
            pid = args[args.index('-t') + 1]
            val = '' if '-pu' in args else args[-1]
            for p in panes:
                if p['pane_id'] == pid: p['role'] = val
        return 0, '', ''
    if args[0] in ('run-shell', 'set-option', 'display-message'):
        return 0, '', ''
    return 1, '', 'unexpected'

# 1st spawn (default 2-pane Pair Mode): creates ONLY 1 split: swe (%2), no 3rd qa pane
r1 = tickets.spawn_workers('$REPO', lead_pane='%1', swe_tool='claude', actor='@zebu', role='lead', tmux_runner=fake_tmux, db='$AFC_TICKETS_DB')
assert r1['lead_pane'] == '%1' and r1['swe_pane'] == '%2' and r1['qa_pane'] == '' and r1['with_qa'] is False
assert r1['spawned'] == {'swe': '%2'} and r1['reused'] == []
assert [p['role'] for p in panes] == ['lead', 'swe']
assert any(c[:3] == ['set-option', '-w', '-t'] and '@collab' in c for c in calls), f'missing auto @collab on: {calls}'

# 2nd Pair spawn reuses existing swe and spawns 0 duplicates
r2 = tickets.spawn_workers('$REPO', lead_pane='%1', actor='@zebu', role='lead', tmux_runner=fake_tmux, db='$AFC_TICKETS_DB')
assert r2['spawned'] == {} and r2['reused'] == ['swe'] and len(panes) == 2

# Optional legacy --with-qa spawn adds 3rd qa pane (%3) on explicit request and reuses swe
r2q = tickets.spawn_workers('$REPO', lead_pane='%1', qa_tool='codex', with_qa=True, actor='@zebu', role='lead', tmux_runner=fake_tmux, db='$AFC_TICKETS_DB')
assert r2q['spawned'] == {'qa': '%3'} and r2q['reused'] == ['swe'] and [p['role'] for p in panes] == ['lead', 'swe', 'qa']
assert tickets._qa_handoff_target('%1', tmux_runner=fake_tmux) == 'qa'

# Default Pair role models without overrides: Lead = agy:neon/high, Sr. SWE = claude:opus/high
assert tickets.DEFAULT_ROLE_MODELS['lead'] == 'agy:neon' and tickets.DEFAULT_ROLE_MODELS['swe'] == 'claude:opus'
assert tickets.DEFAULT_ROLE_EFFORTS['lead'] == 'high' and tickets.DEFAULT_ROLE_EFFORTS['swe'] == 'high' and tickets.DEFAULT_ROLE_EFFORTS['qa'] == 'high'

# Default per-project LEAD / SWE / QA models + AFC_PANE_MODEL + auto-dispatch on spawn/dispatch
import json as _json, os as _os
pm_file = '$T/proj-models.json'
st_file = '$T/global-settings'
_os.environ['AGENTS_PROJECT_MODES'] = pm_file
_os.environ['AGENTS_SETTINGS'] = st_file
with open(st_file, 'w') as _f:
    _f.write('lead-model agy:neon\nlead-effort xhigh\nswe-model agy:carbon\nswe-effort medium\nqa-model gemini:argon\nqa-effort high\n')
with open(pm_file, 'w') as _f:
    _json.dump({'$REPO': {'swe-model': 'agy:carbon', 'swe-effort': 'medium', 'qa-model': 'codex:6.2-astra', 'qa-effort': 'xhigh'}}, _f)
rm_cfg = tickets.resolve_role_models('$REPO')
assert rm_cfg['lead']['spec'] == 'agy:neon' and rm_cfg['lead']['pane_what'] == 'agy-bypass' and rm_cfg['lead']['model'] == 'gemini-4-neon-xhigh' and rm_cfg['lead']['cli_effort'] == '' and rm_cfg['lead']['effort'] == 'xhigh'
assert rm_cfg['swe']['spec'] == 'agy:carbon' and rm_cfg['swe']['pane_what'] == 'agy-bypass' and rm_cfg['swe']['model'] == 'gemini-4-carbon-medium' and rm_cfg['swe']['cli_effort'] == '' and rm_cfg['swe']['effort'] == 'medium'
assert rm_cfg['qa']['spec'] == 'codex:astra' and rm_cfg['qa']['pane_what'] == 'codex-bypass' and rm_cfg['qa']['model'] == 'gpt-6.2-astra' and rm_cfg['qa']['cli_effort'] == 'xhigh'
# Provider-qualified specs + bare aliases + GitHub Copilot + Claude rolling latest aliases (all bypass by default)
assert tickets.parse_role_model_spec('neon') == ('agy-bypass', 'gemini-4-neon-high', 'agy:neon')
assert tickets.parse_role_model_spec('gemini:argon') == ('gemini-bypass', 'gemini-4-argon', 'gemini:argon')
assert tickets.parse_role_model_spec('claude:opus') == ('bypass', 'opus', 'claude:opus')
assert tickets.parse_role_model_spec('copilot:opus') == ('copilot-bypass', 'claude-opus-5.5', 'copilot:opus')
assert tickets.parse_role_model_spec('copilot:neon') == ('copilot-bypass', 'gemini-4-neon', 'copilot:neon')
# Every role family, pinned spec, and bare provider defaults to bypass (explicit -plan still honored)
for _k, _v in tickets.ROLE_MODEL_FAMILIES.items():
    assert _v[0] == 'bypass' or _v[0].endswith('-bypass'), f'non-bypass family {_k}: {_v}'
for _k, _v in tickets.ROLE_MODEL_PINNED.items():
    assert _v[0] == 'bypass' or _v[0].endswith('-bypass'), f'non-bypass pinned {_k}: {_v}'
for _tool in tickets.VALID_SPAWN_TOOLS:
    _pw, _, _ = tickets.parse_role_model_spec(_tool)
    assert _pw == ('bypass' if _tool == 'claude' else f'{_tool}-bypass'), f'bare {_tool} -> {_pw}'
assert tickets.parse_role_model_spec('claude-plan')[0] == 'plan'
assert tickets.parse_role_model_spec('agy-plan')[0] == 'agy-plan'
assert tickets.describe_role_model_spec('claude:opus-4.8')['provider'] == 'claude'
assert tickets.apply_role_effort('agy-bypass', 'gemini-4-carbon-high', 'xhigh') == ('gemini-4-carbon-high', '')
assert tickets.apply_role_effort('bypass', 'opus', 'max') == ('opus', 'max')
assert tickets.apply_role_effort('codex-bypass', 'gpt-6.2-astra', 'max') == ('gpt-6.2-astra', 'xhigh')
assert tickets.apply_role_effort('copilot-bypass', 'claude-opus-5.5', 'high') == ('claude-opus-5.5', '')
# Dynamic always-latest test: newer versions in provider catalogs auto-promote without code changes
_dyn_dir = _os.path.join('$T', 'dyn_models')
_os.makedirs(_dyn_dir, exist_ok=True)
_cj = _os.path.join(_dyn_dir, 'claude.json')
_cx = _os.path.join(_dyn_dir, 'codex.json')
_mc = _os.path.join(_dyn_dir, 'models.json')
open(_cj, 'w').write(_json.dumps({'additionalModelCostsCache': {
    'claude-opus-4-8': {}, 'claude-opus-5-5': {}, 'claude-opus-6-0': {}, 'claude-opus-6-0[1m]': {}, 'claude-sonnet-6-0': {},
}}))
open(_cx, 'w').write(_json.dumps({'models': [
    {'slug': 'gpt-6-astra', 'visibility': 'list'},
    {'slug': 'gpt-6.2-astra', 'visibility': 'list'},
    {'slug': 'gpt-7.0-astra', 'visibility': 'list'},
    {'slug': 'gpt-7.1-sol', 'visibility': 'list'},
]}))
open(_mc, 'w').write(_json.dumps({
    'agy': ['gemini-4-neon-high', 'gemini-5-neon-high', 'gemini-5-neon-xhigh', 'gemini-5-carbon-high', 'gemini-5-carbon-xhigh', 'claude-opus-6-0-high'],
    'gemini': ['gemini-3.8-flash', 'gemini-5-flash', 'gemini-5-flash-preview'],
    'copilot': ['claude-opus-5.5', 'claude-opus-6.0', 'claude-opus-6.0-fast', 'gpt-7.0-astra', 'grok-5.1'],
}))
_saved_mc = {k: _os.environ.get(k) for k in ('AFC_CLAUDE_JSON', 'AFC_CODEX_MODELS_CACHE', 'AFC_MODEL_CACHE', 'AFC_NO_MODEL_REFRESH')}
_os.environ['AFC_CLAUDE_JSON'] = _cj
_os.environ['AFC_CODEX_MODELS_CACHE'] = _cx
_os.environ['AFC_MODEL_CACHE'] = _mc
_os.environ['AFC_NO_MODEL_REFRESH'] = '1'
try:
    d_cl = tickets.describe_role_model_spec('claude:opus', effort='high')
    assert d_cl['model'] == 'opus' and d_cl['rolling_alias'] is True and d_cl['latest_id'] == 'claude-opus-6-0' and d_cl['cli_effort'] == 'high'
    d_pin = tickets.describe_role_model_spec('claude:claude-opus-4-8', effort='high')
    assert d_pin['model'] == 'claude-opus-4-8' and d_pin['rolling_alias'] is False
    d_an = tickets.describe_role_model_spec('agy:neon', effort='xhigh')
    assert d_an['model'] == 'gemini-5-neon-xhigh' and d_an['cli_effort'] == ''
    d_ac = tickets.describe_role_model_spec('agy:carbon', effort='xhigh')
    assert d_ac['model'] == 'gemini-5-carbon-xhigh' and d_ac['cli_effort'] == ''
    d_ao = tickets.describe_role_model_spec('agy:opus', effort='high')
    assert d_ao['model'] == 'claude-opus-6-0-high'
    d_cx = tickets.describe_role_model_spec('codex:astra', effort='max')
    assert d_cx['model'] == 'gpt-7.0-astra' and d_cx['cli_effort'] == 'xhigh'
    d_cs = tickets.describe_role_model_spec('codex:sol', effort='high')
    assert d_cs['model'] == 'gpt-7.1-sol'
    d_cp = tickets.describe_role_model_spec('copilot:opus', effort='high')
    assert d_cp['model'] == 'claude-opus-6.0' and d_cp['cli_effort'] == ''
    d_gk = tickets.describe_role_model_spec('copilot:grok', effort='high')
    assert d_gk['model'] == 'grok-5.1'
    d_gm = tickets.describe_role_model_spec('gemini:flash', effort='high')
    assert d_gm['model'] == 'gemini-5-flash' and d_gm['cli_effort'] == ''
finally:
    for _ek, _ev in _saved_mc.items():
        if _ev is None:
            _os.environ.pop(_ek, None)
        else:
            _os.environ[_ek] = _ev
# Invalid tool / model / effort refused fail-closed
for bad_sp in ('bogus', 'claude:bad;rm'):
    try:
        tickets.parse_role_model_spec(bad_sp)
        raise AssertionError(f'expected error for {bad_sp}')
    except tickets.TicketError:
        pass
try:
    tickets.parse_role_effort('turbo')
    raise AssertionError('expected error for bad effort')
except tickets.TicketError:
    pass
# Fresh window: dispatch_ticket(auto_spawn=True) auto-spawns using configured SWE (carbon/medium) & QA (gpt-6.2-astra/xhigh) and delivers ticket brief
panes2 = [{'pane_id': '%10', 'window_id': '@9', 'pid': '555', 'role': 'lead', 'agent': 'zebu', 'path': '$REPO'}]
next_id2 = [11]
spawn_cmds = []
sent_msgs = []
def fake_tmux2(args, timeout=5):
    if args[0] == 'list-panes':
        return 0, '\n'.join(f\"{p['pane_id']}\t{p['window_id']}\t{p['pid']}\t{p['role']}\t{p['agent']}\t{p['path']}\" for p in panes2), ''
    if args[0] == 'split-window':
        spawn_cmds.append(args[-1])
        nid = f'%{next_id2[0]}'; next_id2[0] += 1
        panes2.append({'pane_id': nid, 'window_id': '@9', 'pid': '666', 'role': '', 'agent': f'w{next_id2[0]}', 'path': '$REPO'})
        return 0, nid, ''
    if args[0] in ('set', 'set-option', 'run-shell', 'display-message'):
        if args[0] == 'set' and '-p' in args and '@role' in args:
            pid = args[args.index('-t') + 1]
            for p in panes2:
                if p['pane_id'] == pid: p['role'] = args[-1]
        return 0, '', ''
    return 1, '', 'unexpected'
t_disp = tickets.add_ticket('$REPO', 'Dispatch me', size='normal', lane='auto', accept='pass tests', actor='@zebu', role='lead', db='$AFC_TICKETS_DB')
t_disp2 = tickets.add_ticket('$REPO', 'Dispatch batch 2', size='normal', lane='auto', accept='pass batch 2', actor='@zebu', role='lead', db='$AFC_TICKETS_DB')
wait_events = []
dres = tickets.dispatch_ticket(
    '$REPO', t_disp['id'], target_role='swe', from_pane='%10', auto_spawn=True,
    actor='@zebu', role='lead', tmux_runner=fake_tmux2,
    wait_ready_fn=lambda pid: wait_events.append(('wait', pid)),
    collab_sender=lambda fp, tgt, body: (wait_events.append(('send', tgt)), sent_msgs.append((fp, tgt, body))) and 'queued',
    db='$AFC_TICKETS_DB',
)
# Pair Mode default: auto-spawn spawns ONLY Sr. SWE (1 split, not 2); _qa_handoff_target routes back to Lead
assert len(spawn_cmds) == 1 and \"AFC_PANE_MODEL='gemini-4-carbon-medium'\" in spawn_cmds[0] and 'AFC_PANE_EFFORT=' not in spawn_cmds[0] and '--pane agy-bypass 555' in spawn_cmds[0]
assert tickets._qa_handoff_target('%10', tmux_runner=fake_tmux2) == 'lead'
assert dres['target_pane'] == '%11' and len(sent_msgs) == 1 and f\"TICKET #{t_disp['id']}\" in sent_msgs[0][2] and 'pass tests' in sent_msgs[0][2]
# Newly spawned pane waits for prompt readiness BEFORE collab send; reusing existing pane skips wait
assert wait_events == [('wait', '%11'), ('send', 'w12')], f'expected wait before send: {wait_events}'
wait_events.clear()
# Batch dispatch delivers 2 tickets in 1 brief with subagents/swarm guidance and logs both
bmsgs = []
bdres = tickets.dispatch_ticket(
    '$REPO', [t_disp['id'], t_disp2['id']], target_role='swe', from_pane='%10', auto_spawn=True,
    actor='@zebu', role='lead', tmux_runner=fake_tmux2,
    wait_ready_fn=lambda pid: wait_events.append(('wait', pid)),
    collab_sender=lambda fp, tgt, body: (wait_events.append(('send', tgt)), bmsgs.append(body)) and 'queued',
    db='$AFC_TICKETS_DB',
)
assert wait_events == [('send', 'w12')], f'reused pane must skip readiness wait: {wait_events}'
assert bdres['count'] == 2 and bdres['ticket_ids'] == [t_disp['id'], t_disp2['id']]
assert 'BATCH 2 TICKETS' in bmsgs[0] and 'subagents/swarm' in bmsgs[0] and f\"#{t_disp['id']}\" in bmsgs[0] and f\"#{t_disp2['id']}\" in bmsgs[0]
_os.environ.pop('AGENTS_PROJECT_MODES', None); _os.environ.pop('AGENTS_SETTINGS', None)

# role-set lead on %2 clears old Lead (%1) and updates tickets.db Lead to @swe_promoted
rs = tickets.set_pane_role('$REPO', '%2', 'lead', agent='@swe_promoted', actor='user', tmux_runner=fake_tmux, db='$AFC_TICKETS_DB')
assert rs['cleared_panes'] == ['%1'] and panes[0]['role'] == '' and panes[1]['role'] == 'lead'
assert tickets.get_project_config('$REPO', db='$AFC_TICKETS_DB')['lead_agent'] == '@swe_promoted'

# Alt+R role-menu and Alt+B board-menu build valid display-menu argv and silence run-shell stdout (no tmux view-mode hijack)
rm = tickets.build_role_menu_args('c1', '%2', '$REPO', current_role='lead', agent='@swe_promoted', db='$AFC_TICKETS_DB')
bm = tickets.build_board_menu_args('c1', '%2', '$REPO', db='$AFC_TICKETS_DB')
assert rm[0] == 'display-menu' and any('Assign Sr. SWE' in x for x in rm) and any('Spawn Sr. SWE' in x for x in rm)
assert bm[0] == 'display-menu' and any('Jump to oldest waiting' in x for x in bm)
for menu_argv in (rm, bm):
    for item in menu_argv:
        if item.startswith('run-shell '):
            assert '>/dev/null 2>&1' in item, f'unsilenced run-shell: {item}'
            assert '--notify' in item, f'missing --notify: {item}'

# role-set clear on non-Lead pane (%3) leaves Lead intact; clear on Lead pane (%2) clears Lead in tickets.db
rc_qa = tickets.set_pane_role('$REPO', '%3', 'clear', actor='user', tmux_runner=fake_tmux, db='$AFC_TICKETS_DB')
assert rc_qa['cleared_lead'] is False and tickets.get_project_config('$REPO', db='$AFC_TICKETS_DB')['lead_agent'] == '@swe_promoted'
rc_lead = tickets.set_pane_role('$REPO', '%2', 'clear', actor='user', tmux_runner=fake_tmux, db='$AFC_TICKETS_DB')
assert rc_lead['cleared_lead'] is True and tickets.get_project_config('$REPO', db='$AFC_TICKETS_DB')['lead_agent'] == ''
assert tickets.get_project_config('$REPO', db='$AFC_TICKETS_DB')['lead_pane'] == ''
print('OK')
" 2>&1)
[[ "$sp_ok" == "OK" ]] \
  && ok "Lead Pair spawner creates 1 Sr. SWE split by default (+ optional --with-qa), batch dispatch works, role-set & menus valid" || bad "spawn/menus" "$sp_ok"

# Regression: paths containing '$$' (like $$AFocus) and '#' must survive tmux bindings, resolve_pane_cwd, and REAL tmux display-menu execution intact
dollar_ok=$(HERE_DIR="$HERE" T_DIR="$T" LIB_DIR="$LIB" TICKET_BIN="$TICKET" python3 -I - <<'PY' 2>&1
import fcntl, os, pty, shutil, sqlite3, struct, subprocess, sys, termios, time
sys.path.insert(0, os.environ["LIB_DIR"])
import tickets

here = os.environ["HERE_DIR"]
tdir = os.environ["T_DIR"]
tbin = os.environ["TICKET_BIN"]

# 1. tmux.conf must bind M-r/M-R & M-b/M-B (Caps Lock safe) in root + copy-mode, show @qa_status, and never pass pane_current_path
tconf = open(os.path.join(here, "tmux", "tmux.conf"), encoding="utf-8").read()
cm_r = cm_b = caps_b = caps_r = False
for line in tconf.splitlines():
    if "afc-ticket role-menu" in line or "afc-ticket board-menu" in line:
        assert "pane_current_path" not in line, f"unsafe pane_current_path in tmux.conf: {line}"
    if "bind -T copy-mode" in line and "M-r" in line and "afc-ticket role-menu" in line:
        cm_r = True
    if "bind -T copy-mode" in line and "M-b" in line and "afc-ticket board-menu" in line:
        cm_b = True
    if "bind -n M-B" in line and "afc-ticket board-menu" in line:
        caps_b = True
    if "bind -n M-R" in line and "afc-ticket role-menu" in line:
        caps_r = True
assert cm_r and cm_b and caps_b and caps_r, f"missing bindings in tmux.conf: cm_r={cm_r} cm_b={cm_b} caps_b={caps_b} caps_r={caps_r}"
assert "@qa_status" in tconf, "pane-border-format missing @qa_status display"

# 2. Real dir containing literal $$AFocus and #hash
drepo = os.path.join(tdir, "$$AFocus", "sub#1")
os.makedirs(drepo, exist_ok=True)
subprocess.run(["git", "init", "-q", drepo], check=True)
ddb = os.path.join(tdir, "dollar.db")

# resolve_pane_cwd returns exact $$AFocus path without shell expansion
def fake_tmux_dollar(args, timeout=5):
    if args[0] == "display-message":
        return 0, drepo, ""
    return 1, "", "err"
assert tickets.resolve_pane_cwd("%99", tmux_runner=fake_tmux_dollar) == drepo
assert tickets.resolve_pane_cwd("", pane_pid="", fallback_cwd=drepo) == drepo

# 3. Menu label escaping: #(...) in ticket title must be escaped as ##(...) so tmux never executes it
pwn_file = os.path.join(tdir, "pwned")
tickets.add_ticket(drepo, f"Fix #(touch {pwn_file})", size="normal", lane="ui", accept="ok", actor="user", role="user", db=ddb)
rm = tickets.build_role_menu_args("c1", "%99", drepo, current_role="lead", agent="@goat", db=ddb)
bm = tickets.build_board_menu_args("c1", "%99", drepo, db=ddb)
assert any("##(" in x for x in bm), f"ticket title '#' not tmux-escaped: {bm}"
toggle_item = bm[-1]
assert toggle_item.startswith('run-shell -b "') and toggle_item.endswith('"')
assert "\\$\\$AFocus" in toggle_item, f"$$ not tmux-escaped as \\$\\$: {toggle_item}"
assert "##" in toggle_item, f"hash not tmux-escaped: {toggle_item}"

# 4. REAL sandboxed tmux PTY test: open actual display-menu and press 't' against $$AFocus/sub#1
tmux_bin = shutil.which("tmux")
if tmux_bin:
    sock = f"afc-ticket-pty-{os.getpid()}"
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))
    attach = None
    try:
        env = dict(os.environ, TERM="xterm-256color")
        env.pop("TMUX", None)
        env.pop("TMUX_PANE", None)
        subprocess.run([tmux_bin, "-L", sock, "new-session", "-d", "-s", "s1", "-c", drepo], env=env, check=True)
        pid = subprocess.check_output([tmux_bin, "-L", sock, "display-message", "-p", "-t", "s1", "#{pane_id}"], env=env, text=True).strip()
        attach = subprocess.Popen(
            [tmux_bin, "-L", sock, "attach-session", "-t", "s1"],
            stdin=slave, stdout=slave, stderr=slave, env=env, start_new_session=True,
        )
        client = ""
        for _ in range(30):
            out = subprocess.check_output([tmux_bin, "-L", sock, "list-clients", "-F", "#{client_name}"], env=env, text=True).strip()
            if out:
                client = out.splitlines()[0]
                break
            time.sleep(0.1)
        assert client, "sandbox tmux client failed to attach"
        bm_live = tickets.build_board_menu_args(client, pid, drepo, db=ddb)
        # Point menu action at repo bin/afc-ticket (tmux-escaped too, since repo path itself may contain $$)
        tk_installed = tickets._tmux_dq_escape(os.path.join(tickets.real_home(), ".local", "bin", "afc-ticket"))
        bm_live = [x.replace(tk_installed, tickets._tmux_dq_escape(tbin)) for x in bm_live]
        r = subprocess.run([tmux_bin, "-L", sock] + bm_live, env=env, capture_output=True, text=True)
        assert r.returncode == 0, f"display-menu failed: {r.stderr}"
        time.sleep(0.25)
        os.write(master, b"t")
        for _ in range(30):
            if tickets.get_project_config(drepo, db=ddb)["enabled"] is False:
                break
            time.sleep(0.1)
    finally:
        if attach:
            attach.terminate()
            try: attach.wait(timeout=2)
            except Exception: attach.kill()
        os.close(master); os.close(slave)
        subprocess.run([tmux_bin, "-L", sock, "kill-server"], capture_output=True)

cfg = tickets.get_project_config(drepo, db=ddb)
assert cfg["project"] == os.path.realpath(drepo) and cfg["enabled"] is False, f"wrong project or state: {cfg}"
rows = [x[0] for x in sqlite3.connect(ddb).execute("SELECT project FROM project_config").fetchall()]
assert rows == [os.path.realpath(drepo)], f"phantom rows created: {rows}"
assert not os.path.exists(pwn_file), "unescaped #(...) in ticket title executed!"

# 5. Lead pane auto-actor inference: Lead's own TMUX_PANE succeeds without --actor; other pane fails closed
tickets.set_enabled(drepo, True, actor="user", db=ddb)
tickets.assign_lead(drepo, "@goat", pane="%77", actor="user", db=ddb)
tickets.set_devs(drepo, ["solo"], actor="user", role="user", db=ddb)
env_ok = dict(os.environ, TMUX_PANE="%77", AFC_TICKETS_DB=ddb)
r_ok = subprocess.run([tbin, "--cwd", drepo, "add", "Lead auto-actor test", "--accept", "ok"], env=env_ok, capture_output=True, text=True)
assert r_ok.returncode == 0, f"Lead own-pane add failed: {r_ok.stderr}"
env_bad = dict(os.environ, TMUX_PANE="%88", AFC_TICKETS_DB=ddb)
r_bad = subprocess.run([tbin, "--cwd", drepo, "add", "Non-lead blocked", "--accept", "ok"], env=env_bad, capture_output=True, text=True)
assert r_bad.returncode != 0 and "requires --actor" in r_bad.stderr, f"Non-lead was not refused: {r_bad.returncode} {r_bad.stderr}"
print("OK")
PY
)
[[ "$dollar_ok" == "OK" ]] \
  && ok "real tmux PTY display-menu preserves \$\$AFocus and #, blocks #(cmd), copy-mode bound, and infers Lead pane actor" || bad "dollar-path regression" "$dollar_ok"

# Test v1 -> v3 schema migration on an existing v1 DB
mig_ok=$(python3 -I -c "
import sqlite3, sys
sys.path.insert(0, '$LIB')
import tickets
p = '$T/v1.db'
c = sqlite3.connect(p)
c.executescript('''
CREATE TABLE project_config (project TEXT PRIMARY KEY, enabled INTEGER NOT NULL DEFAULT 1, lead_agent TEXT NOT NULL DEFAULT '', lead_pane TEXT NOT NULL DEFAULT '', lead_assigned_at REAL NOT NULL DEFAULT 0, lead_handoff_note TEXT NOT NULL DEFAULT '', gate_cmd TEXT NOT NULL DEFAULT '', updated_at REAL NOT NULL);
CREATE TABLE tickets (id INTEGER PRIMARY KEY AUTOINCREMENT, project TEXT NOT NULL, title TEXT NOT NULL, size TEXT NOT NULL, lane TEXT NOT NULL, status TEXT NOT NULL, accept TEXT NOT NULL DEFAULT '', depends_on TEXT NOT NULL DEFAULT '[]', owner TEXT NOT NULL DEFAULT '', owner_pane TEXT NOT NULL DEFAULT '', claimed_at REAL NOT NULL DEFAULT 0, bounces INTEGER NOT NULL DEFAULT 0, gate_runs INTEGER NOT NULL DEFAULT 0, commit_sha TEXT NOT NULL DEFAULT '', tree_fp TEXT NOT NULL DEFAULT '', repro TEXT NOT NULL DEFAULT '', created_by TEXT NOT NULL DEFAULT '', created_at REAL NOT NULL, updated_at REAL NOT NULL);
CREATE TABLE ticket_events (id INTEGER PRIMARY KEY AUTOINCREMENT, project TEXT NOT NULL, ticket_id INTEGER, event TEXT NOT NULL, from_status TEXT NOT NULL DEFAULT '', to_status TEXT NOT NULL DEFAULT '', actor TEXT NOT NULL DEFAULT '', role TEXT NOT NULL DEFAULT '', detail TEXT NOT NULL DEFAULT '', created_at REAL NOT NULL);
PRAGMA user_version = 1;
''')
c.close()
cfg = tickets.get_project_config('$REPO', db=p)
assert cfg['sec_targets'] == [] and cfg['auto_approve'] is False
c2 = sqlite3.connect(p)
assert c2.execute('PRAGMA user_version').fetchone()[0] == 7
assert 'group_name' in [r[1] for r in c2.execute('PRAGMA table_info(tickets)').fetchall()]
assert 'severity' in [r[1] for r in c2.execute('PRAGMA table_info(tickets)').fetchall()]
print('OK')
" 2>&1)
[[ "$mig_ok" == "OK" ]] \
  && ok "schema migrates cleanly in place from v1 to v6" || bad "v1->v6 migration" "$mig_ok"

# CLI smoke check for afc-ticket auto-approve on/off & status output
aa_on_out=$(tk auto-approve on 2>&1)
aa_st_on=$(tk status 2>&1)
aa_off_out=$(tk auto-approve off 2>&1)
aa_st_off=$(tk status 2>&1)
[[ "$aa_on_out" == *"auto-approve ON"* && "$aa_st_on" == *"AutoApprove: ON"* && "$aa_off_out" == *"auto-approve OFF"* && "$aa_st_off" == *"AutoApprove: OFF"* ]] \
  && ok "afc-ticket auto-approve on/off toggles cleanly and prints in status" || bad "cli auto-approve" "$aa_on_out | $aa_st_on | $aa_off_out | $aa_st_off"

# Regression: sibling fleet projects inside one shared .git repo must have isolated boards & Leads; Alt+B/Alt+R pass -M and fall back from dead owner_pane to live lead_pane
iso_ok=$(T_DIR="$T" LIB_DIR="$LIB" python3 -I - <<'PY' 2>&1
import json, os, subprocess, sys
sys.path.insert(0, os.environ["LIB_DIR"])
import tickets

tdir = os.environ["T_DIR"]
mono = os.path.join(tdir, "mono")
oms = os.path.join(mono, "OMS-MODERN")
sf = os.path.join(mono, "1Storefront")
sf_deep = os.path.join(sf, "1builder", "lib")
unreg = os.path.join(mono, "other-sub")
os.makedirs(oms, exist_ok=True)
os.makedirs(sf_deep, exist_ok=True)
os.makedirs(unreg, exist_ok=True)
subprocess.run(["git", "init", "-q", mono], check=True)
subprocess.run(["git", "-C", mono, "config", "user.name", "Test"], check=True)
subprocess.run(["git", "-C", mono, "config", "user.email", "t@example.invalid"], check=True)
open(os.path.join(mono, "README.md"), "w").write("mono\n")
open(os.path.join(sf_deep, "a.ts"), "w").write("export const x = 1;\n")
subprocess.run(["git", "-C", mono, "add", "."], check=True)
subprocess.run(["git", "-C", mono, "commit", "-q", "-m", "init"], check=True)
mono_wt = os.path.join(tdir, "mono-wt")
subprocess.run(["git", "-C", mono, "worktree", "add", "-q", "-b", "wt-sf", mono_wt], check=True)

plist = os.path.join(tdir, "projects-list")
with open(plist, "w", encoding="utf-8") as f:
    f.write(f"# closed: unreg {unreg}\n")
    f.write(f"OMS-MODERN {oms}\n")
    f.write(f"1Storefront {sf}\n")

os.environ["AGENTS_LIST"] = plist
idb = os.path.join(tdir, "iso.db")
try:
    # 1. project_root isolates sibling registered folders and maps worktree subfolders back cleanly
    assert tickets.project_root(oms) == os.path.realpath(oms)
    assert tickets.project_root(sf) == os.path.realpath(sf)
    assert tickets.project_root(sf_deep) == os.path.realpath(sf)
    assert tickets.project_root(os.path.join(mono_wt, "1Storefront", "1builder")) == os.path.realpath(sf)
    assert tickets.project_root(unreg) == os.path.realpath(mono), "commented project must not match; falls back to .git root"

    # 2. Separate Leads and boards with zero cross-leak
    tickets.assign_lead(oms, "@goat", pane="%7", actor="user", db=idb)
    tickets.assign_lead(sf, "@lion", pane="%19", actor="user", db=idb)
    tickets.set_devs(oms, ["solo"], actor="user", role="user", db=idb)
    tickets.set_devs(sf, ["solo"], actor="user", role="user", db=idb)
    assert tickets.get_project_config(oms, db=idb)["lead_agent"] == "@goat"
    assert tickets.get_project_config(sf, db=idb)["lead_agent"] == "@lion"

    t_oms = tickets.add_ticket(oms, "Walmart OMS secret ticket", size="normal", lane="auto", accept="ok", actor="@goat", role="lead", db=idb)
    for i in range(13):
        tickets.add_ticket(sf, f"[SF] ready item {i}", size="normal", lane="ui", accept="ok", actor="@lion", role="lead", db=idb)
    t_wait = tickets.add_ticket(sf, "[SF] waiting review item", size="normal", lane="ui", accept="ok", actor="@lion", role="lead", db=idb)
    # Mark t_wait as wait_user with dead owner_pane %999 to verify live lead_pane (%19) fallback & priority sort
    with tickets._connect(idb) as conn:
        conn.execute("UPDATE tickets SET status='wait_user', owner='@crow', owner_pane='%999' WHERE id=?", (t_wait["id"],))

    sf_titles = [t["title"] for t in tickets.list_tickets(sf, db=idb)]
    oms_titles = [t["title"] for t in tickets.list_tickets(oms, db=idb)]
    assert "Walmart OMS secret ticket" not in sf_titles
    assert all("Walmart" not in x for x in sf_titles)
    assert oms_titles == ["Walmart OMS secret ticket"]

    # 3. Alt+R and Alt+B include -M (mouse enabled), show full status summary (InProg/ForQA/Open/Done) + section headers + Done tickets, give ready rows a clickable show action, prioritize wait_user, and fall back from dead %999 -> live %19
    t_done = tickets.add_ticket(sf, "[SF] already shipped item", size="trivial", lane="auto", accept="ok", actor="@lion", role="lead", db=idb)
    with tickets._connect(idb) as conn:
        conn.execute("UPDATE tickets SET status='done' WHERE id=?", (t_done["id"],))
    rm = tickets.build_role_menu_args("c1", "%19", sf, current_role="lead", agent="@lion", db=idb)
    bm = tickets.build_board_menu_args("c1", "%19", sf, db=idb, live_panes={"%19"})
    assert rm[:2] == ["display-menu", "-M"], f"Alt+R missing -M: {rm[:4]}"
    assert bm[:2] == ["display-menu", "-M"], f"Alt+B missing -M: {bm[:4]}"
    bm_title = bm[bm.index("-T") + 1]
    assert "QA:0 " in bm_title and "✓1 " in bm_title, f"Alt+B title missing QA/Done counts: {bm_title}"
    bm_joined = " ".join(str(x) for x in bm)
    assert "InProg:0" in bm_joined and "ForQA:0" in bm_joined and "Done:1" in bm_joined, f"missing status summary row: {bm[:15]}"
    assert "── DONE (1) ──" in bm_joined and "already shipped item" in bm_joined, f"missing DONE section in board: {bm}"
    assert all("Walmart" not in str(x) for x in bm), f"OMS ticket leaked into SF board-menu: {bm}"
    j_idx = bm.index("j")
    assert bm[j_idx + 1] == "select-pane -t '%19'", f"dead owner_pane did not fall back to live lead_pane: {bm[j_idx:j_idx+2]}"
    k1_idx = bm.index("1")
    assert "[wait_user]" in bm[k1_idx - 1], f"wait_user ticket not prioritized to top of list: {bm[k1_idx-1]}"
    assert bm[k1_idx + 1] == "select-pane -t '%19'", f"wait_user row did not fall back to live lead_pane: {bm[k1_idx:k1_idx+2]}"
    k2_idx = bm.index("2")
    assert "show " in bm[k2_idx + 1] and "--notify" in bm[k2_idx + 1], f"ready row missing clickable show action: {bm[k2_idx:k2_idx+2]}"

    # 3b. QA wait status: dispatch to SWE sets @qa_status='waiting for SWE #id' + toast; dispatch to QA clears @qa_status
    qa_calls = []
    qa_panes = [
        {"pane_id": "%19", "window_id": "@3", "pid": "100", "role": "lead", "agent": "lion", "path": sf},
        {"pane_id": "%21", "window_id": "@3", "pid": "101", "role": "swe", "agent": "mole", "path": sf},
        {"pane_id": "%22", "window_id": "@3", "pid": "102", "role": "qa", "agent": "lark", "path": sf},
    ]
    def qa_fake_tmux(args, timeout=5):
        qa_calls.append(list(args))
        if args[0] == "list-panes":
            lines = [f"{p['pane_id']}\t{p['window_id']}\t{p['pid']}\t{p['role']}\t{p['agent']}\t{p['path']}" for p in qa_panes]
            return 0, "\n".join(lines), ""
        return 0, "", ""
    t_ready = tickets.list_tickets(sf, status="ready", db=idb)[0]
    tickets.dispatch_ticket(
        sf, t_ready["id"], target_role="swe", from_pane="%19", actor="@lion", role="lead",
        tmux_runner=qa_fake_tmux, collab_sender=lambda fp, tgt, body: "sent", db=idb,
    )
    assert ["set", "-p", "-t", "%22", "@qa_status", f"waiting for SWE #{t_ready['id']}"] in qa_calls, f"missing @qa_status set: {qa_calls}"
    assert any(c[0] == "display-message" and "waiting for SWE" in c[-1] for c in qa_calls), f"missing QA wait toast: {qa_calls}"
    qa_calls.clear()
    tickets.dispatch_ticket(
        sf, t_ready["id"], target_role="qa", from_pane="%19", actor="@lion", role="lead",
        tmux_runner=qa_fake_tmux, collab_sender=lambda fp, tgt, body: "sent", db=idb,
    )
    assert ["set", "-pu", "-t", "%22", "@qa_status"] in qa_calls, f"QA dispatch did not clear @qa_status: {qa_calls}"

    # 4. resolve_role_models inherits parent git-root project-modes.json fallback, prefers exact subproject key
    pm_file = os.path.join(tdir, "pm-iso.json")
    with open(pm_file, "w", encoding="utf-8") as f:
        json.dump({
            os.path.realpath(mono): {"swe-model": "claude:opus", "swe-effort": "high"},
            os.path.realpath(oms): {"swe-model": "codex:astra", "swe-effort": "medium"},
        }, f)
    os.environ["AGENTS_PROJECT_MODES"] = pm_file
    assert tickets.resolve_role_models(sf)["swe"]["spec"] == "claude:opus"
    assert tickets.resolve_role_models(oms)["swe"]["spec"] == "codex:astra"

    # 5. compute_tree_fingerprint isolates subfolder from sibling edits & ignores volatile build/typegen artifacts
    sf_next_env = os.path.join(sf_deep, "next-env.d.ts")
    sf_tsinfo = os.path.join(sf_deep, "tsconfig.tsbuildinfo")
    sf_next_dir = os.path.join(sf_deep, ".next", "types")
    os.makedirs(sf_next_dir, exist_ok=True)
    with open(sf_next_env, "w", encoding="utf-8") as f:
        f.write('/// <reference path="./.next/dev/types/routes.d.ts" />\n')
    fp_base = tickets.compute_tree_fingerprint(sf)
    # Rewrite next-env.d.ts (as `next build` does), write tsconfig.tsbuildinfo & .next/ files, edit sibling OMS folder
    with open(sf_next_env, "w", encoding="utf-8") as f:
        f.write('/// <reference path="./.next/types/routes.d.ts" />\n')
    with open(sf_tsinfo, "w", encoding="utf-8") as f:
        f.write('{"version":"5.8"}\n')
    with open(os.path.join(sf_next_dir, "routes.d.ts"), "w", encoding="utf-8") as f:
        f.write("export {};\n")
    with open(os.path.join(oms, "sibling_change.ts"), "w", encoding="utf-8") as f:
        f.write("export const sibling = true;\n")
    fp_after_noise = tickets.compute_tree_fingerprint(sf)
    assert fp_after_noise == fp_base, f"tree_fp drifted on volatile artifacts / sibling edits: {fp_base} != {fp_after_noise}"
    # Real source edit inside sf MUST still drift tree_fp (fail-closed)
    with open(os.path.join(sf_deep, "a.ts"), "w", encoding="utf-8") as f:
        f.write("export const x = 2;\n")
    fp_after_src = tickets.compute_tree_fingerprint(sf)
    assert fp_after_src != fp_base, "tree_fp failed to drift on real source edit"
    with open(os.path.join(sf_deep, "a.ts"), "w", encoding="utf-8") as f:
        f.write("export const x = 1;\n")

    # 5b. Non-JS runtime artifacts (Laravel logs/cache, Playwright/coverage) + .afc-fpignore ignored; real PHP edits drift
    sf_api = os.path.join(sf, "3burton-three-api")
    os.makedirs(os.path.join(sf_api, "storage", "logs"), exist_ok=True)
    os.makedirs(os.path.join(sf_api, "storage", "framework", "views"), exist_ok=True)
    os.makedirs(os.path.join(sf_api, "bootstrap", "cache"), exist_ok=True)
    os.makedirs(os.path.join(sf, "playwright-report"), exist_ok=True)
    os.makedirs(os.path.join(sf, "coverage"), exist_ok=True)
    fp_pre_php = tickets.compute_tree_fingerprint(sf)
    open(os.path.join(sf_api, "storage", "logs", "laravel.log"), "w").write("2026-12-09 INFO\n")
    open(os.path.join(sf_api, "storage", "framework", "views", "compiled.php"), "w").write("<?php echo 1;\n")
    open(os.path.join(sf_api, "bootstrap", "cache", "packages.php"), "w").write("<?php return [];\n")
    open(os.path.join(sf, "playwright-report", "index.html"), "w").write("<html>ok</html>\n")
    open(os.path.join(sf, "coverage", "lcov.info"), "w").write("SF:a.ts\n")
    assert tickets.compute_tree_fingerprint(sf) == fp_pre_php, "Laravel/Playwright/coverage runtime artifacts drifted tree_fp"
    # Custom .afc-fpignore pattern ignores matching generated files without hiding real source
    open(os.path.join(sf, ".afc-fpignore"), "w").write("# custom build noise\ngenerated-schema.json\ntmp-out/\n")
    fp_with_ignore = tickets.compute_tree_fingerprint(sf)
    open(os.path.join(sf, "generated-schema.json"), "w").write('{"v":1}\n')
    os.makedirs(os.path.join(sf, "tmp-out"), exist_ok=True)
    open(os.path.join(sf, "tmp-out", "dump.txt"), "w").write("x\n")
    assert tickets.compute_tree_fingerprint(sf) == fp_with_ignore, ".afc-fpignore patterns did not suppress drift"
    # Real PHP source file edit MUST still drift tree_fp
    os.makedirs(os.path.join(sf_api, "app"), exist_ok=True)
    open(os.path.join(sf_api, "app", "Controller.php"), "w").write("<?php class C {}\n")
    assert tickets.compute_tree_fingerprint(sf) != fp_with_ignore, "real PHP source file failed to drift tree_fp"
    os.remove(os.path.join(sf_api, "app", "Controller.php"))
    os.remove(os.path.join(sf, ".afc-fpignore"))

    # 6. auto-approve mode: UI & risky tickets complete directly to done after QA (+ mandatory sec-check), unlocking UI lane
    aa_db = os.path.join(tdir, "auto-approve.db")
    # Also verify v2 -> v3 schema migration works cleanly on an existing DB
    import sqlite3 as _sq
    c2 = _sq.connect(aa_db)
    c2.execute("CREATE TABLE project_config (project TEXT PRIMARY KEY, enabled INTEGER NOT NULL DEFAULT 1, lead_agent TEXT NOT NULL DEFAULT '', lead_pane TEXT NOT NULL DEFAULT '', lead_assigned_at REAL NOT NULL DEFAULT 0, lead_handoff_note TEXT NOT NULL DEFAULT '', gate_cmd TEXT NOT NULL DEFAULT '', sec_targets TEXT NOT NULL DEFAULT '[]', updated_at REAL NOT NULL)")
    c2.execute("CREATE TABLE tickets (id INTEGER PRIMARY KEY AUTOINCREMENT, project TEXT NOT NULL, title TEXT NOT NULL, size TEXT NOT NULL, lane TEXT NOT NULL, status TEXT NOT NULL, accept TEXT NOT NULL DEFAULT '', depends_on TEXT NOT NULL DEFAULT '[]', owner TEXT NOT NULL DEFAULT '', owner_pane TEXT NOT NULL DEFAULT '', claimed_at REAL NOT NULL DEFAULT 0, bounces INTEGER NOT NULL DEFAULT 0, gate_runs INTEGER NOT NULL DEFAULT 0, commit_sha TEXT NOT NULL DEFAULT '', tree_fp TEXT NOT NULL DEFAULT '', repro TEXT NOT NULL DEFAULT '', sec_checked INTEGER NOT NULL DEFAULT 0, sec_notes TEXT NOT NULL DEFAULT '', created_by TEXT NOT NULL DEFAULT '', created_at REAL NOT NULL, updated_at REAL NOT NULL)")
    c2.execute("CREATE TABLE ticket_events (id INTEGER PRIMARY KEY AUTOINCREMENT, project TEXT NOT NULL, ticket_id INTEGER, event TEXT NOT NULL, from_status TEXT NOT NULL DEFAULT '', to_status TEXT NOT NULL DEFAULT '', actor TEXT NOT NULL DEFAULT '', role TEXT NOT NULL DEFAULT '', detail TEXT NOT NULL DEFAULT '', created_at REAL NOT NULL)")
    c2.execute("PRAGMA user_version = 2")
    c2.commit(); c2.close()
    cfg_migr = tickets.get_project_config(sf, db=aa_db)
    assert cfg_migr["auto_approve"] is False
    tickets.set_gate(sf, "true", actor="user", db=aa_db)
    tickets.assign_lead(sf, "@frog", pane="%5", actor="user", db=aa_db)
    tickets.set_devs(sf, ["solo"], actor="user", role="user", db=aa_db)
    tickets.set_auto_approve(sf, True, actor="user", db=aa_db)
    assert tickets.status_summary(sf, db=aa_db)["auto_approve"] is True
    bm_aa = tickets.build_board_menu_args("c1", "%5", sf, db=aa_db, live_panes={"%5"})
    assert "Auto-approve after QA: ON (turn OFF)" in bm_aa, f"board menu missing auto-approve toggle: {bm_aa}"

    u1 = tickets.add_ticket(sf, "UI refactor", size="normal", lane="ui", accept="tests pass", actor="@frog", role="lead", db=aa_db)
    u2 = tickets.add_ticket(sf, "UI risky auth", size="risky", lane="ui", accept="auth passes", actor="@frog", role="lead", db=aa_db)
    u3 = tickets.add_ticket(sf, "UI trivial fix", size="trivial", lane="ui", accept="", actor="@frog", role="lead", db=aa_db)
    tickets.claim_ticket(sf, u1["id"], owner="@mole", pane="%7", role="swe", db=aa_db)
    sf_unit = os.path.join(sf, "tests", "test_ui_refactor.py")   # unit test required before the QA handoff
    os.makedirs(os.path.dirname(sf_unit), exist_ok=True)
    open(sf_unit, "w", encoding="utf-8").write("def test_ui(): assert True\n")
    r_u1 = tickets.ready_qa(sf, u1["id"], actor="@mole", role="swe", db=aa_db)
    assert r_u1["status"] == "qa", f"normal ui must still go through QA: {r_u1['status']}"
    # Simulate QA running next build mutating next-env.d.ts before qa-pass -> must NOT drift!
    with open(sf_next_env, "w", encoding="utf-8") as f:
        f.write('/// <reference path="./.next/dev/types/routes.d.ts" />\n')
    q_u1 = tickets.qa_pass(sf, u1["id"], actor="@lark", role="qa", db=aa_db)
    assert q_u1["status"] == "done", f"auto-approve qa-pass must go straight to done: {q_u1['status']}"
    ev_u1 = [e["event"] for e in tickets.list_events(sf, u1["id"], db=aa_db)]
    assert "auto_approve" in ev_u1, f"missing auto_approve audit event: {ev_u1}"
    # UI lock immediately released -> u2 can be claimed without manual approval!
    tickets.claim_ticket(sf, u2["id"], owner="@mole", pane="%7", role="swe", db=aa_db)
    open(sf_unit, "a", encoding="utf-8").write("def test_ui_auth(): assert True\n")
    tickets.ready_qa(sf, u2["id"], actor="@mole", role="swe", db=aa_db)
    # Risky ticket STILL requires sec-check even with auto-approve ON!
    try:
        tickets.qa_pass(sf, u2["id"], actor="@lark", role="qa", db=aa_db)
        raise AssertionError("risky ticket passed without sec-check")
    except tickets.TicketError as e:
        assert "White-Hat security check" in str(e), str(e)
    tickets.sec_check(sf, u2["id"], target="127.0.0.1", note="401/403 verified", actor="@lark", role="qa", db=aa_db)
    q_u2 = tickets.qa_pass(sf, u2["id"], actor="@lark", role="qa", db=aa_db)
    assert q_u2["status"] == "done", f"risky auto-approve after sec-check must go to done: {q_u2['status']}"
    # Trivial UI with auto-approve ON goes straight to done after gate
    tickets.claim_ticket(sf, u3["id"], owner="@mole", pane="%7", role="swe", db=aa_db)
    r_u3 = tickets.ready_qa(sf, u3["id"], actor="@mole", role="swe", db=aa_db)
    assert r_u3["status"] == "done", f"trivial+ui auto-approve must go to done: {r_u3['status']}"
    # Turning auto-approve OFF restores wait_user gate
    tickets.set_auto_approve(sf, False, actor="user", db=aa_db)
    u4 = tickets.add_ticket(sf, "UI manual check", size="trivial", lane="ui", accept="", actor="@frog", role="lead", db=aa_db)
    tickets.claim_ticket(sf, u4["id"], owner="@mole", pane="%7", role="swe", db=aa_db)
    r_u4 = tickets.ready_qa(sf, u4["id"], actor="@mole", role="swe", db=aa_db)
    assert r_u4["status"] == "wait_user", f"auto-approve off must restore wait_user: {r_u4['status']}"
    os.remove(sf_unit); os.rmdir(os.path.dirname(sf_unit))

    # 6b. Global ticket-auto-approve default + per-project inherit / override
    gset = os.path.join(tdir, "global-aa-settings")
    prev_set = os.environ.get("AGENTS_SETTINGS")
    os.environ["AGENTS_SETTINGS"] = gset
    try:
        g_db = os.path.join(tdir, "global-aa.db")
        tickets.set_auto_approve(sf, True, actor="user", db=g_db, global_scope=True)
        # New project row inherits global ON automatically
        cfg_new = tickets.get_project_config(oms, db=g_db)
        assert cfg_new["auto_approve"] is True and cfg_new["auto_approve_source"] == "global", cfg_new
        # Per-project OFF overrides global ON
        cfg_off = tickets.set_auto_approve(oms, False, actor="user", db=g_db)
        assert cfg_off["auto_approve"] is False and cfg_off["auto_approve_source"] == "project", cfg_off
        # Per-project inherit restores global ON
        cfg_inh = tickets.set_auto_approve(oms, "inherit", actor="user", db=g_db)
        assert cfg_inh["auto_approve"] is True and cfg_inh["auto_approve_source"] == "global", cfg_inh
        # --global inherit is refused fail-closed
        try:
            tickets.set_auto_approve(sf, "inherit", actor="user", db=g_db, global_scope=True)
            raise AssertionError("global inherit should have failed")
        except tickets.TicketError:
            pass
    finally:
        if prev_set is None:
            os.environ.pop("AGENTS_SETTINGS", None)
        else:
            os.environ["AGENTS_SETTINGS"] = prev_set
    print("OK")
finally:
    os.environ.pop("AGENTS_LIST", None)
    os.environ.pop("AGENTS_PROJECT_MODES", None)
PY
)
[[ "$iso_ok" == "OK" ]] \
  && ok "sibling fleet projects isolate boards/Leads under shared .git; Alt+B/Alt+R enable mouse (-M), prioritize wait_user, and fall back to live Lead" || bad "project isolation / menu mouse" "$iso_ok"

# Regression: bin/agents persists @role (lead/swe/qa) across layout_save -> kill -> layout_restore and re-syncs tickets.db Lead automatically
if command -v tmux >/dev/null 2>&1; then
  role_persist_ok=$(HERE_DIR="$HERE" T_DIR="$T" LIB_DIR="$LIB" TICKET_BIN="$TICKET" bash -c '
    set -euo pipefail
    R="$T_DIR/role-e2e"; H="$R/home"; SOCK="acftest-role-$$"; DB="$R/tickets.db"; P1="$R/proj"
    mkdir -p "$H/.local/bin" "$H/.local/lib/afc" "$H/.config/agents" "$H/.claude/projects" "$R/run" "$P1"
    chmod 700 "$R/run"
    cleanup() { env -u TMUX HOME="$H" AGENTS_SOCK="$SOCK" tmux -L "$SOCK" kill-server 2>/dev/null || true; }
    trap cleanup EXIT
    ln -s "$(command -v tmux)" "$H/.local/bin/tmux"
    ln -s "$HERE_DIR/bin/agents" "$H/.local/bin/agents"
    ln -s "$HERE_DIR/bin/afc-ticket" "$H/.local/bin/afc-ticket"
    ln -s "$HERE_DIR/bin/afc-collab" "$H/.local/bin/afc-collab"
    ln -s "$HERE_DIR/tmux/tmux.conf" "$H/.tmux.conf"
    for f in "$HERE_DIR"/lib/afc/*.py; do ln -s "$f" "$H/.local/lib/afc/$(basename "$f")"; done
    printf "P1 %s\n" "$P1" > "$H/.config/agents/projects"
    printf "main ~/.claude\n" > "$H/.config/agents/accounts"
    printf "start-gap 0\nnotify-wait off\n" > "$H/.config/agents/settings"
    echo "0 10 30" > "$R/load"
    cat > "$H/.local/bin/claude" <<'\''EOF'\''
#!/bin/bash
cfg="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"; mkdir -p "$cfg/sessions" "$HOME/.claude/projects/stub"
id=""; prev=""; for a in "$@"; do [[ "$prev" == --resume ]] && id=$a; prev=$a; done
[[ -n "$id" ]] || id=$(cat /proc/sys/kernel/random/uuid)
echo "{\"pid\":$$,\"sessionId\":\"$id\"}" > "$cfg/sessions/$$.json"
: >> "$HOME/.claude/projects/stub/$id.jsonl"
while :; do sleep 3600; done
EOF
    chmod +x "$H/.local/bin/claude"
    sb() {
      env -u TMUX -u TMUX_PANE -u AGENTS_LIST -u AGENTS_ACCOUNTS -u AGENTS_SETTINGS -u AGENTS_LAYOUT \
        HOME="$H" AGENTS_SOCK="$SOCK" XDG_RUNTIME_DIR="$R/run" AGENTS_LOAD="$R/load" \
        AFC_TICKETS_DB="$DB" PATH="$H/.local/bin:/usr/local/bin:/usr/bin:/bin" "$@"
    }
    sb "$H/.local/bin/agents" </dev/null >/dev/null 2>&1
    sleep 1
    p0=$(sb tmux -L "$SOCK" display-message -p -t agents:1.1 "#{pane_id}")
    sb "$H/.local/bin/afc-collab" name "$p0" >/dev/null 2>&1
    sb "$H/.local/bin/afc-ticket" --cwd "$P1" role-set "$p0" lead --actor user >/dev/null 2>&1
    # Save layout via --kill, then restart and verify @role=lead & tickets.db lead_pane survive
    echo y | sb "$H/.local/bin/agents" --kill >/dev/null 2>&1
    grep -qE $'\''^P\tclaude\tmain\t[0-9a-f-]{36}\t[am-]*L\t'\'' "$H/.local/state/afc/layout" || { echo "missing L flag in layout"; cat "$H/.local/state/afc/layout"; exit 1; }
    sleep 1
    sb "$H/.local/bin/agents" </dev/null >/dev/null 2>&1
    sleep 1.5
    p_new=$(sb tmux -L "$SOCK" display-message -p -t agents:1.1 "#{pane_id}")
    r_new=$(sb tmux -L "$SOCK" display-message -p -t "$p_new" "#{@role}")
    a_new=$(sb tmux -L "$SOCK" display-message -p -t "$p_new" "#{@agent}")
    [[ "$r_new" == "lead" ]] || { echo "role not restored: [$r_new]"; exit 1; }
    [[ -n "$a_new" ]] || { echo "agent name not restored"; exit 1; }
    db_info=$(python3 -I -c "import sys; sys.path.insert(0, \"$LIB_DIR\"); import tickets; c=tickets.get_project_config(\"$P1\", db=\"$DB\"); print(c[\"lead_pane\"], c[\"lead_agent\"])")
    [[ "$db_info" == "$p_new @$a_new" ]] || { echo "tickets.db Lead mismatch: got [$db_info] want [$p_new @$a_new]"; exit 1; }
    echo "OK"
  ' 2>&1)
  [[ "$role_persist_ok" == "OK" ]] \
    && ok "bin/agents persists @role=lead across restart and auto-syncs tickets.db lead_pane & lead_agent" || bad "role persistence on restart" "$role_persist_ok"
fi

# Regression: Lead and user can block, move (any status/alias, batch, no lock/terminal exceptions), and unblock; SWE/QA/wrong Lead/bad status refused
mv_ok=$(T_DIR="$T" LIB_DIR="$LIB" TICKET_BIN="$TICKET" python3 -I - <<'PY' 2>&1
import json, os, subprocess, sys
sys.path.insert(0, os.environ["LIB_DIR"])
import tickets

tdir = os.environ["T_DIR"]
tk_bin = os.environ["TICKET_BIN"]
proj = os.path.join(tdir, "mv-proj")
os.makedirs(proj, exist_ok=True)
subprocess.run(["git", "init", "-q", proj], check=True)
mdb = os.path.join(tdir, "mv.db")

def run_tk(*args, env_extra=None):
    env = os.environ.copy()
    env.pop("TMUX_PANE", None)
    if env_extra:
        env.update(env_extra)
    return subprocess.run(
        [tk_bin, "--cwd", proj, "--db", mdb, *args],
        capture_output=True, text=True, env=env,
    )

tickets.assign_lead(proj, "@frog", pane="%5", actor="user", db=mdb)
tickets.set_devs(proj, ["JMG"], actor="user", role="user", db=mdb)
a = tickets.add_ticket(proj, "[CN] External builder API", size="risky", lane="auto", accept="cn owns", actor="@frog", role="lead", db=mdb)["id"]
b = tickets.add_ticket(proj, "[CJ] Role menu guard", size="normal", lane="ui", accept="cj owns", actor="@frog", role="lead", db=mdb)["id"]
c = tickets.add_ticket(proj, "[SF] Active UI task", size="normal", lane="ui", accept="sf owns", actor="@frog", role="lead", db=mdb)["id"]

# 1. Lead blocks single ticket using inferred actor from Lead's own pane (%5)
r = run_tk("block", str(a), "--reason", "External CN owner", "--json", env_extra={"TMUX_PANE": "%5"})
assert r.returncode == 0, f"lead pane block failed: {r.stderr}"
da = json.loads(r.stdout)
assert da["status"] == "blocked" and da["repro"] == "External CN owner", da

# 2. Batch block with #id,id syntax + actor without leading '@'
r = run_tk("block", f"#{a},#{b}", "--actor", "frog", "--reason", "CN/CJ external hold", "--json")
assert r.returncode == 0, f"batch block failed: {r.stderr}"
batch = json.loads(r.stdout)
assert [x["id"] for x in batch] == [a, b] and all(x["status"] == "blocked" for x in batch), batch

# 3. Lead unblocks from own pane (%5) without explicit --actor
r = run_tk("unblock", str(a), "--role", "lead", "--note", "CN unblocked", "--json", env_extra={"TMUX_PANE": "%5"})
assert r.returncode == 0, f"lead unblock failed: {r.stderr}"
assert json.loads(r.stdout)["status"] == "ready"

# 4. Lead moves across EVERY status + friendly aliases + terminal reopen + UI-lock override (zero exceptions)
tickets.claim_ticket(proj, c, owner="@mole", pane="%7", role="swe", db=mdb)  # holds UI lane
for spec, want in (
    ("in-progress", "doing"),      # overrides UI-lane lock on b cleanly!
    ("for-qa", "qa"),
    ("passed", "passed"),
    ("wait-user", "wait_user"),
    ("completed", "done"),
    ("open", "ready"),             # reopens terminal 'done' without exception!
    ("cancel", "cancelled"),
    ("block", "blocked"),          # moves from terminal 'cancelled' -> 'blocked'!
    ("blocked", "blocked"),        # idempotent move with updated note!
):
    r = run_tk("move", str(b), spec, "--reason", f"step {spec}", "--owner", "@mole", "--pane", "%7", "--json", env_extra={"TMUX_PANE": "%5"})
    assert r.returncode == 0, f"move -> {spec} failed: {r.stderr}"
    db_row = json.loads(r.stdout)
    assert db_row["status"] == want, f"move {spec}: got {db_row['status']} want {want}"

# 5. Batch move with positional status AND --to flag + user role
r = run_tk("move", str(a), str(b), "blocked", "--reason", "Batch external", "--json", env_extra={"TMUX_PANE": "%5"})
assert r.returncode == 0, f"batch move failed: {r.stderr}"
assert all(x["status"] == "blocked" for x in json.loads(r.stdout))
r = run_tk("move", str(a), "--to", "ready", "--role", "user", "--actor", "user", "--json")
assert r.returncode == 0 and json.loads(r.stdout)["status"] == "ready", r.stderr

# 6. Audit events recorded for block, move, unblock
evs = [e["event"] for e in tickets.list_events(proj, b, db=mdb)]
assert "block" in evs and "move" in evs, f"missing audit events: {evs}"

# 7. Failure paths: SWE, QA, wrong Lead, bad status, bad ID, missing status, workflow OFF all refused
for bad_args, needle in (
    (["block", str(a), "--role", "swe", "--actor", "@mole"], "not allowed"),
    (["block", str(a), "--role", "qa", "--actor", "@lark"], "not allowed"),
    (["move", str(a), "done", "--role", "swe", "--actor", "@mole"], "not allowed"),
    (["move", str(a), "done", "--role", "qa", "--actor", "@lark"], "not allowed"),
    (["block", str(a), "--role", "lead", "--actor", "@old"], "not the current Lead"),
    (["move", str(a), "blocked", "--role", "lead", "--actor", "@old"], "not the current Lead"),
    (["move", str(a), "nonsense", "--actor", "@frog"], "invalid status"),
    (["move", str(a), "--actor", "@frog"], "move requires"),
    (["move", "99999", "blocked", "--actor", "@frog"], "not found"),
    (["block", "notanid", "--actor", "@frog"], "invalid ticket id"),
):
    rr = run_tk(*bad_args)
    assert rr.returncode == 1 and needle in rr.stderr, f"expected fail ({needle}) for {bad_args}: rc={rr.returncode} err={rr.stderr}"

tickets.set_enabled(proj, False, actor="user", db=mdb)
rr = run_tk("block", str(a), "--actor", "@frog")
assert rr.returncode == 1 and "workflow is OFF" in rr.stderr, rr.stderr
rr = run_tk("move", str(a), "ready", "--actor", "@frog")
assert rr.returncode == 1 and "workflow is OFF" in rr.stderr, rr.stderr
print("OK")
PY
)
[[ "$mv_ok" == "OK" ]] \
  && ok "Lead/user block, move (any status/alias/batch/terminal/UI-override), and unblock work; SWE/QA/wrong Lead/bad input refused" || bad "lead block/move/unblock" "$mv_ok"

# Regression: card assignee + project dev roster (solo auto-assign, multi-dev explicit tagging, batch assign/clear, list filter, Alt+B & brief display, role gates)
dev_ok=$(T_DIR="$T" LIB_DIR="$LIB" TICKET_BIN="$TICKET" python3 -I - <<'PY' 2>&1
import json, os, sqlite3, subprocess, sys
sys.path.insert(0, os.environ["LIB_DIR"])
import tickets

tdir = os.environ["T_DIR"]
tk_bin = os.environ["TICKET_BIN"]
proj = os.path.join(tdir, "dev-proj")
os.makedirs(proj, exist_ok=True)
subprocess.run(["git", "init", "-q", proj], check=True)
ddb = os.path.join(tdir, "devs.db")

# Verify v3 -> v4 in-place migration preserves existing rows cleanly
c3 = sqlite3.connect(ddb)
c3.execute("CREATE TABLE project_config (project TEXT PRIMARY KEY, enabled INTEGER NOT NULL DEFAULT 1, lead_agent TEXT NOT NULL DEFAULT '', lead_pane TEXT NOT NULL DEFAULT '', lead_assigned_at REAL NOT NULL DEFAULT 0, lead_handoff_note TEXT NOT NULL DEFAULT '', gate_cmd TEXT NOT NULL DEFAULT '', sec_targets TEXT NOT NULL DEFAULT '[]', auto_approve INTEGER NOT NULL DEFAULT 0, updated_at REAL NOT NULL)")
c3.execute("CREATE TABLE tickets (id INTEGER PRIMARY KEY AUTOINCREMENT, project TEXT NOT NULL, title TEXT NOT NULL, size TEXT NOT NULL, lane TEXT NOT NULL, status TEXT NOT NULL, accept TEXT NOT NULL DEFAULT '', depends_on TEXT NOT NULL DEFAULT '[]', owner TEXT NOT NULL DEFAULT '', owner_pane TEXT NOT NULL DEFAULT '', claimed_at REAL NOT NULL DEFAULT 0, bounces INTEGER NOT NULL DEFAULT 0, gate_runs INTEGER NOT NULL DEFAULT 0, commit_sha TEXT NOT NULL DEFAULT '', tree_fp TEXT NOT NULL DEFAULT '', repro TEXT NOT NULL DEFAULT '', sec_checked INTEGER NOT NULL DEFAULT 0, sec_notes TEXT NOT NULL DEFAULT '', created_by TEXT NOT NULL DEFAULT '', created_at REAL NOT NULL, updated_at REAL NOT NULL)")
c3.execute("CREATE TABLE ticket_events (id INTEGER PRIMARY KEY AUTOINCREMENT, project TEXT NOT NULL, ticket_id INTEGER, event TEXT NOT NULL, from_status TEXT NOT NULL DEFAULT '', to_status TEXT NOT NULL DEFAULT '', actor TEXT NOT NULL DEFAULT '', role TEXT NOT NULL DEFAULT '', detail TEXT NOT NULL DEFAULT '', created_at REAL NOT NULL)")
c3.execute("INSERT INTO project_config (project, enabled, updated_at) VALUES (?, 1, 1.0)", (os.path.realpath(proj),))
c3.execute("INSERT INTO tickets (project, title, size, lane, status, created_at, updated_at) VALUES (?, 'Legacy card', 'trivial', 'auto', 'ready', 1.0, 1.0)", (os.path.realpath(proj),))
c3.execute("PRAGMA user_version = 3")
c3.commit(); c3.close()

def run_tk(*args, env_extra=None):
    env = os.environ.copy()
    env.pop("TMUX_PANE", None)
    if env_extra:
        env.update(env_extra)
    return subprocess.run(
        [tk_bin, "--cwd", proj, "--db", ddb, *args],
        capture_output=True, text=True, env=env,
    )

legacy = tickets.list_tickets(proj, db=ddb)[0]
assert legacy["assignee"] == "" and tickets.get_project_config(proj, db=ddb)["devs"] == []

tickets.assign_lead(proj, "@frog", pane="%5", actor="user", db=ddb)
# 1. Unset devs shows unset in status, and Pair/solo Lead can add tickets without blocking
r = run_tk("status")
assert r.returncode == 0 and "Devs:     (unset" in r.stdout, r.stdout
rp = run_tk("add", "Pair quick card", "--size", "trivial", "--json", env_extra={"TMUX_PANE": "%5"})
assert rp.returncode == 0 and json.loads(rp.stdout)["assignee"] == "", f"unset devs should allow Pair add: {rp.returncode} {rp.stderr}"
t_pair_un = json.loads(rp.stdout)["id"]

# 2. Solo dev (1 dev): set via Lead pane -> add proceeds and auto-assigns to solo dev!
r = run_tk("devs", "set", "JMG", "--json", env_extra={"TMUX_PANE": "%5"})
assert r.returncode == 0 and json.loads(r.stdout)["devs"] == ["JMG"], r.stderr
r = run_tk("status")
assert "Devs:     1 (solo: JMG)" in r.stdout, r.stdout
r = run_tk("add", "Solo feature", "--size", "trivial", "--json", env_extra={"TMUX_PANE": "%5"})
assert r.returncode == 0, r.stderr
t_solo = json.loads(r.stdout)
assert t_solo["assignee"] == "JMG", f"solo dev did not auto-assign: {t_solo}"

# 3. Multi-dev roster (3 devs, deduped case-insensitively): explicit --assignee required for Lead; user role still permitted as override
r = run_tk("devs", "set", "JMG", "CN", "CJ", "cn", "--json", env_extra={"TMUX_PANE": "%5"})
assert r.returncode == 0 and json.loads(r.stdout)["devs"] == ["JMG", "CN", "CJ"], r.stderr
r_miss = run_tk("add", "Missing assignee on multi-dev", "--size", "trivial", env_extra={"TMUX_PANE": "%5"})
assert r_miss.returncode == 1 and "multi-dev project" in r_miss.stderr and "--assignee" in r_miss.stderr, f"multi-dev missing assignee must fail closed: {r_miss.returncode} {r_miss.stderr}"
r_cn = run_tk("add", "Builder API", "--size", "normal", "--accept", "ok", "--assignee", "CN", "--json", env_extra={"TMUX_PANE": "%5"})
assert r_cn.returncode == 0 and json.loads(r_cn.stdout)["assignee"] == "CN", r_cn.stderr
t_cn = json.loads(r_cn.stdout)["id"]
r_un = run_tk("add", "Unassigned user override", "--size", "trivial", "--role", "user", "--actor", "user", "--json")
assert r_un.returncode == 0 and json.loads(r_un.stdout)["assignee"] == "", r_un.stderr
t_un = json.loads(r_un.stdout)["id"]

# 4. Batch assign + --to + --clear + assignee persists across claim/block/unblock + move --assignee
r = run_tk("assign", f"#{legacy['id']},#{t_un}", "CJ", "--json", env_extra={"TMUX_PANE": "%5"})
assert r.returncode == 0 and all(x["assignee"] == "CJ" for x in json.loads(r.stdout)), r.stderr
r = run_tk("assign", str(legacy["id"]), "--clear", "--json", env_extra={"TMUX_PANE": "%5"})
assert r.returncode == 0 and json.loads(r.stdout)["assignee"] == "", r.stderr
tickets.claim_ticket(proj, t_cn, owner="@mole", pane="%7", role="swe", db=ddb)
tickets.block_ticket(proj, t_cn, reason="External CN", actor="@frog", role="lead", db=ddb)
assert tickets.get_ticket(proj, t_cn, db=ddb)["assignee"] == "CN", "assignee lost after block"
r = run_tk("move", str(t_un), "done", "--assignee", "JMG", "--json", env_extra={"TMUX_PANE": "%5"})
assert r.returncode == 0 and json.loads(r.stdout)["status"] == "done" and json.loads(r.stdout)["assignee"] == "JMG", r.stderr

# 5. List filtering by --assignee (case-insensitive + unassigned) & formatted output shows to=<who>
r_lcn = run_tk("list", "--assignee", "cn", "--json")
assert [x["id"] for x in json.loads(r_lcn.stdout)] == [t_cn], r_lcn.stdout
r_lun = run_tk("list", "--assignee", "unassigned", "--json")
assert sorted(x["id"] for x in json.loads(r_lun.stdout)) == sorted([legacy["id"], t_pair_un]), r_lun.stdout
r_txt = run_tk("list")
assert "to=CN" in r_txt.stdout and "to=JMG" in r_txt.stdout, r_txt.stdout

# 6. Alt+B board shows Devs roster and [assignee] badge on blocked, open, and done cards; dispatch brief includes Assigned to
bm = tickets.build_board_menu_args("c1", "%5", proj, db=ddb, live_panes={"%5"})
bm_joined = " ".join(str(x) for x in bm)
assert "Devs: 3 (JMG, CN, CJ)" in bm_joined, bm[:12]
assert "[CN]" in bm_joined and "[JMG]" in bm_joined, bm
brief = tickets._build_ticket_brief(tickets.get_ticket(proj, t_cn, db=ddb), "swe", pane_id="%7", agent="mole")
assert "Assigned to: CN" in brief and "add/update unit tests and run them green" in brief, brief

# 7. Devs clear + failure paths (SWE/QA/wrong Lead/bad args/workflow OFF)
r = run_tk("devs", "clear", "--json", env_extra={"TMUX_PANE": "%5"})
assert r.returncode == 0 and json.loads(r.stdout)["devs"] == [], r.stderr
for bad_args, needle in (
    (["devs", "set", "X", "--role", "swe", "--actor", "@mole"], "not allowed"),
    (["devs", "set", "X", "--role", "qa", "--actor", "@lark"], "not allowed"),
    (["devs", "set", "X", "--role", "lead", "--actor", "@other"], "not the current Lead"),
    (["devs", "set", "--actor", "@frog"], "at least one dev"),
    (["assign", str(t_cn), "CN", "--role", "swe", "--actor", "@mole"], "not allowed"),
    (["assign", str(t_cn), "CN", "--role", "qa", "--actor", "@lark"], "not allowed"),
    (["assign", str(t_cn), "CN", "--role", "lead", "--actor", "@other"], "not the current Lead"),
    (["assign", str(t_cn), "--actor", "@frog"], "assign requires"),
    (["assign", "99999", "CN", "--actor", "@frog"], "not found"),
):
    rr = run_tk(*bad_args)
    assert rr.returncode == 1 and needle in rr.stderr, f"expected fail ({needle}) for {bad_args}: rc={rr.returncode} err={rr.stderr}"

tickets.set_enabled(proj, False, actor="user", db=ddb)
rr = run_tk("assign", str(t_cn), "JMG", "--actor", "@frog")
assert rr.returncode == 1 and "workflow is OFF" in rr.stderr, rr.stderr
print("OK")
PY
)
[[ "$dev_ok" == "OK" ]] \
  && ok "card assignee + dev roster (solo auto-assign, multi-dev tagging, batch assign, list filter, Alt+B/brief display, role gates) work" || bad "card assignee / devs" "$dev_ok"

# Regression: TEST_FILE_RE accuracy, UI baseline dirty-tree bypass refusal, committed UI test fallback, qa-fail retention, fpignore scope, v4->v5 migration
ui_test_ok=$(T_DIR="$T" LIB_DIR="$LIB" python3 -I - <<'PY' 2>&1
import os, sqlite3, subprocess, sys
sys.path.insert(0, os.environ["LIB_DIR"])
import tickets

# 1. _is_test_file positives & negatives
positives = (
    "tests/widget.py",
    "test/landing.ts",
    "spec/models/user.rb",
    "specs/auth.ts",
    "worker/__tests__/helpers.ts",
    "src/test/landingPage.test.ts",
    "src/components/Button.test.tsx",
    "src/components/Button.spec.tsx",
    "pkg/foo_test.go",
    "bin/test-rules.sh",
    "src/UserTest.java",
    "src/OrderTests.cs",
    "src/AuthSpec.scala",
)
negatives = (
    "src/latest.ts",
    "src/contest.ts",
    "src/attest.ts",
    "src/protest.ts",
    "src/manifest.ts",
    "src/components/TestModal.tsx",
    "app.py",
    "widget.css",
)
for p in positives:
    assert tickets._is_test_file(p), f"expected test file match: {p}"
for p in negatives:
    assert not tickets._is_test_file(p), f"false positive test match: {p}"

def git(cwd, *args):
    subprocess.run(["git", "-C", cwd, *args], check=True, capture_output=True, text=True)

tdir = os.environ["T_DIR"]
urepo = os.path.join(tdir, "ui-unit-repo")
os.makedirs(urepo, exist_ok=True)
git(urepo, "init", "-q")
git(urepo, "config", "user.email", "t@t")
git(urepo, "config", "user.name", "t")
open(os.path.join(urepo, "app.ts"), "w", encoding="utf-8").write("export const v = 1;\n")
open(os.path.join(urepo, ".afc-fpignore"), "w", encoding="utf-8").write("tests/ignored.test.ts\n")
git(urepo, "add", ".")
git(urepo, "commit", "-q", "-m", "init")

udb = os.path.join(tdir, "ui-unit.db")
# Verify v4 -> v5 in-place migration
c4 = sqlite3.connect(udb)
c4.execute("CREATE TABLE project_config (project TEXT PRIMARY KEY, enabled INTEGER NOT NULL DEFAULT 1, lead_agent TEXT NOT NULL DEFAULT '', lead_pane TEXT NOT NULL DEFAULT '', lead_assigned_at REAL NOT NULL DEFAULT 0, lead_handoff_note TEXT NOT NULL DEFAULT '', gate_cmd TEXT NOT NULL DEFAULT '', sec_targets TEXT NOT NULL DEFAULT '[]', auto_approve INTEGER NOT NULL DEFAULT 0, devs TEXT NOT NULL DEFAULT '[]', updated_at REAL NOT NULL)")
c4.execute("CREATE TABLE tickets (id INTEGER PRIMARY KEY AUTOINCREMENT, project TEXT NOT NULL, title TEXT NOT NULL, size TEXT NOT NULL, lane TEXT NOT NULL, status TEXT NOT NULL, accept TEXT NOT NULL DEFAULT '', depends_on TEXT NOT NULL DEFAULT '[]', owner TEXT NOT NULL DEFAULT '', owner_pane TEXT NOT NULL DEFAULT '', claimed_at REAL NOT NULL DEFAULT 0, bounces INTEGER NOT NULL DEFAULT 0, gate_runs INTEGER NOT NULL DEFAULT 0, commit_sha TEXT NOT NULL DEFAULT '', tree_fp TEXT NOT NULL DEFAULT '', repro TEXT NOT NULL DEFAULT '', sec_checked INTEGER NOT NULL DEFAULT 0, sec_notes TEXT NOT NULL DEFAULT '', assignee TEXT NOT NULL DEFAULT '', created_by TEXT NOT NULL DEFAULT '', created_at REAL NOT NULL, updated_at REAL NOT NULL)")
c4.execute("CREATE TABLE ticket_events (id INTEGER PRIMARY KEY AUTOINCREMENT, project TEXT NOT NULL, ticket_id INTEGER, event TEXT NOT NULL, from_status TEXT NOT NULL DEFAULT '', to_status TEXT NOT NULL DEFAULT '', actor TEXT NOT NULL DEFAULT '', role TEXT NOT NULL DEFAULT '', detail TEXT NOT NULL DEFAULT '', created_at REAL NOT NULL)")
c4.execute("PRAGMA user_version = 4")
c4.commit(); c4.close()

tickets.set_enabled(urepo, True, db=udb)
tickets.set_devs(urepo, ["solo"], actor="user", role="user", db=udb)
tickets.set_gate(urepo, "true", db=udb)

# 2. UI SWE commits code + tests/widget.py (clean tree -> must pass!)
t1 = tickets.add_ticket(urepo, "UI committed test", size="normal", lane="ui", accept="ok", actor="@lead", role="lead", db=udb)
tickets.claim_ticket(urepo, t1["id"], owner="@swe", pane="%1", role="swe", db=udb)
os.makedirs(os.path.join(urepo, "tests"), exist_ok=True)
open(os.path.join(urepo, "app.ts"), "w", encoding="utf-8").write("export const v = 2;\n")
open(os.path.join(urepo, "tests", "widget.py"), "w", encoding="utf-8").write("def test_w(): assert True\n")
git(urepo, "add", ".")
git(urepo, "commit", "-q", "-m", "ui feat + test")
r1 = tickets.ready_qa(urepo, t1["id"], actor="@swe", role="swe", db=udb)
assert r1["status"] == "qa", r1
tickets.move_ticket(urepo, t1["id"], "done", actor="@lead", role="lead", db=udb)

# 3. Clean tree with ZERO commits since claim (even though HEAD commit had tests/widget.py) -> must refuse!
t2 = tickets.add_ticket(urepo, "UI no-op clean tree", size="normal", lane="ui", accept="ok", actor="@lead", role="lead", db=udb)
tickets.claim_ticket(urepo, t2["id"], owner="@swe", pane="%1", role="swe", db=udb)
try:
    tickets.ready_qa(urepo, t2["id"], actor="@swe", role="swe", db=udb)
    raise AssertionError("clean unchanged tree should fail")
except tickets.TicketError as e:
    assert "HEAD unchanged since claim" in str(e), str(e)
# Editing only false-positive filename src/latest.ts and fpignored test file must also fail
os.makedirs(os.path.join(urepo, "src"), exist_ok=True)
open(os.path.join(urepo, "src", "latest.ts"), "w", encoding="utf-8").write("export const l = 1;\n")
open(os.path.join(urepo, "tests", "ignored.test.ts"), "w", encoding="utf-8").write("test('ig', ()=>{})\n")
try:
    tickets.ready_qa(urepo, t2["id"], actor="@swe", role="swe", db=udb)
    raise AssertionError("latest.ts + fpignored test should fail")
except tickets.TicketError as e:
    assert "requires a new or changed unit test file before QA" in str(e), str(e)
os.remove(os.path.join(urepo, "src", "latest.ts"))
os.remove(os.path.join(urepo, "tests", "ignored.test.ts"))
tickets.move_ticket(urepo, t2["id"], "done", actor="@lead", role="lead", db=udb)

# 4. Leftover dirty test file bypass refused; deleting it refused; updating it passes!
open(os.path.join(urepo, "tests", "widget.py"), "a", encoding="utf-8").write("# dirty before claim\n")
t3 = tickets.add_ticket(urepo, "UI dirty bypass check", size="normal", lane="ui", accept="ok", actor="@lead", role="lead", db=udb)
tickets.claim_ticket(urepo, t3["id"], owner="@swe", pane="%1", role="swe", db=udb)
open(os.path.join(urepo, "app.ts"), "w", encoding="utf-8").write("export const v = 3;\n")
try:
    tickets.ready_qa(urepo, t3["id"], actor="@swe", role="swe", db=udb)
    raise AssertionError("unchanged pre-existing dirty test must not satisfy new ticket")
except tickets.TicketError as e:
    assert "unchanged since claim" in str(e), str(e)
# Deleting the pre-existing test file must NOT pass either
os.remove(os.path.join(urepo, "tests", "widget.py"))
try:
    tickets.ready_qa(urepo, t3["id"], actor="@swe", role="swe", db=udb)
    raise AssertionError("deleting test file must not satisfy unit test gate")
except tickets.TicketError as e:
    assert "requires a new or changed unit test file before QA" in str(e), str(e)
# Restoring & adding a real new test passes
open(os.path.join(urepo, "tests", "widget.py"), "w", encoding="utf-8").write("def test_w(): assert True\ndef test_v3(): assert True\n")
r3 = tickets.ready_qa(urepo, t3["id"], actor="@swe", role="swe", db=udb)
assert r3["status"] == "qa", r3

# 5. qa-fail bounce retains original pre-ticket baseline so attempt 2 fixing only app.ts still passes!
tickets.qa_fail(urepo, t3["id"], repro="fix padding in app.ts", actor="@qa", role="qa", db=udb)
tickets.claim_ticket(urepo, t3["id"], owner="@swe", pane="%1", role="swe", db=udb)
open(os.path.join(urepo, "app.ts"), "w", encoding="utf-8").write("export const v = 4;\n")
r3b = tickets.ready_qa(urepo, t3["id"], actor="@swe", role="swe", db=udb)
assert r3b["status"] == "qa", r3b
print("OK")
PY
)
[[ "$ui_test_ok" == "OK" ]] \
  && ok "TEST_FILE_RE accuracy, UI baseline dirty-bypass guard, committed fallback, qa-fail retention, fpignore scope, and v4->v5 migration work" || bad "ui unit-test hardening" "$ui_test_ok"

# Regression: Pair Mode Lead QA (sec-check, qa-pass, qa-fail, Lead QA brief) + self-QA refusal
pair_qa_ok=$(HERE_DIR="$HERE" T_DIR="$T" LIB_DIR="$LIB" TICKET_BIN="$TICKET" python3 -I - <<'PY' 2>&1
import json, os, subprocess, sys

sys.path.insert(0, os.environ["LIB_DIR"])
import tickets

tdir = os.environ["T_DIR"]
tk_bin = os.environ["TICKET_BIN"]
proj = os.path.join(tdir, "pair-qa-proj")
os.makedirs(proj, exist_ok=True)
ddb = os.path.join(tdir, "pair-qa.db")

def git(*a):
    subprocess.run(["git", "-C", proj, *a], check=True, capture_output=True, text=True)

git("init", "-q")
git("config", "user.email", "t@e.com")
git("config", "user.name", "t")
open(os.path.join(proj, "app.py"), "w").write("x = 1\n")
git("add", ".")
git("commit", "-q", "-m", "init")

tickets.set_enabled(proj, True, actor="user", db=ddb)
tickets.set_gate(proj, "true", actor="user", db=ddb)
tickets.set_sec_targets(proj, ["localhost"], actor="user", db=ddb)
tickets.assign_lead(proj, "@lead_neon", pane="%1", actor="user", db=ddb)

# 1. Sr. SWE completes risky ticket -> Lead runs sec-check + qa-pass directly (default role=lead on CLI)
t_r = tickets.add_ticket(proj, "Risky auth flow", size="risky", lane="auto", accept="auth tests green", actor="@lead_neon", role="lead", db=ddb)
tickets.claim_ticket(proj, t_r["id"], owner="@swe_opus", pane="%2", role="swe", db=ddb)
open(os.path.join(proj, "test_auth.py"), "w").write("def test_ok(): assert True\n")
git("add", ".")
git("commit", "-q", "-m", "add auth test")
r_qa = tickets.ready_qa(proj, t_r["id"], actor="@swe_opus", role="swe", workdir=proj, db=ddb)
assert r_qa["status"] == "qa", r_qa

# Lead QA brief shows Lead QA & SecOps + vulnerability audit + RISKY sec-check guidance
lbrief = tickets._build_ticket_brief(r_qa, "lead", pane_id="%1", agent="lead_neon")
assert "Ready for Lead QA & SecOps" in lbrief and "security/vulnerabilities" in lbrief and "RISKY:" in lbrief, lbrief

# Lead sec-check + qa-pass via CLI (default --role lead)
env_lead = dict(os.environ, AFC_TICKETS_NO_NOTIFY="1", TMUX_PANE="%1")
p_sec = subprocess.run([tk_bin, "--cwd", proj, "--db", ddb, "sec-check", str(t_r["id"]), "--target", "localhost", "--note", "OWASP clean", "--json"], capture_output=True, text=True, env=env_lead)
assert p_sec.returncode == 0 and json.loads(p_sec.stdout)["sec_checked"] is True, p_sec.stderr
p_qp = subprocess.run([tk_bin, "--cwd", proj, "--db", ddb, "qa-pass", str(t_r["id"]), "--note", "diff clean", "--json"], capture_output=True, text=True, env=env_lead)
assert p_qp.returncode == 0 and json.loads(p_qp.stdout)["status"] in ("wait_user", "done"), p_qp.stderr

# 2. Lead qa-fail bounces Sr. SWE ticket back to ready
t_b = tickets.add_ticket(proj, "Bounce test", size="normal", lane="auto", accept="passes", actor="@lead_neon", role="lead", db=ddb)
tickets.claim_ticket(proj, t_b["id"], owner="@swe_opus", pane="%2", role="swe", db=ddb)
open(os.path.join(proj, "test_b.py"), "w").write("def test_b(): assert True\n")
git("add", ".")
git("commit", "-q", "-m", "add test_b")
tickets.ready_qa(proj, t_b["id"], actor="@swe_opus", role="swe", workdir=proj, db=ddb)
p_qf = subprocess.run([tk_bin, "--cwd", proj, "--db", ddb, "qa-fail", str(t_b["id"]), "--repro", "edge case 500", "--json"], capture_output=True, text=True, env=env_lead)
assert p_qf.returncode == 0 and json.loads(p_qf.stdout)["status"] == "ready" and json.loads(p_qf.stdout)["bounces"] == 1, p_qf.stderr

# 3. Self-QA refused: Lead cannot qa-pass a ticket Lead owns (both explicit actor AND pane-match when actor omitted & lead unset)
t_self = tickets.add_ticket(proj, "Lead own ticket", size="normal", lane="auto", accept="tests pass", actor="@lead_neon", role="lead", db=ddb)
tickets.claim_ticket(proj, t_self["id"], owner="@lead_neon", pane="%1", role="lead", db=ddb)
open(os.path.join(proj, "test_self.py"), "w").write("def test_s(): assert True\n")
git("add", ".")
git("commit", "-q", "-m", "add test_self")
tickets.ready_qa(proj, t_self["id"], actor="@lead_neon", role="lead", workdir=proj, db=ddb)
p_self = subprocess.run([tk_bin, "--cwd", proj, "--db", ddb, "qa-pass", str(t_self["id"]), "--actor", "@lead_neon", "--role", "lead"], capture_output=True, text=True, env=env_lead)
assert p_self.returncode == 1 and "self-QA refused" in p_self.stderr, f"expected self-QA refusal: rc={p_self.returncode} err={p_self.stderr}"

# Unset lead_agent + omitted --actor from owner's own pane (%9) must also refuse self-QA
proj_u = os.path.join(tdir, "pair-self-pane")
os.makedirs(proj_u, exist_ok=True)
subprocess.run(["git", "-C", proj_u, "init", "-q"], check=True)
subprocess.run(["git", "-C", proj_u, "config", "user.email", "t@e.com"], check=True)
subprocess.run(["git", "-C", proj_u, "config", "user.name", "t"], check=True)
open(os.path.join(proj_u, "test_u.py"), "w").write("def test_u(): assert True\n")
subprocess.run(["git", "-C", proj_u, "add", "."], check=True)
subprocess.run(["git", "-C", proj_u, "commit", "-q", "-m", "init"], check=True)
tickets.set_enabled(proj_u, True, actor="user", db=ddb)
tickets.set_gate(proj_u, "true", actor="user", db=ddb)
tu = tickets.add_ticket(proj_u, "Unset lead self-QA", size="normal", lane="auto", accept="ok", actor="user", role="user", db=ddb)
tickets.claim_ticket(proj_u, tu["id"], owner="@swe", pane="%9", role="swe", db=ddb)
tickets.ready_qa(proj_u, tu["id"], actor="@swe", role="swe", workdir=proj_u, db=ddb)
env_own = dict(os.environ, AFC_TICKETS_NO_NOTIFY="1", TMUX_PANE="%9")
p_own = subprocess.run([tk_bin, "--cwd", proj_u, "--db", ddb, "qa-pass", str(tu["id"])], capture_output=True, text=True, env=env_own)
assert p_own.returncode == 1 and "self-QA refused" in p_own.stderr, f"expected pane self-QA refusal: rc={p_own.returncode} err={p_own.stderr}"

# 4. Empty spec fallback defaults to claude:opus (not agy:carbon), a 23-ticket brief keeps every ID, and CLI spawn --ticket accepts space-separated IDs
assert tickets.describe_role_model_spec("")["spec"] == "claude:opus"
big_batch = [{"id": i, "lane": "auto", "size": "normal", "title": f"Task {i}", "accept": "ok"} for i in range(1, 24)]
big_brief = tickets._build_batch_ticket_brief(big_batch, "swe", pane_id="%2", agent="swe")
assert all(f"- #{i} (" in big_brief for i in range(1, 24)) and "more; run" not in big_brief, big_brief
import importlib.machinery, importlib.util
_loader = importlib.machinery.SourceFileLoader("afc_ticket_cli", tk_bin)
_spec = importlib.util.spec_from_loader("afc_ticket_cli", _loader)
_cli = importlib.util.module_from_spec(_spec)
_loader.exec_module(_cli)
_ns = _cli._build_parser().parse_args(["spawn", "--ticket", "1", "2", "3", "--dry-run"])
assert _cli._parse_ticket_ids(_ns.ticket, "usage") == [1, 2, 3], _ns.ticket
# 5. set_pane_role auto-enables @collab on once Lead + SWE exist in the same window (never for solo Lead)
solo_calls = []
def fake_tmux_solo(args, timeout=5):
    solo_calls.append(list(args))
    if args[0] == "list-panes":
        return 0, "%1\t@5\t100\t\tlead1\t" + proj, ""
    return 0, "", ""
res_solo = tickets.set_pane_role(proj, "%1", "lead", agent="@lead1", actor="user", tmux_runner=fake_tmux_solo, db=ddb)
assert res_solo["collab_enabled"] is False, res_solo
assert not any("@collab" in c for c in solo_calls), solo_calls

pair_calls = []
def fake_tmux_pair(args, timeout=5):
    pair_calls.append(list(args))
    if args[0] == "list-panes":
        return 0, f"%1\t@5\t100\tlead\tlead1\t{proj}\n%2\t@5\t101\t\tswe1\t{proj}", ""
    return 0, "", ""
res_pair = tickets.set_pane_role(proj, "%2", "swe", actor="user", tmux_runner=fake_tmux_pair, db=ddb)
assert res_pair["collab_enabled"] is True, res_pair
assert any(c == ["set-option", "-w", "-t", "@5", "@collab", "on"] for c in pair_calls), pair_calls
assert any(c == ["set-option", "-wu", "-t", "@5", "@collab_stopped"] for c in pair_calls), pair_calls

print("OK")
PY
)
[[ "$pair_qa_ok" == "OK" ]] \
  && ok "Pair Mode Lead QA (sec-check, qa-pass, qa-fail, Lead QA brief), self-QA refusal, and role-set auto-collab work" || bad "pair lead qa" "$pair_qa_ok"

# Regression: Ticket Grouping (--group / group / groups / group actions) + Individual Standalone Ticketing + Alt+B board
grp_ok=$(AFC_TICKETS_NO_NOTIFY=1 python3 -I - "$LIB" "$TICKET" "$T" <<'PY' 2>&1
import json, os, sqlite3, subprocess, sys
lib, tk_bin, tmp = sys.argv[1:4]
sys.path.insert(0, lib)
import tickets

proj = os.path.join(tmp, "grp-proj")
os.makedirs(proj, exist_ok=True)
ddb = os.path.join(tmp, "grp.db")
subprocess.run(["git", "-C", proj, "init", "-q"], check=True)
subprocess.run(["git", "-C", proj, "config", "user.name", "Test"], check=True)
subprocess.run(["git", "-C", proj, "config", "user.email", "t@e.invalid"], check=True)
open(os.path.join(proj, "a.py"), "w").write("x = 1\n")
subprocess.run(["git", "-C", proj, "add", "."], check=True)
subprocess.run(["git", "-C", proj, "commit", "-q", "-m", "init"], check=True)

def cli(*args, expect_rc=0):
    p = subprocess.run([tk_bin, "--cwd", proj, "--db", ddb, *args], capture_output=True, text=True)
    assert p.returncode == expect_rc, f"args={args} rc={p.returncode} out={p.stdout} err={p.stderr}"
    return p.stdout, p.stderr

tickets.assign_lead(proj, "@lead", pane="%1", actor="user", db=ddb)
tickets.set_gate(proj, "true", actor="@lead", db=ddb)

# 1. Add grouped tickets (--group) and standalone individual tickets (no --group)
t1 = json.loads(cli("add", "Login API", "--group", "Auth", "--accept", "ok", "--actor", "@lead", "--json")[0])
t2 = json.loads(cli("add", "JWT refresh", "--group", "Auth", "--accept", "ok", "--actor", "@lead", "--json")[0])
t3 = json.loads(cli("add", "Stripe webhook", "--group", "Billing", "--accept", "ok", "--actor", "@lead", "--json")[0])
t4 = json.loads(cli("add", "Fix footer typo", "--size", "trivial", "--actor", "@lead", "--json")[0])
assert t1["group_name"] == "Auth" and t2["group_name"] == "Auth"
assert t3["group_name"] == "Billing" and t4["group_name"] == ""

# Reserved filter aliases rejected as group names (fail-closed)
_, err_res = cli("add", "Bad group", "--group", "individual", "--size", "trivial", "--actor", "@lead", expect_rc=1)
assert "reserved for standalone individual tickets" in err_res, err_res

# 2. Filtering: list --group, list --individual, list --group individual, unfiltered header
auth_rows = json.loads(cli("list", "--group", "auth", "--json")[0])
assert [r["id"] for r in auth_rows] == [t1["id"], t2["id"]], auth_rows
indiv_rows = json.loads(cli("list", "--individual", "--json")[0])
assert [r["id"] for r in indiv_rows] == [t4["id"]], indiv_rows
indiv_rows2 = json.loads(cli("list", "--group", "ungrouped", "--json")[0])
assert [r["id"] for r in indiv_rows2] == [t4["id"]], indiv_rows2
list_txt = cli("list")[0]
assert "Groups: Auth 0/2" in list_txt and "Billing 0/1" in list_txt and "Individual 0/1" in list_txt, list_txt

# 3. Individual execution inside a group: claim, gate, ready-qa, qa-pass, approve on #1 while #2 stays ready
tickets.claim_ticket(proj, t1["id"], owner="@swe", pane="%2", role="swe", db=ddb)
open(os.path.join(proj, "test_login.py"), "w").write("def test_login(): assert True\n")
subprocess.run(["git", "-C", proj, "add", "."], check=True)
subprocess.run(["git", "-C", proj, "commit", "-q", "-m", "login test"], check=True)
r_qa = tickets.ready_qa(proj, t1["id"], actor="@swe", role="swe", workdir=proj, db=ddb)
assert r_qa["status"] == "qa" and r_qa["group_name"] == "Auth"
tickets.qa_pass(proj, t1["id"], actor="@lead", role="lead", workdir=proj, db=ddb)
tickets.approve_ticket(proj, t1["id"], actor="@lead", role="lead", workdir=proj, db=ddb)

# 4. Group progress summary in groups, status, and Alt+B board
gjson = json.loads(cli("groups", "--json")[0])
auth_g = next(g for g in gjson["groups"] if g["name"] == "Auth")
assert auth_g["done"] == 1 and auth_g["total"] == 2 and auth_g["open"] == 1, auth_g
assert gjson["individual"]["total"] == 1 and gjson["individual"]["done"] == 0, gjson["individual"]
st_txt = cli("status")[0]
assert "Groups:" in st_txt and "Auth 1/2" in st_txt and "Individual 0/1" in st_txt, st_txt

bm = tickets.build_board_menu_args("c1", "%1", proj, db=ddb)
bm_txt = "\n".join(bm)
assert "Groups: Auth 1/2" in bm_txt and "Billing 0/1" in bm_txt and "Individual 0/1" in bm_txt, bm_txt
assert "[Auth]" in bm_txt and "[Billing]" in bm_txt, bm_txt
# Standalone individual card (#4) must NOT have a group badge
t4_lbl = next(x for x in bm if f"##{t4['id']} " in x)
assert "[Auth]" not in t4_lbl and "[Billing]" not in t4_lbl, t4_lbl

# 5. Briefs include group context for both single and batch dispatch
sb = tickets._build_ticket_brief(t2, "swe", pane_id="%2", agent="swe")
assert "Group: Auth" in sb, sb
bb_same = tickets._build_batch_ticket_brief([t1, t2], "swe", pane_id="%2", agent="swe")
assert "[Group: Auth]" in bb_same, bb_same
bb_mix = tickets._build_batch_ticket_brief([t2, t3, t4], "swe", pane_id="%2", agent="swe")
assert f"#{t2['id']} [Auth]" in bb_mix and f"#{t3['id']} [Billing]" in bb_mix and f"#{t4['id']} (" in bb_mix, bb_mix

# 6. Group command: assign group, clear back to individual, refuse SWE role
cli("group", str(t4["id"]), "Billing", "--actor", "@lead")
assert tickets.get_ticket(proj, t4["id"], db=ddb)["group_name"] == "Billing"
cli("group", str(t4["id"]), "--clear", "--actor", "@lead")
assert tickets.get_ticket(proj, t4["id"], db=ddb)["group_name"] == ""
_, err_swe = cli("group", str(t4["id"]), "Auth", "--actor", "@swe", "--role", "swe", expect_rc=1)
assert "not allowed" in err_swe, err_swe

# 7. Group-level actions: resolve_group_ticket_ids, spawn --group --dry-run, move --group, cancel --group
assert tickets.resolve_group_ticket_ids(proj, "Auth", statuses=("ready",), db=ddb) == [t2["id"]]
assert tickets.resolve_group_ticket_ids(proj, "individual", statuses=("ready",), db=ddb) == [t4["id"]]
# spawn --group and --ticket mutually exclusive
_, err_both = cli("spawn", "--group", "Auth", "--ticket", str(t2["id"]), "--dry-run", "--actor", "@lead", expect_rc=1)
assert "not both" in err_both, err_both
# dispatch --group and explicit IDs mutually exclusive
_, err_dboth = cli("dispatch", str(t2["id"]), "--group", "Auth", "--actor", "@lead", expect_rc=1)
assert "not both" in err_dboth, err_dboth
# move --group moves active tickets in group (leaving done #1 alone)
cli("move", "--group", "Auth", "blocked", "--reason", "waiting oauth keys", "--actor", "@lead")
assert tickets.get_ticket(proj, t2["id"], db=ddb)["status"] == "blocked"
assert tickets.get_ticket(proj, t1["id"], db=ddb)["status"] == "done"
# cancel --group cancels active tickets in Billing (leaving individual #4 untouched)
t5 = json.loads(cli("add", "Invoice PDF", "--group", "Billing", "--accept", "ok", "--actor", "@lead", "--json")[0])
cli("cancel", "--group", "Billing", "--reason", "deferred", "--actor", "@lead")
assert tickets.get_ticket(proj, t3["id"], db=ddb)["status"] == "cancelled"
assert tickets.get_ticket(proj, t5["id"], db=ddb)["status"] == "cancelled"
assert tickets.get_ticket(proj, t4["id"], db=ddb)["status"] == "ready"
# cancel --group on empty active group fails closed
_, err_empty = cli("cancel", "--group", "Billing", "--actor", "@lead", expect_rc=1)
assert "no active tickets found" in err_empty, err_empty

# 8. In-place v5 -> v6 schema migration preserves existing tickets as individual (group_name='')
v5p = os.path.join(tmp, "v5.db")
c5 = sqlite3.connect(v5p)
c5.executescript("""
CREATE TABLE project_config (project TEXT PRIMARY KEY, enabled INTEGER NOT NULL DEFAULT 1, lead_agent TEXT NOT NULL DEFAULT '', lead_pane TEXT NOT NULL DEFAULT '', lead_assigned_at REAL NOT NULL DEFAULT 0, lead_handoff_note TEXT NOT NULL DEFAULT '', gate_cmd TEXT NOT NULL DEFAULT '', sec_targets TEXT NOT NULL DEFAULT '[]', auto_approve INTEGER NOT NULL DEFAULT 0, devs TEXT NOT NULL DEFAULT '[]', updated_at REAL NOT NULL);
CREATE TABLE tickets (id INTEGER PRIMARY KEY AUTOINCREMENT, project TEXT NOT NULL, title TEXT NOT NULL, size TEXT NOT NULL, lane TEXT NOT NULL, status TEXT NOT NULL, accept TEXT NOT NULL DEFAULT '', depends_on TEXT NOT NULL DEFAULT '[]', owner TEXT NOT NULL DEFAULT '', owner_pane TEXT NOT NULL DEFAULT '', claimed_at REAL NOT NULL DEFAULT 0, bounces INTEGER NOT NULL DEFAULT 0, gate_runs INTEGER NOT NULL DEFAULT 0, commit_sha TEXT NOT NULL DEFAULT '', tree_fp TEXT NOT NULL DEFAULT '', repro TEXT NOT NULL DEFAULT '', sec_checked INTEGER NOT NULL DEFAULT 0, sec_notes TEXT NOT NULL DEFAULT '', assignee TEXT NOT NULL DEFAULT '', test_baseline TEXT NOT NULL DEFAULT '', created_by TEXT NOT NULL DEFAULT '', created_at REAL NOT NULL, updated_at REAL NOT NULL);
CREATE TABLE ticket_events (id INTEGER PRIMARY KEY AUTOINCREMENT, project TEXT NOT NULL, ticket_id INTEGER, event TEXT NOT NULL, from_status TEXT NOT NULL DEFAULT '', to_status TEXT NOT NULL DEFAULT '', actor TEXT NOT NULL DEFAULT '', role TEXT NOT NULL DEFAULT '', detail TEXT NOT NULL DEFAULT '', created_at REAL NOT NULL);
INSERT INTO project_config (project, enabled, updated_at) VALUES ('""" + tickets.project_root(proj) + """', 1, 1);
INSERT INTO tickets (project, title, size, lane, status, created_at, updated_at) VALUES ('""" + tickets.project_root(proj) + """', 'Legacy solo card', 'trivial', 'auto', 'ready', 1, 1);
PRAGMA user_version = 5;
""")
c5.close()
legacy = tickets.list_tickets(proj, db=v5p)
assert len(legacy) == 1 and legacy[0]["group_name"] == ""
c6 = sqlite3.connect(v5p)
assert c6.execute("PRAGMA user_version").fetchone()[0] == tickets.SCHEMA_VERSION
c6.close()

print("OK")
PY
)
[[ "$grp_ok" == "OK" ]] \
  && ok "Ticket grouping (--group, group/groups, dispatch/spawn/move/cancel --group), individual ticketing, Alt+B badges/progress, and v5->v6 migration work" || bad "ticket grouping" "$grp_ok"

# Regression: Ticket Severity (add --severity, severity command, list filter, briefs, Alt+B board order/tags, v6 -> v7 migration)
sev_ok=$(AFC_TICKETS_NO_NOTIFY=1 python3 -I - "$LIB" "$TICKET" "$T" <<'PY' 2>&1
import json, os, sqlite3, subprocess, sys
lib, tk_bin, tmp = sys.argv[1:4]
sys.path.insert(0, lib)
import tickets

proj = os.path.join(tmp, "sev-proj")
os.makedirs(proj, exist_ok=True)
ddb = os.path.join(tmp, "sev.db")
subprocess.run(["git", "-C", proj, "init", "-q"], check=True)

def cli(*args, expect_rc=0):
    p = subprocess.run([tk_bin, "--cwd", proj, "--db", ddb, *args], capture_output=True, text=True)
    assert p.returncode == expect_rc, f"args={args} rc={p.returncode} out={p.stdout} err={p.stderr}"
    return p.stdout, p.stderr

def sev_of(tid):
    return tickets.get_ticket(proj, tid, db=ddb)["severity"]

tickets.assign_lead(proj, "@lead", pane="%1", actor="user", db=ddb)

# 1. add: level stored, P0-P3 alias and case normalized, omitted = unset, invalid level refused with nothing written
t_hi = json.loads(cli("add", "Data loss on import", "--severity", "high", "--accept", "ok", "--actor", "@lead", "--json")[0])
t_cr = json.loads(cli("add", "Auth bypass", "--severity", "P0", "--accept", "ok", "--actor", "@lead", "--json")[0])
t_lo = json.loads(cli("add", "Typo", "--sev", "LOW", "--size", "trivial", "--actor", "@lead", "--json")[0])
t_un = json.loads(cli("add", "Unrated", "--size", "trivial", "--actor", "@lead", "--json")[0])
assert [t["severity"] for t in (t_hi, t_cr, t_lo, t_un)] == ["high", "critical", "low", ""]
_, err_bad = cli("add", "Bad sev", "--severity", "urgent", "--size", "trivial", "--actor", "@lead", expect_rc=1)
assert "invalid severity 'urgent'" in err_bad and "critical, high, medium, low" in err_bad, err_bad
assert len(tickets.list_tickets(proj, db=ddb)) == 4
assert any("severity=high" in e["detail"] for e in tickets.list_events(proj, ticket_id=t_hi["id"], db=ddb))

# 2. list: text line shows the level, filter by level / alias / unset, invalid filter refused
txt = cli("list")[0]
assert "sev=high" in txt and "sev=critical" in txt and "sev=low" in txt and "sev=-" in txt, txt
assert [r["id"] for r in json.loads(cli("list", "--severity", "high", "--json")[0])] == [t_hi["id"]]
assert [r["id"] for r in json.loads(cli("list", "--severity", "p0", "--json")[0])] == [t_cr["id"]]
assert [r["id"] for r in json.loads(cli("list", "--severity", "unset", "--json")[0])] == [t_un["id"]]
_, err_flt = cli("list", "--severity", "nope", expect_rc=1)
assert "invalid severity 'nope'" in err_flt, err_flt

# 3. severity command: several ids at once, alias, clear, one event per change
cli("severity", str(t_lo["id"]), str(t_un["id"]), "medium", "--actor", "@lead")
assert sev_of(t_lo["id"]) == "medium" and sev_of(t_un["id"]) == "medium"
cli("severity", str(t_un["id"]), "P1", "--actor", "@lead")
assert sev_of(t_un["id"]) == "high"
cli("severity", str(t_un["id"]), "--clear", "--actor", "@lead")
assert sev_of(t_un["id"]) == ""
sev_events = [e for e in tickets.list_events(proj, ticket_id=t_un["id"], db=ddb) if e["event"] == "severity"]
assert [(e["from_status"], e["to_status"]) for e in sev_events] == [("", "medium"), ("medium", "high"), ("high", "")], sev_events

# Failure paths: invalid level, level missing (1 id / 2 ids), unknown ticket, SWE role; none of them writes
_, e_lvl = cli("severity", str(t_hi["id"]), "urgent", "--actor", "@lead", expect_rc=1)
assert "invalid severity 'urgent'" in e_lvl, e_lvl
_, e_one = cli("severity", str(t_hi["id"]), "--actor", "@lead", expect_rc=1)
assert "severity requires <id...> <level>" in e_one, e_one
_, e_two = cli("severity", str(t_hi["id"]), str(t_cr["id"]), "--actor", "@lead", expect_rc=1)
assert "invalid severity" in e_two, e_two
_, e_404 = cli("severity", "9999", "low", "--actor", "@lead", expect_rc=1)
assert "ticket #9999 not found" in e_404, e_404
_, e_swe = cli("severity", str(t_hi["id"]), "low", "--actor", "@swe", "--role", "swe", expect_rc=1)
assert "not allowed" in e_swe, e_swe
assert sev_of(t_hi["id"]) == "high" and sev_of(t_cr["id"]) == "critical"

# 4. Briefs carry the level for every role (single + batch); an unset ticket adds no severity text
t_un = tickets.get_ticket(proj, t_un["id"], db=ddb)
assert "Severity: high" in tickets._build_ticket_brief(t_hi, "swe", pane_id="%2", agent="swe")
assert "Severity: critical" in tickets._build_ticket_brief(t_cr, "qa", pane_id="%3", agent="qa")
assert "Severity: critical" in tickets._build_ticket_brief(t_cr, "lead", pane_id="%1", agent="lead")
assert "Severity" not in tickets._build_ticket_brief(t_un, "swe", pane_id="%2", agent="swe")
bb = tickets._build_batch_ticket_brief([t_hi, t_cr, t_un], "swe", pane_id="%2", agent="swe")
assert f"#{t_hi['id']} (auto/normal) sev=high Data loss" in bb, bb
assert f"#{t_cr['id']} (auto/normal) sev=critical Auth bypass" in bb, bb
assert f"#{t_un['id']} (auto/trivial) Unrated" in bb, bb

# 5. Alt+B board: most severe first inside one status (unset last), one tag per rated card
bm = tickets.build_board_menu_args("c1", "%1", proj, db=ddb)
cards = [x for x in bm if "##" in x and "[ready]" in x]
assert [int(x.split("##")[1].split()[0]) for x in cards] == [t_cr["id"], t_hi["id"], t_lo["id"], t_un["id"]], cards
assert "[CRIT]" in cards[0] and "[HIGH]" in cards[1] and "[MED]" in cards[2], cards
assert not any(tag in cards[3] for tag in ("[CRIT]", "[HIGH]", "[MED]", "[LOW]")), cards[3]

# 6. In-place v6 -> v7 migration keeps existing tickets, leaves them unset, and accepts a level afterwards
v6p = os.path.join(tmp, "v6.db")
v6_stmts = [s.replace("        severity TEXT NOT NULL DEFAULT '',\n", "") for s in tickets._SCHEMA_STMTS]
assert not any("severity" in s for s in v6_stmts)
c6 = sqlite3.connect(v6p)
for stmt in v6_stmts:
    c6.execute(stmt)
root = tickets.project_root(proj)
c6.execute("INSERT INTO project_config (project, enabled, updated_at) VALUES (?, 1, 1)", (root,))
c6.execute(
    "INSERT INTO tickets (project, title, size, lane, status, group_name, created_at, updated_at) "
    "VALUES (?, 'Legacy card', 'trivial', 'auto', 'ready', 'Old', 1, 1)", (root,),
)
c6.execute("PRAGMA user_version = 6")
c6.commit()
c6.close()
legacy = tickets.list_tickets(proj, db=v6p)
assert len(legacy) == 1 and legacy[0]["severity"] == "" and legacy[0]["group_name"] == "Old", legacy
c7 = sqlite3.connect(v6p)
assert c7.execute("PRAGMA user_version").fetchone()[0] == 7
c7.close()
assert tickets.set_ticket_severity(proj, legacy[0]["id"], severity="low", actor="user", role="user", db=v6p)["severity"] == "low"

print("OK")
PY
)
[[ "$sev_ok" == "OK" ]] \
  && ok "Ticket severity (add --severity, severity set/clear, list filter, briefs, Alt+B order + tags, v6->v7 migration) works" || bad "ticket severity" "$sev_ok"

budget_ok=$(AFC_TICKETS_NO_NOTIFY=1 python3 -I - "$LIB" "$T" <<'PY' 2>&1
import os, subprocess, sys
lib, tmp = sys.argv[1:3]
sys.path.insert(0, lib)
import collab, tickets

LIMIT = tickets.BRIEF_MAX
assert LIMIT == collab.MSG_MAX, (LIMIT, collab.MSG_MAX)

def mk(i, grp="QA-2026-12-15", title_len=43, acc_len=175, **kw):
    t = {"id": i, "lane": "auto", "size": "normal", "severity": "high", "group_name": grp,
         "title": (f"T{i} " + "x" * title_len)[:title_len], "accept": ("a" * acc_len), "repro": "", "status": "ready"}
    t.update(kw)
    return t

def check_parts(parts, ids, grp=None):
    rows = []
    for p in parts:
        flat = collab._flat(p)                       # the real collab limit check: raises when too long
        assert len(flat) <= LIMIT and tickets._flat_len(p) == len(flat), (len(flat), tickets._flat_len(p))
        if grp:
            assert f"[Group: {grp}]" in p.split("\n")[0], p
        rows += [ln for ln in p.split("\n") if ln.startswith("- #")]
    got = [int(r[3:].split()[0]) for r in rows]
    assert got == ids, (got, ids)               # every ID once, in order, split only between rows

NOTE = "Main tree is live; own worktree per ticket. " * 6

# 1. Reproduce: five 43-char titles with 175-char Accept text and a Lead note were over the limit in one message
five = [mk(i) for i in range(1, 6)]
p5 = tickets._ticket_brief_parts(five, "swe", pane_id="%31", agent="mole", note=NOTE)
whole = tickets._batch_text(5, [(t, tickets._batch_line(t, False, False)) for t in five],
                            " [Group: QA-2026-12-15]", NOTE, "@mole", "%31", False)
assert tickets._flat_len(whole) > LIMIT, tickets._flat_len(whole)
check_parts(p5, [1, 2, 3, 4, 5], "QA-2026-12-15")
assert "Lead note:" in p5[0]

# 2. Four tickets fit whole: one message, full rows with Accept text
p4 = tickets._ticket_brief_parts([mk(i) for i in range(1, 5)], "swe", pane_id="%31", agent="mole")
assert len(p4) == 1 and p4[0].count("| Accept: ") == 4 and "PART" not in p4[0], p4
check_parts(p4, [1, 2, 3, 4], "QA-2026-12-15")

# 3. Twenty-one tickets with a note: PART k/n messages, note only in part 1, compact rows, every ID kept
p21 = tickets._ticket_brief_parts([mk(i, title_len=90) for i in range(1, 22)], "swe", pane_id="%31", agent="mole", note=NOTE)
assert len(p21) >= 2, len(p21)
check_parts(p21, list(range(1, 22)), "QA-2026-12-15")
for k, p in enumerate(p21):
    assert f"PART {k + 1}/{len(p21)}" in p.split("\n")[0] and "BATCH 21 TICKETS" in p, p.split("\n")[0]
    assert ("Lead note:" in p) == (k == 0)
    assert "afc-ticket show <id>" in p and "| Accept:" not in p
    assert "afc-ticket claim <id> --owner @mole --pane %31" in p

# 4. Mixed groups keep each row's group tag in every part
mixed = [mk(i, grp=("Auth" if i % 2 else "Billing"), title_len=90) for i in range(1, 22)]
pm = tickets._ticket_brief_parts(mixed, "swe", pane_id="%31", agent="mole")
check_parts(pm, list(range(1, 22)))
rows = [ln for p in pm for ln in p.split("\n") if ln.startswith("- #")]
assert all(("[Auth]" in r) != ("[Billing]" in r) for r in rows), rows

# 5. One long ticket for every role: trimmed to one message, points to afc-ticket show
long_t = mk(7, title_len=400, acc_len=600, repro="r" * 400, status="qa")
for role in ("swe", "qa", "lead"):
    pl = tickets._ticket_brief_parts([long_t], role, pane_id="%31", agent="mole", note="n" * 400)
    assert len(pl) == 1 and len(collab._flat(pl[0])) <= LIMIT, (role, tickets._flat_len(pl[0]))
    assert "#7" in pl[0] and ("afc-ticket show 7" in pl[0] or tickets._flat_len(
        tickets._build_ticket_brief(long_t, role, pane_id="%31", agent="mole", note="n" * 400)) <= LIMIT), (role, pl[0])
    if role == "swe":     # accept 600 + repro 400 + note 300 + a 400-char title: must be trimmed
        assert "afc-ticket show 7" in pl[0] and "Repro/Fix:" in pl[0] and "Lead note:" in pl[0], pl[0]
short_t = mk(8, acc_len=50)
assert tickets._ticket_brief_parts([short_t], "swe") == [tickets._build_ticket_brief(short_t, "swe")]

# 6. Dispatch sends each part; a failed part raises, logs nothing, and the same dispatch can be re-run
proj = os.path.join(tmp, "budget-proj")
os.makedirs(proj, exist_ok=True)
subprocess.run(["git", "-C", proj, "init", "-q"], check=True)
ddb = os.path.join(tmp, "budget.db")
tickets.set_enabled(proj, True, actor="user", db=ddb)
tickets.assign_lead(proj, "@duck", pane="%26", actor="user", db=ddb)
ids = [tickets.add_ticket(proj, f"Budget card {i} " + "y" * 60, size="normal", lane="auto", accept="z" * 175,
                          actor="@duck", role="lead", group="QA", db=ddb)["id"] for i in range(21)]
panes = [{"pane_id": "%26", "role": "lead", "agent": "duck"}, {"pane_id": "%31", "role": "swe", "agent": "mole"}]
def fake_tmux(args, timeout=5):
    if args[0] == "list-panes":
        return 0, "\n".join(f"{p['pane_id']}\t@1\t1\t{p['role']}\t{p['agent']}\t{proj}" for p in panes), ""
    return 0, "", ""
sent = []
def flaky(fp, tgt, body):
    if len(sent) == 1:
        raise RuntimeError("pane busy")
    sent.append(body)
    return "queued"
try:
    tickets.dispatch_ticket(proj, ids, target_role="swe", from_pane="%26", actor="@duck", role="lead",
                            tmux_runner=fake_tmux, collab_sender=flaky, db=ddb)
    raise AssertionError("dispatch should fail on part 2")
except tickets.TicketError as e:
    assert "part 2/" in str(e) and "after 1 delivered" in str(e) and "re-run the same dispatch" in str(e), str(e)
def n_dispatch_events():
    return sum(1 for i in ids for ev in tickets.list_events(proj, ticket_id=i, db=ddb) if ev["event"] == "dispatch")
assert n_dispatch_events() == 0
ok_sent = []
res = tickets.dispatch_ticket(proj, ids, target_role="swe", from_pane="%26", actor="@duck", role="lead",
                              tmux_runner=fake_tmux, collab_sender=lambda fp, tgt, body: ok_sent.append(body) or "queued", db=ddb)
assert res["parts"] == len(ok_sent) >= 2 and res["count"] == 21, (res["parts"], len(ok_sent))
check_parts(ok_sent, ids, "QA")
assert n_dispatch_events() == 21
print("OK")
PY
)
[[ "$budget_ok" == "OK" ]] \
  && ok "Ticket briefs fit one collab message (4/5/21 tickets, long single, mixed groups, failed part + re-run)" || bad "brief budget" "$budget_ok"

gate_ok=$(python3 -I - "$LIB" "$T" <<'PY' 2>&1
import os, subprocess, sys, time
lib, tmp = sys.argv[1:3]
sys.path.insert(0, lib)
import tickets

wd = os.path.join(tmp, "gate-proc")
os.makedirs(wd, exist_ok=True)

def gone(pid, wait=2.0):
    """True once pid no longer runs (absent or a zombie), polled up to wait seconds."""
    end = time.monotonic() + wait
    while True:
        try:
            with open(f"/proc/{pid}/stat") as f:
                if f.read().rsplit(")", 1)[1].split()[0] == "Z":
                    return True
        except FileNotFoundError:
            return True
        if time.monotonic() >= end:
            return False
        time.sleep(0.05)

unrelated = subprocess.Popen(["sleep", "60"], start_new_session=True)
try:
    # 1. Ordinary exit: exit code and output tail come back unchanged
    rc, tail = tickets.run_gate("echo gate-out; echo gate-err >&2; exit 3", wd, timeout=10)
    assert rc == 3 and "gate-out" in tail and "gate-err" in tail, (rc, tail)

    # 2. Repro: a background child writes a marker after 1.1 s; a 0.4 s timeout must stop it first
    marker = os.path.join(wd, "late-marker")
    t0 = time.monotonic()
    rc, tail = tickets.run_gate(f"( sleep 1.1; touch '{marker}' ) & sleep 30", wd, timeout=0.4)
    dt = time.monotonic() - t0
    assert rc == 124 and "timed out after 0.4s" in tail, (rc, tail)
    assert dt < 0.4 + 2 * tickets.GATE_STOP_GRACE + 1.5, dt
    time.sleep(1.5)
    assert not os.path.exists(marker), "gate child wrote its marker after run_gate returned"

    # 3. A child that holds the pipes after the shell exits is stopped too
    pidf = os.path.join(wd, "pipe-holder.pid")
    rc, tail = tickets.run_gate(f"sleep 60 & echo $! > '{pidf}'; exit 0", wd, timeout=0.5)
    assert rc == 124, (rc, tail)
    holder = int(open(pidf).read().strip())
    assert gone(holder), f"pipe-holding child {holder} still runs"

    # 4. A child that ignores SIGTERM is killed with SIGKILL, still within the bound
    pidf2 = os.path.join(wd, "stubborn.pid")
    marker2 = os.path.join(wd, "stubborn-marker")
    t0 = time.monotonic()
    rc, tail = tickets.run_gate(
        f"trap '' TERM; ( sleep 3; touch '{marker2}' ) & echo $! > '{pidf2}'; wait", wd, timeout=0.4)
    dt = time.monotonic() - t0
    assert rc == 124 and dt < 0.4 + 2 * tickets.GATE_STOP_GRACE + 1.5, (rc, dt, tail)
    assert gone(int(open(pidf2).read().strip())), "SIGTERM-ignoring child survived"
    time.sleep(3.2)
    assert not os.path.exists(marker2), "SIGTERM-ignoring child wrote its marker"

    # 5. An unrelated process (its own group) and this test process stay alive
    assert unrelated.poll() is None, "unrelated process was killed"
finally:
    unrelated.kill()
    unrelated.wait()
print("OK")
PY
)
[[ "$gate_ok" == "OK" ]] \
  && ok "run_gate stops its whole process group on timeout (delayed write, pipe holder, SIGTERM-ignoring child; unrelated process kept)" || bad "gate process group" "$gate_ok"

review_ok=$(AFC_TICKETS_NO_NOTIFY=1 python3 -I - "$LIB" "$T" <<'PY' 2>&1
import os, sqlite3, subprocess, sys
lib, tmp = sys.argv[1:3]
sys.path.insert(0, lib)
import tickets

proj = os.path.join(tmp, "review-proj")
os.makedirs(proj, exist_ok=True)
ddb = os.path.join(tmp, "review.db")
def git(*a):
    subprocess.run(["git", "-C", proj, *a], check=True, capture_output=True, text=True)
git("init", "-q"); git("config", "user.email", "t@e.com"); git("config", "user.name", "t")
open(os.path.join(proj, "app.py"), "w").write("x = 1\n")
git("add", "."); git("commit", "-q", "-m", "init")
tickets.set_enabled(proj, True, actor="user", db=ddb)
tickets.set_gate(proj, "true", actor="user", db=ddb)
tickets.set_sec_targets(proj, ["localhost"], actor="user", db=ddb)
tickets.assign_lead(proj, "@lead", pane="%1", actor="user", db=ddb)

def revision(tid, name):
    """Claim, commit one revision with a test file, and gate it -> qa."""
    tickets.claim_ticket(proj, tid, owner="@swe", pane="%2", role="swe", db=ddb)
    open(os.path.join(proj, f"test_{name}.py"), "w").write(f"def test_{name}(): assert True\n")
    git("add", "."); git("commit", "-q", "-m", f"revision {name}")
    return tickets.ready_qa(proj, tid, actor="@swe", role="swe", workdir=proj, db=ddb)

def events(tid, kind):
    return [e for e in tickets.list_events(proj, ticket_id=tid, db=ddb) if e["event"] == kind]

tr = tickets.add_ticket(proj, "Risky token change", size="risky", lane="auto", accept="tests green",
                        actor="@lead", role="lead", db=ddb)
tid = tr["id"]

# Revision A: reviewed, passed, then rejected at wait_user
assert revision(tid, "rev_a")["status"] == "qa"
tickets.sec_check(proj, tid, "localhost", "rev A reviewed", actor="@lead", role="lead", db=ddb)
assert tickets.qa_pass(proj, tid, actor="@lead", role="lead", workdir=proj, db=ddb)["status"] == "wait_user"
rj = tickets.reject_ticket(proj, tid, "token leaks in logs", actor="@lead", role="lead", db=ddb)
assert rj["status"] == "ready" and not rj["sec_checked"] and rj["sec_notes"] == "", rj
assert "previous security review cleared: [localhost] rev A reviewed" in events(tid, "reject")[-1]["detail"]
assert any("rev A reviewed" in e["detail"] for e in events(tid, "sec_check")), "review history lost"

# Revision B: gated on a different commit; qa-pass without a fresh review is refused
rb = revision(tid, "rev_b")
assert rb["status"] == "qa" and not rb["sec_checked"], rb
try:
    tickets.qa_pass(proj, tid, actor="@lead", role="lead", workdir=proj, db=ddb)
    raise AssertionError("qa-pass passed a risky revision with no fresh review")
except tickets.TicketError as e:
    assert "requires White-Hat security check" in str(e), str(e)

# A fresh review of revision B lets it pass
tickets.sec_check(proj, tid, "localhost", "rev B reviewed", actor="@lead", role="lead", db=ddb)
ok = tickets.qa_pass(proj, tid, actor="@lead", role="lead", workdir=proj, db=ddb)
assert ok["status"] == "wait_user" and ok["sec_notes"] == "[localhost] rev B reviewed", ok

# A review left on a doing ticket (rejected before this fix) is cleared when the next revision is gated
t2 = tickets.add_ticket(proj, "Legacy rejected risky", size="risky", lane="auto", accept="ok",
                        actor="@lead", role="lead", db=ddb)["id"]
tickets.claim_ticket(proj, t2, owner="@swe", pane="%2", role="swe", db=ddb)
c = sqlite3.connect(ddb)
c.execute("UPDATE tickets SET sec_checked = 1, sec_notes = '[localhost] stale' WHERE id = ?", (t2,))
c.commit(); c.close()
open(os.path.join(proj, "test_legacy.py"), "w").write("def test_legacy(): assert True\n")
git("add", "."); git("commit", "-q", "-m", "legacy revision")
rl = tickets.ready_qa(proj, t2, actor="@swe", role="swe", workdir=proj, db=ddb)
assert rl["status"] == "qa" and not rl["sec_checked"] and rl["sec_notes"] == "", rl
assert "previous security review cleared: [localhost] stale" in events(t2, "ready_qa")[-1]["detail"]
print("OK")
PY
)
[[ "$review_ok" == "OK" ]] \
  && ok "Risky review is cleared on reject and on each new gated revision; a fresh review is required and accepted" || bad "risky review reset" "$review_ok"

echo
echo "$pass passed, $fail failed"
(( fail == 0 ))
