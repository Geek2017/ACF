#!/usr/bin/env bash
# test-resume.sh: unit and tmux PTY integration tests for lib/afc/resume.py and bin/afc-resume.
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
T=$(mktemp -d /tmp/acf-resume-test.XXXXXX)
SOCK="acfresume-$$"
cleanup() { tmux -L "$SOCK" kill-server 2>/dev/null; rm -rf "$T"; }
trap cleanup EXIT

export HOME="$T/home" XDG_RUNTIME_DIR="$T/rt" AGENTS_SETTINGS="$T/settings" \
       AGENTS_SOCK="$SOCK" AGENTS_LAYOUT="$T/layout"
unset TMUX TMUX_PANE CLAUDECODE CLAUDE_CONFIG_DIR CODEX_HOME GEMINI_CLI_HOME
mkdir -p "$HOME/.local/bin" "$HOME/.local/lib/afc" "$XDG_RUNTIME_DIR" "$T/fake" "$T/proj"
printf 'auto-resume on\n' > "$AGENTS_SETTINGS"
ln -s "$HERE/bin/afc-resume" "$HOME/.local/bin/afc-resume"
ln -s "$HERE/lib/afc/resume.py" "$HOME/.local/lib/afc/resume.py"
ln -s "$HERE/lib/afc/collab.py" "$HOME/.local/lib/afc/collab.py"
ln -s "$HERE/lib/afc/state.py" "$HOME/.local/lib/afc/state.py"

pass=0; fail=0
ok()  { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; [[ -n "${2:-}" ]] && printf '        %s\n' "$2" | head -c 700; }
tm() { tmux -L "$SOCK" "$@"; }

# ---- Unit tests (lib/afc/resume.py + collab.RATE_LIMIT_RE) ----
if python3 - "$HERE/lib/afc" "$AGENTS_SETTINGS" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[1])
import collab, resume, state

# 1. Quota vs transient classification
assert collab._rate_limit_reason("⚠ Individual quota reached. Resets in 2h48m.") != ""
assert resume.error_signature("⚠ Individual quota reached.\n────\n> \n────") == ("", "")
assert resume.error_signature("Usage limit reached\n────\n❯ \n────") == ("", "")

# 2. Transient error detection above prompt box (Claude screenshot shape)
screen_draft = (
    "* Waiting for 1 background agent to finish\n"
    "● API Error: Connection lost mid-response. The response above may be incomplete.\n"
    "────────────────────────────────────\n"
    "> keep 562b0d5, no next upgrade for now\n"
    "────────────────────────────────────\n"
)
err, sig = resume.error_signature(screen_draft)
assert err and sig, f"expected transient error signature, got {(err, sig)}"

# 3. Error text inside user draft must NOT trigger detection
screen_user_err = (
    "All checks passed cleanly.\n"
    "────────────────────────────────────\n"
    "> explain API Error: Connection lost mid-response\n"
    "────────────────────────────────────\n"
)
assert resume.error_signature(screen_user_err) == ("", ""), "error text inside draft should not match"

# 4. Codex / Agy transient patterns
assert resume.error_signature("stream disconnected before completion\n› \n")[0]
assert resume.error_signature("Error: fetch failed (ECONNRESET)\n──────────\n> \n──────────\n")[0]
gem = "{}\n" + "▄" * 40 + "\n *   {}\n" + "▀" * 40 + "\n ~/x   main\n"
assert resume.error_signature(gem.format("Error: fetch failed (ECONNRESET)", "Type your message or @path/to/file"))[0]
assert resume.error_signature(gem.format("All good.", "explain fetch failed (ECONNRESET)")) == ("", "")
assert collab._inspect_prompt_box(gem.format("x", "Type your message or @path/to/file"))[0], "resume needs an open box"

# 5. Timing, user-typing reset, submit draft, empty continue, and bounded retries
orig_tool = collab.agent_tool
collab.agent_tool = lambda pid: "Claude"
try:
    pane = {
        "pane": "%91", "agent": "gnu", "window": "@1", "project": "p",
        "pid": "12345", "path": "/tmp", "busy": "0", "in_mode": "0",
        "alt": "0", "state": "done", "since": "0", "cmd": "claude",
        "c_chat": "", "c_member": "",
    }
    sent = []
    notified = []
    def fake_submit(pid, draft):
        sent.append((pid, draft))
        return "enter-draft" if draft else "sent-continue"
    def fake_notify(p, msg):
        notified.append((p["pane"], msg))

    resume._clear_state("%91")
    assert resume.evaluate_pane(pane, screen_draft, now=100, submit_fn=fake_submit, notify_fn=fake_notify) == "wait"
    assert resume.evaluate_pane(pane, screen_draft, now=106, submit_fn=fake_submit, notify_fn=fake_notify) == "wait"
    # User edits draft at t=108 -> resets settle timer
    screen_draft2 = screen_draft.replace("now", "please")
    assert resume.evaluate_pane(pane, screen_draft2, now=108, submit_fn=fake_submit, notify_fn=fake_notify) == "wait"
    assert resume.evaluate_pane(pane, screen_draft2, now=115, submit_fn=fake_submit, notify_fn=fake_notify) == "wait"
    # Unchanged >= 10s -> submits queued draft (attempt 1)
    assert resume.evaluate_pane(pane, screen_draft2, now=119, submit_fn=fake_submit, notify_fn=fake_notify) == "enter-draft"
    assert sent[-1] == ("%91", "keep 562b0d5, no next upgrade for please")

    # Empty box continue + bounded max 3 retries + 4th capped
    screen_empty = screen_draft.replace("keep 562b0d5, no next upgrade for now", "")
    resume._clear_state("%92")
    p2 = dict(pane, pane="%92", pid="12346")
    assert resume.evaluate_pane(p2, screen_empty, now=200, submit_fn=fake_submit, notify_fn=fake_notify) == "wait"
    assert resume.evaluate_pane(p2, screen_empty, now=211, submit_fn=fake_submit, notify_fn=fake_notify) == "sent-continue"
    assert sent[-1] == ("%92", "")
    # Attempt 2 needs backoff (15s)
    assert resume.evaluate_pane(p2, screen_empty, now=220, submit_fn=fake_submit, notify_fn=fake_notify) == "wait"
    assert resume.evaluate_pane(p2, screen_empty, now=227, submit_fn=fake_submit, notify_fn=fake_notify) == "sent-continue"
    # Attempt 3 needs backoff (20s)
    assert resume.evaluate_pane(p2, screen_empty, now=248, submit_fn=fake_submit, notify_fn=fake_notify) == "sent-continue"
    # Attempt 4 is capped and notifies once
    assert resume.evaluate_pane(p2, screen_empty, now=300, submit_fn=fake_submit, notify_fn=fake_notify) == "capped"
    assert resume.evaluate_pane(p2, screen_empty, now=350, submit_fn=fake_submit, notify_fn=fake_notify) == "capped"
    assert len(notified) == 1

    # Cleared error resets attempts
    assert resume.evaluate_pane(p2, "All done.\n────\n❯ \n────\n", now=360, submit_fn=fake_submit, notify_fn=fake_notify) == "none"
    assert resume._load_state("%92") == {}

    # Unsafe drafts & modals & copy-mode skipped
    screen_slash = screen_draft.replace("keep 562b0d5, no next upgrade for now", "/model")
    assert resume.evaluate_pane(p2, screen_slash, now=400, submit_fn=fake_submit) == "wait"
    assert resume.evaluate_pane(p2, screen_slash, now=420, submit_fn=fake_submit) == "wait"
    screen_modal = screen_empty + "Do you want to proceed?\n1. Yes\n"
    assert resume.evaluate_pane(p2, screen_modal, now=430, submit_fn=fake_submit) == "none"
    assert resume.evaluate_pane(dict(p2, in_mode="1"), screen_empty, now=440, submit_fn=fake_submit) == "none"
    assert resume.evaluate_pane(dict(p2, alt="1"), screen_empty, now=440, submit_fn=fake_submit) == "none"
    assert resume.evaluate_pane(dict(p2, c_chat="1"), screen_empty, now=440, submit_fn=fake_submit) == "none"
finally:
    collab.agent_tool = orig_tool
PY
then
  ok "unit tests: error classification, settle/typing guard, draft vs continue, max 3 cap, exclusions"
else
  bad "unit tests failed"
fi

# ---- Tmux PTY integration tests ----
cat > "$T/fake/claude" <<'EOF'
#!/usr/bin/env bash
mode="${1:-empty}"
echo "● API Error: Connection lost mid-response. The response above may be incomplete."
echo "────────────────────────────────────────"
if [[ "$mode" == "draft" ]]; then
  IFS= read -re -i "keep 562b0d5, no next upgrade for now" -p "❯ " l
  printf '%s\n' "$l" >> "$T/out-$mode"
  while IFS= read -r l; do printf '%s\n' "$l" >> "$T/out-$mode"; done
elif [[ "$mode" == "quota" ]]; then
  printf '\r⚠ Individual quota reached. Resets in 2h.\n❯ '
  while IFS= read -r l; do printf '%s\n' "$l" >> "$T/out-$mode"; done
else
  printf '❯ '
  while IFS= read -r l; do printf '%s\n' "$l" >> "$T/out-$mode"; done
fi
EOF
chmod +x "$T/fake/claude"
cat > "$T/fake/agents" <<EOF
#!/usr/bin/env bash
echo "respawn: \$*" >> "$T/respawn.log"
sleep 30
EOF
chmod +x "$T/fake/agents"
rm -f "$HOME/.local/bin/agents"
ln -s "$T/fake/agents" "$HOME/.local/bin/agents"

# Replace $T in fake claude script with literal path
sed -i "s|\$T|$T|g" "$T/fake/claude"

tm -f /dev/null new-session -d -s agents -n P -x 120 -y 30 -c "$T/proj" "$T/fake/claude empty"
P1=$(tm display -p -t agents:P '#{pane_id}')
P2=$(tm split-window -P -F '#{pane_id}' -t "$P1" -c "$T/proj" "$T/fake/claude draft")
P3=$(tm split-window -P -F '#{pane_id}' -t "$P2" -c "$T/proj" "$T/fake/claude quota")
P4=$(tm split-window -P -F '#{pane_id}' -t "$P3" -c "$T/proj" "bash")
tm set -p -t "$P1" @agent gnu
tm set -p -t "$P2" @agent elk
tm set -p -t "$P3" @agent lynx
tm set -p -t "$P4" @agent jay
printf 'W\tP\tproj\tlayout\nP\tclaude\tmain\tchat-999\t-\t%s\n' "$T/proj" > "$AGENTS_LAYOUT"
sleep 0.4

# Test auto-resume tick dry-run & real settle -> submit
if python3 -I "$HERE/bin/afc-resume" status | grep -q '@gnu' || python3 -I "$HERE/bin/afc-resume" status >/dev/null; then
  ok "afc-resume status runs cleanly against live tmux"
else
  bad "afc-resume status failed"
fi

# First tick sees P1 & P2 -> waits; sleep 10.5 -> second tick submits continue in P1 and Enter in P2 (P3 untouched)
python3 -I "$HERE/bin/afc-resume" tick >/dev/null
if [[ ! -s "$T/out-empty" && ! -s "$T/out-draft" ]]; then
  ok "tick 1 waits (does not fire before 10s settle)"
else
  bad "tick 1 fired early"
fi

sleep 10.5
out_tick=$(python3 -I "$HERE/bin/afc-resume" tick)
sleep 0.3
if grep -qx 'continue' "$T/out-empty" 2>/dev/null; then
  ok "tick 2 sent 'continue' to empty halted pane (@gnu)"
else
  bad "tick 2 did not send continue to @gnu" "$out_tick | $(cat "$T/out-empty" 2>/dev/null || true)"
fi
if grep -qx 'keep 562b0d5, no next upgrade for now' "$T/out-draft" 2>/dev/null; then
  ok "tick 2 pressed Enter to submit queued draft (@elk)"
else
  bad "tick 2 did not submit draft in @elk" "$out_tick | $(cat "$T/out-draft" 2>/dev/null || true)"
fi
if [[ ! -e "$T/out-quota" ]]; then
  ok "tick 2 skipped quota-exhausted pane (@lynx)"
else
  bad "tick 2 touched quota-exhausted pane!"
fi

# Test auto-resume off
printf 'auto-resume off\n' > "$AGENTS_SETTINGS"
if [[ -z "$(python3 -I "$HERE/bin/afc-resume" tick --dry-run)" ]]; then
  ok "auto-resume off disables tick"
else
  bad "auto-resume off still returned actions"
fi

# Manual quota pane fails cleanly with guidance
q_err=$(python3 -I "$HERE/bin/afc-resume" pane @lynx 2>&1 || true)
if [[ "$q_err" == *"Alt+G"* && "$q_err" == *"takeover"* ]]; then
  ok "manual resume on quota pane gives Alt+G / takeover guidance"
else
  bad "manual resume quota message unexpected" "$q_err"
fi

# Manual exited shell pane respawns from saved layout
dry_resp=$(python3 -I "$HERE/bin/afc-resume" pane @jay --dry-run)
if [[ "$dry_resp" == *"respawn claude (chat-999)"* ]]; then
  ok "manual resume dry-run detects exited shell and saved chat-999"
else
  bad "manual resume dry-run on exited shell failed" "$dry_resp"
fi
live_resp=$(python3 -I "$HERE/bin/afc-resume" pane @jay)
sleep 0.3
if [[ "$live_resp" == *"respawned claude"* ]] && grep -q -- "--pane restore 0 claude main chat-999 - 0" "$T/respawn.log" 2>/dev/null; then
  ok "manual resume respawns exited pane with saved tool/account/chat"
else
  bad "manual resume respawn failed" "$live_resp | $(cat "$T/respawn.log" 2>/dev/null || true)"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
