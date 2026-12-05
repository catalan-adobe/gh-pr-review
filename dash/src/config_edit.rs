//! The config file edited in place: what the ignore list (`ignore.rs`) and the default model (`config::save_model`)
//! share.
//!
//! The file is the CLI's too, and may be the user's handwriting: an edit changes one value, the rest of the text stays
//! as it is, byte for byte. A file that is not one JSON object is refused and left as it is. The new text goes to a
//! temporary file next to the file (the one a symlink points at), with the file's mode, then is renamed over it; a
//! file made new is 0600. A symlink whose target can't be resolved (a volume not mounted) is refused, and stays. Each
//! edit (read, check, change, rename) holds an flock(2) on `.<name>.lock` next to that file (made 0600, and left there:
//! removing it would let two writers lock two files): two dashboards never lose each other's edit. flock, not a lock
//! file made with O_EXCL: the kernel drops it with its process, so no lock is ever stale.

use std::io::Write;
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};

/// The file `path` names: its real path, symlinks resolved, when it is there; `path` when it is not (no entry at all:
/// the file is made there). A symlink whose target can't be resolved is refused: writing there would replace the link.
pub fn target(path: &Path) -> Result<PathBuf, String> {
    match std::fs::symlink_metadata(path) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(path.to_path_buf()),
        Err(e) => Err(format!("{}: {e}", path.display())),
        Ok(m) => std::fs::canonicalize(path).map_err(|e| {
            if m.file_type().is_symlink() {
                format!("{} is a symlink whose target can't be resolved ({e}): it was left as it is", path.display())
            } else {
                format!("{}: {e}", path.display())
            }
        }),
    }
}

/// The edit's lock: an exclusive flock(2) on `.<name>.lock` next to `target` (the file a symlink points at), made 0600
/// when missing, with the folder. Held until the returned file is dropped. Waits for another edit, 10 s at most.
pub fn lock(path: &Path, target: &Path) -> Result<std::fs::File, String> {
    let fail = |e: std::io::Error| format!("could not lock {}: {e}", path.display());
    let dir = target.parent().ok_or_else(|| format!("no folder for {}", path.display()))?;
    std::fs::DirBuilder::new().recursive(true).mode(0o700).create(dir).map_err(fail)?;
    let name = target.file_name().map_or("config.json".into(), |n| n.to_string_lossy().into_owned());
    let file = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .open(dir.join(format!(".{name}.lock")))
        .map_err(fail)?;
    let until = std::time::Instant::now() + std::time::Duration::from_secs(10);
    while !crate::sys::try_lock_exclusive(&file).map_err(fail)? {
        if std::time::Instant::now() >= until {
            return Err(format!("{} is being edited by another process: try again", path.display()));
        }
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
    Ok(file)
}

/// A JSON object, as serde_json reads it.
pub type Object = serde_json::Map<String, serde_json::Value>;

/// The file's text and its object; `None` when there is no file. A file that is not one JSON object is an error.
pub fn read(path: &Path, target: &Path) -> Result<Option<(String, Object)>, String> {
    let text = match std::fs::read_to_string(target) {
        Ok(t) => t,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(format!("{}: {e}", path.display())),
    };
    let root: serde_json::Value = serde_json::from_str(&text)
        .map_err(|e| format!("{} is not valid JSON ({e}): it was left as it is", path.display()))?;
    match root {
        serde_json::Value::Object(obj) => Ok(Some((text, obj))),
        _ => Err(format!("{} is not one JSON object: it was left as it is", path.display())),
    }
}

/// Writes `text` to the file `target` (`path`'s, through a symlink: `target`), as a whole: a temporary file next to it,
/// with its mode (0600 for a new file), renamed over it.
pub fn write(path: &Path, target: &Path, text: &str) -> Result<(), String> {
    #[cfg(test)]
    WRITES.with(|w| w.set(w.get() + 1));
    let fail = |e: std::io::Error| format!("could not write {}: {e}", path.display());
    let mode = std::fs::metadata(target).map_or(0o600, |m| m.permissions().mode() & 0o7777);
    let dir = target.parent().ok_or_else(|| format!("no folder for {}", path.display()))?;
    std::fs::DirBuilder::new().recursive(true).mode(0o700).create(dir).map_err(fail)?;
    let name = target.file_name().map_or("config.json".into(), |n| n.to_string_lossy());
    let tmp = dir.join(format!(".{name}.tmp.{}", std::process::id()));
    let result = (|| {
        let mut f = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&tmp)?;
        f.set_permissions(std::fs::Permissions::from_mode(mode))?;
        f.write_all(text.as_bytes())?;
        f.sync_all()?;
        std::fs::rename(&tmp, target)
    })();
    if result.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    result.map_err(fail)
}

#[cfg(test)]
thread_local! {
    /// The writes this thread made (tests: an edit is one write).
    static WRITES: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

/// The writes this thread made so far (tests).
#[cfg(test)]
pub fn writes() -> usize {
    WRITES.with(std::cell::Cell::get)
}

/// A JSON string, as the file gets it: `"github.com/acme/widgets#813"`.
pub fn string(s: &str) -> String {
    serde_json::Value::from(s).to_string()
}

/// The end of the JSON value that starts at `i` in `b` (valid JSON).
fn value_end(b: &[u8], mut i: usize) -> usize {
    match b[i] {
        b'"' => string_end(b, i),
        b'{' | b'[' => {
            let mut depth = 0;
            while i < b.len() {
                match b[i] {
                    b'"' => {
                        i = string_end(b, i);
                        continue;
                    }
                    b'{' | b'[' => depth += 1,
                    b'}' | b']' => {
                        depth -= 1;
                        if depth == 0 {
                            return i + 1;
                        }
                    }
                    _ => {}
                }
                i += 1;
            }
            i
        }
        _ => {
            while i < b.len() && !matches!(b[i], b',' | b'}' | b']' | b' ' | b'\t' | b'\n' | b'\r') {
                i += 1;
            }
            i
        }
    }
}

/// The end of the string whose opening quote is at `i`.
fn string_end(b: &[u8], mut i: usize) -> usize {
    i += 1;
    while i < b.len() {
        match b[i] {
            b'\\' => i += 2,
            b'"' => return i + 1,
            _ => i += 1,
        }
    }
    i
}

fn skip_ws(b: &[u8], mut i: usize) -> usize {
    while i < b.len() && matches!(b[i], b' ' | b'\t' | b'\n' | b'\r') {
        i += 1;
    }
    i
}

/// One member of an object, as byte offsets in the text: where its key starts, where its value starts and ends.
#[derive(Debug, Clone, PartialEq)]
struct Member {
    key: String,
    key_start: usize,
    start: usize,
    end: usize,
}

/// The object whose `{` is at `open` in `text` (valid JSON): its members in order, and where the whitespace after the
/// last one (or after `{`, when it has none) ends: its `}`.
fn members(text: &str, open: usize) -> Result<(Vec<Member>, usize), String> {
    let b = text.as_bytes();
    if b.get(open) != Some(&b'{') {
        return Err("not a JSON object".into());
    }
    let mut i = skip_ws(b, open + 1);
    let mut out = Vec::new();
    while b.get(i) == Some(&b'"') {
        let key_end = string_end(b, i);
        let key: String = serde_json::from_str(&text[i..key_end]).map_err(|e| e.to_string())?;
        let colon = skip_ws(b, key_end);
        let start = skip_ws(b, colon + 1);
        let end = value_end(b, start);
        out.push(Member { key, key_start: i, start, end });
        i = skip_ws(b, end);
        if b.get(i) == Some(&b',') {
            i = skip_ws(b, i + 1);
        }
    }
    Ok((out, i))
}

/// Where the top-level object of `text` (one valid JSON object) opens.
pub fn root(text: &str) -> usize {
    skip_ws(text.as_bytes(), 0)
}

/// The value of the member `key` of the object at `open`, as its byte range: the last one, as a JSON reader takes it.
pub fn member(text: &str, open: usize, key: &str) -> Result<Option<(usize, usize)>, String> {
    let (list, _) = members(text, open)?;
    Ok(list.iter().rev().find(|m| m.key == key).map(|m| (m.start, m.end)))
}

/// `text` with the member `key` of the object at `open` set to `value` (JSON text): its value replaced (the last one,
/// as a JSON reader takes it), or the member added after the last one, indented as the first one is.
pub fn set_member(text: &str, open: usize, key: &str, value: &str) -> Result<String, String> {
    let (list, close) = members(text, open)?;
    let name = string(key);
    Ok(match (list.iter().rev().find(|m| m.key == key), list.last()) {
        (Some(m), _) => format!("{}{value}{}", &text[..m.start], &text[m.end..]),
        (None, Some(last)) => {
            // The whitespace before the first key: a newline and an indent in a file laid out one member per line.
            let sep = &text[open + 1..list[0].key_start];
            let sep = if sep.is_empty() { " " } else { sep };
            format!("{},{sep}{name}: {value}{}", &text[..last.end], &text[last.end..])
        }
        (None, None) => {
            // An empty object: its whitespace stays; laid out on lines, the member gets a line of its own.
            let lead = if text[open + 1..close].contains('\n') { "\n  " } else { "" };
            format!("{}{lead}{name}: {value}{}", &text[..open + 1], &text[open + 1..])
        }
    })
}

/// The indent of the line the member `key` of the object at `open` starts on (the last one, as a JSON reader takes it),
/// or of its first member when it has no `key`: what a value laid out on lines indents its closing bracket by. `None`
/// when that member shares its line with something before it (an object on one line); `Some("  ")` for an empty object
/// laid out on lines.
pub fn member_indent(text: &str, open: usize, key: &str) -> Result<Option<String>, String> {
    let (list, close) = members(text, open)?;
    let Some(m) = list.iter().rev().find(|m| m.key == key).or(list.first()) else {
        return Ok(text[open + 1..close].contains('\n').then(|| "  ".to_string()));
    };
    let line = text[..m.key_start].rfind('\n').map_or(0, |i| i + 1);
    let lead = &text[line..m.key_start];
    Ok((line > 0 && lead.chars().all(|c| c == ' ' || c == '\t')).then(|| lead.to_string()))
}

/// `text` without the members `key` of the object at `open` (each one, so that no earlier one shows through), with the
/// separator that went with each: the object stays, empty when that was its only member.
pub fn remove_member(text: &str, open: usize, key: &str) -> Result<String, String> {
    let mut text = text.to_string();
    loop {
        let (list, _) = members(&text, open)?;
        let Some(i) = list.iter().position(|m| m.key == key) else { return Ok(text) };
        let (from, to) = match (i.checked_sub(1), list.get(i + 1)) {
            // A member before the next one: it goes, up to the next key.
            (_, Some(next)) => (list[i].key_start, next.key_start),
            // The last one: it goes, from the end of the one before (its comma with it).
            (Some(prev), None) => (list[prev].end, list[i].end),
            // The only one: the object keeps the whitespace before its `}`.
            (None, None) => (open + 1, list[i].end),
        };
        text.replace_range(from..to, "");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sets_a_member_of_a_nested_object() {
        let text = "{\n  \"roots\": [],\n  \"dash\": {\n    \"max_jobs\": 2\n  }\n}\n";
        let (start, _) = member(text, root(text), "dash").unwrap().unwrap();
        assert_eq!(
            set_member(text, start, "model", "\"a/b\"").unwrap(),
            "{\n  \"roots\": [],\n  \"dash\": {\n    \"max_jobs\": 2,\n    \"model\": \"a/b\"\n  }\n}\n"
        );
        let text = "{\"dash\": {\"model\": \"x/y\", \"model\": \"z/w\"}}";
        let (start, _) = member(text, root(text), "dash").unwrap().unwrap();
        let (s, e) = member(text, start, "model").unwrap().unwrap();
        assert_eq!(&text[s..e], "\"z/w\"", "the last one, as a reader takes it");
        assert_eq!(
            set_member(text, start, "model", "\"a/b\"").unwrap(),
            "{\"dash\": {\"model\": \"x/y\", \"model\": \"a/b\"}}"
        );
    }

    #[test]
    fn a_members_indent() {
        let at = |text: &str, key: &str| member_indent(text, root(text), key).unwrap();
        let lines = "{\n    \"roots\": [],\n\t\"lanes\": []\n}\n";
        assert_eq!(at(lines, "lanes").as_deref(), Some("\t"), "the member's own line");
        assert_eq!(at(lines, "hold").as_deref(), Some("    "), "without it, the first member's");
        assert_eq!(at("{\"roots\": [], \"lanes\": []}", "lanes"), None, "on one line");
        assert_eq!(at("{\n  \"roots\": [], \"lanes\": []\n}", "lanes"), None, "after another member on its line");
        assert_eq!(at("{\n}\n", "hold").as_deref(), Some("  "), "an empty object on lines");
        assert_eq!(at("{}", "hold"), None);
    }

    #[test]
    fn removes_a_member_and_its_separator() {
        let at = |text: &str| member(text, root(text), "dash").unwrap().unwrap().0;
        for (before, after) in [
            ("{\"dash\": {\"a\": 1, \"model\": \"x/y\", \"b\": 2}}", "{\"dash\": {\"a\": 1, \"b\": 2}}"),
            ("{\"dash\": {\"a\": 1, \"model\": \"x/y\"}}", "{\"dash\": {\"a\": 1}}"),
            ("{\"dash\": {\"model\": \"x/y\", \"b\": 2}}", "{\"dash\": {\"b\": 2}}"),
            ("{\"dash\": {\"model\": \"x/y\"}}", "{\"dash\": {}}"),
            ("{\"dash\": {\"model\": \"a/b\", \"x\": [1], \"model\": \"c/d\"}}", "{\"dash\": {\"x\": [1]}}"),
            ("{\"dash\": {\"a\": 1}}", "{\"dash\": {\"a\": 1}}"),
            // On lines: the line goes; the object's closing line stays where it was.
            (
                "{\n  \"dash\": {\n    \"a\": 1,\n    \"model\": \"x/y\"\n  }\n}\n",
                "{\n  \"dash\": {\n    \"a\": 1\n  }\n}\n",
            ),
            ("{\n  \"dash\": {\n    \"model\": \"x/y\"\n  }\n}\n", "{\n  \"dash\": {\n  }\n}\n"),
        ] {
            let out = remove_member(before, at(before), "model").unwrap();
            assert_eq!(out, after, "{before}");
            serde_json::from_str::<serde_json::Value>(&out).unwrap();
        }
    }
}
