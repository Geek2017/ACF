#!/usr/bin/env bash
# build.sh: build the desktop app (Rust, with Tauri) on the machine it is for.
#
#   bash desktop/tools/build.sh         build it: <build folder>/target/release/acf-desktop
#                                       on a Mac also the app: <build folder>/dist/ACF Desktop.app
#   bash desktop/tools/build.sh test    run the Rust tests (cargo test)
#   bash desktop/tools/build.sh test-app  build the program desktop/test/smoke.sh drives:
#                                       <build folder>/acf-desktop-test, with the tests' hooks in it
#                                       (it can run a script in its page and write a file when asked
#                                       on its command line: never install that one)
#   bash desktop/tools/build.sh install build it, then put it where the desktop finds it:
#                                       a Mac: /Applications/ACF Desktop.app
#                                       Linux: ~/.local/bin/acf-desktop and a launcher entry
#                                       (~/.local/share/applications/acf-desktop.desktop, icon acf)
#
# The build folder is ~/.cache/acf-desktop (ACF_DESKTOP_BUILD names another). It is not inside
# the project on purpose: the project may sit on a disk where a build is slow.
# Needs cargo. On Linux also the packages libwebkit2gtk-4.1-dev and libgtk-3-dev. A Mac's app is
# built on a Mac: Rust cannot make one elsewhere without Apple's own files.
set -euo pipefail
HERE="$(cd "$(dirname "$0")/../.." && pwd)"
SRC="$HERE/desktop"
B="${ACF_DESKTOP_BUILD:-$HOME/.cache/acf-desktop}"
what="${1:-build}"
case "$what" in build|test|test-app|install) ;; *) sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;; esac
command -v cargo >/dev/null || { echo "build.sh: cargo is needed (https://rustup.rs)" >&2; exit 1; }
mkdir -p "$B"
export CARGO_TARGET_DIR="$B/target"
cd "$SRC/src-tauri"
if [[ "$what" == test ]]; then exec cargo test; fi
if [[ "$what" == test-app ]]; then
  cargo build --release --features custom-protocol,test-hooks
  cp "$B/target/release/acf-desktop" "$B/acf-desktop-test.new" && mv -f "$B/acf-desktop-test.new" "$B/acf-desktop-test"
  # the program with the hooks does not stay where the real one is built and installed from
  rm -f "${B:?}/target/release/acf-desktop"
  echo "test program: $B/acf-desktop-test"
  exit 0
fi

# custom-protocol: the program carries its page (desktop/ui) inside it
cargo build --release --features custom-protocol
BIN="$B/target/release/acf-desktop"
[[ -x "$BIN" ]] || { echo "build.sh: cargo made no program at $BIN" >&2; exit 1; }
echo "program: $BIN"
if [[ "$(uname -s)" != Darwin ]]; then
  [[ "$what" == install ]] || exit 0
  # Linux: the program beside the fleet's own, and an entry in the desktop's launcher. The icon
  # "acf" is the fleet's logo, which _tools/install.sh puts in ~/.local/share/icons.
  mkdir -p "$HOME/.local/bin" "$HOME/.local/share/applications"
  cp "$BIN" "$HOME/.local/bin/acf-desktop.new" && mv -f "$HOME/.local/bin/acf-desktop.new" "$HOME/.local/bin/acf-desktop"
  cat > "$HOME/.local/share/applications/acf-desktop.desktop" <<ENTRY
[Desktop Entry]
Type=Application
Name=ACF Desktop
GenericName=Agentic CLI Fleet
Comment=The Agentic CLI Fleet as a desktop app: the fleet with a sidebar of projects and agents
Exec=$HOME/.local/bin/acf-desktop
Icon=acf
Terminal=false
Categories=Development;
StartupWMClass=acf-desktop
ENTRY
  echo "installed: $HOME/.local/bin/acf-desktop and its launcher entry (ACF Desktop)"
  exit 0
fi

# A Mac wants an app: a folder with the program, its icon and a list of what it is
APP="$B/dist/ACF Desktop.app"
version=$(sed -n 's/^version = "\([0-9.]*\)"$/\1/p' Cargo.toml | head -n 1)
rm -rf "${B:?}/dist/ACF Desktop.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/acf-desktop"
python3 "$SRC/tools/make-icns.py" "$HERE/share/icons/hicolor" "$APP/Contents/Resources/acf.icns"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>ACF Desktop</string>
  <key>CFBundleDisplayName</key><string>ACF Desktop</string>
  <key>CFBundleIdentifier</key><string>io.github.acf.desktop</string>
  <key>CFBundleExecutable</key><string>acf-desktop</string>
  <key>CFBundleIconFile</key><string>acf</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${version:-0.0.0}</string>
  <key>CFBundleVersion</key><string>${version:-0.0.0}</string>
  <key>LSMinimumSystemVersion</key><string>10.15</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
</dict>
</plist>
PLIST
codesign --force --deep -s - "$APP" >/dev/null 2>&1 || echo "build.sh: could not sign $APP (it may still run)" >&2
echo "Mac app: $APP"
[[ "$what" == install ]] || { echo "Install it:  bash desktop/tools/build.sh install"; exit 0; }
# Not over a running app: its program would change under it. The old app is moved aside first.
if pgrep -f '/Applications/ACF Desktop.app/Contents/MacOS/' >/dev/null; then
  echo "build.sh: ACF Desktop is running: quit it, then run this again" >&2; exit 1
fi
if [[ -e "/Applications/ACF Desktop.app" ]]; then
  rm -rf "/Applications/ACF Desktop.app.old"
  mv "/Applications/ACF Desktop.app" "/Applications/ACF Desktop.app.old"
fi
cp -R "$APP" "/Applications/ACF Desktop.app" && rm -rf "/Applications/ACF Desktop.app.old"
echo "installed: /Applications/ACF Desktop.app  (open -a 'ACF Desktop')"
