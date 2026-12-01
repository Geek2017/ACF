#!/usr/bin/env bash
# test-tab-drag.sh: end-to-end PTY + unit tests for status-bar tab drag-to-reorder
# (bin/afc-move tab + tmux/tmux.conf MouseDrag1Status / C- / S- bindings).
# Uses an isolated tmux server; never touches the live fleet.
set -euo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
TM="${AFC_TMUX:-$([[ -x "$HOME/.local/bin/tmux" ]] && echo "$HOME/.local/bin/tmux" || command -v tmux)}"
MOVE="$HERE/bin/afc-move"
CONF="$HERE/tmux/tmux.conf"

bash -n "$MOVE"

python3 - "$TM" "$MOVE" "$CONF" <<'PY'
import os, sys, pty, fcntl, termios, struct, subprocess, time, select, tempfile

TM, MOVE, CONF = sys.argv[1], sys.argv[2], sys.argv[3]
sock = f"afc-tabdrag-{os.getpid()}"
passed = 0
failed = 0

def ok(msg):
    global passed
    passed += 1
    print(f"  ok    {msg}")

def fail(msg, detail=""):
    global failed
    failed += 1
    print(f"  FAIL  {msg}" + (f" ({detail})" if detail else ""))

def check(msg, actual, expected):
    if actual == expected:
        ok(msg)
    else:
        fail(msg, f"got={actual!r} want={expected!r}")

def tm(*args):
    env = dict(os.environ)
    env.pop("TMUX", None)
    return subprocess.run([TM, "-L", sock, *args], capture_output=True, text=True, env=env)

def order(sess="agents"):
    r = tm("list-windows", "-t", sess, "-F", "#{window_index}:#{window_name}")
    return " ".join(r.stdout.strip().splitlines())

def active(sess="agents"):
    return tm("display-message", "-p", "-t", sess, "#{window_index}:#{window_name}").stdout.strip()

def opt(name, sess="agents"):
    return tm("show-options", "-qv", "-t", sess, name).stdout.strip()

def wait_order(want, sess="agents", timeout=2.0):
    end = time.time() + timeout
    while time.time() < end:
        cur = order(sess)
        if cur == want:
            return cur
        time.sleep(0.05)
    return order(sess)

tmpdir = tempfile.mkdtemp(prefix="afc-tabdrag-")
move_link = os.path.join(tmpdir, "afc-move")
os.symlink(MOVE, move_link)
tmpconf_path = os.path.join(tmpdir, "tmux.conf")
try:
    # Point ~/.local/bin/afc-move to the symlinked repo copy (no spaces/$$), disable heavy status cmds
    txt = open(CONF, encoding="utf-8").read()
    txt = txt.replace("~/.local/bin/afc-move", move_link)
    txt = txt.replace("#(~/.local/bin/afc-bar --machine)", "M")
    txt = txt.replace("#(~/.local/bin/afc-bar", "#(true")
    txt = txt.replace("~/.local/bin/afc-collab", "true")
    txt = txt.replace("~/.local/bin/afc-reflow", "true")
    with open(tmpconf_path, "w", encoding="utf-8") as f:
        f.write(txt)

    # Boot isolated tmux server with real tmux.conf
    r = tm("-f", tmpconf_path, "new-session", "-d", "-x", "140", "-y", "24", "-s", "agents", "-n", "Tab1", "sleep 60")
    assert r.returncode == 0, f"tmux start failed: {r.stderr}"
    tm("new-window", "-t", "agents", "-n", "Tab2", "sleep 60")
    tm("new-window", "-t", "agents", "-n", "Tab3", "sleep 60")
    tm("new-window", "-t", "agents", "-n", "Tab4", "sleep 60")
    tm("new-window", "-t", "agents", "-n", "Tab5", "sleep 60")
    tm("set", "-w", "-t", "agents:2", "@project", "proj-two")
    tm("select-window", "-t", "agents:1")
    sock_path = tm("display-message", "-p", "#{socket_path}").stdout.strip()

    check("initial tab order", order(), "1:Tab1 2:Tab2 3:Tab3 4:Tab4 5:Tab5")

    # Attach real PTY client so tmux renders status ranges and processes SGR mouse events
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 140, 0, 0))
    def child_setup():
        os.setsid()
        fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
    env = dict(os.environ, TERM="xterm-256color")
    env.pop("TMUX", None)
    proc = subprocess.Popen(
        [TM, "-L", sock, "attach", "-t", "agents"],
        stdin=slave, stdout=slave, stderr=slave, preexec_fn=child_setup, env=env, close_fds=True
    )
    os.close(slave)

    def drain(t=0.15):
        end = time.time() + t
        while time.time() < end:
            if select.select([master], [], [], 0.03)[0]:
                try: os.read(master, 65536)
                except OSError: break

    def drain_now():
        while select.select([master], [], [], 0)[0]:
            try: os.read(master, 65536)
            except OSError: break

    def wait_order_pty(want, sess="agents", timeout=2.0):
        end = time.time() + timeout
        while time.time() < end:
            drain_now()
            cur = order(sess)
            if cur == want:
                drain(0.08)
                return cur
            time.sleep(0.04)
        drain_now()
        return order(sess)

    def sgr(b, x, y, up=False):
        drain_now()
        os.write(master, f"\x1b[<{b};{x};{y}{'m' if up else 'M'}".encode())
        time.sleep(0.06)
        drain_now()

    drain(0.6)
    # Row 24 is status bar.
    # status-left: " ACF  |" -> 7 cols (1..7)
    # Each tab " N TabN |" is 9 cols (last tab " 5 Tab5 " is 8 cols):
    #   Tab1: 8..16 (mid 12)
    #   Tab2: 17..25 (mid 21)
    #   Tab3: 26..34 (mid 30)
    #   Tab4: 35..43 (mid 39)
    #   Tab5: 44..51 (mid 48)
    X = {1: 12, 2: 21, 3: 30, 4: 39, 5: 48}
    ROW = 24

    # 1. Plain click on Tab3 (no drag): selects Tab3, order unchanged, @drag_win and @drag_blink empty
    sgr(0, X[3], ROW)
    sgr(0, X[3], ROW, up=True)
    drain(0.25)
    check("plain click selects tab without reordering", (active(), order()), ("3:Tab3", "1:Tab1 2:Tab2 3:Tab3 4:Tab4 5:Tab5"))
    check("plain click leaves @drag_win and @drag_blink empty", (opt("@drag_win"), opt("@drag_blink")), ("", ""))

    # 1b. Press & hold on Tab3 (ready to drag, no movement yet) -> blinks 1 <-> 2, then clears on release
    sgr(0, X[3], ROW)
    seen_blinks = set()
    t_end = time.time() + 0.9
    while time.time() < t_end:
        drain_now()
        v = opt("@drag_blink")
        if v:
            seen_blinks.add(v)
        if seen_blinks >= {"1", "2"}:
            break
        time.sleep(0.05)
    check("press-and-hold pulses ready-to-drag blink (1 and 2)", seen_blinks >= {"1", "2"}, True)
    sgr(0, X[3], ROW, up=True)
    drain(0.3)
    check("release after hold clears @drag_blink cleanly", opt("@drag_blink"), "")

    # 2. Plain drag Tab2 -> Tab4: slides right to 1:Tab1 2:Tab3 3:Tab4 4:Tab2 5:Tab5
    sgr(0, X[2], ROW)
    sgr(32, X[3], ROW)
    drain(0.15)
    check("dragging sets @drag_win highlight", bool(opt("@drag_win")), True)
    sgr(32, X[4], ROW)
    sgr(0, X[4], ROW, up=True)
    got = wait_order_pty("1:Tab1 2:Tab3 3:Tab4 4:Tab2 5:Tab5")
    check("plain drag right slides Tab2 to slot 4", got, "1:Tab1 2:Tab3 3:Tab4 4:Tab2 5:Tab5")
    check("dragged tab stays active at slot 4", active(), "4:Tab2")
    check("@project option stays on moved Tab2", tm("show-options", "-wqv", "-t", "agents:4", "@project").stdout.strip(), "proj-two")
    check("@drag_win cleared after drop", opt("@drag_win"), "")

    # 3. Ctrl+drag Tab2 (now slot 4) -> slot 1 (Tab1): slides left to slot 1
    sgr(16, X[4], ROW)
    sgr(48, X[2], ROW)
    sgr(48, X[1], ROW)
    sgr(16, X[1], ROW, up=True)
    got = wait_order_pty("1:Tab2 2:Tab1 3:Tab3 4:Tab4 5:Tab5")
    check("Ctrl+drag left slides Tab2 to slot 1", got, "1:Tab2 2:Tab1 3:Tab3 4:Tab4 5:Tab5")
    check("Ctrl+drag keeps Tab2 active at slot 1", active(), "1:Tab2")

    # 4. Shift+drag Tab1 (slot 2) -> slot 5 (Tab5): works for terminals forwarding Shift+mouse
    sgr(4, X[2], ROW)
    sgr(36, X[4], ROW)
    sgr(36, X[5], ROW)
    sgr(4, X[5], ROW, up=True)
    got = wait_order_pty("1:Tab2 2:Tab3 3:Tab4 4:Tab5 5:Tab1")
    check("Shift+drag right slides Tab1 to slot 5", got, "1:Tab2 2:Tab3 3:Tab4 4:Tab5 5:Tab1")

    # 5. Ctrl+press then release Ctrl mid-drag -> drop on slot 2
    sgr(16, X[5], ROW)
    sgr(48, X[3], ROW)
    sgr(32, X[2], ROW)
    sgr(0, X[2], ROW, up=True)
    got = wait_order_pty("1:Tab2 2:Tab1 3:Tab3 4:Tab4 5:Tab5")
    check("releasing Ctrl mid-drag still completes drop", got, "1:Tab2 2:Tab1 3:Tab3 4:Tab4 5:Tab5")

    # 6. Drag onto empty space to right of tabs (StatusDefault, x=80) -> moves to last slot
    sgr(0, X[1], ROW)
    sgr(32, X[3], ROW)
    sgr(32, 80, ROW)
    sgr(0, 80, ROW, up=True)
    got = wait_order_pty("1:Tab1 2:Tab3 3:Tab4 4:Tab5 5:Tab2")
    check("drop on empty status bar moves tab to last slot", got, "1:Tab1 2:Tab3 3:Tab4 4:Tab5 5:Tab2")

    # 7. Drag onto ACF badge (acf_menu, x=3) -> moves to first slot
    sgr(0, X[5], ROW)
    sgr(32, X[2], ROW)
    sgr(32, 3, ROW)
    sgr(0, 3, ROW, up=True)
    got = wait_order_pty("1:Tab2 2:Tab1 3:Tab3 4:Tab4 5:Tab5")
    check("drop on ACF badge moves tab to first slot", got, "1:Tab2 2:Tab1 3:Tab3 4:Tab4 5:Tab5")

    # 8. Drag onto same tab (micro-twitch) -> no-op
    sgr(0, X[3], ROW)
    sgr(32, X[3] + 1, ROW)
    sgr(0, X[3] + 1, ROW, up=True)
    drain(0.2)
    check("micro-drag within same tab does not reorder", order(), "1:Tab2 2:Tab1 3:Tab3 4:Tab4 5:Tab5")

    # 9. Drag tab up onto pane -> cancels drag cleanly
    sgr(0, X[3], ROW)
    sgr(32, X[3], 15)
    sgr(32, X[3], 10)
    sgr(0, X[3], 10, up=True)
    drain(0.2)
    check("drop onto pane cancels drag cleanly", (order(), opt("@drag_win")), ("1:Tab2 2:Tab1 3:Tab3 4:Tab4 5:Tab5", ""))

    # 10. Drag starting off a status button (ACF badge -> Tab3) -> does not reorder
    sgr(16, 3, ROW)
    sgr(48, X[3], ROW)
    sgr(16, X[3], ROW, up=True)
    drain(0.2)
    check("drag starting on ACF button does not reorder", (order(), opt("@drag_win")), ("1:Tab2 2:Tab1 3:Tab3 4:Tab4 5:Tab5", ""))

    # 10. Boundary & failure tests for afc-move tab CLI directly (non-contiguous indices + invalid args)
    tm("set", "-g", "renumber-windows", "off")
    tm("new-session", "-d", "-s", "gaps", "-n", "G1", "sleep 60")
    tm("new-window", "-t", "gaps:3", "-n", "G3", "sleep 60")
    tm("new-window", "-t", "gaps:7", "-n", "G7", "sleep 60")
    w_g1 = tm("display-message", "-p", "-t", "gaps:1", "#{window_id}").stdout.strip()
    w_g7 = tm("display-message", "-p", "-t", "gaps:7", "#{window_id}").stdout.strip()
    r = subprocess.run([MOVE, "tab", sock_path, "gaps", w_g1, w_g7], capture_output=True, text=True)
    check("non-contiguous window indices slide cleanly", (r.returncode, order("gaps")), (0, "1:G3 3:G7 7:G1"))

    r_bad = subprocess.run([MOVE, "tab", sock_path, "gaps", w_g1, "bogus"], capture_output=True, text=True)
    check("invalid dst exits non-zero with message", r_bad.returncode != 0 and "invalid target" in r_bad.stderr, True)

    r_nosess = subprocess.run([MOVE, "tab", sock_path, "", w_g1, "first"], capture_output=True, text=True)
    check("missing session exits non-zero", r_nosess.returncode != 0, True)

    r_empty = subprocess.run([MOVE, "tab", sock_path, "gaps", "", "first"], capture_output=True, text=True)
    check("empty src window is safe no-op", r_empty.returncode, 0)

    proc.terminate()
    try: proc.wait(timeout=3)
    except subprocess.TimeoutExpired: proc.kill()
    os.close(master)
finally:
    tm("kill-server")
    import shutil
    shutil.rmtree(tmpdir, ignore_errors=True)

print(f"\n{passed} passed, {failed} failed")
sys.exit(0 if failed == 0 else 1)
PY
