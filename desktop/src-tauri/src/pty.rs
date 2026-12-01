//! pty: one program on a pseudo terminal, for the app's terminal view.
//!
//! The fleet's tmux client needs a real terminal. `spawn` starts a command on one; what the
//! command prints goes to `on_data` as bytes, and `on_exit` gets its status when it ends.

use portable_pty::{native_pty_system, ChildKiller, CommandBuilder, MasterPty, PtySize};
use std::io::{Read, Write};
use std::path::Path;
use std::thread;

use crate::run::Env;

/// Columns or rows: more is a mistake, not a screen.
pub const MAX_DIM: u16 = 1000;
const MIN_DIM: u16 = 2;
const CHUNK: usize = 65536;

/// A running terminal. Dropping it hangs the terminal up.
pub struct Pty {
    master: Box<dyn MasterPty + Send>,
    writer: Box<dyn Write + Send>,
    killer: Box<dyn ChildKiller + Send + Sync>,
    /// The process id of the command; it is the tmux client's once `agents` has become tmux.
    pub pid: Option<u32>,
}

fn size(cols: u16, rows: u16) -> PtySize {
    PtySize {
        cols: cols.clamp(MIN_DIM, MAX_DIM),
        rows: rows.clamp(MIN_DIM, MAX_DIM),
        pixel_width: 0,
        pixel_height: 0,
    }
}

/// Start `cmd` on a new terminal of `cols` x `rows`.
pub fn spawn(
    cmd: &[String],
    cols: u16,
    rows: u16,
    env: &Env,
    cwd: &Path,
    on_data: impl Fn(&[u8]) + Send + 'static,
    on_exit: impl FnOnce(i32) + Send + 'static,
) -> Result<Pty, String> {
    let program = cmd.first().ok_or("no command for the terminal")?;
    let pair = native_pty_system().openpty(size(cols, rows)).map_err(|e| e.to_string())?;
    let mut builder = CommandBuilder::new(program);
    builder.args(&cmd[1..]);
    builder.cwd(cwd);
    for (k, v) in &env.set {
        builder.env(k, v);
    }
    for k in &env.unset {
        builder.env_remove(k);
    }
    let mut child = pair.slave.spawn_command(builder).map_err(|e| format!("{program}: {e}"))?;
    drop(pair.slave); // the command holds the terminal now: when it ends, the reader sees the end
    let pid = child.process_id();
    let killer = child.clone_killer();
    let mut reader = pair.master.try_clone_reader().map_err(|e| e.to_string())?;
    let writer = pair.master.take_writer().map_err(|e| e.to_string())?;
    thread::spawn(move || {
        let mut buf = vec![0u8; CHUNK];
        loop {
            match reader.read(&mut buf) {
                Ok(0) | Err(_) => break, // Linux: an error once the command has gone
                Ok(n) => on_data(&buf[..n]),
            }
        }
        let code = child.wait().map(|s| s.exit_code() as i32).unwrap_or(-1);
        on_exit(code);
    });
    Ok(Pty { master: pair.master, writer, killer, pid })
}

impl Pty {
    /// Typed or pasted bytes, to the command.
    pub fn write(&mut self, bytes: &[u8]) -> Result<(), String> {
        self.writer.write_all(bytes).and_then(|_| self.writer.flush()).map_err(|e| e.to_string())
    }

    /// A new size for the terminal; out-of-range numbers are brought into range.
    pub fn resize(&self, cols: u16, rows: u16) -> Result<(), String> {
        self.master.resize(size(cols, rows)).map_err(|e| e.to_string())
    }
}

impl Drop for Pty {
    fn drop(&mut self) {
        let _ = self.killer.kill(); // a hang-up first: tmux detaches, the fleet keeps running
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc;
    use std::time::Duration;

    const WAIT: Duration = Duration::from_secs(10);

    /// Run `script` under sh on a terminal; returns the terminal, its output channel and its exit channel.
    fn start(script: &str, cols: u16, rows: u16) -> (Pty, mpsc::Receiver<Vec<u8>>, mpsc::Receiver<i32>) {
        let (data_tx, data_rx) = mpsc::channel();
        let (exit_tx, exit_rx) = mpsc::channel();
        let cmd = ["sh".to_string(), "-c".to_string(), script.to_string()];
        let pty = spawn(
            &cmd, cols, rows, &Env::default(), Path::new("/"),
            move |b| { let _ = data_tx.send(b.to_vec()); },
            move |code| { let _ = exit_tx.send(code); },
        )
        .expect("the terminal starts");
        (pty, data_rx, exit_rx)
    }

    /// Everything printed until the command ended, and its status.
    fn finish(data: mpsc::Receiver<Vec<u8>>, exit: mpsc::Receiver<i32>) -> (String, i32) {
        let code = exit.recv_timeout(WAIT).expect("the command ends");
        let bytes: Vec<u8> = data.try_iter().flatten().collect();
        (String::from_utf8_lossy(&bytes).into_owned(), code)
    }

    #[test]
    fn the_command_runs_on_a_terminal_of_the_asked_size() {
        let (pty, data, exit) = start("tty >/dev/null && stty size", 97, 31);
        assert!(pty.pid.unwrap_or(0) > 1);
        let (out, code) = finish(data, exit);
        assert_eq!(code, 0);
        assert!(out.contains("31 97"), "{out}");
    }

    #[test]
    fn typed_bytes_reach_the_command_and_its_answer_comes_back() {
        let (mut pty, data, exit) = start("read line; echo \"got:$line\"", 80, 24);
        pty.write("héllo\n".as_bytes()).unwrap();
        let (out, code) = finish(data, exit);
        assert_eq!(code, 0);
        assert!(out.contains("got:héllo"), "{out}");
    }

    #[test]
    fn a_resize_changes_the_size_and_wild_numbers_are_brought_into_range() {
        let (mut pty, data, exit) = start("read a; stty size; read b; stty size", 80, 24);
        pty.resize(120, 40).unwrap();
        pty.write(b"\n").unwrap();
        thread::sleep(Duration::from_millis(300));
        pty.resize(0, 60000).unwrap();
        pty.write(b"\n").unwrap();
        let (out, code) = finish(data, exit);
        assert_eq!(code, 0);
        assert!(out.contains("40 120"), "{out}");
        assert!(out.contains(&format!("{MAX_DIM} {MIN_DIM}")), "{out}");
    }

    #[test]
    fn the_status_of_the_command_comes_back() {
        let (_pty, data, exit) = start("exit 7", 80, 24);
        assert_eq!(finish(data, exit).1, 7);
    }

    #[test]
    fn dropping_the_terminal_ends_the_command() {
        let (pty, _data, exit) = start("sleep 30", 80, 24);
        drop(pty);
        assert_ne!(exit.recv_timeout(WAIT).expect("the command ends when the terminal goes"), 0);
    }

    #[test]
    fn no_command_and_no_such_command_are_errors() {
        let none = spawn(&[], 80, 24, &Env::default(), Path::new("/"), |_| {}, |_| {});
        assert!(none.is_err());
        let missing = spawn(&["no-such-program-acf".to_string()], 80, 24, &Env::default(), Path::new("/"), |_| {}, |_| {});
        assert!(missing.is_err());
    }
}
