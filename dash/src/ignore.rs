//! The config's `ignore` list (`status` hides the PRs it names), edited in place: `x` adds a PR's key, `:unmute`
//! removes an entry.
//!
//! The file is the CLI's too, and may be the user's handwriting: only the `ignore` value changes, the rest of the text
//! stays as it is, byte for byte (the list itself is written on one line). A file that is not one JSON object, or whose
//! `ignore` is not a list of strings, is refused and left as it is. The new text goes to a temporary file next to the
//! file (the one a symlink points at), with the file's mode, then is renamed over it; a file made new is 0600.

use std::io::Write;
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Edit {
    Added,
    /// The entry was there already (compared in lowercase, as the CLI compares them): nothing written.
    AlreadyThere,
    Removed,
    NotThere,
}

/// The `ignore` entries; none when the file or the key is missing.
pub fn entries(path: &Path) -> Result<Vec<String>, String> {
    Ok(read(path)?.map(|(_, list)| list).unwrap_or_default())
}

/// Adds `entry` to the list (made when missing, with the file).
pub fn add(path: &Path, entry: &str) -> Result<Edit, String> {
    let text = match read(path)? {
        None => format!("{{\n  \"ignore\": {}\n}}\n", array(&[entry.to_string()])),
        Some((_, list)) if list.iter().any(|e| e.eq_ignore_ascii_case(entry)) => return Ok(Edit::AlreadyThere),
        Some((text, mut list)) => {
            list.push(entry.to_string());
            splice(&text, &list)?
        }
    };
    write(path, &text)?;
    Ok(Edit::Added)
}

/// Removes `entry` from the list (each one equal to it in lowercase).
pub fn remove(path: &Path, entry: &str) -> Result<Edit, String> {
    let Some((text, list)) = read(path)? else { return Ok(Edit::NotThere) };
    let kept: Vec<String> = list.iter().filter(|e| !e.eq_ignore_ascii_case(entry)).cloned().collect();
    if kept.len() == list.len() {
        return Ok(Edit::NotThere);
    }
    write(path, &splice(&text, &kept)?)?;
    Ok(Edit::Removed)
}

/// The file's text and its list; `None` when there is no file.
fn read(path: &Path) -> Result<Option<(String, Vec<String>)>, String> {
    let text = match std::fs::read_to_string(path) {
        Ok(t) => t,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(format!("{}: {e}", path.display())),
    };
    let root: serde_json::Value = serde_json::from_str(&text)
        .map_err(|e| format!("{} is not valid JSON ({e}): it was left as it is", path.display()))?;
    let Some(obj) = root.as_object() else {
        return Err(format!("{} is not one JSON object: it was left as it is", path.display()));
    };
    let list = match obj.get("ignore") {
        None | Some(serde_json::Value::Null) => Vec::new(),
        Some(serde_json::Value::Array(items)) if items.iter().all(serde_json::Value::is_string) => {
            items.iter().filter_map(|v| v.as_str().map(String::from)).collect()
        }
        Some(_) => {
            return Err(format!("the ignore of {} is not a list of strings: it was left as it is", path.display()));
        }
    };
    Ok(Some((text, list)))
}

/// `["a", "b"]`.
fn array(list: &[String]) -> String {
    let items: Vec<String> = list.iter().map(|e| serde_json::Value::from(e.as_str()).to_string()).collect();
    format!("[{}]", items.join(", "))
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

/// `text` (one valid JSON object) with its top-level `ignore` value replaced by `list` (the last one, as a JSON reader
/// takes it), or the key added after the last member, indented as the first one is.
fn splice(text: &str, list: &[String]) -> Result<String, String> {
    let b = text.as_bytes();
    let open = skip_ws(b, 0);
    if b.get(open) != Some(&b'{') {
        return Err("not a JSON object".into());
    }
    let mut i = skip_ws(b, open + 1);
    let first_key = i;
    let mut ignore = None;
    let mut last_end = None;
    while b.get(i) == Some(&b'"') {
        let key_end = string_end(b, i);
        let key: String = serde_json::from_str(&text[i..key_end]).map_err(|e| e.to_string())?;
        let colon = skip_ws(b, key_end);
        let start = skip_ws(b, colon + 1);
        let end = value_end(b, start);
        if key == "ignore" {
            ignore = Some((start, end));
        }
        last_end = Some(end);
        i = skip_ws(b, end);
        if b.get(i) == Some(&b',') {
            i = skip_ws(b, i + 1);
        }
    }
    let value = array(list);
    Ok(match (ignore, last_end) {
        (Some((start, end)), _) => format!("{}{value}{}", &text[..start], &text[end..]),
        (None, Some(end)) => {
            // The whitespace before the first key: a newline and an indent in a file laid out one member per line.
            let sep = &text[open + 1..first_key];
            let sep = if sep.is_empty() { " " } else { sep };
            format!("{},{sep}\"ignore\": {value}{}", &text[..end], &text[end..])
        }
        (None, None) => format!("{}\"ignore\": {value}{}", &text[..open + 1], &text[i..]),
    })
}

/// Writes `text` to the file `path` names (through a symlink), as a whole: a temporary file next to it, with its mode
/// (0600 for a new file), renamed over it.
fn write(path: &Path, text: &str) -> Result<(), String> {
    let fail = |e: std::io::Error| format!("could not write {}: {e}", path.display());
    let target: PathBuf = match std::fs::canonicalize(path) {
        Ok(p) => p,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => path.to_path_buf(),
        Err(e) => return Err(fail(e)),
    };
    let mode = std::fs::metadata(&target).map_or(0o600, |m| m.permissions().mode() & 0o7777);
    let dir = target.parent().ok_or_else(|| format!("no folder for {}", path.display()))?;
    std::fs::DirBuilder::new().recursive(true).mode(0o700).create(dir).map_err(fail)?;
    let tmp = dir.join(format!(".config.json.tmp.{}", std::process::id()));
    let result = (|| {
        let mut f = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&tmp)?;
        f.set_permissions(std::fs::Permissions::from_mode(mode))?;
        f.write_all(text.as_bytes())?;
        f.sync_all()?;
        std::fs::rename(&tmp, &target)
    })();
    if result.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    result.map_err(fail)
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Dir(PathBuf);

    impl Dir {
        fn new(name: &str) -> Dir {
            let d = std::env::temp_dir().join(format!("gh-pr-review-dash-ignore-{name}-{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&d);
            std::fs::create_dir_all(&d).unwrap();
            Dir(d)
        }
    }

    impl Drop for Dir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn mode(p: &Path) -> u32 {
        std::fs::metadata(p).unwrap().permissions().mode() & 0o777
    }

    const KEY: &str = "github.com/acme/widgets#813";

    #[test]
    fn adds_to_the_list_and_keeps_the_rest_of_the_file() {
        let d = Dir::new("add");
        let path = d.0.join("config.json");
        let before = "{\n    \"roots\": [\"~/repos\"],   // not JSON\n}";
        std::fs::write(&path, before).unwrap();
        assert!(add(&path, KEY).unwrap_err().contains("is not valid JSON"));
        assert_eq!(std::fs::read_to_string(&path).unwrap(), before, "an invalid file is never written");

        let before = "{\n    \"roots\": [\"~/repos\"],\n    \"ignore\": [\"owner/repo\",\n  \"x/*\"],\n    \"dash\": {\"ignore\": 1, \"max_jobs\": 2}\n}\n";
        std::fs::write(&path, before).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();
        assert_eq!(add(&path, KEY).unwrap(), Edit::Added);
        let after = std::fs::read_to_string(&path).unwrap();
        assert_eq!(
            after,
            "{\n    \"roots\": [\"~/repos\"],\n    \"ignore\": [\"owner/repo\", \"x/*\", \"github.com/acme/widgets#813\"],\n    \"dash\": {\"ignore\": 1, \"max_jobs\": 2}\n}\n"
        );
        assert_eq!(mode(&path), 0o644, "the file keeps its mode");
        assert_eq!(add(&path, "GitHub.com/Acme/Widgets#813").unwrap(), Edit::AlreadyThere);
        assert_eq!(std::fs::read_to_string(&path).unwrap(), after);
        assert_eq!(entries(&path).unwrap(), ["owner/repo", "x/*", KEY]);
        assert_eq!(std::fs::read_dir(&d.0).unwrap().count(), 1, "no temporary file left");
    }

    #[test]
    fn adds_the_key_or_the_file_when_missing() {
        let d = Dir::new("new");
        let path = d.0.join("gh-pr-review").join("config.json");
        assert_eq!(entries(&path).unwrap(), Vec::<String>::new());
        assert_eq!(add(&path, KEY).unwrap(), Edit::Added);
        assert_eq!(std::fs::read_to_string(&path).unwrap(), format!("{{\n  \"ignore\": [\"{KEY}\"]\n}}\n"));
        assert_eq!(mode(&path), 0o600);
        for (before, after) in [
            ("{\n  \"roots\": []\n}\n", "{\n  \"roots\": [],\n  \"ignore\": [\"k\"]\n}\n"),
            ("{\"roots\":[],\"x\":{\"ignore\":[]}}", "{\"roots\":[],\"x\":{\"ignore\":[]}, \"ignore\": [\"k\"]}"),
            ("{}", "{\"ignore\": [\"k\"]}"),
            (" { } ", " {\"ignore\": [\"k\"]} "),
            ("{\"ignore\": null}", "{\"ignore\": [\"k\"]}"),
        ] {
            std::fs::write(&path, before).unwrap();
            assert_eq!(add(&path, "k").unwrap(), Edit::Added, "{before}");
            assert_eq!(std::fs::read_to_string(&path).unwrap(), after);
        }
    }

    #[test]
    fn removes_entries_and_refuses_what_it_cannot_read() {
        let d = Dir::new("remove");
        let path = d.0.join("config.json");
        std::fs::write(&path, "{\"ignore\": [\"a/b\", \"H/O/R#1\", \"c/*\"], \"accounts\": []}").unwrap();
        assert_eq!(remove(&path, "h/o/r#1").unwrap(), Edit::Removed);
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "{\"ignore\": [\"a/b\", \"c/*\"], \"accounts\": []}");
        assert_eq!(remove(&path, "h/o/r#1").unwrap(), Edit::NotThere);
        assert_eq!(remove(&d.0.join("missing.json"), "x").unwrap(), Edit::NotThere);
        for bad in ["[1]", "{\"ignore\": \"a/b\"}", "{\"ignore\": [1]}", ""] {
            std::fs::write(&path, bad).unwrap();
            assert!(add(&path, "x").is_err(), "{bad}");
            assert!(remove(&path, "a/b").is_err(), "{bad}");
            assert!(entries(&path).is_err(), "{bad}");
            assert_eq!(std::fs::read_to_string(&path).unwrap(), bad);
        }
    }

    /// A config that is a symlink (a dotfiles folder): the file it points at changes, the link stays.
    #[test]
    fn writes_through_a_symlink() {
        let d = Dir::new("link");
        let real = d.0.join("dotfiles.json");
        std::fs::write(&real, "{}").unwrap();
        let link = d.0.join("config.json");
        std::os::unix::fs::symlink(&real, &link).unwrap();
        assert_eq!(add(&link, "k").unwrap(), Edit::Added);
        assert!(std::fs::symlink_metadata(&link).unwrap().file_type().is_symlink());
        assert_eq!(std::fs::read_to_string(&real).unwrap(), "{\"ignore\": [\"k\"]}");
    }
}
