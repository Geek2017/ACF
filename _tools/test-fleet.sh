#!/usr/bin/env bash
# test-fleet.sh: try the launcher on a throw-away fleet before it is trusted with the real one.
#
#   bash _tools/test-fleet.sh                     test this folder's bin/ and tmux/tmux.conf
#   bash _tools/test-fleet.sh --bin DIR           test the agents, afc-agent-info and afc-logs in DIR instead
#   bash _tools/test-fleet.sh --conf FILE         with that tmux config instead
#   bash _tools/test-fleet.sh --keep              leave the sandbox folder behind, to look into it
#
# Nothing here reaches the real fleet: the test fleet has its own tmux server (its own socket name), its
# own home folder under /tmp, and stand-in programs for claude, codex, gemini, agy, notify-send and the
# usage tools, so no agent is started, no model is asked and no notification is shown. It takes about
# three minutes. It ends with the number of checks passed and failed, and exits 1 if any failed.
#
# What it checks: start; the saved layout (tabs, splits, accounts, chats, plan mode, minimised splits)
# and that a restart gives all of it back identically; that a fleet going down hard does not spoil the
# saved layout; --fresh; changes to the project list; the watcher starting itself again; agents that
# start slowly or a moment apart; a chat with nothing in it, a chat open elsewhere, Gemini without an
# earlier chat; desktop notifications and the plan-limit warning; the overview; tab signals for Codex;
# work folders (git worktrees) and their clean-up; handing a chat to another tool; --doctor.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
[[ -d "$HERE/bin" ]] || HERE="/nonexistent"
BIN="$HERE/bin"; CONF="$HERE/tmux/tmux.conf"; REPO="$HERE"; KEEP=0
while (( $# )); do
  case "$1" in
    --bin) BIN=$2; shift 2 ;; --conf) CONF=$2; shift 2 ;; --repo) REPO=$2; shift 2 ;; --keep) KEEP=1; shift ;;
    *) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
  esac
done
[[ -x "$BIN/agents" && -r "$CONF" ]] || { echo "no agents in $BIN, or no tmux config at $CONF" >&2; exit 2; }
TMUXBIN=$(command -v tmux) || { echo "tmux is not installed" >&2; exit 2; }

SBX=$(mktemp -d "${TMPDIR:-/tmp}/acf-test.XXXXXX"); H="$SBX/home"; SOCK="acftest-$$"
P1="$SBX/proj/p1"; P2="$SBX/proj/\$\$AFocus/p two"; P3="$SBX/proj/p3"; L="$H/.local/state/afc/layout"
sb() {
  env -u GEMINI_FORCE_FILE_STORAGE -u AGY_CLI_FORCE_FILE_TOKEN_STORAGE \
      -u TMUX -u TMUX_PANE -u CLAUDE_CONFIG_DIR -u CODEX_HOME -u GEMINI_CLI_HOME -u XDG_STATE_HOME -u XDG_CONFIG_HOME \
      -u AGENTS_LIST -u AGENTS_ACCOUNTS -u AGENTS_LAYOUT -u AGENTS_SETTINGS -u AGENTS_WORKTREES -u AGENTS_CLAUDE \
      HOME="$H" AGENTS_SOCK="$SOCK" AGENTS_LAYOUT_EVERY=2 XDG_RUNTIME_DIR="$SBX/run" \
      AGENTS_LOAD="${LOAD:-$SBX/load-calm}" \
      PATH="$H/.local/bin:/usr/local/bin:/usr/bin:/bin" "$@"
}
tm() { sb tmux -L "$SOCK" "$@"; }
# The machine wall reads the machine's CPU and RAM from a sample file (AGENTS_LOAD). The sandbox gets a
# calm one, so a busy real machine cannot refuse the test's own agents; LOAD=<file> swaps it for one check.
echo "0 10 30" > "$SBX/load-calm"; echo "0 97 30" > "$SBX/load-cpu"; echo "0 10 95" > "$SBX/load-ram"
A="$H/.local/bin/agents"

cleanup() {
  tm kill-server 2>/dev/null
  pkill -f "^/bin/bash $H/.local/bin/" 2>/dev/null
  sleep 0.5
  if (( KEEP )); then echo "sandbox kept: $SBX"; else rm -rf "$SBX"; fi
}
trap cleanup EXIT

# ---------------------------------------------------------------------------------- the sandbox
mkdir -p "$H/.local/bin" "$H/.local/lib/afc" "$H/.config/agents" "$H/.claude/projects" "$H/.claude-others" \
         "$H/.gemini/antigravity-cli" "$SBX/run" "$P1" "$P2" "$P3"
chmod 700 "$SBX/run"
ln -s "$TMUXBIN" "$H/.local/bin/tmux"
ln -s "$BIN/agents" "$A"
for f in afc-agent-info afc-even afc-min afc-reflow afc-move; do
  if [[ -e "$BIN/$f" ]]; then ln -s "$BIN/$f" "$H/.local/bin/$f"; else ln -s "$REPO/bin/$f" "$H/.local/bin/$f"; fi
done
ln -s "$REPO/lib/afc/pb.py" "$H/.local/lib/afc/pb.py"
ln -s "$CONF" "$H/.tmux.conf"
printf 'P1 %s\nPtwo %s\n' "$P1" "$P2" > "$H/.config/agents/projects"
printf 'main ~/.claude\nothers ~/.claude-others\n' > "$H/.config/agents/accounts"
printf 'main ~/.codex\nacctb ~/.codex-b\n' > "$H/.config/agents/accounts-codex"
printf 'start-gap 0\n' > "$H/.config/agents/settings"
printf '{"workspace": "%s", "conversationId": "conv-agy-1"}\n' "$P2" > "$H/.gemini/antigravity-cli/history.jsonl"
( cd "$P1" && git init -q . && git -c user.name=test -c user.email=test@example.invalid commit -q --allow-empty -m first ) || true

stub() { cat > "$H/.local/bin/$1"; chmod +x "$H/.local/bin/$1"; }
stub claude <<'EOF'
#!/bin/bash
# stand-in for Claude: keeps the per-run record the real one keeps, notes how it was started, then waits
cfg="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"; mkdir -p "$cfg/sessions" "$HOME/.claude/projects/stub"
id=""; prev=""; for a in "$@"; do [[ "$prev" == --resume ]] && id=$a; prev=$a; done
[[ -n "$id" ]] || id=$(cat /proc/sys/kernel/random/uuid)
[[ -e "$HOME/claude-slow" ]] && sleep 6
echo "{\"pid\":$$,\"sessionId\":\"$id\"}" > "$cfg/sessions/$$.json"
[[ -e "$HOME/claude-silent" ]] || : >> "$HOME/.claude/projects/stub/$id.jsonl"
echo "claude $* | cfg=${cfg#$HOME/} | cwd=$PWD" >> "$HOME/started.log"
echo "STUB claude $* chat $id"; while :; do sleep 3600; done
EOF
stub codex <<'EOF'
#!/bin/bash
# stand-in for Codex: a new one holds its session file open, as the real one does; a resumed one not yet
home="${CODEX_HOME:-$HOME/.codex}"
echo "codex $* | home=${home#$HOME/} | cwd=$PWD" >> "$HOME/started.log"
if [[ "${1:-}" != resume ]]; then
  f="$home/sessions/2026/11/16/rollout-2026-11-16T00-00-00-$(cat /proc/sys/kernel/random/uuid).jsonl"
  mkdir -p "${f%/*}"; exec 7>> "$f"; echo "$f" >> "$HOME/codex-rollouts.log"
fi
echo "STUB codex $*"; while :; do sleep 3600; done
EOF
stub gemini <<'EOF'
#!/bin/bash
echo "gemini $* | cwd=$PWD" >> "$HOME/started.log"
[[ "$*" == *--resume* && -e "$HOME/gemini-no-sessions" ]] && { echo "no sessions"; exit 1; }
echo "STUB gemini $*"; while :; do sleep 3600; done
EOF
stub agy <<'EOF'
#!/bin/bash
echo "agy $* | cwd=$PWD" >> "$HOME/started.log"
echo "STUB agy $*"; while :; do sleep 3600; done
EOF
stub notify-send <<'EOF'
#!/bin/bash
echo "$*" >> "$HOME/notify.log"
for a in "$@"; do [[ "$a" == -p ]] && echo 42; done
exit 0
EOF
stub claude-usage <<'EOF'
#!/bin/bash
# stand-in: "claude-usage --short 'claude <account>'" answers with what the test wrote for that account
acct=${2##* }; cat "$HOME/usage-$acct" 2>/dev/null
EOF
stub llm-usage <<'EOF'
#!/bin/bash
exit 0
EOF
stub afc-bar <<'EOF'
#!/bin/bash
# stand-in for the pane header: the agent in the pane, nothing for a plain terminal
w=$("$HOME/.local/bin/agents" --who "$1" 2>/dev/null); [[ -n "$w" ]] && echo " #[fg=red][$w]#[default]"
exit 0
EOF
stub afc-logs <<'EOF'
#!/bin/bash
# stand-in for the chat log: "file <chat>" prints the readable file of that chat, when the test made one
if [[ "${1:-}" == file && -e "$HOME/thread-$2.md" ]]; then echo "$HOME/thread-$2.md"; fi
exit 0
EOF

# ---------------------------------------------------------------------------------- helpers
n_pass=0; n_fail=0
ok()  { n_pass=$((n_pass + 1)); printf '  pass  %s\n' "$1"; }
bad() { n_fail=$((n_fail + 1)); printf '  FAIL  %s\n' "$1"; if [[ -n "${2:-}" ]]; then printf '%s\n' "$2" | sed "s|$SBX|SBX|g; s/^/          /"; fi; }
is()  { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1" "got:  $2"$'\n'"want: $3"; fi; }
has() { if grep -qE -- "$3" <<< "$2"; then ok "$1"; else bad "$1" "nothing like /$3/ in:"$'\n'"${2:0:600}"; fi; }
hasnt() { if grep -qE -- "$3" <<< "$2"; then bad "$1" "found /$3/ in:"$'\n'"${2:0:600}"; else ok "$1"; fi; }
geo() { tm list-panes -a -F '#{session_name} #{window_index}:#{window_name} #{pane_index} #{pane_width}x#{pane_height}+#{pane_left}+#{pane_top} #{?pane_active,ACTIVE,} proj=#{@project} min=#{?#{@min_from},yes,}' 2>/dev/null | grep -v holding | sed -E 's/^(afcmin [^ ]+) .* (proj=.*)$/\1 \2/'; }
bare() { sed -E 's/"I":"%[0-9]+"//g; s/"l":[0-9]+,?//g' "$1"; }   # pane ids and focus history differ from run to run
up() { sb "$A" "$@" </dev/null >/dev/null 2>&1; }
down() { tm kill-server 2>/dev/null; sleep 3; }
until_true() {  # seconds, command...: wait until the command succeeds
  local end=$(( SECONDS + $1 )); shift
  while (( SECONDS < end )); do if "$@" >/dev/null 2>&1; then return 0; fi; sleep 0.5; done
  return 1
}
saved() { [[ -r "$L" ]] && (( $(grep -c '^P' "$L") == $1 )); }
mark() { tm run-shell "TMUX_PANE=$1 $A --mark $2" 2>/dev/null; }
watchers() { pgrep -f "$A --layout-wat[c]h" | wc -l; }

echo "Testing $BIN/agents on a throw-away fleet (socket $SOCK, home $H)"

# ---------------------------------------------------------------------------------- start
echo "Start"
up; sleep 1
is "a start opens one tab per project" "$(tm list-windows -t agents -F '#{window_name}=#{window_panes}' | tr '\n' ' ')" "P1=1 Ptwo=1 "
sleep 600 & sp=$!; fails=0
for _ in $(seq 150); do out=$(sb "$A" --pane-account $sp 2>/dev/null) && [[ "$out" == main ]] || fails=$((fails + 1)); done
kill $sp 2>/dev/null
is "the account lookup answers every time (150 tries)" "$fails" 0
has "the help lists the new commands" "$(sb "$A" --help)" 'agents --doctor'

# ---------------------------------------------------------------------------------- the saved layout
echo "Saved layout"
tm resize-window -t agents:1 -x 160 -y 44; tm resize-window -t agents:2 -x 200 -y 44
p0=$(tm display -p -t agents:1.1 '#{pane_pid}'); p1=$(tm display -p -t agents:2.1 '#{pane_pid}')
tm split-window -fh -t agents:1 "$A --pane claude $p0 others"
tm split-window -v  -t agents:1.2 "$A --pane codex $p0 acctb"
tm split-window -v  -t agents:1.1 "$A --pane term $p0"
tm resize-pane -t agents:1.1 -x 97; tm resize-pane -t agents:1.1 -y 30; tm select-pane -t agents:1.3
tm split-window -fh -t agents:2 "$A --pane gemini $p1"
tm split-window -fh -t agents:2 "$A --pane gemini $p1"
tm split-window -fh -t agents:2 "$A --pane claude $p1 main"
tm split-window -fh -t agents:2 "$A --pane agy $p1"
tm split-window -fh -t agents:2 "$A --pane plan $p1 main"
# shared out evenly, as the split menu does (afc-even): five bare -fh splits leave the first columns
# a few cells wide, and afc-even --guard minimises a split squeezed that small
tm select-layout -t agents:2 even-horizontal
sleep 1.5
tm run-shell "$H/.local/bin/afc-min hide $(tm display -p -t agents:2.4 '#{pane_id}')"
tm new-window -t agents: "$A --pane tab $p1"
until_true 20 saved 11 || true
lay=$(cat "$L" 2>/dev/null)
is "every tab is in the saved layout" "$(grep -c '^W' <<< "$lay")" 3
is "every split is in the saved layout" "$(grep -c '^P' <<< "$lay")" 11
has "Claude on its other account, with its chat" "$lay" $'^P\tclaude\tothers\t[0-9a-f-]{36}\ta\t'
has "Codex on its account, with the chat it holds open" "$lay" $'^P\tcodex\tacctb\t[0-9a-f-]{36}\t'
has "Antigravity with the folder's newest chat" "$lay" $'^P\tagy\tmain\tconv-agy-1\t'
has "a split started in plan mode is marked" "$lay" $'^P\tclaude\tmain\t[0-9a-f-]{36}\t[a-]*p\t'
has "the minimised split is marked" "$lay" $'^P\tclaude\tmain\t[0-9a-f-]{36}\tm\t'
has "a tab that is not a project is kept too" "$lay" $'^W\tp two\t-\t'
has "agents --layout reads it back" "$(sb "$A" --layout)" 'minimised'
geo > "$SBX/before.txt"; cp "$L" "$SBX/layout.before"

# ---------------------------------------------------------------------------------- notifications
echo "Notifications and the limit warning"
pane=$(tm display -p -t agents:1.1 '#{pane_id}'); : > "$H/notify.log"
mark "$pane" busy; tm set -p -t "$pane" @since $(( $(date +%s) - 100 )); mark "$pane" done; sleep 1.5
has "a long turn that ends unwatched is announced" "$(cat "$H/notify.log")" 'P1: done .*finished after 1 min'
mark "$pane" busy; mark "$pane" done; sleep 1.5
is "a turn of a few seconds is not" "$(grep -c 'P1: done' "$H/notify.log")" 1
mark "$pane" busy; mark "$pane" wait; sleep 1.5
has "an agent that asks is announced" "$(cat "$H/notify.log")" 'P1: waiting for you'
echo "S95% W40%" > "$H/usage-main"; echo "S10% W5%" > "$H/usage-others"
mark "$pane" busy; tm set -p -t "$pane" @since $(( $(date +%s) - 100 )); mark "$pane" done; sleep 2
has "an account close to its limit is announced, with the one that has room" "$(cat "$H/notify.log")" 'has used S95% W40%.*Most room: others'
mark "$pane" busy; tm set -p -t "$pane" @since $(( $(date +%s) - 100 )); mark "$pane" done; sleep 2
is "and only once in half an hour" "$(grep -c 'has used S95%' "$H/notify.log")" 1
printf 'start-gap 0\nnotify-done off\n' > "$H/.config/agents/settings"; before=$(grep -c ': done' "$H/notify.log")
mark "$pane" busy; tm set -p -t "$pane" @since $(( $(date +%s) - 100 )); mark "$pane" done; sleep 1.5
is "notify-done off in the settings silences it" "$(grep -c ': done' "$H/notify.log")" "$before"
printf 'start-gap 0\n' > "$H/.config/agents/settings"; rm -f "$H"/usage-*

tm set -pu -t "$pane" @state; mark "$pane" busy; s1=$(tm display -p -t "$pane" '#{@since}'); sleep 1.2; mark "$pane" busy
is "the start of a turn is noted once, not at every tool call" "$(tm display -p -t "$pane" '#{@since}')" "$s1"
if (( s1 > $(date +%s) - 10 )); then ok "and it is the time the turn began"; else bad "and it is the time the turn began" "@since=$s1"; fi
mark "$pane" done

echo "Overview"
ov=$(sb "$A" --overview)
is "the overview lists every agent and no terminal" "$(grep -cE '\[(claude|codex|gemini|agy)' <<< "$ov")" 9
has "with what each is doing" "$ov" 'P1 +done'
hasnt "without tmux styling in the terminal" "$ov" '#\['

echo "Tab signals for Codex"
cx=$(tm list-panes -t agents:1 -F '#{pane_id} #{pane_start_command}' | awk '/--pane codex/ {print $1}')
roll=$(head -1 "$H/codex-rollouts.log")
echo '{"type":"event_msg","payload":{"type":"task_started"}}' >> "$roll"
codex_busy() { [[ "$(tm display -p -t "$cx" '#{@busy}')" == "$1" ]]; }
until_true 12 codex_busy 1 && ok "a Codex turn that starts underlines its tab" || bad "a Codex turn that starts underlines its tab" "@busy=$(tm display -p -t "$cx" '#{@busy}')"
echo '{"type":"event_msg","payload":{"type":"task_complete"}}' >> "$roll"
until_true 12 codex_busy 0 && ok "and one that ends clears it" || bad "and one that ends clears it" "@busy=$(tm display -p -t "$cx" '#{@busy}')"
is "leaving the pane marked done" "$(tm display -p -t "$cx" '#{@state}')" done
ag=$(tm list-panes -t agents:2 -F '#{pane_id} #{pane_start_command}' | awk '/--pane agy/ {print $1}')
agy_busy() { [[ "$(tm display -p -t "$ag" '#{@busy}')" == "$1" ]]; }
db="$H/.gemini/antigravity-cli/conversations/conv-agy-1.db"; mkdir -p "${db%/*}"; n0=$(wc -l < "$H/notify.log")
( for _ in 1 2 3 4; do echo x >> "$db"; sleep 1.5; done ) &
until_true 12 agy_busy 1 && ok "Antigravity writing to its conversation underlines its tab" || bad "Antigravity writing to its conversation underlines its tab" "@busy=$(tm display -p -t "$ag" '#{@busy}')"
wait; until_true 25 agy_busy 0 && ok "and going quiet clears it" || bad "and going quiet clears it" "@busy=$(tm display -p -t "$ag" '#{@busy}')"
is "an estimated signal sends no notification" "$(wc -l < "$H/notify.log")" "$n0"
tm set -pu -t "$cx" @state; tm set -pu -t "$pane" @state; tm set -pu -t "$ag" @state

# ---------------------------------------------------------------------------------- Shift+Tab in Antigravity
# agents --btab adds bypass to Antigravity's cycle: the split starts again on the same chat, with or
# without --dangerously-skip-permissions. The stand-in draws no screen, so each check types the two lines
# the real one ends its screen with (its prompt, then its mode line): the tty echoes them.
echo "Shift+Tab in an Antigravity split"
agy_runs() { grep -c '^agy ' "$H/started.log"; }
agy_keys() { tm capture-pane -p -t "$ag" | grep -o '\^\[\[Z' | wc -l; }   # Shift+Tab as the tty echoes it
agy_due() { tm display -p -t "$ag" '#{@btab_due}'; }
agy_screen() { tm send-keys -t "$ag" Enter; tm send-keys -t "$ag" -l "$1"; tm send-keys -t "$ag" Enter; tm send-keys -t "$ag" -l "$2"; sleep 0.3; }
agy_last() { grep '^agy ' "$H/started.log" | tail -n 1 | grep -qE -- "$1"; }
agy_back() { until_true 10 agy_last "$1"; }   # its latest start is like that
agy_tag() { tm display -p -t "$ag" '#{?#{==:#{@bypass},#{pane_pid}},1,}'; }   # 1: tagged as on bypass (@bypass is the pane's process)
agy_hdr() { tm display -p -t "$ag" '#{E:pane-border-format}' | sed -E 's/#\[[^]]*\]//g'; }   # the header's text, styles off
(( $(tm display -p -t "$ag" '#{pane_width}') >= 30 )) || bad "the Antigravity split is too narrow for the typed mode lines" "$(tm display -p -t "$ag" '#{pane_width}') columns"
n=$(agy_runs); agy_screen '>' '? for shortcuts'
sb "$A" --btab "$ag"; sleep 0.5
is "default mode: the key goes on to Antigravity, which runs on" "$(agy_runs) $(agy_keys)" "$n 1"
hasnt "... and its header says nothing of bypass" "tag=[$(agy_tag)] $(agy_hdr)" 'bypass|tag=\[1\]'
tm set -p -t "$ag" @busy 1; agy_screen '>' 'esc to cancel plan · N'
sb "$A" --btab "$ag"; sleep 0.5
is "plan mode, at work: not cut off, the switch to bypass waits, and the key takes it out of plan" "$(agy_runs) $(agy_due) $(agy_keys)" "$n bypass 2"
has "... and the header says that it waits" "$(agy_hdr)" ' bypass at turn end \['
mark "$ag" done; sleep 3
is "an end that the mode line denies (its Stop hook still runs) is waited out, the switch waiting" "$(agy_runs) $(agy_due)" "$n bypass"
sb "$A" --btab "$ag"; sleep 0.5
is "the key again takes the waiting switch back, and types nothing" "$(agy_runs) [$(agy_due)] $(agy_keys)" "$n [] 2"
hasnt "... and the header says so no longer" "$(agy_hdr)" 'bypass'
# It asks you (its permission question is on the screen): no work is cut off there, so bypass starts at once
tm set -p -t "$ag" @busy 1; tm set -p -t "$ag" @state busy; agy_screen '> 1. Yes, run ↑/↓ Navigate' 'esc to cancel plan · N'; sb "$A" --btab "$ag"
agy_back '^agy --conversation conv-agy-1 --dangerously-skip-permissions \|' && ok "plan mode, and it asks you: bypass starts at once, on the same chat" \
  || bad "plan mode, and it asks you: bypass starts at once, on the same chat" "$(tail -n 2 "$H/started.log")"
is "... with nothing left waiting, and the turn that was cut off marked as over" "$(agy_runs) [$(agy_due)] [$(tm display -p -t "$ag" '#{@state}')]" "$((n + 1)) [] []"
agy_screen '>' '? for shortcuts'; sb "$A" --btab "$ag"; agy_back '^agy --conversation conv-agy-1 \|' || bad "out of bypass again, for the next checks" "$(tail -n 2 "$H/started.log")"
n=$(agy_runs); tm set -p -t "$ag" @busy 1; agy_screen '>' 'esc to cancel plan · N'; sb "$A" --btab "$ag"; sleep 0.5
is "(at work with no question: the switch waits, as above)" "$(agy_runs) $(agy_due)" "$n bypass"
agy_screen '  1. Yes, accept ↑/↓ Navigate' 'esc to cancel'; sb "$A" --btab "$ag"
agy_back '^agy --conversation conv-agy-1 --dangerously-skip-permissions \|' && ok "the switch waits, then it asks you: the key starts bypass at once, and does not take it back" \
  || bad "the switch waits, then it asks you: the key starts bypass at once, and does not take it back" "runs $(agy_runs)/$n due=[$(agy_due)] $(tail -n 2 "$H/started.log")"
is "... once" "$(agy_runs) [$(agy_due)]" "$((n + 1)) []"
n=$(agy_runs); tm set -p -t "$ag" @busy 1; agy_screen '> 1. Yes, go on ↑/↓ Navigate' 'esc to cancel'; sb "$A" --btab "$ag"; sleep 0.5
is "in bypass it has no such question (that one is the agent's own): the switch back waits, as at any work" "$(agy_runs) $(agy_due)" "$n off"
sb "$A" --btab "$ag"; sleep 0.5
is "... and the key again takes it back" "$(agy_runs) [$(agy_due)]" "$n []"
tm set -p -t "$ag" @busy 0; agy_screen '>' '? for shortcuts'; sb "$A" --btab "$ag"; agy_back '^agy --conversation conv-agy-1 \|' || bad "out of bypass again, for the next checks" "$(tail -n 2 "$H/started.log")"
n=$(agy_runs)
# A message queued behind the turn: the mode line starts "Press up to edit queued messages", not "esc to cancel"
tm set -p -t "$ag" @busy 0; agy_screen '>' 'edit queued messages plan · N'; sb "$A" --btab "$ag"; sleep 0.5
is "a message queued behind the turn, and no mark: at work all the same, the switch waits" "$(agy_runs) $(agy_due)" "$n bypass"
agy_screen '>' 'edit queued messages'; mark "$ag" done; sleep 3
is "the turn ends with that message still queued: the switch waits for the queued turn too" "$(agy_runs) $(agy_due)" "$n bypass"
agy_screen '>' '? for shortcuts'; mark "$ag" done
agy_back '^agy --conversation conv-agy-1 --dangerously-skip-permissions \|' && ok "the turn ends on an empty prompt: it starts again in bypass, on the same chat" \
  || bad "the turn ends on an empty prompt: it starts again in bypass, on the same chat" "$(tail -n 2 "$H/started.log")"
is "and nothing is left waiting" "[$(agy_due)]" "[]"
has "... and the header says bypass" "tag=[$(agy_tag)] $(agy_hdr)" '^tag=\[1\] .* bypass \['
n=$(agy_runs); tm set -p -t "$ag" @busy 1; agy_screen '> draft' 'esc to cancel'; sb "$A" --btab "$ag"; sleep 0.5
is "in bypass, at work: the switch back waits too, and no key is typed" "$(agy_runs) $(agy_due) $(agy_keys)" "$n off 0"
has "... and the header says that it waits" "$(agy_hdr)" ' bypass off at turn end \['
agy_screen '>' '? for shortcuts 1 task(s)'; mark "$ag" done; sleep 3
is "the turn ends with a command still running in the background: the switch waits for that too" "$(agy_runs) $(agy_due)" "$n off"
agy_screen '> draft' '? for shortcuts'; mark "$ag" done; sleep 3
is "the turn ends with a draft in the prompt: it is not started again, the draft stays" "$(agy_runs) [$(agy_due)]" "$n []"
agy_screen '>' '? for shortcuts'; sb "$A" --btab "$ag"
agy_back '^agy --conversation conv-agy-1 \|' && ok "in bypass, at rest: the key starts it again without, on the same chat" \
  || bad "in bypass, at rest: the key starts it again without, on the same chat" "$(tail -n 2 "$H/started.log")"
hasnt "... and the header says bypass no longer" "tag=[$(agy_tag)] $(agy_hdr)" 'bypass|tag=\[1\]'
agy_screen '>' '? for shortcuts plan · N'; sb "$A" --btab "$ag"
agy_back '^agy --conversation conv-agy-1 --dangerously-skip-permissions \|' && ok "plan mode, at rest: the key starts it again in bypass" \
  || bad "plan mode, at rest: the key starts it again in bypass" "$(tail -n 2 "$H/started.log")"
agy_screen '>' '? for shortcuts'; sb "$A" --btab "$ag"; agy_back '^agy --conversation conv-agy-1 \|' || true   # as it was, for the checks below
# The tag ends with the agent: one in a session of its own (not in the fleet's tabs), started in bypass, then stopped
tm new-session -d -s tagx -c "$P1" "$A --pane restore 0 agy - - bypass 0"; tx=$(tm list-panes -t tagx -F '#{pane_id}')
tagx() { [[ "$(tm display -p -t "$tx" '#{?#{==:#{@bypass},#{pane_pid}},1,}')" == "$1" ]]; }
until_true 10 tagx 1 && ok "an Antigravity started in bypass carries the tag from its start" || bad "an Antigravity started in bypass carries the tag from its start" "@bypass=[$(tm display -p -t "$tx" '#{@bypass}')]"
xc=$(pgrep -P "$(tm display -p -t "$tx" '#{pane_pid}')" -f 'bin/agy' | head -n 1)
[[ -n "$xc" ]] && kill "$xc" $(pgrep -P "$xc") 2>/dev/null
until_true 10 tagx '' && ok "the agent ends: the tag ends with it, in the shell that follows" || bad "the agent ends: the tag ends with it, in the shell that follows" "@bypass=[$(tm display -p -t "$tx" '#{@bypass}')] agy pid=[$xc]"
tm respawn-pane -k -t "$tx" "$A --pane restore 0 agy - - bypass 0"; until_true 10 tagx 1 || bad "the split in bypass again, for the next check" "@bypass=[$(tm display -p -t "$tx" '#{@bypass}')]"
tm respawn-pane -k -t "$tx" 'sleep 600'; sleep 0.5
is "the split is started again as something else, nothing tidied: its header shows no tag of the one before" "[$(tm display -p -t "$tx" '#{?#{@bypass},left,gone}')] $(tm display -p -t "$tx" '#{E:pane-border-format}' | grep -c 'bypass')" "[left] 0"
tm kill-session -t tagx 2>/dev/null
sleep 1; tm set -pu -t "$ag" @state

# ---------------------------------------------------------------------------------- stop and start again
echo "Restart"
until_true 10 saved 11 || true; cp "$L" "$SBX/layout.before"; geo > "$SBX/before.txt"
out=$(echo y | sb "$A" --kill 2>&1); sleep 3
has "agents --kill saves the layout first" "$out" 'Layout saved'
is "and leaves the same splits on file" "$(bare "$L" | cksum)" "$(bare "$SBX/layout.before" | cksum)"
has "agents --dry-run shows what would reopen" "$(sb "$A" --dry-run)" 'plan mode'
: > "$H/started.log"; up; sleep 7
is "every tab and split is back in place, with its size, focus and minimised split" "$(geo)" "$(cat "$SBX/before.txt")"
st=$(cat "$H/started.log")
has "Claude is back on its own account and chat" "$st" 'claude .*--resume [0-9a-f-]{36} \| cfg=\.claude-others'
has "Codex is back on its own account and chat" "$st" 'codex resume [0-9a-f-]{36} \| home=\.codex-b'
has "Antigravity is back on its conversation" "$st" 'agy --conversation conv-agy-1'
has "the plan-mode split is back in plan mode" "$st" 'claude .*--permission-mode plan --resume'
is "one Gemini split gets the folder's latest chat, the other a new one" "$(grep -c '^gemini --resume latest' <<< "$st")/$(grep -c '^gemini  ' <<< "$st")" "1/1"
is "the minimised split is minimised again" "$(tm show -gqv @min_count)" 1
until_true 12 saved 11 || true
is "what is saved after the restart is what was restored" "$(bare "$L" | cksum)" "$(bare "$SBX/layout.before" | cksum)"

echo "A fleet that goes down hard"
sum=$(cksum < "$L")
for p in $(tm list-panes -a -F '#{pane_pid}'); do kill -9 "$p" 2>/dev/null; sleep 0.3; done; tm kill-server 2>/dev/null; sleep 5
is "does not spoil the saved layout" "$(cksum < "$L")" "$sum"

echo "Other starts"
up --fresh; sleep 2
is "agents --fresh opens one pane per project" "$(geo | wc -l)" 2
down; cp "$SBX/layout.before" "$L"; cp "$H/.config/agents/projects" "$SBX/projects.bak"
printf '# closed: P1 %s\nPtwo %s\nP3 %s\n' "$P1" "$P2" "$P3" > "$H/.config/agents/projects"
up; sleep 4
is "a project off the list stays closed, a new one opens" "$(tm list-windows -t agents -F '#{window_name}=#{window_panes}' | tr '\n' ' ')" "Ptwo=5 p two=1 P3=1 "
down; cp "$SBX/projects.bak" "$H/.config/agents/projects"

echo "The guards: nothing opens twice, and what was closed stays closed"
listed() { grep -v '^#' "$H/.config/agents/projects" | cut -d' ' -f1 | tr '\n' ' '; }
tabs() { tm list-windows -t agents -F '#{window_name}' | tr '\n' ' '; }
gone() { [[ " $(listed)" != *" $1 "* ]]; }
for i in 1 2 3; do
  cp "$SBX/layout.before" "$L"
  up & u1=$!; up & u2=$!; up & u3=$!; wait $u1 $u2 $u3; sleep 1
  is "three starts at the same moment open every tab once (try $i)" "$(tabs)" "P1 Ptwo p two "
  if flock -n "$L.start" true; then ok "and the running fleet does not keep the start lock"; else bad "and the running fleet does not keep the start lock"; fi
  down
done
awk -F'\t' '$1 == "W" { tab = $2 } tab == "P1"' "$SBX/layout.before" > "$SBX/copy"; cat "$SBX/layout.before" "$SBX/copy" > "$L"
up; sleep 1
is "a saved layout that holds a tab twice opens it once" "$(tabs)" "P1 Ptwo p two "
down; cp "$SBX/layout.before" "$L"; sed 's/[0-9a-f]\{8\}-[0-9a-f-]\{27\}/'"$(cat /proc/sys/kernel/random/uuid)"'/' "$SBX/copy" >> "$L"
up; sleep 1
is "a second tab of a project on other chats still opens" "$(tabs)" "P1 Ptwo p two P1 "
until_true 30 test "$(grep -c '^W' "$L")" -eq 4
w=$(tm list-windows -t agents -F '#{window_id}' | tail -1)
sb "$A" --close-tab "$w"; is "closing one of a project's two tabs keeps it on the list" "$(listed)" "P1 Ptwo "
down; cp "$SBX/layout.before" "$L"; up; until_true 30 saved 11; sleep 3
w=$(tm list-windows -t agents -F '#{window_id} #{@project}' | awk '$2 == "P1" { print $1 }')
sb "$A" --close-tab "$w"
is "Kill in a tab's menu takes its project off the list" "$(listed)" "Ptwo "
until_true 30 test "$(grep -c '^W' "$L")" -eq 2
hasnt "and the closed tab is out of the saved layout" "$(cat "$L")" $'^W\tP1\t'
sb "$A" --close-tab nope >/dev/null 2>&1; is "what is not a tab is refused" "$?" 2
down; up; sleep 1
is "the next start does not bring it back" "$(tabs)" "Ptwo p two "
down; cp "$SBX/projects.bak" "$H/.config/agents/projects"; printf 'P3 %s\n' "$P3" >> "$H/.config/agents/projects"
cp "$SBX/layout.before" "$L"; up; until_true 30 saved 12; sleep 4
tm kill-window -t "$(tm list-windows -t agents -F '#{window_id} #{@project}' | awk '$2 == "P3" { print $1 }')"   # the way exit or Ctrl+D ends it: without agents --close
until_true 40 gone P3 && ok "a project tab closed any other way leaves the list too" || bad "a project tab closed any other way leaves the list too" "$(listed)"
is "and only that one" "$(listed)" "P1 Ptwo "
for p in $(tm list-panes -a -F '#{pane_pid}'); do kill -9 "$p" 2>/dev/null; sleep 0.3; done; tm kill-server 2>/dev/null; sleep 5
is "a fleet that goes down hard takes nothing off the list" "$(listed)" "P1 Ptwo "
cp "$SBX/layout.before" "$L"; up; until_true 30 saved 11; sleep 4; mv "$P1" "$P1.away"
tm kill-window -t "$(tm list-windows -t agents -F '#{window_id} #{@project}' | awk '$2 == "P1" { print $1 }')"; sleep 14
is "nor does a project whose folder is away (a drive not mounted)" "$(listed)" "P1 Ptwo "
mv "$P1.away" "$P1"; down; cp "$SBX/projects.bak" "$H/.config/agents/projects"
stub pgrep <<'EOF'
#!/bin/bash
[[ -e "$HOME/window-open" ]]
EOF
stub qdbus <<'EOF'
#!/bin/bash
exit 0
EOF
stub alacritty <<'EOF'
#!/bin/bash
echo opened >> "$HOME/windows.log"; sleep 1; : > "$HOME/window-open"
EOF
sb "$A" --window >/dev/null 2>&1 & u1=$!; sb "$A" --window >/dev/null 2>&1 & u2=$!; wait $u1 $u2
is "two window openers at the same moment open one window" "$(grep -c opened "$H/windows.log")" 1
stub qdbus <<'EOF'
#!/bin/bash
exit 1
EOF
sb "$A" --window >/dev/null 2>&1
is "failing KWin focus does not open a second window" "$(grep -c opened "$H/windows.log")" 1
rm -f "$H/.local/bin/pgrep" "$H/.local/bin/qdbus" "$H/.local/bin/alacritty"
mkdir -p "$H/.config/autostart"; printf '[Desktop Entry]\nExec=%s --window\n' "$A" | tee "$H/.config/autostart/agents.desktop" > "$H/.config/autostart/agents.desktop.bak-1"
has "agents --doctor names a second login entry" "$(sb "$A" --doctor 2>&1)" 'more than one login entry starts the fleet: agents.desktop agents.desktop.bak-1'
cp "$SBX/layout.before" "$L"
has "starting the fleet warns when autostart has a duplicate" "$(sb "$A" 2>&1)" 'Warning: more than one login entry starts the fleet'
has "Ctrl+B & routes through agents --close-tab" "$(tm list-keys -T prefix '&')" 'agents --close-tab'
has "Ctrl+B x routes through agents --close" "$(tm list-keys -T prefix x)" 'agents --close '
down
rm "$H/.config/autostart/agents.desktop.bak-1"
printf '[Desktop Entry]\nExec=agents --window\nHidden = true\n' > "$H/.config/autostart/hidden.desktop"
has "and is content with one" "$(sb "$A" --doctor 2>&1)" 'ok +no more than one login entry'
printf '[Desktop Entry]\nExec=agents --window\n' > "$H/.config/autostart/hidden.desktop"
has "and catches PATH-relative Exec=agents too" "$(sb "$A" --doctor 2>&1)" 'more than one login entry starts the fleet:.*hidden.desktop'
rm "$H/.config/autostart/hidden.desktop"
hasnt "starting the fleet stays quiet with one autostart entry" "$(sb "$A" 2>&1)" 'Warning: more than one login entry'
down

echo "Agents that start a moment apart"
cp "$SBX/layout.before" "$L"; printf 'start-gap 1\n' > "$H/.config/agents/settings"; sum=$(bare "$L" | cksum); : > "$H/started.log"
up; sleep 2.5
waiting=0; for p in $(tm list-panes -a -F '#{pane_id}'); do if tm capture-pane -p -t "$p" | grep -q 'Starts in'; then waiting=$((waiting + 1)); fi; done
if (( waiting > 0 )); then ok "after a restart some agents wait their turn ($waiting were waiting 2 s in)"; else bad "after a restart some agents wait their turn" "none was waiting"; fi
is "while they wait, the saved layout is left alone" "$(bare "$L" | cksum)" "$sum"
until_true 20 test "$(wc -l < "$H/started.log")" -ge 9 || true; sleep 1
is "then all of them have started" "$(wc -l < "$H/started.log")" 9
is "in the same places as before" "$(geo)" "$(cat "$SBX/before.txt")"
printf 'start-gap 0\n' > "$H/.config/agents/settings"

echo "The watcher"
until_true 12 saved 11 || true
for w in $(pgrep -f "$A --layout-wat[c]h"); do kill "$w" 2>/dev/null; done; sleep 0.5
is "stopped by hand" "$(watchers)" 0
mark "$(tm display -p -t agents:1.1 '#{pane_id}')" done; sleep 1.5
if (( $(watchers) > 0 )); then ok "starts again at the next finished turn"; else bad "starts again at the next finished turn" "no watcher"; fi
sleep 3; touch "$H/claude-slow"; sum=$(cksum < "$L"); p0=$(tm display -p -t agents:1.1 '#{pane_pid}')
tm split-window -fh -t agents:1 "$A --pane claude $p0 main"; sleep 4
is "writes nothing while a new agent is still starting" "$(cksum < "$L")" "$sum"
until_true 15 saved 12 && ok "and writes the new split down once its chat is known" || bad "and writes the new split down once its chat is known" "$(grep -c '^P' "$L") splits on file"
hasnt "never without that chat" "$(cat "$L")" $'^P\tclaude\t[^\t]*\t-\t'
rm -f "$H/claude-slow"; down

echo "Chats that cannot simply be reopened"
EMPTY=11111111-aaaa-4bbb-8ccc-000000000001; OPEN=22222222-aaaa-4bbb-8ccc-000000000002
ids=($(awk -F'\t' '$1 == "P" && $2 == "claude" { print $4 }' "$SBX/layout.before"))
sed -e "s/${ids[0]}/$EMPTY/" -e "s/${ids[1]}/$OPEN/" "$SBX/layout.before" > "$L"
: >> "$H/.claude/projects/stub/$OPEN.jsonl"
( cd "$P1" && sb setsid claude --resume "$OPEN" >/dev/null 2>&1 & ); sleep 1
touch "$H/gemini-no-sessions"; : > "$H/started.log"
up; sleep 5
st=$(cat "$H/started.log")
hasnt "a chat nothing was said in is not resumed" "$st" "resume $EMPTY"
has "it comes back as a new chat" "$st" 'claude --allow-dangerously-skip-permissions \| cfg=\.claude \| cwd=.*/p1$'
shown=""; for p in $(tm list-panes -t agents:1 -F '#{pane_id}'); do shown+=$(tm capture-pane -p -t "$p"); done
has "a chat that is open in another window is not opened twice" "$shown" 'already open in another window'
is "Gemini with no earlier chat starts a new one instead" "$(grep -c '^gemini' <<< "$st")" 3
rm -f "$H/gemini-no-sessions"; pkill -f "^/bin/bash $H/.local/bin/claude --resume $OPEN" 2>/dev/null; down

# ---------------------------------------------------------------------------------- work folders
echo "Work folders"
rm -f "$L"; up; sleep 1.5
p0=$(tm display -p -t agents:1.1 '#{pane_pid}'); p1=$(tm display -p -t agents:2.1 '#{pane_pid}'); : > "$H/started.log"
tm split-window -fh -t agents:1 "$A --pane wt-claude $p0 main"; sleep 2.5
WT="$SBX/proj/.acf-worktrees/p1-1"
if [[ -d "$WT" ]]; then ok "a split can get a folder of its own"; else bad "a split can get a folder of its own" "no $WT"; fi
is "on a branch of its own" "$(git -C "$WT" branch --show-current 2>/dev/null)" "acf/p1-1"
has "the agent starts in it" "$(cat "$H/started.log")" "cwd=$WT\$"
wp=$(tm list-panes -t agents:1 -F '#{pane_id} #{pane_start_command}' | awk '/wt-claude/ {print $1}')
is "the pane header is told the branch" "$(tm display -p -t "$wp" '#{@wt}')" "acf/p1-1"
has "agents --worktrees lists it as in use" "$(sb "$A" --worktrees)" 'acf/p1-1 .*in use'
logs_project=$(HOME="$H" python3 -I -c 'import runpy, sys; m = runpy.run_path(sys.argv[1], run_name="x"); print(m["worktree_main"](sys.argv[2]))' "$( [[ -e "$BIN/afc-logs" ]] && echo "$BIN/afc-logs" || echo "$REPO/bin/afc-logs")" "$WT" 2>&1)
is "the chat log knows which project it came from" "$logs_project" "$(readlink -f "$P1")"
tm split-window -fh -t agents:2 "$A --pane wt-claude $p1 main"; sleep 1.5
shown=""; for p in $(tm list-panes -t agents:2 -F '#{pane_id}'); do shown+=$(tm capture-pane -p -t "$p"); done
has "a folder that is not a git project says so and starts no agent" "$shown" 'No work folder was made'
out=$(echo y | sb "$A" --worktrees --prune 2>&1)
if [[ -d "$WT" ]]; then ok "a work folder in use is not removed"; else bad "a work folder in use is not removed" "$out"; fi
tm kill-pane -t "$wp"; sleep 0.5
out=$(echo y | sb "$A" --worktrees --prune 2>&1)
if [[ ! -d "$WT" ]] && ! git -C "$P1" show-ref --verify --quiet refs/heads/acf/p1-1; then ok "a finished one is removed, with its branch"; else bad "a finished one is removed, with its branch" "$out"; fi

# ---------------------------------------------------------------------------------- handing a chat on
echo "Handing a chat to another tool"
pane=$(tm display -p -t agents:1.1 '#{pane_id}'); pid=$(tm display -p -t agents:1.1 '#{pane_pid}')
cl=$(pgrep -P "$pid" -x claude | head -1); chat=$(jq -r .sessionId "$H/.claude/sessions/$cl.json" 2>/dev/null)
echo "the earlier chat" > "$H/thread-$chat.md"; : > "$H/started.log"
sb "$A" --switch codex:main "$pane" "$pid" handoff >/dev/null 2>&1; sleep 2.5
has "the new agent is started on the log of the chat it takes over" "$(cat "$H/started.log")" "^codex The work in this folder .*$H/thread-$chat.md"
pid=$(tm display -p -t agents:1.1 '#{pane_pid}'); : > "$H/started.log"
sb "$A" --switch gemini "$pane" "$pid" fresh >/dev/null 2>&1; sleep 2
is "\"a new chat\" starts it with nothing" "$(cut -d'|' -f1 "$H/started.log")" "gemini  "

echo "Menus and the tmux config"
is "the tmux config loads without complaint" "$(tm source-file "$H/.tmux.conf" 2>&1)" ""
has "Alt+L is bound to the overview" "$(tm list-keys -T root 2>/dev/null)" 'M-l .*--overview-menu'
# TERM of its own: run from an agent's shell (TERM=dumb) tmux refuses to attach and the menu checks are lost
( sb script -qfc "env TERM=xterm-256color tmux -L $SOCK attach -t agents" /dev/null </dev/null >/dev/null 2>&1 & ); sleep 1.5
client=$(tm list-clients -F '#{client_name}' | head -1)
if [[ -n "$client" ]]; then
  pane=$(tm display -p -t agents:2.1 '#{pane_id}'); pid=$(tm display -p -t agents:2.1 '#{pane_pid}')
  is "the overview menu opens" "$(sb "$A" --overview-menu "$client" 2>&1; echo "rc=$?")" "rc=0"; tm send-keys -t "$pane" Escape 2>/dev/null
  is "the split menu's work-folder page says no in a folder without git" "$(sb "$A" --split-menu "$client" "$pane" "$pid" wt 2>&1; echo "rc=$?")" "rc=0"
  is "the split menu opens" "$(sb "$A" --split-menu "$client" "$pane" "$pid" 2>&1; echo "rc=$?")" "rc=0"
  is "the account menu opens, with each account's limits" "$(echo 'S12% W30%' > "$H/usage-main"; sb "$A" --account-menu "$client" "$pane" "$pid" 2>&1; echo "rc=$?")" "rc=0"
  for x in "" codex agy gemini opencode devin claude; do
    is "the sign-in menu opens${x:+ for $x}" "$(sb "$A" --sign-in-menu "$client" $x 2>&1; echo "rc=$?")" "rc=0"; tm send-keys -t "$pane" Escape 2>/dev/null
  done
  is "Alt+G to another tool asks what to start from" "$(sb "$A" --switch codex:main "$pane" "$pid" ask "$client" 2>&1; echo "rc=$?")" "rc=0"
  is "and starts nothing until that is answered" "$(tm display -p -t "$pane" '#{pane_pid}')" "$pid"
else bad "a stand-in terminal could be attached for the menu checks" "no client"; fi

echo "Antigravity's sign-in"
# Since 2026-11 Antigravity keeps its token in the system keyring and leaves only a marker in
# ~/.config/antigravity; before that the account list called a signed-in Antigravity "not signed in"
has "no token and no marker: not signed in" "$(sb "$A" --accounts 2>&1)" '^\* agy +main +not signed in'
mkdir -p "$H/.gemini/antigravity-cli"
echo 'applyAuthResult: email=stale@example.com, authMethod=consumer' > "$H/.gemini/antigravity-cli/cli.log"
has "a stale cli.log alone still says not signed in" "$(sb "$A" --accounts 2>&1)" '^\* agy +main +not signed in'
mkdir -p "$H/.config/antigravity"; : > "$H/.config/antigravity/credential-user-scope"
has "signed in with cli.log shows the email" "$(sb "$A" --accounts 2>&1)" '^\* agy +main +stale@example\.com '
rm -f "$H/.gemini/antigravity-cli/cli.log"
mkdir -p "$H/.gemini/antigravity-cli/log"
echo 'applyAuthResult: email=fallback@example.com, authMethod=consumer' > "$H/.gemini/antigravity-cli/log/cli-20261130_100000.log"
has "missing cli.log falls back to newest log/cli-*.log" "$(sb "$A" --accounts 2>&1)" '^\* agy +main +fallback@example\.com '
rm -rf "$H/.gemini/antigravity-cli/log"
has "the keyring marker: signed in" "$(sb "$A" --accounts 2>&1)" '^\* agy +main +signed in '
rm -rf "$H/.config/antigravity" "$H/.gemini/antigravity-cli"

echo "The memory wall"
# agents.slice is not reachable from a sandbox, so hand the wall a memory.stat of our own
# (AGENTS_STAT). "full" is 10.8G of real memory against a 12G limit, "room" is 2G of it.
WFULL="$SBX/wall-full"; WROOM="$SBX/wall-room"; mkdir -p "$WFULL" "$WROOM"
printf 'anon 11600000000\nfile 3700000000\n' > "$WFULL/memory.stat"; echo 12884901888 > "$WFULL/memory.high"
printf 'anon 2000000000\nfile 3700000000\n'  > "$WROOM/memory.stat"; echo 12884901888 > "$WROOM/memory.high"
wall() { sb env AGENTS_STAT="$1/memory.stat" "${@:2}"; }
P4="$SBX/proj/p4"; mkdir -p "$P4"

has "a full fleet reports the wall up, with the figures" \
    "$(wall "$WFULL" "$A" --status 2>&1)" 'memory wall: +UP.*11G of its 12G limit'
has "a fleet with room reports room for another agent" \
    "$(wall "$WROOM" "$A" --status 2>&1)" 'memory wall: +room for another agent'
printf 'start-gap 0\nmem-wall 0\n' > "$H/.config/agents/settings"
has "mem-wall 0 turns the wall off, however full the fleet is" \
    "$(wall "$WFULL" "$A" --status 2>&1)" 'memory wall: +off'
printf 'start-gap 0\n' > "$H/.config/agents/settings"

before=$(tm list-windows -t agents -F '#{window_name}' | tr '\n' ' ')
out=$(wall "$WFULL" "$A" --add "$P4" </dev/null 2>&1); rc=$?
has "a project added to a full fleet is refused, and says what is using the memory" "$out" 'No tab opened.*11G of its 12G limit'
is  "and that refusal is an error, so a script calling it knows" "$rc" "1"
is  "and no tab was opened" "$(tm list-windows -t agents -F '#{window_name}' | tr '\n' ' ')" "$before"
has "but it stays on the list, to open at the next start" "$(cat "$H/.config/agents/projects")" "$(basename "$P4")"

n0=$(grep -c . "$H/started.log" 2>/dev/null || echo 0)
out=$(wall "$WFULL" "$A" --pane claude 0 </dev/null 2>&1)
has "a new agent split on a full fleet leaves a shell and says why" "$out" 'Not starting an agent here.*of its 12G limit'
has "and tells you how to make room" "$out" 'Close a split you have finished with'
is  "and no agent was started" "$(grep -c . "$H/started.log" 2>/dev/null || echo 0)" "$n0"
hasnt "a terminal split is never refused: it may be how you free the memory" \
    "$(wall "$WFULL" "$A" --pane term 0 </dev/null 2>&1)" 'Not starting'
hasnt "nor is a terminal split coming back from the saved layout" \
    "$(wall "$WFULL" "$A" --pane restore 0 term - - </dev/null 2>&1)" 'Not starting'
has "but an agent coming back from the saved layout is" \
    "$(wall "$WFULL" "$A" --pane restore 0 claude main - </dev/null 2>&1)" 'Not starting an agent here'

out=$(wall "$WFULL" "$A" --doctor 2>&1)
has "the check-up reports the wall as up" "$out" 'the memory wall is UP'
has "and reports it as on, with room, when there is room" "$(wall "$WROOM" "$A" --doctor 2>&1)" 'ok +the memory wall is on at 90%'
sed -i "/$(basename "$P4")/d" "$H/.config/agents/projects"
out=$(wall "$WROOM" "$A" --add "$P4" </dev/null 2>&1)
has "with room, the same project opens its tab" "$out" 'Opened tab'

echo "The machine wall"
# Same refusals as the memory wall, for the whole machine: CPU 97% busy, or RAM 95% full, against walls at 90%.
sleep 3   # the tab opened just above starts its agent a moment later: let that line land before counting
n0=$(grep -c . "$H/started.log" 2>/dev/null || echo 0)
out=$(LOAD="$SBX/load-cpu" wall "$WROOM" "$A" --pane claude 0 </dev/null 2>&1)
has "a new agent split on a machine with its CPU spent leaves a shell and says why" "$out" "Not starting an agent here.*CPU is 97% busy"
is  "and no agent was started" "$(grep -c . "$H/started.log" 2>/dev/null || echo 0)" "$n0"
out=$(LOAD="$SBX/load-ram" wall "$WROOM" "$A" --pane claude 0 </dev/null 2>&1)
has "nor on a machine with its RAM nearly full, though the fleet itself has room" "$out" "Not starting an agent here.*RAM is 95% full"
hasnt "a terminal split is never refused by the machine wall either" \
    "$(LOAD="$SBX/load-cpu" wall "$WROOM" "$A" --pane term 0 </dev/null 2>&1)" 'Not starting'
# An agent that is let through really starts, and the stand-in never ends by itself: start it aside,
# look for its line in started.log, then end it.
through() {  # through <sample file> <agents arguments...>: "started" when an agent came up within 60 s
  local n0 i got=refused   # (a split from "pane 0" looks at every process first, slow on a busy machine)
  n0=$(grep -c . "$H/started.log" 2>/dev/null || echo 0)
  ( LOAD="$1" wall "$WROOM" timeout 60 "$A" "${@:2}" </dev/null >/dev/null 2>&1 & )
  for i in $(seq 120); do
    sleep 0.5
    if (( $(grep -c . "$H/started.log" 2>/dev/null || echo 0) > n0 )); then got=started; break; fi
  done
  pkill -f "^/bin/bash $H/.local/bin/claude --allow-dangerously-skip-permissions\$" 2>/dev/null
  echo "$got"
}
is "an agent coming back after a restart is let through a busy CPU (a starting fleet uses every core)" \
    "$(through "$SBX/load-cpu" --pane restore 0 claude main -)" started
has "but not through a full RAM" \
    "$(LOAD="$SBX/load-ram" wall "$WROOM" "$A" --pane restore 0 claude main - </dev/null 2>&1)" 'Not starting an agent here'
has "agents --status shows the machine wall up, and for what" \
    "$(LOAD="$SBX/load-cpu" wall "$WROOM" "$A" --status 2>&1)" 'machine wall: UP for CPU'
has "and room when the machine is calm" "$(wall "$WROOM" "$A" --status 2>&1)" 'machine wall: room for another agent'
P5="$SBX/proj/p5"; mkdir -p "$P5"
out=$(LOAD="$SBX/load-cpu" wall "$WROOM" "$A" --add "$P5" </dev/null 2>&1); rc=$?
has "a project added by hand to a machine with its CPU spent is refused" "$out" 'No tab opened.*CPU is 97% busy'
is  "and that refusal is an error" "$rc" "1"
sed -i "/$(basename "$P5")/d" "$H/.config/agents/projects"
printf 'start-gap 0\ncpu-wall 0\nram-wall 0\n' > "$H/.config/agents/settings"
is "cpu-wall 0 turns the CPU wall off" "$(through "$SBX/load-cpu" --pane claude 0)" started
is "and ram-wall 0 the RAM wall" "$(through "$SBX/load-ram" --pane claude 0)" started
printf 'start-gap 0\n' > "$H/.config/agents/settings"

echo "The kill keys in a tmux that is not the fleet's"
# ~/.tmux.conf loads there too: until 2026-11-30 its kill keys closed the fleet pane or tab with the same id.
# They run without AGENTS_SOCK, so the fleet here is a server called "agents", as in real use. All three
# servers stand in a socket folder of the sandbox's own, which keeps the real fleet out of reach.
mkdir -p "$SBX/iso"
it() { local s=$1; shift; sb env -u AGENTS_SOCK TMUX_TMPDIR="$SBX/iso" AGENTS_LAYOUT="$SBX/iso/layout" tmux -L "$s" -f /dev/null "$@"; }
its() { it "$1" list-panes -a -F '#{window_id} #{pane_id}' | tr '\n' ' '; }
for s in agents other named; do   # the same ids in each
  it "$s" new-session -d -s "$s" -x 80 -y 24 'sleep 300'
  for _ in 1 2 3; do it "$s" new-window -d 'sleep 300'; done
done
it agents set -w -t @1 @project P1; it agents set -w -t @2 @project P1
before="$(its agents)$(listed)"
if [[ "$(it agents display -p '#{socket_path}')" == "$SBX/iso/"* && "$(its agents)" == "@0 %0 @1 %1 @2 %2 @3 %3 " && "$(its agents)" == "$(its other)" && "$(its agents)" == "$(its named)" ]]; then
  ok "the same ids are in every server, all in the sandbox"
  it other run-shell "$A --close %1"
  is "closing a pane there closes that server's own pane" "$(its other)" "@0 %0 @2 %2 @3 %3 "
  it other run-shell "$A --close-tab @2"
  is "closing a tab there closes its own tab" "$(its other)" "@0 %0 @3 %3 "
  is "and the fleet keeps every pane, tab and project" "$(its agents)$(listed)" "$before"
  # With AGENTS_SOCK the caller names the server: until 2026-11-30 the one it ran in lost the pane or tab
  it other run-shell "AGENTS_SOCK=named $A --close %0"; it other run-shell "AGENTS_SOCK=named $A --close-tab @3"
  is "a named server loses the pane and the tab" "$(its named)" "@1 %1 @2 %2 "
  is "and the server the command runs in keeps them" "$(its other)" "@0 %0 @3 %3 "
  is "and so does the fleet" "$(its agents)$(listed)" "$before"
else bad "the same ids are in every server, all in the sandbox" "$(it agents display -p '#{socket_path}') $(its agents)| $(its other)| $(its named)"; fi
for s in agents other named; do it "$s" kill-server 2>/dev/null; done

echo "The global rules reach every account"
# Until 2026-11-30 only the main account of each tool had them: an extra account started without
mkdir -p "$H/.gemini" "$H/.codex" "$H/.claude-others"
as() { sb env AGENTS_CLAUDE=/bin/true AGENTS_CODEX=/bin/true AGENTS_GEMINI=/bin/true AGENTS_AGY=/bin/true "$A" --as "$1" </dev/null >/dev/null 2>&1; }
printf 'main ~\nextra ~/g-extra\n' > "$H/.config/agents/accounts-gemini"
printf 'main ~\nextra ~/agy-extra\n' > "$H/.config/agents/accounts-agy"
rm -f "$H/.claude/CLAUDE.md" "$H/.claude-others/CLAUDE.md" "$H/.codex/AGENTS.md" "$H/.codex-b/AGENTS.md"
as others; as codex:acctb
is "no global rules, no dangling links" "$(ls -d "$H/.claude-others/CLAUDE.md" "$H/.codex-b/AGENTS.md" 2>/dev/null; find "$H/.claude-others" "$H/.codex-b" -maxdepth 1 \( -name CLAUDE.md -o -name AGENTS.md \))" ""
echo "rule claude" > "$H/.claude/CLAUDE.md"; echo "rule codex" > "$H/.codex/AGENTS.md"; echo "rule gemini" > "$H/.gemini/GEMINI.md"
echo "its own" > "$H/.claude-others/CLAUDE.md"; echo "its own" > "$H/.codex-b/AGENTS.md"
for a in others codex:acctb gemini:extra agy:extra; do as "$a"; done
is "another Claude account reads them" "$(cat "$H/.claude-others/CLAUDE.md")" "rule claude"
is "another Codex account too" "$(cat "$H/.codex-b/AGENTS.md")" "rule codex"
is "another Gemini account too" "$(cat "$H/g-extra/.gemini/GEMINI.md")" "rule gemini"
is "another Antigravity account too" "$(cat "$H/agy-extra/.gemini/GEMINI.md")" "rule gemini"
is "a file the account had of its own is kept" "$(cat "$H"/.claude-others/CLAUDE.md.bak-* "$H"/.codex-b/AGENTS.md.bak-* | tr '\n' ' ')" "its own its own "
echo "rule two" >> "$H/.claude/CLAUDE.md"; as others; as codex:acctb; as main; as codex:main
is "a later change reaches it at once" "$(tail -1 "$H/.claude-others/CLAUDE.md")" "rule two"
is "starting again makes no more backups" "$(ls "$H"/.claude-others/CLAUDE.md.bak-* "$H"/.codex-b/AGENTS.md.bak-* | wc -l)" "2"
is "the main account keeps its real files" "$(find "$H/.claude/CLAUDE.md" "$H/.codex/AGENTS.md" "$H/.gemini/GEMINI.md" -type f | wc -l)" "3"
rm -rf "$H/g-extra" "$H/agy-extra" "$H/.config/agents/accounts-gemini" "$H/.config/agents/accounts-agy"

echo "Every account has a sign-in of its own, and more can be added"
# Until 2026-11-30 every Antigravity account was main's: agy had dropped the switch that kept them apart
printf 'main ~\nextra ~/agy-extra\n' > "$H/.config/agents/accounts-agy"
printf 'main ~\nextra ~/g-extra\n' > "$H/.config/agents/accounts-gemini"
cat > "$SBX/show-env" <<'SH'
#!/bin/bash
echo "home=${HOME##*/} gem=${GEMINI_CLI_HOME##*/} agyfile=${AGY_CLI_FORCE_FILE_TOKEN_STORAGE:-no} gemfile=${GEMINI_FORCE_FILE_STORAGE:-no} codex=${CODEX_HOME##*/} copilot=${COPILOT_HOME##*/} args=$*"
SH
chmod +x "$SBX/show-env"
run_as() { sb env AGENTS_AGY="$SBX/show-env" AGENTS_GEMINI="$SBX/show-env" AGENTS_CODEX="$SBX/show-env" AGENTS_COPILOT="$SBX/show-env" AGENTS_OPENCODE="$SBX/show-env" AGENTS_DEVIN="$SBX/show-env" "$A" "$@" 2>&1; }
has "another Antigravity account keeps its sign-in in its own folder" "$(run_as --as agy:extra </dev/null)" '^home=agy-extra .*agyfile=true'
has "the main one stays on the keyring" "$(run_as --as agy:main </dev/null)" '^home=home .*agyfile=no'
has "another Gemini account keeps its key in its own folder" "$(run_as --as gemini:extra </dev/null)" 'gem=g-extra .*gemfile=true'
has "the main one stays on the keyring too" "$(run_as --as gemini:main </dev/null)" 'gem= .*gemfile=no'
mkdir -p "$H/.config/antigravity" "$H/agy-extra/.gemini/antigravity-cli"; : > "$H/.config/antigravity/credential-user-scope"
echo '{"security":{"auth":{"selectedType":"gemini-api-key"}}}' > "$H/.gemini/settings.json"
list=$(run_as --accounts </dev/null)
has "main's Antigravity sign-in is not shown as the other account's" "$list" '^  agy +extra +not signed in'
has "nor main's Gemini key" "$list" '^  gemini +extra +not signed in'
has "main itself still shows both" "$(grep -cE '^\* (agy +main +signed in|gemini +main +API key)' <<< "$list")" '^2$'
USAGE() { sb env ${LEAK:+"$LEAK"} python3 -I -B - "$BIN/llm-usage" "$1" <<'PY'
import importlib.machinery, importlib.util, sys
ld = importlib.machinery.SourceFileLoader("u", sys.argv[1]); u = importlib.util.module_from_spec(importlib.util.spec_from_loader("u", ld)); ld.exec_module(u)
def run(*a, **k):
    print("started agyfile=" + k["env"].get("AGY_CLI_FORCE_FILE_TOKEN_STORAGE", "no")); raise OSError
u.subprocess.run = run
print(u.agy_read(sys.argv[2]))
PY
}
is "the usage figures never read main's limits for an account that is not signed in" "$(USAGE extra)" "no data: agy not signed in"
echo '{}' > "$H/agy-extra/.gemini/antigravity-cli/antigravity-oauth-token"; echo x > "$H/g-extra/.gemini/gemini-credentials.json"
has "and read a signed-in one from its own folder" "$(USAGE extra)" 'started agyfile=true'
has "main's as before" "$(USAGE main)" 'started agyfile=no'
has "with a sign-in of their own, both are shown" "$(run_as --accounts </dev/null | grep -cE '^  (agy +extra +signed in|gemini +extra +API key)')" '^2$'
for t in codex:login copilot:login; do
  has "a new ${t%:*} account is added and its own sign-in starts" "$(run_as --add-account "${t%:*}" work </dev/null)" "(codex|copilot)=\.${t%:*}-work .*args=${t#*:}\$"
done
is "a tool that had no list keeps its main account" "$(awk '{print $1}' "$H/.config/agents/accounts-copilot" | tr '\n' ' ')" "main work "
printf 'main ~\nextra ~/agy-extra' > "$H/.config/agents/accounts-agy"
has "a new Antigravity account gets a home of its own" "$(run_as --add-account agy work </dev/null)" '^home=work .*agyfile=true'
is "a last line without an end is not run into" "$(awk '{print $1}' "$H/.config/agents/accounts-agy" | tr '\n' ' ')" "main extra work "
echo 'applyAuthResult: email=extra@example.com, authMethod=consumer' > "$H/agy-extra/.gemini/antigravity-cli/cli.log"
has "extra agy account reads its email from its own cli.log" "$(run_as --accounts </dev/null)" '^  agy +extra +extra@example\.com '
# Email past 64 KiB and newer rotated log both supersede older head/cli.log entries
python3 -c '
p = "'"$H/agy-extra/.gemini/antigravity-cli/cli.log"'"
with open(p, "w") as f:
    f.write("applyAuthResult: email=old@example.com, authMethod=consumer\n")
    f.write(("x" * 100 + "\n") * 800)
    f.write("applyAuthResult: email=tail@example.com, authMethod=consumer\n")
'
has "agy email reads latest event past 64 KiB in long cli.log" "$(run_as --accounts </dev/null)" '^  agy +extra +tail@example\.com '
mkdir -p "$H/agy-extra/.gemini/antigravity-cli/log"
sleep 0.05
echo 'applyAuthResult: email=rotated@example.com, authMethod=consumer' > "$H/agy-extra/.gemini/antigravity-cli/log/cli-20990101_000000.log"
has "agy email prefers newer rotated log over older cli.log" "$(run_as --accounts </dev/null)" '^  agy +extra +rotated@example\.com '
rm -rf "$H/agy-extra/.gemini/antigravity-cli/log"
echo 'applyAuthResult: email=extra@example.com, authMethod=consumer' > "$H/agy-extra/.gemini/antigravity-cli/cli.log"
# Space in HOME must stay properly quoted in --sign-in-menu commands
SPHOME="$SBX/my home"; mkdir -p "$SPHOME/.local/bin" "$SPHOME/.config/agents"
ln -s "$BIN/agents" "$SPHOME/.local/bin/agents"
printf '#!/usr/bin/env bash\nfor a in "$@"; do printf "%%s\\n" "$a"; done\n' > "$SPHOME/.local/bin/tmux"
chmod +x "$SPHOME/.local/bin/tmux"
sp_out=$(env -u TMUX -u TMUX_PANE HOME="$SPHOME" PATH="$SPHOME/.local/bin:/usr/bin:/bin" "$SPHOME/.local/bin/agents" --sign-in-menu dummy agy 2>&1)
has "sign-in menu safely quotes HOME containing a space" "$sp_out" "display-popup -E -w 90% -h 90% -d \"$SPHOME\" \"'$SPHOME/.local/bin/agents'"
rm -f "$H/.local/bin/tmux"
printf '#!/usr/bin/env bash\nfor a in "$@"; do printf "%%s\\n" "$a"; done\n' > "$H/.local/bin/tmux"
chmod +x "$H/.local/bin/tmux"
menu_out=$(sb "$A" --sign-in-menu dummy agy 2>&1)
# Alt+G's rows: each tool once, "|" for a line. A label after an empty argument has a line above it; two empty ones are two lines.
printf '#!/usr/bin/env bash\n[[ " $* " == *" display-menu "* ]] || exit 0\nfor a in "$@"; do printf "%%s\\n" "$a"; done\n' > "$H/.local/bin/tmux"
alt_g() { run_as --account-menu dummy %0 $$ | awk '
  /^$/ && NR > 1 && prev == "" { printf "| " }
  /^(Claude|Gemini|Codex|Antigravity|Copilot|OpenCode|Devin|Add)( |$)/ { if (prev == "") printf "| "; if (prev == "" || $1 != tool) printf "%s ", $1; tool = $1 }
  { prev = $0 }'; }
alt_g_rows=$(alt_g)
mv "$H/.config/agents/accounts-agy" "$SBX/accounts-agy.kept"; echo '# none' > "$H/.config/agents/accounts-agy"
alt_g_none=$(alt_g)
mv "$SBX/accounts-agy.kept" "$H/.config/agents/accounts-agy"
ln -sfn "$TMUXBIN" "$H/.local/bin/tmux"
is "Alt+G has one line between tools, and none between one tool's accounts" "$alt_g_rows" "Claude | Gemini | Codex | Antigravity | Copilot | OpenCode | Devin | Add "
is "a tool with no accounts leaves no double line" "$alt_g_none" "Claude | Gemini | Codex | Copilot | OpenCode | Devin | Add "
has "sign-in menu lists signed-in agy account with its email" "$menu_out" '^extra   extra@example\.com   \(re-sign in\)$'
has "sign-in menu lists keyring main account" "$menu_out" '^main   signed in   \(re-sign in\)$'
has "sign-in menu lists unsigned agy account" "$menu_out" '^Sign in work$'
has "sign-in menu keeps Add a new account" "$menu_out" '^Add a new account\.\.\.$'
has "the popup asks for the name" "$(printf 'second\n\n' | run_as --add-account codex --wait)" 'codex=\.codex-second .*args=login$'
before=$(cat "$H"/.config/agents/accounts-*)
for n in work Work ../x 'a b' 'x;y' -x codex ''; do run_as --add-account codex "$n" </dev/null >/dev/null && bad "the name '$n' is refused"; done
run_as --add-account opencode work </dev/null >/dev/null && bad "OpenCode has no second account"
run_as --add-account devin work </dev/null >/dev/null && bad "Devin has no second account"
is "a name that is taken, unsafe or a tool's is refused, and the lists stay as they were" "$(cat "$H"/.config/agents/accounts-*)" "$before"
run_as --sign-in codex:nobody </dev/null >/dev/null && bad "signing in an unknown account fails" || ok "signing in an unknown account fails"
has "OpenCode adds a sign-in" "$(run_as --sign-in opencode:main </dev/null)" 'args=auth login$'
has "Devin signs in with its own auth login, in the home folder" "$(run_as --sign-in devin:main </dev/null)" '^home=home .*args=auth login$'
has "and an account with no credentials file is not signed in" "$(run_as --accounts </dev/null)" '^\* devin +main +not signed in \(devin auth login\)'
has "a sign-in that was not finished says so" "$(run_as --sign-in codex:work </dev/null; echo "rc=$?")" 'rc=1'
mkdir -p "$H/.gemini-homes/old/.gemini"; echo x > "$H/.gemini-homes/old/.gemini/gemini-credentials.json"; ln -s "$H/.gemini/settings.json" "$H/.gemini-homes/old/.gemini/settings.json"
has "a folder that is already signed in is only put on the list" "$(run_as --add-account gemini old </dev/null)" 'already signed in: API key'
# An agent on an extra account hands its two switches to all it starts: until 2026-11-30 main then looked signed out
leaky() { sb env GEMINI_FORCE_FILE_STORAGE=true AGY_CLI_FORCE_FILE_TOKEN_STORAGE=true AGENTS_AGY="$SBX/show-env" AGENTS_GEMINI="$SBX/show-env" "$A" --as "$1" </dev/null 2>&1; }
is "started from an agent on another account, main and the others still start on their own sign-in" \
   "$(for a in agy:main gemini:main agy:extra gemini:extra; do leaky "$a"; done | grep -oE 'agyfile=.* gemfile=[a-z]+' | tr '\n' ' ')" \
   "agyfile=no gemfile=no agyfile=no gemfile=no agyfile=true gemfile=true agyfile=no gemfile=true "
has "and main's usage figures too" "$(LEAK=AGY_CLI_FORCE_FILE_TOKEN_STORAGE=true USAGE main)" 'started agyfile=no'
gem() { run_as --accounts </dev/null | awk -v n="$1" '$(NF-1) != "" { sub(/^\*/, " ") } $1 == "gemini" && $2 == n { $1 = $2 = $NF = ""; gsub(/^ +| +$/, ""); print }'; }
rm -f "$H/g-extra/.gemini/gemini-credentials.json" "$H/g-extra/.gemini/settings.json"
echo '{"security":{"auth":{"selectedType":"oauth-personal"}}}' > "$H/.gemini/settings.json"; run_as --as gemini:extra </dev/null >/dev/null
is "main's Gemini sign-in type, read through the link, is not the other account's sign-in" "$(readlink "$H/g-extra/.gemini/settings.json") $(gem main) / $(gem extra)" "$H/.gemini/settings.json oauth-personal / not signed in"
echo x > "$H/g-extra/.gemini/oauth_creds.json"; is "its own sign-in is" "$(gem extra)" "oauth-personal"
rm -f "$H/g-extra/.gemini/oauth_creds.json" "$H/g-extra/.gemini/settings.json"
echo '{"security":{"auth":{"selectedType":"vertex-ai"}}}' > "$H/g-extra/.gemini/settings.json"; is "and so are settings of its own" "$(gem extra)" "vertex-ai"
cod() { mkdir -p "$H/.codex-b"; printf '%s' "$1" > "$H/.codex-b/auth.json"; run_as --accounts </dev/null | grep -E '^. codex +acctb ' | grep -oE 'API key|not signed in|signed in|[a-z]+@[a-z.]+'; }
is "a Codex API key is a sign-in; an empty or broken file is not" \
   "$(for j in '{"auth_mode":"apikey","OPENAI_API_KEY":"sk-x","tokens":null}' '{"OPENAI_API_KEY":null,"tokens":null}' '{"OPENAI_API_KEY":""}' '[]' '{'; do cod "$j"; done | tr '\n' ',')" \
   "API key,not signed in,not signed in,not signed in,not signed in,"
is "a ChatGPT sign-in still shows who it is, also with a key beside it" "$(cod "{\"OPENAI_API_KEY\":\"sk-x\",\"tokens\":{\"id_token\":\"x.$(printf '{"email":"me@example.invalid"}' | base64 -w0 | tr -d '=').x\"}}")" "me@example.invalid"
rm -f "$H/.codex-b/auth.json"
mkdir -p "$H/.copilot/hooks" "$H/.copilot/skills/collab"; echo "rule copilot" > "$H/.copilot/copilot-instructions.md"
echo '{}' > "$H/.copilot/hooks/afc-rules.json"; echo skill > "$H/.copilot/skills/collab/SKILL.md"
run_as --as copilot:work </dev/null >/dev/null
is "another Copilot account gets the global rules, the hooks and /collab" "$(cd "$H/.copilot-work" && cat copilot-instructions.md hooks/afc-rules.json skills/collab/SKILL.md | tr '\n' ' ')" "rule copilot {} skill "
rm -rf "$H/.copilot-work"; mkdir -p "$H/.copilot-work/hooks" "$H/.copilot-work/skills/collab"
echo mine > "$H/.copilot-work/hooks/mine.json"; echo mine > "$H/.copilot-work/skills/collab/SKILL.md"
run_as --as copilot:work </dev/null >/dev/null; run_as --as copilot:work </dev/null >/dev/null; run_as --as copilot:main </dev/null >/dev/null
is "its own hooks and skill stay, ACF's hook joins them, and main's folder is as it was" \
   "$(cd "$H/.copilot-work" && cat hooks/mine.json hooks/afc-rules.json skills/collab/SKILL.md | tr '\n' ' ')$(cd "$H/.copilot" && find . ! -type d | sort | tr '\n' ' ')$(find "$H/.copilot" -type l | wc -l)" \
   "mine {} mine ./copilot-instructions.md ./hooks/afc-rules.json ./skills/collab/SKILL.md 0"
rc_of() { run_as "$@" </dev/null 2>&1 | tr '\n' ' '; echo "rc=${PIPESTATUS[0]}"; }
before=$(cat "$H"/.config/agents/accounts*)
for x in "--sign-in" "--sign-in codex" "--sign-in codex:" "--sign-in nope:main" "--add-account" "--add-account nope work" "--add-account opencode work" "--add-account devin work"; do
  has "'$x' shows how it is used and starts nothing" "$(rc_of $x)" '^usage: agents --add-account [^=]*rc=2$'
done
for x in "--add-account claude" "--add-account claude work" "--sign-in claude:main" "--sign-in claude"; do
  has "'$x' says how Claude accounts are added" "$(rc_of $x)" '^Claude accounts: add a line .*/login rc=1$'
done
is "and no list changed" "$(cat "$H"/.config/agents/accounts*)" "$before"
rm -rf "$H/.copilot"
printf 'main ~/.codex\nacctb ~/.codex-b\n' > "$H/.config/agents/accounts-codex"
rm -rf "$H/g-extra" "$H/agy-extra" "$H/.agy-homes" "$H/.gemini-homes" "$H/.codex-work" "$H/.codex-second" "$H/.copilot-work" \
       "$H/.config/antigravity" "$H/.gemini/settings.json" "$H"/.config/agents/accounts-{agy,gemini,copilot}

echo "Devin (Cognition)"
# A Devin split runs devin's agent in its own process (--process-model in-process), not in the daemon
# devin shares by default: it ends with its pane, its hooks see this pane, and it stays in the budget.
stub devin <<'EOF'
#!/bin/bash
echo "devin $* | cwd=$PWD" >> "$HOME/started.log"
[[ "$*" == *--continue* && -e "$HOME/devin-no-sessions" ]] && { echo "no sessions"; exit 1; }
echo "STUB devin $*"; while :; do sleep 3600; done
EOF
: > "$H/started.log"
dv_lines() { local l; grep '^devin ' "$H/started.log" | while IFS= read -r l; do printf '%s\n' "${l% cwd=$P1}"; done; }
dvw=$(tm new-window -d -P -F '#{window_id}' -t agents: -c "$P1" "$A --pane devin 0")
until_true 10 test "$(grep -c '^devin ' "$H/started.log")" -ge 1 || true
is "a new Devin starts with its agent in its own process" "$(dv_lines)" "devin --process-model in-process |"
dv=$(tm display -p -t "$dvw" '#{pane_pid}')
is "and the fleet knows it as Devin" "$(sb "$A" --who "$dv" 2>&1)" "devin"
until_true 12 grep -qE $'^P\tdevin\tmain\t-\t' "$L" && ok "the saved layout has it, on its one account" || bad "the saved layout has it, on its one account" "$(grep devin "$L")"
: > "$H/started.log"
tm split-window -d -t "$dvw" -c "$P1" "$A --pane devin-bypass 0"
tm split-window -d -t "$dvw" -c "$P1" "$A --pane restore 0 devin main sess-7 - 0"
until_true 10 test "$(grep -c '^devin ' "$H/started.log")" -ge 2 || true
is "bypass approves every tool; a saved chat comes back by its id" "$(dv_lines | sort)" \
   "$(printf '%s\n' 'devin --process-model in-process --permission-mode dangerous |' 'devin --process-model in-process --resume sess-7 |' | sort)"
until_true 12 grep -qE $'^P\tdevin\tmain\tsess-7\t' "$L" && ok "and that chat is written down with the split" || bad "and that chat is written down with the split" "$(grep devin "$L")"
tm kill-window -t "$dvw"; : > "$H/started.log"; touch "$H/devin-no-sessions"
dvw=$(tm new-window -d -P -F '#{window_id}' -t agents: -c "$P1" "$A --pane restore 0 devin main last bypass 0")
until_true 10 test "$(grep -c '^devin ' "$H/started.log")" -ge 2 || true
is "the folder's last chat: --continue, and with none a new chat, in the saved mode" "$(dv_lines)" \
   "$(printf '%s\n' 'devin --process-model in-process --permission-mode dangerous --continue |' 'devin --process-model in-process --permission-mode dangerous |')"
tm kill-window -t "$dvw"; rm -f "$H/devin-no-sessions" "$H/.local/bin/devin"

echo "The check-up"
echo "sitrep on" >> "$H/.config/agents/settings"
mkdir -p "$H/.copilot"; rm -f "$H/.copilot/copilot-instructions.md"
doc=$(sb "$A" --doctor 2>&1)
has "agents --doctor reports on programs, hooks, services, fleet and lists" "$(tr '\n' ' ' <<< "$doc")" 'Programs.*Hooks.*Background services.*Fleet.*Lists'
has "and sees the watcher running" "$doc" 'ok +the watcher is running'
has "and knows the sitrep setting of afc-rules" "$doc" 'ok +settings: '
# Until 2026-11-30 nothing said that a tool had other global rules than the rest, or none: a rule added for one tool missed the others
has "and says which tools miss the global rules: other text, or no file" "$doc" 'note +the global rules in ~/\.claude/CLAUDE\.md do not reach every tool:.* ~/\.codex/AGENTS\.md \(differs\).* ~/\.copilot/copilot-instructions\.md \(none\)'
for f in .codex/AGENTS.md .gemini/GEMINI.md .copilot/copilot-instructions.md; do ln -sfn "$H/.claude/CLAUDE.md" "$H/$f"; done
if [[ -d "$H/.config/opencode" ]]; then ln -sfn "$H/.claude/CLAUDE.md" "$H/.config/opencode/AGENTS.md"; fi
doc=$(sb "$A" --doctor 2>&1)
has "one file with links to it: every tool has the same rules" "$doc" 'ok +the global rules are one text in all [4-5] tools here'
mkdir -p "$H/.gemini/config"; echo "old rules" > "$H/.gemini/config/GEMINI.md"
has "an old copy that only Antigravity reads is named" "$(sb "$A" --doctor 2>&1)" 'do not reach every tool: ~/\.gemini/config/GEMINI\.md \(differs\)$'
ln -sfn "$H/.claude/CLAUDE.md" "$H/.gemini/config/GEMINI.md"
has "and as a link it is fine" "$(sb "$A" --doctor 2>&1)" 'ok +the global rules are one text in all [4-5] tools here'
rm -f "$H/.gemini/config/GEMINI.md"
rm -rf "$H/.copilot" "$H/.codex/AGENTS.md" "$H/.gemini/GEMINI.md" "$H/.config/opencode/AGENTS.md"; rm -f "$H/.claude/CLAUDE.md"
doc=$(sb "$A" --doctor 2>&1)
is "no global rules anywhere: nothing is said about them" "$(grep -c 'global rules' <<< "$doc")" "0"

echo
echo "$n_pass passed, $n_fail failed."
(( n_fail == 0 ))
