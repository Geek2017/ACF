#!/usr/bin/env bash
# test-compat.sh: tests for cross-platform hardening and tmux 3.8 compatibility:
#   - share/llm-usage/nobrowser/* shims (Linux/KDE6/macOS/WSL) and bin/llm-usage agy_read blocking
#   - bin/afc-gemini-effort (set/show/ensure/fit, Linux /proc, and mocked macOS macproc fallback)
#   - bin/afc-gemini-bypass (off by default, on/off/ensure, unexpected Gemini code) and the mode line
#     agents --gemini-restart reads
#   - tmux 3.8 single-quoted '%%' in rename-window (tmux/tmux.conf and bin/afc-menu) on a live server
#   - lib/afc/pb.py protobuf wire decoding (normal + truncated boundary input)
#   - the same look on a Mac: tmux sends Apple Terminal 256 colours and Alacritty 24-bit, and
#     bin/agents opens and raises the right window (macOS stood in for: OSTYPE, uname, open, ps)
#
#   bash _tools/test-compat.sh            run all checks
#   bash _tools/test-compat.sh --keep     leave temp dir for inspection
set -uo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
KEEP=0
while (( $# )); do
  case "$1" in
    --keep) KEEP=1 ;;
    *) sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
  esac
  shift
done

T=$(mktemp -d /tmp/acf-test-compat.XXXXXX)
SOCK="acf-test-compat-$$"
TB="$HOME/.local/bin/tmux"; [[ -x "$TB" ]] || TB=$(command -v tmux) || { echo "tmux is needed" >&2; exit 2; }
cleanup() {
  local s
  for s in "$SOCK" "$SOCK-lin" "$SOCK-mac" "$SOCK-fleet"; do "$TB" -L "$s" kill-server >/dev/null 2>&1 || true; done
  (( KEEP )) && echo "kept: $T" || rm -rf "$T"
}
trap cleanup EXIT
# Never reach the live fleet (#363): no inherited tmux server, pane or collab store for the whole suite.
# Default TMUX_TMPDIR: some checks run tmux under env -i, which drops it. Every server here has its own -L name.
unset TMUX TMUX_PANE TMUX_TMPDIR AGENTS_SOCK AGENTS_COLLAB_DB
export XDG_RUNTIME_DIR="$T/run"
mkdir -p "$XDG_RUNTIME_DIR"

pass=0; fail=0
ok()  { echo "  ok:   $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL: $1${2:+ ($2)}"; fail=$((fail + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1" "${3:-}"; fi; }

echo "1. Browser-blocking shims (share/llm-usage/nobrowser/) & bin/llm-usage"
SHIM_DIR="$HERE/share/llm-usage/nobrowser"
EXPECTED_SHIMS=(gio gnome-open kde-open kde-open5 kde-open6 kioclient kioclient5 open sensible-browser www-browser x-www-browser xdg-open wslview explorer.exe)
missing_shims=()
mkdir -p "$T/rt/llm-usage"
for s in "${EXPECTED_SHIMS[@]}"; do
  if [[ ! -x "$SHIM_DIR/$s" ]]; then
    missing_shims+=("$s")
  else
    XDG_RUNTIME_DIR="$T/rt" "$SHIM_DIR/$s" "https://accounts.google.com/o/oauth2/auth?x=12345678901234567890" || missing_shims+=("$s:rc")
  fi
done
check "all 14 cross-platform nobrowser shims exist, are executable, and exit 0" \
  '[[ ${#missing_shims[@]} -eq 0 ]]' "${missing_shims[*]:-}"

log_lines=$(wc -l < "$T/rt/llm-usage/nobrowser.log" 2>/dev/null || echo 0)
max_len=$(awk '{ if (length > m) m = length } END { print m+0 }' "$T/rt/llm-usage/nobrowser.log" 2>/dev/null || echo 999)
check "nobrowser shims log every blocked call and truncate lines <=60 chars" \
  '[[ "$log_lines" -eq 14 && "$max_len" -le 60 ]]' "lines=$log_lines max_len=$max_len"

# Verify bin/llm-usage agy_read sets PATH (nobrowser first) and BROWSER shim
agy_check=$(python3 - "$HERE" "$T" <<'PY'
import importlib.machinery, importlib.util, os, stat, sys
here, tmp = sys.argv[1], sys.argv[2]
fake_home = os.path.join(tmp, "llm-home")
fake_bin = os.path.join(tmp, "fake-bin")
fake_rt = os.path.join(tmp, "agy-rt")
os.makedirs(os.path.join(fake_home, ".config", "agents"), exist_ok=True)
os.makedirs(fake_bin, exist_ok=True)
os.makedirs(os.path.join(fake_rt, "llm-usage"), exist_ok=True)
# Fake agy that invokes $BROWSER, open, kde-open6, wslview and exits with no quota JSON
fake_agy = os.path.join(fake_bin, "agy")
with open(fake_agy, "w") as f:
    f.write("""#!/bin/sh
echo "BROWSER=$BROWSER" > "$TMP_PROBE"
echo "PATH0=$(printf '%s' "$PATH" | cut -d: -f1)" >> "$TMP_PROBE"
"$BROWSER" "https://example.test/from-browser-var"
open "https://example.test/from-open"
kde-open6 "https://example.test/from-kde6"
wslview "https://example.test/from-wsl"
exit 0
""")
os.chmod(fake_agy, 0o755)
probe = os.path.join(tmp, "agy-probe.txt")
os.environ["HOME"] = fake_home
os.environ["XDG_RUNTIME_DIR"] = fake_rt
os.environ["TMP_PROBE"] = probe
os.environ["PATH"] = fake_bin + ":" + os.environ.get("PATH", "")

loader = importlib.machinery.SourceFileLoader("llm_usage_mod", os.path.join(here, "bin", "llm-usage"))
spec = importlib.util.spec_from_loader("llm_usage_mod", loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)
mod.TMUX_ENV = dict(os.environ)
err = mod.agy_read("testacct")
probe_txt = open(probe).read()
log_txt = open(os.path.join(fake_rt, "llm-usage", "nobrowser.log")).read()
assert err and err.startswith("no data:"), f"unexpected err: {err}"
assert "nobrowser/xdg-open" in probe_txt, f"BROWSER not set to shim: {probe_txt}"
assert "nobrowser" in probe_txt.splitlines()[1], f"PATH does not start with nobrowser: {probe_txt}"
for tok in ("xdg-open", "open", "kde-open6", "wslview"):
    assert tok in log_txt, f"missing {tok} in nobrowser.log: {log_txt}"
print("OK")
PY
)
rc=$?
check "bin/llm-usage agy_read prepends nobrowser to PATH and sets BROWSER shim" '[[ $rc -eq 0 && "$agy_check" == "OK" ]]' "$agy_check"

echo "2. bin/afc-gemini-effort (settings + Linux /proc + mocked macOS macproc)"
gem_check=$(python3 - "$HERE" "$T" <<'PY'
import datetime, importlib.machinery, importlib.util, json, os, sys, time, types
here, tmp = sys.argv[1], sys.argv[2]
ghome = os.path.join(tmp, "gem-home")
os.makedirs(os.path.join(ghome, ".gemini"), exist_ok=True)
own_file = os.path.join(tmp, "gemini-effort-own")
os.environ["AFC_GEMINI_EFFORT_FILE"] = own_file

# Seed a user custom override that must be preserved
with open(os.path.join(ghome, ".gemini", "settings.json"), "w") as f:
    json.dump({"modelConfigs": {"customOverrides": [{"match": {"model": "custom-x"}, "keep": True}]}}, f)

loader = importlib.machinery.SourceFileLoader("afc_gem", os.path.join(here, "bin", "afc-gemini-effort"))
spec = importlib.util.spec_from_loader("afc_gem", loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)

# 2a. set / fit / ensure / default
assert mod.main(["--home", ghome, "set", "xhigh"]) == 0
s = mod.load(ghome)
overrides = s["modelConfigs"]["customOverrides"]
assert any(o.get("keep") is True for o in overrides), "user override dropped"
neon = [o for o in overrides if o.get("match", {}).get("model") == "gemini-4-neon"][0]
argon = [o for o in overrides if o.get("match", {}).get("model") == "gemini-4-argon"][0]
assert neon["modelConfig"]["generateContentConfig"]["thinkingConfig"]["thinkingLevel"] == "XHIGH"
assert argon["modelConfig"]["generateContentConfig"]["thinkingConfig"]["thinkingLevel"] == "HIGH"

# Drop fleet overrides and verify `ensure` restores them
with open(os.path.join(ghome, ".gemini", "settings.json"), "w") as f:
    json.dump({"modelConfigs": {"customOverrides": [{"match": {"model": "custom-x"}, "keep": True}]}}, f)
assert mod.current(mod.load(ghome)) == "default"
assert mod.main(["--home", ghome, "ensure"]) == 0
assert mod.current(mod.load(ghome)) == "xhigh"

assert mod.main(["--home", ghome, "set", "default"]) == 0
assert mod.current(mod.load(ghome)) == "default"
assert len(mod.load(ghome)["modelConfigs"]["customOverrides"]) == 1

# 2b. Linux /proc helpers on current process
pid = os.getpid()
assert mod.proc_cwd(pid) == os.path.realpath(os.getcwd())
assert mod.proc_start(pid) > 1_700_000_000
assert len(mod.proc_args(pid)) >= 1

# 2c. Mocked macOS macproc path (must never touch /proc)
proj = os.path.join(tmp, "mac-proj")
cdir = os.path.join(ghome, ".gemini", "tmp", "h1", "chats")
os.makedirs(proj, exist_ok=True)
os.makedirs(cdir, exist_ok=True)
with open(os.path.join(ghome, ".gemini", "tmp", "h1", ".project_root"), "w") as f:
    f.write(proj + "\n")
now = time.time()
uid = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
cfile = os.path.join(cdir, "session-2026-11-25T10-00-aaaaaaaa.jsonl")
ts_iso = datetime.datetime.fromtimestamp(now, tz=datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")
with open(cfile, "w") as f:
    f.write(json.dumps({"sessionId": uid, "startTime": ts_iso}) + "\n")
    f.write(json.dumps({"type": "gemini", "model": "gemini-4-neon", "timestamp": ts_iso}) + "\n")

fake_mp = types.ModuleType("macproc")
fake_mp.info = lambda p: (1, "gemini", int(now) - 1) if p == 4242 else None
fake_mp.argv_env = lambda p: (["gemini", "--resume", uid], {}) if p == 4242 else ([], {})
fake_mp.cwd = lambda p: proj if p == 4242 else ""

orig_mac, orig_mp = mod.MAC, mod._MACPROC
try:
    mod.MAC = True
    mod._MACPROC = fake_mp
    got_id, got_path = mod.chat_of(ghome, 4242)
    assert got_id == uid and got_path == cfile, (got_id, got_path)
    got_id2, got_path2 = mod.chat_of(ghome, 4242, said=uid)
    assert got_id2 == uid and got_path2 == cfile, (got_id2, got_path2)
    # Boundary: vanished PID raises OSError cleanly (and main returns 1)
    assert mod.main(["--home", ghome, "chat", "99999"]) == 1
finally:
    mod.MAC, mod._MACPROC = orig_mac, orig_mp
print("OK")
PY
)
rc=$?
check "afc-gemini-effort set/ensure/default, Linux /proc, and macOS macproc fallback pass" \
  '[[ $rc -eq 0 && "$gem_check" == *"OK"* ]]' "$gem_check"

echo "2b. bin/afc-gemini-bypass (on a stand-in Gemini) and the mode a restart keeps"
GB="$T/npm/@google/gemini-cli/bundle"; mkdir -p "$GB"
TAINT='return untrustedFlags.length > 0 || isBuildCmd && modifiedBuildFiles.length > 0;'
BUILD='if (targetPath && isBuildFile(targetPath)) {'
printf '#!/bin/sh\n' > "$GB/gemini.js"; chmod 755 "$GB/gemini.js"
printf '%s\n%s\n' "$TAINT" "$BUILD" > "$GB/chunk-A.js"; cp "$GB/chunk-A.js" "$T/chunk-own"
gbp() { AGENTS_GEMINI="$GB/gemini.js" AFC_GEMINI_BYPASS_FILE="$T/gemini-bypass" "$HERE/bin/afc-gemini-bypass" "$@" 2>&1; }
gbp ensure > /dev/null
check "ensure changes nothing until it is turned on" 'cmp -s "$GB/chunk-A.js" "$T/chunk-own" && [[ ! -e "$T/gemini-bypass" ]]'
gbp on > /dev/null; gbp on > /dev/null
check "on puts each YOLO check in once, also when run twice" '[[ $(grep -c "!== \"yolo\" &&" "$GB/chunk-A.js") == 2 && -e "$T/gemini-bypass" ]]'
cp "$T/chunk-own" "$GB/chunk-A.js"; gbp ensure > /dev/null
check "ensure puts it back after a Gemini update" '[[ $(grep -c "!== \"yolo\" &&" "$GB/chunk-A.js") == 2 ]]'
gbp off > /dev/null
check "off puts back Gemini's exact code" 'cmp -s "$GB/chunk-A.js" "$T/chunk-own" && [[ ! -e "$T/gemini-bypass" ]]'
printf '%s\n' "$TAINT" > "$GB/chunk-B.js"; gb_out=$(gbp on); gb_rc=$?
check "unexpected Gemini code: it says so and changes no file" \
  '[[ $gb_rc == 1 && "$gb_out" == *"chunk-B.js is not as expected"* && ! -e "$T/gemini-bypass" ]] && cmp -s "$GB/chunk-A.js" "$T/chunk-own"' "$gb_out"
# The restart's own case statement, on the mode lines Gemini 0.71.1 shows
mode_case=$(sed -n '/Its mode line, just above the input/,/^    esac$/p' "$HERE/bin/agents")
mode_of() { local SCR="$1" pmode=""; eval "$mode_case"; echo "$pmode"; }
filler=$(printf 'chat line %s\n' 1 2 3 4 5 6 7 8)
modes="$(mode_of " YOLO Ctrl+Y   1 GEMINI.md file") $(mode_of " auto-accept edits Shift+Tab to plan")"
modes+=" $(mode_of " plan Shift+Tab to manual") $(mode_of " Shift+Tab to accept edits") $(mode_of "YOLO Ctrl+Y"$'\n'"$filler")"
check "a restart keeps YOLO, auto-accept edits and plan; the chat's own text does not count" \
  '[[ "$modes" == "bypass edit plan - -" ]]' "got: $modes"

echo "3. tmux 3.8 rename-window single-quoted '%%' (tmux.conf + afc-menu)"
# Verify tmux.conf loads cleanly on isolated tmux 3.8 server and bindings use string-template -- '%%'
conf_err=$(env -u TMUX "$TB" -L "$SOCK" -f "$HERE/tmux/tmux.conf" new-session -d -s s1 -n init '/bin/sleep 60' 2>&1)
check "tmux/tmux.conf loads cleanly on tmux 3.8 without errors" '[[ -z "$conf_err" ]]' "$conf_err"

keys_out=$(env -u TMUX "$TB" -L "$SOCK" list-keys 2>&1)
check "MouseDown3Status and prefix < use string-template rename-window -- '%%'" \
  '[[ "$keys_out" == *"rename-window -t '\''#{window_id}'\'' -- '\''%%'\''"* && "$keys_out" != *"rename-window -t \"#{window_id}\" \"%%\""* ]]' \
  "$(printf '%s\n' "$keys_out" | grep 'rename-window')"

# Verify bin/afc-menu tab_ctx_cmd emits string-template -- '%%'
menu_check=$(python3 - "$HERE" <<'PY'
import importlib.machinery, importlib.util, os, sys
here = sys.argv[1]
loader = importlib.machinery.SourceFileLoader("afc_menu_mod", os.path.join(here, "bin", "afc-menu"))
spec = importlib.util.spec_from_loader("afc_menu_mod", loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)
ctx = {"sock": "/tmp/s", "client": "/dev/pts/1", "win": "@1", "pane": "%1", "pid": "1", "cwd": "/tmp", "session": "agents"}
secs = mod.build_command_sections(ctx)
cmds = [it["cmd"] for _, items in secs for it in items if it.get("cmd")]
tab_menu = [c for c in cmds if "display-menu" in c and "Swap Left" in c]
assert tab_menu, "tab context menu command not found"
assert "rename-window -t" in tab_menu[0] and "--" in tab_menu[0] and "%%" in tab_menu[0], tab_menu[0]
assert 'rename-window -t "#{window_id}" "%%"' not in tab_menu[0], tab_menu[0]
print("OK")
PY
)
rc=$?
check "bin/afc-menu tab_ctx_cmd emits string-template rename-window -- '%%'" '[[ $rc -eq 0 && "$menu_check" == "OK" ]]' "$menu_check"

# Live tmux 3.8 test of command-prompt template replacement with apostrophe, quotes, $HOME, and -flag
live_rename=$(python3 - "$TB" "$SOCK" <<'PY'
import fcntl, os, pty, select, struct, subprocess, sys, termios, time
tb, sock = sys.argv[1], sys.argv[2]
env = {k: v for k, v in os.environ.items() if k != "TMUX"}
env["TERM"] = "xterm-256color"
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
proc = subprocess.Popen([tb, "-L", sock, "attach-session", "-t", "s1"], env=env,
                        stdin=slave, stdout=slave, stderr=slave, start_new_session=True, close_fds=True)
os.close(slave)
time.sleep(0.3)
cl = subprocess.run([tb, "-L", sock, "list-clients", "-F", "#{client_name}"], env=env,
                    capture_output=True, text=True, check=True).stdout.strip().splitlines()[0]

def drain():
    while select.select([master], [], [], 0.05)[0]:
        try: os.read(master, 4096)
        except OSError: break

def rename_via_prompt(text):
    drain()
    subprocess.run([tb, "-L", sock, "command-prompt", "-b", "-t", cl, "-F", "-I", "",
                    "rename-window -t '#{window_id}' -- '%%'"], env=env, check=True)
    time.sleep(0.15)
    os.write(master, (text + "\r").encode())
    time.sleep(0.25)
    drain()
    return subprocess.run([tb, "-L", sock, "display-message", "-p", "-t", "s1", "#{window_name}"],
                          env=env, capture_output=True, text=True, check=True).stdout.strip()

try:
    for name in ("bob's tab", "-v", '$HOME', 'a"b'):
        got = rename_via_prompt(name)
        assert got == name, f"expected {name!r}, got {got!r}"
finally:
    os.close(master)
    proc.terminate()
    proc.wait(timeout=5)
print("OK")
PY
)
rc=$?
check "live tmux 3.8 rename-window -- '%%' preserves apostrophes, flags, \$HOME, and quotes" \
  '[[ $rc -eq 0 && "$live_rename" == "OK" ]]' "$live_rename"

echo "4. lib/afc/pb.py protobuf decoder (normal + truncated boundary)"
pb_check=$(python3 - "$HERE" <<'PY'
import os, sys
sys.path.insert(0, os.path.join(sys.argv[1], "lib", "afc"))
import pb
# Field 1 = varint 150, Field 2 = string "hello"
raw = b"\x08\x96\x01\x12\x05hello"
assert pb.pb_get(raw, 1) == 150
assert pb.pb_text(pb.pb_get(raw, 2)) == "hello"
# Truncated length-delimited field must not crash
trunc = list(pb.pb_fields(b"\x12\x7fshort"))
assert isinstance(trunc, list)
print("OK")
PY
)
rc=$?
check "lib/afc/pb.py decodes valid fields and handles truncated input safely" \
  '[[ $rc -eq 0 && "$pb_check" == "OK" ]]' "$pb_check"

echo "5. The same look on a Mac (tmux colours, the window bin/agents opens and raises)"
# A Mac is stood in for: a uname that says Darwin (tmux.conf asks it), OSTYPE=darwin (bin/agents
# asks that), an `open` and an `alacritty` that record how they were called. HOME is a sandbox, so
# no hook or status script of the real fleet runs.
MH="$T/machome"; MB="$T/macbin"; FAKE="$T/fakeuname"
mkdir -p "$MH/.local/bin" "$MH/.local/lib/afc" "$MH/.config/agents" "$MB" "$FAKE"
ln -s "$HERE/bin/agents" "$MH/.local/bin/agents"
ln -s "$HERE/lib/afc/mac.sh" "$MH/.local/lib/afc/mac.sh"
for f in /usr/bin/*; do ln -s "$f" "$MB/${f##*/}" 2>/dev/null; done
rm -f "$MB/alacritty" "$MB/open"                # a Mac has neither on its PATH
ln -sf "$TB" "$MB/tmux"                         # the patched build
printf '#!/bin/sh\necho Darwin\n' > "$FAKE/uname"; chmod +x "$FAKE/uname"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" > "%s/open.log"\n' "$T" > "$MB/open"; chmod +x "$MB/open"
HAVE_SCRIPT=0; script -qfc true /dev/null >/dev/null 2>&1 && HAVE_SCRIPT=1   # util-linux script: a terminal for a client

# 5a. Colours. Apple Terminal calls itself xterm-256color and (before macOS 26) has no 24-bit colour.
conf_server() {  # <socket> <PATH>: an isolated server with the real tmux.conf
  env -i HOME="$MH" PATH="$2" TERM=xterm LANG=C.UTF-8 "$TB" -L "$1" -f "$HERE/tmux/tmux.conf" \
    new-session -d -s c -x 100 -y 30 '/bin/sleep 60' 2>/dev/null
}
term_features() { "$TB" -L "$1" show -s terminal-features 2>/dev/null; }
forced_rgb() {  # <socket>: 0 once the config says every xterm-256color has 24-bit colour
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do   # the if-shell that decides it answers a moment after the load
    term_features "$1" | grep -q 'xterm-256color:RGB' && return 0
    sleep 0.2
  done
  return 1
}
client_feat() {  # <socket> <env assignment>...: the features tmux gives a client that attaches so
  local sock=$1 out="" i; shift
  ( env -i HOME="$MH" PATH="$MB" LANG=C.UTF-8 "$@" script -qfc "$TB -L $sock attach -t c" /dev/null >/dev/null 2>&1 & )
  for i in 1 2 3 4 5 6 7 8 9 10; do
    out=$("$TB" -L "$sock" list-clients -F '#{client_termfeatures}' 2>/dev/null | head -n 1)
    [[ -n "$out" ]] && break
    sleep 0.3
  done
  "$TB" -L "$sock" detach-client -s c >/dev/null 2>&1
  sleep 0.3
  printf '%s\n' "$out"
}
conf_server "$SOCK-lin" "$MB"
conf_server "$SOCK-mac" "$FAKE:$MB"
check "on Linux and WSL the config still says xterm-256color has 24-bit colour (Windows Terminal sets no COLORTERM)" \
  'forced_rgb "$SOCK-lin"' "$(term_features "$SOCK-lin" | tr '\n' ' ')"
sleep 2   # the Mac's if-shell has answered by now: its entry must stay away
check "on a Mac it does not (Apple Terminal would draw 24-bit colour as noise)" \
  '! term_features "$SOCK-mac" | grep -q "xterm-256color:RGB" && term_features "$SOCK-mac" | grep -q "xterm-256color:extkeys"' \
  "$(term_features "$SOCK-mac" | tr '\n' ' ')"
if (( HAVE_SCRIPT )); then
  f_term=$(client_feat "$SOCK-mac" TERM=xterm-256color)
  f_alac=$(client_feat "$SOCK-mac" TERM=xterm-256color COLORTERM=truecolor)
  f_lin=$(client_feat "$SOCK-lin" TERM=xterm-256color)
  check "Mac, Apple Terminal (xterm-256color, no COLORTERM): no RGB, so tmux sends the nearest of 256 colours" \
    '[[ -n "$f_term" && "$f_term" != *RGB* && "$f_term" == *extkeys* ]]' "features: $f_term"
  check "Mac, Alacritty (COLORTERM=truecolor): RGB, the exact colours Linux shows" \
    '[[ "$f_alac" == *RGB* ]]' "features: $f_alac"
  check "Linux/WSL, xterm-256color: RGB as before" '[[ "$f_lin" == *RGB* ]]' "features: $f_lin"
else
  echo "  skip: no util-linux script(1), so no client can attach here"
fi
"$TB" -L "$SOCK-lin" kill-server >/dev/null 2>&1; "$TB" -L "$SOCK-mac" kill-server >/dev/null 2>&1

# 5b. The window. agents --new-window opens one, agents --window raises the one that holds the fleet.
mac_agents() { env -i HOME="$MH" PATH="$MB" OSTYPE=darwin22 SHELL=/bin/zsh TERM=xterm LANG=C.UTF-8 \
                 AGENTS_SOCK="$SOCK-fleet" bash "$MH/.local/bin/agents" "$@" >/dev/null 2>&1; }
opened() { [[ -e "$T/open.log" ]] && tr '\n' '|' < "$T/open.log"; }
printf 'splash off\n' > "$MH/.config/agents/settings"
WANT_SH='/bin/zsh|-lic|exec "$HOME/.local/bin/agents"|'

rm -f "$T/open.log"; mac_agents --new-window
check "Mac without Alacritty: a new fleet window is an Apple Terminal window, as before" \
  '[[ "$(opened)" == "-a|Terminal|$MH/.local/bin/agents|" ]]' "open got: $(opened)"

printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" > "%s/alacritty.log"\n' "$T" > "$MB/alacritty"; chmod +x "$MB/alacritty"
rm -f "$T/open.log"; mac_agents --new-window
check "Mac with alacritty on the PATH only: it is started directly, in the user's login shell" \
  '[[ ! -e "$T/open.log" && "$(tr "\n" "|" < "$T/alacritty.log")" == "--title|ACF|-q|-e|$WANT_SH" ]]' \
  "alacritty got: $(tr '\n' '|' < "$T/alacritty.log" 2>/dev/null) open got: $(opened)"
rm -f "$MB/alacritty"

mkdir -p "$MH/Applications/Alacritty.app"
rm -f "$T/open.log"; mac_agents --new-window
check "Mac with Alacritty.app: the window is Alacritty (the shared theme, font and keys), in the user's login shell" \
  '[[ "$(opened)" == "-na|Alacritty|--args|--title|ACF|-q|-e|$WANT_SH" ]]' "open got: $(opened)"

rm -f "$T/open.log"; mac_agents --window
check "Mac, no fleet window yet: agents --window opens one" \
  '[[ "$(opened)" == "-na|Alacritty|--args|--title|ACF|-q|-e|$WANT_SH" ]]' "open got: $(opened)"

# 5c. The fleet's own window app (mac_window_app in lib/afc/mac.sh). macOS shows the logo of the app
# that owns a window, so the fleet's window is opened as ~/.local/share/acf/ACF.app: a copy of
# Alacritty.app named ACF with the fleet's icon. Alacritty.app is stood in for by a folder with a
# program and an Info.plist; plutil is a Mac program, so a stand-in records what it is asked.
AAPP="$MH/Applications/Alacritty.app"; WAPP="$MH/.local/share/acf/ACF.app"
WANT_ALAC="-na|Alacritty|--args|--title|ACF|-q|-e|$WANT_SH"
mkdir -p "$AAPP/Contents/MacOS" "$AAPP/Contents/Resources" "$AAPP/Contents/_CodeSignature" "$MH/.local/share/acf"
printf '#!/bin/sh\necho alacritty "$@"\n' > "$AAPP/Contents/MacOS/alacritty"; chmod +x "$AAPP/Contents/MacOS/alacritty"
echo '<plist/>' > "$AAPP/Contents/Info.plist"
half_built() { compgen -G "$MH/.local/share/acf/ACF.app*" >/dev/null; }
rm -f "$MB/plutil" "$MB/xattr" "$MB/codesign"   # links to this machine's own, should it have programs of those names
rm -f "$T/open.log"; mac_agents --new-window
check "Mac, Alacritty.app but no fleet icon: the window stays Alacritty's, nothing is built" \
  '[[ "$(opened)" == "$WANT_ALAC" ]] && ! half_built' "open got: $(opened)"
echo icns > "$MH/.local/share/acf/acf.icns"
rm -f "$T/open.log"; mac_agents --new-window
check "Mac, the icon but no plutil: the window stays Alacritty's, nothing half-built is left" \
  '[[ "$(opened)" == "$WANT_ALAC" ]] && ! half_built' "open got: $(opened)"
printf '#!/usr/bin/env bash\nexit 1\n' > "$MB/plutil"; chmod +x "$MB/plutil"     # a plutil that fails
rm -f "$T/open.log"; mac_agents --new-window
check "Mac, plutil fails midway: the window stays Alacritty's, nothing half-built is left" \
  '[[ "$(opened)" == "$WANT_ALAC" ]] && ! half_built' "open got: $(opened)"
rm -f "$MB/plutil"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/plutil.log"\n' "$T" > "$MB/plutil"; chmod +x "$MB/plutil"
rm -f "$T/open.log" "$T/plutil.log"; mac_agents --new-window
check "Mac with Alacritty.app and the fleet's icon: the window opens as the fleet's own app" \
  '[[ "$(opened)" == "-na|$WAPP|--args|--title|ACF|-q|-e|$WANT_SH" ]]' "open got: $(opened)"
check "… a copy of Alacritty that holds the fleet's icon, without Alacritty's seal" \
  '[[ -x "$WAPP/Contents/MacOS/alacritty" && -s "$WAPP/Contents/Resources/acf.icns" && ! -e "$WAPP/Contents/_CodeSignature" ]]' \
  "$(ls -R "$WAPP" 2>&1 | head -20 | tr '\n' ' ')"
check "… whose Info.plist is given the name ACF, the program ACF and the icon acf.icns (5 keys)" \
  '[[ $(grep -c -- "^-replace CFBundle[A-Za-z]* -string " "$T/plutil.log") == 5 ]] && grep -q -- "^-replace CFBundleName -string ACF " "$T/plutil.log" && grep -q -- "^-replace CFBundleExecutable -string ACF " "$T/plutil.log" && grep -q -- "^-replace CFBundleIconFile -string acf.icns " "$T/plutil.log"' \
  "$(cat "$T/plutil.log" 2>&1 | tr '\n' '|')"
w_none=$(env -i SHELL=/bin/zsh "$WAPP/Contents/MacOS/ACF" 2>&1)
w_args=$(env -i "$WAPP/Contents/MacOS/ACF" --title X -e top 2>&1)
WANT_NONE='alacritty --title ACF -q -e /bin/zsh -lic exec "$HOME/.local/bin/agents"'
check "… whose program opens the fleet when started with no arguments (a click on its Dock icon)" \
  '[[ "$w_none" == "$WANT_NONE" ]]' "got: $w_none"
check "… and runs Alacritty with the arguments it is given (agents --new-window)" \
  '[[ "$w_args" == "alacritty --title X -e top" ]]' "got: $w_args"
ino=$(stat -c %i "$WAPP/Contents/MacOS/alacritty")
rm -f "$T/open.log" "$T/plutil.log"; mac_agents --new-window
check "… and is not built again while Alacritty and the icon are unchanged" \
  '[[ ! -e "$T/plutil.log" && "$(stat -c %i "$WAPP/Contents/MacOS/alacritty")" == "$ino" && "$(opened)" == "-na|$WAPP|"* ]]' "open got: $(opened)"
touch -d '1 minute' "$AAPP/Contents/MacOS/alacritty"       # an Alacritty update: newer than the copy
rm -f "$T/open.log" "$T/plutil.log"; mac_agents --new-window
check "… but is built again when Alacritty is newer than the copy, with no old or new copy left over" \
  '[[ -s "$T/plutil.log" && "$(stat -c %i "$WAPP/Contents/MacOS/alacritty")" != "$ino" && "$(opened)" == "-na|$WAPP|"* && -z "$(compgen -G "$WAPP.*")" ]]' \
  "open got: $(opened) left: $(compgen -G "$WAPP.*" | tr '\n' ' ')"

if (( HAVE_SCRIPT )); then
  env -i HOME="$MH" PATH="$MB" TERM=xterm LANG=C.UTF-8 "$TB" -L "$SOCK-fleet" -f /dev/null new-session -d -s agents '/bin/sleep 60'
  wait_client() {
    local i
    for i in 1 2 3 4 5 6 7 8 9 10; do
      [[ -n "$("$TB" -L "$SOCK-fleet" list-clients 2>/dev/null)" ]] && return 0
      sleep 0.3
    done
    return 1
  }
  # The fleet's client under Apple Terminal: no parent of it is Alacritty. It is started detached
  # from this test, whose own parents may well be an Alacritty window.
  printf '#!/usr/bin/env bash\nexec env -i HOME="%s" PATH="%s" TERM=xterm-256color LANG=C.UTF-8 script -qfc "%s -L %s attach -t agents" /dev/null\n' \
    "$MH" "$MB" "$TB" "$SOCK-fleet" > "$T/attach-fleet"; chmod +x "$T/attach-fleet"
  ( "$T/attach-fleet" >/dev/null 2>&1 & )
  wait_client
  rm -f "$T/open.log"; mac_agents --window
  check "Mac, fleet shown in Apple Terminal (with Alacritty installed too): Terminal is raised" \
    '[[ "$(opened)" == "-a|Terminal|" ]]' "open got: $(opened)"
  "$TB" -L "$SOCK-fleet" detach-client -s agents >/dev/null 2>&1; sleep 0.5
  # The same client started by a program called alacritty, as the Mac's Alacritty starts it
  # (#!/bin/bash, not env: the kernel then names the process after this file)
  mkdir -p "$T/term"
  printf '#!/bin/bash\n"%s"\n' "$T/attach-fleet" > "$T/term/alacritty"; chmod +x "$T/term/alacritty"
  ( "$T/term/alacritty" >/dev/null 2>&1 & )
  wait_client
  rm -f "$T/open.log"; mac_agents --window
  check "Mac, fleet shown in Alacritty: Alacritty is raised, and no second window opens" \
    '[[ "$(opened)" == "-a|Alacritty|" ]]' "open got: $(opened)"
  # A Mac's ps names a program inside an app by its full path. A stand-in ps says so for the
  # client's alacritty: the app that holds it is the one to raise, the fleet's own or Alacritty.app.
  rm -f "$MB/ps"
  printf '#!/usr/bin/env bash\nout=$(/usr/bin/ps "$@") || exit $?\nif [[ " $* " == *" comm= "* && "$out" == alacritty && -s "%s/ps-as-app" ]]; then cat "%s/ps-as-app"; else printf "%%s\\n" "$out"; fi\n' \
    "$T" "$T" > "$MB/ps"; chmod +x "$MB/ps"
  echo "$WAPP/Contents/MacOS/alacritty" > "$T/ps-as-app"
  rm -f "$T/open.log"; mac_agents --window
  check "Mac, fleet shown in the fleet's own window app: that app is raised, not Alacritty.app" \
    '[[ "$(opened)" == "-a|$WAPP|" ]]' "open got: $(opened)"
  echo "/Applications/Alacritty.app/Contents/MacOS/alacritty" > "$T/ps-as-app"
  rm -f "$T/open.log"; mac_agents --window
  check "Mac, fleet shown in a window of Alacritty.app: Alacritty.app is raised" \
    '[[ "$(opened)" == "-a|/Applications/Alacritty.app|" ]]' "open got: $(opened)"
  rm -f "$T/ps-as-app"
  "$TB" -L "$SOCK-fleet" kill-server >/dev/null 2>&1
else
  echo "  skip: no util-linux script(1), so no client can attach here"
fi

echo
echo "$pass passed, $fail failed"
(( fail == 0 ))
