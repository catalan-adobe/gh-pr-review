//! The `inline` launcher: jobs as background processes, and their files in `<state>/jobs/`.
//!
//! A job runs `/bin/sh -c WRAPPER <exit-file> <argv…>` in a new session (`setsid` in `pre_exec`): its own process
//! group, no controlling terminal, so quitting the dashboard or closing its terminal does not stop it. stdout and
//! stderr go to `<id>.log`. When the command ends, the wrapper writes its exit code to `<id>.exit` (through a temporary
//! file and `mv`, so a reader never sees half of it).
//!
//! The gate: the wrapper's stdin is a pipe from the dashboard, and the wrapper runs nothing before it reads `go` from
//! it. The dashboard writes `go` once the job's record (`<id>.json`, with the wrapper's PID) is saved: a job never runs
//! without a record that tells the next dashboard about it. A dashboard that dies (or fails to save the record) before
//! that closes the pipe: the wrapper reads the end of it and exits without running the command (code 125, no exit
//! file), and removes the log when no record names it. The command's stdin is `/dev/null`.
//!
//! Identity: a PID outlives its process, and may name another one later. A record keeps the wrapper's PID, its process
//! group (the same number: the wrapper leads its session) and the time its process started, as `ps` gives it, read at
//! launch: a dashboard that finds the record tells from them whether the job still runs (`identity`).
//!
//! Signals go only to a job this dashboard process started, through its wrapper's child handle (`Owned`), never to a
//! number read from a record: a check with `ps` can't hold the process across the `kill` that follows it. While the
//! wrapper is an unreaped child of this process its PID can't be reused, so no other process group can get that number
//! (a group's ID is its leader's PID), and no process outside the job's session can join its group (setpgid(2) stays
//! within a session): `kill(-pgid)` reaches the job's group and nothing else. A job found at start (another dashboard
//! session started it) is followed, never signalled.
//!
//! `K` sends SIGTERM to the whole group, waits for the wrapper to record the end, then sends SIGKILL to what
//! is left (the jobs worker, `jobs_worker.rs`). The wrapper traps SIGTERM (the command does not inherit a trap), so it
//! outlives the command and records how it ended. A wrapper killed outright (SIGKILL, a reboot) leaves no exit file: a
//! job whose process is gone without one is lost.
//!
//! The jobs folder's lock (`.lock`, flock(2)) serializes the admission of jobs between dashboards that share the
//! folder: one at a time reads the records, counts the running jobs and starts one.

use crate::jobs::JobRecord;
use std::collections::HashSet;
use std::ffi::OsStr;
use std::fs::{self, OpenOptions};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::time::{SystemTime, UNIX_EPOCH};

/// The wrapper: `$1` is the exit file (`<id>.exit`, next to `<id>.json` and `<id>.log`), the rest the command.
/// When stopped (`SIGTERM`), if an intermediary such as `gh` exits early while the CLI is still cleaning up its
/// reviewer in this process group, wait up to 4 s (under `jobs_worker::GRACE` of 5 s, above the CLI's 3 s child
/// grace) for lingering group members to exit before publishing `.exit` and triggering `SIGKILL`.
const WRAPPER: &str = r#"exit_file=$1
shift
stopped=0
trap 'stopped=1' TERM
gate=
IFS= read -r gate
if [ "$gate" != go ]; then
	base=${exit_file%.exit}
	[ -e "$base.json" ] || rm -f "$base.log"
	exit 125
fi
exec </dev/null
"$@"
code=$?
if [ "$stopped" = 1 ]; then
	ticks=40
	while [ "$ticks" -gt 0 ]; do
		ps_out=$(ps -A -o pid= -o ppid= -o pgid= 2>/dev/null)
		if [ $? -eq 0 ] && [ -n "$ps_out" ]; then
			scan=$(printf '%s\n' "$ps_out" | awk -v w="$$" '
				{ up[$1] = $2; pg[$1] = $3 }
				END {
					if (!(w in pg)) exit 1
					own[w] = 1; more = 1
					while (more) {
						more = 0
						for (p in up) if (!(p in own) && (up[p] in own)) { own[p] = 1; more = 1 }
					}
					for (p in pg) if (pg[p] == w && !(p in own)) { print "busy"; exit 0 }
					print "empty"
				}')
			[ $? -eq 0 ] && [ "$scan" = empty ] && break
		fi
		sleep 0.1
		ticks=$((ticks - 1))
	done
fi
(umask 077 && echo "$code" >"$exit_file.tmp") && mv -f "$exit_file.tmp" "$exit_file"
"#;

/// The CLI's state folder, by the CLI's own rule (`state_root` and `state_root_pin` in `lib/state.sh`):
/// `$GH_PR_REVIEW_STATE` (a relative one against the current folder), else `$XDG_STATE_HOME/gh-pr-review` when it is
/// absolute, else `~/.local/state/gh-pr-review`. `tests/contract.rs` checks it against the CLI.
pub fn state_root() -> Option<PathBuf> {
    let cwd = std::env::current_dir().ok()?;
    state_root_from(
        std::env::var_os("GH_PR_REVIEW_STATE").as_deref(),
        std::env::var_os("XDG_STATE_HOME").as_deref(),
        std::env::var_os("HOME").as_deref(),
        &cwd,
    )
}

pub fn state_root_from(
    state: Option<&OsStr>,
    xdg: Option<&OsStr>,
    home: Option<&OsStr>,
    cwd: &Path,
) -> Option<PathBuf> {
    if let Some(s) = state.filter(|s| !s.is_empty()) {
        let p = Path::new(s);
        if p.is_absolute() {
            return Some(p.to_path_buf());
        }
        // As state_root_pin: leading `./` dropped, `.` is the folder itself.
        let mut rel = s.to_str().map(str::to_string)?;
        while let Some(rest) = rel.strip_prefix("./") {
            rel = rest.to_string();
        }
        return Some(if rel == "." || rel.is_empty() { cwd.to_path_buf() } else { cwd.join(rel) });
    }
    let xdg = match xdg.map(Path::new) {
        Some(x) if x.is_absolute() => x.to_path_buf(),
        _ => Path::new(home.filter(|h| !h.is_empty())?).join(".local/state"),
    };
    Some(xdg.join("gh-pr-review"))
}

/// The jobs folder: `<id>.json`, `<id>.log` and `<id>.exit` per job. Files 0600, the folder 0700.
#[derive(Debug, Clone)]
pub struct Store {
    dir: PathBuf,
}

/// A job ID is a file name: letters, digits and `-` only.
fn valid_id(id: &str) -> bool {
    !id.is_empty() && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-')
}

fn unix(t: SystemTime) -> i64 {
    t.duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs() as i64)
}

impl Store {
    /// Opens `dir`, made 0700 (with the folders above it that are missing, as the CLI makes its state folder).
    pub fn open(dir: PathBuf) -> io::Result<Store> {
        fs::DirBuilder::new().recursive(true).mode(0o700).create(&dir)?;
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o700))?;
        Ok(Store { dir })
    }

    pub fn dir(&self) -> &Path {
        &self.dir
    }

    pub fn file(&self, id: &str, ext: &str) -> PathBuf {
        self.dir.join(format!("{id}.{ext}"))
    }

    /// Writes `<id>.json`: to a temporary file, then renamed over the old one.
    pub fn save(&self, record: &JobRecord) -> io::Result<()> {
        if !valid_id(&record.id) {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, format!("bad job id {:?}", record.id)));
        }
        let json = serde_json::to_vec_pretty(record).map_err(io::Error::other)?;
        let tmp = self.dir.join(format!(".{}.json.{}.tmp", record.id, std::process::id()));
        let write = || -> io::Result<()> {
            let mut f = OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(&tmp)?;
            f.write_all(&json)?;
            f.write_all(b"\n")?;
            f.sync_all()?;
            fs::rename(&tmp, self.file(&record.id, "json"))
        };
        write().inspect_err(|_| {
            let _ = fs::remove_file(&tmp);
        })
    }

    /// One job record by ID, when its `.json` file exists and reads as that job.
    pub fn record(&self, id: &str) -> Option<JobRecord> {
        if !valid_id(id) {
            return None;
        }
        let r: JobRecord = serde_json::from_slice(&fs::read(self.file(id, "json")).ok()?).ok()?;
        (r.id == id).then_some(r)
    }

    /// Every job record in the folder, oldest first. A file that does not read as one is skipped.
    pub fn records(&self) -> Vec<JobRecord> {
        self.new_records(&HashSet::new())
    }

    /// Every job record in the folder whose ID is not in `known`, oldest first. Already-known files are not read.
    pub fn new_records(&self, known: &HashSet<String>) -> Vec<JobRecord> {
        let Ok(entries) = fs::read_dir(&self.dir) else { return Vec::new() };
        let mut out: Vec<JobRecord> = entries
            .filter_map(Result::ok)
            .filter_map(|e| {
                let name = e.file_name().into_string().ok()?;
                let id = name.strip_suffix(".json")?;
                if !valid_id(id) || known.contains(id) {
                    return None;
                }
                let r: JobRecord = serde_json::from_slice(&fs::read(e.path()).ok()?).ok()?;
                (r.id == id).then_some(r)
            })
            .collect();
        out.sort_by(|a, b| (a.started_at, &a.id).cmp(&(b.started_at, &b.id)));
        out
    }

    /// The exit file's text and time, when the job has one.
    pub fn exit(&self, id: &str) -> Option<(String, i64)> {
        let path = self.file(id, "exit");
        let text = fs::read_to_string(&path).ok()?;
        let at = fs::metadata(&path).and_then(|m| m.modified()).map_or_else(|_| unix(SystemTime::now()), unix);
        Some((text, at))
    }

    /// Removes the job's files: the record last, so that a job whose other files could not go keeps the record that
    /// lists it (and `c` can try again). A file already gone is no error.
    pub fn remove(&self, id: &str) -> io::Result<()> {
        if !valid_id(id) {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, format!("bad job id {id:?}")));
        }
        for ext in ["exit.tmp", "exit", "log", "json"] {
            match fs::remove_file(self.file(id, ext)) {
                Err(e) if e.kind() != io::ErrorKind::NotFound => return Err(e),
                _ => {}
            }
        }
        Ok(())
    }

    /// The folder's lock, held until the guard is dropped: admission (reading the records, counting the running jobs,
    /// starting one) takes it, so that dashboards sharing the folder admit one job at a time. Blocks while another
    /// holds it.
    pub fn lock(&self) -> io::Result<FolderLock> {
        let file =
            OpenOptions::new().write(true).create(true).truncate(false).mode(0o600).open(self.dir.join(".lock"))?;
        crate::sys::lock_exclusive(&file)?;
        Ok(FolderLock(file))
    }

    /// The last `bytes` of the log, from a line start.
    pub fn log_tail(&self, id: &str, bytes: u64) -> String {
        let Ok(mut f) = fs::File::open(self.file(id, "log")) else { return String::new() };
        let len = f.metadata().map_or(0, |m| m.len());
        let from = len.saturating_sub(bytes);
        if f.seek(SeekFrom::Start(from)).is_err() {
            return String::new();
        }
        let mut buf = Vec::new();
        let _ = f.read_to_end(&mut buf);
        let text = String::from_utf8_lossy(&buf).into_owned();
        match (from > 0, text.find('\n')) {
            (true, Some(i)) => text[i + 1..].to_string(),
            _ => text,
        }
    }

    /// The log's last line with text in it, cleaned for the screen.
    pub fn last_line(&self, id: &str) -> Option<String> {
        self.log_tail(id, 4096).lines().rev().map(clean_line).find(|l| !l.trim().is_empty())
    }
}

/// The jobs folder's lock (`Store::lock`): released when dropped.
#[derive(Debug)]
pub struct FolderLock(#[allow(dead_code)] fs::File);

/// A log line as the screen can show it: what a `\r` redraw left, without escape sequences and control characters.
pub fn clean_line(line: &str) -> String {
    let line = line.trim_end_matches('\r');
    let line = line.rsplit('\r').next().unwrap_or(line);
    let mut out = String::with_capacity(line.len());
    let mut chars = line.chars().peekable();
    while let Some(c) = chars.next() {
        match c {
            // CSI: ESC [ … final byte in @..~; other escapes: the next character.
            '\x1b' => {
                if chars.peek() == Some(&'[') {
                    chars.next();
                    for d in chars.by_ref() {
                        if ('@'..='~').contains(&d) {
                            break;
                        }
                    }
                } else {
                    chars.next();
                }
            }
            '\t' => out.push_str("    "),
            c if c.is_control() => {}
            c => out.push(c),
        }
    }
    out
}

/// A job's wrapper, started and waiting at its gate: `open` lets it run the command, dropping it makes it exit without
/// running anything.
#[derive(Debug)]
pub struct Gated {
    pub child: Child,
    gate: ChildStdin,
}

impl Gated {
    pub fn pid(&self) -> u32 {
        self.child.id()
    }

    /// Lets the wrapper run the command. A wrapper already gone (killed) does not read it: its job is then lost, as
    /// the files tell.
    pub fn open(mut self) -> Owned {
        let _ = self.gate.write_all(b"go\n");
        drop(self.gate);
        Owned(self.child)
    }

    /// Closes the gate unopened and reaps the wrapper, which exits without running the command.
    pub fn abort(self) {
        let Gated { mut child, gate } = self;
        drop(gate);
        let _ = child.wait();
    }
}

/// Starts the wrapper of `record`'s command in a session of its own, waiting at its gate: its log is made (empty),
/// an old exit file removed.
pub fn spawn_gated(store: &Store, record: &JobRecord) -> io::Result<Gated> {
    if !valid_id(&record.id) {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, format!("bad job id {:?}", record.id)));
    }
    if record.argv.is_empty() {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "no command"));
    }
    let log =
        OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(store.file(&record.id, "log"))?;
    let _ = fs::remove_file(store.file(&record.id, "exit"));
    let mut cmd = Command::new("/bin/sh");
    cmd.arg("-c")
        .arg(WRAPPER)
        .arg("gh-pr-review-job")
        .arg(store.file(&record.id, "exit"))
        .args(&record.argv)
        .env("GH_PR_REVIEW_JOB_ID", &record.id)
        .stdin(Stdio::piped())
        .stdout(log.try_clone()?)
        .stderr(log);
    // SAFETY: the closure runs in the child between fork and exec, and only calls setsid(2), which is
    // async-signal-safe.
    unsafe {
        cmd.pre_exec(crate::sys::new_session);
    }
    let mut child = cmd.spawn()?;
    let Some(gate) = child.stdin.take() else {
        let _ = child.kill();
        let _ = child.wait();
        return Err(io::Error::other("no pipe to the job's wrapper"));
    };
    Ok(Gated { child, gate })
}

/// A job's wrapper, started by this process and not reaped yet: the only handle that signals a job's group. Reaping it
/// (`try_reap`, `wait`) gives it up, so that no signal goes to the group's number once the PID is free.
#[derive(Debug)]
pub struct Owned(Child);

impl Owned {
    pub fn id(&self) -> u32 {
        self.0.id()
    }

    /// Sends `signal` to the job's process group; false when it is gone. Safe because the wrapper, the group's leader,
    /// is this process's child and not reaped (it may have ended: a zombie still holds its PID): the number names the
    /// job's group (see the module's doc).
    pub fn signal(&self, signal: i32) -> bool {
        crate::sys::signal_group(self.0.id(), signal)
    }

    /// The wrapper, while it runs; `None` once it ended (reaped now) or can't be waited for (the handle is given up).
    pub fn try_reap(mut self) -> Option<Owned> {
        match self.0.try_wait() {
            Ok(None) => Some(self),
            _ => None,
        }
    }

    /// Waits for the wrapper to end, and reaps it.
    pub fn wait(mut self) -> io::Result<std::process::ExitStatus> {
        self.0.wait()
    }
}

/// Starts the job of `record` (its `argv`): the wrapper, its identity, then the record (with the PID, the process's
/// start time and `now`), and only then the command. The job is the returned child: reap it (`try_reap`) so that its
/// end shows. On an error nothing runs, and the wrapper is reaped.
pub fn launch(store: &Store, record: &mut JobRecord, now: i64) -> io::Result<Owned> {
    let gated = spawn_gated(store, record)?;
    let pid = gated.pid();
    let abort = |gated: Gated, e: io::Error| {
        gated.abort();
        let _ = fs::remove_file(store.file(&record.id, "log"));
        Err(e)
    };
    // The wrapper waits at the gate: it is alive, and its own group's leader.
    let id = match identify(pid) {
        Ok(Some(id)) if id.pgid == pid => id,
        Ok(_) => return abort(gated, io::Error::other("the job's process is not its group's leader")),
        Err(e) => return abort(gated, io::Error::other(format!("can't read the job's process (ps): {e}"))),
    };
    record.pid = pid;
    record.pgid = pid;
    record.proc_start = Some(id.start);
    record.started_at = now;
    if let Err(e) = store.save(record) {
        // Without its record the job would run untracked: it does not run.
        return abort(gated, e);
    }
    Ok(gated.open())
}

/// A process as `ps` sees it: its process group, and the time it started (to the second; `ps -o lstart`, in UTC and
/// the C locale, so that the text is the same for every dashboard on the machine).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProcId {
    pub pgid: u32,
    pub start: String,
}

/// The process `pid` as `ps` sees it; `None` when there is no such process. A zombie (ended, not reaped yet) is still
/// there: its PID is not free until then.
pub fn identify(pid: u32) -> io::Result<Option<ProcId>> {
    if pid <= 1 || i32::try_from(pid).is_err() {
        return Ok(None);
    }
    let out = Command::new("ps")
        .args(["-o", "pgid=", "-o", "lstart=", "-p", &pid.to_string()])
        .env("LC_ALL", "C")
        .env("TZ", "UTC0")
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()?;
    let text = String::from_utf8_lossy(&out.stdout);
    let text = text.trim();
    if text.is_empty() {
        // ps exits 1 and prints nothing for a PID that names no process.
        return Ok(None);
    }
    let (pgid, start) = text.split_once(char::is_whitespace).unwrap_or((text, ""));
    let pgid = pgid.parse().map_err(|_| io::Error::other(format!("ps printed {text:?}")))?;
    let start = start.split_whitespace().collect::<Vec<_>>().join(" ");
    if start.is_empty() {
        return Err(io::Error::other(format!("ps printed {text:?}")));
    }
    Ok(Some(ProcId { pgid, start }))
}

/// Whether a job's wrapper is still the process its record names.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Identity {
    /// The PID is the wrapper's: the same group, started at the same time.
    Same,
    /// No process has the PID.
    Gone,
    /// Another process has the PID now.
    Reused,
    /// It can't be told: `ps` failed, or the record has no start time.
    Unknown,
}

/// Whether the process the record names is still its job's wrapper (or, for an external CLI run, that CLI process).
pub fn identity(record: &JobRecord) -> Identity {
    if record.pid <= 1 || (!record.external && record.pgid != record.pid) {
        return Identity::Unknown;
    }
    match (identify(record.pid), &record.proc_start) {
        (Ok(None), _) => Identity::Gone,
        (Err(_), _) | (Ok(Some(_)), None) => Identity::Unknown,
        (Ok(Some(p)), Some(start)) if p.pgid == record.pgid && p.start == *start => Identity::Same,
        (Ok(Some(_)), Some(_)) => Identity::Reused,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::jobs::{JobKind, JobState};
    use crate::sys::{SIGKILL, SIGTERM};
    use std::time::{Duration, Instant};

    struct TempDir(PathBuf);

    impl TempDir {
        fn new(name: &str) -> TempDir {
            let dir = std::env::temp_dir().join(format!("gh-pr-review-dash-launcher-{name}-{}", std::process::id()));
            let _ = fs::remove_dir_all(&dir);
            TempDir(dir)
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn record(id: &str, argv: &[&str]) -> JobRecord {
        JobRecord {
            id: id.into(),
            kind: JobKind::Round,
            pr: "h/o/r#1".into(),
            url: "https://h/o/r/pull/1".into(),
            account: None,
            argv: argv.iter().map(|s| s.to_string()).collect(),
            source_preview: None,
            started_at: 0,
            pid: 0,
            pgid: 0,
            proc_start: None,
            login: None,
            stop_requested: false,
            notified: false,
            external: false,
            has_preview: false,
        }
    }

    fn mode(path: &Path) -> u32 {
        fs::metadata(path).unwrap().permissions().mode() & 0o777
    }

    /// The state of a job as the poll reads it.
    fn state(store: &Store, r: &JobRecord) -> JobState {
        let exit = store.exit(&r.id).map(|(t, _)| t);
        JobState::from_files(exit.as_deref(), identity(r) == Identity::Same, r.stop_requested)
    }

    #[test]
    fn the_state_root_is_the_clis() {
        let os = |s: &str| Some(std::ffi::OsString::from(s));
        let at = |state: Option<std::ffi::OsString>, xdg: Option<std::ffi::OsString>| {
            state_root_from(state.as_deref(), xdg.as_deref(), os("/home/me").as_deref(), Path::new("/work"))
        };
        assert_eq!(at(None, None), Some(PathBuf::from("/home/me/.local/state/gh-pr-review")));
        assert_eq!(at(os(""), os("")), Some(PathBuf::from("/home/me/.local/state/gh-pr-review")));
        assert_eq!(at(None, os("/x/state")), Some(PathBuf::from("/x/state/gh-pr-review")));
        // A relative XDG_STATE_HOME is invalid: ignored.
        assert_eq!(at(None, os("rel")), Some(PathBuf::from("/home/me/.local/state/gh-pr-review")));
        assert_eq!(at(os("/s"), os("/x")), Some(PathBuf::from("/s")));
        assert_eq!(at(os("./a/b"), None), Some(PathBuf::from("/work/a/b")));
        assert_eq!(at(os("."), None), Some(PathBuf::from("/work")));
    }

    #[test]
    fn files_are_private_and_written_whole() {
        let tmp = TempDir::new("files");
        let store = Store::open(tmp.0.join("state/jobs")).unwrap();
        assert_eq!(mode(store.dir()), 0o700);
        let mut r = record("j-1", &["true"]);
        store.save(&r).unwrap();
        assert_eq!(mode(&store.file("j-1", "json")), 0o600);
        r.notified = true;
        store.save(&r).unwrap();
        assert_eq!(store.records(), vec![r.clone()]);
        // Only the record is in the folder: no temporary file left.
        let names: Vec<_> = fs::read_dir(store.dir()).unwrap().map(|e| e.unwrap().file_name()).collect();
        assert_eq!(names, ["j-1.json"]);
        assert!(store.save(&record("../x", &["true"])).is_err());
        fs::write(store.dir().join("junk.json"), "{").unwrap();
        assert_eq!(store.records().len(), 1);
        store.remove("j-1").unwrap();
        assert!(store.records().is_empty());
        // Gone already: no error.
        store.remove("j-1").unwrap();
    }

    #[test]
    fn log_lines_are_cleaned() {
        assert_eq!(clean_line("\x1b[1;32mok\x1b[0m done"), "ok done");
        assert_eq!(clean_line("10%\r50%\r100%"), "100%");
        assert_eq!(clean_line("a\tb\x07"), "a    b");
    }

    fn wait_for(what: &str, cond: impl Fn() -> bool) {
        let until = Instant::now() + Duration::from_secs(10);
        while !cond() {
            assert!(Instant::now() < until, "timed out waiting for {what}");
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    /// A job runs in its own session, with stdin from /dev/null and its output in the log; its exit code lands in the
    /// exit file.
    #[test]
    fn a_job_runs_in_its_own_session_and_records_its_exit() {
        let tmp = TempDir::new("run");
        let store = Store::open(tmp.0.clone()).unwrap();
        let script = "echo out; echo err >&2; read x || echo no-stdin; ps -o pgid=,tty= -p $$; exit 5";
        let mut r = record("j-2", &["sh", "-c", script]);
        let child = launch(&store, &mut r, 1234).unwrap();
        assert_eq!((r.pid, r.pgid, r.started_at), (child.id(), child.id(), 1234));
        assert_eq!(store.records(), vec![r.clone()]);
        // The record names the wrapper's process: its start time, as ps gives it.
        let start = r.proc_start.clone().unwrap();
        assert!(start.split_whitespace().count() == 5, "{start}");
        assert_eq!(identity(&r), Identity::Same);
        child.wait().unwrap();
        assert_eq!(state(&store, &r), JobState::NothingNew);
        let log = fs::read_to_string(store.file("j-2", "log")).unwrap();
        let lines: Vec<&str> = log.lines().collect();
        assert_eq!(&lines[..3], ["out", "err", "no-stdin"], "{log}");
        // The process group is the wrapper's, without a controlling terminal (`?`, `??` on macOS).
        let (pgid, tty) = lines[3].trim().split_once(' ').unwrap();
        assert_eq!((pgid, tty.trim().trim_matches('?')), (r.pid.to_string().as_str(), ""), "{log}");
        assert_eq!(mode(&store.file("j-2", "log")), 0o600);
        assert_eq!(mode(&store.file("j-2", "exit")), 0o600);
        assert_eq!(store.last_line("j-2").as_deref(), Some(lines[3]));
    }

    /// Stopping a job stops its whole group; the wrapper outlives SIGTERM and records the code.
    #[test]
    fn stop_ends_the_group_and_the_wrapper_records_it() {
        let tmp = TempDir::new("stop");
        let store = Store::open(tmp.0.clone()).unwrap();
        let bg = tmp.0.join("bg");
        let script = format!("sleep 30 & echo $! >'{}'; sleep 30", bg.display());
        let mut r = record("j-3", &["sh", "-c", &script]);
        let child = launch(&store, &mut r, 0).unwrap();
        wait_for("the background child", || fs::read_to_string(&bg).is_ok_and(|s| s.ends_with('\n')));
        let bg_pid: u32 = fs::read_to_string(&bg).unwrap().trim().parse().unwrap();
        assert_eq!(state(&store, &r), JobState::Running);
        assert!(child.signal(SIGTERM));
        wait_for("the exit file", || store.exit("j-3").is_some());
        // The wrapper ended, unreaped: its PID is still its own, and what is left of the group gets SIGKILL.
        assert_eq!(identity(&r), Identity::Same);
        let _ = child.signal(SIGKILL);
        child.wait().unwrap();
        wait_for("the background child to go", || !crate::sys::process_exists(bg_pid));
        assert!(!crate::sys::group_exists(r.pgid));
        // sh reports a command killed by SIGTERM as 128 + 15.
        assert_eq!(store.exit("j-3").map(|(t, _)| t.trim().to_string()).as_deref(), Some("143"));
        r.stop_requested = true;
        assert_eq!(state(&store, &r), JobState::Stopped);
    }

    /// When an intermediary (such as `gh`) exits immediately on SIGTERM while the CLI it spawned is still cleaning up
    /// a separate-group child inside the wrapper's process group, the wrapper waits for that cleanup before writing
    /// `.exit` (so `jobs_worker` does not send SIGKILL early).
    #[test]
    fn stop_waits_for_intermediary_child_cleanup_before_exit() {
        let tmp = TempDir::new("stop-intermediary");
        let store = Store::open(tmp.0.clone()).unwrap();
        let ready = tmp.0.join("ready");
        let cleaned = tmp.0.join("cleaned");
        let cli = format!(
            "trap 'sleep 0.5; echo done >\"{}\"; exit 143' TERM; echo ok >\"{}\"; sleep 30 & wait",
            cleaned.display(),
            ready.display()
        );
        let intermediary = format!("trap 'exit 143' TERM; /bin/sh -c '{}' & wait", cli.replace('\'', "'\\''"));
        let mut r = record("j-inter", &["/bin/sh", "-c", &intermediary]);
        let child = launch(&store, &mut r, 0).unwrap();
        wait_for("cli ready", || fs::read_to_string(&ready).is_ok_and(|s| s.ends_with('\n')));
        assert!(child.signal(SIGTERM));
        wait_for("the exit file", || store.exit("j-inter").is_some());
        assert!(cleaned.exists(), "wrapper wrote .exit before the intermediary's child finished cleanup");
        let _ = child.signal(SIGKILL);
        child.wait().unwrap();
        assert_eq!(store.exit("j-inter").map(|(t, _)| t.trim().to_string()).as_deref(), Some("143"));
    }

    /// When `ps` fails during the wrapper's post-SIGTERM scan, the wrapper must not mistake the failed scan for an
    /// empty group: it conservatively waits its bounded grace so an intermediary's CLI child can still finish
    /// escalating to SIGKILL against a separately grouped, TERM-ignoring reviewer before `.exit` is published.
    #[test]
    fn stop_waits_for_intermediary_cleanup_when_ps_fails() {
        let tmp = TempDir::new("stop-intermediary-nops");
        let bin = tmp.0.join("bin");
        fs::create_dir_all(&bin).unwrap();
        let fake_ps = bin.join("ps");
        fs::write(&fake_ps, "#!/bin/sh\nexit 1\n").unwrap();
        fs::set_permissions(&fake_ps, fs::Permissions::from_mode(0o755)).unwrap();
        let exit_file = tmp.0.join("j.exit");
        let rev_pid_file = tmp.0.join("rev.pid");
        // CLI child puts a TERM-ignoring reviewer in its own process group (`set -m`), then on SIGTERM waits 1 s
        // before SIGKILLing that reviewer's group and exiting (simulating `gh-pr-review`'s escalation).
        let cli = format!(
            "bash -c 'set -m; bash -c \"trap \\\"\\\" TERM; sleep 15\" & r=$!; set +m; echo $r >\"{}\"; \
             trap \"sleep 1; kill -KILL -- -$r 2>/dev/null || true; wait $r 2>/dev/null || true; exit 143\" TERM; wait $r'",
            rev_pid_file.display()
        );
        let intermediary = format!("trap 'exit 143' TERM; {cli} & wait");
        let path_env = format!("{}:{}", bin.display(), std::env::var("PATH").unwrap_or_default());
        let mut cmd = Command::new("/bin/sh");
        cmd.arg("-c")
            .arg(WRAPPER)
            .arg("gh-pr-review-job")
            .arg(&exit_file)
            .args(["/bin/sh", "-c", &intermediary])
            .env("PATH", path_env)
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        unsafe {
            cmd.pre_exec(crate::sys::new_session);
        }
        let mut child = cmd.spawn().unwrap();
        let mut gate = child.stdin.take().unwrap();
        gate.write_all(b"go\n").unwrap();
        drop(gate);
        wait_for("reviewer pid", || fs::read_to_string(&rev_pid_file).is_ok_and(|s| s.ends_with('\n')));
        let rev_pid: u32 = fs::read_to_string(&rev_pid_file).unwrap().trim().parse().unwrap();
        let pgid = child.id();
        assert!(crate::sys::signal_group(pgid, SIGTERM));
        wait_for("the exit file", || exit_file.exists());
        // Simulate jobs_worker sending SIGKILL as soon as `.exit` appears.
        let _ = crate::sys::signal_group(pgid, SIGKILL);
        let _ = child.wait();
        let alive = crate::sys::process_exists(rev_pid);
        if alive {
            let _ = crate::sys::signal_group(rev_pid, SIGKILL);
        }
        assert!(!alive, "wrapper wrote .exit before CLI finished killing separately grouped reviewer {rev_pid}");
        assert_eq!(fs::read_to_string(&exit_file).unwrap().trim(), "143");
    }

    /// A record whose PID another process has now (a process-group leader, as a wrapper is) is not its job's: its
    /// start time is not the wrapper's. The same process, named with its own start time, is.
    #[test]
    fn a_reused_pid_is_not_the_jobs() {
        let mut other = Command::new("sleep").arg("30").process_group(0).spawn().unwrap();
        let pid = other.id();
        let mut r = record("j-5", &["true"]);
        (r.pid, r.pgid) = (pid, pid);
        r.proc_start = Some("Thu Jan  1 00:00:00 1970".into());
        assert_eq!(identity(&r), Identity::Reused);
        // A record without a start time can't be verified.
        r.proc_start = None;
        assert_eq!(identity(&r), Identity::Unknown);
        r.proc_start = Some(identify(pid).unwrap().unwrap().start);
        assert_eq!(identity(&r), Identity::Same);
        other.kill().unwrap();
        other.wait().unwrap();
        assert_eq!(identity(&r), Identity::Gone);
        assert_eq!(identify(pid).unwrap(), None);
    }

    /// The wrapper runs nothing before its gate opens: closed unopened (the record could not be saved), it exits
    /// without running the command and removes its log, as no record names it. Opened, the command runs.
    #[test]
    fn the_wrapper_waits_for_its_gate() {
        let tmp = TempDir::new("gate");
        let store = Store::open(tmp.0.clone()).unwrap();
        let marker = tmp.0.join("ran");
        let r = record("j-6", &["touch", marker.to_str().unwrap()]);
        let gated = spawn_gated(&store, &r).unwrap();
        std::thread::sleep(Duration::from_millis(200));
        assert!(!marker.exists(), "it ran before the gate opened");
        gated.abort();
        assert!(!marker.exists());
        assert!(!store.file("j-6", "log").exists() && !store.file("j-6", "exit").exists());
        let child = spawn_gated(&store, &r).unwrap().open();
        child.wait().unwrap();
        assert!(marker.exists());
        assert_eq!(store.exit("j-6").unwrap().0.trim(), "0");
    }

    /// A record that can't be saved (its name taken by a folder): the launch fails, the command never runs, the
    /// wrapper is reaped and the log goes.
    #[test]
    fn a_job_whose_record_cant_be_saved_runs_nothing() {
        let tmp = TempDir::new("unsaved");
        let store = Store::open(tmp.0.clone()).unwrap();
        fs::create_dir_all(store.file("j-9", "json").join("x")).unwrap();
        let marker = tmp.0.join("ran");
        let mut r = record("j-9", &["touch", marker.to_str().unwrap()]);
        assert!(launch(&store, &mut r, 0).is_err());
        std::thread::sleep(Duration::from_millis(300));
        assert!(!marker.exists(), "the command ran without its record");
        assert!(!store.file("j-9", "log").exists());
    }

    /// Run by `a_dashboard_that_dies_before_the_gate_runs_nothing` in a process of its own (the variable names its
    /// folder): it starts a job's wrapper, writes the wrapper's PID, and exits without opening the gate. Without the
    /// variable, it does nothing.
    #[test]
    fn gate_helper() {
        let Some(dir) = std::env::var_os("GH_PR_REVIEW_DASH_GATE_HELPER") else { return };
        let dir = PathBuf::from(dir);
        let store = Store::open(dir.join("jobs")).unwrap();
        let marker = dir.join("ran");
        let r = record("j-7", &["touch", marker.to_str().unwrap()]);
        let gated = spawn_gated(&store, &r).unwrap();
        fs::write(dir.join("pid"), gated.pid().to_string()).unwrap();
        // The dashboard dies here: before the record is saved and the gate opened.
        std::process::exit(0);
    }

    /// A dashboard that dies between starting a job's wrapper and saving its record: the wrapper sees the gate close
    /// and exits without running the command; no log is left without a record.
    #[test]
    fn a_dashboard_that_dies_before_the_gate_runs_nothing() {
        let tmp = TempDir::new("gate-dies");
        fs::create_dir_all(&tmp.0).unwrap();
        let out = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "launcher::tests::gate_helper", "--test-threads=1"])
            .env("GH_PR_REVIEW_DASH_GATE_HELPER", &tmp.0)
            .output()
            .unwrap();
        assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
        let pid: u32 = fs::read_to_string(tmp.0.join("pid")).unwrap().trim().parse().unwrap();
        wait_for("the wrapper to exit", || !crate::sys::process_exists(pid));
        assert!(!tmp.0.join("ran").exists(), "the command ran without its record");
        let store = Store::open(tmp.0.join("jobs")).unwrap();
        assert!(!store.file("j-7", "log").exists() && !store.file("j-7", "exit").exists());
    }

    /// The record goes last: a job whose log can't be deleted keeps its record, and the error says why.
    #[test]
    fn remove_deletes_the_record_last() {
        let tmp = TempDir::new("remove");
        let store = Store::open(tmp.0.clone()).unwrap();
        store.save(&record("j-8", &["true"])).unwrap();
        fs::write(store.file("j-8", "exit"), "0\n").unwrap();
        // A log that remove_file can't delete: a folder with a file in it.
        fs::create_dir(store.file("j-8", "log")).unwrap();
        fs::write(store.file("j-8", "log").join("x"), "").unwrap();
        assert!(store.remove("j-8").is_err());
        assert_eq!(store.records().len(), 1, "the record went before the log");
        fs::remove_dir_all(store.file("j-8", "log")).unwrap();
        store.remove("j-8").unwrap();
        assert!(store.records().is_empty() && !store.file("j-8", "exit").exists());
    }

    /// The folder's lock is one at a time, across open files (and so across dashboards).
    #[test]
    fn the_folder_lock_is_one_at_a_time() {
        let tmp = TempDir::new("lock");
        let a = Store::open(tmp.0.clone()).unwrap();
        let b = Store::open(tmp.0.clone()).unwrap();
        let held = a.lock().unwrap();
        let (tx, rx) = std::sync::mpsc::channel();
        let t = std::thread::spawn(move || {
            let _lock = b.lock().unwrap();
            tx.send(()).unwrap();
        });
        assert!(rx.recv_timeout(Duration::from_millis(300)).is_err(), "both held the lock");
        drop(held);
        rx.recv_timeout(Duration::from_secs(5)).expect("the lock was not released");
        t.join().unwrap();
    }

    /// A wrapper killed outright leaves no exit file: once its process is gone, the job is lost.
    #[test]
    fn a_job_without_an_exit_file_whose_process_is_gone_is_lost() {
        let tmp = TempDir::new("lost");
        let store = Store::open(tmp.0.clone()).unwrap();
        let mut r = record("j-4", &["sleep", "30"]);
        let child = launch(&store, &mut r, 0).unwrap();
        child.signal(SIGKILL);
        child.wait().unwrap();
        assert!(store.exit("j-4").is_none());
        assert_eq!(state(&store, &r), JobState::Lost);
    }

    /// An external CLI run is not usually its own process group leader (`pgid != pid`), and `identity` still verifies
    /// it by `(pid, pgid, proc_start)` while it lives and reports `Gone` once it exits.
    #[test]
    fn external_process_identity_verifies_without_setsid() {
        let mut child = Command::new("sleep").arg("30").spawn().unwrap();
        let pid = child.id();
        let proc_id = identify(pid).unwrap().expect("running child");
        let mut r = record("ext-1", &["gh", "pr-review"]);
        r.external = true;
        r.pid = pid;
        r.pgid = proc_id.pgid;
        r.proc_start = Some(proc_id.start);
        assert_eq!(identity(&r), Identity::Same);
        // Same PID/PGID with a different start time reads as PID reuse.
        let mut reused = r.clone();
        reused.proc_start = Some("Mon Jan 1 00:00:00 2000".into());
        assert_eq!(identity(&reused), Identity::Reused);
        let _ = child.kill();
        let _ = child.wait();
        assert_eq!(identity(&r), Identity::Gone);
    }
}
