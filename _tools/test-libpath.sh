#!/usr/bin/env bash
# test-libpath.sh: each Python bin tool loads its own ../lib/afc before the installed ~/.local/lib/afc.
#
# Builds a second checkout under a temp folder with marker modules in both lib folders.
# A marker prints where it was loaded from and exits 97, so no tool runs past its first lib import.
# Covers, for every tool:
#   1. Sibling wins: the checkout's lib/afc loads, not the installed copy.
#   2. Fallback: with no sibling lib/afc, the installed copy loads.
#   3. Installed symlink: ~/.local/bin/<tool> -> checkout/bin/<tool> still loads the checkout's lib.
set -uo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
T=$(mktemp -d "${TMPDIR:-/tmp}/afc-libpath-test.XXXXXX")
trap 'rm -rf "$T"' EXIT

pass=0; fail=0
ok()  { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; [[ -n "${2:-}" ]] && printf '        %s\n' "$2" | head -c 600; }

TOOLS=(afc-ticket afc-budget afc-collab afc-handoff afc-logs afc-menu afc-resume afc-rules afc-sleep afc-splash
       afc-agent-info afc-procfs)
MODULES=(tickets budget collab autohandoff pb state resume sleep macproc)

CO="$T/checkout"
FAKE_HOME="$T/home"
mkdir -p "$CO/bin" "$CO/lib/afc" "$FAKE_HOME/.local/lib/afc" "$FAKE_HOME/.local/bin"

marker() {  # $1 = folder, $2 = label
  local m
  for m in "${MODULES[@]}"; do
    printf 'import sys\nsys.stdout.write("MARK:%s\\n")\nsys.stdout.flush()\nraise SystemExit(97)\n' "$2" > "$1/$m.py"
  done
}
marker "$CO/lib/afc" sibling
marker "$FAKE_HOME/.local/lib/afc" installed

for t in "${TOOLS[@]}"; do
  if [[ ! -f "$HERE/bin/$t" ]]; then bad "$t exists in bin/"; continue; fi
  cp "$HERE/bin/$t" "$CO/bin/$t"
  ln -s "$CO/bin/$t" "$FAKE_HOME/.local/bin/$t"
done

# Run a tool as a script. afc-procfs exits at once off a Mac, so run it with sys.platform set to darwin.
run_tool() {  # $1 = path to run (file or symlink), $2 = tool name
  local p="$1"
  if [[ "$2" == "afc-procfs" ]]; then
    (cd "$T" && HOME="$FAKE_HOME" PYTHONDONTWRITEBYTECODE=1 timeout 20 python3 -c \
      'import runpy, sys; sys.platform = "darwin"; sys.argv = [sys.argv[1]]; runpy.run_path(sys.argv[0], run_name="__main__")' \
      "$p" 2>&1)
  else
    (cd "$T" && HOME="$FAKE_HOME" PYTHONDONTWRITEBYTECODE=1 timeout 20 python3 "$p" 2>&1 </dev/null)
  fi
}

expect() {  # $1 = label, $2 = path, $3 = tool, $4 = wanted marker
  local out rc
  out=$(run_tool "$2" "$3"); rc=$?
  if [[ $rc -eq 97 && "$out" == *"MARK:$4"* ]]; then ok "$1"; else bad "$1" "rc=$rc $(echo "$out" | tail -n 3 | tr '\n' ' ')"; fi
}

echo "1. Sibling lib/afc wins over the installed copy"
for t in "${TOOLS[@]}"; do expect "$t loads checkout lib/afc" "$CO/bin/$t" "$t" sibling; done

echo "2. Installed symlink in ~/.local/bin still loads the checkout lib"
for t in "${TOOLS[@]}"; do expect "$t via ~/.local/bin symlink loads checkout lib/afc" "$FAKE_HOME/.local/bin/$t" "$t" sibling; done

echo "3. Fallback: no sibling lib/afc loads the installed copy"
mv "$CO/lib" "$CO/lib.off"
for t in "${TOOLS[@]}"; do expect "$t falls back to ~/.local/lib/afc" "$CO/bin/$t" "$t" installed; done
mv "$CO/lib.off" "$CO/lib"

echo
echo "$pass passed, $fail failed"
(( fail == 0 ))
