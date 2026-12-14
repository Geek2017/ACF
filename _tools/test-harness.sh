#!/usr/bin/env bash
# test-harness.sh: unit and failure-path tests for _tools/test-all.sh (the unified verification gate).
# Runs inside an isolated temp git repo under /tmp; touches nothing in the real repository.
set -uo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d /tmp/acf-test-harness.XXXXXX)"
trap 'rm -rf "$T"' EXIT

pass=0; fail=0
ok()  { echo "  ok:   $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL: $1${2:+ ($2)}"; fail=$((fail + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1" "${3:-}"; fi; }

# Build a minimal isolated git repo containing _tools/test-all.sh and stub test suites
R="$T/repo"
mkdir -p "$R/_tools" "$R/lib/afc" "$R/tmux" "$R/bin"
cp "$HERE/_tools/test-all.sh" "$R/_tools/test-all.sh"
chmod +x "$R/_tools/test-all.sh"
for s in test-collab.sh test-tab-drag.sh test-compat.sh test-fleet.sh test-budget.sh test-harness.sh; do
  printf '#!/usr/bin/env bash\necho "1 passed, 0 failed"\n' > "$R/_tools/$s"
  chmod +x "$R/_tools/$s"
done
printf 'x = 1\n' > "$R/lib/afc/budget.py"
printf '# tmux\n' > "$R/tmux/tmux.conf"
printf '# docs\n' > "$R/README.md"

git -C "$R" init -q
git -C "$R" config user.email "test@example.com"
git -C "$R" config user.name "Test"
git -C "$R" add -A
git -C "$R" commit -q -m "init"

echo "1. CLI flags and deterministic file -> suite routing"
h_out=$(bash "$R/_tools/test-all.sh" --help 2>&1); h_rc=$?
u_out=$(bash "$R/_tools/test-all.sh" --nope 2>&1); u_rc=$?
check "--help exits 0 and unknown option exits 2" \
  '[[ $h_rc -eq 0 && "$h_out" == *"--staged"* && $u_rc -eq 2 ]]' "h=$h_rc u=$u_rc"

printf '# doc edit\n' >> "$R/README.md"
doc_list=$(bash "$R/_tools/test-all.sh" --changed --list)
check "docs-only change maps to 0 suites" '[[ -z "$doc_list" ]]' "$doc_list"
git -C "$R" checkout -q -- README.md

printf '# bind\n' >> "$R/tmux/tmux.conf"
tmux_list=$(bash "$R/_tools/test-all.sh" --changed --list)
check "tmux.conf change maps to collab, tab-drag, compat, and fleet suites" \
  '[[ "$tmux_list" == *"test-collab.sh"* && "$tmux_list" == *"test-tab-drag.sh"* && "$tmux_list" == *"test-compat.sh"* && "$tmux_list" == *"test-fleet.sh"* ]]' \
  "$tmux_list"
git -C "$R" checkout -q -- tmux/tmux.conf

echo "2. Pre-commit hook installation and clean commit pass"
inst_out=$(bash "$R/_tools/test-all.sh" --install-hook 2>&1); inst_rc=$?
check "--install-hook creates executable .git/hooks/pre-commit" \
  '[[ $inst_rc -eq 0 && -x "$R/.git/hooks/pre-commit" ]]' "$inst_out"

printf 'y = 2\n' >> "$R/lib/afc/budget.py"
git -C "$R" add lib/afc/budget.py
ok_commit=$(git -C "$R" commit -m "valid python edit" 2>&1); ok_rc=$?
check "clean staged python edit passes pre-commit gate (hygiene + mapped suite)" \
  '[[ $ok_rc -eq 0 && "$ok_commit" == *"_tools/test-budget.sh"* ]]' "$ok_commit"

echo "3. Failure paths (broken syntax, secrets, blocked paths, failing suite)"
printf 'def broken(:\n' >> "$R/lib/afc/budget.py"
git -C "$R" add lib/afc/budget.py
py_fail=$(git -C "$R" commit -m "bad py" 2>&1); py_rc=$?
check "broken Python syntax blocks commit" \
  '[[ $py_rc -ne 0 && "$py_fail" == *"python syntax failed"* ]]' "rc=$py_rc $py_fail"
git -C "$R" reset -q HEAD lib/afc/budget.py && git -C "$R" checkout -q -- lib/afc/budget.py

# Each staged shell script gets its own bash -n, so a broken file in any position fails the gate.
# Names hold spaces; git lists them a, b, c, so case k puts the broken file at position k.
mkdir -p "$R/sh"
sh_names=("a one.sh" "b two.sh" "c three.sh")
sh_stage() {  # $1 = index of the broken file (0-2), or -1 for all valid
  local i
  for i in 0 1 2; do
    if (( i == $1 )); then printf 'if then\n' > "$R/sh/${sh_names[$i]}"
    else printf '#!/usr/bin/env bash\necho ok\n' > "$R/sh/${sh_names[$i]}"; fi
  done
  git -C "$R" add sh
}
sh_reset() { git -C "$R" rm -rq --cached sh >/dev/null 2>&1; rm -rf "$R/sh"; mkdir -p "$R/sh"; }
sh_stage -1
sh_ok=$(bash "$R/_tools/test-all.sh" --staged --fast 2>&1); sh_ok_rc=$?
check "three valid shell scripts pass bash -n" \
  '[[ $sh_ok_rc -eq 0 && "$sh_ok" == *"bash -n passed (3 file(s))"* ]]' "rc=$sh_ok_rc $sh_ok"
sh_reset
for k in 0 1 2; do
  sh_stage "$k"
  sh_out=$(bash "$R/_tools/test-all.sh" --staged --fast 2>&1); sh_rc=$?
  check "broken shell script at position $((k + 1)) of 3 fails the gate and is named" \
    '[[ $sh_rc -ne 0 && "$sh_out" == *"bash -n failed in 1 of 3 file(s): sh/${sh_names[$k]}"* ]]' "rc=$sh_rc $sh_out"
  sh_reset
done
rm -rf "$R/sh"

printf 'KEY = "ghp_1234567890abcdefghij123456"\n' >> "$R/lib/afc/budget.py"
git -C "$R" add lib/afc/budget.py
sec_fail=$(git -C "$R" commit -m "leaked token" 2>&1); sec_rc=$?
check "staged secret blocks commit" \
  '[[ $sec_rc -ne 0 && "$sec_fail" == *"possible secret detected"* ]]' "rc=$sec_rc $sec_fail"
git -C "$R" reset -q HEAD lib/afc/budget.py && git -C "$R" checkout -q -- lib/afc/budget.py

mkdir -p "$R/desktop/src-tauri/target/debug"
printf 'junk\n' > "$R/desktop/src-tauri/target/debug/bin.o"
git -C "$R" add -f desktop/src-tauri/target/debug/bin.o
blk_fail=$(git -C "$R" commit -m "build junk" 2>&1); blk_rc=$?
check "blocked build artifact path blocks commit" \
  '[[ $blk_rc -ne 0 && "$blk_fail" == *"blocked path(s)"* ]]' "rc=$blk_rc $blk_fail"
git -C "$R" reset -q HEAD desktop/src-tauri/target/debug/bin.o && rm -rf "$R/desktop"

printf '#!/usr/bin/env bash\necho "0 passed, 1 failed"\nexit 1\n' > "$R/_tools/test-budget.sh"
printf 'z = 3\n' >> "$R/lib/afc/budget.py"
git -C "$R" add lib/afc/budget.py
suite_fail=$(git -C "$R" commit -m "failing test" 2>&1); suite_rc=$?
check "failing mapped test suite blocks commit" \
  '[[ $suite_rc -ne 0 && "$suite_fail" == *"FAIL: _tools/test-budget.sh"* ]]' "rc=$suite_rc $suite_fail"

echo
echo "$pass passed, $fail failed"
(( fail == 0 ))
