//! ACF Desktop: the Agentic CLI Fleet as a desktop app, in Rust (Tauri).
//!
//! The app is a window for the fleet, not a second fleet. The agents, tabs, splits, hooks and
//! keys are `bin/agents` and tmux, as in the terminal window; so every feature of the fleet is
//! here from the start. What the app adds is the desktop side: a sidebar of projects and agents
//! with their state, buttons and menus for the fleet's commands, and its own name and icon.
//!
//!   the terminal   `pty` runs `agents` on a pseudo terminal; its bytes go to xterm.js (ui/)
//!   the sidebar    asks tmux which tabs and splits exist (`fleet`) and afc-bar for each header
//!   the commands   are `agents --...` and `tmux ...`, started without a shell, ids checked first
//!
//! For tests (desktop/test/smoke.sh), and only in a program built with the `test-hooks` feature,
//! which build.sh never gives the program it installs:
//!   --dump=FILE        write down what the window shows    --eval-file=FILE  run this in the page first
//!   --quit-after=MS    end by itself                       --hook-after=MS  when to dump in an app that stays
//!   --hidden           never show the window
//!   ACF_DESKTOP_TERM_CMD   a JSON list to run in the terminal instead of `agents`
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod fleet;
mod pty;
mod run;

use base64::Engine;
use serde::Serialize;
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;
use std::time::{Duration, Instant};
use tauri::menu::{Menu, MenuBuilder, MenuItemBuilder, SubmenuBuilder};
use tauri::{AppHandle, Emitter, Manager, State, WebviewUrl, WebviewWindow, WebviewWindowBuilder, WindowEvent, Wry};

const RUN_TIMEOUT: Duration = Duration::from_secs(5);
const BAR_TIMEOUT: Duration = Duration::from_secs(3);
const ACTION_TIMEOUT: Duration = Duration::from_secs(30);
const REPORT_TIMEOUT: Duration = Duration::from_secs(60);
const PICK_TIMEOUT: Duration = Duration::from_secs(600); // a folder dialog waits for a person
/// Pane headers and machine figures are asked for this often: afc-bar keeps its answers about as long.
const FIGURES_EVERY: Duration = Duration::from_secs(8);
const MAX_INPUT: usize = 1 << 20; // bytes of typed or pasted text taken in one message
const MAX_FIGURES: usize = 64; // splits whose header is asked for in one round
#[cfg(feature = "test-hooks")]
const MAX_HOOK_MS: u64 = 600_000;

/// The Fleet menu: (id sent to the page, label, shortcut). An empty id is a separator.
/// On a Mac it is in the menu bar; everywhere it is the sidebar's More menu.
const FLEET_MENU: &[(&str, &str, &str)] = &[
    ("newChat", "New Chat Beside This One", "CmdOrCtrl+Shift+N"),
    ("addProject", "Add Project…", "CmdOrCtrl+Shift+O"),
    ("", "", ""),
    ("sleep", "Put This Agent to Sleep", ""),
    ("sleepAll", "Put All Idle Agents to Sleep", ""),
    ("", "", ""),
    ("report:usage", "Plan Usage", ""),
    ("report:status", "Status", ""),
    ("report:sleeping", "Sleeping Agents", ""),
    ("report:accounts", "Accounts", ""),
    ("report:layout", "Saved Layout", ""),
    ("report:doctor", "Doctor", ""),
    ("", "", ""),
    ("toggleSidebar", "Toggle Sidebar", "CmdOrCtrl+Shift+B"),
];

/// Reports: read-only commands of the fleet whose text the app shows as it is.
const REPORTS: &[(&str, &[&str])] = &[
    ("status", &["--status"]),
    ("usage", &["--usage"]),
    ("doctor", &["--doctor"]),
    ("layout", &["--layout"]),
    ("accounts", &["--accounts"]),
    ("sleeping", &["--sleep"]),
];

/// Actions on one split, by its pane id.
const PANE_ACTIONS: &[(&str, &str)] = &[("newChat", "--new-chat"), ("sleep", "--sleep"), ("wake", "--wake")];

/// What a test asks of the program on its command line (see the top of this file).
#[cfg(feature = "test-hooks")]
#[derive(Default)]
struct Opts {
    dump: Option<PathBuf>,
    eval_file: Option<PathBuf>,
    quit_after: u64,
    hook_after: u64,
    hidden: bool,
}

#[derive(Default)]
struct Kept {
    at: Option<Instant>,
    figures: HashMap<String, String>,
    mem: String,
}

/// What the commands share: where the fleet's programs are, and this window's terminal.
struct Core {
    home: PathBuf,
    agents: PathBuf,
    tmux: PathBuf,
    afc_bar: Option<PathBuf>,
    sock: String,
    env: run::Env,
    host: String,
    #[cfg(feature = "test-hooks")]
    opts: Opts,
    pty: Mutex<Option<pty::Pty>>,
    kept: Mutex<Kept>,
    /// True while one round of afc-bar calls is under way: a second one never starts beside it.
    refreshing: AtomicBool,
}

#[derive(Serialize)]
struct Answer {
    ok: bool,
    text: String,
}

#[derive(Serialize)]
struct FleetState {
    up: bool,
    tree: Vec<fleet::TabView>,
    counts: fleet::Counts,
    client: Option<fleet::ClientView>,
    mem: String,
}

#[cfg(feature = "test-hooks")]
fn arg_value(name: &str) -> Option<String> {
    let prefix = format!("--{name}=");
    std::env::args().find_map(|a| a.strip_prefix(&prefix).map(str::to_string))
}

#[cfg(feature = "test-hooks")]
fn opts_from_args() -> Opts {
    let ms = |name| arg_value(name).and_then(|v| v.parse::<u64>().ok()).unwrap_or(0).min(MAX_HOOK_MS);
    Opts {
        dump: arg_value("dump").map(PathBuf::from),
        eval_file: arg_value("eval-file").map(PathBuf::from),
        quit_after: ms("quit-after"),
        hook_after: ms("hook-after"),
        hidden: std::env::args().any(|a| a == "--hidden"),
    }
}

fn first_existing(paths: &[PathBuf]) -> Option<PathBuf> {
    paths.iter().find(|p| p.is_file()).cloned()
}

/// No colour codes in a report.
fn plain(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut chars = s.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\x1b' && chars.peek() == Some(&'[') {
            chars.next();
            for d in chars.by_ref() {
                if d.is_ascii_alphabetic() {
                    break;
                }
            }
        } else {
            out.push(c);
        }
    }
    out
}

/// The fleet, asked for in the user's login shell: a Mac's apps start with a bare PATH, and the
/// fleet needs the one the shell's own files set. `agents` is handed over as an argument, so its
/// path needs no quoting. fish has its own way to name an argument.
fn login_shell_command(shell: &str, agents: &str) -> Vec<String> {
    let name = shell.rsplit('/').next().unwrap_or(shell);
    let (flags, run): (&[&str], &str) = if name == "fish" { (&["-l", "-i", "-c"], "exec $argv[1]") } else { (&["-lic"], "exec \"$0\"") };
    let mut cmd = vec![shell.to_string()];
    cmd.extend(flags.iter().map(|f| f.to_string()));
    cmd.push(run.to_string());
    cmd.push(agents.to_string());
    cmd
}

impl Core {
    fn new() -> Core {
        let home = PathBuf::from(std::env::var("HOME").unwrap_or_else(|_| "/".into()));
        let bin = home.join(".local").join("bin");
        let sock = std::env::var("AGENTS_SOCK").ok().filter(|s| fleet::is_session_name(s)).unwrap_or_else(|| "agents".into());
        let path = std::env::var("PATH").unwrap_or_else(|_| "/usr/bin:/bin".into());
        let mut set = vec![
            ("PATH".to_string(), format!("{}:/opt/homebrew/bin:/usr/local/bin:{path}", bin.display())),
            ("AGENTS_SOCK".to_string(), sock.clone()),
            ("TERM".to_string(), "xterm-256color".to_string()),
            ("COLORTERM".to_string(), "truecolor".to_string()),
        ];
        if std::env::var("LANG").map(|v| v.is_empty()).unwrap_or(true) {
            set.push(("LANG".to_string(), "en_US.UTF-8".to_string())); // a Mac's apps start without one
        }
        // the app is no pane of the fleet, whoever started it
        let env = run::Env { set, unset: vec!["TMUX".into(), "TMUX_PANE".into()] };
        let tmux_places = [bin.join("tmux"), "/opt/homebrew/bin/tmux".into(), "/usr/local/bin/tmux".into(), "/usr/bin/tmux".into()];
        let host = run::run("hostname", &[], &env, Duration::from_secs(2)).out.trim().to_string();
        Core {
            agents: std::env::var("ACF_DESKTOP_AGENTS").map(PathBuf::from).unwrap_or_else(|_| bin.join("agents")),
            tmux: first_existing(&tmux_places).unwrap_or_else(|| "tmux".into()),
            afc_bar: first_existing(&[bin.join("afc-bar")]),
            home,
            sock,
            env,
            host,
            #[cfg(feature = "test-hooks")]
            opts: opts_from_args(),
            pty: Mutex::new(None),
            kept: Mutex::new(Kept::default()),
            refreshing: AtomicBool::new(false),
        }
    }

    fn tmux(&self, args: &[&str]) -> run::Output {
        let mut all = vec!["-L", self.sock.as_str()];
        all.extend_from_slice(args);
        run::run(&self.tmux, &all, &self.env, RUN_TIMEOUT)
    }

    fn agents(&self, args: &[&str], timeout: Duration) -> run::Output {
        run::run(&self.agents, args, &self.env, timeout)
    }

    /// What runs in the terminal: the fleet, or what a test asks for.
    fn term_command(&self) -> Vec<String> {
        if let Ok(json) = std::env::var("ACF_DESKTOP_TERM_CMD") {
            if let Ok(cmd) = serde_json::from_str::<Vec<String>>(&json) {
                if !cmd.is_empty() {
                    return cmd;
                }
            }
        }
        let agents = self.agents.display().to_string();
        if cfg!(target_os = "macos") {
            let shell = std::env::var("SHELL").ok().filter(|s| !s.is_empty()).unwrap_or_else(|| "/bin/zsh".into());
            return login_shell_command(&shell, &agents);
        }
        vec![agents]
    }

    /// Ask afc-bar for every split's header and for the machine figures, all at once. Only one
    /// such round runs at a time: a look at the fleet that comes while one is under way uses the
    /// figures already kept, so a slow afc-bar never has rounds (64 programs each) pile up.
    fn refresh_figures(&self, panes: &[fleet::Pane]) {
        if self.refreshing.swap(true, Ordering::SeqCst) {
            return;
        }
        self.refresh_figures_now(panes);
        self.refreshing.store(false, Ordering::SeqCst);
    }

    fn refresh_figures_now(&self, panes: &[fleet::Pane]) {
        let Some(bar) = &self.afc_bar else { return };
        let mine: Vec<&fleet::Pane> = panes
            .iter()
            .filter(|p| p.session == fleet::FLEET_SESSION && p.pane_pid.chars().all(|c| c.is_ascii_digit()) && !p.pane_pid.is_empty())
            .take(MAX_FIGURES)
            .collect();
        let (figures, machine): (Vec<Option<String>>, run::Output) = std::thread::scope(|s| {
            let jobs: Vec<_> = mine
                .iter()
                .map(|p| s.spawn(move || run::run(bar, &[p.pane_pid.as_str(), p.pane_id.as_str(), "200", "0"], &self.env, BAR_TIMEOUT)))
                .collect();
            let machine = run::run(bar, &["--machine"], &self.env, BAR_TIMEOUT);
            // None = afc-bar failed or ran out of time for that split
            let heads: Vec<Option<String>> = jobs.into_iter().map(|j| j.join().ok().filter(|r| r.code == 0).map(|r| r.out.trim().to_string())).collect();
            (heads, machine)
        });
        // A header that could not be read keeps its last value: one slow answer must not turn
        // an agent into a "terminal" for a round.
        let old = self.kept.lock().map(|k| k.figures.clone()).unwrap_or_default();
        let figures: HashMap<String, String> = mine
            .iter()
            .zip(figures)
            .map(|(p, head)| (p.pane_id.clone(), head.or_else(|| old.get(&p.pane_id).cloned()).unwrap_or_default()))
            .collect();
        // the fleet's own bottom bar: [C:12%|R:40%|D:3%|F:4 C:5% 1.0G/12G] (CPU, RAM, disk, fleet)
        let mem = if machine.code == 0 {
            fleet::strip_styles(&machine.out).trim_matches(|c| c == '[' || c == ']').replace('|', "  ")
        } else {
            String::new()
        };
        if let Ok(mut kept) = self.kept.lock() {
            *kept = Kept { at: Some(Instant::now()), figures, mem };
        }
    }

    fn figures_are_old(&self) -> bool {
        self.kept.lock().map(|k| k.at.map(|t| t.elapsed() > FIGURES_EVERY).unwrap_or(true)).unwrap_or(true)
    }

    /// The fleet changed: ask for the headers again at the next look.
    fn forget_figures(&self) {
        if let Ok(mut kept) = self.kept.lock() {
            kept.at = None;
        }
    }

    fn client(&self) -> Option<fleet::ClientView> {
        let pid = self.pty.lock().ok()?.as_ref()?.pid?;
        let r = self.tmux(&["list-clients", "-F", fleet::CLIENT_FORMAT]);
        if r.code == 0 { fleet::find_client(&r.out, pid) } else { None }
    }

    fn answer(&self, r: run::Output) -> Answer {
        self.forget_figures();
        Answer { ok: r.code == 0, text: plain(&format!("{}{}", r.out, r.err)).trim().to_string() }
    }
}

// ---- the terminal --------------------------------------------------------------------------------

#[tauri::command(async)]
fn pty_start(app: AppHandle, core: State<'_, Core>, cols: u16, rows: u16) -> Result<bool, String> {
    let mut slot = core.pty.lock().map_err(|e| e.to_string())?;
    if slot.is_some() {
        return Ok(true);
    }
    let (data_app, exit_app) = (app.clone(), app.clone());
    let started = pty::spawn(
        &core.term_command(),
        cols,
        rows,
        &core.env,
        &core.home,
        move |bytes| {
            let _ = data_app.emit("pty-data", base64::engine::general_purpose::STANDARD.encode(bytes));
        },
        move |code| {
            if let Some(core) = exit_app.try_state::<Core>() {
                if let Ok(mut slot) = core.pty.lock() {
                    *slot = None;
                }
            }
            let _ = exit_app.emit("pty-exit", code);
        },
    )?;
    *slot = Some(started);
    Ok(false)
}

fn pty_write(core: &Core, bytes: &[u8]) -> Result<(), String> {
    if bytes.len() > MAX_INPUT {
        return Err("too much text in one message".into());
    }
    match core.pty.lock().map_err(|e| e.to_string())?.as_mut() {
        Some(p) => p.write(bytes),
        None => Ok(()), // the terminal has gone: the page shows that itself
    }
}

#[tauri::command(async)]
fn pty_input(core: State<'_, Core>, data: String) -> Result<(), String> {
    pty_write(&core, data.as_bytes())
}

/// Bytes that are no text (some mouse reports): one character per byte.
#[tauri::command(async)]
fn pty_binary(core: State<'_, Core>, data: String) -> Result<(), String> {
    let bytes: Vec<u8> = data.chars().filter_map(|c| u8::try_from(u32::from(c)).ok()).collect();
    pty_write(&core, &bytes)
}

#[tauri::command(async)]
fn pty_resize(core: State<'_, Core>, cols: u16, rows: u16) -> Result<(), String> {
    match core.pty.lock().map_err(|e| e.to_string())?.as_ref() {
        Some(p) => p.resize(cols, rows),
        None => Ok(()),
    }
}

// ---- the fleet -----------------------------------------------------------------------------------

#[tauri::command(async)]
fn fleet_state(core: State<'_, Core>) -> FleetState {
    let r = core.tmux(&["list-panes", "-a", "-F", fleet::FORMAT]);
    if r.code != 0 {
        return FleetState { up: false, tree: Vec::new(), counts: fleet::Counts::default(), client: None, mem: String::new() };
    }
    let panes = fleet::parse_panes(&r.out);
    if core.figures_are_old() {
        core.refresh_figures(&panes);
    }
    let (tree, mem) = match core.kept.lock() {
        Ok(kept) => (fleet::build_tree(&panes, &kept.figures, &core.host), kept.mem.clone()),
        Err(_) => (fleet::build_tree(&panes, &HashMap::new(), &core.host), String::new()),
    };
    FleetState { up: true, counts: fleet::count_states(&tree), tree, client: core.client(), mem }
}

#[tauri::command(async)]
fn fleet_select(core: State<'_, Core>, window_id: String, pane_id: String) -> Answer {
    if !fleet::is_window_id(&window_id) || !fleet::is_pane_id(&pane_id) {
        return Answer { ok: false, text: "not a split of the fleet".into() };
    }
    let Some(client) = core.client() else {
        return Answer { ok: false, text: "this window is not attached to the fleet yet".into() };
    };
    let target = format!("{}:{}", client.session, window_id);
    let r = core.tmux(&["select-window", "-t", &target, ";", "select-pane", "-t", &pane_id]);
    Answer { ok: r.code == 0, text: r.err.trim().to_string() }
}

#[tauri::command(async)]
fn fleet_action(core: State<'_, Core>, name: String, pane_id: String) -> Answer {
    if name == "sleepAll" {
        return core.answer(core.agents(&["--sleep", "all"], ACTION_TIMEOUT));
    }
    match PANE_ACTIONS.iter().find(|(n, _)| *n == name) {
        Some((_, flag)) if fleet::is_pane_id(&pane_id) => core.answer(core.agents(&[flag, &pane_id], ACTION_TIMEOUT)),
        _ => Answer { ok: false, text: "unknown action".into() },
    }
}

/// Add a project: the fleet's own folder dialog (`agents --pick`), then it adds what was chosen.
#[tauri::command(async)]
fn fleet_add_project(core: State<'_, Core>) -> Answer {
    core.answer(core.agents(&["--pick"], PICK_TIMEOUT))
}

#[tauri::command(async)]
fn fleet_report(core: State<'_, Core>, name: String) -> Answer {
    let Some((_, args)) = REPORTS.iter().find(|(n, _)| *n == name) else {
        return Answer { ok: false, text: "unknown report".into() };
    };
    let r = core.agents(args, REPORT_TIMEOUT);
    let text = plain(&format!("{}{}", r.out, r.err)).trim().to_string();
    Answer { ok: r.code == 0 || !r.out.is_empty(), text: if text.is_empty() { "(nothing to show)".into() } else { text } }
}

// ---- menus ---------------------------------------------------------------------------------------

/// The Fleet menu's items, added to a menu or a submenu builder (both have these two methods).
macro_rules! add_fleet_items {
    ($builder:expr, $app:expr) => {{
        let mut b = $builder;
        for (id, label, key) in FLEET_MENU {
            if id.is_empty() {
                b = b.separator();
                continue;
            }
            let mut item = MenuItemBuilder::with_id(*id, *label);
            if !key.is_empty() {
                item = item.accelerator(*key);
            }
            b = b.item(&item.build($app)?);
        }
        b
    }};
}

fn fleet_popup(app: &AppHandle) -> tauri::Result<Menu<Wry>> {
    add_fleet_items!(MenuBuilder::new(app), app).build()
}

/// The sidebar's More button: the Fleet menu, where the mouse is.
#[tauri::command]
fn fleet_menu(app: AppHandle, window: WebviewWindow) -> Result<(), String> {
    let menu = fleet_popup(&app).map_err(|e| e.to_string())?;
    window.popup_menu(&menu).map_err(|e| e.to_string())
}

/// A Mac's menu bar. Elsewhere a menu bar in the window would take the Alt key, and Alt is the
/// fleet's key: there the commands are in the More menu and the page handles their shortcuts.
fn mac_menu_bar(app: &AppHandle) -> tauri::Result<Menu<Wry>> {
    let about = SubmenuBuilder::new(app, "ACF Desktop").about(None).separator().hide().hide_others().show_all().separator().quit().build()?;
    let fleet = add_fleet_items!(SubmenuBuilder::new(app, "Fleet"), app).build()?;
    let edit = SubmenuBuilder::new(app, "Edit").copy().paste().select_all().build()?;
    let view = SubmenuBuilder::new(app, "View")
        .item(&MenuItemBuilder::with_id("zoomIn", "Bigger Text").accelerator("CmdOrCtrl+=").build(app)?)
        .item(&MenuItemBuilder::with_id("zoomOut", "Smaller Text").accelerator("CmdOrCtrl+-").build(app)?)
        .item(&MenuItemBuilder::with_id("zoomReset", "Normal Text Size").accelerator("CmdOrCtrl+0").build(app)?)
        .separator()
        .fullscreen()
        .build()?;
    let window = SubmenuBuilder::new(app, "Window").minimize().close_window().build()?;
    MenuBuilder::new(app).items(&[&about, &fleet, &edit, &view, &window]).build()
}

// ---- tests' hooks --------------------------------------------------------------------------------

/// The page's answer to the dump the test hook asked for.
#[cfg(feature = "test-hooks")]
#[tauri::command(async)]
fn test_dump(core: State<'_, Core>, text: String) -> Result<(), String> {
    match &core.opts.dump {
        Some(path) => std::fs::write(path, text).map_err(|e| e.to_string()),
        None => Err("no --dump file was asked for".into()),
    }
}

#[cfg(feature = "test-hooks")]
fn run_test_hooks(app: AppHandle, window: WebviewWindow) {
    let core = app.state::<Core>();
    let (dump, eval_file, quit_after, hook_after) = (core.opts.dump.is_some(), core.opts.eval_file.clone(), core.opts.quit_after, core.opts.hook_after);
    if !dump && eval_file.is_none() && quit_after == 0 {
        return;
    }
    let total = [quit_after, hook_after, 6000].into_iter().find(|ms| *ms > 0).unwrap_or(6000).max(3000);
    std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(total / 2)); // the fleet is on screen by now
        if let Some(js) = eval_file.and_then(|f| std::fs::read_to_string(f).ok()) {
            let _ = window.eval(&js);
        }
        std::thread::sleep(Duration::from_millis(total / 2 - 1000)); // what the script started has been drawn
        if dump {
            let _ = window.eval("window.__TAURI__.core.invoke('test_dump', { text: JSON.stringify(window.acfDump()) })");
        }
        std::thread::sleep(Duration::from_millis(900));
        if quit_after > 0 {
            app.exit(0);
        }
    });
}

// ---- start ---------------------------------------------------------------------------------------

#[cfg(feature = "test-hooks")]
fn starts_hidden(app: &AppHandle) -> bool {
    app.state::<Core>().opts.hidden
}

#[cfg(not(feature = "test-hooks"))]
fn starts_hidden(_app: &AppHandle) -> bool {
    false
}

fn open_window(app: &AppHandle) -> tauri::Result<WebviewWindow> {
    let hidden = starts_hidden(app);
    let builder = WebviewWindowBuilder::new(app, "main", WebviewUrl::App("index.html".into()))
        .title("ACF Desktop")
        .inner_size(1380.0, 860.0)
        .min_inner_size(720.0, 420.0)
        .visible(!hidden);
    // A Mac: the page reaches up under the window's three buttons, as in the fleet's look
    #[cfg(target_os = "macos")]
    let builder = builder.title_bar_style(tauri::TitleBarStyle::Overlay).hidden_title(true);
    builder.build()
}

type Commands = Box<dyn Fn(tauri::ipc::Invoke<Wry>) -> bool + Send + Sync>;

fn main() {
    // The commands the page may call. test_dump exists only in a test program.
    #[cfg(feature = "test-hooks")]
    let commands: Commands = Box::new(tauri::generate_handler![
        pty_start, pty_input, pty_binary, pty_resize,
        fleet_state, fleet_select, fleet_action, fleet_add_project, fleet_report, fleet_menu,
        test_dump
    ]);
    #[cfg(not(feature = "test-hooks"))]
    let commands: Commands = Box::new(tauri::generate_handler![
        pty_start, pty_input, pty_binary, pty_resize,
        fleet_state, fleet_select, fleet_action, fleet_add_project, fleet_report, fleet_menu
    ]);
    let result = tauri::Builder::default()
        .manage(Core::new())
        .invoke_handler(commands)
        .on_menu_event(|app, event| {
            let _ = app.emit("menu", event.id().as_ref());
        })
        .on_window_event(|window, event| {
            if let WindowEvent::Destroyed = event {
                // the terminal goes with the window: tmux detaches, the fleet keeps running
                if let Ok(mut slot) = window.state::<Core>().pty.lock() {
                    *slot = None;
                }
            }
        })
        .setup(|app| {
            let handle = app.handle().clone();
            if cfg!(target_os = "macos") {
                app.set_menu(mac_menu_bar(&handle)?)?;
            }
            let window = open_window(&handle)?;
            #[cfg(feature = "test-hooks")]
            run_test_hooks(handle, window);
            #[cfg(not(feature = "test-hooks"))]
            let _ = window;
            Ok(())
        })
        .run(tauri::generate_context!());
    if let Err(e) = result {
        eprintln!("acf-desktop: {e}");
        std::process::exit(1);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn plain_takes_colour_codes_out_and_keeps_the_text() {
        assert_eq!(plain("\x1b[1;32mok\x1b[0m  done"), "ok  done");
        assert_eq!(plain("no codes"), "no codes");
        assert_eq!(plain("cut off \x1b[3"), "cut off ");
        assert_eq!(plain(""), "");
    }

    #[test]
    fn every_menu_command_has_a_name_and_reports_are_known() {
        for (id, label, _) in FLEET_MENU {
            assert_eq!(id.is_empty(), label.is_empty(), "{id}");
            if let Some(name) = id.strip_prefix("report:") {
                assert!(REPORTS.iter().any(|(n, _)| *n == name), "no report called {name}");
            }
        }
        assert!(PANE_ACTIONS.iter().all(|(_, flag)| flag.starts_with("--")));
    }

    #[test]
    fn the_login_shell_gets_the_fleet_as_an_argument() {
        let agents = "/Users/a b/.local/bin/agents";
        assert_eq!(login_shell_command("/bin/zsh", agents), ["/bin/zsh", "-lic", "exec \"$0\"", agents]);
        assert_eq!(login_shell_command("bash", agents), ["bash", "-lic", "exec \"$0\"", agents]);
        assert_eq!(login_shell_command("/opt/homebrew/bin/fish", agents), ["/opt/homebrew/bin/fish", "-l", "-i", "-c", "exec $argv[1]", agents]);
    }
}
