# wt-profile.jq: idempotently apply the uniform Linux Tokyo Night UI, JetBrains Mono font,
# padding, cursor, ACF logo icon, and keybindings to Windows Terminal's settings.json.
# Usage: jq -f _tools/wt-profile.jq --arg d "$DISTRO" --arg g "$UUID" --arg i "$ICON" settings.json

def norm_keys:
  if type == "string" then [ascii_downcase]
  elif type == "array" then map(tostring | ascii_downcase)
  else []
  end;

{
  name: "ACF Tokyo Night",
  background: "#1A1B26",
  foreground: "#C0CAF5",
  cursorColor: "#C0CAF5",
  selectionBackground: "#33467C",
  black: "#15161E",
  red: "#F7768E",
  green: "#9ECE6A",
  yellow: "#E0AF68",
  blue: "#7AA2F7",
  purple: "#BB9AF7",
  cyan: "#7DCFFF",
  white: "#A9B1D6",
  brightBlack: "#414868",
  brightRed: "#F7768E",
  brightGreen: "#9ECE6A",
  brightYellow: "#E0AF68",
  brightBlue: "#7AA2F7",
  brightPurple: "#BB9AF7",
  brightCyan: "#7DCFFF",
  brightWhite: "#C0CAF5"
} as $scheme |

# The same codes config/alacritty/alacritty.toml sends (tmux user-keys): Alt+W = a new chat beside
# this split, Ctrl+Alt+Esc = the ACF menu (Windows keeps Win+Esc for itself). Alt+Shift+Q and
# Alt+Shift+R need nothing here: tmux binds them itself and passes them on outside a council.
[
  { command: { action: "sendInput", input: "\u001b[96~" }, keys: "alt+w" },
  { command: { action: "sendInput", input: "\u001b[96~" }, keys: "alt+shift+w" },
  { command: { action: "sendInput", input: "\u001b[99~" }, keys: "ctrl+alt+escape" }
] as $acf_actions |

.schemes = ([(.schemes // [])[] | select(.name != "ACF Tokyo Night")] + [$scheme]) |

(.profiles //= {}) |
(.profiles.list //= []) |
(if any(.profiles.list[]; .name == "Fleet") then
  .profiles.list |= map(
    if .name == "Fleet" then
      . + {
        icon: (if (.icon // "") == "" or .icon == "⌨️" then $i else .icon end),
        colorScheme: "ACF Tokyo Night",
        font: ((.font // {}) + { face: "JetBrains Mono", size: 11.5 }),
        padding: "8, 6, 8, 6",
        cursorShape: "filledBox"
      }
    else . end
  )
else
  .profiles.list += [{
    name: "Fleet",
    guid: ("{" + $g + "}"),
    commandline: ("wsl.exe -d " + $d + " --cd ~ -- $HOME/.local/bin/agents"),
    icon: $i,
    startingDirectory: null,
    closeOnExit: "always",
    colorScheme: "ACF Tokyo Night",
    font: { face: "JetBrains Mono", size: 11.5 },
    padding: "8, 6, 8, 6",
    cursorShape: "filledBox"
  }]
end) |

(([(.actions // []), (.keybindings // [])] | add | map((.keys // empty) | norm_keys) | add) // []) as $have |
.actions = ((.actions // []) + [$acf_actions[] | select(.keys as $k | ($have | index($k)) | not)])
