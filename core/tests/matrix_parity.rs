//! Parity check for `clean_whitelist_matches` against Mole 1.77.0: every
//! row of `docs/cli-fixtures/1.77.0/whitelist-matrix.txt` pins the
//! matcher's answer for one (path, pattern) pair. The fixture's expected
//! column is the raw `is_path_whitelisted` verdict of the real Mole (the
//! harness in `build/whitelist-matrix.sh`, gitignored) adjusted for Mole's
//! whitelist loader, whose dropped rows the matcher also skips; the
//! fixture's header and the function's documentation list the divergences.

use std::{fs, path::Path};

#[test]
fn whitelist_matrix_parity() {
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../docs/cli-fixtures/1.77.0/whitelist-matrix.txt");
    let text = fs::read_to_string(&fixture).expect("the parity fixture is readable");
    let mut checked = 0;
    for (number, line) in text.lines().enumerate() {
        let line = line.trim_end();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let Some((path, rest)) = line.split_once('|') else {
            panic!("line {}: expected path|pattern|expected: {line:?}", number + 1);
        };
        let Some((pattern, expected)) = rest.split_once('|') else {
            panic!("line {}: expected path|pattern|expected: {line:?}", number + 1);
        };
        let expected = expected.trim();
        assert!(
            matches!(expected, "match" | "no"),
            "line {}: expected must be match|no, got {expected:?}",
            number + 1
        );
        let got = mole_core::clean::clean_whitelist_matches(
            path.to_owned(),
            vec![pattern.to_owned()],
        );
        let got_label = if got { "match" } else { "no" };
        assert_eq!(
            got_label, expected,
            "line {}: the matcher disagrees with the fixture for path {path:?} and pattern {pattern:?}",
            number + 1
        );
        checked += 1;
    }
    assert!(checked >= 50, "the fixture shrank unexpectedly: {checked} rows");
}