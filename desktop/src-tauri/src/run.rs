//! run: start a program without a shell and wait for it, never longer than asked.
//!
//! "Never longer" has to hold when the program leaves children behind. A child that outlives it
//! keeps its output open, and a reader that waits for the end of that output would wait with it.
//! So the program runs in a process group of its own; when its time is up the whole group is
//! ended, and after it has gone its output is waited for only a moment more.

use std::ffi::OsStr;
use std::io::Read;
use std::os::unix::process::CommandExt;
use std::process::{Command, Stdio};
use std::sync::{mpsc, Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

/// The most output kept from one program; more is cut off.
const MAX_OUTPUT: usize = 4 * 1024 * 1024;
const POLL: Duration = Duration::from_millis(15);
/// How long the output is waited for once the program itself has gone.
const PIPE_GRACE: Duration = Duration::from_millis(400);
const CHUNK: usize = 16 * 1024;

/// What a program left behind. `code` is -1 when it could not start, ran out of time or was
/// ended by a signal.
#[derive(Debug, Default)]
pub struct Output {
    pub code: i32,
    pub out: String,
    pub err: String,
}

/// The variables a child gets on top of this program's own, and the ones it must not see.
#[derive(Debug, Clone, Default)]
pub struct Env {
    pub set: Vec<(String, String)>,
    pub unset: Vec<String>,
}

/// What has been read from one pipe so far, and a signal for its end.
struct Capture {
    text: Arc<Mutex<Vec<u8>>>,
    done: mpsc::Receiver<()>,
}

fn capture<R: Read + Send + 'static>(pipe: Option<R>) -> Capture {
    let text = Arc::new(Mutex::new(Vec::new()));
    let (tx, done) = mpsc::channel();
    let shared = Arc::clone(&text);
    thread::spawn(move || {
        let Some(mut pipe) = pipe else { return };
        let mut buf = vec![0u8; CHUNK];
        while let Ok(n) = pipe.read(&mut buf) {
            if n == 0 {
                break;
            }
            let Ok(mut kept) = shared.lock() else { break };
            // Once the cap is reached the rest is read and dropped: a program that could not
            // write would never end.
            let room = MAX_OUTPUT - kept.len();
            kept.extend_from_slice(&buf[..n.min(room)]);
        }
        let _ = tx.send(());
    });
    Capture { text, done }
}

impl Capture {
    /// The text read by the time the pipe ended, or by `grace` from now, whichever is first.
    fn take(self, grace: Duration) -> String {
        let _ = self.done.recv_timeout(grace);
        let kept = self.text.lock().map(|k| k.clone()).unwrap_or_default();
        String::from_utf8_lossy(&kept).into_owned()
    }
}

/// End every process of the group that `pid` leads.
fn kill_group(pid: u32) {
    let group = format!("-{pid}");
    let _ = Command::new("/bin/kill").args(["-KILL", "--", &group]).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).status();
}

/// Run `program` with `args`. It never fails and never waits longer than `timeout` plus a
/// moment: what went wrong is in the `Output`.
pub fn run<S: AsRef<OsStr>>(program: S, args: &[&str], env: &Env, timeout: Duration) -> Output {
    let mut cmd = Command::new(program);
    cmd.args(args).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped()).process_group(0);
    cmd.envs(env.set.iter().map(|(k, v)| (k, v)));
    for k in &env.unset {
        cmd.env_remove(k);
    }
    let mut child = match cmd.spawn() {
        Ok(c) => c,
        Err(e) => return Output { code: -1, out: String::new(), err: e.to_string() },
    };
    let out = capture(child.stdout.take());
    let err = capture(child.stderr.take());
    let deadline = Instant::now() + timeout;
    let code = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status.code().unwrap_or(-1),
            Ok(None) if Instant::now() < deadline => thread::sleep(POLL),
            _ => {
                kill_group(child.id());
                let _ = child.kill();
                let _ = child.wait();
                break -1;
            }
        }
    };
    Output { code, out: out.take(PIPE_GRACE), err: err.take(PIPE_GRACE) }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sh(script: &str, ms: u64) -> Output {
        run("sh", &["-c", script], &Env::default(), Duration::from_millis(ms))
    }

    #[test]
    fn output_and_status_come_back() {
        let r = sh("echo out; echo err >&2; exit 3", 5000);
        assert_eq!((r.code, r.out.as_str(), r.err.as_str()), (3, "out\n", "err\n"));
    }

    /// True once no process has this id any more (looked at for up to two seconds).
    fn has_gone(pid: &str) -> bool {
        (0..40).any(|_| {
            let alive = Command::new("/bin/kill").args(["-0", pid]).stderr(Stdio::null()).status().map(|s| s.success()).unwrap_or(false);
            if alive {
                thread::sleep(Duration::from_millis(50));
            }
            !alive
        })
    }

    #[test]
    fn a_program_that_runs_too_long_is_ended_with_its_children() {
        let start = Instant::now();
        let r = sh("sleep 30 & echo $!; wait", 300); // sh waits for its child, the sleep, and names it
        assert_eq!(r.code, -1);
        let child = r.out.trim();
        assert!(child.parse::<u32>().is_ok(), "what it printed before its time was up is kept: {:?}", r.out);
        assert!(start.elapsed() < Duration::from_secs(3), "took {:?}", start.elapsed());
        assert!(has_gone(child), "the child (process {child}) was ended with the program");
    }

    #[test]
    fn a_child_left_behind_does_not_hold_the_answer_back() {
        let start = Instant::now();
        let r = sh("sleep 4 & echo started", 5000); // the sleep keeps the output open after sh has gone
        assert_eq!((r.code, r.out.as_str()), (0, "started\n"));
        assert!(start.elapsed() < Duration::from_secs(2), "took {:?}", start.elapsed());
    }

    #[test]
    fn a_program_that_does_not_exist_is_an_answer_not_a_panic() {
        let r = run("no-such-program-acf", &[], &Env::default(), Duration::from_secs(1));
        assert_eq!(r.code, -1);
        assert!(!r.err.is_empty());
    }

    #[test]
    fn variables_are_set_and_taken_away() {
        std::env::set_var("ACF_RUN_TEST_GONE", "here");
        let env = Env { set: vec![("ACF_RUN_TEST_SET".into(), "yes".into())], unset: vec!["ACF_RUN_TEST_GONE".into()] };
        let r = run("sh", &["-c", "echo \"$ACF_RUN_TEST_SET-${ACF_RUN_TEST_GONE:-none}\""], &env, Duration::from_secs(5));
        assert_eq!(r.out, "yes-none\n");
    }

    #[test]
    fn the_input_is_closed_so_a_reader_does_not_wait() {
        assert_eq!(sh("cat; echo done", 5000).out, "done\n");
    }

    #[test]
    fn output_beyond_the_cap_is_cut_off() {
        let r = sh("head -c 5000000 /dev/zero | tr '\\0' x", 20000);
        assert_eq!(r.out.len(), MAX_OUTPUT);
    }
}
