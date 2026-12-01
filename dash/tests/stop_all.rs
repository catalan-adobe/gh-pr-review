//! `cli::stop_all`, in a test binary of its own: it stops every command running in the process, so it can't share one
//! with the other tests.
#![cfg(unix)]

use gh_pr_review_dash::cli::{run, stop_all};
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

/// The PID a command wrote into `<path>`.
fn pid(path: &PathBuf) -> String {
    for _ in 0..100 {
        if let Ok(pid) = std::fs::read_to_string(path)
            && !pid.trim().is_empty()
        {
            return pid.trim().to_string();
        }
        thread::sleep(Duration::from_millis(20));
    }
    panic!("no pid in {}", path.display());
}

/// Whether the process `pid` is gone, within 3 seconds (an orphan is reaped by init).
fn gone(pid: &str) -> bool {
    for _ in 0..150 {
        if !Command::new("kill").args(["-0", pid]).stderr(Stdio::null()).status().unwrap().success() {
            return true;
        }
        thread::sleep(Duration::from_millis(20));
    }
    let _ = Command::new("kill").args(["-9", pid]).status();
    false
}

/// On shutdown, the commands still running are stopped with their children.
#[test]
fn stop_all_stops_the_running_commands_and_their_children() {
    let dir = std::env::temp_dir().join(format!("gh-pr-review-dash-stop-all-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let d = dir.display();
    let script = format!("echo $$ >'{d}/leader'; sleep 30 & echo $! >'{d}/bg'; sleep 30");
    let worker = thread::spawn(move || run(&["sh".into(), "-c".into(), script], &[], Duration::from_secs(60)));
    let (leader, bg) = (pid(&dir.join("leader")), pid(&dir.join("bg")));
    let start = Instant::now();
    stop_all();
    assert!(worker.join().unwrap().is_err());
    assert!(start.elapsed() < Duration::from_secs(3), "took {:?}", start.elapsed());
    assert!(gone(&leader), "the command {leader} is still running");
    assert!(gone(&bg), "its child {bg} is still running");
    let _ = std::fs::remove_dir_all(&dir);
}
