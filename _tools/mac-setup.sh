#!/bin/bash
# mac-setup.sh: set a Mac up to run the fleet, in one go. Run it ON the Mac, as yourself (not root):
#
#   git clone https://github.com/Geek2017/ACF.git ~/acf
#   bash ~/acf/_tools/mac-setup.sh             do it
#   bash ~/acf/_tools/mac-setup.sh --dry-run   say what it would do, change nothing
#   bash ~/acf/_tools/mac-setup.sh --copy      real copies in the home folder instead of links
#                                              (for when this folder will not stay where it is)
#
# The fleet was written for Linux. On a Mac its programs run under Homebrew's bash with Homebrew's
# GNU tools, and read processes through afc-procfs instead of /proc (lib/afc/mac.sh says how).
# What this does:
#   1. Homebrew packages: bash, coreutils, gnu-sed, gawk, grep, findutils, flock (what the
#      programs use), pkgconf, libevent, utf8proc (what the tmux build needs), jq when missing,
#      plus Alacritty and JetBrains Mono casks for the exact Tokyo Night UI used on Linux.
#   2. _tools/install.sh --apply: programs, tmux config, shared Alacritty config, and lists into
#      the home folder. First run only: a later run just reports what install.sh would change,
#      because it would put this folder's copies of the lists back over yours.
#   3. _tools/build-tmux.sh: the patched tmux, and ~/.local/bin/tmux pointing at it.
#   4. ~/.claude/settings.json: the fleet's keys (classic mode, status line, hooks).
#   5. The chat log every 15 minutes, as a launchd job (io.github.acf.afc-logs).
#   6. ~/.local/bin on your PATH, by one line in ~/.zprofile, when it is not there yet.
#   7. GNU readline for Python (pip's gnureadline, into your own ~/Library/Python), for each python3
#      the fleet may run: Homebrew's and the Mac's own. They edit lines with libedit, which leaves
#      the council (Alt+K) with Tab only: no Shift+Tab, Alt+P, Alt+T or / and @ lists.
#   8. Option+A from anywhere opens the fleet or brings its window forward, as Meta+A on Linux: a
#      small helper (share/mac/agents-hotkey.swift, built with the Mac's swiftc) run at login by
#      launchd (io.github.acf.agents-hotkey). Another key: ACF_HOTKEY=ctrl+opt+a bash mac-setup.sh
# Every step is skipped when it is already done, so running it again is safe.
#
# What a Mac does not get: the resource budget (agents.slice, autonice, jobq are Linux's cgroups
# and systemd, so nothing caps the agents here), keep-awake, desktop notifications, and the plan
# limits in the pane headers (Claude keeps its sign-in in the Keychain on a Mac, not in a file).
# It leaves alone: sign-ins, and the agents themselves (claude, codex, gemini, agy: install the
# ones you want). Alacritty uses the shared config/alacritty/alacritty.toml (Tokyo Night, JetBrains
# Mono, option_as_alt = "Both"). If you fall back to Apple Terminal, turn on
# Settings > Profiles > Keyboard > "Use Option as Meta key": the fleet's keys are all Alt+something.
#
# Written for the Mac's own bash 3.2: it runs before Homebrew's bash is there.
set -euo pipefail
DRY=0; COPY=""
for a in "$@"; do
  case "$a" in
    --dry-run) DRY=1 ;;
    --copy) COPY=--copy ;;
    *) sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
  esac
done
HERE="$(cd "$(dirname "$0")/.." && pwd)"
LEFT=""   # things this run could not do, repeated at the end (one per line)

step() { printf '\n== %s\n' "$1"; }
run()  { if (( DRY )); then printf '  would run: %s\n' "$*"; else "$@"; fi; }
left() { LEFT="$LEFT$1"$'\n'; }

[[ "$(uname -s)" == Darwin ]] || { echo "This script is for a Mac. On an Ubuntu server: bash _tools/server-setup.sh" >&2; exit 1; }
(( EUID != 0 )) || { echo "Run this as yourself, not as root." >&2; exit 1; }
BREW=/opt/homebrew; [[ -x "$BREW/bin/brew" ]] || BREW=/usr/local
[[ -x "$BREW/bin/brew" ]] || { echo "Homebrew is not installed. Get it from https://brew.sh, then run this again." >&2; exit 1; }
GNU="$BREW/opt/coreutils/libexec/gnubin:$BREW/opt/gnu-sed/libexec/gnubin"   # for install.sh only
(( DRY )) && echo "DRY RUN: nothing is changed."

step "1. Homebrew packages"
need=""
for p in bash coreutils gnu-sed gawk grep findutils flock pkgconf libevent utf8proc; do
  [[ -d "$BREW/opt/$p" ]] || need="$need $p"
done
command -v jq >/dev/null 2>&1 || [[ -x "$BREW/bin/jq" ]] || need="$need jq"
if [[ -z "$need" ]]; then echo "  all there"
else
  # shellcheck disable=SC2086
  run env HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ENV_HINTS=1 "$BREW/bin/brew" install $need
fi
casks=""
if [[ ! -d /Applications/Alacritty.app && ! -d "$HOME/Applications/Alacritty.app" ]] \
   && ! PATH="$BREW/bin:$PATH" command -v alacritty >/dev/null 2>&1; then
  casks="$casks alacritty"
fi
if [[ -z "$(find /Library/Fonts "$HOME/Library/Fonts" -maxdepth 2 -iname 'JetBrainsMono*' 2>/dev/null | head -n 1)" ]]; then
  casks="$casks font-jetbrains-mono"
fi
if [[ -z "$casks" ]]; then
  echo "  UI: Alacritty and JetBrains Mono are installed"
elif (( DRY )); then
  echo "  would run: $BREW/bin/brew install --cask$casks"
else
  # shellcheck disable=SC2086
  if ! env HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ENV_HINTS=1 "$BREW/bin/brew" install --cask $casks; then
    echo "  !! could not install UI cask(s):$casks (fleet can still fall back to Terminal.app)"
    left "For the uniform Linux UI on macOS:  brew install --cask$casks"
  fi
fi
for c in claude codex gemini agy; do
  if PATH="$HOME/.local/bin:$BREW/bin:$PATH" command -v "$c" >/dev/null 2>&1; then have="${have:-} $c"; fi
done
echo "  agents on this Mac:${have:- none}"
[[ " ${have:-} " == *" claude "* ]] || left "Install Claude Code (https://claude.com/claude-code): every project tab starts it."

step "2. The fleet's files"
FRESH=0
inst() { PATH="$GNU:$BREW/bin:$PATH" "$BREW/bin/bash" "$HERE/_tools/install.sh" "$@" $COPY | sed '/^Left for you:/,$d'; }
if [[ ! -e "$HOME/.local/bin/agents" ]]; then
  FRESH=1
  if (( DRY )); then
    if [[ -x "$BREW/bin/bash" && -d "$BREW/opt/coreutils" ]]; then inst; else echo "  would run _tools/install.sh --apply (it needs the packages of step 1 first)"; fi
  else inst --apply; fi
else
  echo "  installed before. What install.sh would change now (it is not run again here, because it"
  echo "  puts this folder's copies of the lists over yours):"
  inst | sed '/^$/d; /^Nothing was changed/d' | tail -4
  echo "  To take those:  PATH=\"$GNU:\$PATH\" $BREW/bin/bash $HERE/_tools/install.sh --apply"
  # Programs added to the fleet since then (afc-council, afc-copy, afc-even ...) would have no link
  # and their keys would do nothing, so each missing one is linked now. Programs only: the lists,
  # and anything already in place, are left as they are.
  for f in "$HERE"/bin/* "$HERE"/lib/afc/*; do
    [[ -f "$f" ]] || continue
    b=${f##*/}
    case "$b" in *.bak-*|autonice|jobq|keepawake-agents) continue ;; esac     # the guard is Linux only
    case "$f" in "$HERE"/lib/*) dst="$HOME/.local/lib/afc/$b" ;; *) dst="$HOME/.local/bin/$b" ;; esac
    if [[ -e "$dst" || -L "$dst" ]]; then continue; fi
    run mkdir -p "${dst%/*}"
    if [[ -n "$COPY" ]]; then run cp "$f" "$dst"; run chmod 755 "$dst"; else run ln -s "$f" "$dst"; fi
    (( DRY )) || echo "  new since the last set-up, now in place: $dst"
  done
  # Install the shared Alacritty theme/keybind config on upgrades if not present yet.
  ACFG="$HOME/.config/alacritty/alacritty.toml"
  ASRC="$HERE/config/alacritty/alacritty.toml"
  if [[ -f "$ASRC" && ! -e "$ACFG" ]]; then
    run mkdir -p "${ACFG%/*}"
    run cp -p "$ASRC" "$ACFG"
    (( DRY )) || echo "  installed uniform terminal config: $ACFG"
  fi
fi

step "3. The patched tmux"
T="$HOME/.local/opt/tmux-3.8/bin/tmux"
if [[ -x "$T" ]]; then echo "  already built: $("$T" -V)"
elif [[ -x "$HERE/tmux-3.8/bin/tmux" ]] && "$HERE/tmux-3.8/bin/tmux" -V >/dev/null 2>&1; then
  run mkdir -p "$HOME/.local/opt"
  run ln -sfn "$HERE/tmux-3.8" "$HOME/.local/opt/tmux-3.8"
  (( DRY )) || echo "  linked bundled tmux: $("$T" -V)"
else run env PATH="$BREW/bin:$PATH" "$BREW/bin/bash" "$HERE/_tools/build-tmux.sh"
fi
L="$HOME/.local/bin/tmux"
if [[ -L "$L" && "$(readlink "$L")" == "$T" ]]; then echo "  ~/.local/bin/tmux points at it"
elif [[ -e "$L" && ! -L "$L" ]]; then
  echo "  !! $L is a program of its own, left alone. The fleet will use that one, not the patched build."
  left "Replace $L with a link to the patched build:  ln -sf $T $L"
else run ln -sfn "$T" "$L"
fi

step "4. Claude's settings"
S="$HOME/.claude/settings.json"; K="$HERE/config/claude/settings.fleet-keys.json"; JQ=$(PATH="$BREW/bin:$PATH" command -v jq || true)
if [[ ! -e "$S" ]]; then
  run mkdir -p "$HOME/.claude"; run cp "$K" "$S"
  (( DRY )) || echo "  wrote $S"
elif grep -qs 'agents --mark' "$S"; then
  echo "  the fleet's hooks are already in $S"
  # Keys the fleet added since (tui, statusLine): each one the file lacks is added from
  # the fleet's keys; one it has, whatever its value, is left as it is.
  add=""
  for n in tui statusLine; do "${JQ:-jq}" -e --arg n "$n" 'has($n)' "$S" >/dev/null 2>&1 || add+=" $n"; done
  if [[ -z "$add" ]]; then :
  elif (( DRY )); then echo "  would add to it:$add"
  else
    cp -p "$S" "$S.bak-$(date +%Y%m%d-%H%M%S)"
    "${JQ:-jq}" --slurpfile k "$K" --arg a "$add" '. + ($k[0] | with_entries(select(.key as $x | ($a | split(" ") | index($x)))))' "$S" > "$S.acf-new" && mv -f "$S.acf-new" "$S"
    echo "  added to it:$add (the old file is kept beside it as .bak-<date>)"
  fi
elif (( DRY )); then echo "  would add the fleet's keys to $S if it has no hooks or status line of its own"
elif [[ -n "$JQ" ]] && "$JQ" -e 'has("hooks") or has("statusLine") | not' "$S" >/dev/null 2>&1; then
  cp -p "$S" "$S.bak-$(date +%Y%m%d-%H%M%S)"
  "$JQ" -s '.[0] * .[1]' "$S" "$K" > "$S.acf-new" && mv -f "$S.acf-new" "$S"
  echo "  added the fleet's keys to $S (the old file is kept beside it as .bak-<date>)"
else
  echo "  !! $S has hooks or a status line of its own: not touched."
  left "Merge $K into $S (keys: tui, statusLine, hooks)"
fi

step "5. The chat log, every 15 minutes (launchd)"
JOB=io.github.acf.afc-logs; PL="$HOME/Library/LaunchAgents/$JOB.plist"
plist() {
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<!-- ACF chat log: copy new agent chat records into each project's logs/acf (afc-logs). Written by _tools/mac-setup.sh. -->
<dict>
  <key>Label</key><string>$JOB</string>
  <key>ProgramArguments</key><array><string>$HOME/.local/bin/afc-logs</string><string>run</string></array>
  <key>EnvironmentVariables</key><dict><key>PATH</key><string>$HOME/.local/bin:$BREW/bin:/usr/bin:/bin:/usr/sbin:/sbin</string></dict>
  <key>WorkingDirectory</key><string>$HOME</string>
  <key>StartInterval</key><integer>900</integer>
  <key>RunAtLoad</key><true/>
  <key>ProcessType</key><string>Background</string>
  <key>LowPriorityIO</key><true/>
  <key>Nice</key><integer>19</integer>
  <key>StandardOutPath</key><string>$HOME/Library/Logs/acf-afc-logs.log</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/acf-afc-logs.log</string>
</dict>
</plist>
EOF
}
if [[ -e "$PL" ]] && [[ "$(plist)" == "$(cat "$PL")" ]] && launchctl print "gui/$(id -u)/$JOB" >/dev/null 2>&1; then echo "  already scheduled"
elif (( DRY )); then echo "  would write $PL and load it"
else
  mkdir -p "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
  plist > "$PL"
  launchctl bootout "gui/$(id -u)/$JOB" >/dev/null 2>&1 || true
  if launchctl bootstrap "gui/$(id -u)" "$PL" 2>/dev/null; then echo "  scheduled: $JOB (its output: ~/Library/Logs/acf-afc-logs.log)"
  else
    echo "  !! wrote $PL but could not load it from this shell (no desktop session?)"
    left "Load the chat log job once you are logged in at the Mac:  launchctl bootstrap gui/\$(id -u) $PL"
  fi
fi

step "6. PATH"
ZP="$HOME/.zprofile"
if /bin/zsh -lc 'case ":$PATH:" in *":$HOME/.local/bin:"*) exit 0 ;; *) exit 1 ;; esac' 2>/dev/null; then echo "  ~/.local/bin is on your PATH"
elif (( DRY )); then echo "  would add ~/.local/bin to PATH in $ZP"
else
  printf '\n# Agentic CLI Fleet: its programs (agents, afc-logs ...) live in ~/.local/bin\nexport PATH="$HOME/.local/bin:$PATH"\n' >> "$ZP"
  echo "  added ~/.local/bin to PATH in $ZP (open a new Terminal window for it to count)"
fi

step "7. GNU readline for Python (the council's typing line)"
# A Mac's Pythons edit lines with libedit. Under Python it runs no hooks, never calls the hook that
# lists matches, and plays a key's macro only when the next key comes: the council would have Tab
# and nothing else. gnureadline is GNU readline, as on Linux; the council takes it when it is there.
for py in "$BREW/bin/python3" /usr/bin/python3; do
  [[ -x "$py" ]] || continue
  # without the developer tools /usr/bin/python3 is only a stub that offers to install them
  if [[ "$py" == /usr/bin/python3 ]] && ! xcode-select -p >/dev/null 2>&1; then continue; fi
  v=$("$py" -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null) || continue
  if "$py" -c 'import gnureadline' >/dev/null 2>&1; then echo "  python $v ($py): has it"; continue; fi
  # Homebrew's Python is "externally managed": pip wants leave to install even into your own folder
  em=""
  "$py" -c 'import os, sys, sysconfig; sys.exit(not os.path.exists(os.path.join(sysconfig.get_path("stdlib"), "EXTERNALLY-MANAGED")))' 2>/dev/null && em=--break-system-packages
  if (( DRY )); then echo "  would run: $py -m pip install --user $em gnureadline"
  elif "$py" -m pip install --quiet --user --disable-pip-version-check $em gnureadline; then echo "  python $v ($py): installed gnureadline"
  else
    echo "  !! python $v ($py): could not install gnureadline (no network?)"
    left "For the council's keys:  $py -m pip install --user $em gnureadline"
  fi
done

step "8. A key that opens the fleet from anywhere"
KEY=${ACF_HOTKEY:-opt+a}
HK="$HOME/.local/bin/agents-hotkey"; HSRC="$HERE/share/mac/agents-hotkey.swift"
HJOB=io.github.acf.agents-hotkey; HPL="$HOME/Library/LaunchAgents/$HJOB.plist"
hplist() {
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<!-- ACF: $KEY opens the fleet from anywhere (agents --window). Written by _tools/mac-setup.sh. -->
<dict>
  <key>Label</key><string>$HJOB</string>
  <key>ProgramArguments</key><array><string>$HK</string><string>$KEY</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/acf-agents-hotkey.log</string>
</dict>
</plist>
EOF
}
if [[ -x "$HERE/bin-mac/agents-hotkey" && ( ! -x "$HK" || "$HERE/bin-mac/agents-hotkey" -nt "$HK" ) ]]; then
  if (( DRY )); then echo "  would install prebuilt $HK from bundle"
  else cp -p "$HERE/bin-mac/agents-hotkey" "$HK"; chmod 755 "$HK"; built=1; echo "  installed bundled $HK"; fi
fi
if [[ ! -x "$HK" ]] && ! command -v swiftc >/dev/null 2>&1; then
  echo "  !! no swiftc (the Mac's developer tools)"
  left "For the $KEY key: xcode-select --install, then run this again"
else
  built=${built:-0}
  if [[ -x "$HK" && ! "$HSRC" -nt "$HK" ]]; then echo "  the helper is built: $HK"
  elif (( DRY )); then echo "  would build $HK from share/mac/agents-hotkey.swift"
  elif swiftc -O -suppress-warnings -o "$HK.new" "$HSRC" && [[ -x "$HK.new" ]]; then
    mv -f "$HK.new" "$HK"; built=1; echo "  built $HK"
  else
    echo "  !! could not build $HK"
    left "Build the $KEY helper:  swiftc -O -o $HK $HSRC"
  fi
  if [[ -x "$HK" ]] && (( ! built )) && [[ -e "$HPL" && "$(hplist)" == "$(cat "$HPL")" ]] && launchctl print "gui/$(id -u)/$HJOB" >/dev/null 2>&1; then
    echo "  $KEY opens the fleet (launchd: $HJOB)"
  elif (( DRY )); then echo "  would write $HPL and load it: $KEY opens the fleet"
  elif [[ -x "$HK" ]]; then
    mkdir -p "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
    hplist > "$HPL"
    launchctl bootout "gui/$(id -u)/$HJOB" >/dev/null 2>&1 || true
    if launchctl bootstrap "gui/$(id -u)" "$HPL" 2>/dev/null; then echo "  $KEY opens the fleet (launchd: $HJOB; its log: ~/Library/Logs/acf-agents-hotkey.log)"
    else
      echo "  !! wrote $HPL but could not load it from this shell (no desktop session?)"
      left "Load the $KEY helper once you are logged in at the Mac:  launchctl bootstrap gui/\$(id -u) $HPL"
    fi
  fi
fi

step "9. App icon (ACF.app) and native macOS splash"
# Copy splash assets into ~/.local/share/acf so afc-splash works even if the repo moves
if (( DRY )); then
  echo "  would copy share/acf/* -> ~/.local/share/acf/"
else
  mkdir -p "$HOME/.local/share/acf"
  for sf in "$HERE"/share/acf/*; do [[ -f "$sf" ]] && cp -p "$sf" "$HOME/.local/share/acf/"; done
fi
# Build or install native AppKit splash binary (afc-splash-mac)
SP_BIN="$HOME/.local/bin/afc-splash-mac"; SP_SRC="$HERE/share/mac/afc-splash-mac.swift"
if [[ -x "$HERE/bin-mac/afc-splash-mac" && ( ! -x "$SP_BIN" || "$HERE/bin-mac/afc-splash-mac" -nt "$SP_BIN" ) ]]; then
  if (( DRY )); then echo "  would install prebuilt $SP_BIN from bundle"
  else cp -p "$HERE/bin-mac/afc-splash-mac" "$SP_BIN"; chmod 755 "$SP_BIN"; echo "  installed bundled $SP_BIN"; fi
elif command -v swiftc >/dev/null 2>&1 && [[ -f "$SP_SRC" ]]; then
  if [[ -x "$SP_BIN" && ! "$SP_SRC" -nt "$SP_BIN" ]]; then echo "  native splash built: $SP_BIN"
  elif (( DRY )); then echo "  would build $SP_BIN from share/mac/afc-splash-mac.swift"
  elif swiftc -O -suppress-warnings -o "$SP_BIN.new" "$SP_SRC" && [[ -x "$SP_BIN.new" ]]; then
    mv -f "$SP_BIN.new" "$SP_BIN"; echo "  built $SP_BIN"
  else
    echo "  !! could not build $SP_BIN"
  fi
fi
# Install ACF.app into /Applications (if writable) else ~/Applications; skip if running from inside ACF.app
if [[ "$HERE" == *.app/Contents/Resources/fleet ]]; then
  echo "  app bundle already installed at ${HERE%/Contents/Resources/fleet}"
else
  if [[ -w /Applications ]]; then APP="/Applications/ACF.app"; else APP="$HOME/Applications/ACF.app"; fi
  if (( DRY )); then
    echo "  would build $APP with acf.icns icon"
  else
    mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
    if command -v iconutil >/dev/null 2>&1 && [[ -d "$HERE/share/icons/hicolor" ]]; then
      ICONSET=$(mktemp -d)/acf.iconset
      mkdir -p "$ICONSET"
      cp "$HERE/share/icons/hicolor/16x16/apps/acf.png"   "$ICONSET/icon_16x16.png"      2>/dev/null || true
      cp "$HERE/share/icons/hicolor/32x32/apps/acf.png"   "$ICONSET/icon_16x16@2x.png"   2>/dev/null || true
      cp "$HERE/share/icons/hicolor/32x32/apps/acf.png"   "$ICONSET/icon_32x32.png"      2>/dev/null || true
      cp "$HERE/share/icons/hicolor/64x64/apps/acf.png"   "$ICONSET/icon_32x32@2x.png"   2>/dev/null || true
      cp "$HERE/share/icons/hicolor/128x128/apps/acf.png" "$ICONSET/icon_128x128.png"    2>/dev/null || true
      cp "$HERE/share/icons/hicolor/256x256/apps/acf.png" "$ICONSET/icon_128x128@2x.png" 2>/dev/null || true
      cp "$HERE/share/icons/hicolor/256x256/apps/acf.png" "$ICONSET/icon_256x256.png"    2>/dev/null || true
      cp "$HERE/share/icons/hicolor/512x512/apps/acf.png" "$ICONSET/icon_256x256@2x.png" 2>/dev/null || true
      cp "$HERE/share/icons/hicolor/512x512/apps/acf.png" "$ICONSET/icon_512x512.png"    2>/dev/null || true
      iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/acf.icns" 2>/dev/null || true
      rm -rf "${ICONSET%/*}"
    fi
    cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>ACF</string>
  <key>CFBundleDisplayName</key><string>Agentic CLI Fleet</string>
  <key>CFBundleIdentifier</key><string>io.github.acf.launcher</string>
  <key>CFBundleVersion</key><string>1.0</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleExecutable</key><string>ACF</string>
  <key>CFBundleIconFile</key><string>acf</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST
    cat > "$APP/Contents/MacOS/ACF" <<'LAUNCH'
#!/bin/bash
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
exec "$HOME/.local/bin/agents" --window
LAUNCH
    chmod +x "$APP/Contents/MacOS/ACF"
    [[ "$APP" == "/Applications/ACF.app" && -d "$HOME/Applications/ACF.app" ]] && rm -rf "$HOME/Applications/ACF.app"
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" >/dev/null 2>&1 || true
    echo "  installed $APP (Spotlight, Launchpad & Dock ready)"
  fi
fi

echo
if (( DRY )); then echo "DRY RUN: nothing was changed. Run it again without --dry-run to do it."; exit 0; fi
acct=$(awk '!/^#/ && NF { print $1; exit }' "$HOME/.config/agents/accounts" 2>/dev/null || true)
echo "Done. Left for you:"
n=1
while IFS= read -r l; do [[ -n "$l" ]] || continue; echo "  $n. $l"; n=$((n + 1)); done <<< "$LEFT"
if [[ -d /Applications/Alacritty.app || -d "$HOME/Applications/Alacritty.app" ]] \
   || PATH="$BREW/bin:$PATH" command -v alacritty >/dev/null 2>&1; then
  echo "  $n. Open ACF.app, Option+A, or Alacritty (Tokyo Night, JetBrains Mono & Option-as-Alt are ready)."
  echo "  $((n + 1)). Add a project:  cd <its folder> && agents --add"
  echo "  $((n + 2)). Start:  agents     (leave it running: Ctrl+B then D; come back: agents)"
else
  echo "  $n. Terminal > Settings > Profiles > Keyboard: turn on \"Use Option as Meta key\" (the fleet's keys are Alt+something)."
  echo "  $((n + 1)). Open a new Terminal window, then add a project:  cd <its folder> && agents --add"
  echo "  $((n + 2)). Start:  agents     (leave it running: Ctrl+B then D; come back: agents)"
fi
echo
echo "Claude uses the sign-in this Mac already has. Other accounts are listed in ~/.config/agents/accounts"
echo "(sign one in: agents --as ${acct:-main}, then /login). agents --doctor checks the set-up."
(( FRESH )) && echo "Nothing caps the agents' memory or CPU on a Mac: the resource budget is Linux only."
exit 0
