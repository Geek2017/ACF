#!/usr/bin/env bash
# smoke.sh: the whole desktop app against a stand-in fleet, on this machine.
#
# A tmux server of its own holds two tabs with splits marked as the fleet marks them; stand-ins for
# `agents` and `afc-bar` answer and record what they are asked. A script in the app's page clicks
# in the sidebar, clicks and types in the terminal; then the app writes down what it shows.
# No real fleet, agent or account is touched.
# The app needs a screen to lay its page out on. With KWin installed it gets a virtual one
# (kwin_wayland --virtual, on a session bus of its own), so no window comes up on the real
# screen; without KWin its window shows on the real screen for the quarter minute the test takes.
# It drives the test program (desktop/tools/build.sh test-app: the app with the tests' hooks) and
# builds that first when it is missing or older than the sources.
#
#   bash desktop/test/smoke.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")/../.." && pwd)"
B="${ACF_DESKTOP_BUILD:-$HOME/.cache/acf-desktop}"
T=$(mktemp -d "${TMPDIR:-/tmp}/acf-desktop-smoke.XXXXXX")
SOCK="acfdesk-$$"; H="$T/home"
TMUXBIN=$(command -v tmux) || { echo "smoke.sh: tmux is needed" >&2; exit 1; }
tm() { "$TMUXBIN" -L "$SOCK" "$@"; }
cleanup() { tm kill-server 2>/dev/null; rm -rf "$T"; }
trap cleanup EXIT
VIRTUAL=0; command -v kwin_wayland >/dev/null 2>&1 && command -v dbus-run-session >/dev/null 2>&1 && VIRTUAL=1
(( VIRTUAL )) || [[ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]] || { echo "smoke.sh: no display and no kwin_wayland, so the app cannot start: skipped"; exit 0; }

APP="$B/acf-desktop-test"
D="$HERE/desktop"
if [[ ! -x "$APP" || -n "$(find "$D/src-tauri/src" "$D/ui" "$D/src-tauri/Cargo.toml" "$D/src-tauri/tauri.conf.json" -newer "$APP" -print -quit 2>/dev/null)" ]]; then
  bash "$D/tools/build.sh" test-app >/dev/null 2>&1 || { echo "smoke.sh: build failed (bash desktop/tools/build.sh test-app)" >&2; exit 1; }
fi
mkdir -p "$H/.local/bin"
ln -s "$TMUXBIN" "$H/.local/bin/tmux"
cat > "$H/.local/bin/agents" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/agents.log"
case "\$1" in
  --sleep) if [[ "\${2:-}" == all ]]; then echo "left alone: @ram is working"; else echo "@fox is asleep (claude, chat c1). Enter in its split wakes it"; fi ;;
  --status) echo "2 tabs, fleet memory 1.2G of 10G" ;;
  *) echo "stand-in agents: \$*" ;;
esac
EOF
cat > "$H/.local/bin/afc-bar" <<EOF
#!/usr/bin/env bash
# --machine: the bottom bar's figures. Else a header for the splits that hold an agent; nothing for
# the plain terminal (%2 here)
if [[ "\$1" == --machine ]]; then echo "#[fg=#565f89][#[fg=#c0caf5]C:19%#[fg=#565f89]|#[fg=#c0caf5]R:57%#[fg=#565f89]|#[fg=#7dcfff]F:3 C:3% 1.2G/10G#[fg=#565f89]]"
elif [[ "\$2" != %2 ]]; then echo "#[fg=#565f89][#[fg=#9ece6a]C / main#[fg=#565f89]] [C5-Opu H] [T:82k 8% \\\$1.06]"; fi
EOF
chmod +x "$H/.local/bin/agents" "$H/.local/bin/afc-bar"

# The stand-in fleet: tab Shop (a working agent, an idle one, a terminal) and tab Zed (a sleeper)
tm -f /dev/null new-session -d -s agents -n shop -x 150 -y 40 \
  "trap 'echo GOT-INT >> $T/keys.log' INT; printf 'FLEET-PANE-ONE\n'; while :; do sleep 1; done"
tm set -g base-index 0 \; set -g pane-base-index 0 \; set -g mouse on
# Alt+W is \e[96~ in the fleet's terminal config; here tmux writes down that it arrived
tm set -s user-keys[0] $'\033[96~' \; bind -n User0 run-shell "echo GOT-ALT-W >> $T/keys.log"
P0=$(tm display -p -t agents:shop '#{pane_id}')
P1=$(tm split-window -h -P -F '#{pane_id}' -t "$P0" 'printf "FLEET-PANE-TWO\n"; exec sleep 600')
P2=$(tm split-window -v -P -F '#{pane_id}' -t "$P1" 'exec sleep 600')
tm new-window -d -t agents -n zed "exec -a 'agents --pane asleep 0 claude main c9 -' sleep 600"
tm respawn-pane -k -t agents:zed "sh -c 'echo Asleep; exec sleep 600' -- agents --pane asleep 0 claude main c9 -"
P3=$(tm display -p -t agents:zed '#{pane_id}')
tm set -w -t agents:shop @project Shop \; set -w -t agents:zed @project Zed
tm set -p -t "$P0" @agent ram \; set -p -t "$P0" @busy 1 \; set -p -t "$P0" @state busy \; select-pane -t "$P0" -T '✳ Fix the login form'
tm set -p -t "$P1" @agent fox \; set -p -t "$P1" @state done \; select-pane -t "$P1" -T '✳ Write the tests'
tm set -p -t "$P2" @agent elk
tm set -p -t "$P3" @agent owl
tm select-pane -t "$P0"
# from here on tmux writes down every split that is brought in front, in order
tm set-hook -g after-select-pane "run-shell 'echo #{pane_id} >> $T/select.log'"

tm set-hook -g client-attached "run-shell 'echo attached >> $T/clients.log'"
tm set-hook -g client-detached "run-shell 'echo detached >> $T/clients.log'"

# In the page: 1. go to @fox by its row in the sidebar  2. put it to sleep with the row's own button
# 3. click with the mouse inside the terminal, on the left split (@ram's)  4. type Alt+W and Ctrl+C
# 5. wake the sleeper by its row  6. Sleep idle  7. the Status report  8. leave the fleet (tmux's
# own detach key) and come back with the button the app then shows
cat > "$T/click.js" <<'EOF'
(async () => {
  const wait = (ms) => new Promise((r) => setTimeout(r, ms));
  const row = (name) => [...document.querySelectorAll('.agent')].find((r) => r.textContent.includes(name));
  row('@fox').click();
  await wait(700);
  row('@fox').querySelector('.tools span').click();
  await wait(700);
  const screen = document.querySelector('.xterm-screen');
  const box = screen.getBoundingClientRect();
  const at = { clientX: box.left + box.width * 0.1, clientY: box.top + box.height * 0.3, bubbles: true, cancelable: true, button: 0 };
  screen.dispatchEvent(new MouseEvent('mousedown', { ...at, buttons: 1 }));
  screen.dispatchEvent(new MouseEvent('mouseup', { ...at, buttons: 0 }));
  await wait(700);
  // 4. keys typed in the terminal: Alt+W (the fleet's own key), then Ctrl+C (the interrupt)
  const input = document.querySelector('.xterm-helper-textarea');
  const key = (init) => input.dispatchEvent(new KeyboardEvent('keydown', { bubbles: true, cancelable: true, ...init }));
  key({ key: 'w', code: 'KeyW', keyCode: 87, altKey: true });
  await wait(400);
  key({ key: 'C', code: 'KeyC', keyCode: 67, ctrlKey: true, shiftKey: true });   // Copy: must interrupt nothing
  await wait(300);
  key({ key: 'c', code: 'KeyC', keyCode: 67, ctrlKey: true });
  await wait(500);
  row('@owl').querySelector('.tools span').click();
  await wait(700);
  document.getElementById('btn-sleep-all').click();
  await wait(700);
  document.querySelector('[data-report="status"]').click();
  await wait(900);
  window.acfSeen = { report: document.getElementById('report-text').textContent };
  const big = '\u{1F600}'.repeat(200001);       // 400002 characters here, 4 bytes each in the core
  const parts = splitForCore(big);
  window.acfSeen.split = {
    whole: parts.join('') === big, most: Math.max(...parts.map((p) => p.length)), limit: SEND_MAX,
    halves: parts.filter((p) => /[\uD800-\uDBFF]$/.test(p)).length,
  };
  document.getElementById('report-close').click();
  const keptRow = row('@ram');                  // nothing changes in the fleet for the next looks:
  await wait(2600);                             // the sidebar must not be built anew meanwhile
  window.acfSeen.rowKept = document.body.contains(keptRow);
  acf.ptyInput('\x02d');                       // C-b d: this window leaves the fleet
  await wait(1500);
  window.acfSeen.leftShown = !document.getElementById('overlay').hidden;
  document.getElementById('btn-reconnect').click();
})();
EOF

TERM_CMD="[\"tmux\",\"-L\",\"$SOCK\",\"attach\",\"-t\",\"agents\"]"
export APP T
if (( VIRTUAL )); then
  mkdir -p "$T/rt" && chmod 700 "$T/rt"
  env -u DISPLAY -u WAYLAND_DISPLAY HOME="$H" XDG_RUNTIME_DIR="$T/rt" XDG_CONFIG_HOME="$H/.config" KWIN_COMPOSE=Q \
      AGENTS_SOCK="$SOCK" ACF_DESKTOP_TERM_CMD="$TERM_CMD" timeout 90 dbus-run-session -- bash -c '
    kwin_wayland --virtual --no-lockscreen --no-global-shortcuts --socket acf-wl --width 1500 --height 900 > "$T/kwin.log" 2>&1 &
    kw=$!
    for _ in $(seq 1 50); do [[ -S "$XDG_RUNTIME_DIR/acf-wl" ]] && break; sleep 0.2; done
    WAYLAND_DISPLAY=acf-wl GDK_BACKEND=wayland WEBKIT_DISABLE_DMABUF_RENDERER=1 LIBGL_ALWAYS_SOFTWARE=1 \
      timeout 60 "$APP" --dump="$T/dump.json" --eval-file="$T/click.js" --quit-after=26000 > "$T/app.log" 2>&1
    rc=$?
    kill "$kw" 2>/dev/null; wait "$kw" 2>/dev/null
    exit $rc' > "$T/session.log" 2>&1
  rc=$?
else
  echo "  note: no kwin_wayland here: the app's window shows on this screen during the test"
  env HOME="$H" AGENTS_SOCK="$SOCK" ACF_DESKTOP_TERM_CMD="$TERM_CMD" \
    timeout 60 "$APP" --dump="$T/dump.json" --eval-file="$T/click.js" --quit-after=26000 > "$T/app.log" 2>&1
  rc=$?
fi

pass=0; fail=0
ok()  { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; [[ -z "${2:-}" ]] || printf '        %s\n' "${2:0:900}"; }
[[ $rc == 0 ]] && ok "the app started, ran and ended by itself" || bad "the app ended with status $rc" "$(tail -5 "$T/app.log")"
if [[ -s "$T/dump.json" ]]; then
  out=$(P0="$P0" P1="$P1" P2="$P2" P3="$P3" python3 - "$T/dump.json" <<'EOF'
import json, os, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
P0, P1, P2, P3 = (os.environ[k] for k in ("P0", "P1", "P2", "P3"))
checks = []
def check(name, cond, detail=""):
    checks.append(f"{'ok' if cond else 'FAIL'}\t{name}\t{'' if cond else detail}")
text = "\n".join(d["lines"])
state = d.get("state") or {}
tree = state.get("tree") or []
client = state.get("client") or {}
seen = d.get("seen") or {}
panes = {p["paneId"]: p for t in tree for p in t["panes"]}
def pane(i): return panes.get(i, {})
check("the terminal shows the fleet (both splits of the tab in front)", "FLEET-PANE-ONE" in text and "FLEET-PANE-TWO" in text, text[:300])
check("the terminal has a real size", d["cols"] > 40 and d["rows"] > 10, f"{d['cols']}x{d['rows']}")
check("the sidebar lists the tabs by project name, in tab order", [t["name"] for t in tree] == ["Shop", "Zed"], str([t["name"] for t in tree]))
check("the sidebar has a row for every split, the plain terminal too", d.get("sidebarRows") == 4, str(d.get("sidebarRows")))
check("@ram is working, with its title and its header from afc-bar", pane(P0).get("state") == "working" and pane(P0).get("title") == "Fix the login form" and pane(P0).get("header") == "[C / main] [C5-Opu H] [T:82k 8% $1.06]", str(pane(P0)))
check("@fox is done; the plain terminal is no agent; the sleeper is asleep", pane(P1).get("state") == "done" and pane(P2).get("isAgent") is False and pane(P3).get("state") == "asleep" and pane(P3).get("isAgent") is True, str([pane(P1), pane(P2), pane(P3)]))
check("the foot counts agents by state", d["counts"] == "1 working · 0 waiting · 1 at rest · 1 asleep", d["counts"])
check("the foot shows the figures of the fleet's bottom bar", d["mem"] == "C:19%  R:57%  F:3 C:3% 1.2G/10G", d["mem"])
check("a mouse click inside the terminal reached tmux: the split under it is in front", client.get("paneId") == P0 and client.get("session") == "agents", str(client))
check("the bar on top names the tab and agent in front", d["crumb"].startswith("Shop") and "@ram" in d["crumb"], d["crumb"])
check("the Status report shows what the fleet answered", "2 tabs, fleet memory" in seen.get("report", ""), str(seen.get("report")))
split = seen.get("split") or {}
check("a long paste goes to the core in pieces it takes, no character cut in two", split.get("whole") is True and split.get("halves") == 0 and 0 < split.get("most", 0) <= split.get("limit", 0) and split.get("limit", 0) * 3 <= 1048576, str(split))
check("a look at an unchanged fleet leaves the sidebar's rows in place", seen.get("rowKept") is True, str(seen))
check("after the window left the fleet the app said so", seen.get("leftShown") is True, str(seen))
check("the app's button brought the window back to the fleet", d["exited"] is False and d.get("left") is False and bool(client), f"exited={d['exited']} left={d.get('left')} client={client}")
print("\n".join(checks))
EOF
  )
  while IFS=$'\t' read -r verdict name detail; do
    [[ "$verdict" == ok ]] && ok "$name" || bad "$name" "$detail"
  done <<< "$out"
else
  bad "the app wrote no dump of what it shows" "$(tail -5 "$T/app.log")"
fi
grep -qx -- "--sleep $P1" "$T/agents.log" 2>/dev/null && ok "the row's sleep button ran: agents --sleep <that pane>" \
  || bad "agents --sleep was not asked for @fox's pane" "$(cat "$T/agents.log" 2>/dev/null | tr '\n' '|')"
for want in "--wake $P3" "--sleep all" "--status"; do
  grep -qx -- "$want" "$T/agents.log" 2>/dev/null && ok "the app asked the fleet: agents $want" || bad "agents $want was never asked" "$(tr '\n' '|' < "$T/agents.log" 2>/dev/null)"
done
[[ "$(head -3 "$T/clients.log" 2>/dev/null | tr '\n' ' ')" == "attached detached attached " ]] && ok "tmux saw the window attach, leave, and attach again" \
  || bad "tmux did not see attach, detach, attach" "$(tr '\n' ' ' < "$T/clients.log" 2>/dev/null)"
[[ "$(tr '\n' ' ' < "$T/select.log" 2>/dev/null)" == "$P1 $P0 " ]] && ok "tmux brought in front: @fox (the sidebar's click), then @ram (the mouse click)" \
  || bad "the splits brought in front were not @fox then @ram" "$(tr '\n' ' ' < "$T/select.log" 2>/dev/null)"
grep -qx GOT-ALT-W "$T/keys.log" 2>/dev/null && ok "Alt+W reaches the fleet as the key its terminal config sends" \
  || bad "Alt+W did not arrive as the fleet's key" "$(cat "$T/keys.log" 2>/dev/null | tr '\n' '|')"
[[ $(grep -cx GOT-INT "$T/keys.log" 2>/dev/null) == 1 ]] && ok "Ctrl+C interrupts the program in the split in front; Ctrl+Shift+C (Copy) interrupts nothing" \
  || bad "not exactly one interrupt reached the split in front" "$(cat "$T/keys.log" 2>/dev/null | tr '\n' '|')"
junk=0; for p in "$P0" "$P1" "$P2"; do tm capture-pane -p -t "$p" | grep -q '\[<[0-9]' && junk=1; done
(( junk == 0 )) && ok "no mouse report was typed into a split as text" || bad "a mouse report landed in a split as text"
[[ -z "$(tm list-clients 2>/dev/null)" ]] && ok "the app left the fleet when it ended (no client stays attached)" || bad "a client is still attached after the app ended"
tm has-session -t agents 2>/dev/null && ok "the fleet itself keeps running" || bad "the fleet's session is gone"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
