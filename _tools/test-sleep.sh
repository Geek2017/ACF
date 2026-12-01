#!/usr/bin/env bash
# test-sleep.sh: unit and tmux integration tests for lib/afc/sleep.py, bin/afc-sleep and the
# sleep/wake parts of bin/agents (--sleep, --wake, --spec, --pane asleep, the saved layout).
#
# Runs in a throw-away sandbox under /tmp with a stub claude and its own tmux server: no real
# model is called and no live fleet pane is touched.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
SBX=$(mktemp -d /tmp/acf-sleep-test.XXXXXX)
H="$SBX/home"; RT="$SBX/rt"; SOCK="acfsleep-$$"; PROJ="$SBX/proj"; WALL="$SBX/wall"

sb() {
  env -u TMUX -u TMUX_PANE -u CLAUDECODE -u CLAUDE_CONFIG_DIR -u CODEX_HOME -u GEMINI_CLI_HOME \
      -u AGENTS_LIST -u AGENTS_ACCOUNTS -u AGENTS_CLAUDE \
      HOME="$H" XDG_RUNTIME_DIR="$RT" AGENTS_SOCK="$SOCK" AGENTS_SETTINGS="$H/.config/agents/settings" \
      AGENTS_LAYOUT="$SBX/layout" AGENTS_LAYOUT_EVERY=2 AGENTS_STAT="$WALL/memory.stat" \
      AGENTS_LOAD="$SBX/load-calm" PATH="$H/.local/bin:/usr/local/bin:/usr/bin:/bin" "$@"
}
tm() { sb tmux -L "$SOCK" "$@"; }
cleanup() { tm kill-server 2>/dev/null; [[ -n "${WATCH:-}" ]] && kill "$WATCH" 2>/dev/null; rm -rf "$SBX"; }
trap cleanup EXIT

mkdir -p "$H/.local/bin" "$H/.local/lib/afc" "$H/.config/agents" "$H/.claude" "$RT" "$WALL" \
         "$PROJ/a" "$PROJ/b" "$PROJ/c" "$PROJ/d" "$PROJ/e"
chmod 700 "$RT"
ln -s "$(command -v tmux)" "$H/.local/bin/tmux"
for f in agents afc-sleep afc-resume; do ln -s "$HERE/bin/$f" "$H/.local/bin/$f"; done
for f in collab.py state.py sleep.py resume.py; do ln -s "$HERE/lib/afc/$f" "$H/.local/lib/afc/$f"; done
printf 'main ~/.claude\n' > "$H/.config/agents/accounts"
SET="$H/.config/agents/settings"
printf 'auto-sleep off\nauto-resume off\n' > "$SET"
echo "0 10 30" > "$SBX/load-calm"
room() { printf 'anon 2000000000\nfile 3700000000\n'  > "$WALL/memory.stat"; }
full() { printf 'anon 11600000000\nfile 3700000000\n' > "$WALL/memory.stat"; }
echo 12884901888 > "$WALL/memory.high"; room

pass=0; fail=0
ok()  { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; [[ -z "${2:-}" ]] || printf '        %s\n' "${2:0:700}"; }
has() { if [[ "$2" == *"$3"* ]]; then ok "$1"; else bad "$1" "missing '$3' in: $2"; fi; }

# ---- Unit tests (lib/afc/sleep.py, collab.asleep_spec, collab._targets) ----
if sb python3 - "$HERE/lib/afc" "$SET" "$PROJ/a" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[1])
SET, FOLDER = sys.argv[2], sys.argv[3]
import collab, sleep

RULE = "────────────────────────────────────\n"
IDLE = "All done.\n" + RULE + "❯ \n" + RULE
DRAFT = "All done.\n" + RULE + "❯ keep this text\n" + RULE
SUGGEST = "All done.\n" + RULE + "\x1b[39m❯ \x1b[2mcommit\x1b[0m   \n" + RULE
PANE = {"pane": "%1", "agent": "ant", "window": "@1", "pid": "111", "busy": "0", "in_mode": "0",
        "state": "done", "since": "5", "c_chat": "", "c_member": "", "asleep": ""}

# 1. Dim text: a suggestion is dim, colour numbers are not the dim flag
assert sleep.split_dim(SUGGEST)[0].count("commit") == 1 and "commit" not in sleep.split_dim(SUGGEST)[1]
assert sleep.split_dim("a\x1b[2mb\nc\x1b[22md") == ("ab\ncd", "a\nd"), "newlines of dim text are kept"
assert sleep.split_dim("") == ("", "")
assert sleep._dim_after("38;2;2;2;2", False) is False and sleep._dim_after("38;5;2", False) is False
assert sleep._dim_after("1;2", False) is True and sleep._dim_after("", True) is False
assert sleep._dim_after("22", True) is False and sleep._dim_after("38", True) is True

# 1b. collab.typed_screen: what every reader of a pane gets (collab, resume, sleep). A dim prompt
# suggestion is no draft: it must not be cleared, typed back in or submitted. Other dim text stays.
shot = ("● API Error: Connection lost mid-response.\n" + RULE + "\x1b[39m❯\u00a0\x1b[2mcommit\x1b[0m\n" + RULE
        + "\x1b[2m  Esc to cancel · Enter to confirm\x1b[0m\n")
seen = collab.typed_screen(shot)
assert collab._inspect_prompt_box(seen)[2] == "", "the suggestion is not a draft"
assert collab._inspect_prompt_box(seen)[1] is True, "a dim confirmation footer is still read"
assert "API Error" in seen and "\x1b" not in seen
assert collab._inspect_prompt_box(collab.typed_screen(RULE + "❯ real \x1b[2mghost\x1b[0m\n" + RULE))[2] == "real"
assert collab.typed_screen("") == "" and collab.typed_screen("plain\ntext") == "plain\ntext"
import resume
p9 = dict(PANE, pane="%93", alt="0", path="/tmp", project="p", cmd="claude")
real_tool9, collab.agent_tool = collab.agent_tool, lambda pid: "Claude"
try:
    resume._clear_state("%93")
    sent9 = []
    submit9 = lambda pid, draft: (sent9.append(draft), "enter-draft" if draft else "sent-continue")[1]
    assert resume.evaluate_pane(p9, seen.replace("Esc to cancel · Enter to confirm", ""), now=100, submit_fn=submit9) == "wait"
    assert resume.evaluate_pane(p9, seen.replace("Esc to cancel · Enter to confirm", ""), now=111, submit_fn=submit9) == "sent-continue"
    assert sent9 == [""], "auto-resume sends continue; it does not press Enter on a suggestion"
finally:
    collab.agent_tool = real_tool9
    resume._clear_state("%93")

# 2. What blocks a sleep
assert sleep.blocker(PANE, IDLE) == ""
assert sleep.blocker(PANE, SUGGEST) == "", "a dim prompt suggestion is not unsent text"
assert "unsent text" in sleep.blocker(PANE, DRAFT)
assert "working" in sleep.blocker(dict(PANE, busy="1"), IDLE)
assert "waiting" in sleep.blocker(dict(PANE, state="wait"), IDLE)
assert "copy mode" in sleep.blocker(dict(PANE, in_mode="1"), IDLE)
assert "council" in sleep.blocker(dict(PANE, c_chat="1"), IDLE)
assert "council" in sleep.blocker(dict(PANE, c_member="1"), IDLE)
assert "confirmation" in sleep.blocker(PANE, IDLE + "Do you want to proceed?\n1. Yes\n")
assert "background" in sleep.blocker(PANE, "* Waiting for 1 background agent to finish\n" + IDLE)
assert "no open prompt" in sleep.blocker(PANE, "plain output, no box\n")
assert sleep.blocker(PANE, "plain output, no box\n", force=True) == ""
assert "working" in sleep.blocker(dict(PANE, busy="1"), IDLE, force=True), "--force never skips busy"

# 3. What a pane must restart as
good = ("claude", "main", "9bbf65e4-cd0c", "bypass", FOLDER)
assert sleep.spec_problem(*good) == ""
assert sleep.spec_problem("claude", "-", "abc", "-", FOLDER) == ""
assert "only claude" in sleep.spec_problem("codex", *good[1:])
for chat in ("last", "-", "", "a b", "x" * 121, "a;rm"):
    assert "exact chat ID" in sleep.spec_problem("claude", "main", chat, "-", FOLDER), chat
assert "cannot restart" in sleep.spec_problem("claude", "ma in", "abc", "-", FOLDER)
assert "cannot restart" in sleep.spec_problem("claude", "main", "abc", "yolo", FOLDER)
assert "folder that is gone" in sleep.spec_problem("claude", "main", "abc", "-", FOLDER + "/none")

# 4. The auto-sleep setting
def hours(v):
    with open(SET, "w") as f:
        f.write("" if v is None else f"auto-sleep {v}\n")
    return sleep.idle_seconds()
assert hours(None) == 4 * 3600 and hours("2.5") == 9000 and hours("720") == 720 * 3600
assert hours("off") is None and hours("OFF") is None and hours("0") is None
for junk in ("soon", "-1", "721", "nan", "inf"):
    assert hours(junk) == 4 * 3600, junk

# 5. When a rest began
sig = sleep.idle_sig(PANE, IDLE)
prev = {"pid": "111", "sig": sig, "first_seen": 100.0}
assert sleep.rest_start(PANE, IDLE, None, set(), 500) == (500, sig), "first look starts the rest"
assert sleep.rest_start(PANE, IDLE, prev, set(), 500) == (100.0, sig), "unchanged: the rest goes on"
assert sleep.rest_start(PANE, IDLE + "x", prev, set(), 500)[0] == 500, "screen changed"
assert sleep.rest_start(dict(PANE, since="6"), IDLE, prev, set(), 500)[0] == 500, "a new turn began"
assert sleep.rest_start(dict(PANE, pid="112"), IDLE, prev, set(), 500)[0] == 500, "another process"
assert sleep.rest_start(PANE, IDLE, prev, {"@1"}, 500)[0] == 500, "its tab is on screen"
assert sleep.rest_start(PANE, IDLE, dict(prev, first_seen=900.0), set(), 500)[0] == 500, "clock went back"
assert sleep.rest_start(PANE, IDLE, dict(prev, first_seen="x"), set(), 500)[0] == 500
assert sleep.rest_start(PANE, IDLE, "junk", set(), 500)[0] == 500
busy = dict(PANE, busy="1")
assert sleep.rest_start(busy, IDLE, dict(prev, sig=sleep.idle_sig(busy, IDLE)), set(), 500)[0] == 500

# 6. tick: nothing before the wait, sleep at it, a refusal starts the wait again, off does nothing
slept, refuse = [], [False]
def fake_sleep(pane, force=False, dry_run=False):
    if refuse[0]:
        raise sleep.SleepError("has no exact chat ID yet")
    slept.append(pane["pane"])
    return "ok"
sleep.list_sleep_panes = lambda: [dict(PANE), dict(PANE, pane="%2", pid="222")]
sleep._capture = lambda pane_id: IDLE
sleep.shown_windows = lambda: set()
sleep.sleep_pane = fake_sleep
tools = {"111": "Claude", "222": "Codex"}
real_tool, collab.agent_tool = collab.agent_tool, lambda pid: tools.get(pid, "agent")
try:
    hours("1")
    assert sleep.tick(now=1000) == [] and sleep._load_timers()["%1"]["first_seen"] == 1000
    assert "%2" not in sleep._load_timers(), "only Claude panes are timed"
    assert sleep.tick(now=4599) == [] and slept == []
    assert sleep.tick(now=4600, dry_run=True) == [("%1", "would-sleep")] and slept == []
    refuse[0] = True
    assert sleep.tick(now=4600) == [("%1", "refused: has no exact chat ID yet")]
    assert sleep._load_timers()["%1"]["first_seen"] == 4600, "a refusal waits a full turn again"
    refuse[0] = False
    assert sleep.tick(now=8199) == []
    assert sleep.tick(now=8200) == [("%1", "slept")] and slept == ["%1"]
    assert "%1" not in sleep._load_timers()
    hours("off")
    assert sleep.tick(now=99999) == [] and slept == ["%1"]
finally:
    collab.agent_tool = real_tool

# 7. collab: the sleeper's command line is the proof, and a sleeping peer is not typed into
argv = ["bash", "/h/.local/bin/agents", "--pane", "asleep", "0", "claude", "main", "chat-1", "bypass"]
real_argv, collab.pane_argv = collab.pane_argv, lambda pid: {"7": argv, "8": argv[:8]}.get(str(pid), [])
try:
    assert collab.asleep_spec("7") == ("claude", "main", "chat-1", "bypass")
    assert collab.asleep_spec("8") is None, "a cut-off command line is not a sleeper"
    assert collab.asleep_spec("9") is None
    def peer(pane, agent, pid):
        return {"pane": pane, "agent": agent, "window": "@1", "project": "p", "pid": pid, "path": FOLDER}
    me, awake, sleepy = peer("%1", "ant", "5"), peer("%2", "bee", "6"), peer("%3", "cat", "7")
    panes = [me, awake, sleepy]
    assert [p["agent"] for p in collab._targets(me, panes, "@all")] == ["bee"]
    assert collab._targets(me, panes, "@bee") == [awake]
    try:
        collab._targets(me, panes, "@cat")
        raise AssertionError("a send to a sleeping peer must be refused")
    except collab.CollabError as e:
        assert "asleep" in str(e) and "agents --wake @cat" in str(e)
finally:
    collab.pane_argv = real_argv
PY
then
  ok "unit tests: dim text, blockers, spec checks, setting, rest timer, tick, collab guard"
else
  bad "unit tests failed"
fi
printf 'auto-sleep off\nauto-resume off\n' > "$SET"
rm -rf "$RT/afc-panes"      # the unit tests' timers are not the integration tests'

# ---- Tmux integration: the real bin/agents with a stub claude ----
cat > "$H/.local/bin/claude" <<'EOF'
#!/bin/bash
# stub claude: records its chat as Claude does, draws a prompt box, waits for lines
echo "claude $*" >> "$HOME/argv.log"
cfg="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"; mkdir -p "$cfg/sessions" "$cfg/projects/stub"
chat="chat-$$"; prev=""
for a in "$@"; do [[ "$prev" == --resume ]] && chat=$a; prev=$a; done
echo "{\"pid\":$$,\"sessionId\":\"$chat\"}" > "$cfg/sessions/$$.json"
: >> "$cfg/projects/stub/$chat.jsonl"
rule="────────────────────────────────────────"
echo "● ready on $chat"; echo "$rule"
case "$(cat .stubmode 2>/dev/null)" in
  alt)     printf '\033[?1049h● full screen\n%s\n❯ ' "$rule" ;;      # as Claude's compact view draws
  draft)   IFS= read -re -i "unsent words" -p "❯ " l ;;
  suggest) printf '❯ \033[2mcommit\033[0m\n%s\n' "$rule" ;;
  *)       printf '❯ ' ;;
esac
while IFS= read -r l; do :; done
EOF
chmod +x "$H/.local/bin/claude"
echo draft > "$PROJ/b/.stubmode"; echo suggest > "$PROJ/c/.stubmode"; echo alt > "$PROJ/d/.stubmode"

A="$H/.local/bin/agents"
tm -f /dev/null new-session -d -s agents -n P -x 160 -y 50 -c "$PROJ/a" "$A --pane claude 0 main"
P1=$(tm display -p -t agents:P '#{pane_id}')
P2=$(tm split-window -P -F '#{pane_id}' -t "$P1" -c "$PROJ/b" "$A --pane claude 0 main")
P3=$(tm split-window -P -F '#{pane_id}' -t "$P2" -c "$PROJ/c" "$A --pane claude 0 main")
P4=$(tm split-window -P -F '#{pane_id}' -t "$P3" -c "$PROJ/d" "$A --pane claude 0 main")
P5=$(tm split-window -P -F '#{pane_id}' -t "$P4" -c "$PROJ/e" "bash --norc")
tm select-layout -t agents:P tiled >/dev/null
i=0; for p in "$P1" "$P2" "$P3" "$P4" "$P5"; do
  names=(ant bee cat dog eel); tm set -p -t "$p" @agent "${names[i]}"; i=$((i + 1))
done
for _ in $(seq 1 50); do [[ $(grep -c '^claude' "$H/argv.log" 2>/dev/null) == 4 ]] && break; sleep 0.1; done
sleep 0.6
pid1=$(pgrep -P "$(tm display -p -t "$P1" '#{pane_pid}')" -x claude)
chat1="chat-$pid1"

spec=$(sb "$A" --spec "$P1")
if [[ "$spec" == "claude"$'\t'"main"$'\t'"$chat1"$'\t'"-"$'\t'"$PROJ/a" ]]; then ok "agents --spec gives tool, account, exact chat, mode, folder"
else bad "agents --spec output unexpected" "$spec"; fi
sb "$A" --spec "$P5" >/dev/null 2>&1; rc=$?
[[ $rc == 1 ]] && ok "agents --spec fails (status 1) on a plain terminal" || bad "agents --spec on a terminal gave status $rc"
sb "$A" --spec "bad;id" >/dev/null 2>&1; rc=$?
[[ $rc == 2 ]] && ok "agents --spec rejects a malformed pane id (status 2)" || bad "agents --spec bad id gave status $rc"

# Refusals: nothing may be put to sleep here
has "sleep refuses a pane with unsent text"   "$(sb "$A" --sleep @bee 2>&1)" "@bee has unsent text"
has "sleep refuses a plain terminal"          "$(sb "$A" --sleep @eel 2>&1)" "@eel runs no agent"
has "sleep refuses an unknown name"           "$(sb "$A" --sleep @zed 2>&1)" "no agent @zed"
has "sleep refuses an unknown pane id"        "$(sb "$A" --sleep %999 2>&1)" "no pane %999"
tm set -p -t "$P4" @busy 1
has "sleep refuses a working pane"            "$(sb "$A" --sleep @dog 2>&1)" "@dog is working"
tm set -p -t "$P4" @busy 0 \; set -p -t "$P4" @state wait
has "sleep refuses a pane that waits for you" "$(sb "$A" --sleep @dog 2>&1)" "@dog is waiting for your answer"
tm set -pu -t "$P4" @state
has "wake refuses a pane that is awake"       "$(sb "$A" --wake @ant 2>&1)" "@ant is not asleep"
[[ $(grep -c '^claude' "$H/argv.log") == 4 ]] && kill -0 "$pid1" 2>/dev/null \
  && ok "the refusals left every agent running" || bad "a refusal disturbed an agent"

# Sleep one pane: its process ends, the split and its name stay
has "sleep --dry-run says what it would do" "$(sb "$A" --sleep @ant --dry-run 2>&1)" "would put @ant to sleep (claude, chat ${chat1:0:12})"
kill -0 "$pid1" 2>/dev/null && ok "dry-run left the agent running" || bad "dry-run killed the agent"
out=$(sb "$A" --sleep @ant 2>&1)
has "agents --sleep @ant puts it to sleep" "$out" "@ant is asleep (claude, chat ${chat1:0:12})"
for _ in $(seq 1 30); do kill -0 "$pid1" 2>/dev/null || break; sleep 0.1; done
kill -0 "$pid1" 2>/dev/null && bad "the agent's process still runs after sleep" || ok "the agent's process is gone (its memory is free)"
sleep 0.6
scr=$(tm capture-pane -p -t "$P1")
has "the split shows the asleep banner with its chat" "$scr" "Claude on chat $chat1"
has "the split says how to wake it" "$scr" "Press Enter to wake it on the same chat."
[[ "$(tm display -p -t "$P1" '#{@agent}:#{?#{@asleep},set,unset}')" == "ant:set" ]] \
  && ok "the split keeps its name and is marked @asleep" || bad "name or @asleep mark missing"
has "sleep refuses a pane that is already asleep" "$(sb "$A" --sleep @ant 2>&1)" "@ant is already asleep"
has "agents --sleep (no target) lists the sleeping split" "$(sb "$A" --sleep 2>&1)" "@ant"$'\t'"asleep since"
has "afc-sleep status names its chat" "$(sb afc-sleep status 2>&1)" "chat $chat1"

# The saved layout keeps a sleeping split as its agent and chat (a restart brings it back)
sb "$A" --layout-watch >/dev/null 2>&1 & WATCH=$!
for _ in $(seq 1 60); do grep -q "$chat1" "$SBX/layout" 2>/dev/null && break; sleep 0.1; done
grep -q $'^P\tclaude\tmain\t'"$chat1"$'\t' "$SBX/layout" 2>/dev/null \
  && ok "saved layout records the sleeping split as claude on its own chat" || bad "sleeping split missing from the layout" "$(cat "$SBX/layout" 2>/dev/null)"
if [[ -e "$RT/afc-panes/sleep-$SOCK.json" ]]; then bad "the watcher ran the auto-sleep tick although auto-sleep is off"
else ok "watcher skips the auto-sleep tick while auto-sleep is off"; fi
kill "$WATCH" 2>/dev/null; wait "$WATCH" 2>/dev/null
printf 'auto-sleep 4\nauto-resume off\n' > "$SET"
sb "$A" --layout-watch >/dev/null 2>&1 & WATCH=$!
for _ in $(seq 1 60); do [[ -e "$RT/afc-panes/sleep-$SOCK.json" ]] && break; sleep 0.1; done
if [[ -e "$RT/afc-panes/sleep-$SOCK.json" ]]; then ok "watcher runs the auto-sleep tick while auto-sleep is on"
else bad "the watcher did not run the auto-sleep tick"; fi
kill "$WATCH" 2>/dev/null; wait "$WATCH" 2>/dev/null; WATCH=""
printf 'auto-sleep off\nauto-resume off\n' > "$SET"; rm -rf "$RT/afc-panes"

# The memory wall at wake: it stays asleep and keeps its chat
full; n0=$(grep -c '^claude' "$H/argv.log")
tm send-keys -t "$P1" Enter; sleep 1
scr=$(tm capture-pane -p -t "$P1")
has "wake with the memory wall up says why" "$scr" "Not waking: the fleet is using"
[[ $(grep -c '^claude' "$H/argv.log") == "$n0" ]] && has "… and the split stays asleep" "$(sb afc-sleep status 2>&1)" "chat $chat1" \
  || bad "an agent started although the wall was up"
room

# Wake: the same chat, the mark cleared
has "agents --wake --dry-run says what it would do" "$(sb "$A" --wake @ant --dry-run 2>&1)" "would wake @ant"
has "agents --wake @ant wakes it" "$(sb "$A" --wake @ant 2>&1)" "@ant is waking on its own chat"
for _ in $(seq 1 50); do [[ $(grep -c '^claude' "$H/argv.log") -gt "$n0" ]] && break; sleep 0.1; done
has "it woke with --resume on its own chat" "$(tail -1 "$H/argv.log")" "--resume $chat1"
sleep 0.5
[[ "$(tm display -p -t "$P1" '#{?#{@asleep},set,unset}')" == unset ]] && ok "the @asleep mark is cleared at wake" || bad "@asleep still set after wake"
has "the woken agent keeps its exact chat" "$(sb "$A" --spec "$P1")" "$chat1"

# A dim prompt suggestion is not unsent text; afc-resume wakes a sleeper on its own chat
pid3=$(pgrep -P "$(tm display -p -t "$P3" '#{pane_pid}')" -x claude); chat3="chat-$pid3"
has "a pane with only a dim suggestion may sleep" "$(sb "$A" --sleep @cat 2>&1)" "@cat is asleep"
sleep 0.6
has "afc-resume pane --dry-run sees the sleeper" "$(sb afc-resume pane @cat --dry-run 2>&1)" "would wake @cat"
n0=$(grep -c '^claude' "$H/argv.log")
has "afc-resume pane wakes a sleeping pane" "$(sb afc-resume pane @cat 2>&1)" "woke @cat on its own chat"
for _ in $(seq 1 50); do [[ $(grep -c '^claude' "$H/argv.log") -gt "$n0" ]] && break; sleep 0.1; done
has "… on its own chat, not the folder's saved one" "$(tail -1 "$H/argv.log")" "--resume $chat3"
sleep 0.5

# sleep all: every idle Claude pane, the others named with the reason
out=$(sb "$A" --sleep all 2>&1); sleep 0.6
has "sleep all puts idle panes to sleep" "$out" "@ant is asleep"
has "sleep all leaves the pane with unsent text alone" "$out" "left alone: @bee has unsent text"
if [[ "$(tm display -p -t "$P4" '#{alternate_on}')" == 0 ]]; then
  has "a full-screen agent's split shows the banner once asleep" "$(tm capture-pane -p -t "$P4")" "Press Enter to wake it"
else bad "the full-screen (alternate) view stayed on after sleep"; fi
[[ $(sb afc-sleep status 2>&1 | grep -c 'asleep since') == 3 ]] && ok "three of four Claude panes sleep, @bee does not" \
  || bad "sleep all: wrong number asleep" "$(sb afc-sleep status 2>&1)"
for a in ant cat dog; do sb "$A" --wake "@$a" >/dev/null 2>&1; done
for _ in $(seq 1 50); do [[ -z "$(sb afc-sleep status 2>&1 | grep 'asleep since')" ]] && break; sleep 0.1; done
sleep 0.8

# Auto-sleep through the real tick: the wait is counted from the first look, a tab on screen is spared
printf 'auto-sleep 0.0005\nauto-resume off\n' > "$SET"     # 1.8 s
t1=$(sb afc-sleep tick 2>&1)
[[ -z "$t1" ]] && ok "tick 1 only starts the rest timers" || bad "tick 1 acted at once" "$t1"
has "status shows the rest timers" "$(sb afc-sleep status 2>&1)" "awake, at rest 0 min"
sleep 2.2
t2=$(sb afc-sleep tick --dry-run 2>&1)
has "tick --dry-run names the rested panes" "$t2" "would-sleep"
t3=$(sb afc-sleep tick 2>&1); sleep 0.6
[[ $(grep -c $'\tslept$' <<< "$t3") == 3 ]] && ok "tick 2 puts the three rested Claude panes to sleep" || bad "tick 2 unexpected" "$t3"
[[ "$t3" != *"$P2"* ]] && ok "tick never touches the pane with unsent text" || bad "tick acted on @bee" "$t3"
printf 'auto-sleep off\n' > "$SET"
[[ -z "$(sb afc-sleep tick 2>&1)" ]] && ok "auto-sleep off disables the tick" || bad "tick acted with auto-sleep off"

# Bad commands
sb afc-sleep wake all >/dev/null 2>&1; rc=$?
[[ $rc == 1 ]] && ok "afc-sleep wake all is refused (no agent @all)" || bad "wake all gave status $rc"
sb afc-sleep nonsense >/dev/null 2>&1; rc=$?
[[ $rc == 2 ]] && ok "afc-sleep rejects an unknown command (status 2)" || bad "unknown command gave status $rc"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
