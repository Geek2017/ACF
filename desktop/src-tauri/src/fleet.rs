//! fleet: what the desktop app knows about the fleet, as plain functions.
//!
//! The fleet stays what it is: tmux tabs and splits started by `bin/agents`. The app asks tmux
//! what is there and draws its sidebar from the answer. Nothing here starts a program.

use serde::Serialize;
use std::collections::HashMap;

/// Between the fields of one pane: no pane title holds it.
pub const SEP: char = '\x1f';
pub const MAX_PANES: usize = 500;
pub const FLEET_SESSION: &str = "agents";

/// One line per pane from `tmux list-panes -a -F`, the fields in the order of `Pane`.
pub const FORMAT: &str = "#{session_name}\x1f#{window_id}\x1f#{window_index}\x1f#{window_name}\x1f#{@project}\x1f#{?#{@unseen},1,0}\x1f#{pane_id}\x1f#{pane_pid}\x1f#{@agent}\x1f#{@state}\x1f#{?#{@busy},#{@busy},0}\x1f#{pane_title}\x1f#{pane_start_command}\x1f#{pane_active}";
const FIELDS: usize = 14;

/// One line per tmux client: `tmux list-clients -F CLIENT_FORMAT`.
pub const CLIENT_FORMAT: &str = "#{client_pid}\x1f#{client_session}\x1f#{window_id}\x1f#{pane_id}";

/// A pane as tmux reports it.
#[derive(Debug, Clone, PartialEq)]
pub struct Pane {
    pub session: String,
    pub window_id: String,
    pub window_index: u32,
    pub window_name: String,
    pub project: String,
    pub unseen: bool,
    pub pane_id: String,
    pub pane_pid: String,
    pub agent: String,
    pub state: String,
    pub busy: bool,
    pub title: String,
    pub start_command: String,
    pub active: bool,
}

/// A split in the sidebar.
#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct PaneView {
    pub pane_id: String,
    pub agent: String,
    pub state: &'static str,
    pub header: String,
    pub title: String,
    pub active: bool,
    pub is_agent: bool,
}

/// A tab in the sidebar.
#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct TabView {
    pub window_id: String,
    pub index: u32,
    pub name: String,
    pub panes: Vec<PaneView>,
}

/// How many agents are in each state.
#[derive(Debug, Clone, Default, Serialize, PartialEq)]
pub struct Counts {
    pub working: u32,
    pub waiting: u32,
    pub unseen: u32,
    pub done: u32,
    pub idle: u32,
    pub asleep: u32,
}

/// The tab and split a tmux client has in front.
#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ClientView {
    pub session: String,
    pub window_id: String,
    pub pane_id: String,
}

fn id_with(prefix: char, s: &str) -> bool {
    let mut chars = s.chars();
    let digits = chars.as_str().len().saturating_sub(1);
    chars.next() == Some(prefix) && (1..=7).contains(&digits) && chars.all(|c| c.is_ascii_digit())
}

/// A pane id as tmux hands it out: `%12`.
pub fn is_pane_id(s: &str) -> bool {
    id_with('%', s)
}

/// A window id as tmux hands it out: `@3`.
pub fn is_window_id(s: &str) -> bool {
    id_with('@', s)
}

/// A session or socket name the app passes on to tmux.
pub fn is_session_name(s: &str) -> bool {
    (1..=64).contains(&s.len()) && s.chars().all(|c| c.is_ascii_alphanumeric() || "_.-".contains(c))
}

/// The panes of `tmux list-panes -a -F FORMAT`. Lines of another shape are left out.
pub fn parse_panes(text: &str) -> Vec<Pane> {
    let mut panes = Vec::new();
    for line in text.lines().take(MAX_PANES) {
        let f: Vec<&str> = line.split(SEP).collect();
        if f.len() != FIELDS || !is_window_id(f[1]) || !is_pane_id(f[6]) {
            continue;
        }
        panes.push(Pane {
            session: f[0].into(),
            window_id: f[1].into(),
            window_index: f[2].parse().unwrap_or(0),
            window_name: f[3].into(),
            project: f[4].into(),
            unseen: f[5] == "1",
            pane_id: f[6].into(),
            pane_pid: f[7].into(),
            agent: f[8].into(),
            state: f[9].into(),
            busy: f[10] == "1",
            title: f[11].into(),
            start_command: f[12].into(),
            active: f[13] == "1",
        });
    }
    panes
}

/// True when the pane's own command is the fleet's sleeper: `agents --pane asleep ...`.
fn is_sleeper(start_command: &str) -> bool {
    let words: Vec<&str> = start_command.split(|c: char| c.is_whitespace() || c == '"').collect();
    words.windows(2).any(|w| w == ["--pane", "asleep"])
}

/// What a pane is doing, as the fleet's overview names it, plus asleep.
pub fn pane_state(p: &Pane) -> &'static str {
    if is_sleeper(&p.start_command) {
        "asleep"
    } else if p.state == "wait" {
        "waiting" // before working: an agent that asks you something must show, whatever else runs
    } else if p.busy {
        "working"
    } else if p.state == "done" {
        if p.unseen { "unseen" } else { "done" }
    } else {
        "idle"
    }
}

/// A header from afc-bar without tmux's style marks: `[C / nick] [C5-Opu H] [T:82k 8%]`.
pub fn strip_styles(s: &str) -> String {
    let mut plain = String::with_capacity(s.len());
    let mut rest = s;
    while let Some(start) = rest.find("#[") {
        plain.push_str(&rest[..start]);
        match rest[start..].find(']') {
            Some(end) => rest = &rest[start + end + 1..],
            None => {
                rest = "";
                break;
            }
        }
    }
    plain.push_str(rest);
    plain.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// A pane title as Claude sets it ("✳ Fix the login form") without its leading mark. A pane
/// nobody gave a title carries the machine's name (`host`): that is no title.
pub fn clean_title(s: &str, host: &str) -> String {
    let t = s.trim();
    if !host.is_empty() && t == host {
        return String::new();
    }
    t.trim_start_matches(|c: char| !c.is_alphanumeric()).trim().to_string()
}

/// The sidebar's tree: the fleet's tabs in tab order, each with its splits.
///
/// Only the fleet's own session counts: a second window of the fleet is a grouped session that
/// lists the same tabs again. `figures` maps a pane id to its header from afc-bar. A split is an
/// agent's when it has a header, is asleep, or carries the fleet's turn marks (only agents get
/// those): so an agent stays one when afc-bar is slow and its header is missing for a moment.
pub fn build_tree(panes: &[Pane], figures: &HashMap<String, String>, host: &str) -> Vec<TabView> {
    let mut tabs: Vec<TabView> = Vec::new();
    for p in panes.iter().filter(|p| p.session == FLEET_SESSION) {
        let state = pane_state(p);
        let header = strip_styles(figures.get(&p.pane_id).map(String::as_str).unwrap_or(""));
        let view = PaneView {
            pane_id: p.pane_id.clone(),
            agent: p.agent.clone(),
            state,
            is_agent: state == "asleep" || !header.is_empty() || p.busy || !p.state.is_empty(),
            header,
            title: clean_title(&p.title, host),
            active: p.active,
        };
        match tabs.iter_mut().find(|t| t.window_id == p.window_id) {
            Some(tab) => tab.panes.push(view),
            None => {
                let name = [&p.project, &p.window_name, &p.window_id].into_iter().find(|n| !n.is_empty());
                tabs.push(TabView {
                    window_id: p.window_id.clone(),
                    index: p.window_index,
                    name: name.cloned().unwrap_or_default(),
                    panes: vec![view],
                });
            }
        }
    }
    tabs.sort_by_key(|t| t.index);
    tabs
}

/// How many agents are in each state, for the sidebar's foot. Plain terminals are not counted.
pub fn count_states(tree: &[TabView]) -> Counts {
    let mut n = Counts::default();
    for p in tree.iter().flat_map(|t| &t.panes).filter(|p| p.is_agent) {
        match p.state {
            "working" => n.working += 1,
            "waiting" => n.waiting += 1,
            "unseen" => n.unseen += 1,
            "done" => n.done += 1,
            "asleep" => n.asleep += 1,
            _ => n.idle += 1,
        }
    }
    n
}

/// This window's own tmux client among the lines of `tmux list-clients -F CLIENT_FORMAT`, found
/// by the process id of the client (the program the app's terminal runs becomes that client).
pub fn find_client(text: &str, pid: u32) -> Option<ClientView> {
    let want = pid.to_string();
    text.lines().find_map(|line| {
        let f: Vec<&str> = line.split(SEP).collect();
        let ok = f.len() == 4 && f[0] == want && is_session_name(f[1]) && is_window_id(f[2]) && is_pane_id(f[3]);
        ok.then(|| ClientView { session: f[1].into(), window_id: f[2].into(), pane_id: f[3].into() })
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// One pane line; `set` replaces fields by position.
    fn line(set: &[(usize, &str)]) -> String {
        let mut f = vec![
            "agents", "@3", "2", "shop", "Shop", "0", "%7", "4242", "ram", "done", "0",
            "✳ Fix the login form", "\"/home/u/.local/bin/agents --pane bypass 1 main\"", "1",
        ];
        for (i, v) in set {
            f[*i] = v;
        }
        f.join(&SEP.to_string())
    }

    fn pane(set: &[(usize, &str)]) -> Pane {
        parse_panes(&line(set)).remove(0)
    }

    #[test]
    fn the_format_asks_for_one_field_per_name() {
        assert_eq!(FORMAT.split(SEP).count(), FIELDS);
        assert_eq!(CLIENT_FORMAT.split(SEP).count(), 4);
    }

    #[test]
    fn ids_only_what_tmux_hands_out_is_taken() {
        for ok in ["%0", "%1234567"] {
            assert!(is_pane_id(ok), "{ok}");
        }
        for bad in ["", "%", "7", "%7;kill-server", "%12345678", "@7", "%1 ", "%١"] {
            assert!(!is_pane_id(bad), "{bad}");
        }
        assert!(is_window_id("@12") && !is_window_id("%12") && !is_window_id("@"));
        assert!(is_session_name("agents-2") && !is_session_name("a b") && !is_session_name(""));
        assert!(!is_session_name(&"x".repeat(65)));
    }

    #[test]
    fn parse_panes_takes_whole_lines_only() {
        let text = [line(&[]), "junk".into(), line(&[(6, "oops")]), line(&[(6, "%8")]), String::new()].join("\n");
        let panes = parse_panes(&text);
        assert_eq!(panes.iter().map(|p| p.pane_id.as_str()).collect::<Vec<_>>(), ["%7", "%8"]);
        assert_eq!(panes[0].title, "✳ Fix the login form");
        assert!(parse_panes("").is_empty());
    }

    #[test]
    fn parse_panes_never_reads_more_than_max_panes_lines() {
        let many: Vec<String> = (0..MAX_PANES + 50).map(|i| line(&[(6, &format!("%{i}"))])).collect();
        assert_eq!(parse_panes(&many.join("\n")).len(), MAX_PANES);
    }

    #[test]
    fn pane_state_names_every_case() {
        assert_eq!(pane_state(&pane(&[])), "done");
        assert_eq!(pane_state(&pane(&[(5, "1")])), "unseen");
        assert_eq!(pane_state(&pane(&[(10, "1")])), "working");
        assert_eq!(pane_state(&pane(&[(9, "wait")])), "waiting");
        assert_eq!(pane_state(&pane(&[(9, "wait"), (10, "1")])), "waiting", "a question shows even while something runs");
        assert_eq!(pane_state(&pane(&[(9, "")])), "idle");
        let sleeper = "\"/h/.local/bin/agents --pane asleep 0 claude main c1 -\"";
        assert_eq!(pane_state(&pane(&[(10, "1"), (12, sleeper)])), "asleep", "a sleeper is asleep whatever its old marks say");
        assert_eq!(pane_state(&pane(&[(12, "echo --pane asleepy")])), "done");
    }

    #[test]
    fn strip_styles_and_clean_title() {
        let hdr = "#[fg=#565f89][#[fg=#9ece6a]C / others#[fg=#565f89]] #[fg=#565f89][#[fg=#e0af68]S0% W34%#[fg=#565f89]] ";
        assert_eq!(strip_styles(hdr), "[C / others] [S0% W34%]");
        assert_eq!(strip_styles(""), "");
        assert_eq!(strip_styles("kept #[fg=red"), "kept", "a style mark with no end takes the rest");
        assert_eq!(clean_title("✳ Fix the login form", ""), "Fix the login form");
        assert_eq!(clean_title("  plain", ""), "plain");
        assert_eq!(clean_title("", "host"), "");
        assert_eq!(clean_title("my-mac.local", "my-mac.local"), "", "the machine name is no title");
        assert_eq!(clean_title("my-mac.local notes", "my-mac.local"), "my-mac.local notes");
    }

    #[test]
    fn build_tree_orders_tabs_and_leaves_other_sessions_out() {
        let text = [
            line(&[(1, "@9"), (2, "5"), (4, "Zed"), (6, "%20")]),
            line(&[]),
            line(&[(6, "%8"), (8, "fox"), (9, ""), (11, "bash"), (13, "0")]),
            line(&[(0, "agents-2")]),
            line(&[(0, "afcmin"), (6, "%30")]),
        ]
        .join("\n");
        let figures = HashMap::from([("%7".to_string(), "#[fg=red][C / main]".to_string()), ("%8".to_string(), String::new())]);
        let tree = build_tree(&parse_panes(&text), &figures, "");
        assert_eq!(tree.iter().map(|t| t.name.as_str()).collect::<Vec<_>>(), ["Shop", "Zed"]);
        assert_eq!(tree[0].panes.iter().map(|p| p.pane_id.as_str()).collect::<Vec<_>>(), ["%7", "%8"]);
        let (ram, fox) = (&tree[0].panes[0], &tree[0].panes[1]);
        assert_eq!((ram.is_agent, ram.header.as_str(), ram.title.as_str(), ram.active), (true, "[C / main]", "Fix the login form", true));
        assert!(!fox.is_agent, "no header and no turn marks: a plain terminal");
        assert!(build_tree(&[], &HashMap::new(), "").is_empty());
    }

    #[test]
    fn a_sleeping_split_is_an_agent_and_the_tab_name_falls_back() {
        let text = line(&[(4, ""), (12, "agents --pane asleep 0 claude main c1 -")]);
        let tree = build_tree(&parse_panes(&text), &HashMap::new(), "");
        assert_eq!(tree[0].name, "shop");
        assert_eq!((tree[0].panes[0].state, tree[0].panes[0].is_agent), ("asleep", true));
    }

    #[test]
    fn an_agent_stays_an_agent_when_its_header_is_missing() {
        // afc-bar ran out of time: no header for any of them. The turn marks still say "agent".
        let text = [line(&[]), line(&[(6, "%8"), (9, "busy"), (10, "1")]), line(&[(6, "%9"), (9, ""), (10, "0")])].join("\n");
        let tree = build_tree(&parse_panes(&text), &HashMap::new(), "");
        let agents: Vec<bool> = tree[0].panes.iter().map(|p| p.is_agent).collect();
        assert_eq!(agents, [true, true, false], "done, working, and a split with no marks");
    }

    #[test]
    fn count_states_counts_agents_only() {
        let text = [line(&[]), line(&[(6, "%8"), (10, "1")]), line(&[(6, "%9"), (9, ""), (10, "0")])].join("\n");
        let figures = HashMap::from([("%7".to_string(), "x".to_string()), ("%8".to_string(), "x".to_string())]);
        let n = count_states(&build_tree(&parse_panes(&text), &figures, ""));
        assert_eq!(n, Counts { working: 1, done: 1, ..Counts::default() });
    }

    #[test]
    fn find_client_by_its_process_id() {
        let s = SEP;
        let text = format!("100{s}agents{s}@1{s}%2\n200{s}agents-2{s}@3{s}%7\n300{s}bad name{s}@3{s}%7\n");
        let hit = find_client(&text, 200).unwrap();
        assert_eq!((hit.session.as_str(), hit.window_id.as_str(), hit.pane_id.as_str()), ("agents-2", "@3", "%7"));
        assert_eq!(find_client(&text, 300), None, "a session name the app would not pass on");
        assert_eq!(find_client(&text, 20), None, "20 is not 200");
        assert_eq!(find_client("", 200), None);
    }

    #[test]
    fn the_sidebar_gets_camel_case_names() {
        let tree = build_tree(&parse_panes(&line(&[])), &HashMap::new(), "");
        let json = serde_json::to_string(&tree[0]).unwrap();
        for key in ["\"windowId\"", "\"paneId\"", "\"isAgent\"", "\"state\":\"done\""] {
            assert!(json.contains(key), "{key} not in {json}");
        }
        let client = serde_json::to_string(&find_client(&format!("7{SEP}agents{SEP}@1{SEP}%2"), 7)).unwrap();
        assert_eq!(client, r#"{"session":"agents","windowId":"@1","paneId":"%2"}"#);
    }
}
