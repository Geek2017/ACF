#!/usr/bin/env bash
# test-council-add.sh: add several models to a council in a row (Copilot, OpenCode), without waiting for
# each one's check. A tmux server of its own and stand-in LLMs: no real model is asked.
#
#   bash _tools/test-council-add.sh [council program]      (default: bin/afc-council)
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
COUNCIL="${1:-$HERE/bin/afc-council}"
TB="$HOME/.local/bin/tmux"; [[ -x "$TB" ]] || TB=$(command -v tmux) || { echo "tmux is needed" >&2; exit 2; }
T=$(mktemp -d "${TMPDIR:-/tmp}/acf-council-add.XXXXXX"); SOCK="acf-council-add-$$"
tm() { env -u TMUX -u TMUX_PANE "$TB" -L "$SOCK" "$@"; }
trap 'tm kill-server 2>/dev/null; rm -rf "$T"' EXIT
pass=0; fail=0
check() { if eval "$2"; then echo "  ok:   $1"; pass=$((pass + 1)); else echo "  FAIL: $1 (${3:-})"; fail=$((fail + 1)); fi; }

mkdir -p "$T/proj" "$T/home" "$T/cache" "$T/run"
cat > "$T/agents" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  --accounts) printf '* claude  a1 me@example.com %s/home\n* copilot a2 me@example.com %s/home\n* opencode a3 me@example.com %s/home\n' "$T" "$T" "$T"; exit 0 ;;
  --room) exit 0 ;;
esac
echo "$(date +%s.%N) $*" | tr '\n' ' ' | cut -c1-200 >> "$T/asked"
sleep "$(cat "$T/delay")"
[[ "$*" == *bad-model* ]] && { echo "Error: 429 quota exceeded" >&2; exit 1; }
echo OK
STUB
chmod +x "$T/agents"; echo 4 > "$T/delay"

start() {   # a new council on an empty table but Claude
  tm kill-server 2>/dev/null; rm -rf "$T/proj/logs" "$T/council.json" "$T/asked"; mkdir -p "$T/proj/logs/council"
  echo '{"seats": {"copilot": false, "opencode": false}}' > "$T/proj/logs/council/settings.json"
  tm -f /dev/null new-session -d -x 180 -y 46 -c "$T/proj" \
    "env T='$T' XDG_CACHE_HOME='$T/cache' XDG_RUNTIME_DIR='$T/run' AFC_COUNCIL_NO_REFRESH=1 AFC_COUNCIL_AGENTS='$T/agents' AFC_COUNCIL_CONF='$T/council.json' AFC_COUNCIL_GENERAL='$T/general' python3 '$COUNCIL' 2> '$T/err'; echo ENDED; sleep 60"
  P=$(tm list-panes -F '#{pane_id}' | head -1)
  local i; for i in $(seq 1 60); do tm capture-pane -p -t "$P" | grep -qE '^(you)?> ?' && break; sleep 0.25; done; sleep 1
}
# what a click in + add, Another … seat does (send_cmd)
pick() { tm send-keys -t "$P" End \; send-keys -t "$P" -l "#!#C#/agent more $1#!#C#" \; send-keys -t "$P" Enter; sleep 0.4; }
screen() { tm capture-pane -p -S - -t "$P"; }
models() {   # every copilot / opencode model at the table, from what the council keeps
  python3 -I - "$T" <<'PY'
import json, os, sys
t, got = sys.argv[1], set()
seats = {}
for f in (os.path.join(t, "proj/logs/council/settings.json"), os.path.join(t, "council.json")):
    try:
        d = json.load(open(f))
    except (OSError, ValueError):
        continue
    seats.update(d.get("seats") or {})
    for tool, v in (d.get("llm") or {}).items():
        if tool in ("copilot", "opencode") and v.get("model") and seats.get(tool):
            got.add(v["model"])
    got |= {a["model"] for a in d.get("agents") or [] if a.get("tool") in ("copilot", "opencode") and a.get("model")}
print(" ".join(sorted(got)))
PY
}
wait_models() { local i; for i in $(seq 1 "${2:-120}"); do [[ "$(models)" == "$1" ]] && return 0; sleep 0.25; done; return 1; }

echo "1. Four models picked one after the other, two of Copilot and two of OpenCode"
start; t0=$SECONDS
pick copilot:grok-4.7; pick copilot:kimi-k3; pick opencode:cf/gpt-oss-120b; pick opencode:opencode/big-pickle
tm send-keys -t "$P" -l 'half a thought'; sleep 0.5
check "what you type meanwhile shows in the box" '[[ "$(screen)" == *"half a thought"* ]]' "$(screen | tail -5)"
seen=$(tm capture-pane -p -t "$P")      # what shows now, without the scrollback
check "no #!#C# text in the box while they are checked" '[[ "$seen" != *"#!#C#"* ]]' "$(grep -F "#!#C#" <<< "$seen" | head -2)"
check "... which answers at once: the four checks are counted" '[[ "$seen" == *"4 checks in all"* ]]' "$(tail -4 <<< "$seen")"
wait_models "cf/gpt-oss-120b grok-4.7 kimi-k3 opencode/big-pickle"
took=$((SECONDS - t0))
check "they are checked side by side (4 x 4 s one by one; 3 at a time here)" '(( took < 15 ))' "took $took s"
check "all four join" '[[ "$(models)" == "cf/gpt-oss-120b grok-4.7 kimi-k3 opencode/big-pickle" ]]' "got: $(models)"
sleep 1.5
check "each was asked once" '[[ $(grep -c . "$T/asked") == 4 ]]' "$(cat "$T/asked")"
check "what you were typing is still there" '[[ "$(screen)" == *"half a thought"* ]]' "$(screen | tail -5)"

echo "2. Ctrl+C, a model that fails, the same model twice"
start
pick copilot:grok-4.7; pick copilot:kimi-k3; pick opencode:cf/gpt-oss-120b; pick opencode:opencode/big-pickle
tm send-keys -t "$P" C-c; sleep 7
check "Ctrl+C cancels the checks, and nobody joins" '[[ -z "$(models)" && "$(screen)" == *"check cancelled"* ]]' "got: $(models)"
check "... and the council is still open" '[[ "$(screen)" != *ENDED* ]]' "$(cat "$T/err")"
echo 1 > "$T/delay"; pick copilot:grok-4.7
wait_models "grok-4.7" 40
check "... and a model can be added after it" '[[ "$(models)" == "grok-4.7" ]]' "got: $(models)"
pick opencode:bad-model; sleep 4
check "a model that fails its check is not added, and the chat says why" '[[ "$(models)" == "grok-4.7" && "$(screen)" == *"was not added: its plan or rate limit is spent"* ]]' "got: $(models); $(screen | tail -4)"
: > "$T/asked"; echo 3 > "$T/delay"; pick copilot:kimi-k3; pick copilot:kimi-k3; sleep 6
check "the same model picked twice is asked once and joins once" '[[ "$(models)" == "grok-4.7 kimi-k3" && $(grep -c . "$T/asked") == 1 ]]' "got: $(models), asked $(grep -c . "$T/asked")"
echo 4 > "$T/delay"; pick copilot:mai-code-2; tm send-keys -t "$P" "/quit" Enter; sleep 6
check "closing the council during a check types nothing into the terminal after it" '[[ "$(screen)" == *ENDED* && "$(screen | sed -n "/ENDED/,\$p")" != *"agent more"* ]]' "$(screen | tail -4)"

echo
echo "$pass passed, $fail failed"
(( fail == 0 ))
