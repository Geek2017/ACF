#!/usr/bin/env bash
# test-autohandoff.sh: unit and CLI tests for lib/afc/autohandoff.py and bin/afc-handoff, the guard
# that moves an agent's session on before its plan credits run out.
# Touches no live pane: a temp XDG_RUNTIME_DIR and settings file, and stubs for tmux, agents --who,
# claude-usage, agents --switch, collab.handoff, typing and notifications. One read-only dry run of
# the real fleet at the end, when one is running.
#
#   bash _tools/test-autohandoff.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
[[ $# -eq 0 ]] || { sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
T="$(mktemp -d /tmp/acf-test-handoff.XXXXXX)"
trap 'rm -rf "$T"' EXIT
# Never reach the live fleet (#363): no inherited tmux server, pane or collab store for the whole suite.
unset TMUX TMUX_PANE AGENTS_SOCK AGENTS_COLLAB_DB
export TMUX_TMPDIR="$T/tx" XDG_RUNTIME_DIR="$T/run"
mkdir -p "$TMUX_TMPDIR" "$XDG_RUNTIME_DIR"
pass=0; fail=0
ok()  { echo "  ok:   $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL: $1${2:+ ($2)}"; fail=$((fail + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1" "${3:-}"; fi; }

echo "1. Syntax and CLI arguments"
syn=$(python3 -I -m py_compile "$HERE/lib/afc/autohandoff.py" "$HERE/bin/afc-handoff" 2>&1); rc=$?
check "py_compile passes" '[[ $rc -eq 0 ]]' "$syn"
out=$(python3 -I "$HERE/bin/afc-handoff" --help 2>&1); rc=$?
check "--help exits 0 and names both commands" '[[ $rc -eq 0 && "$out" == *"afc-handoff tick"* && "$out" == *"afc-handoff pane"* ]]' "rc=$rc"
python3 -I "$HERE/bin/afc-handoff" >/dev/null 2>&1; rc=$?
check "no argument: exit 2" '[[ $rc -eq 2 ]]' "rc=$rc"
for a in "tick --bogus" "bogus" "pane" "pane 12" "pane %x" "pane %1 %2" "send" "send %1" "send %1 bad"; do
  # shellcheck disable=SC2086
  python3 -I "$HERE/bin/afc-handoff" $a >/dev/null 2>&1; rc=$?
  check "rejects '$a' with exit 2" '[[ $rc -eq 2 ]]' "rc=$rc"
done
out=$(AFC_AUTO_HANDOFF=off python3 -I "$HERE/bin/afc-handoff" tick --dry-run 2>&1); rc=$?
check "setting off: tick does nothing, exit 0" '[[ $rc -eq 0 && "$out" == *"off"* ]]' "rc=$rc $out"

echo "2. Figures, setting, decisions and actions (stubbed fleet)"
mkdir -p "$T/run" "$T/proj"
printf 'nick ~/.claude\nothers ~/.claude-others\n# old ~/.x\ncompany ~/.claude-company\n' > "$T/accounts"
printf 'main ~\nothers ~/.agy-homes/others\n# old ~/.agy-old\ncompany ~/.agy-homes/company\nkcai ~/.agy-homes/kcai\n' > "$T/accounts-agy"
printf 'main ~/.codex\n' > "$T/accounts-codex"
printf 'main ~/.gemini\n' > "$T/accounts-gemini"
printf 'notify-wait on\n' > "$T/settings"
py=$(XDG_RUNTIME_DIR="$T/run" AGENTS_SOCK=test-handoff AGENTS_SETTINGS="$T/settings" \
     AGENTS_ACCOUNTS="$T/accounts" AGENTS_ACCOUNTS_AGY="$T/accounts-agy" \
     AGENTS_ACCOUNTS_CODEX="$T/accounts-codex" AGENTS_ACCOUNTS_GEMINI="$T/accounts-gemini" \
     PROJ="$T/proj" python3 -I -B - "$HERE/lib/afc" 2>&1 <<'PY'
import os, sys, time
sys.path.insert(0, sys.argv[1])
import autohandoff as ah, collab

R = "─" * 30
IDLE = f"● Done.\n{R}\n❯ \n{R}\n  ⏵⏵ bypass permissions on\n"
HIT = f"● Working on it\nYou've hit your limit · resets 5pm\n{R}\n❯ \n{R}\n  ⏵⏵ bypass permissions on\n"
DRAFT = f"● Done.\n{R}\n❯ half a prompt\n{R}\n"
MODAL = "● Edit\n Do you want to proceed?\n ❯ 1. Yes\n   2. No\n"
FLOW = IDLE + "◯ qa-emu-work  ▰▰▰▰▱▱  2h22m · ↓ 1.6m\n"
PROJ = os.environ["PROJ"]
results = []
def t(name, cond, info=""):
    results.append((name, bool(cond), info))

# ---- figures and setting
t("parse S/W, scoped cap left out", ah.parse_top("S12% W30%! O5%") == 30)
t("parse week only (Codex style)", ah.parse_top("W1%") == 1)
t("parse an error line -> None", ah.parse_top("nick: HTTP 429") is None and ah.parse_top("") is None)
t("parse a session figure", ah.parse_top("S96% W10%") == 96)
os.environ.pop("AFC_AUTO_HANDOFF", None)
t("setting missing -> default 95", ah.threshold() == 95)
for raw, want in (("off", 0), ("0", 0), ("90", 90), ("40", 50), ("100", 99), ("abc", 95)):
    os.environ["AFC_AUTO_HANDOFF"] = raw
    t(f"setting {raw!r} -> {want}", ah.threshold() == want, ah.threshold())
os.environ.pop("AFC_AUTO_HANDOFF")
with open(os.environ["AGENTS_SETTINGS"], "a") as f:
    f.write("auto-handoff 90   # from the file\n")
t("setting read from the settings file", ah.threshold() == 90)
t("accounts file: names in order, comments out", ah.claude_accounts() == ["nick", "others", "company"])

panes_dir = os.path.join(os.environ["XDG_RUNTIME_DIR"], "afc-panes")
os.makedirs(panes_dir, exist_ok=True)
def status(num, figs, age=0):
    path = os.path.join(panes_dir, str(num))
    with open(path, "w") as f:
        f.write(f"Opus 5.5|high|{figs}|81k 8%\n")
    then = time.time() - age
    os.utime(path, (then, then))
now = time.time()
status(1, "S96% W40%")
t("status line: fresh figure read", ah.status_top("%1", now) == 96)
status(2, "S96% W40%", age=ah.FRESH_SEC + 60)
t("status line: stale figure ignored", ah.status_top("%2", now) is None)
t("status line: missing file -> None", ah.status_top("%77", now) is None)
with open(os.path.join(panes_dir, "3"), "w") as f:
    f.write("garbage\n")
t("status line: malformed -> None", ah.status_top("%3", now) is None)
t("room: best below limit - margin", ah.best_room({"nick": 22, "company": 50}, 95) == "nick")
t("room: 85 is not below 95 - 10 (boundary)", ah.best_room({"nick": 85}, 95) == "")
t("room: 84 is", ah.best_room({"nick": 84}, 95) == "nick")

# ---- stubs
TOOLS, SCREENS, WHO, API, AGY_API, BG = {}, {}, {}, {}, {}, {}
calls = {"switch": [], "hswitch": [], "notify": [], "handoff": [], "typed": [], "menu": []}
collab.agent_tool = lambda pid: TOOLS.get(pid, "agent")
collab.asleep_spec = lambda pid: None
ah.capture = lambda pane: SCREENS.get(pane, "")
ah.who = lambda pid: WHO.get(pid, ("", ""))
ah.api_top = lambda acct: API.get(acct)
ah.agy_api_top = lambda acct, group="G": AGY_API.get((acct, group), AGY_API.get(acct))
ah.bg_shell = lambda pid: BG.get(pid, False)
ah.notify = lambda msg: calls["notify"].append(msg)
CLIENT = ["/dev/pts/9"]
ah._active_client = lambda: CLIENT[0]
_orig_tmx = collab.tmx
def fake_tmx(*args):
    if args and args[0] == "display-menu":
        calls["menu"].append(list(args))
        return ""
    return ""
collab.tmx = fake_tmx
SWITCH_OK = [True]
def fake_switch(acct, p):
    calls["switch"].append((acct, p["pane"], p["pid"]))
    return (True, "") if SWITCH_OK[0] else (False, "pane not restarted")
ah.run_switch = fake_switch
def fake_hswitch(spec, p, how="handoff"):
    calls["hswitch"].append((spec, p["pane"], p["pid"], how))
    return (True, "") if SWITCH_OK[0] else (False, "pane not restarted")
ah.run_handoff_switch = fake_hswitch
def fake_handoff(caller, src, dst, note="", deliver=True, one_shot=False):
    calls["handoff"].append((caller, src, dst, one_shot))
    return {"brief_path": "/tmp/brief.md", "transferred": 0}
collab.handoff = fake_handoff
collab._type_into = lambda pane, payload, **kw: calls["typed"].append((pane["pane"], payload))

def pane(num, agent, pid, **kw):
    p = {"pane": f"%{num}", "agent": agent, "window": "@1", "project": "proj", "pid": str(pid), "path": PROJ,
         "busy": "0", "bgshell": "", "in_mode": "0", "alt": "0", "state": "done", "c_chat": "", "c_member": ""}
    p.update(kw)
    return p
def reset():
    for k in calls: calls[k].clear()
    for f in os.listdir(panes_dir):
        if f.startswith("handoff-"):
            os.remove(os.path.join(panes_dir, f))
def claude(num, agent, pid, acct, figs, screen=IDLE, **kw):
    TOOLS[str(pid)] = "Claude"; WHO[str(pid)] = ("claude", acct); SCREENS[f"%{num}"] = screen
    if figs: status(num, figs)
    return pane(num, agent, pid, **kw)

THR = 95
A = claude(11, "lynx", 1001, "others", "S96% W40%")
N = claude(12, "duck", 1002, "nick", "S3% W22%")
API.update({"others": 96, "company": None})
P = [A, N]

# ---- normal: close to the limit -> switch to the account with the most room
reset()
act, why = ah.evaluate(A, P, time.time(), THR)
t("96% used, nick at 22%: switch to nick", act == "switch" and calls["switch"] == [("nick", "%11", "1001")], (act, why, calls))
t("switch: user told, same chat", calls["notify"] and "same chat" in calls["notify"][0], calls["notify"])
st = ah._load("%11")
t("switch recorded, no continue after a pre-emptive move", st.get("action") == "switch" and not st.get("cont_until"), st)
act, _ = ah.evaluate(A, P, time.time(), THR)
t("second look within the cooldown: no second move", act == "cooldown" and len(calls["switch"]) == 1, act)

# ---- boundaries of the limit
reset(); status(11, "S94% W40%"); API["others"] = 94
act, why = ah.evaluate(A, P, time.time(), THR)
t("94% (one below the limit): nothing", act == "none" and not calls["switch"], (act, why))
reset(); status(11, "S95% W40%"); API["others"] = 50
act, why = ah.evaluate(A, P, time.time(), THR)
t("95% (at the limit, status line higher than claude-usage): switch", act == "switch", (act, why))
reset(); status(11, "S10% W40%"); API["others"] = 97
act, why = ah.evaluate(A, P, time.time(), THR)
t("status line low: the 30-s round trusts it (claude-usage not asked)", act == "none", (act, why))

# ---- not idle: never restarted
status(11, "S96% W40%"); API["others"] = 96
for label, kw, screen in (("busy turn", {"busy": "1"}, IDLE), ("background shell mark", {"bgshell": "5"}, IDLE),
                          ("asking you", {"state": "wait"}, IDLE), ("copy mode", {"in_mode": "1"}, IDLE),
                          ("council pane", {"c_member": "x"}, IDLE), ("unsent draft", {}, DRAFT),
                          ("dialog open", {}, MODAL), ("background workflow", {}, FLOW)):
    reset(); SCREENS["%11"] = screen
    act, why = ah.evaluate(dict(A, **kw), P, time.time(), THR)
    t(f"not idle ({label}): skip, no move", act == "skip" and not calls["switch"], (act, why))
SCREENS["%11"] = IDLE
reset(); BG["1001"] = True
act, why = ah.evaluate(A, P, time.time(), THR)
t("live background shell under Claude: skip", act == "skip" and not calls["switch"], (act, why))
BG.clear()

# ---- no room: alert once per account, never wake a peer before a cut-off
reset(); status(12, "S3% W88%")
act, why = ah.evaluate(A, P, time.time(), THR)
t("no account with room: alert, no move, no peer", act == "alert" and not calls["switch"] and not calls["handoff"], (act, why))
B = claude(13, "mole", 1003, "others", "S96% W40%")
act, why = ah.evaluate(B, P + [B], time.time(), THR)
t("second pane on the same account: no second alert", act == "cooldown" and len(calls["notify"]) == 1, (act, why))
status(12, "S3% W22%")

# ---- failed switch
reset(); SWITCH_OK[0] = False
act, why = ah.evaluate(A, P, time.time(), THR)
t("switch that leaves the pane as it was: failed, told", act == "failed" and "failed" in calls["notify"][0], (act, calls["notify"]))
SWITCH_OK[0] = True

# ---- cut off: switch, then continue once the chat is back
reset(); SCREENS["%11"] = HIT
act, why = ah.evaluate(dict(A, busy="1"), P, time.time(), THR)
t("cut off (busy mark stale): switch", act == "switch", (act, why))
st = ah._load("%11")
t("cut off: continue is pending", st.get("cont_until", 0) > time.time(), st)
A2 = dict(A, pid="2001"); TOOLS["2001"] = "Claude"; WHO["2001"] = ("claude", "nick"); SCREENS["%11"] = HIT
act, why = ah.evaluate(A2, P, time.time(), THR, dry_run=True)
t("dry run: would continue, types nothing", act == "would-continue" and not calls["typed"], (act, why))
act, why = ah.evaluate(A2, P, time.time(), THR)
t("chat back on nick: continue typed once", act == "continue" and calls["typed"] == [("%11", "continue")], (act, calls["typed"]))
act, _ = ah.evaluate(A2, P, time.time(), THR)
t("after continue: cooldown, nothing typed again", act == "cooldown" and len(calls["typed"]) == 1, act)
reset()
ah._save("%11", {"at": time.time(), "action": "switch", "to": "nick", "cont_until": time.time() - 1})
act, why = ah.evaluate(A2, P, time.time(), THR)
t("chat not back in time: told, nothing typed", act == "alert" and not calls["typed"] and calls["notify"], (act, why))
reset()
ah._save("%11", {"at": time.time(), "action": "switch", "to": "nick", "cont_until": time.time() + 60})
act, why = ah.evaluate(dict(A2, busy="1"), P, time.time(), THR)
t("chat back but busy: continue waits", act == "wait" and not calls["typed"], (act, why))

# ---- cut off, no account with room: idle peer of the project takes over
reset(); status(12, "S3% W88%"); SCREENS["%11"] = HIT
Q = pane(14, "otter", 1004); TOOLS["1004"] = "Antigravity"; SCREENS["%14"] = IDLE
act, why = ah.evaluate(A, [A, N, Q], time.time(), THR)
t("cut off, no room: idle Antigravity peer takes over", act == "peer" and calls["handoff"] == [("%11", "@lynx", "@otter", True)], (act, why, calls["handoff"]))
reset()
act, why = ah.evaluate(A, [A, dict(N, busy="1"), Q, B], time.time(), THR, dry_run=True)
t("same-account and busy peers are never picked", act == "would-peer" and "@otter" in why, (act, why))
reset(); SCREENS["%14"] = DRAFT
act, why = ah.evaluate(A, [A, Q, B], time.time(), THR)
t("only peer has a draft: alert, no handoff", act == "alert" and not calls["handoff"], (act, why))
reset(); SCREENS["%14"] = IDLE
Qx = dict(Q, project="other")
act, why = ah.evaluate(A, [A, Qx], time.time(), THR)
t("a peer of another project is never picked", act == "alert" and not calls["handoff"], (act, why))

# ---- other tools (Codex): act on a cut-off only, and never pick a spent Antigravity peer
reset()
X = pane(15, "wren", 1015); TOOLS["1015"] = "Codex"; WHO["1015"] = ("codex", "main"); SCREENS["%15"] = IDLE
act, why = ah.evaluate(X, [X, Q], time.time(), THR)
t("Codex not cut off: nothing", act == "none", (act, why))
SCREENS["%15"] = HIT
act, why = ah.evaluate(X, [X, Q], time.time(), THR)
t("Codex cut off: peer takes over", act == "peer" and calls["handoff"][0][2] == "@otter", (act, why))
# Same cut-off fingerprint does NOT repeat even after COOLDOWN_SEC + 60
act, why = ah.evaluate(X, [X, Q], time.time() + ah.COOLDOWN_SEC + 60, THR)
t("same cut-off screen after 30m: deduped, no repeat spam", act == "cooldown" and len(calls["handoff"]) == 1, (act, why, len(calls["handoff"])))
# Spent Antigravity peer is never picked by pick_peer
reset(); WHO["1004"] = ("agy", "others"); AGY_API["others"] = 100
act, why = ah.evaluate(X, [X, Q], time.time(), THR)
t("Codex cut off: spent Antigravity peer skipped (alert instead)", act == "alert" and not calls["handoff"], (act, why))
WHO["1004"] = ("", ""); AGY_API.clear()

# ---- Antigravity quota parsing, model group, cyclic next account
t("parse_agy_used G group (left -> used)", ah.parse_agy_used("left G:S86.02% W96.43% C:S100.00% W0.00%!", "G") == 14)
t("parse_agy_used C group", ah.parse_agy_used("left G:S86.02% W96.43% C:S100.00% W0.00%!", "C") == 100)
t("parse_agy_used A group", ah.parse_agy_used("left G:S100.00% A:W48.20%", "A") == 52)
t("parse_agy_used boundary 5.60% left -> 94% used", ah.parse_agy_used("left G:S5.60% W90.00%", "G") == 94)
t("parse_agy_used boundary 5.00% left -> 95% used", ah.parse_agy_used("left G:S5.00% W90.00%", "G") == 95)
t("parse_agy_used checking/no data -> None", ah.parse_agy_used("checking", "G") is None and ah.parse_agy_used("no data: agy not signed in", "G") is None)
t("agy_accounts order, comments out", ah.agy_accounts() == ["main", "others", "company", "kcai"], ah.agy_accounts())
with open(os.path.join(panes_dir, "x5001"), "w") as f:
    f.write("Claude Sonnet 5|high||100k 20%\n")
t("agy_model_group from x<pid> Claude -> C", ah.agy_model_group("5001", "") == "C")
t("agy_model_group from footer Argon -> A", ah.agy_model_group("5999", "? for shortcuts  Argon 2 · high\n") == "A")
t("agy_model_group default Gemini -> G", ah.agy_model_group("5999", "? for shortcuts  Gemini 4 Neon · high\n") == "G")
t("next_agy_account ties broken by cyclic order after others -> company",
  ah.next_agy_account("others", {"main": 14, "company": 0, "kcai": 0}, 95) == "company")
t("next_agy_account wraps kcai -> main",
  ah.next_agy_account("kcai", {"main": 0, "others": 0, "company": 20}, 95) == "main")
t("next_agy_account boundary 85% rejected, 84% accepted",
  ah.next_agy_account("others", {"company": 85}, 95) == "" and ah.next_agy_account("others", {"company": 84}, 95) == "company")

# ---- Antigravity proactive & cut-off handoff to next agy account
def agy_pane(num, agent, pid, acct, screen=IDLE, **kw):
    TOOLS[str(pid)] = "Antigravity"; WHO[str(pid)] = ("agy", acct); SCREENS[f"%{num}"] = screen
    return pane(num, agent, pid, **kw)

G = agy_pane(15, "wren", 1005, "others", IDLE)
reset(); AGY_API.update({"others": 94, "company": 0, "kcai": 0, "main": 14})
act, why = ah.evaluate(G, [G, Q], time.time(), THR)
t("Antigravity at 94% (below 95%): nothing", act == "none" and not calls["hswitch"], (act, why))
reset(); AGY_API["others"] = 95
act, why = ah.evaluate(G, [G, Q], time.time(), THR)
t("Antigravity at 95% (about to exhaust): switches to next agy account (company) with handoff",
  act == "switch" and calls["hswitch"] == [("agy:company", "%15", "1005", "handoff")], (act, why, calls["hswitch"]))
reset(); SCREENS["%15"] = HIT; AGY_API["others"] = 80
act, why = ah.evaluate(G, [G, Q], time.time(), THR)
t("Antigravity cut off (even if cache stale): switches to company with handoff-continue",
  act == "switch" and calls["hswitch"] == [("agy:company", "%15", "1005", "handoff-continue")], (act, why, calls["hswitch"]))

# ---- Antigravity background task protection (never kill running ./dev.sh)
BG_FOOT = "  ● [07:22:37] ./dev.sh running\n? for shortcuts  Gemini 4 Neon · xhigh · 1 task(s) · /tasks\n"
reset(); SCREENS["%15"] = IDLE + BG_FOOT; AGY_API["others"] = 96
act, why = ah.evaluate(G, [G, Q], time.time(), THR)
t("Antigravity proactive with bg task: skip, no respawn", act == "skip" and not calls["hswitch"], (act, why))
Q_MAIN = agy_pane(18, "deer", 1008, "main", IDLE)
Q_SAME = agy_pane(19, "orca", 1009, "others", IDLE)
reset(); SCREENS["%15"] = HIT + BG_FOOT; AGY_API.update({"others": 100, "company": 0, "main": 14})
act, why = ah.evaluate(G, [G, Q_SAME, Q_MAIN], time.time(), THR)
t("Antigravity cut off with bg task: skips same-acct peer @orca, hands to spare @deer",
  act == "peer" and not calls["hswitch"] and calls["handoff"] == [("%15", "@wren", "@deer", True)], (act, why, calls))

# ---- Antigravity: cold-cache "checking" waits cleanly up to WARM_WAIT_SEC, switches once warm, else falls through to ask
reset(); SCREENS["%15"] = IDLE
AGY_API.update({"others": 96, "company": None, "kcai": None, "main": 90})
ah._memo[("agy_raw", "company")] = "checking"
ah._memo[("agy_raw", "kcai")] = "checking"
t_warm = time.time()
act, why = ah.evaluate(G, [G, N], t_warm, THR)
t("cold agy cache ('checking'): waits instead of false ask",
  act == "wait" and "warming" in why and not calls["menu"] and not calls["hswitch"], (act, why))
# Still warming at +30s -> waits again
act, why = ah.evaluate(G, [G, N], t_warm + 30, THR)
t("still warming at +30s: keeps waiting", act == "wait" and not calls["menu"], (act, why))
# Once company warms up (0% used) -> immediately passes to company!
AGY_API["company"] = 0; ah._memo.pop(("agy_raw", "company"), None)
act, why = ah.evaluate(G, [G, N], t_warm + 35, THR)
t("after warming completes: passes to agy:company",
  act == "switch" and calls["hswitch"] == [("agy:company", "%15", "1005", "handoff")], (act, why, calls["hswitch"]))
# If warming hangs past WARM_WAIT_SEC (90s), bounded fallback to ask_where
reset(); AGY_API.update({"others": 96, "company": None, "kcai": None, "main": 90})
ah._memo[("agy_raw", "company")] = "checking"
act, _ = ah.evaluate(G, [G, N], t_warm, THR)
act, why = ah.evaluate(G, [G, N], t_warm + ah.WARM_WAIT_SEC + 5, THR)
t("warming past WARM_WAIT_SEC: bounded fallback to ask", act == "ask" and len(calls["menu"]) == 1, (act, why))
ah._memo.clear()

# ---- Antigravity: NO other agy account has room -> ask user where to pass it
reset(); SCREENS["%15"] = IDLE
AGY_API.update({"others": 96, "company": 92, "kcai": 88, "main": 85})
status(12, "S3% W22%"); API["nick"] = 22
t0 = time.time()
act, why = ah.evaluate(G, [G, N, Q_SAME], t0, THR)
t("Antigravity low quota, no spare agy acct: asks user via display-menu -M",
  act == "ask" and not calls["hswitch"] and not calls["handoff"] and len(calls["menu"]) == 1, (act, why, calls))
m_argv = calls["menu"][0]
t("ask menu passes -M and uses empty hotkeys '' on every item",
  m_argv[:2] == ["display-menu", "-M"] and "Peer: @duck" in " ".join(m_argv) and "@orca" not in " ".join(m_argv)
  and "Switch pane -> Claude nick" in " ".join(m_argv), m_argv)
# Verify every (label, key, cmd) item after -T <title> has key == '' (no accidental letter stealing)
items_tail = m_argv[m_argv.index("-T") + 2:]
hotkeys = []
idx = 0
while idx < len(items_tail):
    if items_tail[idx] == "":
        idx += 1
        continue
    hotkeys.append(items_tail[idx + 1])
    idx += 3
t("ask menu has zero single-letter hotkeys", all(k == "" for k in hotkeys) and len(hotkeys) >= 3, hotkeys)
# Proactive ask does NOT repeat 40 minutes later
act, why = ah.evaluate(G, [G, N, Q_SAME], t0 + 2400, THR)
t("proactive ask does not spam again 40m later", act == "cooldown" and len(calls["menu"]) == 1, (act, why))
# If a real cut-off happens 2 minutes after proactive ask, it asks immediately (not held back by 30m cooldown)
SCREENS["%15"] = HIT
act, why = ah.evaluate(G, [G, N, Q_SAME], t0 + 120, THR)
t("cut-off shortly after proactive ask upgrades and asks once", act == "ask" and len(calls["menu"]) == 2, (act, why))
# Same cut-off does NOT spam again 40 minutes later
act, why = ah.evaluate(G, [G, N, Q_SAME], t0 + 2600, THR)
t("cut-off ask does not spam again 40m later", act == "cooldown" and len(calls["menu"]) == 2, (act, why))
AGY_API.update({"others": 100, "company": 0, "kcai": 0, "main": 14})

# ---- Antigravity's feedback question stands where its input box was (the screen of agy 1.5.26)
ASK = " How's the CLI experience so far? Help us improve:\n [1] Good  [2] Fine  [3] Bad  [0] Skip\n\n"
FOOT = "? for shortcuts                        Gemini 4 Neon · high\n"
SENT = f"{R}\n> [collab #8 from @zebu] look at ticket 20\n  status=wait_user (ui/normal)\n\n● Ran (afc-ticket show 20)\n\n"
CUT = ("⚠  Individual quota reached. Please upgrade your\nsubscription to increase your limits. Resets in 1h6m33s.\n"
       "Error ID: dbe7641f-2ff8-414d-a2f3-43908de86dda-181\n\n")
reset(); SCREENS["%15"] = SENT + CUT + ASK + FOOT; SCREENS["%14"] = IDLE
t("feedback question: an idle pane it is not", ah.idle_reason(G, SCREENS["%15"]) == "feedback question open", ah.idle_reason(G, SCREENS["%15"]))
act, why = ah.evaluate(G, [G, Q], time.time(), THR)
t("Antigravity cut off, feedback question where its box was: passes to next agy account",
  act == "switch" and calls["hswitch"] == [("agy:company", "%15", "1005", "handoff-continue")], (act, why, calls["hswitch"]))
reset(); SCREENS["%15"] = SENT + CUT + ASK.replace("? Help us improve:", "? Help us\n improve:") + FOOT
act, why = ah.evaluate(dict(G, busy="1"), [G, Q], time.time(), THR, dry_run=True)
t("the question wrapped in a narrow pane, busy mark stale: would switch to next agy",
  act == "would-switch" and "agy company" in why, (act, why))
reset(); AGY_API["others"] = 50; SCREENS["%15"] = SENT + "● Done.\n\n" + ASK + FOOT
act, why = ah.evaluate(G, [G, Q], time.time(), THR)
t("feedback question, not cut off: nothing", act == "none" and not calls["hswitch"], (act, why))
reset(); SCREENS["%15"] = HIT; SCREENS["%14"] = SENT + "● Done.\n\n" + ASK + FOOT
act, why = ah.evaluate(X, [X, Q], time.time(), THR)
t("a peer that shows the feedback question is never picked", act == "alert" and not calls["handoff"], (act, why))
reset(); AGY_API["others"] = 100; SCREENS["%14"] = IDLE; SCREENS["%15"] = CUT + ASK + f"{R}\n> half a prompt\n{R}\n" + FOOT
act, why = ah.evaluate(G, [G, Q], time.time(), THR)
t("the question's words above an input box with a draft: skip, no handoff", act == "skip" and why == "unsent draft" and not calls["hswitch"], (act, why))
reset(); AGY_API["others"] = 50; SCREENS["%15"] = SENT + CUT + ASK + "● It works again\n" + FOOT
act, why = ah.evaluate(G, [G, Q], time.time(), THR)
t("output below the question: not the question, no handoff", act != "switch" and not calls["hswitch"], (act, why))
reset(); SCREENS["%15"] = IDLE
act, why = ah.evaluate(pane(16, "", 1006), [], time.time(), THR)
t("plain terminal: nothing", act == "none", (act, why))
status(11, "S96% W40%"); status(12, "S3% W22%")

# ---- dry run changes nothing; run() bounded to MAX_ACTIONS
reset(); SCREENS["%11"] = IDLE
act, why = ah.evaluate(A, P, time.time(), THR, dry_run=True)
t("dry run: would switch, no call, no state", act == "would-switch" and not calls["switch"] and not ah._load("%11"), (act, why))
many = [claude(20 + i, f"a{i}", 3000 + i, "others", "S97% W40%") for i in range(5)] + [N]
ah.list_panes = lambda: many
ah.threshold = lambda: 95
reset()
res = ah.run()
moved = [r for r in res if r[1] == "switch"]
t("one run moves at most MAX_ACTIONS panes", len(moved) == ah.MAX_ACTIONS and len(calls["switch"]) == ah.MAX_ACTIONS, [r[1] for r in res])
res = ah.run(only="%24")
t("pane mode looks at that pane only", [r[0]["pane"] for r in res] == ["%24"] and res[0][1] == "switch", res)

for name, good, info in results:
    print(("PASS " if good else "FAIL ") + name + ("" if good else f"   {info}"))
PY
)
while IFS= read -r line; do
  case "$line" in
    "PASS "*) ok "${line#PASS }" ;;
    "FAIL "*) bad "${line#FAIL }" ;;
    *) [[ -n "$line" ]] && bad "python: $line" ;;
  esac
done <<< "$py"

echo "3. Fleet wiring"
check "bin/agents passes bash -n" 'bash -n "$HERE/bin/agents"'
check "agents runs it after each finished turn" 'grep -q "afc-handoff pane" "$HERE/bin/agents"'
check "agents watcher runs it every 30 s" 'grep -q "afc-handoff\" tick" "$HERE/bin/agents"'
check "agents --switch supports non-Claude account handoff and handoff-continue" 'grep -q "handoff-continue" "$HERE/bin/agents"'
check "settings file documents auto-handoff" 'grep -q "^#auto-handoff 95" "$HERE/config/agents/settings"'

echo "4. This machine (read-only dry run)"
# The suite runs with no live tmux server (#363), so this runs only against a fleet the suite starts.
if tmux -L "${AGENTS_SOCK:-agents}" has-session 2>/dev/null; then
  out=$(python3 -I "$HERE/bin/afc-handoff" tick --dry-run 2>&1); rc=$?
  check "dry run over the live fleet exits 0" '[[ $rc -eq 0 ]]' "rc=$rc $out"
  # the action is the third word: "cooldown  peer 25s ago" (a move the fleet made before) is no move
  moved=$(awk '$3 == "switch" || $3 == "peer" || $3 == "ask"' <<< "$out")
  check "dry run moves nothing" '[[ -z "$moved" ]]' "$out"
else
  echo "  skip  no fleet running (by design: suites never reach the live fleet)"
fi

echo "5. End-to-end sandboxed tmux test (real afc-handoff -> agents --switch agy:company)"
if command -v tmux >/dev/null 2>&1; then
  E2E="$T/e2e"; EH="$E2E/home"; ESOCK="acftest-ah-$$"
  mkdir -p "$EH/.local/bin" "$EH/.local/lib/afc" "$EH/.config/agents" "$E2E/run" "$E2E/proj" "$EH/.agy-homes/others/.gemini" "$EH/.agy-homes/company/.gemini"
  chmod 700 "$E2E/run"
  ln -s "$(command -v tmux)" "$EH/.local/bin/tmux"
  ln -s "$HERE/bin/agents" "$EH/.local/bin/agents"
  ln -s "$HERE/bin/afc-handoff" "$EH/.local/bin/afc-handoff"
  for f in "$HERE"/lib/afc/*.py; do ln -s "$f" "$EH/.local/lib/afc/$(basename "$f")"; done
  printf 'main ~\nothers ~/.agy-homes/others\ncompany ~/.agy-homes/company\n' > "$EH/.config/agents/accounts-agy"
  printf 'start-gap 0\nnotify-wait off\n' > "$EH/.config/agents/settings"
  printf 'P1 %s\n' "$E2E/proj" > "$EH/.config/agents/projects"
  cat > "$EH/.local/bin/agy" <<'EOF'
#!/bin/bash
echo "HOME=$HOME | ARGS=$*" >> "$REAL_LOG"
printf '● Ready.\n──────────────────────────────\n> \n──────────────────────────────\n? for shortcuts   Gemini 4 Neon · high\n'
while :; do sleep 3600; done
EOF
  cat > "$EH/.local/bin/llm-usage" <<'EOF'
#!/bin/bash
case "$1" in
  "agy others")  echo "left G:S4.00% W50.00%" ;;
  "agy company") echo "left G:S100.00% W100.00%" ;;
  "agy main")    echo "left G:S20.00% W50.00%" ;;
esac
EOF
  cat > "$EH/.local/bin/afc-agent-info" <<'EOF'
#!/bin/bash
if [[ "$1" == --chat && "$2" == agy ]]; then printf 'chat-e2e-1\t/tmp/fake.db\n'; else echo 'Gemini 4 Neon|high||10k 5%'; fi
EOF
  cat > "$EH/.local/bin/afc-logs" <<'EOF'
#!/bin/bash
if [[ "$1" == file ]]; then
  f="$HOME/handover-$2.md"
  echo "# Handover $2" > "$f"
  echo "$f"
fi
exit 0
EOF
  cat > "$EH/.local/bin/notify-send" <<'EOF'
#!/bin/bash
exit 0
EOF
  chmod +x "$EH/.local/bin/agy" "$EH/.local/bin/llm-usage" "$EH/.local/bin/afc-agent-info" "$EH/.local/bin/afc-logs" "$EH/.local/bin/notify-send"
  e2e_env() {
    env -u TMUX -u TMUX_PANE -u AGENTS_ACCOUNTS -u AGENTS_ACCOUNTS_AGY -u AGENTS_SETTINGS -u AGENTS_LIST -u AFC_AUTO_HANDOFF \
      HOME="$EH" REAL_LOG="$E2E/started.log" XDG_RUNTIME_DIR="$E2E/run" AGENTS_SOCK="$ESOCK" \
      AGENTS_LOAD="$E2E/load" PATH="$EH/.local/bin:/usr/local/bin:/usr/bin:/bin" "$@"
  }
  echo "0 10 30" > "$E2E/load"
  e2e_env tmux -L "$ESOCK" new-session -d -s agents -n P1 -c "$E2E/proj" "$EH/.local/bin/agents --pane agy-bypass 0 others"
  epane=$(e2e_env tmux -L "$ESOCK" display-message -p -t agents:1.1 '#{pane_id}')
  e2e_env tmux -L "$ESOCK" set-option -p -t "$epane" @agent wren
  e2e_env tmux -L "$ESOCK" set-option -p -t "$epane" @role lead
  e2e_env tmux -L "$ESOCK" set-option -p -t "$epane" @busy 0
  # Wait for stub agy to render its prompt
  for _ in $(seq 30); do
    grep -q 'others' "$E2E/started.log" 2>/dev/null && e2e_env tmux -L "$ESOCK" capture-pane -p -t "$epane" | grep -q 'for shortcuts' && break
    sleep 0.2
  done
  pid_before=$(e2e_env tmux -L "$ESOCK" display-message -p -t "$epane" '#{pane_pid}')
  out=$(e2e_env "$EH/.local/bin/afc-handoff" tick 2>&1); rc=$?
  for _ in $(seq 30); do
    grep -q 'company' "$E2E/started.log" 2>/dev/null && break
    sleep 0.2
  done
  pid_after=$(e2e_env tmux -L "$ESOCK" display-message -p -t "$epane" '#{pane_pid}')
  role_after=$(e2e_env tmux -L "$ESOCK" display-message -p -t "$epane" '#{@role}')
  agent_after=$(e2e_env tmux -L "$ESOCK" display-message -p -t "$epane" '#{@agent}')
  last_line=$(tail -n 1 "$E2E/started.log" 2>/dev/null || true)
  e2e_env tmux -L "$ESOCK" kill-server 2>/dev/null || true
  check "E2E: afc-handoff tick switches agy:others (96%) -> agy:company (0%)" \
    '[[ $rc -eq 0 && "$out" == *"switch"* && "$out" == *"agy:others -> agy:company"* ]]' "rc=$rc out=$out"
  check "E2E: pane respawned with new PID on company HOME" \
    '[[ -n "$pid_after" && "$pid_after" != "$pid_before" && "$last_line" == *"HOME=$EH/.agy-homes/company"* ]]' "before=$pid_before after=$pid_after line=$last_line"
  check "E2E: preserved --dangerously-skip-permissions (bypass) and passed handover brief" \
    '[[ "$last_line" == *"--dangerously-skip-permissions"* && "$last_line" == *"--prompt-interactive"* && "$last_line" == *"handover-chat-e2e-1.md"* ]]' "$last_line"
  check "E2E: preserved @role=lead and @agent=wren across respawn" \
    '[[ "$role_after" == "lead" && "$agent_after" == "wren" ]]' "role=$role_after agent=$agent_after"
else
  echo "  skip  tmux not installed"
fi

echo
echo "afc-handoff: $pass passed, $fail failed"
(( fail == 0 ))
