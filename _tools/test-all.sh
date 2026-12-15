#!/usr/bin/env bash
# test-all.sh: unified verification gate for Agentic CLI Fleet.
#
# Runs deterministic hygiene checks (blocked paths, secrets, whitespace/conflicts, py_compile,
# bash -n) and automatically maps changed/staged files to their required sandboxed _tools/test-*.sh
# suites with bounded timeouts.
#
#   _tools/test-all.sh [--changed]       hygiene + suites for working-tree changes (default)
#   _tools/test-all.sh --staged          hygiene + suites for git staged files (pre-commit hook)
#   _tools/test-all.sh --head            hygiene + suites for the HEAD commit's files, tested from HEAD
#   _tools/test-all.sh --all             hygiene + every sandboxed _tools/test-*.sh suite
#   _tools/test-all.sh --fast            hygiene checks only (no test suites)
#   _tools/test-all.sh --list            print mapped suites without running them
#   _tools/test-all.sh --install-hook    install .git/hooks/pre-commit -> _tools/test-all.sh --staged
set -uo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
MODE="changed"
FAST=0
LIST_ONLY=0
INSTALL_HOOK=0
SUITE_TIMEOUT="${AFC_TEST_TIMEOUT:-180}"
FLEET_TIMEOUT="${AFC_FLEET_TIMEOUT:-420}"
ISOLATION_TIMEOUT="${AFC_ISOLATION_TIMEOUT:-420}"   # test-isolation.sh re-runs 5 suites (167 s seen under load)
[[ "$ISOLATION_TIMEOUT" =~ ^[1-9][0-9]*$ ]] || { echo "test-all.sh: AFC_ISOLATION_TIMEOUT must be a positive number of seconds" >&2; exit 2; }
MAX_FILE_BYTES=$((5 * 1024 * 1024))

usage() {
  sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-2}"
}

while (( $# )); do
  case "$1" in
    --changed) MODE="changed" ;;
    --staged) MODE="staged" ;;
    --head) MODE="head" ;;
    --all) MODE="all" ;;
    --fast) FAST=1 ;;
    --list) LIST_ONLY=1 ;;
    --install-hook) INSTALL_HOOK=1 ;;
    -h|--help) usage 0 ;;
    *) echo "test-all.sh: unknown option: $1" >&2; usage 2 ;;
  esac
  shift
done

if (( INSTALL_HOOK )); then
  git_dir="$(git -C "$HERE" rev-parse --git-dir 2>/dev/null)" || {
    echo "test-all.sh: not a git repository: $HERE" >&2
    exit 1
  }
  [[ "$git_dir" = /* ]] || git_dir="$HERE/$git_dir"
  hook="$git_dir/hooks/pre-commit"
  mkdir -p "$(dirname "$hook")"
  cat > "$hook" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
ROOT="$(git rev-parse --show-toplevel)"
exec "$ROOT/_tools/test-all.sh" --staged
EOF
  chmod +x "$hook"
  echo "installed pre-commit gate: $hook -> _tools/test-all.sh --staged"
  exit 0
fi

pass=0; fail=0
ok()   { echo "  ok:   $1"; pass=$((pass + 1)); }
bad()  { echo "  FAIL: $1${2:+ ($2)}"; fail=$((fail + 1)); }

# --head compares HEAD with its first parent (the empty tree for a root commit). It reads only git objects.
HEAD_BASE=""
if [[ "$MODE" == "head" ]]; then
  if ! git -C "$HERE" rev-parse -q --verify HEAD >/dev/null; then
    echo "test-all.sh: --head needs a commit (HEAD does not exist)" >&2
    exit 2
  fi
  HEAD_BASE=$(git -C "$HERE" rev-parse -q --verify 'HEAD^1' 2>/dev/null) \
    || HEAD_BASE=$(git -C "$HERE" hash-object -t tree /dev/null)
fi

collect_files() {
  if [[ "$MODE" == "head" ]]; then
    git -C "$HERE" diff --name-only --no-renames --diff-filter=ACM "$HEAD_BASE" HEAD 2>/dev/null || true
  elif [[ "$MODE" == "staged" ]]; then
    git -C "$HERE" diff --cached --name-only --diff-filter=ACMR 2>/dev/null || true
  elif [[ "$MODE" == "changed" ]]; then
    {
      git -C "$HERE" diff --name-only --diff-filter=ACMR 2>/dev/null || true
      git -C "$HERE" diff --cached --name-only --diff-filter=ACMR 2>/dev/null || true
      git -C "$HERE" ls-files --others --exclude-standard 2>/dev/null || true
    } | sort -u
  else
    git -C "$HERE" ls-files 2>/dev/null || true
  fi
}

mapfile -t FILES < <(collect_files)
# Files the HEAD commit deletes: no hygiene to run on them, but their suites still run.
DELETED=()
if [[ "$MODE" == "head" ]]; then
  mapfile -t DELETED < <(git -C "$HERE" diff --name-only --no-renames --diff-filter=D "$HEAD_BASE" HEAD 2>/dev/null || true)
fi

# ---- 1. Deterministic file -> suite routing --------------------------------------------------
declare -A SEEN_SUITES=()
SUITES=()
# test-isolation.sh re-runs the suites it guards (#373): all of them when it changes or on --all,
# else only the guarded suites that changed, so a one-suite change stays under ready-qa's 180 s.
ISO_GUARDED=(test-ticket.sh test-autohandoff.sh test-compat.sh test-turn.sh test-chat.sh)   # its default list
ISO_FULL=0
declare -A ISO_PICK=()
ISO_ARGS=()
add_suite() {
  local s="$1"
  if [[ "$MODE" == "staged" ]]; then     # the suite must be in the index: that copy is the one that runs
    git -C "$HERE" ls-files --error-unmatch -- "_tools/$s" >/dev/null 2>&1 || return 0
  elif [[ "$MODE" == "head" ]]; then     # the suite must be in HEAD: that copy is the one that runs
    git -C "$HERE" cat-file -e "HEAD:_tools/$s" 2>/dev/null || return 0
  else
    [[ -f "$HERE/_tools/$s" ]] || return 0
  fi
  if [[ -z "${SEEN_SUITES[$s]+x}" ]]; then
    SEEN_SUITES[$s]=1
    SUITES+=("$s")
  fi
}

if [[ "$MODE" == "all" ]]; then
  for sf in "$HERE"/_tools/test-*.sh; do
    base="$(basename "$sf")"
    [[ "$base" == "test-all.sh" ]] && continue
    add_suite "$base"
  done
else
  for f in "${FILES[@]}" "${DELETED[@]}"; do
    [[ -z "$f" ]] && continue
    case "$f" in
      bin/afc-budget|lib/afc/budget.py|_tools/test-budget.sh)
        add_suite test-budget.sh
        add_suite test-autohandoff.sh ;;
      bin/afc-collab|lib/afc/collab.py|_tools/test-collab.sh)
        add_suite test-collab.sh
        add_suite test-autohandoff.sh ;;
      bin/afc-logs|lib/afc/pb.py|_tools/test-logs.sh)
        add_suite test-logs.sh ;;
      bin/afc-menu|_tools/wt-profile.jq|_tools/test-menu.sh)
        add_suite test-menu.sh ;;
      bin/afc-rules|_tools/test-rules.sh)
        add_suite test-rules.sh
        add_suite test-collab.sh ;;
      bin/afc-resume|lib/afc/resume.py|_tools/test-resume.sh)
        add_suite test-resume.sh ;;
      bin/afc-sleep|lib/afc/sleep.py|_tools/test-sleep.sh)
        add_suite test-sleep.sh ;;
      bin/afc-chat|_tools/test-chat.sh)
        add_suite test-chat.sh ;;
      bin/afc-copy|_tools/test-copy.sh)
        add_suite test-copy.sh ;;
      bin/afc-council|_tools/test-council.sh|_tools/test-council-add.sh)
        add_suite test-council.sh
        add_suite test-council-add.sh ;;
      bin/afc-even|_tools/test-even.sh)
        add_suite test-even.sh ;;
      bin/afc-ide|_tools/test-ide.sh)
        add_suite test-ide.sh ;;
      bin/afc-select|_tools/test-select.sh)
        add_suite test-select.sh ;;
      bin/afc-move|_tools/test-tab-drag.sh)
        add_suite test-tab-drag.sh ;;
      bin/afc-memlog|config/systemd/user/afc-memlog.service|_tools/test-memlog.sh)
        add_suite test-memlog.sh ;;
      bin/afc-handoff|lib/afc/autohandoff.py|_tools/test-autohandoff.sh)
        add_suite test-autohandoff.sh ;;
      bin/afc-ticket|lib/afc/tickets.py|_tools/test-ticket.sh)
        add_suite test-ticket.sh ;;
      bin/autonice|_tools/test-idle.sh|_tools/test-single.sh|_tools/test-turn.sh)
        add_suite test-idle.sh
        add_suite test-single.sh
        add_suite test-turn.sh ;;
      bin/afc-gemini-bypass|bin/afc-gemini-effort|bin/llm-usage|lib/afc/mac.sh|lib/afc/macproc.py|share/llm-usage/*|_tools/mac-setup.sh|_tools/build-dmg.sh|_tools/test-compat.sh)
        add_suite test-compat.sh ;;
      _tools/windows-setup.sh|_tools/test-wsl.sh)
        add_suite test-wsl.sh ;;
      lib/afc/state.py)
        add_suite test-budget.sh
        add_suite test-collab.sh
        add_suite test-rules.sh
        add_suite test-autohandoff.sh
        add_suite test-menu.sh ;;
      tmux/tmux.conf)
        add_suite test-collab.sh
        add_suite test-tab-drag.sh
        add_suite test-compat.sh
        add_suite test-fleet.sh ;;
      bin/agents|config/agents/settings)
        add_suite test-budget.sh
        add_suite test-autohandoff.sh
        add_suite test-menu.sh
        add_suite test-fleet.sh ;;
      _tools/test-fleet.sh)
        add_suite test-fleet.sh ;;
      _tools/test-all.sh|_tools/test-harness.sh)
        add_suite test-harness.sh ;;
    esac
    # Second table: these files also map to the lib load-order suite (the table above stops at its first match).
    case "$f" in
      bin/afc-ticket|bin/afc-budget|bin/afc-collab|bin/afc-handoff|bin/afc-logs|bin/afc-menu|bin/afc-resume|bin/afc-rules|bin/afc-sleep|bin/afc-splash|bin/afc-agent-info|bin/afc-procfs|_tools/test-libpath.sh)
        add_suite test-libpath.sh ;;
    esac
    # Third table: the live-fleet leak guard (#363) covers itself and every suite in its default list.
    case "$f" in
      _tools/test-isolation.sh)
        ISO_FULL=1
        add_suite test-isolation.sh ;;
      _tools/test-ticket.sh|_tools/test-autohandoff.sh|_tools/test-compat.sh|_tools/test-turn.sh|_tools/test-chat.sh)
        ISO_PICK[${f#_tools/}]=1
        add_suite test-isolation.sh ;;
    esac
  done
  [[ "$MODE" == "all" ]] && ISO_FULL=1
  if (( ! ISO_FULL )); then        # no args = its full default list, so pass names only for a partial run
    for s in "${ISO_GUARDED[@]}"; do
      [[ -n "${ISO_PICK[$s]+x}" ]] && ISO_ARGS+=("$s")
    done
  fi
fi

if (( LIST_ONLY )); then
  for s in "${SUITES[@]}"; do
    echo "_tools/$s"
  done
  exit 0
fi

# SRC is the tree that is checked and tested. --staged exports the index to a temp folder, so
# size, syntax and suites see exactly what will be committed; unstaged edits are never read or touched.
SRC="$HERE"
if [[ "$MODE" == "staged" ]]; then
  SNAP="$(mktemp -d "${TMPDIR:-/tmp}/acf-gate-index.XXXXXX")" || { echo "test-all.sh: cannot create a temp folder" >&2; exit 2; }
  trap 'rm -rf "$SNAP"' EXIT
  if ! git -C "$HERE" checkout-index -a -f --prefix="$SNAP/" 2>/dev/null; then
    echo "test-all.sh: cannot export the staged files (git checkout-index failed)" >&2
    exit 2
  fi
  SRC="$SNAP"
elif [[ "$MODE" == "head" ]]; then     # export HEAD with git archive: the index and working tree stay as they are
  SNAP="$(mktemp -d "${TMPDIR:-/tmp}/acf-gate-head.XXXXXX")" || { echo "test-all.sh: cannot create a temp folder" >&2; exit 2; }
  trap 'rm -rf "$SNAP"' EXIT
  if ! git -C "$HERE" archive --format=tar HEAD | tar -xf - -C "$SNAP"; then
    echo "test-all.sh: cannot export HEAD (git archive failed)" >&2
    exit 2
  fi
  SRC="$SNAP"
fi

echo "== Unified Gate ($MODE: ${#FILES[@]} file(s), ${#SUITES[@]} suite(s)) =="

# ---- 2. Hygiene checks -----------------------------------------------------------------------
echo "1. Hygiene (blocked paths, size, diff, secrets, syntax)"

blocked_hits=()
oversize_hits=()
for f in "${FILES[@]}"; do
  [[ -z "$f" ]] && continue
  if [[ "$f" =~ (^logs/acf/|^dist/|^desktop/src-tauri/target/|^desktop/src-tauri/gen/|__pycache__/|\.pyc$|\.bak-|(^|/)\.env($|\.)|\.(pem|key)$) ]]; then
    blocked_hits+=("$f")
  fi
  full="$SRC/$f"
  if [[ -f "$full" && ! -L "$full" && "$f" != "logo.png" ]]; then
    sz=$(wc -c < "$full" 2>/dev/null || echo 0)
    if (( sz > MAX_FILE_BYTES )); then
      oversize_hits+=("$f ($((sz / 1048576))MB)")
    fi
  fi
done
if (( ${#blocked_hits[@]} == 0 )); then
  ok "no blocked build/log/secret paths"
else
  bad "blocked path(s) in changeset" "${blocked_hits[*]}"
fi
if (( ${#oversize_hits[@]} == 0 )); then
  ok "no oversized (>5MB) files"
else
  bad "oversized file(s) in changeset" "${oversize_hits[*]}"
fi

if [[ "$MODE" == "staged" ]]; then
  dchk=$(git -C "$HERE" diff --cached --check 2>&1); drc=$?
elif [[ "$MODE" == "head" ]]; then
  dchk=$(git -C "$HERE" diff --check "$HEAD_BASE" HEAD 2>&1); drc=$?
else
  dchk=$(git -C "$HERE" diff --check 2>&1); drc=$?
fi
if (( drc == 0 )); then
  ok "git diff --check clean"
else
  bad "git diff --check failed" "$(echo "$dchk" | head -n 4 | tr '\n' ' ')"
fi

# Secret scan on added diff lines + untracked files (skip synthetic redaction fixtures under _tools/test-*.sh)
secret_hits=$(python3 -I - "$HERE" "$MODE" "$HEAD_BASE" <<'PY'
import os, re, subprocess, sys
here, mode, head_base = sys.argv[1], sys.argv[2], sys.argv[3]
pat = re.compile(
    r"(?:sk-(?:ant|proj)-[A-Za-z0-9_-]{20,}|sk-[A-Za-z0-9]{28,}|"
    r"ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|"
    r"AKIA[0-9A-Z]{16}|-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----)"
)
hits = set()
def scan_diff(args):
    r = subprocess.run(["git", "-C", here, *args], capture_output=True, text=True, timeout=15)
    cur = ""
    for ln in r.stdout.splitlines():
        if ln.startswith("+++ b/"):
            cur = ln[6:]
            continue
        if not ln.startswith("+") or ln.startswith("+++"):
            continue
        if cur.startswith("_tools/test-"):
            continue
        if pat.search(ln[1:]):
            hits.add(cur)

if mode == "staged":
    scan_diff(["diff", "--cached", "--unified=0"])
elif mode == "head":
    scan_diff(["diff", "--unified=0", head_base, "HEAD"])
else:
    scan_diff(["diff", "--cached", "--unified=0"])
    scan_diff(["diff", "--unified=0"])
    untracked = subprocess.run(
        ["git", "-C", here, "ls-files", "--others", "--exclude-standard"],
        capture_output=True, text=True, timeout=15,
    ).stdout.splitlines()
    for rel in untracked:
        if not rel or rel.startswith("_tools/test-"):
            continue
        full = os.path.join(here, rel)
        if not os.path.isfile(full) or os.path.islink(full) or os.path.getsize(full) > 2_000_000:
            continue
        try:
            txt = open(full, "r", encoding="utf-8", errors="ignore").read()
        except OSError:
            continue
        if pat.search(txt):
            hits.add(rel)

for h in sorted(hits):
    print(h)
PY
)
if [[ -z "$secret_hits" ]]; then
  ok "no secret patterns in added diff lines"
else
  bad "possible secret detected in diff" "$(echo "$secret_hits" | tr '\n' ' ')"
fi

# Syntax checks for changed/staged Python and Bash scripts (zero .pyc side effects)
py_files=()
sh_files=()
for f in "${FILES[@]}"; do
  full="$SRC/$f"
  [[ -f "$full" && ! -L "$full" ]] || continue
  first_line=$(head -n 1 "$full" 2>/dev/null || true)
  if [[ "$f" == *.py || "$first_line" == *python3* ]]; then
    py_files+=("$full")
  elif [[ "$f" == *.sh || "$first_line" =~ ^#!.*(bash|/sh) ]]; then
    sh_files+=("$full")
  fi
done

if (( ${#py_files[@]} > 0 )); then
  py_err=$(python3 -I -B - "${py_files[@]}" <<'PY' 2>&1
import sys
for p in sys.argv[1:]:
    with open(p, "rb") as f:
        compile(f.read(), p, "exec")
PY
  ); py_rc=$?
  if (( py_rc == 0 )); then
    ok "python syntax passed (${#py_files[@]} file(s))"
  else
    bad "python syntax failed" "$(echo "$py_err" | head -n 4 | tr '\n' ' ')"
  fi
else
  ok "python syntax skipped (0 Python files changed)"
fi

if (( ${#sh_files[@]} > 0 )); then
  # One bash -n per file: with several paths, bash parses only the first and treats the rest as args.
  sh_err=""; sh_bad=()
  for f in "${sh_files[@]}"; do
    if ! f_err=$(bash -n -- "$f" 2>&1); then
      sh_bad+=("${f#"$SRC"/}")
      sh_err+="$f_err"$'\n'
    fi
  done
  if (( ${#sh_bad[@]} == 0 )); then
    ok "bash -n passed (${#sh_files[@]} file(s))"
  else
    bad "bash -n failed in ${#sh_bad[@]} of ${#sh_files[@]} file(s): ${sh_bad[*]}" "$(echo "$sh_err" | head -n 4 | tr '\n' ' ')"
  fi
else
  ok "bash -n skipped (0 shell files changed)"
fi

# ---- 3. Mapped test suites -------------------------------------------------------------------
if (( FAST )); then
  echo "2. Suites skipped (--fast)"
elif (( ${#SUITES[@]} == 0 )); then
  echo "2. Suites (0 mapped suites for these files)"
else
  echo "2. Mapped test suites (timeout=${SUITE_TIMEOUT}s; test-fleet.sh=${FLEET_TIMEOUT}s; test-isolation.sh=${ISOLATION_TIMEOUT}s)"
  for s in "${SUITES[@]}"; do
    log="$(mktemp /tmp/acf-gate-suite.XXXXXX)"
    t0=$SECONDS
    s_cap="$SUITE_TIMEOUT"
    s_args=()
    [[ "$s" == "test-isolation.sh" ]] && s_args=("${ISO_ARGS[@]}")
    if [[ "$s" == "test-fleet.sh" && -z "${AFC_TEST_TIMEOUT:-}" ]] && (( FLEET_TIMEOUT > s_cap )); then
      s_cap="$FLEET_TIMEOUT"
    fi
    if [[ "$s" == "test-isolation.sh" && -z "${AFC_TEST_TIMEOUT:-}" ]]; then
      s_cap="$ISOLATION_TIMEOUT"     # its own limit; AFC_TEST_TIMEOUT still overrides every suite
    fi
    if command -v timeout >/dev/null 2>&1; then
      env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_COMMON_DIR \
        timeout "$s_cap" bash "$SRC/_tools/$s" "${s_args[@]}" >"$log" 2>&1
      rc=$?
    else
      env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_COMMON_DIR \
        bash "$SRC/_tools/$s" "${s_args[@]}" >"$log" 2>&1
      rc=$?
    fi
    dt=$((SECONDS - t0))
    summary="$(tail -n 3 "$log" | grep -E 'passed|failed' | tail -n 1 | xargs 2>/dev/null || true)"
    label="_tools/$s${s_args[*]:+ ${s_args[*]}}"
    if (( rc == 0 )); then
      ok "$label (${dt}s${summary:+ · $summary})"
    elif (( rc == 124 )); then
      bad "$label timed out after ${s_cap}s"
    else
      tail_err="$(tail -n 6 "$log" | tr '\n' ' ')"
      bad "$label (exit $rc, ${dt}s)" "$tail_err"
    fi
    rm -f "$log"
  done
fi

echo
echo "Gate summary: $pass passed, $fail failed"
(( fail == 0 ))
