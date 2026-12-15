#!/usr/bin/env bash
# test-isolation.sh: test suites must never reach the live fleet (#363).
#
# Starts a decoy "live" tmux server that looks like the fleet: socket name "agents", a Lead pane
# and a Sr. SWE pane, collab on. Each suite then runs with the environment of that SWE pane
# (TMUX, TMUX_PANE, TMUX_TMPDIR, XDG_RUNTIME_DIR). A tmux wrapper first in PATH logs every
# command aimed at the decoy server. Pass means: the suite passes, the wrapper logged nothing,
# the decoy collab store holds no message, and the Lead pane shows no ticket brief.
#   _tools/test-isolation.sh [suite.sh ...]     default: the suites that drive tickets and collab
set -uo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
REAL_TMUX="$(command -v tmux)" || { echo "tmux not found"; exit 1; }
# Short folder: a tmux socket path must stay under ~100 characters.
D=$(mktemp -d /tmp/afc-iso.XXXXXX)
trap '"$REAL_TMUX" -S "$DECOY" kill-server >/dev/null 2>&1; rm -rf "$D"' EXIT

pass=0; fail=0
ok()  { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; [[ -n "${2:-}" ]] && printf '        %s\n' "$2" | head -c 800; }

SUITES=("$@")
(( ${#SUITES[@]} )) || SUITES=(test-ticket.sh test-autohandoff.sh test-compat.sh test-turn.sh test-chat.sh)

UID_N=$(id -u)
mkdir -p "$D/tmux" "$D/run" "$D/bin"
DECOY="$D/tmux/tmux-$UID_N/agents"
LOG="$D/contacts.log"
: > "$LOG"

# The wrapper resolves the server a tmux call would reach, the way tmux does, and logs decoy hits.
cat > "$D/bin/tmux" <<EOF
#!/usr/bin/env bash
[[ "\$1" == "-V" ]] && exec "$REAL_TMUX" -V     # a version query reaches no server
tgt=""; i=1
while (( i <= \$# )); do
  a="\${!i}"
  case "\$a" in
    -S) j=\$((i + 1)); tgt="\${!j}"; break ;;
    -S*) tgt="\${a#-S}"; break ;;
    -L) j=\$((i + 1)); tgt="\${TMUX_TMPDIR:-/tmp}/tmux-$UID_N/\${!j}"; break ;;
    -L*) tgt="\${TMUX_TMPDIR:-/tmp}/tmux-$UID_N/\${a#-L}"; break ;;
    -f) i=\$((i + 1)) ;;
    -*) ;;
    *) break ;;
  esac
  i=\$((i + 1))
done
if [[ -z "\$tgt" ]]; then
  if [[ -n "\${TMUX:-}" ]]; then tgt="\${TMUX%%,*}"; else tgt="\${TMUX_TMPDIR:-/tmp}/tmux-$UID_N/default"; fi
fi
if [[ "\$tgt" == "$DECOY" || "\$tgt" == "$D/tmux/tmux-$UID_N/default" ]]; then
  printf '%s\n' "\$*" >> "$LOG"
fi
exec "$REAL_TMUX" "\$@"
EOF
chmod +x "$D/bin/tmux"

# Decoy fleet window: %0 Lead (@duck), %1 Sr. SWE (@mole), collab on.
dt() { TMUX_TMPDIR="$D/tmux" "$REAL_TMUX" -L agents -f /dev/null "$@"; }
dt new-session -d -s fleet -x 200 -y 50 '/bin/sleep 600' || { echo "cannot start decoy tmux"; exit 1; }
LEAD=$(dt display-message -p -t fleet '#{pane_id}')
SWE=$(dt split-window -d -P -F '#{pane_id}' -t fleet '/bin/sleep 600')
PID=$(dt display-message -p -t fleet '#{pid}')
dt set-option -p -t "$LEAD" @role lead; dt set-option -p -t "$LEAD" @agent duck
dt set-option -p -t "$SWE" @role swe; dt set-option -p -t "$SWE" @agent mole
dt set-option -w -t fleet @collab on
[[ -S "$DECOY" ]] || { echo "decoy socket missing: $DECOY"; exit 1; }

echo "1. Suites run from a fleet SWE pane never reach the live server or its collab store"
for s in "${SUITES[@]}"; do
  if [[ ! -f "$HERE/_tools/$s" ]]; then bad "$s exists"; continue; fi
  : > "$LOG"
  out=$(env -u AGENTS_SOCK -u AGENTS_COLLAB_DB -u AFC_TICKETS_NO_NOTIFY \
        TMUX="$DECOY,$PID,0" TMUX_PANE="$SWE" TMUX_TMPDIR="$D/tmux" XDG_RUNTIME_DIR="$D/run" \
        PATH="$D/bin:$PATH" timeout 600 bash "$HERE/_tools/$s" 2>&1); rc=$?
  if (( rc == 0 )); then ok "$s passes inside the decoy fleet"; else bad "$s passes inside the decoy fleet" "rc=$rc $(echo "$out" | tail -n 4 | tr '\n' ' ')"; fi
  n=$(grep -c . "$LOG")
  if (( n == 0 )); then ok "$s sends no tmux command to the live server"; else bad "$s sends no tmux command to the live server" "$n call(s): $(head -n 3 "$LOG" | tr '\n' ';')"; fi
done

db="$D/run/afc-collab/collab.db"
msgs=0
[[ -f "$db" ]] && msgs=$(python3 -I -c 'import sqlite3,sys; print(sqlite3.connect(sys.argv[1]).execute("select count(*) from messages").fetchone()[0])' "$db" 2>/dev/null || echo "?")
[[ "$msgs" == "0" ]] && ok "live collab store holds no message" || bad "live collab store holds no message" "$msgs message(s) in $db"
scr=$(dt capture-pane -p -t "$LEAD")
[[ "$scr" != *"[TICKET"* && "$scr" != *"collab"* ]] && ok "live Lead pane shows no ticket brief" || bad "live Lead pane shows no ticket brief" "$scr"

# Self-check: the wrapper does see a call that leaks, so a clean log above means something.
: > "$LOG"
env TMUX="$DECOY,$PID,0" TMUX_TMPDIR="$D/tmux" PATH="$D/bin:$PATH" tmux list-panes -t "$LEAD" >/dev/null 2>&1
env -u TMUX TMUX_TMPDIR="$D/tmux" PATH="$D/bin:$PATH" tmux -L agents list-panes -t "$LEAD" >/dev/null 2>&1
[[ $(grep -c . "$LOG") -eq 2 ]] && ok "wrapper logs calls via \$TMUX and via -L agents" || bad "wrapper self-check" "$(cat "$LOG")"

echo
echo "$pass passed, $fail failed"
(( fail == 0 ))
