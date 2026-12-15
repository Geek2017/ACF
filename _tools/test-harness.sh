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

echo "4. --staged checks the index snapshot, not the working copy"
# The gate's temp folders go here, so the test can see that each run removes its snapshot.
GT="$T/gate-tmp"; mkdir -p "$GT"
gate_staged() { TMPDIR="$GT" bash "$R/_tools/test-all.sh" --staged "$@" 2>&1; }
idx_reset() {  # $1 = path: drop it from the index and the disk, back to HEAD if HEAD has it
  git -C "$R" reset -q HEAD -- "$1" >/dev/null 2>&1
  if git -C "$R" cat-file -e "HEAD:$1" 2>/dev/null; then git -C "$R" checkout -q -- "$1"; else rm -f "$R/$1"; fi
}

# Python: a broken index is caught even when the working copy is fixed, and the reverse passes
printf 'def broken(:\n' >> "$R/lib/afc/budget.py"
git -C "$R" add lib/afc/budget.py
printf 'x = 1\n' > "$R/lib/afc/budget.py"
out=$(gate_staged --fast); rc=$?
check "staged broken Python fails though the working copy is fixed" \
  '[[ $rc -ne 0 && "$out" == *"python syntax failed"* ]]' "rc=$rc $out"
check "the unstaged fix is kept" '[[ "$(cat "$R/lib/afc/budget.py")" == "x = 1" ]] && ! git -C "$R" diff --quiet -- lib/afc/budget.py'
idx_reset lib/afc/budget.py
printf 'y = 2\n' >> "$R/lib/afc/budget.py"
git -C "$R" add lib/afc/budget.py
printf 'def broken(:\n' >> "$R/lib/afc/budget.py"
out=$(gate_staged --fast); rc=$?
check "staged good Python passes though the working copy is broken" \
  '[[ $rc -eq 0 && "$out" == *"python syntax passed"* ]]' "rc=$rc $out"
check "the unstaged break is kept" '[[ "$(tail -n 1 "$R/lib/afc/budget.py")" == "def broken(:" ]]'
idx_reset lib/afc/budget.py

# Shell, in a path with spaces: both directions
mkdir -p "$R/my dir"
sp="my dir/run me.sh"
printf '#!/usr/bin/env bash\nif then\n' > "$R/$sp"
git -C "$R" add -- "$sp"
printf '#!/usr/bin/env bash\necho ok\n' > "$R/$sp"
out=$(gate_staged --fast); rc=$?
check "staged broken shell in a path with spaces fails though the working copy is fixed" \
  '[[ $rc -ne 0 && "$out" == *"bash -n failed in 1 of 1 file(s): $sp"* ]]' "rc=$rc $out"
git -C "$R" add -- "$sp"
printf '#!/usr/bin/env bash\nif then\n' > "$R/$sp"
out=$(gate_staged --fast); rc=$?
check "staged good shell in a path with spaces passes though the working copy is broken" \
  '[[ $rc -eq 0 && "$out" == *"bash -n passed (1 file(s))"* ]]' "rc=$rc $out"
idx_reset "$sp"; rm -rf "$R/my dir"

# Size: the staged blob is measured, not the working file
head -c $((6 * 1024 * 1024)) /dev/zero > "$R/big file.bin"
git -C "$R" add -- "big file.bin"
printf 'small\n' > "$R/big file.bin"
out=$(gate_staged --fast); rc=$?
check "staged 6 MB file fails though the working copy is small" \
  '[[ $rc -ne 0 && "$out" == *"oversized file(s) in changeset"* ]]' "rc=$rc $out"
idx_reset "big file.bin"

# Mapped suite: the staged copy of the suite runs, not the working copy
printf '#!/usr/bin/env bash\necho "0 passed, 1 failed"\nexit 1\n' > "$R/_tools/test-budget.sh"
git -C "$R" add _tools/test-budget.sh
printf '#!/usr/bin/env bash\necho "1 passed, 0 failed"\n' > "$R/_tools/test-budget.sh"
out=$(gate_staged); rc=$?
check "staged failing suite fails though the working copy passes" \
  '[[ $rc -ne 0 && "$out" == *"FAIL: _tools/test-budget.sh"* ]]' "rc=$rc $out"
printf '#!/usr/bin/env bash\n# staged copy\necho "1 passed, 0 failed"\n' > "$R/_tools/test-budget.sh"
git -C "$R" add _tools/test-budget.sh
printf '#!/usr/bin/env bash\necho "0 passed, 1 failed"\nexit 1\n' > "$R/_tools/test-budget.sh"
out=$(gate_staged); rc=$?
check "staged passing suite passes though the working copy fails" \
  '[[ $rc -eq 0 && "$out" == *"ok:   _tools/test-budget.sh"* ]]' "rc=$rc $out"
idx_reset _tools/test-budget.sh

check "every gate run removed its index snapshot" '[[ -z "$(ls -A "$GT")" ]]' "$(ls -A "$GT")"
check "the harness repo is back to clean" '[[ -z "$(git -C "$R" status --porcelain)" ]]' "$(git -C "$R" status --porcelain)"

echo "5. Failure paths, continued (secrets, blocked paths, failing suite)"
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
git -C "$R" add lib/afc/budget.py _tools/test-budget.sh     # --staged runs the staged copy of the suite
suite_fail=$(git -C "$R" commit -m "failing test" 2>&1); suite_rc=$?
check "failing mapped test suite blocks commit" \
  '[[ $suite_rc -ne 0 && "$suite_fail" == *"FAIL: _tools/test-budget.sh"* ]]' "rc=$suite_rc $suite_fail"

echo "6. --head checks the HEAD commit and leaves the index and working tree alone"
git -C "$R" reset -q --hard HEAD
nc() { git -C "$R" -c core.hooksPath=/dev/null commit -q "$@"; }     # commit without the gate hook
head_gate() { TMPDIR="$GT" bash "$R/_tools/test-all.sh" --head "$@" 2>&1; }

# Normal commit: its files map to suites; a dirty index and working copy are neither read nor changed
printf 'w = 4\n' >> "$R/lib/afc/budget.py"
git -C "$R" add lib/afc/budget.py && nc -m "normal commit"
printf '# staged only\n' >> "$R/README.md" && git -C "$R" add README.md
printf 'def broken(:\n' >> "$R/lib/afc/budget.py"
before=$(git -C "$R" diff; git -C "$R" diff --cached; git -C "$R" status --porcelain)
hl=$(head_gate --list)
check "normal commit maps its file to the suite" '[[ "$hl" == "_tools/test-budget.sh" ]]' "$hl"
out=$(head_gate); rc=$?
check "normal commit passes from HEAD though the working copy is broken" \
  '[[ $rc -eq 0 && "$out" == *"head: 1 file(s), 1 suite(s)"* && "$out" == *"ok:   _tools/test-budget.sh"* ]]' "rc=$rc $out"
after=$(git -C "$R" diff; git -C "$R" diff --cached; git -C "$R" status --porcelain)
check "--head leaves the index and working tree unchanged" '[[ "$before" == "$after" ]]'
git -C "$R" reset -q --hard HEAD

# A broken file in HEAD fails though the working copy is fixed
printf 'def broken(:\n' >> "$R/lib/afc/budget.py"
git -C "$R" add lib/afc/budget.py && nc -m "broken python"
printf 'x = 1\n' > "$R/lib/afc/budget.py"
out=$(head_gate --fast); rc=$?
check "broken Python in HEAD fails though the working copy is fixed" \
  '[[ $rc -ne 0 && "$out" == *"python syntax failed"* ]]' "rc=$rc $out"
git -C "$R" add lib/afc/budget.py && nc -m "fix python"

# Path with spaces
mkdir -p "$R/sp dir"
printf '#!/usr/bin/env bash\nif then\n' > "$R/sp dir/x y.sh"
git -C "$R" add -- "sp dir/x y.sh" && nc -m "broken shell with spaces"
out=$(head_gate --fast); rc=$?
check "broken shell in a path with spaces in HEAD fails and is named" \
  '[[ $rc -ne 0 && "$out" == *"bash -n failed in 1 of 1 file(s): sp dir/x y.sh"* ]]' "rc=$rc $out"

# Deleted file: no hygiene error, its suite still runs
git -C "$R" rm -rq -- "sp dir" lib/afc/budget.py && nc -m "delete files"
hl=$(head_gate --list)
out=$(head_gate); rc=$?
check "deleted file still maps to its suite and passes" \
  '[[ "$hl" == "_tools/test-budget.sh" && $rc -eq 0 && "$out" == *"head: 0 file(s), 1 suite(s)"* ]]' "rc=$rc list=$hl $out"
git -C "$R" checkout -q HEAD~1 -- lib/afc/budget.py && nc -m "restore budget"

# Merge commit: the files the merge brings in (diff against the first parent)
git -C "$R" checkout -q -b side
printf '# side bind\n' >> "$R/tmux/tmux.conf"
git -C "$R" add tmux/tmux.conf && nc -m "side change"
git -C "$R" checkout -q -
printf '# main doc\n' >> "$R/README.md"
git -C "$R" add README.md && nc -m "main change"
git -C "$R" -c core.hooksPath=/dev/null merge -q --no-ff -m "merge side" side
hl=$(head_gate --list)
check "merge commit maps the merged-in tmux.conf to its suites" \
  '[[ "$(git -C "$R" rev-list --parents -n 1 HEAD | wc -w)" -eq 3 && "$hl" == *"test-collab.sh"* && "$hl" == *"test-fleet.sh"* ]]' "$hl"

# Root commit, in a fresh repo
R2="$T/root-repo"
mkdir -p "$R2/_tools" "$R2/lib/afc"
cp "$HERE/_tools/test-all.sh" "$R2/_tools/test-all.sh"
printf '#!/usr/bin/env bash\necho "1 passed, 0 failed"\n' > "$R2/_tools/test-budget.sh"
printf 'x = 1\n' > "$R2/lib/afc/budget.py"
git -C "$R2" init -q && git -C "$R2" add -A
git -C "$R2" -c user.email=t@e.com -c user.name=T commit -q -m root
out=$(TMPDIR="$GT" bash "$R2/_tools/test-all.sh" --head 2>&1); rc=$?
check "root commit checks every file and runs its suites" \
  '[[ $rc -eq 0 && "$out" == *"head: 3 file(s), 1 suite(s)"* && "$out" == *"ok:   _tools/test-budget.sh"* ]]' "rc=$rc $out"
mkdir -p "$T/empty-repo/_tools" && git -C "$T/empty-repo" init -q && cp "$HERE/_tools/test-all.sh" "$T/empty-repo/_tools/"
out=$(bash "$T/empty-repo/_tools/test-all.sh" --head 2>&1); rc=$?
check "--head with no commit exits 2 with a reason" '[[ $rc -eq 2 && "$out" == *"needs a commit"* ]]' "rc=$rc $out"
check "every --head run removed its export" '[[ -z "$(ls -A "$GT")" ]]' "$(ls -A "$GT")"

echo "7. The live-fleet leak guard (test-isolation.sh) runs in the gate with its own time limit"
git -C "$R" reset -q --hard HEAD
for s in test-isolation.sh test-ticket.sh test-chat.sh; do
  printf '#!/usr/bin/env bash\necho "1 passed, 0 failed"\n' > "$R/_tools/$s"
done
git -C "$R" add _tools && nc -m "isolation stubs"
printf '# edit\n' >> "$R/_tools/test-ticket.sh"
il=$(bash "$R/_tools/test-all.sh" --changed --list)
check "a change to a guarded suite maps to that suite and test-isolation.sh" \
  '[[ "$il" == *"_tools/test-ticket.sh"* && "$il" == *"_tools/test-isolation.sh"* ]]' "$il"
git -C "$R" checkout -q -- _tools/test-ticket.sh
printf '# edit\n' >> "$R/_tools/test-isolation.sh"
il=$(bash "$R/_tools/test-all.sh" --changed --list)
check "a change to test-isolation.sh maps to itself" '[[ "$il" == "_tools/test-isolation.sh" ]]' "$il"
printf '#!/usr/bin/env bash\nsleep 3\necho "1 passed, 0 failed"\n' > "$R/_tools/test-isolation.sh"
out=$(AFC_ISOLATION_TIMEOUT=1 TMPDIR="$GT" bash "$R/_tools/test-all.sh" --changed 2>&1); rc=$?
check "test-isolation.sh gets its own limit (AFC_ISOLATION_TIMEOUT)" \
  '[[ $rc -ne 0 && "$out" == *"test-isolation.sh=1s"* && "$out" == *"_tools/test-isolation.sh timed out after 1s"* ]]' "rc=$rc $out"
out=$(TMPDIR="$GT" bash "$R/_tools/test-all.sh" --changed 2>&1); rc=$?
check "the default isolation limit (420 s) lets a slow run finish" \
  '[[ $rc -eq 0 && "$out" == *"test-isolation.sh=420s"* && "$out" == *"ok:   _tools/test-isolation.sh"* ]]' "rc=$rc $out"
git -C "$R" checkout -q -- _tools/test-isolation.sh

echo "8. test-isolation.sh re-runs only the guarded suites that changed (#373)"
printf '#!/usr/bin/env bash\necho "iso-args:[$*]"\necho "1 passed, 0 failed"\n' > "$R/_tools/test-isolation.sh"
git -C "$R" add _tools && nc -m "isolation arg stub"
iso_args() { grep -o 'iso-args:\[[^]]*\]' <<<"$1" | head -n 1; }
printf '# edit\n' >> "$R/_tools/test-ticket.sh"
git -C "$R" add _tools && nc -m "edit one guarded suite"
out=$(TMPDIR="$GT" bash "$R/_tools/test-all.sh" --head 2>&1); rc=$?
check "--head: one changed guarded suite is the only one passed to test-isolation.sh" \
  '[[ $rc -eq 0 && "$out" == *"ok:   _tools/test-isolation.sh test-ticket.sh ("* ]]' "rc=$rc $out"
printf '# edit\n' >> "$R/_tools/test-chat.sh"; printf '# edit\n' >> "$R/_tools/test-ticket.sh"
out=$(TMPDIR="$GT" bash "$R/_tools/test-all.sh" --changed 2>&1); rc=$?
check "two changed guarded suites are passed in the default order" \
  '[[ $rc -eq 0 && "$out" == *"ok:   _tools/test-isolation.sh test-ticket.sh test-chat.sh ("* ]]' "rc=$rc $out"
printf '# edit\n' >> "$R/_tools/test-isolation.sh"
out=$(TMPDIR="$GT" bash "$R/_tools/test-all.sh" --changed 2>&1); rc=$?
check "a change to test-isolation.sh itself runs it with no args (all default suites)" \
  '[[ $rc -eq 0 && "$out" == *"ok:   _tools/test-isolation.sh ("* ]]' "rc=$rc $out"
git -C "$R" checkout -q -- _tools
out=$(TMPDIR="$GT" bash "$R/_tools/test-all.sh" --all 2>&1); rc=$?
check "--all runs test-isolation.sh with no args" \
  '[[ $rc -eq 0 && "$out" == *"ok:   _tools/test-isolation.sh ("* ]]' "rc=$rc $out"

echo
echo "$pass passed, $fail failed"
(( fail == 0 ))
