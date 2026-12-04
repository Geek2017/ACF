# Agentic CLI Fleet (ACF)

One terminal window that runs many coding agents at once, each in its own tab or split, on one machine: a Linux desktop, a headless Ubuntu server over SSH, a Mac, or Windows ([what each one gets](#on-other-machines)). Claude Code, Codex, Gemini CLI and Antigravity sit side by side; the fleet keeps them inside a memory and CPU budget, shows what each one is doing, and keeps a log of every conversation.

This folder is **where the fleet lives**. Its programs and its tmux config run from here: the usual home-folder paths (`~/.local/bin/agents`, `~/.local/bin/afc-*`, `~/.tmux.conf`, …) are links to the files in this folder, so an edit here is live at once (programs on their next call, the tmux config after Ctrl+B then R).

Three things stay as real files in the home folder, with a copy kept here: the resource guard (`autonice`, `jobq`, `keepawake-agents`), the systemd units, and the machine's own lists (accounts, projects, prices). They must keep working when this drive is not mounted, and the lists hold real account names. `bash _tools/collect.sh` refreshes those copies.

Moved here: 2026-11-16, on the Kubuntu 24.04 workstation.

**If this drive is not mounted or this folder is moved**, the links break and the fleet will not start. The last home-folder copies are in `~/.local/share/acf-home-backup-20261116/` with restore steps in its `README.txt`; after a move, `bash _tools/install.sh --apply` from the new place re-points the links.

## What it does

| Capability | What you get |
|---|---|
| **Many agents, one window** | One tab per project and any number of splits inside it. Each split runs Claude Code, Codex, Gemini CLI, Antigravity or a plain terminal, started fresh, in plan mode (read-only for Codex) or with no permission prompts. A new project tab starts Claude, or, with `start-agent ask` in `~/.config/agents/settings`, asks which of them to start. Each keeps a checklist of its steps while it works, as in the Claude app: the fleet switches Claude Code's task list on in every pane (`tmux/tmux.conf`), and the other three have theirs on already. |
| **Picks up where you stopped** | After a restart `agents` reopens every tab and every split as it was: each agent on its own account and chat, the same sizes, minimised splits still minimised. A chat that is already open in another window gets a note instead of a second agent. |
| **Several accounts per tool** | Alt+G moves the agent in a pane to another account (Claude keeps the same chat) or to another tool. A new split starts on the account of the pane it came from. The Alt+G list shows what each Claude account has used of its plan limits and which has the most room, and a warning comes when a pane's account passes 90%. An agent moved to another tool can be handed the chat so far. A label can stand in for an account name on a shared screen. |
| **Shows what every agent is doing** | A tab's name is underlined while an agent in it works, and the tab blinks when one has finished or is waiting for an answer. When you are not looking at that tab, a desktop notification says so, and a click on it brings the tab up. Alt+L lists every agent in the fleet with what it is doing. Each pane's header shows tool, account, model, effort, tokens, share of the model's window, cost and plan limits. |
| **A window manager for splits** | Move, merge, minimise, maximise and close with a key or a click on the pane header. A thin scrollbar through the chat, copy longer than one screen, paste of text or an image. |
| **A folder of its own for a split** | A split can start in its own git worktree, on its own branch. Two agents in one project then no longer write over each other's files; one agent's work comes back with an ordinary `git merge`. |
| **A resource budget** | Every agent and everything it starts runs in one capped group: 3 CPU cores, slowed at 12 GB of memory, stopped at 14 GB. Near that limit the fleet refuses to start another agent, rather than slow down the ones already running. Builds, tests and agents get lower priority. At most 2 heavy jobs and 3 dev servers run at once; the rest wait their turn. The machine stays awake while agents work. |
| **A permanent chat log** | Every 15 minutes each tool's chat records are copied into the project they belong to, as one file: a searchable database, with secrets replaced by `[redacted]`. No model is asked, so it costs no tokens. |
| **Plan limits and cost at a glance** | Session and weekly limits per account for Claude, Codex and Antigravity, and what each conversation would cost at list prices. |
| **Rebuilds from this folder** | `install.sh` sets a machine up; `build-tmux.sh` builds the patched tmux with no download and no sudo; `build-deb.sh` makes the installer, a `.deb` for an Ubuntu desktop. `agents --doctor` checks that everything is in place; `test-fleet.sh` tries the launcher on a throw-away fleet. |

## What you see

```
── [C / acct] [C5.5-Opu X] [T:265k 26% $22.24] [S0% W4%] ───────────── [↔ – □ ✕]     pane header
   ... the agent ...                                                          ▎          scrollbar
 ACF | 1 ProjectA | 2 ProjectB   ◀  ▶  [C:27%|R:47%|D:3%|F:5 C:6% 1.5G/10G]  ▣ 1     bottom bar
```

**Pane header**, one per split:

| Field | Meaning |
|---|---|
| `[C / acct]` | which tool (C Claude, X Codex, G Gemini, A Antigravity) and which account |
| `[C5.5-Opu X]` | model and effort: maker letter, version, 3 letters of the name, effort (L M H X) |
| `[T:265k 26% $22.24]` | tokens the chat holds, share of the model's window, cost (`~$` = estimated from list prices) |
| `[S0% W4%]` | plan limits used: 5-hour session, week (plus a per-model cap when that model is in use) |
| `[↔ – □ ✕]` | move, minimise, maximise, close: for that split |

**Bottom bar**: tabs, previous / next tab, then the figures, and `▣ N` when N splits are minimised.

| Figure | Meaning |
|---|---|
| `C:27%` `R:47%` | CPU and RAM of the whole machine, everything on it, not only the fleet |
| `D:3%` | how busy the busiest disk is. A high figure means every project on that disk waits, with CPU and RAM to spare |
| `F:5` | agents running in the fleet |
| `C:6%` after it | the fleet's own share of the machine's CPU. `C:96%` with `F:2 C:5%` means the load is something else |
| `1.5G/10G` | the agents' own memory against the point where the fleet is slowed down |

C, R and D turn red at 85%. D and the fleet's C need Linux with an `agents.slice`; elsewhere they are left out.

## Keys

| Key | Does |
|---|---|
| Alt+1 … Alt+0 | jump to tab 1 … 10 |
| Alt+\ / Alt+- | split right / below, with a menu of what to start there. A tab holds at most 6 splits, 3 x 2: the first 3 side by side, then each new one goes under a column, left to right (Alt+- goes below this split while its column has room) |
| Alt+G | change the agent or account in this pane |
| Alt+M | pick the model or effort (Claude, Gemini) without the agent's own tall picker. Gemini's effort is one setting for every Gemini (it has no effort command): the pane's Gemini starts again on the same chat to take it, when it is idle at an empty prompt |
| Alt+L | list every agent in the fleet with what it is doing; pick one to go to it |
| Alt+K | the council about the project you are in, as a split inside that project's tab (everyone's answers in its own pane; Alt+K again brings it to the front; Alt+Shift+K, a council about no project, opens a tab of its own). Formats (`/format`, or `/settings` / clickable `⚙ settings` on the bar for a persistent popup with Back buttons that never vanishes): Open Forum (the modes, ending after `/rounds`), British Parliamentary debate (8 positions PM, DPM, LO, DLO, MG, GW, MO, OW — assign any model from Claude, Codex, Gemini, Antigravity, Copilot or OpenCode per position, then the judge ranks the benches) and Win Stake (everyone tries to win everyone over for `/rounds` rounds, at most 12, then votes; the judge announces the winner and sums up the top 3); `/sim N [QUESTION]` runs `N` independent Monte Carlo trials (1–20) in the active format and tallies win rates and stability. In a tab of its own the council is a group chat of every signed-in LLM and the agents you make, on the topic you raise, dealt into an even grid (one pane per member, each with its own scroll and a spinner while it thinks; you type in the strip at the bottom, which shows no answers). Each pane's header shows the model and effort that member runs on; Alt+M (or m) in its pane changes them. Answers are short and direct (at most 60 words; `/length N`). Tag `@name`; `/mode order`: everyone answers at once, then round the table one by one (`/rounds N`, 0 = none); `/mode roast`: all at once, then roasting each other round after round until Ctrl+C (`/rounds N` to cap it); `/mode` alone switches modes. Footers an agent's project adds (SITREP, You:, greetings) are taken off |
| Alt+W | new chat beside this one: a new split on the right with the same agent, account, mode and folder; this chat stays open (the + in the header) |
| Alt+J | move this split: left, right, up, down, merge under a neighbour, own column |
| Alt+H / Alt+U | minimise this split / bring a minimised one back |
| Alt+E | this project's tab on or off the express lane: first call on the fleet's CPU and its memory kept when the fleet is busy, the fleet's total unchanged (⚡ in the header; `agents --express`) |
| Alt+Z | maximise this split to the whole tab, and back |
| Alt+Q | close this split (asks first, in a pop-up in the centre: close it, minimise it instead, or keep it) |
| Alt+S / Alt+X | show another tab beside this one / send this pane to its own tab |
| Alt+N / Alt+C | add a project folder as a new tab / plain terminal tab |
| Ctrl+V | paste text or an image |
| Ctrl+A | in an agent's chat box (Claude, Codex, Gemini, Copilot, Antigravity, OpenCode) select everything typed, highlighted; then Backspace/Delete deletes it, Ctrl+X cuts, Ctrl+C copies, typing replaces it, Esc leaves it. Ctrl+A twice: the start of the line. Elsewhere Ctrl+A is unchanged (`afc-select`) |
| Alt+I | the code view of this pane's folder, full screen: the code on the left with line numbers and tabs, its files on the right, the code coloured by language (Python, shell, JS/TS, C-like, PowerShell, SQL, config, JSON, Markdown). View, edit and delete only: Ctrl+S saves, Ctrl+K deletes a line, Ctrl+Z / Ctrl+Y undo / redo, long lines wrap (Alt+Z: scroll sideways instead), scrollbars to drag or click, drag the line between code and files to resize them, ☰ hides the files, Delete on a file in the tree deletes it (asks first), Ctrl+E switches between code and files, Ctrl+Q closes (asks when something is not saved). No run, build or extensions (`afc-ide`) |
| Ctrl+click, scroll, Ctrl+click | copy a stretch longer than one screen |
| Ctrl+B then R | reload the config |

Everything with a button also lights up under the pointer and can be clicked, menus included.

## Commands

| Command | Does |
|---|---|
| `agents` | open the fleet, or attach to it if it is running; a start reopens the saved tabs and splits |
| `agents --fresh` | start with one pane per project instead of the saved splits |
| `agents --layout` | show the saved tabs and splits: what the next start reopens |
| `agents --overview` | every agent in one list: tab, working / waiting / done, tokens, cost, limits |
| `agents --sleep [pane\|@name\|all]` | put an idle Claude split to sleep: its process ends and its memory is freed, the split, its name and its chat stay (`all` = every one idle now; no target = list the sleeping ones). Never one that works, waits for you, holds unsent text or runs background agents. The watcher does the same by itself after `auto-sleep` hours at rest (settings; default 4, `off` = never); the tab on screen is left alone |
| `agents --wake <pane\|@name>` | wake a sleeping split on its own chat, account and mode; Enter in the split does the same |
| `agents --view [unified\|compact\|classic] [pane\|all]` | how agents draw their chat: `unified` runs every provider (`claude`, `codex`, `gemini`, `agy`, `copilot`, `opencode`) behind one clean CLI UI (`afc-chat`: short task checklist + 1-line live running bash/tool bar, steps folded, keeping the tmux scrollbar); `compact` puts Claude in its fullscreen focus view; `classic` runs the native CLIs with the tmux scrollbar; with a pane or `all`, restarts idle panes in that view |
| `agents --express [project]` | list the express lane, or put a project's tab on it / take it off (the same as Alt+E); kept in `~/.config/agents/express`, applied again when the tab is opened, restored or split |
| `agents --worktrees` | the work folders made for splits; `--prune` removes the finished ones |
| `agents --doctor` | check that links, hooks, services and the watcher are in place; changes nothing |
| `agents --add [folder] [name]` | add a project (default: this folder); opens its tab if the fleet is up |
| `agents --status` | list the tabs and the fleet's memory |
| `agents --dry-run` | show what would open, start nothing |
| `agents --accounts` | list every tool's accounts and who is signed in to each |
| `agents --usage` | plan limits per Claude account |
| `agents --add-account <tool> [name]` | add an account for `codex`, `agy`, `gemini` or `copilot`, then sign it in. Also in the Alt+G menu: "Add or sign in an account..." |
| `agents --sign-in <tool>:<account>` | sign in an account that is already listed (`opencode:main` adds an OpenCode sign-in) |
| `agents --as <account>` | run Claude on that account in any terminal (`gemini:<account>`, `codex:<account>`, `agy:<account>` for the others) |
| `agents --kill` | stop every agent (asks first) |
| `afc-chat [claude\|codex\|gemini\|agy\|copilot\|opencode]` | the provider-agnostic unified CLI UI in any terminal: short task checklist box, 1-line live running bash/tool indicator, folded turn summary (`Ctrl+O` or `/steps` expands), `/mode`, `/model`, `/provider`, and `/native` to drop into the tool's own CLI on the same session |
| `afc-council` | the council in this folder, in any terminal (`/help` inside lists its commands; `/agent new NAME LLM PERSONA` makes an agent) |
| `agents --room` | is there memory for one more agent? (the walls a split is checked against); exit 1 and the reason when not |
| `afc-logs search WORDS` | search this project's chat log (`--all` for every project) |
| `afc-logs threads`, `afc-logs show THREAD` | list the threads, print one |
| `afc-logs time [THREAD]` | where a thread's time went: the model thinking and writing, each tool (calls, total, longest), waiting for you, and its longest steps. Worked out from the times the steps were logged at; no THREAD means this project's latest. Gemini logs most tool calls only when they end, so its tool time is partly counted as the model's |
| `afc-logs prune-md` | remove the readable `.md` files earlier versions wrote beside the database (`--all` for every project, `--dry-run` to look first) |
| `afc-rules show` | what the rule check found in this TokenOps project (`--all` for every project in the fleet) |
| `afc-rules replay` | judge the last two weeks of chats in TokenOps projects as the check would have (`--days N`, `-v` per turn); changes nothing |
| `afc-rules install`, `afc-rules doctor` | add the rule check's hooks to the tools' settings: Claude, Codex, Gemini, Antigravity, and Copilot (its prompt hook only) (`--dry-run`, `--remove`); see what is in place |
| `afc-rules verify` | proof that the Config tab's modes (Doctrine, Mental Model, STE, DO-178C, Search hygiene) reach the agents: for each fleet pane, its agent, what its prompts should carry and what its last prompt carried (`✓`), or `✗` when that agent has no hook (OpenCode) |
| `afc-rules memory [folder...]` | keep Claude's own memory inside each TokenOps project, in `_ai/memory/`, instead of `~/.claude/projects/` (`--dry-run` to look first) |
| `jobq <command>` | run a heavy command when a slot is free, instead of being paused |
| `jobq --status`, `autonice --status` | who holds the slots, what is throttled |
| `bash _tools/test-fleet.sh` | try the launcher on a throw-away fleet: about 100 checks in three to four minutes, nothing real is touched |
| `bash _tools/test-sleep.sh` | try sleep and wake (`agents --sleep`, `--wake`, auto-sleep) with a stand-in Claude on a tmux of its own: 48 checks in about 15 seconds, no real agent is touched |
| `bash _tools/test-idle.sh` | try the idle stop of `autonice` on made-up dev servers: 16 checks in about two minutes, nothing real is stopped |
| `bash _tools/test-single.sh` | try the duplicate stop of `autonice` on made-up dev servers: 35 checks in about two minutes, nothing real is stopped |
| `bash _tools/test-copy.sh` | try the clean copy (`bin/afc-copy`) on sample selections and on a tmux of its own: 22 checks in a few seconds, your clipboard is not touched |
| `bash _tools/test-council.sh` | try the council with stand-in LLMs (no model is asked), its grid on a tmux of its own: 122 checks in about a minute and a half |
| `bash _tools/test-even.sh` | try splitting, closing, minimising, repairing and the guard (`bin/afc-even`) on a tmux of its own, pressing the real keys: 45 checks in about 25 seconds |
| `afc-even --fix` | a tab whose splits have run past its right edge (out of sight): share it out again; a tab that fits is left alone |
| `bash _tools/test-turn.sh` | try the turn stop of `autonice` on made-up dev servers and a made-up fleet (its own tmux): 26 checks in about two minutes, nothing real is stopped |
| `bash _tools/test-rules.sh` | try the rule check on a made-up TokenOps project and chat files of each tool: 42 checks, a few seconds |

## How it works

A turn runs top to bottom: a model answers, the agent in the pane acts on the answer, and the fleet's programs turn what the agent did into what you see and what is kept.

```mermaid
flowchart TB
  you(["You<br>a prompt, typed in a pane"])

  subgraph llm["1 · LLMs"]
    anthropic["Anthropic<br>Claude models"]
    openai["OpenAI<br>GPT models"]
    google["Google<br>Gemini models"]
  end

  subgraph fleet["2 · ACF agents"]
    claude["Claude Code"]
    codex["Codex"]
    gemini["Gemini CLI"]
    agy["Antigravity"]
  end

  subgraph acf["3 · ACF programs"]
    guard["agents.slice, autonice, jobq<br>the resource budget"]
    mark["agents --mark<br>busy, done, wait"]
    bar["afc-bar<br>claude-usage, llm-usage"]
    logs["afc-logs<br>every 15 minutes"]
    rules["afc-rules<br>the project's own rules"]
  end

  subgraph out["4 · Output"]
    work["The work<br>files edited, commands run<br>in the project folder"]
    signals["Tab signals<br>underline = working<br>blink = done or waiting"]
    header["Pane header, bottom bar<br>model, tokens, cost, limits"]
    store["Chat log<br>project/logs/acf<br>one database per project"]
    verdict["Rule check<br>✓ / ✗ in the pane header<br>logs/acf/rules.log"]
  end

  you <-->|"prompt ↓<br>reply ↑"| fleet
  anthropic <-->|"prompt, tool results ↑<br>reply, tool calls ↓"| claude
  openai <--> codex
  google <--> gemini
  google <--> agy

  fleet -->|"tool calls"| guard --> work
  fleet -->|"hooks"| mark --> signals
  fleet -->|"status line,<br>chat records"| bar --> header
  fleet -->|"chat records<br>on disk"| logs --> store
  fleet -->|"hooks: prompt, turn end"| rules --> verdict
  rules -.->|"reminder,<br>or sent back to fix"| fleet
```

### 1 · The LLMs

The models run on their makers' servers, not on this machine. Each agent talks straight to its own maker, over the account its pane is on.

| Agent | Models | An account is |
|---|---|---|
| Claude Code | Anthropic's Claude | a Claude config folder (`CLAUDE_CONFIG_DIR`) |
| Codex | OpenAI's GPT | a Codex home folder (`CODEX_HOME`) |
| Gemini CLI | Google's Gemini | a Gemini home folder (`GEMINI_CLI_HOME`), on an API key or an enterprise sign-in |
| Antigravity | Gemini, and the Claude and GPT models Google offers through it | a stand-in home folder with its own Google sign-in, kept in a file there (`AGY_CLI_FORCE_FILE_TOKEN_STORAGE`); the main account's is in the system keyring |

The fleet runs no model and sits in none of these requests. It decides where an agent runs: which folder, which tool, which account, which mode. Its own programs ask no model anything either: the header figures and the chat log are read from files the tools already keep, and the plan limits from each maker's usage figures.

**Changing the account or tool in a pane** (Alt+G)

1. The menu lists every account of every tool, with who is signed in. Each Claude account shows what it has used of its plan limits, and the one with the most room is marked.
2. Another Claude account: the pane restarts on that account and resumes the same chat. All Claude accounts share one chat store and one global `CLAUDE.md` through links; only the sign-in differs. Extra Codex (`AGENTS.md`), Gemini and Antigravity (`GEMINI.md`) accounts link to their main account's global rules too, when an agent starts on them; a file they had of their own is kept as `.bak-<date>`. Each tool still has a global rules file of its own (`~/.claude/CLAUDE.md`, `~/.codex/AGENTS.md`, `~/.gemini/GEMINI.md`, `~/.config/opencode/AGENTS.md`, `~/.copilot/copilot-instructions.md`): `agents --doctor` says when their texts differ or a tool has none, and making the others links to one of them keeps a rule the same in every tool. The move is remembered, so a restart reopens that chat on that account.
3. Another tool: chats do not carry over between tools, so a second menu asks what the new agent starts from. "This chat" brings the chat log up to date and starts the agent with one instruction: read that chat's log (secrets already taken out) and say where the work stands. That costs the new agent the tokens of what it reads. The other choice is a new chat.
4. When an agent ends a turn and its account has used 90% or more of a plan limit, a notification says so and names the account with the most room. It is said once per account in half an hour.

### 2 · The ACF agents

An agent is one of the tools running in a split of the fleet's tmux window: one tab per project, any number of splits per tab. Four are wired in fully (Claude, Codex, Gemini, Antigravity). Three more can be started, switched to, split and restored, and show in the pane header by letter:

| Agent | Letter | What it is | Accounts and sign-in | Not wired in yet |
|---|---|---|---|---|
| **Copilot** (`copilot`) | H | GitHub Copilot CLI (`npm install -g @github/copilot`, Node 22+) | `config/agents/accounts-copilot`: a `COPILOT_HOME` per account. `agents --as copilot:main login` | model, tokens and cost in the header; plan limits; the chat log; a council seat; the rule hooks |
| **OpenCode** (`opencode`) | F | the terminal agent Cloudflare documents for its models (Workers AI, AI Gateway); Cloudflare has no terminal agent of its own (`npm install -g @opencode/cli`) | one line in `config/agents/accounts-opencode`: OpenCode has no folder switch and keeps several sign-ins itself. `agents --as opencode:main auth login`, then pick Cloudflare and give the account ID and API token | the same, and working / done in the tab (it keeps its chats in one database, with no file to watch); it has no start flag for plan mode
| **Devin** (`devin`) | D | Cognition's terminal agent (`curl -fsSL https://cli.devin.ai/install.sh \| bash`, a user-only install in `~/.local`) | one line in `config/agents/accounts-devin`: Devin has no folder switch. `agents --sign-in devin:main` runs `devin auth login` | model, tokens and cost in the header; plan limits; the chat log; a council seat; the unified view (`afc-chat`). Its rule hooks are Claude's: Devin reads `~/.claude/settings.json` and `~/.claude/CLAUDE.md` itself, and `afc-rules` tells its runs apart by the process above the hook | |

Each runs with fresh, plan (Copilot) and no-asking starts from the split menu (Alt+\\), the start menu of a new tab and the account menu (Alt+G). OpenCode is started with `--standalone`, a server of its own per pane, so it ends with its pane and stays inside the fleet's budget. Devin is started with `--process-model in-process` for the same reason: by default its agent runs in a background daemon that every `devin` shares, outside the pane, the pane's hooks and the budget. Devin has no plan start; its no-asking start is `--permission-mode dangerous`. In the split menu it is `s`, and `S` for no asking. The fleet tells Copilot by its command line (it is a node script whose work runs in a child called `MainThread`) and OpenCode by its program name. Both are optional: a machine without them shows neither in the menus that check.

**Starting the fleet** (`agents`, or the ACF entry in the desktop menu)

1. `agents` reads the project list, `~/.config/agents/projects`: one `<tab name> <folder>` per line.
2. It starts the tmux server inside `agents.slice`, so everything started from a tab falls under the budget.
3. Each tab in the saved layout that is still on the list comes back with all its splits (below). Any other project gets a tab with one pane: a folder with an earlier chat continues it, on the account that chat belongs to; otherwise a new chat starts.
4. The window attaches. If the fleet is already running, `agents` attaches to it; a second window gets its own view of the same agents.

**The saved layout** (`~/.local/state/afc/layout`, looked at every 20 seconds)

1. While the fleet runs, a watcher asks tmux every 20 seconds whether a tab or a split changed, and `agents --mark` leaves it a note when an agent ends a turn. Only then does it read the whole fleet and rewrite the file: per tab its name, project and tmux layout; per split the tool, the account, the chat and the folder.
2. The chat is exact for Claude (its own record of the run) and Codex (the session file it holds open). Antigravity: the conversation it holds open, else the folder's newest one, for the first Antigravity split in that folder. Gemini can only be told "the latest": the first Gemini split in a folder gets that. Any further Antigravity or Gemini split in the same folder comes back with a new chat.
3. Nothing is written unless the whole fleet could be read and did not change during the read. A layout with fewer splits than the one on file is written only after it has held still for three looks, so a closed split leaves the file about a minute later and a fleet that is going down never replaces the last good layout with half of one. `agents --kill` saves once more before it stops.
4. At the next start each split is reopened in its place, at its size, with the focus where it was, and minimised splits go back to minimised. A split started in plan mode comes back in plan mode. The agents start 2 seconds apart, not all at once; Enter in a waiting pane starts that one now. A project taken off the list stays closed. A project tab in which every agent had ended still opens with one, on the folder's last chat. `agents --fresh` starts without the saved layout.
5. Nothing opens twice. One start runs at a time (the lock `layout.start`), and so does one window opener (`layout.window`, Linux); a second one waits, then uses what is open. A saved copy of a project tab, with the same chats, is not reopened. `agents --doctor` names a second login entry (every file in `~/.config/autostart` is started, a backup copy too).
6. What you close stays closed. Alt+Q and Kill in the menus take a project off the list with its last tab and save the layout at once. A project tab that ends any other way (`exit`, Ctrl+D) leaves the list at the next save, about a minute later. Closing the window closes nothing: the fleet keeps running.

**One turn**

1. You type a prompt in a pane. The agent sends it to its model, along with what it has read of the project.
2. The model answers with text and with tool calls: read this file, edit that one, run this command.
3. The agent carries the tool calls out in the project folder and sends the results back to the model. Steps 2 and 3 repeat until the model asks for nothing more. Then the turn ends and the reply stands in the pane.
4. An agent started in plan mode only proposes changes. One with permission prompts on stops and asks before a tool call that needs your yes.

**A work folder of its own** (split menu: "New agent in its own work folder")

1. The launcher makes a git worktree of the project beside it, `<parent>/.acf-worktrees/<project>-<n>`, on a new branch `acf/<project>-<n>`, from the commit the split it came from is on. The agent starts there.
2. The pane header shows the branch after its figures, as `⎇ acf/<project>-<n>`. The chat log still files that split's chats under the project.
3. To bring the work back: `git merge acf/<project>-<n>` in the project folder. `agents --worktrees` lists the folders with their state; `agents --worktrees --prune` removes those that are finished: nothing uncommitted, every commit already in the project, no split in it. It asks first, and git does the removing without force.
4. A folder that is not a git project gets no work folder: the pane says so and starts no agent.

### 3 · The ACF programs

Five pieces stand between the agents and the output, one per arrow that leaves the agents in the diagram.

**The resource budget** (`agents.slice`, and `autonice` every 5 seconds)

1. tmux runs inside `agents.slice`, so every agent and every command a tool call starts shares one budget: 3 CPU cores, slowed at 12 GB of memory, stopped at 14 GB.
2. Processes that match `~/.config/autonice/rules` get a lower CPU and disk priority and are moved into the capped group. Priority is only ever lowered.
3. A background job that matches a `gate` rule takes a slot. With no slot free it is paused, and resumed when one frees. `jobq <command>` waits for a slot instead. A dev server that does no work at all for 3 hours (`idle dev 3h` in the rules) is stopped, whether an agent or a terminal started it: at rest it uses no CPU, a page load or a rebuild does. `autonice --status` shows each one's clock. One dev server per project folder (`single dev 10s` in the rules): a second one started in a folder that already has one is stopped about 10 seconds after it appears, whatever port it asks for, and the first one stays. It is told why on its own output. (`single dev 10s port` allows a second one on a port of its own.) And a dev server ends with the reply of the agent that started it (`turn dev 20s`): 20 seconds after a Claude agent in a fleet pane finishes its reply, the dev server it started is stopped. It is kept while that agent works or waits for your permission, and while another agent works in the same project folder. A server you start yourself, typed in a pane or a terminal, is never touched by this rule, nor is one started outside the fleet. `autonice --status` shows whose server is whose.
4. If `autonice` stops, it first resumes everything it paused.
5. **The wall.** Past 12 GB the group is throttled as a whole, so one more agent there does not get memory of its own — it slows down every agent already running. So once the fleet's real memory reaches 90% of that limit (`mem-wall` in `~/.config/agents/settings`; `0` turns it off), no new agent starts: not a new project tab (`agents --add`, Alt+N), not an agent split (Alt+Enter and the split menu), not one coming back from the saved layout. Each refusal says what is being used and how to make room, and `--add` keeps the project on the list so it opens at the next start. A **terminal** split is never refused — that may be exactly what you need in order to free the memory. The figure weighed is the fleet's *real* memory, the `anon` line of the group's `memory.stat`, which is what the bottom bar shows; not the whole charge, because that counts file cache the kernel hands back the moment anything needs it, and the two are often far apart (7 GB real inside an 11 GB charge is ordinary). `agents --status` and `agents --doctor` both say where the wall stands. Where there is no `agents.slice` to read (a Mac, or WSL without systemd) this wall is not there, and `--doctor` says so. The machine wall (RAM and CPU) still holds there.

**Tab signals** (`agents --mark`)

1. Hooks in Claude's settings call `agents --mark`: `busy` when a prompt is sent or a tool runs, `done` when the turn ends, `wait` when it asks for permission, `end` when it closes.
2. Codex has no such hooks, so the fleet's watcher reads the same from Codex's session file, which names the start and the end of every turn. Antigravity keeps no such marks, and Gemini only reports when its settings carry the hooks: for those the watcher takes "its chat file is being written" as working and 20 quiet seconds as done. That is an estimate.
3. `--mark` sets a flag on the pane and tmux draws it: the tab's name is underlined while any agent in it is busy, and the tab blinks when one finishes or waits while you are looking elsewhere. Looking at the tab clears the blink.
4. A turn that ends with a background command still running stays underlined until that command ends.
5. When an agent asks you something, or ends a turn that took 30 seconds or more, and you are not looking at its tab in a focused window, a desktop notification says which tab. "Open the tab" in it brings the Agents window and that split to the front. Estimated signals send none. `~/.config/agents/settings` turns these off or changes the 30 seconds.

**The pane header** (`afc-bar`, redrawn about once a second)

1. Claude hands its status-line data to `afc-statusline`, which saves model, effort, limits, tokens and cost for that pane.
2. `afc-bar` works out which tool and account the pane runs from the pane's own processes, reads that saved line, and adds the plan limits from `claude-usage` or `llm-usage`. Both answer from a cache and refresh it in the background, so the bar never waits.
3. Codex, Gemini and Antigravity have no status line: `afc-agent-info` reads the same facts from the chat records they keep on disk.
4. An Antigravity split that runs with no asking shows `bypass` after its figures: Antigravity's own screen shows nothing for that start flag. While a Shift+Tab switch waits for the turn's end, the header says `bypass at turn end`, or `bypass off at turn end`. A switch to bypass does not wait when Antigravity asks you (`Run this command?`, `Accept this file edit?`): there it does no work, so Shift+Tab starts the split again in bypass at once, on the same chat, and you tell it to go on.

**The chat log** (`afc-logs`, every 15 minutes)

1. The run is skipped when CPU or RAM is at 85% or more.
2. It finds the chat files that changed, for all four tools, and reads what is new.
3. Each thread goes to the project it ran in: the fleet project, else the nearest folder above with a `.git`, `CLAUDE.md`, `AGENTS.md` or `_ai`, else the folder itself. Chats run in the home folder or a temp folder go to `~/logs/acf/`.
4. Secrets are replaced by `[redacted]`, then the entries go into `logs/acf/acf.db` (full-text search), the one file a project's log is. Every sub-agent is a thread of its own, so a readable `.md` file per thread came to hundreds of files in a project; that is now off unless `log-md on` is in `~/.config/agents/settings`, and `afc-logs show` prints any thread from the database. In a git project, `logs/acf/` is added to `.gitignore`.

**The rule check** (`afc-rules`, on every prompt and at every turn end, in TokenOps projects only)

1. The rules are the project's own: the files TokenOps put in it, listed in `_ai/TOKENOPS.json`. They are looked up from the folder the agent works in (that folder, or one above it up to its git root), never from a global file. A folder without `_ai/TOKENOPS.json` gets nothing: no reminder, no check. `afc-rules doctor` also lists any global instruction file a tool would load on top (on this machine there are none).
2. On every prompt the tool's own hook adds a short reminder, about 85 tokens, naming this project's rule files by path: check `_ai/FIXES.md` before editing (with the number of fix records), keep `_ai/INDEX.md` within its budget, record finished work in `_ai/UPDATES.md`. It also says "read `_ai/INDEX.md` first" while the chat has not done so, and repeats anything the last turn left open. Claude and Codex: `UserPromptSubmit`; Gemini: `BeforeAgent`; Antigravity: `PreInvocation`, once per turn.
3. At every turn end it reads what the agent did from the agent's own chat file, with the same readers as the chat log (no model is asked), and checks it against those files. Hard rules: files changed while `_ai/INDEX.md` was never read (an entry file with an `@_ai/INDEX.md` line, as Claude's and Gemini's are, loads it, which counts as read); a file that a fix record protects (`affected_paths` in `_ai/fixes/FIX-*.md`) changed with no `check-fixes.py --path` for it and no read of `_ai/FIXES.md` or of the record; `_ai/INDEX.md` changed and over its budget. Notes: work not yet in `_ai/UPDATES.md`, a generated rule file edited, a file written outside the project (Claude's memory folder counts; temp folders do not), every skill read at once. The fix records are read as `check-fixes.py` reads them; no project script is run.
4. A hard rule broken in this turn sends the agent back, once per turn, with what is wrong and the command to run (Claude and Codex: `block`; Gemini: `deny`; Antigravity: `continue`). The agent fixes it or says why the rule does not apply, and the turn ends. Notes never send it back. `rules report` in `~/.config/agents/settings` stops the sending back; `rules off` stops the reminder and the check too.
5. Under each reply one line sums the turn up for you, for example `Stop says: ACF rules ✓ · 2 files changed · index loaded by CLAUDE.md · fix check done for src/app.js · _ai/UPDATES.md written`; with `△` it ends in the notes, with `✗` it starts with what was sent back or is still open. The model never sees that line, so it costs no tokens; `rules-recap off` in the settings hides it. Antigravity's turn-end hook has no such line. The pane header shows the same verdict after the figures: `✓ rules`, `△ N notes` or `✗ N rules`. Each finding is a line in `<project>/logs/acf/rules.log`; `afc-rules show` lists them.
6. Not seen: files changed by shell commands (`sed -i`, `cat >`, a script) and by Claude's sub-agents. A hook that fails, or takes over 20 seconds, lets the turn go on. A first check reads the whole chat file (under a second for the largest chat here, 74 MB); after that only what is new.
7. Claude's memory: Claude Code keeps notes of its own, by default in `~/.claude/projects/<project>/memory/`, which breaks "keep memory inside this project". `afc-rules memory` moves it into the project: it sets `autoMemoryDirectory` to `<project>/_ai/memory` in `<project>/.claude/settings.local.json` (Claude ignores that key in the committed `settings.json`, and takes only an absolute path), copies the notes Claude already has, and puts a link in place of the old folder, so sessions that were already running write into the project too. The old folder stays beside it as `memory.before-project-<date>`. A new TokenOps project needs `afc-rules memory` once; `afc-rules doctor` lists any that do not have it.
8. Setting up: `afc-rules install` adds the hooks to `~/.claude/settings.json`, `~/.codex/config.toml`, `~/.gemini/settings.json`, `~/.gemini/config/hooks.json` and `~/.copilot/hooks/afc-rules.json` (the prompt hook only); every account shares those files through links. Agents pick the hooks up when they next start. Codex runs a new hook only after you trust it once: `/hooks` in a Codex pane.

### 4 · The output

What a turn leaves behind, and where.

| Output | Where it lands | Made by |
|---|---|---|
| The work | the project folder: the files the agent edited and whatever its commands produced | the agent's tool calls, inside the budget |
| The reply | the pane; tmux keeps the chat history for the scrollbar | the agent |
| Tab signals | the tab's name in the bottom bar: underlined while an agent works, blinking when one is done or waiting | Claude's hooks or the watcher, then `agents --mark` |
| Notifications | the desktop, when an agent is done or waiting and you are not looking at its tab | `agents --mark`, then `agents --notify` |
| Figures | the pane header and the bottom bar: tool, account, model, effort, tokens, cost, plan limits, fleet memory | `afc-statusline` or `afc-agent-info`, then `afc-bar` |
| The chat log | `<project>/logs/acf/acf.db`, one file per project, secrets redacted | `afc-logs` |
| The rule check | TokenOps projects: a reminder with each prompt; at the turn end the pane header (`✓ rules`, `△ N notes`, `✗ N rules`), `<project>/logs/acf/rules.log`, and for a broken hard rule the agent sent back to fix it | the tools' hooks, then `afc-rules` |

## What is in this folder

"Home path" is where the machine looks for it. **link** = the home path points at this folder's file (this is the live one); **copy** = the live one is a real file at home and this is its copy.

| Path | Home path | What it is |
|---|---|---|
| `bin/agents` | link: `~/.local/bin/agents` (also as `afc`) | the launcher: opens the fleet, tabs, splits, account and split menus; saves the layout and reopens it |
| `bin/afc-bar` | link: `~/.local/bin/` (so are all `bin/afc-*` and the two usage tools) | draws the pane header and the bottom bar's figures |
| `bin/afc-statusline` | | Claude's status-line hook: records model, effort, limits, tokens, cost per pane |
| `bin/afc-agent-info` | | the same facts for Codex, Gemini and Antigravity, read from their own chat records |
| `bin/claude-usage`, `bin/llm-usage` | | plan limits per account |
| `bin/afc-logs` | | the chat log: every thread copied into `<project>/logs/acf/`, searchable, no tokens |
| `bin/afc-rules` | | the rule check of TokenOps projects: the reminder on each prompt, the check at each turn end, its hooks |
| `bin/afc-min`, `bin/afc-move` | | minimise / restore, and move / merge splits |
| `bin/afc-council` | | the council (Alt+K): each member is one read-only, one-shot run of its LLM through `agents --as`, reading the whole thread; order and roast modes, tags, made agents shared by every council (`~/.config/agents/council.json`); each project's own settings (mode, permission, models, efforts, who sits at the table; a project starts at Plan) in `<project>/logs/council/settings.json`; each meeting a folder of its own, made when the council opens and named by time and topic: `<project>/logs/council/<date>_<time>_<topic>/thread.md` and `thread.json` (git-ignored). A council about no project (Alt+Shift+K) keeps its meetings in `~/Council/<date>_<time>_<topic>/`, where its members also work, and its settings in `~/Council/settings.json`. In tmux the tab is a grid: `afc-council --view` panes follow a live feed (`$XDG_RUNTIME_DIR/afc-council/<pid>.jsonl`) and show the chair's messages and that member's answers. Per member `/model` and `/effort` (Gemini: model only), kept in the settings file. An LLM goes by the model it runs on (`@opus`, `@gpt-6-astra`; `/names llm` for `@claude`; agents with a character keep their names; `@claude` always still finds it). Order mode goes round the table until Ctrl+C, a newer message, or a pass where everyone says `Pass` (`/rounds N` for N passes, `/rounds none` for answers only). `/view one` (Alt+O, or Alt+0, from any pane of a council tab switches) shows everyone's answers in one pane, yours on the right, instead of one pane per member; kept per project. ✕ or Alt+Q on that pane opens a menu: take a member off (an agent you made is deleted), back to one pane each, or close. An agent you make has a soul, a character, rules and a memory of its own in every project: `<project>/agents/<name>/SOUL.md`, `CHARACTER.md`, `RULES.md`, `MEMORY.md` (`council-agents/` where a project has an `agents/` of its own), made when the council opens there, read before every answer (edit them and the agent changes); its `Remember:` lines go to that project's MEMORY.md, not the chat. + add, New agent… opens a form in the middle of the screen (a tmux pop-up) asking name, LLM, model (numbered, taken ones marked), character, soul and rules (`/agent new NAME LLM CHARACTER || SOUL || RULES`); `/agent del` moves its folder to `agents/_removed/`. Each agent has a lean: opposition (always against the chair), government (for the chair and its agenda) or free will (no side, the default), asked by New agent… and changed with `/agent lean NAME …`, told in its prompt and shown in its header and the roster. `/agent power NAME remove` lets an agent remove members on its own judgement (it ends an answer with `Remove: @name - why`): an agent it removes is deleted with its memory wiped; an LLM's own seat leaves the table. + add lists every agent you made, the ones at the table greyed. + add brings back only agents with a character; an LLM's seat (or an extra one) that left comes back through Another … seat, on the model picked (no @gemini2 while Gemini's own seat is off). + add (Alt+A from any pane of a council tab) opens in the middle of the screen. Alt+T (new topic), Alt+P (permission), Shift+Tab (mode) and Alt+O (view) work from any pane of a council tab, not only the chat box. Any member, an LLM's seat too, can take a side: `/lean @name opposition|government|free` or Alt+M on its pane (O, G, F). Remove everyone… (in + add and the one view's menu, or `/remove all`) takes the whole table off after asking, as ✕ on each would. + add, Another … seat asks which model: every model version that LLM can run, newest first (Codex: the account's `models_cache.json`; Claude: the models the account knows in `.claude.json`; Antigravity: `agy models`, each model once at high; Gemini: the models its CLI names; the last two read in the background when a council opens, cached in `~/.cache/afc-council/models.json`), a model a member already runs greyed with who has it; no two members without a character run the same model (`/model`, `/seat` and `/agent more` refuse it, and Alt+M greys them too). ✕ on a member's header deletes an agent you made for good (`/remove`); on an LLM's own seat it only benches it (+ add brings it back). The chat box grows as you type past its edge (up to 8 lines) and shrinks back after you send. Ctrl+C inside it stops a round. In the chat box Ctrl+A selects everything typed (again: to the start), Shift+arrows, Shift+Home/End and Ctrl+Shift+←/→ select a part; Backspace/Delete deletes the selection, Ctrl+X cuts it, Ctrl+C copies it (clipboard and tmux buffer, through `afc-copy --raw`; Ctrl+C with nothing selected still stops a round), typing or Ctrl+V replaces it. ↑/↓ move a row inside a long message and step through earlier messages only from its first or last row; Ctrl+←/→ (or Alt) move a word (GNU readline 8.1+; libedit keeps Tab only) |
| `bin/afc-even` | | evens out the row or column of splits that changed after a split, close, minimise or restore, a top/bottom stack counted as one column. Used instead of tmux 3.8's own `select-layout -E`, which leaves a stack out of the count and pushes it past the tab's right edge (a split below, or closing a split, then looked like every split had closed). `--fix` repairs a tab already broken that way A split is also never left out of sight: when one ends up past the tab's edge, or squeezed below 8 columns x 3 lines (the window got too small, or a border was dragged over it), `afc-even --guard` (started by `afc-reflow` after each layout change) shares the tab out again or minimises that split, which keeps running (Alt+U brings it back) |
| `bin/afc-reflow`, `bin/afc-gap` | | make Claude redraw after a resize, and close the gap its pop-ups leave |
| `bin/afc-longcopy`, `bin/afc-model-menu` | | long copy, and the Alt+M menu |
| `bin/afc-gemini-bypass` | | `on` stops Gemini's two forced prompts in YOLO (bypass) mode, by changing the installed Gemini CLI: it has no setting for them. They guard against prompt injection, so it is off until turned on, per machine; `off` puts Gemini's code back. Put in again before each Gemini start, as an update undoes it |
| `bin/afc-gemini-effort` | | Gemini's effort (low, medium, high, xhigh, or each model's own): a thinking level per model in `~/.gemini/settings.json` (`modelConfigs.customOverrides`, the fleet's lines marked `"afc": "effort"`), which every Gemini reads when it starts and sends with every call to that model. Used by Alt+M and the council; `afc-gemini-effort show` says what each model gets |
| `bin/afc-copy` | | what a mouse copy puts on the clipboard: the text without the agent's quote bar, marks and margin, with the lines the pane's width broke joined again (it is tmux's `copy-command`). Short lines of code, list items and tables keep their breaks. Shift+drag is still Alacritty's own selection: the screen exactly as shown |
| `bin/afc-splash` | | the splash: a small white rectangle with the logo's animation, the name, and a bar that fills over 5 seconds. It plays when the fleet window opens and no window shows the fleet yet, and the window opens once it is done; also during the `.deb`'s first run. A click or Esc ends it sooner; `splash off` in `settings` turns it off |
| `bin/autonice`, `bin/jobq`, `bin/keepawake-agents` | copy: `~/.local/bin/` | the resource guard: renices, caps and queues heavy jobs; keeps the machine awake while agents work |
| `lib/afc/pb.py` | link: `~/.local/lib/afc/` | reads Antigravity's binary records |
| `tmux/tmux.conf` | link: `~/.tmux.conf` | all keys, bars, hooks and the scrollbar |
| `tmux/afc-tmux-3.8.patch` | copy: `~/.local/opt/tmux-3.8/` | the changes to tmux 3.8 the fleet needs (below) |
| `tmux/src/`, `tmux/deps/`, `tmux/SHA256SUMS` | | the tmux 3.8 source, the build packages, and their checksums: what `build-tmux.sh` builds from |
| `config/agents/` | copy: `~/.config/agents/` | account lists per tool, project list, price table, labels, `settings` (notifications, limit warning, start gap) |
| `config/systemd/user/` | copy: `~/.config/systemd/user/` | `agents.slice` (the budget), `autonice`, the chat-log timer |
| `config/autonice/rules` | copy: `~/.config/autonice/` | which programs get throttled or queued |
| `config/alacritty/` | copy: `~/.config/alacritty/` | the terminal the fleet window runs in |
| `config/claude/`, `config/gemini/` | | only the fleet's keys from those tools' settings, to merge by hand |
| `share/` | link: `~/.local/share/`; the desktop launcher `applications/agents.desktop` is a copy (KDE refuses to start a launcher that is a link to a file outside its own folders) | the desktop launcher, the window-raise script, the no-browser stand-ins |
| `logo.png`, `share/icons/`, `share/acf/` | copy: `~/.local/share/icons/`, `~/.local/share/acf/` | the logo (an animated PNG: its first frame is empty, so a viewer that shows only that frame shows nothing), and what `build-logo.py` makes from it: the icon in nine sizes (the launcher, the taskbar, the `.deb`), `acf.ico` for the Windows Terminal profile, and the splash's frames |
| `VERSION` | | the version the `.deb` gets |
| `lib/afc/` | link: `~/.local/lib/afc/` | shared pieces: `mac.sh` and `macproc.py`, what the programs read instead of `/proc` on a Mac |
| `_tools/` | | `collect.sh`, `install.sh`, `build-tmux.sh`, `build-logo.py`, `build-deb.sh`, `first-run.sh`, `test-fleet.sh`, `test-rules.sh`, `test-idle.sh`, `test-single.sh`, `test-turn.sh`, `test-copy.sh`, `test-even.sh`, `test-council.sh`, `test-wsl.sh`, `server-setup.sh`, `mac-setup.sh`, `windows-setup.sh` |
| `dist/` | | the built `.deb` (not in the repository) |
| `logs/acf/` | | this folder's own chat log, written by `afc-logs` when an agent works here (raw transcripts: they name the real account) |

Not here, on purpose: sign-ins, other projects' chats and logs, and the built tmux program (it is rebuilt from `tmux/` and stays on the home disk, so tmux itself starts even without this drive).

## The tmux build

The fleet runs tmux 3.8 with one small patch file (`tmux/afc-tmux-3.8.patch`: five files of the fleet's own changes and two files of a fix taken from upstream tmux), installed in `~/.local/opt/tmux-3.8` with `~/.local/bin/tmux` pointing at it. Stock tmux will run the config but loses these:

| Patch | Gives |
|---|---|
| `screen-redraw.c`, `window-copy.c` | a thin scrollbar slider (`@scrollbar-slider`) that stops short of the pane's bottom (`@scrollbar-bottom-margin`) |
| `format.c` | the column and row of a click on a pane border, so the header buttons can be told apart |
| `key-string.c`, `server-client.c` | mouse hover: `@mouse-hover on`, and bindable `MouseMoveStatus` / `MouseMoveBorder` / `MouseMovePane` |
| `screen-write.c`, `window-visible.c` | menus that stay whole. In stock 3.8 an agent redrawing its lines paints over an open menu until the next status redraw. This is upstream tmux's own fix (commit `a21247a`, GitHub issue 5593), made after 3.8 and carried here unchanged; leave it out on the next tmux release |

To build it, everything needed is in this folder: the official source (`tmux/src/tmux-3.8.tar.gz`), the patch, and the four build packages (`tmux/deps/`, Ubuntu 24.04 amd64; unpacked to a temporary folder, never installed). No download and no sudo:

```bash
bash _tools/build-tmux.sh --dry-run
```

```bash
bash _tools/build-tmux.sh
```

It takes about a minute, installs into `~/.local/opt/tmux-3.8`, and keeps the previous program beside the new one. Add `--prefix <folder>` to try a build without touching the installed one. A running fleet only picks up a new build after a restart.

To change tmux itself: unpack the source, apply the patch, edit, then write the new differences back to `tmux/afc-tmux-3.8.patch` (same `orig/tmux-3.8/…` and `src/tmux-3.8/…` path style, applied with `patch -p2`) and run the build script.

## The installer (.deb)

For a new Ubuntu desktop (24.04, amd64) the fleet comes as one package, built from this folder:

```bash
bash _tools/build-deb.sh
```

It takes under a minute (the patched tmux is compiled for the package) and writes `dist/agentic-cli-fleet_<VERSION>_amd64.deb`. On the new machine:

```bash
sudo apt install ./agentic-cli-fleet_1.0.0_amd64.deb
```

The package puts the fleet in `/opt/agentic-cli-fleet` (tmux built, in `tmux-3.8/` there), the **ACF** entry in the app menu with the logo, and what software centres show for it. It changes no home folder. The first time a user opens ACF, the splash plays and a terminal window sets the fleet up for that user with no sudo (`_tools/first-run.sh`: `server-setup.sh` with the package's tmux, linger left off, keep-awake on); Enter then opens the fleet. After that the same entry opens the fleet, or brings its window forward.

What goes in, and what does not: this folder without `.git`, `logs/`, `dist/` and the hand-kept `.bak` copies. The lists under `config/agents/` go in as templates (each tool's default account, named `main`; no projects, no labels, no chat-log folders), and the two places that name this machine's paths are made general. The build stops if any of this machine's paths is still in the package. The maintainer field is the repository's git author unless `ACF_DEB_MAINTAINER` says otherwise.

On KDE the window's own icon would be Alacritty's (it puts one on every window it opens, and KWin shows it in the title bar), so `install.sh` adds a KWin rule that ties the Agents window to `agents.desktop`; KWin then shows the launcher's icon, the logo, in the title bar and the taskbar. It goes into the existing rule for that window when there is one.

The logo files are made from `logo.png` with `python3 _tools/build-logo.py` (it needs Pillow). They are committed, so a machine that only runs the fleet needs no Pillow; run it again after the logo changes. `build-deb.sh` refuses to pack logo files older than `logo.png`.

## The desktop app (ACF Desktop)

`desktop/` holds the fleet as a desktop app, written in Rust with Tauri: one small program that draws its window with the system's own web view (WebKit on a Mac, WebKitGTK on Linux), so no browser comes with it. It is a window for the fleet, not a second fleet: the agents, tabs, splits, hooks and keys stay `bin/agents` and tmux, so every feature above works in it from the start. What the app adds is the desktop side: a sidebar of projects and their splits with each agent's state (working, waiting for you, done, asleep) and its header figures, buttons and menus for the fleet's commands (new chat beside this one, add a project, sleep and wake, plan usage, status, doctor), and a name and Dock icon of its own.

| Part | What it is |
|---|---|
| `desktop/src-tauri/src/main.rs` | the app: the window, the menus, and the commands the page may ask for (each checked there; a pane or window id must be one tmux hands out) |
| `desktop/src-tauri/src/pty.rs` | runs `agents` on a pseudo terminal and carries its bytes |
| `desktop/src-tauri/src/fleet.rs` | what the app makes of tmux's answers: the sidebar's tree, the states, the ids it accepts |
| `desktop/src-tauri/src/run.rs` | starts the fleet's programs without a shell, and never waits longer than a set time |
| `desktop/ui/` | the page: xterm.js for the terminal (a copy in `ui/vendor`, MIT), the sidebar, the reports. No Node and no bundler: the program carries these files as they are |

| Run | What it does |
|---|---|
| `bash desktop/tools/build.sh` | builds the program with cargo in `~/.cache/acf-desktop` (on Linux it needs the packages `libwebkit2gtk-4.1-dev` and `libgtk-3-dev`); on a Mac it also makes `ACF Desktop.app` there, to copy into `/Applications` |
| `bash desktop/tools/build.sh test` | the Rust tests: 28 checks of the terminal, the process runner and `fleet.rs` |
| `bash desktop/tools/build.sh install` | builds it and puts it where the desktop finds it: `/Applications/ACF Desktop.app` on a Mac; `~/.local/bin/acf-desktop` and a launcher entry on Linux |
| `bash desktop/test/smoke.sh` | the whole app against a stand-in fleet on a tmux of its own, on a virtual screen where KWin is installed (no window comes up): 27 checks in about half a minute. It drives a test program (`build.sh test-app`) that can run a script in its page and write down what it shows; the installed program has neither |

The app attaches to the fleet as one more window (`agents` in its terminal). With the fleet's terminal window open too, tmux sizes the tabs for the window used last; close one of the two to avoid that. Outside macOS the window has no menu bar, because a menu bar takes the Alt key and Alt is the fleet's key: the commands are in the sidebar's ⋯ menu and keep their shortcuts.

## On other machines

The fleet was written for this Kubuntu workstation. Two other kinds of machine run it, each with one script that sets the whole thing up:

| Machine | Set-up | What it does not get |
|---|---|---|
| **Ubuntu server, no desktop** | `bash _tools/server-setup.sh` | the desktop launcher and keep-awake. Everything else is there, budget included, sized for that machine. Sign in over SSH: the agents print a link, you open it on your own computer and paste the code back. Tried end to end on fresh 24.04 and 26.04. |
| **Mac** (Apple silicon or Intel) | `bash _tools/mac-setup.sh` | the budget (`agents.slice`, `autonice`, `jobq` are cgroups and systemd), keep-awake, desktop notifications, and the plan limits in the pane headers — Claude keeps its sign-in in the Keychain there, not in a file the fleet can read. |
| **Ubuntu desktop** | the `.deb` (above), or `bash _tools/install.sh --apply` from a copy of this folder | nothing: it is this machine's set-up |
| **Windows 10/11** | `bash _tools/windows-setup.sh`, inside WSL (the Fleet profile gets the logo as its icon) | keep-awake (Windows decides when it sleeps, and the agents sleep with it), and the "Open the tab" button on a notification. |

All three leave sign-ins and the agents themselves alone, and skip every step already done, so running them again is safe. `--dry-run` says what they would do and changes nothing.

**Windows** needs the least code and the most explaining. tmux is not a Windows program and the fleet is a tmux program, so there is nothing to port: it runs in WSL2, which is real Linux on the same PC, with the budget, the units and `/proc` all as they are here. Only the four things that reach *outside* Linux change, and each goes to Windows itself: the clipboard (`Get-Clipboard`, or `xclip` when WSLg is there, which is quicker), notifications (a Windows toast), Alt+N (Windows' folder dialog) and the Agents window (Windows Terminal, where `windows-setup.sh` adds a "Fleet" profile with the fleet's Tokyo Night colours, JetBrains Mono and keys from `_tools/wt-profile.jq`: Ctrl+Alt+Esc opens the ACF menu there, Ctrl+B m anywhere). Those calls hand PowerShell the command base64-encoded as UTF-16LE, so a project path with a quote or a space in it never meets Windows' quoting rules. Two things to know: WSL only runs systemd when `/etc/wsl.conf` says `[boot] systemd=true`, and turning that on needs `wsl --shutdown` from a Windows window — the setup script writes the line and then stops to tell you. And keep projects in the Linux home folder: one under `/mnt/c` makes every file an agent reads cross between Windows and Linux, which is several times slower. `agents --doctor` has a Windows section that checks all of this.

A Mac differs enough to need three pieces of its own. Its bash is 3.2 and the programs want 4, so `lib/afc/mac.sh` starts them again under Homebrew's bash and makes the GNU tools answer to their plain names *inside* the programs — the agents in the panes keep the Mac's own tools. There is no `/proc`, so `bin/afc-procfs` writes the handful of files the programs read there (`comm`, `cmdline`, `cwd`, open files, and only the few environment variables the fleet asks for — never the whole environment, which may hold keys) into a snapshot folder under `$TMPDIR`, from `libproc` and `sysctl` through `lib/afc/macproc.py`. And two agents are called something else there: Claude's program is `claude.exe`, Antigravity's is `antigravity`. The window is Alacritty, with the same `config/alacritty/alacritty.toml` as Linux (`mac-setup.sh` installs it and JetBrains Mono): the same theme, font and keys, and Option is Alt. macOS shows the logo of the app that owns a window, which would be Alacritty's, so the fleet opens its window as an app of its own: `~/.local/share/acf/ACF.app`, a copy of `Alacritty.app` named ACF with the fleet's icon (`mac_window_app` in `lib/afc/mac.sh` builds it at the first window, and again after an Alacritty update). The Dock and Cmd+Tab then show the logo Linux shows; a click on that Dock icon opens the fleet. Without Alacritty the fleet opens in Terminal: there, turn on Settings → Profiles → Keyboard → "Use Option as Meta key", or none of the Alt keys reach tmux, and expect the nearest of 256 colours, because Terminal has no 24-bit colour before macOS 26 (`tmux.conf` therefore does not promise it one on a Mac).

**What came after the port** runs on both unchanged, with a few platform-specific details. That covers the council (Alt+K), the clean copy (`afc-copy`), the even-out of splits and its guard (`afc-even`), and the closing pop-up's "minimise it instead". They are Python and tmux, written for Python 3.9 (a Mac's own). The details:
- The clean copy hands its text to `pbcopy` on a Mac, in UTF-8 even when tmux was started without a locale. In WSL it goes to Windows' `clip.exe` (before WSLg's `xclip`, so it works without WSLg too). Plain ASCII goes as it is; anything else goes as UTF-16 behind a byte-order mark, because `clip.exe` reads plain bytes in the console's code page and would turn `—` or `✓` into mojibake. `tmux.conf` therefore no longer sets a copy command of its own per platform: one did, and it skipped the cleaning.
- The council finds the pane's folder with `lsof` on a Mac (no `/proc`).
- Option+A opens the fleet from anywhere on a Mac, or brings its Terminal window forward, as Meta+A does on Linux. `mac-setup.sh` (step 8) builds a small helper for it from `share/mac/agents-hotkey.swift` with the Mac's `swiftc` and runs it at login as the launchd job `io.github.acf.agents-hotkey`. It takes the key through Carbon's `RegisterEventHotKey`, which needs no Accessibility permission, and `agents --window` opens Terminal through `open`, not AppleScript, so there is no Automation prompt either. While the helper runs, Option+A types no å. For another key, run `ACF_HOTKEY=ctrl+opt+a bash _tools/mac-setup.sh`.
- The council's typing line uses GNU readline on a Mac too: pip's `gnureadline`, which `mac-setup.sh` installs (step 7) for Homebrew's Python and the Mac's own. Both edit lines with libedit by default. Under Python, libedit runs no hooks, never lists matches through the council, and plays a key's macro only when the next key arrives, which leaves Tab and nothing else: no Shift+Tab, Alt+P, Alt+T, or `/` and `@` lists. The council still runs on libedit, with Tab only, and `--doctor` says which one this Mac has.
- The memory wall needs an `agents.slice` to weigh, so a Mac has none. The machine wall does hold there: RAM and CPU are read the way the bottom bar reads them (`vm_stat`, `ps`), and `--status` and `--doctor` show it. In WSL the machine wall weighs WSL's own share of the PC, which is what the agents can actually use.
- If systemd refuses `OOMPolicy` on a scope, the fleet starts capped without that one setting, not uncapped. Older ones may refuse it, and Ubuntu 22.04's 249 is still common under WSL. `server-setup.sh` also gives a sized `agents.slice` the same `TasksMax=2500` as the desktop's.

## Things that will bite

- **Three chat views (`agents --view`):** **classic** (`view classic`, the default) runs Claude in `"tui": "default"` so tmux keeps the chat history for the right-edge scrollbar (`afc-reflow` and `afc-gap` press Ctrl+L on resize). **compact** (`view compact`) starts Claude on its full-screen display in focus view (`--settings ~/.config/agents/claude-compact.json`), where a turn's steps fold into one line ("Read 4 files, ran 2 shell commands"), the active step shows with its seconds, and the chat scrolls inside Claude (leaving the tmux scrollbar empty and mouse copy limited to what is on screen). **unified** (`view unified`) runs every provider (`claude`, `codex`, `gemini`, `agy`, `copilot`, `opencode`) through `afc-chat`: one identical inline CLI UI with a live task checklist box, a 1-line running bash/tool bar underneath, collapsed 1-line turn summaries (`Ctrl+O` or `/steps` expands), **and** normal tmux scrollback/scrollbar + clean mouse copy; `/native` drops into the tool's own CLI on the exact same session whenever you need provider-specific menus. `agents --view unified all` restarts idle panes into it, each on its own chat and account; working panes are left alone.
- **A chat belongs to an account.** A restart reopens each chat on the account that owns it, and a new split takes the account of the pane it came from. Resuming a chat on another organisation's account makes Claude drop its earlier thinking.
- **A fleet restart stops every agent.** Tabs, splits and chats come back (the saved layout, above). The step an agent was in the middle of, jobs in terminal splits and a maximised split do not, and a terminal split comes back as an empty shell in its folder. A split that ran with no permission prompts comes back in normal mode on purpose: nothing should run unasked after a restart you may not have watched.
- **A work folder starts from the last commit.** Changes not yet committed in the project are not in it, and neither is anything git ignores (`node_modules`, `.env`), so the agent there may have to install first.
- **Start the fleet from the desktop**, not from inside an agent's shell: that shell's environment would leak into every agent.
- **Claude deletes its own chat files after 30 days.** `afc-logs` is the permanent copy.

## Stand-in names

One account name on the machine is not allowed in this workspace's documents. In the copied lists under `config/` it reads `acct1` (account lists, folder paths, a commented line); a few comments in `bin/` say `acct1` too, which changes nothing in how they run. The real name and the pairing live only on the machine, in `~/.config/agents/copy-names`. `collect.sh` swaps the name out of `config/` on the way in and `install.sh` swaps it back on the way out, so the live fleet is never renamed. On a machine without that map, `install.sh` installs the stand-in as the account's name. The chat log in `logs/acf/` is a raw record and is not swapped.

## Changing the fleet

- A program in `bin/`, `lib/` or `share/`, or `tmux/tmux.conf`: edit it here. It is the live file.
- A machine list, a systemd unit or the resource guard: edit the real file in the home folder, then bring the copy here up to date:

```bash
bash _tools/collect.sh --dry-run
```

```bash
bash _tools/collect.sh
```

To set a machine up to run the fleet from this folder (dry run unless `--apply` is given; links by default, `--apply --copy` for real copies):

```bash
bash _tools/install.sh
```
