#!/usr/bin/env bash
# test-budget.sh: unit and CLI tests for lib/afc/budget.py and bin/afc-budget.
# Touches no live fleet panes: uses isolated temp XDG_RUNTIME_DIR and stubbed deliver/notify hooks.
set -uo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d /tmp/acf-test-budget.XXXXXX)"
trap 'rm -rf "$T"' EXIT

pass=0; fail=0
ok()  { echo "  ok:   $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL: $1${2:+ ($2)}"; fail=$((fail + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1" "${3:-}"; fi; }

echo "1. Syntax and CLI help/error handling"
syn_out=$(python3 -I -m py_compile "$HERE/lib/afc/budget.py" "$HERE/bin/afc-budget" 2>&1); syn_rc=$?
check "py_compile passes for lib/afc/budget.py and bin/afc-budget" '[[ $syn_rc -eq 0 ]]' "$syn_out"

help_out=$(python3 -I "$HERE/bin/afc-budget" --help 2>&1); help_rc=$?
bad_out=$(python3 -I "$HERE/bin/afc-budget" tick --bogus 2>&1); bad_rc=$?
check "CLI --help exits 0 and unknown flag exits 2" \
  '[[ $help_rc -eq 0 && "$help_out" == *"afc-budget tick"* && $bad_rc -eq 2 && "$bad_out" == *"unknown argument"* ]]' \
  "help=$help_rc bad=$bad_rc"

echo "2. Token/duration parsers, workflow bar, spinner, prose immunity, safety gates, and cooldown/cap"
py_out=$(XDG_RUNTIME_DIR="$T/run" AGENTS_SOCK="test-budget" python3 -I - "$HERE/lib/afc" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[1])
import budget, collab

# Stub agent_tool to simulate a live Claude pane without requiring real PIDs
collab.agent_tool = lambda pid: "Claude"

# 1. Token & duration parser normal + boundary cases
assert budget.parse_tokens("250k") == 250_000
assert budget.parse_tokens("1.6m") == 1_600_000
assert budget.parse_tokens("off") == 0
assert budget.parse_tokens("0") == 0
assert budget.parse_tokens("500") == budget.MIN_TOKENS
assert budget.parse_tokens("999m") == budget.MAX_TOKENS
assert budget.parse_tokens("garbage") == budget.DEFAULT_TOKENS
assert budget.parse_duration("2h22m") == 2 * 3600 + 22 * 60
assert budget.parse_duration("18m 4s") == 18 * 60 + 4
assert budget.parse_duration("56s") == 56

def make_pane(**kw):
    base = {
        "pane": "%99", "agent": "mule", "window": "@1", "project": "test",
        "pid": "12345", "busy": "0", "bgshell": "", "in_mode": "0", "alt": "0",
        "state": "", "since": "0", "c_chat": "", "c_member": "", "asleep": "",
    }
    base.update(kw)
    return base

PROMPT_OPEN = (
    "─────────────────────────────────────────\n"
    "❯ \n"
    "─────────────────────────────────────────\n"
    "  ⏵⏵ bypass permissions on (shift+tab to cycle)\n"
)

# 2. Workflow bar (exact screenshot shape: qa-emu-work 2h22m · ↓ 1.6m) triggers nudge #1
wf_screen = PROMPT_OPEN + "  ◯ qa-emu-work  ▰▰▰▰▰▰▰▰▰▰▰▰▱▱▱▱▱▱▱▱  2h22m · ↓ 1.6m\n"
delivered, notified = [], []
act1, burn1 = budget.evaluate_pane(
    make_pane(), wf_screen, now=1000.0, tok_lim=250_000, dur_lim=1200,
    deliver_fn=lambda p, s, t: delivered.append(t),
    notify_fn=lambda p, b, n, r: notified.append((n, r)),
)
assert act1 == "nudged" and burn1["kind"] == "workflow" and burn1["name"] == "qa-emu-work", (act1, burn1)
assert burn1["tokens"] == 1_600_000 and burn1["elapsed"] == 8520
assert len(delivered) == 1 and "[ACF budget]" in delivered[0] and "qa-emu-work" in delivered[0]
assert notified == [(True, "")]

# 3. Cooldown prevents spam on next tick (30s later), then escalates at +600s, then caps at MAX_NUDGES=2
act_cd, _ = budget.evaluate_pane(
    make_pane(), wf_screen, now=1030.0, tok_lim=250_000, dur_lim=1200,
    deliver_fn=lambda p, s, t: delivered.append(t),
    notify_fn=lambda p, b, n, r: notified.append((n, r)),
)
assert act_cd == "cooldown" and len(delivered) == 1, act_cd

act2, _ = budget.evaluate_pane(
    make_pane(), wf_screen, now=1700.0, tok_lim=250_000, dur_lim=1200,
    deliver_fn=lambda p, s, t: delivered.append(t),
    notify_fn=lambda p, b, n, r: notified.append((n, r)),
)
assert act2 == "nudged" and len(delivered) == 2 and "[ACF budget FINAL]" in delivered[1], (act2, delivered)

act3, _ = budget.evaluate_pane(
    make_pane(), wf_screen, now=3000.0, tok_lim=250_000, dur_lim=1200,
    deliver_fn=lambda p, s, t: delivered.append(t),
    notify_fn=lambda p, b, n, r: notified.append((n, r)),
)
assert act3 == "capped" and len(delivered) == 2, act3

# 4. Clearing the workflow clears pane state so a later run starts fresh
act_clr, _ = budget.evaluate_pane(make_pane(), PROMPT_OPEN, now=3030.0, tok_lim=250_000, dur_lim=1200)
assert act_clr == "none"

# 5. Chat prose mentioning `2h22m · ↓ 1.6m` must NEVER false-trigger when idle
prose_screen = (
    "  Runtime: 2h22m · ↓ 1.6m tokens burned earlier.\n"
    "  That was way too much.\n"
) + PROMPT_OPEN
act_prose, _ = budget.evaluate_pane(make_pane(busy="0"), prose_screen, now=3100.0, tok_lim=250_000, dur_lim=1200)
assert act_prose == "none", f"false positive on prose: {act_prose}"

# 6. Active spinner turn (`@busy=1`) hitting >=250k tokens triggers nudge
spin_screen = (
    "✶ Composing… (12m 5s · ↓ 310k tokens)\n"
) + PROMPT_OPEN
delivered.clear(); notified.clear()
act_spin, burn_spin = budget.evaluate_pane(
    make_pane(pane="%98", busy="1", since="1000"), spin_screen, now=1725.0, tok_lim=250_000, dur_lim=1200,
    deliver_fn=lambda p, s, t: delivered.append(t),
    notify_fn=lambda p, b, n, r: notified.append((n, r)),
)
assert act_spin == "nudged" and burn_spin["kind"] == "turn" and burn_spin["tokens"] == 310_000, (act_spin, burn_spin)

# 7. Low-token spinner (13k over 35m) must NOT false-trigger; stale @busy / @bgshell must NOT trigger
low_spin = "✶ Composing… (35m · ↓ 13k tokens)\n" + PROMPT_OPEN
act_low, _ = budget.evaluate_pane(
    make_pane(pane="%97", busy="1", since="1000"), low_spin, now=3100.0, tok_lim=250_000, dur_lim=1800,
)
assert act_low == "ok", f"low-token spinner should not nudge: {act_low}"

act_stale, _ = budget.evaluate_pane(
    make_pane(pane="%97", busy="1", since="1000"), PROMPT_OPEN, now=4000.0, tok_lim=250_000, dur_lim=1800,
)
assert act_stale == "none", f"stale @busy without active-work cue must not nudge: {act_stale}"

act_bg, _ = budget.evaluate_pane(
    make_pane(pane="%97", busy="1", bgshell="1", since="1000"), PROMPT_OPEN + "  esc to interrupt\n",
    now=4000.0, tok_lim=250_000, dur_lim=1800,
)
assert act_bg == "none", f"@bgshell must not nudge: {act_bg}"

# 7b. Meterless non-Claude CLI (Codex/Agy) with live active-work cue >= 30m triggers nudge
delivered.clear(); notified.clear()
active_meterless = PROMPT_OPEN + "  Working… (esc to interrupt)\n"
act_dur, burn_dur = budget.evaluate_pane(
    make_pane(pane="%97", agent="crab", busy="1", since="1000"), active_meterless, now=2900.0, tok_lim=250_000, dur_lim=1800,
    deliver_fn=lambda p, s, t: delivered.append(t),
    notify_fn=lambda p, b, n, r: notified.append((n, r)),
)
assert act_dur == "nudged" and burn_dur["elapsed"] == 1900 and len(delivered) == 1, (act_dur, burn_dur)

# 8. Safety gates: unsent user draft -> alert-only (never clobbers typed text)
draft_screen = (
    "─────────────────────────────────────────\n"
    "❯ wait do not send my draft yet\n"
    "─────────────────────────────────────────\n"
    "  ◯ qa-emu-work  ▰▰▰▰  2h22m · ↓ 1.6m\n"
)
delivered.clear(); notified.clear()
act_draft, _ = budget.evaluate_pane(
    make_pane(pane="%96"), draft_screen, now=4000.0, tok_lim=250_000, dur_lim=1200,
    deliver_fn=lambda p, s, t: delivered.append(t),
    notify_fn=lambda p, b, n, r: notified.append((n, r)),
)
assert act_draft == "alert-only" and len(delivered) == 0 and notified == [(False, "unsent draft")], (act_draft, notified)

# 9. Safety gates: council, sleeping, copy-mode, and disabled (`tok_lim=0, dur_lim=0`) all return none
for label, kw in (
    ("council", {"c_chat": "1"}),
    ("asleep", {"asleep": "claude"}),
    ("copy-mode", {"in_mode": "1"}),
    ("wait", {"state": "wait"}),
):
    a, _ = budget.evaluate_pane(make_pane(pane="%95", **kw), wf_screen, now=5000.0, tok_lim=250_000, dur_lim=1200)
    assert a == "none", f"{label} should skip, got {a}"

a_off, _ = budget.evaluate_pane(make_pane(pane="%94"), wf_screen, now=5000.0, tok_lim=0, dur_lim=0)
assert a_off == "none"

# 10. Dry-run never delivers or writes state
delivered.clear(); notified.clear()
a_dry, _ = budget.evaluate_pane(
    make_pane(pane="%93"), wf_screen, now=5000.0, tok_lim=250_000, dur_lim=1200, dry_run=True,
    deliver_fn=lambda p, s, t: delivered.append(t),
    notify_fn=lambda p, b, n, r: notified.append((n, r)),
)
assert a_dry == "would-nudge" and not delivered and not notified, a_dry
# 11. Default runtime limit is 20m (1200s) and honors AFC_BUDGET_MINUTES override
os.environ.pop("AFC_BUDGET_MINUTES", None)
assert budget.runtime_limit_sec() == 1200, budget.runtime_limit_sec()
os.environ["AFC_BUDGET_MINUTES"] = "15"
assert budget.runtime_limit_sec() == 900, budget.runtime_limit_sec()
os.environ["AFC_BUDGET_MINUTES"] = "off"
assert budget.runtime_limit_sec() == 0, budget.runtime_limit_sec()
os.environ.pop("AFC_BUDGET_MINUTES", None)
print("OK")
PY
)
check "budget parser, workflow/spinner/duration triggers, prose immunity, safety gates, cooldown & cap all hold" \
  '[[ "$py_out" == "OK" ]]' "$py_out"

echo
echo "$pass passed, $fail failed"
(( fail == 0 ))
