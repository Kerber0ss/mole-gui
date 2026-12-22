//! Dry-run cleanup preview from `mo clean --dry-run`.
//!
//! The CLI prints the human-readable preview to stdout and writes the
//! machine-readable target list to `$HOME/.config/mole/clean-list.txt`. This
//! module runs the dry run (argv array without a shell, controlled PATH,
//! `kill_on_drop`, a timeout and cancellation through a watch channel) and
//! parses the exported list only when this very run produced it: a list left
//! over from an earlier run is stale and is never shown as current. The
//! whitelist file (`$HOME/.config/mole/whitelist`) is read for display and
//! managed one pattern at a time without touching the rest of the file.

use std::{
    collections::HashSet,
    fs,
    path::Path,
    process::Stdio,
    sync::Arc,
    time::{Duration, SystemTime},
};

use tokio::{process::Command, sync::watch, time::timeout};

use crate::{launch_error, strip_ansi, MoleError, CHILD_PATH};

/// A full dry-run enumeration can be slow; bound it like the analyze scan.
const CLEAN_TIMEOUT_SECS: u64 = 180;
/// The relative location of the target-list export inside the home.
const CLEAN_LIST_SUFFIX: &str = ".config/mole/clean-list.txt";
/// The relative location of the whitelist inside the home.
const WHITELIST_SUFFIX: &str = ".config/mole/whitelist";

// ---------------------------------------------------------------------------
// Public UniFFI model
// ---------------------------------------------------------------------------

/// One cleanup target of the fresh `clean-list.txt` export.
///
/// `size_bytes` is the size behind the CLI's own mnemonic when it is one this
/// module understands (`0B`, `127KB`, `784.7MB`, `1.08GB`, `1TB`); an unknown
/// mnemonic (`1 dir`, empty) keeps its label and carries no bytes.
#[derive(uniffi::Record, Clone, Debug)]
pub struct CleanItem {
    pub path: String,
    pub size_bytes: Option<i64>,
    pub size_label: String,
}

/// One `=== Category ===` group of the export. A category without items is
/// never published.
#[derive(uniffi::Record, Clone, Debug)]
pub struct CleanCategory {
    pub name: String,
    pub items: Vec<CleanItem>,
}

/// One `mo clean --dry-run` preview.
#[derive(uniffi::Record, Clone, Debug)]
pub struct CleanPreviewData {
    pub categories: Vec<CleanCategory>,
    /// Sum of the sizes the CLI understood; unknown sizes add nothing.
    pub total_bytes: i64,
    /// Every item of the fresh list, known or unknown size alike.
    pub item_count: u32,
    /// True only when this very run produced the list (the file appeared or
    /// its mtime changed and it could be read). A stale or unreadable list
    /// yields no categories at all.
    pub list_fresh: bool,
    /// The `# Potential cleanup: ...` line of the list, when present.
    pub summary: Option<String>,
    /// The ANSI-free dry-run text, kept even when the list is stale.
    pub stdout_text: String,
    /// Active (non-comment) whitelist patterns; an absent file is empty.
    pub whitelist: Vec<String>,
}

// ---------------------------------------------------------------------------
// Scanner
// ---------------------------------------------------------------------------

/// Runs one `mo clean --dry-run` preview and cancels it on demand.
///
/// Each scan gets its own scanner object, so cancelling one never poisons the
/// next: `cancel()` latches the watch channel and the running child is killed
/// when the scan future is dropped (`kill_on_drop`).
#[derive(uniffi::Object)]
pub struct CleanScanner {
    cancelled: watch::Sender<bool>,
}

#[uniffi::export(async_runtime = "tokio")]
impl CleanScanner {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            cancelled: watch::channel(false).0,
        })
    }

    /// Cancel the running scan. The child is killed and `scan` returns
    /// [`MoleError::Cancelled`].
    pub fn cancel(&self) {
        self.cancelled.send_replace(true);
    }

    /// Run the dry run for `home` (absolute; the application passes the real
    /// `$HOME`, the tests pass an isolated one). The target list is compared
    /// before and after the run so only a list this run produced is parsed.
    pub async fn scan(&self, executable: String, home: String) -> Result<CleanPreviewData, MoleError> {
        if !Path::new(&executable).is_absolute() {
            return Err(MoleError::RelativePath);
        }
        if home.is_empty() || !Path::new(&home).is_absolute() {
            return Err(MoleError::InvalidPath {
                detail: "the clean home must be absolute".to_owned(),
            });
        }

        // Freshness fingerprint of the export, taken before the CLI runs.
        let list_path = Path::new(&home).join(CLEAN_LIST_SUFFIX);
        let before = list_mtime(&list_path);

        let mut cancelled = self.cancelled.subscribe();
        tokio::select! {
            biased;
            _ = cancelled.wait_for(|cancelled| *cancelled) => Err(MoleError::Cancelled),
            // Dropping the scan future on cancellation drops the child handle,
            // and `kill_on_drop` kills the Mole process with it.
            result = run_clean(&executable, &home, before) => result,
        }
    }
}

// ---------------------------------------------------------------------------
// Child process
// ---------------------------------------------------------------------------

async fn run_clean(
    executable: &str,
    home: &str,
    before: Option<SystemTime>,
) -> Result<CleanPreviewData, MoleError> {
    let mut command = Command::new(executable);
    command
        .args(["clean", "--dry-run"])
        .env("PATH", CHILD_PATH)
        .env("HOME", home)
        .env("USER", std::env::var("USER").unwrap_or_default())
        .stdin(Stdio::null())
        .kill_on_drop(true);

    let output = timeout(Duration::from_secs(CLEAN_TIMEOUT_SECS), command.output())
        .await
        .map_err(|_| MoleError::TimedOut)?
        .map_err(launch_error)?;

    // The display text is kept in every outcome; on failure it also feeds the
    // error detail when stderr carries nothing.
    let stdout_text = strip_ansi(&String::from_utf8_lossy(&output.stdout));

    if !output.status.success() {
        let stderr = strip_ansi(&String::from_utf8_lossy(&output.stderr));
        let detail = if stderr.trim().is_empty() {
            stdout_text.trim().to_owned()
        } else {
            stderr.trim().to_owned()
        };
        return Err(MoleError::Failed {
            status: output.status.to_string(),
            detail,
        });
    }

    // Freshness: the list counts as produced by this run only when it did not
    // exist before and appeared, or its mtime changed. A file that appeared
    // but cannot be read is reported stale rather than falsely empty.
    let list_path = Path::new(home).join(CLEAN_LIST_SUFFIX);
    let after = list_mtime(&list_path);
    let fresh = match (before, after) {
        (None, Some(_)) => true,
        (Some(before), Some(after)) => after != before,
        _ => false,
    };

    let mut categories = Vec::new();
    let mut total_bytes = 0i64;
    let mut item_count = 0u32;
    let mut summary = None;
    // The freshness promise (see `list_fresh`): a list this run produced but
    // that cannot be read is reported stale rather than falsely empty — an
    // empty "fresh" preview would hide the problem from the interface.
    let mut list_fresh = fresh;
    if fresh {
        if let Ok(text) = fs::read_to_string(&list_path) {
            let parsed = parse_clean_list(&text);
            categories = parsed.categories;
            total_bytes = parsed.total_bytes;
            item_count = parsed.item_count;
            summary = parsed.summary;
        } else {
            list_fresh = false;
        }
    }

    let whitelist =
        read_whitelist(Path::new(home).join(WHITELIST_SUFFIX).to_string_lossy().into_owned())?;

    Ok(CleanPreviewData {
        categories,
        total_bytes,
        item_count,
        list_fresh,
        summary,
        stdout_text,
        whitelist,
    })
}

/// The modification time of the list export, or `None` when it is absent.
fn list_mtime(path: &Path) -> Option<SystemTime> {
    fs::metadata(path).ok()?.modified().ok()
}

// ---------------------------------------------------------------------------
// Parsing the fresh list
// ---------------------------------------------------------------------------

/// The outcome of parsing a fresh `clean-list.txt`.
#[derive(Debug, Default)]
pub struct ParsedCleanList {
    pub categories: Vec<CleanCategory>,
    pub total_bytes: i64,
    pub item_count: u32,
    pub summary: Option<String>,
}

/// Parse the target-list export. `=== Category ===` lines open a category;
/// item lines are `path  # size` split at the **last** `" # "` occurrence (a
/// path may contain spaces and even `" # "` itself). Comments, blank lines and
/// items outside any category are skipped; relative and empty paths are
/// dropped; paths are standardized and deduplicated keeping the first
/// occurrence; categories without items are not published. Sizes behind a
/// known CLI mnemonic become bytes, anything else stays a label with no bytes.
pub fn parse_clean_list(text: &str) -> ParsedCleanList {
    let mut parsed = ParsedCleanList::default();
    let mut current: Option<CleanCategory> = None;
    let mut seen: HashSet<String> = HashSet::new();

    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        if trimmed.starts_with('#') {
            if parsed.summary.is_none() && trimmed.starts_with("# Potential cleanup:") {
                parsed.summary = Some(trimmed.to_owned());
            }
            continue;
        }
        if trimmed.starts_with("===") {
            // Close the previous category (keeping only non-empty ones) and
            // open the next. A malformed header closes without opening.
            if let Some(category) = current.take() {
                if !category.items.is_empty() {
                    parsed.categories.push(category);
                }
            }
            current = category_name(trimmed).map(|name| CleanCategory {
                name,
                items: Vec::new(),
            });
            continue;
        }

        // An item line outside any category carries no group to show.
        let Some(category) = current.as_mut() else {
            continue;
        };

        // The separator is the last " # " of the raw line; the path may hold
        // spaces and even further " # " sequences.
        let (path_part, size_part) = match line.rfind(" # ") {
            Some(split) => (&line[..split], &line[split + 3..]),
            None => (line, ""),
        };
        let Some(path) = standardize_absolute_path(path_part) else {
            continue;
        };
        if !seen.insert(path.clone()) {
            continue;
        }
        let size_label = size_part.trim().to_owned();
        let size_bytes = parse_size_label(&size_label);
        category.items.push(CleanItem {
            path,
            size_bytes,
            size_label,
        });
        parsed.total_bytes = parsed.total_bytes.saturating_add(size_bytes.unwrap_or(0));
        parsed.item_count = parsed.item_count.saturating_add(1);
    }

    if let Some(category) = current.take() {
        if !category.items.is_empty() {
            parsed.categories.push(category);
        }
    }
    parsed
}

/// The name between the `===` markers of a category header, or `None` when the
/// header is malformed or empty.
fn category_name(trimmed: &str) -> Option<String> {
    let inner = trimmed
        .strip_prefix("===")?
        .strip_suffix("===")?
        .trim();
    if inner.is_empty() {
        None
    } else {
        Some(inner.to_owned())
    }
}

/// The absolute standardized path of an item line, or `None` for empty and
/// relative inputs. Standardization is lexical: separators collapse, `.` drops
/// and `..` resolves, so the result is always a clean absolute path.
pub fn standardize_absolute_path(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || !trimmed.starts_with('/') {
        return None;
    }
    let mut parts: Vec<&str> = Vec::new();
    for component in trimmed.split('/') {
        match component {
            "" | "." => {}
            ".." => {
                parts.pop();
            }
            component => parts.push(component),
        }
    }
    let mut standardized = String::from("/");
    standardized.push_str(&parts.join("/"));
    Some(standardized)
}

/// The bytes behind a Mole size mnemonic: `0B`, `127KB`, `784.7MB`, `1.08GB`,
/// `1TB` — decimal units, case-insensitive, exactly the values the CLI's own
/// formatting round-trips to. An unknown mnemonic (`1 dir`, empty, a bare
/// unit) is `None`; so is a value that does not fit an `i64`. Nothing panics:
/// the arithmetic is `i128` with checked steps and a final `try_into`.
pub fn parse_size_label(label: &str) -> Option<i64> {
    let label = label.trim();
    // The unit starts at the first letter; everything before it must be a
    // plain decimal number.
    let split = label.find(|c: char| c.is_ascii_alphabetic())?;
    if split == 0 {
        return None;
    }
    let number = label[..split].trim();
    let unit = label[split..].trim();

    let multiplier: i128 = match unit.to_ascii_uppercase().as_str() {
        "B" => 1,
        "KB" => 1_000,
        "MB" => 1_000_000,
        "GB" => 1_000_000_000,
        "TB" => 1_000_000_000_000,
        _ => return None,
    };

    let mut parts = number.split('.');
    let integer = parts.next()?.trim();
    if integer.is_empty() || !integer.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let mut value: i128 = integer.parse().ok()?;
    if let Some(fraction) = parts.next() {
        if parts.next().is_some() {
            return None; // more than one decimal point
        }
        if fraction.is_empty() || !fraction.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        // Exact decimal arithmetic: the fraction contributes
        // digits * (multiplier / 10^digits), truncated below one byte.
        let fraction_value: i128 = fraction.parse().ok()?;
        let scale = multiplier / 10i128.pow(fraction.len() as u32);
        value = value
            .checked_mul(multiplier)?
            .checked_add(fraction_value.checked_mul(scale)?)?;
    } else {
        value = value.checked_mul(multiplier)?;
    }
    i64::try_from(value).ok()
}

// ---------------------------------------------------------------------------
// Whitelist management
// ---------------------------------------------------------------------------

/// The active patterns of a whitelist file: every trimmed, non-empty line that
/// is not a comment. Comments, blank lines and special tokens (`FINDER_METADATA`
/// and the like) are preserved in the file but are not patterns. An absent
/// file is an empty list, not an error.
#[uniffi::export]
pub fn read_whitelist(file: String) -> Result<Vec<String>, MoleError> {
    let path = Path::new(&file);
    if !path.is_absolute() {
        return Err(MoleError::InvalidPath {
            detail: "the whitelist path must be absolute".to_owned(),
        });
    }
    let text = match fs::read_to_string(path) {
        Ok(text) => text,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => {
            return Err(MoleError::Storage {
                detail: format!("{}: {error}", path.display()),
            })
        }
    };
    Ok(active_patterns(&text))
}

/// Append one pattern to the whitelist file, creating the parent directory.
/// Comments and every other line are preserved byte for byte; a pattern that
/// is already active is not duplicated. Empty and multi-line patterns are
/// rejected. Returns the active patterns after the change.
#[uniffi::export]
pub fn add_whitelist(file: String, pattern: String) -> Result<Vec<String>, MoleError> {
    let path = Path::new(&file);
    if !path.is_absolute() {
        return Err(MoleError::InvalidPath {
            detail: "the whitelist path must be absolute".to_owned(),
        });
    }
    let pattern = validate_pattern(&pattern)?;

    let existing = match fs::read_to_string(path) {
        Ok(text) => text,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => String::new(),
        Err(error) => {
            return Err(MoleError::Storage {
                detail: format!("{}: {error}", path.display()),
            })
        }
    };
    if active_patterns(&existing).iter().any(|active| active == &pattern) {
        return Ok(active_patterns(&existing));
    }

    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|error| MoleError::Storage {
            detail: format!("{}: {error}", parent.display()),
        })?;
    }
    // Keep the file line-structured: a previous line without its newline gets
    // one before the appended pattern. Nothing else is touched.
    let mut updated = existing;
    if !updated.is_empty() && !updated.ends_with('\n') {
        updated.push('\n');
    }
    updated.push_str(&pattern);
    updated.push('\n');
    write_whitelist_atomic(path, &updated)?;
    Ok(active_patterns(&updated))
}

/// Remove one pattern from the whitelist file: only the lines equal to it
/// (trimmed comparison) are dropped, every other line — comments, blank lines,
/// special tokens and other patterns — stays byte for byte. An absent file or
/// an absent pattern is not an error. Returns the active patterns after the
/// change.
#[uniffi::export]
pub fn remove_whitelist(file: String, pattern: String) -> Result<Vec<String>, MoleError> {
    let path = Path::new(&file);
    if !path.is_absolute() {
        return Err(MoleError::InvalidPath {
            detail: "the whitelist path must be absolute".to_owned(),
        });
    }
    let pattern = validate_pattern(&pattern)?;

    let existing = match fs::read_to_string(path) {
        Ok(text) => text,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => {
            return Err(MoleError::Storage {
                detail: format!("{}: {error}", path.display()),
            })
        }
    };

    let kept: Vec<&str> = existing
        .lines()
        .filter(|line| line.trim() != pattern)
        .collect();
    let updated = if kept.is_empty() {
        String::new()
    } else {
        let mut updated = kept.join("\n");
        updated.push('\n');
        updated
    };
    write_whitelist_atomic(path, &updated)?;
    Ok(active_patterns(&updated))
}

/// Writes the whitelist file atomically: a uniquely named temporary file in
/// the same directory is written first and renamed over the target, so a
/// reader never sees a half-written file. The temporary file is removed on
/// any failure. The rename replaces the target, so the existing file's
/// permissions are captured first and applied to the temporary file before
/// the rename.
fn write_whitelist_atomic(path: &Path, text: &str) -> Result<(), MoleError> {
    let parent = path.parent().unwrap_or(Path::new("."));
    let file_name = path
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_else(|| "whitelist".to_owned());
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|since| since.subsec_nanos())
        .unwrap_or(0);
    let tmp = parent.join(format!(".{file_name}.tmp-{}-{nanos}", std::process::id()));
    let existing_permissions = fs::metadata(path).ok().map(|meta| meta.permissions());
    if let Err(error) = fs::write(&tmp, text.as_bytes()) {
        let _ = fs::remove_file(&tmp);
        return Err(MoleError::Storage {
            detail: format!("{}: {error}", tmp.display()),
        });
    }
    if let Some(permissions) = existing_permissions {
        if let Err(error) = fs::set_permissions(&tmp, permissions) {
            let _ = fs::remove_file(&tmp);
            return Err(MoleError::Storage {
                detail: format!("{}: {error}", tmp.display()),
            });
        }
    }
    if let Err(error) = fs::rename(&tmp, path) {
        let _ = fs::remove_file(&tmp);
        return Err(MoleError::Storage {
            detail: format!("{}: {error}", path.display()),
        });
    }
    Ok(())
}

/// The trimmed active patterns of a whitelist file's text.
fn active_patterns(text: &str) -> Vec<String> {
    text.lines()
        .map(str::trim)
        .filter(|line| !line.is_empty() && !line.starts_with('#'))
        .map(str::to_owned)
        .collect()
}

/// A pattern must be a single, non-empty line.
fn validate_pattern(pattern: &str) -> Result<String, MoleError> {
    let trimmed = pattern.trim();
    if trimmed.is_empty() {
        return Err(MoleError::InvalidPath {
            detail: "the whitelist pattern must not be empty".to_owned(),
        });
    }
    if trimmed.contains('\n') || trimmed.contains('\r') {
        return Err(MoleError::InvalidPath {
            detail: "the whitelist pattern must be a single line".to_owned(),
        });
    }
    Ok(trimmed.to_owned())
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use std::{os::unix::fs::PermissionsExt, path::PathBuf};

    fn fixture(name: &str) -> PathBuf {
        Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../docs/cli-fixtures/1.77.0")
            .join(name)
    }

    /// A uniquely named scratch home for the process-launching tests.
    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("mole-clean-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("scratch dir");
        dir
    }

    fn write_script(dir: &Path, name: &str, body: &str) -> String {
        let path = dir.join(name);
        fs::write(&path, format!("#!/bin/sh\n{body}\n")).expect("write script");
        fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).expect("chmod script");
        path.to_string_lossy().into_owned()
    }

    /// The packaged fixture parses into its three categories with the exact
    /// paths, sizes and summary line the CLI produced.
    #[test]
    fn parses_fresh_list_fixture() {
        let text = fs::read_to_string(fixture("clean-list.txt")).expect("fixture readable");
        let parsed = parse_clean_list(&text);

        assert_eq!(parsed.categories.len(), 3);
        let essentials = &parsed.categories[0];
        assert_eq!(essentials.name, "User essentials");
        assert_eq!(essentials.items.len(), 1);
        assert_eq!(essentials.items[0].path, "/Users/example/.Trash/fixture.txt");
        assert_eq!(essentials.items[0].size_bytes, Some(4_000));
        assert_eq!(essentials.items[0].size_label, "4KB");

        let browsers = &parsed.categories[1];
        assert_eq!(browsers.name, "Browsers");
        assert_eq!(
            browsers.items[0].path,
            "/Applications/Example Browser.app/Contents/Frameworks/Versions/1",
            "a path with spaces survives the last-\" # \" split"
        );
        assert_eq!(browsers.items[0].size_bytes, Some(784_700_000));

        let developer = &parsed.categories[2];
        assert_eq!(developer.name, "Developer tools");
        assert_eq!(developer.items[0].path, "/var/folders/xx/example/C/clang/ModuleCache");
        assert_eq!(developer.items[0].size_bytes, Some(294_700_000));

        assert_eq!(parsed.item_count, 3);
        assert_eq!(parsed.total_bytes, 4_000 + 784_700_000 + 294_700_000);
        assert_eq!(parsed.summary.as_deref(), Some("# Potential cleanup: 1.08GB"));
    }

    /// Paths with spaces, duplicate entries, relative paths, items outside a
    /// category and comment lines all behave as specified.
    #[test]
    fn parses_paths_spaces_duplicates_and_strays() {
        let text = "\
=== My Category ===
/Users/x/My Cache.app  # 4KB
/Users/x/My Cache.app  # 4KB
relative/path/file  # 1KB
/Users/x/Trail   # 1KB
/Users/x/Inside # Hash  # 2KB

# A comment inside the category
=== Empty Category ===
=== Second ===
/Users/x/second  # 0B
";
        let parsed = parse_clean_list(text);
        assert_eq!(parsed.categories.len(), 2, "the empty category is not published");

        let first = &parsed.categories[0];
        assert_eq!(first.name, "My Category");
        assert_eq!(first.items.len(), 3,
                   "the duplicate and the relative path are dropped; the rest kept once");
        assert_eq!(first.items[0].path, "/Users/x/My Cache.app");
        assert_eq!(first.items[0].size_bytes, Some(4_000));
        assert_eq!(first.items[1].path, "/Users/x/Trail", "trailing spaces are standardized away");
        assert_eq!(first.items[1].size_bytes, Some(1_000));
        // "/Users/x/Inside # Hash  # 2KB" splits at the LAST " # ": the path
        // keeps its inner " # " and the size is the trailing mnemonic.
        assert_eq!(first.items[2].path, "/Users/x/Inside # Hash");
        assert_eq!(first.items[2].size_bytes, Some(2_000));

        let second = &parsed.categories[1];
        assert_eq!(second.name, "Second");
        assert_eq!(second.items[0].path, "/Users/x/second");
        assert_eq!(second.items[0].size_bytes, Some(0));

        assert_eq!(parsed.item_count, 4, "relative and duplicate lines do not count");
        assert_eq!(parsed.total_bytes, 4_000 + 1_000 + 2_000 + 0);
    }

    /// An item line without any separator keeps an empty label and no bytes;
    /// an empty size field behaves the same.
    #[test]
    fn unknown_size_shapes_keep_their_label() {
        let parsed = parse_clean_list("=== C ===\n/Users/x/a  # 1 dir\n/Users/x/b  # \n/Users/x/c\n");
        assert_eq!(parsed.categories.len(), 1);
        let items = &parsed.categories[0].items;
        assert_eq!(items.len(), 3);
        assert_eq!(items[0].size_label, "1 dir");
        assert_eq!(items[0].size_bytes, None);
        assert_eq!(items[1].size_label, "");
        assert_eq!(items[1].size_bytes, None);
        assert_eq!(items[2].size_label, "");
        assert_eq!(items[2].size_bytes, None);
        assert_eq!(parsed.item_count, 3);
        assert_eq!(parsed.total_bytes, 0);
    }

    /// The size mnemonics round-trip the CLI's own decimal formatting, and
    /// nothing panics on unknown shapes or overflow.
    #[test]
    fn parses_size_mnemonics_without_panicking() {
        assert_eq!(parse_size_label("0B"), Some(0));
        assert_eq!(parse_size_label("127KB"), Some(127_000));
        assert_eq!(parse_size_label("784.7MB"), Some(784_700_000));
        assert_eq!(parse_size_label("1.08GB"), Some(1_080_000_000));
        assert_eq!(parse_size_label("1TB"), Some(1_000_000_000_000));
        assert_eq!(parse_size_label("1.00GB"), Some(1_000_000_000));
        assert_eq!(parse_size_label("0.5MB"), Some(500_000));
        assert_eq!(parse_size_label("1tb"), Some(1_000_000_000_000), "case-insensitive");
        assert_eq!(parse_size_label(" 4kb "), Some(4_000), "surrounding space");

        // Unknown shapes carry no bytes.
        assert_eq!(parse_size_label("1 dir"), None);
        assert_eq!(parse_size_label(""), None);
        assert_eq!(parse_size_label("KB"), None);
        assert_eq!(parse_size_label("1.2.3GB"), None);
        assert_eq!(parse_size_label(".5MB"), None);
        assert_eq!(parse_size_label("12x"), None);

        // A sign is not a size: the number must be plain decimal digits
        // (regression pinned from the review — the parser already rejects
        // both, this keeps it that way).
        assert_eq!(parse_size_label("-4KB"), None);
        assert_eq!(parse_size_label("+4KB"), None);

        // Overflow does not panic: the value simply does not fit an i64.
        assert_eq!(parse_size_label("9999999999TB"), None);
        assert_eq!(parse_size_label("99999999999999999999999999B"), None);
    }

    /// Standardization is lexical and always yields a clean absolute path.
    #[test]
    fn standardizes_absolute_paths() {
        assert_eq!(standardize_absolute_path("/Users/x//My  Cache/"), Some("/Users/x/My  Cache".into()));
        assert_eq!(standardize_absolute_path("/a/./b"), Some("/a/b".into()));
        assert_eq!(standardize_absolute_path("/a/b/../c"), Some("/a/c".into()));
        assert_eq!(standardize_absolute_path("/.."), Some("/".into()));
        assert_eq!(standardize_absolute_path("relative/x"), None);
        assert_eq!(standardize_absolute_path(""), None);
        assert_eq!(standardize_absolute_path("   "), None);
    }

    /// End to end through the scanner: the child receives `clean --dry-run`
    /// as argv with the given HOME, a list this run produced is parsed, and
    /// the whitelist file is reported.
    #[tokio::test]
    async fn scanner_passes_argv_home_and_parses_a_fresh_list() {
        let dir = scratch("argv");
        let home = dir.join("home");
        fs::create_dir_all(&home).expect("home dir");
        let argv_file = dir.join("argv").to_string_lossy().into_owned();
        let home_file = dir.join("home-env").to_string_lossy().into_owned();
        let home_str = home.to_string_lossy().into_owned();
        let script = write_script(
            &dir,
            "fake-mo",
            &r#"[ "$1" = "clean" ] && [ "$2" = "--dry-run" ] || exit 2
printf '%s %s' "$1" "$2" > "{argv}"
printf '%s' "$HOME" > "{homef}"
mkdir -p "$HOME/.config/mole"
cat > "$HOME/.config/mole/clean-list.txt" <<'LIST'
=== Caches ===
{home}/Library/Caches/example  # 127KB
LIST
printf 'FINDER_METADATA\n%s/Library/Caches/example\n' "$HOME" > "$HOME/.config/mole/whitelist"
printf 'Clean Your Mac\nPotential space: 127KB\n'
"#
            .replace("{argv}", &argv_file)
            .replace("{homef}", &home_file)
            .replace("{home}", &home_str),
        );

        let result = CleanScanner::new()
            .scan(script, home.to_string_lossy().into_owned())
            .await
            .expect("scan succeeds");

        assert_eq!(fs::read_to_string(&argv_file).expect("argv"), "clean --dry-run");
        assert_eq!(
            fs::read_to_string(&home_file).expect("home env"),
            home.to_string_lossy(),
            "the child HOME is the explicit parameter"
        );
        assert!(result.list_fresh, "the script produced the list during this run");
        assert_eq!(result.item_count, 1);
        assert_eq!(result.categories[0].name, "Caches");
        assert_eq!(result.categories[0].items[0].path,
                   format!("{}/Library/Caches/example", home.to_string_lossy()));
        assert_eq!(result.categories[0].items[0].size_bytes, Some(127_000));
        assert_eq!(result.total_bytes, 127_000);
        assert_eq!(result.whitelist,
                   vec!["FINDER_METADATA".to_owned(),
                        format!("{}/Library/Caches/example", home.to_string_lossy())]);
        assert!(result.stdout_text.contains("Clean Your Mac"));
        assert!(!result.stdout_text.contains("#)"), "the stray printf artifact is not there");
        let _ = fs::remove_dir_all(&dir);
    }

    /// A list that existed before and was not rewritten by this run is stale:
    /// no categories, but the stdout text still arrives.
    #[tokio::test]
    async fn stale_list_is_not_parsed() {
        let dir = scratch("stale");
        let home = dir.join("home");
        let mole = home.join(".config/mole");
        fs::create_dir_all(&mole).expect("mole dir");
        let list = mole.join("clean-list.txt");
        fs::write(&list, "=== Old ===\n/old/path  # 1GB\n").expect("old list");
        let script = write_script(&dir, "quiet-mo", "printf 'Dry run complete\\n'");

        let result = CleanScanner::new()
            .scan(script, home.to_string_lossy().into_owned())
            .await
            .expect("scan succeeds");

        assert!(!result.list_fresh, "an untouched list is stale");
        assert!(result.categories.is_empty(), "a stale list is never parsed");
        assert_eq!(result.item_count, 0);
        assert_eq!(result.total_bytes, 0);
        assert_eq!(result.stdout_text, "Dry run complete\n");
        let _ = fs::remove_dir_all(&dir);
    }

    /// A list this run rewrote is fresh even when it existed before.
    #[tokio::test]
    async fn rewritten_list_is_fresh() {
        let dir = scratch("rewritten");
        let home = dir.join("home");
        let mole = home.join(".config/mole");
        fs::create_dir_all(&mole).expect("mole dir");
        let list = mole.join("clean-list.txt");
        fs::write(&list, "=== Old ===\n/old/path  # 1GB\n").expect("old list");
        let script = write_script(
            &dir,
            "rewrite-mo",
            r#"sleep 0.02
printf '=== New ===\n%s/fresh  # 2MB\n' "$HOME" > "$HOME/.config/mole/clean-list.txt"
printf 'ok\n'"#,
        );

        let result = CleanScanner::new()
            .scan(script, home.to_string_lossy().into_owned())
            .await
            .expect("scan succeeds");

        assert!(result.list_fresh);
        assert_eq!(result.categories.len(), 1);
        assert_eq!(result.categories[0].name, "New");
        assert_eq!(result.categories[0].items[0].size_bytes, Some(2_000_000));
        let _ = fs::remove_dir_all(&dir);
    }

    /// An absent list stays absent: not fresh, no categories, stdout kept.
    #[tokio::test]
    async fn missing_list_is_not_fresh() {
        let dir = scratch("missing");
        let home = dir.join("home");
        fs::create_dir_all(&home).expect("home dir");
        let script = write_script(&dir, "no-list-mo", "printf 'nothing to clean\\n'");

        let result = CleanScanner::new()
            .scan(script, home.to_string_lossy().into_owned())
            .await
            .expect("scan succeeds");

        assert!(!result.list_fresh);
        assert!(result.categories.is_empty());
        assert_eq!(result.stdout_text, "nothing to clean\n");
        assert!(result.whitelist.is_empty(), "an absent whitelist file is empty");
        let _ = fs::remove_dir_all(&dir);
    }

    /// A list this run "produced" but that cannot be read — a directory sits
    /// at the `clean-list.txt` path — is reported stale, not falsely fresh
    /// and empty.
    #[tokio::test]
    async fn unreadable_fresh_list_is_stale() {
        let dir = scratch("unreadable");
        let home = dir.join("home");
        fs::create_dir_all(&home).expect("home dir");
        let script = write_script(
            &dir,
            "dir-list-mo",
            r#"mkdir -p "$HOME/.config/mole"
mkdir "$HOME/.config/mole/clean-list.txt"
printf 'ok\n'"#,
        );

        let result = CleanScanner::new()
            .scan(script, home.to_string_lossy().into_owned())
            .await
            .expect("scan succeeds");

        assert!(!result.list_fresh, "a directory at the list path reads as stale");
        assert!(result.categories.is_empty());
        assert_eq!(result.item_count, 0);
        assert_eq!(result.total_bytes, 0);
        assert!(result.summary.is_none());
        assert!(result.stdout_text.contains("ok"), "stdout is kept either way");
        let _ = fs::remove_dir_all(&dir);
    }

    /// A non-zero exit becomes `Failed` with the stderr detail, or the stdout
    /// text when stderr carries nothing; ANSI is stripped from both.
    #[tokio::test]
    async fn non_zero_exit_reports_failed() {
        let dir = scratch("exit");
        let home = dir.join("home");
        fs::create_dir_all(&home).expect("home dir");
        let home_str = home.to_string_lossy().into_owned();

        let stderr_script = write_script(
            &dir,
            "fail-mo",
            r#"printf '\033[31mclean failed badly\033[0m\n' >&2
exit 3"#,
        );
        match CleanScanner::new().scan(stderr_script.clone(), home_str.clone()).await {
            Err(MoleError::Failed { status, detail }) => {
                assert!(status.contains('3'), "the exit status is kept: {status}");
                assert_eq!(detail, "clean failed badly", "ANSI-free stderr detail");
            }
            other => panic!("expected Failed, got {other:?}"),
        }

        let stdout_script = write_script(
            &dir,
            "quiet-fail-mo",
            r#"printf 'warning: could not read X\n'
exit 1"#,
        );
        match CleanScanner::new().scan(stdout_script, home_str).await {
            Err(MoleError::Failed { detail, .. }) => {
                assert_eq!(detail, "warning: could not read X", "stdout feeds the detail");
            }
            other => panic!("expected Failed, got {other:?}"),
        }
        let _ = fs::remove_dir_all(&dir);
    }

    /// Cancelling kills the child: the scan returns `Cancelled` and the
    /// process Mole would have spawned is gone.
    #[tokio::test]
    async fn cancel_kills_the_child() {
        let dir = scratch("cancel");
        let home = dir.join("home");
        fs::create_dir_all(&home).expect("home dir");
        let pid_file = dir.join("pid");
        let script = write_script(
            &dir,
            "slow-mo",
            &format!(
                r#"printf '%s' "$$" > "{pid}"
exec /bin/sleep 30"#,
                pid = pid_file.to_string_lossy()
            ),
        );

        let scanner = CleanScanner::new();
        let task_scanner = scanner.clone();
        let task = tokio::spawn(async move {
            task_scanner
                .scan(script, home.to_string_lossy().into_owned())
                .await
        });

        // Wait until the child has started and reported its PID.
        let pid = loop {
            if let Ok(text) = fs::read_to_string(&pid_file) {
                if let Ok(pid) = text.trim().parse::<i32>() {
                    break pid;
                }
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        };
        assert_eq!(unsafe { libc::kill(pid, 0) }, 0, "the child must run before cancel");

        scanner.cancel();
        assert!(matches!(task.await.expect("join"), Err(MoleError::Cancelled)));

        for _ in 0..50 {
            if unsafe { libc::kill(pid, 0) } == -1 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(unsafe { libc::kill(pid, 0) }, -1, "the child must be dead");
        let _ = fs::remove_dir_all(&dir);
    }

    /// Path validation happens before anything launches.
    #[tokio::test]
    async fn scan_validates_paths() {
        let scanner = CleanScanner::new();
        assert!(matches!(
            scanner.scan("relative/mo".to_owned(), "/home".to_owned()).await,
            Err(MoleError::RelativePath)
        ));
        assert!(matches!(
            scanner.scan("/bin/mo".to_owned(), "relative/home".to_owned()).await,
            Err(MoleError::InvalidPath { .. })
        ));
        assert!(matches!(
            scanner.scan("/bin/mo".to_owned(), String::new()).await,
            Err(MoleError::InvalidPath { .. })
        ));
    }

    /// Whitelist read/add/remove preserve comments, blank lines and special
    /// tokens, reject bad patterns, never duplicate and only drop the exact
    /// requested line.
    #[test]
    fn whitelist_roundtrip() {
        let dir = scratch("whitelist");
        let file = dir.join(".config/mole/whitelist");
        let file_str = file.to_string_lossy().into_owned();

        // An absent file is an empty list, and adding creates the parents.
        assert_eq!(read_whitelist(file_str.clone()).expect("read"), Vec::<String>::new());
        let updated = add_whitelist(file_str.clone(), "/Users/x/Library/Caches/example".to_owned())
            .expect("add");
        assert_eq!(updated, vec!["/Users/x/Library/Caches/example".to_owned()]);
        assert!(file.exists(), "the parent directories were created");

        // Comments, blank lines and special tokens survive; a duplicate is not
        // added; a multi-line or empty pattern is rejected.
        fs::write(
            &file,
            "# Mole Whitelist\n# keep me\n\nFINDER_METADATA\n/Users/x/Library/Caches/example\n",
        )
        .expect("seed whitelist");
        assert_eq!(
            read_whitelist(file_str.clone()).expect("read"),
            vec!["FINDER_METADATA".to_owned(), "/Users/x/Library/Caches/example".to_owned()]
        );
        assert_eq!(
            add_whitelist(file_str.clone(), "/Users/x/Library/Caches/example".to_owned()).expect("dup add"),
            vec!["FINDER_METADATA".to_owned(), "/Users/x/Library/Caches/example".to_owned()],
            "an already-active pattern is not duplicated"
        );
        assert!(matches!(add_whitelist(file_str.clone(), "  ".to_owned()),
                         Err(MoleError::InvalidPath { .. })));
        assert!(matches!(add_whitelist(file_str.clone(), "a\nb".to_owned()),
                         Err(MoleError::InvalidPath { .. })));

        // Adding a second pattern keeps everything else byte for byte.
        let updated = add_whitelist(file_str.clone(), "~/Library/Logs/old".to_owned()).expect("add");
        assert_eq!(updated.len(), 3);
        let text = fs::read_to_string(&file).expect("text");
        assert!(text.contains("# Mole Whitelist"));
        assert!(text.contains("FINDER_METADATA"));
        assert!(text.contains("~/Library/Logs/old"));

        // Removal drops only the exact line.
        let updated = remove_whitelist(file_str.clone(), "~/Library/Logs/old".to_owned()).expect("remove");
        assert_eq!(updated, vec!["FINDER_METADATA".to_owned(), "/Users/x/Library/Caches/example".to_owned()]);
        let text = fs::read_to_string(&file).expect("text");
        assert!(text.contains("# keep me"));
        assert!(text.contains("FINDER_METADATA"));
        assert!(!text.contains("old"));

        // Removing an absent pattern or from an absent file is not an error.
        assert_eq!(
            remove_whitelist(file_str.clone(), "/not/there".to_owned()).expect("remove absent"),
            vec!["FINDER_METADATA".to_owned(), "/Users/x/Library/Caches/example".to_owned()]
        );
        let _ = fs::remove_dir_all(&dir);
    }

    /// A whitelist line without its trailing newline gets one before an
    /// append, so the file stays line-structured.
    #[test]
    fn whitelist_append_fixes_a_missing_final_newline() {
        let dir = scratch("whitelist-nonl");
        let file = dir.join("whitelist");
        fs::write(&file, "# header\n/Users/x/keep").expect("seed");
        let updated = add_whitelist(file.to_string_lossy().into_owned(), "/Users/x/new".to_owned())
            .expect("add");
        assert_eq!(updated, vec!["/Users/x/keep".to_owned(), "/Users/x/new".to_owned()]);
        assert_eq!(fs::read_to_string(&file).expect("text"), "# header\n/Users/x/keep\n/Users/x/new\n");
        let _ = fs::remove_dir_all(&dir);
    }

    /// Several additions and removals through the atomic writer keep the file
    /// intact: comments and special tokens stay in place, the patterns are
    /// exact, and no temporary file is left behind. (Atomicity itself needs
    /// an injected failure to observe; this pins the write path's result.)
    #[test]
    fn whitelist_atomic_roundtrip_keeps_the_file_intact() {
        let dir = scratch("whitelist-atomic");
        let file = dir.join(".config/mole/whitelist");
        let file_str = file.to_string_lossy().into_owned();
        fs::create_dir_all(file.parent().expect("parent")).expect("parents");
        fs::write(
            &file,
            "# Mole Whitelist\n# keep me\n\nFINDER_METADATA\n",
        )
        .expect("seed");

        for pattern in [
            "/Users/x/Library/Caches/example",
            "~/Library/Logs/old",
            "/Users/x/Library/Mobile Documents*",
        ] {
            add_whitelist(file_str.clone(), pattern.to_owned()).expect("add");
        }
        remove_whitelist(file_str.clone(), "~/Library/Logs/old".to_owned()).expect("remove");
        add_whitelist(file_str.clone(), "/Users/x/new".to_owned()).expect("add after remove");

        let text = fs::read_to_string(&file).expect("read");
        assert_eq!(
            read_whitelist(file_str.clone()).expect("read patterns"),
            vec![
                "FINDER_METADATA".to_owned(),
                "/Users/x/Library/Caches/example".to_owned(),
                "/Users/x/Library/Mobile Documents*".to_owned(),
                "/Users/x/new".to_owned(),
            ]
        );
        assert!(text.starts_with("# Mole Whitelist\n# keep me\n\nFINDER_METADATA\n"),
            "the comments and the token kept their place: {text:?}");
        assert!(!text.contains("Logs/old"), "the removed pattern is gone");
        assert!(!text.contains(".tmp"), "no temporary file leaked into the text");
        let leftovers: Vec<String> = fs::read_dir(file.parent().expect("parent"))
            .expect("dir")
            .filter_map(|entry| entry.ok())
            .map(|entry| entry.file_name().to_string_lossy().into_owned())
            .filter(|name| name.contains(".tmp"))
            .collect();
        assert!(leftovers.is_empty(), "the atomic writer cleans up: {leftovers:?}");
        let _ = fs::remove_dir_all(&dir);
    }

    /// The atomic writer preserves the target file's permissions: the rename
    /// replaces the file, so the permissions are captured first and applied
    /// to the temporary file before the rename.
    #[test]
    fn whitelist_atomic_write_preserves_permissions() {
        let dir = scratch("whitelist-perms");
        let file = dir.join("whitelist");
        fs::write(&file, "# header\n").expect("seed");
        fs::set_permissions(&file, fs::Permissions::from_mode(0o600)).expect("mode 0600");

        let updated = add_whitelist(file.to_string_lossy().into_owned(), "/Users/x/keep".to_owned())
            .expect("add");
        assert_eq!(updated, vec!["/Users/x/keep".to_owned()]);
        let meta = fs::metadata(&file).expect("metadata");
        assert_eq!(meta.permissions().mode() & 0o777, 0o600,
            "the permissions survive the atomic write");
        let text = fs::read_to_string(&file).expect("text");
        assert_eq!(text, "# header\n/Users/x/keep\n");
        let _ = fs::remove_dir_all(&dir);
    }

    /// Relative whitelist paths are rejected before any IO.
    #[test]
    fn whitelist_validates_paths() {
        assert!(matches!(read_whitelist("relative".to_owned()), Err(MoleError::InvalidPath { .. })));
        assert!(matches!(add_whitelist("rel".to_owned(), "x".to_owned()), Err(MoleError::InvalidPath { .. })));
        assert!(matches!(remove_whitelist("rel".to_owned(), "x".to_owned()), Err(MoleError::InvalidPath { .. })));
    }
}