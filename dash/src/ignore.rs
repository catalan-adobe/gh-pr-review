//! The config's `ignore` list (`status` hides the PRs it names), edited in place: `x` adds a PR's key, `:mute-stale`
//! adds the keys of the stale PRs picked, all in one edit, `:unmute` removes an entry.
//!
//! Only the `ignore` value changes, the rest of the text stays as it is, byte for byte (the list itself is written on
//! one line), as `config_edit.rs` edits the file: under its lock, through a symlink, renamed over it. A file that is not
//! one JSON object, or whose `ignore` is not a list of strings (`null` neither: only a missing key is an empty list),
//! is refused and left as it is.

use crate::config_edit::{self, lock, target, write};
use std::path::Path;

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
    let target = target(path)?;
    Ok(read(path, &target)?.map(|(_, list)| list).unwrap_or_default())
}

/// Adds `entry` to the list (made when missing, with the file).
pub fn add(path: &Path, entry: &str) -> Result<Edit, String> {
    let target = target(path)?;
    let _lock = lock(path, &target)?;
    let text = match read(path, &target)? {
        None => format!("{{\n  \"ignore\": {}\n}}\n", array(&[entry.to_string()])),
        Some((_, list)) if list.iter().any(|e| e.eq_ignore_ascii_case(entry)) => return Ok(Edit::AlreadyThere),
        Some((text, mut list)) => {
            list.push(entry.to_string());
            splice(&text, &list)?
        }
    };
    write(path, &target, &text)?;
    Ok(Edit::Added)
}

/// Adds each of `keys` that is not in the list yet (compared in lowercase, as the CLI compares them; a key twice in
/// `keys` once), in their order, in one edit: one read and one write under the lock, the list made when missing (with
/// the file). The number added: 0 writes nothing.
pub fn add_all(path: &Path, keys: &[String]) -> Result<usize, String> {
    let target = target(path)?;
    let _lock = lock(path, &target)?;
    let (text, mut list) = match read(path, &target)? {
        Some((text, list)) => (Some(text), list),
        None => (None, Vec::new()),
    };
    let before = list.len();
    for key in keys {
        if !list.iter().any(|e| e.eq_ignore_ascii_case(key)) {
            list.push(key.clone());
        }
    }
    let added = list.len() - before;
    if added == 0 {
        return Ok(0);
    }
    let text = match text {
        None => format!("{{\n  \"ignore\": {}\n}}\n", array(&list)),
        Some(text) => splice(&text, &list)?,
    };
    write(path, &target, &text)?;
    Ok(added)
}

/// Removes `entry` from the list (each one equal to it in lowercase).
pub fn remove(path: &Path, entry: &str) -> Result<Edit, String> {
    let target = target(path)?;
    let _lock = lock(path, &target)?;
    let Some((text, list)) = read(path, &target)? else { return Ok(Edit::NotThere) };
    let kept: Vec<String> = list.iter().filter(|e| !e.eq_ignore_ascii_case(entry)).cloned().collect();
    if kept.len() == list.len() {
        return Ok(Edit::NotThere);
    }
    write(path, &target, &splice(&text, &kept)?)?;
    Ok(Edit::Removed)
}

/// The file's text and its list; `None` when there is no file.
fn read(path: &Path, target: &Path) -> Result<Option<(String, Vec<String>)>, String> {
    let Some((text, obj)) = config_edit::read(path, target)? else { return Ok(None) };
    let list = match obj.get("ignore") {
        None => Vec::new(),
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
    let items: Vec<String> = list.iter().map(|e| config_edit::string(e)).collect();
    format!("[{}]", items.join(", "))
}

/// `text` (one valid JSON object) with its top-level `ignore` value replaced by `list` (the last one, as a JSON reader
/// takes it), or the key added after the last member, indented as the first one is.
fn splice(text: &str, list: &[String]) -> Result<String, String> {
    config_edit::set_member(text, config_edit::root(text), "ignore", &array(list))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;
    use std::path::PathBuf;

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
        let mut names: Vec<String> =
            std::fs::read_dir(&d.0).unwrap().map(|e| e.unwrap().file_name().to_string_lossy().into_owned()).collect();
        names.sort();
        assert_eq!(names, [".config.json.lock", "config.json"], "no temporary file left; the lock stays");
        assert_eq!(mode(&d.0.join(".config.json.lock")), 0o600);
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
            (" { } ", " {\"ignore\": [\"k\"] } "),
            // An empty object laid out on lines: its whitespace stays, the member on a line of its own.
            ("{\n}\n", "{\n  \"ignore\": [\"k\"]\n}\n"),
            ("{\n\n  }", "{\n  \"ignore\": [\"k\"]\n\n  }"),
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
        // An explicit null is no list either: only a missing key is an empty list.
        for bad in ["[1]", "{\"ignore\": \"a/b\"}", "{\"ignore\": [1]}", "", "{\"ignore\": null}"] {
            std::fs::write(&path, bad).unwrap();
            assert!(add(&path, "x").is_err(), "{bad}");
            assert!(remove(&path, "a/b").is_err(), "{bad}");
            assert!(entries(&path).is_err(), "{bad}");
            assert_eq!(std::fs::read_to_string(&path).unwrap(), bad);
        }
    }

    /// `:mute-stale`: the keys not there yet, added in one write under the lock; the rest of the file as it was.
    #[test]
    fn adds_many_in_one_write() {
        let d = Dir::new("add-all");
        let path = d.0.join("config.json");
        let keys = |k: &[&str]| k.iter().map(|k| k.to_string()).collect::<Vec<String>>();
        let before = "{\n    \"roots\": [\"~/repos\"],\n    \"ignore\": [\"owner/repo\",\n  \"H/O/R#1\"],\n    \"dash\": {\"ignore\": 1}\n}\n";
        std::fs::write(&path, before).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o640)).unwrap();
        let writes = config_edit::writes();
        let added = add_all(&path, &keys(&["h/o/r#2", "h/o/r#1", "h/o/r#3", "H/O/R#2"])).unwrap();
        assert_eq!(added, 2, "h/o/r#1 is there already (in other case), h/o/r#2 twice in the batch");
        assert_eq!(config_edit::writes() - writes, 1, "one write for the whole batch");
        assert_eq!(
            std::fs::read_to_string(&path).unwrap(),
            "{\n    \"roots\": [\"~/repos\"],\n    \"ignore\": [\"owner/repo\", \"H/O/R#1\", \"h/o/r#2\", \"h/o/r#3\"],\n    \"dash\": {\"ignore\": 1}\n}\n"
        );
        assert_eq!(mode(&path), 0o640, "the file keeps its mode");
        // All there already: nothing written.
        let writes = config_edit::writes();
        assert_eq!(add_all(&path, &keys(&["H/O/R#3", "owner/repo"])).unwrap(), 0);
        assert_eq!(add_all(&path, &[]).unwrap(), 0);
        assert_eq!(config_edit::writes(), writes, "no write when nothing is new");
        // No file: made, 0600, with the list.
        let new = d.0.join("sub").join("config.json");
        assert_eq!(add_all(&new, &keys(&["a/b#1", "a/b#2"])).unwrap(), 2);
        assert_eq!(std::fs::read_to_string(&new).unwrap(), "{\n  \"ignore\": [\"a/b#1\", \"a/b#2\"]\n}\n");
        assert_eq!(mode(&new), 0o600);
        // A file without the key: added after the last member.
        std::fs::write(&path, "{\"roots\": []}").unwrap();
        assert_eq!(add_all(&path, &keys(&["a/b#1", "a/b#2"])).unwrap(), 2);
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "{\"roots\": [], \"ignore\": [\"a/b#1\", \"a/b#2\"]}");
    }

    /// A malformed config is refused by the batch as by `x`: never written.
    #[test]
    fn add_all_refuses_what_it_cannot_read() {
        let d = Dir::new("add-all-bad");
        let path = d.0.join("config.json");
        for bad in ["[1]", "{\"ignore\": \"a/b\"}", "{\"ignore\": [1]}", "", "{\"ignore\": null}", "{ roots: [] }"] {
            std::fs::write(&path, bad).unwrap();
            let writes = config_edit::writes();
            assert!(add_all(&path, &["x/y#1".to_string()]).is_err(), "{bad}");
            assert_eq!(config_edit::writes(), writes, "{bad}");
            assert_eq!(std::fs::read_to_string(&path).unwrap(), bad);
        }
    }

    /// The batch waits for the lock another edit holds (another dashboard's `x`), then edits the file as it is then.
    #[test]
    fn add_all_holds_the_lock() {
        let d = Dir::new("add-all-lock");
        let path = d.0.join("config.json");
        std::fs::write(&path, "{\"ignore\": [\"a/b\"]}").unwrap();
        let held = lock(&path, &target(&path).unwrap()).unwrap();
        let p = path.clone();
        let batch = std::thread::spawn(move || add_all(&p, &["c/d#1".to_string(), "c/d#2".to_string()]));
        std::thread::sleep(std::time::Duration::from_millis(200));
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "{\"ignore\": [\"a/b\"]}", "written under another's lock");
        // The other edit, while it holds the lock.
        std::fs::write(&path, "{\"ignore\": [\"a/b\", \"e/f\"]}").unwrap();
        drop(held);
        assert_eq!(batch.join().unwrap().unwrap(), 2);
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "{\"ignore\": [\"a/b\", \"e/f\", \"c/d#1\", \"c/d#2\"]}");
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

    /// A config that is a symlink whose target is missing (a dotfiles volume not mounted): refused, and the link stays
    /// as it is; no file is made at either end.
    #[test]
    fn a_dangling_symlink_is_refused_and_left() {
        let d = Dir::new("dangling");
        let real = d.0.join("unmounted").join("config.json");
        let link = d.0.join("config.json");
        std::os::unix::fs::symlink(&real, &link).unwrap();
        let err = add(&link, "k").unwrap_err();
        assert!(err.contains("is a symlink whose target can't be resolved"), "{err}");
        assert!(remove(&link, "k").is_err());
        assert!(entries(&link).is_err());
        assert!(std::fs::symlink_metadata(&link).unwrap().file_type().is_symlink(), "the link was replaced");
        assert_eq!(std::fs::read_link(&link).unwrap(), real);
        assert!(!real.exists() && !d.0.join("unmounted").exists());
        assert_eq!(std::fs::read_dir(&d.0).unwrap().count(), 1, "nothing else made");
    }

    /// Two writers at once (two dashboards): each read–change–rename happens under the lock beside the file, so no
    /// edit is lost.
    #[test]
    fn two_writers_lose_no_edit() {
        let d = Dir::new("writers");
        let path = d.0.join("config.json");
        std::fs::write(&path, "{\"roots\": [\"~/repos\"]}\n").unwrap();
        let writers: Vec<_> = ["a", "b"]
            .into_iter()
            .map(|w| {
                let path = path.clone();
                std::thread::spawn(move || {
                    for i in 0..40 {
                        assert_eq!(add(&path, &format!("{w}/r#{i}")).unwrap(), Edit::Added);
                    }
                })
            })
            .collect();
        for w in writers {
            w.join().unwrap();
        }
        let list = entries(&path).unwrap();
        assert_eq!(list.len(), 80, "{list:?}");
        // And a remove against an add.
        let (p1, p2) = (path.clone(), path.clone());
        let r = std::thread::spawn(move || {
            (0..40).for_each(|i| assert_eq!(remove(&p1, &format!("a/r#{i}")).unwrap(), Edit::Removed))
        });
        let a = std::thread::spawn(move || {
            (0..40).for_each(|i| assert_eq!(add(&p2, &format!("c/r#{i}")).unwrap(), Edit::Added))
        });
        r.join().unwrap();
        a.join().unwrap();
        let list = entries(&path).unwrap();
        assert_eq!(list.len(), 80, "{list:?}");
        assert!(list.iter().all(|e| !e.starts_with("a/")));
        assert!(std::fs::read_to_string(&path).unwrap().starts_with("{\"roots\": [\"~/repos\"], \"ignore\": ["));
    }
}
