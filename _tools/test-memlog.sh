#!/usr/bin/env bash
# test-memlog.sh: tests for bin/afc-memlog, the memory logger that records which slice hit its
# MemoryHigh brake (throttle) and which app was largest in it, so a freeze can be traced afterwards.
# Touches nothing of yours: a fake cgroup tree and a fake /proc in a temp folder. One read-only
# sample of the real machine at the end checks it runs here too.
#
#   bash _tools/test-memlog.sh               test bin/afc-memlog and its unit in this folder
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
ML="$HERE/bin/afc-memlog"; UNIT="$HERE/config/systemd/user/afc-memlog.service"
[[ $# -eq 0 ]] || { sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
pass=0; fail=0
T_=$(mktemp -d /tmp/acf-memlog-test.XXXXXX)
trap 'rm -rf "$T_"' EXIT
ok()  { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  FAIL  %s\n        %s\n' "$1" "$2"; }
has() { if [[ "$2" == *"$3"* ]]; then ok "$1"; else bad "$1" "missing: $3   in: $2"; fi; }
hasnt() { if [[ "$2" != *"$3"* ]]; then ok "$1"; else bad "$1" "unexpected: $3   in: $2"; fi; }

G=1073741824
CG="$T_/cg"; PR="$T_/proc"
mkdir -p "$PR/pressure"
put() { mkdir -p "$(dirname "$1")"; printf '%s\n' "$2" > "$1"; }
pressure() {  # file some-avg10
  printf 'some avg10=%s avg60=0.00 avg300=0.00 total=1\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=1\n' "$2" > "$1"
}
slice() {  # name current-bytes high(bytes|max) high-events
  local d="$CG/$1.slice"
  put "$d/memory.current" "$2"; put "$d/memory.high" "$3"
  printf 'low 0\nhigh %s\nmax 0\noom 0\noom_kill 0\n' "$4" > "$d/memory.events"
  pressure "$d/memory.pressure" 0.00
}
child() { put "$CG/$1.slice/$2/memory.current" "$3"; }

slice app $((5 * G)) 8053063680 0
child app 'snap.brave.brave-aa5467eb-f96c-46f6-be52-927615903750.scope' $((3 * G))
child app 'app-steam-5cde1568f8e04c5c9d38ba07b85191db.scope' $((1 * G))
child app 'app-ynb\x2dwidget.slice' $((G / 2))
slice agents $((2 * G)) 12884901888 7
child agents 'run-rdf9328d58599489d9c43aa1ebc16e02f.scope' $((2 * G))
slice session $((G / 2)) max 0
printf 'MemTotal: 24000000 kB\nMemAvailable: 16777216 kB\nSwapTotal: 6291456 kB\nSwapFree: 5242880 kB\n' > "$PR/meminfo"
pressure "$PR/pressure/memory" 0.00; pressure "$PR/pressure/io" 0.00; pressure "$PR/pressure/cpu" 4.27

export AFC_MEMLOG_CG="$CG" AFC_MEMLOG_PROC="$PR" AFC_MEMLOG_SLICES="app agents session acchat"
echo "afc-memlog: normal sample"
out=$("$ML" once); rc=$?
[[ $rc -eq 0 ]] && ok "once exits 0" || bad "once exits 0" "rc=$rc"
has "machine figures" "$out" "mem=0% io=0% cpu=4% avail=16.0G swap=1.0G"
has "app slice: use/brake, throttle, stall, largest app" "$out" "app 5.0/7.5G throttle=0(+0) stall=0% top=snap.brave.brave:3.0G"
has "agents slice: run-r… scope named 'run'" "$out" "agents 2.0/12.0G throttle=7(+0) stall=0% top=run:2.0G"
has "no brake shows as max; no child shows as -" "$out" "session 0.5/max throttle=0(+0) stall=0% top=-"
hasnt "a missing slice is left out" "$out" "acchat"
hasnt "calm sample is not HOT" "$out" "HOT"

echo "afc-memlog: names"
put "$CG/app.slice/app-steam-5cde1568f8e04c5c9d38ba07b85191db.scope/memory.current" $((4 * G))
out=$("$ML" once)
has "instance id dropped from a scope name" "$out" "top=app-steam:4.0G"
put "$CG/app.slice/app-steam-5cde1568f8e04c5c9d38ba07b85191db.scope/memory.current" $((1 * G))
put "$CG/app.slice/app-ynb\\x2dwidget.slice/memory.current" $((6 * G))
out=$("$ML" once)
has "\\x2d unescaped, word segment kept" "$out" "top=app-ynb-widget:6.0G"
put "$CG/app.slice/app-ynb\\x2dwidget.slice/memory.current" $((G / 2))
child app 'app-cafe.scope' $((5 * G))
out=$("$ML" once)
has "hex-letter word segment kept (not stripped as id)" "$out" "top=app-cafe:5.0G"
rm -rf "$CG/app.slice/app-cafe.scope"
child app 'app-claude-1111.scope' $((2 * G))
child app 'app-claude-2222.scope' $((2 * G))
out=$("$ML" once)
has "split scopes of same app are summed for top=" "$out" "top=app-claude:4.0G"
rm -rf "$CG/app.slice/app-claude-1111.scope" "$CG/app.slice/app-claude-2222.scope"

echo "afc-memlog: HOT"
pressure "$PR/pressure/memory" 34.12
out=$("$ML" once)
has "memory stall >= 10% is HOT" "$out" "HOT mem=34%"
pressure "$PR/pressure/memory" 9.99
out=$("$ML" once)
hasnt "memory stall 9% is not HOT (boundary)" "$out" "HOT"
pressure "$PR/pressure/io" 10.00
out=$("$ML" once)
has "disk stall at exactly 10% is HOT (boundary)" "$out" "HOT mem=9% io=10%"
pressure "$PR/pressure/io" 0.00
pressure "$CG/app.slice/memory.pressure" 12.50
out=$("$ML" once)
has "slice memory stall >= 10% is HOT" "$out" "HOT mem=9% io=0%"
pressure "$CG/app.slice/memory.pressure" 0.00

echo "afc-memlog: run, throttle count between samples"
log="$T_/run.log"
AFC_MEMLOG_COUNT=2 AFC_MEMLOG_SLOW=3 AFC_MEMLOG_FAST=1 timeout 20 "$ML" run > "$log" 2>&1 &
rp=$!
for _ in $(seq 1 50); do [[ -s "$log" ]] && break; sleep 0.1; done
slice app $((7 * G + G / 2 + G / 10)) 8053063680 5
wait "$rp"; rc=$?
[[ $rc -eq 0 ]] && ok "run stops after AFC_MEMLOG_COUNT samples" || bad "run stops after AFC_MEMLOG_COUNT samples" "rc=$rc $(cat "$log")"
l1=$(sed -n 1p "$log"); l2=$(sed -n 2p "$log")
has "first sample: journal info priority, baseline +0" "$l1" "<6>mem="
has "second sample: throttled since the last one -> warning priority" "$l2" "<4>HOT "
has "second sample: throttle count and delta" "$l2" "app 7.6/7.5G throttle=5(+5)"
has "second sample: agents unchanged" "$l2" "agents 2.0/12.0G throttle=7(+0)"

echo "afc-memlog: missing inputs and bad settings"
mv "$PR/pressure" "$PR/pressure.off"
out=$("$ML" once); rc=$?
[[ $rc -eq 0 ]] && ok "no PSI (kernel without pressure) still samples" || bad "no PSI still samples" "rc=$rc"
has "no PSI shows n/a" "$out" "mem=n/a io=n/a cpu=n/a"
mv "$PR/pressure.off" "$PR/pressure"
put "$CG/agents.slice/memory.current" "garbage"
out=$("$ML" once)
hasnt "unreadable slice figure: slice left out, no crash" "$out" "agents "
put "$CG/agents.slice/memory.current" $((2 * G))
out=$(AFC_MEMLOG_SLICES="nope" "$ML" once 2>&1); rc=$?
[[ $rc -eq 1 ]] && ok "no slice at all: exit 1" || bad "no slice at all: exit 1" "rc=$rc"
has "no slice at all: says why" "$out" "no slice found"
out=$(AFC_MEMLOG_CG="$T_/none" "$ML" run 2>&1); rc=$?
[[ $rc -eq 1 ]] && ok "run without a cgroup folder: exit 1" || bad "run without a cgroup folder: exit 1" "rc=$rc $out"
for bad_env in "AFC_MEMLOG_SLOW=0" "AFC_MEMLOG_SLOW=abc" "AFC_MEMLOG_FAST=31" "AFC_MEMLOG_HOT=0" "AFC_MEMLOG_COUNT=-1"; do
  env "$bad_env" "$ML" once >/dev/null 2>&1; rc=$?
  [[ $rc -eq 2 ]] && ok "rejects $bad_env" || bad "rejects $bad_env" "rc=$rc"
done
out=$(AFC_MEMLOG_SLOW=08 AFC_MEMLOG_FAST=04 "$ML" once 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok "leading-zero decimal settings (08/04) accepted without octal error" || bad "leading-zero settings" "rc=$rc $out"
log_oom="$T_/oom.log"
AFC_MEMLOG_COUNT=2 AFC_MEMLOG_SLOW=3 AFC_MEMLOG_FAST=1 timeout 20 "$ML" run > "$log_oom" 2>&1 &
rp=$!
for _ in $(seq 1 50); do [[ -s "$log_oom" ]] && break; sleep 0.1; done
printf 'low 0\nhigh 5\nmax 1\noom 1\noom_kill 1\n' > "$CG/app.slice/memory.events"
wait "$rp"; rc=$?
l2=$(sed -n 2p "$log_oom")
[[ $rc -eq 0 ]] && has "oom_kill delta marks sample HOT" "$l2" "<4>HOT " || bad "oom_kill delta marks sample HOT" "rc=$rc $l2"
"$ML" >/dev/null 2>&1; rc=$?; [[ $rc -eq 2 ]] && ok "no argument: usage, exit 2" || bad "no argument: exit 2" "rc=$rc"
"$ML" bogus >/dev/null 2>&1; rc=$?; [[ $rc -eq 2 ]] && ok "unknown argument: exit 2" || bad "unknown argument: exit 2" "rc=$rc"

echo "afc-memlog: static"
code=$(grep -v '^[[:space:]]*#' "$ML" | sed 's/[[:space:]]#.*$//')   # code only: comments may say "sleep"
if grep -qE '\$\([^(]|`|(^|[^_])sleep ' <<<"$code"; then bad "loop forks nothing" "found \$( , backtick or sleep"; else ok "no command substitution or sleep (forks nothing)"; fi
grep -q '^Slice=session.slice' "$UNIT" && ok "unit runs outside the capped app.slice" || bad "unit slice" "Slice=session.slice missing"
grep -q '^MemoryMax=' "$UNIT" && ok "unit has its own memory cap" || bad "unit cap" "MemoryMax missing"
grep -q 'GUARD=.*afc-memlog' "$HERE/_tools/install.sh" && ok "install.sh copies afc-memlog via GUARD" || bad "install.sh GUARD" "afc-memlog missing from GUARD"
grep -q 'afc-memlog\.service' "$HERE/_tools/collect.sh" && ok "collect.sh tracks afc-memlog.service" || bad "collect.sh" "afc-memlog.service missing"

echo "afc-memlog: this machine (read-only)"
CGR="/sys/fs/cgroup/user.slice/user-$UID.slice/user@$UID.service"
if [[ -d "$CGR/app.slice" ]]; then
  out=$(env -u AFC_MEMLOG_CG -u AFC_MEMLOG_PROC -u AFC_MEMLOG_SLICES "$ML" once); rc=$?
  [[ $rc -eq 0 ]] && ok "real sample exits 0" || bad "real sample exits 0" "rc=$rc"
  has "real sample shows app.slice" "$out" " | app "
else
  echo "  skip  no app.slice here (Mac, WSL without systemd)"
fi

echo
echo "afc-memlog: $pass passed, $fail failed"
(( fail == 0 ))
