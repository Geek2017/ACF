# mac.sh: read first thing by the fleet's shell programs on macOS, never on Linux.
#
# The programs are written for bash 4 or newer, GNU tools and /proc. A Mac has bash 3.2, BSD
# tools and no /proc. So here:
#   - a program that the Mac's old bash started is started again under Homebrew's bash
#   - the GNU tools Homebrew installs with a g in front (gdate, gstat, gsed ...) are used under
#     their plain names INSIDE the program, through shell functions. PATH is not changed for
#     that, so the agents in the panes keep the Mac's own tools.
#   - $PROC is where afc-procfs writes what Linux has in /proc, and "pf <pid>..." asks it to.
#     The files are a snapshot, so a program calls pf right before it reads them.
#   - p_comm and p_age answer two single questions without that detour.
# The tools come from _tools/mac-setup.sh (brew install bash coreutils gnu-sed gawk grep findutils flock).
BREW=/opt/homebrew; [[ -d "$BREW/bin" ]] || BREW=/usr/local
if (( BASH_VERSINFO[0] < 4 )); then
  if [[ -x "$BREW/bin/bash" ]]; then exec "$BREW/bin/bash" "$0" "$@"; fi
  echo "${0##*/}: needs bash 4 or newer. On a Mac: bash _tools/mac-setup.sh" >&2
  exit 1
fi
case ":$PATH:" in *":$BREW/bin:"*) ;; *) PATH="$PATH:$BREW/bin" ;; esac
for _c in cp mv ln ls date stat readlink numfmt timeout mktemp sort head tail touch chmod realpath du sed awk grep find xargs; do
  if _g=$(command -v "g$_c" 2>/dev/null); then eval "$_c() { \"$_g\" \"\$@\"; }"; fi
done
unset _c _g
MAC=1
PROC="${TMPDIR:-/tmp}"; PROC="${PROC%/}/afc-proc"
pf() { "$HOME/.local/bin/afc-procfs" "$@" 2>/dev/null || true; }
p_comm() {  # pid -> its short name, as Linux shows it
  local c; c=$(ps -o ucomm= -p "$1" 2>/dev/null) || return 1
  c=${c%"${c##*[![:space:]]}"}
  case "$c" in claude.exe) c=claude ;; antigravity) c=agy ;; esac
  printf '%s\n' "$c"
}
p_age() {  # pid -> the seconds it has been running (ps gives [[dd-]hh:]mm:ss here)
  local e; e=$(ps -o etime= -p "$1" 2>/dev/null) || return 1
  awk '{ n = split($1, a, "-"); m = split(a[n], b, ":"); s = 0; for (i = 1; i <= m; i++) s = s * 60 + b[i]; print (n == 2 ? a[1] * 86400 : 0) + s }' <<< "$e"
}

# The fleet's window on a Mac is Alacritty. macOS takes a window's Dock icon and name from the app
# that owns it, so a window of Alacritty.app shows Alacritty's logo, where Linux shows the fleet's
# (KWin's rule for the Agents window). mac_window_app gives the window an app of the fleet's own:
# a copy of Alacritty.app named ACF, with the fleet's icon (acf.icns, as mac-setup.sh and the DMG
# put it in the launcher ACF.app). It lives in ~/.local/share/acf, a hidden folder, so Spotlight
# and Launchpad show only the launcher. Its program is a small script: started with Alacritty's
# arguments (agents --new-window) it runs Alacritty with them; started with none (a click on its
# Dock icon or in Finder) it opens the fleet.
#   mac_window_app -> prints the app's path; builds it first when it is missing, or when
#                     Alacritty or the icon is newer than the copy
# Fails and prints nothing without Alacritty.app, an icon or plutil: the caller then opens
# Alacritty itself. The mark .acf-window-1 names this make of the app: count it up when the script
# or the Info.plist keys below change, and every Mac builds it again.
MAC_WIN_APP="$HOME/.local/share/acf/ACF.app"
mac_window_app() {
  local a src="" icon="" k new="$MAC_WIN_APP.new.$$" old="$MAC_WIN_APP.old.$$"
  for a in /Applications/Alacritty.app "$HOME/Applications/Alacritty.app"; do
    if [[ -x "$a/Contents/MacOS/alacritty" && -r "$a/Contents/Info.plist" ]]; then src=$a; break; fi
  done
  for a in "$HOME/.local/share/acf/acf.icns" /Applications/ACF.app/Contents/Resources/acf.icns \
           "$HOME/Applications/ACF.app/Contents/Resources/acf.icns"; do
    if [[ -s "$a" ]]; then icon=$a; break; fi
  done
  [[ -n "$src" && -n "$icon" ]] || return 1
  if [[ -x "$MAC_WIN_APP/Contents/MacOS/ACF" && -e "$MAC_WIN_APP/Contents/Resources/.acf-window-1" \
        && ! "$src/Contents/MacOS/alacritty" -nt "$MAC_WIN_APP/Contents/MacOS/alacritty" \
        && ! "$icon" -nt "$MAC_WIN_APP/Contents/Resources/acf.icns" ]]; then
    printf '%s\n' "$MAC_WIN_APP"; return 0
  fi
  command -v plutil >/dev/null 2>&1 || return 1
  # Built beside its place and moved in whole: a fleet window that runs from the old copy keeps it.
  rm -rf "$new"
  mkdir -p "${MAC_WIN_APP%/*}" && cp -R "$src" "$new" && cp "$icon" "$new/Contents/Resources/acf.icns" \
    || { rm -rf "$new"; return 1; }
  rm -rf "$new/Contents/_CodeSignature"     # Alacritty's seal: it does not hold for the changed app
  for k in "CFBundleName ACF" "CFBundleDisplayName ACF" "CFBundleIdentifier io.github.acf.window" \
           "CFBundleExecutable ACF" "CFBundleIconFile acf.icns"; do
    plutil -replace "${k%% *}" -string "${k#* }" "$new/Contents/Info.plist" >/dev/null 2>&1 || { rm -rf "$new"; return 1; }
  done
  cat > "$new/Contents/MacOS/ACF" <<'WRAP' || { rm -rf "$new"; return 1; }
#!/bin/bash
# The fleet's window: Alacritty under the fleet's own name and logo (built by lib/afc/mac.sh).
# agents --new-window starts it with Alacritty's arguments. A click on its Dock icon or in Finder
# gives none: that opens the fleet.
here="${0%/*}"
if (( $# == 0 )); then
  exec "$here/alacritty" --title ACF -q -e "${SHELL:-/bin/zsh}" -lic 'exec "$HOME/.local/bin/agents"'
fi
exec "$here/alacritty" "$@"
WRAP
  chmod 755 "$new/Contents/MacOS/ACF" && : > "$new/Contents/Resources/.acf-window-1" || { rm -rf "$new"; return 1; }
  # No quarantine mark from the copy (the app would be refused), and a seal of its own (ad hoc, as Alacritty's is)
  if command -v xattr >/dev/null 2>&1; then xattr -dr com.apple.quarantine "$new" 2>/dev/null || true; fi
  if command -v codesign >/dev/null 2>&1; then codesign --force --deep -s - "$new" >/dev/null 2>&1 || true; fi
  if [[ -e "$MAC_WIN_APP" ]]; then mv "$MAC_WIN_APP" "$old" || { rm -rf "$new"; return 1; }; fi
  if ! mv "$new" "$MAC_WIN_APP"; then
    if [[ -e "$old" ]]; then mv "$old" "$MAC_WIN_APP" || true; fi
    rm -rf "$new"; return 1
  fi
  rm -rf "$old"
  printf '%s\n' "$MAC_WIN_APP"
}
